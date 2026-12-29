import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene3d/src/node.dart';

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
Future<bool> attachSubtree(
  Node placeholder,
  SubtreeContent content, {
  StreamingBudget? budget,
}) async {
  if (placeholder.children.isNotEmpty) return false;
  _attached[placeholder] = content;
  content.nodes.forEach(placeholder.add);
  return true;
}

/// Takes [placeholder]'s content out of the scene, within [budget], and returns
/// it for [attachSubtree] to put back.
///
/// The content disappears all at once, before the first wait.
Future<SubtreeContent> detachSubtree(
  Node placeholder, {
  StreamingBudget? budget,
}) async => detachSubtreeNow(placeholder);

/// [detachSubtree] in one go.
SubtreeContent detachSubtreeNow(Node placeholder) {
  final keepAlive = _attached[placeholder]?.keepAlive;
  _attached[placeholder] = null;
  final nodes = List<Node>.of(placeholder.children);
  placeholder.removeAll();
  return SubtreeContent(nodes, keepAlive: keepAlive);
}
