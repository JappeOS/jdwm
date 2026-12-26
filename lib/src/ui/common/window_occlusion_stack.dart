import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:jdwm/src/util/flutter_frame_trace.dart';
import 'package:jdwm/src/util/window_occlusion.dart';
import 'content_sized_window.dart';
import 'window_backdrop.dart';
import 'window_motion.dart';

/// Retain stationary window layers, but propagate layout/paint changes to the
/// stack which owns their visibility masks (including ancestor-only moves).
class WindowPaintBoundary extends SingleChildRenderObjectWidget {
  final bool outgoing;

  const WindowPaintBoundary({
    super.key,
    this.outgoing = false,
    required super.child,
  });

  @override
  _WindowPaintBoundary createRenderObject(BuildContext context) =>
      _WindowPaintBoundary(outgoing);

  @override
  void updateRenderObject(
      BuildContext context, _WindowPaintBoundary renderObject) {
    renderObject.outgoing = outgoing;
  }
}

class _WindowPaintBoundary extends RenderRepaintBoundary {
  bool _outgoing;

  _WindowPaintBoundary(this._outgoing);

  bool get outgoing => _outgoing;

  set outgoing(bool value) {
    if (_outgoing == value) return;
    _outgoing = value;
    markNeedsPaint();
  }

  @override
  void markNeedsPaint() {
    super.markNeedsPaint();
    RenderObject? ancestor = parent;
    while (ancestor != null) {
      if (ancestor is WindowOcclusionOwner) {
        (ancestor as WindowOcclusionOwner).invalidateOcclusion();
        return;
      }
      ancestor = ancestor.parent;
    }
  }
}

/// Keeps every window mounted and hit-testable; only its paint is occluded.
class WindowOcclusionStack extends Stack {
  const WindowOcclusionStack(
      {super.key, required this.contentKeys, required super.children})
      : super(clipBehavior: Clip.none);

  final List<GlobalKey?> contentKeys;

  @override
  RenderWindowOcclusionStack createRenderObject(BuildContext context) =>
      RenderWindowOcclusionStack(contentKeys, Directionality.of(context));

  @override
  void updateRenderObject(
      BuildContext context, RenderWindowOcclusionStack renderObject) {
    super.updateRenderObject(context, renderObject);
    renderObject.contentKeys = contentKeys;
  }
}

class RenderWindowOcclusionStack extends RenderStack
    implements WindowOcclusionOwner {
  RenderWindowOcclusionStack(this._contentKeys, TextDirection direction)
      : super(textDirection: direction, clipBehavior: Clip.none);

  List<GlobalKey?> _contentKeys;
  set contentKeys(List<GlobalKey?> value) {
    if (listEquals(value, _contentKeys)) return;
    _contentKeys = value;
    markNeedsPaint();
  }

  // Reuse the window masks and layers when a sibling (cursor, dock or menu)
  // animates. WindowPaintBoundary still invalidates this stack on window moves.
  @override
  bool get isRepaintBoundary => true;

  @override
  void invalidateOcclusion() => markNeedsPaint();

  RenderWindowBackdrop? _backdrop(int index, RenderBox child) {
    if (index >= _contentKeys.length) return null;
    if (child is _WindowPaintBoundary) {
      final transform = child.child;
      if (transform is RenderWindowTransform && transform.active) {
        return null;
      }
    }
    RenderObject? node =
        _contentKeys[index]?.currentContext?.findRenderObject();
    RenderWindowBackdrop? result;
    while (node != null) {
      if (node is RenderWindowBackdrop) result = node;
      if (result == null &&
          node is! RenderRepaintBoundary &&
          node is! RenderFlex &&
          node is! RenderContentSizedWindow &&
          node is! RenderDecoratedBox &&
          node is! RenderClipRect &&
          node is! RenderClipRRect &&
          node is! RenderClipPath &&
          node is! RenderPadding &&
          node is! RenderConstrainedBox &&
          node is! RenderSemanticsAnnotations) {
        return null;
      }
      // Unknown effects wrapping a window may alter alpha or sample pixels
      // outside its bounds. Such children retain ordinary stack rendering.
      if (result != null &&
          node != result &&
          node is! RenderRepaintBoundary &&
          node is! RenderWindowTransform &&
          node is! RenderIgnorePointer &&
          node is! RenderPointerListener &&
          node is! RenderStack &&
          node is! RenderConstrainedBox) {
        return null;
      }
      if (node == child) return result;
      node = node.parent;
    }
    return null;
  }

  // Keep the registry and hit testing in focus order. Both occlusion and
  // painting must see outgoing frames above live windows, below overlays.
  List<int> _paintOrder(List<RenderBox> children) {
    final order = <int>[];
    final outgoing = <int>[];

    for (var i = 0; i < children.length; i++) {
      final child = children[i];
      if (child is _WindowPaintBoundary && child.outgoing) {
        outgoing.add(i);
      } else {
        order.add(i);
      }
    }

    if (outgoing.isNotEmpty) {
      final lastWindow =
          order.lastIndexWhere((i) => children[i] is _WindowPaintBoundary);
      order.insertAll(lastWindow + 1, outgoing);
    }

    return order;
  }

  @override
  void paintStack(PaintingContext context, Offset offset) {
    final children = getChildrenAsList();
    final order = _paintOrder(children);
    final needed = WindowPaintRegion(Offset.zero & size);
    final masks = List<List<Rect>>.generate(children.length, (_) => const []);
    final paintedBounds = List<Rect?>.filled(children.length, null);

    for (final i in order.reversed) {
      final child = children[i];
      // A minimized presentation has already detached its content boundary.
      // Its global key can still refer to an inactive element until frame end.
      if (child
          case _WindowPaintBoundary(
            child: RenderWindowTransform(child: null)
          )) {
        continue;
      }

      masks[i] = List.of(needed.rects);
      if (child.size.isEmpty) continue;
      final backdrop = _backdrop(i, child);
      final translation = backdrop == null
          ? null
          : MatrixUtils.getAsTranslation(backdrop.getTransformTo(this));
      if (backdrop == null || translation == null) {
        // We cannot infer the input dependencies of arbitrary overlay widgets.
        needed.rects = [needed.bounds];
        continue;
      }
      // JDWM's fixed window shadow, border and resize handles fit within this
      // conservative margin. Do not cull based on content bounds alone.
      paintedBounds[i] =
          (Offset.zero & backdrop.size).inflate(64).shift(translation);
      needed.subtract(backdrop.opaquePaintRect.shift(translation));
      needed.requireBackdrop(
          masks[i],
          backdrop.backdropPaintRects
              .map((rect) => rect.shift(translation))
              .toList(),
          backdrop.backdropOutset);
    }

    for (final i in order) {
      final child = children[i];
      final bounds = paintedBounds[i] ?? needed.bounds;
      final visible = masks[i]
          .where((rect) => rect.overlaps(bounds))
          .map((rect) => rect.intersect(bounds))
          .toList();

      FlutterFrameTrace.occlusion(bounds.intersect(needed.bounds), visible);

      if (visible.isEmpty) continue;

      final parentData = child.parentData! as StackParentData;
      final unmasked = masks[i].length == 1 && masks[i].single == needed.bounds;
      if (unmasked ||
          (visible.length == 1 && visible.single == paintedBounds[i])) {
        context.paintChild(child, offset + parentData.offset);
        continue;
      }

      if (visible.length == 1) {
        context.pushClipRect(true, offset, visible.single, (context, offset) {
          context.paintChild(child, offset + parentData.offset);
        });
        continue;
      }

      // Disjoint rectangles use non-zero winding, never an even-odd mask.
      final path = Path();
      for (final rect in visible) {
        path.addRect(rect);
      }

      context.pushClipPath(
          true,
          offset,
          needed.bounds,
          path,
          (context, offset) =>
              context.paintChild(child, offset + parentData.offset),
          clipBehavior: Clip.hardEdge);
    }
  }
}
