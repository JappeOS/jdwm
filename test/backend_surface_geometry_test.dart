import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/src/util/backend_surface_geometry.dart';
import 'package:jdwm/src/util/rect_overflow_box.dart';

void main() {
  const geometry = Rect.fromLTWH(50, 50, 700, 500);
  const surface = Size(800, 600);

  testWidgets('client shadow margins are removed without clipping content',
      (tester) async {
    final crop = backendManagedSurfaceRect(
      surfaceSize: surface,
      visibleBounds: geometry,
    );
    const viewportKey = ValueKey('viewport');
    const contentKey = ValueKey('content');
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: ClipRect(
          key: viewportKey,
          child: RectOverflowBox(
            rect: crop,
            child: SizedBox.fromSize(
              size: surface,
              child: Stack(children: [
                Positioned.fromRect(
                  rect: geometry,
                  child: const ColoredBox(key: contentKey, color: Colors.red),
                ),
              ]),
            ),
          ),
        ),
      ),
    ));
    expect(tester.getRect(find.byKey(contentKey)),
        tester.getRect(find.byKey(viewportKey)));
    expect(tester.getSize(find.byKey(viewportKey)), geometry.size);
  });

  testWidgets('a constrained client viewport preserves surface edges and input',
      (tester) async {
    const crop = Rect.fromLTWH(17, 9, 300, 180);
    const surfaceSize = Size(340, 210);
    const viewportKey = ValueKey('viewport');
    const surfaceKey = ValueKey('surface');
    final hits = <Offset>[];

    await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox.fromSize(
            key: viewportKey,
            size: crop.size,
            child: ClipRect(
              child: RectOverflowBox(
                rect: crop,
                child: SizedBox.fromSize(
                  key: surfaceKey,
                  size: surfaceSize,
                  child: Listener(
                    onPointerDown: (event) => hits.add(event.localPosition),
                    child: const ColoredBox(color: Colors.red),
                  ),
                ),
              ),
            ),
          ),
        )));

    final viewport = tester.getRect(find.byKey(viewportKey));
    for (final point in [
      viewport.centerRight - const Offset(1, 0),
      viewport.bottomCenter - const Offset(0, 1),
      viewport.bottomRight - const Offset(1, 1),
      viewport.bottomRight + const Offset(1, 1),
    ]) {
      await tester.tapAt(point);
    }

    expect(hits, [
      crop.centerRight - const Offset(1, 0),
      crop.bottomCenter - const Offset(0, 1),
      crop.bottomRight - const Offset(1, 1),
    ]);
    expect(tester.getRect(find.byKey(surfaceKey)),
        (viewport.topLeft - crop.topLeft) & surfaceSize);
  });

  test('surfaces without window geometry use their destination size', () {
    expect(
      backendManagedSurfaceRect(
        surfaceSize: surface,
        visibleBounds: Rect.zero,
      ),
      Offset.zero & surface,
    );
  });
}
