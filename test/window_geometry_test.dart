import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/jdwm.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:jdwm/src/backend/platform_api.dart';
import 'package:jdwm/src/core/models/resize.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'window_activation_test.dart' show mountManager, sendEvent;

void main() {
  testWidgets('shell windows center independently on the selected usable area',
      (tester) async {
    final key = GlobalKey<WindowManagerState>();
    await tester.pumpWidget(shadcn.Theme(
      data: const shadcn.ThemeData(),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: WindowManager(
          key: key,
          enableZenithBackend: false,
          monitors: const [
            MonitorConfig(id: 'left', bounds: Rect.fromLTWH(0, 0, 300, 600)),
            MonitorConfig(
              id: 'right',
              isPrimary: true,
              bounds: Rect.fromLTWH(300, 40, 500, 500),
              margin: EdgeInsets.fromLTRB(20, 40, 0, 20),
            ),
          ],
        ),
      ),
    ));
    final wm = key.currentState!;
    WindowEntry window() => WindowEntry(
          icon: const AssetImage('unused'),
          usesToolbar: false,
          initialSize: const Size(200, 80),
          content: const SizedBox.expand(),
        );
    final first = window();
    final second = window();
    final left = window();
    wm.pushWindow(first);
    wm.pushWindow(second);
    wm.pushWindow(left, monitorId: 'left');
    await tester.pumpAndSettle();
    for (final entry in [first, second]) {
      expect(entry.windowRect, const Rect.fromLTWH(460, 250, 200, 100));
      expect(tester.getRect(find.byKey(entry.repaintBoundaryKey)),
          entry.windowRect);
    }
    expect(left.windowRect, const Rect.fromLTWH(50, 250, 200, 100));
  });

  test('the shell controls resizing only for its own manually sized windows',
      () {
    WindowEntry window({int? viewId, bool sizeToContent = false}) =>
        WindowEntry(
          icon: const AssetImage('unused'),
          content: const SizedBox.shrink(),
          backendViewId: viewId,
          sizeToContent: sizeToContent,
          allowResize: false,
        );
    final local = window();
    final fitted = window(sizeToContent: true);
    final native = window(viewId: 1);
    expect(local.allowResize, isFalse);
    local.allowResize = true;
    expect(local.allowResize, isTrue);
    local.allowResize = false;
    expect(local.allowResize, isFalse);
    fitted.allowResize = true;
    expect(fitted.allowResize, isFalse);
    expect(native.allowResize, isTrue);
    local.dispose();
    fitted.dispose();
    native.dispose();
  });

  testWidgets('legacy maximize size keeps the global wire payload',
      (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('platform'), (call) async {
      calls.add(call);
      return null;
    });
    await container
        .read(platformApiProvider.notifier)
        .maximizedWindowSize(800, 600);
    expect(calls.single.method, 'maximized_window_size');
    expect(calls.single.arguments, {'width': 800, 'height': 600});
  });

  testWidgets('a maximized client mapped before placement follows its output',
      (tester) async {
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('platform'), (call) async {
      calls.add(call);
      return null;
    });
    final key = GlobalKey<WindowManagerState>();
    const monitor = MonitorConfig(
        id: 'output',
        bounds: Rect.fromLTWH(20, 30, 640, 420),
        margin: EdgeInsets.only(top: 20));
    Future<void> layout(List<MonitorConfig> outputs) async {
      await tester.pumpWidget(shadcn.Theme(
          data: const shadcn.ThemeData(),
          child: Directionality(
              textDirection: TextDirection.ltr,
              child: WindowManager(
                  key: key, monitorLayoutBuilder: (_, __) => outputs))));
      await tester.pump();
    }

    await layout([]);
    await sendEvent(tester, 'set_toplevel_state', 1, 'xdg',
        {'visible': true, 'maximized': true});
    await sendEvent(tester, 'map_toplevel_surface', 1, 'xdg');
    expect(calls.where((c) => c.method == 'resize_window'), isEmpty);
    await layout([monitor]);
    final manager = key.currentState!;
    final entry = manager.getAllWindows().single;
    expect(manager.targetRectForWindow(entry), monitor.usableBounds);
    expect(calls.lastWhere((c) => c.method == 'resize_window').arguments,
        {'view_id': 1, 'width': 640, 'height': 400, 'x': 20.0, 'y': 50.0});
    for (final fullscreen in [true, false]) {
      await sendEvent(tester, 'set_toplevel_state', 1, 'xdg',
          {'visible': true, 'maximized': true, 'fullscreen': fullscreen});
      expect(manager.targetRectForWindow(entry),
          fullscreen ? monitor.bounds : monitor.usableBounds);
    }
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  testWidgets('fixed-size windows snap to usable edges without stretching',
      (tester) async {
    final wm = (await mountManager(tester, [])).currentState!;
    final entry = WindowEntry(
      icon: const AssetImage('unused'),
      content: const SizedBox.expand(),
      allowResize: false,
      usesToolbar: false,
    );
    wm.pushWindow(entry);
    const floating = Rect.fromLTWH(200, 125, 210, 160);
    entry.windowRect = floating;
    await tester.pumpAndSettle();
    wm.resizeFromDrag(entry, floating, const Offset(50, 25), ResizeEdge.right);
    expect(entry.windowRect, floating);

    for (final (dock, origin) in [
      (WindowDock.topLeft, const Offset(130, 30)),
      (WindowDock.top, const Offset(200, 30)),
      (WindowDock.topRight, const Offset(460, 30)),
      (WindowDock.left, const Offset(130, 125)),
      (WindowDock.right, const Offset(460, 125)),
      (WindowDock.bottomLeft, const Offset(130, 310)),
      (WindowDock.bottom, const Offset(200, 310)),
      (WindowDock.bottomRight, const Offset(460, 310)),
    ]) {
      entry.windowDock = dock;
      await tester.pumpAndSettle();
      expect(wm.frameRectForWindow(entry), origin & floating.size);
      expect(tester.getRect(find.byKey(entry.repaintBoundaryKey)),
          origin & floating.size);
      expect(entry.windowRect, floating);
    }

    entry.windowDock = WindowDock.normal;
    wm.finishWindowMove(entry, const Offset(400, 5));
    expect(entry.windowDock, WindowDock.top);
    expect(entry.maximized, isFalse);
    await wm.requestMaximized(entry.id, true);
    expect(
        wm.frameRectForWindow(entry), const Rect.fromLTWH(130, 30, 540, 440));
    await wm.requestMaximized(entry.id, false);
    expect(wm.frameRectForWindow(entry), floating);

    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  for (final protocol in ['xdg', 'xwayland']) {
    testWidgets('$protocol client owns resize capability across remaps',
        (tester) async {
      final calls = <MethodCall>[];
      final wm = (await mountManager(tester, calls)).currentState!;
      Future<void> hints(bool allow) => sendEvent(tester,
          'commit_toplevel_surface', 1, protocol, {'allow_resize': allow});

      await sendEvent(
          tester, 'map_toplevel_surface', 1, protocol, {'allow_resize': false});
      final entry = wm.clientWindow(1)!;
      final info = wm.managedWindowInfo(1)!;
      expect(entry.allowResize, isFalse);
      expect(info.value.allowResize, isFalse);
      await sendEvent(tester, 'commit_toplevel_surface', 1, protocol,
          {'x': 0, 'y': 0, 'width': 240, 'height': 160});
      expect(entry.allowResize, isFalse);
      entry.allowResize = true;
      expect(entry.allowResize, isFalse);
      await hints(true);
      expect(entry.allowResize, isTrue);
      expect(info.value.allowResize, isTrue);
      entry.allowResize = false;
      expect(entry.allowResize, isTrue);
      expect(info.value.allowResize, isTrue);
      await hints(false);
      expect(entry.allowResize, isFalse);
      expect(info.value.allowResize, isFalse);
      await sendEvent(tester, 'unmap_toplevel_surface', 1, protocol);
      await sendEvent(tester, 'map_toplevel_surface', 1, protocol);
      expect(wm.clientWindow(1)!.allowResize, isTrue);

      await tester.pumpWidget(const SizedBox());
      JdwmBackendSession.shared.dispose();
    });

    testWidgets(
        '$protocol fixed clients retain their size and reject interactive resize',
        (tester) async {
      final calls = <MethodCall>[];
      final wm = (await mountManager(tester, calls)).currentState!;
      final height = protocol == 'xdg' ? 80 : 160;
      await sendEvent(tester, 'commit_toplevel_surface', 1, protocol, {
        'x': 0,
        'y': 0,
        'width': 240,
        'height': height,
        'has_decoration': true,
        'decoration': protocol == 'xdg' ? 2 : 1,
        'allow_resize': false,
      });
      await sendEvent(tester, 'map_toplevel_surface', 1, protocol);
      final entry = wm.clientWindow(1)!;
      expect(entry.allowResize, isFalse);
      await tester.pumpAndSettle();
      final frame = wm.frameRectForWindow(entry);
      expect(frame.height, height + entry.backendContentInsetTop);
      calls.clear();
      final pointer = await tester.startGesture(frame.center);
      await sendEvent(tester, 'interactive_resize', 1, protocol, {'edge': 8});
      await pointer.moveBy(const Offset(35, 0));
      await pointer.up();
      wm.resizeClient(entry, const Size(400, 300), ResizeEdge.right);
      await tester.pump();
      expect(entry.backendInteractiveResizeEdge, isNull);
      expect(
          calls.where((c) =>
              c.method == 'resize_window' || c.method == 'set_window_resizing'),
          isEmpty);

      wm.finishWindowMove(entry, const Offset(695, 220));
      await tester.pumpAndSettle();
      final docked = wm.frameRectForWindow(entry);
      expect(docked.size, frame.size);
      expect(docked.right, 670);
      final resize = calls.lastWhere((c) => c.method == 'resize_window');
      expect(resize.arguments['width'], 240);
      expect(resize.arguments['height'], height);
      expect(resize.arguments['x'], 430);
      expect(resize.arguments['y'], docked.top + entry.backendContentInsetTop);
      await sendEvent(tester, 'commit_toplevel_surface', 1, protocol,
          {'allow_resize': true});
      await tester.pumpAndSettle();
      expect(
          wm.frameRectForWindow(entry), const Rect.fromLTWH(400, 30, 270, 440));
      await tester.pumpWidget(const SizedBox());
      JdwmBackendSession.shared.dispose();
    });

    testWidgets('$protocol placement waits for the client size',
        (tester) async {
      final calls = <MethodCall>[];
      final manager = (await mountManager(tester, calls)).currentState!;
      await sendEvent(tester, 'map_toplevel_surface', 1, protocol);

      Iterable<MethodCall> resizes() =>
          calls.where((call) => call.method == 'resize_window');
      expect(resizes(), isEmpty);
      await sendEvent(tester, 'commit_toplevel_surface', 1, protocol,
          {'x': 0, 'y': 0, 'width': 321, 'height': 182});

      final window = manager.clientWindow(1)!;
      expect(window.windowRect, const Rect.fromLTWH(240, 159, 321, 182));
      expect(resizes(), isNotEmpty);
      for (final call in resizes()) {
        expect(call.arguments['width'], 321);
        expect(call.arguments['height'], 182);
      }

      await tester.pumpWidget(const SizedBox());
      JdwmBackendSession.shared.dispose();
    });

    testWidgets(
        '$protocol resize delivery retains the final drag and isolates remaps',
        (tester) async {
      final calls = <MethodCall>[];
      Completer<void>? reply;
      var fail = false;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('platform'), (call) async {
        calls.add(call);
        if (call.method == 'resize_window') {
          if (fail) throw PlatformException(code: 'resize_failed');
          await reply?.future;
        }
        return null;
      });
      final key = GlobalKey<WindowManagerState>();
      Future<void> mount() => tester.pumpWidget(shadcn.Theme(
          data: const shadcn.ThemeData(),
          child: Directionality(
              textDirection: TextDirection.ltr,
              child: WindowManager(key: key, monitors: [
                MonitorConfig(
                    id: 'left', bounds: const Rect.fromLTWH(0, 0, 500, 450)),
                MonitorConfig(
                    id: 'right', bounds: const Rect.fromLTWH(500, 0, 300, 400))
              ]))));
      await mount();
      for (final id in [1, 2]) {
        await sendEvent(tester, 'map_toplevel_surface', id, protocol);
      }

      final manager = key.currentState!;
      final entries = manager.getAllWindows();
      final first = entries.first;
      final second = entries.last;
      second.monitorId = 'right';
      second.chromeMode = WindowChromeMode.decorated;
      second.backendContentInsetTop = 30;
      await manager.requestMaximized(second.id, true);
      await manager.requestMaximized(first.id, true);
      final targets = calls
          .where((c) => c.method == 'maximized_window_size')
          .map((c) => c.arguments);
      expect(targets.lastWhere((args) => args['view_id'] == 1),
          {'view_id': 1, 'width': 500, 'height': 450});
      expect(targets.lastWhere((args) => args['view_id'] == 2),
          {'view_id': 2, 'width': 300, 'height': 370});

      first.windowRect = const Rect.fromLTWH(100, 100, 200, 180);
      await tester.pump();
      await tester.pump();
      calls.clear();
      await mount();
      await tester.pump();
      Iterable<MethodCall> resizes() =>
          calls.where((c) => c.method == 'resize_window');
      expect(resizes(), isEmpty);

      reply = Completer<void>();
      manager.resizeClient(first, const Size(210, 185), ResizeEdge.topLeft);
      await tester.pump(const Duration(milliseconds: 17));
      manager.resizeClient(first, const Size(220, 190), ResizeEdge.topLeft);
      manager.resizeClient(first, const Size(230, 195), ResizeEdge.topLeft);
      manager.finishClientResize(first, cancel: false);
      expect(resizes(), hasLength(1));
      Iterable<bool> resizeStates() => calls
          .where((c) => c.method == 'set_window_resizing')
          .map((c) => c.arguments['resizing'] as bool);
      expect(resizeStates(), protocol == 'xdg' ? [true] : isEmpty);
      reply.complete();
      reply = null;
      await tester.pump();
      expect(resizes().map((c) => c.arguments['width']), [210, 230]);
      expect(resizeStates(), protocol == 'xdg' ? [true, false] : isEmpty);
      if (protocol == 'xdg') {
        expect(calls.last.method, 'set_window_resizing');
      }
      await sendEvent(tester, 'commit_toplevel_surface', 1, protocol,
          {'x': 0, 'y': 0, 'width': 230, 'height': 195});
      expect(first.windowRect, const Rect.fromLTWH(70, 85, 230, 195));
      expect(resizes(), hasLength(2));

      fail = true;
      manager.resizeClient(first, const Size(240, 200), ResizeEdge.bottomRight);
      await tester.pump(const Duration(milliseconds: 17));
      expect(tester.takeException(), isA<PlatformException>());
      fail = false;
      manager.syncBackendWindowGeometry(first, force: true);
      await tester.pump();
      expect(resizes().last.arguments['width'], 240);

      reply = Completer<void>();
      manager.resizeClient(first, const Size(250, 220), ResizeEdge.bottomRight);
      manager.resizeClient(first, const Size(260, 240), ResizeEdge.bottomRight);
      await sendEvent(tester, 'unmap_toplevel_surface', 1, protocol);
      await sendEvent(tester, 'map_toplevel_surface', 1, protocol);
      reply.complete();
      await tester.pump();
      expect(resizes().map((c) => c.arguments['width']), isNot(contains(260)));

      await tester.pumpWidget(const SizedBox());
      JdwmBackendSession.shared.dispose();
    });
  }
}
