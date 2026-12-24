import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/jdwm.dart';
import 'package:jdwm/src/ui/common/window_motion.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'window_activation_test.dart' show sendEvent;

void main() {
  testWidgets('keyboard focus moves pacing between XDG and Xwayland windows',
      (tester) async {
    final outputs = <String?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('platform'), (call) async {
      if (call.method == 'set_focused_output') {
        outputs.add(call.arguments['id']);
      }
      return null;
    });
    final key = GlobalKey<WindowManagerState>();
    await tester.pumpWidget(shadcn.Theme(
      data: const shadcn.ThemeData(),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: WindowManager(key: key, monitors: const [
          MonitorConfig(id: 'left', bounds: Rect.fromLTWH(-400, 0, 400, 600)),
          MonitorConfig(id: 'right', bounds: Rect.fromLTWH(0, 0, 400, 600)),
        ]),
      ),
    ));
    await sendEvent(tester, 'map_toplevel_surface', 1, 'xdg');
    await sendEvent(tester, 'map_toplevel_surface', 2, 'xwayland');
    final manager = key.currentState!;
    final windows = manager.getAllWindows();
    windows[0]
      ..monitorId = 'left'
      ..windowRect = const Rect.fromLTWH(-350, 50, 300, 240);
    windows[1]
      ..monitorId = 'right'
      ..windowRect = const Rect.fromLTWH(50, 50, 300, 240);
    await tester.pump();
    expect(outputs.last, 'right');
    outputs.clear();
    manager.requestFocus(windows[0]);
    await tester.pump();
    manager.requestFocus(windows[1]);
    await tester.pump();
    await sendEvent(tester, 'unmap_toplevel_surface', 2, 'xwayland');
    // Focus may briefly clear while unmapping. The compositor retains the
    // last enabled output until the new selection arrives.
    expect(outputs.whereType<String>(), ['left', 'right', 'left']);
    expect(outputs.last, 'left');
    await sendEvent(tester, 'unmap_toplevel_surface', 1, 'xdg');
    expect(outputs.last, isNull);
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  testWidgets(
      'hotplug preserves motion ownership and focused output hysteresis',
      (tester) async {
    final outputs = <String?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('platform'), (call) async {
      if (call.method == 'set_focused_output') {
        outputs.add(call.arguments['id']);
      }
      return null;
    });
    final key = GlobalKey<WindowManagerState>();
    const left =
        MonitorConfig(id: 'left', bounds: Rect.fromLTWH(0, 0, 400, 600));
    const right =
        MonitorConfig(id: 'right', bounds: Rect.fromLTWH(400, 0, 400, 600));
    Future<void> layout(List<MonitorConfig> monitors) async {
      await tester.pumpWidget(shadcn.Theme(
        data: const shadcn.ThemeData(),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: WindowManager(
            key: key,
            monitorBuilder: (_, __) => const SizedBox(),
            monitorOverlayBuilder: (_, __) => const SizedBox(),
            monitors: monitors,
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    await layout([left]);
    final wm = key.currentState!;
    final window = WindowEntry(
        icon: const AssetImage('unused'),
        usesToolbar: false,
        content: const SizedBox.expand());
    wm.pushWindow(window);
    window.windowRect = const Rect.fromLTWH(50, 100, 200, 150);
    wm.requestFocus(window);
    await tester.pumpAndSettle();
    final motion = tester.state(find.byType(WindowMotion));
    await layout([left, right]);
    expect(tester.state(find.byType(WindowMotion)), same(motion));
    expect(outputs.last, 'left');

    outputs.clear();
    for (final x in [300.0, 304.0, 307.0, 299.0]) {
      window.windowRect = Rect.fromLTWH(x, 100, 200, 150);
      await tester.pump();
    }
    expect(outputs, ['right']);
    await layout([right, left]);
    expect(tester.state(find.byType(WindowMotion)), same(motion));
    await layout([left]);
    expect(outputs.last, 'left');
    await wm.requestMaximized(window.id, true);
    await tester.pumpAndSettle();
    wm.moveWindow(window, const Offset(4, 4), const Offset(150, 100), null);
    await tester.pump();
    expect(
        tester
            .renderObject<RenderWindowTransform>(find.byType(WindowMotion))
            .active,
        isFalse);
    await wm.requestClose(window.id);
    await tester.pump();
    expect(find.byWidgetPredicate((w) => w is RawImage && w.image != null),
        findsOneWidget);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  testWidgets('an empty backend inventory removes monitors and can recover',
      (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('platform'), (_) async => null);
    final key = GlobalKey<WindowManagerState>();
    await tester.pumpWidget(shadcn.Theme(
      data: const shadcn.ThemeData(),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: WindowManager(
          key: key,
          monitorBuilder: (_, monitor) =>
              SizedBox(key: ValueKey('monitor:${monitor.id}')),
        ),
      ),
    ));
    expect(find.byKey(const ValueKey('monitor:__jdwm_auto_monitor__')),
        findsOneWidget);
    Future<void> monitors(List<Map<String, Object>> value) async {
      final done = Completer<void>();
      tester.binding.channelBuffers.push(
          'platform',
          const StandardMethodCodec()
              .encodeMethodCall(MethodCall('set_monitors', value)),
          (_) => done.complete());
      await done.future;
      await tester.pump();
      await tester.pump();
    }

    // Empty is authoritative even when it is the first backend message.
    await monitors([]);
    expect(find.byKey(const ValueKey('monitor:__jdwm_auto_monitor__')),
        findsNothing);
    const left = {
      'id': 'left',
      'x': 0,
      'y': 0,
      'width': 960,
      'height': 540,
      'is_primary': true
    };
    const right = {
      'id': 'right',
      'x': 960,
      'y': 0,
      'width': 1080,
      'height': 1920,
      'is_primary': false
    };
    await monitors([left, right]);
    expect(find.byKey(const ValueKey('monitor:left')), findsOneWidget);
    expect(key.currentState!.getMonitorById('right')!.bounds,
        const Rect.fromLTWH(960, 0, 1080, 1920));
    final window = WindowEntry(
        icon: const AssetImage('unused'), content: const SizedBox.expand());
    key.currentState!.pushWindow(window, monitorId: 'right');
    window.windowRect = const Rect.fromLTWH(1000, 100, 200, 180);
    await tester.pump();
    window.restoreRectAfterDock = window.windowRect;
    window.restoreMonitorIdAfterDock = window.monitorId;
    window.fullscreen = true;
    await tester.pump();
    await monitors([left]);
    expect(find.byKey(const ValueKey('monitor:right')), findsNothing);
    expect(window.monitorId, 'left');
    expect(window.restoreMonitorIdAfterDock, 'left');
    expect(window.restoreRectAfterDock, const Rect.fromLTWH(40, 100, 200, 180));
    expect(key.currentState!.targetRectForWindow(window),
        const Rect.fromLTWH(0, 0, 960, 540));
    window.fullscreen = false;
    await tester.pump();
    expect(window.windowRect.left, 40);
    expect(window.windowRect.top, 100);
    await monitors([]);
    expect(find.byKey(const ValueKey('monitor:left')), findsNothing);
    expect(find.byKey(const ValueKey('monitor:__jdwm_auto_monitor__')),
        findsNothing);
    await monitors([left]);
    expect(find.byKey(const ValueKey('monitor:left')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
    window.dispose();
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('platform'), null);
  });
}
