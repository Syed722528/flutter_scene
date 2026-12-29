import 'package:scene3d/src/components/component.dart';
import 'package:scene3d/src/fscene/realize/lazy_subtree.dart';
import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene3d/src/node.dart';
import 'package:scene3d/src/render/render_scene.dart';

/// A lazy placeholder's content, built but not necessarily in the scene.
///
/// Detached content is not drawn, updated, or simulated.
/// {@category Assets and loading}
class SubtreeContent {
  /// Wraps the root [nodes] that go under the placeholder.
  SubtreeContent(this.nodes, {this.keepAlive});

  /// The content's root nodes.
  final List<Node> nodes;

  /// Held as long as the content is, so what it shares with other content
  /// stays shared.
  final Object? keepAlive;
}

final Expando<SubtreeContent> _attached = Expando('fscene.subtreeContent');

/// Puts [content] under [placeholder], within [budget].
///
/// The content becomes visible all at once, when the returned future completes.
/// Returns false, leaving [content] detached, when the placeholder already has
/// content.
///
/// The nodes are all in place from the start, and only mount bit by bit, so a
/// component that mounts finds the whole content around it. Until the end they
/// are neither drawn nor updated, and moving bodies mount last, together, since
/// they would start to fall. If the placeholder leaves the scene meanwhile, the
/// content stays under it, complete.
///
/// An error a component throws while mounting is rethrown at the end, with the
/// rest of the content mounted.
Future<bool> attachSubtree(
  Node placeholder,
  SubtreeContent content, {
  StreamingBudget? budget,
}) async {
  if (placeholder.children.isNotEmpty) return false;
  _attached[placeholder] = content;
  final scene = placeholder.internalRenderScene;
  if (budget == null || scene == null) {
    content.nodes.forEach(placeholder.add);
    return true;
  }
  budget.startClock();
  content.nodes.forEach(placeholder.internalAddHeld);
  await runSteps(
    _SteppedMount(scene).mount(placeholder, content.nodes),
    budget: budget,
  );
  return true;
}

/// Takes [placeholder]'s content out of the scene, within [budget], and returns
/// it for [attachSubtree] to put back.
///
/// The content disappears all at once, before the first wait. It is no longer
/// under [placeholder] from then on, and unmounts bit by bit.
///
/// An error a component throws while unmounting is rethrown at the end, with
/// the rest of the content unmounted.
Future<SubtreeContent> detachSubtree(
  Node placeholder, {
  StreamingBudget? budget,
}) async {
  final scene = placeholder.internalRenderScene;
  if (budget == null || scene == null) return detachSubtreeNow(placeholder);
  budget.startClock();
  final keepAlive = _attached[placeholder]?.keepAlive;
  _attached[placeholder] = null;
  final nodes = placeholder.internalRemoveAllHeld();
  final unmount = _SteppedMount(scene);
  nodes.forEach(unmount.hide);
  await runSteps(unmount.unmount(nodes), budget: budget);
  return SubtreeContent(nodes, keepAlive: keepAlive);
}

/// [detachSubtree] in one go.
SubtreeContent detachSubtreeNow(Node placeholder) {
  final keepAlive = _attached[placeholder]?.keepAlive;
  _attached[placeholder] = null;
  final nodes = List<Node>.of(placeholder.children);
  placeholder.removeAll();
  return SubtreeContent(nodes, keepAlive: keepAlive);
}

/// Mounts or unmounts content in [_scene] in small steps, in the order [Node]
/// itself does it.
///
/// The app may change the nodes between two steps, and components may as they
/// mount. So each step looks at the nodes afresh for what is left to do, which
/// is sound because a mounted node's parent is always mounted, and a node added
/// to a mounted one mounts at once.
class _SteppedMount {
  _SteppedMount(this._scene);

  final RenderScene _scene;

  Object? _error;
  StackTrace? _stackTrace;

  /// Mounts the [roots] just added to [placeholder], and shows them.
  Iterable<void> mount(Node placeholder, List<Node> roots) sync* {
    final together = <Node>[];
    final lazy = <Node>[];
    final path = [_Visit(placeholder)];
    while (path.isNotEmpty) {
      // Taken out of the placeholder: whoever did that unmounts it.
      if (path.length > 1 && !identical(path[1].node.parent, placeholder)) {
        path.length = 1;
      }
      final visit = path.last;
      final node = visit.node;
      if (!identical(node.internalRenderScene, _scene)) {
        path.removeLast();
        continue;
      }
      if (!visit.isKept) {
        final component = _firstWhereMounted(node, false);
        if (component != null) {
          _run(component.mount);
          yield null;
          continue;
        }
      }
      final child = visit.nextChildIn(null);
      if (child != null) {
        child.internalRenderScene = _scene;
        // Not registered before the content shows, or its placeholders would
        // start to stream, and be stood in for, ahead of it.
        if (lazyInstanceOf(child) != null) lazy.add(child);
        final isKept = _mountsTogether(child);
        if (isKept) together.add(child);
        path.add(_Visit(child, isKept: isKept));
        yield null;
        continue;
      }
      path.removeLast();
      if (path.isNotEmpty && !visit.isKept) _placeRenderItems(node);
      yield null;
    }

    for (final root in roots) {
      if (identical(root.parent, placeholder)) root.internalRelease();
    }
    for (final node in lazy) {
      if (_isIn(node, placeholder)) _scene.addLazyPlaceholder(node);
    }
    for (final node in together) {
      while (_isIn(node, placeholder)) {
        final component = _firstWhereMounted(node, false);
        if (component == null) break;
        _guard(component.mount);
      }
    }
    _finish();
  }

  /// Hides [node] and what is below it, and stops what would act on its
  /// surroundings, in one go.
  void hide(Node node) {
    node.internalHideRenderItems();
    if (lazyInstanceOf(node) != null) _scene.removeLazyPlaceholder(node);
    if (_mountsTogether(node)) {
      Component? component;
      while ((component = _firstWhereMounted(node, true)) != null) {
        _run(component!.unmount);
      }
    }
    for (var i = 0; i < node.children.length; i++) {
      hide(node.children[i]);
    }
  }

  /// Unmounts [roots], which [hide] has hidden.
  Iterable<void> unmount(List<Node> roots) sync* {
    for (final root in roots) {
      final path = [_Visit(root)];
      // With a parent again, the app has put it to use elsewhere.
      while (path.isNotEmpty && root.parent == null) {
        final visit = path.last;
        final node = visit.node;
        if (!identical(node.internalRenderScene, _scene)) {
          path.removeLast();
          continue;
        }
        final child = visit.nextChildIn(_scene);
        if (child != null) {
          path.add(_Visit(child));
          continue;
        }
        final component = _firstWhereMounted(node, true);
        if (component != null) {
          _run(component.unmount);
        } else {
          if (lazyInstanceOf(node) != null) _scene.removeLazyPlaceholder(node);
          node.internalRenderScene = null;
          path.removeLast();
        }
        yield null;
      }
    }
    for (final root in roots) {
      if (root.parent == null) root.internalRelease();
    }
    _finish();
  }

  void _finish() {
    _scene.commitHiddenChanges();
    final error = _error;
    if (error != null) Error.throwWithStackTrace(error, _stackTrace!);
  }

  // Works out where the node's meshes are now, which would otherwise all fall
  // to the frame that shows them. A skinned mesh has a new pose by then anyway.
  void _placeRenderItems(Node node) {
    if (node.skin != null) return;
    _run(() {
      node.internalRefreshRenderItems();
      node.internalHideRenderItems();
    });
  }

  void _run(void Function() step) {
    _scene.ignoreHiddenChanges = true;
    _guard(step);
    _scene.ignoreHiddenChanges = false;
  }

  // One component that throws must not leave the others half mounted.
  void _guard(void Function() step) {
    try {
      step();
    } catch (error, stackTrace) {
      if (_error != null) return;
      _error = error;
      _stackTrace = stackTrace;
    }
  }

  bool _isIn(Node node, Node placeholder) {
    if (!identical(node.internalRenderScene, _scene)) return false;
    for (Node? at = node; at != null; at = at.parent) {
      if (identical(at, placeholder)) return true;
    }
    return false;
  }

  static bool _mountsTogether(Node node) {
    final components = node.internalComponents;
    for (var i = 0; i < components.length; i++) {
      if (components[i].mountsTogether) return true;
    }
    return false;
  }

  static Component? _firstWhereMounted(Node node, bool isMounted) {
    final components = node.internalComponents;
    for (var i = 0; i < components.length; i++) {
      if (components[i].isMounted == isMounted) return components[i];
    }
    return null;
  }
}

/// A node on the way down to the one being mounted or unmounted.
class _Visit {
  _Visit(this.node, {this.isKept = false});

  final Node node;

  /// Whether the node's components are kept for last.
  final bool isKept;

  // Where to look for the next child. Only a guess, since the list may change.
  int _next = 0;

  /// A child that is in [scene], or null when none is.
  Node? nextChildIn(RenderScene? scene) {
    final children = node.children;
    final count = children.length;
    if (_next > count) _next = 0;
    for (var i = 0; i < count; i++) {
      var at = _next + i;
      if (at >= count) at -= count;
      if (!identical(children[at].internalRenderScene, scene)) continue;
      _next = at;
      return children[at];
    }
    return null;
  }
}
