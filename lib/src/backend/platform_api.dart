import 'dart:async';

import 'package:fast_immutable_collections/fast_immutable_collections.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:jdwm/src/adapters/riverpod/providers/subsurface_state.dart';
import 'package:jdwm/src/adapters/riverpod/providers/surface_state.dart';
import 'package:jdwm/src/adapters/riverpod/providers/xdg_popup_state.dart';
import 'package:jdwm/src/adapters/riverpod/providers/xdg_surface_state.dart';
import 'package:jdwm/src/adapters/riverpod/providers/xdg_toplevel_state.dart';
import 'package:jdwm/src/core/models/resize.dart';
import 'package:jdwm/src/core/models/xdg_surface_role.dart';
import 'package:jdwm/src/ui/common/surface_presentation.dart';

import '../window_metadata.dart';
import 'surface_texture_lifetime.dart';
import 'surface_events.dart';
import '../ui/common/popup_stack.dart';

part 'platform_api.g.dart';

/// Preserve wire state across temporary unmaps. Final invalidation releases
/// the keep-alive link, and any remaining widget can finish detaching.
void retainSurfaceState(Ref ref, int viewId) {
  if (!ref
      .read(platformApiProvider.notifier)
      .surfaceTextures
      .isRetired(viewId)) {
    ref.keepAlive();
  }
}

@Riverpod(keepAlive: true)
class MappedWindowList extends _$MappedWindowList {
  @override
  IList<int> build() {
    return IList();
  }

  void add(int viewId) {
    if (state.contains(viewId)) {
      return;
    }
    state = state.add(viewId);
  }

  void remove(int viewId) {
    if (!state.contains(viewId)) {
      return;
    }
    state = state.remove(viewId);
  }
}

@Riverpod(keepAlive: true)
class WindowMappedStream extends _$WindowMappedStream {
  @override
  Stream<int> build() => ref.watch(platformApiProvider).windowMappedStream;
}

@Riverpod(keepAlive: true)
Stream<dynamic> _textInputEventStreamById(Ref ref, int viewId) {
  return ref
      .watch(platformApiProvider)
      .textInputEventsStream
      .where((event) => event["view_id"] == viewId);
}

@Riverpod(keepAlive: true)
Future<TextInputEventType> textInputEventStream(Ref ref, int viewId) async {
  dynamic event =
      await ref.watch(_textInputEventStreamByIdProvider(viewId).future);
  switch (event["type"]) {
    case "enable":
      return TextInputEnable();
    case "disable":
      return TextInputDisable();
    case "commit":
      return TextInputCommit();
    default:
      throw ArgumentError.value(event["type"],
          "Must be 'enable', 'disable', or 'commit'", "event['type']");
  }
}

@Riverpod(keepAlive: true)
class WindowUnmappedStream extends _$WindowUnmappedStream {
  @override
  Stream<int> build() => ref.watch(platformApiProvider).windowUnmappedStream;
}

@Riverpod(keepAlive: true)
class BackendMonitorList extends _$BackendMonitorList {
  bool hasReceivedLayout = false;

  @override
  bool updateShouldNotify(
          IList<BackendMonitor> previous, IList<BackendMonitor> next) =>
      true;

  @override
  IList<BackendMonitor> build() {
    return IList();
  }

  void setAll(List<BackendMonitor> monitors) {
    hasReceivedLayout = true;
    state = monitors.lock;
  }
}

@Riverpod(keepAlive: true)
class PlatformApi extends _$PlatformApi {
  late final surfaceTextures = SurfaceTextureLifetime(unregisterViewTexture);
  final Set<int> _genericToplevelViewIds = <int>{};
  final Map<int, String> _genericToplevelProtocols = <int, String>{};
  final Map<int, BackendWindowInfo> _toplevelWindows =
      <int, BackendWindowInfo>{};

  /// A snapshot of currently mapped toplevel windows.
  List<BackendWindowInfo> get currentOpenWindows =>
      List<BackendWindowInfo>.unmodifiable(state.windowInventorySnapshot);

  /// Emits a new inventory whenever mapped toplevel windows change.
  Stream<BackendWindowInventoryUpdate> get openWindowsUpdates =>
      state.windowInventoryStream;

  /// Groups currently mapped windows by app id (suitable for dock/taskbar grouping).
  Map<String, List<BackendWindowInfo>> groupCurrentOpenWindowsByAppId() {
    return groupBackendWindowsByAppId(currentOpenWindows);
  }

  @override
  PlatformApiState build() {
    final session = PlatformApiState();
    ref.onDispose(session.dispose);
    return session;
  }

  void init() {
    if (identical(PlatformApiState._owner, state)) return;
    if (PlatformApiState._owner != null) {
      throw StateError('The platform channel already has a session.');
    }
    PlatformApiState._owner = state;
    state.platform.setMethodCallHandler((call) async {
      switch (call.method) {
        case "texture_destroyed":
        case "surface_destroyed":
          final id = call.arguments;
          if (id is! int) {
            throw PlatformException(
                code: 'invalid_event',
                message: 'Invalid ${call.method} surface ID');
          }
          _destroySurface(id, textured: call.method == 'texture_destroyed');
          break;
        case "commit_surface":
          _commitSurface(SurfaceCommitEvent.decode(
              EventFields(call.method, call.arguments)));
          break;
        case "commit_toplevel_surface":
        case "map_toplevel_surface":
        case "unmap_toplevel_surface":
        case "map_xdg_surface":
        case "unmap_xdg_surface":
        case "set_title":
        case "set_toplevel_title":
        case "set_app_id":
        case "set_toplevel_app_id":
        case "set_window_state":
        case "set_toplevel_state":
          _applyWindowEvent(
              WindowEvent.decode(EventFields(call.method, call.arguments)));
          break;
        case "map_subsurface":
        case "unmap_subsurface":
          final id =
              EventFields(call.method, call.arguments).field<int>('view_id');
          if (surfaceTextures.isRetired(id)) break;
          final mapped = call.method == 'map_subsurface';
          ref.read(subsurfaceStatesProvider(id).notifier).map(mapped);
          if (!mapped) ref.invalidate(subsurfaceWidgetProvider(id));
          break;
        case "send_text_input_event":
          _sendTextInputEvent(call.arguments);
          break;
        case "interactive_move":
          _interactiveMove(call.arguments);
          break;
        case "interactive_resize":
          _interactiveResize(call.arguments);
          break;
        case "set_window_metadata":
          final event = call.arguments;
          if (event is Map && event["view_id"] is int) {
            final id = event["view_id"] as int;
            if (ref.read(mappedWindowListProvider).contains(id)) {
              final metadata = ClientWindowMetadata.fromMessage(event);
              if (metadata != null) {
                ref.read(windowMetadataProvider.notifier).update(id, metadata);
                _upsertWindowInfo(id);
              }
            }
          }
          break;
        case "set_monitors":
          _setMonitors(call.arguments);
          break;
        default:
          throw PlatformException(
            code: "unknown_method",
            message: "Unknown method ${call.method}",
          );
      }
    });

    _publishWindowInventory(
        changeType: BackendWindowInventoryChangeType.snapshot);
  }

  Future<void> startupComplete() {
    return state.platform.invokeMethod("startup_complete");
  }

  bool _clientInputEnabled = true;
  int _clientInputRevision = 0;

  /// Completes after the native seat has applied the gate and cleared grabs.
  Future<void> setClientInputEnabled(bool enabled) async {
    final revision = ++_clientInputRevision;
    final owner = ref;
    final session = state;
    // A shell may host a preview in another overlay using this container.
    // Notify after the current widget update, including on manager detach.
    scheduleMicrotask(() {
      if (owner.mounted && revision == _clientInputRevision) {
        session.previewsVisible.value = false;
      }
    });
    _clientInputEnabled = false;
    await state.platform.invokeMethod('set_client_input_enabled', enabled);
    if (owner.mounted && revision == _clientInputRevision) {
      _clientInputEnabled = enabled;
      session.previewsVisible.value = enabled;
    }
  }

  Future<void> pointerHoversView(int viewId, Offset position) {
    if (!_clientInputEnabled) return Future<void>.value();
    return state.platform.invokeMethod("pointer_hover", {
      "view_id": viewId,
      "x": position.dx,
      "y": position.dy,
    });
  }

  Future<void> sendMouseButtonEventToView(int button, bool isPressed) {
    if (!_clientInputEnabled) return Future<void>.value();
    // One might find surprising that the view id is not sent to the platform. This is because the view id is only sent
    // when the pointer moves, and when a button event happens, the platform already knows which view it hovers.
    return state.platform.invokeMethod("mouse_button_event", {
      "button": button,
      "is_pressed": isPressed,
    });
  }

  Future<void> pointerExitsView() {
    return state.platform.invokeMethod("pointer_exit");
  }

  Future<void> activateWindow(int viewId, bool activate) {
    if (!_clientInputEnabled && activate) return Future<void>.value();
    return state.platform.invokeMethod('activate_window', [viewId, activate]);
  }

  Future<void> changeWindowVisibility(int viewId, bool visible) {
    return state.platform.invokeMethod('change_window_visibility', {
      "view_id": viewId,
      "visible": visible,
    });
  }

  Future<void> unregisterViewTexture(int textureId) {
    return state.platform.invokeMethod('unregister_view_texture', textureId);
  }

  Future<void> touchDown(int viewId, int touchId, Offset position) {
    if (!_clientInputEnabled) return Future<void>.value();
    return state.platform.invokeMethod('touch_down', {
      "view_id": viewId,
      "touch_id": touchId,
      "x": position.dx,
      "y": position.dy,
    });
  }

  Future<void> touchMotion(int touchId, Offset position) {
    if (!_clientInputEnabled) return Future<void>.value();
    return state.platform.invokeMethod('touch_motion', {
      "touch_id": touchId,
      "x": position.dx,
      "y": position.dy,
    });
  }

  Future<void> touchUp(int touchId) {
    if (!_clientInputEnabled) return Future<void>.value();
    return state.platform.invokeMethod('touch_up', {
      "touch_id": touchId,
    });
  }

  Future<void> touchCancel(int touchId) {
    if (!_clientInputEnabled) return Future<void>.value();
    return state.platform.invokeMethod('touch_cancel', {
      "touch_id": touchId,
    });
  }

  Future<void> insertText(int viewId, String text) {
    if (!_clientInputEnabled && viewId != 0) return Future<void>.value();
    return state.platform.invokeMethod('insert_text', {
      "view_id": viewId,
      "text": text,
    });
  }

  Future<void> emulateKeyCode(int viewId, int keyCode) {
    if (!_clientInputEnabled && viewId != 0) return Future<void>.value();
    return state.platform.invokeMethod('emulate_keycode', {
      "view_id": viewId,
      "keycode": keyCode,
    });
  }

  Future<void> startWindowsMaximized(bool value) {
    return state.platform.invokeMethod("start_windows_maximized", value);
  }

  Future<void> maximizedWindowSize(int width, int height, {int? viewId}) {
    return state.platform.invokeMethod("maximized_window_size", {
      if (viewId != null) "view_id": viewId,
      "width": width,
      "height": height,
    });
  }

  Future<void> maximizeWindow(int viewId, bool value) {
    return state.platform.invokeMethod("maximize_window", {
      "view_id": viewId,
      "value": value,
    });
  }

  Future<void> setFocusedOutput(String? monitorId) {
    return state.platform.invokeMethod('set_focused_output', {'id': monitorId});
  }

  Future<void> setWindowResizing(int viewId, bool resizing) {
    return state.platform.invokeMethod('set_window_resizing', {
      'view_id': viewId,
      'resizing': resizing,
    });
  }

  Future<void> resizeWindow(
    int viewId,
    int width,
    int height, {
    double? x,
    double? y,
  }) {
    final args = <String, Object>{
      "view_id": viewId,
      "width": width,
      "height": height,
    };
    if (x != null) {
      args["x"] = x;
    }
    if (y != null) {
      args["y"] = y;
    }
    return state.platform.invokeMethod("resize_window", args);
  }

  Stream<TextInputEventType> getTextInputEventsForViewId(int viewId) {
    return state.textInputEventsStream
        .where((event) => event["view_id"] == viewId)
        .map((event) {
      switch (event["type"]) {
        case "enable":
          return TextInputEnable();
        case "disable":
          return TextInputDisable();
        case "commit":
          return TextInputCommit();
        default:
          throw ArgumentError.value(event["type"],
              "Must be 'enable', 'disable', or 'commit'", "event['type']");
      }
    });
  }

  Future<void> closeView(int viewId) {
    return state.platform.invokeMethod("close_window", {
      "view_id": viewId,
    });
  }

  Future<AuthenticationResponse> unlockSession(String password) async {
    Map<String, dynamic>? response =
        await state.platform.invokeMapMethod("unlock_session", {
      "password": password,
    });
    if (response == null) {
      return AuthenticationResponse(false, "");
    }
    return AuthenticationResponse(
        response["success"] as bool, response["message"] as String);
  }

  /// The display will not generate frame events anymore if it's disabled, meaning that rendering is stopped.
  Future<void> enableDisplay(bool enable) async {
    return state.platform.invokeMethod("enable_display", {
      "enable": enable,
    });
  }

  Future<void> requestMonitorsSnapshot() {
    return state.platform.invokeMethod("request_monitors_snapshot");
  }

  void _destroySurface(int id, {required bool textured}) {
    if (surfaceTextures.isRetired(id)) return;
    _unmapToplevelView(id);
    if (ref.exists(subsurfaceStatesProvider(id))) {
      ref.read(subsurfaceStatesProvider(id).notifier).map(false);
    }
    if (ref.read(popupStackChildrenProvider).contains(id)) {
      ref.read(xdgPopupStatesProvider(id).notifier).unmap();
    }
    final owner = ref;
    surfaceTextures.retire(id, textured: textured, onReleased: () {
      scheduleMicrotask(() {
        if (!owner.mounted) return;
        _genericToplevelViewIds.remove(id);
        _genericToplevelProtocols.remove(id);
        ref.invalidate(surfacePresentationProvider(id));
        ref.invalidate(surfaceWidgetProvider(id));
        ref.invalidate(subsurfaceWidgetProvider(id));
        ref.invalidate(popupWidgetProvider(id));
        ref.invalidate(xdgToplevelSurfaceWidgetProvider(id));
        ref.invalidate(surfaceStatesProvider(id));
        ref.invalidate(subsurfaceStatesProvider(id));
        ref.invalidate(xdgSurfaceStatesProvider(id));
        ref.invalidate(xdgPopupStatesProvider(id));
        ref.invalidate(xdgToplevelStatesProvider(id));
      });
    });
  }

  void _commitSurface(SurfaceCommitEvent event) {
    final id = event.id;
    if (surfaceTextures.isRetired(id)) return;
    for (final child in [...event.below, ...event.above]) {
      ref
          .read(subsurfaceStatesProvider(child.id).notifier)
          .commit(position: child.position);
    }

    ref.read(surfaceStatesProvider(id).notifier).commit(
      role: event.role,
      textureId: event.texture,
      surfacePosition: event.bounds.topLeft,
      surfaceSize: event.bounds.size,
      scale: event.scale,
      bufferSourceBox: event.source,
      bufferSize: event.buffer,
      inputRegion: event.input,
      opaqueRects: event.opaqueRects,
      subsurfacesBelow: [for (final child in event.below) child.id],
      subsurfacesAbove: [for (final child in event.above) child.id],
    );
    if (event.xdg case final xdg?) {
      ref
          .read(xdgSurfaceStatesProvider(id).notifier)
          .commit(role: xdg.role, visibleBounds: xdg.bounds);
    }
    if (event.popup case final popup?) {
      ref
          .read(xdgPopupStatesProvider(id).notifier)
          .commit(parentViewId: popup.parent, position: popup.position);
    }
    if (_genericToplevelViewIds.contains(id)) return;
    if (event.decoration == null &&
        event.title == null &&
        event.appId == null) {
      return;
    }
    final top = ref.read(xdgToplevelStatesProvider(id).notifier);
    if (event.decoration case final value?) top.setDecoration(value);
    if (event.title case final value?) top.setTitle(value);
    if (event.appId case final value?) top.setAppId(value);
    if (event.title != null || event.appId != null) {
      _upsertWindowInfo(id, title: event.title, appId: event.appId);
    }
  }

  void _sendTextInputEvent(dynamic event) {
    state.textInputEventsSink.add(event);
  }

  void _applyWindowEvent(WindowEvent event) {
    final id = event.id;
    if (surfaceTextures.isRetired(id)) return;
    if (event.generic) {
      _genericToplevelViewIds.add(id);
      if (event.protocol case final protocol? when protocol.isNotEmpty) {
        _genericToplevelProtocols[id] = protocol;
      }
    } else if (_genericToplevelViewIds.contains(id)) {
      return;
    }

    switch (event.kind) {
      case WindowEventKind.map:
      case WindowEventKind.unmap:
        final mapped = event.kind == WindowEventKind.map;
        if (!event.generic) {
          final knownRole = ref.read(xdgSurfaceStatesProvider(id)).role;
          final role =
              knownRole == XdgSurfaceRole.none ? event.role : knownRole;
          if (role == XdgSurfaceRole.popup) {
            final popup = ref.read(xdgPopupStatesProvider(id).notifier);
            mapped ? popup.map() : popup.unmap();
            return;
          }
          if (role != XdgSurfaceRole.toplevel) return;
        }
        if (mapped) {
          if (event.allowResize case final value?) {
            ref
                .read(xdgToplevelStatesProvider(id).notifier)
                .setAllowResize(value);
          }
          _ensureToplevelRole(id);
          _mapToplevelView(id);
        } else {
          _unmapToplevelView(id);
        }

      case WindowEventKind.commit:
        final bounds = event.bounds;
        if (bounds == null) {
          _ensureToplevelRole(id);
        } else {
          ref.read(xdgSurfaceStatesProvider(id).notifier).commit(
                role: XdgSurfaceRole.toplevel,
                visibleBounds:
                    isXwaylandView(id) ? Offset.zero & bounds.size : bounds,
              );
        }
        if (event.decoration case final value?) {
          ref.read(xdgToplevelStatesProvider(id).notifier).setDecoration(value);
        }
        _applyWindowMetadata(event);

      case WindowEventKind.title:
      case WindowEventKind.appId:
        _applyWindowMetadata(event);

      case WindowEventKind.state:
        ref.read(xdgToplevelStatesProvider(id).notifier).setWindowState(
            visible: event.visible!,
            maximized: event.maximized!,
            fullscreen: event.fullscreen);
        _upsertWindowInfo(id,
            visible: event.visible,
            maximized: event.maximized,
            fullscreen: event.fullscreen,
            protocol: event.protocol);
    }
  }

  void _applyWindowMetadata(WindowEvent event) {
    final top = ref.read(xdgToplevelStatesProvider(event.id).notifier);
    if (event.allowResize case final value?) top.setAllowResize(value);
    if (event.title case final value?) top.setTitle(value);
    if (event.appId case final value?) top.setAppId(value);
    _upsertWindowInfo(event.id,
        title: event.title, appId: event.appId, protocol: event.protocol);
  }

  bool isXwaylandView(int viewId) =>
      _genericToplevelProtocols[viewId] == "xwayland";

  void _mapToplevelView(int viewId) {
    final alreadyMapped = ref.read(mappedWindowListProvider).contains(viewId);
    ref.read(mappedWindowListProvider.notifier).add(viewId);
    _upsertWindowInfo(
      viewId,
      changeType: BackendWindowInventoryChangeType.mapped,
    );
    if (!alreadyMapped) {
      state.windowMappedSink.add(viewId);
    }
  }

  void _unmapToplevelView(int viewId) {
    final wasMapped = ref.read(mappedWindowListProvider).contains(viewId);
    ref.read(mappedWindowListProvider.notifier).remove(viewId);
    ref.read(windowMetadataProvider.notifier).remove(viewId);
    _removeWindowInfo(viewId);
    if (wasMapped) {
      ref.read(xdgToplevelStatesProvider(viewId).notifier).setAllowResize(true);
      state.windowUnmappedSink.add(viewId);
    }
  }

  BackendWindowInfo _fallbackWindowInfo(int viewId) {
    final toplevel = ref.read(xdgToplevelStatesProvider(viewId));
    return BackendWindowInfo(
      viewId: viewId,
      protocol: _genericToplevelProtocols[viewId] ?? "xdg",
      title: toplevel.title,
      appId: toplevel.appId,
      visible: toplevel.visible,
      maximized: toplevel.maximized,
      fullscreen: toplevel.fullscreen,
      allowResize: toplevel.allowResize,
    );
  }

  void _upsertWindowInfo(
    int viewId, {
    String? protocol,
    String? title,
    String? appId,
    bool? visible,
    bool? maximized,
    bool? fullscreen,
    BackendWindowInventoryChangeType changeType =
        BackendWindowInventoryChangeType.updated,
  }) {
    final isMapped = ref.read(mappedWindowListProvider).contains(viewId);
    if (!isMapped && changeType != BackendWindowInventoryChangeType.mapped) {
      return;
    }

    final previous = _toplevelWindows[viewId];
    final fallback = _fallbackWindowInfo(viewId);
    final next = BackendWindowInfo(
      viewId: viewId,
      protocol: protocol ?? previous?.protocol ?? fallback.protocol,
      title: title ?? previous?.title ?? fallback.title,
      appId: appId ?? previous?.appId ?? fallback.appId,
      visible: visible ?? previous?.visible ?? fallback.visible,
      maximized: maximized ?? previous?.maximized ?? fallback.maximized,
      fullscreen: fullscreen ?? previous?.fullscreen ?? fallback.fullscreen,
      allowResize: fallback.allowResize,
      metadata: ref.read(windowMetadataProvider)[viewId] ??
          const ClientWindowMetadata(),
    );
    if (previous == next) {
      return;
    }
    _toplevelWindows[viewId] = next;
    _publishWindowInventory(changeType: changeType, changedViewId: viewId);
  }

  void _removeWindowInfo(int viewId) {
    final removed = _toplevelWindows.remove(viewId);
    if (removed == null) {
      return;
    }
    _publishWindowInventory(
      changeType: BackendWindowInventoryChangeType.unmapped,
      changedViewId: viewId,
    );
  }

  void _publishWindowInventory({
    required BackendWindowInventoryChangeType changeType,
    int? changedViewId,
  }) {
    final mappedWindowIds = ref.read(mappedWindowListProvider);
    final mappedWindowSet = mappedWindowIds.toSet();
    _toplevelWindows
        .removeWhere((viewId, _) => !mappedWindowSet.contains(viewId));

    final windows = List<BackendWindowInfo>.unmodifiable(
      mappedWindowIds.map((viewId) {
        final existing = _toplevelWindows[viewId];
        if (existing != null) {
          return existing;
        }
        final created = _fallbackWindowInfo(viewId);
        _toplevelWindows[viewId] = created;
        return created;
      }),
    );

    state.windowInventorySnapshot = windows;
    state.windowInventorySink.add(
      BackendWindowInventoryUpdate(
        changeType: changeType,
        changedViewId: changedViewId,
        windows: windows,
      ),
    );
  }

  void _ensureToplevelRole(int viewId) {
    final current = ref.read(xdgSurfaceStatesProvider(viewId));
    if (current.role == XdgSurfaceRole.toplevel) {
      return;
    }
    ref.read(xdgSurfaceStatesProvider(viewId).notifier).commit(
          role: XdgSurfaceRole.toplevel,
          visibleBounds: current.visibleBounds,
        );
  }

  void _interactiveMove(dynamic event) {
    int viewId = event["view_id"];
    ref
        .read(xdgToplevelStatesProvider(viewId).notifier)
        .requestInteractiveMove();
  }

  void _interactiveResize(dynamic event) {
    int viewId = event["view_id"];
    int edge = event["edge"];
    ResizeEdge resizeEdge = ResizeEdge.fromInt(edge);
    ref
        .read(xdgToplevelStatesProvider(viewId).notifier)
        .requestInteractiveResize(resizeEdge);
  }

  void _setMonitors(dynamic event) {
    final mapped = <BackendMonitor>[];
    if (event is List<dynamic>) {
      for (final monitor in event) {
        if (monitor is! Map) {
          continue;
        }
        final dynamic id = monitor["id"];
        final dynamic x = monitor["x"];
        final dynamic y = monitor["y"];
        final dynamic width = monitor["width"];
        final dynamic height = monitor["height"];
        final dynamic isPrimary = monitor["is_primary"];
        if (id == null ||
            x == null ||
            y == null ||
            width == null ||
            height == null) {
          continue;
        }

        mapped.add(
          BackendMonitor(
            id: id.toString(),
            bounds: Rect.fromLTWH(
              (x as num).toDouble(),
              (y as num).toDouble(),
              (width as num).toDouble(),
              (height as num).toDouble(),
            ),
            isPrimary: isPrimary == true,
          ),
        );
      }
    }
    ref.read(backendMonitorListProvider.notifier).setAll(mapped);
  }

  Future<void> hideKeyboard(int viewId) {
    return state.platform.invokeMethod('hide_keyboard', {
      "view_id": viewId,
    });
  }

  Future<void> setCursorVisible(bool visible) {
    return state.platform.invokeMethod('set_cursor_visible', visible);
  }

  Future<void> lockCursor(bool locked) {
    return state.platform.invokeMethod('lock_cursor', locked);
  }
}

class PlatformApiState {
  static PlatformApiState? _owner;
  final previewsVisible = ValueNotifier(true);

  final _textInputEventsStreamController =
      StreamController<dynamic>.broadcast();
  late final Stream<dynamic> textInputEventsStream;
  late final Sink<dynamic> textInputEventsSink;

  MethodChannel platform = const MethodChannel('platform');

  final _windowMappedController = StreamController<int>.broadcast();
  late final Stream<int> windowMappedStream;
  late final Sink<int> windowMappedSink;

  final _windowUnmappedController = StreamController<int>.broadcast();
  late final Stream<int> windowUnmappedStream;
  late final Sink<int> windowUnmappedSink;

  final _windowInventoryController =
      StreamController<BackendWindowInventoryUpdate>.broadcast();
  late final Stream<BackendWindowInventoryUpdate> windowInventoryStream;
  late final Sink<BackendWindowInventoryUpdate> windowInventorySink;
  List<BackendWindowInfo> windowInventorySnapshot = const [];

  PlatformApiState() {
    textInputEventsStream = _textInputEventsStreamController.stream;
    textInputEventsSink = _textInputEventsStreamController.sink;
    windowMappedStream = _windowMappedController.stream;
    windowMappedSink = _windowMappedController.sink;
    windowUnmappedStream = _windowUnmappedController.stream;
    windowUnmappedSink = _windowUnmappedController.sink;
    windowInventoryStream = _windowInventoryController.stream;
    windowInventorySink = _windowInventoryController.sink;
  }

  void dispose() {
    if (identical(_owner, this)) {
      platform.setMethodCallHandler(null);
      _owner = null;
    }
    previewsVisible.dispose();
    _windowMappedController.close();
    _windowUnmappedController.close();
    _windowInventoryController.close();
    _textInputEventsStreamController.close();
  }
}

enum BackendWindowInventoryChangeType {
  snapshot,
  mapped,
  updated,
  unmapped,
}

@immutable
class BackendWindowInfo {
  const BackendWindowInfo({
    required this.viewId,
    required this.protocol,
    required this.title,
    required this.appId,
    required this.visible,
    required this.maximized,
    this.fullscreen = false,
    this.allowResize = true,
    this.metadata = const ClientWindowMetadata(),
  });

  final ClientWindowMetadata metadata;
  final int viewId;
  final String protocol;
  final String title;
  final String appId;
  final bool visible;
  final bool maximized;
  final bool fullscreen;
  final bool allowResize;

  bool get hasAppId => appId.trim().isNotEmpty;

  /// Intended as the icon lookup key for a DE (desktop-entry/app-id based).
  String? get iconLookupAppId => hasAppId ? appId : null;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is BackendWindowInfo &&
        other.viewId == viewId &&
        other.protocol == protocol &&
        other.title == title &&
        other.appId == appId &&
        other.visible == visible &&
        other.maximized == maximized &&
        other.fullscreen == fullscreen &&
        other.allowResize == allowResize &&
        identical(other.metadata, metadata);
  }

  @override
  int get hashCode => Object.hash(
    viewId,
    protocol,
    title,
    appId,
    visible,
    maximized,
    fullscreen,
    allowResize,
    metadata,
  );
}

@immutable
class BackendWindowInventoryUpdate {
  const BackendWindowInventoryUpdate({
    required this.changeType,
    required this.changedViewId,
    required this.windows,
  });

  final BackendWindowInventoryChangeType changeType;
  final int? changedViewId;
  final List<BackendWindowInfo> windows;

  /// Groups mapped windows by `appId`; windows without app id are excluded.
  Map<String, List<BackendWindowInfo>> get groupedByAppId {
    return groupBackendWindowsByAppId(windows);
  }
}

/// Groups windows by normalized app id for dock/taskbar app grouping.
Map<String, List<BackendWindowInfo>> groupBackendWindowsByAppId(
  Iterable<BackendWindowInfo> windows,
) {
  final grouped = <String, List<BackendWindowInfo>>{};
  for (final window in windows) {
    final normalized = window.appId.trim().toLowerCase();
    if (normalized.isEmpty) {
      continue;
    }
    grouped.putIfAbsent(normalized, () => <BackendWindowInfo>[]).add(window);
  }
  return grouped;
}

class BackendMonitor {
  const BackendMonitor({
    required this.id,
    required this.bounds,
    required this.isPrimary,
  });

  final String id;
  final Rect bounds;
  final bool isPrimary;
}

abstract class TextInputEventType {}

class TextInputEnable extends TextInputEventType {}

class TextInputDisable extends TextInputEventType {}

class TextInputCommit extends TextInputEventType {}

class AuthenticationResponse {
  AuthenticationResponse(this.success, this.message);

  bool success;
  String message;
}
