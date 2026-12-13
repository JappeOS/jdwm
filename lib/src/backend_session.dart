part of 'window_manager.dart';

/// Owns the client inventory and channel for the lifetime of a Flutter engine.
class JdwmBackendSession {
  static JdwmBackendSession? _shared;
  final _container = ProviderContainer();
  final _registry = WindowRegistry();
  late final _geometry =
      _WindowGeometry(_registry, _container.read(platformApiProvider.notifier));
  final _pendingClose = <WindowEntryId, Future<void>>{};
  WindowManagerState? _manager;
  bool _started = false;
  bool _disposed = false;

  JdwmBackendSession() {
    final api = _container.read(platformApiProvider.notifier);
    try {
      api.init();
    } catch (_) {
      _container.dispose();
      rethrow;
    }
    _container.listen(mappedWindowListProvider, (previous, next) {
      final before = previous?.toSet() ?? <int>{};
      final after = next.toSet();
      for (final id in before.difference(after)) {
        final entry = _registry.clients[id];
        if (entry == null) continue;
        _geometry.remove(entry);
        if (_manager case final manager?) {
          manager._removeBackendWindow(id);
        } else {
          _registry.remove(entry);
        }
      }

      for (final id in after.difference(before)) {
        if (_manager case final manager?) {
          manager._addBackendWindow(id);
        } else {
          _registry.register(_clientEntry(id));
        }
      }
    });
  }

  static JdwmBackendSession get shared => _shared ??= JdwmBackendSession();

  void dispose() {
    if (_disposed) return;
    if (_manager != null) {
      throw StateError('Detach WindowManager before disposing its session.');
    }
    _disposed = true;
    if (identical(_shared, this)) _shared = null;
    for (final entry in _registry.windows) {
      _geometry.remove(entry);
    }
    _container.dispose();
    _registry.dispose();
  }

  static WindowEntry _clientEntry(int id) => WindowEntry(
        icon: const AssetImage('assets/cursor/grabbing.png'),
        backendViewId: id,
        content: XdgToplevelSurface(key: ValueKey('toplevel_$id'), viewId: id),
      );

  void _attach(WindowManagerState manager) {
    if (_disposed || _manager != null) {
      throw StateError('Backend session unavailable for attachment.');
    }
    _manager = manager;
  }

  void _detach(WindowManagerState manager) {
    if (!identical(_manager, manager)) return;
    _manager = null;
    _geometry.cancelResizes();
    for (final entry
        in _registry.windows.where((e) => e.backendViewId == null)) {
      _registry.remove(entry);
    }
    unawaited(_container
        .read(platformApiProvider.notifier)
        .setClientInputEnabled(false)
        .catchError((Object error, StackTrace stack) {
      if (!_disposed && _manager == null) {
        FlutterError.reportError(
            FlutterErrorDetails(exception: error, stack: stack));
      }
    }));
  }

  void _firstFrame(WindowManagerState owner) {
    if (_started || !identical(_manager, owner)) return;
    _started = true;
    _container.read(platformApiProvider.notifier).startWindowsMaximized(false);
    unawaited(_container.read(platformApiProvider.notifier).startupComplete());
  }
}

enum WindowVisibilityStatus { pending, acknowledged, failed }

typedef WindowVisibilityState = ({
  bool requested,
  bool? acknowledged,
  WindowVisibilityStatus status,
  Object? error,
});
