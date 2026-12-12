import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'window_entry.dart';

/// Membership and stacking for one window manager, independent of its view.
class WindowRegistry extends ChangeNotifier {
  final _entries = <WindowEntryId, WindowEntry>{};
  final _clients = <int, WindowEntry>{};
  final _order = <WindowEntry>[];
  List<WindowEntry>? _orderedSnapshot;

  List<WindowEntry> get windows => List.unmodifiable(_entries.values);

  List<WindowEntry> get entriesByFocus =>
      _orderedSnapshot ??= List.unmodifiable(_order);

  WindowEntry? get focusedEntry => _order.lastOrNull;

  Map<int, WindowEntry> get clients => UnmodifiableMapView(_clients);

  WindowEntry? lookup(WindowEntryId id) => _entries[id];

  WindowEntry register(WindowEntry entry) {
    final viewId = entry.backendViewId;
    final existing = _entries[entry.id] ?? _clients[viewId];
    if (existing != null) return existing;

    _entries[entry.id] = entry;
    if (viewId != null) _clients[viewId] = entry;
    _order.add(entry);
    _changed();
    return entry;
  }

  void remove(WindowEntry entry) {
    if (_entries.remove(entry.id) == null) return;

    _clients.remove(entry.backendViewId);
    _order.remove(entry);
    _changed();
  }

  bool raise(WindowEntry entry) {
    if (!_entries.containsKey(entry.id) || focusedEntry == entry) return false;

    _order.remove(entry);
    _order.add(entry);
    _changed();
    return true;
  }

  void _changed() {
    _orderedSnapshot = null;
    notifyListeners();
  }
}
