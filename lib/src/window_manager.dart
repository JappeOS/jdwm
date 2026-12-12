import 'dart:async';

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';
import 'package:jdwm/src/adapters/riverpod/providers/xdg_toplevel_state.dart';
import 'package:jdwm/src/core/models/resize.dart';
import 'package:jdwm/src/core/models/toplevel_decoration.dart';
import 'package:jdwm/src/adapters/riverpod/providers/managed_surface_rect.dart';
import 'package:jdwm/src/util/flutter_frame_trace.dart';

import '../zenith_backend.dart';
import 'client_cursor.dart';
import 'input/pointer_focus_manager.dart';
import 'ui/common/window_layer.dart';
import 'ui/common/window_preview.dart' show PreviewVisibility;
import 'monitor_region.dart';
import 'ui/common/window_command_error.dart';
import 'window_entry.dart';
import 'window_metadata.dart';
import 'window_hierarchy.dart';
import 'window_registry.dart';

part 'backend_session.dart';

@immutable
class ManagedWindowInfo {
  final ClientWindowMetadata metadata;
  final int viewId;
  final ManagedWindowProtocol protocol;
  final String title;
  final String appId;
  final bool visible;
  final bool maximized;
  final bool focused;
  final bool fullscreen;

  const ManagedWindowInfo({
    required this.viewId,
    required this.protocol,
    required this.title,
    required this.appId,
    required this.visible,
    required this.maximized,
    required this.focused,
    this.fullscreen = false,
    this.metadata = const ClientWindowMetadata(),
  });

  String get wmClass => metadata.wmClass;
  String get wmInstance => metadata.wmInstance;
}

enum ManagedWindowProtocol {
  xdg,
  xwayland,
}

class WindowManager extends StatefulWidget {
  final List<MonitorConfig> monitors;
  final List<MonitorConfig> Function(
    BuildContext context,
    List<MonitorConfig> backendMonitors,
  )? monitorLayoutBuilder;
  final Widget Function(BuildContext context, MonitorConfig monitor)?
      monitorBuilder;
  final Widget Function(BuildContext context, MonitorConfig monitor)?
      monitorOverlayBuilder;
  final bool enableZenithBackend;

  /// Defaults to the engine's shared session. A session supports one mounted
  /// manager, and keeps receiving native events between manager mounts.
  final JdwmBackendSession? session;

  /// Whether application windows and popups are painted and can receive input.
  /// Hidden windows retain their state. Monitor backgrounds/overlays remain
  /// interactive. Showing windows does not restore their old keyboard focus.
  /// Native input is disabled and acknowledged before windows stop painting.
  final bool windowsVisible;

  const WindowManager({
    super.key,
    this.monitors = const [],
    this.monitorLayoutBuilder,
    this.monitorBuilder,
    this.monitorOverlayBuilder,
    this.enableZenithBackend = true,
    this.windowsVisible = true,
    this.session,
  });

  @override
  State<WindowManager> createState() => WindowManagerState();

  static WindowManagerState? of(BuildContext context) {
    return context.findAncestorStateOfType<WindowManagerState>();
  }
}

class WindowManagerState extends State<WindowManager> {
  bool _clientInputReady = true;
  late bool _paintWindows;
  int _visibilityRevision = 0;

  static const _autoMonitorId = '__jdwm_auto_monitor__';

  JdwmBackendSession? _session;
  late final WindowRegistry _registry;
  final _active = ValueNotifier<WindowEntryId?>(null);
  late final ValueNotifier<WindowVisibilityState> _visibility;
  final Map<String, GlobalKey> _regionKeys = {};
  final Map<int, List<ProviderSubscription>> _backendSubscriptions = {};
  final Map<int, VoidCallback> _backendFocusNodeDetachers = {};
  final Map<int, Rect> _lastRequestedBackendGeometries = {};
  late final Set<int> _backendInitialPlacementDone;
  final Set<VoidCallback> _windowStateListeners = <VoidCallback>{};
  List<MonitorConfig> _effectiveMonitors = const [];

  final _clientCursor = ValueNotifier<Widget?>(null);
  ProviderContainer? _backendContainer;

  ProviderSubscription? _monitorListSubscription;
  ProviderSubscription? _metadataSubscription;
  List<MonitorConfig> _backendMonitorConfigs = const [];
  bool _hasBackendMonitorLayout = false;
  List<MonitorConfig> _placementMonitorConfigs = const [];
  bool? _cursorVisible;

  final _localFocus = <WindowEntryId, FocusNode>{};
  WindowEntryId? _restoreFocus;
  int? _activeView;

  bool get windowsVisible => widget.windowsVisible && _clientInputReady;

  ValueListenable<WindowEntryId?> get activeWindowId => _active;
  ValueListenable<WindowVisibilityState> get visibility => _visibility;

  Future<void> retryWindowVisibility() {
    if (_visibility.value.status != WindowVisibilityStatus.failed) {
      return Future.value();
    }
    return _syncWindowVisibility();
  }

  Future<void> _syncWindowVisibility() async {
    final revision = ++_visibilityRevision;
    final visible = widget.windowsVisible;
    if (!visible) {
      _restoreFocus = null;
      endClientCursor();
      _setActive(null);
    }
    _visibility.value = (
      requested: visible,
      acknowledged: _visibility.value.acknowledged,
      status: WindowVisibilityStatus.pending,
      error: null
    );
    _clientInputReady = false;
    final container = _backendContainer;
    if (container == null) {
      _clientInputReady = true;
      _paintWindows = visible;
      _visibility.value = (
        requested: visible,
        acknowledged: visible,
        status: WindowVisibilityStatus.acknowledged,
        error: null
      );
      return;
    }
    container.read(pointerFocusManagerProvider).reset();
    try {
      await container
          .read(platformApiProvider.notifier)
          .setClientInputEnabled(visible);
      if (!mounted || revision != _visibilityRevision) return;
      setState(() {
        _clientInputReady = true;
        _paintWindows = visible;
      });
      _visibility.value = (
        requested: visible,
        acknowledged: visible,
        status: WindowVisibilityStatus.acknowledged,
        error: null
      );
    } catch (error, stack) {
      if (!mounted || revision != _visibilityRevision) return;
      _visibility.value = (
        requested: visible,
        acknowledged: _visibility.value.acknowledged,
        status: WindowVisibilityStatus.failed,
        error: error
      );
      // Never silently fall back to visual-only hiding on an older backend.
      FlutterError.reportError(FlutterErrorDetails(
        exception: error,
        stack: stack,
        library: 'jdwm',
        context: ErrorDescription('configuring client input'),
      ));
    }
  }

  String _resolvedBackendWindowTitle({
    required int viewId,
    String fallback = '',
  }) {
    final state = _backendContainer!.read(xdgToplevelStatesProvider(viewId));
    final title = state.title.trim();
    if (title.isNotEmpty) {
      return state.title;
    }
    final appId = state.appId.trim();
    if (appId.isNotEmpty) {
      return state.appId;
    }
    return fallback;
  }

  double _backendClientInsetTopFor(WindowEntry entry) {
    if (!entry.usesToolbar) {
      return 0;
    }
    return entry.backendContentInsetTop;
  }

  void addWindowStateListener(VoidCallback listener) {
    _windowStateListeners.add(listener);
  }

  void removeWindowStateListener(VoidCallback listener) {
    _windowStateListeners.remove(listener);
  }

  void _notifyWindowStateListeners() {
    for (final listener in _windowStateListeners.toList(growable: false)) {
      listener();
    }
  }

  @override
  void initState() {
    super.initState();
    _session = widget.enableZenithBackend
        ? widget.session ?? JdwmBackendSession.shared
        : null;
    _registry = _session?._registry ?? WindowRegistry();
    _backendInitialPlacementDone = _session?._placed ?? {};
    _visibility = ValueNotifier((
      requested: widget.windowsVisible,
      acknowledged: _session == null ? widget.windowsVisible : null,
      status: _session == null
          ? WindowVisibilityStatus.acknowledged
          : WindowVisibilityStatus.pending,
      error: null
    ));
    _paintWindows = widget.windowsVisible && _session == null;
    FlutterFrameTrace.attach();
    _syncRegionKeys(widget.monitors);
    if (widget.enableZenithBackend) {
      _initZenithBackend();
    }
  }

  @override
  void didUpdateWidget(covariant WindowManager oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.windowsVisible != widget.windowsVisible) {
      unawaited(_syncWindowVisibility());
    }
    if (oldWidget.monitors != widget.monitors) {
      _syncRegionKeys(widget.monitors);
    }
  }

  @override
  void dispose() {
    _clientCursor.dispose();
    FlutterFrameTrace.detach();
    ++_visibilityRevision;
    _monitorListSubscription?.close();
    _metadataSubscription?.close();
    for (final subs in _backendSubscriptions.values) {
      for (final sub in subs) {
        sub.close();
      }
    }
    for (final detach in _backendFocusNodeDetachers.values) {
      detach();
    }
    _backendFocusNodeDetachers.clear();
    _session?._detach(this);
    if (_session == null) _registry.dispose();
    for (final node in _localFocus.values) {
      node.dispose();
    }
    _active.dispose();
    _visibility.dispose();
    super.dispose();
  }

  void _initZenithBackend() {
    _session!._attach(this);
    _backendContainer = _session!._container;

    final platformApi = _backendContainer!.read(platformApiProvider.notifier);

    unawaited(_syncWindowVisibility());
    _metadataSubscription = _backendContainer!.listen(
        windowMetadataProvider, (_, __) => _notifyWindowStateListeners());
    unawaited(
      platformApi.requestMonitorsSnapshot().catchError((error) {
        if (error is PlatformException &&
            error.code == "method_does_not_exist") {
          return;
        }
        throw error;
      }),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _session?._firstFrame(this);
    });

    for (final entry in _registry.clients.values) {
      _attachBackendListeners(entry.backendViewId!, entry);
    }

    final initialMonitors = _backendContainer!.read(backendMonitorListProvider);
    _setBackendMonitors(
      initialMonitors.map<MonitorConfig>((monitor) {
        return MonitorConfig(
          id: monitor.id,
          bounds: monitor.bounds,
          isPrimary: monitor.isPrimary,
        );
      }).toList(growable: false),
      received: _backendContainer!
          .read(backendMonitorListProvider.notifier)
          .hasReceivedLayout,
    );

    _monitorListSubscription =
        _backendContainer!.listen(backendMonitorListProvider, (_, next) {
      _setBackendMonitors(
        next.map<MonitorConfig>((monitor) {
          return MonitorConfig(
            id: monitor.id,
            bounds: monitor.bounds,
            isPrimary: monitor.isPrimary,
          );
        }).toList(growable: false),
      );
    });
  }

  void _setBackendMonitors(List<MonitorConfig> monitors,
      {bool received = true}) {
    if (_hasBackendMonitorLayout == received &&
        _sameMonitorConfigs(_backendMonitorConfigs, monitors)) {
      return;
    }
    if (!mounted) {
      _hasBackendMonitorLayout = received;
      _backendMonitorConfigs = monitors;
      return;
    }
    setState(() {
      _hasBackendMonitorLayout = received;
      _backendMonitorConfigs = monitors;
    });
  }

  bool _sameMonitorConfigs(List<MonitorConfig> a, List<MonitorConfig> b) {
    if (identical(a, b)) {
      return true;
    }
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id ||
          a[i].bounds != b[i].bounds ||
          a[i].margin != b[i].margin ||
          a[i].isPrimary != b[i].isPrimary) {
        return false;
      }
    }
    return true;
  }

  void _addBackendWindow(int viewId) {
    if (_registry.clients.containsKey(viewId)) {
      return;
    }

    final entry = JdwmBackendSession._clientEntry(viewId);
    final initialDecoration =
        _backendContainer!.read(xdgToplevelStatesProvider(viewId)).decoration;
    entry.chromeMode = initialDecoration == ToplevelDecoration.serverSide
        ? WindowChromeMode.decorated
        : WindowChromeMode.borderless;
    entry.title = _resolvedBackendWindowTitle(
      viewId: viewId,
      fallback: entry.title,
    );
    _updateBackendWindowSizeFromState(viewId, entry);

    pushWindow(entry);
    requestFocus(entry);

    _attachBackendListeners(viewId, entry);
  }

  void _removeBackendWindow(int viewId) {
    final entry = _registry.clients[viewId];
    if (entry == null) return;

    final subs = _backendSubscriptions.remove(viewId);
    if (subs != null) {
      for (final sub in subs) {
        sub.close();
      }
    }

    final detachFocus = _backendFocusNodeDetachers.remove(viewId);
    detachFocus?.call();
    _lastRequestedBackendGeometries.remove(viewId);
    _backendInitialPlacementDone.remove(viewId);
    _removeEntry(entry);
  }

  void _attachBackendListeners(int viewId, WindowEntry entry) {
    final subs = <ProviderSubscription>[];
    final focusNode =
        _backendContainer!.read(xdgToplevelStatesProvider(viewId)).focusNode;
    void onFocusChange() {
      if (!mounted) {
        return;
      }
      if (focusNode.hasFocus && windowsVisible && !entry.minimized) {
        _setActive(entry);
        requestFocus(entry);
      } else if (_active.value == entry.id) {
        _setActive(null);
      }
      _notifyWindowStateListeners();
    }

    focusNode.addListener(onFocusChange);
    _backendFocusNodeDetachers[viewId] = () {
      focusNode.removeListener(onFocusChange);
    };

    subs.add(
      _backendContainer!.listen(
        xdgToplevelStatesProvider(viewId).select((v) => v.title),
        (_, next) {
          final resolved = _resolvedBackendWindowTitle(
            viewId: viewId,
            fallback: entry.title,
          );
          if (entry.title != resolved) {
            entry.title = resolved;
            _notifyWindowStateListeners();
          }
        },
        fireImmediately: true,
      ),
    );

    subs.add(
      _backendContainer!.listen(
        xdgToplevelStatesProvider(viewId).select((v) => v.appId),
        (_, __) {
          final resolved = _resolvedBackendWindowTitle(
            viewId: viewId,
            fallback: entry.title,
          );
          if (entry.title != resolved) {
            entry.title = resolved;
            _notifyWindowStateListeners();
          }
        },
        fireImmediately: true,
      ),
    );

    subs.add(
      _backendContainer!.listen(
        xdgToplevelStatesProvider(viewId).select((v) => v.visible),
        (_, next) {
          entry.minimized = !next;
          if (!next) _focusSuccessor(entry);
          if (next && _restoreFocus == entry.id) {
            _restoreFocus = null;
            requestFocus(entry);
          }
          _notifyWindowStateListeners();
        },
        fireImmediately: true,
      ),
    );

    subs.add(_backendContainer!
        .listen(xdgToplevelStatesProvider(viewId).select((v) => v.fullscreen),
            (_, next) {
      if (entry.fullscreen == next) return;
      entry.fullscreen = next;
      if (next) requestFocus(entry);
      syncBackendWindowGeometry(entry, force: true);
      _notifyWindowStateListeners();
    }, fireImmediately: true));

    subs.add(
      _backendContainer!.listen(
        xdgToplevelStatesProvider(viewId).select((v) => v.maximized),
        (previous, next) {
          if (previous == null && entry.maximized == next) return;
          entry.maximized = next;
          final becameMaximized = previous != true && next;
          final becameRestored = previous == true && !next;
          if (becameMaximized) {
            entry.restoreRectAfterMaximize = entry.windowRect;
            entry.restoreMonitorIdAfterMaximize = entry.monitorId;
            _prepareBackendMaximizeForWindow(entry);
            _syncBackendManagedWindowSizes();
          } else if (becameRestored) {
            entry.windowDock = WindowDock.normal;
            final restoreRect = entry.restoreRectAfterMaximize;
            if (restoreRect != null) {
              entry.windowRect = restoreRect;
              syncBackendWindowGeometry(entry, force: true);
              entry.restoreRectAfterMaximize = null;
            }
            final restoreMonitorId = entry.restoreMonitorIdAfterMaximize;
            if (restoreMonitorId != null) {
              entry.monitorId = restoreMonitorId;
              entry.restoreMonitorIdAfterMaximize = null;
            }
          }
          _notifyWindowStateListeners();
        },
        fireImmediately: true,
      ),
    );

    subs.add(
      _backendContainer!.listen(
        xdgToplevelStatesProvider(viewId).select((v) => v.decoration),
        (_, next) {
          // Match legacy zenith_backend behavior:
          // - none/clientSide => app draws its own chrome (no JDWM decorations)
          // - serverSide => JDWM draws server-side decorations
          entry.chromeMode = next == ToplevelDecoration.serverSide
              ? WindowChromeMode.decorated
              : WindowChromeMode.borderless;
          if (!entry.usesToolbar) {
            entry.backendContentInsetTop = 0;
          }
          _updateBackendWindowSizeFromState(viewId, entry);
          _notifyWindowStateListeners();
        },
        fireImmediately: true,
      ),
    );

    subs.add(_backendContainer!.listen(
      managedSurfaceRectProvider(viewId),
      (previous, next) => _applyBackendWindowSizeUpdate(
        viewId,
        entry,
        previousSize: previous?.size,
        nextSize: next.size,
      ),
      fireImmediately: true,
    ));

    _backendSubscriptions[viewId] = subs;
  }

  void _updateBackendWindowSizeFromState(int viewId, WindowEntry entry) {
    if (entry.fullscreen) return;
    final viewportRect = _backendViewportRectForEntry(viewId);
    if (viewportRect.size.isEmpty) {
      return;
    }

    final current = entry.windowRect;
    entry.windowRect = Rect.fromLTWH(
      current.left,
      current.top,
      viewportRect.width,
      viewportRect.height,
    );
  }

  Rect _backendViewportRectForEntry(int viewId) =>
      _backendContainer?.read(managedSurfaceRectProvider(viewId)) ?? Rect.zero;

  void _applyBackendWindowSizeUpdate(
    int viewId,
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

    final edge = entry.backendInteractiveResizeEdge;
    if (edge != null && previousSize != null && !previousSize.isEmpty) {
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
    if (!_backendInitialPlacementDone.contains(viewId)) {
      final placed =
          _applyInitialBackendWindowPlacement(entry, size: nextRect.size);
      if (placed) {
        _backendInitialPlacementDone.add(viewId);
        syncBackendWindowGeometry(entry, force: true);
        return;
      }
    }
    // Keep initial spawn placement constrained to monitor bounds, but
    // do not continuously clamp subsequent backend geometry updates.
    // Continuous clamping breaks cross-monitor interactive resize/move.
    if (!entry.fullscreen) entry.windowRect = nextRect;
    _notifyWindowStateListeners();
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

  /// Returns the [MonitorConfig] whose bounds contain [position], or null.
  MonitorConfig? getMonitorAtPosition(Offset position) {
    for (final monitor in _effectiveMonitors) {
      if (monitor.bounds.contains(position)) {
        return monitor;
      }
    }
    return null;
  }

  /// Look up a [MonitorConfig] by id.
  MonitorConfig? getMonitorById(String id) {
    final monitors = _monitorsForPlacement();
    try {
      return monitors.firstWhere((m) => m.id == id);
    } on StateError {
      return null;
    }
  }

  /// Returns the [GlobalKey] for the [MonitorRegion] widget of the given
  /// monitor.
  GlobalKey? getRegionKey(String monitorId) => _regionKeys[monitorId];

  void setClientCursor(SystemMouseCursor cursor, Offset globalPosition) {
    _clientCursor.value = Positioned(
      left: globalPosition.dx.roundToDouble(),
      top: globalPosition.dy.roundToDouble(),
      child: FractionalTranslation(
        translation: const Offset(-0.5, -0.5),
        child: ClientCursor.get(cursor),
      ),
    );
    unawaited(setCursorVisible(false));
  }

  void endClientCursor() {
    _clientCursor.value = null;
    unawaited(setCursorVisible(true));
  }

  Future<void> setCursorVisible(bool visible) async {
    if (_backendContainer == null) {
      return;
    }
    if (_cursorVisible == visible) {
      return;
    }
    _cursorVisible = visible;
    await _backendContainer!
        .read(platformApiProvider.notifier)
        .setCursorVisible(visible);
  }

  Future<void> lockCursor(bool locked) async {
    if (_backendContainer == null) {
      return;
    }
    await _backendContainer!
        .read(platformApiProvider.notifier)
        .lockCursor(locked);
  }

  void pushWindow(WindowEntry entry, {String? monitorId}) {
    if (_registry.lookup(entry.id) != null ||
        _registry.clients.containsKey(entry.backendViewId)) {
      return;
    }

    final monitors = _monitorsForPlacement();
    final targetMonitorId = monitorId ??
        (monitors.isNotEmpty ? _preferredPrimaryMonitor(monitors).id : null);
    if (targetMonitorId != null) {
      entry.monitorId = targetMonitorId;
    }
    if (entry.backendViewId == null) {
      final node = FocusNode();
      _localFocus[entry.id] = node;
      node.addListener(() {
        if (node.hasFocus && windowsVisible && !entry.minimized) {
          _registry.raise(entry);
          _setActive(entry);
        } else if (_active.value == entry.id) {
          _setActive(null);
        }
      });
    }
    _registry.register(entry);
    _notifyWindowStateListeners();
  }

  @Deprecated('Use requestClose(entry.id).')
  void popWindow(WindowEntry entry) {
    reportWindowCommand('close', entry.id, requestClose(entry.id));
  }

  List<WindowEntry> getAllWindows() => _registry.windows;

  List<WindowEntry> getWindowsOnMonitor(String monitorId) =>
      _registry.windows.where((entry) => entry.monitorId == monitorId).toList();

  Future<void> requestClose(WindowEntryId id) {
    final entry = _registry.lookup(id);
    if (entry == null) return Future.value();

    final viewId = entry.backendViewId;
    if (viewId == null) {
      _removeEntry(entry);
      return Future.value();
    }

    final pending = _session!._pendingClose;
    return pending.putIfAbsent(id, () {
      return Future<void>.sync(() => _backendApi.closeView(viewId))
          .whenComplete(() {
        pending.remove(id);
      });
    });
  }

  Future<void> requestMinimize(WindowEntryId id) async {
    final entry = _registry.lookup(id);
    if (entry == null || entry.minimized) return;

    final viewId = entry.backendViewId;
    if (viewId == null) {
      entry.minimized = true;
      _focusSuccessor(entry);
    } else {
      await _backendApi.changeWindowVisibility(viewId, false);
    }
  }

  Future<void> requestRestore(WindowEntryId id) async {
    final entry = _registry.lookup(id);
    if (entry == null || !entry.minimized) return;

    final viewId = entry.backendViewId;
    if (viewId == null) {
      entry.minimized = false;
    } else {
      await _backendApi.changeWindowVisibility(viewId, true);
    }
  }

  Future<void> requestMaximized(WindowEntryId id, bool value) async {
    final entry = _registry.lookup(id);
    if (entry == null || entry.maximized == value) return;

    final viewId = entry.backendViewId;
    if (value) {
      entry.restoreRectAfterMaximize = entry.windowRect;
      entry.restoreMonitorIdAfterMaximize = entry.monitorId;
    }

    if (viewId == null) {
      entry.maximized = value;
      if (!value) {
        entry.windowDock = WindowDock.normal;
        entry.windowRect = entry.restoreRectAfterMaximize ?? entry.windowRect;
        entry.monitorId =
            entry.restoreMonitorIdAfterMaximize ?? entry.monitorId;
        entry.restoreRectAfterMaximize = null;
        entry.restoreMonitorIdAfterMaximize = null;
      }
    } else {
      if (value) await _prepareBackendMaximizeForWindow(entry);
      if (!mounted || _registry.lookup(id) != entry) return;
      await _backendApi.maximizeWindow(viewId, value);
    }
  }

  Future<void> requestActivate(WindowEntryId id) async {
    if (!windowsVisible) return;

    final entry = _registry.lookup(id);
    if (entry == null) return;
    _restoreFocus = entry.minimized && entry.backendViewId != null ? id : null;
    await requestRestore(id);
    if (mounted) requestFocus(entry);
  }

  void activateWindow(WindowEntry entry) {
    reportWindowCommand('activate', entry.id, requestActivate(entry.id));
  }

  PlatformApi get _backendApi {
    final container = _backendContainer;
    if (container == null) {
      throw StateError('A backend-owned window requires an active backend.');
    }

    return container.read(platformApiProvider.notifier);
  }

  void _removeEntry(WindowEntry entry) {
    _registry.remove(entry);
    _focusSuccessor(entry);
    _localFocus.remove(entry.id)?.dispose();
    _notifyWindowStateListeners();
  }

  void _focusSuccessor(WindowEntry lost) {
    if (_active.value != lost.id) return;
    _setActive(null);
    for (final candidate in _registry.entriesByFocus.reversed) {
      if (candidate != lost && !candidate.minimized) {
        requestFocus(candidate);
        break;
      }
    }
  }

  FocusNode? localFocusNode(WindowEntryId id) => _localFocus[id];

  void _setActive(WindowEntry? entry) {
    if (_active.value == entry?.id) return;
    final oldView = _activeView;
    final newView = entry?.backendViewId;
    if (oldView != newView) {
      FlutterFrameTrace.activationChanged();
      if (oldView != null) {
        reportWindowCommand('deactivate', _active.value!,
            _backendApi.activateWindow(oldView, false));
      }
      if (newView != null) {
        reportWindowCommand(
            'activate', entry!.id, _backendApi.activateWindow(newView, true));
      }
    }
    _activeView = newView;
    _active.value = entry?.id;
    _notifyWindowStateListeners();
  }

  void requestFocus(WindowEntry entry) {
    if (!windowsVisible ||
        entry.minimized ||
        _registry.lookup(entry.id) != entry) {
      return;
    }
    if (_restoreFocus != entry.id) _restoreFocus = null;
    final changed = _registry.raise(entry);
    if (changed) FlutterFrameTrace.focusChanged();

    final viewId = entry.backendViewId;
    final node = viewId == null
        ? _localFocus[entry.id]
        : _backendContainer?.read(xdgToplevelStatesProvider(viewId)).focusNode;
    if (node != null && !node.hasFocus) node.requestFocus();
    if (changed) {
      _prepareBackendMaximizeForWindow(entry);
      _notifyWindowStateListeners();
    }
  }

  List<ManagedWindowInfo> getManagedWindowsByFocus() {
    final container = _backendContainer;
    if (container == null) {
      return const <ManagedWindowInfo>[];
    }

    final focusedViewId = _active.value == null
        ? null
        : _registry.lookup(_active.value!)?.backendViewId;
    final infos = <ManagedWindowInfo>[];
    for (final entry in _registry.entriesByFocus) {
      final viewId = entry.backendViewId;
      if (viewId == null) {
        continue;
      }

      final state = container.read(xdgToplevelStatesProvider(viewId));
      final protocol =
          container.read(platformApiProvider.notifier).isXwaylandView(viewId)
              ? ManagedWindowProtocol.xwayland
              : ManagedWindowProtocol.xdg;

      infos.add(
        ManagedWindowInfo(
          viewId: viewId,
          metadata: container.read(windowMetadataProvider)[viewId] ??
              const ClientWindowMetadata(),
          protocol: protocol,
          title: state.title,
          appId: state.appId,
          visible: state.visible,
          maximized: state.maximized,
          fullscreen: state.fullscreen,
          focused: focusedViewId == viewId,
        ),
      );
    }

    return infos;
  }

  void prepareBackendMaximizeForWindow(WindowEntry entry) {
    _prepareBackendMaximizeForWindow(entry);
  }

  MonitorConfig? _monitorForEntry(WindowEntry entry) {
    final monitors = _monitorsForPlacement();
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
        return Rect.fromLTWH(
          entry.windowRect.left,
          math.max(usable.top, entry.windowRect.top),
          math.max(entry.minSize.width, entry.windowRect.width),
          math.max(entry.minSize.height, entry.windowRect.height),
        );
    }
  }

  Future<void> _prepareBackendMaximizeForWindow(WindowEntry entry) async {
    final backendViewId = entry.backendViewId;
    final container = _backendContainer;
    if (backendViewId == null || container == null) {
      return;
    }
    final monitor = _monitorForEntry(entry);
    if (monitor == null) {
      return;
    }
    final usable = monitor.usableBounds.size;
    final clientInsetTop = _backendClientInsetTopFor(entry);
    final clientHeight = math.max(
      entry.minSize.height,
      usable.height - clientInsetTop,
    );
    await container.read(platformApiProvider.notifier).maximizedWindowSize(
          usable.width.round(),
          clientHeight.round(),
        );
  }

  void syncBackendWindowGeometry(WindowEntry entry, {bool force = false}) {
    final backendViewId = entry.backendViewId;
    final container = _backendContainer;
    if (backendViewId == null || container == null) {
      return;
    }
    final target = targetRectForWindow(entry);
    final clientInsetTop = _backendClientInsetTopFor(entry);
    var clientHeight = target.height;
    // In maximized/docked states, target rect represents outer frame bounds.
    // Convert to backend client content geometry by subtracting SSD headerbar.
    if (clientInsetTop > 0 &&
        (entry.maximized || entry.windowDock != WindowDock.normal)) {
      clientHeight = math.max(
        entry.minSize.height,
        target.height - clientInsetTop,
      );
    }
    final desiredGeometry = Rect.fromLTWH(
      target.left.roundToDouble(),
      (target.top + clientInsetTop).roundToDouble(),
      target.width.roundToDouble(),
      clientHeight.roundToDouble(),
    );
    final lastSent = _lastRequestedBackendGeometries[backendViewId];
    if (!force && lastSent != null && lastSent == desiredGeometry) {
      return;
    }
    container.read(xdgToplevelStatesProvider(backendViewId).notifier).resize(
          desiredGeometry.width.round(),
          desiredGeometry.height.round(),
          x: desiredGeometry.left,
          y: desiredGeometry.top,
        );
    _lastRequestedBackendGeometries[backendViewId] = desiredGeometry;
  }

  void _syncBackendManagedWindowSizes() {
    if (_backendContainer == null || _effectiveMonitors.isEmpty) {
      return;
    }
    for (final entry in _registry.clients.values) {
      if (!entry.fullscreen &&
          !entry.maximized &&
          entry.windowDock == WindowDock.normal) {
        continue;
      }
      syncBackendWindowGeometry(entry);
    }
  }

  List<MonitorConfig> _monitorsForPlacement() {
    if (_effectiveMonitors.isNotEmpty) {
      return _effectiveMonitors;
    }
    if (_hasBackendMonitorLayout) {
      return _backendMonitorConfigs;
    }
    if (widget.monitors.isNotEmpty) {
      return widget.monitors;
    }
    return const [];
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

  Rect _clampRectToMonitorUsableBounds(WindowEntry entry, Rect rect) {
    final monitor = _monitorForEntry(entry);
    if (monitor == null) {
      return rect;
    }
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

  bool _applyInitialBackendWindowPlacement(WindowEntry entry, {Size? size}) {
    final monitors = _monitorsForPlacement();
    if (monitors.isEmpty) {
      return false;
    }

    var selectedMonitor =
        entry.monitorId != null ? getMonitorById(entry.monitorId!) : null;
    selectedMonitor ??= _focusedMonitor(monitors);
    selectedMonitor ??= _preferredPrimaryMonitor(monitors);
    entry.monitorId = selectedMonitor.id;

    final windowSize = size ?? entry.windowRect.size;
    final usable = selectedMonitor.usableBounds;
    final windowsOnMonitor = getWindowsOnMonitor(selectedMonitor.id)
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

    entry.windowRect = _clampRectToMonitorUsableBounds(entry, preferredRect);
    return true;
  }

  void _applyPendingInitialBackendWindowPlacements() {
    if (_backendContainer == null) {
      return;
    }
    for (final backendEntry in _registry.clients.entries) {
      final viewId = backendEntry.key;
      if (_backendInitialPlacementDone.contains(viewId)) {
        continue;
      }
      final viewportRect = _backendViewportRectForEntry(viewId);
      final placed = _applyInitialBackendWindowPlacement(
        backendEntry.value,
        size: viewportRect.size.isEmpty ? null : viewportRect.size,
      );
      if (placed) {
        _backendInitialPlacementDone.add(viewId);
        syncBackendWindowGeometry(backendEntry.value, force: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final monitors = _resolveMonitors(constraints);
        _effectiveMonitors = monitors;
        _syncRegionKeys(monitors);
        _reconcileWindowMonitorAssignments(monitors);
        _applyPendingInitialBackendWindowPlacements();
        _syncBackendManagedWindowSizes();

        final stack = Stack(
          children: [
            // Layer 1: per-monitor background (rootWindow)
            if (widget.monitorBuilder != null) ...[
              ...monitors.map((monitor) {
                return Positioned(
                  left: monitor.bounds.left,
                  top: monitor.bounds.top,
                  width: monitor.bounds.width,
                  height: monitor.bounds.height,
                  child: widget.monitorBuilder!(context, monitor),
                );
              }),
            ],

            // Layer 2: per-monitor regions (spatial anchors for coordinate
            // conversion; no window state lives here)
            for (final monitor in monitors)
              Positioned(
                left: monitor.bounds.left,
                top: monitor.bounds.top,
                child: MonitorRegion(
                  config: monitor,
                  regionKey: _regionKeys[monitor.id]!,
                  child: const SizedBox.shrink(),
                ),
              ),

            // Layer 3: the single window stack, sized to the full global area
            Positioned.fill(
              child: WindowLayer(
                visible: _paintWindows,
                inputEnabled: windowsVisible,
                child: Stack(children: [
                  Positioned.fill(child: WindowHierarchy(registry: _registry)),
                  if (widget.enableZenithBackend) const PopupStack(),
                ]),
              ),
            ),

            // Layer 5: per-monitor overlays (e.g. monitor-specific toolbars)
            if (widget.monitorOverlayBuilder != null) ...[
              ...monitors.map((monitor) {
                return Positioned(
                  left: monitor.bounds.left,
                  top: monitor.bounds.top,
                  width: monitor.bounds.width,
                  height: monitor.bounds.height,
                  child: widget.monitorOverlayBuilder!(context, monitor),
                );
              }),
            ],

            // Layer 6: client cursor overlay
            Positioned.fill(
              child: IgnorePointer(
                child: RepaintBoundary(
                  child: ValueListenableBuilder<Widget?>(
                    valueListenable: _clientCursor,
                    builder: (context, cursor, _) => Stack(
                      clipBehavior: Clip.none,
                      children: [if (windowsVisible && cursor != null) cursor],
                    ),
                  ),
                ),
              ),
            ),
          ],
        );

        if (!widget.enableZenithBackend) {
          return stack;
        }

        if (_backendContainer == null) {
          return stack;
        }

        return UncontrolledProviderScope(
          container: _backendContainer!,
          child: PreviewVisibility(visible: windowsVisible, child: stack),
        );
      },
    );
  }

  List<MonitorConfig> _resolveMonitors(BoxConstraints constraints) {
    if (widget.monitors.isNotEmpty) {
      return widget.monitors;
    }

    final backendOrDynamic = _hasBackendMonitorLayout
        ? _backendMonitorConfigs
        : [
            MonitorConfig(
              id: _autoMonitorId,
              bounds: Rect.fromLTWH(
                0,
                0,
                constraints.maxWidth,
                constraints.maxHeight,
              ),
              isPrimary: true,
            ),
          ];

    final layoutBuilder = widget.monitorLayoutBuilder;
    if (layoutBuilder != null) {
      return layoutBuilder(context, backendOrDynamic);
    }
    return backendOrDynamic;
  }

  void _syncRegionKeys(List<MonitorConfig> monitors) {
    final monitorIds = monitors.map((m) => m.id).toSet();
    _regionKeys.removeWhere((id, _) => !monitorIds.contains(id));
    for (final monitor in monitors) {
      _regionKeys.putIfAbsent(monitor.id, GlobalKey.new);
    }
  }

  void _reconcileWindowMonitorAssignments(List<MonitorConfig> monitors) {
    if (monitors.isEmpty) {
      return;
    }
    final previous = {
      for (final monitor in _placementMonitorConfigs) monitor.id: monitor
    };
    final current = {for (final monitor in monitors) monitor.id: monitor};
    for (final window in _registry.windows) {
      final old = previous[window.monitorId];
      final target =
          current[window.monitorId] ?? _preferredPrimaryMonitor(monitors);
      final moved = window.monitorId != target.id ||
          (old != null &&
              (old.bounds != target.bounds || old.margin != target.margin));
      window.monitorId = target.id;

      if (!moved) continue;

      final delta = target.bounds.topLeft -
          (old?.bounds.topLeft ?? target.bounds.topLeft);
      Rect relocate(Rect rect) =>
          _clampRectToMonitorUsableBounds(window, rect.shift(delta));
      window.windowRect = relocate(window.windowRect);

      if (window.restoreRectAfterFullscreen != null) {
        window.restoreRectAfterFullscreen =
            relocate(window.restoreRectAfterFullscreen!);
      }

      if (window.restoreRectAfterMaximize != null) {
        window.restoreRectAfterMaximize =
            relocate(window.restoreRectAfterMaximize!);
        window.restoreMonitorIdAfterMaximize = target.id;
      }

      if (window.restoreRectAfterDock != null) {
        window.restoreRectAfterDock = relocate(window.restoreRectAfterDock!);
      }

      syncBackendWindowGeometry(window, force: true);
    }
    _placementMonitorConfigs = List.of(monitors);
  }
}

/// Immutable description of one physical monitor.
class MonitorConfig {
  final String id;
  final Rect bounds; // Position and size in global coordinates
  final EdgeInsets? margin;
  final bool isPrimary;

  const MonitorConfig({
    required this.id,
    required this.bounds,
    this.margin,
    this.isPrimary = false,
  });

  MonitorConfig copyWith({
    String? id,
    Rect? bounds,
    EdgeInsets? margin,
    bool? isPrimary,
  }) {
    return MonitorConfig(
      id: id ?? this.id,
      bounds: bounds ?? this.bounds,
      margin: margin ?? this.margin,
      isPrimary: isPrimary ?? this.isPrimary,
    );
  }

  /// The usable area inside [bounds] after applying [margin].
  Rect get usableBounds {
    final m = margin ?? EdgeInsets.zero;
    return Rect.fromLTRB(
      bounds.left + m.left,
      bounds.top + m.top,
      bounds.right - m.right,
      bounds.bottom - m.bottom,
    );
  }

  /// Usable size (convenience).
  Size get usableSize => usableBounds.size;
}
