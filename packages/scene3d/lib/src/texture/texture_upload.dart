import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene_core/src/gpu/gpu.dart' as gpu;

/// A texture whose contents arrive once every one of [steps] is done.
typedef TextureUpload = ({gpu.Texture texture, Iterable<void> steps});

/// Performs [upload] in one go.
gpu.Texture finishTextureUpload(TextureUpload upload) {
  for (final _ in upload.steps) {}
  return upload.texture;
}

/// Performs the upload [begin] starts within [budget], or in one go without
/// one.
Future<gpu.Texture> uploadTextureWithin(
  StreamingBudget? budget,
  TextureUpload Function() begin,
) async {
  if (budget != null && budget.isSpent) await budget.nextFrame();
  final upload = begin();
  await runSteps(upload.steps, budget: budget);
  return upload.texture;
}
