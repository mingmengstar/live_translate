/// Sherpa-ONNX ASR 的 isolate worker
///
/// 钢印级约束落地：所有推理（含 ONNX 前向）都在本 isolate 执行，
/// 主 isolate 只投递 PCM 字节、接收文本结果，绝不阻塞 UI 线程。
///
/// 为什么必须单独一个文件：
/// `Isolate.spawn` 的入口函数必须是**顶层函数**且不能被 tree-shaking 掉，
/// 所以用 `@pragma('vm:entry-point')` 标记。
///
/// 通信协议（只用原始类型 + TypedData，避免对象图传输开销）：
///   主 -> worker:
///     {'type':'init',  'encoder':String, 'decoder':String,
///      'joiner':String, 'tokens':String, 'numThreads':int}
///     {'type':'feed',  'pcm':Uint8List}
///     {'type':'flush'}           // 结束输入，吐出尾包
///     {'type':'reset'}           // 丢弃当前未完成的句子
///     {'type':'dispose'}
///   worker -> 主:
///     {'type':'handshake', 'port':SendPort}
///     {'type':'ready',  'ok':bool, 'note':String}
///     {'type':'result', 'text':String, 'isFinal':bool}
///     {'type':'error',  'message':String}
///     {'type':'done'}
library live_translate.core.engine.sherpa_asr_worker;

import 'dart:isolate';
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

/// worker 入口（必须标记 vm:entry-point）
@pragma('vm:entry-point')
void sherpaAsrWorkerEntry(SendPort parent) {
  final receiver = ReceivePort();
  _AsrSender? sender;

  // 先把自己的收件口交给 host：host 拿到后才能发 init
  parent.send({'type': 'handshake', 'port': receiver.sendPort});

  _SherpaAsrState? state;

  receiver.listen((Object? raw) {
    if (raw is! Map) return;
    final msg = raw.cast<String, Object?>();
    final type = msg['type'] as String?;
    sender ??= _AsrSender(parent);

    switch (type) {
      case 'init':
        // 重入时先彻底释放上一套模型，避免原生内存泄漏
        state?.dispose();
        try {
          state = _SherpaAsrState.create(sender!, msg);
        } catch (e) {
          sender!.send({'type': 'ready', 'ok': false, 'note': '$e'});
          state = null;
        }
        break;

      case 'feed':
        final pcm = msg['pcm'];
        if (pcm is Uint8List && state != null) {
          state!.feed(pcm, sender!);
          // 回报「这一块已经解码完」：宿主侧用它判断
          // 「停止时队列里还有多少音频没消化」，避免粗暴丢弃积压
          // （v0.9.1，「说了一大段只识别出一句」的直接原因）。
          sender!.send({'type': 'consumed', 'bytes': pcm.length});
        }
        break;

      case 'flush':
        state?.flush(sender!);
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
class _AsrSender {
  final SendPort _port;

  const _AsrSender(this._port);

  void send(Map<String, Object?> msg) {
    try {
      _port.send(msg);
    } catch (_) {
      // 目标已关闭时忽略
    }
  }
}

/// worker 内部状态：持有 recognizer + stream
  ///
  /// ## v0.8.0：stream 可重建（修「停止一次再开始就再也识别不出」）
  ///
  /// 旧实现只有一个 `final` stream，而 `flush()` 会调用
  /// `_stream.inputFinished()`。在 sherpa-onnx 里这个标志是**不可逆**的：
  /// `reset()` 不会清除它，之后所有 `acceptWaveform()` 都会被直接丢弃。
  ///
  /// 结果是：用户点一次「停止」再点「开始」，识别永久失效，只能杀进程。
  /// 现在 `_stream` 改为可变，`flush()` 结束后立刻 free 旧流并重建一条新的。
  class _SherpaAsrState {
    final sherpa.OnlineRecognizer _recognizer;
    sherpa.OnlineStream _stream;

    /// 上一次已经上报过的中间文本，用于去重（sherpa 每帧都会返回同一句）
    String _lastText = '';

    /// 是否已经终结过一个完整句子（供宿主判断是否需要新建字幕条目）
    bool _utteranceClosed = false;

    /// ---- 启动门槛（v0.27.0，修「一开始播放时识别乱、重复、意义不明」）----
    ///
    /// ## 为什么开头几十帧出来的文本不能信
    ///
    /// 流式 zipformer 的 stateful decoder 在**刚建流**的头几十帧里还没攒够
    /// 上下文：此时 encoder 看到的是一小截没有前文的声音，decoder 的初始
    /// 状态也是零。它照样会给出「文本」—— 但那是一个**猜测**，而且会在
    /// 后续每来一帧新音频时被整体改写。
    ///
    /// 旧实现没有这道闸：`_drain()` 里只要 `text != _lastText` 就立刻上报。
    /// 于是开头那一串抖动（「あ」「ああ」「あの」「あの、」…）被逐条当成
    /// 正式结果：翻译服务每一条都入队、都去 prefill，屏幕上就出现
    /// 一串重复、无意义的短句，还把 MT 的 CPU 全占掉。
    ///
    /// 两道闸：
    /// 1. **[warmupFrames] 之内完全不上报**（只解码、不输出）；
    /// 2. 过了 warmup 之后，中间结果还要**连续两次解码完全相同**
    ///    才放行（[stableStrikes]）—— 抖动的文本每次都在变，过不了这道闸。
    ///
    /// 端点定稿（isFinal）不受这两道闸限制：那天是「这句话说完了」的
    /// 权威信号，晚一帧都会丢字。
    int _framesSinceReset = 0;

    /// 新建流后多少帧内不上报（20ms/帧 → 10 帧 ≈ 200ms）
    static const int _warmupFrames = 10;

    /// 中间结果需要连续多少次解码保持相同才上报
    static const int _stableStrikes = 2;

    /// 单句长度硬上限（rune 数），超过即「软切段」（v0.30.0）
    ///
    /// 中文 120 字在流式 zipformer 里已需 30+ 秒，属于超长句；
    /// 同时也是 MT 侧 nCtx=384 的安全边界：Hy-MT3 完整模板
    /// （背景说明 + 前文 2 句 + 上一版译文 + 待翻译文本）在 120 字原文下
    /// 仍能放进 384 token 的 KV，不会触发 context shift。
    static const int _softSplitRunes = 120;

    /// 上一帧看到的中间文本 / 已连续相同次数
    String _pendingStableText = '';
    int _pendingStableCount = 0;

    _SherpaAsrState._(this._recognizer, this._stream);

    /// 创建并初始化。失败时抛异常，由调用方转成 `ready:false`。
    ///
    /// 注意：`initBindings()` 是 **per-isolate** 的，本 isolate 内必须先调用，
    /// 否则创建 recognizer 会抛 `Please initialize sherpa-onnx first`。
    static _SherpaAsrState create(_AsrSender out, Map<String, Object?> msg) {
      final encoder = (msg['encoder'] as String?) ?? '';
      final decoder = (msg['decoder'] as String?) ?? '';
      final joiner = (msg['joiner'] as String?) ?? '';
      final tokens = (msg['tokens'] as String?) ?? '';
      final numThreads = (msg['numThreads'] as num?)?.toInt() ?? 2;
      final provider = (msg['provider'] as String?) ?? 'cpu';

      if (encoder.isEmpty || decoder.isEmpty || joiner.isEmpty || tokens.isEmpty) {
        throw StateError('模型路径不完整（需要 encoder / decoder / joiner / tokens）');
      }

      // FFI 绑定 per-isolate：必须在当前 isolate 内初始化
      sherpa.initBindings();

      final modelConfig = sherpa.OnlineModelConfig(
        transducer: sherpa.OnlineTransducerModelConfig(
          encoder: encoder,
          decoder: decoder,
          joiner: joiner,
        ),
        tokens: tokens,
        // 本项目下载的是 zipformer（transducer）结构
        modelType: 'zipformer2',
        numThreads: numThreads,
        provider: provider,
        debug: false,
      );

      final recognizer = sherpa.OnlineRecognizer(
        sherpa.OnlineRecognizerConfig(
          model: modelConfig,
          // 端点检测：一句话说完就切分，是「流式字幕」的关键
          enableEndpoint: true,

          // ## v0.9.2：三个端点参数全部放宽（修「50 字只识别出 20 字」）
          //
          // 上一版是 0.8 / 0.6 / 10。这三个值在「读稿 / 播客」这种连续
          // 长句场景下错得离谱，而错的方式恰好就是用户描述的症状。
          //
          // ### rule3 是首要元凶（**单位是秒**，不是 token 数）
          //
          // 旧值 10 秒 = 「任何超过 10 秒的句子被强制切断」。
          // 而 50 个中文字的正常语速要 **12~20 秒**：
          //
          //   t=0s   开始说「今天我们来讲讲…」
          //   t=10s  rule3 触发 → 强制收尾 → 只留下了前 20 来个字
          //   剩下的 30 个字被当成了「下一句」
          //
          // 用户看到的正是「说了 50 字，只识别到 20 字」。
          // 而剩下的部分即便被识别，也因为 `_resetStream()` 丢掉了
          // 前文的声学上下文，重新从零开始 → 更容易出错、更容易丢。
          //
          // 现在放到 60 秒：覆盖绝大多数自然长句。真要更长的独白，
          // rule1 的自然停顿也会先把它切开，不需要 rule3 兜底。
          //
          // ### rule1 / rule2 是次要元凶（句中换气被当句末）
          //
          // 旧值 0.8 / 0.6 秒对「边说边想」的说话方式太短：中文长句里
          // 换气、选词停顿普遍 0.8~1.5 秒，一停顿就被判成「本句结束」。
          // 于是**一句话被切成 3~4 段**，每段都从零开始解码 ——
          // 既丢内容，也让译文被反复重译。
          //
          // 现在 2.5 / 2.0：能容忍正常思考停顿与换气，避免一句话
          // 被切成多段导致识别断断续续。定稿会比上一版晚约 1 秒，
          // 但「识别完整、连贯」远比「早收尾」重要。
          rule1MinTrailingSilence: 2.5,
          rule2MinTrailingSilence: 2.0,
          rule3MinUtteranceLength: 60,
        ),
      );

      final stream = recognizer.createStream();

      out.send({
        'type': 'ready',
        'ok': true,
        'note': 'Sherpa-ONNX zipformer 已加载 (threads=$numThreads, provider=$provider)',
      });

      return _SherpaAsrState._(recognizer, stream);
    }

  /// 喂入一块 PCM16 单声道小端字节
  void feed(Uint8List pcm, _AsrSender out) {
    try {
      if (pcm.isEmpty) return;
      final samples = _pcm16ToFloat32(pcm);
      if (samples.isEmpty) return;

      _stream.acceptWaveform(samples: samples, sampleRate: 16000);
      _drain(out);
    } catch (e) {
      // 单帧失败不应拖垮整条链路：上报后继续
      out.send({'type': 'error', 'message': 'ASR feed 失败: $e'});
    }
  }

  /// 把 recognizer 内部待解码的量全部跑完，并产出结果
  ///
  /// ## v0.8.0 修复：同一句不再上报两次
  ///
  /// 旧实现的问题：`_lastText` 只用于给**中间结果**去重，端点分支完全
  /// 不看它 —— 于是「最后一句中间结果」和「同一句的最终结果」会以
  /// `isFinal: false` / `isFinal: true` 各发一次。
  ///
  /// 上游 `TranslationService` 收到 `isFinal: true` 就翻译并入库，
  /// 而中间结果也会实时上屏，用户看到的就是「同一句话反复出现」，
  /// 并且每次都会重新触发一次翻译。
  ///
  /// 现在的规则：
  /// - 中间结果：文本变化才发（保留原有去重）；
  /// - 端点：只有当「最终文本与上次发出的文本不同」，或者上次发的是
  ///   中间结果（即需要一次 `isFinal` 来收尾）时才发。
  void _drain(_AsrSender out) {
    // while(isReady) decode 是 sherpa 官方推荐用法：
    // 每次 acceptWaveform 后可能攒了多帧特征，必须全部解码
    var guard = 0;
    while (_recognizer.isReady(_stream) && guard < 512) {
      guard++;
      _recognizer.decode(_stream);
    }

    final result = _recognizer.getResult(_stream);
    final text = result.text.trim();
    final isEndpoint = _recognizer.isEndpoint(_stream);

    // 记录「这条流已经吃了多少帧」（每帧 20ms）
    _framesSinceReset++;

    if (text.isEmpty && !isEndpoint) return;

    // 端点：本句说话结束
    if (isEndpoint) {
      // 只有文本非空且确实需要收尾时才上报 isFinal
      if (text.isNotEmpty && !_utteranceClosed) {
        _utteranceClosed = true;
        _lastText = text;
        out.send({'type': 'result', 'text': text, 'isFinal': true});
      }
      _resetStream();
      return;
    }

    // v0.27.0 启动门槛①：刚建流的前 200ms 里文本还没定型，
    // 逐帧上报只会把抖动（「あ」→「ああ」→「あの」…）当作正式结果
    // 推给翻译服务（每条都会入队 prefill，既刷屏又抢 CPU）。
    if (_framesSinceReset <= _warmupFrames) return;

    if (text.isEmpty) return;
    // 去重：与上一次已上报的文本相同则跳过
    if (text == _lastText) return;

    // v0.27.0 启动门槛②：中间结果必须连续两帧完全相同才放行。
    // 真正的「这句就是这么说的」在相邻帧之间是稳定的；而开头那种
    // 抖动每帧都在变，永远攒不到 _stableStrikes。
    if (text == _pendingStableText) {
      _pendingStableCount++;
    } else {
      _pendingStableText = text;
      _pendingStableCount = 1;
    }
    if (_pendingStableCount < _stableStrikes) return;

    // ## v0.30.0：超长句「软切段」（修「一句话特别长且不间断 → 卡一下 → 后面全错」）
    //
    // 现状：rule1=2.5s / rule2=2.0s / rule3=60s，一句话 Demi 停顿就能
    // 连续说 40 秒以上。流式 zipformer 的 encoder 状态、decoder 累积
    // 文本、以及下游 MT 的 prompt 都会随句子长度无界增长：
    //   - ASR 每帧 decode 成本随流长度上升 → 真机表现为「卡一瞬间」；
    //   - 更长的是 MT 侧：nCtx=384，长句 prompt（模板 + 前文 + 上一版译文）
    //     超过 KV 容量 → context shift / 截断 → 模型输出失控，
    //     失控译文又被「只增不减」和 `_recentSources` 固定下来 → 之后全错。
    //
    // 这里在 worker 层主动断开：文本 rune 数超过 [_softSplitRunes] 时
    // 立即把当前文本作为定稿（isFinal=true）上报，然后换新流继续识别后面的音频。
    // 句子「语义上」被切成两段，但：
    //   - 每段长度在 nCtx 安全区（384 token ≈ 300 rune 内可放模板+译文）；
    //   - 断了就定稿，MT 不会拿无限增长的半句去推理；
    //   - 用户看到的是「长句自动分成两行」，而不是「卡死后全乱」。
    //
    // 阈值 [_softSplitRunes] = 120：中文 120 字在流式 zipformer 里已
    // 需要 30+ 秒、对该小模型足够长；同时企 nCtx=384 下 prompt 仍有余量。
    // 定稿门槛不走 warmup / stableStrikes（与端点定稿一致：权威信号）。
    if (text.runes.length >= _softSplitRunes) {
      _utteranceClosed = true;
      _lastText = text;
      out.send({'type': 'result', 'text': text, 'isFinal': true});
      _resetStream();
      return;
    }

    _lastText = text;
    _utteranceClosed = false;
    out.send({'type': 'result', 'text': text, 'isFinal': false});
  }

  /// 重建 stream（端点后调用）
  ///
  /// 为什么不用 `_recognizer.reset(_stream)`：
  /// 端点后 `reset` 也能工作，但它**不会清除** `inputFinished` 标志。
  /// 一旦 `flush()` 曾经调用过 `inputFinished()`，这个 stream 就永久废了。
  /// 统一改走「free 旧流 + 建新流」，行为简单且不会留下坏状态。
  void _resetStream() {
    try {
      _stream.free();
    } catch (_) {
      // 释放失败不应阻断后续识别
    }
    _stream = _recognizer.createStream();
    _lastText = '';
    _utteranceClosed = false;
    // v0.27.0：新流必须重新走一遍启动门槛（连端点后的新句也一样 ——
    // 端点后的新流同样会先抖几帧，只是幅度比最开始那次小）。
    _framesSinceReset = 0;
    _pendingStableText = '';
    _pendingStableCount = 0;
  }

  /// 停止前吐出尾包（用户刚说完就点停止时，最后一句不能丢）
  void flush(_AsrSender out) {
    try {
      // inputFinished 会让解码器把缓冲中的特征全部吐完。
      // ⚠️ 这个标志不可逆，所以结束后必须换一条新 stream（见 _resetStream）。
      _stream.inputFinished();
      var guard = 0;
      while (_recognizer.isReady(_stream) && guard < 512) {
        guard++;
        _recognizer.decode(_stream);
      }
      final text = _recognizer.getResult(_stream).text.trim();
      if (text.isNotEmpty) {
        out.send({'type': 'result', 'text': text, 'isFinal': true});
      }
    } catch (_) {
      // flush 阶段异常不向上抛，避免停止流程卡死
    } finally {
      // 无论如何都要换新流：否则下一次 start 后 acceptWaveform 全被丢弃
      _resetStream();
    }
  }

  void reset() {
    _resetStream();
  }

  void dispose() {
    // 顺序很重要：先 free stream 再 free recognizer，反过来会解引用野指针
    try {
      _stream.free();
    } catch (_) {
      // 忽略
    }
    try {
      _recognizer.free();
    } catch (_) {
      // 忽略
    }
  }
}

/// 16bit 小端 PCM → 归一化 Float32（带正确符号扩展）
///
/// 与 `vad_detector.dart` 的同名实现保持一致：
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
