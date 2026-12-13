import 'package:jdwm/src/ui/common/surface_presentation.dart';
import 'package:jdwm/src/backend/platform_api.dart';
import 'package:flutter/material.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:jdwm/src/ui/common/subsurface.dart';

part 'subsurface_state.freezed.dart';

part 'subsurface_state.g.dart';

@riverpod
Subsurface subsurfaceWidget(Ref ref, int viewId) {
  return Subsurface(
    key: ref.watch(surfacePresentationProvider(viewId)).subsurfaceKey,
    viewId: viewId,
  );
}

@freezed
abstract class SubsurfaceState with _$SubsurfaceState {
  const factory SubsurfaceState({
    required Offset position, // relative to the parent
    required bool mapped,
  }) = _SubsurfaceState;
}

@riverpod
class SubsurfaceStates extends _$SubsurfaceStates {
  @override
  SubsurfaceState build(int viewId) {
    retainSurfaceState(ref, viewId);
    return const SubsurfaceState(mapped: false, position: Offset.zero);
  }

  void commit({required Offset position}) {
    state = state.copyWith(position: position);
  }

  void map(bool value) {
    state = state.copyWith(mapped: value);
  }
}
