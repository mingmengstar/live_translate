/// TranslateGemma / Index-Translate 提示词模板测试（v0.26.0）
///
/// 两套模板都是官方 chat_template，写错不会报错，只会输出原文 / 乱码。
library live_translate.test.gemma_qwen_prompt_test;
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translate/core/engine/llama_mt.dart';
import 'package:live_translate/core/model/model_catalog.dart'
    show ModelCatalog, MtModelVariant, MtPromptStyle;

void main() {
  group('TranslateGemma chat 模板', () {
    late LlamaMTEngine engine;
    setUp(() {
      engine = LlamaMTEngine()
        ..sourceLanguage = 'ja'
        ..targetLanguage = 'zh'
        ..debugSetPromptStyle(MtPromptStyle.gemmaChat);
    });

    test('结构为 <start_of_turn>user ... <start_of_turn>model', () {
      final prompt = engine.buildPrompt(
        const StreamTranslateRequest(text: 'こんにちは', isFinal: true),
      );
      expect(prompt, startsWith('<start_of_turn>user\n'));
      expect(prompt, contains('Japanese (ja) to Chinese (zh-Hans) translator'));
      expect(prompt, endsWith('<start_of_turn>model\n'));
      expect(prompt, contains('こんにちは<end_of_turn>'));
      expect(prompt, isNot(contains('hy_User')));
    });
    test('语言代码：zh → zh-Hans、en / ja 原样', () {
      engine.targetLanguage = 'en';
      engine.sourceLanguage = 'zh';
      final prompt = engine.buildPrompt(
        const StreamTranslateRequest(text: '你好', isFinal: true),
      );
      expect(prompt, contains('Chinese (zh-Hans) to English (en) translator'));
    });
  });

  group('Index-Translate（Qwen3 chat 模板）', () {
    late LlamaMTEngine engine;
    setUp(() {
      engine = LlamaMTEngine()
        ..sourceLanguage = 'ja'
        ..targetLanguage = 'zh'
        ..debugSetPromptStyle(MtPromptStyle.qwenChat);
    });

    test('结构为 <|im_start|>user ... <|im_start|>assistant + 空 think 前缀', () {
      final prompt = engine.buildPrompt(
        const StreamTranslateRequest(text: 'こんにちは', isFinal: true),
      );
      expect(prompt, startsWith('<|im_start|>user\n'));
      expect(prompt, contains('请将以下文本翻译为中文，直接输出翻译结果，不要进行任何解释。'));
      expect(prompt, contains('こんにちは<|im_end|>\n<|im_start|>assistant\n'));
      expect(prompt, endsWith('<think>\n\n</think>\n\n'));
      expect(prompt, isNot(contains('hy_User')));
    });
  });

  group('新模型规格', () {
    test('TranslateGemma 4B 走 gemmaChat，Index 2B 走 qwenChat', () {
      expect(
        ModelCatalog.mtSpec(MtModelVariant.translateGemma4b).promptStyle,
        MtPromptStyle.gemmaChat,
      );
      expect(
        ModelCatalog.mtSpec(MtModelVariant.indexTranslate2b).promptStyle,
        MtPromptStyle.qwenChat,
      );
    });
    test('新模型都是 huggingface resolve/main 直链且带准确体积', () {
      final gemma = ModelCatalog.mtFileFor(MtModelVariant.translateGemma4b);
      final index = ModelCatalog.mtFileFor(MtModelVariant.indexTranslate2b);
      expect(gemma.url, contains('resolve/main/'));
      expect(gemma.sizeBytes, 2489909760);
      expect(index.url, contains('resolve/main/'));
      expect(index.sizeBytes, 1312164352);
    });
  });
}