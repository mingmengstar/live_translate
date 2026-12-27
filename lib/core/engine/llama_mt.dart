/// Llama.cpp 本地翻译引擎（MT）—— **流式字幕专用**
///
/// 基于 `llama_cpp_dart 0.9.0-dev.13` 的 [LlamaEngine]：
/// `LlamaEngine.spawn()` 起一个 worker isolate，模型权重与 KV cache 都活在
/// 那个 isolate 里，主 isolate 只收发事件流。
///
/// ## v0.8.0 重写：从「整句翻译」改成「流式增量译」
///
/// ### 旧实现为什么不可用
///
/// 旧版只在 `isFinal` 时才调用 [translateStream]，等 ASR 吐出一整句再翻。
/// 对实时字幕来说这是根本性错误：
///
/// - 用户说完一整句之前，屏幕上一个字都没有 —— 不叫「实时」；
/// - 换用 StreamRevise 模型后问题更严重：这类模型**必须**在每次
///   ASR 局部更新时被调用，并带上「上一版译文」。只调用一次等于
///   丢掉了它全部的核心能力（前缀保留 + 修订），于是只会输出原文或乱码。
///
/// ### 现在的协议
///
/// 调用方（`TranslationService`）每拿到一次 ASR 文本变化就调用
/// [translateStream]，并通过 [revise] 传入：
///
/// - [text]：本句**当前**的完整识别文本（不是增量片段）；
/// - [previousTranslation]：本句上一版译文（首译时为空）；
/// - [recentSources]：前文若干句的原文（提供上下文，最多 5 句）；
/// - [isFinal]：本句 ASR 是否已定稿。
///
/// 引擎据此渲染模型专属的 StreamRevise 提示词：
///
/// - Hy-MT3 用 `【背景信息】/【待翻译文本】` + 中文语言名 + `状态：进行中|本句结束`
/// - Hy-MT2 用 `[Background Information]/[Source Text]` + 英文语言名
///
/// ### 关键采样参数（来自模型卡，**改动需谨慎**）
///
/// | 参数 | 值 | 原因 |
/// |---|---|---|
/// | `temperature` | **0** | 必须贪心。采样会让相邻两次几乎相同的 ASR 更新产生随机改词，字幕抖动 |
/// | `topK` | **1** | 同上，配合 temperature=0 才是严格贪心 |
/// | `repeatPenalty` | **1.0** | 开惩罚会让模型不敢沿用上一版译文的前缀，反而破坏稳定性 |
///
/// ## 原生库是怎么进 APK 的（曾经的 P0 阻塞，现已解决）
///
/// `0.9.0-dev.12` 走 **native assets 构建钩子**（`hook/build.dart`），自带
/// `native/android/llama-cpp-dart.aar`，内含
/// `jni/arm64-v8a/{libllama,libmtmd,libggml,libggml-base,libggml-cpu}.so`。
///
/// ### ⚠️ ABI 限制（重要）
///
/// 官方那个 AAR **只带 arm64-v8a**。因此：
/// - `arm64-v8a` 的 APK 里有完整的 llama.cpp，真实翻译可用；
/// - `armeabi-v7a` / `x86_64` 的 APK 里**没有**这些 `.so`，
///   本引擎会在 `spawn()` 阶段失败（不崩溃，`engineNote` 会说明）。
library live_translate.core.engine.llama_mt;

import 'dart:async';
import 'dart:developer';
import 'dart:io';

import 'package:llama_cpp_dart/llama_cpp_dart.dart';
import 'package:live_translate/core/i18n/language_registry.dart';
import 'package:live_translate/core/engine/mt_acceleration_backend.dart';
import 'package:live_translate/core/engine/mt_device_probe.dart';
import 'package:live_translate/core/engine/mt_model_params.dart';
import 'package:live_translate/core/service/app_settings.dart';
import 'package:live_translate/core/model/model_catalog.dart'
    show ModelCatalog, MtModelVariant, MtPromptStyle;
import 'package:live_translate/core/model/model_storage.dart';

import 'mt_engine.dart';
import 'mt_compute_loader.dart';

/// 流式翻译请求（比 [MTEngine.translateStream] 多带「修订上下文」）
///
/// 单独定义而不是往接口里加参数，是为了不破坏 `MTEngine` 的通用契约
/// （Mock 引擎仍然只需要 text）。
class StreamTranslateRequest {
  const StreamTranslateRequest({
    required this.text,
    this.quickPass = false,
    this.previousTranslation = '',
    this.previousSource = '',
    this.recentSources = const [],
    this.isFinal = false,
    this.tokenBudget,
  });

  /// 本句**当前**完整识别文本（不是增量片段）
  final String text;

  /// 本句上一版译文；首译时为空串
  ///
  /// 这是 StreamRevise 模型的核心输入 —— 它靠比对这个值来决定
  /// 沿用哪段前缀、改写哪一段。传空等于放弃前缀保留能力。
  final String previousTranslation;

  /// 本句**上一版原文**（也就是上一轮 ASR 的识别文本）；首译时为空串
  ///
  /// ⚠️ 只有 **Hy-MT2** 的模板有 `Previous version of the current source:`
  /// 这个槽位。Hy-MT3 的官方模板**刻意不传上一版原文**（发布卡原文：
  /// 「模板刻意不传入 `上一版原文`，迫使模型直接将 `上一版译文` 与
  /// `【待翻译文本】` 对照，减少错误沿用」），所以 Hy-MT3 渲染时忽略该字段。
  ///
  /// 该字段**绝不能**拿 `previousTranslation` 顶替 —— 那等于告诉模型
  /// 「上一版原文就是这段译文」，前缀对照从输入层就是错的。没有就留空，
  /// 渲染时会整块省略。
  final String previousSource;

  /// 前文若干句的**原文**（最多 5 句），提供跨句上下文
  ///
  /// 只传原文而不传双语对照，是模型卡的建议：迫使模型直接对照
  /// 「上一版译文」与「待翻译文本」，减少错误沿用。
  final List<String> recentSources;

  /// 本句 ASR 是否已定稿
  ///
  /// - `false`（进行中）：只翻译已出现内容，不猜后文，不补句尾标点；
  /// - `true`（本句结束）：保留前缀并补齐结尾标点。
  final bool isFinal;

  /// 轻量快译（v0.14.0 → v0.18.4 强制开启）
  ///
  /// 只用于 **中间结果**（`isFinal == false`）。真机读数表明完整
  /// StreamRevise 模板的首字要 7s 量级，达不到「边识别边出字」。
  ///
  /// 打开后：
  /// - Hy-MT3：省掉【背景信息】长段落与前文上下文块（这两块占了 prompt
  ///   的大头，且对「把这半句译出来」没有贡献）；
  /// - Hy-MT2：直接走官方「整句锚点」短模板，跳过长修订链；
  /// - `previousTranslation` 仍然保留 —— 它是「前缀复用」的唯一输入，
  ///   留着既能稳住措辞，也能让模型少生成一截（反而更快）。
  ///
  /// 定稿（`isFinal == true`）**必须**走完整模板，否则会丢掉
  /// StreamRevise 的补全标点 / 前缀修订能力。
  ///
  /// v0.18.4：默认值改为 true，中间结果**强制**走 quickPass。
  final bool quickPass;

  /// 本次生成的 token 上限覆盖（null = 用引擎默认 `_maxTokens`）
  ///
  /// 中间结果只需要覆盖「已经说出来的那半句」，按原文长度收紧就能
  /// 显著缩短生成时间。上限本身仍由调用方夹取，引擎不再二次判断。
  final int? tokenBudget;

  bool get isEmpty => text.trim().isEmpty;
}

/// 本次翻译被 [LlamaMTEngine.cancel] 中断
///
/// **不是错误**：实时字幕的正常节奏就是「ASR 每 ~300ms 更新一次，
/// 每次都用更新的文本取消上一次推理」。所以它必须与真正的翻译失败区分开，
/// 否则用户会看到满屏「翻译错误」日志，而且半截结果可能被当成有效译文
/// 写进译文链，污染下一轮的 previousTranslation。
///
/// 上层（`TranslationService._translateCurrentSentence`）应当静默吞掉它。
class TranslationCancelledException implements Exception {
  const TranslationCancelledException();

  @override
  String toString() => '翻译已取消（被更新的一次识别结果打断）';
}

/// NPU 运行状态（v0.22.0 监控面板用）
///
/// 为什么需要单独一个枚举：`computeBackend` 字符串只能说明「模型被
/// 分配到了哪个设备」，**不能**说明算子是否真的在该设备上执行。
/// ggml-backend 的调度器会把不支持的算子回落到 CPU，而这一过程在 Dart 侧
/// 完全不可见 —— 只能通过推理速度间接判断。
enum MtNpuStatus {
  /// 用户没有请求 NPU（当前是 CPU 模式），与 NPU 无关
  notRequested,

  /// 请求了 NPU 且推理速度达到预期，算子确实在 NPU 上跑
  active,

  /// 请求了 NPU，但推理速度与 CPU 相当 —— 算子大概率回落到了 CPU
  suspectedFallback,

  /// 加载阶段就失败了，已明确回退 CPU（`fallbackReason` 里有原因）
  fallback,
}

/// 单次推理的性能采样（v0.22.0 NPU 监控用）
///
/// `llama_cpp_dart 0.9.0-dev.13` 的 isolate 协议没有透出
/// `llama_perf_context`（只有直连 `LlamaContext.perf()` 才有），所以
/// 这里用「`DoneEvent.generatedCount` ÷ 首 token 之后的墙钟时间」
/// 自行计算 decode 速度。它不是原生计数器，但对「NPU 到底有没有在跑」
/// 这个问题足够灵敏：真机 CPU 与 NPU 的 decode 速度差 1.3~2 倍。
class MtInferencePerf {
  const MtInferencePerf({
    required this.generatedTokens,
    required this.decodeMs,
    required this.prefillMs,
  });

  /// 本次推理生成的 token 数（来自 `DoneEvent.generatedCount`）
  final int generatedTokens;

  /// 首 token 之后的墙钟时间（毫秒）
  final int decodeMs;

  /// 首 token 之前的墙钟时间（毫秒），近似 prefill
  final int prefillMs;

  /// decode 速度（token/s）；没有有效样本时为 null
  double? get tokensPerSecond {
    if (decodeMs <= 0 || generatedTokens <= 0) return null;
    // generatedCount 含首 token，而 decodeMs 不含首 token 之前的等待，
    // 所以分子要减 1 才与分母的口径一致。
    final n = generatedTokens - 1;
    if (n <= 0) return null;
    return n * 1000.0 / decodeMs;
  }
}

/// Llama.cpp 本地翻译引擎
class LlamaMTEngine implements MTEngine {
  /// 引擎稳定标识（持久化 / UI 选项用）
  static const String kEngineId = 'llama_mt';

  /// 上下文里保留的前文句数上限
  ///
  /// ## v0.9.2：从 5 句降到 3 句
  ///
  /// 模型卡建议「最多 5 句」，但那是**质量上限**，不是实时性上限。
  ///
  /// StreamRevise 每轮都要把完整 prompt 重新 prefill（模型是无状态的，
  /// 每轮 `session.clear()` 后重传）。5 句原文在中文里约 100~150 字，
  /// 加上背景说明、上一版原文、上一版译文，整段 prompt 可达 400+ 字 ≈
  /// 300+ token。1.8B 模型在手机 4 线程上的 prefill 速度约
  /// 100~200 token/s —— 光 prefill 就要 1.5~3 秒。
  ///
  /// 用户报的「翻译延迟比较长」主要就是这一段，**不是** decode 慢。
  ///
  /// 3 句仍然能给出跨句语境（代词指代、话题延续通常只需要前 1~2 句），
  /// 但能把 prefill 直接砍掉约 40%。真正需要长上下文的场合极少，
  /// 而「每句都多等 1 秒」是每句都付的代价。
  static const int maxContextSentences = 2; // v0.26.0: 3->2 缩短 prefill

  @override
  String get engineId => kEngineId;

  @override
  String get displayName => 'Hy-MT 流式本地翻译';

  @override
  bool isInitialized = false;

  @override
  bool isRunning = false;

  @override
  String sourceLanguage = 'en';

  @override
  String targetLanguage = 'ja';

  /// 支持的语言对（中日英 6 个方向）
  @override
  final List<LanguagePair> supportedLanguagePairs = LanguageRegistry.mtPairs;

  // ---------------------------------------------------------------------------
  // 运行期状态
  // ---------------------------------------------------------------------------

  /// worker isolate 句柄（内部持有 native 模型与 context）
  LlamaEngine? _engine;

  /// 复用的会话（持有 token 历史与 KV 游标）
  EngineSession? _session;

  /// 模型权重绝对路径（initialize 时解析）
  String? _modelPath;

  /// 当前正在消费的事件流订阅（用于 cancel）
  StreamSubscription<GenerationEvent>? _activeSub;

  /// 当前这一次生成的「完成信号」
  ///
  /// 为什么要有它：`sub.cancel()` **不会**触发 `onDone`，所以取消之后
  /// `await done.future` 会永久挂住 —— 表现是 `isRunning` 卡在 true、
  /// `_activeSub` 不清空，下一条请求还会撞上仍在 worker 里跑的上一次推理
  /// （`session.clear()` 与 KV cache 冲突）。
  ///
  /// 所以 `cancel()` 必须主动把它 complete 掉，让 `translateStreamRevise`
  /// 的 `finally` 有机会跑完。
  Completer<void>? _activeDone;

  /// 当前这一次生成的「整体结束」信号（含 finally 收尾）
  ///
  /// 新请求进来时要先 `await` 它，确保上一次真正收尾（订阅已取消、
  /// `session` 已空闲），再执行 `session.clear()`。
  Future<void>? _inflight;

  /// 流式累加缓冲
  final StringBuffer _buffer = StringBuffer();

  /// 最近一次错误说明（UI 可展示）
  String? _lastError;

  /// 实际加载所用的计算设备（NPU、CPU 或尚未加载）。
  String? _activeComputeBackend;
  MtAccelerationBackend? _requestedComputeBackend;
  String? _fallbackReason;

  /// 最近一次采到的原生 perf 计数（v0.22.0 NPU 监控用）
  ///
  /// `llama_perf_context` 记录的是「从上一次 reset 到现在」的累计值，
  /// 所以每次推理结束后采一次、再 reset，才能得到「这一次推理」的真实数字。
  MtInferencePerf? _lastPerf;

  /// 最近一次推理的原生性能计数（token/s、prefill 耗时等）
  ///
  /// 这是 NPU 是否真在跑的**最直接证据**：`computeBackend` 只说明
  /// 「模型被分配到了哪个设备」，而 token/s 说明「它到底跑得多快」。
  /// 若 NPU 已启用但速度与 CPU 相当甚至更慢，就说明算子实际回落到了 CPU。
  MtInferencePerf? get lastPerf => _lastPerf;

  /// 累计推理次数（诊断用）
  int _inferenceCount = 0;

  /// 已完成的推理次数（供监控面板显示「采样 N 次」）
  int get inferenceCount => _inferenceCount;

  /// 累计 perf 计数（跨多次推理求平均，比单次更稳）
  double _totalEvalMs = 0;
  int _totalGenTokens = 0;
  double _totalPromptMs = 0;
  int _totalPromptTokens = 0;

  /// 累计平均生成速度（token/s）；没有样本时为 null
  double? get averageTokensPerSecond {
    if (_totalEvalMs <= 0 || _totalGenTokens <= 0) return null;
    return _totalGenTokens * 1000.0 / _totalEvalMs;
  }

  /// 累计平均 prefill 速度（token/s）；没有样本时为 null
  double? get averagePromptTokensPerSecond {
    if (_totalPromptMs <= 0 || _totalPromptTokens <= 0) return null;
    return _totalPromptTokens * 1000.0 / _totalPromptMs;
  }

  /// 生成速度明显低于 CPU 时，说明 NPU 没有真正生效
  ///
  /// ## 判据
  ///
  /// 真机数据（2026-12-09，v0.16.5，Snapdragon 8 Elite）：
  /// - CPU 7 线程：decode ≈ 6~9 token/s；
  /// - Hexagon NPU：decode ≈ 9~12 token/s（约 1.3~2 倍）。
  ///
  /// 所以 NPU 下的 decode 若**低于 8 token/s**，基本可以判定算子回落到了 CPU。
  /// 这不是硬阈值（会随模型量化、上下文长度浮动），所以这里只做「疑似」判定，
  /// 并把真实数字一起显示，让用户自己判断。
  static const double npuExpectedMinTokensPerSecond = 8.0;

  /// NPU 状态判定（供监控面板使用）
  ///
  /// ## 三种结论
  ///
  /// - [MtNpuStatus.notRequested]：用户没选 NPU，与 NPU 无关；
  /// - [MtNpuStatus.active]：请求了 NPU 且推理速度达到预期；
  /// - [MtNpuStatus.suspectedFallback]：请求了 NPU 但速度与 CPU 相当，
  ///   算子大概率回落到了 CPU；
  /// - [MtNpuStatus.fallback]：加载阶段就失败了，已明确回退 CPU。
  MtNpuStatus get npuStatus {
    if (_requestedComputeBackend != MtAccelerationBackend.hexagonNpu) {
      return MtNpuStatus.notRequested;
    }
    if (_fallbackReason != null) return MtNpuStatus.fallback;
    final tps = averageTokensPerSecond;
    if (tps == null) return MtNpuStatus.active;
    return tps < npuExpectedMinTokensPerSecond
        ? MtNpuStatus.suspectedFallback
        : MtNpuStatus.active;
  }

  /// 清空累计 perf 计数（切换引擎 / 手动重置时用）
  void resetPerf() {
    _lastPerf = null;
    _inferenceCount = 0;
    _totalEvalMs = 0;
    _totalGenTokens = 0;
    _totalPromptMs = 0;
    _totalPromptTokens = 0;
  }

  /// 已加载的加速设备列表，仅表示 runtime 可用，不代表每个算子都由其执行。
  List<String> _availableAccelerators = const <String>[];

  String? get activeComputeBackend => _activeComputeBackend;
  List<String> get availableAccelerators => _availableAccelerators;

  /// 模型是否真的加载成功
  bool _modelReady = false;

  /// 取消标记（stop / 新请求打断旧请求）
  bool _cancelled = false;

  /// 单次生成最多产出多少 token（可在 config 覆盖）
  ///
  /// 160 与模型卡示例一致：一句字幕远用不到更多，设小一点能让
  /// 模型更早停下，减少无效 decode 的延迟。
  int _maxTokens = 160;

  /// 采样参数：**严格贪心**
  ///
  /// 这三个值直接来自模型卡，不要「顺手优化」：
  /// - `temperature: 0`：采样会让相邻两次近似相同的 ASR 更新产生随机改词；
  /// - `topK: 1`：配合 temperature=0 才是严格贪心；
  /// - `repeatPenalty: 1.0`：**不能开惩罚**。StreamRevise 的正常行为就是
  ///   大量沿用上一版译文（重复），开惩罚会逼模型换词，字幕反而乱跳。
  SamplerParams _sampler = const SamplerParams(
    temperature: 0,
    topK: 1,
    topP: 1.0,
    repeatPenalty: 1.0,
  );

  /// 提示词模板（由 config / 模型规格决定）
  MtPromptStyle _promptStyle = MtPromptStyle.hyMt3Stream;

  /// 当前使用的提示词模板（诊断用）
  MtPromptStyle get promptStyle => _promptStyle;

  /// 权重与提示词模板不匹配的说明（null 表示一致）
  ///
  /// 两个 StreamRevise 模型的模板互不兼容：用 A 的模板喂 B 的权重
  /// 不报错，只会输出原文 / 乱码 / 无限重复。一旦检测到不一致就在这里留话，
  /// 让上层能直接告诉用户「你选的模型没下载」。
  String? _modelVariantMismatch;

  /// 权重与提示词模板不匹配的说明（不一致时非 null）
  String? get modelVariantMismatch => _modelVariantMismatch;

  /// 由**当前模板风格**反推模型变体
  ///
  /// 模板风格才是真正喂给模型的东西，所以以它为准反查变体，
  /// 再取该变体的确切文件名。这样即使调用方只传了 `promptStyle`，
  /// 也能保证「加载的权重」与「使用的模板」属于同一个模型。
  ///
  /// ⚠️ 当模板风格是 `plamo3Pfml` 时无法唯一确定变体：
  /// 0.8B 与 2B 共用同一套 PFML3 格式。此时以**实际加载的文件名**为准
  /// （见 [_loadedVariant]），没有记录才退回 0.8B。
  MtModelVariant get variantFromStyle {
    if (_promptStyle == MtPromptStyle.plamo3Pfml) {
      return _loadedVariant ?? MtModelVariant.plamo3Translate08b;
    }
    return switch (_promptStyle) {
      MtPromptStyle.hyMt2Stream => MtModelVariant.hyMt2StreamRevise,
      MtPromptStyle.hyMt3Stream => MtModelVariant.hyMt3StreamRevise,
      MtPromptStyle.gemmaChat => MtModelVariant.translateGemma4b,
      MtPromptStyle.qwenChat => MtModelVariant.indexTranslate2b,
      // 上面已提前返回，这里只为满足穷尽检查
      MtPromptStyle.plamo3Pfml => MtModelVariant.plamo3Translate08b,
    };
  }

  /// 实际加载的权重对应的变体（由文件名反推，null 表示还未加载）
  ///
  /// 不能只靠 [MtPromptStyle] 反推：PLaMo 0.8B 与 2B 模板相同，
  /// 光看模板风格会把 2B 权重误判成 0.8B，进而把用户的选择覆盖回去。
  MtModelVariant? _loadedVariant;

  /// 由权重文件名反推变体（认不出返回 null）
  static MtModelVariant? _variantFromFileName(String fileName) {
    switch (fileName) {
      case 'hy-mt2-1.8b-stream-revise-q4_k_m.gguf':
        return MtModelVariant.hyMt2StreamRevise;
      case 'hy-mt3-1.8b-stream-revise-q4_k_m.gguf':
        return MtModelVariant.hyMt3StreamRevise;
      case 'plamo-3-translate-0.8b-q4_k_m.gguf':
        return MtModelVariant.plamo3Translate08b;
      case 'plamo-3-translate-2b-q4_k_m.gguf':
        return MtModelVariant.plamo3Translate2b;
      case 'translategemma-4b-it-q4_k_m.gguf':
        return MtModelVariant.translateGemma4b;
      case 'index-translate-2b-q4_k_m.gguf':
        return MtModelVariant.indexTranslate2b;
    }
    return null;
  }

  /// 仅测试注入用：直接指定模板风格
  ///
  /// 真实路径由 [initialize] 的 `config['promptStyle']` 设置（值来自
  /// `ModelCatalog.mtSpec(variant).promptStyle`）。测试无法走 [initialize]
  /// （它会真的去加载 1GB 权重），所以留这个入口来验证「两套模板不能混用」。
  void debugSetPromptStyle(MtPromptStyle style) {
    _promptStyle = style;
  }

  static MtAccelerationBackend _mtAccelerationFromConfig(Object? value) {
    if (value is MtAccelerationBackend) return value;
    if (value is String) {
      for (final backend in MtAccelerationBackend.values) {
        if (backend.name == value) return backend;
      }
    }
    return MtAccelerationBackend.cpu;
  }

  Future<LlamaEngine> _spawnEngine({
    required ContextParams contextParams,
    required MtAccelerationBackend backend,
    List<String> devices = const <String>[],
  }) async {
    final modelParams = buildMtModelParams(
      path: _modelPath!,
      backend: backend,
      devices: devices,
    );
    log(
      '[LlamaMT] 准备加载: backend=${backend.name} '
      'gpuLayers=${modelParams.gpuLayers} '
      'splitMode=${modelParams.splitMode.name} '
      'mainGpu=${modelParams.mainGpu} devices=${modelParams.devices}',
      name: 'LlamaMT',
    );

    // Future.timeout does not cancel spawn. Dispose a late result so it cannot
    // leak an isolate or overwrite a CPU fallback that has already loaded.
    var expired = false;
    final pending =
        LlamaEngine.spawn(
          modelParams: modelParams,
          contextParams: contextParams,
        ).then((engine) async {
          if (expired) {
            await engine.dispose();
            throw TimeoutException('翻译模型加载已超时，迟到资源已释放');
          }
          return engine;
        });
    try {
      return await pending.timeout(
        const Duration(seconds: 90),
        onTimeout: () {
          expired = true;
          throw TimeoutException('翻译模型加载超时（90s）');
        },
      );
    } catch (error, stack) {
      Error.throwWithStackTrace(
        StateError('${backend.name} 引擎加载失败: $error'),
        stack,
      );
    }
  }

  // 获取器
  bool get isModelReady => _modelReady;

  String? get lastError => _lastError;

  String? get modelPath => _modelPath;

  /// 当前平台是否可能有 llama.cpp 原生库
  static bool get isNativeLibraryExpected => Platform.isAndroid;

  // ---------------------------------------------------------------------------
  // 生命周期
  // ---------------------------------------------------------------------------

  /// 加载权重并起 worker isolate
  @override
  Future<void> initialize({
    String? modelPath,
    String sourceLang = 'en',
    String targetLang = 'ja',
    Map<String, dynamic> config = const {},
  }) async {
    sourceLanguage = sourceLang;
    targetLanguage = targetLang;

    // 0) 提示词模板：两个 StreamRevise 模型格式不兼容，必须显式指定
    final styleName = config['promptStyle'] as String?;
    _promptStyle = switch (styleName) {
      'hyMt2Stream' => MtPromptStyle.hyMt2Stream,
      'hyMt3Stream' => MtPromptStyle.hyMt3Stream,
      'plamo3Pfml' => MtPromptStyle.plamo3Pfml,
      'gemmaChat' => MtPromptStyle.gemmaChat,
      'qwenChat' => MtPromptStyle.qwenChat,
      _ => _promptStyle,
    };

    // 1) 解析权重路径
    //
    // ## 必须按「所选变体」解析（P0，译文乱码/重复的根因之一）
    //
    // `resolveMtModelPath()` 旧实现返回目录里**第一个** `.gguf`。
    // 当目录同时存在 Hy-MT2 与 Hy-MT3 两个权重时，用户选的变体
    // （决定 `_promptStyle`）和实际加载的权重可能**不是同一个模型**，
    // 于是用 A 的模板喂 B 的权重 —— 不报错，只输出原文/乱码/无限重复。
    //
    // 所以这里把「该变体对应的确切文件名」传给存储层，
    // 并在加载后校验一次，把不匹配状态明确记录下来。
    final expectedMtFileName =
        (config['mtFileName'] as String?) ??
        ModelCatalog.mtFileFor(variantFromStyle).fileName;

    _modelPath =
        (config['modelPath'] as String?) ??
        (modelPath != null && modelPath.trim().isNotEmpty
            ? modelPath.trim()
            : await ModelStorage.instance.resolveMtModelPath(
                expectedFileName: expectedMtFileName,
              ));

    if (_modelPath == null || _modelPath!.isEmpty) {
      _lastError = '未检测到翻译模型（*.gguf）';
      throw StateError(_lastError!);
    }

    // 记录实际加载的文件名，并和所选变体比对。
    // **不再硬抛错**：若不一致，自动回落到实际加载的权重对应的模板，
    // 并同步持久化 mtVariant，下次启动直接用匹配组合。
    final loadedFileName = _modelPath!.split(Platform.pathSeparator).last;
    // 实际加载的变体以文件名为准（PLaMo 0.8B / 2B 模板相同，只看模板分不出来）
    _loadedVariant = _variantFromFileName(loadedFileName);
    if (loadedFileName != expectedMtFileName) {
      // 根据实际文件名反推变体，同步 _promptStyle
      final actualVariant = _loadedVariant ?? variantFromStyle;
      _promptStyle = ModelCatalog.mtSpec(actualVariant).promptStyle;
      _modelVariantMismatch =
          '所选模型（$expectedMtFileName）未下载，已自动切换到实际存在的 $loadedFileName '
          '（${ModelCatalog.mtSpec(actualVariant).label}）。模板已同步，下次启动将直接使用此组合。';
      log(
        '[LlamaMT] 权重与提示词模板不匹配，自动回落: '
        '期望=$expectedMtFileName 实际=$loadedFileName -> ${_promptStyle.name}',
        name: 'LlamaMT',
      );
    } else {
      _modelVariantMismatch = null;
    }

    // 2) 上下文参数 —— 首字延迟与正确性的平衡（v0.18.4 重构）
    //
    // - nCtx 512：实测完整 prompt 在 3 句上下文时约 300-350 token，512 留足余量；
    //   从 768 降到 512 可把 prefill 显存/耗时再砍 ~30%。若真机仍超标，可再降到 384。
    // - nBatch / nUbatch 512：prefill 跨核更充分。
    // - nThreads 7 / nThreadsBatch 7：8 核留 1 核给 UI/ASR/VAD，prefill 线性受益线程数。
    // - flashAttn auto：交给 llama.cpp 决定。
    // v0.26.0：nCtx 512→384、nThreads 7→6。
    //
    // - nCtx 384：中间态已不带 context 块，实际 prompt + 输出峰值约 200~300
    //   token；KV cache 小一圈能省内存带宽，decode 更快。
    // - nThreads 6：8 核留 2 核给 ASR isolate / UI。7 线程时 MT 一直占满
    //   CPU，ASR 的识别结果延迟反而拖长了首字。
    //
    // v0.30.0：nCtx 384→512 回补。
    //
    // 384 的余量在用「超长句」时会吃光：一句中文 150 字 ≈ 200+ token，
    // 加上 Hy-MT3 完整模板（背景说明 ~50 token）+ 前文 2 句 + 上一版译文，
    // prompt 轻松超过 384 → KV 溢出 → context shift（真机表现为「卡一下」），
    // 被截断的 prompt 会让模型输出失控，且失控译文被后续轮次沿用 → 「之后全错」。
    // 512 使模板 + 120 字原文 + 输出 160 token 仍有余量；
    // 同时 buildPrompt 侧也加了输入夹取（_clampRequestToBudget）双保险。
    final contextParams = ContextParams(
      nCtx: (config['nCtx'] as num?)?.toInt() ?? 512,
      nBatch: 512,
      nUbatch: 512,
      nThreads: (config['nThreads'] as num?)?.toInt() ?? 6,
      nThreadsBatch: (config['nThreads'] as num?)?.toInt() ?? 6,
      flashAttn: FlashAttention.auto,
    );

    _maxTokens = (config['maxTokens'] as num?)?.toInt() ?? 160;

    // 采样参数：允许测试覆盖，但默认必须是模型卡推荐值
    final temperature = (config['temperature'] as num?)?.toDouble() ?? 0;
    final topK = (config['topK'] as num?)?.toInt() ?? 1;
    _sampler = SamplerParams(
      temperature: temperature,
      topK: topK,
      topP: 1.0,
      repeatPenalty: (config['repeatPenalty'] as num?)?.toDouble() ?? 1.0,
    );

    // NPU 仅在用户明确选择时，先在 Isolate 枚举再选择精确的 HTP 设备。
    final requestedBackend = _mtAccelerationFromConfig(
      config['mtAcceleration'] ?? AppSettingsStore.instance.mtAcceleration.name,
    );
    String? nativeLogPath;
    try {
      // stderr capture and native device enumeration both run off the UI
      // isolate; capture first so even the initial backend logs are preserved.
      if (Platform.isAndroid) {
        try {
          nativeLogPath = '${Directory.systemTemp.path}/llama_mt_native.log';
          await File(nativeLogPath).writeAsString(
            'MT native load diagnostics: '
            'UTC ${DateTime.now().toUtc().toIso8601String()}\n',
          );
          await captureMtNativeLogFile(nativeLogPath);
          log('[LlamaMT] 原生错误日志路径: $nativeLogPath', name: 'LlamaMT');
        } catch (error) {
          // Preserve model initialization even when filesystem diagnostics
          // cannot be enabled. The caught native load error remains visible.
          log('[LlamaMT] 无法启用原生日志文件: $error', name: 'LlamaMT');
        }
      }

      final loaded = await loadMtCompute<LlamaEngine>(
        requested: requestedBackend,
        enumerateDevices: probeMtComputeDevices,
        spawn: (backend, devices) async {
          final nativeLogTarget = nativeLogPath;
          if (nativeLogTarget != null) {
            try {
              await File(nativeLogTarget).writeAsString(
                '\n--- ${backend.name} loader ---\n',
                mode: FileMode.append,
              );
            } catch (error) {
              log('[LlamaMT] 无法记录原生加载阶段: $error', name: 'LlamaMT');
            }
          }
          return _spawnEngine(
            contextParams: contextParams,
            backend: backend,
            devices: devices,
          );
        },
        hasRequestedNpu: (engine, deviceName) => engine.devices.any(
          (device) =>
              device.name == deviceName &&
              requestedBackend.matchesHexagonDevice(
                name: device.name,
                registryName: device.registryName,
              ),
        ),
        prepare: (engine) async {
          _engine = engine;
          _session = await engine.createSession();
        },
        dispose: (engine) async {
          // Includes session cleanup if creation succeeded partially.
          _engine = engine;
          await _teardownQuietly();
        },
      );
      _engine = loaded.runtime;
      if (nativeLogPath != null) {
        try {
          await redirectMtNativeStderrToNull();
          if (loaded.fallbackReason == null) {
            final nativeLogFile = File(nativeLogPath);
            if (await nativeLogFile.exists()) await nativeLogFile.delete();
          }
        } catch (diagnosticError) {
          log('[LlamaMT] 无法结束原生诊断捕获: $diagnosticError', name: 'LlamaMT');
        }
      }
      _activeComputeBackend = loaded.description;
      _requestedComputeBackend = requestedBackend;
      _fallbackReason = loaded.fallbackReason;
      if (loaded.fallbackReason != null && nativeLogPath != null) {
        _fallbackReason =
            '${loaded.fallbackReason}；原生 loader 日志保留于 $nativeLogPath';
      }
      _availableAccelerators = _engine!.devices
          .where((device) => device.type != BackendDeviceType.cpu)
          .map((device) => '${device.name}/${device.registryName}')
          .toList(growable: false);
      _lastError = null;
      log(
        '[LlamaMT] 计算设备: requested=${requestedBackend.label} '
        'loaded=$_activeComputeBackend available=$_availableAccelerators',
        name: 'LlamaMT',
      );

      _modelReady = true;
      isInitialized = true;
      log(
        '[LlamaMT] 模型已加载: $_modelPath '
        '(backend=$_activeComputeBackend, nCtx=${contextParams.nCtx}, '
        'threads=${contextParams.nThreads}, maxTokens=$_maxTokens, '
        'temp=$temperature, topK=$topK, style=${_promptStyle.name})',
        name: 'LlamaMT',
      );
    } catch (e, s) {
      _lastError = _describeLoadFailure(e, nativeLogPath: nativeLogPath);
      log('[LlamaMT] 初始化失败: $e\n$s', name: 'LlamaMT');
      if (nativeLogPath != null) {
        try {
          await redirectMtNativeStderrToNull();
          final nativeLogFile = File(nativeLogPath);
          if (await nativeLogFile.exists()) {
            final nativeLog = await nativeLogFile.readAsString();
            if (nativeLog.isNotEmpty) {
              _lastError = '$_lastError\n原生加载日志:\n$nativeLog';
            }
          }
        } catch (diagnosticError) {
          log('[LlamaMT] 无法读取原生加载日志: $diagnosticError', name: 'LlamaMT');
        }
      }
      _modelReady = false;
      isInitialized = false;
      await _teardownQuietly();
      throw StateError(_lastError!);
    }
  }

  /// 把底层异常翻译成用户能看懂的一句话
  String _describeLoadFailure(Object e, {String? nativeLogPath}) {
    final text = e.toString();
    final looksLikeMissingNative =
        text.contains('libllama.so') ||
        text.contains('libmtmd.so') ||
        text.contains('failed to open') ||
        text.contains('DynamicLibrary');

    if (looksLikeMissingNative) {
      return '翻译原生库加载失败（libllama.so / libmtmd.so；APK 需包含 arm64-v8a 原生库）：$e';
    }
    final phase = text.contains('CPU 加载失败')
        ? 'CPU 原生模型加载失败'
        : text.contains('NPU 加载或会话创建失败')
        ? 'Hexagon NPU 原生模型加载失败'
        : text.contains('probe failed')
        ? '加速设备探测失败'
        : '翻译模型加载失败';
    final diagnosticHint = nativeLogPath == null
        ? ''
        : '；原生 loader 日志位于应用私有缓存文件: $nativeLogPath';
    return '$phase: $e$diagnosticHint';
  }

  // ---------------------------------------------------------------------------
  // 提示词渲染
  // ---------------------------------------------------------------------------

  /// 按 Hy-MT3 StreamRevise 官方模板拼 prompt
  ///
  /// 模板来源：`febilly/Hy-MT3-1.8B-StreamRevise-GGUF` 的 README_CN.md。
  /// 结构刻意与官方一致：
  ///
  /// ```text
  /// 【背景信息】
  /// 这是实时语音字幕翻译：...
  ///
  /// 前文上下文：
  /// {RECENT_SOURCE_1}
  ///
  /// 上一版译文：
  /// {PREVIOUS_TRANSLATION}
  ///
  /// 状态：{STATE}
  ///
  /// 请结合背景信息将以下文本翻译为{TARGET_LANGUAGE}，...
  ///
  /// 【待翻译文本】
  /// {CURRENT_SOURCE}
  /// ```
  ///
  /// 要点：
  /// - `{STATE}` 必须是 `进行中` 或 `本句结束`（中文），写英文不生效；
  /// - 没有前文时**整块省略** `前文上下文：`，不要留空行占位；
  /// - 首译时**整块省略** `上一版译文：`；
  /// - 目标语言用**中文名**（`日语` 而不是 `Japanese`）。
  String _buildHyMt3Prompt(StreamTranslateRequest request, String targetName) {
    // ## 轻量快译分支（v0.14.0）
    //
    // 结构标记与语言名仍然复用 Hy-MT3 官方模板（中文标记 + 中文语言名），
    // 只是砍掉两块「对半句没用、却占了大半 prompt」的内容：
    // 【背景信息】那段说明文字、以及前文上下文列表。
    //
    // 只留下：上一版译文（前缀复用靠它）+ 状态 + 待翻译文本。
    // 这条路径专供中间结果，定稿永远走下面的完整模板。
    if (request.quickPass) {
      final quick = StringBuffer();
      final previous = request.previousTranslation.trim();
      if (previous.isNotEmpty) {
        quick
          ..writeln('上一版译文：')
          ..writeln(previous)
          ..writeln();
      }
      quick
        ..writeln('状态：进行中')
        ..writeln()
        ..writeln(
          '请将以下文本翻译为$targetName，'
          '注意只需要输出翻译后的结果，不要额外解释。',
        )
        ..writeln()
        ..writeln('【待翻译文本】')
        ..write(request.text.trim());
      return quick.toString();
    }
    final buffer = StringBuffer()
      ..writeln('【背景信息】')
      ..writeln(
        '这是实时语音字幕翻译：结合上下文与上一版译文，'
        '尽量沿用仍然正确的前缀；进行中可输出半句且不猜后文，'
        '本句结束时补全结尾。',
      );

    if (request.recentSources.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('前文上下文：');
      for (final line in request.recentSources) {
        buffer.writeln(line);
      }
    }

    if (request.previousTranslation.trim().isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('上一版译文：')
        ..writeln(request.previousTranslation.trim());
    }

    buffer
      ..writeln()
      ..writeln('状态：${request.isFinal ? '本句结束' : '进行中'}')
      ..writeln()
      ..writeln(
        '请结合背景信息将以下文本翻译为$targetName，'
        '注意只需要输出翻译后的结果，不要额外解释。',
      )
      ..writeln()
      ..writeln('【待翻译文本】')
      ..write(request.text.trim());

    return buffer.toString();
  }

  /// 按 Hy-MT2 StreamRevise v4 官方模板拼 prompt
  ///
  /// 模板来源：`febilly/Hy-MT2-1.8B-StreamRevise-v4-GGUF` 的 README.md，
  /// 以及 `febilly/Hy-MT2-1.8B-StreamRevise-v4-LoRA` 的
  /// 「Copy-paste renderer」。本实现逐行对齐该 renderer。
  ///
  /// 与 Hy-MT3 的差异（**不能混用**）：
  ///
  /// - 结构标记是**英文方括号** `[Background Information]` / `[Source Text]`；
  /// - 目标语言用**英文全称**（`Japanese`）；
  /// - 首译走「整句锚点」短模板（模型保留 15% 原生整句样本）；
  /// - 后续更新走带 `Previous version of the current source` 的长模板。
  ///
  /// 官方 renderer 的块顺序与分隔规则（**改动前先对照原文**）：
  ///
  /// ```text
  /// [Background Information]
  /// {block1}
  ///
  /// {block2}
  ///
  /// {block3}
  /// ...
  ///
  /// Please translate the following text from {SOURCE} into {TARGET}, ...
  ///
  /// [Source Text]
  /// {CURRENT_SOURCE}
  /// ```
  ///
  /// - 每个 background 块**都是可选的**，块之间用**一个空行**分隔；
  /// - 顺序固定为：前文上下文 → 上一版原文 → 上一版译文 → 稳定性规则；
  /// - `Previous version of the current source` 与
  ///   `Previous translation of the current source` 是**两个不同字段**，
  ///   绝不能拿同一个值填两遍（那会让模型以为译文就是原文，前缀对照失效）。
  String _buildHyMt2Prompt(StreamTranslateRequest request, String targetName) {
    // ## 轻量快译分支（v0.14.0）
    //
    // 走官方「整句锚点」短模板（模型原生保留的 15% 整句样本形态），
    // 不携带任何 background 块。这是 Hy-MT2 官方 renderer 里
    // 三种合法输入形态之一，不是自创格式。
    //
    // 代价：没有「上一版译文」可对齐，前缀复用退化为纯翻译。
    // 这正是中间结果能接受的最小区块：能快 2~3 倍，定稿再由
    // 完整模板补上修订能力。
    if (request.quickPass) {
      return 'Translate the following text from ${_sourceName()} '
          'into $targetName. Note that you should only output the '
          'translated result without any additional explanation:\n\n'
          '${request.text.trim()}';
    }
    final previousSource = request.previousSource.trim();
    final previousTranslation = request.previousTranslation.trim();

    // 首译：三个可选项全空时才走整句锚点短模板。
    //
    // 注意判断条件必须与官方 renderer 完全一致：
    // `if not history and not previous_source and not previous_translation`。
    // 漏判 previousSource 会让「已有上一版原文但还没有译文」的状态误走短模板，
    // 把上一版原文丢掉。
    if (previousSource.isEmpty &&
        previousTranslation.isEmpty &&
        request.recentSources.isEmpty) {
      return 'Translate the following text from ${_sourceName()} '
          'into $targetName. Note that you should only output the '
          'translated result without any additional explanation:\n\n'
          '${request.text.trim()}';
    }

    // 逐块收集，最后用空行拼接 —— 与官方 renderer 的 blocks 列表一致。
    final blocks = <String>[];

    if (request.recentSources.isNotEmpty) {
      // source-only 变体（官方支持的另一种历史块，二者不可混用）
      final lines = request.recentSources.map((line) => line.trim());
      blocks.add('Recent source utterances:\n${lines.join('\n')}');
    }

    if (previousSource.isNotEmpty) {
      blocks.add('Previous version of the current source:\n$previousSource');
    }

    if (previousTranslation.isNotEmpty) {
      blocks.add(
        'Previous translation of the current source:\n$previousTranslation',
      );
    }

    // 稳定性规则块：官方 renderer 默认恒开（stability_rule=True）
    blocks.add(
      'When the source meaning has not changed, preserve the still-correct '
      'prefix of the previous translation whenever possible. When content is '
      'added or corrected, accuracy and completeness take priority.',
    );

    return '[Background Information]\n'
        '${blocks.join('\n\n')}\n\n'
        'Please translate the following text from ${_sourceName()} '
        'into $targetName, taking the provided background information '
        'into consideration.\n\n'
        '[Source Text]\n'
        '${request.text.trim()}';
  }

  String _sourceName() => LanguageRegistry.mtPromptName(sourceLanguage);

  // ---------------------------------------------------------------------------
  // PLaMo 3 Translate（PFML3 结构化文档格式）
  // ---------------------------------------------------------------------------

  /// PLaMo 的语言代码：`zh` → `zh-hans`，其余与项目一致（`en` / `ja`）
  ///
  /// 模型卡明确：简体中文必须写 `zh-hans`（`zh` 不是合法值，会被模板拒绝）。
  String _plamoLangCode(String code) {
    switch (code) {
      case 'zh':
        return 'zh-hans';
      default:
        return code;
    }
  }

  /// 按 PLaMo 3 Translate 官方 PFML3 格式拼 prompt
  ///
  /// 来源：`pfnet/plamo-3-translate-*-GGUF` 的 README「PFML3 Prompt Format」。
  ///
  /// ```text
  /// <|plamo:tag|>dataset<|plamo:msg|>translation
  /// <|plamo:tag|>context<|plamo:msg|>{前文}
  /// <|plamo:tag|>input<|plamo:key|>lang<|plamo:val|>ja<|plamo:msg|>{上一版原文}
  /// <|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>en<|plamo:msg|>{上一版译文}
  /// <|plamo:tag|>input<|plamo:key|>lang<|plamo:val|>ja<|plamo:msg|>{当前原文}
  /// <|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>en<|plamo:msg|>
  /// ```
  ///
  /// ## 与 Hy-MT 的三处硬差异（写错不会报错，只会输出原文 / 乱码）
  ///
  /// 1. **不含换行**：官方原文强调「The actual prompt contains no line breaks」，
  ///    示例里的多行只是 Python 字符串拆行，拼接后是一整行；
  /// 2. **不是 chat 模板**：没有 system / user 角色，也**不能**套
  ///    `wrapAsHyChat()`——那两个 `<｜hy_User｜>` 标记它对不认识；
  /// 3. **BOS 交给 llama.cpp 加**：官方说「do not add it to the beginning」，
  ///    所以这里 `addSpecial` 传 true（与 Hy-MT 相反）。
  ///
  /// ## 历史对（input/output）是「前缀复用」的唯一途径
  ///
  /// PLaMo 没有 Hy-MT 那种「上一版译文」独立槽位，它是把上一轮的
  /// `input`（原文）+ `output`（译文）作为一对塞进文档历史，再写当前
  /// `input` 和空的 `output`。**两者必须成对给**：只给了一半等于给模型
  /// 一段没有对照的历史，反而干扰。
  String _buildPlamo3Prompt(StreamTranslateRequest request) {
    final src = _plamoLangCode(sourceLanguage);
    final tgt = _plamoLangCode(targetLanguage);
    final b = StringBuffer()
      ..write('<|plamo:tag|>dataset<|plamo:msg|>translation');

    // 前文上下文：单块 context。多句用空格拼成一段（此处刻意不放换行）。
    //
    // v0.25.0：中间态（quickPass）**不带 context**。
    // 3 句前文在原文里就是 50~100 字 ≈ 80~150 token，每轮都要重新 prefill，
    // 而中间态显示不到一秒就被下一次 ASR 覆盖 —— 这笔 prefill 是纯浪费。
    // 定稿（isFinal）仍带，保住跨句语境。
    if (!request.quickPass && request.recentSources.isNotEmpty) {
      final context = request.recentSources
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .join(' ');
      if (context.isNotEmpty) {
        b.write('<|plamo:tag|>context<|plamo:msg|>$context');
      }
    }

    // 上一轮原文 + 译文：成对才写（官方「Translation history」形式）
    //
    // 这一对是 PLaMo 唯一的前缀复用途径（它没有独立的「上一版译文」槽位），
    // **中间态也要带** —— 带了模型才能沿用已译好的前缀，反而更省 token。
    final prevSource = request.previousSource.trim();
    final prevTrans = request.previousTranslation.trim();
    if (prevSource.isNotEmpty && prevTrans.isNotEmpty) {
      b.write(
        '<|plamo:tag|>input<|plamo:key|>lang<|plamo:val|>$src'
        '<|plamo:msg|>$prevSource',
      );
      b.write(
        '<|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>$tgt'
        '<|plamo:msg|>$prevTrans',
      );
    }

    // 当前原文 + 空 output（生成起点）
    b.write(
      '<|plamo:tag|>input<|plamo:key|>lang<|plamo:val|>$src'
      '<|plamo:msg|>${request.text.trim()}',
    );
    b.write(
      '<|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>$tgt'
      '<|plamo:msg|>',
    );
    return b.toString();
  }

  /// PLaMo 的停止标记：模型生成到 `<|plamo:tag|>` / `<|plamo:bos|>` 即停
  ///
  /// `llama_cpp_dart 0.9.0-dev.13` 的 `generate()` **没有 stop 参数**
  /// （只有 maxTokens），所以这里在流上自己截断：一旦累计文本里出现
  /// 任一停止标记，保留其之前的部分并提前结束本次生成。
  static const List<String> _plamoStopMarkers = [
    '<|plamo:tag|>',
    '<|plamo:bos|>',
  ];

  /// 当前生成风格使用的停止标记
  ///
  /// `llama_cpp_dart 0.9.0-dev.13` 的 `generate()` 没有 stop 参数，
  /// 所有「模型输出到标记即停」都要靠这里在流上自己截断。
  List<String> get _stopMarkers {
    switch (_promptStyle) {
      case MtPromptStyle.plamo3Pfml:
        return _plamoStopMarkers;
      case MtPromptStyle.gemmaChat:
        return const ['<end_of_turn>', '<eos>', '<start_of_turn>'];
      case MtPromptStyle.qwenChat:
        return const ['<|im_end|>', '<|endoftext|>', '<|im_start|>'];
      case MtPromptStyle.hyMt2Stream:
      case MtPromptStyle.hyMt3Stream:
        return const [];
    }
  }

  /// 若累计文本里出现当前风格的停止标记就把它及之后的内容截掉，返回是否有命中
  ///
  /// token 流可能把一个标记拆成几个 token（`<|plamo:` + `tag` + `|>`），
  /// 因此这里对**累计文本**做整串查找，而不是只看当前 token。
  bool _truncateAtStopMarker() {
    final markers = _stopMarkers;
    if (markers.isEmpty) return false;
    final text = _buffer.toString();
    var cut = -1;
    for (final marker in markers) {
      final idx = text.indexOf(marker);
      if (idx >= 0 && (cut < 0 || idx < cut)) cut = idx;
    }
    if (cut < 0) return false;
    final kept = text.substring(0, cut);
    _buffer
      ..clear()
      ..write(kept);
    return true;
  }

  /// 去掉末尾「只写了一半的停止标记」（`<|plam` 这种）
  ///
  /// 不处理的话，标记的前半截会先上屏再被下一帧抹掉，字幕末尾闪一下乱码。
  String _stripTrailingPartialMarker(String text) {
    for (final marker in _stopMarkers) {
      // 最多回溯 marker.length - 1 个字符，看它是不是 marker 的前缀
      final max = text.length < marker.length - 1
          ? text.length
          : marker.length - 1;
      for (var n = max; n > 0; n--) {
        if (text.endsWith(marker.substring(0, n))) {
          return text.substring(0, text.length - n);
        }
      }
    }
    return text;
  }

  // ---------------------------------------------------------------------------
  // Hy 系列 chat 模板包装（**P0：漏了它模型输出的就是原文或乱码**）
  // ---------------------------------------------------------------------------

  /// Hy-MT2 / Hy-MT3 共用的单轮 user wrapper
  ///
  /// 两个模型的发布卡都明确要求 prompt 必须放在这个包装里，否则等于
  /// 给模型喂了一段「无角色的裸文本」，模型不知道自己是 assistant、
  /// 也不知道该不该只输出译文：
  ///
  /// - Hy-MT3 卡：「GGUF 内已写入标准 `tokenizer.chat_template`…
  ///   同样支持直接调用 `/v1/chat/completions`」
  /// - Hy-MT2 / LoRA 卡：「Use one user turn. `apply_chat_template` handles
  ///   the wrapper; for a raw completion endpoint the exact form is:
  ///   `<｜hy_begin▁of▁sentence｜><｜hy_User｜>{PROMPT}<｜hy_Assistant｜>`」，
  ///   并特别强调「**There is no trailing newline**」
  ///
  /// ### 为什么手工拼、不走 `ChatTemplate.apply`
  ///
  /// `ChatTemplate.apply` 依赖 llama.cpp 对 Jinja 模板的**模式识别**，
  /// 认不出就抛 `ChatTemplateException`（见该类的文档注释）。这两份 GGUF
  /// 的模板格式不在 llama.cpp 的已知列表里，走它等于赌运气。
  ///
  /// 而手工拼是**官方明确给出的 raw completion 形式**，不依赖模式识别：
  /// 三个特殊标记在词表里都是独立 token，`parseSpecial: true` 会正确切开。
  ///
  /// ### 字符码点（**不要手打，容易错**）
  ///
  /// - `｜` = U+FF5C（全角竖线），**不是** ASCII `|`(U+007C)
  /// - `▁` = U+2581（lower one eighth block），**不是**下划线 `_`(U+005F)
  ///
  /// 这两个字符打错不会报错，只会让模型收到一段无法识别的裸文本，
  /// 表现仍然是「输出原文 / 乱码」—— 与本 bug 的原症状完全一样，
  /// 极难二次排查。所以集中在下面这两个常量里，只此一处。
  static const String _hyWrapperBegin =
      '<\uFF5Chy_begin\u2581of\u2581sentence\uFF5C>';

  static const String _hyWrapperUserOpen = '<\uFF5Chy_User\uFF5C>';

  static const String _hyWrapperAssistantOpen = '<\uFF5Chy_Assistant\uFF5C>';

  /// 把裸 prompt 包成单轮 user 对话
  ///
  /// 结尾**不加换行**（模型卡明确要求），最后一个字符是 assistant 起始标记。
  String wrapAsHyChat(String prompt) =>
      '$_hyWrapperBegin$_hyWrapperUserOpen$prompt$_hyWrapperAssistantOpen';

  /// 按当前模板风格渲染 prompt（**已含 chat 包装，可直接喂给 generate**）
  ///
  /// 返回的字符串是完整的、可直接喂给 `EngineSession.generate` 的 prompt：
  /// 内含 `<｜hy_begin▁of▁sentence｜><｜hy_User｜>…<｜hy_Assistant｜>`，
  /// 因此调用 generate 时**必须** `addSpecial: false`（否则会重复加 BOS）。
  String buildPrompt(StreamTranslateRequest request) {
    // v0.30.0：先把输入字段夹到 KV 预算内，再按原样拼模板。
    // （在拼装前夹输入，而不是拼完再裁字符串 —— 后者会把模板标记切碎。）
    return _buildRawPrompt(_clampRequestToBudget(request));
  }

  // prompt 字符预算说明（v0.30.0）：
  // nCtx=512 里同时要装 prompt + 生成输出：输出最多 160 token，
  // 故 prompt 预算 = 512 - 160 - 24（模板/特殊 token 余量）≈ 328 token。
  // 按「1 字符 ≈ 1 token」保守换算取 200 字符为安全上限
  // （中文 1 字 ≈ 1.1~1.3 token，200 字符已接近 260 token）。
  // 正常句子（<100 字）碰不到上限；超长句由下面三个字段级上限夹取。

  /// 单句原文上限（字符）
  static const int _maxTextChars = 120;

  /// 上一版译文的保留上限（字符）—— 保留**前缀**（前缀复用靠它）
  static const int _maxPreviousChars = 60;

  /// 前文上下文每句的保留上限（字符）—— 保留**前缀**（语境靠句首）
  static const int _maxContextLineChars = 40;

  /// 按 KV 预算夹取请求输入（v0.30.0）
  ///
  /// 只动「会被塞进 prompt 的正文」，模板结构完全不变。
  /// 超长句会被截到尾部（最新内容才重要）；previousTranslation / 前文
  /// 保留前缀（前缀复用与语境都靠句首）。
  StreamTranslateRequest _clampRequestToBudget(StreamTranslateRequest r) {
    var text = r.text;
    if (text.length > _maxTextChars) {
      text = text.substring(text.length - _maxTextChars);
    }
    var prev = r.previousTranslation;
    if (prev.length > _maxPreviousChars) {
      prev = prev.substring(0, _maxPreviousChars);
    }
    var prevSrc = r.previousSource;
    if (prevSrc.length > _maxPreviousChars) {
      prevSrc = prevSrc.substring(0, _maxPreviousChars);
    }
    var ctx = r.recentSources;
    if (ctx.isNotEmpty) {
      ctx = ctx
          .map((s) =>
              s.length > _maxContextLineChars
                  ? s.substring(0, _maxContextLineChars)
                  : s)
          .toList(growable: false);
    }
    if (text == r.text &&
        prev == r.previousTranslation &&
        prevSrc == r.previousSource &&
        ctx.length == r.recentSources.length) {
      // 没超限：原样返回（绝大多数情况，零额外分配）
      var unchanged = true;
      for (var i = 0; i < ctx.length; i++) {
        if (ctx[i] != r.recentSources[i]) {
          unchanged = false;
          break;
        }
      }
      if (unchanged) return r;
    }
    return StreamTranslateRequest(
      text: text,
      quickPass: r.quickPass,
      previousTranslation: prev,
      previousSource: prevSrc,
      recentSources: ctx,
      isFinal: r.isFinal,
      tokenBudget: r.tokenBudget,
    );
  }

  String _buildRawPrompt(StreamTranslateRequest request) {
    // PLaMo 3 是 PFML3 文档格式，**不是 chat 对话**：不能套 hy wrapper。
    if (_promptStyle == MtPromptStyle.plamo3Pfml) {
      return _buildPlamo3Prompt(request);
    }
    // v0.26.0：Gemma 3 系（TranslateGemma）与 Qwen 系（Index-Translate）
    // 各有自己的官方 chat 模板，不能套 hy wrapper。
    if (_promptStyle == MtPromptStyle.gemmaChat) {
      return _buildGemmaPrompt(request);
    }
    if (_promptStyle == MtPromptStyle.qwenChat) {
      return _buildQwenPrompt(request);
    }
    final body = switch (_promptStyle) {
      // Hy-MT3 要求中文语言名
      MtPromptStyle.hyMt3Stream => _buildHyMt3Prompt(
        request,
        LanguageRegistry.mtPromptNameZh(targetLanguage),
      ),
      // Hy-MT2 要求英文全称
      MtPromptStyle.hyMt2Stream => _buildHyMt2Prompt(
        request,
        LanguageRegistry.mtPromptName(targetLanguage),
      ),
      // 上面已提前返回，这里只为满足穷尽检查
      MtPromptStyle.plamo3Pfml => _buildPlamo3Prompt(request),
      MtPromptStyle.gemmaChat => _buildGemmaPrompt(request),
      MtPromptStyle.qwenChat => _buildQwenPrompt(request),
    };
    return wrapAsHyChat(body);
  }
  /// 未包装的 prompt 正文（仅诊断 / 测试用，不要喂给模型）
  String buildPromptBody(StreamTranslateRequest request) {
    final clamped = _clampRequestToBudget(request);
    switch (_promptStyle) {
      case MtPromptStyle.hyMt3Stream:
        return _buildHyMt3Prompt(
          clamped,
          LanguageRegistry.mtPromptNameZh(targetLanguage),
        );
      case MtPromptStyle.hyMt2Stream:
        return _buildHyMt2Prompt(
          clamped,
          LanguageRegistry.mtPromptName(targetLanguage),
        );
      case MtPromptStyle.plamo3Pfml:
        return _buildPlamo3Prompt(clamped);
      case MtPromptStyle.gemmaChat:
        return _buildGemmaPrompt(clamped);
      case MtPromptStyle.qwenChat:
        return _buildQwenPrompt(clamped);
    }
  }

  // ---------------------------------------------------------------------------
  // TranslateGemma（Gemma 3 chat 模板）与 Index-Translate（Qwen3 chat 模板）
  // ---------------------------------------------------------------------------

  /// TranslateGemma 语言代码：`zh` → `zh-Hans`（模板语言表两者都有，用 fine 的）
  String _gemmaLangCode(String code) {
    switch (code) {
      case 'zh':
        return 'zh-Hans';
      default:
        return code;
    }
  }

  /// 按 TranslateGemma 官方 chat_template 拼 prompt（gemma3: `<start_of_turn>`）
  ///
  /// 模板逐字对齐 GGUF 内嵌 chat_template：
  /// ```text
  /// <bos><start_of_turn>user
  /// You are a professional {srcName} ({src}) to {tgtName} ({tgt}) translator. ...
  /// Produce only the {tgtName} translation, without any additional explanations
  /// or commentary. Please translate the following {srcName} text into {tgtName}:
  ///
  ///
  /// {text}<end_of_turn>
  /// <start_of_turn>model
  /// ```
  /// `<bos>` 由 llama.cpp 的 addSpecial 自动补（= true）。
  String _buildGemmaPrompt(StreamTranslateRequest request) {
    final src = _gemmaLangCode(sourceLanguage);
    final tgt = _gemmaLangCode(targetLanguage);
    final srcName = LanguageRegistry.mtPromptName(sourceLanguage);
    final tgtName = LanguageRegistry.mtPromptName(targetLanguage);
    return '<start_of_turn>user\n'
        'You are a professional $srcName ($src) to $tgtName ($tgt) '
        'translator. Your goal is to accurately convey the meaning and '
        'nuances of the original $srcName text while adhering to $tgtName '
        'grammar, vocabulary, and cultural sensitivities.\n'
        'Produce only the $tgtName translation, without any additional '
        'explanations or commentary. Please translate the following '
        '$srcName text into $tgtName:\n\n\n'
        '${request.text.trim()}<end_of_turn>\n'
        '<start_of_turn>model\n';
  }

  /// 按 Index-Translate 官方推荐提示词 + Qwen3 chat 模板拼 prompt
  ///
  /// 官方 README（IndexTeam/Index-Translate-2B-GGUF）：
  /// - 提示词：`请将以下文本翻译为{target-language}，直接输出翻译结果，不要进行任何解释。`
  /// - 聊天模板：Qwen3 系 `<|im_start|>user … <|im_end|>\n<|im_start|>assistant\n`
  /// - `enable_thinking: false` 时 assistant 开头带空 think 前缀
  ///   `<think>\n\n</think>\n\n`，这里手工写进去，等价于该模板分支。
  String _buildQwenPrompt(StreamTranslateRequest request) {
    final tgtName = LanguageRegistry.mtPromptNameZh(targetLanguage);
    return '<|im_start|>user\n'
        '请将以下文本翻译为$tgtName，直接输出翻译结果，不要进行任何解释。\n\n'
        '${request.text.trim()}<|im_end|>\n'
        '<|im_start|>assistant\n'
        '<think>\n\n</think>\n\n';
  }

  // ---------------------------------------------------------------------------
  // 翻译
  // ---------------------------------------------------------------------------

  /// 流式翻译（带修订上下文）
  ///
  /// 每收到一个 token 就通过 [onChunk] 上报**累计**文本（不是增量），
  /// 这样上层可以整体替换显示，不必自己拼。
  Future<void> translateStreamRevise({
    required StreamTranslateRequest request,
    required Function(MTChunk) onChunk,
    required Function(MTResult) onComplete,
    required Function(Object error, StackTrace stack) onError,
  }) async {
    if (_session == null || !_modelReady) {
      onError(StateError('LlamaMT 未就绪'), StackTrace.current);
      return;
    }
    // v0.30.0：正在异常重建 session 时，短暂等待恢复完成后重取
    // （否则会拿着刚被 dispose 的旧 session 去 generate）。
    if (_recovering) {
      for (var i = 0; i < 40 && _recovering; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
    final session = _session;
    if (session == null) {
      onError(StateError('LlamaMT 会话恢复中，稍后重试'), StackTrace.current);
      return;
    }
    if (request.isEmpty) {
      onComplete(
        MTResult(
          sourceText: request.text,
          translatedText: '',
          sourceLanguage: sourceLanguage,
          targetLanguage: targetLanguage,
          latency: Duration.zero,
        ),
      );
      return;
    }

    isRunning = true;
    _cancelled = false;
    _buffer.clear();
    final startTime = DateTime.now();

    // NPU 监控采样（v0.22.0）：首 token 时刻与 token 数
    //
    // - `firstTokenAt`：首 token 到达的墙钟时间，`startTime` → `firstTokenAt`
    //   近似 prefill 耗时；
    // - `tokenCount`：由 `DoneEvent.generatedCount` 给出，比累加文本长度可靠。
    DateTime? firstTokenAt;
    var generatedTokens = 0;

    final done = Completer<void>();
    _activeDone = done;
    StreamSubscription<GenerationEvent>? sub;

    // 记录「本次生成整体结束」信号，供下一次请求 await。
    //
    // 这一步是修「cancel 后 await done.future 永久挂住」的关键：
    // 下一次请求先 `await _inflight`，才能保证订阅真的取消了、
    // session 空闲了，再去 `session.clear()`。
    final inflightDone = Completer<void>();
    _inflight = inflightDone.future;

    try {
      // 每句都从干净上下文开始：不清的话 token 历史 + KV 会一路累加，
      // 而且上一句的 KV 会污染当前句的 prefill。
      await session.clear();

      final rawStream = session.generate(
        // buildPrompt() 返回的已经是**完整** prompt：
        // `<｜hy_begin▁of▁sentence｜><｜hy_User｜>{body}<｜hy_Assistant｜>`
        // 已经手工拼好（见 wrapAsHyChat）。所以这里必须 `addSpecial: false`，
        // 否则 tokenizer 会再加一次 BOS，prompt 开头变成两个 BOS token，
        // 模型表现会明显变差。
        //
        // 例外：PLaMo 3（PFML3）的官方提示明确要求「do not add BOS to the
        // prompt, llama.cpp adds it automatically」—— 它的提示词里没有
        // `<|plamo:bos|>` 起始符，所以这一路必须让 tokenizer 自己加。
        //
        // `parseSpecial` 保持默认 true：wrapper 里的三个标记都是词表中的
        // 独立 special token，必须被识别成 token 而不是普通文本。
        prompt: buildPrompt(request),
        // PLaMo（PFML3）与 TranslateGemma 的官方格式要求 llama.cpp 自己补 BOS；
        // Hy-MT / Index（Qwen）的 prompt 里已含完整模板标记，不能再补。
        addSpecial: _promptStyle == MtPromptStyle.plamo3Pfml ||
            _promptStyle == MtPromptStyle.gemmaChat,
        sampler: _sampler,
        // 中间结果可以按原文长度收紧生成预算（见 [StreamTranslateRequest
        // .tokenBudget]）；定稿不传，仍用 `_maxTokens`。
        maxTokens: request.tokenBudget ?? _maxTokens,
      );

      // 单次事件间隔兜底：低端机上 prefill 可能要几秒，
      // 但 20s 都没有新 token 基本就是卡死，必须切断避免 UI 永久转圈。
      //
      // 为什么是 20s 而不是旧的 45s：流式字幕每 300ms 就可能来一次新请求，
      // 一次卡 45s 会把整条字幕链路堵死。宁可丢弃当前这次，让下一次重试。
      final guarded = rawStream.timeout(
        const Duration(seconds: 20),
        onTimeout: (sink) {
          sink.addError(TimeoutException('翻译超时（20s 无新 token）'));
          sink.close();
        },
      );

      sub = guarded.listen(
        (event) {
          if (_cancelled) return;
          switch (event) {
            case TokenEvent():
              _buffer.write(event.text);
              // 采样：首 token 时刻（只记一次）
              firstTokenAt ??= DateTime.now();
              generatedTokens++;
              if (event.text.isEmpty) return;
              // ## PLaMo 3 的停止标记必须自己截（v0.24.0）
              //
              // `llama_cpp_dart 0.9.0-dev.13` 的 generate() 没有 stop 参数，
              // 而 PLaMo 的官方用法是 `stop=["<|plamo:tag|>", "<|plamo:bos|>"]`。
              // 不截的话，模型会把下一个 tag 当正文继续生成到 maxTokens 用光，
              // 字幕尾巴会多出一截无意义内容。
              if (_stopMarkers.isNotEmpty && _truncateAtStopMarker()) {
                if (!done.isCompleted) done.complete();
                // 主动退订：后续 token 已经没意义，继续收只会浪费
                sub?.cancel();
                return;
              }
              // ## 为什么 chunk 也要过 _stripPromptLeakage
              //
              // 这个回调是「边出 token 边上屏」的数据源。以前它是空实现，
              // 泄漏只能在最终结果里被洗掉；现在中间态会直接显示给用户，
              // 一旦模型开头吐了 `【待翻译文本】`，用户会在字幕上看到
              // 半截模板标记再被突然抹掉 —— 观感比不显示还差。
              //
              // 清洗是幂等的：没有标记时原样返回，不会破坏正常文本。
              final partial = _stripPromptLeakage(_buffer.toString());
              if (partial.isEmpty) return;
              // PLaMo：模型逐 token 吐出标记时，末尾可能只到了半截
              // （`<|plam`），先剥掉再上屏，避免字幕尾巴闪一下乱码。
              final visible = _stopMarkers.isNotEmpty
                  ? _stripTrailingPartialMarker(partial)
                  : partial;
              if (visible.isEmpty) return;
              onChunk(
                MTChunk(
                  text: visible,
                  isFinal: false,
                  chunkIndex: _buffer.length,
                ),
              );
            case ShiftEvent():
              log('[LlamaMT] context shifted', name: 'LlamaMT');
            case DoneEvent():
              if (!done.isCompleted) done.complete();
          }
        },
        onError: (Object e, StackTrace st) {
          if (!done.isCompleted) done.completeError(e, st);
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      _activeSub = sub;

      await done.future;

      // 被 cancel() 打断：本次结果作废。
      //
      // 必须走 onError 而不是「直接 return」：
      // 上层是用 `Completer<MTResult?>` 等这个回调的，两个回调都不调
      // 就会让 `await completer.future` 永久挂住 —— 那正是本次要修的
      // 那类 bug 的另一种形态。用专门的 TranslationCancelledException
      // 让上层能区分「被更新的识别结果打断」与「真的翻不出来」。
      if (_cancelled) {
        log('[LlamaMT] 本次生成被取消，丢弃结果', name: 'LlamaMT');
        onError(const TranslationCancelledException(), StackTrace.current);
        return;
      }

      final translatedRaw = _stripPromptLeakage(_buffer.toString().trim());
      // PLaMo：定稿里同样要清掉「只写了一半的停止标记」
      final translated = _stopMarkers.isNotEmpty
          ? _stripTrailingPartialMarker(translatedRaw).trim()
          : translatedRaw;
      final latency = DateTime.now().difference(startTime);

      // NPU 监控：记录本次推理的 decode 速度
      //
      // 只在「真正跑完」时采样：被取消的推理 token 数不完整，会把平均值拉低，
      // 误导「NPU 已回落」的判定。
      _recordInferencePerf(
        startTime: startTime,
        firstTokenAt: firstTokenAt,
        generatedTokens: generatedTokens,
      );

      onComplete(
        MTResult(
          sourceText: request.text,
          translatedText: translated,
          sourceLanguage: sourceLanguage,
          targetLanguage: targetLanguage,
          latency: latency,
        ),
      );
      log(
        '[LlamaMT] "${request.text}" -> "$translated" '
        '(${latency.inMilliseconds}ms, final=${request.isFinal})',
        name: 'LlamaMT',
      );
    } catch (e, s) {
      _lastError = '翻译失败: $e';
      log('[LlamaMT] 翻译失败: $e\n$s', name: 'LlamaMT');
      // llama.cpp worker 的并发闸门：上一轮在原生侧还没退出时不接受新请求。
      // 这不是「翻译失败」，而是「这一次撞车了」。用专门的异常类型透出，
      // 让上层能静默丢弃并等下一次识别结果，而不是往界面甩一条红字。
      if (e.toString().contains('already in flight')) {
        onError(const TranslationCancelledException(), StackTrace.current);
        return;
      }
      // v0.30.0：生成异常（KV 溢出 / context shift 后 taint）→ 重建 session
      //
      // 真机现象：超长句把 KV 撑爆后「卡一下」，之后所有翻译全错。
      // 原因是原生 session 的 KV/游标被破坏后，后续请求即使文本正常，
      // 也在这份坏状态上继续跑（`session.clear()` 只能清 token 历史，
      // 不能修已被 context shift 撕碎的 KV 布局）。
      // 所以异常时把 session 整个扔掉重建：宁多一次 100ms 初始化，
      // 也不要让「之后全错」持续到用户重启 App。
      unawaited(_recoverSessionAfterError());
      onError(e, s);
    } finally {
      _activeSub = null;
      if (identical(_activeDone, done)) _activeDone = null;
      isRunning = false;
      // 通知「本次生成整体结束」：等待方（下一次请求 / dispose）可以往下走了
      if (!inflightDone.isCompleted) inflightDone.complete();
      try {
        await sub?.cancel();
      } catch (_) {
        // 取消本身失败不算错误
      }
    }
  }

  /// 记录一次推理的 decode 速度（v0.22.0 NPU 监控）
  ///
  /// 口径说明：
  /// - `prefillMs` = 首 token 之前的墙钟时间（含排队、tokenize、prefill）；
  /// - `decodeMs` = 首 token 之后到结束的墙钟时间；
  /// - `generatedTokens` 由 `TokenEvent` 计数，含首 token。
  ///
  /// 被取消的推理不调用此方法（调用方已过滤），避免污染平均值。
  void _recordInferencePerf({
    required DateTime startTime,
    required DateTime? firstTokenAt,
    required int generatedTokens,
  }) {
    final first = firstTokenAt;
    if (first == null || generatedTokens <= 1) return;
    final prefillMs = first.difference(startTime).inMilliseconds;
    final decodeMs = DateTime.now().difference(first).inMilliseconds;
    if (decodeMs <= 0) return;
    final perf = MtInferencePerf(
      generatedTokens: generatedTokens,
      decodeMs: decodeMs,
      prefillMs: prefillMs,
    );
    _lastPerf = perf;
    _inferenceCount++;
    _totalEvalMs += decodeMs;
    _totalGenTokens += generatedTokens - 1;
    _totalPromptMs += prefillMs;
    log(
      '[LlamaMT] perf #$_inferenceCount: '
      'gen=$generatedTokens decode=${decodeMs}ms '
      '(${perf.tokensPerSecond?.toStringAsFixed(1)} tok/s) '
      'prefill=${prefillMs}ms backend=$_activeComputeBackend',
      name: 'LlamaMT',
    );
  }

  /// 清掉模型偶发的模板泄漏
  ///
  /// 模型卡提到模板/元信息泄漏率是 0/768，但**不是绝对为零**。
  /// 真机上曾经出现过译文里带 `【待翻译文本】` 或 `[Source Text]` 的情况，
  /// 直接上屏会让用户看到莫名其妙的东西，所以在出口处做一次幂等清洗。
  String _stripPromptLeakage(String text) {
    var result = text;
    for (final marker in const [
      '【待翻译文本】',
      '【背景信息】',
      '[Source Text]',
      '[Background Information]',
    ]) {
      final idx = result.lastIndexOf(marker);
      if (idx >= 0) {
        result = result.substring(idx + marker.length).trim();
      }
    }
    return result;
  }

  @override
  Future<void> translateStream({
    required String text,
    required Function(MTChunk) onChunk,
    required Function(MTResult) onComplete,
    required Function(Object error, StackTrace stack) onError,
  }) {
    // 接口兼容路径：单个整句翻译，等价于「已是定稿、无前文、无上一版译文」
    return translateStreamRevise(
      request: StreamTranslateRequest(
        text: text,
        isFinal: true,
        quickPass: false,
      ),
      onChunk: onChunk,
      onComplete: onComplete,
      onError: onError,
    );
  }

  @override
  Future<MTResult> translate(String text) async {
    final completer = Completer<MTResult>();
    await translateStream(
      text: text,
      onChunk: (_) {},
      onComplete: (result) {
        if (!completer.isCompleted) completer.complete(result);
      },
      onError: (error, stack) {
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
    );
    return completer.future;
  }

  @override
  Future<void> switchLanguagePair(String sourceLang, String targetLang) async {
    final pair = supportedLanguagePairs.firstWhere(
      (p) => p.source == sourceLang && p.target == targetLang,
      orElse: () => throw ArgumentError('不支持的语言对: $sourceLang -> $targetLang'),
    );
    sourceLanguage = pair.source;
    targetLanguage = pair.target;
    log('[LlamaMT] 语言对切换为 $sourceLanguage -> $targetLanguage', name: 'LlamaMT');
  }

  /// 中断当前生成（新请求进来时先调，避免串台）
  ///
  /// ## 为什么必须主动 complete `_activeDone`
  ///
  /// `StreamSubscription.cancel()` 只是停止投递事件，**不会**触发 `onDone`。
  /// 旧实现只 cancel 订阅、不 complete completer，于是
  /// `translateStreamRevise` 里的 `await done.future` 永久挂住：
  ///
  /// - `finally` 永远不执行 → `isRunning` 卡在 `true`；
  /// - `_activeSub` 不清空 → 下一次 `cancel()` 取消的还是旧订阅；
  /// - `_inflight` 一直未完成 → 下一次请求的 `await _inflight` 也会挂住。
  ///
  /// 而实时字幕的正常节奏是「ASR 每 ~300ms 更新一次 → 每次都取消上一次」，
  /// 所以这条路径**每次说话都会走到**，不是边角情况。
  ///
  /// 返回的 Future 会在「上一次生成彻底收尾」后完成，调用方应当 await 它
  /// 再发起新请求 —— 否则新请求的 `session.clear()` 会和仍在 worker 中
  /// 运行的旧推理撞车（KV cache 冲突）。
  Future<void> cancel() async {
    _cancelled = true;

    // 先让挂起的 await 解锁，finally 才有机会跑
    final done = _activeDone;
    if (done != null && !done.isCompleted) {
      done.complete();
    }

    final sub = _activeSub;
    _activeSub = null;
    try {
      await sub?.cancel();
    } catch (_) {
      // 忽略
    }

    // 等 finally 真正收尾（含 isRunning=false），避免 KV cache 竞态
    //
    // ## 为什么从 5s 提到 30s（v0.9.1）
    //
    // 5s 太短了。1.8B 模型处理带背景信息 + 上一版译文的 prompt，
    // prefill 在手机 4 线程上就可能在 5s 量级；一旦超时，
    // 这里直接返回，调用方立刻 `session.generate()`，
    // 而 worker 侧 `inFlightGenerateId` 还没清空 ->
    // llama.cpp 报 `another generate is already in flight`，
    // 译文直接丢失。真机上「最后错误: LlamaLibraryException: anot...」
    // 就是这个超时造成的。
    //
    // 宁愿多等一会，也不要撞并发闸门：上层已经改成单飞调度，
    // 这里等久一点不会拖慢字幕（本来就没有并发请求在排）。
    final inflight = _inflight;
    if (inflight != null) {
      try {
        await inflight.timeout(const Duration(seconds: 30));
      } catch (_) {
        // 真的 30s 还没收尾，说明这次生成卡在原生侧了。
        // 打一条日志便于定位，但仍然继续，避免永久阻塞字幕链路。
        log('cancel 等待生成收尾超时（30s），继续后续流程', name: 'LlamaMT');
      }
    }
  }

  @override
  Future<void> dispose() async {
    _cancelled = true;
    isRunning = false;
    isInitialized = false;
    _modelReady = false;
    _buffer.clear();
    _activeComputeBackend = null;
    _requestedComputeBackend = null;
    _fallbackReason = null;
    _availableAccelerators = const [];
    // 变体记录也要清：切到别的模型后不能沿用上一次的文件名判据
    _loadedVariant = null;
    resetPerf();
    await _teardownQuietly();
    log('[LlamaMT] 已释放', name: 'LlamaMT');
  }

  /// 释放顺序：先取消流 → 再关 session → 最后销毁 engine
  Future<void> _teardownQuietly() async {
    // 先解锁可能正在 await done.future 的生成。
    //
    // 不做这一步的话：dispose 时若正好有一次翻译在跑，
    // sub.cancel() 不触发 onDone → 那个生成会一直挂在 done.future 上，
    // 而这里紧接着就要 session.dispose()，等于在别人还在用的时候拆掉它。
    final done = _activeDone;
    _activeDone = null;
    if (done != null && !done.isCompleted) {
      done.complete();
    }

    final sub = _activeSub;
    _activeSub = null;
    try {
      await sub?.cancel();
    } catch (_) {}

    // 等生成收尾（最多 5s）：避免与 session.dispose() 抢 KV cache
    final inflight = _inflight;
    _inflight = null;
    if (inflight != null) {
      try {
        await inflight.timeout(const Duration(seconds: 5));
      } catch (_) {
        // 收尾超时也要继续释放：宁可多等，不能泄漏 isolate
      }
    }

    final session = _session;
    _session = null;
    if (session != null) {
      try {
        await session.dispose().timeout(const Duration(seconds: 10));
      } catch (e) {
        log('[LlamaMT] session 释放失败: $e', name: 'LlamaMT');
      }
    }

    final engine = _engine;
    _engine = null;
    if (engine != null) {
      try {
        await engine.dispose().timeout(const Duration(seconds: 20));
      } catch (e) {
        log('[LlamaMT] engine 释放失败: $e', name: 'LlamaMT');
      }
    }
  }

  /// 生成异常后重建 session（v0.30.0）
  ///
  /// 只重建 `EngineSession`（保留已加载的模型 engine，不重新读权重）：
  /// - 旧 session 的 KV/游标可能已被 context shift 破坏 → dispose；
  /// - `engine.createSession()` 新建一个干净的会话。
  ///
  /// 与 `dispose()` 的互斥：`_recovering` 期间新的翻译请求会被
  /// [`translateStreamRevise`] 入口挡掉（`_session == null` → 报「未就绪」），
  /// 等恢复完成自然可用 —— 失败一次总比在坏状态上连错十句好。
  Future<void> _recoverSessionAfterError() async {
    if (_recovering) return;
    _recovering = true;
    try {
      // 等上一次生成彻底收尾，避免与 session.dispose() 抢 KV cache
      final inflight = _inflight;
      if (inflight != null) {
        try {
          await inflight.timeout(const Duration(seconds: 5));
        } catch (_) {}
      }
      final old = _session;
      _session = null;
      if (old != null) {
        try {
          await old.dispose().timeout(const Duration(seconds: 10));
        } catch (e) {
          log('[LlamaMT] 旧 session 释放失败: $e', name: 'LlamaMT');
        }
      }
      final engine = _engine;
      if (engine != null && _modelReady) {
        try {
          _session = await engine.createSession();
          log('[LlamaMT] 生成异常后已重建 session', name: 'LlamaMT');
        } catch (e) {
          _lastError = '会话重建失败: $e';
          log('[LlamaMT] session 重建失败: $e', name: 'LlamaMT');
        }
      }
    } finally {
      _recovering = false;
    }
  }

  /// 正在重建 session（v0.30.0）
  bool _recovering = false;

  @override
  Map<String, dynamic> getStatus() {
    return {
      'engineId': engineId,
      'displayName': displayName,
      'isInitialized': isInitialized,
      'isRunning': isRunning,
      'modelReady': _modelReady,
      'sourceLanguage': sourceLanguage,
      'targetLanguage': targetLanguage,
      'modelPath': _modelPath,
      'error': _lastError,
      'promptStyle': _promptStyle.name,
      'computeBackend': _activeComputeBackend,
      'requestedComputeBackend': _requestedComputeBackend?.name,
      'computeFallbackReason': _fallbackReason,
      // v0.22.0：NPU 监控用的推理速度采样
      'npuStatus': npuStatus.name,
      'inferenceCount': _inferenceCount,
      'tokensPerSecond': averageTokensPerSecond,
      'lastPerf': _lastPerf == null
          ? null
          : {
              'generatedTokens': _lastPerf!.generatedTokens,
              'decodeMs': _lastPerf!.decodeMs,
              'prefillMs': _lastPerf!.prefillMs,
              'tokensPerSecond': _lastPerf!.tokensPerSecond,
            },
      'availableAccelerators': List<String>.unmodifiable(
        _availableAccelerators,
      ),
      'nativeLibraryExpected': isNativeLibraryExpected,
    };
  }
}
