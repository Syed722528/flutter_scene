import 'dart:math' as math;

import 'package:vector_math/vector_math.dart';

import 'package:scene3d/src/fscene/stream/streaming_focus.dart';
import 'package:scene3d/src/light.dart' show ShadowCastingMode;
import 'package:scene3d/src/mesh.dart';
import 'package:scene3d/src/node.dart';
import 'package:scene3d/src/render/debug_view.dart';
import 'package:scene3d/src/render/render_scene.dart';

/// One copy of a stand-in mesh, drawn while it is in a [StandInClusters].
class StandInInstance {
  /// Where it is, relative to the host. After changing it, call
  /// [StandInClusters.move].
  final Matrix4 transform = Matrix4.identity();

  _Cluster? _cluster;
  int _index = -1;

  /// Whether it is drawn, provided the host is visible and it is near enough.
  bool get isPlaced => _cluster != null;
}

/// Draws many copies of a few meshes as instances, grouped so that whole
/// groups are culled.
///
/// The copies of each mesh are kept in a tree that splits space wherever more
/// than [clusterCapacity] of them gather, so groups are small where the world
/// is dense and wide where it is sparse, whatever the scale of the world.
///
/// Each group is a render item (one for each part of its mesh) registered
/// straight with the render scene, the way a mesh component does, and not a
/// node. So nothing shows up among the host's children, in a serialized scene,
/// or in a raycast. The encoder merges the groups of a mesh that are visible
/// into one draw.
///
/// Changing a group rewrites all of its instance records, 80 bytes each, which
/// is why groups are small. In return a hidden copy leaves no record behind, so
/// it costs no vertices and does not stretch the group's bounds.
class StandInClusters {
  /// Creates an empty set drawn under [host] in [scene].
  StandInClusters(this.host, this.scene, {required this.castShadows});

  /// The most copies in one group. Copies at one and the same point stay
  /// together beyond it.
  static const int clusterCapacity = 64;

  /// The node the copies are placed relative to.
  final Node host;

  /// Where the groups are registered.
  final RenderScene scene;

  /// Whether the copies cast shadows.
  final bool castShadows;

  final Map<Mesh, _Group> _groups = Map.identity();
  final List<_Cluster> _clusters = [];
  final List<_Cluster> _dirty = [];

  int _hostTransformVersion = -1;
  bool _hostVisible = true;
  int _layers = 0;
  int _lightChannelMask = 0;
  DebugView? _debugView;

  /// How many groups there are.
  int get clusterCount => _clusters.length;

  /// Draws [instance] with [mesh] at its transform.
  void place(StandInInstance instance, Mesh mesh) {
    final present = instance._cluster;
    if (present != null) {
      if (identical(present.group.mesh, mesh)) {
        move(instance);
        return;
      }
      remove(instance);
    }
    final group = _groups[mesh] ??= _Group(mesh, _newCluster);
    var cluster = group.clusterAt(instance.transform);
    if (cluster.instances.length >= clusterCapacity && _split(cluster)) {
      cluster = group.clusterAt(instance.transform);
    }
    cluster.add(instance);
    _markDirty(cluster);
  }

  /// Stops drawing [instance].
  void remove(StandInInstance instance) {
    final cluster = instance._cluster;
    if (cluster == null) return;
    cluster.remove(instance);
    _markDirty(cluster);
    _mergeAround(cluster);
  }

  /// Follows a change to the transform of [instance].
  void move(StandInInstance instance) {
    final cluster = instance._cluster!;
    final group = cluster.group;
    if (identical(group.clusterAt(instance.transform), cluster)) {
      _markDirty(cluster);
      return;
    }
    remove(instance);
    place(instance, group.mesh);
  }

  /// Stops drawing everything.
  void clear() {
    for (final cluster in _clusters) {
      cluster.items.forEach(scene.remove);
      cluster.removeAll();
    }
    _clusters.clear();
    _dirty.clear();
    _groups.clear();
  }

  /// Brings the render items up to date with the host and with everything
  /// changed since the last call. Does no work per group when neither did.
  void flush() {
    final transformVersion = host.worldTransformVersion;
    final hostMoved = transformVersion != _hostTransformVersion;
    _hostTransformVersion = transformVersion;

    final hostVisible = host.internalEffectiveVisible;
    final debugView = Node.debugViewOverrideCount == 0
        ? null
        : host.effectiveDebugView;
    if (hostVisible != _hostVisible ||
        host.layers != _layers ||
        host.lightChannelMask != _lightChannelMask ||
        !identical(debugView, _debugView)) {
      _hostVisible = hostVisible;
      _layers = host.layers;
      _lightChannelMask = host.lightChannelMask;
      _debugView = debugView;
      for (final cluster in _clusters) {
        _applyHostState(cluster);
        _applyVisibility(cluster);
      }
    }

    (hostMoved ? _clusters : _dirty).forEach(_refresh);
    _dirty.clear();
  }

  /// Hides the groups that are wholly farther than [distance] from every
  /// viewpoint. Null hides none.
  void limitDistance(StreamingFocus focus, double? distance) {
    // Without a viewpoint there is nothing to measure from.
    if (distance != null && focus.isEmpty) return;
    for (final cluster in _clusters) {
      final inReach =
          distance == null || focus.distanceTo(cluster.extent) <= distance;
      if (inReach == cluster.inReach) continue;
      cluster.inReach = inReach;
      _applyVisibility(cluster);
    }
  }

  _Cluster _newCluster(_Group group) {
    final cluster = _Cluster(group, [
      for (final primitive in group.mesh.primitives)
        RenderItem(geometry: primitive.geometry, material: primitive.material)
          ..sourceNode = host
          ..drawSource = primitive
          ..primitiveVisible = primitive.visible
          ..primitiveCastsShadow = primitive.castsShadow
          ..cullInstances = true
          // Stand-ins rarely change, so their shadows are worth keeping
          // between frames. Every change marks them stale.
          ..shadowStatic = true
          ..shadowCastingMode = castShadows
              ? ShadowCastingMode.on
              : ShadowCastingMode.off,
    ]);
    _applyHostState(cluster);
    _clusters.add(cluster);
    // Invisible until the next flush gives them instances.
    cluster.items.forEach(scene.add);
    return cluster;
  }

  void _dropCluster(_Cluster cluster) {
    cluster.isDropped = true;
    cluster.items.forEach(scene.remove);
    _clusters.remove(cluster);
  }

  void _markDirty(_Cluster cluster) {
    if (cluster.isDirty) return;
    cluster.isDirty = true;
    _dirty.add(cluster);
  }

  /// Divides [cluster] in two halfway through its copies. Returns false when
  /// all of them are at one point.
  bool _split(_Cluster cluster) {
    final plane = cluster.findSplit();
    if (plane == null) return false;
    final (axis, at) = plane;
    final other = _newCluster(cluster.group);
    final instances = List.of(cluster.instances);
    cluster.removeAll();
    for (final instance in instances) {
      final isLow = instance.transform.storage[12 + axis] < at;
      (isLow ? cluster : other).add(instance);
    }
    _markDirty(cluster);
    _markDirty(other);

    final branch = _Branch(axis, at, cluster, other);
    cluster.group.replace(cluster.parent, cluster, branch);
    cluster.parent = branch;
    other.parent = branch;
    return true;
  }

  /// Joins [cluster] with its neighbor once the two are nearly empty, so
  /// groups do not stay behind where copies used to be. The gap to
  /// [clusterCapacity] keeps a copy that comes and goes from splitting and
  /// joining them in turn.
  void _mergeAround(_Cluster cluster) {
    final group = cluster.group;
    for (var branch = cluster.parent; branch != null; branch = cluster.parent) {
      final other = identical(branch.low, cluster) ? branch.high : branch.low;
      if (other is! _Cluster ||
          cluster.instances.length + other.instances.length >
              clusterCapacity ~/ 4) {
        return;
      }
      final moved = List.of(other.instances);
      other.removeAll();
      moved.forEach(cluster.add);
      _dropCluster(other);
      group.replace(branch.parent, branch, cluster);
    }
    if (cluster.instances.isEmpty) {
      _dropCluster(cluster);
      _groups.remove(group.mesh);
    }
  }

  void _applyHostState(_Cluster cluster) {
    for (final item in cluster.items) {
      item
        ..layers = host.layers
        ..lightChannelMask = host.lightChannelMask
        ..debugView = _debugView;
    }
    _markShadowStale();
  }

  void _applyVisibility(_Cluster cluster) {
    final visible =
        _hostVisible && cluster.inReach && cluster.instances.isNotEmpty;
    for (final item in cluster.items) {
      if (item.visible == visible) continue;
      item.visible = visible;
      _markShadowStale();
    }
  }

  void _markShadowStale() {
    if (castShadows) scene.markStaticShadowDirty();
  }

  /// Rewrites the instance records and bounds of [cluster].
  void _refresh(_Cluster cluster) {
    cluster.isDirty = false;
    if (cluster.isDropped) return;
    // An empty group only stops drawing. Its last bounds stay, which saves
    // rebuilding the culling structure.
    if (cluster.instances.isNotEmpty) {
      Aabb3? whole;
      for (final item in cluster.items) {
        item.worldTransform.setFrom(host.globalTransform);
        item.refreshWinding(host.windingFlipped);
        item
          ..instanceTransforms = cluster.transforms
          ..instanceColors = cluster.colors
          ..instanceRevision += 1
          ..instanceBounds = cluster.boundsOf(item)
          ..refreshInstanceData();
        final wasBounded = item.worldBounds != null;
        final changed = item.refreshWorldBounds();
        final bounds = item.worldBounds;
        if (wasBounded != (bounds != null)) {
          scene.markBvhStructureDirty();
        } else if (changed) {
          scene.markBvhBoundsDirty();
        }
        if (bounds == null) continue;
        if (whole == null) {
          whole = Aabb3.copy(bounds);
        } else {
          whole.hull(bounds);
        }
      }
      whole ??= Aabb3.copy(cluster.originBounds())
        ..transform(host.globalTransform);
      whole.copyCenterAndHalfExtents(
        cluster.extent.center,
        cluster.extent.halfSize,
      );
      _markShadowStale();
    }
    _applyVisibility(cluster);
  }
}

/// The copies of one mesh.
class _Group {
  _Group(this.mesh, _Cluster Function(_Group group) newCluster) {
    _root = newCluster(this);
  }

  final Mesh mesh;
  late _Cell _root;

  /// The cluster that covers where [transform] places a copy.
  _Cluster clusterAt(Matrix4 transform) {
    var cell = _root;
    while (cell is _Branch) {
      cell = transform.storage[12 + cell.axis] < cell.at ? cell.low : cell.high;
    }
    return cell as _Cluster;
  }

  /// Puts [replacement] where [cell] is under [parent].
  void replace(_Branch? parent, _Cell cell, _Cell replacement) {
    replacement.parent = parent;
    if (parent == null) {
      _root = replacement;
    } else if (identical(parent.low, cell)) {
      parent.low = replacement;
    } else {
      parent.high = replacement;
    }
  }
}

sealed class _Cell {
  _Branch? parent;
}

/// Space divided where the coordinate on [axis] is [at].
class _Branch extends _Cell {
  _Branch(this.axis, this.at, this.low, this.high);

  final int axis;
  final double at;
  _Cell low;
  _Cell high;
}

class _Cluster extends _Cell {
  _Cluster(this.group, this.items);

  final _Group group;

  /// One for each part of the mesh.
  final List<RenderItem> items;

  final List<StandInInstance> instances = [];

  /// The transforms of [instances], in the form render items take them.
  final List<Matrix4> transforms = [];

  /// As many references to white as there are [instances].
  final List<Vector4> colors = [];

  /// The world-space box around everything here.
  final SubtreeExtent extent = SubtreeExtent(null);

  bool isDirty = false;
  bool isDropped = false;
  bool inReach = true;

  static final Vector4 _white = Vector4.all(1);
  static final Aabb3 _scratch = Aabb3();

  void add(StandInInstance instance) {
    instance
      .._cluster = this
      .._index = instances.length;
    instances.add(instance);
    transforms.add(instance.transform);
    colors.add(_white);
  }

  void remove(StandInInstance instance) {
    // The last one fills the gap, so no others move.
    final last = instances.removeLast();
    transforms.removeLast();
    colors.removeLast();
    if (!identical(last, instance)) {
      instances[instance._index] = last;
      transforms[instance._index] = last.transform;
      last._index = instance._index;
    }
    instance
      .._cluster = null
      .._index = -1;
  }

  void removeAll() {
    for (final instance in instances) {
      instance
        .._cluster = null
        .._index = -1;
    }
    instances.clear();
    transforms.clear();
    colors.clear();
  }

  /// The box around every copy of the geometry [item] draws, relative to the
  /// host, or null if the geometry has none.
  Aabb3? boundsOf(RenderItem item) {
    final base = item.geometry.localBounds;
    if (base == null) return null;
    Aabb3? result;
    for (final transform in transforms) {
      _scratch
        ..copyFrom(base)
        ..transform(transform);
      if (result == null) {
        result = Aabb3.copy(_scratch);
      } else {
        result.hull(_scratch);
      }
    }
    return result;
  }

  /// The box around the origins of the copies, relative to the host.
  Aabb3 originBounds() {
    final first = transforms.first.getTranslation();
    final result = Aabb3.minMax(first, first);
    for (final transform in transforms.skip(1)) {
      result.hullPoint(transform.getTranslation());
    }
    return result;
  }

  /// The plane that divides [instances] best, as an axis and a coordinate, or
  /// null when they are all at one point.
  (int, double)? findSplit() {
    final box = originBounds();
    final size = box.max - box.min;
    final widest = math.max(size.x, math.max(size.y, size.z));
    if (!(widest > 0)) return null;
    final axis = widest == size.x ? 0 : (widest == size.y ? 1 : 2);
    final sorted = [
      for (final transform in transforms) transform.storage[12 + axis],
    ]..sort();
    // The one nearest the middle that has something below it.
    var middle = sorted.length ~/ 2;
    while (sorted[middle] == sorted.first) {
      middle++;
    }
    return (axis, sorted[middle]);
  }
}
