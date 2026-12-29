import 'dart:async';

import 'package:scene_core/src/base/foundation.dart';
import 'package:vector_math/vector_math.dart';

import 'package:scene3d/src/fscene/stream/stand_in_clusters.dart';
import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene3d/src/fscene/stream/streaming_focus.dart';
import 'package:scene3d/src/mesh.dart';
import 'package:scene3d/src/node.dart';

/// Draws cheap stand-ins for the placeholders whose content is not shown, so
/// the distance is not empty.
///
/// [meshFor] says what stands in for a placeholder. Return the same [Mesh] for
/// every placeholder of a prefab: copies of one mesh are drawn together, and a
/// different object, however equal, is drawn apart.
///
/// ```dart
/// final streaming = SubtreeStreamingComponent(
///   loadDistance: 150,
///   standIns: SubtreeStandIns(
///     meshFor: (placeholder) => lowDetail[lazyInstanceOf(placeholder)!.source],
///     maxDistance: 2000,
///   ),
/// );
/// ```
///
/// A mesh may be made by hand or with `StandInMesh`, and may become available
/// later: return null until then, and call [refresh] when it is there.
///
/// A stand-in is placed like the placeholder it stands in for, follows it when
/// it moves or is hidden, and is swapped for the content within one frame,
/// without a fade. It takes its render layers and light channels from the
/// streaming component's node. Raycasts do not hit it, and it is not part of a
/// serialized scene.
///
/// A placeholder inside streamed content gets a stand-in of its own once the
/// content around it is shown. Until then only the outer one is drawn, and it
/// looks like whatever its mesh shows.
/// {@category Assets and loading}
class SubtreeStandIns {
  /// Creates stand-ins that look like what [meshFor] returns.
  SubtreeStandIns({
    required this.meshFor,
    this.maxDistance,
    this.castShadows = false,
  }) : assert(maxDistance == null || maxDistance >= 0);

  /// The mesh that stands in for a placeholder, or null for none.
  ///
  /// Asked once for each placeholder, and again after [refresh]. Meshes of one
  /// part are the cheapest, as each part is a draw of its own.
  final Mesh? Function(Node placeholder) meshFor;

  /// How far from the nearest viewpoint stand-ins are drawn, in world units,
  /// or null for any distance.
  ///
  /// Neighboring stand-ins appear and disappear in groups, once all of a group
  /// is farther away.
  double? maxDistance;

  /// Whether stand-ins cast shadows.
  ///
  /// Off by default. Most stand-ins are farther away than shadows are drawn,
  /// and those that are not would be drawn into every shadow map that covers
  /// them. Turn it on when content loads so close to the camera that missing
  /// shadows show.
  final bool castShadows;

  /// How many stand-ins are made in a frame even when its time is used up, so
  /// they all appear eventually, and few new ones appear at once.
  static const int _leastPerFrame = 128;

  Node? _host;
  StreamingBudget? _budget;
  StandInClusters? _clusters;

  final Map<Node, _StandIn> _standIns = Map.identity();

  // Those whose mesh is still to be asked for, from [_nextWaiting] on.
  final List<_StandIn> _waiting = [];
  int _nextWaiting = 0;

  // The last [setPlaceholders] call, to tell which stand-ins it left out.
  int _generation = 0;

  /// How many groups the stand-ins are drawn in.
  @visibleForTesting
  int get clusterCount => _clusters?.clusterCount ?? 0;

  /// Starts drawing under [host], the streaming component's node. Followed by
  /// [setPlaceholders].
  ///
  /// [budget] limits how long making stand-ins may take in a frame. Without it
  /// only a few are made in each.
  void mount(Node host, {StreamingBudget? budget}) {
    assert(
      _host == null,
      'These stand-ins belong to another streaming component',
    );
    _host = host;
    _budget = budget;
    _clusters = StandInClusters(
      host,
      host.internalRenderScene!,
      castShadows: castShadows,
    );
  }

  /// Stops drawing and removes everything added to the host.
  void unmount() {
    _clusters?.clear();
    _clusters = null;
    _host = null;
    _budget = null;
    _standIns.clear();
    _waiting.clear();
    _nextWaiting = 0;
  }

  /// Asks [meshFor] about every placeholder again, for when a mesh has become
  /// available, or a better one has.
  ///
  /// To change what is drawn, [meshFor] has to return another [Mesh]. Changes
  /// to the parts of one that is in use are not picked up.
  /// What is drawn now stays until its turn comes.
  void refresh() {
    if (_host == null) return;
    _waiting.clear();
    _nextWaiting = 0;
    for (final standIn in _standIns.values) {
      standIn.isResolved = false;
      _waiting.add(standIn);
    }
    _wake();
  }

  /// Takes the placeholders to stand in for, replacing the previous ones.
  ///
  /// [isShown] tells whether a placeholder's content is shown now.
  void setPlaceholders(
    Iterable<Node> placeholders,
    bool Function(Node placeholder) isShown,
  ) {
    final generation = ++_generation;
    var count = 0;
    for (final placeholder in placeholders) {
      count++;
      var standIn = _standIns[placeholder];
      final contentShown = isShown(placeholder);
      if (standIn == null) {
        standIn = _standIns[placeholder] = _StandIn(placeholder)
          ..contentShown = contentShown;
        _waiting.add(standIn);
      } else if (standIn.contentShown != contentShown) {
        standIn.contentShown = contentShown;
        _apply(standIn);
      }
      standIn.generation = generation;
    }
    if (_standIns.length == count) return;
    _standIns.removeWhere((_, standIn) {
      if (standIn.generation == generation) return false;
      standIn.isRemoved = true;
      _clusters?.remove(standIn);
      return true;
    });
  }

  /// Shows or hides the stand-in for [placeholder], in the same frame its
  /// content appears or disappears.
  void setContentShown(Node placeholder, bool shown) {
    final standIn = _standIns[placeholder];
    if (standIn == null || standIn.contentShown == shown) return;
    standIn.contentShown = shown;
    _apply(standIn);
    _host?.internalRenderScene?.notifySceneMutated();
  }

  /// Runs once a frame.
  void update(StreamingFocus focus) {
    final clusters = _clusters;
    if (clusters == null) return;
    _makeWaiting();
    _followPlaceholders();
    clusters
      ..flush()
      ..limitDistance(focus, maxDistance);
    if (_waiting.isNotEmpty) _wake();
  }

  void _makeWaiting() {
    final budget = _budget;
    var made = 0;
    while (_nextWaiting < _waiting.length) {
      if (made >= _leastPerFrame && (budget == null || budget.isSpent)) break;
      final standIn = _waiting[_nextWaiting++];
      // It may have been taken care of out of turn.
      if (standIn.isRemoved || standIn.isResolved) continue;
      made++;
      // While the content is shown there is no hurry to know the mesh.
      if (!standIn.contentShown) _apply(standIn);
    }
    // The rest of the frame is not streaming.
    budget?.stopClock();
    if (_nextWaiting < _waiting.length) return;
    _waiting.clear();
    _nextWaiting = 0;
  }

  // Looks for placeholders that moved, or were hidden or shown by the app.
  void _followPlaceholders() {
    // Everything is hidden together with the host, so none has to be alone.
    if (!_host!.internalEffectiveVisible) return;
    for (final standIn in _standIns.values) {
      if (standIn.contentShown || standIn.mesh == null) continue;
      if (standIn.transformVersion !=
              standIn.placeholder.worldTransformVersion ||
          standIn.isPlaced != _isWanted(standIn.placeholder)) {
        _apply(standIn);
      }
    }
  }

  /// Draws [standIn] or not, whichever it should be, where its placeholder is.
  void _apply(_StandIn standIn) {
    final clusters = _clusters;
    if (clusters == null) return;
    if (standIn.contentShown) {
      clusters.remove(standIn);
      return;
    }
    if (!standIn.isResolved) {
      standIn.isResolved = true;
      standIn.mesh = _askForMesh(standIn.placeholder);
    }
    final mesh = standIn.mesh;
    if (mesh == null || !_isWanted(standIn.placeholder)) {
      clusters.remove(standIn);
      return;
    }
    final moved = _updateTransform(standIn);
    if (moved || !standIn.isPlaced || !identical(standIn.placedMesh, mesh)) {
      standIn.placedMesh = mesh;
      clusters.place(standIn, mesh);
    }
  }

  Mesh? _askForMesh(Node placeholder) {
    try {
      final mesh = meshFor(placeholder);
      return mesh == null || mesh.primitives.isEmpty ? null : mesh;
    } catch (error, stackTrace) {
      // One that cannot be made should not take the frame down with it.
      debugPrint(
        'fscene: no stand-in for "${placeholder.name}": $error\n$stackTrace',
      );
      return null;
    }
  }

  /// Moves [standIn] to where its placeholder is under the host. Returns
  /// whether that changed anything.
  bool _updateTransform(_StandIn standIn) {
    final placeholder = standIn.placeholder;
    final version = placeholder.worldTransformVersion;
    if (version == standIn.transformVersion) return false;
    standIn.transformVersion = version;
    // Multiplied up from the placeholder and not taken from the world
    // transforms, so moving the host leaves it exactly as it is.
    final transform = _scratch..setIdentity();
    for (
      Node? at = placeholder;
      at != null && !identical(at, _host);
      at = at.parent
    ) {
      if (identical(at, placeholder)) {
        transform.setFrom(at.localTransform);
      } else {
        transform.setFrom(at.localTransform.multiplied(transform));
      }
    }
    if (transform == standIn.transform) return false;
    standIn.transform.setFrom(transform);
    return true;
  }

  static final Matrix4 _scratch = Matrix4.zero();

  /// Whether [placeholder] is in view as far as the scene graph goes, with
  /// nothing in its place yet.
  bool _isWanted(Node placeholder) {
    // Content can be in the scene a little before it is reported as shown. The
    // two must not be drawn over each other even for a frame.
    for (final node in placeholder.children) {
      if (node.visible) return false;
    }
    // Content that is in the scene but not visible yet hides the placeholders
    // inside it this way.
    for (Node? at = placeholder; !identical(at, _host); at = at.parent) {
      if (at == null || !at.visible) return false;
    }
    return true;
  }

  // From a microtask, as a scene in the middle of a frame takes no requests for
  // the next one.
  void _wake() {
    scheduleMicrotask(() => _host?.internalRenderScene?.notifySceneMutated());
  }
}

class _StandIn extends StandInInstance {
  _StandIn(this.placeholder);

  final Node placeholder;

  /// What it looks like, once [isResolved].
  Mesh? mesh;

  /// The mesh it was last placed with.
  Mesh? placedMesh;

  bool contentShown = false;
  bool isResolved = false;
  bool isRemoved = false;
  int generation = 0;

  /// The placeholder's transform version [transform] was read at.
  int transformVersion = -1;
}
