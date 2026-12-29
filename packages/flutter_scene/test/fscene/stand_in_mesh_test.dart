// Covers the low-detail meshes built from content: where they are, which way
// they face, what color they get, and what becomes of small parts. Uses stub
// geometry, as only vertices kept on the CPU are read.

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_scene/fscene.dart';
import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scene3d/src/fscene/realize/lazy_subtree.dart';
import 'package:scene3d/src/fscene/stream/stand_in_mesh.dart';
import 'package:scene3d/src/fscene/stream/stand_in_simplify.dart';
import 'package:scene3d/src/geometry/interleaved_layout.dart';
import 'package:scene3d/src/texture/ktx2_image.dart';
import 'package:scene_core/src/gpu/gpu.dart' as gpu;
import 'package:vector_math/vector_math.dart';

class _StubGeometry extends Geometry {
  _StubGeometry(List<double> positions, {List<double>? colors}) {
    setRaycastAttributes(
      positions: Float32List.fromList(positions),
      colors: colors == null ? null : Float32List.fromList(colors),
    );
    setVertexStreams(const [], positions.length ~/ 3);
  }

  _StubGeometry.unreadable();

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

List<double> _sphere(Vector3 center, double radius, int cuts) {
  final flat = _box(Vector3.all(-1), Vector3.all(1), cuts: cuts);
  return [
    for (var i = 0; i < flat.length; i += 3)
      ...(Vector3(flat[i], flat[i + 1], flat[i + 2]).normalized() * radius +
              center)
          .storage,
  ];
}

PhysicallyBasedMaterial _pbr(double r, double g, double b, [double a = 1]) =>
    PhysicallyBasedMaterial()..baseColorFactor = Vector4(r, g, b, a);

Node _node(List<double> positions, {Material? material, Matrix4? at}) => Node(
  localTransform: at,
  mesh: Mesh(_StubGeometry(positions), material ?? _pbr(1, 1, 1)),
);

Future<MeshData> _build(Iterable<Node> content, {int target = 128}) async =>
    (await StandInMesh.build(content, targetTriangles: target))!.data;

(Vector3, Vector3) _bounds(MeshData data) {
  final box = Aabb3.minMax(
    Vector3.all(double.infinity),
    Vector3.all(double.negativeInfinity),
  );
  for (final triangle in data.triangles) {
    for (final p in [triangle.pa, triangle.pb, triangle.pc]) {
      box.hullPoint(p);
    }
  }
  return (box.min, box.max);
}

/// Six times the volume enclosed; positive when front faces are outside.
double _volume(MeshData data) {
  var sum = 0.0;
  for (final t in data.triangles) {
    sum += t.pa.dot(t.pb.cross(t.pc));
  }
  return sum / 6;
}

void _expectNear(Vector3 actual, Vector3 expected, double tolerance) => expect(
  actual.distanceTo(expected),
  lessThan(tolerance),
  reason: '$actual is not $expected',
);

/// The colors of the vertices whose normal is closest to [direction].
List<Vector3> _colorsFacing(MeshData data, Vector3 direction) => [
  for (var v = 0; v < data.vertexCount; v++)
    if (Vector3.array(data.normals!, v * 3).dot(direction) > 0.8)
      Vector3.array(data.colors!, v * 4),
];

void main() {
  test('simplifies to the target and keeps a box a box', () async {
    final data = await _build([
      _node(_box(Vector3(2, 0, 0), Vector3(12, 5, 8), cuts: 30)),
    ]);
    expect(data.triangleCount, inInclusiveRange(12, 128));
    final (min, max) = _bounds(data);
    _expectNear(min, Vector3(2, 0, 0), 0.05);
    _expectNear(max, Vector3(12, 5, 8), 0.05);
    expect(_volume(data), closeTo(400, 4));
    // Flat sides stay flat and edges sharp: every normal is along an axis.
    for (var v = 0; v < data.vertexCount; v++) {
      final n = Vector3.array(data.normals!, v * 3);
      expect(
        math.max(n.x.abs(), math.max(n.y.abs(), n.z.abs())),
        greaterThan(0.99),
      );
    }
  });

  test('a finer target gives a closer shape', () async {
    final ball = [_node(_sphere(Vector3(5, 5, 5), 3, 24))];
    final volume = 4 / 3 * math.pi * 27;
    final coarse = await _build(ball, target: 60);
    final fine = await _build(ball, target: 800);
    expect(coarse.triangleCount, lessThanOrEqualTo(60));
    expect(fine.triangleCount, inInclusiveRange(300, 800));
    expect(_volume(fine), closeTo(volume, volume * 0.1));
    expect(
      (_volume(fine) - volume).abs(),
      lessThan((_volume(coarse) - volume).abs()),
    );
  });

  test('leaves what is simple enough exactly as it is', () async {
    final data = await _build([_node(_box(Vector3.zero(), Vector3(1, 2, 3)))]);
    expect(data.triangleCount, 12);
    expect(data.vertexCount, 24);
    final (min, max) = _bounds(data);
    expect(min, Vector3.zero());
    expect(max, Vector3(1, 2, 3));
    expect(_volume(data), closeTo(6, 1e-5));
  });

  test('lines up with content that is moved, turned, and mirrored', () async {
    for (final cuts in [1, 20]) {
      final box = _box(Vector3(1, 0, 0), Vector3(5, 2, 3), cuts: cuts);
      final outer = Matrix4.translation(Vector3(10, 0, -4))
        ..rotateY(math.pi / 2);
      final inner = Matrix4.diagonal3(Vector3(-2, 1, 1));
      final data = await _build([
        Node(localTransform: outer)..add(_node(box, at: inner)),
      ]);
      // x from -10 to -2 after the mirror, and a quarter turn takes x to -z.
      final (min, max) = _bounds(data);
      _expectNear(min, Vector3(10, 0, -2), 0.05);
      _expectNear(max, Vector3(13, 2, 6), 0.05);
      expect(_volume(data), closeTo(48, 1), reason: '$cuts cuts');
      expect(data.findWindingIssues(), isEmpty);
    }
  });

  test('follows a geometry that winds the other way', () async {
    final positions = _box(Vector3.zero(), Vector3.all(2));
    for (var i = 0; i < positions.length; i += 9) {
      for (var c = 0; c < 3; c++) {
        final swapped = positions[i + 3 + c];
        positions[i + 3 + c] = positions[i + 6 + c];
        positions[i + 6 + c] = swapped;
      }
    }
    final node = _node(positions);
    expect(_volume(await _build([node])), closeTo(-8, 1e-4));
    node.mesh!.primitives.single.geometry.sourceWindingFlipped = true;
    expect(_volume(await _build([node])), closeTo(8, 1e-4));
  });

  test('keeps a crown of leaves too small to survive on their own', () async {
    final random = math.Random(1);
    final leaves = <double>[];
    for (var i = 0; i < 6000; i++) {
      final at =
          Vector3(
                random.nextDouble() - 0.5,
                random.nextDouble() - 0.5,
                random.nextDouble() - 0.5,
              ) *
              4 +
          Vector3(0, 8, 0);
      for (var c = 0; c < 3; c++) {
        leaves.addAll(
          (at +
                  Vector3(
                        random.nextDouble() - 0.5,
                        random.nextDouble() - 0.5,
                        random.nextDouble() - 0.5,
                      ) *
                      0.3)
              .storage,
        );
      }
    }
    final data = await _build([
      _node(
        _box(Vector3(-0.2, 0, -0.2), Vector3(0.2, 6, 0.2), cuts: 12),
        material: _pbr(0.3, 0.1, 0),
      ),
      _node(leaves, material: _pbr(0, 0.5, 0)),
    ]);
    expect(data.triangleCount, inInclusiveRange(30, 128));
    final (min, max) = _bounds(data);
    expect(min.y, closeTo(0, 0.3));
    expect(max.y, closeTo(10, 0.2));
    expect(max.x - min.x, closeTo(4, 0.4));
    // The crown is solid and green, and the trunk still thin.
    expect(_volume(data), greaterThan(30));
    for (final t in data.triangles) {
      final low = [t.pa, t.pb, t.pc].every((p) => p.y < 4);
      if (!low) continue;
      for (final p in [t.pa, t.pb, t.pc]) {
        expect(p.x.abs(), lessThan(0.4));
      }
    }
    final up = _colorsFacing(data, Vector3(0, 1, 0));
    expect(up, isNotEmpty);
    expect(up.any((c) => c.y > 0.4 && c.x < 0.05), isTrue);
  });

  test('something thin never vanishes', () async {
    final pole = _box(Vector3.zero(), Vector3(0.05, 10, 0.05), cuts: 20);
    for (final target in [12, 40, 200]) {
      final data = await _build([_node(pole)], target: target);
      expect(data.triangleCount, inInclusiveRange(12, target));
      final (min, max) = _bounds(data);
      _expectNear(min, Vector3.zero(), 0.01);
      _expectNear(max, Vector3(0.05, 10, 0.05), 0.01);
    }
  });

  test('gives each side its own color', () async {
    final roof = _box(Vector3(0, 4, 0), Vector3(8, 5, 8), cuts: 16);
    final house = _box(Vector3(0, 0, 0), Vector3(8, 4, 8), cuts: 16);
    final data = await _build([
      _node(house, material: _pbr(1, 1, 1)),
      _node(roof, material: _pbr(1, 0, 0)),
    ]);
    for (final color in _colorsFacing(data, Vector3(0, 1, 0))) {
      // Nothing of the wall's white, but some of the ceiling below.
      expect(color.x, closeTo(1, 0.01));
      expect(color.y, lessThan(0.6));
    }
    for (final color in _colorsFacing(data, Vector3(0, -1, 0))) {
      expect(color.x, closeTo(1, 0.01));
    }
  });

  test('colors do not run around an edge', () async {
    const cuts = 16;
    final box = _box(Vector3.zero(), Vector3.all(4), cuts: cuts);
    final perSide = box.length ~/ 6;
    final colors = [
      for (var side = 0; side < 6; side++)
        Vector3(
          (side & 1).toDouble(),
          (side >> 1 & 1).toDouble(),
          (side >> 2).toDouble(),
        ),
    ];
    final data = await _build([
      for (var side = 0; side < 6; side++)
        _node(
          box.sublist(side * perSide, (side + 1) * perSide),
          material: _pbr(colors[side].x, colors[side].y, colors[side].z),
        ),
    ]);
    expect(data.triangleCount, lessThanOrEqualTo(128));
    for (var side = 0; side < 6; side++) {
      // The sides come in the order -x, x, -y, y, -z, z.
      final direction = Vector3.zero()..[side ~/ 2] = side.isEven ? -1 : 1;
      final found = _colorsFacing(data, direction);
      expect(found, isNotEmpty);
      for (final color in found) {
        _expectNear(color, colors[side], 0.01);
      }
    }
  });

  test('multiplies base and vertex colors', () async {
    final positions = _box(Vector3.zero(), Vector3.all(1));
    final node = Node(
      mesh: Mesh(
        _StubGeometry(
          positions,
          colors: [
            for (var i = 0; i < positions.length ~/ 3; i++) ...[0.5, 1, 0, 1],
          ],
        ),
        _pbr(0.8, 0.5, 1),
      ),
    );
    var data = await _build([node]);
    _expectNear(Vector3.array(data.colors!), Vector3(0.4, 0.5, 0), 1e-5);
    final material =
        node.mesh!.primitives.single.material as PhysicallyBasedMaterial;
    material.vertexColorWeight = 0.5;
    data = await _build([node]);
    _expectNear(Vector3.array(data.colors!), Vector3(0.6, 0.5, 0.5), 1e-5);
    material.vertexColorWeight = 0;
    data = await _build([node]);
    _expectNear(Vector3.array(data.colors!), Vector3(0.8, 0.5, 1), 1e-5);
  });

  test('custom materials are gray unless the app knows better', () async {
    final custom = _StubMaterial();
    final content = [
      _node(_box(Vector3.zero(), Vector3.all(1)), material: custom),
    ];
    var made = await StandInMesh.build(content);
    _expectNear(
      Vector3.array(made!.data.colors!),
      Vector3.all(kStandInUnknownColor),
      1e-6,
    );
    made = await StandInMesh.build(
      content,
      colorOf: (material) =>
          identical(material, custom) ? Vector4(0, 0.5, 1, 1) : null,
    );
    _expectNear(Vector3.array(made!.data.colors!), Vector3(0, 0.5, 1), 1e-6);
  });

  test('takes instances, and leaves out what is not to be seen', () async {
    final cube = _box(Vector3.zero(), Vector3.all(1));
    final instances = InstancedMesh(
      geometry: _StubGeometry(cube),
      material: _pbr(1, 1, 1),
    )..addInstance(Matrix4.translation(Vector3(4, 0, 0)));
    final nested = tagLazyInstance(
      Node(name: 'nested'),
      PrefabInstanceSpec(source: const AssetRef('x'), load: LoadPolicy.lazy),
    )..add(_node(cube, at: Matrix4.translation(Vector3(0, 50, 0))));
    final data = await _build([
      Node()..addComponent(InstancedMeshComponent(instances)),
      _node(cube),
      _node(cube, at: Matrix4.translation(Vector3(20, 0, 0)))..visible = false,
      _node(
        cube,
        material: _pbr(1, 1, 1, 0.2),
        at: Matrix4.translation(Vector3(0, 0, 30)),
      ),
      Node(mesh: Mesh(_StubGeometry.unreadable(), _pbr(1, 1, 1))),
      nested,
    ]);
    expect(data.triangleCount, 24);
    expect(_bounds(data).$2, Vector3(5, 1, 1));
  });

  test('nothing solid makes no mesh', () async {
    expect(await StandInMesh.build([Node()]), isNull);
    expect(await StandInMesh.build(const []), isNull);
    expect(
      await StandInMesh.build([
        _node([0, 0, 0, 1, 1, 1, 2, 2, 2]),
        _node([double.nan, 0, 0, 1, 1, 0, 2, 0, 2]),
      ]),
      isNull,
    );
    expect(
      () => StandInMesh.build([Node()], targetTriangles: 3),
      throwsArgumentError,
    );
  });

  test('broken triangles do not spoil the rest', () async {
    final box = _box(Vector3.zero(), Vector3.all(1));
    final data = await _build([
      _node([
        ...[double.nan, 0, 0, 1, 1, 0, 2, 0, 2],
        ...[double.infinity, 0, 0, 1, 1, 0, 2, 0, 2],
        ...[0, 0, 0, 90, 90, 90, 90, 90, 90],
        ...box,
      ]),
    ]);
    expect(data.triangleCount, 12);
    expect(data.positions.every((value) => value.isFinite), isTrue);
    expect(_bounds(data).$2, Vector3.all(1));
  });

  test('sides seen from behind stay visible', () async {
    final leaf = _node([0, 0, 0, 1, 0, 0, 0, 1, 0]);
    expect((await StandInMesh.build([leaf]))!.doubleSided, isFalse);
    leaf.mesh!.primitives.single.material.doubleSided = true;
    expect((await StandInMesh.build([leaf]))!.doubleSided, isTrue);
  });

  group('textures', () {
    // Left half red, right half green, as sRGB, with the green cut away in the
    // top half.
    const size = 128;
    final pixels = Uint8List(size * size * 4);
    for (var y = 0; y < size; y++) {
      for (var x = 0; x < size; x++) {
        final isLeft = x < size / 2;
        pixels.setAll((y * size + x) * 4, [
          isLeft ? 255 : 0,
          isLeft ? 0 : 188,
          0,
          !isLeft && y < size / 2 ? 0 : 255,
        ]);
      }
    }

    MeshData draw(StandInImage image, double u, {bool blended = false}) =>
        simplifyStandIn(
          StandInSource(
            meshes: [
              StandInSourceMesh(
                positions: Float32List.fromList([0, 0, 0, 1, 0, 0, 0, 1, 0]),
                texCoords: Float32List.fromList([
                  for (final v in [0.7, 0.8, 0.9]) ...[u, v],
                ]),
              ),
            ],
            parts: [
              StandInPart(
                0,
                0,
                Float32List.fromList(Matrix4.identity().storage),
              ),
            ],
            surfaces: [
              StandInSurface(
                color: const [1, 1, 1, 1],
                image: 0,
                isBlended: blended,
              ),
            ],
            images: [image],
            doubleSided: false,
            targetTriangles: 128,
          ),
        )!;

    Vector3 colorAt(StandInImage image, double u) =>
        Vector3.array(draw(image, u).colors!);

    test('are looked up where the vertices are, in linear light', () {
      final image = StandInImage.rgba8(pixels, size, size);
      _expectNear(colorAt(image, 0.2), Vector3(1, 0, 0), 0.01);
      _expectNear(colorAt(image, 0.8), Vector3(0, 0.503, 0), 0.01);
      // Repeats.
      _expectNear(colorAt(image, -2.2), Vector3(0, 0.503, 0), 0.01);
    });

    test('are read from the engine\'s KTX2 files', () {
      final image = StandInImage.ktx2(
        encodeImageToKtx2Bytes(pixels, size, size, generateMips: true),
      );
      _expectNear(colorAt(image, 0.2), Vector3(1, 0, 0), 0.1);
      _expectNear(colorAt(image, 0.8), Vector3(0, 0.503, 0), 0.1);
    });

    test('that cannot be read leave the surface gray', () {
      for (final image in [
        StandInImage.ktx2(Uint8List(3)),
        StandInImage.rgba8(Uint8List(4), 9, 9),
      ]) {
        _expectNear(colorAt(image, 0.2), Vector3.all(0.25), 1e-6);
      }
    });

    test('come from the scene file', () async {
      final document = SceneDocument();
      TextureResource texture(String format, Uint8List? bytes) =>
          TextureResource(
            document.newId(),
            payload: document
                .addPayload(
                  PayloadSpec(
                    document.newId(),
                    encoding: PayloadEncoding.image,
                    format: format,
                    width: size,
                    height: size,
                    bytes: bytes,
                  ),
                )
                .id,
          );

      // A view into a larger file, as payloads are.
      final file = Uint8List(pixels.length + 100)..setAll(100, pixels);
      final raw = await readStandInImage(
        document,
        texture('rgba8', Uint8List.sublistView(file, 100)),
      );
      expect(raw.bytes, pixels);
      expect(raw.bytes.buffer.lengthInBytes, pixels.length);
      expect((raw.width, raw.height), (size, size));

      final dropped = await readStandInImage(document, texture('rgba8', null));
      expect(dropped.bytes, isEmpty);
      final damaged = await readStandInImage(
        document,
        texture('png', Uint8List(8)),
      );
      expect(damaged.bytes, isEmpty);
    });
  });

  test('saves to a scene file', () async {
    final made = (await StandInMesh.build([
      _node(
        _sphere(Vector3.zero(), 2, 12),
        material: UnlitMaterial()..baseColorFactor = Vector4(0, 1, 0, 1),
      ),
    ]))!;
    expect(made.isUnlit, isTrue);
    final document = readFsceneb(made.toFsceneb());
    final node = document.node(document.rootNodes.single.id)!;
    final mesh = node.components.single.properties;
    final geometry =
        document.resource((mesh['geometry']! as ResourceRefValue).id)!
            as GeometryResource;
    final material =
        document.resource((mesh['material']! as ResourceRefValue).id)!
            as MaterialResource;
    expect(material.type, 'unlit');

    final vertices = document.payload(geometry.vertices!)!;
    expect(vertices.layout, InterleavedLayoutAdapter.unskinnedSoaLayout);
    final streams = InterleavedLayoutAdapter.sliceUnskinnedStreams(
      Uint8List.fromList(vertices.bytes!),
      made.data.vertexCount,
    );
    expect(Float32List.sublistView(streams.position), made.data.positions);
    expect(Float32List.sublistView(streams.normal), made.data.normals);
    expect(Float32List.sublistView(streams.color), made.data.colors);
    final indices = document.payload(geometry.indices!)!;
    expect(indices.format, 'uint16');
    expect(
      Uint16List.sublistView(Uint8List.fromList(indices.bytes!)),
      made.data.indices,
    );
  });

  test('large content comes down to the target too', () async {
    final data = await _build([_node(_sphere(Vector3.zero(), 5, 92))]);
    expect(data.triangleCount, inInclusiveRange(60, 128));
    expect(_volume(data), closeTo(4 / 3 * math.pi * 125, 60));
  });
}
