import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

/// Two vertices per horizontal slice. Texture coordinates stay fixed while
/// each slice moves along the two sides of the funnel.
class GenieMesh {
  static const _rows = 64;
  final Rect source;
  final Rect target;
  final Float32List positions = Float32List((_rows + 1) * 4);
  final Float32List _uv = Float32List((_rows + 1) * 4);
  final Paint _paint;

  GenieMesh(this.source, this.target, ui.Image image)
      : _paint = (Paint()
          ..filterQuality = FilterQuality.low
          ..shader = ui.ImageShader(image, TileMode.clamp, TileMode.clamp,
              Matrix4.identity().storage)) {
    for (var row = 0; row <= _rows; row++) {
      final i = row * 4;
      _uv[i + 2] = image.width.toDouble();
      _uv[i + 1] = _uv[i + 3] = image.height * row / _rows;
    }
  }

  void paint(Canvas canvas, double progress) {
    deformGenie(positions, source, target, progress);
    final vertices = ui.Vertices.raw(
      ui.VertexMode.triangleStrip,
      positions,
      textureCoordinates: _uv,
    );
    canvas.drawVertices(vertices, BlendMode.srcOver, _paint);
    vertices.dispose();
  }

  void dispose() => _paint.shader?.dispose();
}

/// Adapted from Harshil Shah's Genie mesh. The near edge narrows first,
/// then the far edge follows it. Mirror the axis for a dock above the frame.
void deformGenie(Float32List vertices, Rect source, Rect target, double t) {
  final up = target.center.dy < source.center.dy;
  final pinch = Curves.easeInOutQuad.transform((t / .5).clamp(0, 1));
  final travel = Curves.easeInOutQuad.transform(((t - .4) / .6).clamp(0, 1));
  final frame = Rect.lerp(source, target, travel)!;
  final rows = vertices.length ~/ 4 - 1;
  for (var row = 0; row <= rows; row++) {
    final v = row / rows;
    final depth = up ? 1 - v : v;
    final along = travel + (1 - travel) * depth;
    final bend = pinch * Curves.easeInOutQuad.transform(along.clamp(0, 1));
    final i = row * 4;
    vertices[i] = ui.lerpDouble(source.left, target.left, bend)!;
    vertices[i + 2] = ui.lerpDouble(source.right, target.right, bend)!;
    vertices[i + 1] = vertices[i + 3] = frame.top + frame.height * v;
  }
}
