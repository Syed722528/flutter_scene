import 'dart:async';
import 'dart:math' as math;

import 'package:scene_core/src/base/foundation.dart';
import 'package:vector_math/vector_math.dart';

import 'package:scene3d/src/components/component.dart';
import 'package:scene3d/src/fscene/stream/prefab_templates.dart';
import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene3d/src/fscene/stream/streaming_focus.dart';
import 'package:scene3d/src/fscene/stream/subtree_content.dart';
import 'package:scene3d/src/fscene/stream/subtree_stand_ins.dart';
import 'package:scene3d/src/importer/scene_registry.dart';
import 'package:scene3d/src/memory_pressure.dart';
import 'package:scene3d/src/node.dart';
import 'package:scene3d/src/render/render_scene.dart';

/// One load a [SubtreeStreamingComponent] asks its [SubtreeLoader] for.
/// {@category Assets and loading}
class SubtreeRequest {
  SubtreeRequest._(this.placeholder, this.budget);

  /// The lazy placeholder to build content for.
  final Node placeholder;

  /// The frame time to spend on it.
  final StreamingBudget budget;

  /// Whether the content is no longer wanted. A loader may check it between
  /// steps and return null early.
  bool get isCancelled => _isCancelled;
  bool _isCancelled = false;
}

/// Builds the content of one lazy placeholder, without attaching it.
///
/// Usually `prepareSceneSubtree` or `prepareSubtree` with its arguments filled
/// in. Null stands for no content.
/// {@category Assets and loading}
typedef SubtreeLoader =
    Future<SubtreeContent?> Function(SubtreeRequest request);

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
/// A placeholder loads once a viewpoint is within [loadDistance] of it, or will
/// be [lookAhead] seconds from now, and unloads once every viewpoint is farther
/// than [unloadDistance]. The gap between the two keeps a camera that hovers on
/// the boundary from loading and unloading repeatedly. At most
/// [maxConcurrentLoads] load at a time, first those near, ahead, in view, and
/// large.
///
/// With a [showDistance] below [loadDistance], content loads ahead of time and
/// stays out of the scene until a viewpoint is that near. It then costs memory,
/// but no drawing, updating, or physics, and appears without a wait.
///
/// The work this takes on the UI thread is spread over frames by [budget], the
/// nearest content first.
///
/// When the platform reports that memory is short, content that is loaded but
/// not shown is let go of, and for a while nothing is loaded ahead.
///
/// How much to load is up to the app, since only it knows how large its world
/// is and how heavy its prefabs are. A game with quality levels can set it by
/// level, also while running:
///
/// ```dart
/// void applyQuality(Quality quality) {
///   streaming
///     ..loadDistance = switch (quality) {
///       Quality.low => 80,
///       Quality.medium => 150,
///       Quality.high => 300,
///     }
///     ..maxConcurrentLoads = quality == Quality.high ? 4 : 2;
///   streaming.standIns?.maxDistance = switch (quality) {
///     Quality.low => 500,
///     Quality.medium => 1000,
///     Quality.high => null,
///   };
/// }
/// ```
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
/// Unloading drops the engine's references to content. Its memory comes back
/// when it is garbage collected.
///
/// Colliders and bodies in content leave the physics world with it, and are
/// back where they started when it loads again. A body that stood on them
/// falls, so give [viewpoints] a point for each one that has to keep its
/// ground, such as a character far from the camera. Hold one that was moved to
/// a new place until [isSettled], from the frame after the move.
/// {@category Assets and loading}
class SubtreeStreamingComponent extends Component {
  /// Creates a component that streams the placeholders under its node.
  SubtreeStreamingComponent({
    required double loadDistance,
    double? showDistance,
    double? unloadMargin,
    int maxConcurrentLoads = 2,
    double lookAhead = 2,
    this.retryDelay = 5.0,
    StreamingBudget? budget,
    SubtreeLoader? loader,
    this.standIns,
    this.viewpoints,
    this.boundsOf,
    this.onShown,
    this.onHiding,
    this.onLoadError,
  }) : assert(loadDistance >= 0),
       assert(showDistance == null || showDistance >= 0),
       assert(unloadMargin == null || unloadMargin >= 0),
       assert(maxConcurrentLoads > 0),
       assert(lookAhead >= 0),
       assert(retryDelay >= 0),
       _loadDistance = loadDistance,
       _showDistance = showDistance,
       _unloadMargin = unloadMargin,
       _maxConcurrentLoads = maxConcurrentLoads,
       _focus = StreamingFocus(lookAhead: lookAhead),
       budget = budget ?? StreamingBudget(),
       _loader = loader ?? _loadFromAssets;

  static Future<SubtreeContent?> _loadFromAssets(SubtreeRequest request) =>
      prepareSceneSubtree(
        request.placeholder,
        budget: request.budget,
        isCancelled: () => request.isCancelled,
      );

  double _loadDistance;

  /// How near a viewpoint must be for a placeholder to load, in world units.
  double get loadDistance => _loadDistance;
  set loadDistance(double value) {
    assert(value >= 0);
    _loadDistance = value;
  }

  double? _showDistance;

  /// How near a viewpoint must be for loaded content to be in the scene. Null,
  /// the default, is [loadDistance], as is anything above it, so only what
  /// [lookAhead] loaded waits to be shown.
  double? get showDistance => _showDistance;
  set showDistance(double? value) {
    assert(value == null || value >= 0);
    _showDistance = value;
  }

  double? _unloadMargin;

  /// How much farther than [loadDistance] loaded content is kept, and than
  /// [showDistance] shown content. Null, the default, is a fifth of
  /// [loadDistance].
  double? get unloadMargin => _unloadMargin;
  set unloadMargin(double? value) {
    assert(value == null || value >= 0);
    _unloadMargin = value;
  }

  double get _margin => _unloadMargin ?? _loadDistance * 0.2;

  /// The distance past which loaded content unloads.
  double get unloadDistance => _loadDistance + _margin;

  int _maxConcurrentLoads;

  /// How many placeholders load at the same time.
  int get maxConcurrentLoads => _maxConcurrentLoads;
  set maxConcurrentLoads(int value) {
    assert(value > 0);
    _maxConcurrentLoads = value;
  }

  /// How many seconds of the viewpoints' present motion to load ahead for, so a
  /// fast one does not outrun its loads. It reaches at most [loadDistance]
  /// ahead. Zero loads only around where the viewpoints are.
  double get lookAhead => _focus.lookAhead;
  set lookAhead(double value) {
    assert(value >= 0);
    _focus.lookAhead = value;
  }

  /// Seconds to wait before trying a failed load again while still in range.
  double retryDelay;

  /// The time streaming may take from each frame.
  final StreamingBudget budget;

  final SubtreeLoader _loader;

  /// What is drawn for placeholders whose content is not shown, or null for
  /// nothing.
  final SubtreeStandIns? standIns;

  /// The world-space points to stream around, or null for the camera the scene
  /// renders through.
  ///
  /// Supply it for split screen (one point per player, always in the same
  /// order) or to stream around something other than the camera. While it
  /// returns nothing, nothing loads or unloads.
  Iterable<StreamingViewpoint> Function()? viewpoints;

  /// The box a placeholder's content fills, in the placeholder's local space,
  /// or null to measure to its origin.
  ///
  /// Read once for each placeholder, when it is found.
  final Aabb3? Function(Node placeholder)? boundsOf;

  /// Called after a placeholder's content is in the scene.
  void Function(Node placeholder)? onShown;

  /// Called just before a placeholder's content leaves the scene.
  void Function(Node placeholder)? onHiding;

  /// Called when a load throws. Null prints the error in debug builds.
  void Function(Node placeholder, Object error, StackTrace stackTrace)?
  onLoadError;

  final StreamingFocus _focus;

  Map<Node, _Placeholder> _placeholders = Map.identity();

  // The scene's placeholder revision [_placeholders] was built at.
  int? _revision;

  // Placeholders in range that wait for a free load slot, as of the last
  // update.
  final List<_Placeholder> _waiting = [];

  double _time = 0;
  int _loadingCount = 0;

  late final MemoryPressureListener _memoryPressure = MemoryPressureListener(
    _onMemoryPressure,
  );

  // Until when to hold back because memory is short.
  double _shortOfMemoryUntil = 0;
  static const double _shortOfMemorySeconds = 10;

  bool _isBehind = false;

  // Contents being attached or detached.
  int _movingCount = 0;
  bool _upToDate = false;

  /// How many placeholders are loading now.
  int get loadingCount => _loadingCount;

  /// How many of the placeholders found so far have loaded content, whether or
  /// not it is shown.
  int get loadedCount => _placeholders.values
      .where((entry) => entry.state.index >= _State.ready.index)
      .length;

  /// How many of the placeholders found so far have content in the scene.
  int get shownCount =>
      _placeholders.values.where((entry) => entry.state == _State.shown).length;

  /// Whether everything in range has loaded and is shown where it should be,
  /// for a loading screen to wait on.
  ///
  /// False until the first update that has a viewpoint. A placeholder whose
  /// load failed does not hold it back.
  bool get isSettled =>
      _upToDate && _loadingCount == 0 && _movingCount == 0 && _waiting.isEmpty;

  /// Whether content that a viewpoint has come within half of [showDistance] of
  /// is still missing.
  ///
  /// A game may slow the player down, or show a loading screen after a
  /// teleport, for as long as it lasts. Content whose load failed does not
  /// count.
  bool get isBehind => _isBehind;

  @override
  void onMount() {
    _memoryPressure.start();
    budget.onFrameNeeded = _wake;
    node.internalRenderScene?.markLazyPlaceholdersChanged();
    standIns?.mount(node, budget: budget);
  }

  @override
  void onUnmount() {
    _memoryPressure.stop();
    node.internalRenderScene?.markLazyPlaceholdersChanged();
    standIns?.unmount();
    // A load still running keeps its entry, so mounting again does not start
    // the same load twice.
    _placeholders.removeWhere((_, entry) {
      entry.request?._isCancelled = true;
      return !entry.isBusy;
    });
    _revision = null;
    _waiting.clear();
    _focus.reset();
    _upToDate = false;
    _isBehind = false;
    budget.release();
  }

  @override
  void update(double deltaSeconds) {
    _time += deltaSeconds;
    budget.beginFrame();
    // Work that just resumed may have ended in a callback that removed this.
    if (!isMounted) return;
    final scene = node.internalRenderScene!;
    if (_revision != scene.lazyPlaceholdersRevision) {
      _revision = scene.lazyPlaceholdersRevision;
      _collectPlaceholders(scene.lazyPlaceholders);
    }

    _waiting.clear();
    _focus.update(_readViewpoints(scene), deltaSeconds, maxLead: _loadDistance);
    if (_focus.isEmpty) {
      _upToDate = false;
      _isBehind = false;
      standIns?.update(_focus);
      return;
    }

    final showDistance = math.min(
      _showDistance ?? _loadDistance,
      _loadDistance,
    );
    final isShortOfMemory = _time < _shortOfMemoryUntil;
    final loadDistance = isShortOfMemory ? showDistance : _loadDistance;
    final unloadDistance = loadDistance + _margin;
    var isBehind = false;
    final hideDistance = showDistance + _margin;
    // Collected first and acted on after the loop, since the callbacks are
    // free to change the scene.
    List<_Placeholder>? hides;
    List<_Placeholder>? shows;
    for (final entry in _placeholders.values) {
      entry.extent.update(entry.node);
      if (entry.syncWithNode()) {
        standIns?.setContentShown(entry.node, entry.state == _State.shown);
      }
      if (entry.state == _State.ready &&
          isSubtreeContentStale(entry.content!)) {
        entry.drop();
      }
      final distance = _focus.distanceTo(entry.extent);
      final reach = isShortOfMemory
          ? distance
          : _focus.reachOf(entry.extent, distance);
      // Never more than the distance, so this keeps what is near as well as
      // what lies ahead.
      final unwanted = reach > unloadDistance;
      if (unwanted) entry.retryAt = 0;
      entry.isUrgent =
          distance <= showDistance / 2 &&
          entry.state.index < _State.shown.index &&
          entry.retryAt <= _time;
      isBehind |= entry.isUrgent;
      switch (entry.state) {
        case _State.unloaded:
          if (reach <= loadDistance && entry.retryAt <= _time) {
            entry.priority = _focus.priorityOf(entry.extent, distance);
            _waiting.add(entry);
          }
        case _State.loading:
          entry.request!._isCancelled = unwanted;
          entry.priority = _focus.priorityOf(entry.extent, distance);
        case _State.ready:
          if (unwanted) {
            entry.drop();
          } else if (distance <= showDistance) {
            entry.priority = _focus.priorityOf(entry.extent, distance);
            (shows ??= []).add(entry);
          }
        case _State.shown:
          if (distance > hideDistance) {
            entry.dropWhenHidden = unwanted;
            (hides ??= []).add(entry);
          }
        case _State.showing:
          entry.priority = _focus.priorityOf(entry.extent, distance);
        case _State.hiding:
          break;
      }
    }
    _upToDate = true;
    _isBehind = isBehind;

    if (hides != null) {
      for (final entry in hides) {
        if (!isMounted) return;
        // Hiding an outer placeholder takes the ones inside it along.
        if (entry.node.internalRenderScene == null) continue;
        unawaited(_hide(entry));
      }
    }
    if (shows != null && isMounted) {
      shows.sort(_byPriority);
      for (final entry in shows) {
        if (!isMounted) return;
        if (entry.node.internalRenderScene == null) continue;
        unawaited(_show(entry));
      }
    }
    if (!isMounted) return;
    _startLoads();
    standIns?.update(_focus);
  }

  static int _byPriority(_Placeholder a, _Placeholder b) =>
      a.priority.compareTo(b.priority);

  void _startLoads() {
    if (_waiting.isEmpty) return;
    var free = math.min(_maxConcurrentLoads - _loadingCount, _waiting.length);
    // What is needed now does not wait for loads that are not. One more, since
    // each takes memory.
    if (free == 0 &&
        _waiting.any((entry) => entry.isUrgent) &&
        !_placeholders.values.any(
          (entry) => entry.state == _State.loading && entry.isUrgent,
        )) {
      free = 1;
    }
    if (free <= 0) return;
    if (_waiting.length > 1) {
      _waiting.sort(
        (a, b) => a.isUrgent == b.isUrgent
            ? _byPriority(a, b)
            : (a.isUrgent ? -1 : 1),
      );
    }
    final starting = _waiting.sublist(0, free);
    _waiting.removeRange(0, free);
    for (final entry in starting) {
      unawaited(_load(entry));
    }
  }

  Future<void> _load(_Placeholder entry) async {
    final request = entry.request = SubtreeRequest._(
      entry.node,
      entry.budgetFrom(budget),
    );
    entry.state = _State.loading;
    _loadingCount++;
    try {
      final content = await _loader(request);
      // The next update decides whether to show or drop it.
      if (isMounted && (content != null || !request.isCancelled)) {
        entry.content = content ?? SubtreeContent(const []);
        entry.state = _State.ready;
      } else {
        entry.state = _State.unloaded;
      }
    } catch (error, stackTrace) {
      entry.state = _State.unloaded;
      _reportError(entry, error, stackTrace);
    } finally {
      entry.request = null;
      _loadingCount--;
      _changed();
    }
  }

  Future<void> _show(_Placeholder entry) async {
    final content = entry.content!;
    entry.content = null;
    entry.state = _State.showing;
    _movingCount++;
    try {
      // False when the app loaded it in the meantime, which is as good.
      await attachSubtree(
        entry.node,
        content,
        budget: entry.budgetFrom(budget),
      );
      entry.state = _State.shown;
      entry.isEmpty = content.nodes.isEmpty;
      if (isMounted && entry.node.internalRenderScene != null) {
        standIns?.setContentShown(entry.node, true);
        onShown?.call(entry.node);
      }
    } catch (error, stackTrace) {
      if (entry.state == _State.showing) entry.state = _State.unloaded;
      _reportError(entry, error, stackTrace);
    } finally {
      _movingCount--;
      _changed();
    }
  }

  Future<void> _hide(_Placeholder entry) async {
    onHiding?.call(entry.node);
    if (entry.node.internalRenderScene == null) return;
    entry.state = _State.hiding;
    _movingCount++;
    if (isMounted) standIns?.setContentShown(entry.node, false);
    try {
      final content = await detachSubtree(entry.node, budget: budget);
      if (entry.dropWhenHidden || !isMounted) {
        entry.state = _State.unloaded;
      } else {
        entry.content = content;
        entry.state = _State.ready;
      }
    } catch (error, stackTrace) {
      entry.state = _State.unloaded;
      _reportError(entry, error, stackTrace);
    } finally {
      _movingCount--;
      _changed();
    }
  }

  // Has the next update look at everything again, and makes sure there is one.
  void _changed() {
    _upToDate = false;
    // Collect again, to let go of a placeholder that was kept only because it
    // was busy.
    _revision = null;
    _wake();
  }

  void _onMemoryPressure() {
    _shortOfMemoryUntil = _time + _shortOfMemorySeconds;
    for (final entry in _placeholders.values) {
      if (entry.state == _State.ready) entry.drop();
    }
    _changed();
  }

  // A view that draws on demand may have gone to sleep.
  void _wake() {
    if (isMounted) node.internalRenderScene?.notifySceneMutated();
  }

  void _reportError(_Placeholder entry, Object error, StackTrace stackTrace) {
    entry.retryAt = _time + retryDelay;
    final report = onLoadError;
    if (report != null) {
      report(entry.node, error, stackTrace);
    } else {
      debugPrint(
        'fscene: streaming "${entry.node.name}" failed: $error\n$stackTrace',
      );
    }
  }

  Iterable<StreamingViewpoint> _readViewpoints(RenderScene scene) {
    final viewpoints = this.viewpoints;
    if (viewpoints != null) return viewpoints();
    // The camera on screen, which a SceneView may take from its own builder,
    // over the scene's primary one. Before the first frame there is only the
    // primary.
    final camera = scene.lastViewCamera ?? scene.primaryCamera;
    if (camera == null) return const [];
    return [StreamingViewpoint(camera.position, forward: camera.forward)];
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
          (_Placeholder(placeholder, boundsOf?.call(placeholder))
            ..syncWithNode());
    }
    standIns?.setPlaceholders(
      _placeholders.keys,
      (placeholder) => _placeholders[placeholder]?.state == _State.shown,
    );
    for (final entry in previous.values) {
      if (entry.isBusy) _placeholders[entry.node] = entry;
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

/// In order of how far along the content is.
enum _State {
  unloaded,
  loading,

  /// Loaded, and out of the scene.
  ready,

  /// Being attached.
  showing,

  /// In the scene.
  shown,

  /// Being detached.
  hiding,
}

class _Placeholder {
  _Placeholder(this.node, Aabb3? bounds) : extent = SubtreeExtent(bounds);

  final Node node;
  final SubtreeExtent extent;

  _State state = _State.unloaded;

  /// The running load, while [_State.loading].
  SubtreeRequest? request;

  /// The content, while [_State.ready].
  SubtreeContent? content;

  /// Whether the shown content has no nodes, which the node alone cannot tell
  /// apart from not being loaded.
  bool isEmpty = false;

  /// Whether to let go of the content once it is hidden.
  bool dropWhenHidden = true;

  double priority = 0;
  double retryAt = 0;

  /// Whether a viewpoint is so near that the content should have been shown.
  bool isUrgent = false;

  /// The time of [budget], for work on this content.
  StreamingBudget budgetFrom(StreamingBudget budget) =>
      budget.withPriority(() => isUrgent ? priority / 2 : priority);

  bool get isBusy =>
      state == _State.loading ||
      state == _State.showing ||
      state == _State.hiding;

  /// Follows content the app attached or detached itself. Returns whether that
  /// changed what is shown.
  bool syncWithNode() {
    final hasContent = node.children.isNotEmpty;
    if (state == _State.shown && !hasContent && !isEmpty) {
      state = _State.unloaded;
      return true;
    }
    if (hasContent && (state == _State.unloaded || state == _State.ready)) {
      content = null;
      isEmpty = false;
      state = _State.shown;
      return true;
    }
    return false;
  }

  /// Lets go of content that is out of the scene.
  void drop() {
    content = null;
    state = _State.unloaded;
  }
}
