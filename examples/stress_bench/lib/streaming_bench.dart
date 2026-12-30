// World streaming benchmark: a camera flies over a large grid of cells, each a
// lazy prefab in its own `.fsceneb` with dense meshes and textures, while a
// SubtreeStreamingComponent loads and unloads them. The scene files are written
// at startup and served through an AssetSource, so everything from reading the
// container on is what an app does with its bundled scenes.
//
// Reported for the flight only: frame times, how long cells the camera had come
// close to were missing, and `stall`, the time the UI thread was busy without a
// break. Loading runs between frames as well as in them, which frame times
// alone do not show.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_scene/fscene.dart';
import 'package:flutter_scene/scene.dart';
// The importer's own vertex packer, to write the layout it writes.
// ignore: implementation_imports
import 'package:scene3d/src/geometry/interleaved_layout.dart';
import 'package:scene_core/host.dart' show AssetSource;
import 'package:vector_math/vector_math.dart' as vm;

import 'src/bench_exit.dart';
import 'src/bench_marks.dart';
import 'src/resident_memory.dart';

const int kMeasuredFrames = int.fromEnvironment(
  'bench.frames',
  defaultValue: 1200,
);

/// Cells along each side of the world.
const int kSide = int.fromEnvironment('bench.side', defaultValue: 30);

/// How many different prefabs the cells are made of.
const int kPrefabs = int.fromEnvironment('bench.prefabs', defaultValue: 8);

/// Camera speed, in world units per second.
const int kSpeed = int.fromEnvironment('bench.speed', defaultValue: 60);

const int kLoadDistance = int.fromEnvironment(
  'bench.distance',
  defaultValue: 160,
);

/// The most milliseconds streaming may take from a frame.
const int kMaxTime = int.fromEnvironment('bench.maxtime', defaultValue: 12);

/// Whether far cells are drawn as low-detail stand-ins.
const bool kStandIns = bool.fromEnvironment('bench.standins');

const double kCellSize = 40;

void main() {
  runApp(const StreamingBenchApp());
}

class StreamingBenchApp extends StatelessWidget {
  const StreamingBenchApp({super.key});

  @override
  Widget build(BuildContext context) => const MaterialApp(
    debugShowCheckedModeBanner: false,
    home: StreamingBench(),
  );
}

class StreamingBench extends StatefulWidget {
  const StreamingBench({super.key});

  @override
  State<StreamingBench> createState() => _StreamingBenchState();
}

class _StreamingBenchState extends State<StreamingBench> {
  Scene? _scene;
  late SubtreeStreamingComponent _streaming;
  final List<Node> _cells = [];

  final List<double> _build = [];
  final List<double> _raster = [];
  final List<double> _interval = [];
  final List<double> _stall = [];
  final List<double> _shown = [];
  final Stopwatch _sinceBreak = Stopwatch();
  Timer? _breaks;
  int? _lastVsyncUs;

  // How long each near cell was missing, in seconds of the flight.
  double _missing = 0;
  int _shows = 0;
  int _hides = 0;
  double _flown = 0;
  bool _measuring = false;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    await Scene.initializeStaticResources();
    final files = await compute(_writeSceneFiles, null);
    final source = _MemoryAssets(files);
    debugPrint(
      'scene files: ${files.length}, '
      '${files.values.fold(0, (sum, b) => sum + b.length) ~/ (1 << 20)} MB',
    );

    final scene = Scene();
    scene.directionalLight = DirectionalLight(
      direction: vm.Vector3(-0.5, -1.0, -0.4),
      castsShadow: true,
    );
    final world = await loadScene('assets/world', bundle: source);
    final standIns = kStandIns ? await _buildStandIns(source) : null;
    _streaming = SubtreeStreamingComponent(
      loadDistance: kLoadDistance.toDouble(),
      standIns: standIns,
      budget: StreamingBudget(
        maxTimePerFrame: const Duration(milliseconds: kMaxTime),
      ),
      loader: (request) => prepareSceneSubtree(
        request.placeholder,
        bundle: source,
        budget: request.budget,
        isCancelled: () => request.isCancelled,
      ),
      boundsOf: (_) => vm.Aabb3.minMax(
        vm.Vector3(-kCellSize / 2, 0, -kCellSize / 2),
        vm.Vector3(kCellSize / 2, 20, kCellSize / 2),
      ),
      onShown: (_) => _shows++,
      onHiding: (_) => _hides++,
    );
    world.addComponent(_streaming);
    void collect(Node node) {
      if (isLazySubtree(node)) _cells.add(node);
      node.children.forEach(collect);
    }

    collect(world);
    scene.add(world);
    if (!mounted) return;
    setState(() => _scene = scene);
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
  }

  Future<SubtreeStandIns> _buildStandIns(AssetSource source) async {
    final meshes = <String, Mesh>{};
    for (var i = 0; i < kPrefabs; i++) {
      final prefab = 'assets/cell$i';
      final content = await loadScene(prefab, bundle: source);
      final standIn = await StandInMesh.build(
        content.children,
        targetTriangles: 400,
      );
      meshes[_key('cell$i')] = standIn!.toMesh();
      await releaseScene(prefab, bundle: source);
    }
    return SubtreeStandIns(
      // The registry has resolved the source to its asset key.
      meshFor: (placeholder) => meshes[lazyInstanceOf(placeholder)!.source.key],
    );
  }

  void _onTick(Duration elapsed, double deltaSeconds) {
    if (_done) return;
    if (!_measuring) {
      if (!_streaming.isSettled) return;
      _measuring = true;
      _shows = _hides = 0;
      _sinceBreak.start();
      _breaks = Timer.periodic(const Duration(milliseconds: 1), (_) {
        _stall.add(_sinceBreak.elapsedMicroseconds / 1000);
        _sinceBreak.reset();
      });
      benchMark('bench_start');
      return;
    }
    _flown += deltaSeconds * kSpeed;
    _shown.add(_streaming.shownCount.toDouble());
    final eye = _eye();
    for (final cell in _cells) {
      final t = cell.globalTransform.getTranslation();
      final dx = math.max(0.0, (t.x - eye.x).abs() - kCellSize / 2);
      final dz = math.max(0.0, (t.z - eye.z).abs() - kCellSize / 2);
      if (dx * dx + dz * dz < kLoadDistance * kLoadDistance * 0.25 &&
          !isSubtreeLoaded(cell)) {
        _missing += deltaSeconds;
      }
    }
  }

  // A circle over the world, at a constant speed.
  static const double _radius = kSide * kCellSize * 0.3;

  vm.Vector3 _eye() {
    final angle = _flown / _radius;
    return vm.Vector3(math.cos(angle) * _radius, 30, math.sin(angle) * _radius);
  }

  void _onTimings(List<ui.FrameTiming> timings) {
    if (_done || !_measuring) return;
    for (final timing in timings) {
      _build.add(timing.buildDuration.inMicroseconds / 1000);
      _raster.add(timing.rasterDuration.inMicroseconds / 1000);
      final vsync = timing.timestampInMicroseconds(ui.FramePhase.vsyncStart);
      final last = _lastVsyncUs;
      if (last != null) _interval.add((vsync - last) / 1000);
      _lastVsyncUs = vsync;
    }
    if (_build.length >= kMeasuredFrames) {
      benchMark('bench_end');
      _finish();
    }
  }

  static Map<String, double> _stats(List<double> samples) {
    final sorted = List<double>.from(samples)..sort();
    double at(double p) => sorted[((sorted.length - 1) * p).round()];
    return {
      'mean': sorted.reduce((a, b) => a + b) / sorted.length,
      'p50': at(0.5),
      'p99': at(0.99),
      'max': sorted.last,
    };
  }

  void _finish() {
    _done = true;
    _breaks?.cancel();
    final json = jsonEncode({
      'world': '${kSide}x$kSide',
      'prefabs': kPrefabs,
      'speed': kSpeed,
      'standIns': kStandIns,
      'maxTime': kMaxTime,
      'frames': _build.length,
      'build': _stats(_build),
      'raster': _stats(_raster),
      'interval': _stats(_interval),
      'stall': _stats(_stall),
      'stallsOver8ms': _stall.where((ms) => ms > 8.33).length,
      'stallsOver16ms': _stall.where((ms) => ms > 16.67).length,
      'shown': _stats(_shown)['mean'],
      'shows': _shows,
      'hides': _hides,
      'missingCellSeconds': _missing,
      'residentMB': residentMemoryMegabytes(),
    });
    print('BENCH_JSON $json');
    benchExit();
  }

  @override
  Widget build(BuildContext context) {
    final scene = _scene;
    if (scene == null) return const SizedBox();
    return SceneView(
      scene,
      onTick: _onTick,
      cameraBuilder: (_) {
        final eye = _eye();
        final angle = _flown / _radius;
        return PerspectiveCamera(
          position: eye,
          target: eye + vm.Vector3(-math.sin(angle), -0.3, math.cos(angle)),
        );
      },
    );
  }
}

class _MemoryAssets extends AssetSource {
  _MemoryAssets(this.files);

  final Map<String, Uint8List> files;

  @override
  Future<ByteData> load(String key) async =>
      ByteData.sublistView(files[key] ?? (throw StateError('no asset $key')));

  @override
  Future<List<String>?> listKeys() async => files.keys.toList();
}

Map<String, Uint8List> _writeSceneFiles(void _) => {
  _key('world'): writeFsceneb(_world()),
  for (var i = 0; i < kPrefabs; i++) _key('cell$i'): writeFsceneb(_cell(i)),
};

String _key(String name) =>
    'packages/stress_bench/flutter_scene/scene/assets/$name.fsceneb';

SceneDocument _world() {
  final doc = SceneDocument();
  final random = math.Random(1);
  for (var z = 0; z < kSide; z++) {
    for (var x = 0; x < kSide; x++) {
      doc
          .createNode(
            name: 'cell $x,$z',
            root: true,
            transform: TrsTransform(
              translation: vm.Vector3(
                (x - (kSide - 1) / 2) * kCellSize,
                0,
                (z - (kSide - 1) / 2) * kCellSize,
              ),
            ),
          )
          .instance = PrefabInstanceSpec(
        source: AssetRef('assets/cell${random.nextInt(kPrefabs)}'),
        load: LoadPolicy.lazy,
      );
    }
  }
  return doc;
}

// A textured ground patch with a few dense rocks and forty small props.
SceneDocument _cell(int seed) {
  final random = math.Random(seed + 100);
  final doc = SceneDocument();
  final materials = [for (var i = 0; i < 2; i++) _material(doc, random)];
  final props = [for (var i = 0; i < 4; i++) _rock(doc, random, 16)];
  final root = doc.createNode(name: 'cell', root: true);

  void place(LocalId geometry, double x, double z, double scale) {
    final node = doc.createNode(
      name: 'rock',
      transform: TrsTransform(
        translation: vm.Vector3(x, scale * 0.4, z),
        scale: vm.Vector3.all(scale),
      ),
      components: [
        ComponentSpec(
          'mesh',
          properties: {
            'geometry': ResourceRefValue(geometry),
            'material': ResourceRefValue(materials[random.nextInt(2)]),
          },
        ),
      ],
    );
    root.children.add(node.id);
  }

  final ground = doc.addResource(
    GeometryResource(
      doc.newId(),
      procedural: PlaneGeometrySpec(width: kCellSize, depth: kCellSize),
    ),
  );
  root.components.add(
    ComponentSpec(
      'mesh',
      properties: {
        'geometry': ResourceRefValue(ground.id),
        'material': ResourceRefValue(materials[0]),
      },
    ),
  );

  double at() => (random.nextDouble() - 0.5) * (kCellSize - 8);
  for (var i = 0; i < 3; i++) {
    place(_rock(doc, random, 128), at(), at(), 4 + random.nextDouble() * 4);
  }
  for (var i = 0; i < 40; i++) {
    place(props[i % 4], at(), at(), 0.5 + random.nextDouble());
  }
  return doc;
}

LocalId _payload(
  SceneDocument doc,
  PayloadEncoding encoding,
  Uint8List bytes, {
  String? layout,
  String? format,
  int? width,
  int? height,
}) => doc
    .addPayload(
      PayloadSpec(
        doc.newId(),
        encoding: encoding,
        bytes: bytes,
        length: bytes.length,
        layout: layout,
        format: format,
        width: width,
        height: height,
      ),
    )
    .id;

// A lumpy sphere of (segments + 1)^2 vertices.
LocalId _rock(SceneDocument doc, math.Random random, int segments) {
  final side = segments + 1;
  final count = side * side;
  final positions = Float32List(count * 3);
  final normals = Float32List(count * 3);
  final texCoords = Float32List(count * 2);
  final a = 2 + random.nextInt(5), b = 2 + random.nextInt(5);
  for (var v = 0, i = 0; v < side; v++) {
    for (var u = 0; u < side; u++, i++) {
      final theta = math.pi * v / segments, phi = 2 * math.pi * u / segments;
      final n = vm.Vector3(
        math.sin(theta) * math.cos(phi),
        math.cos(theta),
        math.sin(theta) * math.sin(phi),
      );
      final r = 1 + 0.15 * math.sin(a * theta) * math.cos(b * phi);
      positions.setAll(i * 3, [n.x * r, n.y * r, n.z * r]);
      normals.setAll(i * 3, n.storage);
      texCoords.setAll(i * 2, [u / segments * 2, v / segments]);
    }
  }
  final indices = Uint32List(segments * segments * 6);
  for (var v = 0, i = 0; v < segments; v++) {
    for (var u = 0; u < segments; u++, i += 6) {
      final p = v * side + u;
      indices.setAll(i, [p, p + 1, p + side, p + 1, p + side + 1, p + side]);
    }
  }
  final bounds = vm.Vector3.all(1.15);
  return doc
      .addResource(
        GeometryResource(
          doc.newId(),
          vertices: _payload(
            doc,
            PayloadEncoding.vertexBuffer,
            InterleavedLayoutAdapter.packUnskinned(
              positions: positions,
              vertexCount: count,
              normals: normals,
              texCoords: texCoords,
            ),
            layout: InterleavedLayoutAdapter.unskinnedInterleavedLayout,
          ),
          indices: _payload(
            doc,
            PayloadEncoding.indexBuffer,
            indices.buffer.asUint8List(),
            format: 'uint32',
          ),
          bounds: BoundsSpec(min: -bounds, max: bounds),
        ),
      )
      .id;
}

LocalId _material(SceneDocument doc, math.Random random) {
  const size = 1024;
  final pixels = Uint8List(size * size * 4);
  final r = 90 + random.nextInt(120), g = 80 + random.nextInt(110);
  final b = 70 + random.nextInt(100);
  for (var y = 0, i = 0; y < size; y++) {
    for (var x = 0; x < size; x++, i += 4) {
      final shade = ((x ^ y) & 63) + random.nextInt(24) - 40;
      pixels[i] = (r + shade).clamp(0, 255);
      pixels[i + 1] = (g + shade).clamp(0, 255);
      pixels[i + 2] = (b + shade).clamp(0, 255);
      pixels[i + 3] = 255;
    }
  }
  final texture = doc.addResource(
    TextureResource(
      doc.newId(),
      payload: _payload(
        doc,
        PayloadEncoding.image,
        pixels,
        format: 'rgba8',
        width: size,
        height: size,
      ),
    ),
  );
  return doc
      .addResource(
        MaterialResource(
          doc.newId(),
          type: 'physicallyBased',
          properties: {
            'baseColorTexture': ResourceRefValue(texture.id),
            'roughness': const DoubleValue(0.8),
            'metallic': const DoubleValue(0),
          },
        ),
      )
      .id;
}
