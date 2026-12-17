import 'package:provider/provider.dart';
import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' show kDefaultDuration;

import 'ui/common/window_motion.dart';
import 'ui/common/window_occlusion_stack.dart';
import 'window.dart';
import 'window_entry.dart';
import 'window_registry.dart';

class WindowHierarchy extends StatefulWidget {
  final WindowRegistry registry;
  final WindowMotions motions;
  final Widget? alwaysOnTopWindow;

  const WindowHierarchy({
    super.key,
    required this.registry,
    required this.motions,
    this.alwaysOnTopWindow,
  });

  @override
  State<WindowHierarchy> createState() => _WindowHierarchyState();
}

class _WindowHierarchyState extends State<WindowHierarchy> {
  final _closing =
      <WindowEntryId, ({ClosingFrame frame, int index, int? view})>{};
  late List<WindowEntry> _ordered;

  @override
  void initState() {
    super.initState();
    _ordered = widget.registry.entriesByFocus;
    widget.registry.addListener(_sync);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled ||
        (MediaQuery.maybeDisableAnimationsOf(context) ?? false)) {
      _clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final keys = <GlobalKey?>[
      for (final entry in _ordered) entry.repaintBoundaryKey
    ];
    final children = <Widget>[
      for (final entry in _ordered)
        Window(entry: entry, motions: widget.motions, key: ValueKey(entry.id)),
    ];
    for (final item in _closing.entries) {
      final index = item.value.index.clamp(0, children.length);
      final frame = item.value.frame;
      keys.insert(index, null);
      children.insert(
          index,
          Positioned.fill(
            key: ObjectKey(frame),
            child: IgnorePointer(
              child: TweenAnimationBuilder<double>(
                tween: Tween(begin: 1, end: 0),
                duration: kDefaultDuration,
                curve: Curves.easeInCubic,
                onEnd: () => setState(() => _remove(item.key)),
                child: RawImage(image: frame.image, fit: BoxFit.fill),
                builder: (_, progress, child) => Stack(children: [
                  Positioned.fromRect(
                    rect: scaledFrame(frame.rect, progress),
                    child: Opacity(
                        opacity: frame.opacity * progress, child: child),
                  ),
                ]),
              ),
            ),
          ));
    }
    if (widget.alwaysOnTopWindow case final overlay?) {
      keys.add(null);
      children.add(Positioned.fill(child: overlay));
    }
    return ListenableProvider<WindowRegistry>.value(
        value: widget.registry,
        child: WindowOcclusionStack(contentKeys: keys, children: children));
  }

  @override
  void dispose() {
    widget.registry.removeListener(_sync);
    _clear();
    super.dispose();
  }

  void _sync() {
    final next = widget.registry.entriesByFocus;
    for (final entry in _ordered) {
      if (widget.registry.lookup(entry.id) != null) continue;
      widget.motions.opening.remove(entry.id);

      final frame = widget.motions.presentations[entry.id]?.closeFrame();
      if (frame != null) {
        _closing[entry.id] = (
          frame: frame,
          index: _ordered.indexOf(entry),
          view: entry.backendViewId
        );
      }
    }
    for (final id in _closing.keys.toList()) {
      final view = _closing[id]!.view;
      if (view != null && widget.registry.clients.containsKey(view)) {
        _remove(id);
      }
    }
    setState(() => _ordered = next);
  }

  void _remove(WindowEntryId id) => _closing.remove(id)?.frame.image.dispose();

  void _clear() {
    for (final item in _closing.values) {
      item.frame.image.dispose();
    }
    _closing.clear();
  }
}
