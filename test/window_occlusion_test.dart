import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:jdwm/jdwm.dart';
import 'package:jdwm/src/ui/common/xdg_toplevel_surface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/src/ui/common/window_backdrop.dart';
import 'package:jdwm/src/ui/common/window_occlusion_stack.dart';
import 'package:jdwm/src/util/window_occlusion.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'window_activation_test.dart' show mountManager, sendEvent;

void main() {
  testWidgets(
      'native windows cover chrome when inactive and the output in fullscreen',
      (tester) async {
    final wm = (await mountManager(tester, [])).currentState!;
    for (final (id, protocol) in [(1, 'xdg'), (2, 'xwayland')]) {
      await sendEvent(tester, 'commit_toplevel_surface', id, protocol,
          {'has_decoration': true, 'decoration': 2});
      await sendEvent(tester, 'map_toplevel_surface', id, protocol);
      wm.clientWindow(id)!.windowRect = const Rect.fromLTWH(160, 50, 320, 200);
    }
    await tester.pumpAndSettle();
    RenderWindowBackdrop frame(int id) =>
        tester.renderObject(find.byWidgetPredicate((w) =>
            w is WindowBackdrop &&
            w.contentKey == wm.clientWindow(id)!.repaintBoundaryKey));
    expect(frame(1).coverage.opaque.single.contains(const Offset(100, 15)),
        isTrue);
    expect(frame(2).coverage.opaque, isEmpty);
    final covered = wm
        .clientWindow(1)!
        .repaintBoundaryKey
        .currentContext!
        .findRenderObject()! as RenderRepaintBoundary;
    await sendEvent(tester, 'set_toplevel_state', 2, 'xwayland',
        {'visible': true, 'maximized': false, 'fullscreen': true});
    await tester.pump(shadcn.kDefaultDuration ~/ 2);
    expect(covered.debugLayer?.attached, isTrue);
    await tester.pumpAndSettle();
    expect(frame(2).fullscreen, isTrue);
    expect(frame(2).coverage.opaque.single.size, const Size(600, 500));
    expect(covered.debugLayer?.attached ?? false, isFalse);
    await sendEvent(tester, 'set_toplevel_state', 2, 'xwayland',
        {'visible': true, 'maximized': false, 'fullscreen': false});
    expect(covered.debugLayer?.attached, isTrue);
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  testWidgets(
      'fullscreen culls shadow-only overlap but preserves spanning frames',
      (tester) async {
    final manager = GlobalKey<WindowManagerState>();
    await tester.pumpWidget(shadcn.Theme(
      data: const shadcn.ThemeData(),
      child: MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: WindowManager(
            key: manager,
            enableZenithBackend: false,
            monitors: const [
              MonitorConfig(id: 'left', bounds: Rect.fromLTWH(0, 0, 400, 600)),
              MonitorConfig(
                  id: 'right',
                  bounds: Rect.fromLTWH(400, 0, 400, 600),
                  margin: EdgeInsets.only(top: 40)),
            ],
          ),
        ),
      ),
    ));
    final wm = manager.currentState!;
    final painters = List.generate(6, (_) => _PaintCounter());
    WindowEntry add(int i, double x, double y, {bool fitted = false}) {
      final entry = WindowEntry(
        icon: const AssetImage('unused'),
        sizeToContent: fitted,
        usesToolbar: fitted,
        content: SizedBox(
            width: 120, height: 100, child: CustomPaint(painter: painters[i])),
      );
      if (fitted) entry.toolbar = const SizedBox(height: 32);
      entry.windowRect = Rect.fromLTWH(x, y, 120, 132);
      wm.pushWindow(entry, monitorId: x < 400 ? 'left' : 'right');
      return entry;
    }

    final behind = add(0, 400, 60, fitted: true);
    add(1, 396, 230);
    final left = add(2, 20, 430);
    final full = add(3, 560, 250)..fullscreen = true;
    add(4, 560, 430);
    await tester.pumpAndSettle();
    expect(painters.map((p) => p.paints), [0, 1, 1, 1, 1, 0]);
    expect(behind.repaintBoundaryKey.currentContext, isNotNull);
    final frame = tester.renderObject<RenderWindowBackdrop>(
        find.byWidgetPredicate((w) => w is WindowBackdrop && w.fullscreen));
    expect(frame.coverage.opaque, [const Rect.fromLTWH(0, 0, 400, 600)]);
    final otherFull = add(5, 120, 40)..fullscreen = true;
    await tester.pumpAndSettle();
    final leftContent = left.repaintBoundaryKey.currentContext!
        .findRenderObject()! as RenderRepaintBoundary;
    expect(leftContent.debugLayer?.attached ?? false, isFalse);
    full.fullscreen = false;
    await tester.pumpAndSettle();
    expect(painters.first.paints, 1);
    expect(leftContent.debugLayer?.attached ?? false, isFalse);
    otherFull.minimized = true;
    await tester.pumpAndSettle();
    expect(leftContent.debugLayer?.attached, isTrue);
  });

  testWidgets(
      'unfocused shell fill includes header and stays opaque across focus changes',
      (tester) async {
    final manager = GlobalKey<WindowManagerState>();
    final capture = GlobalKey();
    final theme = shadcn.ThemeData(
        colorScheme: const shadcn.ThemeData()
            .colorScheme
            .copyWith(background: () => const Color(0x30223344)));
    await tester.pumpWidget(shadcn.Theme(
      data: theme,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: RepaintBoundary(
          key: capture,
          child: WindowManager(key: manager, enableZenithBackend: false),
        ),
      ),
    ));
    final wm = manager.currentState!;
    WindowEntry add(double x) {
      final entry = WindowEntry(
          icon: const AssetImage('unused'), content: const SizedBox.expand());
      entry.toolbar = const SizedBox(height: 50);
      entry.windowRect = Rect.fromLTWH(x, 100, 240, 180);
      wm.pushWindow(entry);
      return entry;
    }

    final first = add(40);
    final second = add(400);
    await tester.pumpAndSettle();
    RenderWindowBackdrop frame(WindowEntry entry) =>
        tester.renderObject(find.byWidgetPredicate((w) =>
            w is WindowBackdrop && w.contentKey == entry.repaintBoundaryKey));
    final initial = frame(first);
    expect(
        initial.coverage.opaque.single.contains(const Offset(100, 25)), isTrue);
    expect(initial.coverage.opaque.single.contains(Offset.zero), isFalse);
    expect(initial.coverage.filters, isEmpty);
    expect(frame(second).coverage.opaque, isEmpty);
    await tester.runAsync(() async {
      final image = await tester
          .renderObject<RenderRepaintBoundary>(find.byKey(capture))
          .toImage();
      final bytes = (await image.toByteData())!;
      for (final y in [125, 210]) {
        expect(bytes.getUint32((y * image.width + 140) * 4), 0x223344ff);
      }
      image.dispose();
    });
    wm.requestFocus(first);
    await tester.pumpAndSettle();
    expect(frame(first), same(initial));
    expect(initial.coverage.opaque, isEmpty);
    expect(frame(second).coverage.opaque, isNotEmpty);
  });

  testWidgets('covering and revealing a client never requests minimization',
      (tester) async {
    final visibilityChanges = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('platform'), (call) async {
      if (call.method == 'change_window_visibility') {
        visibilityChanges.add(call);
      }
      return null;
    });
    final keys = [GlobalKey(), GlobalKey()];
    Widget window(int index, Rect rect, Widget content) => Positioned.fill(
          child: WindowPaintBoundary(
            child: Stack(children: [
              Positioned.fromRect(
                rect: rect,
                child: WindowBackdrop(
                  sigma: 0,
                  radius: BorderRadius.zero,
                  contentKey: keys[index],
                  opaqueRects: [Offset.zero & rect.size],
                  child: RepaintBoundary(key: keys[index], child: content),
                ),
              ),
            ]),
          ),
        );

    Future<void> show(Rect front) async {
      await tester.pumpWidget(ProviderScope(
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: WindowOcclusionStack(contentKeys: keys, children: [
            window(0, const Rect.fromLTWH(200, 200, 120, 100),
                const XdgToplevelSurface(key: ValueKey(1), viewId: 1)),
            window(1, front, const ColoredBox(color: Color(0xff123456))),
          ]),
        ),
      ));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
    }

    const restored = Rect.fromLTWH(500, 0, 200, 150);
    await show(restored);
    await show(const Rect.fromLTWH(0, 0, 800, 600));
    await show(restored);
    expect(visibilityChanges, isEmpty);
  });

  testWidgets('desktop overlay animation reuses the window stack layer',
      (tester) async {
    final color = ValueNotifier(const Color(0xff001122));
    addTearDown(color.dispose);
    final painter = _PaintCounter();
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(children: [
        WindowOcclusionStack(contentKeys: const [
          null
        ], children: [
          SizedBox.expand(child: CustomPaint(painter: painter)),
        ]),
        Positioned(
          width: 40,
          height: 40,
          child: ValueListenableBuilder<Color>(
            valueListenable: color,
            builder: (_, value, __) => ColoredBox(color: value),
          ),
        ),
      ]),
    ));
    expect(painter.paints, 1);
    for (int frame = 1; frame <= 10; frame++) {
      color.value = Color(0xff001122 + frame);
      await tester.pump();
    }
    expect(painter.paints, 1);
  });

  testWidgets('disjoint client regions cull both bands and preserve the gap',
      (tester) async {
    final keys = List.generate(4, (_) => GlobalKey());
    final painters = List.generate(3, (_) => _PaintCounter());
    Widget frame(int i, Rect rect, Widget content,
            {List<Rect> opaque = const []}) =>
        Positioned.fill(
          child: WindowPaintBoundary(
            child: Stack(children: [
              Positioned.fromRect(
                rect: rect,
                child: WindowBackdrop(
                  sigma: 0,
                  radius: BorderRadius.zero,
                  contentKey: keys[i],
                  opaqueRects: opaque,
                  child: RepaintBoundary(key: keys[i], child: content),
                ),
              ),
            ]),
          ),
        );
    const bands = [
      Rect.fromLTWH(0, 0, 800, 200),
      Rect.fromLTWH(0, 400, 800, 200),
    ];
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: WindowOcclusionStack(contentKeys: keys, children: [
        for (var i = 0; i < 3; i++)
          frame(i, Rect.fromLTWH(200, 80.0 + i * 200, 40, 40),
              CustomPaint(painter: painters[i])),
        frame(
            3,
            const Rect.fromLTWH(0, 0, 800, 600),
            Stack(children: [
              for (final band in bands)
                Positioned.fromRect(
                    rect: band,
                    child: const ColoredBox(color: Color(0xff889900))),
            ]),
            opaque: bands),
      ]),
    ));
    expect(painters.map((p) => p.paints), [0, 1, 0]);
  });

  testWidgets('30 windows skip covered paints and reveal retained content',
      (tester) async {
    final keys = List.generate(30, (_) => GlobalKey());
    final painters = List.generate(30, (_) => _PaintCounter());
    Widget window(int i, Rect rect) => Positioned.fill(
            child: WindowPaintBoundary(
          child: Stack(children: [
            Positioned.fromRect(
                rect: rect,
                child: WindowBackdrop(
                  sigma: 0,
                  radius: BorderRadius.zero,
                  contentKey: keys[i],
                  opaqueRects: [Offset.zero & rect.size],
                  child: RepaintBoundary(
                      key: keys[i], child: CustomPaint(painter: painters[i])),
                ))
          ]),
        ));
    final stationary = [
      for (var i = 0; i < 29; i++)
        window(i, const Rect.fromLTWH(200, 200, 120, 100))
    ];
    Future<void> show(Rect top) => tester.pumpWidget(Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
              child: SizedBox(
            width: 600,
            height: 600,
            child: WindowOcclusionStack(
                contentKeys: keys, children: [...stationary, window(29, top)]),
          )),
        ));

    await show(const Rect.fromLTWH(0, 0, 600, 600));
    expect(painters.take(29).every((p) => p.paints == 0), isTrue);
    expect(painters.last.paints, 1);
    // Every hidden widget stayed mounted; moving the covering window reveals
    // the correct content in the same frame, without a client recommit.
    expect(keys.every((key) => key.currentContext != null), isTrue);
    await show(const Rect.fromLTWH(500, 0, 600, 600));
    expect(painters.take(29).every((p) => p.paints > 0), isTrue);
    final recorded = painters.map((p) => p.paints).toList();
    await show(const Rect.fromLTWH(510, 0, 600, 600));
    expect(painters.map((p) => p.paints).toList(), recorded);
  });

  test('opaque coverage retains the input of visible backdrop filters', () {
    final region = WindowPaintRegion(const Rect.fromLTWH(0, 0, 400, 300));
    final visible = List<Rect>.of(region.rects);
    region.subtract(const Rect.fromLTWH(10, 10, 380, 280));
    expect(region.rects.any((r) => r.contains(const Offset(200, 30))), isFalse);
    region.requireBackdrop(visible, [const Rect.fromLTWH(0, 0, 400, 10)], 40);
    expect(region.rects.any((r) => r.contains(const Offset(200, 30))), isTrue);
    expect(
        region.rects.any((r) => r.contains(const Offset(200, 150))), isFalse);
    for (var i = 0; i < region.rects.length; i++) {
      for (var j = i + 1; j < region.rects.length; j++) {
        expect(region.rects[i].overlaps(region.rects[j]), isFalse);
      }
    }
    // Highly fragmented scenes conservatively overdraw rather than grow
    // unbounded geometry or lose required pixels.
    for (var i = 0; i < 200; i++) {
      region.subtract(Rect.fromLTWH(i * 2, 0, 1, 300));
    }
    expect(region.rects.length, lessThanOrEqualTo(WindowPaintRegion.maxRects));
  });

  testWidgets(
      'occluded stack matches full painting including blur, shadows and moves',
      (tester) async {
    final captureKey = GlobalKey();
    final contentKeys = List.generate(5, (_) => GlobalKey());
    Widget window(
        int index, Offset shift, bool transparent, double sigma, bool chrome) {
      final key = contentKeys[index];
      const width = 230.0, height = 280.0;
      Widget content = RepaintBoundary(
          key: key,
          child: DecoratedBox(
            decoration: const BoxDecoration(boxShadow: [
              BoxShadow(
                  color: Color(0x66000000),
                  blurRadius: 10,
                  offset: Offset(0, 5)),
            ]),
            child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Stack(children: [
                  const Positioned.fill(
                      child: ColoredBox(color: Color(0x66888888))),
                  Positioned(
                      left: 0,
                      right: 0,
                      top: 12,
                      bottom: 12,
                      child: ColoredBox(
                          color: Color(0xff203040 + index * 0x15100c))),
                ])),
          ));
      if (chrome) {
        content = WindowShadow.defaults(
          borderRadius: BorderRadius.circular(9),
          child: shadcn.DualBorderOutlinedContainer(
            borderRadius: BorderRadius.circular(9),
            surfaceBlur: 0,
            surfaceOpacity: 0.5,
            child: Column(children: [Expanded(child: content)]),
          ),
        );
      }
      Widget backdrop = WindowBackdrop(
        sigma: sigma,
        radius: BorderRadius.circular(8),
        contentKey: key,
        opaqueRects: const [Rect.fromLTWH(0, 12, width, height - 24)],
        child: content,
      );
      if (transparent) backdrop = Opacity(opacity: 0.5, child: backdrop);
      return Positioned.fill(
          child: WindowPaintBoundary(
              child: Stack(clipBehavior: Clip.none, children: [
        Positioned(
            left: 15 + shift.dx,
            top: 15 + shift.dy,
            width: width,
            height: height,
            child: backdrop),
      ])));
    }

    Future<List<int>> capture(bool occlusion, Offset top,
        {bool transparent = false,
        double sigma = 6,
        bool chrome = false}) async {
      final windows = [
        for (var i = 0; i < contentKeys.length; i++)
          window(i, i == contentKeys.length - 1 ? top : Offset(i * 8, i * 5),
              transparent && i == contentKeys.length - 1, sigma, chrome)
      ];
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: shadcn.Theme(
            data: const shadcn.ThemeData(),
            child: Align(
                alignment: Alignment.topLeft,
                child: RepaintBoundary(
                  key: captureKey,
                  child: SizedBox(
                      width: 320,
                      height: 340,
                      child: Stack(children: [
                        for (var i = 0; i < 16; i++)
                          Positioned(
                              left: i * 20,
                              top: 0,
                              bottom: 0,
                              width: 20,
                              child: ColoredBox(
                                  color: i.isEven
                                      ? const Color(0xffdd7722)
                                      : const Color(0xff3388bb))),
                        Positioned.fill(
                            child: occlusion
                                ? WindowOcclusionStack(
                                    contentKeys: contentKeys, children: windows)
                                : Stack(
                                    clipBehavior: Clip.none,
                                    children: windows)),
                      ])),
                ))),
      ));
      if (occlusion) {
        expect(tester.layers.whereType<ClipPathLayer>(), isNotEmpty);
        // The chrome itself also uses ClipPathLayer. Require a clip on a direct
        // window boundary to prove the production wrapper path was recognized.
        final boundaries = tester.renderObjectList<RenderRepaintBoundary>(
            find.byType(WindowPaintBoundary));
        expect(boundaries.any((b) => b.debugLayer?.parent is ClipPathLayer),
            isTrue);
      }
      return (await tester.runAsync(() async {
        final boundary = captureKey.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
        final image = await boundary.toImage();
        final bytes =
            await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        image.dispose();
        return bytes!.buffer.asUint8List().toList();
      }))!;
    }

    Future<void> compare(Offset offset,
        {bool transparent = false,
        double sigma = 6,
        bool chrome = false}) async {
      final full = await capture(false, offset,
          transparent: transparent, sigma: sigma, chrome: chrome);
      final clipped = await capture(true, offset,
          transparent: transparent, sigma: sigma, chrome: chrome);
      var maxDifference = 0;
      for (var i = 0; i < full.length; i++) {
        final difference = (full[i] - clipped[i]).abs();
        if (difference > maxDifference) maxDifference = difference;
      }
      expect(maxDifference, lessThanOrEqualTo(2));
    }

    await compare(const Offset(24, 18));
    await capture(
        true, const Offset(70, 25)); // Move retained windows before comparing.
    await compare(const Offset(70, 25));
    await compare(
        const Offset(-55, -20)); // Partially offscreen, including its shadow.
    await compare(const Offset(24, 18), transparent: true);
    await compare(const Offset(24, 18), sigma: 30, chrome: true);
  });
}

class _PaintCounter extends CustomPainter {
  int paints = 0;
  @override
  void paint(Canvas canvas, Size size) {
    paints++;
    canvas.drawRect(
        Offset.zero & size, Paint()..color = const Color(0xff225588));
  }

  @override
  bool shouldRepaint(_PaintCounter oldDelegate) => false;
}
