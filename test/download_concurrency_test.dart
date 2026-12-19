/// 下载并发（v0.24.0）守护测试
///
/// 用户真机反馈：「下载那里还是不能同时下载多个模型或者组件」。
/// 这组断言锁的是**并发调度本身**，不是队列语义：
///
/// 1. 三个包同时入队且并发上限 3 时，三个任务必须**同时进入 running**
///    （不是「一个接一个」）；
/// 2. 同一个包不会被 `_pump` 重复拉起（否则两个连接抢同一个 `.part`，
///    看起来像「只有一个在动」）；
/// 3. 取消后可以重新并发，`_runningIds` 不会把任务永久钉死；
/// 4. 每轮结束都要释放 loader（连接池泄漏会让并发退化成串行）；
/// 5. 模型管理页的「下载中禁用选择器」已被移除（下着 ASR 时还能选 VAD/MT）。
library live_translate.test.download_concurrency_test;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translate/core/model/download_manager.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/model/model_loader.dart';
import 'package:live_translate/core/model/model_mirror.dart';
import 'package:live_translate/core/model/model_storage.dart';

/// 不发网络请求的假 loader：用可控的时长模拟下载
class _FakeLoader extends ModelLoader {
  _FakeLoader(this.onStart, this.gate)
      : super(storage: ModelStorage.instance, mirrorMode: DownloadMirrorMode.auto);

  final void Function(String packId) onStart;

  /// 由测试控制「什么时候算下完」的闸门（每个包一个 Completer）
  final Map<String, Completer<void>> gate;

  /// 当前实例正在下的包 id（downloadPack 时记下，cancel 时用来放行闸门）
  String? _packId;

  int disposeCount = 0;

  @override
  void cancel() {
    // 真实 ModelLoader 在 cancel 后会让流结束（抛「已取消」）；
    // 假实现必须做同样的事，否则 `_runTask` 会一直 await 在流上。
    final id = _packId;
    final c = id == null ? null : gate[id];
    if (c != null && !c.isCompleted) c.complete();
    super.cancel();
  }

  @override
  Stream<ModelDownloadProgress> downloadPack(
    ModelPack pack, {
    String? targetDirectory,
  }) {
    _packId = pack.id;
    onStart(pack.id);
    late final StreamController<ModelDownloadProgress> controller;
    controller = StreamController<ModelDownloadProgress>(
      onListen: () async {
        final gateCompleter = gate.putIfAbsent(pack.id, Completer<void>.new);
        controller.add(
          ModelDownloadProgress(
            packId: pack.id,
            totalBytes: pack.totalBytes,
            downloadedBytes: 1,
            results: const <ModelFileResult>[],
            isFinished: false,
            isCancelled: false,
            currentFileName: pack.files.isEmpty ? null : pack.files.first.fileName,
            fileIndex: 1,
            fileCount: pack.files.length,
          ),
        );
        await gateCompleter.future;
        if (!controller.isClosed) {
          controller.add(
            ModelDownloadProgress(
              packId: pack.id,
              totalBytes: pack.totalBytes,
              downloadedBytes: pack.totalBytes,
              results: const <ModelFileResult>[],
              isFinished: true,
              isCancelled: false,
              currentFileName: null,
              fileIndex: pack.files.length,
              fileCount: pack.files.length,
            ),
          );
          await controller.close();
        }
      },
    );
    return controller.stream;
  }

  @override
  void dispose() {
    disposeCount++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final manager = DownloadManager.instance;

  setUp(() {
    manager.debugReset();
    manager.debugLoaderFactory = null;
    manager.debugSuspendScheduling = false;
    // 持久化隔离：否则上一个用例写进真实 files/ 的并发数（比如 1）
    // 会被下一个用例 load() 读回来，表现为「并发调度坏了」
    manager.debugIsolatePersistence = true;
    manager.debugReset();
  });

  tearDown(() {
    manager.cancelAll();
    manager.debugReset();
    manager.debugLoaderFactory = null;
    manager.debugSuspendScheduling = false;
    manager.debugIsolatePersistence = false;
  });

  group('并发调度（v0.24.0）', () {
    test('默认并发 3，且并发上限可调', () {
      expect(DownloadManager.defaultMaxConcurrent, 3);
      expect(manager.maxConcurrent, 3);
    });

    test('三个包同时入队 → 三个都进入 running（真的同时下）', () async {
      final started = <String>[];
      final gate = <String, Completer<void>>{};
      manager.debugLoaderFactory = (_) => _FakeLoader(started.add, gate);

      final packs = <ModelPack>[
        ModelCatalog.asrOnlyPack(),
        ModelCatalog.vadOnlyPack(backendName: 'silero'),
        ModelCatalog.mtOnlyPack(),
      ];

      for (final p in packs) {
        await manager.enqueue(p);
      }

      // 等调度器把三个任务都拉起来（_pump 每轮 20ms）
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (started.length < 3 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      final runningCount = manager.tasks
          .where((t) => t.state == DownloadTaskState.running)
          .length;
      expect(
        runningCount,
        3,
        reason: '默认并发 3 时，三个包必须同时在跑：'
            'started=$started states=${manager.tasks.map((t) => '${t.packId}:${t.state.name}').toList()}',
      );
      expect(
        started.toSet().length,
        3,
        reason: '每个包只应被拉起一次（同一包重复拉起会抢同一个 .part）',
      );

      // 放行，避免 tearDown 卡在未完成的 stream 上
      for (final c in gate.values) {
        if (!c.isCompleted) c.complete();
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('同一包不会被重复拉起（_runningIds 去重）', () async {
      final started = <String>[];
      final gate = <String, Completer<void>>{};
      manager.debugLoaderFactory = (_) => _FakeLoader(started.add, gate);

      final pack = ModelCatalog.vadOnlyPack(backendName: 'silero');
      await manager.enqueue(pack);
      // 再重复入队几次，模拟「连点下载」
      await manager.enqueue(pack);
      await manager.enqueue(pack);

      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(
        started.length,
        1,
        reason: '同一个包只应启动一个下载：started=$started',
      );
      expect(manager.tasks.length, 1);

      for (final c in gate.values) {
        if (!c.isCompleted) c.complete();
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('并发上限为 1 时只有一个 running，其余排队', () async {
      final started = <String>[];
      final gate = <String, Completer<void>>{};
      manager.debugLoaderFactory = (_) => _FakeLoader(started.add, gate);
      manager.setMaxConcurrent(1);

      await manager.enqueue(ModelCatalog.vadOnlyPack(backendName: 'silero'));
      await manager.enqueue(ModelCatalog.vadOnlyPack(backendName: 'ten'));

      await Future<void>.delayed(const Duration(milliseconds: 300));

      final running = manager.tasks
          .where((t) => t.state == DownloadTaskState.running)
          .length;
      final queued =
          manager.tasks.where((t) => t.state == DownloadTaskState.queued).length;
      expect(running, 1, reason: '并发 1 时只能有一个在跑');
      expect(queued, 1, reason: '另一个必须排队');

      for (final c in gate.values) {
        if (!c.isCompleted) c.complete();
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });

    test('取消后 _runningIds 会被清掉，任务可以重新拉起', () async {
      final started = <String>[];
      final gate = <String, Completer<void>>{};
      manager.debugLoaderFactory = (_) => _FakeLoader(started.add, gate);

      final pack = ModelCatalog.vadOnlyPack(backendName: 'silero');
      await manager.enqueue(pack);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(started.length, 1);

      manager.cancel(pack.id);
      // 假 loader 在 gate 放行前一直挂着，这里手动放行让它走完
      for (final c in gate.values) {
        if (!c.isCompleted) c.complete();
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));

      // 「继续」应能重新拉起同一个包
      final before = started.length;
      await manager.resume(pack.id);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(
        started.length,
        greaterThan(before),
        reason: '取消后再继续，任务必须能重新被拉起（_runningIds 不能永久钉死）',
      );

      for (final c in gate.values) {
        if (!c.isCompleted) c.complete();
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('每轮结束都会释放 loader（连接池不能泄漏）', () async {
      final loaders = <_FakeLoader>[];
      final gate = <String, Completer<void>>{};
      manager.debugLoaderFactory = (_) {
        final l = _FakeLoader((_) {}, gate);
        loaders.add(l);
        return l;
      };

      final pack = ModelCatalog.vadOnlyPack(backendName: 'silero');
      await manager.enqueue(pack);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      for (final c in gate.values) {
        if (!c.isCompleted) c.complete();
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(loaders, isNotEmpty);
      expect(
        loaders.every((l) => l.disposeCount >= 1),
        isTrue,
        reason: 'loader 用完后必须 dispose：否则并发时空闲连接会拖成串行',
      );
    });

    test('模型管理页下载中不再禁用模型选择器（v0.24.0）', () {
      final src = File('lib/ui/model_import_screen.dart').readAsStringSync();
      // 旧实现：onSelected: _downloading ? null : ...
      expect(
        RegExp(r'onSelected:\s*_downloading').hasMatch(src),
        isFalse,
        reason: '下载中禁用选择器会导致「下着 ASR 没法再选 VAD/MT 去排队」，'
            '用户要的是同时下多个',
      );
    });
  });
}
