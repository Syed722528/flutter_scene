/// Level streaming: loading and unloading lazy prefab subtrees on demand.
///
/// A prefab instance authored with `LoadPolicy.lazy` survives composition and
/// realizes as a lightweight placeholder ([lazyInstanceOf] is set, the node has
/// no content). [loadSubtree] instantiates the prefab under the placeholder
/// when needed; [unloadSubtree] detaches it again. `SubtreeStreamingComponent`
/// drives both by distance from the camera.
library;

import 'package:scene_core/src/base/foundation.dart';
import 'package:scene_core/src/base/assets.dart';

import 'package:scene/scene.dart';
import 'package:scene3d/src/fscene/realize/component_codec.dart';
import 'package:scene3d/src/fscene/realize/lazy_subtree.dart';
import 'package:scene3d/src/fscene/realize/realize.dart';
import 'package:scene3d/src/fscene/stream/prefab_templates.dart';
import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene3d/src/fscene/stream/subtree_content.dart';
import 'package:scene3d/src/node.dart';

/// Whether [node] is a lazy prefab placeholder.
bool isLazySubtree(Node node) => lazyInstanceOf(node) != null;

/// Whether [node] is a lazy placeholder whose content is currently loaded.
bool isSubtreeLoaded(Node node) =>
    lazyInstanceOf(node) != null && node.children.isNotEmpty;

/// Builds a lazy placeholder [node]'s prefab content without attaching it.
///
/// [load] resolves the referenced prefab document (the same loader `loadScene`
/// uses). [templates] shares what is built with other placeholders of the same
/// prefab, [budget] spreads the work over frames, and [isCancelled] is checked
/// between steps. Returns null when cancelled, or when [node] is not a lazy
/// placeholder.
/// {@category Assets and loading}
Future<SubtreeContent?> prepareSubtree(
  Node node, {
  required AsyncPrefabLoader load,
  FsceneComponentRegistry? registry,
  AssetSource? bundle,
  PrefabTemplates? templates,
  StreamingBudget? budget,
  bool Function()? isCancelled,
}) async {
  final spec = lazyInstanceOf(node);
  if (spec == null) {
    debugPrint('fscene: loading a node that is not a lazy placeholder');
    return null;
  }
  final template = templates == null
      ? await buildPrefabTemplate(
          spec,
          load: load,
          bundle: bundle,
          budget: budget,
          outer: outerResourcesOf(node),
        )
      : await templates.obtain(
          spec,
          load: load,
          bundle: bundle,
          budget: budget,
          outer: outerResourcesOf(node),
        );
  if (isCancelled?.call() ?? false) return null;
  final realized = await realizeSceneAsync(
    template.document,
    registry: registry,
    bundle: bundle,
    resources: template.resources,
    budget: budget,
    isCancelled: isCancelled,
  );
  if (isCancelled?.call() ?? false) return null;
  final nodes = List<Node>.of(realized.children);
  realized.removeAll();
  return SubtreeContent(nodes, keepAlive: template);
}

/// Instantiates a lazy placeholder [node]'s prefab content under it.
///
/// [prepareSubtree] followed by attaching the result. No-op if [node] is not a
/// lazy placeholder or is already loaded.
Future<void> loadSubtree(
  Node node, {
  required AsyncPrefabLoader load,
  FsceneComponentRegistry? registry,
  AssetSource? bundle,
  PrefabTemplates? templates,
}) async {
  if (node.children.isNotEmpty) return; // already loaded
  final content = await prepareSubtree(
    node,
    load: load,
    registry: registry,
    bundle: bundle,
    templates: templates,
  );
  // Does nothing if another load of this placeholder finished first.
  if (content != null) await attachSubtree(node, content);
}

/// Detaches a loaded lazy subtree [node]'s content; it can be loaded again with
/// [loadSubtree]. No-op if [node] is not a lazy placeholder.
void unloadSubtree(Node node) {
  if (lazyInstanceOf(node) == null) {
    debugPrint(
      'fscene: unloadSubtree on a node that is not a lazy placeholder',
    );
    return;
  }
  detachSubtreeNow(node);
}
