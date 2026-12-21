/// v0.27.0 真机两项修复的守护测试
///
/// 1. **开头识别乱**（用户原话：「语音一开始播放的时候…准确率极低，
///    还会产生重复的无意义内容」）：
///    - ASR worker 加启动门槛：新 stream 头 [_warmupFrames] 帧不上报；
///      中间结果必须连续 [_stableStrikes] 帧完全相同才放行；
///    - TranslationService 启动后 [_startupTranslationGraceMs] 内，
///      非定稿结果只上屏、不入队翻译。
/// 2. **引擎选择改二级菜单**：收起时页面上没有任何 FilterChip，
///    点开才显示选项。
library live_translate.test.startup_gate_and_menu_test;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/main_screen.dart';

/// 去掉 Dart 的 `//`、`///` 行注释与 `/* */` 块注释
String stripDartComments(String src) {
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
  group('ASR 启动门槛（worker）', () {
    late String worker;

    setUpAll(() {
      worker = stripDartComments(
        File('lib/core/engine/sherpa_asr_worker.dart').readAsStringSync(),
      );
    });

    test('存在 warmup 帧数与稳定性阈值', () {
      expect(worker.contains('_warmupFrames = 10'), true,
          reason: 'warmup 帧数被删 → 开头抖动会重新当成正式结果上报');
      expect(worker.contains('_stableStrikes = 2'), true,
          reason: '稳定性阈值被删 → 中间结果逐帧上报，重复无意义短句复发');
    });

    test('warmup 期间必须直接 return（不发送 result）', () {
      expect(
        RegExp(r'if\s*\(\s*_framesSinceReset\s*<=\s*_warmupFrames\s*\)\s*return\s*;')
            .hasMatch(worker),
        true,
        reason: '缺启动门槛守卫，开头 200ms 的抖动会被当正式结果',
      );
    });

    test('端点定稿不受启动门槛限制（isFinal 分支必须在门槛之前）', () {
      final endpointIdx = worker.indexOf('if (isEndpoint) {');
      final gateIdx =
          worker.indexOf('if (_framesSinceReset <= _warmupFrames) return;');
      expect(endpointIdx, greaterThan(-1));
      expect(gateIdx, greaterThan(-1));
      expect(endpointIdx, lessThan(gateIdx),
          reason: '定稿是「这句话说完了」的权威信号，不能被 warmup 挡住');
    });

    test('新建流（_resetStream）必须重置门槛计数', () {
      final start = worker.indexOf('void _resetStream() {');
      expect(start, greaterThan(-1));
      final body = worker.substring(start, (start + 800).clamp(0, worker.length));
      expect(body.contains('_framesSinceReset = 0;'), true,
          reason: '端点后的新流若不重置，第一帧就会绕过启动门槛');
      expect(body.contains('_pendingStableCount = 0;'), true);
    });
  });

  group('启动初期只上屏不翻译（TranslationService）', () {
    late String service;

    setUpAll(() {
      service = stripDartComments(
        File('lib/core/service/translation_service.dart').readAsStringSync(),
      );
    });

    test('存在启动宽限时长与抑制逻辑', () {
      expect(service.contains('_startupTranslationGraceMs'), true);
      expect(service.contains('suppressEarlyTranslation'), true);
      expect(
        RegExp(r'_startupTranslationGraceMs\s*=\s*\d+').hasMatch(service),
        true,
      );
    });

    test('抑制只针对非定稿结果（定稿永远放行）', () {
      expect(
        RegExp(
          r'if\s*\(\s*!result\.isFinal\s*&&\s*_serviceStartMs\s*!=\s*null\s*\)',
        ).hasMatch(service),
        true,
        reason: '定稿被抑制会丢整句，必须只在 !isFinal 时生效',
      );
    });

    test('启动时刻的锚点写在 _resetStreamingState() 之后（否则会被清成 null）', () {
      final resetIdx = service.indexOf('_resetStreamingState();');
      final anchorIdx = service.indexOf('_serviceStartMs = DateTime.now()');
      expect(resetIdx, greaterThan(-1));
      expect(anchorIdx, greaterThan(-1));
      expect(
        anchorIdx,
        greaterThan(resetIdx),
        reason: '_resetStreamingState 会把 _serviceStartMs 清空，'
            '锚点必须写在它之后，否则启动门槛永远不生效',
      );
    });

    test('停止/重置时清掉锚点', () {
      final resetStart = service.indexOf('void _resetStreamingState() {');
      final body = service.substring(
        resetStart,
        (resetStart + 4000).clamp(0, service.length),
      );
      expect(body.contains('_serviceStartMs = null;'), true);
    });
  });

  group('引擎选择二级菜单（v0.27.0）', () {
    testWidgets('默认收起：页面上没有任何引擎 chip；点开菜单后才出现选项', (
      tester,
    ) async {
      final service = TranslationService();
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pump();

      // 收起态：5 组选择器全部只显示当前值，不铺 chip
      expect(
        find.byType(FilterChip),
        findsNothing,
        reason: '默认应收起，chip 全铺开正是用户反馈的「太乱」',
      );

      final menu = find.byKey(const ValueKey('engine-menu-mt-model'));
      await tester.ensureVisible(menu);
      await tester.pumpAndSettle();

      // 菜单行本身显示当前选中的模型名
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('engine-menu-mt-model')),
          matching: find.byType(Icon),
        ),
        findsOneWidget,
      );

      await tester.tap(menu);
      await tester.pumpAndSettle();

      // 展开后：6 个翻译模型变体全部出现
      expect(find.byType(FilterChip), findsNWidgets(6));

      // 再点一次收起
      await tester.tap(menu);
      await tester.pumpAndSettle();
      expect(find.byType(FilterChip), findsNothing);

      service.dispose();
    });

    testWidgets('四组菜单行（ASR/MT/翻译模型/计算后端/VAD）都以当前值展示', (
      tester,
    ) async {
      final service = TranslationService();
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pump();

      for (final id in ['asr', 'mt', 'mt-model', 'mt-backend', 'vad']) {
        expect(
          find.byKey(ValueKey('engine-menu-$id')),
          findsOneWidget,
          reason: '缺少二级菜单入口 $id',
        );
      }
      service.dispose();
    });
  });
}
