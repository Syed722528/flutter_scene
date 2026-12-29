import 'dart:typed_data';

import 'package:scene_core/src/gpu/gpu.dart' as gpu;
import 'package:scene3d/src/texture/mipmap.dart';

/// Uploads [levels] (base first) into [texture], one level a step. The web
/// backend uploads directly, with no staging buffer to share.
Iterable<void> uploadLevelsInto(
  gpu.Texture texture,
  List<MipLevel> levels,
) sync* {
  for (var i = 0; i < levels.length; i++) {
    texture.overwrite(ByteData.sublistView(levels[i].pixels), mipLevel: i);
    yield null;
  }
}
