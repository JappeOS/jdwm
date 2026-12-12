import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'window.dart';
import 'window_registry.dart';
import 'ui/common/window_occlusion_stack.dart';

class WindowHierarchy extends StatelessWidget {
  final WindowRegistry registry;
  final Widget? alwaysOnTopWindow;

  const WindowHierarchy({
    super.key,
    required this.registry,
    this.alwaysOnTopWindow,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableProvider<WindowRegistry>.value(
      value: registry,
      builder: (context, _) {
        final ordered = context.watch<WindowRegistry>().entriesByFocus;
        return WindowOcclusionStack(
          contentKeys: [
            for (final entry in ordered) entry.repaintBoundaryKey,
            if (alwaysOnTopWindow != null) null,
          ],
          children: [
            // Windows, back-to-front by focus
            ...ordered.map(
              (e) => Window(
                entry: e,
                key: ValueKey(e.id),
              ),
            ),

            // Always-on-top overlay (e.g. a global toast layer)
            if (alwaysOnTopWindow != null)
              Positioned.fill(
                child: IgnorePointer(
                  ignoring: false,
                  child: alwaysOnTopWindow!,
                ),
              ),
          ],
        );
      },
    );
  }
}
