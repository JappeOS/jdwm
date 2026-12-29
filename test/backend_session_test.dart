import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/jdwm.dart';
import 'package:jdwm/src/adapters/riverpod/providers/subsurface_state.dart';
import 'package:jdwm/src/adapters/riverpod/providers/surface_state.dart';
import 'package:jdwm/src/backend/platform_api.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

Future<Object?> deliver(WidgetTester tester, String method, Object args) async {
  const codec = StandardMethodCodec();
  final reply = Completer<ByteData?>();
  tester.binding.channelBuffers.push('platform',
      codec.encodeMethodCall(MethodCall(method, args)), reply.complete);
  return codec.decodeEnvelope((await reply.future)!);
}

void main() {
  testWidgets('a detached session follows maps and unmaps and starts once',
      (tester) async {
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('platform'), (call) async {
      calls.add(call);
      return null;
    });
    final session = JdwmBackendSession();
    Future<WindowManagerState> mount() async {
      final key = GlobalKey<WindowManagerState>();
      await tester.pumpWidget(shadcn.Theme(
          data: const shadcn.ThemeData(),
          child: Directionality(
              textDirection: TextDirection.ltr,
              child: WindowManager(key: key, session: session))));
      await tester.pump();
      return key.currentState!;
    }

    final first = await mount();
    for (final id in [1, 2]) {
      await deliver(
          tester, 'map_toplevel_surface', {'view_id': id, 'protocol': 'xdg'});
    }
    await tester.pump();
    final retained = first.getAllWindows().first;
    await tester.pumpWidget(const SizedBox());
    await deliver(tester, 'unmap_toplevel_surface', {'view_id': 2});
    await deliver(
        tester, 'map_toplevel_surface', {'view_id': 3, 'protocol': 'xwayland'});
    await deliver(tester, 'set_toplevel_title',
        {'view_id': 1, 'title': 'Updated while detached'});
    await deliver(tester, 'commit_toplevel_surface',
        {'view_id': 1, 'protocol': 'xdg', 'allow_resize': false});
    final second = await mount();
    expect(second.getAllWindows().map((entry) => entry.backendViewId), [1, 3]);
    expect(second.getAllWindows().first, same(retained));
    expect(retained.title, 'Updated while detached');
    expect(retained.allowResize, isFalse);
    expect(second.managedWindowInfo(1)!.value.allowResize, isFalse);
    expect(second.activeWindowId.value, isNull);
    expect(
        calls.where((call) => call.method == 'startup_complete'), hasLength(1));
    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('invalid commits leave parent, children and protocol unchanged',
      (tester) async {
    final container = ProviderContainer();
    final api = container.read(platformApiProvider.notifier);
    api.init();
    final invalid = throwsA(isA<PlatformException>()
        .having((e) => e.code, 'code', 'invalid_event'));
    final rect = {'x': 0, 'y': 0, 'width': 20, 'height': 20};
    final parent = {
      'view_id': 1,
      'surface': {
        ...rect,
        'role': 1,
        'textureId': 1,
        'scale': 1,
        'source_box': {...rect, 'buffer_width': 20, 'buffer_height': 20},
        'input_region': {'x1': 0, 'y1': 0, 'x2': 20, 'y2': 20},
        'subsurfaces_below': [
          {'id': 2, 'x': 4, 'y': 5}
        ],
        'subsurfaces_above': [],
      },
      'has_xdg_surface': true,
      'xdg_surface': {...rect, 'role': 99}
    };
    await expectLater(deliver(tester, 'commit_surface', parent), invalid);
    expect(container.exists(surfaceStatesProvider(1)), isFalse);
    expect(container.exists(subsurfaceStatesProvider(2)), isFalse);
    await expectLater(
        deliver(tester, 'set_toplevel_state', {
          'view_id': 1,
          'protocol': 'xwayland',
          'visible': true,
          'maximized': false,
          'fullscreen': 1
        }),
        invalid);
    await expectLater(
        deliver(tester, 'map_toplevel_surface', {
          'view_id': 1,
          'protocol': 'xwayland',
          'allow_resize': 1,
        }),
        invalid);
    expect(api.isXwaylandView(1), isFalse);

    await deliver(tester, 'commit_surface', {
      ...parent,
      'xdg_surface': {...rect, 'role': 1}
    });
    expect(container.read(subsurfaceStatesProvider(2)).position,
        const Offset(4, 5));
    Future<Object?> opacity(Map<String, Object> metadata) =>
        deliver(tester, 'commit_surface', {
          ...parent,
          'xdg_surface': {...rect, 'role': 1},
          'surface': {...parent['surface'] as Map, ...metadata},
        });
    List<Rect> region() => container.read(surfaceStatesProvider(1)).opaqueRects;
    expect(region(), isEmpty);
    await opacity({
      'opaque_rect': [0, 0, 20, 20]
    });
    expect(region(), [const Rect.fromLTRB(0, 0, 20, 20)]);
    await opacity({
      'opaque_rect': [0, 0, 20, 20],
      'opaque_rects': Int32List.fromList([0, 0, 20, 5, 0, 15, 20, 20])
    });
    final bands = [
      const Rect.fromLTRB(0, 0, 20, 5),
      const Rect.fromLTRB(0, 15, 20, 20)
    ];
    expect(region(), bands);
    for (final malformed in [
      [0, 0, 1],
      [1, 1, 0, 2],
      [0, 0, double.nan, 2],
      List.filled(68, 0)
    ]) {
      await expectLater(opacity({'opaque_rects': malformed}), invalid);
      expect(region(), bands);
    }
    await opacity({
      'opaque_rects': [],
      'opaque_rect': [0, 0, 20, 20]
    });
    expect(region(), isEmpty);
    await deliver(tester, 'surface_destroyed', 1);
    await tester.pump(Duration.zero);
    expect(container.exists(surfaceStatesProvider(1)), isFalse);
    container.dispose();
  });
}
