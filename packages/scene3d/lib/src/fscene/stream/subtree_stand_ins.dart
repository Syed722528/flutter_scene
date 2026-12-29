import 'package:scene3d/src/fscene/stream/streaming_focus.dart';
import 'package:scene3d/src/node.dart';

/// Draws cheap stand-ins for the placeholders whose content is not shown, so
/// the distance is not empty.
/// {@category Assets and loading}
class SubtreeStandIns {
  /// Creates stand-ins.
  SubtreeStandIns();

  /// Starts drawing under [host], the streaming component's node. Followed by
  /// [setPlaceholders].
  void mount(Node host) {}

  /// Stops drawing and removes everything added to the host.
  void unmount() {}

  /// Takes the placeholders to stand in for, replacing the previous ones.
  ///
  /// [isShown] tells whether a placeholder's content is shown now.
  void setPlaceholders(
    Iterable<Node> placeholders,
    bool Function(Node placeholder) isShown,
  ) {}

  /// Shows or hides the stand-in for [placeholder], in the same frame its
  /// content appears or disappears.
  void setContentShown(Node placeholder, bool shown) {}

  /// Runs once a frame.
  void update(StreamingFocus focus) {}
}
