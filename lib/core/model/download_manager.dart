/// 模型下载管理器（v0.21.0）
///
/// ## 为什么需要它（用户真机反馈）
///
/// 旧实现（`ModelLoader`）有三个致命限制：
///
/// 1. **一次只能下一个包** —— 三个卡片共用一个 `_downloading` 与 `_progress`，
///    点第二个包只会得到「先取消当前下载」。可 ASR 99~232MB、VAD 628KB、
///    MT 1.1GB，用户当然想「三个都点，让它自己跑」；
/// 2. **离开页面就断** —— 下载跑在 `ModelImportScreen` 的 State 里，
///    用户返回首页 / 切到别的 App，`dispose()` 里 `_loader?.cancel()`
///    直接把下载掐了。1.1GB 的翻译权重在手机上要下十几分钟，
///    这期间用户不可能一直盯着同一页；
/// 3. **网络一抖就废** —— 遇到 `Failed host lookup`（真机截图那个错）
///    直接失败，没有任何重试或换源，用户只能干瞪眼。
///
/// 本文件解决 1 和 2；换源在 `model_loader.dart` + `model_mirror.dart`；
/// 3 由本文件的「自动重试（指数退避）」兜住。
///
/// ## 设计要点
///
/// - **单例**：整个 App 只有一份下载队列，页面只是订阅者。
///   页面销毁不影响下载（这是与旧实现最本质的区别）。
/// - **并发**：默认最多 [defaultMaxConcurrent] 个包同时下，用户可在
///   「下载管理」里调到 1~6。ASR / VAD / MT 三条通道各一个任务时，
///   3 个并发才能让它们真正「一起跑」。
/// - **持久化**：队列状态写进 JSON 快照，进程被杀后重启能恢复「上次没下完的」。
///   真正续传靠的是 `.part` 文件（`ModelLoader` 里的 Range 逻辑），
///   队列状态只是让用户能接着点。
/// - **不持有 UI**：只暴露 `ValueNotifier` 与状态列表，任何页面都能读。
library live_translate.core.model.download_manager;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'download_foreground_bridge.dart';
import 'model_catalog.dart';
import 'model_loader.dart';
import 'model_mirror.dart';
import 'model_storage.dart';

/// 单个下载包在队列里的状态
enum DownloadTaskState {
  /// 排队等待（还没开始）
  queued,

  /// 正在下载
  running,

  /// 已完成（所有文件大小都对上）
  completed,

  /// 失败（已用完重试）
  failed,

  /// 用户主动取消（已保留 .part，可以续传）
  cancelled,
}

/// 队列里的一个任务
class DownloadTask {
  DownloadTask({
    required this.packId,
    required this.label,
    required this.totalBytes,
    required this.fileCount,
    this.state = DownloadTaskState.queued,
    this.downloadedBytes = 0,
    this.bytesPerSecond = 0,
    this.currentFileName,
    this.fileIndex = 0,
    this.error,
    this.attempt = 0,
  });

  /// 包 id（与 [ModelPack.id] 一致，用于去重与持久化）
  final String packId;

  /// 界面显示名
  final String label;

  /// 包总字节数
  final int totalBytes;

  /// 包内文件数
  final int fileCount;

  DownloadTaskState state;

  /// 已下载字节数（含续传前已有的）
  int downloadedBytes;

  /// 瞬时速度（字节/秒）
  int bytesPerSecond;

  /// 当前正在下的文件名
  String? currentFileName;

  /// 当前是第几个文件（从 1 开始）
  int fileIndex;

  /// 失败原因（用户可读文本）
  String? error;

  /// 已经尝试了几轮（含首轮）
  int attempt;

  bool get isActive =>
      state == DownloadTaskState.queued || state == DownloadTaskState.running;

  double get fraction => totalBytes <= 0
      ? 0
      : (downloadedBytes / totalBytes).clamp(0.0, 1.0).toDouble();

  int get percent => (fraction * 100).round();

  String get speedLabel => bytesPerSecond <= 0
      ? ''
      : '${RemoteModelFile.humanSize(bytesPerSecond)}/s';

  /// 预估剩余秒数（速度未知返回 null）
  int? get remainingSeconds {
    if (bytesPerSecond <= 0 || downloadedBytes >= totalBytes) return null;
    return ((totalBytes - downloadedBytes) / bytesPerSecond).ceil();
  }

  String get remainingLabel {
    final s = remainingSeconds;
    if (s == null || s <= 0) return '';
    if (s < 60) return '约 $s 秒';
    final m = s ~/ 60;
    final rest = s % 60;
    if (m < 60) return rest == 0 ? '约 $m 分' : '约 $m 分 $rest 秒';
    final h = m ~/ 60;
    return '约 $h 小时 ${m % 60} 分';
  }

  /// 进度文案（界面直接用，单位分两次显示时用）
  String get sizeLine =>
      '${RemoteModelFile.humanSize(downloadedBytes)} / '
      '${RemoteModelFile.humanSize(totalBytes)}';

  /// 任务是否还能「继续」（取消 / 失败后都可以续传）
  bool get canResume =>
      state == DownloadTaskState.cancelled || state == DownloadTaskState.failed;

  /// 任务所属包的文件清单（恢复队列后「继续下载」要靠它重建 pack）
  ///
  /// 必须随队列一起落盘：`packId` 字符串无法反推出文件列表
  /// （`asr-engine-sherpa_whisper-3` 里的 `3` 只是文件数），
  /// 不存的话重启后点「继续」会得到「找不到文件清单」。
  List<RemoteModelFile> files = const <RemoteModelFile>[];

  Map<String, Object?> toJson() => {
        'packId': packId,
        'label': label,
        'totalBytes': totalBytes,
        'fileCount': fileCount,
        'state': state.name,
        'downloadedBytes': downloadedBytes,
        'files': files
            .map((f) => {
                  'fileName': f.fileName,
                  'url': f.url,
                  'sizeBytes': f.sizeBytes,
                  'role': f.role.name,
                })
            .toList(),
      };

  static DownloadTask? fromJson(Map<String, Object?> map) {
    final packId = map['packId'];
    if (packId is! String || packId.isEmpty) return null;
    final label = map['label'];
    final total = map['totalBytes'];
    final count = map['fileCount'];
    // 恢复时一律降级成「已取消」：上次进程被杀，当时「正在下」的也不可能还在下。
    // 已完成的保留 completed，让用户知道别重复下。
    final stateName = map['state'];
    final wasCompleted = stateName == DownloadTaskState.completed.name;
    final rawFiles = map['files'];
    final files = <RemoteModelFile>[];
    if (rawFiles is List) {
      for (final item in rawFiles) {
        if (item is! Map) continue;
        final m = item.map((k, v) => MapEntry(k.toString(), v));
        final name = m['fileName'];
        final url = m['url'];
        final size = m['sizeBytes'];
        if (name is! String || url is! String || size is! int) continue;
        files.add(
          RemoteModelFile(
            fileName: name,
            url: url,
            sizeBytes: size,
            role: _roleFromWire(m['role']),
          ),
        );
      }
    }
    return DownloadTask(
      packId: packId,
      label: label is String ? label : packId,
      totalBytes: total is int ? total : 0,
      fileCount: count is int ? count : 0,
      state: wasCompleted
          ? DownloadTaskState.completed
          : DownloadTaskState.cancelled,
      downloadedBytes: map['downloadedBytes'] is int
          ? map['downloadedBytes'] as int
          : 0,
    )..files = files;
  }

  static ModelFileRole _roleFromWire(Object? wire) {
    for (final role in ModelFileRole.values) {
      if (role.name == wire) return role;
    }
    return ModelFileRole.asrModel;
  }
}

/// 全局下载管理器（单例 + 状态广播）
class DownloadManager extends ChangeNotifier {
  DownloadManager._();

  static final DownloadManager instance = DownloadManager._();

  /// 默认并发数（v0.22.0 起可在「下载管理」里由用户调整）
  ///
  /// ## 为什么从 2 提到 3
  ///
  /// ASR / VAD / MT 是三条独立通道（v1.1.0 拆的）。用户想「三个都点、
  /// 让它自己跑」时，2 个并发意味着**永远有一个在干等**——真机反馈原话就是
  /// 「能不能同时下载多个模型或者其他的组件」。
  ///
  /// ## 为什么不再往上给默认值
  ///
  /// 移动网络总带宽有限，4 条以上只会互相拖慢；且每个 `ModelLoader`
  /// 各自持有一个 `HttpClient` 与 `.part` 句柄，并发越高越容易在弱网上
  /// 集体超时。所以默认 3，上限留给用户自己拉。
  static const int defaultMaxConcurrent = 3;

  /// 并发档位（UI 直接用，避免各处硬编码数字）
  static const List<int> concurrencyOptions = <int>[1, 2, 3, 4];

  /// 当前并发上限
  int _maxConcurrent = defaultMaxConcurrent;

  /// 最多同时下载多少个包
  int get maxConcurrent => _maxConcurrent;

  /// 设置并发上限（1~6，越界自动夹取）
  ///
  /// 调高后**立即** `_pump()`：排队中的任务应当马上被拉起来，
  /// 而不是等某一个任务跑完才「顺便」生效——那样用户会以为没反应。
  void setMaxConcurrent(int value) {
    final clamped = value.clamp(1, 6).toInt();
    if (_maxConcurrent == clamped) return;
    _maxConcurrent = clamped;
    _notify();
    unawaited(_persistConcurrency());
    unawaited(_pump());
  }

  /// 单包最多重试几轮（含首轮）
  ///
  /// 弱网 / 域名抽风时，自动重试比让用户回来手动点更靠谱。
  static const int maxAttempts = 3;

  final Map<String, DownloadTask> _tasks = <String, DownloadTask>{};
  final Map<String, ModelLoader> _loaders = <String, ModelLoader>{};
  final Map<String, StreamSubscription<ModelDownloadProgress>> _subs =
      <String, StreamSubscription<ModelDownloadProgress>>{};
  final Map<String, List<RemoteModelFile>> _filesOfPack =
      <String, List<RemoteModelFile>>{};

  bool _loaded = false;
  bool _disposed = false;

  /// 是否有「下载刚完成、引擎还没热切换」的待办
  ///
  /// 为什么不让 DownloadManager 直接调 `TranslationService`：
  /// 那会让 model 层反向依赖 service 层（现在 model 层是纯数据 + IO）。
  /// 所以这里只立个标记，由任意一个在跑的页面（模型管理 / 下载管理）
  /// 在收到通知时 `consumeReloadPending()` 后自己去切。
  bool _reloadPending = false;

  /// 是否有待做的引擎热切换
  bool get reloadPending => _reloadPending;

  /// 取走「待热切换」标记（取一次就清掉，避免重复 reload）
  bool consumeReloadPending() {
    if (!_reloadPending) return false;
    _reloadPending = false;
    return true;
  }

  /// 队列是否已经有活跃下载在跑（UI 可用来显示红点）
  bool get hasActive =>
      _tasks.values.any((t) => t.state == DownloadTaskState.running);

  /// 当前是否正在下载（任一包）
  bool get isDownloading =>
      _tasks.values.any((t) => t.state == DownloadTaskState.running);

  /// 全部任务（按插入顺序）
  List<DownloadTask> get tasks => List.unmodifiable(_tasks.values);

  /// 活跃任务数（排队 + 正在下）
  int get activeCount => _tasks.values.where((t) => t.isActive).length;

  /// 取某个包的任务（没有返回 null）
  DownloadTask? taskOf(String packId) => _tasks[packId];

  /// 是否已完成
  bool isCompleted(String packId) =>
      _tasks[packId]?.state == DownloadTaskState.completed;

  // ---------------------------------------------------------------------------
  // 持久化
  // ---------------------------------------------------------------------------

  static const String _kFileName = 'download_queue.json';

  File? _storeFile;

  /// 解析持久化目录（复用 sync_snapshot 的四级回落思路的简化版）
  ///
  /// 只依赖 `Directory.systemTemp` 的父目录：Android 上它是
  /// `/data/user/0/<pkg>/cache`，父目录就是 App 私有根，
  /// 这是不依赖任何插件也能拿到的地方。
  Future<File?> _resolveStoreFile() async {
    if (_storeFile != null) return _storeFile;
    try {
      final dir = await _resolveStoreDir();
      if (dir == null) return null;
      _storeFile = File('${dir.path}${Platform.pathSeparator}$_kFileName');
      return _storeFile;
    } catch (_) {
      return null;
    }
  }
  /// 仅用于测试：把持久化文件重定向到隔离目录
  ///
  /// 不隔离会出现「测试间互相污染」：某个用例把并发数改成 1 写进
  /// `download_concurrency.txt`，下一个用例 `debugReset()` 把内存重置成
  /// 3，但 `load()` 又把这个 1 读回来 —— 于是 3 个包只有 1 个在跑，
  /// 表现为「并发调度坏了」（v0.24.0 排查过：真实原因是这个残留文件，
  /// 不是 `_pump` 本身）。
  @visibleForTesting
  bool debugIsolatePersistence = false;

  /// 测试隔离时使用的临时根目录（null 表示还没建）
  Directory? _debugRoot;

  /// 调试代数：`debugReset()` 递增。`_runTask` 在启动时记下当时代数，
  /// 之后每次 await 回来都对一下 —— 代数变了说明这是上一个用例遗留的协程，
  /// 必须直接退出（否则它会用新用例注入的 loader 工厂再启动一轮，
  /// 「取消后能重新拉起」的用例就会看到 started=4 而不是 1）。
  int _debugGeneration = 0;

  /// 测试隔离：清掉隔离目录里的持久化文件（`debugReset()` 会调用）
  ///
  /// 只删文件、保留目录：目录若被删掉，上一个用例残留的异步 `_persist()`
  /// 会在写盘时报 PathNotFound（刷一堆无意义的日志）。
  void _resetDebugPersistence() {
    if (!debugIsolatePersistence) return;
    try {
      final root = _debugRoot;
      if (root != null && root.existsSync()) {
        for (final f in root.listSync()) {
          try {
            f.deleteSync(recursive: true);
          } catch (_) {}
        }
      }
    } catch (_) {
      // 清理失败不影响测试
    }
  }

  /// 持久化目录：正常走 App 私有 files/，测试时走隔离临时目录
  Future<Directory?> _resolveStoreDir() async {
    if (!debugIsolatePersistence) {
      try {
        final tmp = Directory.systemTemp;
        final dir =
            Directory('${tmp.parent.path}${Platform.pathSeparator}files');
        if (!dir.existsSync()) dir.createSync(recursive: true);
        return dir;
      } catch (_) {
        return null;
      }
    }
    try {
      final root = _debugRoot ??= Directory(
        '${Directory.systemTemp.path}${Platform.pathSeparator}'
        'dlmgr_test_${DateTime.now().microsecondsSinceEpoch}',
      );
      if (!root.existsSync()) root.createSync(recursive: true);
      return root;
    } catch (_) {
      return null;
    }
  }


  /// 启动时恢复队列（幂等）
  ///
  /// 恢复出来的任务统一是 `cancelled`（.part 还在，点「继续」即可续传）
  /// 或 `completed`。不会自动开始下载 —— 用户可能开着移动数据，
  /// 悄悄跑 1GB 流量会被投诉。
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final file = await _resolveStoreFile();
      if (file == null || !file.existsSync()) return;
      final raw = file.readAsStringSync();
      if (raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      for (final item in decoded) {
        if (item is! Map) continue;
        final task = DownloadTask.fromJson(
          item.map((k, v) => MapEntry(k.toString(), v)),
        );
        if (task != null) _tasks[task.packId] = task;
      }
    } catch (e) {
      debugPrint('[DownloadManager] load failed (ignored): $e');
    }
    // 并发数要跨重启保持：用户在下载管理里拉到 4 之后，划掉 App 再打开
    // 又变回 3，会以为「设置没存上」。夹取范围与 setMaxConcurrent 一致。
    await _loadConcurrency();
    _notify();
  }

  /// 从独立小文件恢复并发数（与任务队列分开存，互不干扰）
  ///
  /// 单独存而不是塞进 `download_queue.json`：那个文件被 `_persist()`
  /// 整体重写，任何一次队列变化都会把并发数覆盖掉。
  Future<void> _loadConcurrency() async {
    try {
      final file = await _resolveConcurrencyFile();
      if (file == null || !file.existsSync()) return;
      final raw = file.readAsStringSync().trim();
      final value = int.tryParse(raw);
      if (value != null) setMaxConcurrent(value);
    } catch (e) {
      debugPrint('[DownloadManager] load concurrency failed (ignored): $e');
    }
  }

  /// 并发数落盘（失败只影响下次启动的默认值）
  Future<void> _persistConcurrency() async {
    try {
      final file = await _resolveConcurrencyFile();
      if (file == null) return;
      await file.writeAsString('$_maxConcurrent', flush: true);
    } catch (e) {
      debugPrint('[DownloadManager] persist concurrency failed (ignored): $e');
    }
  }

  static const String _kConcurrencyFileName = 'download_concurrency.txt';

  File? _concurrencyFile;

  Future<File?> _resolveConcurrencyFile() async {
    if (_concurrencyFile != null) return _concurrencyFile;
    try {
      final dir = await _resolveStoreDir();
      if (dir == null) return null;
      _concurrencyFile =
          File('${dir.path}${Platform.pathSeparator}$_kConcurrencyFileName');
      return _concurrencyFile;
    } catch (_) {
      return null;
    }
  }

  Future<void> _persist() async {
    try {
      final file = await _resolveStoreFile();
      if (file == null) return;
      final data = _tasks.values
          .where((t) => t.state == DownloadTaskState.completed ||
              t.state == DownloadTaskState.cancelled)
          .map((t) => t.toJson())
          .toList();
      // 正在下/排队的任务重启后也变成「已取消」，因为进程已经没了
      final running = _tasks.values
          .where((t) => t.isActive)
          .map((t) => {
                ...t.toJson(),
                'state': DownloadTaskState.cancelled.name,
              })
          .toList();
      await file.writeAsString(
        jsonEncode([...data, ...running]),
        flush: true,
      );
    } catch (e) {
      debugPrint('[DownloadManager] persist failed (ignored): $e');
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // 队列控制
  // ---------------------------------------------------------------------------

  /// 把包加入下载队列
  ///
  /// 同 id 的包重复调用：已在下载中则忽略（不重复起任务）；
  /// 已完成则忽略；已取消 / 失败则重新排队续传。
  /// [force] 为 true 时即使任务已完成也重新排队（「重新下载」按钮）。
  ///
  /// v0.26.0：旧实现里已完成的任务会被直接 return，于是卡片的「重新下载」
  /// 按钮点了之后弹完确认框什么也不发生 —— 用户感知就是「按钮按不动」。
  Future<void> enqueue(ModelPack pack, {bool force = false}) async {
    await load();
    final existing = _tasks[pack.id];
    // 已完成 → 不重复下（除非 force）；正在下 / 已排队 → 不重复起任务。
    if (existing != null) {
      if (existing.state == DownloadTaskState.completed && !force) return;
      if (existing.isActive) return;
    }

    final task = DownloadTask(
      packId: pack.id,
      label: pack.label,
      totalBytes: pack.totalBytes,
      fileCount: pack.files.length,
    )..files = pack.files;
    _tasks[pack.id] = task;
    _filesOfPack[pack.id] = pack.files;
    _notify();
    await _persist();
    unawaited(_pump());
  }

  /// 续传一个已取消 / 失败的任务（队列里已有记录，直接重新排队）
  ///
  /// 与 [enqueue] 的区别：不再需要调用方提供 pack（文件清单已随任务落盘）。
  Future<void> resume(String packId) async {
    final task = _tasks[packId];
    if (task == null) return;
    if (task.isActive || task.state == DownloadTaskState.completed) return;
    task.state = DownloadTaskState.queued;
    task.error = null;
    task.attempt = 0;
    _notify();
    unawaited(_pump());
  }

  /// 取消某个任务（保留 .part 供续传）
  void cancel(String packId) {
    final task = _tasks[packId];
    if (task == null) return;
    if (task.state == DownloadTaskState.completed) return;
    _loaders[packId]?.cancel();
    task.state = DownloadTaskState.cancelled;
    task.bytesPerSecond = 0;
    _notify();
    unawaited(_persist());
  }

  /// 取消全部
  void cancelAll() {
    for (final id in _tasks.keys.toList()) {
      cancel(id);
    }
  }

  /// 移除某个任务（完成或失败后清理记录）
  ///
  /// 不删 `.part` 与已下好的文件，只是把它从队列列表里去掉。
  Future<void> remove(String packId) async {
    cancel(packId);
    _tasks.remove(packId);
    _filesOfPack.remove(packId);
    _notify();
    await _persist();
  }

  /// 清掉所有「已完成 / 已取消 / 失败」的任务记录（不动磁盘文件）
  Future<void> clearFinished() async {
    _tasks.removeWhere((_, t) => !t.isActive);
    _notify();
    await _persist();
  }

  /// 调度：把排队的任务拉起来，直到并发上限
  Future<void> _pump() async {
    if (debugSuspendScheduling) return;
    while (!_disposed) {
      // 并发判据用 `_runningIds.length`：它在启动那一刻同步入账，
      // 不依赖 `_runTask` 异步函数体里才置位的 `state`（旧实现数 state，
      // 曾出现「3 个包只有 1 个在跑」的假象）。
      final running = _runningIds.length;
      if (running >= maxConcurrent) {
        await _syncForeground();
        return;
      }
      final next = _tasks.values
          .where((t) => t.state == DownloadTaskState.queued)
          .toList()
        ..sort((a, b) => _tasksOrder(a).compareTo(_tasksOrder(b)));
      if (next.isEmpty) {
        await _syncForeground();
        return;
      }
      final task = next.first;
      // 先把状态钉成 running 再起跑：`_runTask` 的第一个 await 之前虽然也
      // 会置 running，但那是异步函数体，本轮循环的下一拍仍可能看到它还是
      // queued（同一任务被 init 两次 → 两个连接抢同一个 .part）。
      // v0.24.0：这是「点了 3 个只下 1 个／同一包下两遍」的直接成因之一。
      if (_runningIds.contains(task.packId)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        continue;
      }
      _runningIds.add(task.packId);
      unawaited(_runTask(task));
      // 给下一轮留一点时间，避免同一个 tick 里重复拉起同一个任务
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// 正在跑的任务 id（并发去重，防止同一包被 `_pump` 重复拉起）
  final Set<String> _runningIds = <String>{};

  /// 前台服务保活开关是否已经拉起过（避免重复 start）
  bool _foregroundOn = false;

  /// 按当前队列状态同步前台服务
  ///
  /// 有任务在跑 → 拉起（只拉一次）；全都不跑了 → 关掉。
  /// 不这样做的话，用户切后台 / 锁屏时 Android 会把进程降级成 cached
  /// 并冻结网络，1GB 的权重就会「下到一半不动」。
  Future<void> _syncForeground() async {
    if (_disposed) return;
    final anyRunning = _tasks.values
        .any((t) => t.state == DownloadTaskState.running);
    if (anyRunning && !_foregroundOn) {
      _foregroundOn = true;
      final label = _tasks.values
              .firstWhere((t) => t.state == DownloadTaskState.running)
              .label;
      await DownloadForegroundBridge.start('正在下载 $label');
    } else if (!anyRunning && _foregroundOn) {
      _foregroundOn = false;
      await DownloadForegroundBridge.stop();
    }
  }

  /// 更新通知栏进度（节流在 bridge 内部）
  Future<void> _pushForegroundProgress(DownloadTask task) async {
    if (!_foregroundOn) return;
    await DownloadForegroundBridge.update(
      '正在下载 ${task.label}',
      downloadedBytes: task.downloadedBytes,
      totalBytes: task.totalBytes,
    );
  }

  final Map<String, int> _order = <String, int>{};
  int _orderSeq = 0;

  int _tasksOrder(DownloadTask task) {
    return _order.putIfAbsent(task.packId, () => _orderSeq++);
  }

  Future<void> _runTask(DownloadTask task) async {
    final gen = _debugGeneration;
    // 文件清单以任务自身为准：队列从磁盘恢复时 `_filesOfPack` 是空的，
    // 只有任务里存的那份还在。
    final files = task.files.isNotEmpty
        ? task.files
        : (_filesOfPack[task.packId] ?? const <RemoteModelFile>[]);
    if (files.isEmpty) {
      _runningIds.remove(task.packId);
      task.state = DownloadTaskState.failed;
      task.error = '队列里找不到这个包的文件清单，请回到「模型管理」重新点一次下载';
      _notify();
      await _persist();
      return;
    }

    task.state = DownloadTaskState.running;
    task.error = null;
    _notify();
    // 一开跑就把前台服务拉起来：等第一块数据回来再拉就晚了，
    // 用户此时切走的话进程已经被降级。
    await _syncForeground();
    if (_debugGeneration != gen) return;

    final pack = ModelPack(
      id: task.packId,
      label: task.label,
      description: '',
      files: files,
    );

    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      if (_debugGeneration != gen) return;
      task.attempt = attempt;
      final loader = _createLoader();
      _loaders[task.packId] = loader;

      final completer = Completer<void>();
      _subs[task.packId] = loader.downloadPack(pack).listen(
        (p) {
          task.downloadedBytes = p.downloadedBytes;
          task.bytesPerSecond = p.bytesPerSecond;
          task.currentFileName = p.currentFileName;
          task.fileIndex = p.fileIndex;
          // 失败原因必须留住：`ModelLoader` 把 `Failed host lookup` 之类
          // 已经翻译成人话放在 `fatalError` 里，不接住的话下面只会显示
          // 一句笼统的「下载未完成」，用户还是不知道该怎么办。
          if (p.fatalError != null) task.error = p.fatalError;
          _notify();
          // 通知栏进度（bridge 内部 500ms 节流）
          unawaited(_pushForegroundProgress(task));
        },
        onError: (Object e) {
          task.error = ModelMirror.explain(e);
          if (!completer.isCompleted) completer.complete();
        },
        onDone: () {
          if (!completer.isCompleted) completer.complete();
        },
        cancelOnError: true,
      );

      await completer.future;
      await _subs.remove(task.packId)?.cancel();
      _loaders.remove(task.packId);
      // v0.24.0：每轮结束都要释放 loader 的连接池。
      // 旧实现只在 dispose() 里统一关，重试 3 轮或反复「暂停→继续」就会
      // 留下若干条 20s 超时的 HttpConnection 挂在那儿，弱网下互相抢 FD，
      // 表现就是「明明并发 3，实际只有一个在动」。
      loader.dispose();
      if (_debugGeneration != gen) return;

      if (task.state == DownloadTaskState.cancelled) {
        _runningIds.remove(task.packId);
        await _persist();
        await _syncForeground();
        unawaited(_pump());
        return;
      }

      // 成功判据：文件都在且大小对（inspect 一次，避免被「假完成」骗）
      final ok = await _verifyFiles(files);
      if (ok) {
        _runningIds.remove(task.packId);
        task.state = DownloadTaskState.completed;
        task.downloadedBytes = task.totalBytes;
        task.bytesPerSecond = 0;
        task.currentFileName = null;
        task.error = null;
        // 下载完成 → 该让引擎热切换一次（有新权重了）。
        // 具体由哪个页面去做由 consumeReloadPending 决定：
        // 用户可能停在首页，也可能已经切走，不能只靠某个页面。
        _reloadPending = true;
        _notify();
        await _persist();
        await _syncForeground();
        unawaited(_pump());
        return;
      }

      task.error ??= '下载未完成（文件大小不符），可继续续传';
      if (attempt < maxAttempts) {
        // 指数退避：先 1s，再 2s。给 DNS / 网络一个恢复窗口。
        await Future<void>.delayed(Duration(seconds: attempt));
      }
    }

    task.state = DownloadTaskState.failed;
    _runningIds.remove(task.packId);
    task.bytesPerSecond = 0;
    _notify();
    await _persist();
    await _syncForeground();
    unawaited(_pump());
  }

  /// 由 [setMirrorMode] 写入，避免每处都去读 AppSettingsStore
  DownloadMirrorMode _currentMirror = DownloadMirrorMode.auto;

  /// 仅用于测试：替换 `ModelLoader` 的构造方式
  ///
  /// 真机上用的是带 `mirrorMode` 的真 loader；测试里必须能注入一个
  /// 「不发任何网络请求」的假实现 —— 否则 `enqueue` 会真的去连
  /// huggingface，测试既慢又依赖网络。
  @visibleForTesting
  ModelLoader Function(DownloadMirrorMode mode)? debugLoaderFactory;

  /// 仅用于测试：为 true 时 `enqueue` 只入队不真正开始下载
  ///
  /// 队列调度的单测只关心「排进去了没有 / 能不能并发」，
  /// 让它们真的去打网络既慢又不稳（还会把真的 ModelLoader 拉起来）。
  @visibleForTesting
  bool debugSuspendScheduling = false;

  ModelLoader _createLoader() {
    final factory = debugLoaderFactory;
    if (factory != null) return factory(_currentMirror);
    return ModelLoader(mirrorMode: _currentMirror);
  }

  /// 更新下载源策略（同时通知后续新任务使用）
  void setMirrorMode(DownloadMirrorMode mode) {
    if (_currentMirror == mode) return;
    _currentMirror = mode;
    _notify();
  }

  /// 校验包内文件是否都已就位（大小对得上）
  Future<bool> _verifyFiles(List<RemoteModelFile> files) async {
    try {
      final dir = await ModelStorage.instance.ensureDirectory();
      for (final f in files) {
        final file = File('${dir.path}${Platform.pathSeparator}${f.fileName}');
        if (!await file.exists()) return false;
        if (await file.length() != f.sizeBytes) return false;
      }
      return true;
    } catch (e) {
      debugPrint('[DownloadManager] verify failed: $e');
      return false;
    }
  }

  /// 仅用于测试：清空内存状态（不删磁盘）
  @visibleForTesting
  void debugReset() {
    // 递增代数：上一个用例遗留的 `_runTask` 协程在下一个 await 回来时会
    // 发现代数变了并自行退出，不会污染下一个用例的统计
    _debugGeneration++;
    for (final sub in _subs.values) {
      sub.cancel();
    }
    _subs.clear();
    for (final loader in _loaders.values) {
      loader.dispose();
    }
    _loaders.clear();
    _tasks.clear();
    _filesOfPack.clear();
    _runningIds.clear();
    _order.clear();
    _orderSeq = 0;
    _loaded = false;
    _storeFile = null;
    _concurrencyFile = null;
    _maxConcurrent = defaultMaxConcurrent;
    _foregroundOn = false;
    // 测试隔离：清掉隔离目录，避免（不启用隔离时的）残留文件污染下一个用例
    _resetDebugPersistence();
  }

  @override
  void dispose() {
    _disposed = true;
    _runningIds.clear();
    for (final sub in _subs.values) {
      sub.cancel();
    }
    _subs.clear();
    for (final loader in _loaders.values) {
      loader.cancel();
      loader.dispose();
    }
    _loaders.clear();
    super.dispose();
  }
}