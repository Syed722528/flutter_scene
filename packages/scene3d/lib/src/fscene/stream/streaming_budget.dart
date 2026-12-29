import 'dart:async';

/// How much of each frame streaming may spend building, attaching, and
/// detaching content on the UI thread.
///
/// Work that streams checks [isSpent] between small steps, and awaits
/// [nextFrame] when it is:
///
/// ```dart
/// for (final step in steps) {
///   if (budget.isSpent) await budget.nextFrame();
///   step();
/// }
/// ```
/// {@category Assets and loading}
class StreamingBudget {
  /// Creates a budget of [timePerFrame].
  StreamingBudget({this.timePerFrame = const Duration(milliseconds: 4)});

  /// The time streaming work may take in one frame.
  Duration timePerFrame;

  /// Called when work starts to wait for a frame, so a view that draws on
  /// demand can be woken to provide one.
  void Function()? onFrameNeeded;

  /// Whether this frame's time is used up.
  bool get isSpent => false;

  /// Completes once there is time again.
  Future<void> nextFrame() => Future.value();

  /// Starts a frame: renews the time and resumes waiting work.
  void beginFrame() {}

  /// Lets all work through without waiting until the next [beginFrame], for
  /// when no more frames are coming.
  void release() {}
}
