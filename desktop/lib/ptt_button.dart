import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

class PttButton extends StatefulWidget {
  const PttButton({
    super.key,
    required this.enabled,
    required this.transmitting,
    required this.disabledReason,
    required this.onHold,
    required this.onRelease,
  });

  final bool enabled;
  final bool transmitting;
  final String disabledReason;
  final VoidCallback onHold;
  final VoidCallback onRelease;

  @override
  State<PttButton> createState() => _PttButtonState();
}

class _PttButtonState extends State<PttButton> {
  late final AppLifecycleListener _lifecycle;
  int? _pointer;
  bool _space = false;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onInactive: _release);
  }

  @override
  void didUpdateWidget(covariant PttButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && oldWidget.enabled) _release();
  }

  void _release() {
    if (_pointer == null && !_space) return;
    _pointer = null;
    _space = false;
    widget.onRelease();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      enabled: widget.enabled,
      label: 'Hold push to talk',
      value: widget.transmitting ? 'Transmitting' : null,
      child: Tooltip(
        message: widget.enabled
            ? 'Hold the button or Space to transmit.'
            : widget.disabledReason,
        child: Focus(
          canRequestFocus: widget.enabled,
          onFocusChange: (focused) {
            if (mounted) setState(() => _focused = focused);
            if (!focused) _release();
          },
          onKeyEvent: (node, event) {
            if (event.logicalKey != LogicalKeyboardKey.space)
              return KeyEventResult.ignored;
            if (event is KeyDownEvent &&
                widget.enabled &&
                _pointer == null &&
                !_space) {
              _space = true;
              widget.onHold();
            }
            if (event is KeyUpEvent && _space) _release();
            return KeyEventResult.handled;
          },
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (event) {
              if (!widget.enabled ||
                  _pointer != null ||
                  _space ||
                  event.buttons & kPrimaryButton == 0)
                return;
              _pointer = event.pointer;
              widget.onHold();
            },
            onPointerUp: (event) {
              if (event.pointer == _pointer) _release();
            },
            onPointerCancel: (event) {
              if (event.pointer == _pointer) _release();
            },
            child: Container(
              constraints: const BoxConstraints(minHeight: 48),
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: widget.transmitting
                    ? colors.error
                    : colors.secondaryContainer,
                borderRadius: BorderRadius.circular(28),
                border: Border.all(
                  color: _focused ? colors.primary : colors.outline,
                  width: _focused ? 2 : 1,
                ),
              ),
              child: Align(
                widthFactor: 1,
                heightFactor: 1,
                child: ExcludeSemantics(
                  child: Text(
                    widget.transmitting ? 'Transmitting' : 'Hold PTT',
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: widget.transmitting
                          ? colors.onError
                          : widget.enabled
                          ? colors.onSecondaryContainer
                          : colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
