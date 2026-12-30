/// Marks a realized live [Node] as a lazy prefab placeholder: its prefab
/// content has not been loaded yet (level streaming). `loadSubtree` expands it
/// on demand and `unloadSubtree` releases it again.
///
/// The placeholder carries the [PrefabInstanceSpec] it was realized from (via
/// an [Expando]) so the streaming layer knows what to instantiate when the
/// subtree is loaded.
library;

import 'package:scene/scene.dart';
// The scene barrel leaves this out. Collider shapes name payloads this way.
// ignore: implementation_imports
import 'package:scene/src/id.dart' show remapIdToken;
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

bool _usesAnyOf(ResourceRealizer resources, PrefabInstanceSpec spec) =>
    payloadsGivenTo(spec, resources.document).isNotEmpty ||
    _valuesGivenTo(spec).any(
      (value) =>
          value is ResourceRefValue &&
          resources.document.resource(value.id) != null,
    );

/// The payloads of [document] that the instance [spec] gives its content, such
/// as the mesh of a collider.
Iterable<PayloadSpec> payloadsGivenTo(
  PrefabInstanceSpec spec,
  SceneDocument document,
) sync* {
  for (final value in _valuesGivenTo(spec).whereType<StringValue>()) {
    PayloadSpec? payload;
    remapIdToken(value.value, (id) {
      payload = document.payload(id);
      return id;
    });
    if (payload case final payload?) yield payload;
  }
}

// What [spec] sets on its content, with the values inside lists and maps.
Iterable<PropertyValue> _valuesGivenTo(PrefabInstanceSpec spec) sync* {
  Iterable<PropertyValue> flatten(PropertyValue value) => switch (value) {
    ListValue(:final values) => values.expand(flatten),
    MapValue(:final values) => values.values.expand(flatten),
    _ => [value],
  };
  for (final override in spec.overrides) {
    yield* flatten(override.value);
  }
  for (final component in [
    ...spec.addedComponents,
    for (final member in spec.memberComponents) member.component,
  ]) {
    yield* component.properties.values.expand(flatten);
  }
}

/// The lazy prefab instance [node] is a placeholder for, or null if it is not a
/// lazy placeholder.
PrefabInstanceSpec? lazyInstanceOf(Node node) => _lazyInstances[node];
