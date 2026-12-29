import 'dart:math' as math;
import 'dart:typed_data';

import 'package:scene_core/src/gpu/gpu.dart' as gpu;
import 'package:scene3d/src/texture/mipmap.dart';

// Copying a large level into the staging buffer takes milliseconds on a phone,
// so it is a step of its own for every this many bytes.
const int _stepBytes = 1 << 20;

/// Uploads [levels] (base first) into [texture] in one submission, as the last
/// of a number of small steps.
///
/// Each `gpu.Texture.overwrite` is its own staging buffer, blit pass, and
/// submission, so a per-level loop pays that once per level. Contiguous
/// `copyBufferToTexture` calls on one command buffer share a single blit pass.
Iterable<void> uploadLevelsInto(
  gpu.Texture texture,
  List<MipLevel> levels,
) sync* {
  if (levels.length == 1) {
    texture.overwrite(ByteData.sublistView(levels[0].pixels));
    return;
  }
  var total = 0;
  for (final level in levels) {
    total += level.pixels.lengthInBytes;
  }
  final staging = gpu.gpuContext.createDeviceBuffer(
    gpu.StorageMode.hostVisible,
    total,
  );
  var offset = 0;
  var unyielded = 0;
  for (final level in levels) {
    final length = level.pixels.lengthInBytes;
    for (var start = 0; start < length; start += _stepBytes) {
      final end = math.min(start + _stepBytes, length);
      staging.overwrite(
        ByteData.sublistView(level.pixels, start, end),
        destinationOffsetInBytes: offset + start,
      );
      unyielded += end - start;
      if (unyielded < _stepBytes) continue;
      unyielded = 0;
      yield null;
    }
    offset += length;
  }
  staging.flush();
  final commandBuffer = gpu.gpuContext.createCommandBuffer();
  offset = 0;
  for (var i = 0; i < levels.length; i++) {
    final length = levels[i].pixels.lengthInBytes;
    commandBuffer.copyBufferToTexture(
      gpu.BufferView(staging, offsetInBytes: offset, lengthInBytes: length),
      gpu.TextureRegion(texture, mipLevel: i),
    );
    offset += length;
  }
  commandBuffer.submit();
}
