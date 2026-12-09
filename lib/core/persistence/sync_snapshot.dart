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
library live_translate.core.persistence.sync_snapshot;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:path_provider/path_provider.dart';

/// 一个「同步写、优先读」的 JSON 键值快照
class SyncSnapshot {
  SyncSnapshot(this.fileName);

  /// 文件名（放在 `ApplicationSupportDirectory` 下）
  final String fileName;

  File? _file;

  /// 是否已**成功**解析过目录
  ///
  /// v0.16.0 修正：旧实现一进 [prepare] 就把 `_prepared = true` 置上，
  /// 于是 `getApplicationSupportDirectory()` 只要在冷启动早期失败一次
  /// （path_provider 尚未就绪），`_file` 就永远是 null：
  /// [read] 恒返回 null、[write] 直接 return —— 快照机制整条失效，
  /// 而且因为 `_prepared` 已置位，**永远不会再重试**。
  /// 表现正是用户反复反馈的「改完设置、重启就回默认」。
  /// 现在只有真正拿到目录才置位，失败留给下一次调用再试。
  bool _prepared = false;

  /// 解析目录。启动时调一次即可；[read] / [write] 内部也会兜底调用。
  /// 失败**不**算解析过，下次还会重试。
  /// ## v0.16.4：必须带超时，否则会「静默堵死整条持久化链」
  ///
  /// 真机实证（/data/data/.../shared_prefs 时间戳停在 12-02，而 APK 是 12-07
  /// 装的）：`getApplicationSupportDirectory()` 在插件未注册 / 引擎未就绪时
  /// **不是立刻抛异常，而是长期 pending**。调用方 `save()` 里
  /// `await _writeSnapshotWithPrepare(...)` 就永远不返回，于是它**后面**
  /// 那段 SharedPreferences 写入一次都没执行过 —— 连 `overlay.*` 的旧键都
  /// 没被刷新，用户看到的正是「改完重启回默认」。
  ///
  /// 所以这里用 [kPrepareTimeout] 硬性截断：超时等同失败，保留
  /// `_prepared=false` 留给下次重试，**绝不**让上层 await 悬空。
  static const Duration kPrepareTimeout = Duration(milliseconds: 800);

  /// 是否跑在 `flutter test` 里
  ///
  /// 测试环境**不能**加超时：`flutter test` 用 fake_async 驱动时间，
  /// `.timeout()` 创建的定时器会在 widget 测试结束时被判成
  /// "Pending timers" 而让整条用例失败（真实报错，不是误报）。
  /// 测试里的 platform channel 本来就是未注册的，会直接抛
  /// MissingPluginException，不需要超时兜底。
  static bool get _isFlutterTest =>
      Platform.environment.containsKey('FLUTTER_TEST');

  Future<void> prepare() async {
    if (_prepared) return;
    // 测试注入的目录优先：绕开 path_provider（flutter test 无插件注册）
    final injected = _injectedDir;
    if (injected != null) {
      try {
        if (!injected.existsSync()) {
          injected.createSync(recursive: true);
        }
        _file = File('${injected.path}/$fileName');
        _prepared = true;
        return;
      } catch (e) {
        debugPrint('[SyncSnapshot:$fileName] injected dir failed: $e');
        return;
      }
    }
    try {
      final dir = _isFlutterTest
          ? await getApplicationSupportDirectory()
          : await getApplicationSupportDirectory().timeout(
              kPrepareTimeout,
              onTimeout: () => throw StateError(
                'getApplicationSupportDirectory timed out after '
                '${kPrepareTimeout.inMilliseconds}ms '
                '(path_provider 插件可能未注册)',
              ),
            );
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      _file = File('${dir.path}/$fileName');
      _prepared = true;
    } catch (e) {
      // 没有目录就退化成「只用 SharedPreferences」，不能让 App 起不来；
      // 但保留 _prepared=false，下一次 load/save 还能再试。
      debugPrint('[SyncSnapshot:$fileName] prepare failed (will retry): $e');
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
    _injectedDir = null;
  }

  /// 仅用于测试：注入一个目录，绕开 path_provider
  ///
  /// `flutter test` 是纯 Dart VM，没有插件注册，
  /// `getApplicationSupportDirectory()` 必然抛 MissingPluginException，
  /// 所以测试里必须能直接指定落盘目录，否则「写→重启→读回」这条最关键的
  /// 守护根本跑不起来（v0.16.4 之前的往返测试就是这么一直无效的）。
  @visibleForTesting
  void debugUseDirectory(String dirPath) {
    _injectedDir = Directory(dirPath);
    _prepared = false;
    _file = null;
  }

  Directory? _injectedDir;

  /// 诊断用：说明「为什么读不到快照」，供上层日志区分三种失败形态
  ///
  /// 真机排查最怕「什么都读不到但日志一片安静」。返回的字符串会被直接
  /// 打进 `[OverlaySettingsStore] snapshot MISSING (...)` 里：
  /// - `dirUnavailable`：prepare() 没拿到目录（插件未注册 / 超时）
  /// - `fileMissing`：目录正常，但文件不存在 —— 说明从来没写成功过
  /// - `fileEmpty`：文件在但内容为空（写到一半被杀）
  /// - `ok`：文件存在且非空（走到这里说明是解析失败，见 read 的日志）
  String describeUnavailableReason() {
    final file = _file;
    if (file == null) return 'dirUnavailable';
    try {
      if (!file.existsSync()) return 'fileMissing';
      if (file.readAsStringSync().trim().isEmpty) return 'fileEmpty';
      return 'ok';
    } catch (e) {
      return 'statFailed:$e';
    }
  }
}