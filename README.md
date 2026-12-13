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
  and use the same command. A shell-owned window closes locally. A native close
  request keeps the window registered until the client unmaps or is destroyed.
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
