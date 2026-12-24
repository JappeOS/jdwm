import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' show kDefaultDuration;

import '../../window_entry.dart';
import 'genie.dart';
import 'window_capture.dart';

/// Return the item's fully shown bounds in global Flutter logical pixels.
typedef WindowMinimizeTargetResolver = Rect? Function(WindowEntryId id);

bool windowAnimationsEnabled(BuildContext context) {
  // The desktop pins Flutter 3.32, which predates TickerMode.valuesOf.
  // ignore: deprecated_member_use
  return TickerMode.of(context) &&
      !(MediaQuery.maybeDisableAnimationsOf(context) ?? false);
}

/// Presentation hooks scoped to a single mounted manager.
class WindowMotions {
  final _presentations = <WindowEntryId, WindowMotionState>{};
  final _targets = <Object, WindowMinimizeTargetResolver>{};
  final opening = <WindowEntryId>{};

  WindowMotionState? presentation(WindowEntryId id) => _presentations[id];

  void attach(WindowEntryId id, WindowMotionState state) {
    _presentations[id] = state;
  }

  void detach(WindowEntryId id, WindowMotionState state) {
    if (identical(_presentations[id], state)) _presentations.remove(id);
  }

  VoidCallback register(WindowMinimizeTargetResolver resolver) {
    final token = Object();
    _targets[token] = resolver;
    return () => _targets.remove(token);
  }

  Rect? resolve(WindowEntryId id, RenderBox box) {
    for (final resolver in _targets.values.toList().reversed) {
      final global = resolver(id);
      if (global == null || !global.isFinite || global.isEmpty) continue;

      final local = Rect.fromPoints(box.globalToLocal(global.topLeft),
          box.globalToLocal(global.bottomRight));
      if (local.isFinite && !local.isEmpty) return local;
    }
    return null;
  }
}

class WindowMotion extends StatefulWidget {
  final WindowMotions motions;
  final WindowEntryId id;
  final Rect frame;
  final GlobalKey boundary;
  final bool minimized;
  final bool maximized;
  final bool fullscreen;
  final WindowDock dock;
  final Widget child;

  const WindowMotion({
    required this.motions,
    required this.id,
    required this.frame,
    required this.boundary,
    required this.minimized,
    required this.maximized,
    required this.fullscreen,
    required this.dock,
    required this.child,
    super.key,
  });

  double get _outset =>
      fullscreen || maximized || dock != WindowDock.normal ? 0 : 48;

  @override
  WindowMotionState createState() => WindowMotionState();
}

class WindowMotionState extends State<WindowMotion>
    with SingleTickerProviderStateMixin {
  late final _animation =
      AnimationController(vsync: this, duration: kDefaultDuration, value: 1)
        ..addStatusListener(_completed);
  Rect? _from;
  Rect? _minimizeFrame;
  ui.Image? _image;
  GenieMesh? _mesh;
  bool _enabled = false;
  bool _dragRestore = false;
  bool _preparing = false;
  int _revision = 0;

  double get _opacity =>
      _from == null ? Curves.easeOutCubic.transform(_animation.value) : 1;

  @override
  void initState() {
    super.initState();
    widget.motions.attach(widget.id, this);
    if (widget.minimized) _animation.value = 0;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _enabled = windowAnimationsEnabled(context);

    final open = widget.motions.opening.remove(widget.id);
    if (!_enabled) {
      _finish();
    } else if (open && !widget.minimized) {
      _animation.forward(from: 0);
    }
  }

  @override
  void didUpdateWidget(WindowMotion oldWidget) {
    super.didUpdateWidget(oldWidget);
    final dragRestore = _dragRestore && !widget.maximized;
    final fullscreenChanged = widget.fullscreen != oldWidget.fullscreen;
    if (!widget.maximized || fullscreenChanged) _dragRestore = false;
    if (!_enabled) {
      _finish();
    } else if (oldWidget.minimized != widget.minimized) {
      _visibilityChanged(oldWidget);
    } else if (!widget.minimized && oldWidget.frame != widget.frame) {
      // Fullscreen owns the frame until exit. A client can change its
      // underlying maximized or docked state while the transition runs.
      final placementChanged = widget.maximized != oldWidget.maximized ||
          (widget.dock != oldWidget.dock && widget.dock != WindowDock.normal);
      if (fullscreenChanged ||
          (!widget.fullscreen && !dragRestore && placementChanged)) {
        final start = _visual(oldWidget.frame);
        _release();
        _animation.forward(from: 0);
        _from = start;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _animation,
      child: ExcludeFocus(
        excluding: widget.minimized,
        child: IgnorePointer(ignoring: widget.minimized, child: widget.child),
      ),
      builder: (context, child) {
        return _FrameTransform(
          frame: widget.frame,
          visual: _visual(widget.frame),
          opacity: _opacity,
          painter: _mesh == null
              ? null
              : _GeniePainter(_mesh!, 1 - _animation.value),
          child: widget.minimized && _animation.isDismissed ? null : child,
        );
      },
    );
  }

  @override
  void dispose() {
    widget.motions.detach(widget.id, this);
    _release();
    _animation.dispose();
    super.dispose();
  }

  void interact({bool restoring = false}) {
    if (restoring) _dragRestore = true;
    if (_animation.isAnimating || _preparing) _finish();
  }

  ClosingFrame? closeFrame() {
    if (!_enabled || widget.minimized || _animation.isDismissed) return null;

    final image = _image?.clone() ?? _capture(widget);
    if (image == null) return null;
    return ClosingFrame(
        image, _visual(widget.frame).inflate(widget._outset), _opacity);
  }

  Rect _visual(Rect frame) {
    if (_animation.isCompleted) return frame;
    if (_from != null) {
      return Rect.lerp(
          _from, frame, Curves.easeInOutCubic.transform(_animation.value))!;
    }

    return scaledFrame(_minimizeFrame ?? frame, _opacity);
  }

  ui.Image? _capture(WindowMotion source) {
    final boundary = source.boundary.currentContext?.findRenderObject()
        as RenderWindowContent?;
    if (boundary == null) return null;

    try {
      return boundary.snapshot(
          View.of(context).devicePixelRatio, source._outset);
    } on Exception {
      return null;
    }
  }

  void _visibilityChanged(WindowMotion previous) {
    final start = _visual(previous.frame);
    if (_from != null) {
      _from = null;
      _animation.value = 1;
    }
    if (_mesh != null) {
      widget.minimized ? _animation.reverse() : _animation.forward();
      return;
    }

    _release();
    final target = widget.motions
        .resolve(widget.id, context.findRenderObject()! as RenderBox);
    if (widget.minimized) {
      // Leaving fullscreen and minimizing can be a single state update.
      // Both the fade fallback and Genie start at the last visible frame.
      _minimizeFrame = _animation.value == 1 ? start : previous.frame;
      if (_animation.value == 1 && target != null) {
        _prepareMesh(previous, start, target);
      }
      _animation.reverse();
    } else if (target != null && _animation.isDismissed) {
      // Paint the restored child once under a transparent layer. Offstage
      // would skip paint and leave us with no frame to sample.
      _preparing = true;
      final revision = _revision;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || revision != _revision) return;
        _preparing = false;
        _prepareMesh(widget, widget.frame, target);
        _animation.forward();
      });
    } else {
      _animation.forward();
    }
  }

  void _prepareMesh(WindowMotion source, Rect frame, Rect target) {
    final image = _capture(source);
    if (image == null) return;
    _image = image;
    _mesh = GenieMesh(frame.inflate(source._outset), target, image);
  }

  void _completed(AnimationStatus status) {
    if (status == AnimationStatus.completed ||
        status == AnimationStatus.dismissed) {
      _from = null;
      _release();
    }
  }

  void _finish() {
    _from = null;
    _release();
    _animation.value = widget.minimized ? 0 : 1;
  }

  void _release() {
    _revision++;
    _minimizeFrame = null;
    _preparing = false;
    _mesh?.dispose();
    _mesh = null;
    _image?.dispose();
    _image = null;
  }
}

Rect scaledFrame(Rect frame, double progress) => Rect.fromCenter(
    center: frame.center,
    width: frame.width * (.9 + .1 * progress),
    height: frame.height * (.9 + .1 * progress));

class ClosingFrame {
  final ui.Image image;
  final Rect rect;
  final double opacity;

  const ClosingFrame(this.image, this.rect, this.opacity);
}

class _GeniePainter extends CustomPainter {
  final GenieMesh mesh;
  final double progress;

  const _GeniePainter(this.mesh, this.progress);

  @override
  void paint(Canvas canvas, Size size) => mesh.paint(canvas, progress);

  @override
  bool shouldRepaint(_GeniePainter oldDelegate) =>
      progress != oldDelegate.progress || mesh != oldDelegate.mesh;
}

class _FrameTransform extends SingleChildRenderObjectWidget {
  final Rect frame;
  final Rect visual;
  final double opacity;
  final _GeniePainter? painter;

  const _FrameTransform({
    required this.frame,
    required this.visual,
    required this.opacity,
    required this.painter,
    required super.child,
  });

  @override
  RenderWindowTransform createRenderObject(BuildContext context) =>
      RenderWindowTransform()..configure(frame, visual, opacity, painter);

  @override
  void updateRenderObject(
          BuildContext context, RenderWindowTransform renderObject) =>
      renderObject.configure(frame, visual, opacity, painter);
}

/// Paint in presentation coordinates while preserving layout, input bounds
/// and the frame used by geometry observers and the desktop dock.
class RenderWindowTransform extends RenderProxyBox {
  Matrix4? _matrix;
  int _alpha = 255;
  _GeniePainter? _painter;

  bool get showingGenie => _painter != null;

  bool get active => _painter != null || _matrix != null || _alpha != 255;

  @override
  bool get alwaysNeedsCompositing => active;

  void configure(
    Rect frame,
    Rect visual,
    double opacity,
    _GeniePainter? painter,
  ) {
    final wasActive = active;
    _painter = painter;
    _alpha = (opacity * 255).round();
    if (visual == frame || frame.isEmpty) {
      _matrix = null;
    } else {
      final sx = visual.width / frame.width;
      final sy = visual.height / frame.height;
      _matrix = Matrix4.diagonal3Values(sx, sy, 1)
        ..setTranslationRaw(
            visual.left - frame.left * sx, visual.top - frame.top * sy, 0);
    }
    if (wasActive != active) markNeedsCompositingBitsUpdate();
    if (wasActive || active) markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (_painter case final painter?) {
      final canvas = context.canvas;
      canvas.save();
      canvas.translate(offset.dx, offset.dy);
      painter.paint(canvas, size);
      canvas.restore();
    } else if (_alpha == 255) {
      _paintFrame(context, offset);
    } else {
      context.pushOpacity(offset, _alpha, _paintFrame);
    }
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      _painter == null && super.hitTest(result, position: position);

  void _paintFrame(PaintingContext context, Offset offset) {
    final matrix = _matrix;
    if (matrix == null) {
      super.paint(context, offset);
    } else {
      context.pushTransform(true, offset, matrix, super.paint);
    }
  }
}
