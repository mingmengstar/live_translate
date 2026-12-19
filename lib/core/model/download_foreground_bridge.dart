/// 下载保活前台服务的 Dart 侧桥接（v0.21.0）
///
/// 对应原生 `DownloadForegroundService`（`live_translate/download` 通道）。
/// 只有 start / update / stop 三件事；真正的下载在 `DownloadManager`。
///
/// ## 为什么要单独抽一层
///
/// 1. **测试友好**：`flutter test` 里 channel 未注册会抛
///    `MissingPluginException`，这里全部 catch 掉并按「不可用」处理，
///    保证下载逻辑本身可测（保活只是加分项，没有它下载也能跑，只是会被冻结）；
/// 2. **节流**：`update` 在高速网络下会被调用很多次，每次都是一次
///    MethodChannel 往返。这里做 500ms 节流 —— 通知栏进度条没必要
///    跟字节级进度一样密。
library live_translate.core.model.download_foreground_bridge;

import 'dart:async';

import 'package:flutter/services.dart';

/// 前台服务桥接（无状态，静态方法即可）
class DownloadForegroundBridge {
  DownloadForegroundBridge._();

  static const MethodChannel _channel =
      MethodChannel('live_translate/download');

  /// 上次 update 的毫秒时间戳（节流用）
  static int _lastUpdateMs = 0;

  /// update 的最小间隔
  static const int _updateIntervalMs = 500;

  /// 启动保活（幂等：已在跑时会重复 startForeground，无害）
  ///
  /// 失败（无原生实现 / 无通知权限 / 系统拒绝）时静默返回 false ——
  /// 下载不应该因为「通知栏没出来」就停掉。
  static Future<bool> start(String title) async {
    try {
      final ok = await _channel.invokeMethod<bool>('start', {
        'title': title,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 更新通知栏进度（节流 500ms）
  ///
  /// [perThousand] 为 0~1000 的千分比：原生侧 Int 进度条，用百分比会
  /// 丢失小文件（几百 KB）的细节，千分比更平滑。
  static Future<void> update(
    String title, {
    required int downloadedBytes,
    required int totalBytes,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastUpdateMs < _updateIntervalMs) return;
    _lastUpdateMs = now;
    try {
      final max = totalBytes > 0 ? 1000 : 0;
      final progress = totalBytes > 0
          ? (downloadedBytes * 1000 / totalBytes).clamp(0, 1000).toInt()
          : 0;
      await _channel.invokeMethod('update', {
        'title': title,
        'progress': progress,
        'max': max,
      });
    } catch (_) {
      // 同上：抛了也不影响下载
    }
  }

  /// 停止保活
  static Future<void> stop() async {
    _lastUpdateMs = 0;
    try {
      await _channel.invokeMethod('stop');
    } catch (_) {
      // 同上
    }
  }

  /// 服务是否在跑（诊断用）
  static Future<bool> isRunning() async {
    try {
      final ok = await _channel.invokeMethod<bool>('isRunning');
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 仅用于测试：重置节流时间戳
  static void debugResetThrottle() {
    _lastUpdateMs = 0;
  }
}