import 'dart:async';
import 'dart:math' as math;

import 'package:scene_core/src/base/foundation.dart';
import 'package:vector_math/vector_math.dart';

import 'package:scene3d/src/components/component.dart';
import 'package:scene3d/src/fscene/stream/stream.dart';
import 'package:scene3d/src/importer/scene_registry.dart';
import 'package:scene3d/src/node.dart';
import 'package:scene3d/src/render/render_scene.dart';

/// Loads the content of one lazy placeholder, completing once it is attached.
///
/// Usually `loadSceneSubtree` or `loadSubtree` with its arguments filled in.
/// {@category Assets and loading}
typedef SubtreeLoader = Future<void> Function(Node placeholder);

/// Streams a large world by distance: loads the lazy prefab placeholders under
/// its node as the camera comes near them, and unloads them again behind it.
///
/// Split the world into prefabs, place each with `LoadPolicy.lazy`, and add
/// this component to a node above them:
///
/// ```dart
/// final world = await loadScene('assets/world.fscene');
/// world.addComponent(SubtreeStreamingComponent(loadDistance: 150));
/// scene.add(world);
/// ```
///
/// A placeholder loads once a viewpoint is within [loadDistance] of it, nearest
/// first and at most [maxConcurrentLoads] at a time, and unloads once every
/// viewpoint is farther than [unloadDistance]. The gap between the two keeps a
/// camera that hovers on the boundary from loading and unloading repeatedly.
///
/// Distance is measured to the placeholder's origin unless [boundsOf] gives it
/// a box, which a large prefab, or one whose content sits away from its origin,
/// needs.
///
/// Placeholders are found wherever they are under the node, including inside
/// streamed content and in nodes added later. A node below that has its own
/// [SubtreeStreamingComponent] handles its own subtree, so one group can stream
/// farther than another.
///
/// Unloading detaches content and drops the engine's references to it. Its
/// memory comes back when it is garbage collected.
/// {@category Assets and loading}
class SubtreeStreamingComponent extends Component {
  /// Creates a component that streams the placeholders under its node.
  SubtreeStreamingComponent({
    required double loadDistance,
    double? unloadMargin,
    int maxConcurrentLoads = 2,
    this.retryDelay = 5.0,
    SubtreeLoader? loader,
    this.viewpoints,
    this.boundsOf,
    this.onLoaded,
    this.onUnloading,
    this.onLoadError,
  }) : assert(loadDistance >= 0),
       assert(unloadMargin == null || unloadMargin >= 0),
       assert(maxConcurrentLoads > 0),
       assert(retryDelay >= 0),
       _loadDistance = loadDistance,
       _unloadMargin = unloadMargin,
       _maxConcurrentLoads = maxConcurrentLoads,
       _loader = loader ?? loadSceneSubtree;

  double _loadDistance;

  /// How near a viewpoint must be for a placeholder to load, in world units.
  double get loadDistance => _loadDistance;
  set loadDistance(double value) {
    assert(value >= 0);
    _loadDistance = value;
  }

  double? _unloadMargin;

  /// How much farther than [loadDistance] loaded content is kept. Null, the
  /// default, keeps a fifth of [loadDistance].
  double? get unloadMargin => _unloadMargin;
  set unloadMargin(double? value) {
    assert(value == null || value >= 0);
    _unloadMargin = value;
  }

  /// The distance past which loaded content unloads.
  double get unloadDistance =>
      _loadDistance + (_unloadMargin ?? _loadDistance * 0.2);

  int _maxConcurrentLoads;

  /// How many placeholders load at the same time.
  ///
  /// Content is built on the UI thread as each load finishes, so a low number
  /// spreads that work over more frames.
  int get maxConcurrentLoads => _maxConcurrentLoads;
  set maxConcurrentLoads(int value) {
    assert(value > 0);
    _maxConcurrentLoads = value;
  }

  /// Seconds to wait before trying a failed load again while still in range.
  double retryDelay;

  final SubtreeLoader _loader;

  /// The world-space points to stream around, or null for the camera the scene
  /// renders through.
  ///
  /// Supply it for split screen (one point per player) or to stream around
  /// something other than the camera. While it returns nothing, nothing loads
  /// or unloads.
  Iterable<Vector3> Function()? viewpoints;

  /// The box a placeholder's content fills, in the placeholder's local space,
  /// or null to measure to its origin.
  ///
  /// Read once for each placeholder, when it is found.
  final Aabb3? Function(Node placeholder)? boundsOf;

  /// Called after this component loads a placeholder's content.
  void Function(Node placeholder)? onLoaded;

  /// Called just before this component unloads a placeholder's content.
  void Function(Node placeholder)? onUnloading;

  /// Called when a load throws. Null prints the error in debug builds.
  void Function(Node placeholder, Object error, StackTrace stackTrace)?
  onLoadError;

  Map<Node, _Placeholder> _placeholders = Map.identity();

  // The scene's placeholder revision [_placeholders] was built at.
  int? _revision;

  // Placeholders in range that wait for a free load slot, as of the last
  // update.
  final List<_Placeholder> _waiting = [];

  final List<Vector3> _eyes = [];
  double _time = 0;
  int _loadingCount = 0;
  bool _upToDate = false;

  /// How many placeholders are loading now.
  int get loadingCount => _loadingCount;

  /// How many of the placeholders found so far have content.
  int get loadedCount =>
      _placeholders.values.where((entry) => entry.isLoaded).length;

  /// Whether everything in range has loaded, for a loading screen to wait on.
  ///
  /// False until the first update that has a viewpoint. A placeholder whose
  /// load failed does not hold it back.
  bool get isSettled => _upToDate && _loadingCount == 0 && _waiting.isEmpty;

  @override
  void onMount() => node.internalRenderScene?.markLazyPlaceholdersChanged();

  @override
  void onUnmount() {
    node.internalRenderScene?.markLazyPlaceholdersChanged();
    // A load still running keeps its entry, so mounting again does not start
    // the same load twice.
    _placeholders.removeWhere((_, entry) => !entry.loading);
    _revision = null;
    _waiting.clear();
    _upToDate = false;
  }

  @override
  void update(double deltaSeconds) {
    _time += deltaSeconds;
    final scene = node.internalRenderScene!;
    if (_revision != scene.lazyPlaceholdersRevision) {
      _revision = scene.lazyPlaceholdersRevision;
      _collectPlaceholders(scene.lazyPlaceholders);
    }

    _waiting.clear();
    _readViewpoints(scene);
    if (_eyes.isEmpty) {
      _upToDate = false;
      return;
    }

    final unloadDistance = this.unloadDistance;
    // Collected first and acted on after the loop, since the callbacks are
    // free to change the scene.
    List<_Placeholder>? unloads;
    for (final entry in _placeholders.values) {
      if (entry.loading) continue;
      final distance = entry.distance = entry.distanceTo(_eyes);
      if (distance > unloadDistance) {
        entry.retryAt = 0;
        if (entry.isLoaded) (unloads ??= []).add(entry);
      } else if (distance <= _loadDistance &&
          !entry.isLoaded &&
          entry.retryAt <= _time) {
        _waiting.add(entry);
      }
    }
    _upToDate = true;

    if (unloads != null) {
      for (final entry in unloads) {
        if (!isMounted) return;
        // Unloading an outer placeholder takes the ones inside it along.
        if (entry.node.internalRenderScene == null) continue;
        onUnloading?.call(entry.node);
        entry.loadedEmpty = false;
        unloadSubtree(entry.node);
      }
    }
    _startLoads();
  }

  void _startLoads() {
    final free = math.min(_maxConcurrentLoads - _loadingCount, _waiting.length);
    if (free <= 0) return;
    if (_waiting.length > 1) {
      _waiting.sort((a, b) => a.distance.compareTo(b.distance));
    }
    final starting = _waiting.sublist(0, free);
    _waiting.removeRange(0, free);
    for (final entry in starting) {
      unawaited(_load(entry));
    }
  }

  Future<void> _load(_Placeholder entry) async {
    entry.loading = true;
    _loadingCount++;
    Object? error;
    StackTrace? stackTrace;
    try {
      await _loader(entry.node);
    } catch (e, s) {
      error = e;
      stackTrace = s;
    }
    entry.loading = false;
    _loadingCount--;
    // The next update decides what else is in range, and unloads this again if
    // the viewpoint left while it loaded.
    _upToDate = false;
    // Collect again, to let go of a placeholder that was kept only because it
    // was loading.
    _revision = null;
    // A view that draws on demand may have gone to sleep meanwhile.
    final scene = isMounted ? node.internalRenderScene : null;
    scene?.notifySceneMutated();

    if (error != null) {
      entry.retryAt = _time + retryDelay;
      final report = onLoadError;
      if (report != null) {
        report(entry.node, error, stackTrace!);
      } else {
        debugPrint(
          'fscene: streaming "${entry.node.name}" failed: $error\n$stackTrace',
        );
      }
      return;
    }
    entry.loadedEmpty = entry.node.children.isEmpty;
    if (scene != null && identical(entry.node.internalRenderScene, scene)) {
      onLoaded?.call(entry.node);
    }
  }

  void _readViewpoints(RenderScene scene) {
    _eyes.clear();
    final viewpoints = this.viewpoints;
    if (viewpoints != null) {
      _eyes.addAll(viewpoints());
      return;
    }
    // The camera on screen, which a SceneView may take from its own builder,
    // over the scene's primary one. Before the first frame there is only the
    // primary.
    final camera = scene.lastViewCamera ?? scene.primaryCamera;
    if (camera != null) _eyes.add(camera.position);
  }

  // Takes over the placeholders in [all] whose nearest streaming component is
  // this one.
  void _collectPlaceholders(Iterable<Node> all) {
    final previous = _placeholders;
    _placeholders = Map.identity();
    for (final placeholder in all) {
      if (!identical(_streamerOf(placeholder), this)) continue;
      _placeholders[placeholder] =
          previous[placeholder] ??
          _Placeholder(placeholder, boundsOf?.call(placeholder));
    }
    for (final entry in previous.values) {
      if (entry.loading) _placeholders[entry.node] = entry;
    }
  }

  static SubtreeStreamingComponent? _streamerOf(Node placeholder) {
    for (Node? at = placeholder; at != null; at = at.parent) {
      final streamer = at.getComponent<SubtreeStreamingComponent>();
      if (streamer != null) return streamer;
    }
    return null;
  }
}

class _Placeholder {
  _Placeholder(this.node, this.bounds);

  final Node node;

  /// The content's box in [node]'s space, or null to use its origin.
  final Aabb3? bounds;

  double distance = 0;
  double retryAt = 0;
  bool loading = false;

  /// Whether the content loaded and turned out to have no nodes, which the
  /// node alone cannot tell apart from not being loaded.
  bool loadedEmpty = false;

  bool get isLoaded => loadedEmpty || node.children.isNotEmpty;

  /// The world-space distance to the nearest of [points], zero inside
  /// [bounds].
  double distanceTo(List<Vector3> points) {
    final m = node.globalTransform.storage;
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
    var nearest = double.infinity;
    for (final point in points) {
      final dx = math.max(0.0, (point.x - cx).abs() - hx);
      final dy = math.max(0.0, (point.y - cy).abs() - hy);
      final dz = math.max(0.0, (point.z - cz).abs() - hz);
      nearest = math.min(nearest, dx * dx + dy * dy + dz * dz);
    }
    return math.sqrt(nearest);
  }
}
