part of 'window_manager.dart';

/// Shell-facing projections scoped to one mounted manager.
class _WindowInventory {
  final WindowManagerState manager;
  final order = ValueNotifier<List<int>>(const []);
  final fullscreenMonitor = ValueNotifier<String?>(null);
  final summaries = <int, ValueNotifier<ManagedWindowInfo>>{};
  WindowEntry? _focused;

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
    _focused?.removeGeometryListener(_updateMonitor);
    final oldId = _focused?.backendViewId;
    _focused = entry;
    entry?.addGeometryListener(_updateMonitor);
    if (oldId != null) update(oldId);
    final id = entry?.backendViewId;
    if (id != null) update(id);
    _updateMonitor();
  }

  void dispose() {
    _focused?.removeGeometryListener(_updateMonitor);
    order.dispose();
    fullscreenMonitor.dispose();
    for (final summary in summaries.values) {
      summary.dispose();
    }
  }

  void _updateMonitor() {
    final entry = _focused;
    fullscreenMonitor.value = entry != null &&
            entry.backendViewId != null &&
            entry.fullscreen &&
            !entry.minimized &&
            manager.windowsVisible
        ? entry.monitorId
        : null;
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
      focused: manager._activeView == id,
    );
  }
}
