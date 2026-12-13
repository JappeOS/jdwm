import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jdwm/jdwm.dart';
import 'package:jdwm/src/adapters/riverpod/providers/surface_state.dart';
import 'package:jdwm/src/adapters/riverpod/providers/xdg_surface_state.dart';
import 'package:jdwm/src/adapters/riverpod/providers/xdg_toplevel_state.dart';
import 'package:jdwm/src/adapters/riverpod/providers/xdg_popup_state.dart';
import 'package:jdwm/src/backend/platform_api.dart';
import 'package:jdwm/src/ui/common/surface_presentation.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

void main() {
  testWidgets('50-client lifecycle batches return to the warm-up counts',
      (tester) async {
    final releases = <int>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('platform'),
      (call) async {
        if (call.method == 'unregister_view_texture') {
          releases.add(call.arguments as int);
        }
        return null;
      },
    );
    final session = JdwmBackendSession();
    final manager = GlobalKey<WindowManagerState>();
    final previews = ValueNotifier<List<int>>([]);
    Future<void> mount() => tester.pumpWidget(shadcn.Theme(
        data: const shadcn.ThemeData(),
        child: Directionality(
            textDirection: TextDirection.ltr,
            child: WindowManager(
                key: manager,
                session: session,
                monitorOverlayBuilder: (context, _) {
                  return ValueListenableBuilder<List<int>>(
                      valueListenable: previews,
                      builder: (_, ids, __) => Wrap(children: [
                            for (final id in ids)
                              WindowPreview(viewId: id, width: 20, height: 20),
                          ]));
                }))));
    Future<void> settle() async {
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
    }

    Future<void> send(String method, Object args) async {
      final reply = Completer<void>();
      tester.binding.channelBuffers.push(
          'platform',
          const StandardMethodCodec()
              .encodeMethodCall(MethodCall(method, args)), (data) {
        const StandardMethodCodec().decodeEnvelope(data!);
        reply.complete();
      });
      await reply.future;
    }

    Map<String, Object> view(int id) => {'view_id': id, 'protocol': 'xdg'};
    await mount();
    await settle();
    ProviderContainer scope() => tester
        .widget<UncontrolledProviderScope>(
            find.byType(UncontrolledProviderScope))
        .container;
    var container = scope();
    final textures =
        container.read(platformApiProvider.notifier).surfaceTextures;
    final ids = <int>[];
    final nodes = <FocusNode>[];
    Map<String, int> counts() {
      var liveNodes = 0;
      void listener() {}
      for (final node in nodes) {
        try {
          node.addListener(listener);
        } on FlutterError {
          continue; // ChangeNotifier rejects listeners after disposal in tests.
        }
        node.removeListener(listener);
        liveNodes++;
      }
      return {
        'wireProviders': ids.fold(
            0,
            (sum, id) =>
                sum +
                [
                  container.exists(surfaceStatesProvider(id)),
                  container.exists(xdgSurfaceStatesProvider(id)),
                  container.exists(xdgToplevelStatesProvider(id)),
                  container.exists(xdgPopupStatesProvider(id)),
                ].where((exists) => exists).length),
        'presentations': ids
            .where((id) => container.exists(surfacePresentationProvider(id)))
            .length,
        'focusNodes': liveNodes,
        'textureUsers': textures.attachedUsers,
        'pendingReleases': textures.pendingReleases,
        'inventory': manager.currentState!.managedWindowIds.value.length,
      };
    }

    final warmup = counts();
    for (var batch = 0; batch < 3; batch++) {
      final clients = List.generate(50, (i) => 100 * batch + i + 1);
      final popup = clients.last + 1;
      ids.addAll([...clients, popup]);
      for (final id in clients) {
        await send('commit_toplevel_surface',
            {...view(id), 'x': 0, 'y': 0, 'width': 180, 'height': 120});
        await send('map_toplevel_surface', view(id));
      }
      previews.value = clients;
      await settle();
      for (final id in clients) {
        nodes.add(container.read(surfacePresentationProvider(id)).focusNode);
      }
      await send('map_xdg_surface', {'view_id': popup, 'role': 2});
      await settle();
      final peak = counts();
      expect(peak['inventory'], 50);
      expect(peak['textureUsers'], greaterThanOrEqualTo(100));
      await send('unmap_toplevel_surface', view(clients.first));
      await settle();
      expect(
          container.exists(xdgToplevelStatesProvider(clients.first)), isTrue);
      await send('map_toplevel_surface', view(clients.first));
      await tester.pumpWidget(const SizedBox());
      await mount();
      container = scope();
      await settle();
      expect(manager.currentState!.managedWindowIds.value,
          unorderedEquals(clients));

      await send('unmap_xdg_surface', {'view_id': popup, 'role': 2});
      await send('surface_destroyed', popup);
      for (final id in clients) {
        await send('texture_destroyed', id);
      }
      expect(textures.pendingReleases, greaterThan(0));
      await settle();
      previews.value = [];
      await settle();
      final after = counts();
      debugPrint(jsonEncode({
        'batch': batch + 1,
        'warmup': warmup,
        'peak': peak,
        'after': after
      }));
      expect(after, warmup);
      expect(releases.where(clients.contains), unorderedEquals(clients));
    }
    await tester.pumpWidget(const SizedBox());
    previews.dispose();
    session.dispose();
  });
}
