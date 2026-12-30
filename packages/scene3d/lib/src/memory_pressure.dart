/// Releasing GPU memory when the platform reports it is running short.
library;

import 'package:scene_core/src/base/foundation.dart';
import 'package:scene_core/src/base/host.dart';

import 'surface.dart';

/// Drops every transient render-graph attachment currently held and returns
/// the bytes released.
///
/// These are the intermediate render targets (shadow atlas, HDR scene color,
/// depth, and the post-process chain), pooled per view and per frame in
/// flight. The pool has no eviction of its own, so it settles at the
/// high-water mark of every attachment shape any frame has needed and holds
/// that for the life of the process. In a scene-heavy app it is routinely the
/// largest thing the engine pins.
///
/// Everything dropped is reallocated by the next frame that needs it, so the
/// cost is one frame's allocation. Loaded textures and scene templates are not
/// touched, so a live scene keeps everything it is drawing with.
///
/// Called automatically on platform memory pressure. Call it directly when the
/// app knows something the platform does not, such as being about to decode a
/// large asset.
/// {@category Rendering}
int releaseTransientRenderTargets() => Surface.shedTransientRenderTargets();

/// Whether the automatic release runs when the platform reports pressure.
///
/// On by default, which matches `PaintingBinding` clearing the image cache and
/// `ServicesBinding` clearing `defaultAssetSource` on the same signal. Set it false if
/// an app would rather hold the pool and give memory back another way, or pick
/// its own moment with [releaseTransientRenderTargets]. The listener stays
/// registered either way, so this can be flipped at any time.
/// {@category Rendering}
bool releaseRenderTargetsOnMemoryPressure = true;

/// Registers the platform memory-pressure listener, once per process.
///
/// Called from [Scene.initializeStaticResources], so an app gets this without
/// asking for it, and again from each render until the host accepts it (a
/// Flutter host cannot before its binding exists). Registered at
/// initialization rather than at first render because loading is when an app
/// is most likely to be pushed over a limit, and by then it should already be
/// listening.
@internal
void listenForMemoryPressure() {
  if (isListeningForMemoryPressure || !isSceneHostInstalled) return;
  isListeningForMemoryPressure = sceneHost.addMemoryPressureListener(
    handleMemoryPressure,
  );
}

/// Whether [listenForMemoryPressure] has registered with the host.
@visibleForTesting
bool isListeningForMemoryPressure = false;

/// Something to call on every report of memory pressure, whatever
/// [releaseRenderTargetsOnMemoryPressure] says.
///
/// Held weakly while it listens, so whatever owns it can be dropped without
/// a [stop], as a scene usually is.
@internal
class MemoryPressureListener {
  /// Creates a listener that calls [onPressure] once it is told to [start].
  MemoryPressureListener(this.onPressure);

  static final List<WeakReference<MemoryPressureListener>> _listening = [];

  /// What to call.
  final VoidCallback onPressure;

  /// Starts listening.
  void start() {
    stop();
    _listening.add(WeakReference(this));
  }

  /// Stops listening.
  void stop() => _listening.removeWhere((listener) {
    final target = listener.target;
    return target == null || identical(target, this);
  });

  static void _notify() {
    for (final listener in _listening.toList()) {
      listener.target?.onPressure();
    }
  }
}

/// What the host's memory-pressure signal runs.
@visibleForTesting
void handleMemoryPressure() {
  MemoryPressureListener._notify();
  if (!releaseRenderTargetsOnMemoryPressure) return;
  releaseTransientRenderTargets();
}
