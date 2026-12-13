import 'package:jdwm/src/backend/platform_api.dart';
import 'package:flutter/material.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:jdwm/src/adapters/riverpod/providers/xdg_popup_state.dart';
import 'package:jdwm/src/core/models/xdg_surface_role.dart';

part 'xdg_surface_state.freezed.dart';

part 'xdg_surface_state.g.dart';

@freezed
abstract class XdgSurfaceState with _$XdgSurfaceState {
  const factory XdgSurfaceState({
    required XdgSurfaceRole role,
    required Rect visibleBounds,
    required List<int> popups,
  }) = _XdgSurfaceState;
}

@riverpod
class XdgSurfaceStates extends _$XdgSurfaceStates {
  @override
  XdgSurfaceState build(int viewId) {
    retainSurfaceState(ref, viewId);
    return const XdgSurfaceState(
        role: XdgSurfaceRole.none, visibleBounds: Rect.zero, popups: []);
  }

  void commit({
    required XdgSurfaceRole role,
    required Rect visibleBounds,
  }) {
    state = state.copyWith(role: role, visibleBounds: visibleBounds);
  }

  void addPopup(int viewId) {
    state = state.copyWith(popups: [...state.popups, viewId]);
    ref.read(xdgPopupStatesProvider(viewId).notifier).parentViewId =
        this.viewId;
  }

  void removePopup(int viewId) {
    state = state.copyWith(popups: [
      for (final id in state.popups)
        if (id != viewId) id
    ]);
  }
}
