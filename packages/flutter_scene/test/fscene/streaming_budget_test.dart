// Covers StreamingBudget and what realizes and preloads within one. Time is a
// counter the work itself advances, and the GPU is an in-memory stand-in, so
// these say what lands in which frame but not what it costs on a device.

// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:scene/scene.dart';
import 'package:scene3d/src/components/component.dart';
import 'package:scene3d/src/components/mesh_component.dart';
import 'package:scene3d/src/fscene/realize/component_codec.dart';
import 'package:scene3d/src/fscene/realize/realize.dart';
import 'package:scene3d/src/fscene/realize/resource_realizer.dart';
import 'package:scene3d/src/fscene/stream/streaming_budget.dart';
import 'package:scene3d/src/geometry/interleaved_layout.dart';
import 'package:scene3d/src/importer/constants.dart';
import 'package:scene3d/src/node.dart';
import 'package:scene3d/src/texture/web_time_slicer.dart' show bytesToSend;
import 'package:scene_core/src/gpu/api/_gpu.dart' as gpu;
import 'package:vector_math/vector_math.dart' show Vector3;

class _Clock {
  int micros = 0;
  int perRead = 0;

  void spend(double milliseconds) => micros += (milliseconds * 1000).round();

  late final StreamingBudget budget = StreamingBudget.withClock(
    () => micros += perRead,
  );
}

void main() {
  late _Clock clock;
  late StreamingBudget budget;
  setUp(() {
    clock = _Clock();
    budget = clock.budget;
  });

  /// Logs [name] for each of [count] steps of [milliseconds].
  Future<void> work(
    List<String> log,
    String name,
    int count, [
    double milliseconds = 1,
  ]) async {
    for (var i = 0; i < count; i++) {
      if (budget.isSpent) await budget.nextFrame();
      clock.spend(milliseconds);
      log.add(name);
    }
  }

  group('StreamingBudget', () {
    test('work resumes inside the frame and stops when time is up', () async {
      final log = <String>[];
      budget.beginFrame();
      unawaited(work(log, 'a', 10));
      expect(log, hasLength(4));
      await pumpEventQueue();
      expect(log, hasLength(4));

      budget.beginFrame();
      expect(log, hasLength(8));
      budget.beginFrame();
      expect(log, hasLength(10));
    });

    test('all work shares the time, and takes turns', () async {
      final log = <String>[];
      budget.beginFrame();
      for (final name in ['a', 'b', 'c']) {
        unawaited(work(log, name, 8));
      }
      expect(log.join(), 'aaaa');
      for (var i = 0; i < 5; i++) {
        budget.beginFrame();
      }
      // Longest waiting first, and to the back of the line after a frame.
      expect(log.join(), 'aaaaaaaabbbbccccbbbbcccc');
    });

    test('several short waits fit in one frame', () {
      final log = <String>[];
      budget.beginFrame();
      clock.perRead = 0;
      unawaited(work(log, 'x', 4));
      for (final name in ['a', 'b', 'c']) {
        unawaited(work(log, name, 1));
      }
      expect(log.join(), 'xxxx');
      budget.beginFrame();
      expect(log.join(), 'xxxxabc');
    });

    test('a step longer than the frame still leaves one step a frame', () {
      final log = <String>[];
      budget.beginFrame();
      unawaited(work(log, 'a', 3, 50));
      unawaited(work(log, 'b', 3, 50));
      for (var frame = 1; frame <= 6; frame++) {
        expect(log, hasLength(frame));
        budget.beginFrame();
      }
      expect(log.join(), 'aababb');
    });

    test('a budget of nothing still gets on', () {
      final log = <String>[];
      budget.timePerFrame = Duration.zero;
      budget.beginFrame();
      unawaited(work(log, 'a', 3));
      for (var i = 0; i < 3; i++) {
        budget.beginFrame();
      }
      expect(log, hasLength(3));
    });

    test('work between frames counts toward the last one', () async {
      final log = <String>[];
      budget.beginFrame();
      unawaited(work(log, 'a', 3));
      await pumpEventQueue();
      // Not streaming, so not counted.
      clock.spend(100);

      unawaited(work(log, 'b', 3));
      expect(log.join(), 'aaab');
      await pumpEventQueue();
      budget.beginFrame();
      expect(log.join(), 'aaabbb');
    });

    test('time ends with the work, not with the event it ran in', () async {
      budget.beginFrame();
      unawaited(
        runSteps(Iterable.generate(2, (_) => clock.spend(1)), budget: budget),
      );
      // Such as drawing the frame.
      clock.spend(100);
      expect(budget.isSpent, isFalse);
      await null;
      await null;

      // Work that does not say it is done is counted to the end of the event.
      clock.spend(1);
      await null;
      clock.spend(100);
      expect(budget.isSpent, isFalse);
    });

    test('asks for a frame once work waits, and only then', () async {
      var asked = 0;
      budget.onFrameNeeded = () => asked++;
      budget.beginFrame();
      await work([], 'a', 3);
      await pumpEventQueue();
      expect(asked, 0);

      budget.beginFrame();
      unawaited(work([], 'a', 5));
      unawaited(work([], 'b', 1));
      // A view that is drawing would not hear it.
      expect(asked, 0);
      await pumpEventQueue();
      expect(asked, 1);

      budget.beginFrame();
      await pumpEventQueue();
      expect(asked, 1);
    });

    test('asks again for work a frame did not get to', () async {
      var asked = 0;
      budget.onFrameNeeded = () => asked++;
      budget.beginFrame();
      unawaited(work([], 'x', 5, 4));
      final log = <String>[];
      unawaited(work(log, 'a', 1, 10));
      unawaited(work(log, 'b', 1, 10));
      // On demand: every frame has to be asked for.
      var frames = 0;
      while (true) {
        final before = asked;
        await pumpEventQueue();
        if (asked == before && frames > 0) break;
        frames++;
        budget.beginFrame();
        if (frames > 50) fail('never settles');
      }
      expect(log, ['a', 'b']);
    });

    test('goes on in slices without any frame', () async {
      final log = <String>[];
      final done = work(log, 'a', 20);
      expect(log, hasLength(4));
      var longest = 4;
      var before = 4;
      while (log.length < 20) {
        await Future<void>.delayed(Duration.zero);
        longest = longest > log.length - before ? longest : log.length - before;
        before = log.length;
      }
      expect(longest, 4);
      await done;
    });

    test('release lets work go on, and a frame takes over again', () async {
      final log = <String>[];
      budget.beginFrame();
      unawaited(work(log, 'a', 16));
      await pumpEventQueue();
      expect(log, hasLength(4));

      budget.release();
      expect(log, hasLength(4));
      budget.beginFrame();
      expect(log, hasLength(8));
      await pumpEventQueue();
      expect(log, hasLength(8));

      budget.release();
      await pumpEventQueue();
      expect(log, hasLength(16));
    });
  });

  group('StreamingBudget on a slow device', () {
    /// Draws [count] frames of [milliseconds] besides streaming, and returns
    /// how many of the one millisecond steps of endless work each got.
    List<int> frames(int count, double milliseconds, List<String> log) => [
      for (var i = 0; i < count; i++)
        () {
          final before = log.length;
          budget.beginFrame();
          clock.spend(milliseconds);
          return log.length - before;
        }(),
    ];

    late List<String> log;
    setUp(() {
      log = [];
      budget.beginFrame();
      unawaited(work(log, 'a', 100000));
    });

    test('takes the usual time while frames are short', () {
      expect(frames(20, 8, log), everyElement(4));
      expect(frames(20, 16, log), everyElement(4));
    });

    test('takes as large a share of long frames as of short ones', () {
      expect(frames(20, 33.3, log).last, 8);
    });

    test('takes no more than the most it may', () {
      expect(frames(20, 1000, log).last, 12);
      budget.maxTimePerFrame = const Duration(milliseconds: 20);
      expect(frames(20, 1000, log).last, 20);
      budget.maxTimePerFrame = Duration.zero;
      expect(frames(20, 1000, log).last, 4);
    });

    test('does not count its own time, which would feed itself', () {
      budget.maxTimePerFrame = const Duration(seconds: 1);
      final taken = frames(200, 33.3, log);
      expect(taken.skip(10), everyElement(8));
    });

    test('takes no more after one late frame, and stops with the last', () {
      frames(20, 12, log);
      expect(frames(1, 2000, log), [4]);
      expect(frames(20, 12, log), everyElement(4));

      frames(20, 50, log);
      expect(frames(1, 12, log), [12]);
      expect(frames(40, 12, log).skip(20), everyElement(4));
    });

    test('takes more when only some frames are long', () {
      // As a phone does that waits for its GPU every few frames.
      final taken = [
        for (var i = 0; i < 20; i++) ...[
          ...frames(1, 185, log),
          ...frames(6, 13, log),
        ],
      ];
      expect(taken.skip(20), everyElement(inInclusiveRange(6, 12)));
    });

    test('starts over after a release', () {
      frames(10, 100, log);
      budget.release();
      expect(frames(4, 100, log), everyElement(4));
    });
  });

  group('priority', () {
    Future<void> workAt(List<String> log, String name, double priority) async {
      final own = budget.withPriority(() => priority);
      for (var i = 0; i < 1000; i++) {
        if (own.isSpent) await own.nextFrame();
        clock.spend(4);
        log.add(name);
      }
    }

    test('the lowest goes first, and the rest still gets on', () {
      final log = <String>[];
      budget.beginFrame();
      unawaited(work(log, 'x', 1000, 4));
      unawaited(workAt(log, 'c', 3));
      unawaited(workAt(log, 'a', 1));
      unawaited(workAt(log, 'b', 2));
      log.clear();
      for (var i = 0; i < 400; i++) {
        budget.beginFrame();
      }
      int count(String name) => log.where((entry) => entry == name).length;
      expect(count('a'), greaterThanOrEqualTo(300));
      for (final name in ['b', 'c', 'x']) {
        expect(count(name), greaterThan(20), reason: name);
      }
    });

    test('is asked for again at every turn', () {
      final log = <String>[];
      var first = 1.0, second = 2.0;
      Future<void> run(String name, double Function() priority) async {
        final own = budget.withPriority(priority);
        for (var i = 0; i < 100; i++) {
          if (own.isSpent) await own.nextFrame();
          clock.spend(4);
          log.add(name);
        }
      }

      budget.beginFrame();
      unawaited(run('a', () => first));
      unawaited(run('b', () => second));
      log.clear();
      for (var i = 0; i < 3; i++) {
        budget.beginFrame();
      }
      expect(log, ['a', 'a', 'a']);
      budget.beginFrame();
      log.clear();
      second = 0;
      for (var i = 0; i < 3; i++) {
        budget.beginFrame();
      }
      expect(log, ['b', 'b', 'b']);
    });
  });

  group('realizeSceneAsync', () {
    SceneDocument document(int count) {
      final document = SceneDocument();
      final parent = document.createNode(name: 'parent', root: true);
      for (var i = 0; i < count; i++) {
        final child = document.createNode(name: 'child $i');
        child.components.add(ComponentSpec('slow'));
        parent.children.add(child.id);
      }
      return document;
    }

    late FsceneComponentRegistry registry;
    late int realized;
    setUp(() {
      realized = 0;
      registry = FsceneComponentRegistry()
        ..register(
          _Codec(() {
            realized++;
            clock.spend(1);
          }),
        );
    });

    test('spreads over frames and builds the same graph', () async {
      Node? root;
      budget.beginFrame();
      unawaited(
        realizeSceneAsync(
          document(10),
          registry: registry,
          budget: budget,
        ).then((value) => root = value),
      );
      await pumpEventQueue();
      expect(realized, 4);
      budget.beginFrame();
      expect(realized, 8);
      budget.beginFrame();
      await pumpEventQueue();

      final parent = root!.children.single;
      expect(
        [for (final child in parent.children) child.name],
        [for (var i = 0; i < 10; i++) 'child $i'],
      );
      expect(parent.children.last.getComponent<_Plain>(), isNotNull);
    });

    test('stops once cancelled', () async {
      var isCancelled = false;
      var isDone = false;
      budget.beginFrame();
      unawaited(
        realizeSceneAsync(
          document(10),
          registry: registry,
          budget: budget,
          isCancelled: () => isCancelled,
        ).then((_) => isDone = true),
      );
      await pumpEventQueue();
      isCancelled = true;
      budget.beginFrame();
      await pumpEventQueue();
      expect(isDone, isTrue);
      expect(realized, 4);
    });

    test('does not wait without a budget', () {
      final root = realizeScene(document(10), registry: registry);
      expect(realized, 10);
      expect(root.children.single.children, hasLength(10));
    });

    test('runs what waits for every component a step at a time', () async {
      final late = <int>[];
      registry.register(
        _Codec(() {}, (context) {
          context.afterRealize.add(() {
            clock.spend(3);
            late.add(realized);
          });
        }),
      );
      budget.beginFrame();
      unawaited(
        realizeSceneAsync(document(4), registry: registry, budget: budget),
      );
      await pumpEventQueue();
      expect(late, hasLength(2));
      budget.beginFrame();
      expect(late, hasLength(4));
    });
  });

  group('GPU uploads', () {
    late _GpuBackend backend;
    setUp(() {
      backend = _GpuBackend(clock);
      gpu.installGpuBackend(backend);
    });

    /// A mesh of [vertices] without indices, beside textures of [sizes] square.
    (SceneDocument, LocalId) document({
      int vertices = 0,
      int meshes = 1,
      List<int> sizes = const [],
    }) {
      final document = SceneDocument();
      LocalId payload(
        PayloadEncoding encoding,
        Uint8List bytes, {
        String? layout,
        String? format,
        int? size,
      }) => document
          .addPayload(
            PayloadSpec(
              document.newId(),
              encoding: encoding,
              layout: layout,
              format: format,
              width: size,
              height: size,
              length: bytes.length,
              bytes: bytes,
            ),
          )
          .id;

      final bytes = Uint8List(vertices * kUnskinnedPerVertexSize);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = i % 251;
      }
      final geometry = document.addResource(
        GeometryResource(
          document.newId(),
          vertices: payload(
            PayloadEncoding.vertexBuffer,
            bytes,
            layout: InterleavedLayoutAdapter.unskinnedSoaLayout,
          ),
          bounds: BoundsSpec(min: Vector3.zero(), max: Vector3.all(1)),
        ),
      );
      final material = document.addResource(
        MaterialResource(document.newId(), type: 'unlit'),
      );
      for (var i = 0; i < meshes; i++) {
        document
            .createNode(root: true)
            .components
            .add(
              ComponentSpec(
                'mesh',
                properties: {
                  'geometry': ResourceRefValue(geometry.id),
                  'material': ResourceRefValue(material.id),
                },
              ),
            );
      }
      for (final size in sizes) {
        document.addResource(
          TextureResource(
            document.newId(),
            payload: payload(
              PayloadEncoding.image,
              Uint8List(size * size * 4),
              format: 'rgba8',
              size: size,
            ),
          ),
        );
      }
      return (document, geometry.id);
    }

    // 6 MiB and some, a millisecond per MiB.
    const vertices = 90000;

    test('large geometry copies over several frames', () async {
      final (doc, id) = document(vertices: vertices);
      Node? root;
      budget.beginFrame();
      unawaited(
        realizeSceneAsync(doc, budget: budget).then((value) => root = value),
      );
      await pumpEventQueue();
      expect(root, isNull);
      expect(backend.longestCopy, lessThanOrEqualTo(1 << 20));
      budget.beginFrame();
      await pumpEventQueue();
      expect(root, isNotNull);
      expect(root!.children.single.mesh, isNotNull);
      expect(backend.buffers.single.isFlushed, isTrue);
      expect(
        backend.buffers.single.bytes,
        orderedEquals(
          doc.payload((doc.resource(id) as GeometryResource).vertices!)!.bytes!,
        ),
      );
    });

    test('two at once copy shared geometry once', () async {
      final (doc, _) = document(vertices: vertices, meshes: 2);
      final resources = ResourceRealizer(doc);
      final roots = <Node>[];
      budget.beginFrame();
      for (var i = 0; i < 2; i++) {
        unawaited(
          realizeSceneAsync(
            doc,
            resources: resources,
            budget: budget,
          ).then(roots.add),
        );
      }
      for (var i = 0; i < 5; i++) {
        budget.beginFrame();
        await pumpEventQueue();
      }
      expect(roots, hasLength(2));
      expect(backend.buffers, hasLength(1));
      expect({
        for (final root in roots)
          for (final node in root.children)
            node.getComponent<MeshComponent>()!.mesh.primitives.single.geometry,
      }, hasLength(1));
    });

    test('asking for part-copied geometry completes it', () async {
      final (doc, id) = document(vertices: vertices);
      final resources = ResourceRealizer(doc);
      budget.beginFrame();
      unawaited(realizeSceneAsync(doc, resources: resources, budget: budget));
      expect(backend.buffers.single.isFlushed, isFalse);
      final geometry = ResourceRealizer.sharing(resources, doc).geometry(id);
      expect(backend.buffers.single.isFlushed, isTrue);
      budget.beginFrame();
      await pumpEventQueue();
      expect(resources.geometry(id), same(geometry));
      expect(backend.buffers, hasLength(1));
    });

    test('textures upload over several frames', () async {
      // 1024 square is 5.3 MiB with its mips.
      final (doc, _) = document(sizes: [1024, 1024, 1024]);
      final resources = ResourceRealizer(doc);
      var isDone = false;
      budget.beginFrame();
      unawaited(resources.preload(budget: budget).then((_) => isDone = true));
      var frames = 1;
      while (!isDone) {
        // The mips are built in isolates.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(backend.copiedThisFrame, lessThanOrEqualTo(5 << 20));
        backend.copiedThisFrame = 0;
        budget.beginFrame();
        if (++frames > 200) fail('never finishes');
      }
      expect(backend.longestCopy, lessThanOrEqualTo(1 << 20));
      expect(backend.submitted, 3);
      expect(frames, greaterThan(4));
    });

    test('bytes for an isolate leave the file they are part of behind', () {
      final file = Uint8List.fromList([1, 2, 3, 4]);
      final sent = bytesToSend(Uint8List.sublistView(file, 1, 3));
      expect(sent, [2, 3]);
      expect(sent.buffer.lengthInBytes, 2);
      expect(bytesToSend(file), same(file));
    });

    test('two preloads load each texture once', () async {
      final (doc, _) = document(sizes: List.filled(9, 64));
      final resources = ResourceRealizer(doc);
      // The first starts on a few textures, and has no time to load them.
      budget.beginFrame();
      expect(budget.isSpent, isFalse);
      clock.spend(5);
      final first = resources.preload(budget: budget);
      final second = ResourceRealizer.sharing(resources, doc).preload();
      // The second has loaded all others by the time the first gets to them.
      while (backend.submitted < 5) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      budget.release();
      await Future.wait([first, second]);
      expect(backend.submitted, 9);
    });
  });
}

class _Plain extends Component {}

class _Codec extends ComponentCodec {
  _Codec(this.onRealize, [this.withContext]);

  final void Function() onRealize;
  final void Function(RealizeContext context)? withContext;

  @override
  String get type => 'slow';

  @override
  Component realize(ComponentSpec spec, RealizeContext context) {
    onRealize();
    withContext?.call(context);
    return _Plain();
  }

  @override
  ComponentSpec? serialize(Component component, SerializeContext context) =>
      null;
}

final class _Buffer extends gpu.DeviceBuffer {
  _Buffer(this.backend, this.sizeInBytes) : bytes = Uint8List(sizeInBytes);

  final _GpuBackend backend;
  final Uint8List bytes;
  bool isFlushed = false;

  @override
  final int sizeInBytes;

  @override
  bool overwrite(ByteData sourceBytes, {int destinationOffsetInBytes = 0}) {
    expect(isFlushed, isFalse);
    bytes.setAll(destinationOffsetInBytes, Uint8List.sublistView(sourceBytes));
    backend.copied(sourceBytes.lengthInBytes);
    return true;
  }

  @override
  void flush({int offsetInBytes = 0, int lengthInBytes = -1}) =>
      isFlushed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Texture extends gpu.Texture {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _CommandBuffer extends gpu.CommandBuffer {
  _CommandBuffer(this.backend);

  final _GpuBackend backend;

  @override
  void copyBufferToTexture(
    gpu.BufferView source,
    gpu.TextureRegion destination,
  ) => expect((source.buffer as _Buffer).isFlushed, isTrue);

  @override
  void submit({gpu.CompletionCallback? completionCallback}) =>
      backend.submitted++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Context extends gpu.GpuContext {
  _Context(this.backend);

  final _GpuBackend backend;

  @override
  gpu.DeviceBuffer createDeviceBuffer(
    gpu.StorageMode storageMode,
    int sizeInBytes,
  ) {
    final buffer = _Buffer(backend, sizeInBytes);
    backend.buffers.add(buffer);
    return buffer;
  }

  @override
  gpu.CommandBuffer createCommandBuffer() => _CommandBuffer(backend);

  @override
  gpu.Texture createTexture(
    gpu.StorageMode storageMode,
    int width,
    int height, {
    gpu.PixelFormat format = gpu.PixelFormat.r8g8b8a8UNormInt,
    int sampleCount = 1,
    gpu.TextureType? textureType,
    bool enableRenderTargetUsage = true,
    bool enableShaderReadUsage = true,
    bool enableShaderWriteUsage = false,
    int mipLevelCount = 1,
    int layerCount = 1,
  }) => _Texture();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Takes a millisecond to copy a MiB.
final class _GpuBackend extends gpu.GpuBackend {
  _GpuBackend(this.clock);

  final _Clock clock;
  final List<_Buffer> buffers = [];
  int longestCopy = 0;
  int copiedThisFrame = 0;
  int submitted = 0;

  void copied(int bytes) {
    if (bytes > longestCopy) longestCopy = bytes;
    copiedThisFrame += bytes;
    clock.spend(bytes / (1 << 20));
  }

  @override
  late final gpu.GpuContext context = _Context(this);

  @override
  ({gpu.DeviceBuffer vertex, gpu.DeviceBuffer index, int indexBaseOffset})
  createGeometryBuffers(int vertexBytes, int indexBytes) {
    final buffer = context.createDeviceBuffer(
      gpu.StorageMode.hostVisible,
      vertexBytes + indexBytes,
    );
    return (vertex: buffer, index: buffer, indexBaseOffset: vertexBytes);
  }

  @override
  bool writeGeometryData(
    gpu.DeviceBuffer buffer,
    TypedData source, {
    required int destinationOffsetInBytes,
  }) => buffer.overwrite(
    ByteData.sublistView(source),
    destinationOffsetInBytes: destinationOffsetInBytes,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
