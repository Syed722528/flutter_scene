// Covers what placeholders streaming the same prefab share: reads, builds, and
// GPU uploads, counted through a GPU backend that only keeps count.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_scene/physics.dart' show Collider, ConvexHullShape;
import 'package:flutter_test/flutter_test.dart';
import 'package:scene/scene.dart';
import 'package:scene_core/src/base/assets.dart';
import 'package:scene_core/src/gpu/gpu.dart' as gpu;
import 'package:scene3d/src/fscene/realize/lazy_subtree.dart';
import 'package:scene3d/src/fscene/realize/physics_codecs.dart';
import 'package:scene3d/src/fscene/realize/realize.dart';
import 'package:scene3d/src/fscene/source/source_scene_loader.dart';
import 'package:scene3d/src/fscene/stream/prefab_templates.dart';
import 'package:scene3d/src/fscene/stream/stream.dart';
import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene3d/src/fscene/stream/subtree_content.dart';
import 'package:scene3d/src/hot_reload/hot_reload_coordinator.dart';
import 'package:scene3d/src/importer/scene_registry.dart';
import 'package:scene3d/src/material/material.dart';
import 'package:scene3d/src/material/unlit_material.dart';
import 'package:scene3d/src/mesh.dart';
import 'package:scene3d/src/node.dart';
import 'package:vector_math/vector_math.dart';

const _rootId = LocalId(4, 1);
const _leafId = LocalId(4, 2);

/// A textured box named [name], with a child 'leaf' that has the same mesh, and
/// an instance of the prefab [nested] if given.
SceneDocument _prefab({String name = 'box', String? nested}) {
  final document = SceneDocument();
  final payload = document.addPayload(
    PayloadSpec(
      document.newId(),
      encoding: PayloadEncoding.image,
      format: 'rgba8',
      width: 2,
      height: 2,
      length: 16,
      bytes: Uint8List(16),
    ),
  );
  final texture = document.addResource(
    TextureResource(document.newId(), payload: payload.id),
  );
  final material = document.addResource(
    MaterialResource(
      document.newId(),
      type: 'unlit',
      properties: {'baseColorTexture': ResourceRefValue(texture.id)},
    ),
  );
  final geometry = document.addResource(
    GeometryResource(
      document.newId(),
      procedural: CuboidGeometrySpec(extents: Vector3.all(1)),
    ),
  );
  ComponentSpec mesh() => ComponentSpec(
    'mesh',
    properties: {
      'geometry': ResourceRefValue(geometry.id),
      'material': ResourceRefValue(material.id),
    },
  );
  final root = document.addNode(
    NodeSpec(id: _rootId, name: name, components: [mesh()]),
    root: true,
  );
  document.addNode(NodeSpec(id: _leafId, name: 'leaf', components: [mesh()]));
  root.children.add(_leafId);
  if (nested != null) {
    final inner = document.createNode(name: 'nested');
    inner.instance = PrefabInstanceSpec(source: AssetRef(nested));
    root.children.add(inner.id);
  }
  return document;
}

/// A placeholder for [source] with what [delta] adds to it.
Node _placeholder(
  String source, [
  PrefabInstanceSpec Function(PrefabInstanceSpec spec)? delta,
]) {
  final spec = PrefabInstanceSpec(
    source: AssetRef(source),
    load: LoadPolicy.lazy,
  );
  final host = SceneDocument();
  host.createNode(name: 'spot', root: true).instance =
      delta?.call(spec) ?? spec;
  return realizeScene(host).getChildByName('spot')!;
}

PrefabInstanceSpec Function(PrefabInstanceSpec) _named(String name) =>
    (spec) => spec.copyWith(
      overrides: [
        PropertyOverride(
          target: _leafId,
          path: 'name',
          value: StringValue(name),
        ),
      ],
    );

PrefabTemplate _templateOf(SubtreeContent? content) =>
    content!.keepAlive! as PrefabTemplate;

MeshPrimitive _primitiveOf(SubtreeContent? content) =>
    content!.nodes.single.mesh!.primitives.single;

/// Loads prefabs from memory and counts it.
class _Loader {
  final Map<String, int> counts = {};
  Object? error;

  /// Reads of the prefabs' animations.
  int composed = 0;

  /// Held until completed, if set.
  Completer<void>? gate;

  Future<SceneDocument> call(AssetRef ref) async {
    counts[ref.key] = (counts[ref.key] ?? 0) + 1;
    await gate?.future;
    if (error case final error?) throw error;
    return _WatchedDocument(_prefab(), () => composed++);
  }
}

/// A copy of a document that tells when its animations are read, as composing
/// does.
class _WatchedDocument extends SceneDocument {
  _WatchedDocument(SceneDocument source, this.onRead)
    : super(documentId: source.documentId) {
    nodes.addAll(source.nodes);
    roots.addAll(source.roots);
    resources.addAll(source.resources);
    payloads.addAll(source.payloads);
  }

  final void Function() onRead;

  @override
  Map<LocalId, AnimationSpec> get animations {
    onRead();
    return super.animations;
  }
}

void main() {
  late _CountingGpu uploads;

  setUp(() {
    uploads = _CountingGpu();
    gpu.installGpuBackend(uploads);
    clearSceneTemplateCache();
  });

  group('one prefab', () {
    late PrefabTemplates templates;
    late _Loader loader;
    final bundle = _Assets({});

    setUp(() {
      templates = PrefabTemplates();
      loader = _Loader();
    });

    Future<SubtreeContent?> prepare(
      Node placeholder, {
      AssetSource? from,
      StreamingBudget? budget,
      bool Function()? isCancelled,
    }) => prepareSubtree(
      placeholder,
      load: loader.call,
      templates: templates,
      bundle: from ?? bundle,
      budget: budget,
      isCancelled: isCancelled,
    );

    test('is read and uploaded once, however many load it', () async {
      final contents = [
        ...await Future.wait([
          for (var i = 0; i < 10; i++) prepare(_placeholder('box')),
        ]),
        for (var i = 0; i < 10; i++) await prepare(_placeholder('box')),
      ];

      expect(loader.counts, {'box': 1});
      expect(uploads.textures, 1);
      expect(uploads.geometries, 1);
      expect(contents.map(_templateOf).toSet(), hasLength(1));
      expect(
        contents.map((content) => content!.nodes.single).toSet(),
        hasLength(20),
      );
    });

    test('costs a read and an upload each without sharing', () async {
      for (var i = 0; i < 3; i++) {
        await prepareSubtree(
          _placeholder('box'),
          load: loader.call,
          bundle: bundle,
        );
      }
      expect(loader.counts, {'box': 3});
      expect(uploads.textures, 3);
      expect(uploads.geometries, 3);
    });

    test('shares resources between instances that differ', () async {
      // At once, so that they also differ while the prefab is being built.
      final contents = await Future.wait([
        prepare(_placeholder('box')),
        prepare(_placeholder('box', _named('a'))),
        prepare(_placeholder('box', _named('b'))),
        prepare(_placeholder('box', _named('a'))),
        prepare(
          _placeholder('box', (spec) => spec.copyWith(removedNodes: [_leafId])),
        ),
      ]);

      expect(
        [
          for (final content in contents)
            content!.nodes.single.children.map((node) => node.name).join(),
        ],
        ['leaf', 'a', 'b', 'a', ''],
      );
      expect(_templateOf(contents[1]), same(_templateOf(contents[3])));
      expect(contents.map(_templateOf).toSet(), hasLength(4));
      expect(loader.counts, {'box': 1});
      expect(uploads.textures, 1);
      expect(uploads.geometries, 1);
      expect(
        contents.map((content) => _primitiveOf(content).material).toSet(),
        hasLength(1),
      );
    });

    group('given a material of the scene around it', () {
      const outerId = LocalId(9, 1);

      SceneDocument around(PrefabInstanceSpec instance) {
        final document = SceneDocument()
          ..addResource(MaterialResource(outerId, type: 'unlit'));
        document
            .createNode(name: 'own', root: true)
            .components
            .add(
              ComponentSpec(
                'mesh',
                properties: {
                  'geometry': ResourceRefValue(
                    document
                        .addResource(
                          GeometryResource(
                            document.newId(),
                            procedural: CuboidGeometrySpec(
                              extents: Vector3.all(1),
                            ),
                          ),
                        )
                        .id,
                  ),
                  'material': const ResourceRefValue(outerId),
                },
              ),
            );
        document.createNode(name: 'spot', root: true).instance = instance;
        return document;
      }

      PrefabInstanceSpec painted() => PrefabInstanceSpec(
        source: const AssetRef('box'),
        load: LoadPolicy.lazy,
        overrides: [
          PropertyOverride(
            target: _leafId,
            path: 'components.mesh.material',
            value: const ResourceRefValue(outerId),
          ),
        ],
      );

      Material leafMaterial(SubtreeContent? content) => content!
          .nodes
          .single
          .children
          .single
          .mesh!
          .primitives
          .single
          .material;

      test('draws with that very material', () async {
        final scene = realizeScene(around(painted()));
        final content = await prepare(scene.getChildByName('spot')!);
        final own = scene.getChildByName('own')!.mesh!.primitives.single;
        expect(leafMaterial(content), same(own.material));
        expect(_primitiveOf(content).material, isNot(same(own.material)));

        // Another scene has its own, though the ids are the same, and the
        // prefab is still shared.
        final other = realizeScene(around(painted()));
        final second = await prepare(other.getChildByName('spot')!);
        expect(
          leafMaterial(second),
          same(other.getChildByName('own')!.mesh!.primitives.single.material),
        );
        expect(leafMaterial(second), isNot(same(own.material)));
        final plain = await prepare(_placeholder('box'));
        expect(_primitiveOf(plain).material, _primitiveOf(content).material);
        expect(loader.counts, {'box': 1});
        expect(uploads.textures, 1);
      });

      test('also inside another prefab', () async {
        final host = SceneDocument();
        host.createNode(name: 'outer', root: true).instance =
            PrefabInstanceSpec(source: const AssetRef('street'));
        final scene = realizeScene(
          composeScene(host, resolve: (_) => around(painted())),
        );
        final street = scene.getChildByName('outer')!;
        final content = await prepare(street.getChildByName('spot')!);
        expect(
          leafMaterial(content),
          same(street.getChildByName('own')!.mesh!.primitives.single.material),
        );
      });

      test('keeps nothing of the scene when it is given none', () {
        final scene = realizeScene(
          around(
            PrefabInstanceSpec(
              source: const AssetRef('box'),
              load: LoadPolicy.lazy,
            ),
          ),
        );
        expect(outerResourcesOf(scene.getChildByName('spot')!), isNull);
      });
    });

    group('given a collider with a mesh of the scene around it', () {
      final points = Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1]);

      // [place] puts the collider on the instance's root or on a member.
      SceneDocument around(
        PrefabInstanceSpec Function(PrefabInstanceSpec, ComponentSpec) place,
      ) {
        final document = SceneDocument();
        final collider = ComponentSpec(
          'collider',
          properties: {
            'shape': encodePhysicsShape(
              ConvexHullShape(points: points),
              document,
            ),
          },
        );
        document.createNode(name: 'own', root: true);
        document.createNode(name: 'spot', root: true).instance = place(
          PrefabInstanceSpec(
            source: const AssetRef('box'),
            load: LoadPolicy.lazy,
          ),
          collider,
        );
        return document;
      }

      SceneDocument onRoot() => around(
        (spec, collider) => spec.copyWith(addedComponents: [collider]),
      );

      List<double> pointsOf(Node node) =>
          (node.getComponent<Collider>()!.shape as ConvexHullShape).points;

      test('collides with that mesh', () async {
        final scene = realizeScene(onRoot());
        final content = await prepare(scene.getChildByName('spot')!);
        expect(pointsOf(content!.nodes.single), points);

        final plain = await prepare(_placeholder('box'));
        expect(plain!.nodes.single.getComponent<Collider>(), isNull);
        expect(loader.counts, {'box': 1});
        expect(uploads.textures, 1);
      });

      test('on a member', () async {
        final scene = realizeScene(
          around(
            (spec, collider) => spec.copyWith(
              memberComponents: [
                MemberComponent(member: _leafId, component: collider),
              ],
            ),
          ),
        );
        final content = await prepare(scene.getChildByName('spot')!);
        expect(pointsOf(content!.nodes.single.children.single), points);
      });

      test('also inside another prefab', () async {
        final host = SceneDocument();
        host.createNode(name: 'outer', root: true).instance =
            PrefabInstanceSpec(source: const AssetRef('street'));
        final scene = realizeScene(
          composeScene(host, resolve: (_) => onRoot()),
        );
        final street = scene.getChildByName('outer')!;
        final content = await prepare(street.getChildByName('spot')!);
        expect(pointsOf(content!.nodes.single), points);
      });
    });

    test('ignores attachments when comparing instances', () async {
      final contents = [
        for (var i = 0; i < 2; i++)
          await prepare(
            _placeholder(
              'box',
              (spec) => spec.copyWith(attachments: [Attachment(LocalId(9, i))]),
            ),
          ),
      ];
      expect(_templateOf(contents[0]), same(_templateOf(contents[1])));
    });

    test('keeps a material given to one instance to itself', () async {
      final a = await prepare(_placeholder('box'));
      final shared = _primitiveOf(a).material;
      _primitiveOf(a).material = UnlitMaterial();

      final b = await prepare(_placeholder('box'));
      expect(_primitiveOf(b).material, same(shared));
    });

    test('is not shared between bundles', () async {
      final a = await prepare(_placeholder('box'));
      final b = await prepare(_placeholder('box'), from: _Assets({}));
      expect(_templateOf(a), isNot(same(_templateOf(b))));
      expect(loader.counts, {'box': 2});
    });

    test('is built again after a failure', () async {
      loader.error = StateError('offline');
      await Future.wait([
        for (var i = 0; i < 2; i++)
          expectLater(prepare(_placeholder('box')), throwsStateError),
      ]);
      expect(loader.counts, {'box': 1});

      loader.error = null;
      expect(await prepare(_placeholder('box')), isNotNull);
      expect(loader.counts, {'box': 2});
    });

    test('builds on when the caller that started it cancels', () async {
      loader.gate = Completer();
      var cancelled = false;
      final first = prepare(_placeholder('box'), isCancelled: () => cancelled);
      final second = prepare(_placeholder('box'));
      await pumpEventQueue();
      cancelled = true;
      loader.gate!.complete();

      expect(await first, isNull);
      expect(await second, isNotNull);
      expect(loader.counts, {'box': 1});
    });

    test('is built anew after clear', () async {
      final before = await prepare(_placeholder('box'));
      expect(templates.markStale(_templateOf(before)), isFalse);
      expect(isSubtreeContentStale(before!), isFalse);

      templates.clear();
      final after = await prepare(_placeholder('box'));
      expect(loader.counts, {'box': 2});
      expect(templates.markStale(_templateOf(after)), isFalse);
      expect(templates.markStale(_templateOf(before)), isTrue);
      expect(isSubtreeContentStale(before), isTrue);
      expect(isSubtreeContentStale(after!), isFalse);
    });

    group('with budgets', () {
      late _StoppedBudget stopped;
      late Future<SubtreeContent?> first;

      // A first caller whose scene draws no frames.
      setUp(() async {
        stopped = _StoppedBudget();
        first = prepare(_placeholder('box'), budget: stopped);
        await pumpEventQueue();
        expect(stopped.waiting, isNotEmpty);
      });

      test('waits for the only caller', () async {
        var isDone = false;
        unawaited(first.then((_) => isDone = true));
        await pumpEventQueue();
        expect(isDone, isFalse);

        stopped.release();
        expect(await first, isNotNull);
      });

      test('goes on with a second caller that has time', () async {
        final second = templates.obtain(
          PrefabInstanceSpec(source: const AssetRef('box')),
          load: loader.call,
          bundle: bundle,
          budget: StreamingBudget(),
        );
        expect(await second, isNotNull);
        expect(loader.counts, {'box': 1});
      });

      test('goes on with a second caller without a budget', () async {
        expect(await prepare(_placeholder('box')), isNotNull);
        expect(loader.counts, {'box': 1});
      });

      test('composes in the turn a budget gives', () async {
        expect(loader.composed, 0);
        stopped.release();
        // Without a pause, or the budget could not tell what it took.
        expect(loader.composed, greaterThan(0));
        await first;
      });

      test('goes on when the first caller is unmounted', () async {
        final second = templates.obtain(
          PrefabInstanceSpec(source: const AssetRef('box')),
          load: loader.call,
          bundle: bundle,
          budget: _StoppedBudget(),
        );
        await pumpEventQueue();
        stopped.release();
        expect(await second, isNotNull);
        expect(loader.counts, {'box': 1});
      });
    });

    test('is held by detached content, and let go with the last', () async {
      final placeholder = _placeholder('box');
      late WeakReference<Object> resources;
      // In functions of their own, so no local here keeps the content.
      Future<void> show() async {
        final content = await prepare(placeholder);
        resources = WeakReference(_templateOf(content).resources);
        await attachSubtree(placeholder, content!);
      }

      final ready = <SubtreeContent>[];
      await show();
      await _collectGarbage();
      expect(resources.target, isNotNull, reason: 'shown');

      ready.add(await detachSubtree(placeholder));
      await _collectGarbage();
      expect(resources.target, isNotNull, reason: 'ready');
      await prepare(_placeholder('box', _named('a')));
      expect(loader.counts, {'box': 1});

      ready.clear();
      await _collectGarbage(until: () => resources.target == null);
      expect(resources.target, isNull);

      await prepare(_placeholder('box'));
      expect(loader.counts, {'box': 2});
    }, skip: kIsWeb ? 'Garbage cannot be collected on demand.' : false);
  });

  group('SceneRegistry', () {
    // Named anew for each test, since the hot reload coordinator remembers
    // every asset it has seen.
    var testCount = 0;
    late String box;
    late String boxKey;
    late String partKey;
    late _Assets assets;

    setUp(() {
      testCount++;
      box = 'assets/$testCount/box';
      boxKey = 'packages/app/flutter_scene/scene/$box.fsceneb';
      partKey =
          'packages/app/flutter_scene/scene/assets/$testCount/part.fsceneb';
      assets = _Assets({
        boxKey: writeFsceneb(_prefab(nested: 'part')),
        partKey: writeFsceneb(_prefab(name: 'part')),
      });
    });

    Future<SubtreeContent?> prepare(Node placeholder) =>
        prepareSceneSubtree(placeholder, bundle: assets);

    test('shares by default, whichever way content loads', () async {
      await loadSceneSubtree(_placeholder(box), bundle: assets);
      await prepare(_placeholder('$box.fscene', _named('b')));
      await prepare(_placeholder(boxKey));
      await pumpEventQueue();

      // The hot reload coordinator may read each once more, to hash it.
      expect(assets.reads[boxKey], lessThanOrEqualTo(2));
      expect(assets.reads[partKey], lessThanOrEqualTo(2));
      expect(uploads.textures, 2);
      expect(uploads.geometries, 2);
    });

    test('keeps packages with the same path apart', () async {
      final otherKey = 'packages/other/flutter_scene/scene/$box.fsceneb';
      assets.files[otherKey] = writeFsceneb(_prefab(name: 'other'));
      final a = _placeholder(box);
      final b = _placeholder(box);
      await loadSceneSubtree(a, bundle: assets, package: 'app');
      await loadSceneSubtree(b, bundle: assets, package: 'other');
      expect(a.children.single.name, 'box');
      expect(b.children.single.name, 'other');
    });

    test('an edit to a nested prefab refreshes all, building once', () async {
      final placeholders = [for (var i = 0; i < 3; i++) _placeholder(box)];
      for (final placeholder in placeholders) {
        await loadSceneSubtree(placeholder, bundle: assets);
      }
      await HotReloadCoordinator.instance.refresh();
      final before = [for (final p in placeholders) p.children.single];
      expect(uploads.textures, 2);

      final edited = _prefab(name: 'part');
      edited.nodes[_leafId]!.name = 'edited';
      assets.files[partKey] = writeFsceneb(edited);
      await HotReloadCoordinator.instance.refresh();
      for (final (i, placeholder) in placeholders.indexed) {
        expect(placeholder.children.single, isNot(same(before[i])));
        expect(placeholder.getChildByName('edited'), isNotNull);
      }
      expect(uploads.textures, 4, reason: 'built once more, not three times');
    });

    test('edited content that is not shown goes stale', () async {
      final placeholder = _placeholder(box);
      final content = await prepare(placeholder);
      await HotReloadCoordinator.instance.refresh();
      expect(isSubtreeContentStale(content!), isFalse, reason: 'no edit');

      assets.files[boxKey] = writeFsceneb(_prefab(name: 'edited'));
      var refreshed = 0;
      void onRefreshed() {
        // What wakes a view, so it has to come after.
        expect(isSubtreeContentStale(content), isTrue);
        refreshed++;
      }

      final coordinator = HotReloadCoordinator.instance;
      coordinator.assetsRefreshed.addListener(onRefreshed);
      await coordinator.refresh();
      coordinator.assetsRefreshed.removeListener(onRefreshed);
      expect(refreshed, 1);
      expect(placeholder.children, isEmpty);

      final fresh = await prepare(placeholder);
      expect(fresh!.nodes.single.name, 'edited');
      expect(isSubtreeContentStale(fresh), isFalse);
    });

    test('content streamed during a reload is not built again', () async {
      final ready = _placeholder(box);
      final loadsDuringReload = Node();
      SubtreeContent? fresh;
      final late = _placeholder(box);
      // Reloaded before the placeholders, since it registers first.
      HotReloadCoordinator.instance.registerScene(
        loadsDuringReload,
        assetKey: boxKey,
        bundle: assets,
        onReload: () async {
          fresh = await prepare(ready);
          // Registers while the coordinator goes through its registrations.
          await prepare(late);
        },
      );
      final shown = _placeholder(box);
      await prepare(ready);
      await loadSceneSubtree(shown, bundle: assets);
      await HotReloadCoordinator.instance.refresh();
      uploads.textures = 0;

      assets.files[boxKey] = writeFsceneb(_prefab(name: 'edited'));
      await HotReloadCoordinator.instance.refresh();
      expect(fresh!.nodes.single.name, 'edited');
      expect(isSubtreeContentStale(fresh!), isFalse);
      expect(shown.children.single.name, 'edited');
      expect(uploads.textures, 1);
      expect(loadsDuringReload.children, isEmpty);
    });

    test('an edit made while nothing was loaded is not missed', () async {
      // Holds what was built, as garbage that is not collected yet would.
      final old = await prepare(_placeholder(box));
      assets.files[boxKey] = writeFsceneb(_prefab(name: 'edited'));
      // What a hot reload starts with, and all it does for a placeholder that
      // no longer exists.
      clearSceneRegistryCache();

      final fresh = await prepare(_placeholder(box));
      expect(old!.nodes.single.name, 'box');
      expect(fresh!.nodes.single.name, 'edited');
    });

    test('shares and reloads scenes read from project sources', () async {
      final root = Directory.systemTemp.createTempSync('prefab_sharing');
      addTearDown(() {
        debugSetSceneSourceRoot(null);
        root.deleteSync(recursive: true);
      });
      final file = File('${root.path}/box.fsceneb');
      file.writeAsBytesSync(writeFsceneb(_prefab()));
      debugSetSceneSourceRoot(root.path);
      final registry = await SceneRegistry.load(assetKeys: const []);

      final a = _placeholder('box.fsceneb');
      final b = _placeholder('box.fsceneb');
      await registry.loadSubtree(a);
      await registry.loadSubtree(b);
      expect(uploads.textures, 1);

      file.writeAsBytesSync(writeFsceneb(_prefab(name: 'a longer name')));
      await HotReloadCoordinator.instance.refresh();
      expect(a.children.single.name, 'a longer name');
      expect(b.children.single.name, 'a longer name');
      expect(uploads.textures, 2);
    }, skip: kIsWeb ? 'Reads files.' : false);
  });
}

/// Allocates until [until] holds, or enough to have collected garbage.
Future<void> _collectGarbage({bool Function()? until}) async {
  final probe = WeakReference(Object());
  for (var i = 0; i < 400; i++) {
    if (until?.call() ?? (i > 40 && probe.target == null)) return;
    final garbage = [for (var j = 0; j < 64; j++) Uint8List(1 << 18)];
    expect(garbage, hasLength(64));
    await Future<void>.delayed(Duration.zero);
  }
}

/// A budget whose frames have stopped coming.
class _StoppedBudget extends StreamingBudget {
  final List<Completer<void>> waiting = [];
  bool _isReleased = false;

  @override
  bool get isSpent => !_isReleased;

  @override
  Future<void> nextFrame() {
    if (_isReleased) return Future.value();
    final completer = Completer<void>.sync();
    waiting.add(completer);
    return completer.future;
  }

  @override
  void release() {
    _isReleased = true;
    final released = [...waiting];
    waiting.clear();
    for (final completer in released) {
      completer.complete();
    }
  }
}

class _Assets extends AssetSource {
  _Assets(this.files);

  final Map<String, Uint8List> files;
  final Map<String, int> reads = {};

  @override
  Future<ByteData> load(String key) async {
    final bytes = files[key];
    if (bytes == null) throw AssetNotFoundException(key);
    reads[key] = (reads[key] ?? 0) + 1;
    return ByteData.sublistView(bytes);
  }

  @override
  Future<List<String>?> listKeys() async => [...files.keys];
}

final class _CountingGpu extends gpu.GpuBackend {
  int textures = 0;
  int geometries = 0;

  @override
  late final gpu.GpuContext context = _Context(this);

  @override
  bool writeGeometryData(
    gpu.DeviceBuffer buffer,
    TypedData source, {
    required int destinationOffsetInBytes,
  }) => true;

  @override
  ({gpu.DeviceBuffer vertex, gpu.DeviceBuffer index, int indexBaseOffset})
  createGeometryBuffers(int vertexBytes, int indexBytes) {
    geometries++;
    return (vertex: _Buffer(), index: _Buffer(), indexBaseOffset: 0);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Context extends gpu.GpuContext {
  _Context(this._gpu);

  final _CountingGpu _gpu;

  @override
  gpu.DeviceBuffer createDeviceBuffer(
    gpu.StorageMode storageMode,
    int sizeInBytes,
  ) => _Buffer();

  @override
  gpu.Texture createTexture(
    gpu.StorageMode storageMode,
    int width,
    int height, {
    gpu.PixelFormat format = gpu.PixelFormat.r8g8b8a8UNormInt,
    int sampleCount = 1,
    gpu.TextureType? textureType,
    bool enableRenderTargetUsage = true,
    bool enableShaderReadUsage = true,
    bool enableShaderWriteUsage = false,
    int mipLevelCount = 1,
    int layerCount = 1,
  }) {
    _gpu.textures++;
    return _Texture();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Buffer extends gpu.DeviceBuffer {
  @override
  bool overwrite(ByteData sourceBytes, {int destinationOffsetInBytes = 0}) =>
      true;

  @override
  void flush({int offsetInBytes = 0, int lengthInBytes = -1}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Texture extends gpu.Texture {
  @override
  int get mipLevelCount => 1;

  @override
  void overwrite(ByteData sourceBytes, {int mipLevel = 0, int slice = 0}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
