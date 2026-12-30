/// VAD 公共类型定义
/// 供 isolate 内外共用：配置、状态、事件、后端标识。
/// 刻意保持"纯 Dart"（不 import flutter / ffi），以便安全跨 isolate 传递并在单元测试中直接使用。
library live_translate.core.audio.vad.vad_types;

import 'dart:typed_data';

/// VAD 后端类型
enum VadBackend {
  /// Silero ONNX 模型 v4（sherpa-onnx，需模型文件）
  silero,

  /// Ten VAD 模型（sherpa-onnx 2.x 原生支持的第二套后端）
  ///
  /// 与 Silero 的区别：
  /// - `windowSize` 是 **256**（Silero 是 512），即 16ms @16kHz；
  /// - 模型只有 332KB（`ten-vad.onnx`）/ 129KB（int8），比 Silero 小一半；
  /// - 对「短促、低能量」的语音更敏感，中文轻声音节召回更好；
  /// - 但对持续背景音乐更容易误触发，**不适合**看视频时开字幕。
  ///
  /// 所以它是「可选项」而不是默认值：安静环境（会议、播客）优先试它，
  /// 嘈杂或含 BGM 的素材切回 Silero。
  ten,

  /// 自适应能量 VAD（无模型时的兜底，纯 Dart）
  energy,
}

/// VAD 状态
enum VadState {
  /// 空闲，等待语音开始
  idle,

  /// 语音中
  speaking,

  /// 尾部静音，等待确认语音结束
  trailing,
}

/// VadState 与 isolate 消息之间的字符串映射（跨 isolate 只能传原始类型，避免依赖对象序列化）
String vadStateToWire(VadState state) {
  switch (state) {
    case VadState.idle:
      return 'idle';
    case VadState.speaking:
      return 'speaking';
    case VadState.trailing:
      return 'trailing';
  }
}

VadState vadStateFromWire(String value) {
  switch (value) {
    case 'speaking':
      return VadState.speaking;
    case 'trailing':
      return VadState.trailing;
    case 'idle':
    default:
      return VadState.idle;
  }
}

String vadBackendToWire(VadBackend backend) {
  switch (backend) {
    case VadBackend.silero:
      return 'silero';
    case VadBackend.ten:
      return 'ten';
    case VadBackend.energy:
      return 'energy';
  }
}

VadBackend vadBackendFromWire(String value) {
  switch (value) {
    case 'silero':
      return VadBackend.silero;
    case 'ten':
      return VadBackend.ten;
    case 'energy':
    default:
      return VadBackend.energy;
  }
}

/// 用户可选的 VAD 后端（UI 下拉框用）
///
/// 刻意**不包括** [VadBackend.energy]：能量 VAD 是「没有模型时」的自动兜底，
/// 不是一种用户会主动选择的方案。把它列进选项只会让人误以为它是「轻量版
/// 好选择」，实际切分精度明显不如两个模型后端。
const List<VadBackend> kVadSelectableBackends = [
  VadBackend.silero,
  VadBackend.ten,
];

/// 后端显示名
String vadBackendLabel(VadBackend backend) {
  switch (backend) {
    case VadBackend.silero:
      return 'Silero VAD';
    case VadBackend.ten:
      return 'Ten VAD';
    case VadBackend.energy:
      return '能量 VAD（兜底）';
  }
}

/// 后端一句话说明（UI 展示用）
String vadBackendDescription(VadBackend backend) {
  switch (backend) {
    case VadBackend.silero:
      return '约 630KB · 通用场景最稳，含背景音乐时误触发少，推荐默认';
    case VadBackend.ten:
      return '约 332KB · 对轻声/短促语音更敏感，安静环境（会议、播客）更准；'
          '含 BGM 的素材易误触发';
    case VadBackend.energy:
      return '不需要模型文件，仅按音量判断，切分精度最低';
  }
}

/// VAD 处理器配置
class VadConfig {
  /// 采样率 (Hz)
  final int sampleRate;

  /// 帧长度 (ms)
  final int frameDurationMs;

  /// 绝对能量阈值（RMS，能量 VAD 使用）
  ///
  /// 注意：此处阈值基于"已符号扩展的正确 int16 RMS"，取值 0~1。
  /// 正常语音 RMS 约 0.02 ~ 0.2，静音底噪约 0.001 ~ 0.01。
  final double energyThreshold;

  /// 自适应噪声底倍数：有效阈值 = max(energyThreshold, noiseFloor * 本倍数)
  final double noiseFloorMultiplier;

  /// 滞回比：判定语音结束时阈值下浮比例（避免阈值附近抖动反复切状态）
  final double hysteresisRatio;

  /// 噪声底自适应速度（0~1，越大跟随越快；仅在空闲态更新）
  final double noiseFloorAdaptRate;

  /// 静音帧容忍数（连续多少静音帧判定语音结束）
  final int silenceFrameTolerance;

  /// 最小语音帧数（最少多少帧才算有效语音段）
  final int minSpeechFrames;

  /// 最大缓冲帧数（防止内存溢出 / 长句无限增长）
  final int maxBufferFrames;

  /// 是否优先尝试 Silero VAD（模型可用时）
  ///
  /// 保留这个旧字段是为了不破坏既有测试与调用方；
  /// 真正决定用哪个后端的是 [preferredBackend]（v1.1.0 起）。
  final bool preferSilero;

  /// 用户显式指定的 VAD 后端
  ///
  /// 与 [preferSilero] 的关系：只有当 [preferredBackend] 为 null 时，
  /// 才回退到旧的「preferSilero → silero / energy」判定。
  /// 这样既支持「用户明确选 Ten VAD」，又不会让旧代码行为突变。
  final VadBackend? preferredBackend;

  /// Silero 模型路径（null 表示未提供，将直接走能量 VAD）
  final String? sileroModelPath;

  /// Ten VAD 模型路径（null 表示未下载；用户选了 Ten 但没有模型时会降级）
  final String? tenVadModelPath;

  /// Silero 判定阈值
  final double sileroThreshold;

  /// Silero 最短静音时长 (s)，超过即切分
  final double sileroMinSilenceDuration;

  /// Silero 最短语音时长 (s)，低于此不算语音
  final double sileroMinSpeechDuration;

  /// Silero 单段最长时长 (s)，超过强制切分
  final double sileroMaxSpeechDuration;

  /// VAD 触发时向前预滚的音频时长 (ms)
  ///
  /// 用户实测：VAD 在语音起点才判定为语音，段首常缺第一个辅音/假名。
  /// 向前多带 100~300ms 音频可以明显减少句首缺字；默认 150ms。
  final int preRollMs;

  const VadConfig({
    this.sampleRate = 16000,
    this.frameDurationMs = 30,
    this.energyThreshold = 0.02,
    this.noiseFloorMultiplier = 3.0,
    this.hysteresisRatio = 0.6,
    this.noiseFloorAdaptRate = 0.05,
    this.silenceFrameTolerance = 10,
    this.minSpeechFrames = 3,
    // v0.40.0：300 → 400 帧（约 12 秒 @ 30ms/帧）——用户要求最大分段 10~12s，
    // 避免长句在 9 秒处被强制切断导致断词。
    this.maxBufferFrames = 400,
    this.preferSilero = true,
    this.preferredBackend,
    this.sileroModelPath,
    this.tenVadModelPath,
    this.sileroThreshold = 0.5,
    this.sileroMinSilenceDuration = 0.35,
    this.sileroMinSpeechDuration = 0.25,
    this.sileroMaxSpeechDuration = 10.0,
    this.preRollMs = 150,
  });

  /// 每帧的采样点数
  int get samplesPerFrame => (sampleRate * frameDurationMs / 1000).round();

  /// 每帧的字节数 (16bit = 2 bytes)
  int get bytesPerFrame => samplesPerFrame * 2;

  /// 每毫秒的字节数（16bit 单声道：sampleRate * 2 / 1000）
  int get bytesPerMs => (sampleRate * 2) ~/ 1000;

  /// 语音结束所需静音时长 (ms)
  int get silenceHangoverMs => silenceFrameTolerance * frameDurationMs;

  VadConfig copyWith({
    int? sampleRate,
    int? frameDurationMs,
    double? energyThreshold,
    double? noiseFloorMultiplier,
    double? hysteresisRatio,
    double? noiseFloorAdaptRate,
    int? silenceFrameTolerance,
    int? minSpeechFrames,
    int? maxBufferFrames,
    bool? preferSilero,
    VadBackend? preferredBackend,
    String? sileroModelPath,
    String? tenVadModelPath,
    double? sileroThreshold,
    double? sileroMinSilenceDuration,
    double? sileroMinSpeechDuration,
    double? sileroMaxSpeechDuration,
    int? preRollMs,
  }) {
    return VadConfig(
      sampleRate: sampleRate ?? this.sampleRate,
      frameDurationMs: frameDurationMs ?? this.frameDurationMs,
      energyThreshold: energyThreshold ?? this.energyThreshold,
      noiseFloorMultiplier: noiseFloorMultiplier ?? this.noiseFloorMultiplier,
      hysteresisRatio: hysteresisRatio ?? this.hysteresisRatio,
      noiseFloorAdaptRate: noiseFloorAdaptRate ?? this.noiseFloorAdaptRate,
      silenceFrameTolerance:
          silenceFrameTolerance ?? this.silenceFrameTolerance,
      minSpeechFrames: minSpeechFrames ?? this.minSpeechFrames,
      maxBufferFrames: maxBufferFrames ?? this.maxBufferFrames,
      preferSilero: preferSilero ?? this.preferSilero,
      preferredBackend: preferredBackend ?? this.preferredBackend,
      sileroModelPath: sileroModelPath ?? this.sileroModelPath,
      tenVadModelPath: tenVadModelPath ?? this.tenVadModelPath,
      sileroThreshold: sileroThreshold ?? this.sileroThreshold,
      sileroMinSilenceDuration:
          sileroMinSilenceDuration ?? this.sileroMinSilenceDuration,
      sileroMinSpeechDuration:
          sileroMinSpeechDuration ?? this.sileroMinSpeechDuration,
      sileroMaxSpeechDuration:
          sileroMaxSpeechDuration ?? this.sileroMaxSpeechDuration,
      preRollMs: preRollMs ?? this.preRollMs,
    );
  }

  @override
  String toString() =>
      'VadConfig($sampleRate Hz, $frameDurationMs ms/帧, '
      'th=$energyThreshold, floorX=$noiseFloorMultiplier, '
      'hangover=$silenceFrameTolerance 帧, silero=$preferSilero)';
}

/// 一段检测出的语音（16bit 单声道 PCM 小端）
class VadSegment {
  /// PCM 字节数据
  final Uint8List pcm;

  /// 段内有效语音帧数
  final int speechFrames;

  /// 段内总帧数（含头尾静音）
  final int totalFrames;

  /// 采样率
  final int sampleRate;

  const VadSegment({
    required this.pcm,
    required this.speechFrames,
    required this.totalFrames,
    required this.sampleRate,
  });

  /// 段时长（按实际 PCM 采样数 / 采样率换算）
  Duration get duration {
    if (sampleRate <= 0 || pcm.isEmpty) return Duration.zero;
    final samples = pcm.length ~/ 2;
    return Duration(milliseconds: (samples * 1000 / sampleRate).round());
  }

  /// 有效语音时长（按语音帧数换算）
  Duration get speechDuration {
    if (sampleRate <= 0 || totalFrames <= 0) return Duration.zero;
    final msPerFrame = duration.inMilliseconds / totalFrames;
    return Duration(milliseconds: (speechFrames * msPerFrame).round());
  }

  @override
  String toString() =>
      'VadSegment(${pcm.length} bytes, speech=$speechFrames/$totalFrames 帧, ${sampleRate}Hz)';
}

/// VAD 事件：状态变化
class VadStateChangedEvent {
  final VadState previous;
  final VadState current;

  const VadStateChangedEvent({required this.previous, required this.current});

  @override
  String toString() => 'VadStateChanged($previous -> $current)';
}

/// VAD 事件：语音段就绪
class VadSegmentReadyEvent {
  final VadSegment segment;

  const VadSegmentReadyEvent(this.segment);

  @override
  String toString() => 'VadSegmentReady(${segment.pcm.length} bytes)';
}