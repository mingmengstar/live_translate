/// 主界面「实时识别 / 实时翻译」预览区不得叠字的回归测试（v0.18.2）
///
/// ## 真机现象
///
/// 截图里同一块预览区同时显示「例如」「例如，」「例如，令人惊讶」以及
/// 「等待语音输入…」等多行不同长度的文本，互相叠画。
///
/// ## 根因
///
/// 旧实现用 `AnimatedSwitcher` + `ValueKey(文本)` 承载流式字幕。
/// 流式推送是 0ms 级别的逐字更新（见 translation_service
/// `_scheduleDebouncedUpdate`），每来一个字就换一个 child，旧的 child
/// 还留在默认 `Stack(alignment: center)` 里做 200ms 淡出 —— 下一拍
/// 新文本又到了，于是同时挂着十几份长度不同的 Text，垂直居中后叠在一起。
///
/// ## 这个测试在锁什么
///
/// 连续多次流式更新后，页面上只能存在**最新那一份**预览文本，
/// 历史片段必须已经消失（不能靠 200ms 动画延迟消失）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/main_screen.dart';

/// 可注入流式文本的假服务：只覆写两个 getter，不碰真实引擎
class _FakeStreamingService extends TranslationService {
  String _src = '';
  String _tgt = '';

  void emit(String source, String translated) {
    _src = source;
    _tgt = translated;
    notifyListeners();
  }

  @override
  String get currentPartialText => _src;

  @override
  String get currentTranslatedPartial => _tgt;
}

void main() {
  group('主界面实时预览不得叠字（v0.18.2）', () {
    testWidgets('连续流式更新后只保留最新一份文本', (WidgetTester tester) async {
      final service = _FakeStreamingService();

      await tester.pumpWidget(
        // 必须显式写 <TranslationService>：value 的静态类型是子类，
        // 不写泛型时 Provider 注册的是 _FakeStreamingService，查不到。
        ChangeNotifierProvider<TranslationService>.value(
          value: service,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pump();

      // 模拟 ASR / MT 逐字推送：间隔远小于旧 AnimatedSwitcher 的 200ms
      const steps = <List<String>>[
        ['例', '例'],
        ['例如', '例如'],
        ['例如，', '例如，'],
        ['例如，令人', '例如，令人'],
        ['例如，令人惊讶', '例如，令人惊讶'],
      ];
      for (final step in steps) {
        service.emit(step[0], step[1]);
        await tester.pump(const Duration(milliseconds: 30));
      }
      await tester.pump(const Duration(milliseconds: 30));

      // 最新文本必须可见
      expect(find.text('例如，令人惊讶'), findsNWidgets(2));

      // 任何历史片段都不允许还在树上（旧实现里它们会在淡出动画中叠着）
      for (final stale in ['例', '例如', '例如，', '例如，令人']) {
        expect(
          find.text(stale),
          findsNothing,
          reason: '历史片段 "$stale" 仍残留在预览区，会与最新文本叠画',
        );
      }
      // 空态占位也不允许与真实文本同时出现
      expect(find.text('等待语音输入...'), findsNothing);

      // 预览文本本身不能带 ValueKey(内容)：一旦带 key，谁把它塞进
      // AnimatedSwitcher 就会立刻复现叠字。不带 key 的 Text 原地重绘，
      // 结构上不可能留下历史副本。
      final previewTexts = tester.widgetList<Text>(find.text('例如，令人惊讶'));
      expect(previewTexts.length, 2);
      for (final text in previewTexts) {
        expect(
          text.key,
          isNull,
          reason: '预览文本带 key 会被 AnimatedSwitcher 当成新 child，旧副本将叠画',
        );
      }
      // 状态条 / 播放按钮上的 AnimatedSwitcher 属于状态切换用途，
      // 不承载流式文本，允许存在。

      expect(tester.takeException(), isNull);
      service.dispose();
    });
  });
}
