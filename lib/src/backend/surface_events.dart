import 'package:flutter/services.dart';

import '../core/models/surface_role.dart';
import '../core/models/toplevel_decoration.dart';
import '../core/models/xdg_surface_role.dart';

/// Wire values are read in full before any provider is updated.
class EventFields {
  final String method;
  final String path;
  final Map<Object?, Object?> data;

  EventFields(this.method, Object? payload, [this.path = ''])
      : data = payload is Map ? payload : _invalid(method, path);

  static Never _invalid(String method, String path) => throw PlatformException(
        code: 'invalid_event',
        message: 'Invalid $method field ${path.isEmpty ? "payload" : path}',
      );

  Never invalid(String key) => _invalid(method, '$path$key');

  T field<T>(String key) {
    final value = data[key];
    return value is T ? value : invalid(key);
  }

  double number(String key) {
    final value = field<num>(key).toDouble();
    return value.isFinite ? value : invalid(key);
  }

  T enumeration<T>(String key, List<T> values) {
    final index = field<int>(key);
    return index >= 0 && index < values.length ? values[index] : invalid(key);
  }

  bool flag(String key) => data.containsKey(key) && field<bool>(key);

  EventFields child(String key) =>
      EventFields(method, field<Map<Object?, Object?>>(key), '$path$key.');

  Rect bounds() {
    final width = number('width');
    final height = number('height');
    if (width < 0 || height < 0) invalid('width/height');
    final rect = Rect.fromLTWH(number('x'), number('y'), width, height);
    return rect.isFinite ? rect : invalid('bounds');
  }

  // Older backends only send the largest rectangle. An explicitly empty
  // region supersedes that fallback, including on metadata-only commits.
  List<Rect> opaqueRects() {
    final multiple = data.containsKey('opaque_rects');
    final key = multiple ? 'opaque_rects' : 'opaque_rect';
    final raw = data[key];
    if (!multiple && raw == null) return const [];
    if (raw is! List ||
        (multiple
            ? raw.length > 16 * 4 || raw.length % 4 != 0
            : raw.length != 4) ||
        raw.any((v) => v is! num || !v.isFinite)) {
      invalid(key);
    }
    if (raw.isEmpty) return const [];
    final rects = <Rect>[];
    for (var i = 0; i < raw.length; i += 4) {
      final rect = Rect.fromLTRB(raw[i].toDouble(), raw[i + 1].toDouble(),
          raw[i + 2].toDouble(), raw[i + 3].toDouble());
      if (rect.width < 0 || rect.height < 0) invalid(key);
      if (!rect.isEmpty) rects.add(rect);
    }
    return List.unmodifiable(rects);
  }

  List<({int id, Offset position})> children(String key) {
    final list = field<List>(key);
    return List.generate(list.length, (index) {
      final child = EventFields(method, list[index], '$path$key[$index].');
      return (
        id: child.field<int>('id'),
        position: Offset(child.number('x'), child.number('y'))
      );
    });
  }
}

class SurfaceCommitEvent {
  final int id;
  final SurfaceRole role;
  final int texture;
  final Rect bounds;
  final double scale;
  final Rect source;
  final Size buffer;
  final Rect input;
  final List<Rect> opaqueRects;
  final List<({int id, Offset position})> below, above;
  final ({XdgSurfaceRole role, Rect bounds})? xdg;
  final ({int parent, Offset position})? popup;
  final ToplevelDecoration? decoration;
  final String? title, appId;

  factory SurfaceCommitEvent.decode(EventFields event) {
    final surface = event.child('surface');
    final source = surface.child('source_box');
    final input = surface.child('input_region');
    final xdg =
        event.flag('has_xdg_surface') ? event.child('xdg_surface') : null;
    final popup = event.flag('has_xdg_popup') ? event.child('xdg_popup') : null;
    if (popup != null && xdg == null) event.invalid('has_xdg_popup');
    final buffer =
        Size(source.number('buffer_width'), source.number('buffer_height'));
    if (buffer.width < 0 || buffer.height < 0) {
      source.invalid('buffer_width/buffer_height');
    }
    final inputRect = Rect.fromLTRB(input.number('x1'), input.number('y1'),
        input.number('x2'), input.number('y2'));
    if (inputRect.width < 0 || inputRect.height < 0) {
      surface.invalid('input_region');
    }
    return SurfaceCommitEvent._(
      id: event.field<int>('view_id'),
      role: surface.enumeration('role', SurfaceRole.values),
      texture: surface.field<int>('textureId'),
      bounds: surface.bounds(),
      scale: surface.number('scale'),
      source: source.bounds(),
      buffer: buffer,
      input: inputRect,
      opaqueRects: surface.opaqueRects(),
      below: surface.children('subsurfaces_below'),
      above: surface.children('subsurfaces_above'),
      xdg: xdg == null
          ? null
          : (
              role: xdg.enumeration('role', XdgSurfaceRole.values),
              bounds: xdg.bounds()
            ),
      popup: popup == null
          ? null
          : (
              parent: popup.field<int>('parent_id'),
              position: Offset(popup.number('x'), popup.number('y'))
            ),
      decoration: event.flag('has_toplevel_decoration')
          ? event.enumeration('toplevel_decoration', ToplevelDecoration.values)
          : null,
      title: event.flag('has_toplevel_title')
          ? event.field<String>('toplevel_title')
          : null,
      appId: event.flag('has_toplevel_app_id')
          ? event.field<String>('toplevel_app_id')
          : null,
    );
  }

  SurfaceCommitEvent._({
    required this.id,
    required this.role,
    required this.texture,
    required this.bounds,
    required this.scale,
    required this.source,
    required this.buffer,
    required this.input,
    required this.opaqueRects,
    required this.below,
    required this.above,
    required this.xdg,
    required this.popup,
    required this.decoration,
    required this.title,
    required this.appId,
  });
}

enum WindowEventKind { map, unmap, commit, title, appId, state }

class WindowEvent {
  final WindowEventKind kind;
  final int id;
  final bool generic;
  final String? protocol;
  final XdgSurfaceRole? role;
  final Rect? bounds;
  final ToplevelDecoration? decoration;
  final String? title;
  final String? appId;
  final bool? visible;
  final bool? maximized;
  final bool? fullscreen;
  final bool? allowResize;

  factory WindowEvent.decode(EventFields fields) {
    final method = fields.method;
    final kind = switch (method) {
      'map_toplevel_surface' || 'map_xdg_surface' => WindowEventKind.map,
      'unmap_toplevel_surface' || 'unmap_xdg_surface' => WindowEventKind.unmap,
      'commit_toplevel_surface' => WindowEventKind.commit,
      'set_toplevel_title' || 'set_title' => WindowEventKind.title,
      'set_toplevel_app_id' || 'set_app_id' => WindowEventKind.appId,
      'set_toplevel_state' || 'set_window_state' => WindowEventKind.state,
      _ => throw StateError('Unexpected window method $method'),
    };
    Rect? bounds;
    if (kind == WindowEventKind.commit) {
      // Older senders can omit the origin. Only complete geometry overrides
      // the surface's existing visible bounds.
      if (fields.data.containsKey('x') || fields.data.containsKey('y')) {
        bounds = fields.bounds();
      } else if (fields.data.containsKey('width') ||
          fields.data.containsKey('height')) {
        final width = fields.number('width');
        final height = fields.number('height');
        if (width < 0 || height < 0) fields.invalid('width/height');
      }
    }

    return WindowEvent._(
      kind: kind,
      id: fields.field<int>('view_id'),
      generic: method.contains('toplevel'),
      protocol: fields.data.containsKey('protocol')
          ? fields.field<String>('protocol')
          : null,
      role: fields.data.containsKey('role')
          ? fields.enumeration('role', XdgSurfaceRole.values)
          : null,
      bounds: bounds,
      decoration: fields.flag('has_decoration')
          ? fields.enumeration('decoration', ToplevelDecoration.values)
          : null,
      title: kind == WindowEventKind.title || fields.flag('has_title')
          ? fields.field<String>('title')
          : null,
      appId: kind == WindowEventKind.appId || fields.flag('has_app_id')
          ? fields.field<String>('app_id')
          : null,
      visible:
          kind == WindowEventKind.state ? fields.field<bool>('visible') : null,
      maximized: kind == WindowEventKind.state
          ? fields.field<bool>('maximized')
          : null,
      allowResize: fields.data.containsKey('allow_resize')
          ? fields.field<bool>('allow_resize')
          : null,
      fullscreen: fields.data.containsKey('fullscreen')
          ? fields.field<bool>('fullscreen')
          : null,
    );
  }

  WindowEvent._({
    required this.kind,
    required this.id,
    required this.generic,
    required this.protocol,
    required this.role,
    required this.bounds,
    required this.decoration,
    required this.title,
    required this.appId,
    required this.visible,
    required this.maximized,
    required this.fullscreen,
    required this.allowResize,
  });
}
