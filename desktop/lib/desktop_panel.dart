import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/gestures.dart'
    show EagerGestureRecognizer, kPrimaryButton;
import 'package:material_ui/material_ui.dart';

enum DesktopPanel {
  satellite('Current satellite', 360),
  map('Map', 280, minimumHeight: 225),
  controls('Pass controls', 210, defaultWidth: 224),
  rotator('Antenna rotator', 230),
  radio('Radio', 210);

  const DesktopPanel(
    this.label,
    this.minimumWidth, {
    this.minimumHeight = 110,
    this.defaultWidth,
  });
  final String label;
  final double minimumWidth;
  final double minimumHeight;
  final double? defaultWidth;
}

enum PanelDockEdge {
  left,
  right,
  top,
  bottom;

  bool get sideBySide => this == left || this == right;
  bool get before => this == left || this == top;
}

enum CatalogSide { left, right }

class DesktopLayout {
  const DesktopLayout({
    this.rows = defaultRows,
    this.sizes = const {},
    this.catalogWidth,
    this.catalogSide = CatalogSide.left,
  });

  static const preference = 'desktopPanelLayout';
  static const defaultRows = [
    [DesktopPanel.satellite],
    [DesktopPanel.map, DesktopPanel.controls],
    [DesktopPanel.rotator, DesktopPanel.radio],
  ];
  final List<List<DesktopPanel>> rows;
  final Map<DesktopPanel, Size> sizes;
  final double? catalogWidth;
  final CatalogSide catalogSide;

  factory DesktopLayout.restore(String? saved, List<String>? legacyOrder) {
    Object? data;
    try {
      data = saved == null ? null : jsonDecode(saved);
    } on FormatException {
      // Fall back to the previous panel order if the saved layout is unreadable.
    }
    final layout = data is Map<String, dynamic> ? data : const {};
    final byName = {for (final panel in DesktopPanel.values) panel.name: panel};
    const oldRows = {
      'satellite': [DesktopPanel.satellite],
      'map': [DesktopPanel.map, DesktopPanel.controls],
      'station': [DesktopPanel.rotator, DesktopPanel.radio],
    };
    final savedRows = layout['rows'];
    final oldOrder = layout['order'] is List
        ? layout['order'] as List
        : legacyOrder;
    final rows = [
      if (savedRows is List)
        for (final row in savedRows.whereType<List>())
          [
            for (final name in row)
              if (byName[name] case final panel?) panel,
          ]
      else
        for (final name in oldOrder ?? const [])
          if (oldRows[name] case final row?) row,
    ];
    final all = rows.expand((row) => row).toList();
    final sizes = <DesktopPanel, Size>{};
    if (layout['sizes'] case final Map values) {
      for (final panel in DesktopPanel.values) {
        final grouped = savedRows == null;
        final key =
            grouped &&
                (panel == DesktopPanel.rotator || panel == DesktopPanel.radio)
            ? 'station'
            : panel.name;
        if (values[key] case [final num width, final num height]
            when width.isFinite &&
                width > 0 &&
                height.isFinite &&
                height > 0 &&
                height <= 1200) {
          final restoredWidth = grouped
              ? switch (panel) {
                  DesktopPanel.rotator || DesktopPanel.radio => (width - 8) / 2,
                  DesktopPanel.map => width.toDouble() - 232,
                  _ => width.toDouble(),
                }
              : width.toDouble();
          sizes[panel] = Size(
            math.max(panel.minimumWidth, restoredWidth),
            math.max(panel.minimumHeight, height.toDouble()),
          );
        }
      }
    }
    final catalogWidth = layout['catalogWidth'];
    return DesktopLayout(
      rows:
          all.length == DesktopPanel.values.length &&
              all.toSet().length == DesktopPanel.values.length
          ? rows.where((row) => row.isNotEmpty).toList()
          : defaultRows,
      sizes: sizes,
      catalogWidth:
          catalogWidth is num && catalogWidth.isFinite && catalogWidth > 0
          ? catalogWidth.toDouble()
          : null,
      catalogSide: layout['catalogSide'] == CatalogSide.right.name
          ? CatalogSide.right
          : CatalogSide.left,
    );
  }

  DesktopLayout copyWith({
    List<List<DesktopPanel>>? rows,
    Map<DesktopPanel, Size>? sizes,
    double? catalogWidth,
    CatalogSide? catalogSide,
  }) => DesktopLayout(
    rows: rows ?? this.rows,
    sizes: sizes ?? this.sizes,
    catalogWidth: catalogWidth ?? this.catalogWidth,
    catalogSide: catalogSide ?? this.catalogSide,
  );

  String encode() => jsonEncode({
    'rows': [
      for (final row in rows) [for (final panel in row) panel.name],
    ],
    'sizes': {
      for (final entry in sizes.entries)
        entry.key.name: [entry.value.width, entry.value.height],
    },
    'catalogWidth': catalogWidth,
    'catalogSide': catalogSide.name,
  });

  DesktopLayout dock(
    DesktopPanel moving,
    DesktopPanel target,
    PanelDockEdge edge,
  ) {
    if (moving == target) return this;
    final next = [
      for (final row in rows) row.where((panel) => panel != moving).toList(),
    ]..removeWhere((row) => row.isEmpty);
    final targetRow = next.indexWhere((row) => row.contains(target));
    if (targetRow == -1) return this;
    if (edge.sideBySide) {
      final row = next[targetRow];
      row.insert(row.indexOf(target) + (edge.before ? 0 : 1), moving);
    } else {
      next.insert(targetRow + (edge.before ? 0 : 1), [moving]);
    }
    return copyWith(rows: next);
  }
}

class DesktopPanelFrame extends StatefulWidget {
  const DesktopPanelFrame({
    super.key,
    required this.panel,
    required this.dragHandle,
    required this.height,
    required this.maximumWidth,
    required this.content,
    required this.onResizePreview,
    required this.onResize,
  });

  final DesktopPanel panel;
  final Widget dragHandle;
  final double? height;
  final double maximumWidth;
  final Widget Function(double?) content;
  final ValueChanged<Size> onResizePreview;
  final ValueChanged<Size?> onResize;

  @override
  State<DesktopPanelFrame> createState() => _DesktopPanelFrameState();
}

class _DesktopPanelFrameState extends State<DesktopPanelFrame> {
  final _body = GlobalKey();
  Size? _draft;
  Size? _startSize;
  int? _pointer;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      widget.dragHandle,
      SizedBox(
        key: _body,
        height: widget.height,
        child: widget.content(widget.height),
      ),
      Align(
        alignment: Alignment.centerRight,
        child: Tooltip(
          message: 'Resize ${widget.panel.label}',
          child: MouseRegion(
            cursor: SystemMouseCursors.resizeDownRight,
            child: RawGestureDetector(
              behavior: HitTestBehavior.opaque,
              // A vertical resize on the grip must win over scrolling.
              gestures: {
                EagerGestureRecognizer:
                    GestureRecognizerFactoryWithHandlers<
                      EagerGestureRecognizer
                    >(
                      () => EagerGestureRecognizer(
                        allowedButtonsFilter: (buttons) =>
                            buttons == kPrimaryButton,
                      ),
                      (_) {},
                    ),
              },
              child: Listener(
                onPointerDown: (event) {
                  if (_pointer != null || event.buttons != kPrimaryButton)
                    return;
                  _pointer = event.pointer;
                  _startSize = _draft = _body.currentContext?.size;
                },
                onPointerMove: (event) {
                  final current = _draft;
                  if (event.pointer != _pointer || current == null) return;
                  final minimum = math.min(
                    widget.panel.minimumWidth,
                    widget.maximumWidth,
                  );
                  final next = Size(
                    (current.width + event.delta.dx)
                        .clamp(minimum, widget.maximumWidth)
                        .toDouble(),
                    (current.height + event.delta.dy)
                        .clamp(widget.panel.minimumHeight, 1200.0)
                        .toDouble(),
                  );
                  _draft = next;
                  widget.onResizePreview(next);
                },
                onPointerUp: (event) {
                  if (event.pointer != _pointer) return;
                  final size = _draft;
                  _finishResize(size == _startSize ? null : size);
                },
                onPointerCancel: (event) {
                  if (event.pointer == _pointer) _finishResize(null);
                },
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 6),
                  child: Icon(Icons.south_east, size: 17),
                ),
              ),
            ),
          ),
        ),
      ),
    ],
  );

  void _finishResize(Size? size) {
    _pointer = null;
    _draft = null;
    _startSize = null;
    widget.onResize(size);
  }
}
