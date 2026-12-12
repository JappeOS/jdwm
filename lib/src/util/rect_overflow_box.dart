import 'package:flutter/widgets.dart';

/// Displays a surface in a viewport whose origin is [rect.topLeft] in
/// surface-local coordinates. Callers control clipping outside the viewport.
class RectOverflowBox extends StatelessWidget {
  final Widget child;
  final Rect rect;

  const RectOverflowBox({
    super.key,
    required this.rect,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox.fromSize(
      size: rect.size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // Leave both axes unsized so the surface keeps its committed size,
          // including any shadow margins outside the window geometry.
          Positioned(left: -rect.left, top: -rect.top, child: child),
        ],
      ),
    );
  }
}
