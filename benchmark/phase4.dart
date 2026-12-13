// Run in a generated Linux Flutter runner with JDWM as a path dependency.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FrameTiming;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:jdwm/jdwm.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

const codec = StandardMethodCodec();
int resizes = 0;

class _Binding extends WidgetsFlutterBinding {
  @override
  BinaryMessenger createBinaryMessenger() =>
      _Messenger(super.createBinaryMessenger());
}

class _Messenger implements BinaryMessenger {
  final BinaryMessenger delegate;
  _Messenger(this.delegate);

  @override
  Future<ByteData?>? send(String channel, ByteData? data) {
    if (channel != 'platform') return delegate.send(channel, data);
    if (codec.decodeMethodCall(data!).method == 'resize_window') resizes++;
    return Future.value(codec.encodeSuccessEnvelope(null));
  }

  @override
  void setMessageHandler(String channel, MessageHandler? handler) =>
      delegate.setMessageHandler(channel, handler);

  @override
  Future<void> handlePlatformMessage(String channel, ByteData? data,
      PlatformMessageResponseCallback? callback) async {
    ServicesBinding.instance.channelBuffers
        .push(channel, data, callback ?? (_) {});
  }
}

Future<void> event(String name, int id,
    [Map<String, Object> fields = const {}]) {
  final done = Completer<void>();
  ServicesBinding.instance.channelBuffers.push(
      'platform',
      codec.encodeMethodCall(
          MethodCall(name, {'view_id': id, 'protocol': 'xdg', ...fields})),
      (reply) {
    try {
      codec.decodeEnvelope(reply!);
      done.complete();
    } catch (e, s) {
      done.completeError(e, s);
    }
  });
  return done.future;
}

Future<void> main() async {
  final binding = _Binding();
  final key = GlobalKey<WindowManagerState>();
  final previews = ValueNotifier(false);
  runApp(shadcn.Theme(
      data: const shadcn.ThemeData(),
      child: Directionality(
          textDirection: TextDirection.ltr,
          child: WindowManager(
              key: key,
              monitors: const [
                MonitorConfig(
                    id: 'profile', bounds: Rect.fromLTWH(0, 0, 1024, 640))
              ],
              monitorOverlayBuilder: (_, __) => ValueListenableBuilder<bool>(
                  valueListenable: previews,
                  builder: (_, on, __) => on
                      ? Wrap(children: [
                          for (var id = 1; id <= 50; id++)
                            WindowPreview(viewId: id, width: 80, height: 50)
                        ])
                      : const SizedBox.shrink())))));
  await binding.endOfFrame;
  final wm = key.currentState!;
  for (var id = 1; id <= 50; id++) {
    await event('commit_toplevel_surface', id,
        {'x': 0, 'y': 0, 'width': 240, 'height': 160});
    await event('map_toplevel_surface', id);
    wm.getAllWindows().last.windowRect =
        Rect.fromLTWH((id % 10) * 61.0, (id ~/ 10) * 47.0, 240, 160);
  }
  await Future<void>.delayed(const Duration(seconds: 2));
  var notifications = 0;
  wm.addWindowStateListener(() => notifications++);
  final samples = <FrameTiming>[];
  binding.addTimingsCallback(samples.addAll);
  final window = wm.getAllWindows().last;
  for (final workload in [
    'idle',
    'overlap',
    'resize',
    'previews',
    'popup churn'
  ]) {
    samples.clear();
    resizes = 0;
    notifications = 0;
    final watch = Stopwatch()..start();
    previews.value = workload == 'previews';
    var pointerPosition =
        wm.frameRectForWindow(window).centerRight + const Offset(3, 0);
    if (workload == 'resize') {
      binding.handlePointerEvent(
          PointerDownEvent(pointer: 77, position: pointerPosition));
      await event('interactive_resize', 50, {'edge': 8});
    }
    for (var i = 0; i < 60; i++) {
      if (workload == 'resize') {
        const delta = Offset(1, 0);
        pointerPosition += delta;
        binding.handlePointerEvent(PointerMoveEvent(
            pointer: 77,
            position: pointerPosition,
            delta: delta,
            buttons: kPrimaryButton));
      }
      if (workload == 'overlap') {
        window.windowRect = Rect.fromLTWH(250.0 + (i % 2), 180, 240, 160);
      }
      if (workload == 'popup churn') {
        await event('map_xdg_surface', 100 + i, {'role': 2});
        await event('unmap_xdg_surface', 100 + i, {'role': 2});
        final done = Completer<void>();
        binding.channelBuffers.push(
            'platform',
            codec.encodeMethodCall(MethodCall('surface_destroyed', 100 + i)),
            (_) => done.complete());
        await done.future;
      }
      if (workload != 'idle') await binding.endOfFrame;
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
    if (workload == 'resize') {
      binding.handlePointerEvent(
          PointerUpEvent(pointer: 77, position: pointerPosition));
      if (resizes == 0) throw StateError('Resize gesture missed its target');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    int? percentile(List<int> values, double p) => values.isEmpty
        ? null
        : (values..sort())[(values.length * p).ceil() - 1];
    final build = samples.map((f) => f.buildDuration.inMicroseconds).toList();
    final raster = samples.map((f) => f.rasterDuration.inMicroseconds).toList();
    stdout.writeln(jsonEncode({
      'workload': workload,
      'windows': 50,
      'frames': samples.length,
      'duration_ms': watch.elapsedMilliseconds,
      'build_p95_us': percentile(build, .95),
      'build_p99_us': percentile(build, .99),
      'raster_p95_us': percentile(raster, .95),
      'raster_p99_us': percentile(raster, .99),
      'resizes': resizes,
      'legacy_notifications': notifications
    }));
  }
  exit(0);
}
