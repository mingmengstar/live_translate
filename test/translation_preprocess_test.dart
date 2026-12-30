/// 翻译前处理 + 验收埋点 单元测试（v0.40.0）
///
/// 锁三件事：
/// 1. ITN（汉字数字 → 阿拉伯数字）只改该改的，不能误伤「一緒」「一度」；
/// 2. 残句判定（以助词/逗号/て形结尾）与合并；
/// 3. 验收埋点的统计口径（完整句比例 / 草稿替换成功率 / 端到端中位数）。
library live_translate.test.translation_preprocess_test;

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translate/core/service/translation_perf_stats.dart';
import 'package:live_translate/core/service/translation_preprocess.dart';

void main() {
  group('ITN（汉字数字 → 阿拉伯数字）', () {
    test('位权写法：千九百四十年 → 1940年', () {
      expect(applyItnBeforeTranslate('千九百四十年', sourceLang: 'ja'), '1940年');
    });

    test('位权写法：三百二十 → 320', () {
      expect(applyItnBeforeTranslate('三百二十円', sourceLang: 'ja'), '320円');
    });

    test('位权写法：一万 → 10000', () {
      expect(applyItnBeforeTranslate('一万人', sourceLang: 'ja'), '10000人');
    });

    test('连写年份：二〇二六 → 2026', () {
      expect(applyItnBeforeTranslate('二〇二六年', sourceLang: 'ja'), '2026年');
    });

    test('单个数字不动（一緒 / 一度 / 一人）', () {
      expect(applyItnBeforeTranslate('一緒に行く', sourceLang: 'ja'), '一緒に行く');
      expect(applyItnBeforeTranslate('一度見た', sourceLang: 'ja'), '一度見た');
      expect(applyItnBeforeTranslate('一人で', sourceLang: 'ja'), '一人で');
    });

    test('非日语语种原样返回', () {
      expect(applyItnBeforeTranslate('千九百四十年', sourceLang: 'zh'), '千九百四十年');
      expect(applyItnBeforeTranslate('hello', sourceLang: 'en'), 'hello');
    });

    test('空串安全', () {
      expect(applyItnBeforeTranslate('', sourceLang: 'ja'), '');
    });
  });

  group('残句判定', () {
    test('以助词结尾的句子判为不完整', () {
      expect(isLikelyIncompleteJapanese('私は昨日、'), isTrue);
      expect(isLikelyIncompleteJapanese('駅に行って'), isTrue);
      expect(isLikelyIncompleteJapanese('彼はそれを'), isTrue);
    });

    test('完整句（有句末标点）不判为残句', () {
      expect(isLikelyIncompleteJapanese('今日はいい天気です。'), isFalse);
      expect(isLikelyIncompleteJapanese('本当ですか？'), isFalse);
    });

    test('短句（<4 字）不判为残句，避免白等', () {
      expect(isLikelyIncompleteJapanese('はい'), isFalse);
      expect(isLikelyIncompleteJapanese('そう'), isFalse);
    });
  });

  group('片段合并', () {
    test('直接拼接（日语无需空格）', () {
      expect(mergeFragments('私は昨日、', '駅に行きました。'), '私は昨日、駅に行きました。');
    });

    test('空片段安全', () {
      expect(mergeFragments('', 'abc'), 'abc');
      expect(mergeFragments('abc', ''), 'abc');
    });
  });

  group('验收埋点口径', () {
    test('完整句比例', () {
      final p = TranslationPerfStats();
      p.recordSentenceFinalized(complete: true);
      p.recordSentenceFinalized(complete: false);
      p.recordSentenceFinalized(complete: true);
      p.recordSentenceFinalized(complete: true);
      expect(p.completeSentenceRatio, closeTo(0.75, 0.001));
    });

    test('草稿替换成功率', () {
      final p = TranslationPerfStats();
      p.recordRefineStart();
      p.recordRefineStart();
      p.recordRefineStart();
      p.recordRefineReplaced();
      expect(p.refineSuccessRate, closeTo(1 / 3, 0.001));
    });

    test('无样本时为 null（不显示误导性的 0%）', () {
      final p = TranslationPerfStats();
      expect(p.completeSentenceRatio, isNull);
      expect(p.refineSuccessRate, isNull);
      expect(p.e2eMedianMs, isNull);
    });

    test('端到端延迟中位数', () {
      final p = TranslationPerfStats();
      for (final v in [300, 100, 500, 200, 400]) {
        p.recordE2e(v);
      }
      expect(p.e2eMedianMs, 300);
    });

    test('acceptanceSummary 不抛异常', () {
      final p = TranslationPerfStats();
      expect(p.acceptanceSummary, contains('端到端中位数'));
      p.recordSentenceFinalized(complete: true);
      p.recordRefineStart();
      p.recordRefineReplaced();
      p.recordE2e(250);
      expect(p.oneLine, contains('验收'));
    });
  });
}
