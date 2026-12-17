import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Tracks paint validity in release builds, including when occlusion skips
/// the first paint or leaves a detached layer from an earlier frame.
class WindowContentBoundary extends SingleChildRenderObjectWidget {
  const WindowContentBoundary({required super.key, required super.child});

  @override
  RenderWindowContent createRenderObject(BuildContext context) =>
      RenderWindowContent();
}

class RenderWindowContent extends RenderRepaintBoundary {
  bool _layoutReady = false;
  bool _painted = false;

  bool get available =>
      _painted &&
      _layoutReady &&
      attached &&
      hasSize &&
      !size.isEmpty &&
      layer?.attached == true;

  /// Use the most recently painted layer, even if a pending client update
  /// has already invalidated layout. OffsetLayer includes the shadow outside
  /// the frame's layout bounds and queues rasterization before surface detach.
  ui.Image? snapshot(double pixelRatio, double outset) {
    final current = layer;
    if (current is! OffsetLayer ||
        !current.attached ||
        !hasSize ||
        size.isEmpty ||
        !current.supportsRasterization()) {
      return null;
    }

    return current.toImageSync((Offset.zero & size).inflate(outset),
        pixelRatio: pixelRatio);
  }

  Future<Uint8List?> capture(bool Function() current,
      {Future<Uint8List?> Function(ui.Image) encode =
          encodeWindowImage}) async {
    if (!available || !current()) return null;

    final image = await toImage();
    try {
      if (!current() || !available) return null;

      final bytes = await encode(image);
      return current() && available ? bytes : null;
    } finally {
      image.dispose();
    }
  }

  @override
  void markNeedsPaint() {
    _painted = false;
    super.markNeedsPaint();
  }

  @override
  void markNeedsLayout() {
    _layoutReady = false;
    super.markNeedsLayout();
  }

  @override
  void performLayout() {
    super.performLayout();
    _layoutReady = true;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    _painted = true;
  }
}

Future<Uint8List?> encodeWindowImage(ui.Image image) async {
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data?.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}
