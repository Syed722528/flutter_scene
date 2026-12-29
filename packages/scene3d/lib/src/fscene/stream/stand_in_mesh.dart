import 'dart:typed_data';

import 'package:scene/scene.dart';
import 'package:scene_core/src/base/foundation.dart';
import 'package:scene_core/src/gpu/gpu.dart' as gpu;
import 'package:vector_math/vector_math.dart';

import 'package:scene3d/src/asset_helpers.dart';
import 'package:scene3d/src/components/instanced_mesh_component.dart';
import 'package:scene3d/src/components/mesh_component.dart';
import 'package:scene3d/src/fscene/realize/lazy_subtree.dart';
import 'package:scene3d/src/fscene/realize/resource_origin.dart';
import 'package:scene3d/src/fscene/stream/stand_in_simplify.dart';
import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene3d/src/geometry/geometry.dart';
import 'package:scene3d/src/geometry/interleaved_layout.dart';
import 'package:scene3d/src/geometry/mesh_data.dart';
import 'package:scene3d/src/geometry/mesh_geometry.dart';
import 'package:scene3d/src/light.dart' show ShadowCastingMode;
import 'package:scene3d/src/material/material.dart';
import 'package:scene3d/src/material/physically_based_material.dart';
import 'package:scene3d/src/material/unlit_material.dart';
import 'package:scene3d/src/mesh.dart';
import 'package:scene3d/src/node.dart';
import 'package:scene3d/src/texture/encoded_image.dart';
import 'package:scene3d/src/texture/texture2d.dart';
import 'package:scene3d/src/texture/web_time_slicer.dart';

/// A low-detail version of some content, made from it: one geometry with one
/// material, and the colors of the original baked into its vertices.
///
/// There are three moments to [build] one for a `SubtreeStandIns`:
///
///  * Ahead of time, in a tool or a debug build of the app. Save [toFsceneb]
///    with the app's assets and load that at startup. Players then never wait
///    for it, and see it from the first frame.
///  * At startup, from a prefab loaded for the purpose:
///    `build((await loadScene('house.fscene')).children)`.
///  * Once the first copy of a prefab has streamed in, which costs no extra
///    loading, but leaves the distance empty until then:
///
/// ```dart
/// final meshes = <AssetRef, Mesh>{};
/// final started = <AssetRef>{};
/// final standIns = SubtreeStandIns(
///   meshFor: (placeholder) => meshes[lazyInstanceOf(placeholder)!.source],
/// );
/// final streaming = SubtreeStreamingComponent(
///   loadDistance: 150,
///   standIns: standIns,
///   onShown: (placeholder) async {
///     final prefab = lazyInstanceOf(placeholder)!.source;
///     if (!started.add(prefab)) return;
///     final standIn = await StandInMesh.build(placeholder.children);
///     if (standIn == null) return;
///     meshes[prefab] = standIn.toMesh();
///     standIns.refresh();
///   },
/// );
/// ```
/// {@category Assets and loading}
class StandInMesh {
  StandInMesh._(this.data, {required this.doubleSided, required this.isUnlit});

  /// The geometry, with a linear color for each vertex.
  final MeshData data;

  /// Whether both sides are drawn, as something in the content needs it.
  final bool doubleSided;

  /// Whether lighting is ignored, as all of the content does.
  final bool isUnlit;

  /// Builds a stand-in of about [targetTriangles] or fewer for [content], the
  /// nodes that go under a placeholder, in the placeholder's space.
  ///
  /// Reading the content happens here, within [budget], and the rest on a
  /// background isolate (on the web, in one go between frames). Returns null
  /// when there is nothing solid to show.
  ///
  /// Takes every visible mesh, instanced ones included, that the engine keeps
  /// vertex data of. Skinned meshes are taken in their bind pose, and content
  /// of placeholders inside is left out, as those have stand-ins of their own.
  /// Mostly transparent surfaces are left out too.
  ///
  /// Colors come from the base color, texture, and vertex colors of the
  /// built-in materials. A texture can be read if it came with a scene file;
  /// one from elsewhere, and a custom material, turns gray unless [colorOf]
  /// returns a linear color for its material. Light a surface gives off is not
  /// kept.
  static Future<StandInMesh?> build(
    Iterable<Node> content, {
    int targetTriangles = 128,
    Vector4? Function(Material material)? colorOf,
    StreamingBudget? budget,
  }) async {
    if (targetTriangles < kStandInLeastTriangles) {
      throw ArgumentError.value(
        targetTriangles,
        'targetTriangles',
        'must be at least $kStandInLeastTriangles',
      );
    }
    // All of the graph is read before the first wait, so it does not matter if
    // the content is unloaded meanwhile.
    final collector = _Collector(colorOf);
    for (final node in content) {
      collector.addNode(node, Matrix4.identity());
    }
    if (collector.parts.isEmpty) return null;

    final meshes = <StandInSourceMesh>[];
    for (final geometry in collector.geometries.keys) {
      if (budget != null && budget.isSpent) await budget.nextFrame();
      final mesh = geometry.extractMeshData();
      meshes.add(
        StandInSourceMesh(
          positions: mesh.positions,
          indices: mesh.indices,
          texCoords: mesh.texCoords,
          texCoords1: mesh.texCoords1,
          colors: mesh.colors,
          windingFlipped: geometry.sourceWindingFlipped,
        ),
      );
    }
    final images = [
      for (final texture in collector.textures.keys) await _imageOf(texture),
    ];
    final materials = collector.materials.keys;
    final doubleSided = materials.any((material) => material.doubleSided);
    final data = await computeOrSlice(
      simplifyStandIn,
      StandInSource(
        meshes: meshes,
        parts: collector.parts,
        surfaces: collector.surfaces,
        images: images,
        doubleSided: doubleSided,
        targetTriangles: targetTriangles,
      ),
      budget: budget,
    );
    if (data == null) return null;
    return StandInMesh._(
      data,
      doubleSided: doubleSided,
      isUnlit: materials.every((material) => material is UnlitMaterial),
    );
  }

  static const double _roughness = 0.9;

  /// Uploads this as a mesh. Do it once and use the result for every copy.
  Mesh toMesh() {
    final material = isUnlit
        ? UnlitMaterial()
        : (PhysicallyBasedMaterial()
            ..metallicFactor = 0
            ..roughnessFactor = _roughness);
    material.doubleSided = doubleSided;
    return Mesh(
      MeshGeometry.fromMeshData(data, retainCpuData: false),
      material,
    );
  }

  /// This as a `.fsceneb` file with a single node, to ship with the app.
  ///
  /// Load it as any scene, and take the mesh:
  /// `(await loadScene('house_far.fsceneb')).children.single.mesh`.
  Uint8List toFsceneb() {
    final document = SceneDocument();
    final vertexBytes = InterleavedLayoutAdapter.concatUnskinnedStreams(
      InterleavedLayoutAdapter.unskinnedAttributeStreams(
        positions: data.positions,
        vertexCount: data.vertexCount,
        normals: data.normals,
        colors: data.colors,
      ),
    );
    final vertices = document.addPayload(
      PayloadSpec(
        document.newId(),
        encoding: PayloadEncoding.vertexBuffer,
        layout: InterleavedLayoutAdapter.unskinnedSoaLayout,
        length: vertexBytes.length,
        bytes: vertexBytes,
      ),
    );
    final packed = InterleavedLayoutAdapter.packIndices(data.indices!);
    final indices = document.addPayload(
      PayloadSpec(
        document.newId(),
        encoding: PayloadEncoding.indexBuffer,
        format: packed.is32Bit ? 'uint32' : 'uint16',
        length: packed.bytes.length,
        bytes: packed.bytes,
      ),
    );
    final geometry = document.addResource(
      GeometryResource(
        document.newId(),
        vertices: vertices.id,
        indices: indices.id,
      ),
    );
    final material = document.addResource(
      MaterialResource(
        document.newId(),
        type: isUnlit ? 'unlit' : 'physicallyBased',
        properties: {
          if (!isUnlit) ...{
            'metallic': const DoubleValue(0),
            'roughness': const DoubleValue(_roughness),
          },
          'doubleSided': BoolValue(doubleSided),
        },
      ),
    );
    document
        .createNode(name: 'stand-in', root: true)
        .components
        .add(
          ComponentSpec(
            'mesh',
            properties: {
              'geometry': ResourceRefValue(geometry.id),
              'material': ResourceRefValue(material.id),
            },
          ),
        );
    return writeFsceneb(document);
  }
}

/// Finds what to build a stand-in from, each geometry, material, and texture
/// once. Reads no vertices yet.
class _Collector {
  _Collector(this.colorOf);

  final Vector4? Function(Material material)? colorOf;

  final List<StandInPart> parts = [];
  final List<StandInSurface> surfaces = [];

  // Each with its number in the order they were found.
  final Map<Geometry, int> geometries = Map.identity();
  final Map<Material, int> materials = Map.identity();
  final Map<gpu.Texture?, int> textures = Map.identity();

  void addNode(Node node, Matrix4 parent) {
    if (!node.visible || lazyInstanceOf(node) != null) return;
    final transform = parent.multiplied(node.localTransform);
    if (node.shadowCastingMode != ShadowCastingMode.shadowsOnly) {
      for (final component in node.getComponents<MeshComponent>()) {
        for (final primitive in component.mesh.primitives) {
          if (!primitive.visible) continue;
          _addPart(primitive.geometry, primitive.material, transform);
        }
      }
      for (final component in node.getComponents<InstancedMeshComponent>()) {
        final mesh = component.instancedMesh;
        for (final instance in mesh.instances) {
          _addPart(
            mesh.geometry,
            mesh.material,
            transform.multiplied(instance),
          );
        }
      }
    }
    for (final child in node.children) {
      addNode(child, transform);
    }
  }

  void _addPart(Geometry geometry, Material material, Matrix4 transform) {
    if (!geometry.isReadable ||
        geometry.primitiveType != gpu.PrimitiveType.triangle ||
        material.drawsNothing ||
        material is PhysicallyBasedMaterial && material.transmission > 0.5) {
      return;
    }
    parts.add(
      StandInPart(
        geometries[geometry] ??= geometries.length,
        materials[material] ??= _addSurface(material),
        Float32List.fromList(transform.storage),
      ),
    );
  }

  int _addSurface(Material material) {
    final known = colorOf?.call(material);
    surfaces.add(
      known != null
          ? StandInSurface(color: known.storage.toList(), vertexColorWeight: 0)
          : switch (material) {
              PhysicallyBasedMaterial() => _surface(
                material,
                material.baseColorFactor,
                material.baseColorTexture,
                material.baseColorTextureTransform,
                material.baseColorTextureTexCoord,
                material.vertexColorWeight,
              ),
              UnlitMaterial() => _surface(
                material,
                material.baseColorFactor,
                material.baseColorTexture,
                material.baseColorTextureTransform,
                material.baseColorTextureTexCoord,
                material.vertexColorWeight,
              ),
              _ => StandInSurface(
                color: const [
                  kStandInUnknownColor,
                  kStandInUnknownColor,
                  kStandInUnknownColor,
                  1,
                ],
              ),
            },
    );
    return surfaces.length - 1;
  }

  StandInSurface _surface(
    Material material,
    Vector4 color,
    TextureSource? texture,
    TextureTransform transform,
    int texCoord,
    double vertexColorWeight,
  ) => StandInSurface(
    color: color.storage.toList(),
    vertexColorWeight: vertexColorWeight,
    image: texture == null
        ? null
        : textures[texture.sampledTexture] ??= textures.length,
    texCoord: texCoord,
    uvTransform: [
      transform.offset.x,
      transform.offset.y,
      transform.scale.x,
      transform.scale.y,
      transform.rotation,
    ],
    isBlended: !material.isOpaque(),
  );
}

/// A texture nothing can be read from.
final StandInImage _unreadable = StandInImage.rgba8(Uint8List(0), 0, 0);

/// Reads [texture] back from the scene file it came with, since the GPU's copy
/// is out of reach.
Future<StandInImage> _imageOf(gpu.Texture? texture) async {
  final origin = texture == null ? null : resourceOrigin(texture);
  final resource = origin?.document.resource(origin.resourceId);
  return resource is TextureResource
      ? readStandInImage(origin!.document, resource)
      : _unreadable;
}

/// The image [resource] of [document] holds, empty if it cannot be read.
@visibleForTesting
Future<StandInImage> readStandInImage(
  SceneDocument document,
  TextureResource resource,
) async {
  try {
    final payload = resource.payload == null
        ? null
        : document.payload(resource.payload!);
    final bytes = resource.asset == null
        ? payload?.bytes
        : await bytesFromAsset(resource.asset!.key);
    if (bytes == null) return _unreadable;
    switch (payload?.format) {
      case 'rgba8':
        return StandInImage.rgba8(
          _compact(bytes),
          payload!.width ?? 0,
          payload.height ?? 0,
        );
      case 'ktx2':
        return StandInImage.ktx2(_compact(bytes));
    }
    // The platform's codecs run off this thread, but only from here.
    final image = await decodeEncodedImage(bytes, maxSize: 64);
    try {
      final pixels = await gpu.gpuHost.readImage(
        image,
        format: gpu.HostImageFormat.rawStraightRgba,
      );
      if (pixels == null) return _unreadable;
      final (width, height) = gpu.gpuHost.imageSize(image);
      return StandInImage.rgba8(
        pixels.buffer.asUint8List(pixels.offsetInBytes, pixels.lengthInBytes),
        width,
        height,
      );
    } finally {
      gpu.gpuHost.disposeImage(image);
    }
  } catch (_) {
    // Gone or damaged. The realizer has already reported it.
    return _unreadable;
  }
}

/// [bytes] in a buffer of their own. Sending a view to an isolate copies all of
/// the file behind it.
Uint8List _compact(Uint8List bytes) =>
    bytes.lengthInBytes == bytes.buffer.lengthInBytes
    ? bytes
    : Uint8List.fromList(bytes);
