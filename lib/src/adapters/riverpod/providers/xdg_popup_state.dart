import 'package:jdwm/src/ui/common/surface_presentation.dart';
import 'package:jdwm/src/backend/platform_api.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:jdwm/src/ui/common/popup_stack.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:jdwm/src/ui/common/popup.dart';

part 'xdg_popup_state.freezed.dart';

part 'xdg_popup_state.g.dart';

@riverpod
Popup popupWidget(Ref ref, int viewId) {
  return Popup(
    key: ref.watch(surfacePresentationProvider(viewId)).xdgKey,
    viewId: viewId,
  );
}

@freezed
abstract class XdgPopupState with _$XdgPopupState {
  const factory XdgPopupState({
    required int parentViewId,
    required Offset position,
    required bool isClosing,
  }) = _XdgPopupState;
}

@riverpod
class XdgPopupStates extends _$XdgPopupStates {
  @override
  XdgPopupState build(int viewId) {
    retainSurfaceState(ref, viewId);
    return const XdgPopupState(
        parentViewId: -1, position: Offset.zero, isClosing: false);
  }

  void commit({
    required int parentViewId,
    required Offset position,
  }) {
    state = state.copyWith(parentViewId: parentViewId, position: position);
  }

  set parentViewId(int value) {
    state = state.copyWith(parentViewId: value);
  }

  set position(Offset value) {
    state = state.copyWith(position: value);
  }

  int _generation = 0;

  void map() {
    ++_generation;
    state = state.copyWith(isClosing: false);
    ref.read(popupStackChildrenProvider.notifier).add(viewId);
  }

  void unmap() {
    if (state.isClosing) return;
    state = state.copyWith(isClosing: true);
    if (ref
            .read(surfacePresentationProvider(viewId))
            .animationsKey
            .currentState ==
        null) {
_finishClose(_generation);
}
  }

  VoidCallback closeCompletion() {
    final generation = _generation;
    return () => _finishClose(generation);
  }

  void _finishClose(int generation) {
    if (ref.mounted && generation == _generation && state.isClosing) {
      ref.read(popupStackChildrenProvider.notifier).remove(viewId);
    }
  }
}
