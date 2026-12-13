import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/jdwm.dart';

import 'window_activation_test.dart' show mountManager, sendEvent;

void main() {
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
    await sendEvent(tester, 'interactive_move', 50, 'xdg');
    await sendEvent(tester, 'set_window_metadata', 1, 'xdg',
        {'wm_class': 'test', 'revision': 1});
    expect(summaryChanges, 1);
    expect(orderChanges, 0);
    await tester.pumpWidget(const SizedBox());
    JdwmBackendSession.shared.dispose();
  });
}
