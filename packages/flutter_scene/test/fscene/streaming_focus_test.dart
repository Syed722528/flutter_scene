// Covers StreamingFocus: how it follows viewpoints, how far ahead of them it
// reaches, and the order it loads in. Plain maths, so nothing touches the GPU.

import 'dart:math' as math;

import 'package:flutter_scene/fscene.dart';
import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: implementation_imports
import 'package:scene3d/src/fscene/stream/streaming_focus.dart';
// ignore: implementation_imports
import 'package:scene3d/src/render/render_scene.dart';
import 'package:vector_math/vector_math.dart';

const double _frame = 1 / 60;

/// The world-space box from [min] to [max].
SubtreeExtent _box(Vector3 min, Vector3 max) =>
    SubtreeExtent(Aabb3.minMax(min, max))..update(Node());

SubtreeExtent _point(Vector3 at) => _box(at, at);

/// A cube of [size] around [at].
SubtreeExtent _cube(Vector3 at, double size) =>
    _box(at - Vector3.all(size / 2), at + Vector3.all(size / 2));

/// Drives one viewpoint and tells how far ahead of it the focus looks.
class _Driver {
  _Driver({double lookAhead = 2})
    : focus = StreamingFocus(lookAhead: lookAhead);

  final StreamingFocus focus;
  final Vector3 position = Vector3.zero();

  void step(double seconds, [Vector3? by]) {
    if (by != null) position.add(by);
    focus.update([StreamingViewpoint(position)], seconds);
  }

  /// Moves at [velocity] for [seconds], in frames of [frame].
  void go(Vector3 velocity, double seconds, {double frame = _frame}) {
    for (var i = 0; i < (seconds / frame).round(); i++) {
      step(frame, velocity * frame);
    }
  }

  /// How much nearer something far off in [direction] gets.
  double leadToward(Vector3 direction) {
    final far = _point(position + direction * 10000);
    final distance = focus.distanceTo(far);
    return distance - focus.reachOf(far, distance);
  }

  /// The most it looks ahead for in any level direction.
  double get lead {
    var most = 0.0;
    for (var i = 0; i < 64; i++) {
      final angle = i * math.pi / 32;
      most = math.max(
        most,
        leadToward(Vector3(math.cos(angle), 0, math.sin(angle))),
      );
    }
    return most;
  }
}

final Vector3 _x = Vector3(1, 0, 0);

void main() {
  group('extent', () {
    test('follows its placeholder and the nodes above it', () {
      final parent = Node();
      final placeholder = Node();
      parent.add(placeholder);
      final extent = SubtreeExtent(
        Aabb3.minMax(Vector3(-1, -2, -3), Vector3(1, 2, 3)),
      )..update(placeholder);
      expect(extent.center, Vector3.zero());
      expect(extent.halfSize, Vector3(1, 2, 3));

      placeholder.localTransform = Matrix4.translationValues(5, 0, 0);
      extent.update(placeholder);
      expect(extent.center, Vector3(5, 0, 0));

      parent.localTransform = Matrix4.rotationY(math.pi / 2);
      extent.update(placeholder);
      expect(extent.center.z, closeTo(-5, 1e-5));
      expect(extent.halfSize.x, closeTo(3, 1e-5));
      expect(extent.halfSize.z, closeTo(1, 1e-5));
    });

    test('is a point without bounds', () {
      final extent = SubtreeExtent(null)
        ..update(Node(localTransform: Matrix4.translationValues(3, 4, 0)));
      expect(extent.distanceTo(Vector3.zero()), 5);
    });
  });

  group('motion', () {
    test('a steady viewpoint is looked ahead for by its speed', () {
      final driver = _Driver()..go(_x * 30, 3);
      expect(driver.leadToward(_x), closeTo(60, 0.6));
      expect(driver.leadToward(-_x), 0);
    });

    test('nothing is looked ahead for by default', () {
      final driver = _Driver(lookAhead: 0)..go(_x * 30, 3);
      expect(driver.lead, 0);
    });

    test('a viewpoint that stops is no longer looked ahead for', () {
      final driver = _Driver()..go(_x * 30, 3);
      driver.go(Vector3.zero(), 1.5);
      expect(driver.lead, lessThan(1));
    });

    test('uneven frames, with the camera read a frame late', () {
      final driver = _Driver();
      final random = math.Random(3);
      var before = _frame;
      for (var i = 0; i < 600; i++) {
        final seconds = [0.008, 0.016, 0.033, 0.05][random.nextInt(4)];
        driver.step(seconds, _x * (30 * before));
        before = seconds;
        if (i > 100) expect(driver.leadToward(_x), closeTo(60, 21));
      }
    });

    test('a slow frame does not look like a jump', () {
      final driver = _Driver()..go(_x * 30, 3);
      driver
        ..step(0.4, _x * (30 * _frame))
        ..step(_frame, _x * (30 * 0.4));
      expect(driver.leadToward(_x), greaterThan(40));
    });

    test('frames that take no time lose no motion', () {
      final driver = _Driver();
      for (var i = 0; i < 180; i++) {
        driver
          ..step(0, _x * (15 * _frame))
          ..step(_frame, _x * (15 * _frame));
      }
      expect(driver.leadToward(_x), closeTo(60, 0.6));
    });

    test('a viewpoint that moves on some frames only', () {
      final driver = _Driver();
      for (var i = 0; i < 100; i++) {
        driver
          ..step(_frame)
          ..step(_frame)
          ..step(_frame, _x * (30 * 3 * _frame));
      }
      expect(driver.leadToward(_x), closeTo(60, 8));
    });

    test('a long gap between frames is no burst of speed', () {
      final driver = _Driver()..go(_x * 30, 3);
      driver.step(20, _x * 10);
      expect(driver.leadToward(_x), closeTo(1, 0.01));
      driver.step(_frame, _x * 0.1);
      expect(driver.leadToward(_x), lessThan(2.5));
    });

    test('a jump is not motion', () {
      final driver = _Driver()..go(Vector3.zero(), 1);
      driver.step(_frame, _x * 500);
      for (var i = 0; i < 120; i++) {
        expect(driver.lead, 0);
        driver.step(_frame);
      }
    });

    test('neither are two jumps in a row', () {
      final driver = _Driver()..go(Vector3.zero(), 1);
      driver.step(_frame, _x * 500);
      driver.step(_frame, Vector3(-20, 0, 400));
      for (var i = 0; i < 60; i++) {
        expect(driver.lead, 0);
        driver.step(_frame);
      }
    });

    test('a jump starts the motion over', () {
      final driver = _Driver()..go(_x * 30, 3);
      driver.step(_frame, Vector3(0, 0, 800));
      expect(driver.lead, 0);
      driver.go(_x * 30, 2);
      expect(driver.leadToward(_x), closeTo(60, 0.6));
      expect(driver.leadToward(Vector3(0, 0, 1)), closeTo(0, 0.6));
    });

    test('a shaking camera stays about where it is', () {
      final driver = _Driver();
      final random = math.Random(5);
      for (var i = 0; i < 600; i++) {
        driver.position.setValues(
          random.nextDouble() * 0.2 - 0.1,
          0,
          random.nextDouble() * 0.2 - 0.1,
        );
        driver.step(_frame);
        expect(driver.lead, lessThan(2));
      }
    });

    test('a circling camera is looked ahead for along its circle', () {
      final driver = _Driver();
      for (var i = 0; i < 1200; i++) {
        final angle = i * _frame * 0.5;
        driver.position.setValues(
          20 * math.cos(angle),
          0,
          20 * math.sin(angle),
        );
        driver.step(_frame);
        if (i < 120) continue;
        // It goes 10 a second, and gets at most 40 away.
        expect(driver.lead, inInclusiveRange(15, 20.1));
        final along = Vector3(-math.sin(angle), 0, math.cos(angle));
        expect(driver.leadToward(along), greaterThan(15));
      }
    });

    test('is limited to the longest lead', () {
      final focus = StreamingFocus(lookAhead: 2);
      for (var i = 0; i < 300; i++) {
        focus.update(
          [StreamingViewpoint(Vector3(i * 5, 0, 0))],
          _frame,
          maxLead: 150,
        );
      }
      final ahead = _point(Vector3(299 * 5 + 1000, 0, 0));
      expect(focus.reachOf(ahead, focus.distanceTo(ahead)), closeTo(850, 0.1));
    });

    test('is forgotten on reset', () {
      final driver = _Driver()..go(_x * 30, 3);
      driver.focus.reset();
      expect(driver.focus.isEmpty, isTrue);
      driver.step(_frame, _x * 0.5);
      expect(driver.lead, 0);
    });

    test('viewpoints that come and go take no motion from each other', () {
      final focus = StreamingFocus(lookAhead: 2);
      final still = Vector3(0, 0, 100);
      Vector3 car(int i) => Vector3(i * 0.5, 0, 0);
      double reach(double x, double z) {
        final extent = _point(Vector3(x, 0, z));
        return focus.reachOf(extent, focus.distanceTo(extent));
      }

      for (var i = 0; i < 120; i++) {
        focus.update([
          StreamingViewpoint(car(i)),
          StreamingViewpoint(still),
        ], _frame);
      }
      expect(reach(59.5 + 100, 0), closeTo(40, 0.6));
      expect(reach(0, 1100), closeTo(1000, 0.1));

      // The car leaves, and the other viewpoint takes its place in the list.
      focus.update([StreamingViewpoint(still)], _frame);
      expect(reach(1000, 100), closeTo(1000, 0.1));
      expect(reach(0, 1100), closeTo(1000, 0.1));
      expect(reach(0, -900), closeTo(1000, 0.1));

      // It comes back, in front.
      for (var i = 0; i < 60; i++) {
        focus.update([
          StreamingViewpoint(car(i)),
          StreamingViewpoint(still),
        ], _frame);
        expect(reach(0, 1100), closeTo(1000, 0.1));
      }
      expect(reach(29.5 + 100, 0), closeTo(40, 2));
    });
  });

  group('reach', () {
    test('is the least distance along the way', () {
      final random = math.Random(11);
      double number(double size) => (random.nextDouble() * 2 - 1) * size;
      // Often zero, for ways along the axes, flat boxes, and points.
      double sometimes(double size) =>
          random.nextInt(4) == 0 ? 0 : number(size);
      var nearer = 0, touching = 0;
      for (var i = 0; i < 3000; i++) {
        final focus = StreamingFocus(lookAhead: 1);
        final step = Vector3(sometimes(60), sometimes(60), sometimes(60));
        final position = Vector3(number(80), number(80), number(80));
        // Long steps leave no trace of the smoothing.
        for (var k = 3; k >= 0; k--) {
          focus.update([
            StreamingViewpoint(position - step * (k * 100.0)),
          ], 100);
        }
        final center = Vector3(number(40), number(40), number(40));
        final half = Vector3(
          sometimes(30).abs(),
          sometimes(30).abs(),
          sometimes(30).abs(),
        );
        final extent = _box(center - half, center + half);
        final distance = focus.distanceTo(extent);
        final reach = focus.reachOf(extent, distance);

        var sampled = double.infinity;
        for (var k = 0; k <= 1000; k++) {
          sampled = math.min(
            sampled,
            extent.distanceTo(position + step * (k / 1000)),
          );
        }
        expect(distance, closeTo(extent.distanceTo(position), 1e-3));
        expect(reach, lessThanOrEqualTo(distance));
        expect(reach, lessThanOrEqualTo(sampled + 1e-2));
        expect(reach, greaterThanOrEqualTo(sampled - 0.06 - 1e-2));
        if (reach < distance - 1) nearer++;
        if (reach == 0 && distance > 1) touching++;
      }
      // The cases above were worth trying.
      expect(nearer, greaterThan(500));
      expect(touching, greaterThan(15));
    });

    test('a fast viewpoint skips nothing on its way', () {
      final driver = _Driver()..go(_x * 3000, 1);
      // A small thing off to the side, passed within the time looked ahead.
      final aside = _cube(driver.position + Vector3(2500, 0, 10), 2);
      final distance = driver.focus.distanceTo(aside);
      expect(driver.focus.reachOf(aside, distance), closeTo(9, 0.1));
    });
  });

  group('priority', () {
    double priority(SubtreeExtent extent, List<StreamingViewpoint> viewpoints) {
      final focus = StreamingFocus()..update(viewpoints, _frame);
      return focus.priorityOf(extent, focus.distanceTo(extent));
    }

    test('goes by distance alone for points around a still viewpoint', () {
      final still = [StreamingViewpoint(Vector3.zero())];
      expect(
        priority(_point(Vector3(0, 0, -30)), still),
        lessThan(priority(_point(Vector3(31, 0, 0)), still)),
      );
    });

    test('puts what is in view first, but not before what is near', () {
      final looking = [StreamingViewpoint(Vector3.zero(), forward: _x)];
      final front = priority(_cube(Vector3(50, 0, 0), 10), looking);
      final side = priority(_cube(Vector3(0, 0, 50), 10), looking);
      final behind = priority(_cube(Vector3(-50, 0, 0), 10), looking);
      final justBehind = priority(_cube(Vector3(-15, 0, 0), 10), looking);
      expect(front, lessThan(side));
      expect(side, lessThan(behind));
      expect(justBehind, lessThan(front));
    });

    test('puts what a viewpoint is inside of first', () {
      final driver = _Driver()..go(_x * 50, 2);
      final inside = _cube(driver.position, 30);
      expect(driver.focus.priorityOf(inside, 0), 0);
    });

    test('puts what lies ahead first', () {
      final driver = _Driver()..go(_x * 30, 3);
      double at(Vector3 offset) {
        final extent = _cube(driver.position + offset, 10);
        return driver.focus.priorityOf(extent, driver.focus.distanceTo(extent));
      }

      final ahead = at(_x * 60);
      expect(ahead, lessThan(at(Vector3(0, 0, 50))));
      expect(ahead, lessThan(at(_x * -40)));
      expect(ahead, lessThan(at(_x * 90)));
    });

    test('puts large things before small ones as far away', () {
      final still = [StreamingViewpoint(Vector3.zero())];
      final small = _box(Vector3(50, 0, 0), Vector3(52, 2, 2));
      final large = _box(Vector3(50, 0, 0), Vector3(110, 60, 60));
      final smallNear = _box(Vector3(10, 0, 0), Vector3(12, 2, 2));
      expect(priority(large, still), lessThan(priority(small, still)));
      expect(priority(smallNear, still), lessThan(priority(large, still)));
    });

    test('goes by the viewpoint that needs it most', () {
      final both = [
        StreamingViewpoint(Vector3.zero(), forward: _x),
        StreamingViewpoint(Vector3(1000, 0, 0), forward: _x),
      ];
      final nearSecond = _cube(Vector3(1030, 0, 0), 10);
      final nearFirst = _cube(Vector3(60, 0, 0), 10);
      expect(priority(nearSecond, both), lessThan(priority(nearFirst, both)));
      expect(
        priority(nearSecond, both),
        closeTo(priority(nearSecond, [both.last]), 1e-6),
      );
    });
  });

  group('drive through a grid', () {
    test('few pieces are late where nearest first is late for most', () {
      final nearest = _drive(60, _NearestFirst());
      final focused = _drive(60, StreamingFocus(lookAhead: 2));
      expect(nearest.late / nearest.needed, greaterThan(0.8));
      expect(focused.late / focused.needed, lessThan(0.35));
      expect(focused.missingSeconds, lessThan(nearest.missingSeconds / 3));
    });

    test('nothing is late at a speed the loads can keep up with', () {
      final focused = _drive(30, StreamingFocus(lookAhead: 2));
      expect(focused.late, 0);
      expect(focused.needed, greaterThan(50));
    });
  });

  test('a car that weaves and changes speed loads each piece once', () async {
    final host = SceneDocument();
    for (var row = -8; row <= 8; row++) {
      for (var column = -4; column <= 30; column++) {
        host
            .createNode(
              name: '$column $row',
              root: true,
              transform: TrsTransform(
                translation: Vector3(column * 50, 0, row * 50),
              ),
            )
            .instance = PrefabInstanceSpec(
          source: const AssetRef('cell'),
          load: LoadPolicy.lazy,
        );
      }
    }
    final world = realizeScene(host);
    final scene = RenderScene();
    final position = Vector3.zero();
    final starts = <String, int>{};
    var aheadLoaded = false;
    var aheadShown = false;
    final streaming = SubtreeStreamingComponent(
      loadDistance: 150,
      lookAhead: 2,
      maxConcurrentLoads: 100,
      viewpoints: () => [StreamingViewpoint(position)],
      loader: (request) async {
        final name = request.placeholder.name;
        starts[name] = (starts[name] ?? 0) + 1;
        final content = SceneDocument()
          ..createNode(name: 'content', root: true);
        final x = request.placeholder.localTransform.getTranslation().x;
        aheadLoaded |= x > position.x + 190;
        return prepareSubtree(request.placeholder, load: (_) async => content);
      },
    );
    world.addComponent(streaming);
    world.debugMountInto(scene);

    for (var i = 0; i < 1500; i++) {
      final time = i * _frame;
      final speed = 30 + 6 * math.sin(time * 1.7);
      final heading = 0.15 * math.sin(time * 2.3);
      position.x += math.cos(heading) * speed * _frame;
      position.z += math.sin(heading) * speed * _frame;
      world.scenePrePass(_frame);
      await pumpEventQueue(times: 5);
      aheadShown |= world.children.any(
        (cell) =>
            isSubtreeLoaded(cell) &&
            cell.localTransform.getTranslation().x > position.x + 190,
      );
    }
    expect(aheadLoaded, isTrue);
    expect(aheadShown, isFalse);
    expect(starts.length, greaterThan(100));
    expect(starts.values.where((count) => count > 1), isEmpty);
  });
}

/// Loads the nearest piece first, whatever the motion.
class _NearestFirst extends StreamingFocus {
  @override
  double priorityOf(SubtreeExtent extent, double distance) => distance;
}

class _Piece {
  _Piece(this.extent);

  final SubtreeExtent extent;
  bool isLoaded = false;
  double? readyAt;
  double priority = 0;
  bool wasNeeded = false;
}

/// Drives in a straight line through a grid of pieces 50 apart for 30 seconds,
/// with two loads at a time that take half a second each. A piece is late when
/// it has not loaded once the viewpoint is within half the load distance.
({int needed, int late, double missingSeconds}) _drive(
  double speed,
  StreamingFocus focus,
) {
  const loadDistance = 150.0, unloadDistance = 180.0;
  final direction = Vector3(math.cos(0.4), 0, math.sin(0.4));
  final pieces = [
    for (var x = -4; x < speed * 30 / 50 + 8; x++)
      for (var z = -4; z < speed * 15 / 50 + 8; z++)
        _Piece(_cube(Vector3(x * 50, 0, z * 50), 40)),
  ];
  for (final piece in pieces) {
    piece.isLoaded = piece.extent.distanceTo(Vector3.zero()) <= loadDistance;
  }
  var loading = 0, needed = 0, late = 0;
  var missingSeconds = 0.0;
  for (var frame = 0; frame < 1800; frame++) {
    final time = frame * _frame;
    final position = direction * (speed * time);
    focus.update(
      [StreamingViewpoint(position, forward: direction)],
      _frame,
      maxLead: loadDistance,
    );
    final waiting = <_Piece>[];
    for (final piece in pieces) {
      final readyAt = piece.readyAt;
      if (readyAt != null && readyAt <= time) {
        loading--;
        piece
          ..readyAt = null
          ..isLoaded = true;
      }
      final distance = focus.distanceTo(piece.extent);
      final reach = focus.reachOf(piece.extent, distance);
      if (piece.isLoaded) {
        piece.isLoaded = reach <= unloadDistance;
      } else if (piece.readyAt == null && reach <= loadDistance) {
        piece.priority = focus.priorityOf(piece.extent, distance);
        waiting.add(piece);
      }
      final isNeeded = distance <= loadDistance / 2;
      if (isNeeded && !piece.isLoaded) missingSeconds += _frame;
      if (isNeeded && !piece.wasNeeded) {
        needed++;
        if (!piece.isLoaded) late++;
      }
      piece.wasNeeded = isNeeded;
    }
    waiting.sort((a, b) => a.priority.compareTo(b.priority));
    for (final piece in waiting.take(2 - loading)) {
      piece.readyAt = time + 0.5;
      loading++;
    }
  }
  return (needed: needed, late: late, missingSeconds: missingSeconds);
}
