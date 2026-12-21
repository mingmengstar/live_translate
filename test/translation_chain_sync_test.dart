/// 译文链同步回归测试（v0.28.6）
///
/// ## 这个测试在锁什么
///
/// v0.28.5 引入「中间态抢占中间态」后出现了一个**结构性不一致**：
///
/// - 被抢占的那次推理**可能已经把 token 推上屏**（`_displayedTranslation` 变长）；
/// - 但 `_sentenceTranslation`（= 下一轮的 `previousTranslation`）只在推理
///   **完整跑完**时才更新。
///
/// 于是下一轮请求带着「旧译文 + 新原文」去问 StreamRevise，前缀对照从输入层
/// 就错位 —— 模型只能从零重译，字幕会卡在已显示长度直到重译长过它。
/// 这正是「译文跟不上」的另一半原因。
///
/// 修法：把不变量钉成 **同一句内 `_sentenceTranslation == _displayedTranslation`**，
/// 两个写入点（流式 chunk / 推理完成）都必须满足它。
///
/// 同时锁第二条：`_resetStreamingState` 必须清 `_displayedTranslation`。
/// 「只增不减」判据是 v0.28.4 加的，停止服务时若不清，重新开始后新句的短
/// 译文会被整条丢弃 → 字幕空白到新句长过旧句。
///
/// 两条都是**源码级**断言：没有真实模型，行为测试跑不起来。
/// 项目里其它性能红线（节流 100ms / 抢占限频 / 上下文句数）也都是这么锁的。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 去掉 Dart 行注释与块注释，只看真正生效的代码
String _stripDartComments(String src) {
  final noBlock = src.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
  return noBlock
      .split('\n')
      .map((line) {
        final idx = line.indexOf('//');
        return idx == -1 ? line : line.substring(0, idx);
      })
      .join('\n');
}

void main() {
  late String service;

  setUpAll(() {
    service = _stripDartComments(
      File('lib/core/service/translation_service.dart').readAsStringSync(),
    );
  });

  group('译文链必须与屏幕显示同步（v0.28.6）', () {
    test('流式 chunk 上屏时必须同步 _sentenceTranslation', () {
      // 顺序必须是：更新 _displayedTranslation → 立刻同步 _sentenceTranslation。
      // 只更新前者，被抢占后下一轮就拿着旧译文当 previousTranslation。
      expect(
        RegExp(
          r'_displayedTranslation\s*=\s*partial\s*;\s*'
          r'_sentenceTranslation\s*=\s*partial\s*;',
        ).hasMatch(service),
        true,
        reason: 'chunk 上屏后没有同步 _sentenceTranslation —— '
            '被抢占的那次推理已经上屏的译文不会进入下一轮的 '
            'previousTranslation，前缀复用失效',
      );
    });

    test('推理完成时不得用「更短的译文」覆盖译文链', () {
      // 非定稿时 translated 可能比屏幕上的短（v0.28.4 只增不减）。
      // 无条件 `_sentenceTranslation = translated` 会把前缀基准倒退回半句。
      expect(
        RegExp(r'^\s*_sentenceTranslation\s*=\s*translated\s*;', multiLine: true)
            .hasMatch(service),
        false,
        reason: '不能用 translated 直接赋给 _sentenceTranslation —— '
            '非定稿的短译文会把前缀基准倒退回半句',
      );
      // 正确写法：在 _displayedTranslation 定稿之后统一同步
      expect(
        RegExp(r'_sentenceTranslation\s*=\s*_displayedTranslation\s*;')
            .hasMatch(service),
        true,
        reason: '推理完成后必须按「屏幕显示什么，译文链就是什么」同步',
      );
    });

    test('停止服务必须清 _displayedTranslation（否则重启后字幕空白）', () {
      // 取出 _resetStreamingState 的函数体
      final start = service.indexOf('void _resetStreamingState()');
      expect(start, greaterThan(0), reason: '找不到 _resetStreamingState');
      // 取到下一个顶层方法声明之前
      final rest = service.substring(start);
      final endIdx = rest.indexOf('\n  /// ASR 错误回调');
      final body = endIdx == -1 ? rest : rest.substring(0, endIdx);
      expect(
        body.contains("_displayedTranslation = ''"),
        true,
        reason: '_resetStreamingState 没清 _displayedTranslation —— '
            '说到一半停止服务后，新句的短译文会被「只增不减」整条丢弃，'
            '字幕空白到新句长过旧句',
      );
    });
  });
}
