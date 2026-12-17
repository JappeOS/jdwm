import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodCall;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/jdwm.dart';
import 'package:jdwm/src/ui/common/genie.dart';
import 'package:jdwm/src/ui/common/window_motion.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'window_activation_test.dart' show mountManager, sendEvent;

const duration = shadcn.kDefaultDuration;
const target = Rect.fromLTWH(400, 540, 40, 40);

Future<(WindowManagerState, WindowEntry)> open(WidgetTester tester,
    {bool reduced = false}) async {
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
                  monitorLayoutBuilder: (_, __) => const [
                        MonitorConfig(
                            id: 'main', bounds: Rect.fromLTWH(0, 0, 800, 600))
                      ])))));
  await tester.pump();
  final wm = key.currentState!;
  final entry = WindowEntry(
      icon: const AssetImage('unused'),
      usesToolbar: false,
      content: const ColoredBox(color: Color(0xff336699)),
      initialSize: const Size(220, 160));
  wm.pushWindow(entry);
  entry.windowRect = const Rect.fromLTWH(100, 100, 220, 160);
  await tester.pump();
  return (wm, entry);
}

RenderWindowTransform transform(WidgetTester tester) =>
    tester.renderObject(find.byType(WindowMotion)) as RenderWindowTransform;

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

  for (final protocol in ['xdg', 'xwayland']) {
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
    wm.registerMinimizeTargetResolver((_) => throw StateError('unexpected'));
    await wm.requestMinimize(entry.id);
    await tester.pump();
    expect(entry.repaintBoundaryKey.currentContext, isNull);
  });
}
