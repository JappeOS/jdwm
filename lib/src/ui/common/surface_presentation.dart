import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../backend/platform_api.dart';
import 'popup.dart';

final surfacePresentationProvider =
    Provider.autoDispose.family<SurfacePresentation, int>((ref, viewId) {
  retainSurfaceState(ref, viewId);
  final presentation = SurfacePresentation();
  ref.onDispose(presentation.dispose);
  return presentation;
});

class SurfacePresentation {
  late final surfaceKey = GlobalKey();
  late final subsurfaceKey = GlobalKey();
  late final xdgKey = GlobalKey();
  late final popupAnchor = LayerLink();
  late final animationsKey = GlobalKey<AnimationsState>();
  FocusNode? _focusNode;

  FocusNode get focusNode => _focusNode ??= FocusNode();

  void dispose() {
    _focusNode?.dispose();
  }
}
