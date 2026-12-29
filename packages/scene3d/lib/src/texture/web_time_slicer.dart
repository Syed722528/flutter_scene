import 'dart:async';
import 'dart:typed_data';

import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene_core/src/base/foundation.dart';

import 'web_time_slicer_yield_stub.dart'
    if (dart.library.js_interop) 'web_time_slicer_yield_web.dart';

// TODO(web-texture-chunking): one large texture still blocks for its whole
// decode (about 60 ms for a 2048 squared mip chain). Yield between mip levels,
// and between bands of block rows within the top level.

/// Runs synchronous texture work one item at a time, yielding to the event
/// loop before an item once [sliceBudget] has passed since the last yield.
///
/// The web has no isolates, so [compute] runs its callback on the calling
/// thread, and a batch of transcodes or mip builds would otherwise block
/// frames until the whole batch finished.
final class WebTimeSlicer {
  WebTimeSlicer({this.sliceBudget = const Duration(milliseconds: 8)});

  final Duration sliceBudget;

  // Wall time rather than time spent in items, so the uploads and other work
  // that run in the same turn between items count toward the budget too.
  final Stopwatch _sinceYield = Stopwatch()..start();
  Future<void> _tail = Future<void>.value();

  /// Runs [work] after every item queued before it.
  Future<T> run<T>(T Function() work) {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return _runAfter(previous, done, work);
  }

  Future<T> _runAfter<T>(
    Future<void> previous,
    Completer<void> done,
    T Function() work,
  ) async {
    await previous;
    try {
      if (_sinceYield.elapsed >= sliceBudget) {
        await yieldWebTimeSlice();
        _sinceYield.reset();
      }
      return work();
    } finally {
      done.complete();
    }
  }
}

/// The slicer texture transcodes and mip builds share on the web.
final WebTimeSlicer webTimeSlicer = WebTimeSlicer();

/// Runs [callback] through [compute] natively, or through [webTimeSlicer] on
/// the web.
///
/// With a [budget], what runs on the calling thread is a step of it: copying
/// [message] to the isolate, or on the web the whole [callback].
Future<R> computeOrSlice<M, R>(
  R Function(M) callback,
  M message, {
  StreamingBudget? budget,
}) async {
  if (budget != null) {
    if (budget.isSpent) await budget.nextFrame();
    if (kIsWeb) return callback(message);
  }
  return kIsWeb
      ? webTimeSlicer.run(() => callback(message))
      : compute(callback, message);
}

/// [bytes] in a form that is cheap to send to an isolate.
///
/// Sending a view copies the whole buffer behind it, which for a payload in a
/// scene container is the entire file.
Uint8List bytesToSend(Uint8List bytes) =>
    kIsWeb || bytes.lengthInBytes == bytes.buffer.lengthInBytes
    ? bytes
    : Uint8List.fromList(bytes);
