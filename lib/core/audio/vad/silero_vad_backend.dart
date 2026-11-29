/// Silero VAD 后端（兼容层）
///
/// ⚠️ v1.1.0 起**不要新增对这个类的调用**。
/// 多后端支持统一走 `model_vad_backend.dart` 的 [ModelVadBackend]，
/// 本文件只保留旧名字以免破坏既有测试与调用方。
///
/// 只在 isolate 内使用：sherpa_onnx 的 FFI 绑定是 per-isolate 的，
/// worker 必须在自己的 isolate 里调用 initBindings()。
///
/// 语义说明：模型自带分段（minSilenceDuration / maxSpeechDuration），
/// 因此走模型时直接采用它产出的语音段，不再叠加 VadSegmenter，
/// 避免两套切分规则互相打架。
library live_translate.core.audio.vad.silero_vad_backend;

import 'dart:typed_data';

import 'model_vad_backend.dart';
import 'vad_types.dart';

export 'model_vad_backend.dart' show float32ToPcm16;

/// Silero VAD 会话
///
/// v1.1.0 起只是 [ModelVadBackend] 的 Silero 专用薄封装：
/// 多后端支持需要「同一套代码填不同参数组」，把这条差异留在
/// `model_vad_backend.dart` 里统一维护，避免两份实现慢慢跑偏。
class SileroVadBackend {
  final ModelVadBackend _inner;

  SileroVadBackend._(this._inner);

  /// 当前是否检测到语音（供状态显示用）
  bool get isDetected => _inner.isDetected;

  /// 尝试创建。模型不存在 / 绑定未初始化 / 配置非法时返回 null（由调用方降级）。
  static SileroVadBackend? tryCreate({
    required String modelPath,
    required int sampleRate,
    double threshold = 0.5,
    double minSilenceDuration = 0.25,
    double minSpeechDuration = 0.25,
    double maxSpeechDuration = 8.0,
  }) {
    final inner = ModelVadBackend.tryCreate(
      backend: VadBackend.silero,
      modelPath: modelPath,
      sampleRate: sampleRate,
      threshold: threshold,
      minSilenceDuration: minSilenceDuration,
      minSpeechDuration: minSpeechDuration,
      maxSpeechDuration: maxSpeechDuration,
    );
    if (inner == null) return null;
    return SileroVadBackend._(inner);
  }

  /// 喂入一段归一化波形，收集此刻就绪的语音段
  List<VadSegment> feed(Float32List samples) => _inner.feed(samples);

  /// 停止前把残留语音吐出
  List<VadSegment> flush() => _inner.flush();

  void dispose() => _inner.dispose();
}
