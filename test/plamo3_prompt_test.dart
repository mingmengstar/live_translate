/// PLaMo 3 Translate 机器格式与提速分支测试（v0.24.0 / v0.25.0）
///
/// 两个硬约束：
/// 1. PFML3 是「结构化文档」不是 chat 模板 —— 不能套 `<｜hy_User｜>`，
///    也不能有换行；input 是 `<|plamo:tag|>input<|plamo:key|>lang<|plamo:val|>…`；
/// 2. 中间态（quickPass）不带 context 块 —— 3 句前文每轮都是跨轮 prefill
///    纯浪费，定稿（isFinal）才带，保住跨句语境。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:live_translate/core/engine/llama_mt.dart';
import 'package:live_translate/core/model/model_catalog.dart'
    show MtPromptStyle;

void main() {
  group('PLaMo 3 PFML3 prompt', () {
    late LlamaMTEngine engine;

    setUp(() {
      engine = LlamaMTEngine()
        ..sourceLanguage = 'ja'
        ..targetLanguage = 'en'
        ..debugSetPromptStyle(MtPromptStyle.plamo3Pfml);
    });

    String render({
      required String text,
      required bool isFinal,
      bool quickPass = false,
      String previousTranslation = '',
      String previousSource = '',
      List<String> recentSources = const [],
    }) {
      return engine.buildPrompt(
        StreamTranslateRequest(
          text: text,
          isFinal: isFinal,
          quickPass: quickPass,
          previousTranslation: previousTranslation,
          previousSource: previousSource,
          recentSources: recentSources,
        ),
      );
    }

    test('dataset 必须是 translation，且不套 hy chat wrapper', () {
      final prompt = render(text: 'こんにちは', isFinal: true);
      expect(prompt.startsWith('<|plamo:tag|>dataset<|plamo:msg|>translation'),
          isTrue);
      expect(prompt, isNot(contains('hy_User')));
      expect(prompt, isNot(contains('\n')), reason: '官方强调 PFML3 不含换行');
    });

    test('语言码 zh → zh-hans（zh 不是合法值）', () {
      engine.targetLanguage = 'zh';
      final prompt = render(text: 'hello', isFinal: true);
      expect(prompt, contains('<|plamo:val|>zh-hans'));
      expect(prompt, isNot(contains('<|plamo:val|>zh<|plamo:msg|>')));
    });

    test('定稿带 context 块，中间态不带（v0.25.0 提速）', () {
      final finalPrompt = render(
        text: '今日は雨です。',
        isFinal: true,
        recentSources: const ['昨日は晴れでした。', '明日は曇りです。'],
      );
      expect(finalPrompt, contains('<|plamo:tag|>context<|plamo:msg|>'));

      final quickPrompt = render(
        text: '今日は雨です。',
        isFinal: false,
        quickPass: true,
        recentSources: const ['昨日は晴れでした。', '明日は曇りです。'],
      );
      expect(
        quickPrompt,
        isNot(contains('<|plamo:tag|>context<|plamo:msg|>')),
        reason: '中间态每轮都带 context 会让 prefill 翻倍，且不到 1 秒就被覆盖',
      );
    });

    test('中间态仍保留上一版原文/译文这一对（前缀复用的唯一途径）', () {
      final prompt = render(
        text: '今日は雨です。',
        isFinal: false,
        quickPass: true,
        previousSource: '今日は',
        previousTranslation: 'Today is',
      );
      expect(prompt, contains('<|plamo:msg|>今日は'));
      expect(prompt, contains('<|plamo:msg|>Today is'));
    });

    test('结尾必须是空的 output 元素（生成起点）', () {
      final prompt = render(text: 'こんにちは', isFinal: true);
      expect(
        prompt.endsWith(
          '<|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>en<|plamo:msg|>',
        ),
        isTrue,
      );
    });
  });
}