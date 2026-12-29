import 'dart:async';
import 'dart:collection';

import 'package:meta/meta.dart' show internal, visibleForTesting;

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
///
/// Only the time such work takes counts, summed over all of it from one
/// [beginFrame] to the next, whether it runs inside the frame or when
/// something it waited for finishes in between. A step is never interrupted, so
/// one that is longer than the time left runs over. The rest then waits, and
/// each frame has room for at least one step, so work always gets on.
///
/// Before the first [beginFrame], and after [release], there are no frames to
/// go by. Work then takes turns with the event loop instead, up to
/// [timePerFrame] at a time.
/// {@category Assets and loading}
class StreamingBudget {
  /// Creates a budget of [timePerFrame].
  StreamingBudget({this.timePerFrame = const Duration(milliseconds: 4)})
    : _readMicroseconds = _stopwatchMicroseconds;

  /// A budget that reads the time from [readMicroseconds].
  @visibleForTesting
  StreamingBudget.withClock(
    this._readMicroseconds, {
    this.timePerFrame = const Duration(milliseconds: 4),
  });

  static final Stopwatch _stopwatch = Stopwatch()..start();
  static int _stopwatchMicroseconds() => _stopwatch.elapsedMicroseconds;

  final int Function() _readMicroseconds;

  /// The time streaming work may take in one frame.
  Duration timePerFrame;

  /// Called when work starts to wait for a frame, so a view that draws on
  /// demand can be woken to provide one.
  ///
  /// Runs in a microtask, since a view that is drawing ignores requests for
  /// another frame until it is done.
  void Function()? onFrameNeeded;

  // Work waiting for time, longest first.
  final Queue<Completer<void>> _waiting = Queue();

  // Whether [beginFrame] hands out the time, rather than [_timer].
  bool _hasFrames = false;
  Timer? _timer;

  // The time taken since the frame began, up to when the clock last started.
  int _usedMicroseconds = 0;

  // When the work running now started, or null while none is.
  int? _runningSince;
  bool _willStopClock = false;
  bool _willRequestFrame = false;

  /// Whether this frame's time is used up.
  ///
  /// Asking counts as starting a step: time runs until the work waits, or the
  /// event it runs in ends.
  bool get isSpent {
    if (_runningSince == null) startClock();
    return _isSpent;
  }

  bool get _isSpent {
    final since = _runningSince;
    final running = since == null ? 0 : _readMicroseconds() - since;
    return _usedMicroseconds + running >= timePerFrame.inMicroseconds;
  }

  /// Completes once there is time again.
  ///
  /// The code awaiting it resumes inside [beginFrame], so what it does shows in
  /// that same frame. Waiting work takes turns in the order it began to wait.
  Future<void> nextFrame() {
    stopClock();
    // Synchronous, so that [_resume] sees how long each piece of work took
    // before it lets the next one go.
    final turn = Completer<void>.sync();
    _waiting.add(turn);
    _requestFrame();
    return turn.future;
  }

  /// Starts a frame: renews the time and resumes waiting work.
  void beginFrame() {
    _hasFrames = true;
    _timer?.cancel();
    _timer = null;
    _resume();
  }

  /// Lets work go on without frames until the next [beginFrame], for when no
  /// more are coming.
  void release() {
    _hasFrames = false;
    if (_waiting.isNotEmpty) _requestFrame();
  }

  /// Starts counting time, for work whose first step comes before it first
  /// asks [isSpent].
  @internal
  void startClock() {
    if (_runningSince != null) return;
    _runningSince = _readMicroseconds();
    if (_willStopClock) return;
    // Catches work that ends, throws, or awaits something else. By the time
    // this runs, the code running now has returned.
    _willStopClock = true;
    scheduleMicrotask(() {
      _willStopClock = false;
      stopClock();
    });
  }

  /// Stops counting time, for work that is done while the event it runs in goes
  /// on to other things, such as drawing the frame.
  @internal
  void stopClock() {
    final since = _runningSince;
    if (since == null) return;
    _usedMicroseconds += _readMicroseconds() - since;
    _runningSince = null;
  }

  void _resume() {
    stopClock();
    _usedMicroseconds = 0;
    // Work that waits again meanwhile has had its turn. The first goes ahead
    // whatever the budget, so that every frame gets something done.
    final count = _waiting.length;
    for (var i = 0; i < count && _waiting.isNotEmpty; i++) {
      if (i > 0 && _isSpent) break;
      startClock();
      _waiting.removeFirst().complete();
      stopClock();
    }
    if (_waiting.isNotEmpty) _requestFrame();
  }

  void _requestFrame() {
    if (!_hasFrames) _timer ??= Timer(Duration.zero, _resumeWithoutFrame);
    if (_willRequestFrame) return;
    _willRequestFrame = true;
    scheduleMicrotask(() {
      _willRequestFrame = false;
      if (_waiting.isNotEmpty) onFrameNeeded?.call();
    });
  }

  void _resumeWithoutFrame() {
    _timer = null;
    _resume();
  }
}

/// Performs [steps], in one go without a [budget] and otherwise over as many
/// frames as it takes.
///
/// Each step is what [steps] does to produce one element. [isCancelled] is
/// asked after each wait, since nothing else runs in between. Returns whether
/// all steps ran.
@internal
Future<bool> runSteps(
  Iterable<void> steps, {
  StreamingBudget? budget,
  bool Function()? isCancelled,
}) async {
  final iterator = steps.iterator;
  if (budget == null) {
    while (iterator.moveNext()) {}
    return true;
  }
  do {
    if (budget.isSpent) {
      await budget.nextFrame();
      if (isCancelled?.call() ?? false) return false;
    }
  } while (iterator.moveNext());
  budget.stopClock();
  return true;
}
