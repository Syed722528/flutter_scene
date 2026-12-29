import 'package:scene/scene.dart';
import 'package:scene_core/src/base/assets.dart';

import 'package:scene3d/src/fscene/realize/resource_realizer.dart';
import 'package:scene3d/src/fscene/stream/streaming_budget.dart';

/// A prefab instance's composed document with its GPU resources, ready to be
/// realized any number of times.
class PrefabTemplate {
  /// Wraps [document] and the preloaded [resources] over it.
  PrefabTemplate(this.document, this.resources);

  /// The instance, composed.
  final SceneDocument document;

  /// The geometry, materials, and textures every realization shares.
  final ResourceRealizer resources;
}

/// Shares templates between the placeholders that stream the same prefab, so
/// each prefab is read and uploaded once.
/// {@category Assets and loading}
class PrefabTemplates {
  /// Creates an empty cache.
  PrefabTemplates();

  /// The template for [instance], built with [load] unless it is cached.
  Future<PrefabTemplate> obtain(
    PrefabInstanceSpec instance, {
    required AsyncPrefabLoader load,
    AssetSource? bundle,
    StreamingBudget? budget,
  }) =>
      buildPrefabTemplate(instance, load: load, bundle: bundle, budget: budget);
}

/// Builds the template for [instance] without any sharing.
Future<PrefabTemplate> buildPrefabTemplate(
  PrefabInstanceSpec instance, {
  required AsyncPrefabLoader load,
  AssetSource? bundle,
  StreamingBudget? budget,
}) async {
  // Expand the instance in isolation at identity. The placeholder already
  // carries the placement, and the realized content inherits the placeholder's
  // frame from its ancestors.
  final host = SceneDocument();
  host.addNode(
    NodeSpec(
      id: host.newId(),
      instance: instance.copyWith(load: LoadPolicy.eager),
    ),
    root: true,
  );
  final composed = await composeSceneAsync(host, load: load);
  final resources = ResourceRealizer(composed, bundle: bundle);
  await resources.preload(budget: budget);
  return PrefabTemplate(composed, resources);
}
