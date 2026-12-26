import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/jdwm.dart';

import 'window_activation_test.dart' show mountManager, sendEvent;

void main() {
  testWidgets(
      'a custom drag region moves a toolbarless window and supports docking',
      (tester) async {
    final wm = (await mountManager(tester, [])).currentState!;
    var taps = 0;
    final entry = WindowEntry(
      icon: const AssetImage('unused'),
      usesToolbar: false,
      sizeToContent: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          WindowDragRegion(
            child: SizedBox(
              width: 240,
              height: 40,
              child: Center(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => taps++,
                  child: const SizedBox(width: 50, height: 30),
                ),
              ),
            ),
          ),
          const SizedBox(width: 240, height: 120),
        ],
      ),
    );
    wm.pushWindow(entry);
    entry.windowRect = const Rect.fromLTWH(200, 150, 240, 160);
    await tester.pumpAndSettle();
    final initial = entry.windowRect;
    final handle = find.byType(WindowDragRegion);
    await tester.tap(handle);
    expect(taps, 1);
    await tester.dragFrom(initial.center, const Offset(45, 50));
    await tester.pumpAndSettle();
    expect(entry.windowRect, initial);

    // Empty space within the region is a handle, too.
    final start = tester.getTopLeft(handle) + const Offset(15, 20);
    final mouse =
        await tester.startGesture(start, kind: PointerDeviceKind.mouse);
    await mouse.moveBy(const Offset(60, 30));
    await tester.pump();
    await mouse.moveBy(const Offset(5, 10));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(entry.windowRect, initial.shift(const Offset(65, 40)));

    for (final cancel in [true, false]) {
      final gesture = await tester.startGesture(tester.getCenter(handle));
      await gesture.moveTo(Offset(110, cancel ? 220 : 300));
      await tester.pump();
      if (cancel) {
        await gesture.cancel();
      } else {
        await gesture.up();
      }
      await tester.pumpAndSettle();
      expect(entry.windowDock, cancel ? WindowDock.normal : WindowDock.left);
    }
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  testWidgets('a client becoming fixed-size ends an active resize',
      (tester) async {
    final calls = <MethodCall>[];
    final wm = (await mountManager(tester, calls)).currentState!;
    await sendEvent(tester, 'map_toplevel_surface', 1, 'xdg');
    final entry = wm.clientWindow(1)!;
    entry.windowRect = const Rect.fromLTWH(150, 100, 240, 160);
    await tester.pumpAndSettle();
    final pointer = await tester.startGesture(entry.windowRect.center);
    await sendEvent(tester, 'interactive_resize', 1, 'xdg', {'edge': 8});
    await pointer.moveBy(const Offset(20, 0));
    await tester.pump();
    expect(entry.backendInteractiveResizeEdge, isNotNull);
    await sendEvent(
        tester, 'commit_toplevel_surface', 1, 'xdg', {'allow_resize': false});
    expect(entry.backendInteractiveResizeEdge, isNull);
    expect(entry.allowResize, isFalse);
    expect(
        calls
            .where((call) => call.method == 'set_window_resizing')
            .map((call) => call.arguments['resizing']),
        [true, false]);
    calls.clear();
    await pointer.moveBy(const Offset(20, 0));
    await pointer.up();
    await tester.pump();
    expect(calls.where((call) => call.method == 'resize_window'), isEmpty);
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  testWidgets('a client edge resize ends on release or cancellation',
      (tester) async {
    final calls = <MethodCall>[];
    final key = await mountManager(tester, calls);
    await sendEvent(tester, 'map_toplevel_surface', 1, 'xdg');
    final entry = key.currentState!.clientWindow(1)!;
    entry.windowRect = const Rect.fromLTWH(150, 100, 240, 160);
    await tester.pump();

    for (final cancel in [false, true]) {
      final pointer = await tester
          .startGesture(entry.windowRect.centerRight + const Offset(3, 0));
      calls.clear();
      await sendEvent(tester, 'interactive_resize', 1, 'xdg', {'edge': 8});
      await pointer.moveBy(const Offset(20, 0));
      await tester.pump();
      await pointer.moveBy(const Offset(15, 0));
      await tester.pump();
      if (cancel) {
        await pointer.cancel();
      } else {
        await pointer.up();
      }
      await tester.pump();

      final states = calls.where((c) => c.method == 'set_window_resizing');
      expect(states.map((c) => c.arguments), [
        {'view_id': 1, 'resizing': true},
        {'view_id': 1, 'resizing': false},
      ]);
      final sizes = calls.where((c) => c.method == 'resize_window');
      expect(sizes.map((c) => c.arguments['width']), [260, 275]);
      expect(calls.indexOf(states.first), lessThan(calls.indexOf(sizes.first)));
      expect(
          calls.indexOf(states.last), greaterThan(calls.indexOf(sizes.last)));
    }

    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  testWidgets('only the pressed client moves and a drag leaves inventory quiet',
      (tester) async {
    final calls = <MethodCall>[];
    final key = await mountManager(tester, calls);
    final wm = key.currentState!;
    for (var id = 1; id <= 50; id++) {
      await sendEvent(tester, 'map_toplevel_surface', id, 'xdg');
      wm.clientWindow(id)!.windowRect = const Rect.fromLTWH(150, 100, 240, 160);
    }
    await tester.pump();

    var orderChanges = 0;
    var summaryChanges = 0;
    wm.managedWindowIds.addListener(() => orderChanges++);
    for (final id in wm.managedWindowIds.value) {
      wm.managedWindowInfo(id)!.addListener(() => summaryChanges++);
    }
    final owner = wm.clientWindow(50)!;
    final other = wm.clientWindow(1)!;
    final initial = owner.windowRect;
    final pointer =
        await tester.startGesture(initial.centerRight + const Offset(3, 0));
    await sendEvent(tester, 'interactive_move', 1, 'xdg');
    await sendEvent(tester, 'interactive_move', 50, 'xdg');
    await pointer.moveBy(const Offset(4, 3));
    await tester.pump();
    expect(owner.windowRect, initial.shift(const Offset(4, 3)));
    expect(other.windowRect, initial);
    expect(orderChanges, 0);
    expect(summaryChanges, 0);

    await pointer.cancel();
    expect(calls.where((c) => c.method == 'set_window_resizing'), isEmpty);
    await sendEvent(tester, 'interactive_move', 50, 'xdg');
    await sendEvent(tester, 'set_window_metadata', 1, 'xdg',
        {'wm_class': 'test', 'revision': 1});
    expect(summaryChanges, 1);
    expect(orderChanges, 0);
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });
}
