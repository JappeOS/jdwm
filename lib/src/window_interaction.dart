part of 'window_manager.dart';

/// Matches backend requests (which carry a view ID) to hit-tested presses.
class _WindowInteraction {
  final WindowManagerState manager;
  final _pressed = <int, WindowEntry>{};
  int? _pointer;
  WindowEntry? _owner;
  ResizeEdge? _edge;
  Rect? _start;
  Offset _delta = Offset.zero;
  Offset? _origin;

  _WindowInteraction(this.manager);

  void press(WindowEntry entry, PointerDownEvent event) {
    if (manager.windowsVisible && !entry.minimized && !entry.fullscreen) {
      _pressed[event.pointer] = entry;
    }
  }

  void release(PointerEvent event) {
    final pressed = _pressed.remove(event.pointer);
    if (_pointer == event.pointer) {
      _finish(event is PointerCancelEvent, event.position);
    } else if (event is PointerCancelEvent && pressed != null) {
      // A JDWM titlebar drag has no native pointer route.
      manager._geometry.finishMove(pressed, null);
    }
  }

  void begin(WindowEntry entry, ResizeEdge? edge) {
    if (_pointer != null ||
        (edge != null && !entry.allowResize) ||
        !manager.windowsVisible ||
        entry.minimized ||
        entry.fullscreen) {
      return;
    }

    // Native requests do not identify a pointer. An ambiguous press cannot
    // safely start an operation.
    final presses = _pressed.entries.where((p) => identical(p.value, entry));
    if (presses.length != 1) return;

    final pointer = presses.single.key;
    _owner = entry;
    _pointer = pointer;
    _edge = edge;
    _start = entry.windowRect;
    entry.backendInteractiveResizeEdge = edge;
    GestureBinding.instance.pointerRouter.addRoute(pointer, _route);
    manager.requestFocus(entry);
  }

  void cancel([WindowEntry? entry]) {
    _pressed
        .removeWhere((_, owner) => entry == null || identical(entry, owner));
    if (_pointer != null && (entry == null || identical(entry, _owner))) {
      _finish(true, Offset.zero);
    }
  }

  void _route(PointerEvent event) {
    if (event is PointerUpEvent || event is PointerCancelEvent) {
      release(event);
      return;
    }
    if (event is! PointerMoveEvent) return;

    final owner = _owner!;
    if (event.buttons == 0 ||
        (_edge != null && !owner.allowResize) ||
        !manager.windowsVisible ||
        owner.minimized ||
        owner.fullscreen) {
      cancel(owner);
      return;
    }

    final edge = _edge;
    if (edge == null) {
      _origin = manager.moveWindow(owner, event.delta, event.position, _origin);
    } else {
      manager.setClientCursor(_cursorForResizeEdge(edge), event.position);
      _delta += event.delta;
      manager.resizeFromDrag(owner, _start!, _delta, edge);
    }
  }

  void _finish(bool cancelled, Offset position) {
    final owner = _owner!;
    GestureBinding.instance.pointerRouter.removeRoute(_pointer!, _route);
    _pointer = null;
    _owner = null;
    if (_edge != null) {
      manager.finishClientResize(owner, cancel: cancelled);
    } else if (cancelled) {
      manager._geometry.finishMove(owner, null);
    } else {
      manager.finishWindowMove(owner, position);
    }
    owner.backendInteractiveResizeEdge = null;
    _edge = null;
    _origin = null;
    _start = null;
    _delta = Offset.zero;
    manager.endClientCursor();
  }
}

SystemMouseCursor _cursorForResizeEdge(ResizeEdge edge) {
  switch (edge) {
    case ResizeEdge.topLeft:
    case ResizeEdge.bottomRight:
      return SystemMouseCursors.resizeUpLeftDownRight;
    case ResizeEdge.topRight:
    case ResizeEdge.bottomLeft:
      return SystemMouseCursors.resizeUpRightDownLeft;
    case ResizeEdge.left:
    case ResizeEdge.right:
      return SystemMouseCursors.resizeLeftRight;
    case ResizeEdge.top:
    case ResizeEdge.bottom:
      return SystemMouseCursors.resizeUpDown;
  }
}
