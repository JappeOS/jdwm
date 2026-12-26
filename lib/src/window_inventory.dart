part of 'window_manager.dart';

/// Shell-facing projections scoped to one mounted manager.
class _WindowInventory {
  final WindowManagerState manager;
  final order = ValueNotifier<List<int>>(const []);
  final fullscreenMonitor = ValueNotifier<String?>(null);
  final summaries = <int, ValueNotifier<ManagedWindowInfo>>{};
  WindowEntry? _focused;
  String? _output;
  bool _queued = false;
  bool _republish = false;
  bool _disposed = false;

  _WindowInventory(this.manager);

  void syncOrder() {
    final ids = manager._registry.entriesByFocus
        .map((entry) => entry.backendViewId)
        .whereType<int>()
        .toList();
    if (listEquals(ids, order.value)) return;

    for (final id in ids) {
      summaries.putIfAbsent(id, () => ValueNotifier(_read(id)));
    }
    order.value = List.unmodifiable(ids);
    for (final id in summaries.keys.toList()) {
      if (!manager._registry.clients.containsKey(id)) {
        summaries.remove(id)!.dispose();
      }
    }
  }

  void update(int id) {
    final summary = summaries[id];
    if (summary != null) summary.value = _read(id);
    if (_focused?.backendViewId == id) _updateMonitor();
  }

  void focus(WindowEntry? entry) {
    _focused?.removeListener(_updateMonitor);
    final oldId = _focused?.backendViewId;
    _focused = entry;
    entry?.addListener(_updateMonitor);
    if (oldId != null) update(oldId);
    final id = entry?.backendViewId;
    if (id != null) update(id);
    _updateMonitor();
  }

  void layoutChanged() {
    _republish = true;
    _updateMonitor();
  }

  void dispose() {
    _disposed = true;
    _focused?.removeListener(_updateMonitor);
    order.dispose();
    fullscreenMonitor.dispose();
    for (final summary in summaries.values) {
      summary.dispose();
    }
  }

  void _updateMonitor() {
    if (!_queued && manager._backendContainer != null) {
      _queued = true;
      scheduleMicrotask(_publishOutput);
    }

    final entry = _focused;
    fullscreenMonitor.value = entry != null &&
            entry.backendViewId != null &&
            entry.fullscreen &&
            !entry.minimized &&
            manager.windowsVisible
        ? entry.monitorId
        : null;
  }

  Future<void> _publishOutput() async {
    _queued = false;
    if (_disposed) return;

    final entry = _focused;
    final output = entry == null || entry.minimized || !manager.windowsVisible
        ? null
        : _mostVisibleOutput(manager.frameRectForWindow(entry));
    if (output == _output && (!_republish || output == null)) return;

    _republish = false;
    _output = output;
    try {
      await manager._backendApi.setFocusedOutput(output);
    } catch (error, stack) {
      if (_disposed) return;
      _republish = true;
      FlutterError.reportError(FlutterErrorDetails(
          exception: error,
          stack: stack,
          context: ErrorDescription('reporting the focused output')));
    }
  }

  String? _mostVisibleOutput(Rect frame) {
    String? best;
    double largest = 0;
    double current = 0;
    double total = 0;
    for (final monitor in manager._effectiveMonitors) {
      final overlap = frame.intersect(monitor.bounds);
      if (overlap.isEmpty) continue;

      final area = overlap.width * overlap.height;
      total += area;
      if (monitor.id == _output) current = area;
      if (area > largest) {
        best = monitor.id;
        largest = area;
      }
    }

    // Keep a straddling window on one clock through small boundary movements.
    return current > 0 && largest - current <= total * .05 ? _output : best;
  }

  ManagedWindowInfo _read(int id) {
    final container = manager._backendContainer!;
    final state = container.read(xdgToplevelStatesProvider(id));
    return ManagedWindowInfo(
      viewId: id,
      protocol: manager._backendApi.isXwaylandView(id)
          ? ManagedWindowProtocol.xwayland
          : ManagedWindowProtocol.xdg,
      metadata: container.read(windowMetadataProvider)[id] ??
          const ClientWindowMetadata(),
      title: state.title,
      appId: state.appId,
      visible: state.visible,
      maximized: state.maximized,
      fullscreen: state.fullscreen,
      allowResize: state.allowResize,
      focused: manager._activeView == id,
    );
  }
}
