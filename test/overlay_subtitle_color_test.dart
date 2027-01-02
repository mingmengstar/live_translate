/// 字幕「第一行卡住 + 文字颜色/阴影」回归测试（v0.23.0）
///
/// ## 锁的是什么
///
/// 真机反馈（长对话压测）：
/// 「前面几段都挺不错，但连续长对话后，字幕第一行卡在那一句不动，
///   只有第二行在流式更新」。
///
/// 三条独立根因，任何一条回退都会重现：
/// 1. 悬浮窗 `_kMaxCards = 12` 堆叠 + 窗口高度硬顶 ⇒ 最新卡片被裁到视口外；
/// 2. 悬浮窗句子归属要求 `isFinal` 才开新卡 ⇒ 新句的部分结果被写进上一张
///    已定稿卡片，而 `translated.isEmpty ? card.translatedText : translated`
///    把上一句译文原样留住 ⇒ 那一行永远不动；
/// 3. 主侧推理结束后 `_pairSourceText = text` 无条件写回**发起推理时**的旧原文
///    ⇒ 原文基准倒退，之后每次推送都带旧原文。
///
/// 另外锁住文字颜色 / 阴影这两个新设置项的协议解析与默认值。
library;

import 'dart:io';
import 'dart:ui' show Color;

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translate/core/overlay/overlay_protocol.dart';
import 'package:live_translate/core/overlay/overlay_settings.dart';

/// 去掉 Dart 行注释与块注释，只看真正生效的代码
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
  group('长对话字幕不得卡住（v0.23.0）', () {
    late String overlaySrc;
    late String serviceSrc;

    setUpAll(() {
      overlaySrc = stripDartComments(
        File('lib/ui/overlay_screen.dart').readAsStringSync(),
      );
      serviceSrc = stripDartComments(
        File('lib/core/service/translation_service.dart').readAsStringSync(),
      );
    });

    test('卡片上限必须是 1（只显示当前一句，新句直接替换）', () {
      expect(
        overlaySrc.contains('static const int _kMaxCards = 1;'),
        true,
        reason: '只保留当前一句，新句直接替换旧句，不累积旧卡片；'
            '避免旧句卡在上面不动。',
      );
      expect(
        RegExp(r'_kMaxCards\s*=\s*12').hasMatch(overlaySrc),
        false,
        reason: '禁止回退到 12 张卡片',
      );
    });

    test('窗口高度上限必须与 overlay_controller 的 620 对齐', () {
      expect(
        overlaySrc.contains('_maxWindowHeightDp = 620.0'),
        true,
        reason: '两侧上限不一致会导致「初始窗口」与「收敛目标」拉扯。',
      );
      expect(
        overlaySrc.contains('_maxWindowHeightDp = 800.0'),
        false,
        reason: '禁止再写 800',
      );
    });

    test('上一张已定稿 + 非续写 ⇒ 部分结果也必须开新卡', () {
      final start = overlaySrc.indexOf('void _applyPendingToCards(');
      expect(start, greaterThan(-1));
      final body = overlaySrc.substring(start, start + 3500);

      expect(
        body.contains('if (!isNewSentence && lastCard.isFinal && !isContinuation)'),
        true,
        reason: '新句的部分结果（isFinal=false）先到时必须开新卡。'
            '否则它会被写进上一张已定稿卡片，'
            '`translated.isEmpty ? card.translatedText : translated` '
            '会把上一句译文留住 ⇒ 那一行永远不动。',
      );
    });

    test('主侧不得把原文基准写回「发起推理时」的旧原文', () {
      expect(
        serviceSrc.contains('if (isFinal || _pairSourceText.isEmpty || _pairSourceText == text)'),
        true,
        reason: '`text` 是发起推理时的原文快照，推理期间 ASR 已经往前跑了。'
            '无条件写回等于把原文基准倒退 ⇒ 第一行卡在旧句。',
      );
      // 只在 `_translateCurrentSentence` 这段里查：`_onASRResult` 里那处
      // `_pairBindSession(); _pairSourceText = text;` 是合法的原文链赋值。
      final fnStart = serviceSrc.indexOf('Future<void> _translateCurrentSentence(');
      expect(fnStart, greaterThan(-1), reason: '找不到 _translateCurrentSentence');
      final fnBody = serviceSrc.substring(
        fnStart,
        (fnStart + 20000).clamp(fnStart, serviceSrc.length),
      );
      expect(
        RegExp(r'_pairBindSession\(\);\s*\n\s*_pairSourceText\s*=\s*text;')
            .hasMatch(fnBody),
        false,
        reason: '紧跟在 _pairBindSession() 之后无条件写回 = 旧 bug 形态（v0.23.0 已修）。',
      );
      final guardIdx = fnBody.indexOf(
        'if (isFinal || _pairSourceText.isEmpty || _pairSourceText == text)',
      );
      expect(guardIdx, greaterThan(-1));
      final guarded = fnBody.substring(guardIdx, guardIdx + 120);
      expect(
        guarded.contains('_pairSourceText = text;'),
        true,
        reason: '条件保护块里必须真的执行写回，否则译文会配到错误的原文上。',
      );
    });
  });

  group('字幕文字颜色（v0.23.0）', () {
    test('默认跟随背景预设（旧行为不变）', () {
      expect(const OverlaySettings().textColor, SubtitleTextColor.auto);
      expect(SubtitleTextColor.auto.color, isNull);
    });

    test('每个预设都有稳定 wire，且纯黑存在（白底直播用）', () {
      for (final c in SubtitleTextColor.values) {
        expect(c.wire, isNotEmpty);
        expect(SubtitleTextColor.fromWire(c.wire), c);
      }
      expect(SubtitleTextColor.black.color, const Color(0xFF000000));
    });

    test('未知 wire 退回 auto，不抛异常', () {
      expect(SubtitleTextColor.fromWire('nope'), SubtitleTextColor.auto);
      expect(SubtitleTextColor.fromWire(null), SubtitleTextColor.auto);
    });

    test('循环切换能绕回第一档', () {
      var c = SubtitleTextColor.auto;
      final seen = <SubtitleTextColor>{c};
      for (var i = 0; i < SubtitleTextColor.values.length; i++) {
        c = c.next;
        seen.add(c);
      }
      expect(seen.length, SubtitleTextColor.values.length);
      expect(c, SubtitleTextColor.auto);
    });

    test('toMap → fromMap 往返保留 textColor 与 textShadow', () {
      const original = OverlaySettings(
        textColor: SubtitleTextColor.black,
        textShadow: false,
      );
      final round = OverlaySettings.fromMap(original.toMap());
      expect(round.textColor, SubtitleTextColor.black);
      expect(round.textShadow, false);
      expect(round, original);
    });

    test('老版本载荷缺字段时按「跟随背景 + 开阴影」处理', () {
      final s = OverlaySettings.fromMap(<Object?, Object?>{'fontSize': 16});
      expect(s.textColor, SubtitleTextColor.auto);
      expect(s.textShadow, true);
    });

    test('阴影可以在悬浮窗里按设置关闭', () {
      final src = stripDartComments(
        File('lib/ui/overlay_screen.dart').readAsStringSync(),
      );
      expect(
        src.contains('_settings.textShadow'),
        true,
        reason: '阴影必须受设置控制，不能硬编码常开',
      );
      expect(
        src.contains('_settings.textColor.color ?? bg.foreground'),
        true,
        reason: '文字颜色优先用用户选的，auto 才回退背景前景色',
      );
    });

    test('协议里必须有 cycleTextColor / toggleTextShadow 两条命令', () {
      expect(
        overlayCommandFromWire('cycleTextColor'),
        OverlayCommand.cycleTextColor,
      );
      expect(
        overlayCommandFromWire('toggleTextShadow'),
        OverlayCommand.toggleTextShadow,
      );
    });
  });

  group('字幕逐字输出 + 隐藏待播队列（v0.40.6）', () {
    late String overlaySrc;

    setUpAll(() {
      overlaySrc = stripDartComments(
        File('lib/ui/overlay_screen.dart').readAsStringSync(),
      );
    });

    test('定稿不得瞬间全量揭示（必须逐字走完）', () {
      // 旧实现在 isFinal 时直接把已揭示字数设成全文长度 → 整句瞬间蹦出。
      expect(
        RegExp(r'if \(isFinal\) \{\s*_sourceRevealedRunes = srcRunes;')
            .hasMatch(overlaySrc),
        false,
        reason: '定稿瞬间全亮会让字幕「一下蹦出一堆」',
      );
      expect(
        overlaySrc.contains('_kRevealFinalStep'),
        true,
        reason: '定稿必须按固定步长逐字揭示',
      );
      expect(
        overlaySrc.contains('_kRevealFinalTick'),
        true,
        reason: '定稿必须按固定节奏（45ms/字）推进',
      );
    });

    test('必须存在隐藏待播队列，新句不得直接顶掉当前字幕', () {
      expect(overlaySrc.contains('_pendingQueue'), true);
      expect(overlaySrc.contains('_pumpPendingQueue'), true);
      expect(
        overlaySrc.contains('_kMaxPendingQueue'),
        true,
        reason: '待播队列必须有上限，避免无限堆积',
      );
    });

    test('还有待播字幕或正在逐字输出时，不得自动隐藏', () {
      expect(
        overlaySrc.contains('if (_pendingQueue.isNotEmpty) return;'),
        true,
        reason: '队列非空时不能启动自动隐藏倒计时',
      );
      expect(
        overlaySrc.contains('if (_cards.isNotEmpty && !_currentRevealDone)'),
        true,
        reason: '逐字输出未完成时不能自动隐藏',
      );
    });
  });
}
