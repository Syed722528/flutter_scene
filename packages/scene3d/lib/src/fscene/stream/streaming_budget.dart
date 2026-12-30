import 'dart:async';
import 'dart:math' as math;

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
/// A slow device draws few frames, and a fixed time in each would add up to very
/// little. So once frames take long, streaming gets proportionally more of each,
/// up to [maxTimePerFrame]. Set that to [timePerFrame] for a fixed time.
///
/// Before the first [beginFrame], and after [release], there are no frames to
/// go by. Work then takes turns with the event loop instead, up to
/// [timePerFrame] at a time.
/// {@category Assets and loading}
class StreamingBudget {
  /// Creates a budget of [timePerFrame], and up to [maxTimePerFrame] when
  /// frames are long.
  StreamingBudget({
    this.timePerFrame = const Duration(milliseconds: 4),
    this.maxTimePerFrame = const Duration(milliseconds: 12),
  }) : _readMicroseconds = _stopwatchMicroseconds;

  /// A budget that reads the time from [readMicroseconds].
  @visibleForTesting
  StreamingBudget.withClock(
    this._readMicroseconds, {
    this.timePerFrame = const Duration(milliseconds: 4),
    this.maxTimePerFrame = const Duration(milliseconds: 12),
  });

  static final Stopwatch _stopwatch = Stopwatch()..start();
  static int _stopwatchMicroseconds() => _stopwatch.elapsedMicroseconds;

  final int Function() _readMicroseconds;

  /// The time streaming work may take in a frame at 60 frames per second or
  /// more.
  Duration timePerFrame;

  /// The most time streaming work may take in one frame, however long frames
  /// are. At or below [timePerFrame], every frame gets [timePerFrame].
  Duration maxTimePerFrame;

  static const int _usualFrameMicroseconds = 16667;

  // How many frames to judge the device by, and how many it takes at least. A
  // slow one may still draw most frames fast and then wait for the GPU in one,
  // so it goes by their average.
  static const int _recentFrames = 16;
  static const int _leastFrames = 8;

  // Every which turn goes to the work that waited longest, whatever its
  // priority, so that all of it gets on.
  static const int _fairTurn = 4;

  /// Called when work starts to wait for a frame, so a view that draws on
  /// demand can be woken to provide one.
  ///
  /// Runs in a microtask, since a view that is drawing ignores requests for
  /// another frame until it is done.
  void Function()? onFrameNeeded;

  // Work waiting for time, longest first.
  List<_Waiter> _waiting = [];
  int _turns = 0;

  // When the frame began, and how long the last few took without the streaming
  // in them. Counting that too would let the budget feed itself.
  int? _frameBegan;
  final List<int> _frameLengths = [];

  // What [timePerFrame] comes to in this frame.
  int? _limitMicroseconds;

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
    return _usedMicroseconds + running >=
        (_limitMicroseconds ?? timePerFrame.inMicroseconds);
  }

  /// Completes once there is time again.
  ///
  /// The code awaiting it resumes inside [beginFrame], so what it does shows in
  /// that same frame. Waiting work takes turns in the order it began to wait,
  /// except that work given a priority goes first.
  Future<void> nextFrame() => _nextFrame(null);

  /// This budget, for work that goes before other work whose [priority] is
  /// higher, and before all that has none.
  ///
  /// It is asked for whenever time is handed out.
  @internal
  StreamingBudget withPriority(double Function() priority) =>
      _PrioritizedBudget(this, priority);

  Future<void> _nextFrame(double Function()? priority) {
    stopClock();
    // Synchronous, so that [_resume] sees how long each piece of work took
    // before it lets the next one go.
    final turn = Completer<void>.sync();
    _waiting.add(_Waiter(turn, priority));
    _requestFrame();
    return turn.future;
  }

  /// Starts a frame: renews the time and resumes waiting work.
  void beginFrame() {
    stopClock();
    final now = _readMicroseconds();
    final began = _frameBegan;
    if (_hasFrames && began != null) {
      if (_frameLengths.length == _recentFrames) _frameLengths.removeAt(0);
      _frameLengths.add(now - began - _usedMicroseconds);
    }
    _frameBegan = now;
    _limitMicroseconds = _limitForFrame();
    _hasFrames = true;
    _timer?.cancel();
    _timer = null;
    _resume();
  }

  /// Lets work go on without frames until the next [beginFrame], for when no
  /// more are coming.
  void release() {
    _hasFrames = false;
    _frameBegan = null;
    _frameLengths.clear();
    _limitMicroseconds = null;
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

  int _limitForFrame() {
    final usual = timePerFrame.inMicroseconds;
    final count = _frameLengths.length;
    if (count < _leastFrames) return usual;
    // Without the longest: one late frame, or the first after a view on demand
    // slept, is no sign of a slow device.
    final total = _frameLengths.fold(0, (sum, length) => sum + length);
    final frame = (total - _frameLengths.reduce(math.max)) ~/ (count - 1);
    return math.max(
      usual,
      math.min(
        usual * frame ~/ _usualFrameMicroseconds,
        maxTimePerFrame.inMicroseconds,
      ),
    );
  }

  void _resume() {
    stopClock();
    _usedMicroseconds = 0;
    // Work that waits again meanwhile has had its turn. The first goes ahead
    // whatever the budget, so that every frame gets something done.
    final waiting = _waiting;
    _waiting = [];
    for (var i = 0; waiting.isNotEmpty; i++) {
      if (i > 0 && _isSpent) break;
      final next = waiting.removeAt(_nextOf(waiting));
      startClock();
      next.turn.complete();
      stopClock();
    }
    if (waiting.isNotEmpty) _waiting = waiting..addAll(_waiting);
    if (_waiting.isNotEmpty) _requestFrame();
  }

  int _nextOf(List<_Waiter> waiting) {
    if (++_turns % _fairTurn == 0) return 0;
    var first = 0;
    var lowest = waiting.first.priority;
    for (var i = 1; i < waiting.length; i++) {
      final priority = waiting[i].priority;
      if (priority < lowest) {
        first = i;
        lowest = priority;
      }
    }
    return first;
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

class _Waiter {
  _Waiter(this.turn, this._priority);

  final Completer<void> turn;
  final double Function()? _priority;

  double get priority => _priority?.call() ?? double.infinity;
}

/// The time of another budget, handed out by priority.
class _PrioritizedBudget extends StreamingBudget {
  _PrioritizedBudget(this._budget, this._priority);

  final StreamingBudget _budget;
  final double Function() _priority;

  @override
  Duration get timePerFrame => _budget.timePerFrame;
  @override
  set timePerFrame(Duration value) => _budget.timePerFrame = value;

  @override
  Duration get maxTimePerFrame => _budget.maxTimePerFrame;
  @override
  set maxTimePerFrame(Duration value) => _budget.maxTimePerFrame = value;

  @override
  bool get isSpent => _budget.isSpent;

  @override
  Future<void> _nextFrame(double Function()? priority) =>
      _budget._nextFrame(priority ?? _priority);

  @override
  void beginFrame() => _budget.beginFrame();

  @override
  void release() => _budget.release();

  @override
  void startClock() => _budget.startClock();

  @override
  void stopClock() => _budget.stopClock();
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
