import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/jdwm.dart';

void main() {
  testWidgets('keeps the original offset shadow outside the unshifted frame',
      (tester) async {
    final disabled = debugDisableShadows;
    debugDisableShadows = false;
    try {
      final key = GlobalKey();
      final radius = BorderRadius.circular(12);
      const padding = 60;
      Future<Uint8List> capture(Size size, bool original) async {
        final child = SizedBox.fromSize(size: size);
        await tester.pumpWidget(Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(
            key: key,
            child: Padding(
              padding: const EdgeInsets.all(60),
              child: original
                  ? DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: radius,
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x4b000000),
                            blurRadius: 20,
                            spreadRadius: 3,
                            offset: Offset(0, 10),
                          ),
                        ],
                      ),
                      child: child,
                    )
                  : WindowShadow.defaults(borderRadius: radius, child: child),
            ),
          ),
        ));
        return (await tester.runAsync(() async {
          final boundary =
              key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          final image = await boundary.toImage();
          final bytes = await image.toByteData();
          image.dispose();
          return bytes!.buffer.asUint8List();
        }))!;
      }

      for (final size in [const Size(340, 210), const Size(65, 50)]) {
        final old = await capture(size, true);
        final shadow = await capture(size, false);
        final width = size.width.toInt() + 2 * padding;
        final frame = radius.toRRect(const Offset(60, 60) & size);
        var maxOutsideDifference = 0;
        var maxInsideAlpha = 0;
        for (var i = 3; i < shadow.length; i += 4) {
          final pixel = i ~/ 4;
          final point = Offset(pixel % width + 0.5, pixel ~/ width + 0.5);
          if (frame.deflate(1).contains(point)) {
            if (shadow[i] > maxInsideAlpha) maxInsideAlpha = shadow[i];
          } else if (!frame.inflate(1).contains(point)) {
            final delta = (old[i] - shadow[i]).abs();
            if (delta > maxOutsideDifference) maxOutsideDifference = delta;
          }
        }
        expect(maxInsideAlpha, 0);
        expect(maxOutsideDifference, lessThanOrEqualTo(2));
        final x = width ~/ 2;
        int alpha(int y) => shadow[4 * (y * width + x) + 3];
        expect(alpha(padding - 2), greaterThan(0));
        expect(alpha(padding + size.height.toInt() + 1),
            greaterThan(alpha(padding - 2)));
      }
    } finally {
      debugDisableShadows = disabled;
    }
  });

  test('copyWith preserves all unspecified shadow properties', () {
    final config = WindowShadow.defaultConfig.copyWith(
      borderRadius: BorderRadius.circular(9),
    );
    expect(config, config.copyWith());
    expect(config, isNot(WindowShadow.defaultConfig));
    expect(
        config.copyWith(offset: Offset.zero),
        ReusableShadowConfig(
          color: const Color(0x4b000000),
          blurRadius: 20,
          spreadRadius: 3,
          borderRadius: BorderRadius.circular(9),
        ));
  });

  testWidgets('shares images across instances and resizes, respecting scale',
      (tester) async {
    final previous = ui.Image.onCreate;
    final images = <ui.Image>[];
    ui.Image.onCreate = (image) {
      previous?.call(image);
      images.add(image);
    };
    addTearDown(() => ui.Image.onCreate = previous);

    Widget shadow(double width, bool enabled) => WindowShadow(
          ReusableShadowConfig(color: const Color(0xff00ff00), blurRadius: 8),
          enabled: enabled,
          child: SizedBox(width: width, height: 150),
        );
    Future<void> render(double width, double scale, {int? focused}) =>
        tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(devicePixelRatio: scale),
            child: Column(children: [
              shadow(width, focused == null || focused == 1),
              shadow(180, focused == null || focused == 2),
            ]),
          ),
        );
    await render(220, 1);
    expect(images, hasLength(1));
    await render(260, 1);
    expect(images, hasLength(1));
    await render(260, 2);
    expect(images, hasLength(2));
    expect(images.last.width, greaterThan(images.first.width));
    expect(images.first.debugDisposed, isTrue);
    expect(images.last.debugDisposed, isFalse);
    await render(260, 2, focused: 1);
    expect(images.last.debugDisposed, isFalse);
    await render(260, 2, focused: 2);
    expect(images, hasLength(2));
    expect(images.last.debugDisposed, isFalse);
    await render(260, 2, focused: 0);
    expect(images.last.debugDisposed, isTrue);
  });
}
