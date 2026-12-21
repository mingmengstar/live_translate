/// 中间态抢占（v0.28.5 速度优化）回归测试
///
/// ## 这个测试在锁什么
///
/// 用户反馈「翻译速度还是有点跟不上」。
///
/// 排查后确认：单飞调度（`_drainTranslationQueue`）只允许「**定稿**抢占
/// 中间态」—— 中间态一旦开跑（prefill 300~600ms + decode 到整句 1~2s），
/// 期间新到的 ASR 更新只能排队等它跑完。用户看到的就是「字幕总是落后半句」。
///
/// 修法：**中间态也可以抢占中间态**，但必须同时满足三个条件，缺一就会
/// 退化成「永远在 prefill，一条译文都出不来」：
///
/// 1. 【限频】距上次抢占 ≥ [`_midPreemptMinGapMs`]（700ms）；
/// 2. 【本次推理已跑够久】≥ 700ms（不能刚开跑就被换掉）；
/// 3. 【本次已经吐出过 token】= prefill 已完成（否则白烧一次 prefill）。
///
/// 这三条都是**源码级**断言：没有真实模型，行为测试跑不起来。
/// 项目里其它性能红线（节流 100ms / rule1 1.2s / 上下文句数）也都是这么锁的。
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

  group('中间态可以抢占中间态（修「字幕总是落后半句」）', () {
    test('必须有「非定稿也能抢占」的分支', () {
      expect(
        RegExp(r'\}\s*else\s+if\s*\(\s*!isFinal\s*&&\s*_mtLoopRunning')
            .hasMatch(service),
        true,
        reason: '缺少「中间态抢占中间态」分支；只有定稿能抢占时，'
            '中间态一旦开跑新 ASR 只能排队等它跑完',
      );
    });

    test('抢占必须限频（_midPreemptMinGapMs）', () {
      expect(
        service.contains('_midPreemptMinGapMs'),
        true,
        reason: 'ASR 每 ~300ms 一更，不限频会「刚 prefill 就被 cancel」，'
            '永远出不来译文',
      );
      // 必须同时判「距上次抢占」和「本次已跑多久」两个条件
      expect(
        RegExp(
          r'nowMs - _lastMidPreemptAtMs >= _midPreemptMinGapMs\s*&&\s*'
          r'nowMs - _runningStartedAtMs >= _midPreemptMinGapMs',
        ).hasMatch(service),
        true,
        reason: '抢占判断必须同时看「距上次抢占」与「本次已跑时长」',
      );
    });

    test('只有「已吐出过 token」的推理才可被抢占（不能白烧 prefill）', () {
      expect(
        service.contains('_runningProducedToken'),
        true,
        reason: 'prefill 还没跑完就 cancel，等于每次都在从零重算，'
            '屏幕上一条译文都出不来',
      );
      // 置位必须在「更短即丢弃」之前：被丢弃的 chunk 同样说明 prefill 已完成
      final idxProduced = service.indexOf('_runningProducedToken = true');
      final idxDrop = service.indexOf('if (partial.length < _displayedTranslation.length)');
      expect(idxProduced, greaterThan(0));
      expect(idxDrop, greaterThan(0));
      expect(
        idxProduced < idxDrop,
        true,
        reason: '_runningProducedToken 必须在「更短即丢弃」之前置位 —— '
            '那个判断只是不上屏，模型确实已经吐字了；放后面会导致'
            '「chunk 被丢弃时不置位 → 抢占永远不触发」',
      );
    });

    test('推理开始/结束时必须复位标志（否则下一轮误判为可抢占）', () {
      expect(
        RegExp(r'_runningStartedAtMs\s*=\s*DateTime\.now\(\)\.millisecondsSinceEpoch;\s*'
            r'_runningProducedToken = false;')
            .hasMatch(service),
        true,
        reason: '每轮推理开始时都要复位「已产出」标志',
      );
      expect(
        RegExp(r'_runningStartedAtMs = 0;\s*_runningProducedToken = false;')
            .hasMatch(service),
        true,
        reason: '推理结束时（finally）必须复位，避免下一轮继承旧值',
      );
    });
  });
}
