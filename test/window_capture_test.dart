import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/jdwm.dart';
import 'package:jdwm/src/ui/common/window_capture.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'backend_session_test.dart' show deliver;
import 'window_activation_test.dart' show mountManager, sendEvent;

void main() {
  testWidgets('capture cannot cross an unmap and remap of the same view',
      (tester) async {
    final wm = (await mountManager(tester, [])).currentState!;
    await sendEvent(tester, 'commit_toplevel_surface', 7, 'xdg',
        {'x': 0, 'y': 0, 'width': 200, 'height': 140});
    await sendEvent(tester, 'map_toplevel_surface', 7, 'xdg');
    final original = wm.clientWindow(7)!;
    late Future<Uint8List?> capture;
    await tester.runAsync(() async {
      expect(await wm.captureWindow(original.id), isNotNull);
      capture = wm.captureWindow(original.id);
    });

    const view = {'view_id': 7, 'protocol': 'xdg'};
    await deliver(tester, 'unmap_toplevel_surface', view);
    await deliver(tester, 'map_toplevel_surface', view);
    expect(wm.clientWindow(7)!.id, isNot(original.id));
    await tester.runAsync(() async => expect(await capture, isNull));
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });

  testWidgets('capture follows painted content, visibility and membership',
      (tester) async {
    final key = GlobalKey<WindowManagerState>();
    Future<void> mount(bool visible) => tester.pumpWidget(shadcn.Theme(
          data: const shadcn.ThemeData(),
          child: Directionality(
              textDirection: TextDirection.ltr,
              child: WindowManager(
                  key: key,
                  enableZenithBackend: false,
                  windowsVisible: visible)),
        ));
    await mount(true);
    final wm = key.currentState!;
    final entry = WindowEntry(
        icon: const AssetImage('unused'),
        usesToolbar: false,
        content:
            const SizedBox.expand(child: ColoredBox(color: Color(0xff445566))),
        initialSize: const Size(220, 160));
    wm.pushWindow(entry);
    expect(await wm.captureWindow(entry.id), isNull);
    await tester.pump();
    await tester.runAsync(() async {
      final bytes = await wm.captureWindow(entry.id);
      expect(bytes, isNotNull);
      final codec = await ui.instantiateImageCodec(bytes!);
      final frame = await codec.getNextFrame();
      expect(frame.image.width, 220);
      expect(frame.image.height, 160);
      frame.image.dispose();
      codec.dispose();
    });
    final boundary = entry.repaintBoundaryKey.currentContext!.findRenderObject()
        as RenderWindowContent;
    await tester.runAsync(() async {
      late ui.Image acquired;
      await expectLater(
          boundary.capture(() => true, encode: (image) async {
            acquired = image;
            throw StateError('encoding failed');
          }),
          throwsStateError);
      expect(acquired.debugDisposed, isTrue);
      expect(
          await boundary.capture(() => true, encode: (image) async {
            acquired = image;
            return null;
          }),
          isNull);
      expect(acquired.debugDisposed, isTrue);
      expect(
          await boundary.capture(() => !entry.minimized, encode: (image) async {
            await wm.requestMinimize(entry.id);
            return encodeWindowImage(image);
          }),
          isNull);
      await wm.requestRestore(entry.id);
    });
    await mount(false);
    expect(await wm.captureWindow(entry.id), isNull);
    await mount(true);
    await wm.requestMinimize(entry.id);
    expect(await wm.captureWindow(entry.id), isNull);
    await wm.requestRestore(entry.id);
    await tester.pump();
    await tester.runAsync(() async {
      final pending = wm.captureWindow(entry.id);
      await wm.requestClose(entry.id);
      expect(await pending, isNull);
    });
    expect(await wm.captureWindow(entry.id), isNull);
  });
}
