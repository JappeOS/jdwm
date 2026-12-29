import 'package:jdwm/src/ui/common/surface_presentation.dart';
import 'package:jdwm/src/backend/platform_api.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:jdwm/src/core/models/surface_role.dart';
import 'package:jdwm/src/ui/common/surface.dart';

part 'surface_state.freezed.dart';

part 'surface_state.g.dart';

@riverpod
Surface surfaceWidget(Ref ref, int viewId) {
  return Surface(
    key: ref.watch(surfacePresentationProvider(viewId)).surfaceKey,
    viewId: viewId,
  );
}

@freezed
abstract class SurfaceState with _$SurfaceState {
  const factory SurfaceState({
    required SurfaceRole role,
    required int viewId,
    required int textureId,
    required Offset surfacePosition,
    required Size surfaceSize,
    required double scale,
    required Rect bufferSourceBox,
    required Size bufferSize,
    required List<int> subsurfacesBelow,
    required List<int> subsurfacesAbove,
    required Rect inputRegion,
    @Default(<Rect>[]) List<Rect> opaqueRects,
  }) = _SurfaceState;
}

@riverpod
class SurfaceStates extends _$SurfaceStates {
  @override
  SurfaceState build(int viewId) {
    retainSurfaceState(ref, viewId);
    return SurfaceState(
        viewId: viewId,
        role: SurfaceRole.none,
        textureId: -1,
        surfacePosition: Offset.zero,
        surfaceSize: Size.zero,
        scale: 1,
        bufferSourceBox: Rect.zero,
        bufferSize: Size.zero,
        subsurfacesBelow: [],
        subsurfacesAbove: [],
        inputRegion: Rect.zero);
  }

  void commit({
    required SurfaceRole role,
    required int textureId,
    required Offset surfacePosition,
    required Size surfaceSize,
    required double scale,
    required Rect bufferSourceBox,
    required Size bufferSize,
    required List<int> subsurfacesBelow,
    required List<int> subsurfacesAbove,
    required Rect inputRegion,
    List<Rect> opaqueRects = const [],
  }) {
    state = state.copyWith(
        role: role,
        textureId: textureId,
        surfacePosition: surfacePosition,
        surfaceSize: surfaceSize,
        scale: scale,
        bufferSourceBox: bufferSourceBox,
        bufferSize: bufferSize,
        subsurfacesBelow: subsurfacesBelow,
        subsurfacesAbove: subsurfacesAbove,
        inputRegion: inputRegion,
        opaqueRects: listEquals(state.opaqueRects, opaqueRects)
            ? state.opaqueRects
            : opaqueRects);
  }
}
