// Covers SubtreeStreamingComponent: lazy placeholders load and unload by
// distance from the viewpoint. Uses component-less content and a bare
// RenderScene, so nothing touches the GPU.

import 'dart:async';

import 'package:flutter_scene/fscene.dart';
import 'package:flutter_scene/scene.dart';
// ignore: implementation_imports
import 'package:scene3d/src/fscene/stream/prefab_templates.dart';
// ignore: implementation_imports
import 'package:scene3d/src/memory_pressure.dart';
// ignore: implementation_imports
import 'package:scene3d/src/render/render_scene.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart';

/// A world of lazy placeholders named by their position along x, whose loads
/// finish only when the test says so.
class _World {
  _World(List<double> positions) {
    final host = SceneDocument();
    for (final x in positions) {
      host
          .createNode(
            name: '$x',
            root: true,
            transform: TrsTransform(translation: Vector3(x, 0, 0)),
          )
          .instance = PrefabInstanceSpec(
        source: const AssetRef('cell'),
        load: LoadPolicy.lazy,
      );
    }
    root = realizeScene(host);
  }

  final RenderScene scene = RenderScene();
  late final Node root;
  Vector3 eye = Vector3.zero();

  /// Every load started, in order.
  final List<String> started = [];
  final Map<String, Completer<void>> _running = {};

  /// What the loads built, in order.
  final List<SubtreeContent> built = [];
  PrefabTemplates templates = PrefabTemplates();

  /// The content a load attaches.
  SceneDocument Function() content = () {
    final document = SceneDocument();
    document.createNode(name: 'content', root: true);
    return document;
  };

  Future<SubtreeContent?> loader(SubtreeRequest request) async {
    final placeholder = request.placeholder;
    started.add(placeholder.name);
    await (_running[placeholder.name] = Completer<void>()).future;
    final built = await prepareSubtree(
      placeholder,
      load: (_) async => content(),
      templates: templates,
    );
    this.built.add(built!);
    return built;
  }

  SubtreeStreamingComponent stream({
    double loadDistance = 10,
    double? showDistance,
    double? unloadMargin = 5,
    int maxConcurrentLoads = 100,
    double lookAhead = 0,
    Aabb3? Function(Node placeholder)? boundsOf,
  }) => SubtreeStreamingComponent(
    loadDistance: loadDistance,
    showDistance: showDistance,
    unloadMargin: unloadMargin,
    maxConcurrentLoads: maxConcurrentLoads,
    lookAhead: lookAhead,
    boundsOf: boundsOf,
    loader: loader,
    viewpoints: () => [StreamingViewpoint(eye)],
  );

  Future<void> mount() async {
    root.debugMountInto(scene);
    await pumpEventQueue();
  }

  Future<void> frame([double seconds = 0.1]) async {
    root.scenePrePass(seconds);
    await pumpEventQueue();
  }

  Future<void> moveTo(double x) {
    eye = Vector3(x, 0, 0);
    return frame();
  }

  Future<void> finish(String name) async {
    _running.remove(name)!.complete();
    await pumpEventQueue();
  }

  Future<void> fail(String name) async {
    _running.remove(name)!.completeError(StateError('offline'));
    await pumpEventQueue();
  }

  /// Runs frames until everything in range has loaded.
  Future<void> settle(SubtreeStreamingComponent streaming) async {
    for (var i = 0; i < 100; i++) {
      await frame();
      if (streaming.isSettled) return;
      for (final name in _running.keys.toList()) {
        await finish(name);
      }
    }
    fail('streaming did not settle');
  }

  Node cell(double x) => root.getChildByName('$x')!;

  List<double> loaded(List<double> positions) => [
    for (final x in positions)
      if (isSubtreeLoaded(cell(x))) x,
  ];
}

void main() {
  test('what is needed now does not wait for loads that are not', () async {
    final world = _World([0, 90, 91, 92, 93]);
    world.eye = Vector3(100, 0, 0);
    final streaming = world.stream(
      loadDistance: 20,
      unloadMargin: 200,
      maxConcurrentLoads: 2,
    );
    world.root.addComponent(streaming);
    // Far enough from all of them to be in no hurry.
    world.eye = Vector3(107, 0, 0);
    await world.mount();
    await world.frame();
    expect(world.started, ['93.0', '92.0']);
    expect(streaming.isBehind, isFalse);

    // Still in range of the running loads, by the margin.
    await world.moveTo(0);
    expect(world.started, ['93.0', '92.0', '0.0']);
    expect(streaming.isBehind, isTrue);
    await world.frame();
    expect(streaming.loadingCount, 3);

    await world.finish('0.0');
    await world.frame();
    await world.frame();
    expect(world.loaded([0]), [0]);
    expect(streaming.isBehind, isFalse);
  });

  test('a failed load does not count as behind', () async {
    final world = _World([0]);
    final streaming = world.stream()..onLoadError = (_, _, _) {};
    world.root.addComponent(streaming);
    await world.mount();
    await world.frame();
    expect(streaming.isBehind, isTrue);
    await world.fail('0.0');
    await world.frame();
    expect(streaming.isBehind, isFalse);
  });

  test('lets go of what is not shown when memory is short', () async {
    final world = _World([0, 15]);
    final streaming = world.stream(loadDistance: 20, showDistance: 10);
    world.root.addComponent(streaming);
    await world.mount();
    await world.settle(streaming);
    expect(streaming.loadedCount, 2);
    expect(world.loaded([0, 15]), [0]);

    releaseRenderTargetsOnMemoryPressure = false;
    addTearDown(() => releaseRenderTargetsOnMemoryPressure = true);
    handleMemoryPressure();
    expect(streaming.loadedCount, 1);
    for (var i = 0; i < 50; i++) {
      await world.frame();
    }
    expect(world.started, ['0.0', '15.0']);
    expect(world.loaded([0, 15]), [0]);

    // After a while it loads ahead again.
    for (var i = 0; i < 60; i++) {
      await world.frame();
    }
    expect(world.started, ['0.0', '15.0', '15.0']);
  });

  test('loads what is in range and nothing else', () async {
    final world = _World([0, 9, 11, 50]);
    final streaming = world.stream();
    world.root.addComponent(streaming);
    await world.mount();

    expect(streaming.isSettled, isFalse);
    await world.settle(streaming);

    expect(world.loaded([0, 9, 11, 50]), [0, 9]);
    expect(streaming.loadedCount, 2);
    expect(streaming.loadingCount, 0);
  });

  test('keeps content between the load and unload distances', () async {
    final world = _World([0]);
    final streaming = world.stream(loadDistance: 10, unloadMargin: 5);
    world.root.addComponent(streaming);
    await world.mount();
    await world.settle(streaming);

    // Back and forth across the load distance starts no second load.
    for (final x in [12.0, 9.0, 14.0, 8.0]) {
      await world.moveTo(x);
      expect(isSubtreeLoaded(world.cell(0)), isTrue, reason: 'at $x');
    }
    expect(world.started, ['0.0']);

    await world.moveTo(16);
    expect(isSubtreeLoaded(world.cell(0)), isFalse);

    // The band works the other way round too: outside the load distance,
    // unloaded content stays unloaded.
    await world.moveTo(12);
    expect(world.started, ['0.0']);
    await world.moveTo(9);
    expect(world.started, ['0.0', '0.0']);
  });

  test('content loaded ahead stays out of the scene until near', () async {
    final world = _World([0]);
    final streaming = world.stream(loadDistance: 20, showDistance: 10);
    world.root.addComponent(streaming);
    await world.mount();
    await world.moveTo(18);
    await world.settle(streaming);
    expect(world.started, ['0.0']);
    expect(streaming.loadedCount, 1);
    expect(isSubtreeLoaded(world.cell(0)), isFalse);

    await world.moveTo(9);
    expect(isSubtreeLoaded(world.cell(0)), isTrue);
    final content = world.cell(0).children.single;

    // Hidden past 15 and unloaded past 25, and shown again without a load.
    await world.moveTo(14);
    expect(isSubtreeLoaded(world.cell(0)), isTrue);
    await world.moveTo(16);
    expect(isSubtreeLoaded(world.cell(0)), isFalse);
    expect(streaming.loadedCount, 1);
    await world.moveTo(9);
    expect(world.cell(0).children.single, same(content));
    expect(world.started, ['0.0']);
    await world.moveTo(16);
    await world.moveTo(26);
    expect(streaming.loadedCount, 0);
  });

  test('content edited while it waits to be shown loads again', () async {
    final world = _World([0]);
    final streaming = world.stream(loadDistance: 20, showDistance: 10);
    world.root.addComponent(streaming);
    await world.mount();
    await world.moveTo(18);
    await world.settle(streaming);

    world.templates.clear();
    world.templates.markStale(world.built.single.keepAlive! as PrefabTemplate);
    await world.frame();
    expect(world.started, ['0.0', '0.0']);
    await world.settle(streaming);
    await world.moveTo(9);
    expect(world.cell(0).children.single, same(world.built.last.nodes.single));
  });

  test('loads ahead of a moving viewpoint, by one load distance', () async {
    final positions = [15.0, 19.0, 40.0];
    final world = _World(positions);
    final streaming = world.stream(lookAhead: 60);
    world.root.addComponent(streaming);
    await world.mount();
    for (var x = -5.0; x <= 0; x += 0.5) {
      await world.moveTo(x);
    }
    expect(world.started, unorderedEquals(['15.0', '19.0']));

    // It is ready, but not in the scene before it is near.
    await world.finish('15.0');
    await world.moveTo(0.5);
    expect(streaming.loadedCount, 1);
    expect(streaming.shownCount, 0);
    for (var x = 1.0; x <= 5; x += 0.5) {
      await world.moveTo(x);
    }
    expect(world.loaded(positions), [15]);
  });

  test('cancels a load once it is not wanted', () async {
    final world = _World([0]);
    late SubtreeRequest request;
    final gate = Completer<SubtreeContent?>();
    final streaming = SubtreeStreamingComponent(
      loadDistance: 10,
      loader: (r) {
        request = r;
        return gate.future;
      },
      viewpoints: () => [StreamingViewpoint(world.eye)],
    );
    world.root.addComponent(streaming);
    await world.mount();
    await world.frame();
    expect(request.isCancelled, isFalse);
    await world.moveTo(50);
    expect(request.isCancelled, isTrue);
    gate.complete(null);
    await pumpEventQueue();
    await world.frame();
    expect(streaming.isSettled, isTrue);
    expect(streaming.loadedCount, 0);
  });

  test('unloadMargin defaults to a fifth of the load distance', () {
    final streaming = SubtreeStreamingComponent(loadDistance: 100);
    expect(streaming.unloadDistance, closeTo(120, 1e-9));
    streaming.loadDistance = 50;
    expect(streaming.unloadDistance, closeTo(60, 1e-9));
    streaming.unloadMargin = 0;
    expect(streaming.unloadDistance, 50);
  });

  test('loads nearest first, a limited number at a time', () async {
    final world = _World([8, 2, 6, 4]);
    final streaming = world.stream(maxConcurrentLoads: 2);
    world.root.addComponent(streaming);
    await world.mount();

    await world.frame();
    expect(world.started, ['2.0', '4.0']);
    expect(streaming.loadingCount, 2);

    // Nothing more starts while both slots are taken.
    await world.frame();
    expect(world.started, hasLength(2));

    // The next one is chosen by where the viewpoint is when a slot frees up.
    await world.moveTo(9);
    await world.finish('4.0');
    await world.frame();
    expect(world.started, ['2.0', '4.0', '8.0']);
  });

  test('unloads content whose viewpoint left while it loaded', () async {
    final world = _World([0]);
    final streaming = world.stream();
    world.root.addComponent(streaming);
    await world.mount();
    await world.frame();

    await world.moveTo(100);
    expect(streaming.loadingCount, 1);
    await world.finish('0.0');
    await world.frame();
    expect(isSubtreeLoaded(world.cell(0)), isFalse);
    expect(streaming.isSettled, isTrue);
  });

  test('retries a failed load after the delay, or on coming back', () async {
    final world = _World([0]);
    final errors = <Object>[];
    final streaming = world.stream()
      ..retryDelay = 3
      ..onLoadError = (placeholder, error, _) => errors.add(error);
    world.root.addComponent(streaming);
    await world.mount();
    await world.frame();
    await world.fail('0.0');
    expect(errors.single, isStateError);

    await world.frame(1);
    expect(world.started, hasLength(1));
    // A loading screen is not left waiting on it.
    expect(streaming.isSettled, isTrue);
    await world.frame(2.5);
    expect(world.started, hasLength(2));

    await world.fail('0.0');
    await world.moveTo(100);
    await world.moveTo(0);
    expect(world.started, hasLength(3));
  });

  test('a loader that throws at once is reported, not rethrown', () async {
    final world = _World([0]);
    final errors = <Object>[];
    world.root.addComponent(
      SubtreeStreamingComponent(
        loadDistance: 10,
        loader: (_) => throw StateError('bad'),
        viewpoints: () => [StreamingViewpoint(Vector3.zero())],
        onLoadError: (_, error, _) => errors.add(error),
      ),
    );
    await world.mount();
    await world.frame();
    await pumpEventQueue();
    expect(errors.single, isStateError);
  });

  test('content without nodes loads once', () async {
    final world = _World([0])..content = SceneDocument.new;
    final streaming = world.stream();
    world.root.addComponent(streaming);
    await world.mount();
    await world.settle(streaming);
    await world.frame();
    await world.frame();
    expect(world.started, hasLength(1));
    expect(streaming.loadedCount, 1);
  });

  test('measures to the bounds, in world space', () async {
    final world = _World([100]);
    // Both cells' content sits away from the origin they are placed at.
    final streaming = world.stream(
      boundsOf: (_) => Aabb3.minMax(Vector3(-30, -1, -1), Vector3(-10, 1, 1)),
    );
    world.root.addComponent(streaming);
    await world.mount();

    // The box spans x 70 to 90.
    await world.moveTo(59);
    expect(world.started, isEmpty);
    await world.moveTo(61);
    expect(world.started, hasLength(1));
    await world.finish('100.0');
    await world.frame();
    await world.moveTo(104);
    expect(isSubtreeLoaded(world.cell(100)), isTrue);
    await world.moveTo(106);
    expect(isSubtreeLoaded(world.cell(100)), isFalse);

    // Turned half a turn about y and doubled, it spans x 120 to 160.
    world.cell(100).localTransform = Matrix4.compose(
      Vector3(100, 0, 0),
      Quaternion.axisAngle(Vector3(0, 1, 0), 3.14159265),
      Vector3.all(2),
    );
    await world.moveTo(109);
    expect(world.started, hasLength(1));
    await world.moveTo(111);
    expect(world.started, hasLength(2));
  });

  test('streams around every viewpoint', () async {
    final world = _World([0, 50, 100]);
    var eyes = [Vector3.zero(), Vector3(100, 0, 0)];
    final streaming = world.stream()
      ..viewpoints = () => eyes.map(StreamingViewpoint.new);
    world.root.addComponent(streaming);
    await world.mount();
    await world.settle(streaming);
    expect(world.loaded([0, 50, 100]), [0, 100]);

    eyes = [Vector3.zero()];
    await world.frame();
    expect(world.loaded([0, 50, 100]), [0]);

    // No viewpoint is not the same as being far from everything.
    eyes = [];
    await world.frame();
    expect(world.loaded([0, 50, 100]), [0]);
    expect(streaming.isSettled, isFalse);
  });

  test('follows the scene camera, and the one on screen over it', () async {
    final world = _World([0, 100]);
    final streaming = world.stream()..viewpoints = null;
    world.root.addComponent(streaming);
    await world.mount();
    await world.frame();
    expect(world.started, isEmpty);

    world.scene.cameraOverride = PerspectiveCamera(position: Vector3.zero());
    await world.frame();
    expect(world.started, ['0.0']);

    world.scene.recordRenderedViews([
      RenderView(camera: PerspectiveCamera(position: Vector3(100, 0, 0))),
    ]);
    await world.frame();
    expect(world.started, ['0.0', '100.0']);
  });

  test('streams placeholders added later and forgets removed ones', () async {
    final world = _World([0]);
    final streaming = world.stream();
    world.root.addComponent(streaming);
    await world.mount();
    await world.settle(streaming);

    final more = _World([5]).root;
    world.root.add(more);
    await world.frame();
    expect(world.started, ['0.0', '5.0']);
    await world.finish('5.0');
    await world.frame();
    expect(streaming.loadedCount, 2);

    more.detach();
    await world.frame();
    expect(streaming.loadedCount, 1);
    expect(world.scene.lazyPlaceholders, hasLength(1));
  });

  test('streams placeholders inside streamed content', () async {
    final world = _World([0]);
    world.content = () {
      final document = SceneDocument();
      final block = document.createNode(name: 'block', root: true);
      final inner = document.createNode(
        name: 'inner',
        transform: TrsTransform(translation: Vector3(-8, 0, 0)),
      );
      inner.instance = PrefabInstanceSpec(
        source: const AssetRef('inner'),
        load: LoadPolicy.lazy,
      );
      block.children.add(inner.id);
      return document;
    };
    final streaming = world.stream();
    world.root.addComponent(streaming);
    await world.mount();
    await world.frame();
    await world.finish('0.0');
    // What just arrived may hold more to load, so this is not settled yet.
    expect(streaming.isSettled, isFalse);
    world.content = () => SceneDocument()..createNode(name: 'leaf', root: true);
    // One frame shows it, the next finds what is inside.
    await world.frame();
    await world.frame();
    expect(world.started, ['0.0', 'inner']);
    await world.finish('inner');
    await world.frame();
    expect(world.root.getChildByName('leaf'), isNotNull);

    // Both pass the unload distance in the same frame.
    await world.moveTo(100);
    await world.frame();
    expect(streaming.loadedCount, 0);
    expect(world.scene.lazyPlaceholders, hasLength(1));
  });

  test('a streaming component below handles its own subtree', () async {
    final world = _World([20]);
    final outer = world.stream(loadDistance: 10);
    world.root.addComponent(outer);
    final landmarks = Node()..add(_World([30]).root);
    final inner = world.stream(loadDistance: 40);
    landmarks.addComponent(inner);
    world.root.add(landmarks);
    await world.mount();
    await world.frame();
    expect(world.started, ['30.0']);
    expect(inner.loadingCount, 1);
    expect(outer.loadingCount, 0);

    // Without it, the outer one takes over.
    await world.finish('30.0');
    landmarks.removeComponent(inner);
    await world.frame();
    expect(isSubtreeLoaded(landmarks.getChildByName('30.0')!), isFalse);
  });

  test('reports showing and hiding', () async {
    final world = _World([0]);
    final log = <String>[];
    final streaming = world.stream()
      ..onShown = ((placeholder) =>
          log.add('shown ${placeholder.children.length}'))
      ..onHiding = ((placeholder) =>
          log.add('hiding ${placeholder.children.length}'));
    world.root.addComponent(streaming);
    await world.mount();
    await world.settle(streaming);
    await world.moveTo(100);
    expect(log, ['shown 1', 'hiding 1']);
  });

  test('a callback may remove the component', () async {
    final world = _World([0, 1]);
    final streaming = world.stream();
    streaming.onHiding = (_) => world.root.removeComponent(streaming);
    world.root.addComponent(streaming);
    await world.mount();
    await world.settle(streaming);
    await world.moveTo(100);
    expect(streaming.isAttached, isFalse);
    // It stops there: the second placeholder keeps its content.
    expect(world.loaded([0, 1]), [1]);
  });

  test('does nothing while disabled, and picks up again', () async {
    final world = _World([0]);
    final streaming = world.stream()..enabled = false;
    world.root.addComponent(streaming);
    await world.mount();
    await world.frame();
    expect(world.started, isEmpty);
    streaming.enabled = true;
    await world.frame();
    expect(world.started, hasLength(1));
  });

  test('mounting again during a load does not start it twice', () async {
    final world = _World([0]);
    final streaming = world.stream();
    final holder = Node()..add(world.root);
    world.root.addComponent(streaming);
    holder.debugMountInto(world.scene);
    await pumpEventQueue();
    holder.scenePrePass(0.1);
    expect(world.started, hasLength(1));

    holder.remove(world.root);
    holder.add(world.root);
    holder.scenePrePass(0.1);
    expect(world.started, hasLength(1));
    await world.finish('0.0');
    // One frame shows it, the next finds nothing left to do.
    holder.scenePrePass(0.1);
    await pumpEventQueue();
    holder.scenePrePass(0.1);
    expect(streaming.isSettled, isTrue);
    expect(world.cell(0).children, hasLength(1));
  });

  test(
    'wakes an on-demand view when a load ends, and idles in between',
    () async {
      final world = _World([0]);
      var wakes = 0;
      final streaming = world.stream();
      world.root.addComponent(streaming);
      await world.mount();
      await world.frame();
      world.scene.onSceneMutated = () => wakes++;
      expect(world.root.hasActiveWork, isFalse);
      await world.finish('0.0');
      expect(wakes, greaterThan(0));
    },
  );
}
