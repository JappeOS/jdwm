import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/src/window_entry.dart';
import 'package:jdwm/src/window_manager.dart';
import 'package:jdwm/src/window_registry.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'window_activation_test.dart' show mountManager, sendEvent;

WindowEntry makeEntry([int? viewId]) => WindowEntry(
      icon: const AssetImage('unused'),
      content: const SizedBox(),
      backendViewId: viewId,
    );

void main() {
  test('membership and order are available before mounting the hierarchy', () {
    final registry = WindowRegistry();
    final local = makeEntry();
    final client = makeEntry(1);
    var changes = 0;
    registry.addListener(() => changes++);
    registry.register(local);
    registry.register(client);
    registry.register(local);
    expect(registry.register(makeEntry(1)), same(client));
    expect(changes, 2);
    registry.raise(local);
    registry.raise(local);
    expect(registry.windows, [local, client]);
    expect(registry.entriesByFocus, [client, local]);
    registry.remove(client);
    registry.remove(client);
    expect(registry.clients, isEmpty);
    expect(changes, 4);
    registry.dispose();
  });

  testWidgets('local commands work without native requests', (tester) async {
    final calls = <MethodCall>[];
    final key = await mountManager(tester, calls);
    final manager = key.currentState!;
    final entry = makeEntry();
    manager.pushWindow(entry);
    final rect = entry.windowRect;
    await manager.requestMaximized(entry.id, true);
    expect(entry.maximized, isTrue);
    await manager.requestMaximized(entry.id, false);
    expect(entry.windowRect, rect);
    await manager.requestMinimize(entry.id);
    expect(entry.minimized, isTrue);
    await manager.requestActivate(entry.id);
    expect(entry.minimized, isFalse);
    await manager.requestClose(entry.id);
    await manager.requestClose(entry.id);
    expect(manager.getAllWindows(), isEmpty);
    expect(calls.where((call) => call.method == 'close_window'), isEmpty);
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  testWidgets('local minimize and maximize permissions are independent',
      (tester) async {
    final manager = (await mountManager(tester, [])).currentState!;
    for (final (minimize, maximize) in [
      (false, false),
      (false, true),
      (true, false),
    ]) {
      final entry = WindowEntry(
        icon: const AssetImage('unused'),
        content: const SizedBox.expand(),
        allowMinimize: minimize,
        allowMaximize: maximize,
      );
      manager.pushWindow(entry);
      await tester.pumpAndSettle();
      final header =
          tester.widget<shadcn.HeaderBar>(find.byType(shadcn.HeaderBar));
      expect(header.isMinimizable, minimize);
      expect(find.byIcon(Icons.minimize_rounded),
          minimize ? findsOneWidget : findsNothing);
      expect(header.isMaximizable, maximize);
      expect(find.byIcon(Icons.crop_square_rounded),
          maximize ? findsOneWidget : findsNothing);

      final initial = entry.windowRect;
      await manager.requestMaximized(entry.id, true);
      expect(entry.maximized, maximize);
      expect(entry.restoreRectAfterMaximize, maximize ? initial : null);
      await manager.requestMaximized(entry.id, false);
      manager.finishWindowMove(entry, const Offset(400, 5));
      expect(entry.maximized, maximize);
      await manager.requestMaximized(entry.id, false);
      if (!maximize) {
        entry.toggleMaximize();
        expect(entry.maximized, isFalse);
        expect(entry.restoreRectAfterMaximize, isNull);
      }

      await manager.requestMinimize(entry.id);
      expect(entry.minimized, minimize);
      if (!minimize) {
        entry.minimized = true;
        expect(entry.minimized, isFalse);
        expect(manager.activeWindowId.value, entry.id);
      }
      await manager.requestClose(entry.id);
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  testWidgets('local close shares the headerbar decision and allows retry',
      (tester) async {
    final calls = <MethodCall>[];
    final manager = (await mountManager(tester, calls)).currentState!;
    final decision = Completer<bool>();
    var prompts = 0;
    final entry = WindowEntry(
      icon: const AssetImage('unused'),
      content: const SizedBox.expand(),
      onCloseRequested: () {
        prompts++;
        return decision.future;
      },
    );
    manager.pushWindow(entry);
    await tester.pumpAndSettle();
    final header = find.byType(shadcn.HeaderBar);
    tester.widget<shadcn.HeaderBar>(header).onClose!(tester.element(header));
    final pending = manager.requestClose(entry.id);
    expect(manager.requestClose(entry.id), same(pending));
    expect(prompts, 1);
    expect(manager.windowById(entry.id), same(entry));
    decision.complete(false);
    await pending;
    expect(manager.windowById(entry.id), same(entry));
    expect(manager.activeWindowId.value, entry.id);

    entry.onCloseRequested = () => throw StateError('confirmation failed');
    await expectLater(manager.requestClose(entry.id), throwsStateError);
    expect(manager.windowById(entry.id), same(entry));
    entry.onCloseRequested = () => true;
    await manager.requestClose(entry.id);
    expect(manager.windowById(entry.id), isNull);
    expect(calls.where((call) => call.method == 'close_window'), isEmpty);
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  testWidgets(
      'late local approval cannot close a window after manager disposal',
      (tester) async {
    final key = GlobalKey<WindowManagerState>();
    await tester.pumpWidget(shadcn.Theme(
      data: const shadcn.ThemeData(),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: WindowManager(key: key, enableZenithBackend: false),
      ),
    ));
    final manager = key.currentState!;
    final decision = Completer<bool>();
    final entry = makeEntry()..onCloseRequested = () => decision.future;
    manager.pushWindow(entry);
    final pending = manager.requestClose(entry.id);
    await tester.pumpWidget(const SizedBox());
    decision.complete(true);
    await pending;
    expect(tester.takeException(), isNull);
  });

  testWidgets('backend maximize and drag restore follow native state',
      (tester) async {
    final calls = <MethodCall>[];
    final manager = (await mountManager(tester, calls)).currentState!;
    await sendEvent(tester, 'commit_toplevel_surface', 1, 'xdg',
        {'has_decoration': true, 'decoration': 2});
    await sendEvent(tester, 'map_toplevel_surface', 1, 'xdg');
    final entry = manager.getAllWindows().single;
    entry.windowRect = const Rect.fromLTWH(150, 100, 240, 180);
    await manager.requestMaximized(entry.id, true);
    expect(entry.maximized, isFalse);
    await sendEvent(tester, 'commit_toplevel_surface', 1, 'xdg',
        {'x': 0, 'y': 0, 'width': 540, 'height': 440});
    await sendEvent(tester, 'set_toplevel_state', 1, 'xdg',
        {'visible': true, 'maximized': true});
    expect(entry.maximized, isTrue);
    final finder = find.byType(shadcn.HeaderBar);
    final header = tester.widget<shadcn.HeaderBar>(finder);
    final context = tester.element(finder);
    header.onDragStart!(
        context, DragDownDetails(globalPosition: const Offset(250, 40)));
    for (final x in [255.0, 260.0]) {
      if (x == 260) {
        await sendEvent(tester, 'commit_toplevel_surface', 1, 'xdg',
            {'x': 0, 'y': 0, 'width': 540, 'height': 439});
      }
      header.onDrag!(
          context,
          DragUpdateDetails(
              globalPosition: Offset(x, 45), delta: const Offset(5, 0)));
    }

    await tester.pump();
    expect(
        calls
            .where((c) => c.method == 'maximize_window')
            .map((c) => c.arguments['value']),
        [true, false]);
    final dragged = entry.windowRect;
    await sendEvent(tester, 'set_toplevel_state', 1, 'xdg',
        {'visible': true, 'maximized': false});
    expect(entry.windowRect, dragged);
    expect(entry.windowRect.size, const Size(240, 180));
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  for (final protocol in ['xdg', 'xwayland']) {
    for (final decorated in [false, true]) {
      testWidgets(
          '$protocol drag restore ignores old buffers (decorated: $decorated)',
          (tester) async {
        final calls = <MethodCall>[];
        final wm = (await mountManager(tester, calls)).currentState!;
        Future<void> event(String method,
                [Map<String, Object> args = const {}]) =>
            sendEvent(tester, method, 1, protocol, args);
        Future<void> commit(int w, int h) => event('commit_toplevel_surface', {
              'x': 0,
              'y': 0,
              'width': w,
              'height': h,
              'has_decoration': true,
              'decoration': decorated ? 2 : 1,
            });
        Future<void> state(bool value) =>
            event('set_toplevel_state', {'visible': true, 'maximized': value});

        await commit(260, 170);
        await event('map_toplevel_surface');
        await tester.pumpAndSettle();
        final entry = wm.clientWindow(1)!;
        const floating = Size(260, 170);
        expect(entry.windowRect.size, floating);
        await wm.requestMaximized(entry.id, true);
        await state(true);
        final height = 440 - entry.backendContentInsetTop.round();
        await commit(540, height);
        await tester.pumpAndSettle();
        calls.clear();

        const pointer = Offset(360, 140);
        Offset? origin;
        void move() {
          origin = wm.moveWindow(entry, const Offset(6, 4), pointer, origin);
        }

        move();
        await commit(540, height - 1);
        move();
        await state(false);
        final restored = entry.windowRect;
        expect(restored.size, floating);
        await commit(260, 170);
        await commit(540, height);
        expect(entry.windowRect, restored);
        expect(tester.getSize(find.byKey(entry.repaintBoundaryKey)), floating);
        move();
        expect(entry.windowRect, restored.shift(const Offset(6, 4)));
        await commit(260, 170);
        if (decorated) await commit(540, height - 1);
        wm.finishWindowMove(entry, pointer);
        await commit(540, height);
        expect(entry.windowRect.size, floating);
        final sizes = calls.where((c) => c.method == 'resize_window').map((c) =>
            Size(c.arguments['width'].toDouble(),
                c.arguments['height'].toDouble()));
        expect(sizes, isNotEmpty);
        expect(sizes, everyElement(floating));
        await commit(260, 170);
        await commit(300, 210);
        expect(entry.windowRect.size, const Size(300, 210));
        await tester.pumpWidget(const SizedBox());
        JdwmBackendSession.shared.dispose();
      });
    }

    testWidgets('$protocol release before restore preserves the edge drop',
        (tester) async {
      final calls = <MethodCall>[];
      final wm = (await mountManager(tester, calls)).currentState!;
      Future<void> event(String method,
              [Map<String, Object> args = const {}]) =>
          sendEvent(tester, method, 1, protocol, args);

      await event('commit_toplevel_surface', {
        'x': 0,
        'y': 0,
        'width': 260,
        'height': 170,
        'has_decoration': true,
        'decoration': 1,
      });
      await event('map_toplevel_surface');
      final entry = wm.clientWindow(1)!;
      await wm.requestMaximized(entry.id, true);
      await event('set_toplevel_state', {'visible': true, 'maximized': true});
      await event('commit_toplevel_surface',
          {'x': 0, 'y': 0, 'width': 540, 'height': 440});
      calls.clear();
      const pointer = Offset(131, 175);
      wm.moveWindow(entry, const Offset(2, 60), pointer, null);
      wm.finishWindowMove(entry, pointer);
      await tester.pump();
      expect(calls.where((c) => c.method == 'resize_window'), isEmpty);
      await event('set_toplevel_state', {'visible': true, 'maximized': false});
      expect(entry.windowDock, WindowDock.left);
      expect(entry.restoreRectAfterDock!.size, const Size(260, 170));
      expect(wm.targetRectForWindow(entry).size, const Size(270, 440));
      await tester.pumpWidget(const SizedBox());
      JdwmBackendSession.shared.dispose();
    });

    testWidgets('$protocol close waits for unmap and tolerates late replies',
        (tester) async {
      final calls = <MethodCall>[];
      final manager = (await mountManager(tester, calls)).currentState!;
      Future<void> map() async {
        await sendEvent(tester, 'commit_toplevel_surface', 1, protocol,
            {'has_decoration': true, 'decoration': 2});
        await sendEvent(tester, 'map_toplevel_surface', 1, protocol);
      }

      await map();
      final entry = manager.getAllWindows().single;
      entry.onCloseRequested = () => fail('Native client owns the decision');
      final messenger = tester.binding.defaultBinaryMessenger;
      const channel = MethodChannel('platform');
      var reply = Completer<void>();
      var closes = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'close_window') {
          expect(call.arguments, {'view_id': 1});
          closes++;
          await reply.future;
        }
        return null;
      });

      final header = find.byType(shadcn.HeaderBar);
      tester.widget<shadcn.HeaderBar>(header).onClose!(tester.element(header));
      final first = manager.requestClose(entry.id);
      expect(manager.requestClose(entry.id), same(first));
      reply.complete();
      await first;
      expect(closes, 1);
      expect(manager.getAllWindows().single, same(entry));

      reply = Completer<void>();
      final failed = expectLater(
          manager.requestClose(entry.id), throwsA(isA<PlatformException>()));
      reply.completeError(PlatformException(code: 'failed'));
      await failed;

      reply = Completer<void>();
      final late = manager.requestClose(entry.id);
      await sendEvent(tester, 'unmap_toplevel_surface', 1, protocol);
      await sendEvent(tester, 'unmap_toplevel_surface', 1, protocol);
      await map();
      final replacement = manager.getAllWindows().single;
      expect(replacement.id, isNot(entry.id));
      reply.complete();
      await late;
      await manager.requestClose(entry.id);
      expect(manager.getAllWindows().single, same(replacement));
      expect(closes, 3);
      await tester.pumpWidget(const SizedBox());
      JdwmBackendSession.shared.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    });
  }
}
