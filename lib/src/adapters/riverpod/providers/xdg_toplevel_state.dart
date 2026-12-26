import 'package:jdwm/src/ui/common/surface_presentation.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:jdwm/src/backend/platform_api.dart';
import 'package:jdwm/src/core/models/resize.dart';
import 'package:jdwm/src/core/models/toplevel_decoration.dart';
import 'package:jdwm/src/ui/common/xdg_toplevel_surface.dart';

part 'xdg_toplevel_state.freezed.dart';

part 'xdg_toplevel_state.g.dart';

@riverpod
XdgToplevelSurface xdgToplevelSurfaceWidget(Ref ref, int viewId) {
  return XdgToplevelSurface(
    key: ref.watch(surfacePresentationProvider(viewId)).xdgKey,
    viewId: viewId,
  );
}

@freezed
abstract class XdgToplevelState with _$XdgToplevelState {
  const factory XdgToplevelState({
    required bool visible,
    required bool maximized,
    @Default(false) bool fullscreen,
    @Default(true) bool allowResize,
    required Object interactiveMoveRequested,
    required ResizeEdgeObject interactiveResizeRequested,
    required ToplevelDecoration decoration,
    required String title,
    required String appId,
  }) = _XdgToplevelState;
}

@riverpod
class XdgToplevelStates extends _$XdgToplevelStates {
  @override
  XdgToplevelState build(int viewId) {
    retainSurfaceState(ref, viewId);
    return XdgToplevelState(
        visible: true,
        maximized: false,
        title: '',
        appId: '',
        interactiveMoveRequested: Object(),
        interactiveResizeRequested: ResizeEdgeObject(ResizeEdge.top),
        decoration: ToplevelDecoration.none);
  }

  void setWindowState(
      {required bool visible, required bool maximized, bool? fullscreen}) {
    state = state.copyWith(
        visible: visible,
        maximized: maximized,
        fullscreen: fullscreen ?? state.fullscreen);
  }

  void requestInteractiveMove() {
    state = state.copyWith(interactiveMoveRequested: Object());
  }

  void setAllowResize(bool value) {
    if (state.allowResize == value) return;
    state = state.copyWith(allowResize: value);
  }

  void requestInteractiveResize(ResizeEdge edge) {
    state = state.copyWith(interactiveResizeRequested: ResizeEdgeObject(edge));
  }

  void setDecoration(ToplevelDecoration decoration) {
    state = state.copyWith(decoration: decoration);
  }

  void setTitle(String title) {
    state = state.copyWith(title: title);
  }

  void setAppId(String appId) {
    state = state.copyWith(appId: appId);
  }
}
