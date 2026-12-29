import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:jdwm/src/util/flutter_frame_trace.dart';
import 'package:jdwm/src/util/window_occlusion.dart';

/// Disjoint backdrop areas outside a proven opaque rectangle.
List<Rect> exposedBackdropRects(Rect bounds, Rect opaque) {
  if (bounds.isEmpty) return const [];
  if (!opaque.isFinite || opaque.isEmpty || !bounds.overlaps(opaque)) {
    return [bounds];
  }
  final covered = bounds.intersect(opaque);
  return [
    Rect.fromLTRB(bounds.left, bounds.top, bounds.right, covered.top),
    Rect.fromLTRB(bounds.left, covered.bottom, bounds.right, bounds.bottom),
    Rect.fromLTRB(bounds.left, covered.top, covered.left, covered.bottom),
    Rect.fromLTRB(covered.right, covered.top, bounds.right, covered.bottom),
  ].where((rect) => !rect.isEmpty).toList();
}

/// Crop before coalescing. A viewport can turn bands of different widths
/// into adjacent rectangles with matching edges. Never bridge a hole.
List<Rect> cropOpaqueRects(List<Rect> region, Rect viewport) {
  if (region.isEmpty) return const [];

  final result = <Rect>[];
  for (final rect in region) {
    var next = rect.intersect(viewport).shift(-viewport.topLeft);
    if (next.isEmpty) continue;

    for (var i = 0; i < result.length;) {
      final other = result[i];
      if ((next.left == other.left &&
              next.right == other.right &&
              (next.bottom == other.top || next.top == other.bottom)) ||
          (next.top == other.top &&
              next.bottom == other.bottom &&
              (next.right == other.left || next.left == other.right))) {
        next = next.expandToInclude(result.removeAt(i));
        i = 0;
      } else {
        i++;
      }
    }

    result.add(next);
  }

  return result;
}

/// The same frame that paints the solid fill supplies its coverage to the
/// stack. Without a fill, only the client's guaranteed opaque pixels qualify.
class WindowBackdrop extends SingleChildRenderObjectWidget {
  static const kShadowOutset = 64.0;

  final double sigma;
  final BorderRadius radius;
  final GlobalKey contentKey;
  final List<Rect> opaqueRects;
  final Color? background;
  final bool fullscreen;

  /// Include the default shadow unless the caller knows a tighter bound.
  final double paintOutset;

  const WindowBackdrop({
    super.key,
    required this.sigma,
    required this.radius,
    required this.contentKey,
    this.opaqueRects = const [],
    this.background,
    this.fullscreen = false,
    this.paintOutset = kShadowOutset,
    required super.child,
  })  : assert(!fullscreen || background != null),
        assert(paintOutset >= 0);

  @override
  RenderWindowBackdrop createRenderObject(BuildContext context) =>
      RenderWindowBackdrop(this);

  @override
  void updateRenderObject(
      BuildContext context, RenderWindowBackdrop renderObject) {
    renderObject.configure(this);
  }
}

class RenderWindowBackdrop extends RenderProxyBox {
  RenderWindowBackdrop(WindowBackdrop config) {
    configure(config);
  }

  double _sigma = 0;
  BorderRadius _radius = BorderRadius.zero;
  GlobalKey? _contentKey;
  List<Rect> _opaqueRects = const [];
  Color? _background;
  bool _fullscreen = false;
  double _paintOutset = WindowBackdrop.kShadowOutset;

  double get paintOutset => _paintOutset;

  bool get fullscreen => _fullscreen && _background != null;

  void configure(WindowBackdrop config) {
    _invalidateOcclusion(); // Ancestor positioning can change with the same size.

    final fill = config.background?.withAlpha(255);
    final sigma = windowBlurDisabled || fill != null ? 0.0 : config.sigma;
    if (sigma == _sigma &&
        config.radius == _radius &&
        config.contentKey == _contentKey &&
        config.fullscreen == _fullscreen &&
        config.paintOutset == _paintOutset &&
        fill == _background &&
        listEquals(config.opaqueRects, _opaqueRects)) {
      return;
    }

    if ((sigma > 0) != (_sigma > 0)) markNeedsCompositingBitsUpdate();
    _sigma = sigma;
    _radius = config.radius;
    _contentKey = config.contentKey;
    _opaqueRects = config.opaqueRects;
    _background = fill;
    _fullscreen = config.fullscreen;
    _paintOutset = config.paintOutset;
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => _sigma > 0;

  void _invalidateOcclusion() {
    RenderObject? ancestor = parent;
    while (ancestor != null) {
      if (ancestor is WindowOcclusionOwner) {
        (ancestor as WindowOcclusionOwner).invalidateOcclusion();
        return;
      }
      ancestor = ancestor.parent;
    }
  }

  @override
  void markNeedsPaint() {
    super.markNeedsPaint();
    _invalidateOcclusion();
  }

  @override
  void performLayout() {
    super.performLayout();
    _invalidateOcclusion();
  }

  // Resolve once per calculation, after layout has positioned the toolbar.
  List<Rect> _contentOpaqueRects() {
    if (_opaqueRects.isEmpty) return const [];

    final content = _contentKey?.currentContext?.findRenderObject();
    if (content is! RenderBox || !content.hasSize) return const [];

    RenderObject? ancestor = content;
    while (ancestor != null && ancestor != this) {
      ancestor = ancestor.parent;
    }
    if (ancestor == null) return const [];

    final translation =
        MatrixUtils.getAsTranslation(content.getTransformTo(this));
    if (translation == null) return const [];

    final bounds = Offset.zero & content.size;
    return [
      for (final rect in _opaqueRects)
        if (rect.overlaps(bounds))
          rect.intersect(bounds).shift(translation),
    ];
  }

  /// Frame-local opaque pixels and visible filters share one geometry lookup.
  ({List<Rect> opaque, List<Rect> filters}) get coverage {
    final bounds = Offset.zero & size;
    if (fullscreen) return (opaque: [bounds], filters: const <Rect>[]);

    final clip = _radius.toRRect(bounds).scaleRadii();
    final safe = clip.safeInnerRect;
    if (_background != null) {
      final interior = safe.deflate(1);
      return (
        opaque: <Rect>[if (!interior.isEmpty) interior],
        filters: const <Rect>[]
      );
    }

    final content = _contentOpaqueRects();
    final opaque = <Rect>[];
    for (final rect in content) {
      final interior = rect.intersect(safe).deflate(1);
      if (!interior.isEmpty && interior.isFinite) opaque.add(interior);
    }

    return (opaque: opaque, filters: _filterRects(clip, content));
  }

  double get backdropOutset => 3 * _sigma + 4;

  List<Rect> _filterRects(RRect clip, List<Rect> content) {
    if (_sigma <= 0) return const [];

    var best = Rect.zero;
    for (final rect in content) {
      final band = _coveredBand(clip, rect);
      if (band.width * band.height > best.width * best.height) best = band;
    }

    return exposedBackdropRects(Offset.zero & size, best);
  }

  Rect _coveredBand(RRect clip, Rect covered) {
    // Skia does not implement shared backdrop IDs. Adjacent strips would
    // sample each other's blur. Only split across a full-width/full-height
    // opaque band wider than both filters' sampling support (3 sigma each).
    // Keep rounded/antialiased corners outside the exclusion too.
    final separation = 6 * _sigma + 4;
    if (covered.left <= 0 && covered.right >= size.width) {
      final band = covered.intersect(Rect.fromLTRB(
          0,
          clip.safeInnerRect.top + 1,
          size.width,
          clip.safeInnerRect.bottom - 1));
      if (band.height > separation) return band;
    }
    if (covered.top <= 0 && covered.bottom >= size.height) {
      final band = covered.intersect(Rect.fromLTRB(clip.safeInnerRect.left + 1,
          0, clip.safeInnerRect.right - 1, size.height));
      if (band.width > separation) return band;
    }
    return Rect.zero;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (_background case final color?) {
      final bounds = offset & size;
      final paint = Paint()..color = color;
      if (fullscreen || _radius == BorderRadius.zero) {
        context.canvas.drawRect(bounds, paint);
      } else {
        context.canvas.drawRRect(_radius.toRRect(bounds), paint);
      }
    } else if (_sigma > 0 && !size.isEmpty) {
      final bounds = Offset.zero & size;
      final clip = _radius.toRRect(bounds).scaleRadii();
      final regions = _filterRects(clip, _contentOpaqueRects());
      FlutterFrameTrace.backdrop(bounds.width * bounds.height,
          regions.fold(0.0, (area, rect) => area + rect.width * rect.height));
      context.pushClipRRect(true, offset, bounds, clip, (context, offset) {
        for (final region in regions) {
          context.pushClipRect(true, offset, region, (context, offset) {
            context.pushLayer(
              BackdropFilterLayer(
                  filter: ui.ImageFilter.blur(sigmaX: _sigma, sigmaY: _sigma)),
              (context, offset) {},
              offset,
            );
          });
        }
      });
    }
    super.paint(context, offset);
  }
}
