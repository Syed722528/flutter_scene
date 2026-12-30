// Covers content with bodies and colliders streaming in and out of a live
// Rapier world: it takes part while shown, leaves nothing behind when it
// unloads, and starts over when it loads again.

import 'package:flutter_scene/fscene.dart';
import 'package:flutter_scene/physics.dart';
import 'package:flutter_scene/scene.dart';
import 'package:flutter_scene_rapier/flutter_scene_rapier.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: implementation_imports, depend_on_referenced_packages
import 'package:scene3d/src/render/render_scene.dart';
import 'package:vector_math/vector_math.dart';

const double _step = 1 / 60;

ComponentSpec _box(Vector3 halfExtents) => ComponentSpec(
  'collider',
  properties: {
    'shape': MapValue({
      'kind': const StringValue('box'),
      'halfExtents': Vec3Value(halfExtents),
    }),
  },
);

/// A floor with its top at zero and [crates] boxes above it, side by side.
SceneDocument _cell({int crates = 1}) {
  final document = SceneDocument();
  document.createNode(
    name: 'floor',
    root: true,
    transform: TrsTransform(translation: Vector3(0, -0.5, 0)),
    components: [_box(Vector3(5, 0.5, 5))],
  );
  for (var i = 0; i < crates; i++) {
    document.createNode(
      name: 'crate$i',
      root: true,
      transform: TrsTransform(translation: Vector3(i * 1.5 - 3, 3, 0)),
      components: [
        ComponentSpec(
          'rigidBody',
          properties: {'type': const StringValue('dynamic')},
        ),
        _box(Vector3.all(0.5)),
      ],
    );
  }
  return document;
}

/// Placeholders along x under a Rapier world, streamed around [eye].
class _World {
  _World(
    List<double> positions, {
    SceneDocument? cell,
    double loadDistance = 10,
    double? showDistance,
  }) {
    final prefab = cell ?? _cell();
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
    physics = PhysicsWorld(RapierWorld());
    root.addComponent(physics);
    streaming = SubtreeStreamingComponent(
      loadDistance: loadDistance,
      showDistance: showDistance,
      unloadMargin: 1,
      lookAhead: 0,
      viewpoints: () => [StreamingViewpoint(eye)],
      loader: (request) => prepareSubtree(
        request.placeholder,
        load: (_) async => prefab,
        templates: templates,
        budget: request.budget,
        isCancelled: () => request.isCancelled,
      ),
    );
    root.addComponent(streaming);
  }

  late final Node root;
  late final PhysicsWorld physics;
  late final SubtreeStreamingComponent streaming;
  final PrefabTemplates templates = PrefabTemplates();
  Vector3 eye = Vector3(1000, 0, 0);
  double _accumulator = 0;

  void mount() {
    final stage = Node()..add(root);
    stage.debugMountInto(RenderScene());
    addTearDown(unmount);
  }

  void unmount() => root.parent?.remove(root);

  /// Runs frames the way a scene does, for [seconds] of game time.
  Future<void> run(double seconds) async {
    for (var time = 0.0; time < seconds; time += _step) {
      _accumulator = Scene.advancePhysics(
        world: physics,
        fixedUpdateWalk: root.sceneFixedPass,
        accumulator: _accumulator,
        frameDt: _step,
      );
      root.scenePrePass(_step);
      await pumpEventQueue(times: 5);
    }
  }

  /// Runs frames until [test] holds.
  Future<void> runUntil(bool Function() test) async {
    for (var i = 0; !test(); i++) {
      if (i == 600) fail('Streaming did not get there in 10 s of game time.');
      await run(_step);
    }
  }

  Node? cell(double x) => root.children.firstWhere((node) => node.name == '$x');

  Node? crate(double x, [int index = 0]) =>
      cell(x)!.getChildByName('crate$index');

  /// Every collider within reach of the cell at [x].
  int collidersAt(double x) => physics
      .overlapBox(Vector3(x, 0, 0), Vector3(6, 20, 6), Quaternion.identity())
      .length;
}

void main() {
  setUpAll(FlutterScene.ensureInitialized);

  test('streamed bodies move, and streamed ground holds them', () async {
    final world = _World([0])..mount();
    await world.run(0.1);
    expect(world.collidersAt(0), 0);

    world.eye = Vector3.zero();
    await world.runUntil(() => world.streaming.shownCount == 1);
    await world.run(3);

    expect(world.collidersAt(0), 2);
    // Fell from 3 and rests on the floor with its lower side.
    expect(
      world.crate(0)!.globalTransform.getTranslation().y,
      closeTo(0.5, 0.05),
    );
  });

  test('unloading leaves nothing in the physics world', () async {
    final world = _World([0], cell: _cell(crates: 4))..mount();
    final errors = <Object>[];
    final events = world.physics.collisions.listen((_) {}, onError: errors.add);
    addTearDown(events.cancel);

    for (var round = 0; round < 10; round++) {
      world.eye = Vector3.zero();
      await world.runUntil(() => world.streaming.shownCount == 1);
      // Unloads while the crates are falling, touching down, or at rest.
      await world.run(_step + round * 0.15);
      expect(world.collidersAt(0), 5, reason: 'round $round');

      world.eye = Vector3(1000, 0, 0);
      await world.runUntil(() => world.streaming.shownCount == 0);
      await world.run(_step * 2);
      expect(world.collidersAt(0), 0, reason: 'round $round');
      expect(
        world.physics.raycast(
          Ray.originDirection(Vector3(0, 10, 0), Vector3(0, -1, 0)),
        ),
        isNull,
        reason: 'round $round',
      );
    }
    expect(errors, isEmpty);
  });

  test('content that loads again starts where it began', () async {
    final world = _World([0])..mount();
    world.eye = Vector3.zero();
    await world.runUntil(() => world.streaming.shownCount == 1);
    await world.run(2);
    final first = world.crate(0)!;
    first.getComponent<RigidBody>()!.applyImpulse(Vector3(2000, 0, 0));
    await world.run(0.5);
    expect(first.globalTransform.getTranslation().x, isNot(closeTo(-3, 0.1)));

    world.eye = Vector3(1000, 0, 0);
    await world.runUntil(() => world.streaming.shownCount == 0);
    world.eye = Vector3.zero();
    await world.runUntil(() => world.streaming.shownCount == 1);

    final again = world.crate(0)!;
    expect(again, isNot(same(first)));
    final position = again.globalTransform.getTranslation();
    expect(position.x, closeTo(-3, 0.01));
    expect(position.y, closeTo(3, 0.1));
  });

  test('loaded content stays out of the physics world until shown', () async {
    final world = _World([0], loadDistance: 100, showDistance: 10)..mount();
    world.eye = Vector3(50, 0, 0);
    await world.run(1);
    expect(world.streaming.loadingCount, 0);
    expect(world.streaming.shownCount, 0);
    expect(world.collidersAt(0), 0);

    world.eye = Vector3.zero();
    await world.runUntil(() => world.streaming.shownCount == 1);
    // Queries see what a step has seen.
    await world.run(_step);
    // It did not fall while it was waiting.
    expect(world.crate(0)!.globalTransform.getTranslation().y, closeTo(3, 0.1));
    expect(world.collidersAt(0), 2);
  });

  test('a body of the world itself falls when its ground unloads', () async {
    final world = _World([0], cell: _cell(crates: 0));
    final player = Node(localTransform: Matrix4.translation(Vector3(0, 1, 0)))
      ..addComponent(RigidBody())
      ..addComponent(Collider(shape: BoxShape(halfExtents: Vector3.all(0.5))));
    world.mount();
    world.eye = Vector3.zero();
    await world.runUntil(() => world.streaming.shownCount == 1);
    world.root.add(player);
    // Long enough for the body to go to sleep.
    await world.run(5);
    expect(player.globalTransform.getTranslation().y, closeTo(0.5, 0.05));

    world.eye = Vector3(1000, 0, 0);
    await world.runUntil(() => world.streaming.shownCount == 0);
    await world.run(1);
    expect(player.globalTransform.getTranslation().y, lessThan(-1));
  });

  test('neighbors stream independently', () async {
    final world = _World([0, 30, 60])..mount();
    for (final (eye, shown) in [
      (0.0, [2, 0, 0]),
      (30.0, [0, 2, 0]),
      (60.0, [0, 0, 2]),
      (30.0, [0, 2, 0]),
    ]) {
      world.eye = Vector3(eye, 0, 0);
      await world.run(1);
      expect([
        for (final x in [0.0, 30.0, 60.0]) world.collidersAt(x),
      ], shown);
    }
  });

  test('the world can go away while content is shown', () async {
    final world = _World([0], cell: _cell(crates: 4))..mount();
    world.eye = Vector3.zero();
    await world.runUntil(() => world.streaming.shownCount == 1);
    await world.run(0.2);
    world.unmount();
    await pumpEventQueue();
    expect(world.streaming.isMounted, isFalse);
    expect(world.streaming.shownCount, 0);
  });
}
