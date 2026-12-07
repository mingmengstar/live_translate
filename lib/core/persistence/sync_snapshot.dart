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

import 'package:flutter/foundation.dart' show debugPrint;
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
  Future<void> prepare() async {
    if (_prepared) return;
    try {
      final dir = await getApplicationSupportDirectory();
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
  }
}