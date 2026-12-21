/// 定稿校正用的「最近音频」环形缓冲
///
/// ## 它解决什么问题
///
/// 流式 zipformer 逐帧出字，延迟最低，但整句准确率不如离线模型
/// （真机实测：`秘伝`→`DEN`、`一口食べる`→`気に`、甚至吐出泰文 `ภาษๆ`）。
/// 想要「中间字幕照旧快、定稿那一句更准」，就必须在句子定稿时**再拿
/// 这一句的音频**跑一遍离线模型 —— 而流式引擎只吃音频、不吐音频，
/// 句子定稿时那段 PCM 早已被丢弃。
///
/// 所以这里在 `_onAudioChunk` 的同一处顺手留一份「最近的原始 PCM」。
/// 定稿时刻往回取 `[t - 上限, t]` 一段交给离线模型即可，不需要知道
/// 每句的精确起止点（离线模型自己会做端点/整段解码）。
///
/// ## 为什么是环形缓冲而不是 List
///
/// 音频是 16kHz×16bit = 32KB/s 的持续流，服务跑一小时就是 115MB。
/// 用 `List<int>` 无限追加迟早 OOM。这里固定容量（默认 12 秒 ≈ 384KB），
/// 写满后从头覆盖 —— 内存恒定，且「最近 N 秒」正好是我们要的那段。
///
/// ## 口径说明（不要被名字骗）
///
/// 这个缓冲**不参与流式识别**：它只在 [snapshot] 被调用时被读走一份副本。
/// 流式 ASR 拿到的仍然是 `_onAudioChunk` 的原始块，一个字节都不少。
library live_translate.core.service.asr_audio_ring;

import 'dart:typed_data';

class AsrAudioRing {
  AsrAudioRing({this.capacityBytes = defaultCapacityBytes});

  /// 默认容量：12 秒的 16kHz/16bit 单声道 PCM（32000 B/s）
  ///
  /// 12 秒的依据：流式 zipformer 的 rule3 是 30 秒，但一句话通常在
  /// 2~8 秒；离线校正只解「最后这一句」，取 12 秒足够覆盖，同时把
  /// 单次离线解码的音频长度压在可控范围内（离线模型对长音频会变慢）。
  static const int defaultCapacityBytes = 32000 * 12;

  final int capacityBytes;

  Uint8List _buf = Uint8List(0);

  /// 写指针（下一次写入的位置）
  int _write = 0;

  /// 已写入的总字节数（用于判断是否已经绕回）
  int _total = 0;

  /// 当前有效字节数（最多 capacityBytes）
  int get length => _total < capacityBytes ? _total : capacityBytes;

  bool get isEmpty => length == 0;

  /// 追加一块 PCM（PCM16 单声道 16kHz，小端）
  void add(List<int> pcm) {
    if (pcm.isEmpty) return;
    final data = pcm is Uint8List ? pcm : Uint8List.fromList(pcm);

    // 单块比整个容量还大：只留它的尾部（尾部才是「最近」）
    if (data.length >= capacityBytes) {
      _ensureBuffer();
      _buf.setRange(0, capacityBytes, data, data.length - capacityBytes);
      _write = 0;
      _total += data.length;
      return;
    }

    _ensureBuffer();
    var offset = 0;
    while (offset < data.length) {
      final chunk = data.length - offset;
      final space = capacityBytes - _write;
      final n = chunk < space ? chunk : space;
      _buf.setRange(_write, _write + n, data, offset);
      _write = (_write + n) % capacityBytes;
      offset += n;
    }
    _total += data.length;
  }

  /// 取最近 [lastBytes] 字节的副本（不足则返回全部）
  ///
  /// 返回的总是**时间正序**（最旧 → 最新），并且长度是 2 的倍数
  /// （PCM16 一帧 2 字节，奇数字节会让解码器错位）。
  Uint8List snapshot({int? lastBytes}) {
    final have = length;
    if (have == 0) return Uint8List(0);
    var want = lastBytes == null ? have : lastBytes;
    if (want > have) want = have;
    if (want <= 0) return Uint8List(0);
    // 对齐到 2 字节
    if (want.isOdd) want -= 1;
    if (want <= 0) return Uint8List(0);

    final out = Uint8List(want);
    // 环形缓冲里「最新」在 _write 之前
    var start = (_write - want) % capacityBytes;
    if (start < 0) start += capacityBytes;
    final first = capacityBytes - start;
    if (want <= first) {
      out.setRange(0, want, _buf, start);
    } else {
      out.setRange(0, first, _buf, start);
      out.setRange(first, want, _buf, 0);
    }
    return out;
  }

  /// 已写入的总字节数（只增不减；用于给「这一句从哪儿开始」打标记）
  int get totalWritten => _total;

  /// 取「自 [fromTotal] 起写入的全部字节」的副本
  ///
  /// 用于「从这句开始到现在的音频」：调用方在句子起点记一次
  /// [totalWritten]，定稿时拿这个值来取区间。区间超出容量时自动截断
  /// 到当前有效范围（环形缓冲只保留最近 capacityBytes）。
  Uint8List snapshotSince(int fromTotal) {
    if (_total <= fromTotal) return Uint8List(0);
    var want = _total - fromTotal;
    if (want > capacityBytes) want = capacityBytes;
    return snapshot(lastBytes: want);
  }

  void clear() {
    _write = 0;
    _total = 0;
  }

  void _ensureBuffer() {
    if (_buf.length != capacityBytes) {
      _buf = Uint8List(capacityBytes);
    }
  }
}
