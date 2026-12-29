// Run with benchmark/run_phase4.sh <checkout> occlusion.dart.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FrameTiming;

import 'package:flutter/widgets.dart';
import 'package:jdwm/jdwm.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  final key = GlobalKey<WindowManagerState>();
  runApp(shadcn.Theme(
    data: const shadcn.ThemeData(),
    child: MediaQuery(
      data: const MediaQueryData(disableAnimations: true),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: WindowManager(
          key: key,
          enableZenithBackend: false,
          monitors: const [
            MonitorConfig(id: 'left', bounds: Rect.fromLTWH(0, 0, 640, 600)),
            MonitorConfig(id: 'right', bounds: Rect.fromLTWH(640, 0, 640, 600)),
          ],
        ),
      ),
    ),
  ));
  await binding.endOfFrame;
  final wm = key.currentState!;
  final samples = <FrameTiming>[];
  binding.addTimingsCallback(samples.addAll);
  final entries = <WindowEntry>[];
  for (final count in [3, 13, 20, 30]) {
    while (entries.length < count) {
      final i = entries.length;
      final entry = WindowEntry(
        icon: const AssetImage('unused'),
        usesToolbar: false,
        content: const ColoredBox(color: Color(0x804488cc)),
      );
      entry.windowRect = Rect.fromLTWH(
          (i * 43 % 280).toDouble(), (i * 37 % 310).toDouble(), 360, 280);
      entries.add(entry);
      wm.pushWindow(entry, monitorId: 'left');
    }
    for (final scene in ['overlap', 'fullscreen', 'spanning']) {
      entries.last.fullscreen = scene != 'overlap';
      final x = scene == 'spanning' ? 350.0 : 280.0;
      // Move a lower window to exercise mask recomputation on every frame.
      Future<void> move(int i) {
        entries.first.windowRect = Rect.fromLTWH(x, 100.0 + i % 2, 360, 280);
        return binding.endOfFrame;
      }

      for (var i = 0; i < 10; i++) {
        await move(i);
      }
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      samples.clear();
      for (var i = 0; i < 60; i++) {
        await move(i);
      }
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      int p95(List<int> times) =>
          (times..sort())[(times.length * .95).ceil() - 1];
      stdout.writeln(jsonEncode({
        'windows': count,
        'scene': scene,
        'frames': samples.length,
        'build_p95_us':
            p95(samples.map((f) => f.buildDuration.inMicroseconds).toList()),
        'raster_p95_us':
            p95(samples.map((f) => f.rasterDuration.inMicroseconds).toList()),
      }));
    }
    entries.last.fullscreen = false;
  }
  exit(0);
}
