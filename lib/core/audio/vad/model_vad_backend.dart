/// 模型型 VAD 后端（Silero / Ten 双后端统一实现）
///
/// ## 为什么把两个后端放进同一个文件
///
/// sherpa-onnx 的 `VoiceActivityDetector` 只暴露**一个**配置对象
/// `VadModelConfig`，里面同时带 `sileroVad` 与 `tenVad` 两组参数。
/// 原生侧按「哪个 model 路径非空」决定用哪个后端：
///
/// ```text
/// VadModelConfig {
///   sileroVad: { model: "", ... }   <- 空串 = 不用
///   tenVad:    { model: "/path/ten-vad.onnx", ... }
/// }
/// ```
///
/// 因此「换后端」不是换 API，而是换**填哪一组参数**。
/// 两边的 call/accept/free 流程完全一致，硬拆成两个类只会产生
/// 两份几乎相同的代码，并且更容易在改一边时忘记另一边
/// （本项目最怕的失败模式：不报错，只是行为不对）。
///
/// ## 与旧 SileroVadBackend 的关系
///
/// 旧 `silero_vad_backend.dart` 只支持 Silero，且把 `windowSize` 写死 512。
/// 本文件是它的**泛化版本**，`silero_vad_backend.dart` 保留为薄封装
/// 以兼容既有测试，两者共用同一套实现。
library live_translate.core.audio.vad.model_vad_backend;

import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'vad_types.dart';

/// Silero 的窗口大小（样本数）：512 @ 16kHz = 32ms
const int kSileroWindowSize = 512;

/// Ten VAD 的窗口大小（样本数）：256 @ 16kHz = 16ms
///
/// 这个值**不能**照抄 Silero 的 512。sherpa-onnx 原生侧会按
/// `windowSize` 切帧喂模型，给错大小不会报错，只会输出
/// 「全是 0」或「一直判成语音」——又是一个静默失败。
const int kTenVadWindowSize = 256;

/// 模型型 VAD 后端会话（Silero / Ten 通用）
class ModelVadBackend {
  final sherpa.VoiceActivityDetector _vad;
  final int _sampleRate;
  final VadBackend _backend;

  ModelVadBackend._(this._vad, this._sampleRate, this._backend);

  /// 当前使用的后端
  VadBackend get backend => _backend;

  /// 当前是否检测到语音（供状态显示用）
  bool get isDetected => _vad.isDetected();

  /// 按后端创建。模型不存在 / 绑定未初始化 / 配置非法时返回 null（由调用方降级）。
  static ModelVadBackend? tryCreate({
    required VadBackend backend,
    required String modelPath,
    required int sampleRate,
    double threshold = 0.5,
    double minSilenceDuration = 0.25,
    double minSpeechDuration = 0.25,
    double maxSpeechDuration = 8.0,
  }) {
    if (backend == VadBackend.energy) return null;
    if (modelPath.isEmpty) return null;

    try {
      sherpa.initBindings();

      // 只填当前后端的参数，另一组保持空 model。
      // 原生侧 `if (silero_vad.model && strlen(...))` 的判断依赖这一点：
      // 两组都给路径时行为未定义（可能只用前一组，也可能报错）。
      final sileroConfig = backend == VadBackend.silero
          ? sherpa.SileroVadModelConfig(
              model: modelPath,
              threshold: threshold,
              minSilenceDuration: minSilenceDuration,
              minSpeechDuration: minSpeechDuration,
              windowSize: kSileroWindowSize,
              maxSpeechDuration: maxSpeechDuration,
            )
          : const sherpa.SileroVadModelConfig();

      final tenConfig = backend == VadBackend.ten
          ? sherpa.TenVadModelConfig(
              model: modelPath,
              threshold: threshold,
              minSilenceDuration: minSilenceDuration,
              minSpeechDuration: minSpeechDuration,
              windowSize: kTenVadWindowSize,
              maxSpeechDuration: maxSpeechDuration,
            )
          : const sherpa.TenVadModelConfig();

      final config = sherpa.VadModelConfig(
        sileroVad: sileroConfig,
        tenVad: tenConfig,
        sampleRate: sampleRate,
        numThreads: 1,
        provider: 'cpu',
        debug: false,
      );

      // 缓冲区容量：maxSpeechDuration + 2s 余量
      final vad = sherpa.VoiceActivityDetector(
        config: config,
        bufferSizeInSeconds: maxSpeechDuration + 2.0,
      );
      return ModelVadBackend._(vad, sampleRate, backend);
    } catch (_) {
      return null;
    }
  }

  /// 喂入一段归一化波形，收集此刻就绪的语音段
  ///
  /// [samples] 归一化 [-1, 1]；返回本次新产生的完整语音段列表。
  List<VadSegment> feed(Float32List samples) {
    final out = <VadSegment>[];
    if (samples.isEmpty) return out;

    _vad.acceptWaveform(samples);
    _drain(out, limit: 16);
    return out;
  }

  /// 停止前把残留语音吐出
  List<VadSegment> flush() {
    final out = <VadSegment>[];
    try {
      _vad.flush();
      _drain(out, limit: 16);
    } catch (_) {
      // 忽略：释放阶段的失败不应阻断流程
    }
    return out;
  }

  /// 把内部队列取空
  ///
  /// 必须取空，否则 circular buffer 会持续增长直至溢出。
  /// `limit` 是防御性上限：异常情况下不无限循环。
  void _drain(List<VadSegment> out, {required int limit}) {
    var guard = 0;
    while (!_vad.isEmpty() && guard < limit) {
      guard++;
      final seg = _vad.front();
      _vad.pop();
      final pcm = float32ToPcm16(seg.samples);
      if (pcm.isEmpty) continue;
      final frames = _estimateFrames(pcm.length);
      out.add(
        VadSegment(
          pcm: pcm,
          speechFrames: frames,
          totalFrames: frames,
          sampleRate: _sampleRate,
        ),
      );
    }
  }

  int _estimateFrames(int pcmBytes) {
    if (_sampleRate <= 0) return 0;
    final samples = pcmBytes ~/ 2;
    return (samples * 1000 / _sampleRate / 30).round();
  }

  void dispose() {
    try {
      _vad.free();
    } catch (_) {
      // 忽略
    }
  }
}

/// Float32 [-1,1] 转 16bit 小端 PCM
Uint8List float32ToPcm16(Float32List samples) {
  final out = Uint8List(samples.length * 2);
  final view = ByteData.view(out.buffer);
  for (var i = 0; i < samples.length; i++) {
    var v = samples[i];
    if (v.isNaN) v = 0.0;
    if (v > 1.0) v = 1.0;
    if (v < -1.0) v = -1.0;
    var intVal = (v * 32767.0).round();
    if (intVal > 32767) intVal = 32767;
    if (intVal < -32768) intVal = -32768;
    view.setInt16(i * 2, intVal, Endian.little);
  }
  return out;
}