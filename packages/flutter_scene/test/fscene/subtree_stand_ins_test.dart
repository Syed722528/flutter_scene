// Covers the stand-ins drawn for unloaded placeholders. Uses stub geometry and
// a bare RenderScene, so nothing touches the GPU: what is checked is the render
// items a frame would draw.

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_scene/fscene.dart';
import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scene3d/src/fscene/realize/lazy_subtree.dart';
import 'package:scene3d/src/fscene/stream/stand_in_clusters.dart';
import 'package:scene3d/src/fscene/stream/streaming_focus.dart';
import 'package:scene3d/src/render/render_scene.dart';
import 'package:scene_core/src/gpu/gpu.dart' as gpu;
import 'package:vector_math/vector_math.dart';

/// Geometry that keeps vertices for reading and never draws.
class _StubGeometry extends Geometry {
  _StubGeometry(
    List<double> positions, {
    List<double>? uvs,
    List<double>? colors,
  }) {
    setRaycastAttributes(
      positions: Float32List.fromList(positions),
      texCoords: uvs == null ? null : Float32List.fromList(uvs),
      colors: colors == null ? null : Float32List.fromList(colors),
    );
    setVertexStreams(const [], positions.length ~/ 3);
    final box = Aabb3.minMax(
      Vector3(positions[0], positions[1], positions[2]),
      Vector3(positions[0], positions[1], positions[2]),
    );
    for (var i = 3; i < positions.length; i += 3) {
      box.hullPoint(Vector3(positions[i], positions[i + 1], positions[i + 2]));
    }
    setLocalBounds(box, Sphere.centerRadius(box.center, 1));
  }

  @override
  void bind(
    gpu.RenderPass pass,
    TransientWriter transientsBuffer,
    Matrix4 modelTransform,
    Matrix4 cameraTransform,
    Vector3 cameraPosition, {
    gpu.Shader? shaderOverride,
    double depthBias = 0.0,
  }) => throw UnsupportedError('Stub geometry is not renderable');
}

class _StubMaterial extends Material {
  @override
  void bind(
    gpu.RenderPass pass,
    TransientWriter transientsBuffer,
    Lighting lighting,
  ) => throw UnsupportedError('Stub material is not renderable');
}

/// The triangles of a box, each side cut into [cuts] by [cuts] squares, with
/// front faces outside.
List<double> _box(Vector3 min, Vector3 max, {int cuts = 1}) {
  final out = <double>[];
  for (var axis = 0; axis < 3; axis++) {
    final u = (axis + 1) % 3, v = (axis + 2) % 3;
    for (final side in [0, 1]) {
      for (var i = 0; i < cuts; i++) {
        for (var j = 0; j < cuts; j++) {
          Vector3 at(int du, int dv) {
            final p = Vector3.zero();
            p[axis] = side == 0 ? min[axis] : max[axis];
            p[u] = min[u] + (max[u] - min[u]) * (i + du) / cuts;
            p[v] = min[v] + (max[v] - min[v]) * (j + dv) / cuts;
            return p;
          }

          final corners = [at(0, 0), at(1, 0), at(1, 1), at(0, 1)];
          final order = side == 1 ? [0, 1, 2, 0, 2, 3] : [0, 2, 1, 0, 3, 2];
          for (final c in order) {
            out.addAll(corners[c].storage);
          }
        }
      }
    }
  }
  return out;
}

Mesh _mesh() =>
    Mesh(_StubGeometry(_box(Vector3.all(-1), Vector3.all(1))), _StubMaterial());

/// A budget that is always used up, so only the guaranteed work is done.
class _SpentBudget extends StreamingBudget {
  @override
  bool get isSpent => true;
}

/// A mounted host with placeholders, driven like the streaming component does.
class _World {
  _World(int count, {Vector3 Function(int index)? at}) {
    root.add(host);
    for (var i = 0; i < count; i++) {
      add(at?.call(i) ?? Vector3(i * 10.0, 0, 0));
    }
    root.debugMountInto(scene);
  }

  final RenderScene scene = RenderScene();
  final Node root = Node(name: 'root');
  final Node host = Node(name: 'host');
  final List<Node> placeholders = [];
  final Set<Node> shown = {};
  final StreamingFocus focus = StreamingFocus()
    ..update([StreamingViewpoint(Vector3.zero())], 0);

  Node add(Vector3 position, {Node? under}) {
    final placeholder = tagLazyInstance(
      Node(
        name: 'p${placeholders.length}',
        localTransform: Matrix4.translation(position),
      ),
      PrefabInstanceSpec(
        source: const AssetRef('house'),
        load: LoadPolicy.lazy,
      ),
    );
    placeholders.add(placeholder);
    (under ?? host).add(placeholder);
    return placeholder;
  }

  void collect(SubtreeStandIns standIns) =>
      standIns.setPlaceholders(placeholders, shown.contains);

  /// Makes all of them at once unless [budget] says otherwise.
  void start(SubtreeStandIns standIns, {StreamingBudget? budget}) {
    standIns.mount(
      host,
      budget:
          budget ?? StreamingBudget(timePerFrame: const Duration(minutes: 1)),
    );
    collect(standIns);
    standIns.update(focus);
  }

  void setShown(SubtreeStandIns standIns, Node placeholder, bool value) {
    value ? shown.add(placeholder) : shown.remove(placeholder);
    standIns.setContentShown(placeholder, value);
  }

  /// Where stand-ins are drawn in the world, sorted by x.
  List<Vector3> get drawn => [
    for (final item in scene.items)
      if (item.visible)
        for (final transform in item.instanceTransforms!)
          (item.worldTransform * transform as Matrix4).getTranslation(),
  ]..sort((a, b) => a.x.compareTo(b.x));

  List<double> get drawnX => [for (final p in drawn) p.x];
}

void main() {
  group('SubtreeStandIns', () {
    test('stands in for what is not shown', () {
      final world = _World(4);
      world.shown.add(world.placeholders[1]);
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns);
      expect(world.drawnX, [0, 20, 30]);

      world.setShown(standIns, world.placeholders[1], false);
      world.setShown(standIns, world.placeholders[3], true);
      standIns.update(world.focus);
      expect(world.drawnX, [0, 10, 20]);
    });

    test('draws one item for each mesh, however many copies', () {
      final world = _World(60);
      final meshes = [_mesh(), _mesh()];
      final standIns = SubtreeStandIns(
        meshFor: (p) => meshes[world.placeholders.indexOf(p) % 2],
      );
      world.start(standIns);
      expect(world.scene.items, hasLength(2));
      expect(world.drawn, hasLength(60));
    });

    test('leaves out placeholders without a mesh, or whose mesh throws', () {
      final world = _World(3);
      final mesh = _mesh();
      final standIns = SubtreeStandIns(
        meshFor: (p) => switch (p.name) {
          'p0' => null,
          'p1' => throw StateError('no such prefab'),
          _ => mesh,
        },
      );
      world.start(standIns);
      expect(world.drawnX, [20]);
    });

    test('a changed stand-in touches one small group', () {
      final world = _World(
        1000,
        at: (i) => Vector3(i % 40 * 10.0, 0, i ~/ 40 * 10.0),
      );
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns);
      expect(world.drawn, hasLength(1000));
      for (final item in world.scene.items) {
        expect(
          item.instanceTransforms!.length,
          lessThanOrEqualTo(StandInClusters.clusterCapacity),
        );
      }
      // Well filled, not one group for each copy.
      expect(standIns.clusterCount, lessThan(40));

      final before = {
        for (final item in world.scene.items) item: item.instanceRevision,
      };
      world.setShown(standIns, world.placeholders[500], true);
      standIns.update(world.focus);
      final changed = before.keys.where(
        (item) => item.instanceRevision != before[item],
      );
      expect(changed, hasLength(1));

      // Nothing at all happens in a frame without changes.
      final settled = [
        for (final item in world.scene.items) item.instanceRevision,
      ];
      standIns.update(world.focus);
      expect([
        for (final item in world.scene.items) item.instanceRevision,
      ], settled);
    });

    test('groups are apart in space and bounded', () {
      final world = _World(
        400,
        at: (i) => Vector3(i % 20 * 10.0, 0, i ~/ 20 * 10.0),
      );
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns);
      var area = 0.0;
      for (final item in world.scene.items) {
        final size = item.worldBounds!.max - item.worldBounds!.min;
        area += size.x * size.z;
        // Blocks and not strips across the world.
        expect(math.max(size.x, size.z), lessThan(120));
      }
      // Overlapping groups would add up to many times the world.
      expect(area, lessThan(192 * 192 * 1.1));
    });

    test('follows a placeholder that moves, also between groups', () {
      final world = _World(200);
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns);

      world.placeholders[0].position = Vector3(1995, 3, 0);
      standIns.update(world.focus);
      expect(world.drawnX.first, 10);
      expect(world.drawn.last, Vector3(1995, 3, 0));
      expect(world.drawn, hasLength(200));
      for (final item in world.scene.items) {
        expect(
          item.worldBounds!.max.x - item.worldBounds!.min.x,
          lessThan(1000),
        );
      }
    });

    test('follows the host, with rotation, scale, and a mirror', () {
      final world = _World(3);
      final between = Node(
        localTransform: Matrix4.rotationY(0.5)
          ..scaleByVector3(Vector3(-2, 1, 1)),
      );
      world.host.add(between);
      final nested = world.add(Vector3(1, 2, 3), under: between);
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns);

      void expectAligned() {
        final item = world.scene.items.single;
        for (final placeholder in world.placeholders) {
          final match = item.instanceTransforms!.where((transform) {
            final world = item.worldTransform.multiplied(transform);
            final wanted = placeholder.globalTransform;
            return List.generate(
              16,
              (i) => (world[i] - wanted[i]).abs() < 1e-4,
            ).every((isEqual) => isEqual);
          });
          expect(match, hasLength(1), reason: placeholder.name);
        }
        // Only the mirrored one winds the other way.
        expect(
          item.instanceWorldWindingFlipped!.where((flipped) => flipped != 0),
          hasLength(world.placeholders.where((p) => p.windingFlipped).length),
        );
      }

      expect(nested.windingFlipped, isTrue);
      expectAligned();
      world.host.localTransform = Matrix4.translation(Vector3(100, 5, 0))
        ..rotateZ(1);
      standIns.update(world.focus);
      expectAligned();
    });

    test('is hidden with its placeholder and with the host', () {
      final world = _World(3);
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns);

      world.placeholders[1].visible = false;
      standIns.update(world.focus);
      expect(world.drawnX, [0, 20]);
      world.root.visible = false;
      standIns.update(world.focus);
      expect(world.drawn, isEmpty);
      world.root.visible = true;
      world.placeholders[1].visible = true;
      standIns.update(world.focus);
      expect(world.drawnX, [0, 10, 20]);
    });

    test('a placeholder in content that is not visible yet waits', () {
      final world = _World(1);
      final content = Node(name: 'content')..visible = false;
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns);

      world.placeholders.single.add(content);
      final inner = world.add(Vector3(0, 7, 0), under: content);
      world.collect(standIns);
      standIns.update(world.focus);
      expect(world.drawn, [Vector3.zero()]);

      content.visible = true;
      world.setShown(standIns, world.placeholders.first, true);
      standIns.update(world.focus);
      expect(world.drawn, [Vector3(0, 7, 0)]);

      // The outer one unloads and takes the inner one along.
      world.placeholders.first.remove(content);
      world.placeholders.remove(inner);
      world.setShown(standIns, world.placeholders.first, false);
      world.collect(standIns);
      standIns.update(world.focus);
      expect(world.drawn, [Vector3.zero()]);
    });

    test('adding and removing placeholders asks only about new ones', () {
      final world = _World(5);
      final mesh = _mesh();
      final asked = <String>[];
      final standIns = SubtreeStandIns(
        meshFor: (p) {
          asked.add(p.name);
          return mesh;
        },
      );
      world.start(standIns);
      asked.clear();

      final removed = world.placeholders.removeAt(2);
      world.host.remove(removed);
      world.add(Vector3(70, 0, 0));
      world.collect(standIns);
      standIns.update(world.focus);
      expect(world.drawnX, [0, 10, 30, 40, 70]);
      expect(asked, hasLength(1));
    });

    test('groups that empty out are given up', () {
      final world = _World(1000);
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns);
      expect(standIns.clusterCount, greaterThan(10));

      for (final placeholder in world.placeholders.skip(5)) {
        world.setShown(standIns, placeholder, true);
      }
      standIns.update(world.focus);
      expect(world.drawnX, [0, 10, 20, 30, 40]);
      expect(standIns.clusterCount, 1);
      world.placeholders.take(5).forEach((p) {
        world.setShown(standIns, p, true);
      });
      standIns.update(world.focus);
      expect(world.scene.items, isEmpty);
    });

    test('copies at one point do not split without end', () {
      final world = _World(300, at: (_) => Vector3(1, 2, 3));
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns);
      expect(world.drawn, hasLength(300));
      expect(standIns.clusterCount, 1);
    });

    test('a mesh that becomes available later', () {
      final world = _World(3);
      Mesh? mesh;
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns);
      expect(world.scene.items, isEmpty);

      mesh = _mesh();
      standIns.update(world.focus);
      expect(world.scene.items, isEmpty);
      standIns.refresh();
      standIns.update(world.focus);
      expect(world.drawnX, [0, 10, 20]);

      // Another one takes its place.
      final better = _mesh();
      mesh = better;
      standIns.refresh();
      standIns.update(world.focus);
      expect(world.drawnX, [0, 10, 20]);
      expect(
        world.scene.items.single.geometry,
        same(better.primitives.single.geometry),
      );
    });

    test('what follows in the frame does not count as making them', () {
      var now = 0;
      final budget = StreamingBudget.withClock(() => now)..beginFrame();
      final world = _World(200);
      final mesh = _mesh();
      world.start(SubtreeStandIns(meshFor: (_) => mesh), budget: budget);
      // Drawing, in the same event.
      now += 10000;
      budget.stopClock();
      expect(budget.isSpent, isFalse);
    });

    test(
      'making many is spread over frames, and asks for each frame',
      () async {
        final world = _World(1000);
        var requests = 0;
        world.scene.onSceneMutated = () => requests++;
        final mesh = _mesh();
        final standIns = SubtreeStandIns(meshFor: (_) => mesh);
        world.start(standIns, budget: _SpentBudget());
        expect(world.drawn.length, inInclusiveRange(1, 300));

        var frames = 1;
        while (world.drawn.length < 1000) {
          requests = 0;
          await pumpEventQueue();
          expect(requests, greaterThan(0), reason: 'frame $frames');
          standIns.update(world.focus);
          frames++;
        }
        expect(frames, lessThan(20));

        // Then the scene is left to sleep.
        await pumpEventQueue();
        requests = 0;
        standIns.update(world.focus);
        await pumpEventQueue();
        expect(requests, 0);
      },
    );

    test('a swap is not held up by the ones still to be made', () {
      final world = _World(1000);
      world.shown.add(world.placeholders.last);
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns, budget: _SpentBudget());
      expect(world.drawnX, isNot(contains(9990)));

      world.setShown(standIns, world.placeholders.last, false);
      standIns.update(world.focus);
      expect(world.drawnX, contains(9990));
    });

    test('a swap asks for a frame', () {
      // Two, as giving up a whole group asks for one anyway.
      final world = _World(2);
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      world.start(standIns);
      var requests = 0;
      world.scene.onSceneMutated = () => requests++;
      world.setShown(standIns, world.placeholders.first, true);
      expect(requests, greaterThan(0));
    });

    test('draws nothing beyond the distance', () {
      final world = _World(1000);
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh, maxDistance: 500);
      world.start(standIns);
      expect(world.drawnX, containsAll([0.0, 250.0, 500.0]));
      expect(world.drawnX.last, lessThan(1500));

      world.focus.update([StreamingViewpoint(Vector3(9990, 0, 0))], 0);
      standIns.update(world.focus);
      expect(world.drawnX, containsAll([9990.0, 9500.0]));
      expect(world.drawnX.first, greaterThan(8500));

      // Without a viewpoint nothing changes.
      final before = world.drawn.length;
      world.focus.update(const [], 0);
      standIns.update(world.focus);
      expect(world.drawn, hasLength(before));

      standIns.maxDistance = null;
      standIns.update(world.focus);
      expect(world.drawn, hasLength(1000));
    });

    test('casts no shadow unless asked to', () {
      for (final castShadows in [false, true]) {
        final world = _World(1);
        final mesh = _mesh();
        world.start(
          SubtreeStandIns(meshFor: (_) => mesh, castShadows: castShadows),
        );
        expect(world.scene.items.single.castsShadows, castShadows);
      }
    });

    test('a swap marks cached shadows stale', () {
      final world = _World(2);
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh, castShadows: true);
      world.start(standIns);
      final before = world.scene.staticShadowRevision;
      standIns.update(world.focus);
      expect(world.scene.staticShadowRevision, before);
      world.setShown(standIns, world.placeholders.first, true);
      standIns.update(world.focus);
      expect(world.scene.staticShadowRevision, greaterThan(before));
    });

    test('mounting again and again leaves nothing behind', () {
      final world = _World(100);
      final mesh = _mesh();
      final standIns = SubtreeStandIns(meshFor: (_) => mesh);
      for (var i = 0; i < 3; i++) {
        world.start(standIns);
        expect(world.drawn, hasLength(100));
        expect(world.host.children, world.placeholders);
        standIns.unmount();
        expect(world.scene.items, isEmpty);
        expect(standIns.clusterCount, 0);
        // Late calls from work that was still running.
        standIns
          ..setContentShown(world.placeholders.first, true)
          ..refresh()
          ..update(world.focus);
        expect(world.scene.items, isEmpty);
      }
    });

    test('is not part of the serialized scene', () {
      final world = _World(3);
      final before = serializeScene(world.root).nodes.length;
      final mesh = _mesh();
      world.start(SubtreeStandIns(meshFor: (_) => mesh));
      expect(world.scene.items, isNotEmpty);
      expect(serializeScene(world.root).nodes.length, before);
    });

    test('swaps with the content in the same frame when streaming', () async {
      final world = _World(3);
      final mesh = _mesh();
      var eye = Vector3.zero();
      world.host.addComponent(
        SubtreeStreamingComponent(
          loadDistance: 5,
          standIns: SubtreeStandIns(meshFor: (_) => mesh),
          // No time passes, so content attaches in one go however busy the
          // machine is.
          budget: StreamingBudget.withClock(() => 0),
          viewpoints: () => [StreamingViewpoint(eye)],
          loader: (request) async => SubtreeContent([Node(name: 'content')]),
        ),
      );
      await pumpEventQueue();
      for (final x in [0.0, 10.0, 20.0, 0.0]) {
        eye = Vector3(x, 0, 0);
        for (var frame = 0; frame < 6; frame++) {
          world.root.scenePrePass(0.1);
          expect(world.drawnX, [
            for (final placeholder in world.placeholders)
              if (!isSubtreeLoaded(placeholder)) placeholder.position.x,
          ], reason: 'at $x, frame $frame');
          await pumpEventQueue();
        }
        expect(world.drawnX, isNot(contains(x)));
      }
    });

    test('10,000 of them take few groups and little memory', () {
      for (final count in [1600, 10000]) {
        final side = math.sqrt(count).ceil();
        final world = _World(
          count,
          at: (i) => Vector3(i % side * 20.0, 0, i ~/ side * 20.0),
        );
        final meshes = [for (var i = 0; i < 8; i++) _mesh()];
        final index = {
          for (final (i, p) in world.placeholders.indexed) p: i * 7919 % 8,
        };
        final standIns = SubtreeStandIns(meshFor: (p) => meshes[index[p]!]);
        world.start(standIns);
        expect(world.drawn, hasLength(count));
        expect(standIns.clusterCount, lessThan(count / 20));
        final bytes = world.scene.items.fold(
          0,
          (sum, item) => sum + item.instanceWorldData!.lengthInBytes,
        );
        expect(bytes, count * 80);
      }
    });
  });
}
