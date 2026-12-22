import 'dart:typed_data';

import 'package:flutter/rendering.dart'
    show MatrixUtils, OffsetLayer, TransformLayer;
import 'package:flutter/services.dart' show MethodCall;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/jdwm.dart';
import 'package:jdwm/src/ui/common/genie.dart';
import 'package:jdwm/src/ui/common/window_motion.dart';
import 'package:jdwm/src/ui/common/window_occlusion_stack.dart';
import 'package:jdwm/src/util/rect_overflow_box.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'window_activation_test.dart' show mountManager, sendEvent;

const duration = shadcn.kDefaultDuration;
const target = Rect.fromLTWH(400, 540, 40, 40);

Future<(WindowManagerState, WindowEntry)> open(WidgetTester tester,
    {bool reduced = false, EdgeInsets margin = EdgeInsets.zero}) async {
  final key = GlobalKey<WindowManagerState>();
  await tester.pumpWidget(shadcn.Theme(
      data: const shadcn.ThemeData(),
      child: MediaQuery(
          data: MediaQueryData(disableAnimations: reduced),
          child: Directionality(
              textDirection: TextDirection.ltr,
              child: WindowManager(
                  key: key,
                  enableZenithBackend: false,
                  monitorLayoutBuilder: (_, __) => [
                        MonitorConfig(
                            id: 'main',
                            bounds: const Rect.fromLTWH(0, 0, 800, 600),
                            margin: margin)
                      ])))));
  await tester.pump();
  final wm = key.currentState!;
  final entry = WindowEntry(
      icon: const AssetImage('unused'),
      usesToolbar: false,
      content:
          const SizedBox.expand(child: ColoredBox(color: Color(0xff336699))),
      initialSize: const Size(220, 160));
  wm.pushWindow(entry);
  entry.windowRect = const Rect.fromLTWH(100, 100, 220, 160);
  await tester.pump();
  return (wm, entry);
}

RenderWindowTransform transform(WidgetTester tester) =>
    tester.renderObject(find.byType(WindowMotion)) as RenderWindowTransform;

// WindowMotion deliberately leaves layout and hit testing at the destination.
// Measure the transform painted inside the window's own repaint boundary.
Rect paintedFrame(WidgetTester tester) {
  final frame = tester.widget<WindowMotion>(find.byType(WindowMotion)).frame;
  final boundary = tester.renderObject(find.byType(WindowPaintBoundary));
  final layer = (boundary.debugLayer! as OffsetLayer).firstChild;
  return layer is TransformLayer
      ? MatrixUtils.transformRect(layer.transform!, frame)
      : frame;
}

void main() {
  test('Genie rows stay ordered and reach both exact endpoints', () {
    const source = Rect.fromLTWH(20, 40, 250, 300);
    final data = Float32List(65 * 4);
    for (final dest in [
      target,
      source,
      const Rect.fromLTWH(-500, 10, 30, 20)
    ]) {
      for (var step = 0; step <= 100; step++) {
        deformGenie(data, source, dest, step / 100);
        for (var i = 0; i < data.length; i += 4) {
          expect(data[i] < data[i + 2], isTrue);
          if (i > 0) expect(data[i + 1] > data[i - 3], isTrue);
        }
        if (step == 0 || step == 100) {
          expect(
              Rect.fromLTRB(data[0], data[1], data[data.length - 2], data.last),
              step == 0 ? source : dest);
        }
      }
    }
  });

  for (final exit in ['minimize', 'genie', 'close']) {
    testWidgets('$exit paints above the newly focused window', (tester) async {
      final (wm, back) = await open(tester);
      await tester.pumpAndSettle();
      wm.requestFocus(back);
      final front = WindowEntry(
        icon: const AssetImage('unused'),
        usesToolbar: false,
        content:
            const SizedBox.expand(child: ColoredBox(color: Color(0xffff0000))),
        initialSize: back.windowRect.size,
      );
      wm.pushWindow(front);
      front.windowRect = back.windowRect;
      await tester.pumpAndSettle();
      wm.requestFocus(front);
      await tester.pumpAndSettle();
      expect(wm.activeWindowId.value, front.id);
      if (exit == 'genie') wm.registerMinimizeTargetResolver((_) => target);
      if (exit == 'close') {
        await wm.requestClose(front.id);
      } else {
        await wm.requestMinimize(front.id);
      }
      await tester.pump();
      await tester.pump(duration ~/ 8);
      expect(wm.activeWindowId.value, back.id);

      Future<int> redAtCenter() async {
        final stack = tester.renderObject<RenderWindowOcclusionStack>(
            find.byType(WindowOcclusionStack));
        final center = back.windowRect.center;
        return (await tester.runAsync(() async {
          final image = await (stack.debugLayer! as OffsetLayer)
              .toImage(Offset.zero & stack.size);
          final bytes = await image.toByteData();
          final offset =
              (center.dy.floor() * image.width + center.dx.floor()) * 4;
          image.dispose();
          return bytes!.getUint8(offset);
        }))!;
      }

      expect(await redAtCenter(), greaterThan(200));
      await tester.pumpAndSettle();
      expect(await redAtCenter(), 0x33);
    });
  }

  testWidgets('open and close animate independently of logical membership',
      (tester) async {
    final (wm, entry) = await open(tester);
    expect(transform(tester).active, isTrue);
    await tester.pump(duration);
    expect(transform(tester).active, isFalse);
    await wm.requestClose(entry.id);
    expect(wm.getAllWindows(), isEmpty);
    await tester.pump();
    expect(find.byType(RawImage), findsOneWidget);
    await tester.pump(duration);
    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsNothing);
  });

  testWidgets('Genie resolves once, reverses and restores from a fresh paint',
      (tester) async {
    final (wm, entry) = await open(tester);
    await tester.pump(duration);
    var calls = 0;
    final detach = wm.registerMinimizeTargetResolver((id) {
      expect(id, entry.id);
      calls++;
      return target;
    });
    wm.registerMinimizeTargetResolver((_) => Rect.zero);
    await wm.requestMinimize(entry.id);
    await tester.pump();
    await tester.pump(duration ~/ 2);
    expect(transform(tester).showingGenie, isTrue);
    await wm.requestRestore(entry.id);
    await tester.pump();
    expect(transform(tester).showingGenie, isTrue);
    await tester.pump(duration);
    expect(calls, 1);
    expect(transform(tester).active, isFalse);
    await wm.requestMinimize(entry.id);
    await tester.pumpAndSettle();
    expect(entry.repaintBoundaryKey.currentContext, isNull);
    await wm.requestRestore(entry.id);
    await tester.pump();
    await tester.pump();
    expect(transform(tester).showingGenie, isTrue);
    await tester.pumpAndSettle();
    expect(calls, 3);
    detach();
    await wm.requestMinimize(entry.id);
    await tester.pump();
    await tester.pump(duration ~/ 2);
    expect(transform(tester).showingGenie, isFalse);
    expect(transform(tester).active, isTrue);
    await tester.pumpAndSettle();
  });

  testWidgets('drag cancels maximize and only edge release starts a snap',
      (tester) async {
    final (wm, entry) = await open(tester);
    await tester.pump(duration);
    await wm.requestMaximized(entry.id, true);
    await tester.pump();
    await tester.pump(duration ~/ 2);
    expect(transform(tester).active, isTrue);
    wm.moveWindow(entry, const Offset(5, 0), const Offset(200, 80), null);
    await tester.pump();
    expect(transform(tester).active, isFalse);
    wm.finishWindowMove(entry, const Offset(1, 150));
    await tester.pump();
    expect(entry.windowDock, WindowDock.left);
    expect(transform(tester).active, isTrue);
    await tester.pump(duration);
    expect(transform(tester).active, isFalse);
  });

  testWidgets('fullscreen animates to and from each placement', (tester) async {
    final (wm, entry) = await open(tester, margin: const EdgeInsets.all(30));
    const full = Rect.fromLTWH(0, 0, 800, 600);
    for (final dock in [...WindowDock.values, null]) {
      entry.windowDock = dock ?? WindowDock.normal;
      entry.maximized = dock == null;
      await tester.pumpAndSettle();
      final original = wm.frameRectForWindow(entry);
      for (final fullscreen in [true, false]) {
        final start = fullscreen ? original : full;
        final end = fullscreen ? full : original;
        entry.fullscreen = fullscreen;
        await tester.pump();
        expect(wm.frameRectForWindow(entry), end);
        expect(paintedFrame(tester), rectMoreOrLessEquals(start));
        await tester.pump(duration ~/ 2);
        final mid = Rect.lerp(start, end, Curves.easeInOutCubic.transform(.5))!;
        expect(paintedFrame(tester), rectMoreOrLessEquals(mid));
        await tester.pump(duration ~/ 2);
        expect(transform(tester).active, isFalse);
        expect(paintedFrame(tester), rectMoreOrLessEquals(end));
      }
    }
  });

  testWidgets(
      'fullscreen reverses from the visible frame and ignores hidden placement changes',
      (tester) async {
    final (wm, entry) = await open(tester, margin: const EdgeInsets.all(30));
    await tester.pumpAndSettle();
    entry.fullscreen = true;
    await tester.pump();
    await tester.pump(duration ~/ 2);
    final halfway = paintedFrame(tester);
    entry.maximized = true;
    await tester.pump();
    expect(paintedFrame(tester), rectMoreOrLessEquals(halfway));
    await tester.pump(duration ~/ 4);
    final before = paintedFrame(tester);
    expect(before.width, greaterThan(halfway.width));
    entry.fullscreen = false;
    await tester.pump();
    expect(paintedFrame(tester), rectMoreOrLessEquals(before));
    await tester.pumpAndSettle();
    expect(paintedFrame(tester), wm.frameRectForWindow(entry));
  });

  testWidgets('minimize and restore keep Genie when fullscreen changes',
      (tester) async {
    final (wm, entry) = await open(tester);
    wm.registerMinimizeTargetResolver((_) => target);
    await tester.pumpAndSettle();
    entry.fullscreen = true;
    await tester.pumpAndSettle();
    await wm.requestMinimize(entry.id);
    entry.fullscreen = false;
    await tester.pump();
    await tester.pump(duration ~/ 2);
    expect(transform(tester).showingGenie, isTrue);
    await tester.pumpAndSettle();
    entry.fullscreen = true;
    await wm.requestRestore(entry.id);
    await tester.pump();
    await tester.pump(duration ~/ 2);
    expect(transform(tester).showingGenie, isTrue);
    await tester.pumpAndSettle();
    expect(paintedFrame(tester), const Rect.fromLTWH(0, 0, 800, 600));
  });

  testWidgets('minimize without a dock target fades from the visible frame',
      (tester) async {
    final (wm, entry) = await open(tester);
    await tester.pumpAndSettle();
    entry.fullscreen = true;
    await tester.pump();
    await tester.pump(duration ~/ 2);
    final before = paintedFrame(tester);
    entry.fullscreen = false;
    await wm.requestMinimize(entry.id);
    await tester.pump();
    expect(paintedFrame(tester), rectMoreOrLessEquals(before));
    await tester.pumpAndSettle();
    expect(entry.repaintBoundaryKey.currentContext, isNull);
  });

  for (final protocol in ['xdg', 'xwayland']) {
    for (final decorated in [false, true]) {
      testWidgets(
          '$protocol maximize and fullscreen fit the last client buffer '
          '(decorated: $decorated)', (tester) async {
        final calls = <MethodCall>[];
        final wm = (await mountManager(tester, calls)).currentState!;
        Future<void> commit(int width, int height) =>
            sendEvent(tester, 'commit_toplevel_surface', 7, protocol, {
              'x': 0,
              'y': 0,
              'width': width,
              'height': height,
              'has_decoration': true,
              'decoration': decorated ? 2 : 1,
            });
        await commit(200, 160);
        await sendEvent(tester, 'map_toplevel_surface', 7, protocol);
        await tester.pumpAndSettle();
        final entry = wm.clientWindow(7)!;
        final viewport = find.byType(RectOverflowBox);
        expect(tester.getSize(viewport), const Size(200, 160));
        await wm.requestMaximized(entry.id, true);
        await sendEvent(tester, 'set_toplevel_state', 7, protocol,
            {'visible': true, 'maximized': true});

        // In layout coordinates the old viewport must already cover the
        // destination. The paint transform then maps that back to the source.
        final frame = wm.frameRectForWindow(entry);
        final client =
            Size(frame.width, frame.height - entry.backendContentInsetTop);
        Rect projected() {
          final box = tester.renderObject<RenderBox>(viewport);
          return Rect.fromPoints(box.localToGlobal(Offset.zero),
              box.localToGlobal(box.size.bottomRight(Offset.zero)));
        }

        final before = projected();
        expect(before.width, closeTo(client.width, 1));
        expect(before.height, closeTo(client.height, 1));
        await tester.pump(duration ~/ 3);
        await commit(client.width.round(), client.height.round());
        expect(projected().width, closeTo(before.width, 1));
        expect(projected().height, closeTo(before.height, 1));
        await tester.pumpAndSettle();

        for (final fullscreen in [true, false]) {
          final start = wm.frameRectForWindow(entry);
          await sendEvent(tester, 'set_toplevel_state', 7, protocol, {
            'visible': true,
            'maximized': true,
            'fullscreen': fullscreen,
          });
          final destination = wm.frameRectForWindow(entry);
          final expected = fullscreen ? destination.size : client;
          expect(paintedFrame(tester), rectMoreOrLessEquals(start));
          expect(projected().width, closeTo(expected.width, 1));
          expect(projected().height, closeTo(expected.height, 1));
          calls.clear();
          await tester.pump(duration ~/ 2);
          expect(transform(tester).active, isTrue);
          await tester.pumpAndSettle();
          expect(paintedFrame(tester), rectMoreOrLessEquals(destination));
          expect(projected().width, closeTo(expected.width, 1));
          expect(projected().height, closeTo(expected.height, 1));
          expect(
              calls.where((call) => call.method == 'resize_window'), isEmpty);
          await commit(expected.width.round(), expected.height.round());
          expect(transform(tester).active, isFalse);
        }

        await tester.pumpWidget(const SizedBox());
        JdwmBackendSession.shared.dispose();
      });
    }

    testWidgets(
        '$protocol transitions follow acknowledgements and survive remap',
        (tester) async {
      final calls = <MethodCall>[];
      final wm = (await mountManager(tester, calls)).currentState!;
      Future<void> event(String method,
              [Map<String, Object> args = const {}]) =>
          sendEvent(tester, method, 7, protocol, args);
      await event('commit_toplevel_surface', {
        'x': 0,
        'y': 0,
        'width': 200,
        'height': 160,
        'has_decoration': true,
        'decoration': 2,
      });
      await event('map_toplevel_surface');
      await tester.pumpAndSettle();
      final entry = wm.clientWindow(7)!;
      await wm.requestMaximized(entry.id, true);
      await tester.pump();
      expect(transform(tester).active, isFalse);
      await event('set_toplevel_state', {'visible': true, 'maximized': true});
      expect(transform(tester).active, isTrue);
      calls.clear();
      await tester.pump(duration ~/ 2);
      await tester.pumpAndSettle();
      expect(calls.where((call) => call.method == 'resize_window'), isEmpty);
      wm.registerMinimizeTargetResolver((_) => target);
      await wm.requestMinimize(entry.id);
      await tester.pump();
      expect(transform(tester).active, isFalse);
      await event('set_toplevel_state', {'visible': false, 'maximized': true});
      expect(transform(tester).showingGenie, isTrue);
      await tester.pumpAndSettle();
      await event('set_toplevel_state', {'visible': true, 'maximized': true});
      expect(transform(tester).showingGenie, isTrue);
      await tester.pumpAndSettle();
      await wm.requestClose(entry.id);
      await tester.pump();
      expect(find.byType(RawImage), findsNothing);
      await event('unmap_toplevel_surface');
      expect(find.byType(RawImage), findsOneWidget);
      await event('map_toplevel_surface');
      expect(find.byType(RawImage), findsNothing);
      expect(wm.clientWindow(7)!.id, isNot(entry.id));
      await tester.pumpWidget(const SizedBox());
      JdwmBackendSession.shared.dispose();
    });
  }

  testWidgets('reduced motion skips animations and target resolution',
      (tester) async {
    final (wm, entry) = await open(tester, reduced: true);
    expect(transform(tester).active, isFalse);
    for (final fullscreen in [true, false]) {
      entry.fullscreen = fullscreen;
      await tester.pump();
      expect(transform(tester).active, isFalse);
    }
    wm.registerMinimizeTargetResolver((_) => throw StateError('unexpected'));
    await wm.requestMinimize(entry.id);
    await tester.pump();
    expect(entry.repaintBoundaryKey.currentContext, isNull);
  });
}
