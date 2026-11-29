import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// Keeps window state alive while disabling painting, semantics and input.
/// Cancelling existing routes is necessary: IgnorePointer alone only prevents
/// new hit tests, and does not stop an already pressed pointer or touch.
class WindowLayer extends StatefulWidget {
  final bool visible;
  final bool inputEnabled;
  final Widget child;

  const WindowLayer({super.key,
    required this.visible,
    this.inputEnabled = true,
    required this.child,
  });

  @override
  State<WindowLayer> createState() => _WindowLayerState();
}

class _WindowLayerState extends State<WindowLayer> {
  final _pointers = <int>{};

  @override
  void didUpdateWidget(WindowLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible &&
        oldWidget.inputEnabled &&
        (!widget.visible || !widget.inputEnabled)) {
      for (final pointer in _pointers) {
        GestureBinding.instance.cancelPointer(pointer);
      }
      _pointers.clear();
    }
  }

  @override
  Widget build(BuildContext context) => ExcludeFocus(
    excluding: !widget.visible || !widget.inputEnabled,
    child: TickerMode(
      enabled: widget.visible,
      child: Offstage(
        offstage: !widget.visible,
        child: IgnorePointer(
          ignoring: !widget.inputEnabled,
          child: Listener(
            onPointerDown: (event) => _pointers.add(event.pointer),
            onPointerUp: (event) => _pointers.remove(event.pointer),
            onPointerCancel: (event) => _pointers.remove(event.pointer),
            child: widget.child,
          ),
        ),
      ),
    ),
  );
}
