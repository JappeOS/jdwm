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

  for (final protocol in ['xdg', 'xwayland']) {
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
