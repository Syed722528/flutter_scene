// Builds the geometry of a stand-in from the triangles of the content it stands
// in for. Pure Dart over data that can be sent to an isolate, no GPU.

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:scene3d/src/geometry/mesh_data.dart';
import 'package:scene3d/src/texture/basisu/basis_ktx2.dart';
import 'package:scene3d/src/texture/ktx2/ktx2.dart';
import 'package:scene3d/src/texture/ktx2_image.dart';

/// Everything [simplifyStandIn] works from.
class StandInSource {
  StandInSource({
    required this.meshes,
    required this.parts,
    required this.surfaces,
    required this.images,
    required this.doubleSided,
    required this.targetTriangles,
  });

  final List<StandInSourceMesh> meshes;
  final List<StandInPart> parts;
  final List<StandInSurface> surfaces;
  final List<StandInImage> images;

  /// Whether both sides of the result are drawn, so that a triangle need not be
  /// kept once for each.
  final bool doubleSided;

  final int targetTriangles;
}

/// The triangles of one geometry.
class StandInSourceMesh {
  StandInSourceMesh({
    required this.positions,
    this.indices,
    this.texCoords,
    this.texCoords1,
    this.colors,
    this.windingFlipped = false,
  });

  final Float32List positions;
  final List<int>? indices;
  final Float32List? texCoords;
  final Float32List? texCoords1;
  final Float32List? colors;

  /// Whether front faces wind clockwise.
  final bool windingFlipped;
}

/// One use of a mesh, by indices into [StandInSource.meshes] and
/// [StandInSource.surfaces].
class StandInPart {
  StandInPart(this.mesh, this.surface, this.transform);

  final int mesh;
  final int surface;

  /// The column-major matrix that places it.
  final Float32List transform;
}

/// What decides a surface's color.
class StandInSurface {
  StandInSurface({
    required this.color,
    this.vertexColorWeight = 1,
    this.image,
    this.texCoord = 0,
    this.uvTransform = const [0, 0, 1, 1, 0],
    this.isBlended = false,
  });

  /// Linear RGBA.
  final List<double> color;
  final double vertexColorWeight;

  /// The color texture, an index into [StandInSource.images].
  final int? image;
  final int texCoord;

  /// Offset (2), scale (2), and rotation.
  final List<double> uvTransform;

  /// Whether alpha makes it see-through, rather than cutting holes.
  final bool isBlended;
}

/// A color texture as its file holds it.
class StandInImage {
  /// Straight RGBA8 pixels, sRGB-encoded.
  StandInImage.rgba8(this.bytes, this.width, this.height);

  /// A KTX2 file.
  StandInImage.ktx2(this.bytes) : width = null, height = null;

  final Uint8List bytes;
  final int? width;
  final int? height;
}

/// The linear value used where a color cannot be read, a medium gray.
const double kStandInUnknownColor = 0.25;

/// The fewest triangles worth asking for, which is what a box takes.
const int kStandInLeastTriangles = 12;

/// Merges and simplifies [source] into one mesh with a color for each vertex,
/// or null when there is nothing solid in it.
///
/// Vertices are snapped together on a grid, the finest one that keeps the
/// result within the target. Each group of them becomes one vertex, put where
/// it is closest to the planes of the faces around it, so walls stay flat and
/// corners stay sharp. This needs nothing of the input: no closed surfaces, no
/// shared vertices, no texture layout.
///
/// Its known weakness is parts smaller than a grid cell. They vanish, or join
/// into a tangle where they happen to cross between cells, which ruins every
/// tree. So those are taken out first, and a cell that holds a good deal of them
/// is drawn as a block shrunk to its contents.
MeshData? simplifyStandIn(StandInSource source) {
  assert(source.targetTriangles >= kStandInLeastTriangles);
  final soup = _Soup.of(source);
  if (soup.triangleCount == 0) return null;
  if (soup.triangleCount <= source.targetTriangles) {
    return _assemble(soup, _Cells.welded(soup), source.doubleSided);
  }
  // A single cell always gives a box around everything. From there on the count
  // grows with the resolution for all practical purposes, except that something
  // thin may have nothing left at the coarse end.
  var cells = _Cells.grid(soup, 1);
  var low = 2;
  var high = _Cells.maxResolution;
  while (low <= high) {
    final middle = (low + high) >> 1;
    final candidate = _Cells.grid(soup, middle);
    final count = candidate.countTriangles(soup, source.doubleSided);
    if (count <= source.targetTriangles) {
      if (count > 0) cells = candidate;
      low = middle + 1;
    } else {
      high = middle - 1;
    }
  }
  return _assemble(soup, cells, source.doubleSided);
}

/// All triangles in one space, each corner with its color.
class _Soup {
  _Soup(this.positions, this.triangles, this.colors, this.triangleCount) {
    for (var axis = 0; axis < 3; axis++) {
      var low = double.infinity;
      var high = double.negativeInfinity;
      for (var i = 0; i < triangleCount * 3; i++) {
        final at = positions[triangles[i] * 3 + axis];
        low = math.min(low, at);
        high = math.max(high, at);
      }
      min[axis] = low;
      size[axis] = high - low;
    }
  }

  factory _Soup.of(StandInSource source) {
    final images = [
      for (final image in source.images) _SmallImage.tryDecode(image),
    ];
    final parts = [
      for (final part in source.parts)
        if (_isSolid(source.surfaces[part.surface], images)) part,
    ];
    var vertexCount = 0;
    var triangleCount = 0;
    for (final part in parts) {
      final mesh = source.meshes[part.mesh];
      vertexCount += mesh.positions.length ~/ 3;
      triangleCount +=
          (mesh.indices?.length ?? mesh.positions.length ~/ 3) ~/ 3;
    }
    final positions = Float32List(vertexCount * 3);
    final triangles = Uint32List(triangleCount * 3);
    final colors = Float32List(triangleCount * 9);

    var vertexBase = 0;
    var written = 0;
    final normal = Float64List(3);
    for (final part in parts) {
      final mesh = source.meshes[part.mesh];
      final m = part.transform;
      final from = mesh.positions;
      for (var i = 0; i < from.length; i += 3) {
        final x = from[i], y = from[i + 1], z = from[i + 2];
        final o = vertexBase * 3 + i;
        positions[o] = m[0] * x + m[4] * y + m[8] * z + m[12];
        positions[o + 1] = m[1] * x + m[5] * y + m[9] * z + m[13];
        positions[o + 2] = m[2] * x + m[6] * y + m[10] * z + m[14];
      }
      final determinant =
          m[0] * (m[5] * m[10] - m[9] * m[6]) -
          m[4] * (m[1] * m[10] - m[9] * m[2]) +
          m[8] * (m[1] * m[6] - m[5] * m[2]);
      // A mirror turns front faces into back faces.
      final flipped = mesh.windingFlipped != (determinant < 0);
      final painter = _Painter(
        mesh,
        source.surfaces[part.surface],
        source.surfaces[part.surface].image == null
            ? null
            : images[source.surfaces[part.surface].image!],
      );
      final indices = mesh.indices;
      final count = (indices?.length ?? from.length ~/ 3) ~/ 3;
      for (var t = 0; t < count; t++) {
        final a = indices?[t * 3] ?? t * 3;
        final b =
            indices?[t * 3 + (flipped ? 2 : 1)] ?? t * 3 + (flipped ? 2 : 1);
        final c =
            indices?[t * 3 + (flipped ? 1 : 2)] ?? t * 3 + (flipped ? 1 : 2);
        final area = _faceNormal(
          positions,
          vertexBase + a,
          vertexBase + b,
          vertexBase + c,
          normal,
        );
        // Also leaves out what is not a number.
        if (!(area > 0 && area.isFinite)) continue;
        triangles[written * 3] = vertexBase + a;
        triangles[written * 3 + 1] = vertexBase + b;
        triangles[written * 3 + 2] = vertexBase + c;
        painter.paint(a, b, c, colors, written * 9);
        written++;
      }
      vertexBase += from.length ~/ 3;
    }
    return _Soup(positions, triangles, colors, written);
  }

  // Glass and the like would become a wall.
  static bool _isSolid(StandInSurface surface, List<_SmallImage?> images) {
    if (!surface.isBlended) return true;
    final image = surface.image;
    final coverage = image == null ? 1.0 : images[image]?.coverage ?? 1.0;
    return surface.color[3] * coverage >= 0.5;
  }

  final Float32List positions;

  /// Three vertices each, counter-clockwise from the front.
  final Uint32List triangles;

  /// Linear RGB for each corner of each triangle.
  final Float32List colors;
  final int triangleCount;

  final Float64List min = Float64List(3);
  final Float64List size = Float64List(3);

  /// The same number for vertices at the same point.
  late final Int32List points = _findPoints();
  late final int pointCount;

  /// The longest side of the box around the connected piece each triangle
  /// belongs to.
  late final Float32List pieceSizes = _findPieceSizes();

  Int32List _findPoints() {
    final result = Int32List(positions.length ~/ 3);
    var slots = 16;
    while (slots < triangleCount * 6) {
      slots *= 2;
    }
    // An open-addressed table of vertices, as this sees every corner of the
    // content.
    final table = Int32List(slots)..fillRange(0, slots, -1);
    final key = Float32List(3);
    final bits = Uint32List.sublistView(key);
    var count = 0;
    for (var i = 0; i < triangleCount * 3; i++) {
      final v = triangles[i];
      for (var axis = 0; axis < 3; axis++) {
        // Adding zero turns negative zero into zero.
        key[axis] = positions[v * 3 + axis] + 0.0;
      }
      var hash = bits[0] ^ (bits[1] >> 3) ^ (bits[1] << 7) ^ (bits[2] << 13);
      hash = (hash ^ (bits[2] >> 5) ^ (hash >> 15)) & 0x3fffffff;
      var slot = (hash ^ (hash >> 11)) & (slots - 1);
      while (true) {
        final other = table[slot];
        if (other < 0) {
          table[slot] = v;
          result[v] = count++;
          break;
        }
        if (positions[other * 3] == key[0] &&
            positions[other * 3 + 1] == key[1] &&
            positions[other * 3 + 2] == key[2]) {
          result[v] = result[other];
          break;
        }
        slot = (slot + 1) & (slots - 1);
      }
    }
    pointCount = count;
    return result;
  }

  Float32List _findPieceSizes() {
    final points = this.points;
    final parents = Int32List(pointCount);
    for (var i = 0; i < parents.length; i++) {
      parents[i] = i;
    }
    int rootOf(int point) {
      while (parents[point] != point) {
        point = parents[point] = parents[parents[point]];
      }
      return point;
    }

    for (var t = 0; t < triangleCount; t++) {
      final root = rootOf(points[triangles[t * 3]]);
      parents[rootOf(points[triangles[t * 3 + 1]])] = root;
      parents[rootOf(points[triangles[t * 3 + 2]])] = root;
    }
    final boxes = Float32List(pointCount * 6);
    for (var i = 0; i < boxes.length; i++) {
      boxes[i] = i % 6 < 3 ? double.infinity : double.negativeInfinity;
    }
    for (var i = 0; i < triangleCount * 3; i++) {
      final v = triangles[i];
      final box = rootOf(points[v]) * 6;
      for (var axis = 0; axis < 3; axis++) {
        final at = positions[v * 3 + axis];
        if (at < boxes[box + axis]) boxes[box + axis] = at;
        if (at > boxes[box + axis + 3]) boxes[box + axis + 3] = at;
      }
    }
    final result = Float32List(triangleCount);
    for (var t = 0; t < triangleCount; t++) {
      final box = rootOf(points[triangles[t * 3]]) * 6;
      for (var axis = 0; axis < 3; axis++) {
        result[t] = math.max(
          result[t],
          boxes[box + axis + 3] - boxes[box + axis],
        );
      }
    }
    return result;
  }

  double get extent => math.max(size[0], math.max(size[1], size[2]));
}

/// Writes the unit normal of a triangle to [out] and returns its area.
double _faceNormal(Float32List p, int a, int b, int c, Float64List out) {
  a *= 3;
  b *= 3;
  c *= 3;
  final ux = p[b] - p[a], uy = p[b + 1] - p[a + 1], uz = p[b + 2] - p[a + 2];
  final vx = p[c] - p[a], vy = p[c + 1] - p[a + 1], vz = p[c + 2] - p[a + 2];
  final x = uy * vz - uz * vy, y = uz * vx - ux * vz, z = ux * vy - uy * vx;
  final length = math.sqrt(x * x + y * y + z * z);
  if (length > 0) {
    out[0] = x / length;
    out[1] = y / length;
    out[2] = z / length;
  }
  return length / 2;
}

/// Which of the six directions along the axes [normal] is closest to. Faces
/// that share a vertex but look different ways get a normal and a color each.
int _facing(Float64List normal) {
  final x = normal[0].abs(), y = normal[1].abs(), z = normal[2].abs();
  final axis = x >= y && x >= z ? 0 : (y >= z ? 1 : 2);
  return axis * 2 + (normal[axis] < 0 ? 1 : 0);
}

/// Samples what a surface looks like at the corners of its triangles.
class _Painter {
  _Painter(this.mesh, this.surface, this.image)
    : cos = math.cos(surface.uvTransform[4]),
      sin = math.sin(surface.uvTransform[4]),
      uvs = surface.texCoord == 1 ? mesh.texCoords1 : mesh.texCoords;

  final StandInSourceMesh mesh;
  final StandInSurface surface;
  final _SmallImage? image;
  final double cos;
  final double sin;
  final Float32List? uvs;

  // Where in a corner's third of the triangle its color is looked up, as the
  // weight of the corner itself. One point alone could hit a line or a seam.
  static const List<double> _spots = [0.9, 0.7, 0.5];

  final Float64List _color = Float64List(3);

  void paint(int a, int b, int c, Float32List out, int offset) {
    _paintCorner(a, b, c, out, offset);
    _paintCorner(b, c, a, out, offset + 3);
    _paintCorner(c, a, b, out, offset + 6);
  }

  void _paintCorner(int v, int next, int last, Float32List out, int offset) {
    final color = _color;
    if (surface.image == null) {
      color.fillRange(0, 3, 1);
    } else if (image == null || uvs == null) {
      color.fillRange(0, 3, kStandInUnknownColor);
    } else {
      color.fillRange(0, 3, 0);
      final uv = uvs!;
      final t = surface.uvTransform;
      for (final w in _spots) {
        final rest = (1 - w) / 2;
        final u = (uv[v * 2] * w + (uv[next * 2] + uv[last * 2]) * rest) * t[2];
        final y =
            (uv[v * 2 + 1] * w + (uv[next * 2 + 1] + uv[last * 2 + 1]) * rest) *
            t[3];
        image!.addSample(
          t[0] + cos * u + sin * y,
          t[1] - sin * u + cos * y,
          color,
        );
      }
      for (var i = 0; i < 3; i++) {
        color[i] /= _spots.length;
      }
    }
    final vertexColors = mesh.colors;
    final weight = vertexColors == null ? 0.0 : surface.vertexColorWeight;
    for (var i = 0; i < 3; i++) {
      final tint = weight == 0
          ? 1.0
          : 1 + (vertexColors![v * 4 + i] - 1) * weight;
      out[offset + i] = color[i] * surface.color[i] * tint;
    }
  }
}

/// A color texture shrunk to at most [maxSize], in linear light. Coarse on
/// purpose: a stand-in has a vertex where the content has hundreds of texels.
class _SmallImage {
  _SmallImage(this.width, this.height, this.rgb, this.coverage);

  static const int maxSize = 64;

  static _SmallImage? tryDecode(StandInImage image) {
    try {
      final width = image.width;
      final height = image.height;
      if (width != null && height != null) {
        return _shrink(image.bytes, width, height);
      }
      final file = readKtx2(image.bytes);
      final level = ktx2FirstLevelWithin(file, maxSize);
      if (isInternalKtx2(file)) {
        final decoded = decodeKtx2Level(file, level: level);
        return _shrink(decoded.rgba, decoded.width, decoded.height);
      }
      final decoded = decodeStandardKtx2(
        file,
        firstLevel: level,
        levelCount: 1,
      ).levels.first;
      return _shrink(decoded.pixels, decoded.width, decoded.height);
    } catch (_) {
      // Unsupported or damaged. The surface gets the color for unknown ones.
      return null;
    }
  }

  static _SmallImage? _shrink(Uint8List rgba, int width, int height) {
    if (width < 1 || height < 1 || rgba.length < width * height * 4) {
      return null;
    }
    final step = (math.max(width, height) / maxSize).ceil();
    final w = (width / step).ceil();
    final h = (height / step).ceil();
    final sums = Float64List(w * h * 4);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final i = (y * width + x) * 4;
        // By alpha, as cut away texels often hold a color of no meaning.
        final alpha = rgba[i + 3] / 255;
        final o = ((y ~/ step) * w + x ~/ step) * 4;
        sums[o] += _linear[rgba[i]] * alpha;
        sums[o + 1] += _linear[rgba[i + 1]] * alpha;
        sums[o + 2] += _linear[rgba[i + 2]] * alpha;
        sums[o + 3] += alpha;
      }
    }
    final whole = Float64List(4);
    for (var i = 0; i < sums.length; i++) {
      whole[i & 3] += sums[i];
    }
    final rgb = Float32List(w * h * 3);
    for (var i = 0; i < w * h; i++) {
      // A texel that is all cut away takes the color of the rest.
      final from = sums[i * 4 + 3] > 0 ? sums : whole;
      final o = identical(from, sums) ? i * 4 : 0;
      if (from[o + 3] == 0) continue;
      for (var c = 0; c < 3; c++) {
        rgb[i * 3 + c] = from[o + c] / from[o + 3];
      }
    }
    return _SmallImage(w, h, rgb, whole[3] / (width * height));
  }

  static final Float64List _linear = Float64List.fromList([
    for (var i = 0; i < 256; i++)
      i / 255 <= 0.04045
          ? i / 255 / 12.92
          : math.pow((i / 255 + 0.055) / 1.055, 2.4).toDouble(),
  ]);

  final int width;
  final int height;
  final Float32List rgb;

  /// The average alpha.
  final double coverage;

  void addSample(double u, double v, Float64List out) {
    if (!u.isFinite || !v.isFinite) return;
    final x = math.min(((u - u.floorToDouble()) * width).toInt(), width - 1);
    final y = math.min(((v - v.floorToDouble()) * height).toInt(), height - 1);
    final i = (y * width + x) * 3;
    out[0] += rgb[i];
    out[1] += rgb[i + 1];
    out[2] += rgb[i + 2];
  }
}

/// Groups of vertices that become one.
class _Cells {
  _Cells._(this.of, this.count, this.grid);

  /// Every vertex that is not exactly where another one is.
  factory _Cells.welded(_Soup soup) {
    final points = soup.points;
    return _Cells._(points, soup.pointCount, null);
  }

  /// The cells of a grid, [resolution] of them along its longest side.
  factory _Cells.grid(_Soup soup, int resolution) {
    final grid = _Grid(soup, resolution);
    final cells = Int32List(soup.positions.length ~/ 3);
    for (var i = 0; i < soup.triangleCount * 3; i++) {
      final v = soup.triangles[i];
      cells[v] = grid.cellAt(
        soup.positions[v * 3],
        soup.positions[v * 3 + 1],
        soup.positions[v * 3 + 2],
      );
    }
    return _Cells._(cells, grid.count, grid);
  }

  /// Three cell numbers of this grid still make an exact integer on the web.
  static const int maxResolution = 48;

  /// The cell of each vertex a triangle uses.
  final Int32List of;
  final int count;

  /// Null when welded.
  final _Grid? grid;

  /// Whether triangle [t] belongs to a piece too small to keep its shape.
  bool isDetail(_Soup soup, int t) {
    final grid = this.grid;
    return grid != null && soup.pieceSizes[t] < grid.cellSize;
  }

  int countTriangles(_Soup soup, bool doubleSided) {
    final kept = keptTriangles(soup, doubleSided);
    return kept.length + _Blocks(soup, this, kept.values).faceCount * 2;
  }

  /// A triangle for each three cells that one connects, by those cells.
  Map<int, int> keptTriangles(_Soup soup, bool doubleSided) {
    final kept = <int, int>{};
    for (var t = 0; t < soup.triangleCount; t++) {
      var a = of[soup.triangles[t * 3]];
      var b = of[soup.triangles[t * 3 + 1]];
      var c = of[soup.triangles[t * 3 + 2]];
      if (a == b || b == c || c == a || isDetail(soup, t)) continue;
      // The lowest one first. The order of the others says which side is the
      // front, which matters only when one side is drawn.
      while (a > b || a > c) {
        (a, b, c) = (b, c, a);
      }
      if (doubleSided && b > c) (b, c) = (c, b);
      kept.putIfAbsent((a * count + b) * count + c, () => t);
    }
    return kept;
  }
}

class _Grid {
  _Grid(_Soup soup, int resolution)
    : min = soup.min,
      cellSize = soup.extent / resolution,
      sides = [
        for (final size in soup.size)
          math.max(
            1,
            math.min(
              resolution,
              (size / soup.extent * resolution - 1e-6).ceil(),
            ),
          ),
      ];

  final Float64List min;
  final double cellSize;

  /// How many cells there are along each axis.
  final List<int> sides;

  int get count => sides[0] * sides[1] * sides[2];

  int cellAt(double x, double y, double z) =>
      _along(0, x) + sides[0] * (_along(1, y) + sides[1] * _along(2, z));

  int _along(int axis, double at) => math.min(
    math.max(((at - min[axis]) / cellSize).floor(), 0),
    sides[axis] - 1,
  );

  /// Where [cell] is along [axis].
  int coordinate(int cell, int axis) => switch (axis) {
    0 => cell % sides[0],
    1 => cell ~/ sides[0] % sides[1],
    _ => cell ~/ (sides[0] * sides[1]),
  };
}

/// The cells that would lose much of their surface, drawn as blocks.
class _Blocks {
  _Blocks(_Soup soup, this.cells, Iterable<int> kept) {
    final grid = cells.grid;
    if (grid == null) return;
    final touched = Uint8List(cells.count);
    for (final t in kept) {
      for (var i = 0; i < 3; i++) {
        touched[cells.of[soup.triangles[t * 3 + i]]] = 1;
      }
    }
    final area = Float64List(cells.count);
    final p = soup.positions;
    final normal = Float64List(3);
    void eachLost(void Function(int cell, int a, int b, int c) visit) {
      for (var t = 0; t < soup.triangleCount; t++) {
        final a = soup.triangles[t * 3];
        final b = soup.triangles[t * 3 + 1];
        final c = soup.triangles[t * 3 + 2];
        final ca = cells.of[a], cb = cells.of[b], cc = cells.of[c];
        final isDetail = cells.isDetail(soup, t);
        if (!isDetail && ca != cb && cb != cc && cc != ca) continue;
        final cell = grid.cellAt(
          (p[a * 3] + p[b * 3] + p[c * 3]) / 3,
          (p[a * 3 + 1] + p[b * 3 + 1] + p[c * 3 + 1]) / 3,
          (p[a * 3 + 2] + p[b * 3 + 2] + p[c * 3 + 2]) / 3,
        );
        // A larger piece usually lives on in the triangles that are left of it,
        // unless it is too thin to have any here.
        if (isDetail || touched[cell] == 0) visit(cell, a, b, c);
      }
    }

    eachLost((cell, a, b, c) => area[cell] += _faceNormal(p, a, b, c, normal));
    final least = cells.count == 1
        ? 0
        : _leastCover * grid.cellSize * grid.cellSize;
    for (var cell = 0; cell < area.length; cell++) {
      if (area[cell] == 0 || area[cell] < least) continue;
      solid[cell] = Float64List(6)
        ..fillRange(0, 3, double.infinity)
        ..fillRange(3, 6, double.negativeInfinity);
    }
    if (solid.isEmpty) return;
    eachLost((cell, a, b, c) {
      final box = solid[cell];
      if (box == null) return;
      for (final v in [a, b, c]) {
        for (var axis = 0; axis < 3; axis++) {
          final low =
              grid.min[axis] + grid.coordinate(cell, axis) * grid.cellSize;
          final at = p[v * 3 + axis].clamp(low, low + grid.cellSize);
          box[axis] = math.min(box[axis], at.toDouble());
          box[axis + 3] = math.max(box[axis + 3], at.toDouble());
        }
      }
    });
  }

  // How much surface a cell must have lost to be drawn, as a part of one of its
  // sides. Less is a wire or a blade of grass, which would look too heavy.
  static const double _leastCover = 0.25;

  final _Cells cells;

  /// The box around the contents of each block: its low corner, then its high.
  final Map<int, Float64List> solid = {};

  int get faceCount {
    var count = 0;
    eachFace((cell, axis, side) => count++);
    return count;
  }

  /// Visits the sides that no other block covers, [side] being 0 for the low
  /// one and 1 for the high one along [axis].
  void eachFace(void Function(int cell, int axis, int side) visit) {
    final grid = cells.grid;
    if (grid == null) return;
    final strides = [1, grid.sides[0], grid.sides[0] * grid.sides[1]];
    for (final cell in solid.keys) {
      for (var axis = 0; axis < 3; axis++) {
        final at = grid.coordinate(cell, axis);
        if (at == 0 || !solid.containsKey(cell - strides[axis])) {
          visit(cell, axis, 0);
        }
        if (at == grid.sides[axis] - 1 ||
            !solid.containsKey(cell + strides[axis])) {
          visit(cell, axis, 1);
        }
      }
    }
  }

  /// Where the grid point at [x], [y], [z] is drawn: as near to it as the
  /// contents of the blocks around it reach.
  List<double> corner(int x, int y, int z) {
    final grid = cells.grid!;
    final point = [x, y, z];
    final low = List.filled(3, double.infinity);
    final high = List.filled(3, double.negativeInfinity);
    for (var i = 0; i < 8; i++) {
      final at = [x - (i & 1), y - (i >> 1 & 1), z - (i >> 2)];
      if ([0, 1, 2].any((a) => at[a] < 0 || at[a] >= grid.sides[a])) continue;
      final box =
          solid[at[0] + grid.sides[0] * (at[1] + grid.sides[1] * at[2])];
      if (box == null) continue;
      for (var axis = 0; axis < 3; axis++) {
        low[axis] = math.min(low[axis], box[axis]);
        high[axis] = math.max(high[axis], box[axis + 3]);
      }
    }
    return [
      for (var axis = 0; axis < 3; axis++)
        (grid.min[axis] + point[axis] * grid.cellSize)
            .clamp(low[axis], high[axis])
            .toDouble(),
    ];
  }
}

/// What the triangles around a cell say about its vertex.
class _CellShapes {
  _CellShapes(_Soup soup, this.cells)
    : _colors = Float32List(cells.count * 24),
      _planes = Float64List(cells.grid == null ? 0 : cells.count * 9),
      _sums = Float64List(cells.count * 4) {
    final p = soup.positions;
    final normal = Float64List(3);
    for (var t = 0; t < soup.triangleCount; t++) {
      final area = _faceNormal(
        p,
        soup.triangles[t * 3],
        soup.triangles[t * 3 + 1],
        soup.triangles[t * 3 + 2],
        normal,
      );
      final facing = _facing(normal);
      for (var i = 0; i < 3; i++) {
        final v = soup.triangles[t * 3 + i];
        final cell = cells.of[v];
        final color = (cell * 6 + facing) * 4;
        for (var c = 0; c < 3; c++) {
          _colors[color + c] += area * soup.colors[t * 9 + i * 3 + c];
          _sums[cell * 4 + c] += area * p[v * 3 + c];
        }
        _colors[color + 3] += area;
        _sums[cell * 4 + 3] += area;
        if (cells.grid == null) continue;
        final nx = normal[0], ny = normal[1], nz = normal[2];
        // From the soup's corner, which keeps the numbers small.
        final distance =
            nx * (p[v * 3] - soup.min[0]) +
            ny * (p[v * 3 + 1] - soup.min[1]) +
            nz * (p[v * 3 + 2] - soup.min[2]);
        final q = cell * 9;
        _planes[q] += area * nx * nx;
        _planes[q + 1] += area * nx * ny;
        _planes[q + 2] += area * nx * nz;
        _planes[q + 3] += area * ny * ny;
        _planes[q + 4] += area * ny * nz;
        _planes[q + 5] += area * nz * nz;
        _planes[q + 6] += area * nx * distance;
        _planes[q + 7] += area * ny * distance;
        _planes[q + 8] += area * nz * distance;
      }
    }
  }

  final _Cells cells;

  // Area-weighted RGB and the area, for each cell and facing.
  final Float32List _colors;

  // The quadric of each cell: a symmetric matrix (6) and a vector (3).
  final Float64List _planes;

  // Area-weighted position and the area, for each cell.
  final Float64List _sums;

  /// The color of [cell] on faces with [facing], or of all of it when it has
  /// none like that.
  List<double> color(int cell, [int? facing]) {
    if (facing != null) {
      final o = (cell * 6 + facing) * 4;
      final area = _colors[o + 3];
      if (area > 0) {
        return [for (var c = 0; c < 3; c++) _colors[o + c] / area];
      }
    }
    final sum = Float64List(4);
    for (var i = 0; i < 24; i++) {
      sum[i & 3] += _colors[cell * 24 + i];
    }
    if (sum[3] == 0) return List.filled(3, kStandInUnknownColor);
    return [for (var c = 0; c < 3; c++) sum[c] / sum[3]];
  }

  /// The point of [cell] nearest to the planes of the faces around it.
  List<double> position(int cell) {
    final area = _sums[cell * 4 + 3];
    final mean = [for (var i = 0; i < 3; i++) _sums[cell * 4 + i] / area];
    final grid = cells.grid;
    if (grid == null) return mean;
    // Pulled lightly to the average, which settles it along a flat wall or a
    // straight edge, where the planes leave it open.
    final pull = area * 0.005;
    final q = cell * 9;
    final a = _planes[q] + pull, b = _planes[q + 1], c = _planes[q + 2];
    final d = _planes[q + 3] + pull, e = _planes[q + 4];
    final f = _planes[q + 5] + pull;
    final x = _planes[q + 6] + pull * (mean[0] - grid.min[0]);
    final y = _planes[q + 7] + pull * (mean[1] - grid.min[1]);
    final z = _planes[q + 8] + pull * (mean[2] - grid.min[2]);
    final ca = d * f - e * e, cb = c * e - b * f, cc = b * e - c * d;
    final determinant = a * ca + b * cb + c * cc;
    if (!(determinant > 0)) return mean;
    final solved = [
      (ca * x + cb * y + cc * z) / determinant,
      (cb * x + (a * f - c * c) * y + (b * c - a * e) * z) / determinant,
      (cc * x + (b * c - a * e) * y + (a * d - b * b) * z) / determinant,
    ];
    return [
      for (var i = 0; i < 3; i++)
        grid.min[i] +
            solved[i]
                .clamp(
                  grid.coordinate(cell, i) * grid.cellSize,
                  (grid.coordinate(cell, i) + 1) * grid.cellSize,
                )
                .toDouble(),
    ];
  }
}

MeshData? _assemble(_Soup soup, _Cells cells, bool doubleSided) {
  final kept = cells.keptTriangles(soup, doubleSided);
  final blocks = _Blocks(soup, cells, kept.values);
  final shapes = _CellShapes(soup, cells);
  final builder = _Builder();
  final normal = Float64List(3);

  final positions = <int, List<double>>{};
  for (final t in kept.values) {
    _faceNormal(
      soup.positions,
      soup.triangles[t * 3],
      soup.triangles[t * 3 + 1],
      soup.triangles[t * 3 + 2],
      normal,
    );
    final corners = [
      for (var i = 0; i < 3; i++) cells.of[soup.triangles[t * 3 + i]],
    ];
    builder.addTriangle(
      corners,
      [for (final c in corners) positions[c] ??= shapes.position(c)],
      normal,
      (corner, facing) => shapes.color(corner, facing),
    );
  }

  final grid = cells.grid;
  blocks.eachFace((cell, axis, side) {
    final color = shapes.color(cell);
    normal
      ..fillRange(0, 3, 0)
      ..[axis] = side == 0 ? -1 : 1;
    final u = (axis + 1) % 3;
    final v = (axis + 2) % 3;
    final keys = <int>[];
    final points = <List<double>>[];
    for (final (du, dv) in const [(0, 0), (1, 0), (1, 1), (0, 1)]) {
      final at = [for (var i = 0; i < 3; i++) grid!.coordinate(cell, i)];
      at[axis] += side;
      at[u] += du;
      at[v] += dv;
      // Numbered after the cells, which have vertices of their own.
      keys.add(
        cells.count +
            at[0] +
            (grid!.sides[0] + 1) * (at[1] + (grid.sides[1] + 1) * at[2]),
      );
      points.add(blocks.corner(at[0], at[1], at[2]));
    }
    for (final (i, j, k) in const [(0, 1, 2), (0, 2, 3)]) {
      builder.addTriangle(
        [keys[i], keys[j], keys[k]],
        [points[i], points[j], points[k]],
        normal,
        (_, _) => color,
      );
    }
  });
  return builder.build();
}

/// Collects triangles whose corners share vertices where they also face the
/// same way.
class _Builder {
  final Map<int, int> _vertices = {};
  final List<double> _positions = [];
  final List<double> _normals = [];

  // RGB sums and how many colors are in each.
  final List<double> _colors = [];
  final List<int> _indices = [];

  final Float64List _normal = Float64List(3);
  final Float32List _points = Float32List(9);

  /// Adds the triangle between [points], whose corners are told apart by
  /// [keys], with its front to the side [front] points to.
  void addTriangle(
    List<int> keys,
    List<List<double>> points,
    Float64List front,
    List<double> Function(int key, int facing) colorOf,
  ) {
    for (var i = 0; i < 9; i++) {
      _points[i] = points[i ~/ 3][i % 3];
    }
    final area = _faceNormal(_points, 0, 1, 2, _normal);
    if (!(area > 0)) return;
    final n = _normal;
    // Moving its corners can turn a sliver over.
    final isTurned = n[0] * front[0] + n[1] * front[1] + n[2] * front[2] < 0;
    if (isTurned) {
      for (var i = 0; i < 3; i++) {
        n[i] = -n[i];
      }
    }
    final facing = _facing(n);
    for (final i in isTurned ? const [0, 2, 1] : const [0, 1, 2]) {
      final color = colorOf(keys[i], facing);
      final vertex = _vertices.putIfAbsent(keys[i] * 6 + facing, () {
        _positions.addAll(points[i]);
        _normals.addAll(const [0, 0, 0]);
        _colors.addAll(const [0, 0, 0, 0]);
        return _vertices.length;
      });
      for (var c = 0; c < 3; c++) {
        _normals[vertex * 3 + c] += n[c] * area;
        _colors[vertex * 4 + c] += color[c];
      }
      _colors[vertex * 4 + 3]++;
      _indices.add(vertex);
    }
  }

  MeshData? build() {
    if (_indices.isEmpty) return null;
    final count = _vertices.length;
    final normals = Float32List(count * 3);
    final colors = Float32List(count * 4);
    for (var v = 0; v < count; v++) {
      final x = _normals[v * 3];
      final y = _normals[v * 3 + 1];
      final z = _normals[v * 3 + 2];
      // Never zero, as all that is summed lies within one facing.
      final length = math.sqrt(x * x + y * y + z * z);
      normals[v * 3] = x / length;
      normals[v * 3 + 1] = y / length;
      normals[v * 3 + 2] = z / length;
      for (var c = 0; c < 3; c++) {
        colors[v * 4 + c] = _colors[v * 4 + c] / _colors[v * 4 + 3];
      }
      colors[v * 4 + 3] = 1;
    }
    return MeshData(
      positions: Float32List.fromList(_positions),
      vertexCount: count,
      normals: normals,
      colors: colors,
      indices: count > 0xFFFF
          ? Uint32List.fromList(_indices)
          : Uint16List.fromList(_indices),
    );
  }
}
