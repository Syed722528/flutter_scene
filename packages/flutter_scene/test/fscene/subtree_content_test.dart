// Covers attaching and detaching streamed content over several frames: what
// mounts when, that it shows and hides at once, and that changes part way
// through leave it whole. Time is a counter that mounting advances.

// ignore_for_file: implementation_imports

import 'dart:async';

import 'package:flutter_scene/physics.dart';
import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scene/scene.dart' show AssetRef, LoadPolicy, PrefabInstanceSpec;
import 'package:scene3d/src/fscene/realize/lazy_subtree.dart';
import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene3d/src/fscene/stream/subtree_content.dart';
import 'package:scene3d/src/render/render_scene.dart';
import 'package:vector_math/vector_math.dart';

int _micros = 0;

/// Takes a millisecond to mount and to unmount, and logs both.
class _Part extends Component {
  _Part(this.log, {this.onMounted, this.throws = false});

  final List<String> log;
  final void Function(Node node)? onMounted;
  final bool throws;
  int updates = 0;

  @override
  void onMount() {
    _micros += 1000;
    log.add('+${node.name}');
    onMounted?.call(node);
    if (throws) throw StateError(node.name);
  }

  @override
  void onUnmount() {
    _micros += 1000;
    log.add('-${node.name}');
    if (throws) throw StateError(node.name);
  }

  @override
  void update(double deltaSeconds) => updates++;
}

/// Something that acts on its surroundings as a moving body does.
class _Body extends _Part {
  _Body(super.log);

  @override
  bool get mountsTogether => true;
}

void main() {
  late RenderScene scene;
  late Node world;
  late Node placeholder;
  late StreamingBudget budget;
  late List<String> log;

  setUp(() {
    _micros = 0;
    log = [];
    scene = RenderScene();
    placeholder = Node(name: 'placeholder');
    world = Node(name: 'world')
      ..add(placeholder)
      ..debugMountInto(scene);
    budget = StreamingBudget.withClock(() => _micros);
  });

  Node part(String name, [List<Node> children = const []]) => Node(name: name)
    ..addComponent(_Part(log))
    ..addAll(children);

  Mesh mesh() => Mesh(
    UnskinnedGeometry()..setLocalBounds(
      Aabb3.minMax(Vector3.all(-1), Vector3.all(1)),
      Sphere.centerRadius(Vector3.zero(), 2),
    ),
    UnlitMaterial(),
  );

  /// One root 'r' over 'a' to 'j', each with a child.
  List<Node> tree() => [
    part('r', [
      for (final name in 'abcdefghij'.split('')) part(name, [part('$name!')]),
    ]),
  ];

  List<String> namesUnder(Node node) => [
    for (final child in node.children) ...[child.name, ...namesUnder(child)],
  ];

  Iterable<Node> nodesUnder(Node node) sync* {
    for (final child in node.children) {
      yield child;
      yield* nodesUnder(child);
    }
  }

  void frame() {
    budget.beginFrame();
    world.scenePrePass(0.1);
  }

  Future<int> settle(bool Function() isDone) async {
    for (var frames = 0; frames < 100; frames++) {
      await pumpEventQueue();
      if (isDone()) return frames;
      frame();
    }
    fail('never finishes');
  }

  Future<void> attach(List<Node> nodes, {StreamingBudget? within}) async {
    var isDone = false;
    unawaited(
      attachSubtree(
        placeholder,
        SubtreeContent(nodes),
        budget: within ?? budget,
      ).whenComplete(() => isDone = true),
    );
    await settle(() => isDone);
  }

  group('attachSubtree', () {
    test('mounts over frames in the order of mounting at once', () async {
      placeholder.addAll(tree());
      final atOnce = List.of(log);
      placeholder.removeAll();
      final offAtOnce = log.sublist(atOnce.length);
      log.clear();

      budget.beginFrame();
      var isDone = false;
      final nodes = tree();
      final attached =
          attachSubtree(
            placeholder,
            SubtreeContent(nodes),
            budget: budget,
          ).then((value) {
            isDone = true;
            return value;
          });
      expect(log, hasLength(4));
      expect(await settle(() => isDone), greaterThanOrEqualTo(5));
      expect(await attached, isTrue);
      expect(log, atOnce);

      log.clear();
      budget.beginFrame();
      final detached = detachSubtree(placeholder, budget: budget);
      isDone = false;
      unawaited(detached.then((_) => isDone = true));
      expect(log, hasLength(4));
      expect(await settle(() => isDone), greaterThanOrEqualTo(5));
      expect((await detached).nodes, nodes);
      expect(log, offAtOnce);
    });

    test('the whole content is in place when a component mounts', () async {
      final seen = <String?>[];
      final last = Node(name: 'last');
      final first = Node(name: 'first')
        ..addComponent(
          _Part(
            log,
            onMounted: (node) =>
                seen.add(node.parent!.getChildByName('last')?.name),
          ),
        );
      await attach([first, last]);
      expect(seen, ['last']);
    });

    test('shows, and updates, all at once', () async {
      final nodes = [for (var i = 0; i < 10; i++) part('$i')..mesh = mesh()];
      nodes[3].visible = false;
      budget.beginFrame();
      var isDone = false;
      unawaited(
        attachSubtree(
          placeholder,
          SubtreeContent(nodes),
          budget: budget,
        ).then((_) => isDone = true),
      );
      int shown() => scene.items.where((item) => item.visible).length;
      while (true) {
        world.scenePrePass(0.1);
        world.syncRenderItems();
        await pumpEventQueue();
        if (isDone) break;
        expect(shown(), 0);
        expect(nodes.every((node) => !node.visible), isTrue);
        expect(nodes.first.getComponent<_Part>()!.updates, 0);
        budget.beginFrame();
      }
      // In the frame that finished it.
      expect(shown(), 9);
      expect(
        [for (final node in nodes) node.visible],
        [for (var i = 0; i < 10; i++) i != 3],
      );
      expect(nodes.first.getComponent<_Part>()!.updates, greaterThan(0));
    });

    test('changes the scene structure once', () async {
      budget.beginFrame();
      final before = scene.structureRevision;
      await attach([for (var i = 0; i < 20; i++) part('$i')..mesh = mesh()]);
      expect(scene.items, hasLength(20));
      expect(scene.structureRevision, before + 1);

      var isDone = false;
      unawaited(
        detachSubtree(placeholder, budget: budget).then((_) => isDone = true),
      );
      expect(scene.items.where((item) => item.visible), isEmpty);
      await settle(() => isDone);
      expect(scene.items, isEmpty);
      expect(scene.structureRevision, before + 2);
    });

    test('an item something else adds meanwhile counts right away', () async {
      final other = Node(name: 'other', mesh: mesh());
      final before = scene.structureRevision;
      budget.beginFrame();
      unawaited(
        attachSubtree(
          placeholder,
          SubtreeContent([
            Node(name: 'adder')
              ..addComponent(_Part(log, onMounted: (_) => world.add(other))),
            ...tree(),
          ]),
          budget: budget,
        ),
      );
      expect(log, hasLength(4));
      expect(scene.structureRevision, before + 1);
    });

    test('moving bodies mount last, together, and leave first', () async {
      Node body(String name) => Node(name: name)..addComponent(_Body(log));
      final nodes = [
        part('floor', [
          body('crate 1')..add(part('lid')),
          for (var i = 0; i < 6; i++) part('$i'),
          for (var i = 2; i <= 6; i++) body('crate $i'),
        ]),
      ];
      budget.beginFrame();
      unawaited(
        attachSubtree(placeholder, SubtreeContent(nodes), budget: budget),
      );
      Iterable<String> crates() => log.where((name) => name.contains('crate'));
      while (crates().isEmpty) {
        await pumpEventQueue();
        budget.beginFrame();
      }
      expect(crates(), [for (var i = 1; i <= 6; i++) '+crate $i']);
      expect(log.last, '+crate 6');

      await pumpEventQueue();
      log.clear();
      budget.beginFrame();
      unawaited(detachSubtree(placeholder, budget: budget));
      expect(log.take(6), [for (var i = 1; i <= 6; i++) '-crate $i']);
    });

    test('only what moves or joins counts as a moving body', () {
      expect(RigidBody().mountsTogether, isTrue);
      expect(RigidBody(type: BodyType.kinematic).mountsTogether, isTrue);
      expect(RigidBody(type: BodyType.fixed).mountsTogether, isFalse);
      expect(FixedJoint().mountsTogether, isTrue);
    });

    test('placeholders inside register once it shows', () async {
      Node lazy(String name) => tagLazyInstance(
        Node(name: name),
        PrefabInstanceSpec(source: const AssetRef('p'), load: LoadPolicy.lazy),
      );
      final first = lazy('first');
      final last = lazy('last');
      budget.beginFrame();
      var isDone = false;
      unawaited(
        attachSubtree(
          placeholder,
          SubtreeContent([first, ...tree(), last]),
          budget: budget,
        ).then((_) => isDone = true),
      );
      while (last.internalRenderScene == null) {
        await pumpEventQueue();
        expect(scene.lazyPlaceholders, isEmpty);
        frame();
      }
      await settle(() => isDone);
      expect(scene.lazyPlaceholders, [first, last]);

      unawaited(detachSubtree(placeholder, budget: budget));
      expect(scene.lazyPlaceholders, isEmpty);
    });

    test('refuses a placeholder with content', () async {
      await attach([part('a')]);
      final other = part('b');
      expect(
        await attachSubtree(
          placeholder,
          SubtreeContent([other]),
          budget: budget,
        ),
        isFalse,
      );
      expect(other.parent, isNull);
    });

    test('outside a scene there is nothing to spread', () async {
      final loose = Node();
      final attached = attachSubtree(
        loose,
        SubtreeContent(tree()),
        budget: budget,
      );
      expect(namesUnder(loose), hasLength(21));
      expect(loose.children.single.visible, isTrue);
      expect(await attached, isTrue);
      expect(log, isEmpty);
    });
  });

  group('part way through attaching', () {
    late List<Node> nodes;
    late bool isDone;

    // Leaves 'r', 'a', 'a!' and 'b' mounted.
    setUp(() {
      nodes = tree();
      isDone = false;
      budget.beginFrame();
      unawaited(
        attachSubtree(
          placeholder,
          SubtreeContent(nodes),
          budget: budget,
        ).then((_) => isDone = true),
      );
      expect(log, ['+r', '+a', '+a!', '+b']);
    });

    void expectWhole({required bool isMounted}) {
      expect(namesUnder(placeholder), hasLength(21));
      expect(nodes.single.visible, isTrue);
      for (final node in nodesUnder(placeholder)) {
        expect(node.internalRenderScene, isMounted ? same(scene) : isNull);
        expect(node.getComponent<_Part>()!.isMounted, isMounted);
      }
    }

    test('the placeholder leaves the scene', () async {
      world.remove(placeholder);
      expect(log.where((name) => name.startsWith('-')), hasLength(4));
      expect(await settle(() => isDone), lessThanOrEqualTo(1));
      expectWhole(isMounted: false);

      world.add(placeholder);
      expectWhole(isMounted: true);
    });

    test('the placeholder leaves and comes back', () async {
      world.remove(placeholder);
      world.add(placeholder);
      await settle(() => isDone);
      expectWhole(isMounted: true);
      expect(log.where((name) => name == '+j'), hasLength(1));
    });

    test('the frames stop', () async {
      budget.release();
      await pumpEventQueue();
      expect(isDone, isTrue);
      expectWhole(isMounted: true);
    });

    test('the app takes the content out', () async {
      final taken = detachSubtreeNow(placeholder);
      expect(taken.nodes, nodes);
      expect(nodes.single.visible, isTrue);
      await settle(() => isDone);
      expect(placeholder.children, isEmpty);
      expect(log.where((name) => name.startsWith('+')), hasLength(4));
      expect(log.where((name) => name.startsWith('-')), hasLength(4));
      for (final node in nodesUnder(nodes.single)) {
        expect(node.internalRenderScene, isNull);
      }
    });

    test('it is detached again within the budget', () async {
      var isDetached = false;
      unawaited(
        detachSubtree(placeholder, budget: budget).then((content) {
          expect(content.nodes, nodes);
          isDetached = true;
        }),
      );
      await settle(() => isDone && isDetached);
      expect(log.where((name) => name.startsWith('+')), hasLength(4));
      for (final node in nodesUnder(nodes.single)) {
        expect(node.internalRenderScene, isNull);
        expect(node.getComponent<_Part>()!.isMounted, isFalse);
      }

      log.clear();
      isDone = false;
      await attach(nodes);
      expectWhole(isMounted: true);
      expect(log, hasLength(21));
    });

    test('other content takes its place', () async {
      detachSubtreeNow(placeholder);
      await attach([
        part('x', [part('y')]),
      ]);
      await settle(() => isDone);
      expect(namesUnder(placeholder), ['x', 'y']);
      for (final node in nodesUnder(placeholder)) {
        expect(node.getComponent<_Part>()!.isMounted, isTrue);
        expect(node.visible, isTrue);
      }
    });

    test('nodes are added, removed, and moved', () async {
      final root = nodes.single;
      Node child(String name) =>
          root.children.singleWhere((node) => node.name == name);
      // Removing one before the place it has got to shifts the rest.
      root.remove(child('a'));
      final removed = child('e');
      root.remove(removed);
      final moved = child('d');
      root.remove(moved);
      child('b').add(moved);
      child('h').add(part('new'));
      root.children.insert(0, root.children.removeLast());

      await settle(() => isDone);
      expect(namesUnder(placeholder), hasLength(18));
      for (final node in nodesUnder(placeholder)) {
        expect(
          node.getComponent<_Part>()!.isMounted,
          isTrue,
          reason: node.name,
        );
        expect(log.where((name) => name == '+${node.name}'), hasLength(1));
      }
      expect(removed.internalRenderScene, isNull);
      expect(removed.getComponent<_Part>()!.isMounted, isFalse);
    });

    test('the app sets visible', () async {
      nodes.single.visible = false;
      await settle(() => isDone);
      expect(nodes.single.visible, isFalse);
    });
  });

  group('part way through detaching', () {
    test('the content is gone from the placeholder and the scene', () async {
      await attach(tree());
      budget.beginFrame();
      unawaited(detachSubtree(placeholder, budget: budget));
      expect(placeholder.children, isEmpty);

      // New content does not have to wait for the old.
      final next = [part('x')];
      await attach(next);
      expect(placeholder.children, next);
    });

    test('the app puts a root to use elsewhere', () async {
      final nodes = tree();
      await attach(nodes);
      budget.beginFrame();
      var isDone = false;
      unawaited(
        detachSubtree(placeholder, budget: budget).then((_) => isDone = true),
      );
      world.add(nodes.single);
      await settle(() => isDone);
      expect(nodes.single.visible, isTrue);
      for (final node in nodesUnder(world)) {
        if (node == placeholder) continue;
        expect(node.getComponent<_Part>()!.isMounted, isTrue);
      }
    });
  });

  test('a component that throws does not stop the rest', () async {
    final bad = Node(name: 'bad')..addComponent(_Part(log, throws: true));
    final nodes = [bad, part('good')..mesh = mesh()];
    await expectLater(
      attachSubtree(placeholder, SubtreeContent(nodes), budget: budget),
      throwsStateError,
    );
    expect(log, ['+bad', '+good']);
    expect(nodes.last.visible, isTrue);

    await expectLater(
      detachSubtree(placeholder, budget: budget),
      throwsStateError,
    );
    expect(log, ['+bad', '+good', '-bad', '-good']);
    expect(scene.items, isEmpty);
    expect(nodes.last.visible, isTrue);
  });
}
