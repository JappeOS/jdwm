import 'package:jdwm/src/ui/common/surface_presentation.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' as riverpod;
import 'package:flutter_test/flutter_test.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;
import 'package:jdwm/src/backend/platform_api.dart';
import 'package:jdwm/src/ui/common/window_layer.dart';
import 'package:jdwm/src/ui/common/window_preview.dart';
import 'package:jdwm/src/ui/common/popup_stack.dart';
import 'package:jdwm/src/ui/common/xdg_toplevel_surface.dart';
import 'package:jdwm/src/window_manager.dart';
import 'window_activation_test.dart' as helpers;

void main() {
  testWidgets('hidden layer retains state, cancels drags and excludes focus',
      (tester) async {
    final visible = ValueNotifier(true);
    final focus = FocusNode();
    var moves = 0;
    var cancels = 0;
    var keys = 0;
    final childKey = GlobalKey();
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: ValueListenableBuilder<bool>(
        valueListenable: visible,
        builder: (_, value, child) =>
            WindowLayer(visible: value, child: child!),
        child: Focus(
          focusNode: focus,
          onKeyEvent: (_, __) {
            keys++;
            return KeyEventResult.handled;
          },
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerMove: (_) => moves++,
            onPointerCancel: (_) => cancels++,
            child: SizedBox.expand(key: childKey),
          ),
        ),
      ),
    ));
    final element = childKey.currentContext;
    focus.requestFocus();
    await tester.pump();
    final gesture = await tester.startGesture(const Offset(20, 20));
    await gesture.moveBy(const Offset(5, 0));
    expect(moves, 1);
    visible.value = false;
    await tester.pump();
    await tester.pump();
    expect(cancels, 1);
    expect(focus.hasFocus, isFalse);
    focus.requestFocus();
    await tester.pump();
    expect(focus.hasFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await gesture.moveBy(const Offset(5, 0));
    await gesture.up();
    expect(moves, 1);
    expect(keys, 0);
    expect(find.byKey(childKey), findsNothing);
    expect(childKey.currentContext, same(element));
    visible.value = true;
    await tester.pump();
    expect(find.byKey(childKey), findsOneWidget);
    expect(childKey.currentContext, same(element));
    expect(focus.hasFocus, isFalse);
    await tester.pumpWidget(const SizedBox());
    focus.dispose();
    visible.dispose();
  });

  testWidgets(
      'visibility gates backend input and waits for native acknowledgement',
      (tester) async {
    final calls = <MethodCall>[];
    Completer<void>? acknowledgement;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('platform'), (call) async {
      calls.add(call);
      if (call.method == 'set_client_input_enabled') {
        await acknowledgement?.future;
      }
      return null;
    });
    final key = GlobalKey<WindowManagerState>();
    final visible = ValueNotifier(true);
    await tester.pumpWidget(shadcn.Theme(
      data: const shadcn.ThemeData(),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: ValueListenableBuilder<bool>(
          valueListenable: visible,
          builder: (_, value, __) => WindowManager(
            key: key,
            windowsVisible: value,
            monitors: const [
              MonitorConfig(id: 'main', bounds: Rect.fromLTWH(0, 0, 800, 600))
            ],
            monitorBuilder: (_, __) => const Text('shell'),
            monitorOverlayBuilder: (_, __) => const WindowPreview(viewId: 1),
          ),
        ),
      ),
    ));
    await tester.pump();
    await helpers.sendEvent(tester, 'commit_toplevel_surface', 1, 'xdg', {
      'has_decoration': true,
      'decoration': 2,
      'x': 0,
      'y': 0,
      'width': 200,
      'height': 100
    });
    await helpers.sendEvent(tester, 'map_toplevel_surface', 1, 'xdg');
    final manager = key.currentState!;
    final entry = manager.getAllWindows().single;
    final container = riverpod.ProviderScope.containerOf(
        tester.element(find.byType(XdgToplevelSurface)),
        listen: false);
    final api = container.read(platformApiProvider.notifier);
    final previewTexture = find.descendant(
        of: find.byType(WindowPreview), matching: find.byType(Texture));
    expect(previewTexture, findsOneWidget);
    acknowledgement = Completer<void>();
    visible.value = false;
    await tester.pump();
    expect(manager.windowsVisible, isFalse);
    expect(await manager.captureWindow(entry.id), isNull);
    expect(previewTexture, findsNothing);
    expect(manager.visibility.value.status, WindowVisibilityStatus.pending);
    // Do not make the clients invisible until their native input is blocked.
    expect(find.byType(XdgToplevelSurface), findsOneWidget);
    acknowledgement.complete();
    await tester.pump();
    await tester.pump();
    acknowledgement = null;
    expect(find.byType(PopupStack), findsNothing);
    expect(find.text('shell'), findsOneWidget);
    expect(find.byType(XdgToplevelSurface), findsNothing);
    expect(manager.getAllWindows().single, same(entry));
    expect(container.read(surfacePresentationProvider(1)).focusNode.hasFocus,
        isFalse);
    expect(
        calls
            .where((c) => c.method == 'set_client_input_enabled')
            .map((c) => c.arguments),
        [true, false]);
    calls.clear();
    manager.activateWindow(entry);
    await api.activateWindow(1, true);
    await api.pointerHoversView(1, Offset.zero);
    await api.sendMouseButtonEventToView(1, true);
    await api.touchDown(1, 1, Offset.zero);
    await api.touchMotion(1, Offset.zero);
    await api.touchUp(1);
    await api.insertText(1, 'secret');
    await api.emulateKeyCode(1, 30);
    expect(calls, isEmpty);
    await api.insertText(0, 'shell input');
    expect(calls.single.method, 'insert_text');
    // Newly mapped clients remain hidden and cannot acquire focus.
    await helpers.sendEvent(tester, 'commit_toplevel_surface', 2, 'xwayland',
        {'has_decoration': true, 'decoration': 2});
    await helpers.sendEvent(tester, 'map_toplevel_surface', 2, 'xwayland');
    expect(manager.getAllWindows(), hasLength(2));
    expect(find.byType(XdgToplevelSurface), findsNothing);
    acknowledgement = Completer<void>();
    visible.value = true;
    await tester.pump();
    expect(manager.windowsVisible, isFalse);
    expect(await manager.captureWindow(entry.id), isNull);
    expect(find.byType(XdgToplevelSurface), findsNothing);
    expect(previewTexture, findsNothing);
    acknowledgement.completeError(PlatformException(code: 'unavailable'));
    await tester.pump();
    expect(tester.takeException(), isA<PlatformException>());
    expect(manager.visibility.value.status, WindowVisibilityStatus.failed);
    expect(manager.visibility.value.acknowledged, isFalse);
    expect(previewTexture, findsNothing);
    acknowledgement = Completer<void>();
    final retry = manager.retryWindowVisibility();
    acknowledgement.complete();
    await tester.pump();
    await tester.pump();
    await retry;
    expect(
        manager.visibility.value.status, WindowVisibilityStatus.acknowledged);
    expect(previewTexture, findsOneWidget);
    expect(manager.windowsVisible, isTrue);
    expect(find.byType(XdgToplevelSurface), findsNWidgets(2));
    expect(container.read(surfacePresentationProvider(1)).focusNode.hasFocus,
        isFalse);
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
    visible.dispose();
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('platform'), null);
  });
  testWidgets('a late show acknowledgement cannot reopen input or previews',
      (tester) async {
    final requests = <Completer<void>>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('platform'), (call) async {
      if (call.method == 'set_client_input_enabled' && requests.length < 2) {
        final response = Completer<void>();
        requests.add(response);
        await response.future;
      }
      return null;
    });
    final key = GlobalKey<WindowManagerState>();
    Future<void> show(bool visible) => tester.pumpWidget(Directionality(
          textDirection: TextDirection.ltr,
          child: WindowManager(key: key, windowsVisible: visible),
        ));
    await show(true);
    await show(false);
    requests.last.complete();
    await tester.pump();
    requests.first.complete();
    await tester.pump();
    final manager = key.currentState!;
    expect(manager.visibility.value.acknowledged, isFalse);
    expect(
        manager.visibility.value.status, WindowVisibilityStatus.acknowledged);
    expect(manager.windowsVisible, isFalse);
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });
}
