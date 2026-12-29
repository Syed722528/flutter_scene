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

  /// Moves the box to where [placeholder] is now.
  void update(Node placeholder) {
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

  final List<StreamingViewpoint> _viewpoints = [];

  /// Whether there is no viewpoint.
  bool get isEmpty => _viewpoints.isEmpty;

  /// Moves to this frame's [viewpoints], [deltaSeconds] after the last.
  void update(Iterable<StreamingViewpoint> viewpoints, double deltaSeconds) {
    _viewpoints
      ..clear()
      ..addAll(viewpoints);
  }

  /// Forgets past motion.
  void reset() => _viewpoints.clear();

  /// The distance from the nearest viewpoint to [extent]. Decides what is
  /// shown, hidden, and unloaded.
  double distanceTo(SubtreeExtent extent) {
    var nearest = double.infinity;
    for (final viewpoint in _viewpoints) {
      nearest = math.min(nearest, extent.distanceTo(viewpoint.position));
    }
    return nearest;
  }

  /// The least distance to [extent] over the time looked ahead, at most
  /// [distance], its [distanceTo]. Decides what is loaded.
  double reachOf(SubtreeExtent extent, double distance) => distance;

  /// What to order the loads of placeholders by, lowest first.
  double priorityOf(SubtreeExtent extent, double distance) => distance;
}
