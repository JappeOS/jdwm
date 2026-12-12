import 'package:jdwm/src/backend/platform_api.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:jdwm/src/ui/common/popup_stack.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:jdwm/src/ui/common/popup.dart';
import 'package:jdwm/src/adapters/riverpod/providers/xdg_surface_state.dart';
import 'package:jdwm/src/core/controllers/xdg_popup_controller.dart';

part 'xdg_popup_state.freezed.dart';

part 'xdg_popup_state.g.dart';

final xdgPopupControllerProvider = Provider<XdgPopupController>(
  (ref) => const XdgPopupController(),
);

@riverpod
Popup popupWidget(Ref ref, int viewId) {
  return Popup(
    key: ref.watch(
        xdgSurfaceStatesProvider(viewId).select((state) => state.widgetKey)),
    viewId: viewId,
  );
}

@freezed
abstract class XdgPopupState with _$XdgPopupState {
  const factory XdgPopupState({
    required int parentViewId,
    required Offset position,
    required GlobalKey<AnimationsState> animationsKey,
    required bool isClosing,
  }) = _XdgPopupState;
}

@riverpod
class XdgPopupStates extends _$XdgPopupStates {
  @override
  XdgPopupState build(int viewId) {
    retainSurfaceState(ref, viewId);
    return _fromSnapshot(
      ref.read(xdgPopupControllerProvider).initial(
            animationsKey: GlobalKey<AnimationsState>(),
          ),
    );
  }

  void commit({
    required int parentViewId,
    required Offset position,
  }) {
    state = _fromSnapshot(
      ref.read(xdgPopupControllerProvider).commit(_toSnapshot(state),
          parentViewId: parentViewId, position: position),
    );
  }

  set parentViewId(int value) {
    state = _fromSnapshot(
      ref
          .read(xdgPopupControllerProvider)
          .setParentViewId(_toSnapshot(state), value),
    );
  }

  set position(Offset value) {
    state = _fromSnapshot(
      ref
          .read(xdgPopupControllerProvider)
          .setPosition(_toSnapshot(state), value),
    );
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
    if (state.animationsKey.currentState == null) _finishClose(_generation);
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

  XdgPopupSnapshot _toSnapshot(XdgPopupState s) {
    return XdgPopupSnapshot(
      parentViewId: s.parentViewId,
      position: s.position,
      animationsKey: s.animationsKey,
      isClosing: s.isClosing,
    );
  }

  XdgPopupState _fromSnapshot(XdgPopupSnapshot s) {
    return XdgPopupState(
      parentViewId: s.parentViewId,
      position: s.position,
      animationsKey: s.animationsKey as GlobalKey<AnimationsState>,
      isClosing: s.isClosing,
    );
  }
}
