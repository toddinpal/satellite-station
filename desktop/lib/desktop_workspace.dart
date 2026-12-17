import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'desktop_panel.dart';

class DesktopWorkspace extends StatefulWidget {
  const DesktopWorkspace({
    super.key,
    required this.layout,
    required this.panels,
    required this.onLayoutChanged,
    required this.scrollController,
  });

  final DesktopLayout layout;
  final Map<DesktopPanel, Widget Function(double?)> panels;
  final ValueChanged<DesktopLayout> onLayoutChanged;
  final ScrollController scrollController;

  @override
  State<DesktopWorkspace> createState() => _DesktopWorkspaceState();
}

class _DesktopWorkspaceState extends State<DesktopWorkspace> {
  static const _gap = 8.0;
  final _panelKeys = {
    for (final panel in DesktopPanel.values) panel: GlobalKey(),
  };
  ({DesktopPanel panel, Size size})? _resize;
  EdgeDraggingAutoScroller? _autoScroll;

  @override
  void dispose() {
    _autoScroll?.stopAutoScroll();
    super.dispose();
  }

  List<List<DesktopPanel>> _fitRows(double width) {
    final fitted = <List<DesktopPanel>>[];
    for (final row in widget.layout.rows) {
      var current = <DesktopPanel>[];
      var occupied = 0.0;
      for (final panel in row.where(widget.panels.containsKey)) {
        if (current.isNotEmpty &&
            occupied + _gap + panel.minimumWidth > width) {
          fitted.add(current);
          current = [];
          occupied = 0;
        }
        occupied += current.isEmpty
            ? panel.minimumWidth
            : _gap + panel.minimumWidth;
        current.add(panel);
      }
      if (current.isNotEmpty) fitted.add(current);
    }
    return fitted;
  }

  Size? _preferredSize(DesktopPanel panel) =>
      _resize?.panel == panel ? _resize?.size : widget.layout.sizes[panel];

  Map<DesktopPanel, double> _widths(List<DesktopPanel> row, double width) {
    final available = width - (row.length - 1) * _gap;
    final minimums = {
      for (final panel in row) panel: math.min(panel.minimumWidth, available),
    };
    final desired = {
      for (final panel in row)
        panel: _preferredSize(panel)?.width ?? panel.defaultWidth,
    };
    final extra = {
      for (final panel in row)
        if (desired[panel] case final wanted?)
          panel: math.max(0.0, wanted - minimums[panel]!),
    };
    final space = math.max(
      0.0,
      available - minimums.values.reduce((a, b) => a + b),
    );
    final requested = extra.values.fold(0.0, (total, value) => total + value);
    final scale = requested > space ? space / requested : 1.0;
    final flexible = row.length - extra.length;
    final share = flexible == 0
        ? 0.0
        : math.max(0.0, space - requested) / flexible;
    return {
      for (final panel in row)
        panel:
            minimums[panel]! +
            (extra.containsKey(panel) ? extra[panel]! * scale : share),
    };
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final rows = _fitRows(constraints.maxWidth);
      return SingleChildScrollView(
        key: const PageStorageKey('desktop-dashboard'),
        controller: widget.scrollController,
        child: Builder(
          builder: (context) {
            final scrollable = Scrollable.of(context);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: _gap,
              children: [
                for (final row in rows)
                  _row(row, rows, constraints.maxWidth, scrollable),
              ],
            );
          },
        ),
      );
    },
  );

  Widget _row(
    List<DesktopPanel> row,
    List<List<DesktopPanel>> rows,
    double width,
    ScrollableState scrollable,
  ) {
    final widths = _widths(row, width);
    final minimum = row.fold(0.0, (sum, panel) => sum + panel.minimumWidth);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: _gap,
      children: [
        for (final panel in row)
          SizedBox(
            width: widths[panel],
            child: _DockTarget(
              key: _panelKeys[panel],
              panel: panel,
              onDock: (moving, edge) {
                widget.onLayoutChanged(
                  widget.layout.copyWith(rows: rows).dock(moving, panel, edge),
                );
              },
              child: DesktopPanelFrame(
                panel: panel,
                dragHandle: _grip(panel, scrollable),
                height: _preferredSize(panel)?.height,
                maximumWidth:
                    width -
                    (row.length - 1) * _gap -
                    (minimum - panel.minimumWidth),
                content: widget.panels[panel]!,
                onResizePreview: (size) =>
                    setState(() => _resize = (panel: panel, size: size)),
                onResize: (size) {
                  setState(() => _resize = null);
                  if (size != null) {
                    widget.onLayoutChanged(
                      widget.layout.copyWith(
                        sizes: {...widget.layout.sizes, panel: size},
                      ),
                    );
                  }
                },
              ),
            ),
          ),
      ],
    );
  }

  Widget _grip(DesktopPanel panel, ScrollableState scrollable) => Tooltip(
    message: 'Drag ${panel.label}',
    child: Draggable<DesktopPanel>(
      data: panel,
      maxSimultaneousDrags: 1,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      onDragStarted: () =>
          _autoScroll = EdgeDraggingAutoScroller(scrollable, velocityScalar: 8),
      onDragUpdate: (details) => _autoScroll?.startAutoScrollIfNecessary(
        Rect.fromCenter(center: details.globalPosition, width: 1, height: 56),
      ),
      onDragEnd: (_) {
        _autoScroll?.stopAutoScroll();
        _autoScroll = null;
      },
      feedback: Material(
        elevation: 5,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Text(panel.label),
        ),
      ),
      child: MouseRegion(
        cursor: SystemMouseCursors.grab,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Semantics(
              header: true,
              child: Text(
                panel.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelMedium,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _DockTarget extends StatefulWidget {
  const _DockTarget({
    super.key,
    required this.panel,
    required this.onDock,
    required this.child,
  });

  final DesktopPanel panel;
  final void Function(DesktopPanel, PanelDockEdge) onDock;
  final Widget child;

  @override
  State<_DockTarget> createState() => _DockTargetState();
}

class _DockTargetState extends State<_DockTarget> {
  PanelDockEdge? _edge;

  PanelDockEdge _edgeAt(Offset globalPosition) {
    final box = context.findRenderObject()! as RenderBox;
    final local = box.globalToLocal(globalPosition);
    final verticalZone = (box.size.height * .22).clamp(12.0, 48.0);
    if (local.dy <= verticalZone) return PanelDockEdge.top;
    if (local.dy >= box.size.height - verticalZone) return PanelDockEdge.bottom;
    return local.dx < box.size.width / 2
        ? PanelDockEdge.left
        : PanelDockEdge.right;
  }

  @override
  Widget build(BuildContext context) => DragTarget<DesktopPanel>(
    onWillAcceptWithDetails: (details) => details.data != widget.panel,
    onMove: (details) {
      if (details.data == widget.panel) return;
      final edge = _edgeAt(details.offset);
      if (_edge != edge) setState(() => _edge = edge);
    },
    onLeave: (_) {
      if (_edge != null) setState(() => _edge = null);
    },
    onAcceptWithDetails: (details) {
      final edge = _edgeAt(details.offset);
      setState(() => _edge = null);
      widget.onDock(details.data, edge);
    },
    builder: (context, candidates, rejected) {
      final edge = _edge;
      return Stack(
        children: [
          widget.child,
          if (edge != null && candidates.isNotEmpty)
            Positioned.fill(
              child: IgnorePointer(
                child: Align(
                  alignment: switch (edge) {
                    PanelDockEdge.left => Alignment.centerLeft,
                    PanelDockEdge.right => Alignment.centerRight,
                    PanelDockEdge.top => Alignment.topCenter,
                    PanelDockEdge.bottom => Alignment.bottomCenter,
                  },
                  child: Container(
                    width: edge.sideBySide ? 4 : double.infinity,
                    height: edge.sideBySide ? double.infinity : 4,
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.primary,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );
}
