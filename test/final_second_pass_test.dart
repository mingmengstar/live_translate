/// 定稿噪声门槛 + 定稿二遍校正 回归测试（v0.28.7）
///
/// ## 这个测试在锁什么
///
/// 真机截图（v0.28.5）暴露两个 ASR 侧问题：
///
/// 1. **1~2 字符噪声定稿 / 非三语种幻觉**：端点检测把咳嗽 / 键盘声切成独立句子，
///    模型吐出 `うっ` → 「说。」、`ภาษๆ` → 「帕拉纳语。」，屏幕上多一条垃圾字幕，
///    还白烧一次 MT prefill；
/// 2. **流式 zipformer 整句准确率不足**：`秘伝`→`DEN`、`一口食べる`→`気に`。
///
/// 修法是两条独立的闸门：
/// - 定稿噪声门槛（v0.28.8：只保留「必须含中/英/日字符」，短句不再丢）；
/// - 定稿二遍校正（离线 SenseVoice 整段重解，结果不同才原地替换并重译）。
///
/// 二遍校正的**时序红线**是「不能让用户干等」：定稿到达时必须**先**用流式
/// 原文立刻走完定稿（零延迟），**再**异步发起离线校正。所以断言
/// `_handleFinalWithSecondPass` 里 `_applyFinalText(streamedText)` 必须先于
/// `_secondPass.correct(pcm)`。
///
/// 另外锁住两条收尾：噪声句被丢弃时必须把本句状态收干净
/// （`_discardNoiseSentence`），以及校正重译必须带 `fromCorrection: true`
/// （否则同一句会往 `_recentSources` 里塞两份）。
///
/// 与 `translation_chain_sync_test.dart` 一样，这里同时用**源码级断言**
/// （真实模型跑不起来）和**纯状态行为断言**（门槛的字符判定）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translate/core/service/asr_audio_ring.dart';
import 'package:live_translate/core/service/translation_service.dart';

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

/// 取某个方法的函数体（按大括号配对，注释已在上层剥掉）
///
/// 注意：签名里可能有命名参数的花括号（`void f(String a, {bool b = false}) {`），
/// 所以必须先跳过参数列表的括号，再找函数体的 `{`。
String _methodBody(String src, String signature) {
  final start = src.indexOf(signature);
  if (start < 0) return '';
  // 先找参数列表的右括号
  var i = src.indexOf('(', start);
  if (i < 0) return '';
  var paren = 0;
  for (; i < src.length; i++) {
    if (src[i] == '(') paren++;
    if (src[i] == ')') {
      paren--;
      if (paren == 0) break;
    }
  }
  // 参数列表之后（可能有 async）第一个 `{` 才是函数体
  final bodyStart = src.indexOf('{', i);
  if (bodyStart < 0) return '';
  var depth = 0;
  for (var j = bodyStart; j < src.length; j++) {
    if (src[j] == '{') depth++;
    if (src[j] == '}') {
      depth--;
      if (depth == 0) return src.substring(bodyStart, j + 1);
    }
  }
  return src.substring(bodyStart);
}

void main() {
  late String service;
  late String secondPass;

  setUpAll(() {
    service = _stripDartComments(
      File('lib/core/service/translation_service.dart').readAsStringSync(),
    );
    secondPass = _stripDartComments(
      File('lib/core/service/asr_second_pass.dart').readAsStringSync(),
    );
  });

  group('定稿噪声门槛（v0.28.8：短句不再丢）', () {
    test('长度门槛已撤销，只保留「是否含中/英/日字符」判据', () {
      // v0.28.8：用户要求「哪怕最后一个字组不成词，也要翻出来」——
      // 1~2 字符的定稿是真实语音，不能再按长度丢。
      expect(
        RegExp(r'static const int _minFinalChars').hasMatch(service),
        false,
        reason: '长度门槛必须撤销（短句必须翻出来）',
      );
      expect(
        service.contains('bool _isUnsupportedFinal(String text)'),
        true,
        reason: '必须有「不含中/英/日字符才丢弃」的判据',
      );
      expect(
        service.contains('bool _hasSupportedScript(String text)'),
        true,
        reason: '必须有「是否含中/英/日字符」的判定',
      );
    });

    test('门槛只在 isFinal 上生效，且必须在原文上屏之前返回', () {
      // 必须在 `_pairSourceText = text` / `_scheduleDebouncedUpdate` 之前
      // 返回，否则垃圾原文照样上屏。
      final idx = service.indexOf('if (result.isFinal && _isUnsupportedFinal(text))');
      expect(idx, greaterThan(0), reason: '找不到定稿门槛的早退分支');
      final after = service.substring(idx);
      final branchEnd = after.indexOf('_discardNoiseSentence();');
      expect(branchEnd, greaterThan(0), reason: '门槛分支必须收尾丢弃噪声句');
      final branch = after.substring(0, branchEnd);
      expect(
        branch.contains('_pairSourceText = text'),
        false,
        reason: '门槛分支必须在原文上屏（_pairSourceText）之前返回',
      );
      expect(
        branch.contains('_scheduleDebouncedUpdate'),
        false,
        reason: '门槛分支必须在推送悬浮窗之前返回',
      );
      expect(
        branch.contains('_enqueueTranslation'),
        false,
        reason: '门槛分支不能入队翻译（白烧一次 prefill）',
      );
    });

    test('丢弃噪声句必须把本句状态收干净（否则下一句被带偏）', () {
      final body = _methodBody(service, 'void _discardNoiseSentence() {');
      expect(body, isNotEmpty, reason: '找不到 _discardNoiseSentence');
      for (final line in [
        '_secondPassStartBytes = -1;',
        '_sentenceTranslation = \'\';',
        '_displayedTranslation = \'\';',
        '_pairTranslatedText = \'\';',
        '_mtRunId += 1;',
        '_queuedHasWork = false;',
        '_queuedFromCorrection = false;',
      ]) {
        expect(
          body.contains(line),
          true,
          reason: '_discardNoiseSentence 缺 `$line` —— 噪声句的痕迹会带到下一句',
        );
      }
      // 噪声句从没进过前文上下文，不能顺手把它加进去
      expect(
        body.contains('_recentSources'),
        false,
        reason: '丢弃噪声句不该动 _recentSources',
      );
    });

    test('非三语种文字才判为噪声；1~2 字符短句必须放行（v0.28.8）', () {
      // 纯状态口径复算（与源码里的判据同一条公式）
      bool hasSupported(String text) {
        for (final rune in text.runes) {
          if (rune >= 0x30 && rune <= 0x39) return true;
          if (rune >= 0x41 && rune <= 0x5A) return true;
          if (rune >= 0x61 && rune <= 0x7A) return true;
          if (rune >= 0x3040 && rune <= 0x30FF) return true;
          if (rune >= 0x4E00 && rune <= 0x9FFF) return true;
          if (rune >= 0xFF10 && rune <= 0xFF19) return true;
          if (rune >= 0xFF21 && rune <= 0xFF3A) return true;
          if (rune >= 0xFF41 && rune <= 0xFF5A) return true;
        }
        return false;
      }

      bool drop(String text) {
        final visible = text.replaceAll(RegExp(r'\s+'), '');
        if (visible.isEmpty) return true;
        if (!hasSupported(visible)) return true;
        return false;
      }

      expect(drop('ภาษๆ'), true, reason: '真机噪声「ภาษๆ」（泰文）必须被丢');
      expect(drop('  '), true, reason: '空白定稿必须被丢');
      expect(drop('Текст'), true, reason: '俄文等非产品语种全是幻觉，必须丢');
      expect(drop('うっ'), false, reason: '2 字符日文短句必须放行（v0.28.8）');
      expect(drop('好'), false, reason: '单字中文必须放行');
      expect(drop('ok'), false, reason: '2 字符英文短句必须放行');
      expect(drop('好嘞'), false, reason: '2 字符中文短句必须放行');
      expect(drop('秘伝の発酵豆腐'), false, reason: '正常句子必须放行');
      expect(drop('Hello there'), false, reason: '正常英文句子必须放行');
      expect(drop('这是一句中文'), false, reason: '正常中文句子必须放行');
    });

    test('短句定稿不再被丢弃（行为断言，v0.28.8）', () {
      final service = TranslationService();
      service.debugSeedSubtitle(
        sourceText: 'うっ',
        translatedText: '说。',
        isFinal: false,
      );
      expect(service.subtitleBuffer.length, 1);

      service.debugFeedAsr(text: 'うっ', isFinal: true);

      expect(
        service.subtitleBuffer.isEmpty,
        false,
        reason: '短句是真实语音，必须保留（v0.28.8 撤销长度门槛）',
      );
      expect(
        service.subtitleBuffer.first.sourceText,
        'うっ',
        reason: '短句原文必须保留',
      );
      service.dispose();
    });

    test('非三语种幻觉定稿：已上屏的未定稿条目也要被摘掉（行为断言）', () {
      final service = TranslationService();
      service.debugSeedSubtitle(
        sourceText: 'ภาษๆ',
        translatedText: '帕拉纳语。',
        isFinal: false,
      );
      expect(service.subtitleBuffer.length, 1);

      service.debugFeedAsr(text: 'ภาษๆ', isFinal: true);

      expect(
        service.subtitleBuffer.isEmpty,
        true,
        reason: '非三语种幻觉定稿必须把那条未定稿的字幕摘掉',
      );
      expect(
        service.recentSources.isEmpty,
        true,
        reason: '噪声句不该进前文上下文',
      );
      service.dispose();
    });
  });

  group('定稿二遍校正（v0.28.7）', () {
    test('定稿必须先立刻上屏（流式原文），再异步校正 —— 不能让用户干等', () {
      final body = _methodBody(service, 'void _handleFinalWithSecondPass(String streamedText) {');
      expect(body, isNotEmpty, reason: '找不到 _handleFinalWithSecondPass');
      final applyIdx = body.indexOf('_applyFinalText(streamedText);');
      final correctIdx = body.indexOf('_secondPass.correct(pcm)');
      expect(applyIdx, greaterThan(0), reason: '必须先走一次流式原文定稿');
      expect(correctIdx, greaterThan(0), reason: '必须发起离线校正');
      expect(
        applyIdx < correctIdx,
        true,
        reason: '_applyFinalText 必须先于 _secondPass.correct —— 否则定稿要等离线解码',
      );
      // 校正结果必须异步（unawaited），不能阻塞定稿
      expect(
        body.contains('unawaited('),
        true,
        reason: '校正必须异步发起（unawaited），不能阻塞定稿链路',
      );
    });

    test('校正结果只在「那一条还挂在缓冲顶部」时才替换', () {
      final body = _methodBody(service, 'void _applyCorrectedFinal(String streamedText, String corrected) {');
      expect(body, isNotEmpty, reason: '找不到 _applyCorrectedFinal');
      expect(
        body.contains('if (!top.isFinal || top.sourceText != streamedText)'),
        true,
        reason: '校正结果回来时用户可能已经说了下一句，必须核对顶部条目才替换',
      );
      expect(
        body.contains('_pendingCorrection = corrected;'),
        true,
        reason: '顶部条目还没定稿时要暂存，不能直接丢',
      );
      expect(
        body.contains('_isUnsupportedFinal(corrected)'),
        true,
        reason: '离线模型也可能吐非三语种幻觉，校正结果同样要过门槛',
      );
    });

    test('校正重译必须带 fromCorrection: true（同一句不能进两次上下文）', () {
      final body = _methodBody(service, 'void _applyCorrectedFinal(String streamedText, String corrected) {');
      expect(
        body.contains('_enqueueTranslation(isFinal: true, fromCorrection: true)'),
        true,
        reason: '校正重译必须带 fromCorrection: true —— 否则 _recentSources 里会有两份同样的句子',
      );
      // 队列必须把这个标记透传到 _commitSentence
      expect(
        service.contains('final fromCorrection = _queuedFromCorrection;'),
        true,
        reason: '排队标记必须从 _queuedFromCorrection 取出',
      );
      expect(
        service.contains('_commitSentence(text, translated, fromCorrection: fromCorrection)'),
        true,
        reason: 'fromCorrection 必须透传到 _commitSentence',
      );
      // 清状态时也要复位，否则下一轮第一句会被当成校正重译
      final reset = _methodBody(service, 'void _resetStreamingState() {');
      expect(
        reset.contains('_queuedFromCorrection = false;'),
        true,
        reason: '_resetStreamingState 必须清 _queuedFromCorrection',
      );
    });

    test('校正结果先于定稿翻译回来时必须暂存、落盘后补发（否则校正永远不生效）', () {
      // 时序：离线解码 300~800ms < 定稿翻译 1~2s → 校正通常先回来。
      // 那一刻顶部条目 isFinal 还是 false，直接 return 就把校正丢了。
      expect(
        service.contains('String? _pendingCorrection;'),
        true,
        reason: '必须有校正暂存槽位',
      );
      final applyBody = _methodBody(
        service,
        'void _applyCorrectedFinal(String streamedText, String corrected) {',
      );
      expect(
        applyBody.contains('_pendingCorrection = corrected;'),
        true,
        reason: '定稿还没落盘时必须暂存校正结果，不能直接丢弃',
      );
      // _commitSentence 落盘后要补发
      final commitBody = _methodBody(service, 'void _commitSentence(');
      expect(
        commitBody.contains('_pendingCorrection'),
        true,
        reason: '_commitSentence 落盘后必须补发暂存的校正结果',
      );
      expect(
        commitBody.contains('_applyCorrectedFinal(source, pendingCorrected)'),
        true,
        reason: '落盘后必须调用 _applyCorrectedFinal 补发',
      );
      // 重置 / 丢弃噪声句时也要清
      final resetBody = _methodBody(service, 'void _resetStreamingState() {');
      expect(
        resetBody.contains('_pendingCorrection = null;'),
        true,
        reason: '_resetStreamingState 必须清暂存的校正结果',
      );
      final discardBody = _methodBody(service, 'void _discardNoiseSentence() {');
      expect(
        discardBody.contains('_pendingCorrection = null;'),
        true,
        reason: '_discardNoiseSentence 必须清暂存的校正结果',
      );
    });

    test('校正重译必须让悬浮窗「原地覆盖最后一张」（否则会多出一条错句）', () {
      // 校正后的原文与流式原文公共前缀可能为 0（`DEN…` → `秘伝…`），
      // overlay 的续写判定会当成新句子 → 追加一张卡片，屏幕上同时留两张。
      expect(
        service.contains('replaceLast: true'),
        true,
        reason: '校正重译必须带 replaceLast: true',
      );
      expect(
        service.contains('OverlaySubtitleField.replaceLast'),
        true,
        reason: '协议里必须有 replaceLast 字段名（两边共用一个常量）',
      );
      final protocol = _stripDartComments(
        File('lib/core/overlay/overlay_protocol.dart').readAsStringSync(),
      );
      expect(
        protocol.contains("static const String replaceLast = 'replaceLast';"),
        true,
        reason: '协议必须定义 replaceLast 字段',
      );
      final overlay = _stripDartComments(
        File('lib/ui/overlay_screen.dart').readAsStringSync(),
      );
      expect(
        overlay.contains('data[OverlaySubtitleField.replaceLast]'),
        true,
        reason: 'overlay 必须读取 replaceLast 标记',
      );
      expect(
        overlay.contains('else if (replaceLast)'),
        true,
        reason: 'overlay 必须在续写判定之前先判 replaceLast（无条件覆盖最后一张）',
      );
      // 推送标记是一次性的，读完必须复位
      expect(
        service.contains('_pendingReplaceLast = false;'),
        true,
        reason: 'replaceLast 是一次性标记，推完必须复位',
      );
    });

    test('校正器的超时与音频上限必须钉死（不能无限等）', () {
      expect(
        RegExp(r'static const int correctTimeoutMs = 3000;').hasMatch(secondPass),
        true,
        reason: '单次校正最长等 3s（超时就用流式原文收尾）',
      );
      expect(
        RegExp(r'static const int maxAudioMs = 10000;').hasMatch(secondPass),
        true,
        reason: '校正音频上限 10s（再长会拖慢离线解码）',
      );
    });

    test('校正走 decodeOnce 整段解码，不走离线引擎的切句状态机', () {
      expect(
        secondPass.contains('engine.decodeOnce('),
        true,
        reason: '校正必须走 decodeOnce 整段解码（不碰流式/切句状态）',
      );
    });

    test('二遍校正默认关（多加载一个离线模型，必须用户显式开）', () {
      expect(
        RegExp(r'bool _secondPassEnabled = false;').hasMatch(service),
        true,
        reason: '二遍校正必须默认关，不能偷偷多占 229MB 内存',
      );
    });

    test('音频缓冲必须只在启用时写入（省 memcpy）', () {
      expect(
        service.contains('if (_secondPassEnabled) _audioRing.add(audioData);'),
        true,
        reason: '未启用校正时不该往环形缓冲写音频',
      );
    });
  });

  group('音频环形缓冲（AsrAudioRing）', () {
    test('写入后能取回时间正序的同一段字节', () {
      final ring = AsrAudioRing(capacityBytes: 64);
      ring.add(Uint8List.fromList(List.generate(32, (i) => i)));
      ring.add(Uint8List.fromList(List.generate(32, (i) => 32 + i)));
      final all = ring.snapshot();
      expect(all.length, 64);
      expect(all.first, 0);
      expect(all.last, 63);
      expect(ring.totalWritten, 64);
    });

    test('写满绕回后只保留最近 capacityBytes 字节', () {
      final ring = AsrAudioRing(capacityBytes: 16);
      ring.add(Uint8List.fromList(List.generate(24, (i) => i)));
      final all = ring.snapshot();
      expect(all.length, 16);
      expect(all.first, 8, reason: '环形缓冲只留最近 16 字节');
      expect(all.last, 23);
      expect(ring.totalWritten, 24);
    });

    test('snapshotSince 按句起点取区间，超容量自动截断', () {
      final ring = AsrAudioRing(capacityBytes: 16);
      ring.add(Uint8List.fromList(List.generate(10, (i) => i)));
      final from0 = ring.snapshotSince(0);
      expect(from0.length, 10);
      ring.add(Uint8List.fromList(List.generate(20, (i) => 100 + i)));
      final since0 = ring.snapshotSince(0);
      expect(since0.length, 16, reason: '超出容量只保留最近 16 字节');
      expect(since0.last, 119);
    });

    test('snapshot 长度对齐到 2 字节（PCM16 一帧两字节）', () {
      final ring = AsrAudioRing(capacityBytes: 64);
      ring.add(Uint8List.fromList(List.generate(21, (i) => i)));
      final snap = ring.snapshot();
      expect(snap.length.isEven, true, reason: '奇数字节会让解码器错位');
      expect(snap.length, 20);
    });

    test('clear 之后状态归零', () {
      final ring = AsrAudioRing(capacityBytes: 32);
      ring.add(Uint8List.fromList(List.generate(16, (i) => i)));
      ring.clear();
      expect(ring.isEmpty, true);
      expect(ring.totalWritten, 0);
      expect(ring.snapshot().isEmpty, true);
    });
  });
}
