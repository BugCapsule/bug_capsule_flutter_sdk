import 'dart:math' as math;

/// A logical gesture made of raw pointer events (contract §4), in logical
/// pixels. Mobile thresholds (configured for touch, not copied from the
/// web): tap = down→up < 500 ms within 10 px; long press ≥ 500 ms within
/// 10 px; double tap = a second tap starting ≤ 300 ms after the first ended,
/// ≤ 20 px away (emitted in addition to that second tap, like the browser's
/// click, click, dblclick); a move beyond the tap slop is a [DragGesture]
/// (never a tap), which the glue reports as a scroll (over a scrollable in
/// the drag's axis) or a swipe. Multi-touch (pinch, zoom) produces nothing.
sealed class Gesture {
  const Gesture(this.x, this.y, this.downT, this.pointer);
  final double x;
  final double y;
  final int downT;
  final int pointer;
}

class TapGesture extends Gesture {
  const TapGesture(super.x, super.y, super.downT, super.pointer, this.upT);
  final int upT;
}

class DoubleTapGesture extends Gesture {
  const DoubleTapGesture(super.x, super.y, super.downT, super.pointer);
}

class LongPressGesture extends Gesture {
  const LongPressGesture(
    super.x,
    super.y,
    super.downT,
    super.pointer,
    this.durationMs,
  );
  final int durationMs;
}

class DragGesture extends Gesture {
  const DragGesture(
    super.x,
    super.y,
    super.downT,
    super.pointer,
    this.dx,
    this.dy,
    this.durationMs,
  );
  final double dx;
  final double dy;
  final int durationMs;

  bool get vertical => dy.abs() >= dx.abs();
  String get direction => dx.abs() >= dy.abs()
      ? (dx < 0 ? 'left' : 'right')
      : (dy < 0 ? 'up' : 'down');
}

class _Down {
  _Down(this.x, this.y, this.t, this.maxDist);
  final double x;
  final double y;
  final int t;
  double maxDist;
}

class GestureClassifier {
  static const tapSlop = 10.0;
  static const longPressMs = 500;
  static const doubleMaxMs = 300;
  static const doubleSlop = 20.0;
  static const dragMin = 24.0;

  /// A drag faster than this (and not over a scrollable) is a swipe.
  static const swipeMaxMs = 1000;

  final Map<int, _Down> _downs = {};
  bool _multi = false;
  (double, double, int)? _lastTap;
  bool _lastTapPaired = false;

  bool get active => _downs.isNotEmpty;

  void down(int id, double x, double y, int t) {
    if (_downs.isNotEmpty) {
      // A second concurrent pointer: pinch/zoom, never a tap or swipe.
      _multi = true;
      for (final d in _downs.values) {
        d.maxDist = double.infinity;
      }
    }
    _downs[id] = _Down(x, y, t, _multi ? double.infinity : 0);
  }

  void move(int id, double x, double y) {
    final d = _downs[id];
    if (d == null) return;
    final dist = _hypot(x - d.x, y - d.y);
    if (dist > d.maxDist) d.maxDist = dist;
  }

  void cancel(int id) {
    _downs.remove(id);
    if (_downs.isEmpty) _multi = false;
  }

  /// The gestures this pointer-up completes (0, 1 or 2: a tap and a double
  /// tap).
  List<Gesture> up(int id, double x, double y, int t) {
    final d = _downs.remove(id);
    if (d == null) return const [];
    move(id, x, y);
    final dist = math.max(d.maxDist, _hypot(x - d.x, y - d.y));
    final wasMulti = _multi;
    if (_downs.isEmpty) _multi = false;
    if (wasMulti || !dist.isFinite) return const [];
    final held = t - d.t;
    if (dist <= tapSlop) {
      if (held >= longPressMs) {
        _lastTap = null;
        return [LongPressGesture(d.x, d.y, d.t, id, held)];
      }
      final out = <Gesture>[TapGesture(d.x, d.y, d.t, id, t)];
      final prev = _lastTap;
      if (prev != null &&
          !_lastTapPaired &&
          d.t - prev.$3 <= doubleMaxMs &&
          _hypot(d.x - prev.$1, d.y - prev.$2) <= doubleSlop) {
        out.add(DoubleTapGesture(d.x, d.y, d.t, id));
        _lastTapPaired = true;
      } else {
        _lastTapPaired = false;
      }
      _lastTap = (d.x, d.y, t);
      return out;
    }
    _lastTap = null;
    final dx = x - d.x;
    final dy = y - d.y;
    if (_hypot(dx, dy) < dragMin) return const [];
    return [DragGesture(d.x, d.y, d.t, id, dx, dy, held)];
  }

  static double _hypot(double a, double b) => math.sqrt(a * a + b * b);
}
