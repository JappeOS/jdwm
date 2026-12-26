# jdwm

This is the Dart & Flutter implementation of the JDWM window manager used by the JappeOS desktop environment.

JDWM boolean environment flags are disabled when unset, empty, or equal to
`0`, `false`, `off`, or `no` (case-insensitive). Other nonempty values enable them.

## Flutter shell API

Import `package:jdwm/jdwm.dart` for window management, monitor layout, visibility,
client metadata and previews. The previous `zenith_backend.dart` entry point,
low-level surface widgets and FFI placeholder are no longer part of the shell API.

- Replace `popWindow(entry)` with `await manager.requestClose(entry.id)`.
  For a native view ID, look up the current entry with `manager.clientWindow(viewId)`
  and use the same command. A native close request keeps the window registered
  until the client unmaps or is destroyed.
- Set `sizeToContent: true` on a shell-owned `WindowEntry` to follow changes
  in content and toolbar size. The floating frame keeps its top-left position
  and updates `windowRect` after layout. It respects `minSize` and uses the
  monitor's usable size as the upper bound unless the minimum is larger.
  Manual resize handles are disabled. Docking, maximizing and fullscreen
  temporarily override content sizing. Use `MainAxisSize.min` on columns or
  rows that should wrap their children. Expanding widgets fill the available
  space.
- Wrap part of a shell-owned window's content in
  `WindowDragRegion(child: ...)` to move the window from that area. This works
  with `usesToolbar: false` and supports the same edge docking as the title bar.
- Use `allowResize: false` on a shell-owned window or change
  `entry.allowResize` later. Content-sized windows always disable resizing.
  JDWM blocks interactive resizing and snaps the existing frame to the edge
  or corner. A top-edge drop snaps to the top. Explicit maximize and fullscreen
  still work. Native clients can still submit their own size changes.
- JDWM reads XDG size constraints and XWayland `WM_NORMAL_HINTS` at map
  time and tracks changes. Matching positive minimum and maximum dimensions
  on both axes mark the window as fixed-size. Missing limits or a single
  fixed axis leave resizing enabled. For native windows, `WindowEntry.allowResize`
  and `ManagedWindowInfo.allowResize` reflect the client's constraints.
- Set `allowMinimize: false` or `allowMaximize: false` on a shell-owned
  `WindowEntry` to hide the corresponding control and ignore requests for that
  action. Both default to true. Resizing, docking and fullscreen are independent.
  Native clients always keep both actions enabled in JDWM.
- Shell-owned windows close immediately by default. Set
  `WindowEntry.onCloseRequested` to a callback returning `bool` or `Future<bool>`
  to confirm closure. Return `true` to close or `false` to cancel. The headerbar
  and `requestClose` share a pending decision. If the callback throws, the
  window stays open and the request completes with the error.
- Replace `entry.getScreenshot()` with `await manager.captureWindow(entry.id)`.
  A successful capture returns PNG bytes of the painted window content at
  logical resolution. An unavailable window or missing encoded data gives
  `null`. Unexpected encoding failures propagate to the caller.
- Use `WindowPreview` for live shell thumbnails. Use `managedWindowIds`,
  `managedWindowInfo(viewId)` and `focusedFullscreenMonitor` for dock and
  panel updates. Backend channel calls and surface composition are internal.

## Third-Party Assets

This project includes icon assets from the GNOME Project.

Icons © GNOME Project
Licensed under Creative Commons Attribution-Share Alike 3.0
https://www.gnome.org
https://creativecommons.org/licenses/by-sa/3.0/
