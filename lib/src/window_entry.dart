import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'package:jdwm/src/core/models/resize.dart';

import 'window_toolbar.dart';

class WindowEntry extends ChangeNotifier {
  final WindowEntryId id;
  final int? backendViewId;
  final Size minSize;

  /// Whether this window can be minimized. Always true for native clients.
  final bool allowMinimize;

  /// Whether this window can be maximized. Always true for native clients.
  /// Docking and fullscreen are independent of maximization.
  final bool allowMaximize;

  /// Fits a floating shell-owned window to its content and toolbar, up to the
  /// monitor's usable size. Disables manual resizing. Managed layouts such as
  /// maximized and fullscreen temporarily override content sizing.
  final bool sizeToContent;

  /// Called before a shell-owned window closes. Return true to close it or
  /// false to keep it open. Native clients handle their own close requests.
  FutureOr<bool> Function()? onCloseRequested;

  final _WindowPlacement _placement;
  final _WindowPresentation _presentation;
  String _title;
  WindowChromeMode _chromeMode;
  bool _minimized = false;

  // An explicit position, including (0, 0), overrides automatic placement.
  bool _positioned = false;
  bool _contentMeasured = false;
  Rect? _initialUsableBounds;

  WindowEntry({
    String title = "",
    required ImageProvider icon,
    required Widget content,
    this.backendViewId,
    this.onCloseRequested,
    bool usesToolbar = true,
    WindowChromeMode? chromeMode,
    Size initialSize = const Size(600, 480),
    this.minSize = const Size.square(100),
    bool allowResize = true,
    bool allowMinimize = true,
    bool allowMaximize = true,
    bool sizeToContent = false,
  })  : sizeToContent = backendViewId == null && sizeToContent,
        _placement = _WindowPlacement(
            backendViewId != null || (allowResize && !sizeToContent)),
        allowMinimize = backendViewId != null || allowMinimize,
        allowMaximize = backendViewId != null || allowMaximize,
        id = WindowEntryId(),
        _title = title,
        _presentation = _WindowPresentation(content, icon),
        _chromeMode = chromeMode ??
            (usesToolbar
                ? WindowChromeMode.decorated
                : WindowChromeMode.borderless) {
    _placement.addListener(notifyListeners);
    _placement.updateRect(Offset.zero & initialSize);
    if (_chromeMode == WindowChromeMode.decorated) {
      toolbar = const DefaultWindowToolbar();
    }
  }

  Widget get content => _presentation.content;

  GlobalKey get repaintBoundaryKey => _presentation.repaintBoundaryKey;

  String? get monitorId => _placement.monitorId;
  String get title => _title;
  ImageProvider get icon => _presentation.icon;
  bool get usesToolbar =>
      !fullscreen && _chromeMode == WindowChromeMode.decorated;
  WindowChromeMode get chromeMode => _chromeMode;
  /// Available until the first measured frame is committed.
  Rect? get initialUsableBounds => _initialUsableBounds;
  bool get needsInitialPlacement => backendViewId == null && !_positioned;
  Rect get windowRect => _placement.windowRect;
  Widget? get toolbar => _presentation.toolbar;
  bool get allowResize => _placement.allowResize;
  bool get maximized => _placement.maximized;
  bool get fullscreen => _placement.fullscreen;
  set fullscreen(bool value) => _placement.fullscreen = value;

  bool get minimized => _minimized;
  WindowDock get windowDock => _placement.windowDock;

  set monitorId(String? value) => _placement.monitorId = value;

  set title(String value) {
    if (_title == value) return;
    _title = value;
    notifyListeners();
  }

  set icon(ImageProvider value) {
    if (_presentation.icon == value) return;
    _presentation.icon = value;
    notifyListeners();
  }

  set usesToolbar(bool value) {
    chromeMode =
        value ? WindowChromeMode.decorated : WindowChromeMode.borderless;
  }

  set chromeMode(WindowChromeMode value) {
    if (_chromeMode == value) return;
    _chromeMode = value;
    if (value == WindowChromeMode.decorated && _presentation.toolbar == null) {
      _presentation.toolbar = const DefaultWindowToolbar();
    }
    notifyListeners();
  }

  set windowRect(Rect value) {
    _positioned = true;
    _initialUsableBounds = null;
    _placement.windowRect = value;
  }

  /// Centers the floating frame once, after both output and size are known.
  void placeShellWindow(Rect usable) {
    if (!needsInitialPlacement || usable.isEmpty) return;
    if (sizeToContent && !_contentMeasured) {
      _initialUsableBounds = usable;
      return;
    }
    windowRect = centeredFrame(
      usable,
      Size(
        math.max(windowRect.width, minSize.width),
        math.max(windowRect.height, minSize.height),
      ),
    );
  }

  /// Later content changes keep the window's current origin.
  void applyContentSize(Size size) {
    _contentMeasured = true;
    final usable = _initialUsableBounds;
    if (usable != null) {
      windowRect = centeredFrame(usable, size);
    } else {
      _placement.windowRect = windowRect.topLeft & size;
    }
  }

  set toolbar(Widget? value) {
    if (_presentation.toolbar == value) return;
    _presentation.toolbar = value;
    notifyListeners();
  }

  set allowResize(bool value) {
    if (sizeToContent) return;
    _placement.allowResize = value;
  }

  set maximized(bool value) {
    if (value && !allowMaximize) return;
    _placement.maximized = value;
  }

  void toggleMaximize() {
    maximized = !maximized;
  }

  set minimized(bool value) {
    if (_minimized == value || (value && !allowMinimize)) return;
    _minimized = value;
    notifyListeners();
  }

  set windowDock(WindowDock value) => _placement.windowDock = value;

  Rect? get restoreRectAfterFullscreen => _placement.restoreRectAfterFullscreen;

  set restoreRectAfterFullscreen(Rect? value) =>
      _placement.restoreRectAfterFullscreen = value;

  Rect? get restoreRectAfterMaximize => _placement.restoreRectAfterMaximize;

  set restoreRectAfterMaximize(Rect? value) =>
      _placement.restoreRectAfterMaximize = value;

  String? get restoreMonitorIdAfterMaximize =>
      _placement.restoreMonitorIdAfterMaximize;

  set restoreMonitorIdAfterMaximize(String? value) =>
      _placement.restoreMonitorIdAfterMaximize = value;

  Rect? get restoreRectAfterDock => _placement.restoreRectAfterDock;

  set restoreRectAfterDock(Rect? value) =>
      _placement.restoreRectAfterDock = value;

  String? get restoreMonitorIdAfterDock => _placement.restoreMonitorIdAfterDock;

  set restoreMonitorIdAfterDock(String? value) =>
      _placement.restoreMonitorIdAfterDock = value;

  ResizeEdge? get backendInteractiveResizeEdge =>
      _placement.backendInteractiveResizeEdge;

  set backendInteractiveResizeEdge(ResizeEdge? value) =>
      _placement.backendInteractiveResizeEdge = value;

  double get backendContentInsetTop => _placement.backendContentInsetTop;

  set backendContentInsetTop(double value) =>
      _placement.backendContentInsetTop = value;

  /// Client commits update the displayed bounds without issuing a new configure.
  void applyObservedRect(Rect value) {
    if (_placement.updateRect(value)) notifyListeners();
  }

  void addGeometryListener(VoidCallback listener) =>
      _placement.addListener(listener);

  void removeGeometryListener(VoidCallback listener) =>
      _placement.removeListener(listener);

  @override
  void dispose() {
    _placement.dispose();
    super.dispose();
  }

  static Rect centeredFrame(Rect usable, Size size) {
    final origin = usable.center - size.center(Offset.zero);
    return Offset(
          math.max(origin.dx, usable.left).roundToDouble(),
          math.max(origin.dy, usable.top).roundToDouble(),
        ) &
        size;
  }
}

class _WindowPresentation {
  final Widget content;
  final repaintBoundaryKey = GlobalKey();
  ImageProvider icon;
  Widget? toolbar;

  _WindowPresentation(this.content, this.icon);
}

class _WindowPlacement extends ChangeNotifier {
  _WindowPlacement(this._allowResize);

  String? _monitorId;
  Rect _windowRect = Rect.zero;
  bool _allowResize;
  bool _maximized = false;
  bool _fullscreen = false;
  WindowDock _windowDock = WindowDock.normal;
  Rect? restoreRectAfterFullscreen;
  Rect? restoreRectAfterMaximize;
  String? restoreMonitorIdAfterMaximize;
  Rect? restoreRectAfterDock;
  String? restoreMonitorIdAfterDock;
  ResizeEdge? backendInteractiveResizeEdge;
  double _inset = 0;

  double get backendContentInsetTop => _inset;

  set backendContentInsetTop(double value) {
    if (_inset == value) return;
    _inset = value;
    notifyListeners();
  }

  String? get monitorId => _monitorId;

  set monitorId(String? value) {
    if (_monitorId == value) return;
    _monitorId = value;
    notifyListeners();
  }

  Rect get windowRect => _windowRect;

  set windowRect(Rect value) {
    if (updateRect(value)) notifyListeners();
  }

  bool updateRect(Rect value) {
    final aligned = Rect.fromLTRB(
      value.left.roundToDouble(),
      value.top.roundToDouble(),
      value.right.roundToDouble(),
      value.bottom.roundToDouble(),
    );
    if (_windowRect == aligned) return false;
    _windowRect = aligned;
    return true;
  }

  WindowDock get windowDock => _windowDock;

  set windowDock(WindowDock value) {
    if (_windowDock == value) return;
    _windowDock = value;
    notifyListeners();
  }

  bool get allowResize => _allowResize;

  set allowResize(bool value) {
    if (_allowResize == value) return;
    _allowResize = value;
    notifyListeners();
  }

  bool get maximized => _maximized;

  set maximized(bool value) {
    if (_maximized == value) return;
    _maximized = value;
    notifyListeners();
  }

  bool get fullscreen => _fullscreen;

  set fullscreen(bool value) {
    if (_fullscreen == value) return;
    if (value) {
      restoreRectAfterFullscreen = windowRect;
    } else if (restoreRectAfterFullscreen != null) {
      _windowRect = restoreRectAfterFullscreen!;
      restoreRectAfterFullscreen = null;
    }
    _fullscreen = value;
    notifyListeners();
  }
}

/// Stable, unique identifier for a [WindowEntry].
///
/// Uses a monotonically incrementing integer so that [==] and [hashCode]
/// are consistent and unique for the lifetime of the process - safe to use
/// as a [Map] key.
class WindowEntryId {
  static int _nextId = 0;
  final int _id = _nextId++;

  @override
  bool operator ==(Object other) => other is WindowEntryId && _id == other._id;

  @override
  int get hashCode => _id;

  int compareTo(WindowEntryId other) => _id.compareTo(other._id);

  @override
  String toString() => _id.toString();
}

enum WindowDock {
  normal,
  topLeft,
  top,
  topRight,
  right,
  left,
  bottomLeft,
  bottom,
  bottomRight,
}

enum WindowChromeMode {
  decorated,
  borderless,
}
