import 'dart:async';
import 'dart:collection';

import 'package:collection/collection.dart' show DeepCollectionEquality;
import 'package:meta/meta.dart' show internal;
import 'package:scene/scene.dart';
import 'package:scene_core/src/base/assets.dart';

import 'package:scene3d/src/fscene/realize/lazy_subtree.dart';
import 'package:scene3d/src/fscene/realize/resource_realizer.dart';
import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene3d/src/fscene/stream/subtree_content.dart';

/// A prefab instance's composed document with its GPU resources, ready to be
/// realized any number of times.
class PrefabTemplate {
  PrefabTemplate._(this._prefab, this.document, this.resources);

  // Holding a template holds what every other instance of the prefab needs too.
  final _Prefab _prefab;

  /// The instance, composed.
  final SceneDocument document;

  /// The geometry, materials, and textures every realization shares.
  final ResourceRealizer resources;

  /// The documents [document] was composed from, as the loader returned them,
  /// the instance's own prefab first.
  Iterable<SceneDocument> get prefabs => _prefab.documents.values;
}

/// Whether [content] was built from a prefab that has been edited since, so
/// that content kept out of the scene should be built again rather than shown.
bool isSubtreeContentStale(SubtreeContent content) {
  final template = content.keepAlive;
  return template is PrefabTemplate && template._prefab.isStale;
}

/// Shares templates between the placeholders that stream the same prefab, so
/// each prefab is read and uploaded once.
///
/// A prefab is shared for as long as content built from it is held, in the
/// scene or out of it. Nothing here holds it, so its memory comes back like
/// that of any other content, when the last of it is garbage collected.
///
/// Instances share what a prefab draws with, as instances from `loadScene` do.
/// What a placeholder overrides, adds, or removes stays its own, and so does
/// giving one of its meshes another material. Changing a property of a
/// `Material` at run time shows on every instance that uses it.
///
/// Prefabs are told apart by their source and the bundle their images load
/// from. Loaders cannot be compared, so use one object for each way of turning
/// a source into a document.
/// {@category Assets and loading}
class PrefabTemplates {
  /// Creates an empty cache.
  PrefabTemplates();

  // By bundle, so that a discarded one takes its prefabs' entries along, then
  // by source.
  //
  // Weak also while a prefab is being built. Whatever will resume the build
  // holds it until then.
  Expando<Map<String, WeakReference<_Prefab>>> _prefabs = Expando(
    'fscene.prefabTemplates',
  );

  int _generation = 0;

  /// The template for [instance], built with [load] unless it is cached.
  ///
  /// Concurrent calls share one build, which goes on whenever any of their
  /// budgets has time. If it fails, all of them do, and the next call tries
  /// again.
  ///
  /// [outer] holds the resources around the instance that it uses, if any. Such
  /// a template is made for the one call, and still shares what the prefab
  /// draws with.
  Future<PrefabTemplate> obtain(
    PrefabInstanceSpec instance, {
    required AsyncPrefabLoader load,
    AssetSource? bundle,
    StreamingBudget? budget,
    ResourceRealizer? outer,
  }) async {
    bundle ??= defaultAssetSource;
    final prefabs = _prefabs[bundle] ??= {};
    final source = instance.source.key;
    var prefab = prefabs[source]?.target;
    if (prefab == null) {
      prefabs.removeWhere((_, prefab) => prefab.target == null);
      prefab = _Prefab(_generation);
      prefabs[source] = WeakReference(prefab);
      prefab.build(instance, load: load, bundle: bundle);
    }
    try {
      await prefab.whenBuilt(budget);
    } catch (_) {
      // A later call may already have replaced it.
      if (identical(prefabs[source]?.target, prefab)) prefabs.remove(source);
      rethrow;
    }
    return prefab.templateFor(instance, budget: budget, outer: outer);
  }

  /// Has every prefab built again the next time it is asked for. What was built
  /// before stays usable, but is no longer shared with what comes after.
  void clear() {
    _prefabs = Expando('fscene.prefabTemplates');
    _generation++;
  }

  /// Marks the prefab of [template] as edited, for [isSubtreeContentStale].
  ///
  /// Does nothing and returns false if it was built after the last [clear].
  @internal
  bool markStale(PrefabTemplate template) {
    final prefab = template._prefab;
    if (prefab.generation == _generation) return false;
    return prefab.isStale = true;
  }
}

/// Builds the template for [instance] without any sharing.
Future<PrefabTemplate> buildPrefabTemplate(
  PrefabInstanceSpec instance, {
  required AsyncPrefabLoader load,
  AssetSource? bundle,
  StreamingBudget? budget,
  ResourceRealizer? outer,
}) => PrefabTemplates().obtain(
  instance,
  load: load,
  bundle: bundle,
  budget: budget,
  outer: outer,
);

/// What the instances of one prefab share, however they differ.
class _Prefab {
  _Prefab(this.generation);

  /// The [PrefabTemplates.clear] count this was built in.
  final int generation;

  bool isStale = false;

  /// The prefab and those it is made of, uncomposed, by source.
  final Map<String, SceneDocument> documents = {};

  late final Future<void> _built;

  // Null once built.
  _SharedBudget? _budget = _SharedBudget();

  /// The template of the instance that was asked for first. The others share
  /// its resources, so it lives as long as any.
  late final PrefabTemplate _first;

  /// Templates by the instance's delta, encoded.
  final Map<Object?, WeakReference<PrefabTemplate>> _templates = LinkedHashMap(
    equals: const DeepCollectionEquality().equals,
    hashCode: const DeepCollectionEquality().hash,
  );

  void build(
    PrefabInstanceSpec instance, {
    required AsyncPrefabLoader load,
    required AssetSource bundle,
  }) => _built = _build(_hostOf(instance), load, bundle);

  Future<void> whenBuilt(StreamingBudget? budget) {
    _budget?.join(budget);
    return _built;
  }

  Future<void> _build(
    SceneDocument host,
    AsyncPrefabLoader load,
    AssetSource bundle,
  ) async {
    final unread = [host];
    while (unread.isNotEmpty) {
      for (final node in unread.removeLast().nodes.values) {
        final instance = node.instance;
        if (instance == null || instance.load == LoadPolicy.lazy) continue;
        final source = instance.source;
        if (documents.containsKey(source.key)) continue;
        unread.add(documents[source.key] = await load(source));
      }
    }
    final budget = _budget!;
    if (budget.isSpent) await budget.nextFrame();
    final composed = _compose(host);
    final resources = ResourceRealizer(composed, bundle: bundle);
    await resources.preload(budget: budget);
    _first = PrefabTemplate._(this, composed, resources);
    _templates[_deltaOf(host)] = WeakReference(_first);
    _budget = null;
  }

  /// The template for [instance]. Call once built.
  Future<PrefabTemplate> templateFor(
    PrefabInstanceSpec instance, {
    StreamingBudget? budget,
    ResourceRealizer? outer,
  }) async {
    final host = _hostOf(instance);
    if (outer != null) {
      if (budget != null && budget.isSpent) await budget.nextFrame();
      final composed = _compose(host);
      for (final payload in payloadsGivenTo(instance, outer.document)) {
        if (composed.payload(payload.id) == null) composed.addPayload(payload);
      }
      return PrefabTemplate._(
        this,
        composed,
        ResourceRealizer.sharing(_first.resources, composed, outer: outer),
      );
    }
    final delta = _deltaOf(host);
    var template = _templates[delta]?.target;
    if (template == null && budget != null && budget.isSpent) {
      await budget.nextFrame();
      template = _templates[delta]?.target;
    }
    if (template != null) return template;

    _templates.removeWhere((_, template) => template.target == null);
    final composed = _compose(host);
    template = PrefabTemplate._(
      this,
      composed,
      // A delta only touches nodes, and resource ids derive from the prefab
      // alone, so every instance has the same resources under the same ids.
      ResourceRealizer.sharing(_first.resources, composed),
    );
    _templates[delta] = WeakReference(template);
    return template;
  }

  SceneDocument _compose(SceneDocument host) =>
      composeScene(host, resolve: (ref) => documents[ref.key]!);

  /// A document with [instance] alone at identity. The placeholder already
  /// carries the placement, and the realized content inherits the placeholder's
  /// frame from its ancestors.
  static SceneDocument _hostOf(PrefabInstanceSpec instance) {
    final host = SceneDocument();
    host.addNode(
      NodeSpec(
        id: host.newId(),
        // Attachments name nodes of the placeholder's own document. They are
        // not here to attach, and would only keep equal instances apart.
        instance: instance.copyWith(
          load: LoadPolicy.eager,
          attachments: const [],
        ),
      ),
      root: true,
    );
    return host;
  }

  static Object? _deltaOf(SceneDocument host) =>
      ((encodeDocument(host)['nodes'] as Map).values.single as Map)['instance'];
}

/// Has time whenever any of the callers waiting for a build does, so none of
/// them waits for the frames of a scene that has stopped drawing.
class _SharedBudget extends StreamingBudget {
  final List<StreamingBudget> _budgets = [];
  final Set<Completer<void>> _waiting = {};

  // Whether some caller set no limit.
  bool _isUnlimited = false;

  void join(StreamingBudget? budget) {
    if (budget == null) {
      _isUnlimited = true;
      final waiting = [..._waiting];
      _waiting.clear();
      for (final waiter in waiting) {
        waiter.complete();
      }
    } else if (!_budgets.contains(budget)) {
      _budgets.add(budget);
      for (final waiter in _waiting) {
        _resumeWith(budget, waiter);
      }
    }
  }

  @override
  bool get isSpent =>
      !_isUnlimited && _budgets.every((budget) => budget.isSpent);

  @override
  void startClock() {
    for (final budget in _budgets) {
      budget.startClock();
    }
  }

  @override
  void stopClock() {
    for (final budget in _budgets) {
      budget.stopClock();
    }
  }

  @override
  Future<void> nextFrame() {
    if (_isUnlimited) return Future.value();
    // Synchronous, so that the work runs in the turn its budget gives it.
    final waiter = Completer<void>.sync();
    _waiting.add(waiter);
    for (final budget in _budgets) {
      _resumeWith(budget, waiter);
    }
    return waiter.future;
  }

  void _resumeWith(StreamingBudget budget, Completer<void> waiter) {
    unawaited(
      budget.nextFrame().then((_) {
        if (_waiting.remove(waiter)) waiter.complete();
      }),
    );
  }
}
