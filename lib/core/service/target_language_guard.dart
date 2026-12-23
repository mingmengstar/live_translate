/// 译文的「目标语言一致性」校验（v0.28.8）
///
/// ## 它解决什么问题
///
/// 用户真机反馈（原话）：「译文字幕不要出现原文的，就识别语音出来的原文，
/// 也不要出现额外的不知道属于哪里的文字。严格按照目标语言执行。」
///
/// 翻译模型偶发三种越界，三种都不能直接上屏：
///
/// | 现象 | 例子（目标 = 中文） |
/// |---|---|
/// | 原样吐回原文（未翻译） | `こんにちは` |
/// | 原文和译文混排 | `こんにちは 你好` |
/// | 吐出第三种语言 | `안녕하세요`（韩文） |
///
/// 现有链路只在 `translated == text`（整句完全相同）时丢弃，
/// 抓不住后两种。这里做一个**按目标语种**的判据：
///
/// - 目标 `zh`：只接受「汉字 / 中文标点 / 数字 / 拉丁字母（人名、型号等）」
/// - 目标 `ja`：只接受「汉字 / 假名 / 日文标点 / 数字 / 拉丁字母」
/// - 目标 `en`：只接受「拉丁字母 / 数字 / 英文标点」
///
/// 允许拉丁字母是为了不误杀专有名词（`Wi-Fi`、`iPhone`）与数字。
/// 关键判据是「**主体文字必须属于目标语种**」：
///
/// - 目标 `zh` 时出现假名 / 谚文 / 西里尔 → 判为越界；
/// - 目标 `ja` 时出现谚文 / 西里尔 → 判为越界；
/// - 目标 `en` 时出现汉字 / 假名 → 判为越界。
///
/// 注意「目标 `zh` 里出现少量假名」是真正常见的（日文名、外来语），
/// 所以判据是「主体文字」—— 假名占比很高时才算越界，而不是一个假名就丢。
library live_translate.core.service.target_language_guard;

/// 译文越界判定（纯函数，便于单测）
class TargetLanguageGuard {
  TargetLanguageGuard._();

  /// 文本里各类文字的计数
  static _ScriptCounts _count(String text) {
    var han = 0, kana = 0, hangul = 0, latin = 0, cyrillic = 0, digits = 0;
    for (final rune in text.runes) {
      if (rune >= 0x30 && rune <= 0x39) {
        digits++;
      } else if (rune >= 0xFF10 && rune <= 0xFF19) {
        digits++;
      } else if (rune >= 0x41 && rune <= 0x5A) {
        latin++;
      } else if (rune >= 0x61 && rune <= 0x7A) {
        latin++;
      } else if (rune >= 0xFF21 && rune <= 0xFF3A) {
        latin++;
      } else if (rune >= 0xFF41 && rune <= 0xFF5A) {
        latin++;
      } else if (rune >= 0x3040 && rune <= 0x30FF) {
        kana++;
      } else if (rune >= 0x4E00 && rune <= 0x9FFF) {
        han++;
      } else if (rune >= 0xAC00 && rune <= 0xD7AF) {
        hangul++;
      } else if (rune >= 0x1100 && rune <= 0x11FF) {
        hangul++;
      } else if (rune >= 0x0400 && rune <= 0x04FF) {
        cyrillic++;
      }
    }
    return _ScriptCounts(
      han: han,
      kana: kana,
      hangul: hangul,
      latin: latin,
      cyrillic: cyrillic,
      digits: digits,
    );
  }

  /// 译文是否「按目标语言输出」
  ///
  /// 返回 true = 可以上屏；false = 越界，调用方应保留上一版译文。
  ///
  /// [targetLang]：`zh` / `en` / `ja`（其它值一律放行，避免误伤）。
  static bool isTargetLanguage(String text, String targetLang) {
    final visible = text.replaceAll(RegExp(r'\s+'), '');
    if (visible.isEmpty) return true;

    final c = _count(visible);
    final total = c.han + c.kana + c.hangul + c.latin + c.cyrillic + c.digits;
    if (total == 0) return true; // 全是标点 / 符号，无法判断

    switch (targetLang) {
      case 'zh':
        // 中文：主体必须是汉字（或数字/拉丁专名）。
        // 假名 / 谚文 / 西里尔占主体 → 越界（模型吐了别的语言）。
        if (c.kana + c.hangul + c.cyrillic == 0) return true;
        // 允许少量假名（日文专名），但超过 1/3 视为越界
        final foreign = c.kana + c.hangul + c.cyrillic;
        return foreign * 3 <= total;
      case 'ja':
        // 日语：主体必须是汉字 + 假名。谚文 / 西里尔占主体 → 越界。
        if (c.hangul + c.cyrillic == 0) return true;
        final foreign = c.hangul + c.cyrillic;
        return foreign * 3 <= total;
      case 'en':
        // 英语：主体必须是拉丁字母。汉字 / 假名 / 谚文 / 西里尔占主体 → 越界。
        final foreign = c.han + c.kana + c.hangul + c.cyrillic;
        if (foreign == 0) return true;
        return foreign * 3 <= total;
      default:
        return true;
    }
  }

  /// 译文是否是「原文原样吐回」（整句相同，忽略空白）
  static bool isEchoOfSource(String translated, String source) {
    final a = translated.replaceAll(RegExp(r'\s+'), '');
    final b = source.replaceAll(RegExp(r'\s+'), '');
    if (a.isEmpty || b.isEmpty) return false;
    return a == b;
  }
}

class _ScriptCounts {
  const _ScriptCounts({
    required this.han,
    required this.kana,
    required this.hangul,
    required this.latin,
    required this.cyrillic,
    required this.digits,
  });

  final int han;
  final int kana;
  final int hangul;
  final int latin;
  final int cyrillic;
  final int digits;
}
