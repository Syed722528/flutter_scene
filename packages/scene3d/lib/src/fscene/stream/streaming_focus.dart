import 'dart:math' as math;

import 'package:vector_math/vector_math.dart';

import 'package:scene3d/src/node.dart';

/// A point the world streams around.
/// {@category Assets and loading}
class StreamingViewpoint {
  /// Creates a viewpoint at [position].
  StreamingViewpoint(this.position, {this.forward});

  /// Where it is, in world space.
  final Vector3 position;

  /// The unit direction it looks in, or null if it has none.
  final Vector3? forward;
}

/// The world-space box a placeholder's content fills.
class SubtreeExtent {
  /// Creates an extent for content that fills [bounds] in its placeholder's
  /// local space, or for the placeholder's origin when it is null.
  SubtreeExtent(this.bounds);

  /// The content's box in the placeholder's space.
  final Aabb3? bounds;

  /// The world-space box, as of the last [update].
  final Vector3 center = Vector3.zero();

  /// Half the world-space box's size, as of the last [update].
  final Vector3 halfSize = Vector3.zero();

  // The placeholder's transform version the box was computed at. A version is
  // never negative.
  int _version = -1;

  /// Moves the box to where [placeholder], always the same one, is now.
  void update(Node placeholder) {
    final version = placeholder.worldTransformVersion;
    if (version == _version) return;
    _version = version;
    final m = placeholder.globalTransform.storage;
    var cx = m[12], cy = m[13], cz = m[14];
    var hx = 0.0, hy = 0.0, hz = 0.0;
    final box = bounds;
    if (box != null) {
      // The world-space box around the transformed local one.
      final lx = (box.min.x + box.max.x) / 2;
      final ly = (box.min.y + box.max.y) / 2;
      final lz = (box.min.z + box.max.z) / 2;
      final ex = (box.max.x - box.min.x) / 2;
      final ey = (box.max.y - box.min.y) / 2;
      final ez = (box.max.z - box.min.z) / 2;
      cx += m[0] * lx + m[4] * ly + m[8] * lz;
      cy += m[1] * lx + m[5] * ly + m[9] * lz;
      cz += m[2] * lx + m[6] * ly + m[10] * lz;
      hx = m[0].abs() * ex + m[4].abs() * ey + m[8].abs() * ez;
      hy = m[1].abs() * ex + m[5].abs() * ey + m[9].abs() * ez;
      hz = m[2].abs() * ex + m[6].abs() * ey + m[10].abs() * ez;
    }
    center.setValues(cx, cy, cz);
    halfSize.setValues(hx, hy, hz);
  }

  /// The distance from [point] to the box, zero inside it.
  double distanceTo(Vector3 point) {
    final dx = math.max(0.0, (point.x - center.x).abs() - halfSize.x);
    final dy = math.max(0.0, (point.y - center.y).abs() - halfSize.y);
    final dz = math.max(0.0, (point.z - center.z).abs() - halfSize.z);
    return math.sqrt(dx * dx + dy * dy + dz * dz);
  }
}

/// Where the viewpoints are and where they are heading, to decide what to load
/// and in which order.
class StreamingFocus {
  /// Creates a focus that looks [lookAhead] seconds ahead.
  StreamingFocus({this.lookAhead = 0});

  /// How many seconds of the viewpoints' present motion to load ahead for.
  double lookAhead;

  // One for each viewpoint of this frame, in their order. A viewpoint keeps
  // its motion by its place in the list. When the places shift, the jump this
  // looks like starts the motion over.
  final List<_TrackedViewpoint> _tracked = [];

  /// Whether there is no viewpoint.
  bool get isEmpty => _tracked.isEmpty;

  /// Moves to this frame's [viewpoints], [deltaSeconds] after the last.
  ///
  /// However fast a viewpoint moves, it is looked ahead for by no more than
  /// [maxLead], in world units, which bounds how much gets loaded. Null sets no
  /// limit.
  void update(
    Iterable<StreamingViewpoint> viewpoints,
    double deltaSeconds, {
    double? maxLead,
  }) {
    var count = 0;
    for (final viewpoint in viewpoints) {
      if (count == _tracked.length) {
        _tracked.add(_TrackedViewpoint(viewpoint.position));
      }
      _tracked[count++]
        ..moveTo(viewpoint, deltaSeconds)
        ..lookAhead(lookAhead, maxLead ?? double.infinity);
    }
    _tracked.length = count;
  }

  /// Forgets past motion.
  void reset() => _tracked.clear();

  /// The distance from the nearest viewpoint to [extent]. Decides what is
  /// shown, hidden, and unloaded.
  double distanceTo(SubtreeExtent extent) {
    var nearest = double.infinity;
    for (var i = 0; i < _tracked.length; i++) {
      final squared = _tracked[i].distanceSquaredTo(extent);
      if (squared < nearest) nearest = squared;
    }
    return math.sqrt(nearest);
  }

  /// The least distance to [extent] over the time looked ahead, at most
  /// [distance], its [distanceTo]. Decides what is loaded.
  double reachOf(SubtreeExtent extent, double distance) {
    final now = distance * distance;
    var nearest = now;
    for (var i = 0; i < _tracked.length; i++) {
      final squared = _tracked[i].reachSquaredTo(extent);
      if (squared < nearest) nearest = squared;
    }
    return nearest < now ? math.sqrt(nearest) : distance;
  }

  /// What to order the loads of placeholders by, lowest first.
  ///
  /// It is the distance halfway between the one now and the one at the end of
  /// the time looked ahead, up to twice that for what is behind the view, and
  /// less for large content, half when it is as large as it is far. Content a
  /// viewpoint is inside of comes first, whichever way it looks or moves.
  double priorityOf(SubtreeExtent extent, double distance) {
    if (distance == 0) return 0;
    var first = double.infinity;
    for (var i = 0; i < _tracked.length; i++) {
      first = math.min(first, _tracked[i].priorityOf(extent));
    }
    return first;
  }
}

/// One viewpoint, its motion, and where that takes it.
///
/// Plain numbers, since every placeholder is measured against them on every
/// frame.
class _TrackedViewpoint {
  _TrackedViewpoint(Vector3 position)
    : _fromX = position.x,
      _fromY = position.y,
      _fromZ = position.z;

  // The seconds over which the velocity follows a change. Long enough to
  // even out a shaking camera and uneven frames, short enough for a car that
  // turns.
  static const double _smoothing = 0.25;

  // How many times faster than it lately was a viewpoint can get in one step
  // before it counts as a jump.
  static const double _jump = 4;

  double _x = 0, _y = 0, _z = 0;

  // The direction it looks in, zero for none.
  double _forwardX = 0, _forwardY = 0, _forwardZ = 0;

  // Where the last step that took time ended, and how long it took.
  double _fromX, _fromY, _fromZ;
  double _lastSeconds = 0;

  // The smoothed velocity, and the highest speed of late.
  double _velocityX = 0, _velocityY = 0, _velocityZ = 0;
  double _topSpeed = 0;

  // The velocity of the last step that was taken for a jump.
  double _jumpX = 0, _jumpY = 0, _jumpZ = 0;

  // The way it goes in the time looked ahead.
  double _leadX = 0, _leadY = 0, _leadZ = 0;

  void moveTo(StreamingViewpoint viewpoint, double seconds) {
    final position = viewpoint.position;
    _x = position.x;
    _y = position.y;
    _z = position.z;
    final forward = viewpoint.forward;
    _forwardX = forward?.x ?? 0;
    _forwardY = forward?.y ?? 0;
    _forwardZ = forward?.z ?? 0;

    // A move while no time passes counts toward the next step that takes some.
    if (seconds <= 0) return;
    final dx = _x - _fromX, dy = _y - _fromY, dz = _z - _fromZ;
    _fromX = _x;
    _fromY = _y;
    _fromZ = _z;
    // A camera is read one frame late, so after a slow frame the long step
    // comes with the next, short time.
    final time = math.max(seconds, _lastSeconds);
    final speed = _length(dx, dy, dz) / time;
    final isMotion =
        speed <= _topSpeed * _jump ||
        _continuesJump(dx / time, dy / time, dz / time);
    _topSpeed *= math.exp(-_lastSeconds / _smoothing);
    _lastSeconds = seconds;
    if (!isMotion) {
      _velocityX = _velocityY = _velocityZ = 0;
      _jumpX = dx / time;
      _jumpY = dy / time;
      _jumpZ = dz / time;
      return;
    }
    _topSpeed = math.max(speed, _topSpeed);
    final kept = math.exp(-seconds / _smoothing);
    _velocityX = _velocityX * kept + dx / seconds * (1 - kept);
    _velocityY = _velocityY * kept + dy / seconds * (1 - kept);
    _velocityZ = _velocityZ * kept + dz / seconds * (1 - kept);
  }

  /// Whether a step this fast goes on like the last jump did, which makes it
  /// the start of motion from a standstill and not a jump.
  bool _continuesJump(double x, double y, double z) {
    final speed = _length(x, y, z);
    final before = _length(_jumpX, _jumpY, _jumpZ);
    final along = x * _jumpX + y * _jumpY + z * _jumpZ;
    // Within some 30 degrees.
    return speed <= before * _jump && along > 0.85 * speed * before;
  }

  void lookAhead(double seconds, double maxLead) {
    final way = _length(_velocityX, _velocityY, _velocityZ) * seconds;
    final scale = way > maxLead ? seconds * maxLead / way : seconds;
    _leadX = _velocityX * scale;
    _leadY = _velocityY * scale;
    _leadZ = _velocityZ * scale;
  }

  double distanceSquaredTo(SubtreeExtent extent) {
    final center = extent.center.storage, half = extent.halfSize.storage;
    final dx = _outside(_x - center[0], half[0]);
    final dy = _outside(_y - center[1], half[1]);
    final dz = _outside(_z - center[2], half[2]);
    return dx * dx + dy * dy + dz * dz;
  }

  /// The least squared distance to [extent] on the way ahead, or infinity when
  /// that is where the viewpoint is now.
  ///
  /// Along a line, the squared distance to a box has a slope that only grows,
  /// and grows evenly between the points where the line crosses the planes of
  /// the box's faces. So this narrows the way down to the two such points
  /// around a slope of zero, and finds the zero between them.
  double reachSquaredTo(SubtreeExtent extent) {
    final center = extent.center.storage, half = extent.halfSize.storage;
    final x = _x - center[0], y = _y - center[1], z = _z - center[2];
    final hx = half[0], hy = half[1], hz = half[2];

    // As fractions of the way. Slopes are halved, which moves no zero.
    var low = 0.0, high = 1.0;
    var lowSlope = _slope(x, y, z, hx, hy, hz, low);
    if (lowSlope >= 0) return double.infinity;
    var highSlope = _slope(x, y, z, hx, hy, hz, high);
    var nearest = high;
    if (highSlope > 0) {
      for (var plane = 0; plane < 6; plane++) {
        final at = switch (plane) {
          0 => (hx - x) / _leadX,
          1 => (-hx - x) / _leadX,
          2 => (hy - y) / _leadY,
          3 => (-hy - y) / _leadY,
          4 => (hz - z) / _leadZ,
          _ => (-hz - z) / _leadZ,
        };
        // Written so that a plane the line runs along, for which this is not
        // a number, is passed over too.
        if (!(at > low && at < high)) continue;
        final slope = _slope(x, y, z, hx, hy, hz, at);
        if (slope < 0) {
          low = at;
          lowSlope = slope;
        } else {
          high = at;
          highSlope = slope;
        }
      }
      nearest = low + (high - low) * lowSlope / (lowSlope - highSlope);
    }
    final dx = _outside(x + _leadX * nearest, hx);
    final dy = _outside(y + _leadY * nearest, hy);
    final dz = _outside(z + _leadZ * nearest, hz);
    return dx * dx + dy * dy + dz * dz;
  }

  @pragma('vm:prefer-inline')
  double _slope(
    double x,
    double y,
    double z,
    double hx,
    double hy,
    double hz,
    double at,
  ) =>
      _outside(x + _leadX * at, hx) * _leadX +
      _outside(y + _leadY * at, hy) * _leadY +
      _outside(z + _leadZ * at, hz) * _leadZ;

  double priorityOf(SubtreeExtent extent) {
    final center = extent.center.storage, half = extent.halfSize.storage;
    final x = _x - center[0], y = _y - center[1], z = _z - center[2];
    final dx = _outside(x, half[0]);
    final dy = _outside(y, half[1]);
    final dz = _outside(z, half[2]);
    final now = _length(dx, dy, dz);
    if (now == 0) return 0;
    final then = _length(
      _outside(x + _leadX, half[0]),
      _outside(y + _leadY, half[1]),
      _outside(z + _leadZ, half[2]),
    );
    // One straight ahead of the view, minus one straight behind it. The
    // offsets point from the content to the viewpoint.
    final ahead = -(dx * _forwardX + dy * _forwardY + dz * _forwardZ) / now;
    final away = (now + then) / 2 * (1.5 - ahead / 2);
    final size = _length(half[0], half[1], half[2]);
    return away * away / (away + size);
  }

  // How far [offset] from the middle of a range is past its nearer end, [half]
  // from the middle, with the sign of the side it is on.
  @pragma('vm:prefer-inline')
  static double _outside(double offset, double half) {
    if (offset > half) return offset - half;
    if (offset < -half) return offset + half;
    return 0;
  }

  @pragma('vm:prefer-inline')
  static double _length(double x, double y, double z) =>
      math.sqrt(x * x + y * y + z * z);
}
