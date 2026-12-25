import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

/// Paints a shadow outside the child's unshifted outline, without clipping,
/// padding or intercepting input. Place this inside the window's backdrop
/// filter so that the filter doesn't sample its own shadow.
class WindowShadow extends StatelessWidget {
  static const defaultConfig = ReusableShadowConfig(
    color: Color(0x4b000000),
    blurRadius: 20,
    spreadRadius: 3,
    offset: Offset(0, 10),
  );

  final ReusableShadowConfig config;
  final bool enabled;
  final Widget child;

  const WindowShadow(
    this.config, {
    super.key,
    this.enabled = true,
    required this.child,
  });

  WindowShadow.defaults({
    super.key,
    BorderRadius borderRadius = BorderRadius.zero,
    this.enabled = true,
    required this.child,
  }) : config = defaultConfig.borderRadius == borderRadius
      ? defaultConfig
      : defaultConfig.copyWith(borderRadius: borderRadius);

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: enabled
        ? config
        : const ReusableShadowConfig(color: Color(0x00000000)),
    child: child,
  );
}

/// Equal configurations at the same pixel ratio share a nine-slice image.
/// The image is generated on first paint and released after its last user.
@immutable
class ReusableShadowConfig extends Decoration {
  final Color color;
  final double blurRadius;
  final double spreadRadius;
  final Offset offset;

  /// Corner radii of both the shadow caster and the unshifted cutout.
  final BorderRadius borderRadius;

  const ReusableShadowConfig({
    this.color = const Color(0xff000000),
    this.blurRadius = 0,
    this.spreadRadius = 0,
    this.offset = Offset.zero,
    this.borderRadius = BorderRadius.zero,
  }) : assert(blurRadius >= 0);

  ReusableShadowConfig copyWith({
    Color? color,
    double? blurRadius,
    double? spreadRadius,
    Offset? offset,
    BorderRadius? borderRadius,
  }) => ReusableShadowConfig(
    color: color ?? this.color,
    blurRadius: blurRadius ?? this.blurRadius,
    spreadRadius: spreadRadius ?? this.spreadRadius,
    offset: offset ?? this.offset,
    borderRadius: borderRadius ?? this.borderRadius,
  );

  @override
  bool operator ==(Object other) =>
      other is ReusableShadowConfig &&
      color == other.color &&
      blurRadius == other.blurRadius &&
      spreadRadius == other.spreadRadius &&
      offset == other.offset &&
      borderRadius == other.borderRadius;

  @override
  int get hashCode =>
      Object.hash(color, blurRadius, spreadRadius, offset, borderRadius);

  @override
  bool hitTest(Size size, Offset position, {TextDirection? textDirection}) =>
      false;

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) =>
      _ShadowPainter(this);
}

typedef _TileKey = (ReusableShadowConfig, double, bool);

class _ShadowTile {
  final _TileKey key;
  final ui.Image image;
  int users = 0;

  _ShadowTile(this.key, this.image);

  void release() {
    if (--users != 0) return;
    scheduleMicrotask(() {
      if (users == 0 && _tiles.remove(key) != null) {
        image.dispose();
      }
    });
  }

  static final _tiles = <_TileKey, _ShadowTile>{};

  static _ShadowTile acquire(_TileKey key, ui.Image Function() create) {
    final tile = _tiles.putIfAbsent(key, () => _ShadowTile(key, create()));
    tile.users++;
    return tile;
  }
}

class _ShadowPainter extends BoxPainter {
  _ShadowPainter(this.config);

  final ReusableShadowConfig config;
  _ShadowTile? _tile;

  @override
  void dispose() {
    _releaseTile();
    super.dispose();
  }

  void _releaseTile() {
    _tile?.release();
    _tile = null;
  }

  late final double _corner = [
    config.borderRadius.topLeft,
    config.borderRadius.topRight,
    config.borderRadius.bottomLeft,
    config.borderRadius.bottomRight,
  ].map((r) => math.max(r.x, r.y)).reduce(math.max);

  late final double _reach =
      3 * ui.Shadow.convertRadiusToSigma(config.blurRadius) +
          math.max(config.offset.dx.abs(), config.offset.dy.abs());

  static final _imagePaint = Paint()..filterQuality = FilterQuality.low;

  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) {
    final size = configuration.size!;
    if (config.color.a == 0 || size.isEmpty) {
      _releaseTile();
      return;
    }

    final scale = configuration.devicePixelRatio ?? 1;
    // Keep the entire corner and its blur tail out of the stretchable strip.
    // Spread moves the casting edge outward, while the hole stays put.
    final inner = _corner + math.max(0.0, _reach - config.spreadRadius);
    final outer = math.max(0.0, _reach + config.spreadRadius);
    final inset = (inner * scale).ceilToDouble() + 1;
    final outset = (outer * scale).ceilToDouble() + 1;
    final slice = inset + outset;
    final side = 2 * slice + 2;

    // Overlapping corners can't be stretched without distorting the hole.
    // Also avoid allocating a large texture for an extreme custom shadow.
    if (size.shortestSide * scale < 2 * inset || side > 1024) {
      _releaseTile();
      final frame = offset & size;
      final clip = Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(frame.inflate(outset / scale))
        ..addRRect(config.borderRadius.toRRect(frame));
      canvas.save();
      canvas.clipPath(clip);
      _drawShadow(canvas, frame);
      canvas.restore();
      return;
    }

    final key = (config, scale, debugDisableShadows);
    if (_tile?.key != key) {
      _releaseTile();
      _tile = _ShadowTile.acquire(
          key, () => _rasterize(side.toInt(), outset, scale));
    }

    canvas.save();
    canvas.translate(offset.dx, offset.dy);
    canvas.scale(1 / scale);
    canvas.drawImageNine(
      _tile!.image,
      Rect.fromLTWH(slice, slice, 2, 2),
      (Offset.zero & (size * scale)).inflate(outset),
      _imagePaint,
    );
    canvas.restore();
  }

  ui.Image _rasterize(int side, double outset, double scale) {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..scale(scale);
    final frame =
        Rect.fromLTWH(0, 0, side / scale, side / scale).deflate(outset / scale);

    _drawShadow(canvas, frame);

    // Clear only the private tile, never the compositor's backdrop.
    canvas.drawRRect(config.borderRadius.toRRect(frame),
        Paint()..blendMode = BlendMode.clear);

    final picture = recorder.endRecording();
    try {
      return picture.toImageSync(side, side);
    } finally {
      picture.dispose();
    }
  }

  void _drawShadow(Canvas canvas, Rect frame) {
    final caster = frame.shift(config.offset).inflate(config.spreadRadius);
    if (caster.isEmpty) return;
    final paint =
        BoxShadow(color: config.color, blurRadius: config.blurRadius).toPaint();
    canvas.drawRRect(config.borderRadius.toRRect(caster), paint);
  }
}
