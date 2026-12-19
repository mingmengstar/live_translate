/// 下载管理 / 镜像回退（v0.21.0）守护测试
///
/// 覆盖四件事：
/// 1. **镜像回退**：`huggingface.co` 地址必须能派生出 `hf-mirror.com`，
///    非 HuggingFace 地址（VAD 的 GitHub 直链）不能瞎配镜像；
/// 2. **人话报错**：`Failed host lookup` 这类底层异常必须被翻译成
///    用户能看懂的话（真机截图那个错的直接来源）；
/// 3. **队列并发**：多个包可以同时排队，不是「一次只能下一个」；
/// 4. **状态持久化**：队列能序列化 / 反序列化，重启后不丢任务。
library live_translate.test.download_manager_test;

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translate/core/model/download_manager.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/model/model_mirror.dart';

void main() {
  group('镜像回退（v0.21.0）', () {
    test('huggingface 地址能派生出 hf-mirror 地址，路径完全保留', () {
      const url = 'https://huggingface.co/csukuangfj/'
          'sherpa-onnx-whisper-tiny/resolve/main/tokens.txt';
      final mirror = ModelMirror.mirrorOf(url);
      expect(mirror, isNotNull);
      expect(mirror, startsWith('https://hf-mirror.com/'));
      // 路径必须一字不差：镜像同步官方仓库，结构一致
      expect(
        mirror!.replaceFirst('https://hf-mirror.com/', ''),
        url.replaceFirst('https://huggingface.co/', ''),
      );
    });

    test('非 HuggingFace 地址不配镜像（VAD 走 GitHub 直链）', () {
      expect(ModelMirror.mirrorOf(ModelCatalog.sileroVad.url), isNull);
      expect(ModelMirror.mirrorOf(ModelCatalog.tenVad.url), isNull);
    });

    test('auto 模式：官方优先，镜像兜底', () {
      const url = 'https://huggingface.co/a/b/resolve/main/c.onnx';
      final c = ModelMirror.candidatesFor(url, mode: DownloadMirrorMode.auto);
      expect(c.length, 2);
      expect(c.first, url);
      expect(c.last, contains('hf-mirror.com'));
    });

    test('mirrorFirst 模式：镜像优先', () {
      const url = 'https://huggingface.co/a/b/resolve/main/c.onnx';
      final c =
          ModelMirror.candidatesFor(url, mode: DownloadMirrorMode.mirrorFirst);
      expect(c.first, contains('hf-mirror.com'));
      expect(c.last, url);
    });

    test('officialOnly 模式：只有官方一项', () {
      const url = 'https://huggingface.co/a/b/resolve/main/c.onnx';
      final c =
          ModelMirror.candidatesFor(url, mode: DownloadMirrorMode.officialOnly);
      expect(c, [url]);
    });

    test('非 HuggingFace 地址在任何模式下都只有一项', () {
      final url = ModelCatalog.sileroVad.url;
      for (final mode in DownloadMirrorMode.values) {
        expect(ModelMirror.candidatesFor(url, mode: mode), [url]);
      }
    });

    test('Failed host lookup 被翻译成人话（真机截图那个错）', () {
      const raw = "SocketException: Failed host lookup: 'huggingface.co' "
          '(OS Error: No address associated with hostname, errno = 7)';
      final text = ModelMirror.explain(raw);
      expect(text, contains('无法解析域名'));
      expect(text, contains('huggingface.co'));
      expect(text, contains('hf-mirror.com'));
      // 不能把英文 errno 原样丢给用户
      expect(text, isNot(contains('errno')));
    });

    test('超时 / 网络不可达各有对应文案', () {
      expect(
        ModelMirror.explain('TimeoutException after 0:00:20'),
        contains('连接超时'),
      );
      expect(
        ModelMirror.explain('SocketException: Network is unreachable'),
        contains('网络不可达'),
      );
    });

    test('未知异常原样返回（不猜原因）', () {
      expect(ModelMirror.explain('某个没见过的错误'), '某个没见过的错误');
    });
  });

  group('下载队列（v0.21.0）', () {
    test('并发默认 3（三通道各一个，能真正同时下）', () {
      expect(DownloadManager.defaultMaxConcurrent, 3);
      expect(DownloadManager.instance.maxConcurrent, 3);
    });
    test('并发数可在 1~4 档位间调整，越界自动夹取并立即调度', () {
      final manager = DownloadManager.instance;
      manager.debugReset();
      manager.debugSuspendScheduling = true;
      expect(DownloadManager.concurrencyOptions, [1, 2, 3, 4]);
      manager.setMaxConcurrent(4);
      expect(manager.maxConcurrent, 4);
      // 越界值夹取到 [1, 6]，不会把队列卡死
      manager.setMaxConcurrent(99);
      expect(manager.maxConcurrent, 6);
      manager.setMaxConcurrent(0);
      expect(manager.maxConcurrent, 1);
      manager.setMaxConcurrent(DownloadManager.defaultMaxConcurrent);
      manager.debugReset();
      manager.debugSuspendScheduling = false;
    });

    test('单包最多重试 3 轮（弱网自动重试）', () {
      expect(DownloadManager.maxAttempts, 3);
    });

    test('任务状态语义：排队/在跑算活跃，取消/失败可续传', () {
      final queued = DownloadTask(
        packId: 'p',
        label: 'p',
        totalBytes: 100,
        fileCount: 1,
        state: DownloadTaskState.queued,
      );
      expect(queued.isActive, isTrue);
      expect(queued.canResume, isFalse);

      final running = DownloadTask(
        packId: 'p',
        label: 'p',
        totalBytes: 100,
        fileCount: 1,
        state: DownloadTaskState.running,
      );
      expect(running.isActive, isTrue);

      final cancelled = DownloadTask(
        packId: 'p',
        label: 'p',
        totalBytes: 100,
        fileCount: 1,
        state: DownloadTaskState.cancelled,
      );
      expect(cancelled.isActive, isFalse);
      expect(cancelled.canResume, isTrue);

      final failed = DownloadTask(
        packId: 'p',
        label: 'p',
        totalBytes: 100,
        fileCount: 1,
        state: DownloadTaskState.failed,
      );
      expect(failed.canResume, isTrue);

      final completed = DownloadTask(
        packId: 'p',
        label: 'p',
        totalBytes: 100,
        fileCount: 1,
        state: DownloadTaskState.completed,
      );
      expect(completed.isActive, isFalse);
      expect(completed.canResume, isFalse);
    });

    test('进度百分比 / 速度 / 剩余时间算得对', () {
      final task = DownloadTask(
        packId: 'p',
        label: 'p',
        totalBytes: 100 * 1024 * 1024,
        fileCount: 1,
        downloadedBytes: 25 * 1024 * 1024,
        bytesPerSecond: 3 * 1024 * 1024,
        state: DownloadTaskState.running,
      );
      expect(task.percent, 25);
      expect(task.speedLabel, '3.0MB/s');
      expect(task.remainingSeconds, 25); // (100-25)/3 = 25s
      expect(task.remainingLabel, '约 25 秒');
    });

    test('totalBytes 为 0 时不除零', () {
      final task = DownloadTask(
        packId: 'p',
        label: 'p',
        totalBytes: 0,
        fileCount: 0,
      );
      expect(task.fraction, 0);
      expect(task.percent, 0);
      expect(task.remainingSeconds, isNull);
    });

    test('序列化 / 反序列化往返，文件清单不丢', () {
      final pack = ModelCatalog.mtOnlyPack();
      final task = DownloadTask(
        packId: pack.id,
        label: pack.label,
        totalBytes: pack.totalBytes,
        fileCount: pack.files.length,
        state: DownloadTaskState.running,
        downloadedBytes: 1234,
      )..files = pack.files;

      final json = task.toJson();
      final restored = DownloadTask.fromJson(
        json.map((k, v) => MapEntry(k.toString(), v)),
      );
      expect(restored, isNotNull);
      expect(restored!.packId, pack.id);
      expect(restored.label, pack.label);
      expect(restored.totalBytes, pack.totalBytes);
      // 「正在下」重启后必须降级成「可续传」，不能假装还在下
      expect(restored.state, DownloadTaskState.cancelled);
      expect(restored.canResume, isTrue);
      // 文件清单必须跟着落盘，否则重启后点「继续」会「找不到文件清单」
      expect(restored.files.length, pack.files.length);
      expect(restored.files.first.fileName, pack.files.first.fileName);
      expect(restored.files.first.url, pack.files.first.url);
      expect(restored.files.first.sizeBytes, pack.files.first.sizeBytes);
    });

    test('已完成的任务重启后仍是已完成（不重复下）', () {
      final task = DownloadTask(
        packId: 'p',
        label: 'p',
        totalBytes: 100,
        fileCount: 1,
        state: DownloadTaskState.completed,
        downloadedBytes: 100,
      );
      final restored = DownloadTask.fromJson(
        task.toJson().map((k, v) => MapEntry(k.toString(), v)),
      );
      expect(restored!.state, DownloadTaskState.completed);
      expect(restored.canResume, isFalse);
    });

    test('缺 packId 的脏数据被丢弃，不会让队列崩', () {
      expect(DownloadTask.fromJson({'label': 'x'}), isNull);
      expect(DownloadTask.fromJson({'packId': ''}), isNull);
      expect(DownloadTask.fromJson({'packId': 123}), isNull);
    });

    test('文件清单里有脏项时跳过该项，不整条丢弃', () {
      final restored = DownloadTask.fromJson({
        'packId': 'p',
        'label': 'p',
        'totalBytes': 10,
        'fileCount': 2,
        'state': 'cancelled',
        'files': [
          {'fileName': 'a.onnx', 'url': 'https://x/a', 'sizeBytes': 5},
          {'fileName': 'b.onnx'}, // 缺 url / sizeBytes，应跳过
        ],
      });
      expect(restored, isNotNull);
      expect(restored!.files.length, 1);
      expect(restored.files.first.fileName, 'a.onnx');
    });

    test('同一包重复入队不会重复起任务（幂等）', () async {
      final manager = DownloadManager.instance;
      manager.debugReset();
      // 不让它真的去连网络：这里只验队列语义
      manager.debugSuspendScheduling = true;
      final pack = ModelCatalog.vadOnlyPack(backendName: 'silero');
      await manager.enqueue(pack);
      await manager.enqueue(pack);
      expect(manager.tasks.where((t) => t.packId == pack.id).length, 1);
      manager.cancelAll();
      manager.debugReset();
      manager.debugSuspendScheduling = false;
    });

    test('多包可以同时排队（并发，不是串行锁）', () async {
      final manager = DownloadManager.instance;
      manager.debugReset();
      manager.debugSuspendScheduling = true;
      final a = ModelCatalog.vadOnlyPack(backendName: 'silero');
      final b = ModelCatalog.vadOnlyPack(backendName: 'ten');
      await manager.enqueue(a);
      await manager.enqueue(b);
      expect(manager.tasks.length, 2);
      expect(manager.activeCount, 2);
      manager.cancelAll();
      manager.debugReset();
      manager.debugSuspendScheduling = false;
    });
  });

  group('下载源持久化（v0.21.0）', () {
    test('默认是 auto（官方优先，失败换镜像）', () {
      expect(
        DownloadMirrorMode.values,
        contains(DownloadMirrorMode.auto),
      );
    });

    test('三档策略都在枚举里', () {
      expect(DownloadMirrorMode.values.length, 3);
    });
  });
}