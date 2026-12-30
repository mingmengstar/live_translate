/// 定稿二遍校正（second-pass correction）
///
/// ## 它解决什么问题
///
/// 真机实测（v0.28.5 截图）流式 zipformer 在连续语音下的识别质量：
///
/// | 正确原文 | 流式识别 |
/// |---|---|
/// | 秘伝の発酵豆腐で揚げた鶏肉は | **DEN**の発酵豆腐で揚げた鶏肉は |
/// | 脂っこくない独特の風味が楽しめます | **Jっこく内**独特の風味が楽しめます |
/// | 一口食べるごとに、ますます美味しくなります | **気に**ごとに… |
/// | （噪声） | **ภาษๆ** → 「帕拉纳语。」 |
///
/// 而同一句里识别正确的部分，MT 译文是准的。所以「翻译能力不够」的
/// 根因是**识别错字**，不是翻译模型。
///
/// 离线模型（SenseVoice 等）整段解码时准确率明显更高。所以这里做
/// 「二遍」：流式照旧出中间字幕（延迟不变），**定稿时**拿这一句的音频
/// 再跑一次离线模型，用更准的结果覆盖定稿文本。
///
/// ## 设计要点（每条都是为了不拖慢/不破坏现有链路）
///
/// 1. **不参与流式**：中间字幕仍由流式引擎产出，延迟一点不变。
/// 2. **只做一遍、有超时**：单次校正最多等 [correctTimeoutMs]，超时就
///    放弃（保留流式原文），绝不让「准一点」变成「慢很多」。
/// 3. **失败自动降级**：模型没下 / 加载失败 / 解码报错 → 静默返回 null，
///    调用方继续用流式原文。整条校正链是**可选增强**，不是必经路径。
/// 4. **独立 Isolate**：复用 [SherpaOfflineASREngine]，推理仍在独立
///    isolate，不占 UI 线程。
/// 5. **不复用主 ASR 引擎**：校正器自己持有一个离线引擎实例。主 ASR 可能
///    就是离线引擎（用户自己选的），共用实例会让「校正」把主识别的状态
///    搅乱（stop/start 互相踩）。
library live_translate.core.service.asr_second_pass;

import 'dart:async';
import 'dart:developer';
import 'dart:typed_data';

import 'package:live_translate/core/engine/asr_engine.dart';
import 'package:live_translate/core/engine/sherpa_offline_asr.dart';
import 'package:live_translate/core/model/model_catalog.dart';

/// 二遍校正器
///
/// 生命周期由 [TranslationService] 持有：initialize 时创建，
/// dispose 时释放。**同一时刻只跑一次校正**（单飞），
/// 新请求会丢弃上一次未完成的校正结果。
class AsrSecondPass {
  AsrSecondPass({this.spec = ModelCatalog.senseVoiceEngine});

  /// 用哪个离线引擎做校正
  ///
  /// 默认 SenseVoice：中/英/日/韩/粤，自带标点，且本仓库已有下载定义。
  ///
  /// v0.40.0：日语改优先用 ReazonSpeech 日语专用模型（CER 更低）；
  /// 该模型未下载时自动回退 SenseVoice。
  AsrEngineSpec spec;

  /// 按语种选校正模型（v0.40.0）
  ///
  /// 日语专用 ReazonSpeech 存在时优先用它；否则用 SenseVoice。
  static AsrEngineSpec specForLanguage(String language) {
    if (language == 'ja') return ModelCatalog.japaneseReazonEngine;
    return ModelCatalog.senseVoiceEngine;
  }

  /// 单次校正的最长等待（毫秒）
  ///
  /// 离线模型整段解码一次通常 200~800ms。给 3s 是「宁可放弃也不要卡」：
  /// 超过 3s 说明这一句异常长或设备正忙，用流式原文收尾更划算。
  /// v0.40.0：日语 ReazonSpeech 是离线 transducer（四件套），整段解码比
  /// SenseVoice 略慢，超时从 3s 提到 4s；仍不拖实时链路（校正不阻塞上屏）。
  static const int correctTimeoutMs = 4000;

  /// 校正用的音频上限（毫秒）
  ///
  /// 取 10 秒：一句话通常 2~8 秒，给一点余量即可。
  /// 再长会让离线解码变慢，且会把上一句的尾音也吃进去。
  static const int maxAudioMs = 10000;

  static const int _sampleRate = 16000;
  static const int _bytesPerMs = _sampleRate * 2 ~/ 1000; // 32 B/ms

  ASREngine? _engine;
  bool _ready = false;
  String? _note;

  /// 校正器状态说明（UI/日志可展示：为什么没生效）
  String? get note => _note;

  bool get isReady => _ready;

  /// 初始化：解析模型路径并起离线引擎
  ///
  /// 任何失败都不抛异常 —— 校正器是可选增强，失败就当没这个功能。
  /// [npu]：是否请求 NNAPI 后端（失败由引擎侧自动回退 CPU）。
  Future<bool> initialize({
    String language = 'ja',
    bool npu = false,
  }) async {
    await dispose();
    // v0.40.0：按语种选模型（日语 → ReazonSpeech 专用）。
    // 若专用模型未下载，回退 SenseVoice 再试一次。
    final preferred = specForLanguage(language);
    if (await _tryInit(preferred, language)) return true;
    if (preferred.engineId != ModelCatalog.senseVoiceEngine.engineId) {
      if (await _tryInit(ModelCatalog.senseVoiceEngine, language)) return true;
    }
    _note = '二遍校正未启用：${preferred.label} 模型未就绪';
    log('[SecondPass] $_note', name: 'SecondPass');
    return false;
  }

  /// 尝试用指定 spec 起校正引擎（v0.40.0）
  Future<bool> _tryInit(AsrEngineSpec target, String language) async {
    try {
      final engine = SherpaOfflineASREngine(target);
      await engine.initialize(
        language: language,
        // v0.31.0：ASR 计算后端冻结为 CPU（与 _selectASREngine 同一决策，
        // sherpa 预编译库不带 NNAPI，请求 nnapi 只会静默回退）。npu 参数
        // 保留签名兼容，不再生效。
        config: {'asrProvider': 'cpu'},
      );
      _engine = engine;
      spec = target;
      _ready = true;
      _note = '二遍校正已启用：${target.label}';
      log('[SecondPass] $_note', name: 'SecondPass');
      return true;
    } catch (e) {
      log('[SecondPass] ${target.label} 加载失败: $e', name: 'SecondPass');
      return false;
    }
  }

  /// 对一段 PCM 跑一次离线识别，返回更准的文本
  ///
  /// [pcm]：PCM16 单声道 16kHz 小端字节（通常是这一句的音频）。
  /// 返回 null 表示「没有可用结果」（未就绪 / 超时 / 解码为空），
  /// 调用方应保留流式原文。
  ///
  /// 走 [SherpaOfflineASREngine.decodeOnce]：整段一次解码，**不经过**
  /// 离线引擎的「能量切句 + 半句解码」状态机 —— 那条路会把一整句切成
  /// 多条结果，且会打乱它自己的缓冲。
  Future<String?> correct(Uint8List pcm) async {
    final engine = _engine;
    if (!_ready || engine is! SherpaOfflineASREngine) return null;
    if (pcm.length < _bytesPerMs * 200) return null; // <200ms 不值得校正

    // 限制音频长度：只取尾部（这一句的最近部分）
    final maxBytes = maxAudioMs * _bytesPerMs;
    final slice = pcm.length > maxBytes
        ? Uint8List.sublistView(pcm, pcm.length - maxBytes)
        : pcm;

    try {
      final text = await engine.decodeOnce(
        slice,
        timeout: const Duration(milliseconds: correctTimeoutMs),
      );
      if (text == null || text.isEmpty) return null;
      return text;
    } catch (e) {
      log('[SecondPass] 校正失败: $e', name: 'SecondPass');
      return null;
    }
  }

  Future<void> dispose() async {
    _ready = false;
    final engine = _engine;
    _engine = null;
    if (engine != null) {
      try {
        await engine.stop();
        await engine.dispose();
      } catch (e) {
        log('[SecondPass] dispose 失败: $e', name: 'SecondPass');
      }
    }
  }
}
