import 'package:flutter/foundation.dart';

/// The ways in from the cover to the vault's PIN screen. Both are silent:
/// a wrong tap, or a right one, changes nothing on the screen.

/// Today's entry, and the default: three quick taps on the title.
class TitleTaps {
  /// Longest pause between two taps of the three.
  static const Duration gap = Duration(milliseconds: 800);

  int _taps = 0;
  DateTime _last = DateTime(0);

  /// True on the third quick tap (and the count starts again).
  bool tap(DateTime now) {
    _taps = now.difference(_last) > gap ? 1 : _taps + 1;
    _last = now;
    if (_taps < 3) return false;
    _taps = 0;
    return true;
  }

  void reset() => _taps = 0;
}

/// The opt-in entry: the strip of the ten most recent pictures at the top of
/// the gallery. Each of its ten places is tapped once, in the user's own
/// order. Places, not pictures: the pictures change with every new photo,
/// the places stay.
///
/// Every tap is remembered with the nine before it. The door opens when the
/// last ten taps are the order, with no pause longer than [gap] between
/// them. A long pause forgets the taps before it.
class StripDoor {
  static const int places = 10;
  static const Duration gap = Duration(seconds: 5);

  final List<int> _order;
  final List<int> _recent = [];
  DateTime? _last;

  StripDoor(List<int> order) : _order = List.unmodifiable(order) {
    if (!isValidOrder(order)) throw ArgumentError('the order must use each of the ten places once');
  }

  /// Each of the ten places exactly once.
  static bool isValidOrder(List<int> order) =>
      order.length == places && order.toSet().length == places && order.every((p) => p >= 0 && p < places);

  /// True when this tap completes the order (and the taps start again).
  bool tap(int place, DateTime now) {
    final last = _last;
    if (last != null && now.difference(last) > gap) _recent.clear();
    _last = now;
    _recent.add(place);
    if (_recent.length > places) _recent.removeAt(0);
    if (_recent.length == places && listEquals(_recent, _order)) {
      _recent.clear();
      return true;
    }
    return false;
  }

  void reset() {
    _recent.clear();
    _last = null;
  }

  /// Stored as "3,7,0,…".
  static String encode(List<int> order) => order.join(',');

  /// Null for anything that isn't a valid order.
  static List<int>? decode(String? s) {
    if (s == null || s.isEmpty) return null;
    final parts = s.split(',');
    final out = <int>[];
    for (final p in parts) {
      final n = int.tryParse(p);
      if (n == null) return null;
      out.add(n);
    }
    return isValidOrder(out) ? out : null;
  }
}
