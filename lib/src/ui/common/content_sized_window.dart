import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../window_entry.dart';
import '../../window_toolbar.dart';

/// Fits the full-width title bar to the width chosen by the body.
class ContentSizedWindow extends MultiChildRenderObjectWidget {
  ContentSizedWindow({
    required this.entry,
    required Widget toolbar,
    required Widget content,
    super.key,
  }) : super(children: [toolbar, content]);

  final WindowEntry entry;

  @override
  RenderContentSizedWindow createRenderObject(BuildContext context) =>
      RenderContentSizedWindow(entry);

  @override
  void updateRenderObject(
      BuildContext context, RenderContentSizedWindow renderObject) {
    renderObject.syncGeometry();
  }
}

class _WindowParentData extends ContainerBoxParentData<RenderBox> {}

class RenderContentSizedWindow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _WindowParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _WindowParentData> {
  RenderContentSizedWindow(this.entry);

  final WindowEntry entry;

  bool get _floating =>
      !entry.maximized &&
      !entry.fullscreen &&
      entry.windowDock == WindowDock.normal;

  // A placement update may change the stored size without changing our
  // constraints. Reconcile it even if the body needs no new layout.
  void syncGeometry() {
    if (_floating && hasSize && entry.windowRect.size != size) {
      markNeedsLayout();
    }
  }

  @override
  void setupParentData(RenderBox child) {
    child.parentData = _WindowParentData();
  }

  @override
  void performLayout() {
    final toolbar = firstChild!;
    final content = lastChild!;
    // Reserve room for the default window controls. Never ask application
    // content (which may contain a LayoutBuilder or viewport) for intrinsics.
    final minWidth = entry.usesToolbar && entry.toolbar is DefaultWindowToolbar
        ? constraints
            .constrainWidth(toolbar.getMinIntrinsicWidth(double.infinity))
        : constraints.minWidth;
    void layoutToolbar(double width) {
      toolbar.layout(
        BoxConstraints.tightFor(width: width).enforce(constraints.loosen()),
        parentUsesSize: true,
      );
    }

    void layoutContent(double top, double maxWidth) {
      content.layout(
        BoxConstraints(
          minWidth: minWidth,
          maxWidth: maxWidth,
          minHeight: math.max(0, constraints.minHeight - top),
          maxHeight: math.max(0, constraints.maxHeight - top),
        ),
        parentUsesSize: true,
      );
    }

    // Reuse the last width to reserve the toolbar's height. Keep the body
    // loosely constrained so it can also shrink on subsequent layouts.
    layoutToolbar(hasSize
        ? constraints.constrainWidth(size.width)
        : constraints.maxWidth);
    final reserved = toolbar.size.height;
    layoutContent(reserved, constraints.maxWidth);
    final width = constraints.constrainWidth(content.size.width.ceilToDouble());
    if (toolbar.size.width != width) layoutToolbar(width);
    final top = toolbar.size.height;
    if (top != reserved) layoutContent(top, width);
    size = constraints
        .constrain(Size(width, (top + content.size.height).ceilToDouble()));
    (content.parentData! as _WindowParentData).offset = Offset(0, top);

    // Updating the model during layout would rebuild the window mid-frame.
    if (_floating &&
        (entry.needsInitialPlacement || entry.windowRect.size != size)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!attached || !_floating) return;
        entry.applyContentSize(size);
      });
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}

/// Place the measured child during layout so painting and hit testing use
/// the same origin before the post-frame geometry update.
class ContentWindowLayout extends SingleChildLayoutDelegate {
  final Offset origin;
  final Rect? initialBounds;
  final BoxConstraints constraints;

  const ContentWindowLayout({
    required this.origin,
    required this.initialBounds,
    required this.constraints,
  });

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      this.constraints;

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final bounds = initialBounds;
    return bounds == null
        ? origin
        : WindowEntry.centeredFrame(bounds, childSize).topLeft;
  }

  @override
  bool shouldRelayout(ContentWindowLayout oldDelegate) =>
      origin != oldDelegate.origin ||
      initialBounds != oldDelegate.initialBounds ||
      constraints != oldDelegate.constraints;
}
