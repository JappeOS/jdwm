import 'package:jdwm/src/ui/common/surface_presentation.dart';
import 'dart:async';

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';
import 'package:jdwm/src/adapters/riverpod/providers/xdg_toplevel_state.dart';
import 'package:jdwm/src/core/models/resize.dart';
import 'package:jdwm/src/core/models/toplevel_decoration.dart';
import 'package:jdwm/src/adapters/riverpod/providers/managed_surface_rect.dart';
import 'adapters/riverpod/providers/surface_state.dart';
import 'adapters/riverpod/providers/xdg_surface_state.dart';
import 'package:jdwm/src/util/flutter_frame_trace.dart';

import 'backend/platform_api.dart';
import 'ui/common/popup_stack.dart';
import 'ui/common/window_capture.dart';
import 'ui/common/xdg_toplevel_surface.dart';
import 'client_cursor.dart';
import 'input/pointer_focus_manager.dart';
import 'ui/common/window_layer.dart';
import 'ui/common/window_preview.dart' show PreviewVisibility;
import 'monitor_region.dart';
import 'ui/common/window_command_error.dart';
import 'window_entry.dart';
import 'window_metadata.dart';
import 'window_hierarchy.dart';
import 'ui/common/window_motion.dart';
import 'window_registry.dart';

part 'backend_session.dart';
part 'window_geometry.dart';
part 'window_inventory.dart';
part 'window_interaction.dart';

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
  final bool allowResize;

  const ManagedWindowInfo({
    required this.viewId,
    required this.protocol,
    required this.title,
    required this.appId,
    required this.visible,
    required this.maximized,
    required this.focused,
    this.fullscreen = false,
    this.allowResize = true,
    this.metadata = const ClientWindowMetadata(),
  });

  String get wmClass => metadata.wmClass;
  String get wmInstance => metadata.wmInstance;
  @override
  bool operator ==(Object other) =>
      other is ManagedWindowInfo &&
      viewId == other.viewId &&
      protocol == other.protocol &&
      title == other.title &&
      appId == other.appId &&
      visible == other.visible &&
      maximized == other.maximized &&
      focused == other.focused &&
      fullscreen == other.fullscreen &&
      allowResize == other.allowResize &&
      metadata == other.metadata;

  @override
  int get hashCode => Object.hash(viewId, protocol, title, appId, visible,
      maximized, focused, fullscreen, allowResize, metadata);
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
  late final _inventory = _WindowInventory(this);
  late final _interaction = _WindowInteraction(this);
  bool _clientInputReady = true;
  late bool _paintWindows;
  int _visibilityRevision = 0;

  static const _autoMonitorId = '__jdwm_auto_monitor__';

  JdwmBackendSession? _session;
  late final WindowRegistry _registry;
  final _motions = WindowMotions();
  final _active = ValueNotifier<WindowEntryId?>(null);
  late final ValueNotifier<WindowVisibilityState> _visibility;
  final Map<String, GlobalKey> _regionKeys = {};
  final Map<int, List<ProviderSubscription>> _backendSubscriptions = {};
  final Map<int, VoidCallback> _backendFocusNodeDetachers = {};
  late final _WindowGeometry _geometry;
  final Set<VoidCallback> _windowStateListeners = <VoidCallback>{};
  List<MonitorConfig> get _effectiveMonitors => _geometry.monitors;

  final _clientCursor = ValueNotifier<Widget?>(null);
  ProviderContainer? _backendContainer;

  ProviderSubscription? _monitorListSubscription;
  ProviderSubscription? _metadataSubscription;
  List<MonitorConfig> _backendMonitorConfigs = const [];
  bool _hasBackendMonitorLayout = false;

  bool? _cursorVisible;
  List<MonitorConfig>? _pendingLayout;

  final _localFocus = <WindowEntryId, FocusNode>{};
  final _pendingLocalClose = <WindowEntryId, Future<void>>{};
  WindowEntryId? _restoreFocus;
  int? _activeView;

  bool get windowsVisible => widget.windowsVisible && _clientInputReady;

  ValueListenable<WindowEntryId?> get activeWindowId => _active;
  ValueListenable<WindowVisibilityState> get visibility => _visibility;

  /// Registers a source of global logical dock item bounds. The newest
  /// resolver with a usable rectangle wins. Call the result to unregister.
  VoidCallback registerMinimizeTargetResolver(
          WindowMinimizeTargetResolver resolver) =>
      _motions.register(resolver);

  void recordWindowPress(WindowEntry entry, PointerDownEvent event) =>
      _interaction.press(entry, event);

  void releaseWindowPress(PointerEvent event) => _interaction.release(event);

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
      _interaction.cancel();
      _geometry.cancelResizes();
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
    _registry.addListener(_inventory.syncOrder);
    _geometry = _session?._geometry ?? _WindowGeometry(_registry, null);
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
    _syncRegionKeys(_geometry.monitors);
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
  }

  @override
  void dispose() {
    _interaction.cancel();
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
    _registry.removeListener(_inventory.syncOrder);
    _inventory.dispose();
    _session?._detach(this);
    _backendContainer?.dispose();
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

    // Flutter owns the frame scheduler of the mounted scope. Keep session
    // providers on their parent container so a pending disposal still runs
    // when the widget that scheduled its frame is unmounted.
    _backendContainer = ProviderContainer(parent: _session!._container);

    _inventory.syncOrder();
    final platformApi = _backendContainer!.read(platformApiProvider.notifier);

    unawaited(_syncWindowVisibility());
    _metadataSubscription =
        _backendContainer!.listen(windowMetadataProvider, (previous, next) {
      for (final id in {...?previous?.keys, ...next.keys}) {
        if (previous?[id] != next[id]) _inventory.update(id);
      }
      _notifyWindowStateListeners();
    });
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
      _geometry.bind(entry);
      _attachBackendListeners(entry.backendViewId!, entry);
      _geometry.publishMaximize(entry);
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
    final initial = _backendContainer!.read(xdgToplevelStatesProvider(viewId));
    entry.allowResize = initial.allowResize;
    entry.chromeMode = initial.decoration == ToplevelDecoration.serverSide
        ? WindowChromeMode.decorated
        : WindowChromeMode.borderless;
    entry.title = _resolvedBackendWindowTitle(
      viewId: viewId,
      fallback: entry.title,
    );
    _updateBackendWindowSizeFromState(viewId, entry);

    pushWindow(entry);

    _attachBackendListeners(viewId, entry);
    _geometry.publishMaximize(entry);
  }

  void _removeBackendWindow(int viewId) {
    final entry = _registry.clients[viewId];
    if (entry == null) return;

    _interaction.cancel(entry);
    final subs = _backendSubscriptions.remove(viewId);
    if (subs != null) {
      for (final sub in subs) {
        sub.close();
      }
    }

    final detach = _backendFocusNodeDetachers.remove(viewId);
    detach?.call();
    _geometry.remove(entry);
    _removeEntry(entry);
  }

  void _attachBackendListeners(int viewId, WindowEntry entry) {
    final state = xdgToplevelStatesProvider(viewId);
    final subs = <ProviderSubscription>[
      _backendContainer!.listen(
          state.select(
              (v) => (v.title, v.appId, v.visible, v.maximized, v.fullscreen)),
          (_, __) => _inventory.update(viewId)),
      _backendContainer!.listen(state.select((v) => v.interactiveMoveRequested),
          (_, __) => _interaction.begin(entry, null)),
      _backendContainer!.listen(
          state.select((v) => v.interactiveResizeRequested),
          (_, request) => _interaction.begin(entry, request.edge)),
    ];
    final focusNode =
        _backendContainer!.read(surfacePresentationProvider(viewId)).focusNode;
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
        state.select((v) => v.allowResize),
        (_, next) {
          if (entry.allowResize == next) return;
          entry.allowResize = next;
          if (!next) {
            if (entry.backendInteractiveResizeEdge != null) {
              _interaction.cancel(entry);
            } else {
              _geometry.finishResize(entry, cancel: true);
            }
          }
          _inventory.update(viewId);
          _notifyWindowStateListeners();
        },
        fireImmediately: true,
      ),
    );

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
          if (!next) {
            _interaction.cancel(entry);
            _geometry.cancelRestore(entry);
          }
          entry.minimized = !next;
          _inventory._updateMonitor();
          if (!next) _focusSuccessor(entry);
          if (next) _focusAfterRestore(entry);
          _notifyWindowStateListeners();
        },
        fireImmediately: true,
      ),
    );

    subs.add(_backendContainer!
        .listen(xdgToplevelStatesProvider(viewId).select((v) => v.fullscreen),
            (_, next) {
      if (entry.fullscreen == next) return;
      if (next) {
        _interaction.cancel(entry);
        _geometry.cancelRestore(entry);
      }
      entry.fullscreen = next;
      _inventory._updateMonitor();
      if (next) requestFocus(entry);
      syncBackendWindowGeometry(entry);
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
            _geometry.cancelRestore(entry);
            // A shell request already saved the floating bounds. A client
            // size commit can reach us before its maximized state event.
            entry.restoreRectAfterMaximize ??= entry.windowRect;
            entry.restoreMonitorIdAfterMaximize ??= entry.monitorId;
            _geometry.publishMaximize(entry);
            _syncBackendManagedWindowSizes();
          } else if (becameRestored) {
            entry.windowDock = WindowDock.normal;
            final restoreRect = entry.restoreRectAfterMaximize;
            if (restoreRect != null) {
              entry.windowRect = restoreRect;
              syncBackendWindowGeometry(entry);
              entry.restoreRectAfterMaximize = null;
            }
            final restoreMonitorId = entry.restoreMonitorIdAfterMaximize;
            if (restoreMonitorId != null) {
              entry.monitorId = restoreMonitorId;
              entry.restoreMonitorIdAfterMaximize = null;
            }

            final drop = _geometry.takeDeferredDrop(entry);
            if (drop != null) _dockAfterMove(entry, drop);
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
          if (entry.chromeMode == WindowChromeMode.borderless) {
            entry.backendContentInsetTop = 0;
          }
          // The geometry observer below consumes size and decoration together.
          _notifyWindowStateListeners();
        },
        fireImmediately: true,
      ),
    );

    // A native commit may update the surface size and visible bounds together.
    // Observe the completed commit before a descendant reads layout during build.
    Rect? observed;
    var queued = false;
    void observe() {
      final next = _backendViewportRectForEntry(viewId);
      if (next == observed) return;

      _geometry.observe(entry,
          previousSize: observed?.size, nextSize: next.size);
      observed = next;
      _notifyWindowStateListeners();
    }

    void queueObservation() {
      if (queued) return;
      queued = true;
      scheduleMicrotask(() {
        queued = false;
        if (mounted && identical(_registry.clients[viewId], entry)) observe();
      });
    }

    subs.add(_backendContainer!.listen(
      surfaceStatesProvider(viewId).select((s) => s.surfaceSize),
      (_, __) => queueObservation(),
    ));
    subs.add(_backendContainer!.listen(
      xdgSurfaceStatesProvider(viewId).select((s) => s.visibleBounds),
      (_, __) => queueObservation(),
    ));
    observe();

    _backendSubscriptions[viewId] = subs;
  }

  void _updateBackendWindowSizeFromState(int viewId, WindowEntry entry) {
    if (entry.fullscreen) return;
    final viewportRect = _backendViewportRectForEntry(viewId);
    if (viewportRect.size.isEmpty) {
      return;
    }

    final current = entry.windowRect;
    entry.applyObservedRect(Rect.fromLTWH(
      current.left,
      current.top,
      viewportRect.width,
      viewportRect.height,
    ));
  }

  Rect _backendViewportRectForEntry(int viewId) =>
      _backendContainer?.read(managedSurfaceRectProvider(viewId)) ?? Rect.zero;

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
        (monitors.isNotEmpty
            ? _geometry._preferredPrimaryMonitor(monitors).id
            : null);
    if (targetMonitorId != null) {
      entry.monitorId = targetMonitorId;
    }
    if (entry.backendViewId == null) {
      final monitor =
          monitors.where((m) => m.id == entry.monitorId).firstOrNull;
      if (monitor != null) entry.placeShellWindow(monitor.usableBounds);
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
    _motions.opening.add(entry.id);
    _registry.register(entry);
    _geometry.bind(entry);
    _notifyWindowStateListeners();
    requestFocus(entry);
  }

  /// Captures the painted content of a visible mapping at logical resolution.
  /// Returns null if the window becomes unavailable before encoding finishes.
  Future<Uint8List?> captureWindow(WindowEntryId id) async {
    final entry = _registry.lookup(id);
    if (!mounted || !windowsVisible || entry == null || entry.minimized) {
      return null;
    }

    final revision = _visibilityRevision;
    final boundary =
        entry.repaintBoundaryKey.currentContext?.findRenderObject();
    if (boundary is! RenderWindowContent) return null;

    var minimizedDuringCapture = false;
    void observeVisibility() {
      if (entry.minimized) minimizedDuringCapture = true;
    }

    entry.addListener(observeVisibility);
    try {
      return await boundary.capture(() =>
          mounted &&
          windowsVisible &&
          revision == _visibilityRevision &&
          !minimizedDuringCapture &&
          identical(_registry.lookup(id), entry) &&
          identical(entry.repaintBoundaryKey.currentContext?.findRenderObject(),
              boundary));
    } finally {
      entry.removeListener(observeVisibility);
    }
  }

  List<WindowEntry> getAllWindows() => _registry.windows;

  List<WindowEntry> getWindowsOnMonitor(String monitorId) =>
      _registry.windows.where((entry) => entry.monitorId == monitorId).toList();

  /// Requests closure through the local interceptor or the native client.
  /// Completion does not imply the window closed. A local veto completes
  /// normally, and a native client may remain mapped after the request.
  Future<void> requestClose(WindowEntryId id) {
    final entry = _registry.lookup(id);
    if (entry == null) return Future.value();

    final viewId = entry.backendViewId;
    if (viewId == null) {
      final pending = _pendingLocalClose[id];
      if (pending != null) return pending;
      final intercept = entry.onCloseRequested;
      if (intercept == null) {
        _removeEntry(entry);
        return Future.value();
      }

      // Register before invoking user code, which may trigger another close.
      final result = Completer<void>();
      _pendingLocalClose[id] = result.future;
      result.complete(Future<bool>.sync(intercept).then<void>((allow) {
        if (allow && mounted && identical(_registry.lookup(id), entry)) {
          _removeEntry(entry);
        }
      }).whenComplete(() {
        _pendingLocalClose.remove(id);
      }));
      return result.future;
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
    if (entry == null || !entry.allowMinimize || entry.minimized) return;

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
    if (value && !entry.allowMaximize) return;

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
      try {
        await _backendApi.maximizeWindow(viewId, value);
      } catch (_) {
        if (!value) _geometry.cancelRestore(entry);
        rethrow;
      }
    }
  }

  Future<void> requestActivate(WindowEntryId id) async {
    if (!windowsVisible) return;

    final entry = _registry.lookup(id);
    if (entry == null) return;
    if (!entry.minimized) {
      requestFocus(entry);
      return;
    }

    _restoreFocus = id;
    try {
      await requestRestore(id);
    } catch (_) {
      if (_restoreFocus == id) _restoreFocus = null;
      rethrow;
    }
    if (mounted && entry.backendViewId == null) _focusAfterRestore(entry);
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
    if (_restoreFocus == entry.id) _restoreFocus = null;
    _registry.remove(entry);
    _focusSuccessor(entry);
    _localFocus.remove(entry.id)?.dispose();
    _notifyWindowStateListeners();
  }

  void _focusAfterRestore(WindowEntry entry) {
    if (_restoreFocus != entry.id) return;

    // Raise before painting so the restored frame can be captured. Its focus
    // node is detached or still under ExcludeFocus until that frame builds.
    _raiseWindow(entry);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _restoreFocus != entry.id) return;
      _restoreFocus = null;
      requestFocus(entry);
    });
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
    _inventory.focus(entry);
    _notifyWindowStateListeners();
  }

  void requestFocus(WindowEntry entry) {
    if (!windowsVisible ||
        entry.minimized ||
        _registry.lookup(entry.id) != entry) {
      return;
    }
    if (_restoreFocus != entry.id) _restoreFocus = null;
    _raiseWindow(entry);

    final viewId = entry.backendViewId;
    final node = viewId == null
        ? _localFocus[entry.id]
        : _backendContainer
            ?.read(surfacePresentationProvider(viewId))
            .focusNode;
    if (node != null && !node.hasFocus) node.requestFocus();
  }

  void _raiseWindow(WindowEntry entry) {
    if (!_registry.raise(entry)) return;
    FlutterFrameTrace.focusChanged();
    _geometry.publishMaximize(entry);
    _notifyWindowStateListeners();
  }

  /// Mapped client view IDs, from back to front. Shell-owned windows are omitted.
  ValueListenable<List<int>> get managedWindowIds => _inventory.order;

  ValueListenable<String?> get focusedFullscreenMonitor =>
      _inventory.fullscreenMonitor;

  /// Valid while the view ID belongs to the current mapping. Rebind on remap.
  ValueListenable<ManagedWindowInfo>? managedWindowInfo(int viewId) =>
      _inventory.summaries[viewId];

  WindowEntry? windowById(WindowEntryId id) => _registry.lookup(id);

  WindowEntry? clientWindow(int viewId) => _registry.clients[viewId];

  List<ManagedWindowInfo> getManagedWindowsByFocus() => [
        for (final id in managedWindowIds.value)
          _inventory.summaries[id]!.value,
      ];

  void prepareBackendMaximizeForWindow(WindowEntry entry) {
    _geometry.publishMaximize(entry);
  }

  Rect targetRectForWindow(WindowEntry entry) =>
      _geometry.targetRectForWindow(entry);

  Rect frameRectForWindow(WindowEntry entry) =>
      _geometry.frameRectForWindow(entry);

  Future<void> _prepareBackendMaximizeForWindow(WindowEntry entry) =>
      _geometry.prepareMaximize(entry);

  void syncBackendWindowGeometry(WindowEntry entry, {bool force = false}) {
    _geometry.publishMaximize(entry);
    _geometry.syncBackendWindowGeometry(entry, force: force);
  }

  Offset moveWindow(WindowEntry entry, Offset delta, Offset position,
      Offset? previousOrigin) {
    final monitor = getMonitorAtPosition(position);
    if (monitor != null) entry.monitorId = monitor.id;
    setClientCursor(SystemMouseCursors.grabbing, position);
    final restore = entry.maximized && previousOrigin == null;
    _motions.presentation(entry.id)?.interact(restoring: restore);
    final origin = _geometry.move(entry, delta, position, previousOrigin);
    if (restore) {
      reportWindowCommand(
          'unmaximize', entry.id, requestMaximized(entry.id, false));
    }
    return origin;
  }

  void finishWindowMove(WindowEntry entry, Offset position) {
    endClientCursor();
    if (_geometry.finishMove(entry, position)) _dockAfterMove(entry, position);
  }

  void _dockAfterMove(WindowEntry entry, Offset position) {
    final monitor = getMonitorById(entry.monitorId ?? '');
    if (monitor == null) return;
    final region = getRegionKey(monitor.id)?.currentContext?.findRenderObject()
        as RenderBox?;
    if (region == null) return;
    if (_geometry.dockAt(entry, region.globalToLocal(position), monitor)) {
      reportWindowCommand(
          'maximize', entry.id, requestMaximized(entry.id, true));
    }
  }

  void resizeFromDrag(
    WindowEntry entry,
    Rect start,
    Offset delta,
    ResizeEdge edge,
  ) {
    if (!entry.allowResize) return;

    _motions.presentation(entry.id)?.interact();
    final target = _geometry.resizeBounds(start, entry.minSize, delta, edge);

    if (entry.backendViewId == null) {
      entry.windowRect = target;
    } else {
      resizeClient(entry, target.size, edge);
    }
  }

  void resizeClient(WindowEntry entry, Size size, ResizeEdge edge) {
    if (!windowsVisible ||
        !entry.allowResize ||
        entry.fullscreen ||
        entry.backendViewId == null ||
        _registry.lookup(entry.id) != entry) {
      return;
    }
    _geometry.resizeClient(entry, size, edge);
  }

  void finishClientResize(WindowEntry entry, {required bool cancel}) {
    _geometry.finishResize(entry, cancel: cancel);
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

  void _reportLayout(List<MonitorConfig> monitors) {
    if (_sameMonitorConfigs(_pendingLayout ?? _geometry.monitors, monitors)) {
      return;
    }
    final scheduled = _pendingLayout != null;
    _pendingLayout = List.of(monitors);
    if (scheduled) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final next = _pendingLayout!;
      _pendingLayout = null;
      if (_sameMonitorConfigs(_geometry.monitors, next)) return;
      setState(() {
        _syncRegionKeys(next);
        _geometry.applyLayout(next);
        _inventory.layoutChanged();
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final monitors = _resolveMonitors(constraints);
        _reportLayout(monitors);

        final stack = Stack(
          children: [
            // Layer 1: per-monitor background (rootWindow)
            if (widget.monitorBuilder != null) ...[
              ...monitors.map((monitor) {
                return Positioned(
                  key: ValueKey(('background', monitor.id)),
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
                key: ValueKey(('region', monitor.id)),
                left: monitor.bounds.left,
                top: monitor.bounds.top,
                child: MonitorRegion(
                  config: monitor,
                  regionKey: _regionKeys.putIfAbsent(monitor.id, GlobalKey.new),
                  child: const SizedBox.shrink(),
                ),
              ),

            // Layer 3: the single window stack, sized to the full global area
            Positioned.fill(
              key: const ValueKey('windows'),
              child: WindowLayer(
                visible: _paintWindows,
                inputEnabled: windowsVisible,
                child: Stack(children: [
                  Positioned.fill(
                      child: WindowHierarchy(
                          registry: _registry, motions: _motions)),
                  if (widget.enableZenithBackend) const PopupStack(),
                ]),
              ),
            ),

            // Layer 5: per-monitor overlays (e.g. monitor-specific toolbars)
            if (widget.monitorOverlayBuilder != null) ...[
              ...monitors.map((monitor) {
                return Positioned(
                  key: ValueKey(('overlay', monitor.id)),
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
