/// 翻译前处理：ITN（汉字数字 → 阿拉伯数字）+ 残句合并判定
///
/// ## 为什么需要 ITN
///
/// 日语 ASR（尤其流式 zipformer）常把年份/数量识别成汉字数字：
/// 「千九百四十年」而不是「1940年」。MT 模型看到汉字数字时：
/// - 译文常保留汉字数字（中文读者能看懂但很不自然）；
/// - 更糟的是数字会占掉额外 token，拖慢首字。
///
/// 所以在**送翻译之前**做一次轻量 ITN：把连续的汉字数字串规整成阿拉伯
/// 数字。只处理能确定含义的写法，拿不准就不动（宁可保留原文也不改错）。
///
/// ## 为什么需要残句合并
///
/// 日语一句话常被 VAD 切成两段（换气 / 拖音），第一段往往以助词结尾：
/// 「私は昨日、」「駅に行って」。这种片段单独翻译必然语义残缺、译文
/// 会凭空补全。此时应当等 1~2s，看下一段是否续上，再合并翻译。
///
/// 本文件是**纯 Dart**，不依赖 Flutter / FFI，便于直接单测。
library live_translate.core.service.translation_preprocess;

/// 日语汉字数字 → 阿拉伯数字（送翻译前调用）
///
/// 只处理明确可判定的写法，保守优先：
/// - 位权写法：千九百四十 → 1940、三百二十 → 320、一万 → 10000
/// - 单字连写：二〇二六 → 2026（年份/编号，常见于新闻字幕）
/// - 独立的小数字（一〜十）**不动**：它们在日语里常是量词/惯用
///   （「一つ」「一度」「一緒」），改掉会出错。
///
/// [source] 为 ja 时才处理；其它语种原样返回。
String applyItnBeforeTranslate(String text, {String sourceLang = 'ja'}) {
  if (text.isEmpty) return text;
  if (sourceLang != 'ja') return text;

  var out = text;

  // 1) 位权写法：千/百/十/万/亿 组合，如 千九百四十、三百二十、一万
  //    要求至少含一个位权字，避免误伤「一人」「今日」这类词。
  final kanjiDigits = '〇一二三四五六七八九';
  final kanjiValues = <String, int>{
    '〇': 0, '一': 1, '二': 2, '三': 3, '四': 4,
    '五': 5, '六': 6, '七': 7, '八': 8, '九': 9,
  };

  // 位权字 -> 倍数
  const units = <String, int>{
    '十': 10,
    '百': 100,
    '千': 1000,
    '万': 10000,
    '億': 100000000,
  };

  // 连续汉字数字（含位权字）的匹配
  final pattern = RegExp(
    '[${kanjiDigits}十百千万億]+',
  );

  out = out.replaceAllMapped(pattern, (m) {
    final run = m.group(0)!;
    // 全是数字字（无位权）且长度 >= 2：按位值直接拼（二〇二六 → 2026）
    final hasUnit = run.split('').any(units.containsKey);
    if (!hasUnit) {
      if (run.length < 2) return run; // 单个数字不动（一緒/一度）
      final buf = StringBuffer();
      for (final ch in run.split('')) {
        final v = kanjiValues[ch];
        if (v == null) return run;
        buf.write(v);
      }
      return buf.toString();
    }

    // 位权写法：千九百四十 → 1940
    final value = _parseKanjiNumber(run, kanjiValues, units);
    if (value == null) return run;
    return value.toString();
  });

  return out;
}

/// 解析位权写法，失败返回 null（调用方保留原文）
int? _parseKanjiNumber(
  String run,
  Map<String, int> digits,
  Map<String, int> units,
) {
  // 千/百/十/万/億 里，「万」「億」是分段单位，先粗分两段处理即可
  // （字幕里的数字很少超过亿，保持简单）。
  var total = 0;
  var section = 0;
  var current = 0;
  var hasAny = false;

  for (final ch in run.split('')) {
    final d = digits[ch];
    if (d != null) {
      // 连续两个数字（如「二〇」）不走位权路径，这里视为非法，放弃
      if (current != 0) return null;
      current = d;
      hasAny = true;
      continue;
    }
    final u = units[ch];
    if (u == null) return null;
    hasAny = true;
    if (u >= 10000) {
      section += current;
      if (section == 0) section = 1;
      total += section * u;
      section = 0;
      current = 0;
    } else {
      // 十/百/千：前面没数字时按 1 计（十 → 10、百 → 100）
      final n = current == 0 ? 1 : current;
      section += n * u;
      current = 0;
    }
  }
  if (!hasAny) return null;
  return total + section + current;
}

/// 片段是否「明显不完整」——以助词 / 连接词结尾，需要等下一段合并
///
/// 日语里这些结尾几乎一定还没说完：
/// 助词：は が を に で と も へ の や か ね よ から まで より
/// 连接：て で（て形）、、…（标点）、
///
/// 保守判定：只有末尾是**单字助词**且片段够长（≥ 4 字）时才认为不完整，
/// 避免把「はい。」「そう。」这类完整短句误判成残句而白等 1~2s。
bool isLikelyIncompleteJapanese(String text) {
  final t = text.trim();
  if (t.length < 4) return false;
  // 已经是完整句末（句号/问号/叹号/引号）就不等
  final last = t[t.length - 1];
  if ('。！？!?」』）)'.contains(last)) return false;
  // 末尾是逗号/顿号/省略号：明确没说完
  if ('、，,…'.contains(last)) return true;
  // 单字助词结尾
  const trailingParticles = 'はがをにでともへのやかねよ';
  if (trailingParticles.contains(last)) return true;
  // て形 / で形（「行って」「読んで」）通常接续
  if (last == 'て' || last == 'で') return true;
  return false;
}

/// 合并两段识别文本（残句 + 续句）
///
/// 直接拼接；若前段没有标点、后段以假名开头，中间不插空格
/// （日语不需要词间空格）。
String mergeFragments(String first, String second) {
  final a = first.trimRight();
  final b = second.trimLeft();
  if (a.isEmpty) return b;
  if (b.isEmpty) return a;
  return '$a$b';
}
