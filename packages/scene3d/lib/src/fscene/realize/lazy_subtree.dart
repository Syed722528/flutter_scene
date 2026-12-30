/// Marks a realized live [Node] as a lazy prefab placeholder: its prefab
/// content has not been loaded yet (level streaming). `loadSubtree` expands it
/// on demand and `unloadSubtree` releases it again.
///
/// The placeholder carries the [PrefabInstanceSpec] it was realized from (via
/// an [Expando]) so the streaming layer knows what to instantiate when the
/// subtree is loaded.
library;

import 'package:scene/scene.dart';
import 'package:scene3d/src/fscene/realize/resource_realizer.dart';
import 'package:scene3d/src/node.dart';

final Expando<PrefabInstanceSpec> _lazyInstances = Expando<PrefabInstanceSpec>(
  'fscene.lazyInstance',
);

final Expando<ResourceRealizer> _outerResources = Expando<ResourceRealizer>(
  'fscene.lazyOuterResources',
);

/// Marks [node] as the placeholder for the lazy prefab instance [spec], and
/// returns it.
///
/// [resources] are those of the document that holds the instance. They are kept
/// for [outerResourcesOf] when the instance gives its content any of them.
Node tagLazyInstance(
  Node node,
  PrefabInstanceSpec spec, {
  ResourceRealizer? resources,
}) {
  _lazyInstances[node] = spec;
  _outerResources[node] = resources != null && _usesAnyOf(resources, spec)
      ? resources
      : null;
  return node;
}

/// The resources of the document around the placeholder [node], or null when
/// its instance uses none of them.
ResourceRealizer? outerResourcesOf(Node node) => _outerResources[node];

bool _usesAnyOf(ResourceRealizer resources, PrefabInstanceSpec spec) {
  bool uses(PropertyValue value) => switch (value) {
    ResourceRefValue(:final id) => resources.document.resource(id) != null,
    ListValue(:final values) => values.any(uses),
    MapValue(:final values) => values.values.any(uses),
    _ => false,
  };
  return spec.overrides.any((override) => uses(override.value)) ||
      spec.addedComponents.any((c) => c.properties.values.any(uses)) ||
      spec.memberComponents.any((m) => m.component.properties.values.any(uses));
}

/// The lazy prefab instance [node] is a placeholder for, or null if it is not a
/// lazy placeholder.
PrefabInstanceSpec? lazyInstanceOf(Node node) => _lazyInstances[node];
