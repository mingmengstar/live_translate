/// Sherpa-ONNX **离线** ASR 的 isolate worker
///
/// 覆盖 SenseVoice / Whisper / Paraformer / WeNet CTC 四个家族
/// （`OfflineRecognizer`，见 `AsrEngineFamily`）。
///
/// ## 为什么必须单独一个 worker，不能复用流式那个
///
/// 流式 worker 走 `OnlineRecognizer`：逐帧 `acceptWaveform` → `decode` →
/// `getResult`，天然是流式的。离线家族**没有流式接口**，`OfflineRecognizer`
/// 只接受「一整段波形」然后一次性解码。所以「实时字幕」必须由本文件
/// 自己造出来，做法是两段式：
///
/// 1. **半句解码（partial）**：语音还在说的时候，每隔 [partialIntervalMs]
///    把当前缓冲整段解一次，拿到「到目前为止听到了什么」，以
///    `isFinal: false` 上报 → 上游照常走流式翻译；
/// 2. **定稿解码（final）**：检测到静音停顿（能量低于阈值持续
///    [silenceMs]）或缓冲超过 [maxSegmentSeconds] 时，整段解一次并
///    `isFinal: true`，然后清空缓冲开始下一句。
///
/// 代价必须说清楚：离线家族**做不到逐帧出字**，首字延迟 =
/// [partialIntervalMs] + 一次解码耗时，比流式 zipformer 慢。这是模型结构
/// 决定的，不是实现缺陷。
///
/// ## 为什么用能量切句而不是把 VAD 模型搬进来
///
/// VAD 模型（Silero / Ten）由主 isolate 的 `AudioCaptureService` 独立持有，
/// 只为「有没有人在说话」的状态指示服务。把同一套 onnx 在 ASR worker 里
/// 再加载一遍要多占几十 MB 且会重复推理。能量检测（RMS）在「切句」这个
/// 场景足够用：它只影响「什么时候把一段音频送去解码」，判错一次只是
/// 早/晚定稿，不会丢字。
///
/// ## 通信协议（与流式 worker 完全一致）
///   主 -> worker:
///     {'type':'init', 'family':String, 'modelType':String,
///      'model':String, 'encoder':String, 'decoder':String,
///      'tokens':String, 'language':String, 'numThreads':int}
///     {'type':'feed',  'pcm':Uint8List}
///     {'type':'flush'}
///     {'type':'reset'}
///     {'type':'dispose'}
///   worker -> 主:
///     {'type':'handshake', 'port':SendPort}
///     {'type':'ready',  'ok':bool, 'note':String}
///     {'type':'result', 'text':String, 'isFinal':bool}
///     {'type':'error',  'message':String}
///     {'type':'consumed', 'bytes':int}
///     {'type':'done'}
library live_translate.core.engine.sherpa_offline_asr_worker;

import 'dart:isolate';
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

/// 16kHz 采样率（全项目约定）
const int kOfflineSampleRate = 16000;

/// 半句解码间隔（毫秒）—— 决定「首字延迟」的下限
const int partialIntervalMs = 900;

/// 静音多久算一句话说完（毫秒）
const int silenceMs = 620;

/// 一段最长多久强制定稿（毫秒）—— 防止一直说不停导致缓冲无限增长
const int maxSegmentMs = 9000;

/// 有效语音至少多长才值得送去解码（毫秒）
const int minSpeechMs = 260;

/// 能量门限：RMS 低于它就当静音（归一化 -1..1 的浮点样本）
///
/// 0.006 ≈ -44dBFS。手机麦克风在安静房间里的底噪通常 -60dBFS 以下，
/// 正常说话 -20dBFS 左右，这个门限能把两者分开，又不会漏掉轻声。
const double silenceRmsThreshold = 0.006;

/// worker 入口（必须标记 vm:entry-point）
@pragma('vm:entry-point')
void sherpaOfflineAsrWorkerEntry(SendPort parent) {
  final receiver = ReceivePort();
  _OfflineSender? sender;

  parent.send({'type': 'handshake', 'port': receiver.sendPort});

  _OfflineAsrState? state;

  receiver.listen((Object? raw) {
    if (raw is! Map) return;
    final msg = raw.cast<String, Object?>();
    final type = msg['type'] as String?;
    sender ??= _OfflineSender(parent);

    switch (type) {
      case 'init':
        // 重入时先彻底释放上一套模型，避免原生内存泄漏
        state?.dispose();
        try {
          state = _OfflineAsrState.create(sender!, msg);
        } catch (e) {
          sender!.send({'type': 'ready', 'ok': false, 'note': '$e'});
          state = null;
        }
        break;

      case 'feed':
        final pcm = msg['pcm'];
        if (pcm is Uint8List && state != null) {
          state!.feed(pcm, sender!);
          sender!.send({'type': 'consumed', 'bytes': pcm.length});
        }
        break;

      case 'flush':
        state?.flush(sender!);
        break;

      // ## v0.28.7：整段一次解码（定稿二遍校正用）
      //
      // 与 `feed` 的区别：`feed` 走「能量切句 + 半句解码」的流式模拟，
      // 一段音频会被切成多条结果。校正器要的是「这一句整段解一次」，
      // 必须绕开切句逻辑，直接拿整段波形跑一次离线解码。
      //
      // 结果带 `id` 原样回传，调用方用它把「这次请求」与「上次请求」
      // 分开（单飞调度下可能有迟到的旧结果）。
      case 'decodeOnce':
        final pcm = msg['pcm'];
        final id = msg['id'];
        if (pcm is Uint8List && state != null) {
          final text = state!.decodeWhole(pcm);
          sender!.send({
            'type': 'decoded',
            'id': id,
            'text': text,
          });
        } else {
          sender!.send({'type': 'decoded', 'id': id, 'text': ''});
        }
        break;

      case 'reset':
        state?.reset();
        break;

      case 'dispose':
        state?.dispose();
        state = null;
        sender!.send({'type': 'done'});
        receiver.close();
        break;

      default:
        break;
    }
  });
}

/// 极薄发送包装，统一吞掉「端口已关闭」这类无害异常
class _OfflineSender {
  final SendPort _port;

  const _OfflineSender(this._port);

  void send(Map<String, Object?> msg) {
    try {
      _port.send(msg);
    } catch (_) {
      // 目标已关闭时忽略
    }
  }
}

/// worker 内部状态：持有离线 recognizer + 当前句的音频缓冲
class _OfflineAsrState {
  final sherpa.OfflineRecognizer _recognizer;

  /// 当前句的 PCM（Float32，归一化 -1..1）
  final List<double> _buffer = <double>[];

  /// 本句已经上报过的中间文本（去重）
  String _lastPartial = '';

  /// 已累积的音频时长（毫秒，按 16kHz 折算）
  double get _bufferedMs => _buffer.length * 1000 / kOfflineSampleRate;

  /// 自适应半句解码间隔
  ///
  /// 每次解码耗时会长。如果一次 partial 解了 800ms，还按 900ms 去解就是
  /// 「解码追着音频跑」，CPU 一直满且结果越来越滞后。所以实测耗时超过
  /// [partialIntervalMs] 的一半时，把间隔拉长到耗时的 2 倍。
  int _partialIntervalMs = partialIntervalMs;

  /// 距离上次 partial 已经累积的音频时长（毫秒）
  double _sincePartialMs = 0;

  /// 连续静音时长（毫秒）
  double _silenceRunMs = 0;

  /// 本句是否已经出现过有效语音
  bool _sawSpeech = false;

  /// 上一次部分解码的耗时（毫秒）
  int _lastDecodeMs = 0;

  _OfflineAsrState._(this._recognizer);

  /// 创建并初始化。失败时抛异常，由调用方转成 `ready:false`。
  static _OfflineAsrState create(_OfflineSender out, Map<String, Object?> msg) {
    final family = (msg['family'] as String?) ?? '';
    final modelType = (msg['modelType'] as String?) ?? '';
    final model = (msg['model'] as String?) ?? '';
    final encoder = (msg['encoder'] as String?) ?? '';
    final decoder = (msg['decoder'] as String?) ?? '';
    final joiner = (msg['joiner'] as String?) ?? '';
    final tokens = (msg['tokens'] as String?) ?? '';
    final language = (msg['language'] as String?) ?? '';
    final numThreads = (msg['numThreads'] as num?)?.toInt() ?? 2;
    // 计算后端：'cpu'（默认）或 'nnapi'（Android NPU）。
    // 注意 NNAPI 对 SenseVoice/Whisper 这类 encoder-decoder 模型支持有限，
    // 失败由宿主侧捕获并自动回退 CPU（见 sherpa_offline_asr.dart）。
    final provider = (msg['provider'] as String?) ?? 'cpu';

    if (tokens.isEmpty) {
      throw StateError('缺少 tokens.txt');
    }
    if (family.isEmpty) {
      throw StateError('缺少 family（无法判断用哪个 recognizer）');
    }

    // FFI 绑定 per-isolate：必须在当前 isolate 内初始化
    sherpa.initBindings();

    // ## 每个家族要填的字段不同 —— 填错不报错，只会「解码出空字符串」
    //
    // sherpa-onnx 的 C 层是靠「哪个子结构非空」来判断模型家族的，
    // 所以必须严格按家族只填对应那一项。全部留空会得到
    // 「Please provide a model」类错误；填错家族则权重结构不匹配，
    // 加载阶段就会抛。
    final sherpa.OfflineModelConfig modelConfig;
    switch (family) {
      case 'senseVoice':
        if (model.isEmpty) throw StateError('SenseVoice 需要 model 路径');
        modelConfig = sherpa.OfflineModelConfig(
          senseVoice: sherpa.OfflineSenseVoiceModelConfig(
            model: model,
            language: language,
            // ITN：把「二零二六年」规整成「2026年」，字幕可读性明显更好
            useInverseTextNormalization: true,
          ),
          tokens: tokens,
          numThreads: numThreads,
          provider: provider,
          debug: false,
          modelType: modelType.isEmpty ? 'sense_voice' : modelType,
        );
        break;

      case 'whisper':
        if (encoder.isEmpty || decoder.isEmpty) {
          throw StateError('Whisper 需要 encoder + decoder 路径');
        }
        modelConfig = sherpa.OfflineModelConfig(
          whisper: sherpa.OfflineWhisperModelConfig(
            encoder: encoder,
            decoder: decoder,
            language: language,
            // 固定 transcribe：translate 会把译文当识别结果吐出来
            task: 'transcribe',
          ),
          tokens: tokens,
          numThreads: numThreads,
          provider: provider,
          debug: false,
          modelType: modelType.isEmpty ? 'whisper' : modelType,
        );
        break;

      case 'paraformer':
        if (model.isEmpty) throw StateError('Paraformer 需要 model 路径');
        modelConfig = sherpa.OfflineModelConfig(
          paraformer: sherpa.OfflineParaformerModelConfig(model: model),
          tokens: tokens,
          numThreads: numThreads,
          provider: provider,
          debug: false,
          modelType: modelType.isEmpty ? 'paraformer' : modelType,
        );
        break;

      case 'wenetCtc':
        if (model.isEmpty) throw StateError('WeNet CTC 需要 model 路径');
        modelConfig = sherpa.OfflineModelConfig(
          wenetCtc: sherpa.OfflineWenetCtcModelConfig(model: model),
          tokens: tokens,
          numThreads: numThreads,
          provider: provider,
          debug: false,
          modelType: modelType.isEmpty ? 'wenet_ctc' : modelType,
        );
        break;

      case 'offlineTransducer':
        // v0.40.0：离线 transducer（日语 ReazonSpeech）四件套
        if (encoder.isEmpty || decoder.isEmpty || joiner.isEmpty) {
          throw StateError('离线 transducer 需要 encoder + decoder + joiner 路径');
        }
        modelConfig = sherpa.OfflineModelConfig(
          transducer: sherpa.OfflineTransducerModelConfig(
            encoder: encoder,
            decoder: decoder,
            joiner: joiner,
          ),
          tokens: tokens,
          numThreads: numThreads,
          provider: provider,
          debug: false,
          // v0.40.5：**不要**给离线 transducer 传 modelType。
          //
          // sherpa-onnx 官方 Dart 示例（zipformer-transducer.dart）对离线
          // transducer 完全不设 modelType，由原生按权重结构自动识别。
          // 之前传 'zipformer2' 会让原生走错分支/校验失败，真机表现是
          // 「下载完日语模型并选中 → 重启 App 打开即闪退」。
          modelType: '',
        );
        break;

      default:
        throw StateError('未知的离线引擎家族: $family');
    }

    final recognizer = sherpa.OfflineRecognizer(
      sherpa.OfflineRecognizerConfig(model: modelConfig),
    );

    out.send({
      'type': 'ready',
      'ok': true,
      'note': 'Sherpa-ONNX 离线识别已加载 '
          '(family=$family, threads=$numThreads, provider=$provider, '
          '半句间隔=${partialIntervalMs}ms)',
    });

    return _OfflineAsrState._(recognizer);
  }

  /// 喂入一块 PCM16 单声道小端字节
  void feed(Uint8List pcm, _OfflineSender out) {
    try {
      if (pcm.isEmpty) return;
      final samples = _pcm16ToFloat32(pcm);
      if (samples.isEmpty) return;

      // 逐帧算能量，边喂边判断「是不是在说话 / 说完了没有」
      final frameSamples = kOfflineSampleRate * 30 ~/ 1000; // 30ms 一帧
      var i = 0;
      while (i < samples.length) {
        final end = (i + frameSamples) < samples.length
            ? i + frameSamples
            : samples.length;
        final rms = _rms(samples, i, end);
        final voiced = rms >= silenceRmsThreshold;

        if (voiced) {
          _sawSpeech = true;
          _silenceRunMs = 0;
        } else if (_sawSpeech) {
          _silenceRunMs += (end - i) * 1000 / kOfflineSampleRate;
        }

        i = end;
      }

      _buffer.addAll(samples);
      _sincePartialMs = _bufferedMs;

      _maybeEmit(out);
    } catch (e) {
      // 单帧失败不应拖垮整条链路：上报后继续
      out.send({'type': 'error', 'message': '离线 ASR feed 失败: $e'});
    }
  }

  /// 判断该出 partial 还是 final，并执行解码
  void _maybeEmit(_OfflineSender out) {
    if (_buffer.isEmpty) return;

    // ---- 1) 定稿：静音够久，或一段太长 ----
    final silenceDone = _sawSpeech && _silenceRunMs >= silenceMs;
    final tooLong = _bufferedMs >= maxSegmentMs;
    if (silenceDone || tooLong) {
      // 太短的一段（咳一声 / 键盘声）直接丢弃，避免凭空造出一句
      if (_bufferedMs < minSpeechMs) {
        _resetBuffer();
        return;
      }
      final text = _decode();
      if (text.isNotEmpty) {
        out.send({'type': 'result', 'text': text, 'isFinal': true});
      }
      _resetBuffer();
      return;
    }

    // ---- 2) 半句：还没说完，但已经够久了 ----
    if (!_sawSpeech) return;
    if (_sincePartialMs < _partialIntervalMs) return;

    final text = _decode();
    _sincePartialMs = 0;

    // 自适应：解码本身比间隔还慢时，把间隔拉到耗时的 2 倍，
    // 否则会「解码追着音频跑」，CPU 满载且结果越来越滞后。
    if (_lastDecodeMs * 2 > _partialIntervalMs) {
      final target = (_lastDecodeMs * 2).clamp(partialIntervalMs, 6000);
      _partialIntervalMs = target;
    }

    if (text.isNotEmpty && text != _lastPartial) {
      _lastPartial = text;
      out.send({'type': 'result', 'text': text, 'isFinal': false});
    }
  }

  /// 整段解码一次（不切句、不改缓冲）—— 定稿二遍校正专用
  ///
  /// 与 [_decode] 的差别：[_decode] 用当前累积的 `_buffer`，
  /// 这里直接吃传进来的整段 PCM，**不碰**流式模拟的任何状态
  /// （缓冲、静音计数、半句间隔），所以不会干扰正在跑的实时字幕。
  ///
  /// 失败返回空串（调用方保留流式原文）。
  String decodeWhole(Uint8List pcm) {
    if (pcm.isEmpty) return '';
    sherpa.OfflineStream? stream;
    try {
      final samples = _pcm16ToFloat32(pcm);
      if (samples.isEmpty) return '';
      stream = _recognizer.createStream();
      stream.acceptWaveform(samples: samples, sampleRate: kOfflineSampleRate);
      _recognizer.decode(stream);
      return _recognizer.getResult(stream).text.trim();
    } catch (e) {
      return '';
    } finally {
      try {
        stream?.free();
      } catch (_) {
        // 忽略
      }
    }
  }

  /// 用当前缓冲跑一次离线解码，返回文本
  String _decode() {
    final sw = Stopwatch()..start();
    sherpa.OfflineStream? stream;
    try {
      if (_buffer.isEmpty) return '';
      final samples = Float32List.fromList(_buffer);

      stream = _recognizer.createStream();
      stream.acceptWaveform(samples: samples, sampleRate: kOfflineSampleRate);
      _recognizer.decode(stream);
      final text = _recognizer.getResult(stream).text.trim();
      _lastDecodeMs = sw.elapsedMilliseconds;
      return text;
    } catch (e) {
      _lastDecodeMs = sw.elapsedMilliseconds;
      return '';
    } finally {
      // 离线 stream 必须显式 free，否则每解一次漏一块原生内存
      try {
        stream?.free();
      } catch (_) {
        // 忽略
      }
    }
  }

  /// 清空当前句的缓冲与状态
  void _resetBuffer() {
    _buffer.clear();
    _lastPartial = '';
    _sincePartialMs = 0;
    _silenceRunMs = 0;
    _sawSpeech = false;
    _partialIntervalMs = partialIntervalMs;
  }

  /// 停止前吐出尾包（用户刚说完就点停止时，最后一句不能丢）
  void flush(_OfflineSender out) {
    try {
      if (_buffer.isEmpty) return;
      if (_bufferedMs < minSpeechMs) {
        _resetBuffer();
        return;
      }
      final text = _decode();
      if (text.isNotEmpty) {
        out.send({'type': 'result', 'text': text, 'isFinal': true});
      }
    } catch (_) {
      // flush 阶段异常不向上抛，避免停止流程卡死
    } finally {
      _resetBuffer();
    }
  }

  void reset() => _resetBuffer();

  void dispose() {
    try {
      _recognizer.free();
    } catch (_) {
      // 忽略
    }
    _buffer.clear();
  }
}

/// 一段样本的 RMS（均方根）能量
double _rms(Float32List samples, int start, int end) {
  if (end <= start) return 0;
  var sum = 0.0;
  for (var i = start; i < end; i++) {
    final v = samples[i];
    sum += v * v;
  }
  return _sqrt(sum / (end - start));
}

/// 开方（避免为了一个 sqrt 引入 dart:math 的整包命名冲突）
double _sqrt(double x) {
  if (x <= 0) return 0;
  var guess = x;
  for (var i = 0; i < 24; i++) {
    guess = 0.5 * (guess + x / guess);
  }
  return guess;
}

/// 16bit 小端 PCM → 归一化 Float32（带正确符号扩展）
///
/// 与 `sherpa_asr_worker.dart` 的同名实现保持一致：
/// `(hi << 8) | lo` 得到的 0~65535 必须做符号扩展，
/// 否则负样本会被当成 32768~65535 的正数，波形整体偏移。
Float32List _pcm16ToFloat32(Uint8List pcm) {
  final n = pcm.length ~/ 2;
  final out = Float32List(n);
  for (var i = 0; i < n; i++) {
    final lo = pcm[i * 2];
    final hi = pcm[i * 2 + 1];
    var sample = (hi << 8) | lo;
    if (sample >= 0x8000) sample -= 0x10000;
    out[i] = sample / 32768.0;
  }
  return out;
}
