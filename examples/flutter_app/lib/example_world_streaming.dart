import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_scene/fscene.dart';
import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'example_settings.dart';

const int _cellsPerSide = 40;
const double _cellSize = 20;

/// Demonstrates [SubtreeStreamingComponent]: a city of 1600 blocks, each a
/// `LoadPolicy.lazy` prefab, of which only those near the camera are loaded.
/// Low-detail stand-ins built from the prefabs take the place of the others.
/// The camera flies a loop over it while blocks load ahead and unload behind.
class ExampleWorldStreaming extends StatefulWidget {
  const ExampleWorldStreaming({super.key});

  @override
  State<ExampleWorldStreaming> createState() => _ExampleWorldStreamingState();
}

class _ExampleWorldStreamingState extends State<ExampleWorldStreaming> {
  final Scene scene = Scene();
  final Map<String, SceneDocument> _prefabs = {
    for (var i = 0; i < 8; i++) 'block$i': _blockPrefab(i),
  };
  final PrefabTemplates _templates = PrefabTemplates();
  final Map<String, Mesh> _standInMeshes = {};
  late final SubtreeStandIns _standIns = SubtreeStandIns(
    meshFor: (placeholder) =>
        _standInMeshes[lazyInstanceOf(placeholder)!.source.key],
  );
  late final SubtreeStreamingComponent _streaming = SubtreeStreamingComponent(
    loadDistance: 90,
    standIns: _standIns,
    maxConcurrentLoads: 4,
    // An app that loads its world with loadScene leaves the loader out. These
    // prefabs are built in memory.
    loader: (request) => prepareSubtree(
      request.placeholder,
      load: (source) async => _prefabs[source.key]!,
      templates: _templates,
      budget: request.budget,
      isCancelled: () => request.isCancelled,
    ),
    // A block fills its cell, so measure to its edge instead of its middle.
    boundsOf: (_) => vm.Aabb3.minMax(
      vm.Vector3(-_cellSize / 2, 0, -_cellSize / 2),
      vm.Vector3(_cellSize / 2, 0, _cellSize / 2),
    ),
  );
  final ValueNotifier<String> _status = ValueNotifier('');

  @override
  void initState() {
    super.initState();
    final world = realizeScene(_worldScene());
    world.addComponent(_streaming);
    scene.add(world);
    _buildStandIns();
  }

  // An app would do this once, ahead of time, and ship StandInMesh.toFsceneb
  // with its assets.
  Future<void> _buildStandIns() async {
    for (final MapEntry(:key, :value) in _prefabs.entries) {
      final standIn = await StandInMesh.build(realizeScene(value).children);
      _standInMeshes[key] = standIn!.toMesh();
    }
    _standIns.refresh();
  }

  @override
  void dispose() {
    _status.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        Positioned.fill(
          child: SceneView(
            scene,
            cameraBuilder: (elapsed) {
              final angle = elapsed.inMicroseconds / 1e6 * 0.08;
              const radius = _cellsPerSide * _cellSize * 0.3;
              final position = vm.Vector3(
                cos(angle) * radius,
                28,
                sin(angle) * radius,
              );
              final ahead = vm.Vector3(-sin(angle), -0.35, cos(angle));
              return PerspectiveCamera(
                position: position,
                target: position + ahead,
              );
            },
            onTick: (elapsed, deltaSeconds) {
              exampleSettings.applyTo(scene);
              _status.value =
                  '${_streaming.shownCount} of '
                  '${_cellsPerSide * _cellsPerSide} blocks loaded, '
                  '${_streaming.loadingCount} loading';
            },
          ),
        ),
        Align(
          alignment: Alignment.bottomCenter,
          child: Card(
            margin: const EdgeInsets.all(24),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ValueListenableBuilder(
                    valueListenable: _status,
                    builder: (context, status, _) => Text(status),
                  ),
                  SizedBox(
                    width: 280,
                    child: Slider(
                      min: 30,
                      max: 200,
                      value: _streaming.loadDistance,
                      label: 'Load distance',
                      onChanged: (value) =>
                          setState(() => _streaming.loadDistance = value),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

ComponentSpec _mesh(LocalId geometry, LocalId material) => ComponentSpec(
  'mesh',
  properties: {
    'geometry': ResourceRefValue(geometry),
    'material': ResourceRefValue(material),
  },
);

LocalId _material(SceneDocument doc, ColorValue color, double roughness) => doc
    .addResource(
      MaterialResource(
        doc.newId(),
        type: 'physicallyBased',
        properties: {
          'baseColor': color,
          'roughness': DoubleValue(roughness),
          'metallic': const DoubleValue(0),
        },
      ),
    )
    .id;

// One city block: a pavement slab with a few towers on it.
SceneDocument _blockPrefab(int seed) {
  final random = Random(seed);
  final doc = SceneDocument();
  final pavement = _material(doc, const ColorValue(0.42, 0.42, 0.44, 1), 0.9);
  final slab = doc.addResource(
    GeometryResource(
      doc.newId(),
      procedural: CuboidGeometrySpec(
        extents: vm.Vector3(_cellSize - 4, 0.4, _cellSize - 4),
      ),
    ),
  );
  final block = doc.createNode(
    name: 'block',
    root: true,
    transform: TrsTransform(translation: vm.Vector3(0, 0.2, 0)),
    components: [_mesh(slab.id, pavement)],
  );
  for (final x in [-3.8, 3.8]) {
    for (final z in [-3.8, 3.8]) {
      final height = 4 + random.nextDouble() * random.nextDouble() * 20;
      final shade = 0.45 + random.nextDouble() * 0.4;
      final tower = doc.addResource(
        GeometryResource(
          doc.newId(),
          procedural: CuboidGeometrySpec(
            extents: vm.Vector3(
              4 + random.nextDouble() * 2,
              height,
              4 + random.nextDouble() * 2,
            ),
          ),
        ),
      );
      final node = doc.createNode(
        name: 'tower',
        transform: TrsTransform(
          translation: vm.Vector3(x, 0.2 + height / 2, z),
        ),
        components: [
          _mesh(
            tower.id,
            _material(
              doc,
              ColorValue(shade, shade * 0.92, shade * 0.82, 1),
              0.7,
            ),
          ),
        ],
      );
      block.children.add(node.id);
    }
  }
  return doc;
}

SceneDocument _worldScene() {
  final doc = SceneDocument();
  doc.createNode(
    name: 'sun',
    root: true,
    transform: TrsTransform(
      rotation:
          vm.Quaternion.axisAngle(vm.Vector3(0, 1, 0), 0.6) *
          vm.Quaternion.axisAngle(vm.Vector3(1, 0, 0), -0.9),
    ),
    components: [
      ComponentSpec(
        'directionalLight',
        properties: {
          'intensity': const DoubleValue(3.5),
          'castsShadow': const BoolValue(true),
        },
      ),
    ],
  );
  final ground = doc.addResource(
    GeometryResource(
      doc.newId(),
      procedural: PlaneGeometrySpec(
        width: _cellsPerSide * _cellSize,
        depth: _cellsPerSide * _cellSize,
      ),
    ),
  );
  doc.createNode(
    name: 'ground',
    root: true,
    components: [
      _mesh(
        ground.id,
        _material(doc, const ColorValue(0.12, 0.13, 0.15, 1), 0.95),
      ),
    ],
  );

  final random = Random(1);
  for (var z = 0; z < _cellsPerSide; z++) {
    for (var x = 0; x < _cellsPerSide; x++) {
      doc
          .createNode(
            name: 'cell $x,$z',
            root: true,
            transform: TrsTransform(
              translation: vm.Vector3(
                (x - (_cellsPerSide - 1) / 2) * _cellSize,
                0,
                (z - (_cellsPerSide - 1) / 2) * _cellSize,
              ),
            ),
          )
          .instance = PrefabInstanceSpec(
        source: AssetRef('block${random.nextInt(8)}'),
        load: LoadPolicy.lazy,
      );
    }
  }
  return doc;
}
