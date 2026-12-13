import 'dart:math';

import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart' as provider_pkg hide Consumer;
import 'package:shadcn_flutter/shadcn_flutter.dart';
import 'package:jdwm/src/adapters/riverpod/providers/surface_state.dart';
import 'package:jdwm/src/adapters/riverpod/providers/xdg_toplevel_state.dart';
import 'package:jdwm/src/core/models/resize.dart';
import 'package:jdwm/src/adapters/riverpod/providers/managed_surface_rect.dart';
import 'package:jdwm/src/util/rect_overflow_box.dart';
import 'package:jdwm/src/ui/common/window_backdrop.dart';
import 'package:jdwm/src/ui/common/window_occlusion_stack.dart';

import 'window_manager.dart';
import 'window_entry.dart';
import 'window_resize_gesture_detector.dart';

class TitlebarDragCallbacks extends InheritedWidget {
  final void Function(DragDownDetails) onDragStart;
  final void Function(DragUpdateDetails) onDrag;
  final void Function(DragEndDetails) onDragEnd;

  const TitlebarDragCallbacks({
    super.key,
    required this.onDragStart,
    required this.onDrag,
    required this.onDragEnd,
    required super.child,
  });

  static TitlebarDragCallbacks? of(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<TitlebarDragCallbacks>();
  }

  @override
  bool updateShouldNotify(TitlebarDragCallbacks oldWidget) => true;
}

class Window extends StatefulWidget {
  final WindowEntry entry;

  const Window({
    required super.key,
    required this.entry,
  });

  @override
  _WindowState createState() => _WindowState();

  @override
  String toString({DiagnosticLevel minLevel = DiagnosticLevel.info}) =>
      entry.title;
}

class _WindowState extends State<Window> {
  static const double _resizingSpacing = 8;

  final GlobalKey _mainContainerKey = GlobalKey();
  final GlobalKey _toolbarMeasureKey = GlobalKey();
  Offset? _lastDragGlobalPosition;
  Offset? _dragOrigin;
  Rect? _resizeStart;
  Offset _resizeDelta = Offset.zero;
  ResizeEdge? _interactiveResizeRequestedForEdge;
  ProviderSubscription? _backendInteractiveMoveSubscription;
  ProviderSubscription? _backendInteractiveResizeSubscription;
  bool _backendInteractiveMoveActive = false;
  ResizeEdge? _backendInteractiveResizeActiveEdge;
  bool _backendInteractionListenersAttached = false;
  int _currentPointerButtons = 0;
  @override
  void initState() {
    super.initState();
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onGlobalPointerEvent);
  }

  int? get _backendViewId => widget.entry.backendViewId;

  ProviderContainer? _backendContainer(BuildContext context) {
    if (_backendViewId == null) {
      return null;
    }
    try {
      return ProviderScope.containerOf(context, listen: false);
    } catch (_) {
      return null;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _attachBackendInteractionListenersIfNeeded();
  }

  @override
  void dispose() {
    GestureBinding.instance.pointerRouter
        .removeGlobalRoute(_onGlobalPointerEvent);
    _backendInteractiveMoveSubscription?.close();
    _backendInteractiveResizeSubscription?.close();
    super.dispose();
  }

  void _scheduleToolbarMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      final box =
          _toolbarMeasureKey.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) {
        return;
      }
      final height = box.size.height;
      if (!height.isFinite) {
        return;
      }
      final entry = widget.entry;
      if (entry.usesToolbar &&
          (height - entry.backendContentInsetTop).abs() >= 0.5) {
        entry.backendContentInsetTop = height;
      }
    });
  }

  void _attachBackendInteractionListenersIfNeeded() {
    if (_backendInteractionListenersAttached) {
      return;
    }
    final viewId = _backendViewId;
    if (viewId == null) {
      return;
    }
    final container = _backendContainer(context);
    if (container == null) {
      return;
    }
    _backendInteractiveMoveSubscription = container.listen(
      xdgToplevelStatesProvider(viewId)
          .select((v) => v.interactiveMoveRequested),
      (_, __) {
        if (widget.entry.fullscreen || _currentPointerButtons == 0) {
          _backendInteractiveMoveActive = false;
          return;
        }
        WindowManager.of(context)?.requestFocus(widget.entry);
        _backendInteractiveMoveActive = true;
        _backendInteractiveResizeActiveEdge = null;
        widget.entry.backendInteractiveResizeEdge = null;
      },
    );
    _backendInteractiveResizeSubscription = container.listen(
      xdgToplevelStatesProvider(viewId)
          .select((v) => v.interactiveResizeRequested),
      (_, next) {
        if (widget.entry.fullscreen || _currentPointerButtons == 0) {
          _backendInteractiveResizeActiveEdge = null;
          widget.entry.backendInteractiveResizeEdge = null;
          return;
        }
        _backendInteractiveResizeActiveEdge = next.edge;
        widget.entry.backendInteractiveResizeEdge = next.edge;
        _resizeStart = widget.entry.windowRect;
        _resizeDelta = Offset.zero;
        _backendInteractiveMoveActive = false;
      },
    );
    _backendInteractionListenersAttached = true;
  }

  void _onGlobalPointerEvent(PointerEvent event) {
    if (_backendViewId == null) {
      return;
    }
    _currentPointerButtons = event.buttons;
    if (widget.entry.fullscreen ||
        !(WindowManager.of(context)?.windowsVisible ?? true)) {
      if (_backendInteractiveMoveActive ||
          _backendInteractiveResizeActiveEdge != null) {
        WindowManager.of(context)?.endClientCursor();
      }
      _backendInteractiveMoveActive = false;
      _backendInteractiveResizeActiveEdge = null;
      widget.entry.backendInteractiveResizeEdge = null;
      _resizeStart = null;
      _resizeDelta = Offset.zero;
      WindowManager.of(context)?.finishClientResize(widget.entry, cancel: true);
      _dragOrigin = null;
      return;
    }
    if (event is PointerDownEvent) {
      final manager = WindowManager.of(context);
      final windowRect =
          manager?.frameRectForWindow(widget.entry) ?? widget.entry.windowRect;
      if (!windowRect.contains(event.position)) {
        _backendInteractiveMoveActive = false;
        _backendInteractiveResizeActiveEdge = null;
        widget.entry.backendInteractiveResizeEdge = null;
        _resizeStart = null;
        _resizeDelta = Offset.zero;
        WindowManager.of(context)
            ?.finishClientResize(widget.entry, cancel: true);
        _dragOrigin = null;
        manager?.endClientCursor();
      }
    }
    if (event is PointerMoveEvent) {
      _lastDragGlobalPosition = event.position;
      if (_backendInteractiveMoveActive) {
        if (event.buttons == 0) {
          _backendInteractiveMoveActive = false;
          WindowManager.of(context)?.endClientCursor();
          return;
        }
        _applyWindowDrag(event.delta, event.position);
        return;
      }
      final edge = _backendInteractiveResizeActiveEdge;
      if (edge != null) {
        if (event.buttons == 0) {
          _backendInteractiveResizeActiveEdge = null;
          widget.entry.backendInteractiveResizeEdge = null;
          WindowManager.of(context)
              ?.finishClientResize(widget.entry, cancel: true);
          WindowManager.of(context)?.endClientCursor();
          return;
        }
        final manager = WindowManager.of(context);
        manager?.setClientCursor(
          _cursorForResizeEdge(edge),
          event.position,
        );
        _resizeDelta += event.delta;
        manager?.resizeFromDrag(widget.entry,
            _resizeStart ?? widget.entry.windowRect, _resizeDelta, edge);
      }
      return;
    }

    if (event is PointerUpEvent || event is PointerCancelEvent) {
      _currentPointerButtons = 0;
      final wasMoveActive = _backendInteractiveMoveActive;
      final manager = WindowManager.of(context);
      if (wasMoveActive && _lastDragGlobalPosition != null) {
        _finalizeWindowDrag(_lastDragGlobalPosition!);
      }
      _backendInteractiveMoveActive = false;
      _backendInteractiveResizeActiveEdge = null;
      widget.entry.backendInteractiveResizeEdge = null;
      _resizeStart = null;
      _resizeDelta = Offset.zero;
      WindowManager.of(context)?.finishClientResize(widget.entry,
          cancel: event is PointerCancelEvent);
      _dragOrigin = null;
      manager?.endClientCursor();
    }
  }

  void _requestBackendInteractiveResize(BuildContext context, ResizeEdge edge) {
    final viewId = _backendViewId;
    if (viewId == null) {
      return;
    }
    if (_interactiveResizeRequestedForEdge == edge) {
      return;
    }
    final container = _backendContainer(context);
    if (container == null) {
      return;
    }
    _interactiveResizeRequestedForEdge = edge;
    container
        .read(xdgToplevelStatesProvider(viewId).notifier)
        .requestInteractiveResize(edge);
  }

  Widget _buildBackendViewportContent(WindowEntry entry) {
    final viewId = _backendViewId;
    if (viewId == null) {
      return entry.content;
    }

    return Consumer(
      child: entry.content,
      builder: (BuildContext context, WidgetRef ref, Widget? child) {
        final rect = ref.watch(managedSurfaceRectProvider(viewId));
        if (rect.size.isEmpty ||
            !rect.left.isFinite ||
            !rect.top.isFinite ||
            !rect.width.isFinite ||
            !rect.height.isFinite) {
          return child!;
        }
        return RectOverflowBox(
          rect: rect,
          child: child!,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    _attachBackendInteractionListenersIfNeeded();
    return provider_pkg.ChangeNotifierProvider<WindowEntry>.value(
      value: widget.entry,
      builder: (context, child) {
        final entry = provider_pkg.Provider.of<WindowEntry>(context);

        if (entry.minimized) return const SizedBox.shrink();

        final manager = WindowManager.of(context);
        final windowRect =
            manager?.targetRectForWindow(entry) ?? entry.windowRect;
        final docked = entry.fullscreen ||
            entry.maximized ||
            entry.windowDock != WindowDock.normal;
        final isDecorated = entry.usesToolbar;
        final isBackendWindow = entry.backendViewId != null;
        final isBackendDecorated = isBackendWindow && isDecorated;
        final showResizeHandles =
            !docked && entry.allowResize && (isDecorated || isBackendWindow);

        final alignedWindowRect = _alignRect(windowRect);
        final body = Listener(
          onPointerDown: (_) {
            final manager = WindowManager.of(context);
            manager?.requestFocus(entry);
            setState(() {});
          },
          child: ListenableBuilder(
            listenable: manager?.activeWindowId ?? entry,
            builder: (_, child) => _buildContainer(
              hasBorder: !docked,
              isFocused: manager?.activeWindowId.value == entry.id,
              child: child!,
            ),
            child: Column(
              children: [
                Visibility(
                  visible: entry.usesToolbar,
                  child: KeyedSubtree(
                    key: _toolbarMeasureKey,
                    child: TitlebarDragCallbacks(
                      onDragStart: _onTitlebarDragStart,
                      onDrag: _onTitlebarDrag,
                      onDragEnd: _onTitlebarDragEnd,
                      child: entry.toolbar ?? const SizedBox.shrink(),
                    ),
                  ),
                ),
                if (isBackendDecorated)
                  RepaintBoundary(
                    key: entry.repaintBoundaryKey,
                    child: ClipRect(
                      child: _buildBackendViewportContent(entry),
                    ),
                  )
                else
                  Expanded(
                    child: RepaintBoundary(
                      key: entry.repaintBoundaryKey,
                      child: isDecorated
                          ? ClipRect(
                              child: _buildBackendViewportContent(entry),
                            )
                          : _buildBackendViewportContent(entry),
                    ),
                  ),
              ],
            ),
          ),
        );
        final windowContentChild = isBackendWindow
            ? body
            : Focus(
                focusNode: manager?.localFocusNode(entry.id),
                child: body,
              );
        if (isBackendDecorated && entry.usesToolbar) {
          _scheduleToolbarMeasure();
        }

        final resizeHandles = Visibility(
          visible: showResizeHandles,
          child: WindowResizeGestureDetector(
            borderThickness: _resizingSpacing,
            listeners: _resizeListeners,
            dragWithCursor: _onResizePanWithCursor,
            onPanStart: (_) {
              manager?.requestFocus(entry);
            },
            onPanEnd: (details) {
              if (isBackendWindow) {
                manager?.finishClientResize(entry, cancel: false);
              }
              _interactiveResizeRequestedForEdge = null;
              _backendInteractiveResizeActiveEdge = null;
              entry.backendInteractiveResizeEdge = null;
              _resizeStart = null;
              _resizeDelta = Offset.zero;
              manager?.endClientCursor();
              _updateMonitorFromRect(entry, manager);
            },
          ),
        );

        final contentPositioned = isBackendDecorated
            ? Positioned(
                left: alignedWindowRect.left,
                top: alignedWindowRect.top,
                child: SizedBox(
                  width: alignedWindowRect.width,
                  child: windowContentChild,
                ),
              )
            : Positioned.fromRect(
                rect: alignedWindowRect,
                child: windowContentChild,
              );
        final handleBaseRect =
            manager?.frameRectForWindow(entry) ?? alignedWindowRect;
        final handleRect = handleBaseRect.inflate(_resizingSpacing);

        return Positioned.fill(
          child: WindowPaintBoundary(
              child: Stack(
            clipBehavior: Clip.none,
            children: [
              contentPositioned,
              Positioned.fromRect(
                rect: handleRect,
                child: resizeHandles,
              ),
            ],
          )),
        );
      },
    );
  }

  Rect _alignRect(Rect rect) {
    final left = rect.left.isFinite ? rect.left : 0;
    final top = rect.top.isFinite ? rect.top : 0;
    final width = rect.width.isFinite ? max(1.0, rect.width) : 1.0;
    final height = rect.height.isFinite ? max(1.0, rect.height) : 1.0;
    return Rect.fromLTWH(
      left.roundToDouble(),
      top.roundToDouble(),
      width.roundToDouble(),
      height.roundToDouble(),
    );
  }

  Widget _buildContainer({
    bool hasBorder = false,
    bool isFocused = false,
    required Widget child,
  }) {
    if (widget.entry.fullscreen) return ClipRect(child: child);

    // SSD windows always use the same container type, avoiding gesture breaks
    // when toggling docked/maximized states.
    final theme = Theme.of(context);
    final container = DualBorderOutlinedContainer(
      key: _mainContainerKey,
      hasBorder: hasBorder,
      borderRadius: hasBorder ? theme.borderRadiusLg : BorderRadius.zero,
      surfaceBlur: 0,
      surfaceOpacity: 0,
      boxShadow: hasBorder && isFocused
          ? [
              BoxShadow(
                color: Colors.black.withAlpha(75),
                blurRadius: 20,
                spreadRadius: 3,
                offset: const Offset(0, 10),
              ),
            ]
          : null,
      clipBehavior: Clip.antiAlias,
      child: child,
    );

    final radius = subtractByBorder(
      hasBorder ? theme.borderRadiusLg : BorderRadius.zero,
      theme.scaling,
    );

    // Keep this wrapper stable across decoration, focus and opacity changes.
    Widget backdrop(Widget child, Rect opaque) => WindowBackdrop(
          sigma: theme.surfaceBlur ?? 0,
          radius: radius,
          contentKey: widget.entry.repaintBoundaryKey,
          opaqueRect: opaque,
          child: child,
        );

    final viewId = _backendViewId;
    if (viewId == null) {
      return backdrop(container, Rect.zero);
    }

    return Consumer(
      child: container,
      builder: (context, ref, child) {
        final viewport = ref.watch(managedSurfaceRectProvider(viewId));
        final surfaceOpaque = ref.watch(
          surfaceStatesProvider(viewId).select((state) => state.opaqueRect),
        );
        final opaque =
            surfaceOpaque.intersect(viewport).shift(-viewport.topLeft);
        return backdrop(child!, opaque);
      },
    );
  }

  void _onTitlebarDragStart(DragDownDetails details) {
    _dragOrigin = null;
    final manager = WindowManager.of(context);
    manager?.requestFocus(widget.entry);
    if (_backendViewId != null) {
      // Headerbar drags should move backend windows immediately, independent
      // of backend-initiated interactive-move request signals.
      _backendInteractiveMoveActive = false;
      _backendInteractiveResizeActiveEdge = null;
      widget.entry.backendInteractiveResizeEdge = null;
    }
  }

  void _onTitlebarDrag(DragUpdateDetails details) {
    if (widget.entry.fullscreen) return;
    _lastDragGlobalPosition = details.globalPosition;
    _applyWindowDrag(details.delta, details.globalPosition);
  }

  void _applyWindowDrag(Offset delta, Offset globalPosition) {
    _dragOrigin = WindowManager.of(context)
        ?.moveWindow(widget.entry, delta, globalPosition, _dragOrigin);
  }

  void _onTitlebarDragEnd(DragEndDetails details) {
    _dragOrigin = null;
    final pos = _lastDragGlobalPosition;
    if (pos == null) {
      return;
    }
    _finalizeWindowDrag(pos);
  }

  void _finalizeWindowDrag(Offset globalPosition) {
    WindowManager.of(context)?.finishWindowMove(widget.entry, globalPosition);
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

  Map<Alignment, GestureDragUpdateCallback> get _resizeListeners => {
        Alignment.topLeft: (details) =>
            _onResizePanUpdate(details, top: true, left: true),
        Alignment.topCenter: (details) =>
            _onResizePanUpdate(details, top: true),
        Alignment.topRight: (details) =>
            _onResizePanUpdate(details, top: true, right: true),
        Alignment.centerLeft: (details) =>
            _onResizePanUpdate(details, left: true),
        Alignment.centerRight: (details) =>
            _onResizePanUpdate(details, right: true),
        Alignment.bottomLeft: (details) =>
            _onResizePanUpdate(details, bottom: true, left: true),
        Alignment.bottomCenter: (details) =>
            _onResizePanUpdate(details, bottom: true),
        Alignment.bottomRight: (details) =>
            _onResizePanUpdate(details, bottom: true, right: true),
      };

  void _onResizePanUpdate(
    DragUpdateDetails details, {
    bool left = false,
    bool top = false,
    bool right = false,
    bool bottom = false,
  }) {
    final edge = _edgeFromSides(
      left: left,
      top: top,
      right: right,
      bottom: bottom,
    );
    if (edge != null) {
      _requestBackendInteractiveResize(context, edge);
    }

    if (widget.entry.backendViewId != null) {
      return;
    }

    if (edge == null) return;
    _resizeStart ??= widget.entry.windowRect;
    _resizeDelta += details.delta;
    WindowManager.of(context)
        ?.resizeFromDrag(widget.entry, _resizeStart!, _resizeDelta, edge);
  }

  ResizeEdge? _edgeFromSides({
    required bool left,
    required bool top,
    required bool right,
    required bool bottom,
  }) {
    if (top && left) return ResizeEdge.topLeft;
    if (top && right) return ResizeEdge.topRight;
    if (bottom && left) return ResizeEdge.bottomLeft;
    if (bottom && right) return ResizeEdge.bottomRight;
    if (top) return ResizeEdge.top;
    if (bottom) return ResizeEdge.bottom;
    if (left) return ResizeEdge.left;
    if (right) return ResizeEdge.right;
    return null;
  }

  void _onResizePanWithCursor(
    SystemMouseCursor cursor,
    DragUpdateDetails details,
  ) {
    final manager = WindowManager.of(context);
    manager?.setClientCursor(cursor, details.globalPosition);
  }

  void _updateMonitorFromRect(WindowEntry entry, WindowManagerState? manager) {
    if (manager == null) return;
    final centre = entry.windowRect.center;
    final monitor = manager.getMonitorAtPosition(centre);
    if (monitor != null && monitor.id != entry.monitorId) {
      entry.monitorId = monitor.id;
    }
  }
}
