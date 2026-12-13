import 'dart:collection';

/// A Wayland surface can disappear while Flutter is still painting its last
/// frame. Release its texture after both native destruction and final detach.
class SurfaceTextureLifetime {
  final void Function(int) _unregister;
  final Map<int, int> _users = {};
  final _pending = <int, void Function()>{};

  // Native IDs increase monotonically. Adjacent retired IDs share one range,
  // so an engine that opens and closes many clients can forget each object.
  final _retired = SplayTreeMap<int, int>();

  SurfaceTextureLifetime(this._unregister);

  int get attachedUsers =>
      _users.values.fold(0, (total, count) => total + count);

  int get pendingReleases => _pending.length;

  bool isRetired(int id) {
    final start = _retired.lastKeyBefore(id + 1);
    return start != null && id <= _retired[start]!;
  }

  void attach(int id) => _users.update(id, (n) => n + 1, ifAbsent: () => 1);

  void detach(int id) {
    final count = _users[id]!;
    if (count > 1) {
      _users[id] = count - 1;
      return;
    }
    _users.remove(id);
    _pending.remove(id)?.call();
  }

  void destroy(int id) => retire(id, textured: true, onReleased: () {});

  void retire(int id,
      {required bool textured, required void Function() onReleased}) {
    if (isRetired(id)) return;
    final previous = _retired.lastKeyBefore(id);
    final start =
        previous != null && _retired[previous] == id - 1 ? previous : id;
    _retired[start] = _retired.remove(id + 1) ?? id;

    void release() {
      if (textured) _unregister(id);
      onReleased();
    }

    if (_users.containsKey(id)) {
      _pending[id] = release;
    } else {
      release();
    }
  }
}
