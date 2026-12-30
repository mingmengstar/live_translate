/// VAD isolate worker
///
/// 钢印级约束落地：所有 VAD 推理（含 Silero ONNX 前向）都在本 isolate 执行，
/// 主 isolate 只负责投递字节、接收结果，绝不阻塞 UI 线程。
///
/// 通信协议（只用原始类型 + TypedData，避免对象图传输开销）：
///   主 -> worker:
///     `{'type':'init', 'config':Map<String,Object?>}`
///     {'type':'feed',    'pcm':Uint8List}
///     {'type':'flush'}
///     {'type':'reset'}
///     {'type':'dispose'}
///   worker -> 主:
///     {'type':'ready',   'backend':'silero'|'energy', 'note':String}
///     `{'type':'segment', 'pcm':Uint8List, 'speechFrames':int, 'totalFrames':int}`
///     {'type':'state',   'state':'idle'|'speaking'|'trailing'}
///     {'type':'level',   'rms':double}
///     {'type':'error',   'message':String}
///     {'type':'flushed'}
///     {'type':'done'}
///
/// 注：上面的花括号只是字段示意，实际消息体就是普通 Map。
/// 握手：worker 一启动就把自己的 SendPort 发给 host（host 必须先拿到它才能发 init）。
library live_translate.core.audio.vad.vad_isolate_worker;

import 'dart:isolate';
import 'dart:typed_data';

import 'model_vad_backend.dart';
import 'vad_detector.dart';
import 'vad_segmenter.dart';
import 'vad_types.dart';

/// worker 入口（必须标记 vm:entry-point）
@pragma('vm:entry-point')
void vadWorkerEntry(SendPort parent) {
  final receiver = ReceivePort();
  _VadWorkerState? state;

  // 先把本 isolate 的收件口交给 host
  parent.send({'type': 'handshake', 'port': receiver.sendPort});

  receiver.listen((Object? raw) {
    if (raw is! Map) return;
    final msg = raw.cast<String, Object?>();
    final type = msg['type'] as String?;
    final out = _Sender(parent);

    switch (type) {
      case 'init':
        state?.dispose();
        state = _VadWorkerState(out, msg['config'] as Map?);
        break;

      case 'feed':
        final pcm = msg['pcm'];
        if (pcm is Uint8List && state != null) {
          state!.feed(pcm, out);
        }
        break;

      case 'flush':
        state?.flush(out);
        out.send({'type': 'flushed'});
        break;

      case 'reset':
        state?.reset();
        break;

      case 'dispose':
        state?.dispose();
        state = null;
        out.send({'type': 'done'});
        receiver.close();
        break;

      default:
        break;
    }
  });
}

/// 极薄发送包装，统一吞掉"端口已关闭"这类无害异常
class _Sender {
  final SendPort _port;

  const _Sender(this._port);

  void send(Map<String, Object?> msg) {
    try {
      _port.send(msg);
    } catch (_) {
      // 目标已关闭时忽略
    }
  }
}

/// worker 内部状态机：持有后端 + 分段器
class _VadWorkerState {
  final _Sender _out;
  final VadConfig _config;

  VadDetector? _energy;
  ModelVadBackend? _modelVad;
  VadSegmenter? _segmenter;
  VadBackend _backend = VadBackend.energy;

  // 原始数据待重新分帧缓冲
  final List<int> _raw = [];

  // v0.40.0：前滚音频缓冲（PCM16）——VAD 判定到语音时，把这段之前
  // 的 preRollMs 音频拼到段首，减少句首缺字。
  final List<int> _preRoll = [];
  VadState _lastState = VadState.idle;
  int _levelCounter = 0;

  _VadWorkerState(this._out, Map? configMap) : _config = _parse(configMap) {
    _boot();
  }

  static VadConfig _parse(Map? m) {
    if (m == null) return const VadConfig();

    double d(String k, double def) {
      final v = m[k];
      return v is num ? v.toDouble() : def;
    }

    int i(String k, int def) {
      final v = m[k];
      return v is num ? v.toInt() : def;
    }

    bool b(String k, bool def) {
      final v = m[k];
      return v is bool ? v : def;
    }

    final modelPath = m['sileroModelPath'];
    final tenPath = m['tenVadModelPath'];
    final backendWire = m['preferredBackend'];
    return VadConfig(
      sampleRate: i('sampleRate', 16000),
      frameDurationMs: i('frameDurationMs', 30),
      energyThreshold: d('energyThreshold', 0.02),
      noiseFloorMultiplier: d('noiseFloorMultiplier', 3.0),
      hysteresisRatio: d('hysteresisRatio', 0.6),
      noiseFloorAdaptRate: d('noiseFloorAdaptRate', 0.05),
      silenceFrameTolerance: i('silenceFrameTolerance', 10),
      minSpeechFrames: i('minSpeechFrames', 3),
      maxBufferFrames: i('maxBufferFrames', 400),
      preferSilero: b('preferSilero', true),
      // 显式指定的后端：null 表示走旧逻辑（preferSilero ? silero : energy）
      preferredBackend: backendWire is String && backendWire.isNotEmpty
          ? vadBackendFromWire(backendWire)
          : null,
      sileroModelPath:
          modelPath is String && modelPath.isNotEmpty ? modelPath : null,
      tenVadModelPath: tenPath is String && tenPath.isNotEmpty ? tenPath : null,
      sileroThreshold: d('sileroThreshold', 0.5),
      sileroMinSilenceDuration: d('sileroMinSilenceDuration', 0.25),
      sileroMinSpeechDuration: d('sileroMinSpeechDuration', 0.25),
      sileroMaxSpeechDuration: d('sileroMaxSpeechDuration', 10.0),
      preRollMs: i('preRollMs', 150),
    );
  }

  /// 选择并加载后端
  ///
  /// ## 降级顺序（v1.1.0）
  ///
  /// ```text
  /// 用户指定 Ten  → ten 可用 ? ten : (silero 可用 ? silero : energy)
  /// 用户指定 Silero → silero 可用 ? silero : (ten 可用 ? ten : energy)
  /// 未指定（旧调用方）→ preferSilero ? silero : energy
  /// ```
  ///
  /// 为什么「指定的后端不可用时要试另一个」而不是直接降级到能量 VAD：
  /// 用户选 Ten 的真实意图是「换个模型后端试试」，而不是「退回纯音量判定」。
  /// 能量 VAD 的切分精度差一个量级，一旦退到那里，用户看到的症状
  /// （句子被切碎 / 整段不切）和他换后端想解决的问题混在一起，无法归因。
  /// 所以只要还有一个模型后端能用，就先用它，并在 note 里说明降级原因。
  void _boot() {
    var note = '';

    final sileroPath = _config.sileroModelPath;
    final tenPath = _config.tenVadModelPath;

    /// 按后端创建，失败返回 null
    ModelVadBackend? create(VadBackend backend) {
      final path = backend == VadBackend.ten ? tenPath : sileroPath;
      if (path == null || path.isEmpty) return null;
      return ModelVadBackend.tryCreate(
        backend: backend,
        modelPath: path,
        sampleRate: _config.sampleRate,
        threshold: _config.sileroThreshold,
        minSilenceDuration: _config.sileroMinSilenceDuration,
        minSpeechDuration: _config.sileroMinSpeechDuration,
        maxSpeechDuration: _config.sileroMaxSpeechDuration,
      );
    }

    final preferred = _config.preferredBackend;
    final candidates = <VadBackend>[];
    if (preferred != null && preferred != VadBackend.energy) {
      candidates.add(preferred);
      // 指定的那个拿不到模型时，再试另一个模型后端
      for (final b in kVadSelectableBackends) {
        if (b != preferred) candidates.add(b);
      }
    } else if (_config.preferSilero) {
      candidates.addAll(kVadSelectableBackends);
    }

    for (final backend in candidates) {
      final created = create(backend);
      if (created != null) {
        _modelVad = created;
        _backend = backend;
        note = _degradedNote(preferred, backend) ??
            '${vadBackendLabel(backend)} 已加载';
        break;
      }
    }

    if (_modelVad == null) {
      // 没有任何模型后端可用：说明两个模型都没下，或原生绑定不可用
      note = preferred != null
          ? '${vadBackendLabel(preferred)} 模型缺失，已降级为能量 VAD'
          : (_config.preferSilero
              ? '未提供 VAD 模型，使用能量 VAD'
              : '使用能量 VAD');
    }

    // 兜底：能量 VAD + 分段器
    if (_backend == VadBackend.energy) {
      _energy = EnergyVadDetector(
        absoluteThreshold: _config.energyThreshold,
        noiseFloorMultiplier: _config.noiseFloorMultiplier,
        hysteresisRatio: _config.hysteresisRatio,
        adaptRate: _config.noiseFloorAdaptRate,
      );
      // v0.40.0：前导回补按 preRollMs 算（默认 150ms / 30ms = 5 帧），
      // 不再写死 3 帧（90ms）——用户实测段首容易缺第一个辅音/假名。
      final preRollFrames =
          (_config.preRollMs / _config.frameDurationMs).ceil();
      _segmenter = VadSegmenter(
        config: _config,
        leadingPadFrames: preRollFrames < 3 ? 3 : preRollFrames,
      );
    }

    _out.send({
      'type': 'ready',
      'backend': vadBackendToWire(_backend),
      'note': note,
    });
  }

  /// 当实际后端 ≠ 用户指定后端时，生成一句明确的降级说明
  String? _degradedNote(VadBackend? preferred, VadBackend actual) {
    if (preferred == null || preferred == actual) return null;
    return '${vadBackendLabel(preferred)} 模型未就绪，'
        '已改用 ${vadBackendLabel(actual)}';
  }

  void feed(Uint8List pcm, _Sender out) {
    try {
      _raw.addAll(pcm);
      final bytesPerFrame = _config.bytesPerFrame;
      if (bytesPerFrame <= 0) return;

      while (_raw.length >= bytesPerFrame) {
        final frame = Uint8List.fromList(_raw.sublist(0, bytesPerFrame));
        _raw.removeRange(0, bytesPerFrame);
        _processFrame(frame, out);
      }
    } catch (e) {
      _out.send({'type': 'error', 'message': 'VAD feed 失败: $e'});
    }
  }

  void _processFrame(Uint8List frame, _Sender out) {
    final samples = pcm16ToFloat32(frame);

    if (_modelVad != null) {
      // v0.40.0：维护最近 preRollMs 的音频，供段首回补。
      final preRollBytes = _config.preRollMs * _config.bytesPerMs;
      _preRoll.addAll(frame);
      if (preRollBytes > 0 && _preRoll.length > preRollBytes) {
        _preRoll.removeRange(0, _preRoll.length - preRollBytes);
      }
      for (final seg in _modelVad!.feed(samples)) {
        _emitSegment(_withPreRoll(seg), out);
      }
      _maybeEmitLevel(samples, out);
      return;
    }

    final isSpeech = _energy!.isSpeech(samples, frame);
    final seg = _segmenter!.push(frame, isSpeech);

    final state = _segmenter!.state;
    if (state != _lastState) {
      _lastState = state;
      out.send({'type': 'state', 'state': vadStateToWire(state)});
    }
    if (seg != null) {
      _emitSegment(seg, out);
    }
    _maybeEmitLevel(samples, out);
  }

  /// 降低消息频率：约 20 帧（600ms）上报一次电平，供 UI 画波形用
  void _maybeEmitLevel(Float32List samples, _Sender out) {
    _levelCounter++;
    if (_levelCounter % 20 != 0) return;
    out.send({'type': 'level', 'rms': rmsOf(samples)});
  }

  /// 把前滚缓冲拼到段首（模型 VAD 路径）
  ///
  /// 只拼段首之前的部分：段内已包含的音频不能重复，否则解码会重复出字。
  VadSegment _withPreRoll(VadSegment seg) {
    if (_preRoll.isEmpty || _config.preRollMs <= 0) return seg;
    final segBytes = seg.pcm.length;
    // 取前滚缓冲里「段开始之前」的那一段：尾部往前跳过段长度。
    var take = _preRoll.length - segBytes;
    if (take <= 0) return seg;
    final preRollBytes = _config.preRollMs * _config.bytesPerMs;
    if (take > preRollBytes) take = preRollBytes;
    if (take <= 0) return seg;
    final start = _preRoll.length - segBytes - take;
    if (start < 0) return seg;
    final out = Uint8List(take + segBytes);
    out.setRange(0, take, _preRoll, start);
    out.setRange(take, take + segBytes, seg.pcm);
    return VadSegment(
      pcm: out,
      speechFrames: seg.speechFrames,
      totalFrames: seg.totalFrames +
          (take / _config.bytesPerFrame).ceil(),
      sampleRate: seg.sampleRate,
    );
  }

  void _emitSegment(VadSegment seg, _Sender out) {
    out.send({
      'type': 'segment',
      'pcm': seg.pcm,
      'speechFrames': seg.speechFrames,
      'totalFrames': seg.totalFrames,
      'sampleRate': seg.sampleRate,
    });
  }

  void flush(_Sender out) {
    try {
      if (_modelVad != null) {
        for (final seg in _modelVad!.flush()) {
          _emitSegment(seg, out);
        }
      } else if (_segmenter != null) {
        final seg = _segmenter!.flush();
        if (seg != null) _emitSegment(seg, out);
      }
      _raw.clear();
    } catch (_) {
      // flush 阶段异常不向上抛，避免停止流程卡死
    }
  }

  void reset() {
    _raw.clear();
    _preRoll.clear();
    _segmenter?.reset();
    _lastState = VadState.idle;
  }

  void dispose() {
    _raw.clear();
    _preRoll.clear();
    _energy?.dispose();
    _energy = null;
    _modelVad?.dispose();
    _modelVad = null;
    _segmenter = null;
  }
}