/// 同步 JSON 快照落盘（抗「点完设置立刻划掉 App」）
///
/// ## 为什么需要这个文件
///
/// 用户反复反馈「杀掉后台再进，配置全回默认」。根因是
/// `shared_preferences` 在 Android 上的写路径：
///
/// ```java
/// public void apply() { ... }   // 内存立即生效，磁盘异步刷
/// ```
///
/// Dart 侧的 `await prefs.setString(...)` **只等到「写入内存」**，
/// 不代表字节已经落到磁盘。用户点一下开关、按 Home、从最近任务划掉，
/// 进程被杀时那次刷盘大概率还没发生 —— 配置就丢了。
///
/// 而且这个 App 的两种情况让窗口更短：
/// 1. 悬浮窗是前台服务，用户直接在别的 App 里点开关，主界面根本没在前台；
/// 2. 每次点击都是一次 `await` 往返，8 个键串起来就是 8 个窗口。
///
/// ## 办法
///
/// 用 `writeAsStringSync(..., flush: true)` 写一份 JSON 副本：
/// 函数返回时字节已经交给了文件系统，进程随后被 kill 也不会丢。
/// 读取优先走快照，读不到再退回 SharedPreferences（兼容老用户数据）。
///
/// 注意：这里刻意**不做异步**。异步就没有意义了 ——
/// 整个设计目标就是「函数返回即落盘」。
///
/// ## v0.16.5：目录解析不再只押 path_provider
///
/// 真机事实（v0.16.4 复测）：`/data/data/com.example.live_translate` 下
/// `overlay_settings.json` **从未生成**，日志原因码是 `dirUnavailable` ——
/// 也就是 `getApplicationSupportDirectory()` 在这台机器上从来没成功过
/// （插件未注册 / 长期 pending，超时后等同失败）。
///
/// 结论：**把整条持久化链押在 path_provider 上就是设计错误**。
/// 现在改成四级回落，任何一级成功就够用：
///
/// 1. 测试注入目录（`debugUseDirectory`，只给 flutter test 用）；
/// 2. **原生通道** `live_translate/storage` 的 `appFilesDir`
///    （= `Context.getFilesDir()`，绝对路径，不经过任何插件）；
/// 3. **纯 Dart 推导** `Directory.systemTemp.parent/files`
///    （Android 上 `systemTemp` 就是 app 的 cacheDir，其父目录就是
///    `/data/user/0/<pkg>`，拼上 `files` 即 `getFilesDir()` 的等价路径）；
/// 4. `getApplicationDocumentsDirectory()`（path_provider，**放最后**：
///    它可能长期 pending，放前面会白等 800ms）。
///
/// 每一级都必须**实测可写**（写一个探针文件再删）才被接受，
/// 不做「拿到目录就当能用」的假设。
///
/// 另外补了**失败预算**：连续 [kMaxPrepareFailures] 次都拿不到目录后
/// 直接放弃快照（只走 prefs），避免每次 save 都付一次超时代价。
library live_translate.core.persistence.sync_snapshot;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:path_provider/path_provider.dart';

/// 一个「同步写、优先读」的 JSON 键值快照
class SyncSnapshot {
  SyncSnapshot(this.fileName);

  /// 文件名（放在 App 私有目录下）
  final String fileName;

  File? _file;

  /// 是否已**成功**解析过目录
  ///
  /// v0.16.0 修正：旧实现一进 [prepare] 就把 `_prepared = true` 置上，
  /// 于是目录解析只要在冷启动早期失败一次，`_file` 就永远是 null：
  /// [read] 恒返回 null、[write] 直接 return —— 快照机制整条失效。
  /// 现在只有真正拿到**可写**目录才置位。
  bool _prepared = false;

  /// 正在解析中（避免并发重复解析 / 重复付超时）
  Future<void>? _inflight;

  /// 连续失败次数（见 [kMaxPrepareFailures]）
  int _prepareFailures = 0;

  /// 解析目录。启动时调一次即可；调用方也可兜底调用。
  /// 失败**不**算解析过，下次还会重试 —— 但最多重试 [kMaxPrepareFailures] 次。
  ///
  /// ## v0.16.4：必须带超时，否则会「静默堵死整条持久化链」
  ///
  /// 真机实证（shared_prefs 时间戳停在旧日期，而 APK 是新装的）：
  /// `getApplicationSupportDirectory()` 在插件未注册 / 引擎未就绪时
  /// **不是立刻抛异常，而是长期 pending**。调用方 `save()` 里
  /// `await prepare()` 就永远不返回，于是它**后面**那段 SharedPreferences
  /// 写入一次都没执行过 —— 用户看到的正是「改完重启回默认」。
  static const Duration kPrepareTimeout = Duration(milliseconds: 800);

  /// 原生通道（`Context.getFilesDir()`）的等待上限。
  ///
  /// 比 [kPrepareTimeout] 短得多：它只是一次普通的 MethodChannel 往返，
  /// 正常在毫秒级。等不到就当这条通道不可用，立刻走下一级。
  static const Duration kNativeDirTimeout = Duration(milliseconds: 300);

  /// 连续失败多少次后彻底放弃快照（只走 SharedPreferences）
  ///
  /// 为什么要有上限：每失败一次就要付一次 [kPrepareTimeout]。
  /// 若目录永远拿不到（真机当前状态），每次点设置都卡 800ms，
  /// 那是比「丢设置」更糟的体验。
  static const int kMaxPrepareFailures = 3;

  /// 主 App 侧注册的存储通道（见 `MainActivity.kt`）
  ///
  /// 刻意**不**依赖 path_provider：插件注册失败的场景下，
  /// 我们自己声明的通道照样能通。
  static const MethodChannel _storageChannel =
      MethodChannel('live_translate/storage');

  /// 是否跑在 `flutter test` 里
  ///
  /// 测试环境**不能**加超时：`flutter test` 用 fake_async 驱动时间，
  /// `.timeout()` 创建的定时器会在 widget 测试结束时被判成
  /// "Pending timers" 而让整条用例失败（真实报错，不是误报）。
  /// 测试里的 platform channel 本来就是未注册的，会直接抛
  /// MissingPluginException，不需要超时兜底。
  ///
  /// 测试环境还要**跳过所有自动回落**（原生通道 / systemTemp 推导）：
  /// 否则 `flutter test` 会往 `/tmp/files` 这种机器级共享目录里写文件，
  /// 上一个用例留下的 `app_settings.json` 会污染下一个用例，
  /// 让「默认值断言」随机变红。测试必须靠 [debugUseDirectory] 显式注入。
  static bool get _isFlutterTest =>
      Platform.environment.containsKey('FLUTTER_TEST');

  /// 连续失败预算是否已耗尽
  ///
  /// ## v0.16.6：只在「从来没成功过」时才允许彻底放弃
  ///
  /// 真机根因（见 overlay_settings.dart 的 save() 注释）：`OverlaySettingsStore`
  /// 的 load() 原先把在模型加载之后，第一次解析目录时主线程最拥挤，
  /// 连续 3 次超时就把这个实例**永久**判死 —— 之后哪怕主线程空闲、
  /// 通道毫秒级可用，`_snapshot.write()` 也永远返回 false。
  ///
  /// 只要这台设备**曾经**成功解析过一次目录，就说明通道和目录都没问题，
  /// 后续的失败只能是瞬时拥塞，没有任何理由永久禁用这条通道。
  bool get _exhausted =>
      _prepareFailures >= kMaxPrepareFailures && !_everResolved;

  /// 是否曾经成功解析过目录（成功过就不再永久放弃）
  bool _everResolved = false;

  Future<void> prepare() {
    if (_prepared || _exhausted) return Future<void>.value();
    final inflight = _inflight;
    if (inflight != null) return inflight;
    final task = _prepareOnce();
    _inflight = task.whenComplete(() => _inflight = null);
    return _inflight!;
  }

  Future<void> _prepareOnce() async {
    // 测试注入的目录优先：绕开一切平台通道
    final injected = _injectedDir;
    if (injected != null) {
      try {
        if (!injected.existsSync()) {
          injected.createSync(recursive: true);
        }
        _file = File('${injected.path}/$fileName');
        _prepared = true;
        _prepareFailures = 0;
        _everResolved = true;
        return;
      } catch (e) {
        debugPrint('[SyncSnapshot:$fileName] injected dir failed: $e');
        return;
      }
    }

    final dir = await _resolveDirectory();
    if (dir == null) {
      _prepareFailures++;
      debugPrint(
        '[SyncSnapshot:$fileName] prepare failed '
        '(${_prepareFailures}/${kMaxPrepareFailures}, will '
        '${_exhausted ? 'NOT ' : ''}retry)',
      );
      if (_exhausted) {
        // 只打一次，之后静默：否则每次点设置都刷一行无用日志
        debugPrint(
          '[SyncSnapshot:$fileName] giving up on snapshot -> prefs only',
        );
      }
      return;
    }
    _file = File('${dir.path}/$fileName');
    _prepared = true;
    _prepareFailures = 0;
    _everResolved = true;
    debugPrint('[SyncSnapshot:$fileName] snapshot dir ready: ${dir.path}');
  }

  /// 四级回落解析目录，返回第一个**实测可写**的目录
  Future<Directory?> _resolveDirectory() async {
    // ---- 0) 测试环境：拒绝一切自动回落 ----
    //
    // 见 [_isFlutterTest] 的说明：测试只能靠 [debugUseDirectory] 注入目录。
    // 这里显式短路，而不是「让 path_provider 自然抛异常」——后者会在
    // binding 未初始化时连续消耗 3 次失败预算，把 `giving up` 打进日志，
    // 看起来像真机故障，实际只是测试环境。
    if (_isFlutterTest) return null;

    // ---- 2) 原生通道（最可靠：Context.getFilesDir()）----
    final native = await _nativeFilesDir();
    if (_isUsable(native)) return native;

    // ---- 3) 纯 Dart 推导（Android: /data/user/0/<pkg>/files）----
    for (final candidate in _systemTempCandidates()) {
      if (_isUsable(candidate)) return candidate;
    }

    // ---- 4) path_provider（放最后：可能长期 pending）----
    try {
      final dir = await getApplicationDocumentsDirectory().timeout(
        kPrepareTimeout,
        onTimeout: () => throw StateError(
          'getApplicationDocumentsDirectory timed out after '
          '${kPrepareTimeout.inMilliseconds}ms '
          '(path_provider 插件可能未注册)',
        ),
      );
      if (_isUsable(dir)) return dir;
    } catch (e) {
      debugPrint('[SyncSnapshot:$fileName] path_provider unavailable: $e');
    }
    return null;
  }

  /// 通过自建 MethodChannel 拿 `Context.getFilesDir()`
  ///
  /// 这是本文件最重要的一级：它与 path_provider 的注册状态**完全无关**，
  /// 只要 Flutter 引擎正常、MainActivity 的 channel 装上了，就一定通。
  Future<Directory?> _nativeFilesDir() async {
    if (_isFlutterTest) return null;
    try {
      final path = await _storageChannel
          .invokeMethod<String>('appFilesDir')
          .timeout(kNativeDirTimeout);
      if (path == null || path.trim().isEmpty) return null;
      return Directory(path.trim());
    } catch (e) {
      debugPrint('[SyncSnapshot:$fileName] native appFilesDir unavailable: $e');
      return null;
    }
  }

  /// 纯 Dart 推导候选目录（不依赖任何插件）
  ///
  /// Android 上 `Directory.systemTemp` 是 App 的 `cacheDir`
  /// （`/data/user/0/<pkg>/cache`），其父目录即 `/data/user/0/<pkg>`，
  /// 拼 `files` 就是 `getFilesDir()`。cache 本身只作为最后兜底：
  /// 系统清缓存时会把设置一起清掉，不能当主路径。
  Iterable<Directory> _systemTempCandidates() sync* {
    if (_isFlutterTest) return;
    try {
      final tmp = Directory.systemTemp;
      yield Directory('${tmp.parent.path}${Platform.pathSeparator}files');
      yield tmp;
    } catch (e) {
      debugPrint('[SyncSnapshot:$fileName] systemTemp unavailable: $e');
    }
  }

  /// 目录是否真的可用：能创建、能写、能删一个探针文件
  ///
  /// 不做「拿到路径就当能用」的假设 —— 只读分区 / 权限被拒 / 路径是文件
  /// 这几种情况下 `Directory` 对象照样能构造出来。
  bool _isUsable(Directory? dir) {
    if (dir == null) return false;
    try {
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      final probe = File(
        '${dir.path}${Platform.pathSeparator}.$fileName.probe',
      );
      probe.writeAsStringSync('1', flush: true);
      probe.deleteSync();
      return true;
    } catch (e) {
      debugPrint('[SyncSnapshot:$fileName] dir not writable (${dir.path}): $e');
      return false;
    }
  }

  /// 同步读；不存在 / 损坏 / 未就绪都返回 null
  Map<String, Object?>? read() {
    final file = _file;
    if (file == null) return null;
    try {
      if (!file.existsSync()) return null;
      final raw = file.readAsStringSync();
      if (raw.trim().isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return decoded.map((k, v) => MapEntry(k.toString(), v));
    } catch (e) {
      // 半截 JSON 只说明上次写到一半，绝不能让坏文件锁死设置
      debugPrint('[SyncSnapshot:$fileName] read failed (ignored): $e');
      return null;
    }
  }

  /// 同步写（**这是整个机制的核心，不要改成 async**）
  ///
  /// 返回值表示「这次是否真的落到了文件」。返回 false 的两种可能：
  /// 目录还没解析成功、写盘抛异常 —— 两种情况调用方都应补写一次，
  /// 否则这次修改就只剩 SharedPreferences 兜着（而它扛不住立即划掉 App）。
  bool write(Map<String, Object?> data) {
    final file = _file;
    if (file == null) return false;
    try {
      file.writeAsStringSync(jsonEncode(data), flush: true);
      return true;
    } catch (e) {
      debugPrint('[SyncSnapshot:$fileName] write failed: $e');
      return false;
    }
  }

  /// 删除快照（「恢复默认值」时用）
  void delete() {
    try {
      _file?.deleteSync();
    } catch (_) {
      // 文件不存在就是已经是干净状态
    }
  }

  /// 仅用于测试：清掉缓存，让下次 prepare 重新解析目录
  void debugReset() {
    _file = null;
    _prepared = false;
    _inflight = null;
    _prepareFailures = 0;
    _everResolved = false;
    _injectedDir = null;
  }

  /// 仅用于测试：注入一个目录，绕开所有平台通道
  ///
  /// `flutter test` 是纯 Dart VM，没有插件注册，
  /// `getApplicationSupportDirectory()` 必然抛 MissingPluginException，
  /// 所以测试里必须能直接指定落盘目录，否则「写→重启→读回」这条最关键的
  /// 守护根本跑不起来（v0.16.4 之前的往返测试就是这么一直无效的）。
  @visibleForTesting
  void debugUseDirectory(String dirPath) {
    _injectedDir = Directory(dirPath);
    _prepared = false;
    _inflight = null;
    _prepareFailures = 0;
    _file = null;
  }

  Directory? _injectedDir;

  /// 诊断用：说明「为什么读不到快照」，供上层日志区分失败形态
  ///
  /// 真机排查最怕「什么都读不到但日志一片安静」。返回的字符串会被直接
  /// 打进 `[OverlaySettingsStore] snapshot MISSING (...)` 里：
  /// - `dirUnavailable`：prepare() 没拿到目录（还会继续重试）
  /// - `dirExhausted`：连续失败达上限，已彻底放弃快照（只走 prefs）
  /// - `fileMissing`：目录正常，但文件不存在 —— 说明从来没写成功过
  /// - `fileEmpty`：文件在但内容为空（写到一半被杀）
  /// - `ok`：文件存在且非空（走到这里说明是解析失败，见 read 的日志）
  String describeUnavailableReason() {
    final file = _file;
    if (file == null) {
      return _exhausted ? 'dirExhausted' : 'dirUnavailable';
    }
    try {
      if (!file.existsSync()) return 'fileMissing';
      if (file.readAsStringSync().trim().isEmpty) return 'fileEmpty';
      return 'ok';
    } catch (e) {
      return 'statFailed:$e';
    }
  }
}