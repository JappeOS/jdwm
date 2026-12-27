part of 'window_manager.dart';

/// Session geometry in compositor logical pixels. Entry bounds retain the
/// public floating-client height convention used by the desktop dock.

class _WindowGeometry {
  final PlatformApi? api;
  List<MonitorConfig> monitors = const [];

  final WindowRegistry _registry;
  final _geometryListeners = <WindowEntryId, VoidCallback>{};
  final _queued = <WindowEntryId>{};
  final _pendingPlacementSizes = <WindowEntryId, Size>{};
  final _placed = <WindowEntryId>{};
  final _dispatch = <WindowEntryId, _ResizeDelivery>{};
  final _maximize = <WindowEntryId, ({Size size, Future<void> sent})>{};
  List<MonitorConfig> _placementMonitorConfigs = const [];

  _WindowGeometry(this._registry, this.api);

  void bind(WindowEntry entry) {
    if (entry.backendViewId == null ||
        _geometryListeners.containsKey(entry.id)) {
      return;
    }

    void changed() {
      if (!_queued.add(entry.id)) return;
      scheduleMicrotask(() {
        if (!_queued.remove(entry.id) || _registry.lookup(entry.id) != entry) {
          return;
        }
        publishMaximize(entry);
        syncBackendWindowGeometry(entry);
      });
    }

    _geometryListeners[entry.id] = changed;
    entry.addGeometryListener(changed);
  }

  void remove(WindowEntry entry) {
    final listener = _geometryListeners.remove(entry.id);
    if (listener != null) entry.removeGeometryListener(listener);
    _queued.remove(entry.id);
    _pendingPlacementSizes.remove(entry.id);
    _placed.remove(entry.id);
    _dispatch.remove(entry.id)?.dispose();
    _maximize.remove(entry.id);
  }

  /// Returns true when dropping on the top edge requests maximization.
  bool dockAt(WindowEntry entry, Offset localPosition, MonitorConfig monitor) {
    const thickness = 35.0;
    final usable = monitor.usableBounds;
    if (entry.windowRect.top < usable.top) {
      entry.windowRect =
          entry.windowRect.translate(0, usable.top - entry.windowRect.top);
      syncBackendWindowGeometry(entry);
    }

    final left = localPosition.dx <= thickness;
    final right = localPosition.dx >= usable.width - thickness;
    final top = localPosition.dy <= thickness;
    WindowDock dock;
    if ((top && localPosition.dx <= 50) || (localPosition.dy <= 50 && left)) {
      dock = WindowDock.topLeft;
    } else if ((top && localPosition.dx >= usable.width - 50) ||
        (localPosition.dy <= 50 && right)) {
      dock = WindowDock.topRight;
    } else if (localPosition.dy <= thickness / 2) {
      if (entry.allowResize) return true;
      dock = WindowDock.top;
    } else if (left) {
      dock = WindowDock.left;
    } else if (right) {
      dock = WindowDock.right;
    } else {
      return false;
    }

    if (entry.windowDock == WindowDock.normal && !entry.maximized) {
      entry.restoreRectAfterDock = entry.windowRect;
      entry.restoreMonitorIdAfterDock = entry.monitorId;
    }
    cancelRestore(entry);
    entry.windowDock = dock;
    syncBackendWindowGeometry(entry);
    return false;
  }

  Offset move(WindowEntry entry, Offset delta, Offset globalPosition,
      Offset? previousOrigin) {
    if (entry.backendViewId != null) _markPlaced(entry);

    final leavingMaximized = entry.maximized && previousOrigin == null;
    final docked = entry.fullscreen ||
        leavingMaximized ||
        entry.windowDock != WindowDock.normal;
    final restoreRect = entry.restoreRectAfterMaximize;
    final dockRestoreRect = entry.restoreRectAfterDock;
    if (previousOrigin == null) cancelRestore(entry);
    if (leavingMaximized &&
        restoreRect != null &&
        entry.backendViewId != null) {
      _delivery(entry).restore = _DragRestore(
        entry.windowRect.size,
        _maximize[entry.id]?.size,
      );
    }

    final dragWindowSize = (entry.maximized && restoreRect != null)
        ? restoreRect.size
        : (entry.windowDock != WindowDock.normal && dockRestoreRect != null)
            ? dockRestoreRect.size
            : entry.windowRect.size;

    Rect base;
    if (docked) {
      final dockedRect = targetRectForWindow(entry);
      final relativeX =
          (globalPosition.dx - dockedRect.left) / dockedRect.width;
      final newLeft = globalPosition.dx - (dragWindowSize.width * relativeX);

      base = Rect.fromLTWH(
        newLeft,
        dockedRect.top,
        dragWindowSize.width,
        dragWindowSize.height,
      );
      base = base.translate(delta.dx, delta.dy);
    } else {
      final origin = (previousOrigin ?? entry.windowRect.topLeft) + delta;
      base = origin & dragWindowSize;
    }

    if (entry.maximized) {
      // A client may acknowledge the restore after several drag updates.
      entry.restoreRectAfterMaximize = base;
      entry.restoreMonitorIdAfterMaximize = entry.monitorId;
    }

    if (entry.windowDock != WindowDock.normal) {
      entry.restoreRectAfterDock = null;
      entry.restoreMonitorIdAfterDock = null;
    }
    entry.windowDock = WindowDock.normal;

    entry.windowRect = base;
    if (entry.backendViewId != null) {
      _dispatch[entry.id]?.clearAnchor();
      publishMaximize(entry);
      syncBackendWindowGeometry(entry);
    }
    return base.topLeft;
  }

  // The pointer can be released before the backend clears maximized. Defer
  // edge detection until the floating geometry has actually been restored.
  bool finishMove(WindowEntry entry, Offset? position) {
    final restore = _dispatch[entry.id]?.restore;
    if (restore == null) return true;
    restore.moving = false;
    if (entry.maximized) {
      restore.drop = position;
      return false;
    }

    // Flush the final position if the last buffer invalidated the sent size.
    syncBackendWindowGeometry(entry);
    return true;
  }

  Offset? takeDeferredDrop(WindowEntry entry) {
    final restore = _dispatch[entry.id]?.restore;
    final drop = restore?.drop;
    restore?.drop = null;
    return drop;
  }

  void cancelRestore(WindowEntry entry) {
    _dispatch[entry.id]?.restore = null;
  }

  void observe(
    WindowEntry entry, {
    required Size? previousSize,
    required Size nextSize,
  }) {
    if (nextSize.isEmpty) {
      return;
    }

    final current = entry.windowRect;
    var left = current.left;
    var top = current.top;

    final delivery = _dispatch[entry.id];
    delivery?.observe(nextSize);
    final restore = delivery?.restore;
    if (restore != null) {
      // Movement owns position only. Never feed an intermediate client
      // buffer back as the requested size on the next pointer update.
      if (restore.moving || entry.maximized) return;

      // A superseded configure can land even after a correct buffer and
      // pointer release. Reassert at most once to avoid a configure loop.
      if (nextSize != current.size && restore.isSuperseded(nextSize)) {
        if (!restore.corrected) {
          restore.corrected = true;
          syncBackendWindowGeometry(entry);
        }
        return;
      }
      delivery!.restore = null;
    }

    final edge = delivery?.edge ?? entry.backendInteractiveResizeEdge;
    final anchor = delivery?.anchor;
    if (edge != null && anchor != null) {
      final origin =
          anchor.topLeft + _computeWindowOffset(edge, anchor.size, nextSize);
      left = origin.dx;
      top = origin.dy;
      if (delivery!.ended && delivery.desired?.size == nextSize) {
        delivery.clearAnchor();
      }
    } else if (edge != null && previousSize != null && !previousSize.isEmpty) {
      final offset = _computeWindowOffset(edge, previousSize, nextSize);
      left += offset.dx;
      top += offset.dy;
    }

    final nextRect = Rect.fromLTWH(
      left,
      top,
      nextSize.width,
      nextSize.height,
    );
    if (!_placed.contains(entry.id)) {
      _pendingPlacementSizes[entry.id] = nextSize;
      _placeIfReady(entry);
      if (_placed.contains(entry.id)) return;
    }
    // Keep initial spawn placement constrained to monitor bounds, but
    // do not continuously clamp subsequent backend geometry updates.
    // Continuous clamping breaks cross-monitor interactive resize/move.
    if (!entry.fullscreen) entry.applyObservedRect(nextRect);
  }

  Rect resizeBounds(Rect start, Size minimum, Offset delta, ResizeEdge edge) {
    final change = _computeResizeSizeDelta(edge, delta);
    final size = Size(math.max(minimum.width, start.width + change.dx),
        math.max(minimum.height, start.height + change.dy));
    return (start.topLeft + _computeWindowOffset(edge, start.size, size)) &
        size;
  }

  Offset _computeResizeSizeDelta(ResizeEdge edge, Offset delta) {
    final dx = delta.dx;
    final dy = delta.dy;
    switch (edge) {
      case ResizeEdge.topLeft:
        return Offset(-dx, -dy);
      case ResizeEdge.top:
        return Offset(0, -dy);
      case ResizeEdge.topRight:
        return Offset(dx, -dy);
      case ResizeEdge.right:
        return Offset(dx, 0);
      case ResizeEdge.bottomRight:
        return Offset(dx, dy);
      case ResizeEdge.bottom:
        return Offset(0, dy);
      case ResizeEdge.bottomLeft:
        return Offset(-dx, dy);
      case ResizeEdge.left:
        return Offset(-dx, 0);
    }
  }

  Offset _computeWindowOffset(ResizeEdge edge, Size oldSize, Size newSize) {
    final dx = newSize.width - oldSize.width;
    final dy = newSize.height - oldSize.height;
    switch (edge) {
      case ResizeEdge.topLeft:
        return Offset(-dx, -dy);
      case ResizeEdge.top:
      case ResizeEdge.topRight:
        return Offset(0, -dy);
      case ResizeEdge.left:
      case ResizeEdge.bottomLeft:
        return Offset(-dx, 0);
      case ResizeEdge.right:
      case ResizeEdge.bottomRight:
      case ResizeEdge.bottom:
        return Offset.zero;
    }
  }

  void applyLayout(List<MonitorConfig> next) {
    if (next.isEmpty) cancelResizes();

    monitors = List.unmodifiable(next);
    _reconcileWindowMonitorAssignments(monitors);
    for (final entry in _registry.clients.values) {
      _placeIfReady(entry);
      publishMaximize(entry);
      if (entry.fullscreen ||
          entry.maximized ||
          entry.windowDock != WindowDock.normal) {
        syncBackendWindowGeometry(entry);
      }
    }
  }

  void _placeIfReady(WindowEntry entry) {
    final size = _pendingPlacementSizes[entry.id];
    if (size == null || monitors.isEmpty) return;

    _applyInitialBackendWindowPlacement(entry, size);
    _markPlaced(entry);
    syncBackendWindowGeometry(entry);
  }

  void _markPlaced(WindowEntry entry) {
    _pendingPlacementSizes.remove(entry.id);
    _placed.add(entry.id);
  }

  void publishMaximize(WindowEntry entry) {
    reportWindowCommand('maximize target', entry.id, prepareMaximize(entry));
  }

  Future<void> prepareMaximize(WindowEntry entry) {
    final id = entry.backendViewId;
    final monitor = _monitorForEntry(entry);
    if (id == null || monitor == null || api == null) return Future.value();
    final client = _clientRect(entry, monitor.usableBounds,
        toolbar: entry.chromeMode == WindowChromeMode.decorated);
    final size =
        Size(client.width.roundToDouble(), client.height.roundToDouble());
    final old = _maximize[entry.id];
    if (old?.size == size) return old!.sent;
    late final Future<void> sent;
    sent = api!
        .maximizedWindowSize(size.width.toInt(), size.height.toInt(),
            viewId: id)
        .catchError((Object error, StackTrace stack) {
      if (identical(_maximize[entry.id]?.sent, sent)) {
        _maximize.remove(entry.id);
      }
      Error.throwWithStackTrace(error, stack);
    });
    _maximize[entry.id] = (size: size, sent: sent);
    return sent;
  }

  _ResizeDelivery _delivery(WindowEntry entry) => _dispatch.putIfAbsent(
      entry.id,
      () => _ResizeDelivery(
          (rect) => api!.resizeWindow(
              entry.backendViewId!, rect.width.round(), rect.height.round(),
              x: rect.left, y: rect.top),
          entry.id,
          onResizing: api!.isXwaylandView(entry.backendViewId!)
              ? null
              : (value) =>
                  api!.setWindowResizing(entry.backendViewId!, value)));

  MonitorConfig? _monitorForEntry(WindowEntry entry) {
    final monitors = this.monitors;
    if (monitors.isEmpty) {
      return null;
    }

    final id = entry.monitorId;
    if (id != null) {
      for (final monitor in monitors) {
        if (monitor.id == id) {
          return monitor;
        }
      }
    }
    return _preferredPrimaryMonitor(monitors);
  }

  Rect targetRectForWindow(WindowEntry entry) {
    final monitor = _monitorForEntry(entry);
    if (monitor == null) {
      return entry.windowRect;
    }

    if (entry.fullscreen) return monitor.bounds;
    final usable = monitor.usableBounds;
    if (entry.maximized) {
      return usable;
    }

    if (!entry.allowResize && entry.windowDock != WindowDock.normal) {
      return _fixedDockRect(entry, usable);
    }

    switch (entry.windowDock) {
      case WindowDock.topLeft:
        return Rect.fromLTWH(
            usable.left, usable.top, usable.width / 2, usable.height / 2);
      case WindowDock.top:
        return Rect.fromLTWH(
            usable.left, usable.top, usable.width, usable.height / 2);
      case WindowDock.topRight:
        return Rect.fromLTWH(usable.left + usable.width / 2, usable.top,
            usable.width / 2, usable.height / 2);
      case WindowDock.left:
        return Rect.fromLTWH(
            usable.left, usable.top, usable.width / 2, usable.height);
      case WindowDock.right:
        return Rect.fromLTWH(usable.left + usable.width / 2, usable.top,
            usable.width / 2, usable.height);
      case WindowDock.bottomLeft:
        return Rect.fromLTWH(usable.left, usable.top + usable.height / 2,
            usable.width / 2, usable.height / 2);
      case WindowDock.bottom:
        return Rect.fromLTWH(usable.left, usable.top + usable.height / 2,
            usable.width, usable.height / 2);
      case WindowDock.bottomRight:
        return Rect.fromLTWH(
          usable.left + usable.width / 2,
          usable.top + usable.height / 2,
          usable.width / 2,
          usable.height / 2,
        );
      case WindowDock.normal:
        return Offset(entry.windowRect.left,
                math.max(usable.top, entry.windowRect.top)) &
            _floatingSize(entry);
    }
  }

  Size _floatingSize(WindowEntry entry) {
    final size = entry.windowRect.size;

    // A native client can commit a smaller buffer than our drag minimum.
    if (entry.backendViewId != null && !entry.allowResize) return size;

    return Size(
      math.max(entry.minSize.width, size.width),
      math.max(entry.minSize.height, size.height),
    );
  }

  // Snap only the requested axes. Keep the free axis at the drop position,
  // clamped so the whole frame stays accessible inside the work area.
  Rect _fixedDockRect(WindowEntry entry, Rect usable) {
    final rect = entry.windowRect;

    // Floating backend bounds describe the client, docked bounds the frame.
    final inset = entry.backendViewId != null && entry.usesToolbar
        ? entry.backendContentInsetTop
        : 0.0;

    final size = _floatingSize(entry);
    final width = size.width;
    final height = size.height + inset;
    final left = usable.left;
    final top = usable.top;
    final right = math.max(left, usable.right - width);
    final bottom = math.max(top, usable.bottom - height);
    final x = rect.left.clamp(left, right).toDouble();
    final y = rect.top.clamp(top, bottom).toDouble();
    final origin = switch (entry.windowDock) {
      WindowDock.topLeft => Offset(left, top),
      WindowDock.top => Offset(x, top),
      WindowDock.topRight => Offset(right, top),
      WindowDock.left => Offset(left, y),
      WindowDock.right => Offset(right, y),
      WindowDock.bottomLeft => Offset(left, bottom),
      WindowDock.bottom => Offset(x, bottom),
      WindowDock.bottomRight => Offset(right, bottom),
      WindowDock.normal => rect.topLeft,
    };

    return origin & Size(width, height);
  }

  MonitorConfig _preferredPrimaryMonitor(List<MonitorConfig> monitors) {
    for (final monitor in monitors) {
      if (monitor.isPrimary) {
        return monitor;
      }
    }
    return monitors.first;
  }

  MonitorConfig? _focusedMonitor(List<MonitorConfig> monitors) {
    final focused = _registry.focusedEntry;
    if (focused == null) {
      return null;
    }

    final focusedMonitorId = focused.monitorId;
    if (focusedMonitorId == null) {
      return null;
    }
    for (final monitor in monitors) {
      if (monitor.id == focusedMonitorId) {
        return monitor;
      }
    }
    return null;
  }

  Rect _clampRectToMonitorUsableBounds(MonitorConfig monitor, Rect rect) {
    final usable = monitor.usableBounds;
    if (usable.width <= 0 || usable.height <= 0) {
      return rect;
    }

    final maxLeft = math.max(usable.left, usable.right - rect.width);
    final maxTop = math.max(usable.top, usable.bottom - rect.height);
    final clampedLeft = rect.left.clamp(usable.left, maxLeft).toDouble();
    final clampedTop = rect.top.clamp(usable.top, maxTop).toDouble();
    return Rect.fromLTWH(
      clampedLeft,
      clampedTop,
      rect.width,
      rect.height,
    );
  }

  void _applyInitialBackendWindowPlacement(WindowEntry entry, Size windowSize) {
    var selectedMonitor = entry.monitorId != null
        ? monitors.where((m) => m.id == entry.monitorId).firstOrNull
        : null;
    selectedMonitor ??= _focusedMonitor(monitors);
    selectedMonitor ??= _preferredPrimaryMonitor(monitors);
    entry.monitorId = selectedMonitor.id;

    final usable = selectedMonitor.usableBounds;
    final windowsOnMonitor = _registry.windows
        .where((e) => e.monitorId == selectedMonitor!.id)
        .where((window) => window.id != entry.id)
        .length;

    Rect preferredRect;
    if (windowsOnMonitor == 0) {
      preferredRect = Rect.fromLTWH(
        usable.left + ((usable.width - windowSize.width) / 2),
        usable.top + ((usable.height - windowSize.height) / 2),
        windowSize.width,
        windowSize.height,
      );
    } else {
      const cascadeX = 28.0;
      const cascadeY = 24.0;
      final cascadeStep = (windowsOnMonitor - 1) % 10;
      preferredRect = Rect.fromLTWH(
        usable.left + cascadeX * (cascadeStep + 1),
        usable.top + cascadeY * (cascadeStep + 1),
        windowSize.width,
        windowSize.height,
      );
    }

    entry.windowRect =
        _clampRectToMonitorUsableBounds(selectedMonitor, preferredRect);
  }

  void _reconcileWindowMonitorAssignments(List<MonitorConfig> monitors) {
    if (monitors.isEmpty) {
      return;
    }

    final previous = {
      for (final monitor in _placementMonitorConfigs) monitor.id: monitor
    };
    final current = {for (final monitor in monitors) monitor.id: monitor};
    final fallback = _preferredPrimaryMonitor(monitors);

    ({Rect rect, String id}) relocate(Rect rect, String? id) {
      final old = previous[id];
      final target = current[id] ?? fallback;
      if (id == target.id &&
          (old == null ||
              (old.bounds == target.bounds && old.margin == target.margin))) {
        return (rect: rect, id: id!);
      }

      final delta = target.bounds.topLeft -
          (old?.bounds.topLeft ?? target.bounds.topLeft);
      return (
        rect: _clampRectToMonitorUsableBounds(target, rect.shift(delta)),
        id: target.id
      );
    }

    for (final window in _registry.windows) {
      final oldId = window.monitorId;
      final floating = relocate(window.windowRect, oldId);
      window.monitorId = floating.id;
      if (window.needsInitialPlacement) {
        window.placeShellWindow(current[floating.id]!.usableBounds);
      } else {
        window.windowRect = floating.rect;
      }
      if (window.restoreRectAfterFullscreen case final rect?) {
        window.restoreRectAfterFullscreen = relocate(rect, oldId).rect;
      }
      if (window.restoreRectAfterMaximize case final rect?) {
        final saved =
            relocate(rect, window.restoreMonitorIdAfterMaximize ?? oldId);
        window.restoreRectAfterMaximize = saved.rect;
        window.restoreMonitorIdAfterMaximize = saved.id;
      }
      if (window.restoreRectAfterDock case final rect?) {
        final saved = relocate(rect, window.restoreMonitorIdAfterDock ?? oldId);
        window.restoreRectAfterDock = saved.rect;
        window.restoreMonitorIdAfterDock = saved.id;
      }
    }
    _placementMonitorConfigs = List.of(monitors);
  }

  Rect frameRectForWindow(WindowEntry entry) {
    final target = targetRectForWindow(entry);
    if (entry.backendViewId == null ||
        !entry.usesToolbar ||
        entry.maximized ||
        entry.windowDock != WindowDock.normal) {
      return target;
    }

    return Rect.fromLTWH(target.left, target.top, target.width,
        target.height + entry.backendContentInsetTop);
  }

  Rect _clientRect(WindowEntry entry, Rect frame, {required bool toolbar}) {
    final inset = toolbar ? entry.backendContentInsetTop : 0.0;
    final minHeight = entry.allowResize ? entry.minSize.height : 1.0;
    return Rect.fromLTWH(frame.left, frame.top + inset, frame.width,
        inset == 0 ? frame.height : math.max(minHeight, frame.height - inset));
  }

  void resizeClient(WindowEntry entry, Size size, ResizeEdge edge) {
    _markPlaced(entry);
    final target = _delivery(entry);
    target.restore = null;
    if (target.ended) target.clearAnchor();
    final start = target.anchor ??= entry.windowRect;
    final delta = _computeWindowOffset(edge, start.size, size);
    final inset = entry.usesToolbar ? entry.backendContentInsetTop : 0.0;
    final origin = start.topLeft + delta + Offset(0, inset);
    target.begin(edge);
    target.request(origin & size,
        throttle: api!.isXwaylandView(entry.backendViewId!));
  }

  void finishResize(WindowEntry entry, {required bool cancel}) {
    final target = _dispatch[entry.id];
    if (target?.edge != null) target!.finish(cancel: cancel);
  }

  void cancelResizes() {
    for (final target in _dispatch.values) {
      target.restore = null;
      target.finish(cancel: true);
    }
  }

  void syncBackendWindowGeometry(WindowEntry entry, {bool force = false}) {
    if (entry.backendViewId == null || api == null || monitors.isEmpty) return;

    // A mapped floating client may still be choosing its first buffer size.
    // Monitor and toolbar updates must not configure the placeholder bounds.
    if (!_placed.contains(entry.id) &&
        !entry.maximized &&
        !entry.fullscreen &&
        entry.windowDock == WindowDock.normal) {
      return;
    }

    // While unmaximize is pending the frame still resolves to the monitor.
    // Wait for the state change instead of queuing another maximized resize.
    if (entry.maximized && _dispatch[entry.id]?.restore != null) return;

    final desiredGeometry = _clientRect(entry, frameRectForWindow(entry),
        toolbar: entry.usesToolbar);
    final targetDelivery = _delivery(entry);
    targetDelivery.request(force && targetDelivery.failed != null
        ? targetDelivery.failed!
        : desiredGeometry);
  }
}

/// Tracks client buffers separately from the floating bounds owned by a drag.
/// The actual maximized buffer can differ from the requested monitor size.
class _DragRestore {
  final Size previous;
  final Size? maximized;
  bool moving = true;
  bool corrected = false;
  Offset? drop;

  _DragRestore(this.previous, this.maximized);

  bool isSuperseded(Size size) => size == previous || size == maximized;
}

/// One outstanding channel request per mapping. The successful reply records
/// what was queued, while surface commits determine displayed client bounds.
class _ResizeDelivery {
  final Future<void> Function(Rect) send;
  final WindowEntryId id;
  final Future<void> Function(bool)? onResizing;
  _DragRestore? restore;
  Rect? desired;
  Rect? failed;
  Rect? anchor;
  ResizeEdge? edge;
  bool ended = false;
  Rect? _sent;
  Rect? _pending;
  bool _busy = false;
  bool _disposed = false;
  bool _throttle = false;
  bool _resizing = false;
  final _clock = Stopwatch();
  Timer? _timer;

  _ResizeDelivery(this.send, this.id, {this.onResizing});

  void begin(ResizeEdge edge) {
    this.edge = edge;
    _setResizing(true);
  }

  void request(Rect rect, {bool throttle = false}) {
    desired = Rect.fromLTWH(rect.left.roundToDouble(), rect.top.roundToDouble(),
        rect.width.roundToDouble(), rect.height.roundToDouble());
    failed = null;
    _pending = desired;
    _throttle = throttle;
    _flush();
  }

  void observe(Size committed) {
    if (_sent?.size != committed) _sent = null;
  }

  void finish({required bool cancel}) {
    _timer?.cancel();
    _timer = null;
    _throttle = false;
    ended = true;
    if (cancel) {
      _pending = null;
      clearAnchor();
    } else {
      _flush();
    }
    if (_pending == null) _setResizing(false);
  }

  void clearAnchor() {
    anchor = null;
    edge = null;
    ended = false;
  }

  void dispose() {
    _disposed = true;
    finish(cancel: true);
  }

  void _setResizing(bool value) {
    final notify = onResizing;
    if (notify == null || _resizing == value) return;
    _resizing = value;
    reportWindowCommand('resize state', id, notify(value));
  }

  Future<void> _flush({bool intervalElapsed = false}) async {
    final next = _pending;
    if (_disposed || _busy || next == null) return;
    if (next == _sent) {
      _pending = null;
      return;
    }

    final delay = const Duration(milliseconds: 16) - _clock.elapsed;
    if (_throttle &&
        !intervalElapsed &&
        _clock.isRunning &&
        delay > Duration.zero) {
      _timer ??= Timer(delay, () {
        _timer = null;
        _flush(intervalElapsed: true);
      });
      return;
    }
    _pending = null;
    _busy = true;
    _clock
      ..reset()
      ..start();
    try {
      await send(next);
      _sent = next;
      failed = null;
    } catch (error, stack) {
      failed = next;
      _sent = null;
      if (_pending == next) _pending = null;
      if (!_disposed) {
        FlutterError.reportError(FlutterErrorDetails(
            exception: error,
            stack: stack,
            context: ErrorDescription('resizing window $id')));
      }
    } finally {
      _busy = false;
      if (_pending != null) _flush();
      // A release can arrive while a previous channel call is outstanding.
      // Queue the end only after the last coalesced size has been submitted.
      if ((ended || edge == null) && _pending == null) _setResizing(false);
    }
  }
}
