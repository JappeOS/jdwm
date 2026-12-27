import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/jdwm.dart';
import 'package:jdwm/src/window_resize_gesture_detector.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

Future<WindowManagerState> mount(WidgetTester tester) async {
  final key = GlobalKey<WindowManagerState>();
  await tester.pumpWidget(shadcn.Theme(
    data: const shadcn.ThemeData(),
    child: Directionality(
      textDirection: TextDirection.ltr,
      child: WindowManager(
        key: key,
        enableZenithBackend: false,
        monitors: const [
          MonitorConfig(
            id: 'main',
            bounds: Rect.fromLTWH(0, 0, 800, 600),
            margin: EdgeInsets.all(20),
          ),
        ],
      ),
    ),
  ));
  return key.currentState!;
}

void main() {
  testWidgets('the first measurement centers the frame including its toolbar',
      (tester) async {
    final wm = await mount(tester);
    var tapped = false;
    final entry = WindowEntry(
      icon: const AssetImage('unused'),
      sizeToContent: true,
      content: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => tapped = true,
        child: const SizedBox(width: 260, height: 140),
      ),
    );
    entry.toolbar = const SizedBox(height: 40);
    wm.pushWindow(entry);
    await tester.pump();
    expect(tester.getTopLeft(find.byKey(entry.repaintBoundaryKey)),
        const Offset(270, 250));
    await tester.tapAt(const Offset(280, 260));
    expect(tapped, isTrue);
    await tester.pumpAndSettle();
    expect(entry.windowRect, const Rect.fromLTWH(270, 210, 260, 180));
    expect(tester.getTopLeft(find.byKey(entry.repaintBoundaryKey)),
        const Offset(270, 250));

    entry.toolbar = const SizedBox(height: 60);
    await tester.pumpAndSettle();
    expect(entry.windowRect, const Rect.fromLTWH(270, 210, 260, 200));
  });

  testWidgets(
      'a floating window tracks its content and toolbar at a fixed origin',
      (tester) async {
    final wm = await mount(tester);
    final desired = ValueNotifier(const Size(230, 120));
    final entry = WindowEntry(
      icon: const AssetImage('unused'),
      sizeToContent: true,
      content: ValueListenableBuilder<Size>(
        valueListenable: desired,
        builder: (_, size, __) => LayoutBuilder(
          builder: (_, constraints) => SizedBox.fromSize(size: size),
        ),
      ),
    );
    entry.windowRect = const Rect.fromLTWH(45, 50, 180, 160);
    wm.pushWindow(entry);
    await tester.pumpAndSettle();
    final body = find.byKey(entry.repaintBoundaryKey);
    final header = find.byType(shadcn.HeaderBar);
    final toolbarHeight = tester.getSize(header).height;
    void checkSize(Size size) {
      expect(entry.windowRect,
          Rect.fromLTWH(45, 50, size.width, size.height + toolbarHeight));
      expect(wm.frameRectForWindow(entry), entry.windowRect);
      expect(tester.getSize(header).width, size.width);
      expect(tester.getSize(body), size);
    }

    checkSize(desired.value);
    expect(find.byType(WindowResizeGestureDetector), findsNothing);
    desired.value = const Size(400, 200);
    await tester.pumpAndSettle();
    checkSize(desired.value);
    desired.value = const Size(15, 20);
    await tester.pumpAndSettle();
    expect(entry.windowRect.width, greaterThanOrEqualTo(entry.minSize.width));
    expect(entry.windowRect.height, entry.minSize.height);
    desired.value = const Size(320, 190);
    await tester.pumpAndSettle();
    checkSize(desired.value);
    entry.toolbar = const SizedBox(height: 52);
    await tester.pumpAndSettle();
    expect(entry.windowRect, const Rect.fromLTWH(45, 50, 320, 242));
    entry.windowRect = const Rect.fromLTWH(90, 110, 500, 300);
    await tester.pumpAndSettle();
    expect(entry.windowRect, const Rect.fromLTWH(90, 110, 320, 242));
  });

  testWidgets('a compact column wraps its children and remains interactive',
      (tester) async {
    final wm = await mount(tester);
    var tapped = false;
    final entry = WindowEntry(
      icon: const AssetImage('unused'),
      sizeToContent: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(width: 260, height: 110),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => tapped = true,
            child: const SizedBox(width: 180, height: 60),
          ),
        ],
      ),
    );
    wm.pushWindow(entry);
    await tester.pumpAndSettle();
    final body = find.byKey(entry.repaintBoundaryKey);
    expect(tester.getSize(body), const Size(260, 170));
    await tester.tapAt(tester.getBottomLeft(body) + const Offset(130, -5));
    expect(tapped, isTrue);
  });

  testWidgets('borderless content respects monitor limits and managed frames',
      (tester) async {
    final wm = await mount(tester);
    final desired = ValueNotifier(const Size(1200, 900));
    final entry = WindowEntry(
      icon: const AssetImage('unused'),
      sizeToContent: true,
      usesToolbar: false,
      minSize: const Size(60, 35),
      content: ValueListenableBuilder<Size>(
        valueListenable: desired,
        builder: (_, size, __) => SizedBox.fromSize(size: size),
      ),
    );
    wm.pushWindow(entry);
    await tester.pumpAndSettle();
    final body = find.byKey(entry.repaintBoundaryKey);
    expect(tester.getSize(body), const Size(760, 560));
    expect(entry.windowRect.size, const Size(760, 560));
    desired.value = const Size(190, 96);
    await tester.pumpAndSettle();
    expect(entry.windowRect.size, desired.value);
    final floating = entry.windowRect;
    await wm.requestMaximized(entry.id, true);
    await tester.pumpAndSettle();
    desired.value = const Size(35, 18);
    await tester.pumpAndSettle();
    expect(entry.windowRect, floating);
    expect(tester.getSize(body), const Size(760, 560));
    await wm.requestMaximized(entry.id, false);
    await tester.pumpAndSettle();
    expect(entry.windowRect.size, entry.minSize);
    entry.windowDock = WindowDock.left;
    await tester.pumpAndSettle();
    expect(tester.getSize(body), entry.minSize);
    expect(tester.getTopLeft(body), const Offset(20, 20));
    entry.fullscreen = true;
    await tester.pumpAndSettle();
    expect(tester.getSize(body), const Size(800, 600));
    entry.fullscreen = false;
    entry.windowDock = WindowDock.normal;
    await tester.pumpAndSettle();
    expect(tester.getSize(body), entry.minSize);
    desired.value = const Size(200, 150);
    await tester.pumpAndSettle();
    expect(entry.windowRect.size, desired.value);
  });
}
