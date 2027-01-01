/// 翻译服务
/// 协调 ASR 和 MT 引擎，处理完整的音频 -> 文本 -> 翻译 流程
/// 使用 Provider 进行状态管理
library live_translate.core.service.translation_service;

import 'dart:async';
import 'dart:developer';
import 'package:flutter/foundation.dart';
import 'package:flutter_screen_overlay/flutter_screen_overlay.dart';
import 'package:live_translate/core/engine/engine.dart';
import 'package:live_translate/core/engine/mt_acceleration_backend.dart';
import 'package:live_translate/core/audio/audio_capture_service.dart';
import 'package:live_translate/core/audio/vad/vad_types.dart' as vad;
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/model/model_storage.dart';
import 'package:live_translate/core/overlay/overlay_controller.dart';
import 'package:live_translate/core/overlay/overlay_protocol.dart';
import 'package:live_translate/core/overlay/overlay_settings.dart';
import 'package:live_translate/core/service/app_settings.dart';
import 'package:live_translate/core/service/asr_audio_ring.dart';
import 'package:live_translate/core/service/asr_second_pass.dart';
import 'package:live_translate/core/service/target_language_guard.dart';
import 'package:live_translate/core/service/translation_perf_stats.dart';
import 'package:live_translate/core/service/translation_preprocess.dart';

class TranslationService extends ChangeNotifier {
  bool _disposing = false;

  final EngineManager _engineManager = EngineManager();
  final AudioCaptureService _audioCapture = AudioCaptureService();
  final OverlayController _overlay = OverlayController.instance;

  // ---- 定稿二遍校正（v0.28.7）----
  //
  // 流式 zipformer 逐帧出字最快，但整句准确率明显不如离线模型
  // （真机实测：`秘伝`→`DEN`、`一口食べる`→`気に`、噪声吐出泰文）。
  // 所以「中间字幕照旧快、定稿那句更准」：定稿时拿这一句的音频
  // 再跑一次离线模型，用它的结果覆盖定稿文本。
  //
  // 校正器是**可选增强**：模型没下 / 加载失败 → 静默降级，流式原文照旧。
  final AsrSecondPass _secondPass = AsrSecondPass();

  /// 最近音频的环形缓冲（给二遍校正提供「这一句的音频」）
  ///
  /// 只读不写：`_onAudioChunk` 顺手写一份，校正时按句起点取区间。
  /// 不参与流式识别（流式拿到的还是原始块，一个字节不少）。
  final AsrAudioRing _audioRing = AsrAudioRing();

  /// 二遍校正是否启用（设置项，默认关）
  ///
  /// 默认关的依据：多加载一个 229MB 的离线模型、多占一份内存与 CPU。
  /// 用户在「模型管理」下载了 SenseVoice 并打开开关才会生效。
  bool _secondPassEnabled = false;

  /// ASR 是否尝试走 NPU（NNAPI）执行后端（v0.28.9）
  ///
  /// 默认关（CPU）：不同厂商 NPU 对 zipformer/SenseVoice 算子支持参差，
  /// 默认 CPU 保住已验证路径。打开后 `_selectASREngine` 会把
  /// `asrProvider: 'nnapi'` 传给引擎；引擎加载失败会自动回退 CPU。
  bool _asrNpu = false;

  /// ASR 计算后端是否请求 NPU（NNAPI）
  bool get asrNpu => _asrNpu;

  /// 当前 ASR 引擎的计算后端说明（来自 worker ready 消息的 note 字段）
  ///
  /// 如「Sherpa-ONNX zipformer2 已加载 (threads=2, provider=nnp
  /// api)」或「已回退 CPU」。引擎未加载时为 null。
  String? get asrBackendNote {
    final status = _engineManager.currentASR?.getStatus();
    return status?['note'] as String?;
  }

  /// 当前 ASR 计算后端的实际运行结论（供 UI 状态行与监控卡片使用）
  String get asrBackendStatusLine {
    final engine = _engineManager.currentASR;
    if (engine == null || !engine.isInitialized) {
      return 'ASR 引擎未加载，无法判定计算后端';
    }
    final note = asrBackendNote ?? '';
    final lower = note.toLowerCase();
    final requested = _asrNpu ? 'NPU（NNAPI）' : 'CPU';
    final actual = lower.contains('nnapi')
        ? 'NPU（NNAPI）'
        : (lower.contains('cpu') ? 'CPU' : '未知');
    final matched = requested == actual ? '' : '（已回落）';
    return 'ASR 计算后端：$actual$matched';
  }

  /// 二遍校正的句起点（= 这一句开始时的环形缓冲总写入量）
  ///
  /// -1 表示「还没记过起点」—— 下一条 ASR 结果到来时按「往前回退
  /// 1.5 秒」来估算（见 `_onASRResult`）。
  int _secondPassStartBytes = -1;

  /// 正在进行的二遍校正序号（单飞 + 迟到结果丢弃）
  int _secondPassSeq = 0;

  /// 段落 ID 自增器（v0.40.0）
  ///
  /// 每开始新一句 +1，草稿 / 定稿 / 二遍重译共享同一个 ID，
  /// 悬浮窗据此按 ID 替换而不是「盲盖最后一张」。
  int _segmentSeq = 0;

  /// 当前句的段落 ID（0 表示尚未分配）
  int _currentSegmentId = 0;

  /// 当前句 ASR 首次出字的时刻（ms，v0.40.0 端到端延迟埋点）
  int? _segmentFirstAsrMs;

  /// 二遍校正状态说明（UI/日志可展示）
  String? get secondPassNote => _secondPass.note;

  bool get secondPassEnabled => _secondPassEnabled;

  // 状态
  bool _isServiceRunning = false;
  String _statusMessage = '就绪';
  String? _lastError;

  // ---- 性能埋点（临时诊断设施，见 translation_perf_stats.dart）----
  final TranslationPerfStats _perf = TranslationPerfStats();

  /// 当前会话的实时性能统计（UI 展示 / 真机复测取值）
  TranslationPerfStats get perfStats => _perf;

  // 字幕缓冲区（用于悬浮窗显示 + 主界面历史）
  final List<SubtitleEntry> _subtitleBuffer = [];
  static const int _maxSubtitleEntries = 50;

  /// 会话序号（v0.14.0）
  ///
  /// ## 为什么不再在 startService 里 `_subtitleBuffer.clear()`
  ///
  /// 用户抱怨「停一次再开，之前的字幕全没了」。历史属于用户资产，
  /// 不该被一次「停止/开始」抹掉。所以改成：保留缓冲，只递增这个序号，
  /// 新字幕带上新序号，UI 在序号变化处画一条「新会话」分隔线。
  ///
  /// 同时它也是 `_addSubtitleEntry` 合并逻辑的边界判据：不判序号的话，
  /// 上一轮最后一句如果和新一轮第一句原文相同，会被原地合并成一条。
  int _sessionSeq = 0;

  // 防抖定时器（悬浮窗更新节流 100ms）
  Timer? _debounceTimer;

  /// 译文流式专用节流定时器（v0.17.1）：50ms 批量推送，避免逐 token 高频触发
  Timer? _mtDebounceTimer;
  String _pendingSourceText = '';
  String _pendingTranslatedText = '';
  bool _pendingIsFinal = false;

  /// 这条待推送字幕是「对最后一张卡片的原地修订」（v0.28.7）
  ///
  /// 只在定稿二遍校正时置 true —— 校正后的原文与流式原文的公共前缀可能为 0
  /// （`DENの発酵豆腐` → `秘伝の発酵豆腐`），overlay 的续写判定会当成新句子，
  /// 屏幕上就同时留着错的那张。带这个标记 overlay 无条件覆盖最后一张。
  bool _pendingReplaceLast = false;

  /// 待推送字幕的段落 ID（v0.40.0）
  int _pendingSegmentId = 0;

  // ---- v0.17.0：原文 / 译文共用同一份推送基准 ----
  //
  // ## 为什么必须有这一组字段（真机截图证据）
  //
  // v0.16.6 让原文在 `_onASRResult` 里立即上屏、译文在 `_onMTChunk` 里逐字上屏，
  // 但两条链**各自**调用 `_scheduleDebouncedUpdate`。而节流窗口是 100ms：
  // 后到的一方写进 `_pending*` 字段，就会被**先到那一方**的计时器回调一起带走。
  // 于是两者永久错位 —— 真机上译文已经是完整句「用秘传发酵豆腐油炸的鸡肉…」，
  // 日文原文却还停在几拍之前的「ほんのりアルコール…」。
  //
  // 修法不是「给某条链加延迟」，那样只是换个错位方向。现在改成：
  // 原文与译文**不再各推各的**，而是都写进同一个「配对正文」再推。
  // 谁先到谁就带着**对方当时最新的值**一起走，两条链共用一份正文，
  // 任何时刻屏幕上的原文与译文必然来自同一次采样 —— 结构上不可能再错位。
  //
  // ⚠️ 注意 `_pendingSourceText` / `_pendingTranslatedText` 仍保留原岗位：
  // 它们是「待推送载荷」，被 `_resendLastSubtitle`（悬浮窗重建补发）与
  // `_sendToOverlay`（打包发给 overlay）直接读写。改它们等于改协议，
  // 所以新增的是**正文基准**，而不是复用待推送槽位。

  /// 当前句**已确认**的原文（最新一次 ASR 结果）
  ///
  /// 与 `_pendingSourceText` 的区别：这里是「这一句现在的原文」这一事实，
  /// 不是「这一拍要塞给 overlay 的内容」。
  String _pairSourceText = '';

  /// 当前句**已确认**的译文（最新一次 MT chunk / 定稿结果）
  ///
  /// 与 `_displayedTranslation` 同源但含义不同：那个判「前缀回退」，
  /// 这个只负责配对推送，不参与任何回退判定。
  String _pairTranslatedText = '';

  /// 上次推送给悬浮窗的译文长度（用于非定稿流式推送的最小增量门槛）
  ///
  /// 首字必须立即出（弹性撑开窗口），之后不够 2 字符的增量不刷，
  /// 避免「一个字一个字跳」的闪跳感；定稿不受此限，无条件推送。
  int _lastPushedTranslatedLength = 0;

  /// 配对正文所属会话；`_resetStreamingState` 里递增，防止跨轮串味
  int _pairSessionSeq = -1;

  /// 把「配对正文基准」绑定到当前会话（v0.17.0）
  ///
  /// 只在会话号变了时清空两半 —— 其余情况**保持**，因为它的全部价值就在于
  /// 「两半一直同时有效」。如果每次调用都清，等于回到两条链各推各的老路。
  ///
  /// 用会话号（而不是 `_sessionSeq` 本身）做判据是刻意的：`_sessionSeq` 只在
  /// `startService` 里递增，而这里要跟随的是「服务生命周期」，由
  /// `_resetStreamingState` 置 -1 触发重建，两者时机更贴近字幕缓冲。
  void _pairBindSession() {
    if (_pairSessionSeq == _sessionSeq) return;
    _pairSessionSeq = _sessionSeq;
    _pairSourceText = '';
    _pairTranslatedText = '';
  }

  // 当前识别的临时文本（用于显示中间结果）
  String _currentPartialText = '';
  String _currentTranslatedPartial = '';

  // ---- v0.8.0 流式翻译状态 ----
  //
  // 这套状态是「实时字幕」的核心。StreamRevise 模型是无状态的，
  // 由调用方（也就是这里）维护「当前句译文链」与「前文上下文」。
  //
  // 旧实现的致命问题：只在 `isFinal` 时才翻译。等一整句说完再翻，
  // 既不实时，也让 StreamRevise 模型的「前缀保留 + 修订」能力完全失效。

  /// 当前句的累计识别文本（ASR 最后一次上报的版本）
  String _sentenceSource = '';

  /// 当前句**上一版原文**（上一轮 ASR 的识别文本）
  ///
  /// 只给 **Hy-MT2** 模板的 `Previous version of the current source:` 用。
  /// Hy-MT3 模板刻意不传上一版原文（见 `LlamaMTEngine` 的模板注释），
  /// 渲染时会忽略它。
  ///
  /// 必须真的存「上一轮识别文本」：拿译文顶替会让模型以为
  /// 「上一版原文就是这段译文」，前缀对照从输入层就是错的。
  String _sentencePreviousSource = '';

  /// 当前句**上一版译文**
  ///
  /// 这是 StreamRevise 模型最关键的输入：它靠比对这个值来决定
  /// 沿用哪段前缀、改写哪一段。必须每轮翻译后更新。
  String _sentenceTranslation = '';

  /// 已定稿句子的原文（用于「前文上下文」，最多 [maxContextSentences] 句）
  final List<String> _recentSources = [];

  /// 前文上下文最多保留几句
  ///
  /// v0.9.2：5 → 3，与 `LlamaMTEngine.maxContextSentences` 保持一致。
  /// 每轮翻译都要把整段 prompt 重新 prefill，句数直接乘在延迟上。
  /// 详见 `LlamaMTEngine.maxContextSentences` 的注释。
  static const int maxContextSentences = 2; // v0.26.0: 3->2 缩短 prefill

  /// 当前句是否已经定稿（定稿后不再接受新文本，直到下一句开始）
  bool _sentenceFinalized = false;

  /// 是否正在翻译（避免同一时刻堆积多个推理请求）
  bool _isTranslating = false;

  /// 是否正在翻译（诊断 / 测试用）
  bool get isTranslating => _isTranslating;

  /// 当前这一次翻译的代号（每次发起推理自增）
  ///
  /// 用来丢弃「已被新识别结果取代的那次推理」迟到的 token。
  /// 没有它，旧推理的尾部 token 会把新推理刚写上的译文又盖回去，
  /// 屏幕上的字幕会来回跳。
  int _mtRunId = 0;

  // ---- MT 耗时埋点的单次运行上下文（见 translation_perf_stats.dart）----
  /// 当前被埋点的那次推理的 runId
  int _perfRunId = -1;

  /// 当前被埋点的那次推理的开始时间（ms）
  int _perfRunStartMs = 0;

  /// 当前被埋点的那次推理的首 token 延迟（ms）；null 表示还没出过 token
  int? _perfFirstTokenMs;

  /// 最近一次已推给界面的「流式部分译文」
  ///
  /// 只用于去重：token 级回调里会有大量重复内容（StreamRevise 模型
  /// 大段沿用上一版译文时尤其明显），不比对就会产生大量无意义的
  /// setState 与悬浮窗消息。
  String _lastStreamedPartial = '';

  /// 语言设置
  String _asrLanguage = 'en';
  String _mtSourceLang = 'en';
  String _mtTargetLang = 'ja';

  /// 当前选用的翻译模型（决定提示词模板与内存需求）
  MtModelVariant _mtModelVariant = MtModelVariant.hyMt3StreamRevise;

  MtAccelerationBackend _mtAcceleration =
      AppSettingsStore.defaultMtAcceleration;

  /// Selected backend and loaded runtime are intentionally reported separately.
  String? get mtComputeBackendNote {
    final status = _engineManager.currentMT?.getStatus();
    final active = status?['computeBackend'];
    if (active is! String) {
      return '模型未加载（选择的后端：${_mtAcceleration.label}）';
    }
    final applied = status?['requestedComputeBackend'];
    final pending = applied != _mtAcceleration.name
        ? '已选择 ${_mtAcceleration.label}；尚未应用。'
        : '';
    final devices = status?['availableAccelerators'];
    final deviceNote = devices is List && devices.isNotEmpty
        ? devices.join(', ')
        : '无';
    return '$pending当前加载：$active；运行时设备：$deviceNote';
  }

  MtAccelerationBackend get mtAcceleration => _mtAcceleration;

  // ---------------------------------------------------------------------------
  // NPU 运行监控（v0.22.0）
  //
  // 用户诉求原话：「给 NPU 是否有正常驱动模型做一个检测，就类似于监控那种，
  // 因为我不知道它是否有正常运行，因为这个设置里面，它如果不运行，
  // 它是直接回退到 CPU 的，那我也不确定他到底行不行」。
  //
  // ## 为什么不能只看「当前加载：Hexagon NPU」
  //
  // 那个字符串只证明「模型权重被分配给了 HTP 设备」，不证明算子真的在 NPU 上
  // 执行。ggml-backend 的调度器会把 HTP 不支持的算子静默回落到 CPU，
  // 整个过程 Dart 侧完全不可见。唯一能从外部观测到的证据就是推理速度：
  // 真机上 NPU 的 decode 比 CPU 快 1.3~2 倍。
  // ---------------------------------------------------------------------------

  /// 当前 MT 引擎的 NPU 状态（未加载 / 未请求 NPU 时为 null）
  MtNpuStatus? get mtNpuStatus {
    final status = _engineManager.currentMT?.getStatus();
    final raw = status?['npuStatus'];
    if (raw is! String) return null;
    for (final value in MtNpuStatus.values) {
      if (value.name == raw) return value;
    }
    return null;
  }

  /// 累计平均 decode 速度（token/s）；没有样本时为 null
  double? get mtTokensPerSecond {
    final status = _engineManager.currentMT?.getStatus();
    final raw = status?['tokensPerSecond'];
    return raw is num ? raw.toDouble() : null;
  }

  /// 已采样的推理次数
  int get mtInferenceCount {
    final status = _engineManager.currentMT?.getStatus();
    final raw = status?['inferenceCount'];
    return raw is int ? raw : 0;
  }

  /// NPU 回退原因（加载阶段失败时才有）
  String? get mtComputeFallbackReason {
    final status = _engineManager.currentMT?.getStatus();
    final raw = status?['computeFallbackReason'];
    return raw is String ? raw : null;
  }

  /// 一行式 NPU 监控结论（供主界面卡片与 SnackBar 使用）
  String mtNpuStatusLine() {
    final status = mtNpuStatus;
    if (status == null) {
      return '翻译引擎未加载，无法判定 NPU 状态';
    }
    final tps = mtTokensPerSecond;
    final tpsText = tps == null
        ? '尚无推理样本'
        : '${tps.toStringAsFixed(1)} token/s（$mtInferenceCount 次采样）';
    switch (status) {
      case MtNpuStatus.notRequested:
        return '当前为 CPU 模式（$tpsText）。切到 Hexagon NPU 后点「应用并重新加载」。';
      case MtNpuStatus.active:
        return 'Hexagon NPU 运行中：$tpsText。';
      case MtNpuStatus.suspectedFallback:
        return '已请求 NPU，但速度疑似 CPU 水平：$tpsText。'
            '算子可能回落到 CPU，建议切回 CPU 或换模型量化版本。';
      case MtNpuStatus.fallback:
        final reason = mtComputeFallbackReason;
        return 'NPU 加载失败，已回退 CPU${reason == null ? '' : '：$reason'}';
    }
  }

  /// 当前选用的翻译模型
  MtModelVariant get mtModelVariant => _mtModelVariant;

  /// 已下载的 MT 模型变体（v0.26.0）
  ///
  /// 每次 inspect / renew 后刷新。主界面的 MT 选择器用它列出
  /// 「本机已下载的模型」，用户点一下就能切 —— 旧实现只显示
  /// 「当前选中的那一个」，用户下了 3 个模型却只能看到一个。
  Set<MtModelVariant> _installedMtVariants = <MtModelVariant>{};
  Set<MtModelVariant> get installedMtVariants =>
      Set.unmodifiable(_installedMtVariants);

  /// 从 inspect 结果刷新「哪些 MT 变体已下载」
  void _refreshInstalledMtVariants(ModelStatus status) {
    final present = status.presentFiles.toSet();
    _installedMtVariants = <MtModelVariant>{
      for (final v in MtModelVariant.values)
        if (present.contains(ModelCatalog.mtFileFor(v).fileName)) v,
    };
  }

  /// 用户选定的 VAD 后端（v1.1.0）
  ///
  /// 只影响「用哪个模型判断有没有人在说话」，不参与喂 ASR 的音频路径。
  /// 真正生效的后端以 [vadBackendNote] 为准 —— 选中的后端没有模型时
  /// worker 会降级，并在 note 里写明原因。
  vad.VadBackend _vadBackend = AppSettingsStore.defaultVadBackend;

  /// 用户选定的 VAD 后端
  vad.VadBackend get vadBackend => _vadBackend;

  /// 选择 MT 计算后端并持久化；安全地保持当前 MT 引擎，直到用户显式应用。
  Future<void> setMtAcceleration(MtAccelerationBackend backend) async {
    if (_mtAcceleration == backend) return;
    _mtAcceleration = backend;
    await AppSettingsStore.instance.saveModelChoice(mtAcceleration: backend);
    notifyListeners();
  }

  /// 切换 VAD 后端并落盘（真正的重新加载由调用方决定）
  ///
  /// 只记录选择，不立即重建 VAD isolate：重建要 8s 超时兜底，
  /// 在用户点下拉框的瞬间做这件事会让界面卡住。
  /// 下载页 / 下次 initialize 会按新选择重新启动。
  Future<void> setVadBackend(vad.VadBackend backend) async {
    if (_vadBackend == backend) return;
    _vadBackend = backend;
    await AppSettingsStore.instance.saveModelChoice(vadBackend: backend);
    notifyListeners();
  }

  /// 同时解析 Silero / Ten 两条 VAD 模型路径
  ///
  /// 任何一条缺失就给 null（对应后端不可用），绝不抛异常：
  /// 平台通道在单元测试 / 非 Android 环境不可用，那种情况下必须能让
  /// 初始化继续走到能量 VAD 兜底，而不是整个流程崩掉。
  Future<({String? silero, String? ten})> _resolveVadPaths() async {
    String? silero;
    String? ten;
    try {
      silero = await ModelStorage.instance.resolveSileroVadModelPath();
      ten = await ModelStorage.instance.resolveTenVadModelPath();
    } catch (e) {
      log('[TranslationService] 解析 VAD 模型路径失败: $e', name: 'TranslationService');
    }
    return (silero: silero, ten: ten);
  }

  // VAD 后端说明（初始化时写入，UI 可展示「当前用的是 Silero 还是能量 VAD」）
  String? _vadBackendNote;

  // 引擎选择说明（初始化时写入，说明为什么是 Mock / 真实引擎）
  String? _engineNote;

  // ---- 悬浮窗反向控制 ----
  //
  // 订阅插件那条双向通道里「overlay → 主 App」方向的消息。
  // 不订阅的话，悬浮窗上的按钮点了只会改它自己的本地快照，
  // 主 App 完全不知道 —— 表现就是「点了隐藏，窗口还在」。
  StreamSubscription<dynamic>? _overlayCommandSub;

  /// 用户是否主动收起了悬浮窗（服务仍在跑）
  ///
  /// 与 `_overlay.isShowing` 分开记：
  /// `isShowing` 是「窗口当前在不在」，这个是「用户想不想让它显示」。
  /// 没有这个区别的话，用户点「收起」后只要有任何一次
  /// `_syncOverlayWithServiceState()` 就会被重新拉出来，等于收起按钮失效。
  bool _overlayDismissedByUser = false;

  // 获取器
  bool get isServiceRunning => _isServiceRunning;
  String get statusMessage => _statusMessage;
  String? get lastError => _lastError;
  List<SubtitleEntry> get subtitleBuffer => List.unmodifiable(_subtitleBuffer);
  String get currentPartialText => _currentPartialText;
  String get currentTranslatedPartial => _currentTranslatedPartial;
  String get asrLanguage => _asrLanguage;
  String get mtSourceLang => _mtSourceLang;
  String get mtTargetLang => _mtTargetLang;
  EngineManager get engineManager => _engineManager;

  /// VAD 后端说明（如「Silero VAD 已加载」/「未提供 Silero 模型，使用能量 VAD」）
  ///
  /// 初始化前为 null；初始化后由 [AudioCaptureService.vadBackendNote] 填充。
  String? get vadBackendNote => _vadBackendNote;

  /// 悬浮窗显示状态说明（失败时可直接展示给用户）
  String? _overlayNote;

  /// 悬浮窗失败的机器可读错误码（`PERMISSION` / `SERVICE_START` /
  /// `NOT_ATTACHED` / `EXCEPTION` / `IN_FLIGHT`，见 [OverlayShowResult.code]）
  ///
  /// 为什么要单独存一份而不是只留 [overlayNote]：
  /// `reason` 是给人看的中文长句，真机复测时无法凭它判断到底是"权限没给"、
  /// "服务被后台启动限制挡住"，还是"服务起来了但视图没挂上"——
  /// 这三种的修法完全不同。把 code 一并透出，才能一眼定位。
  String? _overlayErrorCode;

  /// 悬浮窗是否**确实**显示在屏幕上（P0-B 修复）
  ///
  /// ## 为什么不能直接读 `_overlay.isShowing`
  ///
  /// `_overlay.isShowing` 只是 `OverlayController` 的内存标记，`show()` 内部
  /// 赋值，**不反映系统真实状态**。历史症状就是：界面写「已显示」，
  /// `dumpsys window` 里却没有本应用的 APPLICATION_OVERLAY 窗口。
  ///
  /// 现在改成三态判断：
  /// 1. 先看原生诊断缓存 `confirmedAttached`（`isAttachedToWindow`，最准）；
  /// 2. 缓存为 null（诊断不可用 / 非 Android / 测试环境）时，退化到
  ///    `_overlay.isShowing` —— 这是**唯一可接受的退化**，而且只在
  ///    拿不到真相时发生。
  ///
  /// 刻意保持同步 getter（不改成 Future）：`main_screen` 在 build 里直接读，
  /// 改成异步会让每次 rebuild 都打一次平台通道。
  bool get isOverlayVisible => _overlay.confirmedAttached ?? _overlay.isShowing;

  /// 最近一次原生悬浮窗诊断快照（null = 从未诊断 / 诊断不可用）
  ///
  /// 数据源是 `MainActivity.diagnoseOverlay()` → `OverlayController.lastDiagnostics`。
  /// UI 直接读这个 getter，就能在没有 logcat 的情况下看到
  /// 「权限 / 服务 / View / 挂载 / 引擎缓存」五项真实状态。
  OverlayDiagnostics? get overlayDiagnostics => _overlay.lastDiagnostics;

  /// 主动刷新一次悬浮窗诊断快照（供 UI 的「刷新诊断」按钮调用）
  Future<OverlayDiagnostics?> refreshOverlayDiagnostics() async {
    final diag = await _overlay.refreshDiagnostics();
    // 同时打一行 logcat：真机取不到截图时，这一行就是排查依据。
    log(
      '[OverlayDiag] ${diag?.toString() ?? 'null(诊断不可用)'}',
      name: 'TranslationService',
    );
    notifyListeners();
    return diag;
  }

  /// 悬浮窗状态说明（如「未获得悬浮窗权限」）
  String? get overlayNote => _overlayNote;

  /// 悬浮窗失败错误码（成功 / 未尝试时为 null）
  String? get overlayErrorCode => _overlayErrorCode;

  /// 把 [OverlayShowResult] 记录成「可展示给用户的说明 + 错误码」
  ///
  /// 收敛成一个私有方法，避免 4 处调用点各自写一遍 `ok ? null : reason`，
  /// 漏掉 code 的赋值（这正是 BUG-2 排查困难的直接原因）。
  void _applyOverlayResult(OverlayShowResult result) {
    _overlayNote = result.ok ? null : result.reason;
    _overlayErrorCode = result.ok ? null : result.code;
  }

  /// 清空悬浮窗的失败记录（窗口正常关闭 / 服务停止时调用）
  ///
  /// 两个字段必须一起清：只清 `_overlayNote` 会残留一个错误码，
  /// 之后界面显示「未显示（NOT_ATTACHED）」这种自相矛盾的状态。
  void _clearOverlayIssue() {
    _overlayNote = null;
    _overlayErrorCode = null;
  }

  /// 当前悬浮窗显示设置（字号 / 透明度 / 位置）
  OverlaySettings get overlaySettings => OverlaySettingsStore.instance.current;

  /// 用户是否主动收起了悬浮窗（服务仍在运行）
  bool get isOverlayDismissedByUser => _overlayDismissedByUser;

  /// 引擎选择说明（首页使用的短摘要）
  String? get engineNote => _engineNote;

  /// 最近一次 MT 初始化失败的完整原始错误（供首页展开诊断）
  String? get mtLoadError => _engineManager.lastMTError;

  /// 重新加载引擎（模型下载完成后热切换用）
  ///
  /// ## 为什么需要它
  ///
  /// 模型下载是「运行中」发生的：用户可能在服务已启动、甚至正在看着
  /// 「未加载」状态时去下载模型。下完之后如果只能重启 App 才生效，
  /// 用户会以为「下载了但没用」。
  ///
  /// ## 与 [initialize] 的区别
  ///
  /// - `initialize()` 是**冷启动**：注册工厂 + 选引擎 + 初始化音频/VAD/悬浮窗。
  ///   重复调用会重复 `_engineManager.addListener`（监听器越加越多）。
  /// - `reloadEngines()` 是**热重载**：只做「释放旧引擎 → 重新注册 → 重新选」，
  ///   不动音频捕获、不动悬浮窗、不重复订阅。
  ///
  /// 返回本次是否成功切到了真实引擎（false 表示仍然缺模型 / 加载失败，
  /// 具体原因见 [engineNote]）。
  ///
  /// 若服务正在运行，会在重载前后自动「停 → 起」，否则旧引擎的 isolate
  /// 已被释放、新引擎还没 start，音频会直接丢进一个不存在的引擎。
  Future<bool>? _engineReload;
  bool get isReloadingEngines => _engineReload != null;

  /// Reuse an in-flight reload instead of disposing its resources concurrently.
  Future<bool> reloadEngines() {
    final pending = _engineReload;
    if (pending != null) return pending;
    final completer = Completer<bool>();
    _engineReload = completer.future;
    notifyListeners();
    unawaited(() async {
      try {
        completer.complete(await _reloadEngines());
      } catch (error, stack) {
        completer.completeError(error, stack);
      } finally {
        _engineReload = null;
        if (!_disposing) notifyListeners();
      }
    }());
    return completer.future;
  }

  Future<bool> _reloadEngines() async {
    final wasRunning = _isServiceRunning;

    _updateStatus('正在重新加载引擎...');

    // 停：必须在 disposeAll 之前。否则 dispose 掉的是正在吐结果的实例。
    if (wasRunning) {
      try {
        await stopService();
      } catch (e) {
        log('[TranslationService] 重载前停止服务失败: $e', name: 'TranslationService');
      }
    }

    // 释放：先停 ASR 再释放，避免 isolate 还在往已销毁的端口发消息
    await _engineManager.disposeAll();

    // 重新注册（disposeAll 只清实例，工厂表其实还在，这里显式重注册
    // 保证「从没 initialize 过」的路径也能用）
    _registerASREngines();
    _engineManager.registerMTEngine(
      LlamaMTEngine.kEngineId,
      () => LlamaMTEngine(),
    );

    // 重新判定模型是否齐全
    //
    // ## v1.1.0：不再要求「ASR + MT 全部齐全才往下走」
    //
    // 下载已拆成 ASR / VAD / MT 三条独立通道。若这里仍然 `if (!isReady)`
    // 就提前 return，会出现「用户只下了 VAD（324KB）→ 重载被拦下 →
    // VAD 永远不生效」，按需下载完全失去意义。
    //
    // 现在按「有什么就加载什么」：
    //   缺 ASR → 不切 ASR，只加载 MT；缺 MT → 反过来；两个都缺 → 只刷 VAD。
    String? engineNote;
    var asrReady = false;
    var mtReady = false;
    try {
      final status = await ModelStorage.instance.inspect();
      if (!status.hasError) _refreshInstalledMtVariants(status);
      if (status.hasError) {
        engineNote = '模型检测失败：${status.error}';
      } else {
        asrReady = await _isSelectedAsrReady(status);
        mtReady = status.mtReady;
        if (asrReady && mtReady) {
          engineNote = '模型齐全，正在加载真实引擎';
        } else if (asrReady || mtReady) {
          // 部分就绪：说清楚缺什么，同时仍然把已有部分加载起来
          engineNote =
              '模型部分就绪（'
              '${asrReady ? 'ASR 已装' : 'ASR 缺失'} / '
              '${mtReady ? 'MT 已装' : 'MT 缺失'}），按已装组件加载';
        } else {
          engineNote =
              '模型缺失（${status.presentCount}/${status.totalCount}），'
              '请先到「模型管理」下载';
        }
      }
    } catch (e) {
      engineNote = '模型检测异常：$e';
      log('[TranslationService] 重载时模型检测失败: $e', name: 'TranslationService');
    }

    var asrOk = false;
    var mtOk = false;

    if (asrReady) {
      asrOk = await _selectASREngine();
      if (!asrOk) {
        final reason =
            _lastAsrSwitchNote ?? _summarizeReason(_engineManager.lastASRError);
        engineNote = '真实 ASR 加载失败${reason == null ? '' : '（$reason）'}';
      }
    }

    if (mtReady) {
      mtOk = await _engineManager.switchMTEngine(
        engineId: LlamaMTEngine.kEngineId,
        config: {
          'sourceLang': _mtSourceLang,
          'targetLang': _mtTargetLang,
          'promptStyle': _currentMtPromptStyleName,
          'mtFileName': _currentMtFileName,
          'mtAcceleration': _mtAcceleration.name,
        },
      );
      if (!mtOk) {
        final reason = _summarizeReason(_engineManager.lastMTError);
        engineNote = '真实 MT 加载失败${reason == null ? '' : '（$reason）'}';
      } else {
        // MT 加载成功：同步实际使用的 variant 到持久化（修正权重与模板不匹配时的自动回落）
        final mtEngine = _engineManager.currentMT;
        if (mtEngine is LlamaMTEngine) {
          final actualVariant = mtEngine.variantFromStyle;
          if (actualVariant != _mtModelVariant) {
            _mtModelVariant = actualVariant;
            unawaited(
              AppSettingsStore.instance.saveModelChoice(
                mtVariant: actualVariant,
              ),
            );
            log(
              '[TranslationService] 同步 MT variant 到持久化: ${actualVariant.name}',
              name: 'TranslationService',
            );
          }
        }
      }
    }

    _engineNote = engineNote;

    // VAD 模型可能是这次刚下的：重新解析路径后重新起 VAD isolate
    try {
      final paths = await _resolveVadPaths();
      await _audioCapture.initialize(
        sileroModelPath: paths.silero,
        tenVadModelPath: paths.ten,
        preferredBackend: _vadBackend,
        onAudioChunk: _onAudioChunk,
        onStreamStateChanged: _onAudioStreamStateChanged,
      );
      _vadBackendNote = _audioCapture.vadBackendNote;
    } catch (e) {
      log('[TranslationService] 重载 VAD 失败: $e', name: 'TranslationService');
    }

    // 返回值语义保持「是否完整可用」：缺任一组件都算没跑通完整链路。
    // 但这不影响上面已经逐个加载成功的部分（比如只装了 ASR 时 ASR 已在跑）。
    final ok = asrOk && mtOk;
    if (ok) {
      _updateStatus('引擎就绪（真实引擎）');
      _lastError = null;
    } else if (!asrReady && !mtReady) {
      // 一个组件都没有：是「还没准备好」，不是「失败」
      _updateStatus('等待模型');
      _lastError = null;
    } else {
      _lastError = engineNote;
      _updateStatus('部分组件未加载');
    }
    notifyListeners();

    // 起：只有在原来就在跑、且这次重载成功时才恢复
    if (wasRunning && ok) {
      try {
        await startService();
      } catch (e) {
        log('[TranslationService] 重载后重启服务失败: $e', name: 'TranslationService');
      }
    }

    return ok;
  }

  /// 当前 MT 提示词模板（供 reloadEngines 传给引擎）
  String get _currentMtPromptStyleName =>
      ModelCatalog.mtSpec(_mtModelVariant).promptStyle.name;

  /// 当前所选 MT 变体的权重文件名（供引擎按文件名精确解析）
  ///
  /// 必须传：PLaMo 0.8B 与 2B 共用同一套 PFML3 模板，
  /// 只传 promptStyle 时引擎无法区分两者，会回落成 0.8B 并把选择覆盖回去。
  String get _currentMtFileName =>
      ModelCatalog.mtFileFor(_mtModelVariant).fileName;

  // ---------------------------------------------------------------------------
  // ASR 多引擎（v0.20.0）
  // ---------------------------------------------------------------------------

  /// 注册全部 ASR 引擎工厂
  ///
  /// 流式一个 + 离线若干。**只在 spec.isAvailable 时才注册** ——
  /// 未接入的引擎（Vosk / whisper.cpp，APK 里没有对应原生库）注册了也必然
  /// 初始化失败，列进选择器只会让用户以为「能切」，切过去又报错。
  void _registerASREngines() {
    _engineManager.registerASREngine(
      SherpaASREngine.kEngineId,
      () => SherpaASREngine(),
    );
    for (final spec in ModelCatalog.engineSpecs) {
      if (!spec.isAvailable) continue;
      _engineManager.registerASREngine(
        spec.engineId,
        () => SherpaOfflineASREngine(spec),
      );
    }
  }

  /// 最近一次「切 ASR 引擎」失败的原因（权重缺失等，UI 可直接展示）
  String? _lastAsrSwitchNote;
  String? get lastAsrSwitchNote => _lastAsrSwitchNote;

  /// 用户选中的 ASR 引擎 id（持久化）
  String _asrEngine = AppSettingsStore.defaultAsrEngine;
  String get asrEngine => _asrEngine;

  /// 当前选中的引擎是否「模型已就绪」
  ///
  /// 不能直接用 `status.asrReady`（它要求流式四件套齐全）：
  /// 用户选了 SenseVoice / Whisper / Paraformer / WeNet 时，目录里根本没有
  /// encoder+decoder+joiner 那套文件，用四件套判据会永远报「ASR 缺失」。
  Future<bool> _isSelectedAsrReady(ModelStatus status) async {
    final spec = ModelCatalog.engineSpecById(_asrEngine);
    if (spec == null) return status.asrReady;
    final names = spec.files.map((f) => f.fileName).toList(growable: false);
    return status.hasAllFiles(names);
  }

  /// 按「用户选中的引擎 id」切 ASR，返回是否成功
  ///
  /// 选中的引擎权重没装时，**不静默回落到流式** —— 那会让用户以为
  /// 「我选了 Whisper，实际跑的还是 zipformer」。这里直接返回失败原因，
  /// 由调用方把「缺哪套权重」写进 `engineNote` 给用户看。
  Future<bool> _selectASREngine() async {
    final engineId = _asrEngine;
    final spec = ModelCatalog.engineSpecById(engineId);
    _lastAsrSwitchNote = null;

    // 流式引擎：权重随 asrVariant 变化，路径由引擎自己按角色解析
    if (engineId == SherpaASREngine.kEngineId || spec == null) {
      return _engineManager.switchASREngine(
        engineId: SherpaASREngine.kEngineId,
        config: {'language': _asrLanguage},
      );
    }

    // 离线引擎：先确认该引擎的权重都在，再切
    final status = await ModelStorage.instance.inspect();
    final required =
        spec.files.map((f) => f.fileName).toList(growable: false);
    if (status.hasError || !status.hasAllFiles(required)) {
      _lastAsrSwitchNote =
          '${spec.label} 的模型未下载（需要 ${required.length} 个文件），'
          '请到「模型管理」下载';
      return false;
    }

    return _engineManager.switchASREngine(
      engineId: spec.engineId,
      config: {
        'language': _asrLanguage,
        // v0.31.0：ASR 计算后端**冻结为 CPU**。
        //
        // 决策依据：sherpa-onnx 官方预编译 c-api.so 未链接 NNAPI/XNNPACK，
        // 传 'nnapi' 会静默回退 CPU（此前调研 + 真机日志证实），开着开关
        // 只会带来「设置显示 NPU、实际跑 CPU」的误导，以及加载重试的额外耗时。
        // 用户已拍板：ASR 固定 CPU，NPU 算力留给 MT（llama.cpp/HHT 路线）。
        // 保留 asrNpu 设置项与快照键（兼容旧用户配置），只是不再生效。
        'asrProvider': 'cpu',
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 引擎健康检查（v0.6.0）
  // ---------------------------------------------------------------------------

  /// 健康检查计时器
  Timer? _healthCheckTimer;

  /// 健康检查周期
  ///
  /// 30s：够快发现「引擎静默死了」，又不会让 `getStatus()` 频繁打断推理。
  /// 检查本身只是读字段，但真实引擎的 `getStatus()` 会走 FFI 查询，
  /// 太频繁会拖慢 decode。
  static const Duration healthCheckInterval = Duration(seconds: 30);

  /// 连续多少次健康检查失败后触发重载
  ///
  /// 不用「一次失败就重载」：切引擎 / 刚 start 的瞬间状态本来就是中间态，
  /// 一次误判会把正在正常运行的引擎打断。连续 2 次（约 1 分钟）
  /// 才是真的死了。
  static const int healthFailureThreshold = 2;

  int _consecutiveHealthFailures = 0;

  /// 连续失败次数（诊断用）
  int get consecutiveHealthFailures => _consecutiveHealthFailures;

  /// 最近一次健康检查的结论说明（UI 可展示）
  String? _healthNote;
  String? get healthNote => _healthNote;

  /// 启动周期性健康检查
  ///
  /// 检查内容（任一不满足即计一次失败）：
  /// - 服务在跑，但 ASR 引擎的 `isRunning` 是 false（说明 isolate 已经死了）；
  /// - 服务在跑，但 MT 引擎 `isInitialized` 是 false。
  ///
  /// 达到 [healthFailureThreshold] 次失败后自动调 [reloadEngines]。
  /// 重载本身失败也不会无限循环：重载会把计数清零，
  /// 若模型真的没了，`reloadEngines` 会返回 false 并保持「等待模型」状态。
  void startHealthCheck() {
    _healthCheckTimer?.cancel();
    _healthCheckTimer = Timer.periodic(healthCheckInterval, (_) {
      // 未 await：定时器回调不能是 async，且检查本身不抛异常
      unawaited(runHealthCheckOnce());
    });
  }

  /// 停止周期性健康检查
  void stopHealthCheck() {
    _healthCheckTimer?.cancel();
    _healthCheckTimer = null;
  }

  /// 执行一次健康检查（可被测试直接调用）
  Future<bool> runHealthCheckOnce() async {
    if (!_isServiceRunning) {
      _consecutiveHealthFailures = 0;
      return true;
    }

    final asr = _engineManager.currentASR;
    final mt = _engineManager.currentMT;

    // 没有引擎：说明本来就处于「等待模型」，不是健康问题
    if (asr == null && mt == null) {
      _consecutiveHealthFailures = 0;
      return true;
    }

    String? problem;
    if (asr != null && !asr.isRunning) {
      problem = 'ASR 引擎已停止响应';
    } else if (asr != null && !asr.isInitialized) {
      problem = 'ASR 引擎未初始化';
    } else if (mt != null && !mt.isInitialized) {
      problem = 'MT 引擎未初始化';
    }

    if (problem == null) {
      _consecutiveHealthFailures = 0;
      _healthNote = null;
      // 顺手对账一次悬浮窗：窗口可能已被系统回收，而 isShowing 还留着 true。
      // 与引擎健康无关，失败也不计入 _consecutiveHealthFailures
      // （否则「窗口没了」会被误判成「引擎死了」并触发重载）。
      unawaited(_verifyOverlayStillAttached());
      return true;
    }

    _consecutiveHealthFailures++;
    _healthNote = '$problem（连续 $_consecutiveHealthFailures 次）';
    log(
      '[TranslationService] 健康检查失败: $_healthNote',
      name: 'TranslationService',
    );
    notifyListeners();

    if (_consecutiveHealthFailures >= healthFailureThreshold) {
      _consecutiveHealthFailures = 0;
      log('[TranslationService] 连续失败达阈值，自动重载引擎', name: 'TranslationService');
      unawaited(reloadEngines());
      return false;
    }
    return false;
  }

  /// 周期性对账悬浮窗是否真的还在屏幕上
  ///
  /// 与引擎健康检查**刻意分开**：窗口消失不代表引擎坏掉，不能计入
  /// `_consecutiveHealthFailures`，否则会触发一次毫无意义的引擎重载
  /// （重载要吃掉几秒和一大块内存）。
  ///
  /// 只在「服务在跑、且用户没有主动收起」时才查：这两种情况下
  /// 窗口本来就该在，查不到才是异常。
  Future<void> _verifyOverlayStillAttached() async {
    if (!_isServiceRunning || _overlayDismissedByUser) return;
    if (!_overlay.isShowing) return;
    try {
      final stillAttached = await _overlay.verifyStillAttached();
      if (!stillAttached) {
        // 窗口没了：恢复到「未显示」并给出可定位的原因，
        // 用户可以点主界面的「重新显示」把窗口补回来。
        _overlayNote = '悬浮窗已从屏幕消失（可能被系统回收），可点下方按钮重新显示';
        _overlayErrorCode = 'NOT_ATTACHED';
        log(
          '[TranslationService] 悬浮窗对账失败：窗口已不在屏幕上',
          name: 'TranslationService',
        );
        notifyListeners();
      }
    } catch (e) {
      log('[TranslationService] 悬浮窗对账异常: $e', name: 'TranslationService');
    }
  }

  /// 初始化服务：注册真实引擎、初始化音频捕获
  ///
  /// ## v0.5.0：为什么不再注册 / 不自动降级到 Mock
  ///
  /// 旧实现会在模型缺失或真实引擎加载失败时**静默**切到 `MockASR`/`MockMT`。
  /// 这在真机上是灾难性的：
  ///
  /// - Mock ASR 每 3 秒吐一句预置的假文本，Mock MT 只加 `【日】` 前缀；
  /// - 用户看到字幕条「有内容」，会以为识别和翻译都在工作，
  ///   实际上一句真实语音都没被处理；
  /// - 更糟的是 `engineNote` 只在主界面某一行小字里提一句，
  ///   而悬浮窗上完全看不出这是假数据。
  ///
  /// 现在：**没有模型就是没有模型**。初始化会明确失败并把原因写进
  /// [engineNote] / [lastError]，UI 直接显示「缺少模型，请先下载」。
  /// 这样用户点「开始」之前就知道能不能用，不会对着假字幕调试半天。
  ///
  /// `MockASR` / `MockMT` 类仍然保留在 `lib/core/engine/mock_*.dart`，
  /// 但**只被 `test/` 引用**（验证引擎接口契约），不参与运行时注册，
  /// release 构建会把它们 tree-shake 掉。
  Future<void> initialize() async {
    _updateStatus('正在初始化引擎...');

    // 0) 恢复持久化的语言 / 模型选择
    //
    // 必须在选引擎**之前**：`switchASREngine` 要拿 `_asrLanguage` 当参数，
    // 晚一步就会出现「界面显示 en→zh，实际引擎按 en→ja 跑」的错位。
    //
    // `prepare()` 先解析快照目录，否则 [AppSettingsStore.load] 里的
    // JSON 快照分支会静默跳过，配置重新变成「杀了后台就回默认」。
    await AppSettingsStore.instance.prepare();
    await AppSettingsStore.instance.load();

    // v0.16.6：悬浮窗显示设置必须与语言设置**同批**恢复，不能拖到模型加载之后。
    //
    // ## 真机证据（v0.16.5 安装包，2026-12-09）
    //
    // `/data/data/com.example.live_translate/files/` 下 `app_settings.json` 存在
    // （mtime 23:03），而 `overlay_settings.json` **从未生成**。两者用的是同一个
    // [SyncSnapshot] 实现、同一条自建通道、同一个目录，唯一差别是调用时机：
    //
    // - `AppSettingsStore.prepare()` 在这一行就跑了 —— 引擎还没起、主线程空闲，
    //   自建通道 `appFilesDir` 毫秒级往返，目录解析成功；
    // - `OverlaySettingsStore.load()` 原先排在下面几百行之后（真实引擎加载 +
    //   音频/VAD 初始化之后），此时主线程被 200MB 模型的初始化占满，
    //   `kNativeDirTimeout`（300ms）超时 → 走 systemTemp 推导 → 若也拿不到，
    //   目录解析失败不会永久锁死；后续 save() 会重新 prepare 并重试快照写入。
    //
    // 于是「两条通道都写不进去」：快照被失败预算锁死，prefs 又被 save() 的
    // await 顺序排在后面（见 overlay_settings.dart 的 save() 修正）。
    //
    // 提前到这里后，目录在最高压的初始化之前就已就绪；下面那处 load() 保留
    // 作为幂等兜底（若这里失败过，`_loaded` 仍为 false，它还会再试一次）。
    await OverlaySettingsStore.instance.load();

    _asrLanguage = AppSettingsStore.instance.asrLanguage;
    _mtSourceLang = AppSettingsStore.instance.mtSourceLang;
    _mtTargetLang = AppSettingsStore.instance.mtTargetLang;
    _mtModelVariant = AppSettingsStore.instance.mtVariant;
    _mtAcceleration = AppSettingsStore.instance.mtAcceleration;
    _vadBackend = AppSettingsStore.instance.vadBackend;
    _asrEngine = AppSettingsStore.instance.asrEngine;
    _secondPassEnabled = AppSettingsStore.instance.secondPass;
    _asrNpu = AppSettingsStore.instance.asrNpu;

    // 注册真实引擎（需要模型文件；initialize 失败会被 EngineManager 捕获）
    _registerASREngines();
    _engineManager.registerMTEngine(
      LlamaMTEngine.kEngineId,
      () => LlamaMTEngine(),
    );

    // ---- 选择「用哪套引擎」----
    //
    // 按「有什么就加载什么」：缺 ASR 只加 MT，缺 MT 只加 ASR，两个都缺则只刷 VAD。
    // 这样按需下载才生效，避免「只装了 MT 却因 ASR 缺失而完全不加载」。
    String? engineNote;
    var asrReady = false;
    var mtReady = false;

    try {
      final status = await ModelStorage.instance.inspect();
      if (!status.hasError) _refreshInstalledMtVariants(status);
      if (status.hasError) {
        engineNote = '模型检测失败：${status.error}';
      } else {
        asrReady = await _isSelectedAsrReady(status);
        mtReady = status.mtReady;
        if (asrReady && mtReady) {
          engineNote = '模型齐全，正在加载真实引擎';
        } else if (asrReady || mtReady) {
          engineNote =
              '模型部分就绪（'
              '${asrReady ? 'ASR 已装' : 'ASR 缺失'} / '
              '${mtReady ? 'MT 已装' : 'MT 缺失'}），按已装组件加载';
        } else {
          engineNote =
              '模型缺失（${status.presentCount}/${status.totalCount}），'
              '请先到「模型管理」下载';
        }
      }
    } catch (e) {
      engineNote = '模型检测异常：$e';
      log('[TranslationService] 模型检测失败: $e', name: 'TranslationService');
    }

    var asrOk = false;
    var mtOk = false;

    if (asrReady) {
      asrOk = await _selectASREngine();
      if (!asrOk) {
        final reason =
            _lastAsrSwitchNote ?? _summarizeReason(_engineManager.lastASRError);
        engineNote = '真实 ASR 加载失败${reason == null ? '' : '（$reason）'}';
      }
    }

    if (mtReady) {
      mtOk = await _engineManager.switchMTEngine(
        engineId: LlamaMTEngine.kEngineId,
        config: {
          'sourceLang': _mtSourceLang,
          'targetLang': _mtTargetLang,
          'promptStyle': _currentMtPromptStyleName,
          'mtFileName': _currentMtFileName,
          'mtAcceleration': _mtAcceleration.name,
        },
      );
      if (!mtOk) {
        final reason = _summarizeReason(_engineManager.lastMTError);
        engineNote = '真实 MT 加载失败${reason == null ? '' : '（$reason）'}';
      } else {
        // MT 加载成功：同步实际使用的 variant 到持久化（修正权重与模板不匹配时的自动回落）
        final mtEngine = _engineManager.currentMT;
        if (mtEngine is LlamaMTEngine) {
          final actualVariant = mtEngine.variantFromStyle;
          if (actualVariant != _mtModelVariant) {
            _mtModelVariant = actualVariant;
            unawaited(
              AppSettingsStore.instance.saveModelChoice(
                mtVariant: actualVariant,
              ),
            );
            log(
              '[TranslationService] 同步 MT variant 到持久化: ${actualVariant.name}',
              name: 'TranslationService',
            );
          }
        }
      }
    }

    _engineNote = engineNote;
    // 初始化音频捕获服务
    //
    // 必须把**两条**模型路径都解析出来再传进去：
    //
    // - 只传 `sileroModelPath` 时，用户选了 Ten VAD 也永远跑 Silero；
    // - 只传一条时，worker 的降级链（先试另一个模型后端，再退能量 VAD）
    //   中间那一步永远落空 —— 直接退到能量 VAD 会让「切分变差」无法归因。
    //
    // 路径解析失败（平台通道不可用 / 单元测试环境）不中断初始化：
    // 两条都为 null 时 worker 自动用能量 VAD 兜底。
    final vadPaths = await _resolveVadPaths();

    await _audioCapture.initialize(
      sileroModelPath: vadPaths.silero,
      tenVadModelPath: vadPaths.ten,
      preferredBackend: _vadBackend,
      onAudioChunk: _onAudioChunk,
      onStreamStateChanged: _onAudioStreamStateChanged,
    );

    // 把 VAD 后端结论暴露给 UI（首页 / 控制台可展示当前用的是 Silero 还是能量）
    _vadBackendNote = _audioCapture.vadBackendNote;
    log(
      '[TranslationService] VAD 后端=${_audioCapture.vadBackend} '
      'silero=${vadPaths.silero != null} ten=${vadPaths.ten != null} '
      'prefer=${_vadBackend.name} note=$_vadBackendNote',
      name: 'TranslationService',
    );

    if (asrOk && mtOk) {
      _updateStatus('引擎就绪（真实引擎）');
      _lastError = null;
    } else if (!asrReady && !mtReady) {
      // 一个组件都没有：是「还没准备好」，不是「失败」
      _updateStatus('等待模型');
      _lastError = null;
    } else {
      // 走到这里说明有模型但引擎加载失败，engineNote 已在上面被赋成
      // 具体原因（含「原生库缺失 / 加载超时」等），直接透传给用户。
      _lastError = engineNote;
      _updateStatus('初始化失败');
    }

    // 监听引擎变更
    _engineManager.addListener(_onEngineChanged);

    // 恢复悬浮窗显示设置（幂等兜底）
    //
    // 真正的首次恢复已提前到 `initialize()` 开头（见那里的长注释：真机上
    // 晚调用会让快照目录解析在高负载期超时、失败预算耗尽后永久禁写）。
    // 这里保留一次：`load()` 以 `_loaded` 幂等，只有前面那次失败时才会重做。
    //
    // 仍必须在 `_overlay.warmUp()` 之前：show() 要用 position 决定 gravity。
    await OverlaySettingsStore.instance.load();

    // 订阅悬浮窗反向控制通道
    _subscribeOverlayCommands();

    // v0.28.7：二遍校正（若用户打开了开关且模型已下载）
    //
    // 放在最后：它是一个 229MB 离线模型的加载，不能让它的耗时拖慢
    // 主 ASR / MT 的就绪。失败静默（校正器是可选增强）。
    unawaited(_syncSecondPassEngine());

    // 预热悬浮窗引擎
    //
    // 冷启动 overlayMain 大约要 5s（插件文档也提到这一点），
    // 如果等用户点「开始」才创建，会出现「点了开始、几秒后字幕条才冒出来」
    // 的体感延迟。这里在 App 初始化阶段就建好引擎（此时用户还在首页），
    // 点开始时是热的。失败不影响功能，warmUp() 内部已吞掉异常。
    unawaited(_overlay.warmUp());
  }

  // ---------------------------------------------------------------------------
  // 定稿二遍校正（v0.28.7）
  // ---------------------------------------------------------------------------

  /// 按开关状态初始化/释放二遍校正器
  ///
  /// 关 → 释放离线引擎（把 229MB 的内存还回去）；
  /// 开 → 加载 SenseVoice 离线引擎（失败静默降级，note 里写明原因）。
  Future<void> _syncSecondPassEngine() async {
    if (!_secondPassEnabled) {
      await _secondPass.dispose();
      return;
    }
    // 语言取当前「识别语种」：SenseVoice 用它决定解码语言
    final lang = _asrLanguage == 'auto' ? 'auto' : _asrLanguage;
    await _secondPass.initialize(language: lang, npu: _asrNpu);
    notifyListeners();
  }

  /// 打开/关闭定稿二遍校正（落盘 + 立即生效）
  Future<void> setSecondPassEnabled(bool enabled) async {
    if (_secondPassEnabled == enabled) return;
    _secondPassEnabled = enabled;
    await AppSettingsStore.instance.saveSecondPass(enabled);
    await _syncSecondPassEngine();
    notifyListeners();
  }

  /// 打开/关闭 ASR 的 NPU（NNAPI）计算后端（v0.28.9）
  ///
  /// 落盘 + 立即重载引擎：ASR 的 provider 只在 `initialize()` 时传给
  /// sherpa-onnx，运行中改不了，所以必须重建 isolate。
  /// 重载期间服务若在运行会自动「停 → 起」（见 [reloadEngines]）。
  Future<void> setAsrNpu(bool enabled) async {
    if (_asrNpu == enabled) return;
    _asrNpu = enabled;
    await AppSettingsStore.instance.saveAsrNpu(enabled);
    notifyListeners();
    await reloadEngines();
    notifyListeners();
  }

  /// 订阅「overlay → 主 App」的控制命令
  ///
  /// 通道说明：`FlutterScreenOverlay.overlayListener` 与 `shareData()`
  /// 共用插件那一条 `BasicMessageChannel`，但方向相反 ——
  /// 这里收到的是**悬浮窗进程**发出来的消息。
  ///
  /// 注意 `overlayListener` 的 getter 内部会 `setMessageHandler`，
  /// **每取一次就覆盖一次**。所以只能在这里订阅一次并保存
  /// `StreamSubscription`；不要在多处调 `overlayListener`。
  void _subscribeOverlayCommands() {
    _overlayCommandSub?.cancel();
    try {
      _overlayCommandSub = FlutterScreenOverlay.overlayListener.listen((
        dynamic data,
      ) {
        if (data is! Map) return;
        final command = readCommand(data);
        if (command == null) {
          log('[Overlay] 收到未知消息: $data', name: 'TranslationService');
          return;
        }
        unawaited(_handleOverlayCommand(command));
      });
    } catch (e) {
      // 测试环境 / 平台通道不可用：降级为「无反向控制」，不影响翻译主链路
      log('[Overlay] 订阅控制通道失败: $e', name: 'TranslationService');
    }
  }

  /// 处理来自悬浮窗的用户操作
  ///
  /// 每个分支都遵循同一个原则：**先改权威状态，再广播回去**。
  /// 只改本地不广播的话，悬浮窗上显示的会是旧值（它自己先改了本地快照，
  /// 但我们这边如果算出不同的结果——比如已经到上限——它就会一直显示错的）。
  Future<void> _handleOverlayCommand(OverlayCommand command) async {
    log('[Overlay] 收到命令: ${command.wire}', name: 'TranslationService');

    switch (command) {
      case OverlayCommand.requestSync:
        // 悬浮窗刚起来（或被重建），把完整状态推过去
        _overlayDismissedByUser = false;
        await _pushOverlaySettings();
        await _pushOverlayState();
        // 窗口刚重建时字幕是空的，把最后一句话补回去，
        // 否则用户切了个位置就看不到刚才的译文了。
        _resendLastSubtitle();

      case OverlayCommand.fontIncrease:
        await _updateOverlaySettings(
          OverlaySettingsStore.instance.current.withLargerFont,
        );

      case OverlayCommand.fontDecrease:
        await _updateOverlaySettings(
          OverlaySettingsStore.instance.current.withSmallerFont,
        );

      case OverlayCommand.cycleOpacity:
        await _updateOverlaySettings(
          OverlaySettingsStore.instance.current.withNextOpacity,
        );

      case OverlayCommand.cycleBackground:
        // 切换背景色预设。overlay 已先本地生效，这里负责持久化 + 广播正确值。
        await _updateOverlaySettings(
          OverlaySettingsStore.instance.current.withNextBackground,
        );

      case OverlayCommand.cyclePosition:
        await _cycleOverlayPosition();

      case OverlayCommand.toggleOrder:
        // 切换「原文在上 / 译文在上」。overlay 已经先本地生效了，
        // 这里负责持久化并广播正确值回去。
        final current = OverlaySettingsStore.instance.current;
        final next = current.order == SubtitleOrder.sourceFirst
            ? SubtitleOrder.targetFirst
            : SubtitleOrder.sourceFirst;
        await _updateOverlaySettings(current.copyWith(order: next));

      case OverlayCommand.toggleSourceVisible:
        // 原文显隐：overlay 已先本地生效，这里负责持久化 + 广播权威值。
        //
        // 不允许两行同时隐藏 —— 那样窗口里什么都没有，用户会判成
        // 「悬浮窗又不见了」，正是本项目反复踩的失败模式。此时把两行
        // 都恢复显示：广播回去的正确值会让 overlay 撤回它的乐观改动。
        final curSrc = OverlaySettingsStore.instance.current;
        final nextSrc = (curSrc.showSource && !curSrc.showTarget)
            ? curSrc.copyWith(showSource: true, showTarget: true)
            : curSrc.copyWith(showSource: !curSrc.showSource);
        await _updateOverlaySettings(nextSrc);

      case OverlayCommand.toggleTargetVisible:
        final curDst = OverlaySettingsStore.instance.current;
        final nextDst = (curDst.showTarget && !curDst.showSource)
            ? curDst.copyWith(showSource: true, showTarget: true)
            : curDst.copyWith(showTarget: !curDst.showTarget);
        await _updateOverlaySettings(nextDst);

      case OverlayCommand.toggleRowIcons:
        // 行首图标显隐：overlay 已先本地生效，这里持久化 + 广播权威值。
        // 与文字显隐无关，所以没有「至少留一行」那种互斥保护。
        final curIcon = OverlaySettingsStore.instance.current;
        await _updateOverlaySettings(
          curIcon.copyWith(showRowIcons: !curIcon.showRowIcons),
        );

      case OverlayCommand.cycleTextColor:
        // 文字颜色循环切换（v0.23.0）：overlay 已先本地生效，这里持久化 + 广播。
        final curText = OverlaySettingsStore.instance.current;
        await _updateOverlaySettings(
          curText.copyWith(textColor: curText.textColor.next),
        );

      case OverlayCommand.toggleTextShadow:
        // 文字阴影开关（v0.23.0）：同上。
        final curShadow = OverlaySettingsStore.instance.current;
        await _updateOverlaySettings(
          curShadow.copyWith(textShadow: !curShadow.textShadow),
        );

      case OverlayCommand.hideOverlay:
        // 用户主动收起：只关窗口，服务继续跑
        _overlayDismissedByUser = true;
        await _overlay.hide();
        _clearOverlayIssue();
        notifyListeners();

      case OverlayCommand.stopService:
        // 完全停止：窗口在 stopService 内部先关，避免闪一条空字幕
        _overlayDismissedByUser = false;
        await stopService();
    }
  }

  /// 保存设置并广播给悬浮窗
  ///
  /// 供 UI（主界面设置区）调用。悬浮窗自己调的是内部命令路径，
  /// 但最终都会走到这里，保证「只有一个地方写设置」。
  Future<void> updateOverlaySettings(OverlaySettings next) =>
      _updateOverlaySettings(next);

  /// 循环切换悬浮窗位置（供 UI 调用）
  Future<void> cycleOverlayPosition() => _cycleOverlayPosition();

  /// 保存设置并广播给悬浮窗
  Future<void> _updateOverlaySettings(OverlaySettings next) async {
    final store = OverlaySettingsStore.instance;
    if (next == store.current) {
      // 值没变（比如字号已到上限）：仍要广播一次。
      // 悬浮窗是「先本地改再发命令」，它可能已经乐观地把字改大了，
      // 不回一条正确值，界面就会停在一个不存在的字号上。
      await _pushOverlaySettings();
      return;
    }
    await store.save(next);
    await _pushOverlaySettings();
    notifyListeners();
  }

  /// 循环切换悬浮窗位置
  ///
  /// 位置只能靠关窗重开生效（gravity 不可原地改），
  /// 而重开后 overlay 会发 `requestSync` 回来，所以这里不用额外推状态。
  Future<void> _cycleOverlayPosition() async {
    if (!_isServiceRunning || _overlayDismissedByUser) {
      // 窗口没显示时也允许改设置，留着下次显示用
      final next = OverlaySettingsStore.instance.current.withNextPosition;
      await OverlaySettingsStore.instance.save(next);
      notifyListeners();
      return;
    }

    final next = OverlaySettingsStore.instance.current.withNextPosition;
    await OverlaySettingsStore.instance.save(next);

    final result = await _overlay.reposition(next.position);
    _applyOverlayResult(result);
    if (!result.ok) {
      log(
        '[TranslationService] 切换位置后悬浮窗未能显示: ${result.reason}',
        name: 'TranslationService',
      );
    }
    notifyListeners();
  }

  /// 把当前设置推给悬浮窗
  Future<void> _pushOverlaySettings() async {
    try {
      await FlutterScreenOverlay.shareData({
        'type': OverlayMessageType.settings,
        ...OverlaySettingsStore.instance.current.toMap(),
      });
    } catch (e) {
      log('[Overlay] 推送设置失败: $e', name: 'TranslationService');
    }
  }

  /// 把服务运行状态推给悬浮窗
  Future<void> _pushOverlayState() async {
    try {
      await FlutterScreenOverlay.shareData({
        'type': OverlayMessageType.state,
        'serviceRunning': _isServiceRunning,
      });
    } catch (e) {
      log('[Overlay] 推送状态失败: $e', name: 'TranslationService');
    }
  }

  /// 把最后一句话重新推给刚重建的悬浮窗
  ///
  /// 窗口重建后 overlay widget 是全新的，字幕已经清空。
  /// 不补这一下，用户点「切换位置」就会看到字幕消失。
  void _resendLastSubtitle() {
    if (_subtitleBuffer.isEmpty) return;
    final last = _subtitleBuffer.first;
    _pendingSourceText = last.sourceText;
    _pendingTranslatedText = last.translatedText;
    _pendingIsFinal = last.isFinal;
    // 补发的是「当前这一条」，不是校正修订（窗口刚重建，卡片是空的）
    _pendingReplaceLast = false;
    _sendToOverlay();
  }

  /// 音频块回调（来自音频捕获服务）
  ///
  /// v0.8.0：收到的是**连续原始 PCM**（不再等 VAD 切段），
  /// 直接转给 ASR 的流式识别器。切句完全交给识别器自带的端点检测。
  void _onAudioChunk(Uint8List audioData) {
    if (_isServiceRunning) {
      _engineManager.pushAudioToASR(audioData);
      // v0.28.7：顺手留一份最近音频给二遍校正（定稿时取「这一句」用）。
      // 只在启用校正时写，省掉无用的 memcpy。
      if (_secondPassEnabled) _audioRing.add(audioData);
    }
  }

  /// 音频流状态变化（v0.28.8）
  ///
  /// ## 为什么断流必须主动收尾（用户真机反馈）
  ///
  /// 「说到中断，或者切后台导致音频断了之后，后面那一小段都在乱翻译」。
  ///
  /// 流式 zipformer 的定稿靠**句尾静音**触发端点。流一断，音频不再进
  /// 识别器，端点永远等不到 —— 半句停在「未定稿」状态；等链路恢复，
  /// 新音频接在旧解码器状态上，模型把两段不连续的声音当成同一句，
  /// 于是吐出一截既不是前句也不是新句的乱码。
  ///
  /// 这里在断流那一刻做两件事：
  /// 1. 让识别器把已收到的半句**立即定稿**（`flushUtterance`）——
  ///    哪怕只剩最后一个字，也要按用户要求翻出来；
  /// 2. 清掉待办队列里的中间态与句起点：断流时正在飞的中间态已经
  ///    没有意义，半句定稿会以 isFinal 重新入队。
  ///
  /// 链路恢复（`connected == true`）时只清标记：下一句从头开始，
  /// 句起点复位（断流期间没有音频，旧起点已无意义）。
  void _onAudioStreamStateChanged(bool connected) {
    if (!_isServiceRunning) return;
    if (!connected) {
      if (_audioStreamBroken) return;
      _audioStreamBroken = true;
      log(
        '[TranslationService] 音频流中断：收尾当前句并重置识别器状态',
        name: 'TranslationService',
      );
      // 1) 识别器侧：把已收到的半句当句子收尾（若已有文本会走 isFinal）
      unawaited(_engineManager.flushASRUtterance());
      // 2) 服务侧：清掉「这一句的音频起点」，恢复后按新句重新记
      _secondPassStartBytes = -1;
      // 3) 让仍在飞的翻译作废：断流那一刻的中间态不该再上屏
      _mtRunId += 1;
      _queuedHasWork = false;
      _queuedText = '';
      _queuedIsFinal = false;
      _queuedFromCorrection = false;
      return;
    }
    if (!_audioStreamBroken) return;
    _audioStreamBroken = false;
    _secondPassStartBytes = -1;
    _audioRing.clear();
    log(
      '[TranslationService] 音频流已恢复：识别状态重置，等待新句',
      name: 'TranslationService',
    );
  }

  /// 音频流是否处于断流状态（v0.28.8）
  bool _audioStreamBroken = false;

  /// 把引擎的失败原因压成一句能塞进 UI 的短文本
  ///
  /// 引擎写进 `lastError` 的原因往往很长（含底层 FFI 报错、路径、堆栈提示），
  /// 直接拼进 `engineNote` 会把界面撑爆。这里只保留「最关键的那一层含义」。
  ///
  /// 识别优先级：
  /// 1. 原生库缺失（ABI 不匹配）—— 这是当前最可能的原因；
  /// 2. 模型文件缺失；
  /// 3. 其余情况截断原文。
  String? _summarizeReason(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final text = raw.trim();

    if (text.contains('libllama.so') ||
        text.contains('libmtmd.so') ||
        text.contains('原生库')) {
      // 用户看到这句就能自己去下对应架构的包，或换 arm64 设备
      return '当前 APK 架构不含 llama.cpp 原生库，请用 arm64-v8a 版本';
    }
    if (text.contains('未检测到翻译模型') || text.contains('*.gguf')) {
      return '未检测到翻译模型（*.gguf）';
    }
    if (text.contains('超时') || text.contains('Timeout')) {
      return '加载超时';
    }
    if (text.contains('out of memory') || text.contains('OOM')) {
      return '内存不足';
    }

    // 兜底：截到 60 字，避免把整段堆栈塞进状态栏
    const maxLen = 60;
    return text.length <= maxLen ? text : '${text.substring(0, maxLen)}…';
  }

  void _onEngineChanged(EngineTypeEnum engineType, String? engineId) {
    final typeStr = engineType == EngineTypeEnum.asr ? 'ASR' : 'MT';
    _updateStatus(
      engineId != null ? '$typeStr 引擎已切换: $engineId' : '$typeStr 引擎已停止',
    );
    notifyListeners();
  }

  /// 启动翻译服务
  Future<void> startService() async {
    if (_isServiceRunning) return;

    _updateStatus('正在启动服务...');
    _clearError();

    try {
      // 启动 ASR
      await _engineManager.startASR(
        onResult: _onASRResult,
        onError: _onASRError,
      );

      // 启动音频捕获
      await _audioCapture.start();

      _isServiceRunning = true;
      // 新一轮服务：性能统计从零开始，避免上一轮的数字污染复测结论
      _perf.reset();
      // v0.14.0：**不清字幕历史**。历史是用户资产，停一次就全没了是 bug。
      // 改为递增会话序号，新字幕带上新序号，UI 在序号变化处画分隔线。
      _sessionSeq++;
      // 新一轮服务：清空流式翻译的全部状态。
      // 不清的话，上一轮的译文链会作为 previousTranslation 传给模型，
      // 导致新一句话被"嫁接"到旧字幕上。
      _resetStreamingState();
      // v0.27.0：启动门槛的时间锚点（见 _onASRResult 里的 suppressEarlyTranslation）。
      // ⚠️ 必须放在 _resetStreamingState() 之后：那个函数会把锚点清成 null。
      _serviceStartMs = DateTime.now().millisecondsSinceEpoch;
      // 把「用户主动收起」的意图清掉，
      // 否则上一轮收起过，这一轮点了开始却看不到悬浮窗。
      _overlayDismissedByUser = false;

      // 显示悬浮字幕窗口
      //
      // 顺序很重要：必须放在「音频真的开始流」之后。
      // 否则用户点了开始、但屏幕录制授权被拒（start() 已抛异常走到 catch），
      // 悬浮窗却已经挂出来了 —— 屏幕上留一条永远「等待语音输入...」的黑条。
      await _syncOverlayWithServiceState();

      _updateStatus('服务运行中...');
      // 服务真正跑起来后才开始体检：start 之前引擎还没 start，
      // 立刻检查必然「未响应」，会白白消耗一次失败配额。
      startHealthCheck();
      notifyListeners();
    } catch (e, stack) {
      _lastError = '启动失败: $e';
      _updateStatus('启动失败');
      log(
        'TranslationService start error: $e\n$stack',
        name: 'TranslationService',
      );
      // 启动失败时确保不会遗留一个假运行的悬浮窗
      await _overlay.hide();
      _clearOverlayIssue();
      notifyListeners();
    }
  }

  /// 把悬浮窗状态同步到「服务是否运行」
  ///
  /// 悬浮窗单独失败**不应该**让翻译服务失败：字幕条是展示层，
  /// 音频与翻译是核心链路。所以这里只记录原因，不抛出。
  Future<void> _syncOverlayWithServiceState() async {
    if (!_isServiceRunning) {
      await _overlay.hide();
      _clearOverlayIssue();
      return;
    }

    // 用户主动收起了悬浮窗：尊重这个意图，不要把窗口硬拉出来。
    // 否则「收起」按钮等于无效 —— 只要任何一次同步就会重新弹出。
    if (_overlayDismissedByUser) {
      return;
    }

    final result = await _overlay.show();
    _applyOverlayResult(result);
    // 无论成败都刷新一次原生诊断快照，让主界面的「诊断」卡片
    // 能直接显示失败落在哪一项（权限 / 服务 / View / 挂载 / 引擎缓存）。
    await _overlay.refreshDiagnostics();
    if (!result.ok) {
      // 把 code 一并打出来：真机复测时靠它区分「权限没给」/
      // 「前台服务被后台启动限制挡住」/「服务起来了但 View 没挂上」。
      log(
        '[TranslationService] 悬浮窗未能显示: code=${result.code} '
        'reason=${result.reason}',
        name: 'TranslationService',
      );
    } else {
      // 窗口刚开：overlay 那边是全新的（甚至连引擎都是刚热的），
      // 不会自己知道当前服务状态和设置，主动推一遍。
      await _pushOverlaySettings();
      await _pushOverlayState();
    }
  }

  /// 手动重试显示悬浮窗（供 UI 的「悬浮窗未显示」提示条调用）
  ///
  /// 典型场景：用户点了开始，但悬浮窗权限此前被拒；
  /// 去系统设置里授权后回到 App，点一下即可补上，不必停止再启动服务。
  Future<OverlayShowResult> retryOverlay() async {
    if (!_isServiceRunning) {
      return const OverlayShowResult(
        ok: false,
        code: 'NOT_RUNNING',
        reason: '翻译服务未运行，悬浮窗无需显示',
      );
    }
    // 手动重试是用户的明确意图：即使之前点过「收起」，也应当重新显示。
    _overlayDismissedByUser = false;
    final result = await _overlay.show();
    _applyOverlayResult(result);
    await _overlay.refreshDiagnostics();
    if (result.ok) {
      await _pushOverlaySettings();
      await _pushOverlayState();
      _resendLastSubtitle();
    }
    notifyListeners();
    return result;
  }

  /// 停止翻译服务（幂等：多次调用、状态不一致都安全）
  Future<void> stopService() async {
    // v0.18.4：去掉早退。无论 _isServiceRunning 如何，都要把窗口、引擎、音频、定时器全清干净。
    // 这样「点停止没反应」的三种可能（通道断/已被别处停/UI 路径错）全被兜底：
    // 即使服务本来就没跑，也要把可能残留的 overlay / 引擎 isolate / 定时器关掉。
    log(
      '[StopProbe] stopService enter: _isServiceRunning=$_isServiceRunning '
      'status=$_statusMessage overlayShowing=${_overlay.isShowing} '
      'dismissed=$_overlayDismissedByUser',
      name: 'TranslationService',
    );

    _updateStatus('正在停止服务...');

    // 先停体检：stop 过程中引擎会一个个置空，
    // 体检会把这些中间态判成「挂了」并触发一次多余的重载。
    stopHealthCheck();

    try {
      // 先关悬浮窗：停止过程中引擎会清空字幕，
      // 若窗口还挂着会闪一下空的「等待语音输入...」再消失。
      await _overlay.hide();
      _clearOverlayIssue();
      // 服务停了，「收起」这个意图就不再有意义，清掉，
      // 免得上一条收起状态残留到下一轮启动。
      _overlayDismissedByUser = false;

      await _engineManager.stopASR();

      // 停止音频捕获
      await _audioCapture.stop();

      _isServiceRunning = false;
      // 停止时也要清掉流式状态：本轮已定稿的句子不该出现在下一轮的
      // previousTranslation / 前文上下文里。
      _resetStreamingState();
      // 停止时打一份完整摘要：真机跑完一轮后，直接从 logcat 取这行即可。
      log('[Perf] 汇总 ${_perf.oneLine}', name: 'TranslationService');
      _updateStatus('服务已停止');
      if (!_disposing) notifyListeners();
    } catch (e, stack) {
      _lastError = '停止失败: $e';
      _updateStatus('停止失败');
      debugPrint('TranslationService stop error: $e\n$stack');
      notifyListeners();
    }
  }

  /// 切换服务运行状态
  Future<void> toggleService() async {
    if (_isServiceRunning) {
      await stopService();
    } else {
      await startService();
    }
  }

  /// 推送音频数据到 ASR
  Future<void> pushAudio(List<int> audioData) async {
    if (!_isServiceRunning) return;
    await _engineManager.pushAudioToASR(audioData);
  }

  /// ASR 结果回调 —— **实时字幕的核心链路**
  ///
  /// ## v0.8.0：中间结果也翻译
  ///
  /// 旧实现只在 `isFinal` 时翻译，等于「等整句说完再翻」：
  /// 用户说 5 秒，前 5 秒屏幕全空。这不是实时翻译。
  ///
  /// 现在每次 ASR 文本变化都触发一次翻译，并把「本句上一版译文」
  /// 一起交给模型 —— 这正是 StreamRevise 系列被设计出来的用法：
  ///
  /// | 时刻 | ASR 文本 | 传给模型的 previousTranslation | 模型行为 |
  /// |---|---|---|---|
  /// | t0 | "I want to" | ""（首译） | 译出半句，不猜后文 |
  /// | t1 | "I want to go" | "我想" | 保留"我想"，只补新内容 |
  /// | t2 | "I want to go home" | "我想去" | 保留"我想去"，补"回家" |
  /// | t3（定稿） | 同上 | "我想去回家" | 补齐结尾标点，收尾 |
  ///
  /// ## 并发控制
  ///
  /// 模型一次只能跑一个生成。ASR 每 ~300ms 就可能更新一次，
  /// 如果不加控制会堆积请求、越翻越慢（这正是「字幕卡住不动」的成因）。
  ///
  /// 策略：**最新优先**。新文本到来时取消正在跑的那次推理，
  /// 立刻用最新文本重开一次。丢弃的中间态没有价值 ——
  /// 反正下一次会用更完整的文本重译。
  void _onASRResult(ASRResult result) {
    final text = result.text.trim();
    if (text.isEmpty) return;

    // 性能埋点：ASR 推送频率（只统计非空结果，空串没有意义）
    _perf.recordAsrResult(DateTime.now().millisecondsSinceEpoch);
    if (_perf.asrResultCount % 20 == 0) {
      log('[Perf] ${_perf.asrSummary}', name: 'TranslationService');
    }

    log(
      '[TranslationService] ASR: "$text" (final: ${result.isFinal})',
      name: 'TranslationService',
    );

    // 已定稿的句子不再接受新内容（同一句的迟到中间结果直接忽略）
    if (_sentenceFinalized && !result.isFinal) {
      return;
    }

    // v0.28.7：新句开始时记下「这一句的音频起点」
    //
    // ASR 结果相对音频有滞后（流式 zipformer 的右看窗口约 0.6~1.0s），
    // 所以起点要往前回退一点，否则这一句的头几个字会被切掉。
    // 用「首次收到本句结果」作为触发点：_secondPassStartBytes 为负
    // 表示「上一句刚定稿，还没记过起点」。
    if (_secondPassStartBytes < 0) {
      const lookbackMs = 1500;
      final lookbackBytes = lookbackMs * 32; // 16kHz×16bit = 32 B/ms
      final start = _audioRing.totalWritten - lookbackBytes;
      _secondPassStartBytes = start < 0 ? 0 : start;
    }

    _currentPartialText = text;
    // v0.40.0：新句（上一句已提交，_sentenceSource 为空）分配段落 ID。
    // 同一句的后续中间结果与定稿都沿用这个 ID。
    if (_sentenceSource.isEmpty) {
      _currentSegmentId = ++_segmentSeq;
      _segmentFirstAsrMs = DateTime.now().millisecondsSinceEpoch;
    }
    _sentenceSource = text;

    // ## v0.28.8：定稿门槛只剩「非中/英/日文字」一道
    //
    // v0.28.7 曾按长度丢弃 1~2 字符定稿（`うっ` → 「说。」）。
    // 用户明确要求反过来：**哪怕最后一个字组不成词，也要把它翻出来**
    // —— 短句是真实语音，不是噪声。真正的垃圾来自断流后的幻觉，
    // 那一类靠「不含中/英/日字符」过滤 + 断流复位（见 _onAudioStreamBroken）。
    if (result.isFinal && _isUnsupportedFinal(text)) {
      log(
        '[TranslationService] 定稿噪声（不含中/英/日字符），'
        '已丢弃: "$text"',
        name: 'TranslationService',
      );
      // 丢弃的这条定稿也算「这一句结束了」——句起点必须复位，
      // 否则下一句会沿用上一句的起点，把这两段音频一起送去校正。
      _discardNoiseSentence();
      return;
    }

    // ## v0.16.6：原文必须**立刻**上屏，不能陪着 MT 一起等
    //
    // 真机实测（用户原话）：「出第1个字或者几个字的时候是不动的，
    // 然后等字符出现到了那个中间那里，它才展开。」
    //
    // 根因：旧实现这里只 `_enqueueTranslation`，原文一个字都不推。
    // 悬浮窗唯一的数据源是 `_scheduleDebouncedUpdate`，而它只在
    // 「MT 产出 token」或「定稿」时被调用。于是从「ASR 出首字」到
    // 「MT 吐出首 token」之间的整段时间里，悬浮窗收不到任何更新，
    // 窗口就一直停在初始高度，宽宽的一行字硬挤在原位不动 ——
    // 等 MT 终于吐出第一段译文，才一次性把窗口撑开。
    //
    // 而单飞策略（见下）注定了 MT 首 token 必然慢一拍：它要先跑完
    // 一次 prefill，手机 4 线程上就是秒级。让原文陪它等，观感必然是
    // 「半天不动，然后突然蹦开」。
    // 所以这里独立推一次：原文一到就上屏、就撑窗口。
    // 译文位置先留空，[isFinal] 传 false（这句还没定稿）。
    // 随后 MT 的 token 照旧走 `_onMTChunk`，译文逐字补齐，
    // 窗口高度也会随译文出现再按需调整 —— 但**首帧不用再等它**。
    // 注意：这里刻意**不**额外 `notifyListeners()` ——
    // `_scheduleDebouncedUpdate` 的计时器回调里已经通知过了，
    // 再加一次只会让主界面白重建一遍。
    //
    // ## v0.17.0：不再自己带一份「原文 + 旧译文」
    //
    // 上面那段注释描述的是 v0.16.6 的做法 —— 它把 `_currentTranslatedPartial`
    // 当作译文一起传下去，与 `_onMTChunk` 传的那一份互不同步，正是错位根源。
    // 现在只补写共用基准里的**原文那一半**，译文那一半原样保留
    // （`_pairTranslatedText` 是「这一句目前最新的译文」），
    // 然后由两条链**共用**的一次推送把配对正文送上屏。
    _pairBindSession();
    _pairSourceText = text;
    _scheduleDebouncedUpdate(isFinal: false, scope: 'src');

    // v0.27.0：**开头短句不翻译**。
    //
    // 用户真机反馈：「语音一开始播放的时候，可能没反应过来或者还在初始化，
    // 识别引擎准确率极低，还会产生重复的无意义内容。」
    //
    // worker 侧已经加了启动门槛（warmup + 稳定性），但 ASR isolate 与
    // MT 抢同一个 CPU 时，门槛之后的头几条结果仍可能是「半截音」——
    // 如果每条都去翻译，就是一次 prefill 换一条无意义字幕。
    //
    // 判定：服务刚启动的头 `_startupTranslationGraceMs` 里，**非定稿**
    // 结果照常上屏（原文链不动，首字撑开的体感保留），但**不入队翻译**。
    // 定稿（isFinal）永远放行 —— 它是「这句话说完了」的权威信号。
    bool suppressEarlyTranslation = false;
    if (!result.isFinal && _serviceStartMs != null) {
      final elapsed =
          DateTime.now().millisecondsSinceEpoch - _serviceStartMs!;
      if (elapsed < _startupTranslationGraceMs) {
        suppressEarlyTranslation = true;
      }
    }
    if (suppressEarlyTranslation) {
      log(
        '[TranslationService] 启动初期（<${_startupTranslationGraceMs}ms）'
        '中间结果只上屏不翻译: len=${text.length}',
        name: 'TranslationService',
      );
      return;
    }

    // v0.28.7：**定稿先校正、再翻译**
    //
    // 流式 zipformer 的整句准确率明显不如离线模型（真机实测：
    // `秘伝`→`DEN`、`一口食べる`→`気に`）。定稿是「这句话说完了」的
    // 权威时刻，也是用户真正会看的那一行，值得多等一次离线解码。
    //
    // 流程：定稿到达 → 取这一句的音频 → 离线模型整段解一次 →
    //      用校正结果替换 `_sentenceSource` → 照常走翻译/上屏。
    // 校正有 3s 超时；超时/失败/未启用 → 原样用流式原文，行为与旧版一致。
    if (result.isFinal) {
      _handleFinalWithSecondPass(text);
      return;
    }

    _enqueueTranslation(isFinal: false);
  }

  /// 残句合并门的等待时长（ms）
  static const int _fragmentHoldMs = 1500;

  /// 两阶段重译：静默多久后对刚结束的语义段做质量重译（ms）
  static const int _refineQuietMs = 2000;

  /// 静默重译定时器（v0.40.0）
  Timer? _refineTimer;

  /// 待重译的段落快照（原文 / 旧译文 / 段号 / 旧译文）
  String? _refineSource;
  String? _refineDraft;
  int _refineSegmentId = 0;

  /// 正在等待续句的残句文本（null 表示没有待合并的残句）
  String? _heldFragment;

  /// 等待续句的定时器
  Timer? _fragmentTimer;

  /// 待合并残句的段号（合并后沿用第一段的 ID）
  int _heldFragmentSegmentId = 0;

  /// 是否应当先按住这句、等下一段合并
  bool _shouldHoldForContinuation(String text) {
    if (_mtSourceLang != 'ja') return false;
    return isLikelyIncompleteJapanese(text);
  }

  /// 挂起残句：等下一段合并，超时就单独翻译
  void _holdFragmentForMerge(String text) {
    _fragmentTimer?.cancel();
    _heldFragment = text;
    _heldFragmentSegmentId = _currentSegmentId;
    _fragmentTimer = Timer(
      const Duration(milliseconds: _fragmentHoldMs),
      () {
        final held = _heldFragment;
        _heldFragment = null;
        _fragmentTimer = null;
        if (held == null || _disposing || !_isServiceRunning) return;
        _applyFinalText(held);
      },
    );
  }

  /// 有挂起的残句时，把新到的定稿拼上去一起翻
  String? _consumeHeldFragment(String text) {
    final held = _heldFragment;
    if (held == null) return null;
    _fragmentTimer?.cancel();
    _fragmentTimer = null;
    _heldFragment = null;
    _currentSegmentId = _heldFragmentSegmentId;
    return mergeFragments(held, text);
  }

  /// 定稿：先尝试二遍校正，再走正常的定稿翻译
  ///
  /// ## 时序（关键：不能让用户干等）
  ///
  /// 1. 定稿到达 → **立刻**用流式原文走一遍定稿（上屏 + 翻译），
  ///    用户看到的就是旧版行为，零额外延迟；
  /// 2. 同时发起离线校正；校正回来后，如果结果与流式原文不同，
  ///    用校正文本**重译这一条**（字幕原地更新，不新增一条）。
  ///
  /// 这样「准一点」不会变成「慢一点」：最坏情况是校正超时/失败，
  /// 用户拿到的就是原本那一条；最好情况是几秒后同一行文字被更准的
  /// 版本替换掉。
  ///
  /// 若期间下一句已经定稿（[_secondPassSeq] 变了），旧的校正结果丢弃。
  void _handleFinalWithSecondPass(String streamedText) {
    // v0.40.0：若有挂起的残句，先把新定稿拼上去（合并成一句再翻）。
    final merged = _consumeHeldFragment(streamedText);
    if (merged != null) {
      streamedText = merged;
      _sentenceSource = merged;
      _currentPartialText = merged;
    }
    // v0.40.0：残句合并门。
    //
    // 日语一句常被切两段（换气/拖音），第一段以助词结尾（「私は昨日、」
    // 「駅に行って」）。单独翻译必然语义残缺。此时不立即翻译，
    // 挂 1.5s 等待：下一段若接上就合并翻译，没接上（超时）就照常
    // 按残句翻。等待期间不阻塞上屏——原文照旧先上屏。
    if (_shouldHoldForContinuation(streamedText)) {
      _holdFragmentForMerge(streamedText);
      return;
    }
    // 1) 先用流式原文走正常定稿（不等校正）
    _applyFinalText(streamedText);

    if (!_secondPassEnabled || !_secondPass.isReady) return;

    final pcm = _audioRing.snapshotSince(_secondPassStartBytes);
    _secondPassStartBytes = -1;
    if (pcm.isEmpty) return;

    final seq = ++_secondPassSeq;
    unawaited(() async {
      final corrected = await _secondPass.correct(pcm);
      if (seq != _secondPassSeq) return;
      if (_disposing || !_isServiceRunning) return;
      if (corrected == null || corrected.isEmpty) return;
      if (corrected == streamedText) return;
      log(
        '[TranslationService] 二遍校正: "$streamedText" → "$corrected"',
        name: 'TranslationService',
      );
      _applyCorrectedFinal(streamedText, corrected);
    }());
  }

  /// 校正结果先到、定稿翻译还没结束时，暂存在这里（v0.28.7）
  ///
  /// ## 为什么必须暂存（时序算一下就明白）
  ///
  /// 离线校正一次约 300~800ms，而定稿翻译要 1~2s —— **校正通常先回来**。
  /// 那一刻 `_subtitleBuffer.first.isFinal` 还是 false（定稿那条还没落盘），
  /// 直接 return 就把校正结果丢了 → 功能等于永远不生效。
  ///
  /// 所以先存起来，等 `_commitSentence` 落盘后再走 `_applyCorrectedFinal`。
  String? _pendingCorrection;

  /// 暂存的那条校正对应哪一句流式原文（防止套到下一句上）
  String? _pendingCorrectionFor;

  /// 校正结果回来后，替换刚定稿那一条的原文并重译
  ///
  /// 只在「那条定稿还挂在缓冲顶部」时才替换 —— 否则说明用户已经往下
  /// 说了新句子，这时候改旧条目会让屏幕上的内容对不上号。
  void _applyCorrectedFinal(String streamedText, String corrected) {
    // 离线模型也可能吐非三语种幻觉：宁可保留流式原文，也不要拿它去替换
    if (_isUnsupportedFinal(corrected)) return;

    if (_subtitleBuffer.isEmpty) return;
    final top = _subtitleBuffer.first;
    if (!top.isFinal || top.sourceText != streamedText) {
      // 定稿那条还没落盘（校正比定稿翻译快，这是常态）→
      // v0.28.10：先试**抢占**（把还在跑/还在排队的那次「用错误流式原文
      // 做的定稿翻译」直接取消，换成校正版翻一次），抢不到才退回暂存。
      if (_sentenceSource == streamedText) {
        if (_applyCorrectionToInFlightFinal(corrected)) return;
        _pendingCorrection = corrected;
        _pendingCorrectionFor = streamedText;
      }
      return;
    }

    // 原地换掉原文（译文随后由重新翻译覆盖）
    _subtitleBuffer[0] = SubtitleEntry(
      sourceText: corrected,
      translatedText: top.translatedText,
      timestamp: top.timestamp,
      isFinal: true,
      sourceLang: top.sourceLang,
      targetLang: top.targetLang,
      sessionSeq: top.sessionSeq,
    );
    _currentPartialText = corrected;
    _sentenceSource = corrected;
    _pairBindSession();
    _pairSourceText = corrected;
    // v0.28.7：`_commitSentence` 落盘时把配对正文清空了，这里必须把译文那一半
    // 填回「刚才定稿的那一版译文」。不填的话这次推送的 translatedText 是空串，
    // 字幕缓冲里那条的译文会被刷没 —— 用户会看到译文空白 1~2 秒直到重译回来。
    _pairTranslatedText = top.translatedText;
    // v0.28.7：校正后的原文与流式原文公共前缀可能为 0（`DEN…` → `秘伝…`），
    // overlay 的续写判定会当成新句子 → 屏幕上同时留着错的那张。
    // replaceLast 让它无条件覆盖最后一张卡片。
    _scheduleDebouncedUpdate(isFinal: true, scope: 'src', replaceLast: true);
    // v0.28.7：这是「校正后的重译」，不是新句子 —— fromCorrection 让它
    // 不再往 `_recentSources` 里塞第二份同样的前文上下文。
    _enqueueTranslation(isFinal: true, fromCorrection: true);
    notifyListeners();
  }

  /// 校正结果到达时，如果「用流式原文做的那次定稿翻译」还在排队或在跑，
  /// 直接抢占它 —— 把注定要被覆盖的那次推理取消，换成校正文本翻一次。
  ///
  /// ## 为什么这是「提速」的关键（v0.28.10）
  ///
  /// 旧流程是串行的两次翻译：
  ///   1. 定稿到达 → 用**错误的**流式原文发起定稿翻译（1~2s）
  ///   2. 校正回来 → 再发起一次定稿翻译（又 1~2s）
  ///
  /// 两次都占着单飞 MT，总耗时 2~4s。快语速下下一句早就说完了，
  /// 字幕永远追不上。而第 1 次翻译的结果本来就会被第 2 次覆盖 ——
  /// 它唯一的价值是「让用户早点看到一版（可能错的）译文」。
  ///
  /// 但校正只要 300~800ms 就回来了，通常远早于第 1 次翻译结束。
  /// 此时第 1 次翻译还没产出多少内容，直接取消它、改用校正文本翻译，
  /// 总耗时就从「两次串行」变成「一次」，这是最直接的提速。
  ///
  /// 只有「定稿翻译还在排队 / 刚开跑」时才抢占；已经跑完的（顶部条目
  /// 已 isFinal）走 [_applyCorrectedFinal] 的原地替换路径。
  bool _applyCorrectionToInFlightFinal(String corrected) {
    // 只有「这次定稿翻译还没落盘」才可能抢到
    if (!_mtLoopRunning) return false;
    if (!_runningIsFinal) return false;
    if (_runningSourceText != _sentenceSource) return false;
    // 校正结果本身就是最终原文：直接换掉，再发起一次定稿翻译
    _sentenceSource = corrected;
    _currentPartialText = corrected;
    _pairBindSession();
    _pairSourceText = corrected;
    // 让仍在跑的那次推理作废，并请求抢占
    _mtRunId += 1;
    _preemptRequested = true;
    final mt = _engineManager.currentMT;
    if (mt is LlamaMTEngine) {
      unawaited(mt.cancel());
    }
    _scheduleDebouncedUpdate(isFinal: false, scope: 'src');
    // 注意：**不是** fromCorrection —— 这句从没落过盘，`_recentSources`
    // 里还没有它，必须按正常定稿写入（否则上下文会少一句）。
    _enqueueTranslation(isFinal: true);
    notifyListeners();
    return true;
  }

  /// 用（可能已校正的）定稿文本走完整的定稿翻译流程
  void _applyFinalText(String text) {
    if (text.isEmpty) return;
    // 校正结果同样要过噪声门槛（离线模型也可能吐非三语种幻觉）
    if (_isUnsupportedFinal(text)) {
      log(
        '[TranslationService] 定稿噪声（不含中/英/日字符），'
        '已丢弃: "$text"',
        name: 'TranslationService',
      );
      return;
    }
    _currentPartialText = text;
    _sentenceSource = text;
    _pairBindSession();
    _pairSourceText = text;
    // 与旧路径保持一致：原文先上屏（isFinal=false，译文还没出来），
    // 定稿的 isFinal=true 由翻译完成时那条 `_scheduleDebouncedUpdate` 负责。
    _scheduleDebouncedUpdate(isFinal: false, scope: 'src');
    _enqueueTranslation(isFinal: true);
  }

  /// 服务启动时刻（ms）—— 启动门槛的时间锚点（v0.27.0）
  int? _serviceStartMs;

  /// 启动后多少毫秒内，非定稿识别结果只上屏、不发起翻译（v0.27.0）
  ///
  /// 1200ms 的依据：流式 zipformer 的编码器/解码器要攒约 1 秒音频上下文
  /// 才稳定；再加上内录（MediaProjection → AudioRecord）刚起流时
  /// 头几块 PCM 可能是空帧/半帧。门槛之内不翻译，避免「无意义的半句」
  /// 反复触发 prefill（真机上就是开头几条乱码字幕 + 卡顿）。
  static const int _startupTranslationGraceMs = 1200;

  /// 定稿文本是否应当丢弃（噪声门槛，v0.28.8）
  ///
  /// 只剩一道判据：整段文本里**一个中/英/日字符都没有** → 别的语种的幻觉
  /// （真机 `ภาษๆ` → 「帕拉纳语。」，泰文根本不在产品语种内）。
  ///
  /// 长度不再作为判据（v0.28.7 的 `_minFinalChars = 3` 已撤销）：
  /// 用户要求「哪怕最后一个字组不成词，也要翻出来」—— 半句、单字、
  /// 2 字符短句都是真实语音，必须上屏并翻译。
  bool _isUnsupportedFinal(String text) {
    final visible = text.replaceAll(RegExp(r'\s+'), '');
    if (visible.isEmpty) return true;
    if (!_hasSupportedScript(visible)) return true;
    return false;
  }

  /// 文本里是否至少有一个属于「中 / 英 / 日」的字符
  ///
  /// 产品范围只有这 3 个语种（6 个方向），所以码点只认：
  /// 拉丁字母、平假名 / 片假名、汉字、数字（半角与全角）。
  /// 别的语种（泰文、西里尔、阿拉伯…）全是 ASR 的幻觉产物。
  bool _hasSupportedScript(String text) {
    for (final rune in text.runes) {
      if (rune >= 0x30 && rune <= 0x39) return true; // 0-9
      if (rune >= 0x41 && rune <= 0x5A) return true; // A-Z
      if (rune >= 0x61 && rune <= 0x7A) return true; // a-z
      if (rune >= 0x3040 && rune <= 0x30FF) return true; // 假名
      if (rune >= 0x4E00 && rune <= 0x9FFF) return true; // 汉字
      if (rune >= 0xFF10 && rune <= 0xFF19) return true; // 全角数字
      if (rune >= 0xFF21 && rune <= 0xFF3A) return true; // 全角 A-Z
      if (rune >= 0xFF41 && rune <= 0xFF5A) return true; // 全角 a-z
    }
    return false;
  }

  /// 丢弃一条噪声定稿（v0.28.7）
  ///
  /// 噪声句在「中间态」阶段可能已经上过屏（ASR 首个字符就是 1 个假名），
  /// 所以不能只是 `return` —— 必须把这一句的全部痕迹收干净：
  ///
  /// 1. 句起点复位（下一句不能沿用这一句的音频区间）；
  /// 2. 译文链基准清零（`_sentenceTranslation` 是下一句的
  ///    `previousTranslation`，留着噪声译文会把新句带偏）；
  /// 3. 让仍在飞的推理作废（它的 token 已经不该上屏）；
  /// 4. 把顶部那条未定稿的噪声字幕从缓冲里摘掉
  ///    （否则主界面的字幕历史里就留着「うっ / 说。」这一行）。
  ///
  /// **不动** `_recentSources`：噪声句从没进过前文上下文。
  void _discardNoiseSentence() {
    _secondPassStartBytes = -1;
    _currentPartialText = '';
    _currentTranslatedPartial = '';
    _sentenceSource = '';
    _sentencePreviousSource = '';
    _sentenceTranslation = '';
    _displayedTranslation = '';
    _lastStreamedPartial = '';
    _pairSourceText = '';
    _pairTranslatedText = '';
    // 让仍在飞的那次推理彻底作废
    _mtRunId += 1;
    _isTranslating = false;
    // 队列里排着的就是这一句，一起作废
    _queuedHasWork = false;
    _queuedText = '';
    _queuedIsFinal = false;
    _queuedFromCorrection = false;
    // v0.28.7：暂存的校正结果也作废（它是给这条噪声句的）
    _pendingCorrection = null;
    _pendingCorrectionFor = null;

    // 摘掉顶部那条未定稿的噪声字幕
    if (_subtitleBuffer.isNotEmpty && !_subtitleBuffer.first.isFinal) {
      _subtitleBuffer.removeAt(0);
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // 单飞翻译调度（v0.9.1）
  // ---------------------------------------------------------------------------
  //
  // ## 为什么必须单飞
  //
  // 旧实现是「每次 ASR 文本变化 -> 立即 cancel 上一次 -> 立刻发起新的」。
  // 在桌面上这没问题，但在手机上这是灾难：
  //
  // 1. 1.8B 模型处理一个带背景信息 + 上一版译文的 prompt，prefill 在
  //    手机 4 线程上要好几秒；ASR 每 ~300ms 就来一次新结果，
  //    于是**每一次都会在 prefill 阶段被打断**，一次完整推理都跑不完。
  // 2. `cancel()` 内部只等 5s 就放弃（见 `LlamaMTEngine.cancel`），
  //    prefill 超过 5s 时它直接返回，新请求立刻 `session.generate()`，
  //    而 worker 侧的 `inFlightGenerateId` 还没清空 ->
  //    llama.cpp 直接报 `another generate is already in flight`。
  //    这就是真机「最后错误: LlamaLibraryException: anot...」的来源。
  // 3. MT 反复抢 CPU 还会把 ASR isolate 挤到几乎没时间片，
  //    音频积压 -> 端点检测失效 -> 「说了一大段只识别出一句」。
  //
  // 现在改成**单飞 + 最新优先**：
  //   - 同一时刻只允许一次 MT 推理；
  //   - 推理期间来的新文本只覆盖「待办槽位」，不打断正在跑的那次；
  //   - 当前推理一结束，立刻用最新文本再跑一次。
  //
  // 代价是「中间态比 ASR 慢一拍」，但换来的是**推理能真正跑完**，
  // 而且不会再和 llama.cpp 的并发闸门打架。
  bool _mtLoopRunning = false;
  bool _queuedHasWork = false;
  String _queuedText = '';
  bool _queuedIsFinal = false;

  /// 排队中的这次请求是不是「二遍校正后的重译」（v0.28.7）
  ///
  /// 校正重译与普通定稿的唯一区别：前文上下文里已经有这一句了，
  /// 不能再 `_recentSources.add` 一次（见 `_commitSentence`）。
  bool _queuedFromCorrection = false;

  /// 正在跑的那次推理是不是「定稿」请求（v0.14.0）
  ///
  /// 用来判断「定稿能不能打断它」：定稿可以抢占中间态，
  /// 但两个定稿之间必须排队（抢占只会让最后一次跑一半就被丢）。
  bool _runningIsFinal = false;
  /// 正在跑的那次翻译的原文（v0.26.0：同文去重）
  String _runningSourceText = '';

  /// 已发出「抢占」请求，等当前推理收尾后立刻开定稿（v0.14.0）
  ///
  /// 中间态一次要跑一两秒，而定稿是用户真正想看的那一句。
  /// 旧实现里定稿只能排在中间态后面，用户就会看到「说完话还要再等一两秒」。
  ///
  /// 做法：定稿入队时立刻 `cancel()` 正在跑的那次，让单飞循环马上空出来。
  /// 但 `session.clear()` 不能和仍在 worker 里跑的旧推理撞车，
  /// 所以在循环里先 `await mt.cancel()`（它内部会等 `_inflight` 收尾）
  /// 再发起新请求 —— 见 `_drainTranslationQueue` 里的处理。
  bool _preemptRequested = false;

  /// 上一次「中间态抢占中间态」发生的时刻（ms）
  ///
  /// v0.28.5：中间态也能抢占，但必须限频。ASR 每 ~300ms 就更新一次，
  /// 若每次都抢占，每次都在 prefill 刚开始就被 cancel —— 一条都跑不完，
  /// 屏幕上反而永远没有译文（比慢更糟）。
  int _lastMidPreemptAtMs = 0;

  /// 中间态抢占的最小间隔（ms）
  ///
  /// v0.29.0（借鉴 Tomoru 草稿节奏）：700 → 1500。
  ///
  /// 旧值 700ms 的依据是「一次 quickPass 的 prefill 典型在 300~600ms」，
  /// 但真机上 1.8B 模型 + 高并发 ASR 时 prefill 常要 1s+，700ms 就 cancel
  /// 等于每次都在 prefill 阶段打断 → 一条译文都跑不完，屏幕上只剩碎片。
  ///
  /// Tomoru 对本地 llama 模型用 1s 的草稿间隔（serialDraftEvery），
  /// 并明确「草稿不打断定稿翻译」。这里取 1500ms：给一次中间态推理
  /// 足够跑完一轮 prefill + 若干 decode 的时间，同时仍能让字幕跟上。
  static const int _midPreemptMinGapMs = 1500;

  /// 草稿翻译（非定稿中间态）的最小发起间隔（ms）
  ///
  /// v0.29.0（借鉴 Tomoru live.go 的 draftEvery / serialDraftEvery）：
  /// 非定稿翻译不再是「ASR 每吐一次就入队」，而是有节奏地发起。
  ///
  /// 真机问题：ASR 每 ~300ms 吐一次中间结果，每次都入队翻译 →
  /// 单飞调度里前一次还没跑完就被覆盖/抢占 → 每次只产出几个字，
  /// 用户看到的就是「一个字一个字地闪跳，不连贯」。
  ///
  /// 500ms 是本地模型下的折中：比 Tomoru 的云端 250ms 保守（手机 CPU
  /// 比云端慢得多），比本地串行的 1s 激进（保住实时性）。
  static const int _draftMinGapMs = 500;

  /// 草稿翻译的最少新增字符数（rune 计数）
  ///
  /// 借鉴 Tomoru draftStep：中文 2 字、日/韩 3 字、英文 6 字母才触发草稿。
  /// 这里统一取 2（最保守），保证「首字即出」的实时感不被门槛拖慢。
  static const int _draftMinNewRunes = 2;

  /// 草稿翻译的最大等待（ms）：超过这个时间即使增量不足也放行
  ///
  /// 慢速说话 / 短句时，增量可能长时间凑不够 2 个 rune。没有这道兜底
  /// 字幕会「卡住不翻」。2s 是用户能感知到「还活着」的上限。
  static const int _draftMaxWaitMs = 2000;

  /// 上次草稿翻译发起的时刻（ms）
  int _lastDraftEnqueuedAtMs = 0;

  /// 上次草稿翻译发起时的文本 rune 数（用于算增量）
  int _lastDraftEnqueuedRunes = 0;

  /// 草稿门槛的兜底定时器（v0.29.0）
  ///
  /// ## 为什么必须有
  ///
  /// 门槛会**丢弃**那些「增量不足」的 ASR 中间结果。但 ASR 只在文本**变化**时
  /// 才上报 —— 一旦文本稳定下来（说话人停顿 / 慢速说话），就再也不会来新回调，
  /// 于是被丢掉的那一版译文永远补不上，字幕卡在旧文本上直到定稿。
  ///
  /// 所以丢弃时必须挂一个定时器：到 `_draftMaxWaitMs` 时如果这一句还没定稿，
  /// 就把当前文本重新送进队列（那时 maxWait 已过，一定能通过门槛）。
  Timer? _draftGateTimer;

  // ---------------------------------------------------------------------------
  // 高压力自适应降级（v0.31.0）
  // ---------------------------------------------------------------------------

  /// 当前生效的草稿发起间隔（ms）
  ///
  /// 基线是 [_draftMinGapMs]（500ms）。持续积压时按档位放大，见
  /// [_updateAdaptiveDraftGap]。
  int _currentDraftGapMs = 500;

  /// 自适应档位：排队等待滑动平均超过该值 → 升一档（ms）
  static const int _adaptiveBacklogStepMs = 1500;

  /// 自适应档位表（ms）：基线 → 1s → 1.5s → 2.5s
  ///
  /// 积压时放慢草稿频率，让每次推理真正跑完；压力回落后再逐档恢复。
  /// 定稿永远不受影响 —— 降级牺牲的只是中间态的刷新频率，不是最终译文。
  static const List<int> _adaptiveGapLadderMs = [500, 1000, 1500, 2500];

  /// 草稿兜底等待在积压时的同步放大倍数
  ///
  /// 草稿间隔拉长到 2.5s 时，2s 的 maxWait 反而比间隔更短，会造成
  /// 「定时器到点重送 → 又被间隔挡住」的空转。maxWait 必须始终 ≥ 当前间隔。
  static const int _adaptiveMaxWaitFloorMs = 3000;

  /// 按最近排队等待的滑动平均调整草稿档位
  ///
  /// 升档快（一次超标就升）、降档慢（需要连续低于基线才降）——
  /// 积压往往瞬间形成，恢复是缓慢的，两个方向不对称才稳定。
  void _updateAdaptiveDraftGap() {
    final avg = _perf.avgQueueWaitMsRecent;
    var idx = _adaptiveGapLadderMs.indexOf(_currentDraftGapMs);
    if (idx < 0) idx = 0;
    if (avg != null && avg >= _adaptiveBacklogStepMs) {
      // 升档：一次超标就动，避免积压继续加深
      if (idx < _adaptiveGapLadderMs.length - 1) {
        idx++;
        _currentDraftGapMs = _adaptiveGapLadderMs[idx];
        log(
          '[Adaptive] 排队积压（滑动平均 ${avg}ms）→ 草稿间隔放宽至 '
          '${_currentDraftGapMs}ms',
          name: 'TranslationService',
        );
      }
      return;
    }
    // 降档：滑动平均低于基线的一半才逐档回落，且要连续两次确认
    if (avg != null && avg < _draftMinGapMs ~/ 2) {
      _adaptiveCalmSamples++;
      if (_adaptiveCalmSamples >= 2 && idx > 0) {
        idx--;
        _currentDraftGapMs = _adaptiveGapLadderMs[idx];
        _adaptiveCalmSamples = 0;
        log(
          '[Adaptive] 压力回落（滑动平均 ${avg}ms）→ 草稿间隔收紧至 '
          '${_currentDraftGapMs}ms',
          name: 'TranslationService',
        );
      }
    } else {
      _adaptiveCalmSamples = 0;
    }
  }

  /// 压力回落的连续确认计数（降档防抖）
  int _adaptiveCalmSamples = 0;

  /// 当前这次推理开始的时刻（ms）
  ///
  /// v0.28.5：中间态抢占不能只看「距上次抢占多久」，还要看
  /// **正在跑的那次已经跑了多久**。刚 prefill 到一半就被 cancel，
  /// 等于一个字都没产出 —— 那比不抢占更糟（字幕彻底不出）。
  int _runningStartedAtMs = 0;

  /// 正在跑的那次推理是否已经吐出过 token（= prefill 已完成）
  ///
  /// v0.28.5：中间态抢占必须看这个。只看时间不够 —— 若 prefill 还没跑完
  /// 就 cancel，等于这次 prefill 白烧、下一次又从零开始，最后一条译文都出不来。
  bool _runningProducedToken = false;

  /// 待办槽位被写入的时间（ms）；用于统计「排队等了多久才开跑」
  int? _queuedAtMs;

  /// 把「翻译当前句」排进待办（最新优先，不打断在跑的推理）
  void _enqueueTranslation({required bool isFinal, bool fromCorrection = false}) {
    // 定稿请求一旦入队，后续迟到的中间结果不得覆盖它的文本。
    if (_queuedIsFinal && !isFinal) return;
    // v0.26.0：同一文本重复入队时直接跳过（ASR 有重复回调，重复跑一次 prefill 是纯浪费）。定稿升级不受此限。
    final pendingText = _sentenceSource;
    if (!isFinal && _queuedHasWork && !_queuedIsFinal && _queuedText == pendingText) {
      return;
    }
    if (!isFinal && _mtLoopRunning && _runningSourceText == pendingText) {
      return;
    }

    // ## v0.29.0：草稿翻译节奏门槛（借鉴 Tomoru live.go 的 draftEvery / draftStep）
    //
    // 非定稿请求不再「ASR 每吐一次就入队」，而是必须同时满足：
    //   1) 距上次草稿发起 ≥ 当前草稿间隔（基线 500ms，见自适应降级）；
    //   2) 原文新增 rune 数 ≥ _draftMinNewRunes（2 个）；
    // 或者距上次发起已超过当前 maxWait 兜底（慢速说话也能出译文）。
    //
    // 为什么：ASR 每 ~300ms 吐一次中间结果，每次都入队翻译 → 单飞调度里
    // 前一次还没跑完就被覆盖/抢占 → 每次只产出几个字 → 用户看到的就是
    // 「一个字一个字地闪跳，不连贯」。有节奏地发起，才能让一次推理真正
    // 跑完 prefill + 一段 decode，译文是「连贯地长出来」而不是「碎片地蹦」。
    //
    // ## v0.31.0：间隔改为自适应（高压力下防止积压雪崩）
    //
    // 长时间高压（连续长句 / 快语速）下，固定 500ms 会让队列永远追不上：
    // 每次推理的耗时（prefill + decode）超过 500ms 时，积压单调加深，
    // 最终表现为「字幕越来越落后 + 每条都只翻一半」。
    // 自适应逻辑见 [_updateAdaptiveDraftGap]：排队等待滑动平均超 1.5s
    // 就逐档放宽间隔（最高 2.5s），回落时逐档收紧。
    //
    // 定稿（isFinal）永远不受此限 —— 它是「这句话说完了」的权威信号。
    if (!isFinal) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final runes = pendingText.runes.length;
      final elapsed = nowMs - _lastDraftEnqueuedAtMs;
      final newRunes = runes - _lastDraftEnqueuedRunes;
      final enoughNewText = newRunes >= _draftMinNewRunes;
      // v0.31.0：入队前先刷新自适应档位（读最近的排队等待滑动平均）
      _updateAdaptiveDraftGap();
      final minGapPassed = elapsed >= _currentDraftGapMs;
      // maxWait 必须始终 ≥ 当前间隔，否则定时器到点也会被间隔挡住（空转）
      final effectiveMaxWait = _draftMaxWaitMs > _currentDraftGapMs
          ? _draftMaxWaitMs
          : _adaptiveMaxWaitFloorMs > _currentDraftGapMs
              ? _adaptiveMaxWaitFloorMs
              : _currentDraftGapMs;
      final maxWaitPassed = elapsed >= effectiveMaxWait;
      if (!maxWaitPassed && !(enoughNewText && minGapPassed)) {
        // 被门槛挡住：挂一个兜底定时器，到点把当前文本补送一次。
        // 不挂的话，文本稳定后不再有 ASR 回调 → 这一版译文永远补不上。
        _draftGateTimer?.cancel();
        final remaining = effectiveMaxWait - elapsed;
        _draftGateTimer = Timer(
          Duration(milliseconds: remaining < 50 ? 50 : remaining),
          () {
            _draftGateTimer = null;
            if (_disposing || !_isServiceRunning) return;
            if (_sentenceFinalized) return;
            if (_sentenceSource.isEmpty) return;
            _enqueueTranslation(isFinal: false);
          },
        );
        return;
      }
      _draftGateTimer?.cancel();
      _draftGateTimer = null;
      _lastDraftEnqueuedAtMs = nowMs;
      _lastDraftEnqueuedRunes = runes;
    }

    // 性能埋点：记录「入队时队列是否已经忙」。
    // busy 且待办槽位已有内容 = 这次请求把上一条待办**覆盖**掉了，
    // 也就是真正的积压（最新优先会丢弃中间态）。
    _perf.recordEnqueue(
      mtRunning: _mtLoopRunning,
      pendingExists: _queuedHasWork,
    );

    _queuedText = _sentenceSource;
    _queuedHasWork = true;
    _queuedAtMs = DateTime.now().millisecondsSinceEpoch;
    if (isFinal) _queuedIsFinal = true;
    // v0.28.7：校正重译标记随请求一起排队（见 `_commitSentence` 的
    // `fromCorrection` —— 前文上下文里已经有这一句了，不能再 add 一次）
    _queuedFromCorrection = fromCorrection;

    // ## 定稿抢占中间态（v0.14.0）
    //
    // 单飞调度的代价是「定稿排在中间态后面」，而中间态本身要跑一两秒，
    // 于是用户说完一句还要再等一两秒才看到完整译文。
    //
    // 定稿才是最终产物，中间态只是过路显示 —— 它完全可以让位。
    // 这里不去 await cancel（会阻塞调用方、也不该在同步回调里等），
    // 由 `_drainTranslationQueue` 在真正开跑前 await 一次，
    // 保证 `session.clear()` 不会和仍在 worker 里的旧推理撞车。
    if (isFinal && _mtLoopRunning && !_runningIsFinal) {
      _preemptRequested = true;
      final mt = _engineManager.currentMT;
      if (mt is LlamaMTEngine) {
        unawaited(mt.cancel());
      }
    } else if (!isFinal && _mtLoopRunning && !_runningIsFinal) {
      // ## v0.28.5：中间态也可以抢占（限频）
      //
      // 旧实现只允许「定稿抢中间态」。于是中间态一旦开跑（prefill 就要
      // 300~600ms，decode 到整句完整要 1~2s），期间新到的 ASR 更新只
      // 能排队等它跑完 —— 用户看到的就是「字幕总是落后半句多」。
      //
      // 实时字幕的语义是「屏幕上永远显示最新那句的译文」，被取代的那次
      // 推理本来就要丢（runId 已经过期），继续跑完纯属浪费 CPU。
      // 但必须限频：ASR 300ms 一更，若每次都抢占就永远是「刚 prefill
      // 就被 cancel」，一条都跑不完。
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      // 只有当**这次推理已经吐出过 token**（= prefill 已完成）才值得抢占。
      // 如果它连首字都还没出，抢占只会让这次 prefill 白烧、下一次又从零开始，
      // 结果就是「永远在 prefill，屏幕上一条译文都没有」。
      final producedToken = _runningProducedToken;
      if (producedToken &&
          nowMs - _lastMidPreemptAtMs >= _midPreemptMinGapMs &&
          nowMs - _runningStartedAtMs >= _midPreemptMinGapMs) {
        _lastMidPreemptAtMs = nowMs;
        _preemptRequested = true;
        final mt = _engineManager.currentMT;
        if (mt is LlamaMTEngine) {
          unawaited(mt.cancel());
        }
      }
    }
    unawaited(_drainTranslationQueue());
  }

  /// 单飞执行队列：同一时刻只有一条推理在跑
  Future<void> _drainTranslationQueue() async {
    if (_mtLoopRunning) return;
    _mtLoopRunning = true;
    try {
      while (_queuedHasWork) {
        _queuedHasWork = false;
        final text = _queuedText;
        final isFinal = _queuedIsFinal;
        _queuedIsFinal = false;
        final fromCorrection = _queuedFromCorrection;
        _queuedFromCorrection = false;
        // 性能埋点：从入队到真正开始推理的等待（就是用户感知的「排队延迟」）
        final queuedAt = _queuedAtMs;
        _queuedAtMs = null;
        if (queuedAt != null) {
          _perf.recordQueueWait(
            DateTime.now().millisecondsSinceEpoch - queuedAt,
          );
        }
        if (text.isEmpty) continue;

        // 抢占收尾：等被中断的那次推理真的退出（含 KV 释放）再开新请求。
        //
        // 这一步不能省。`LlamaMTEngine.cancel()` 内部的 `await _inflight`
        // 就是「worker 已经不再持有 session」的信号；不等它，
        // 新请求的 `session.clear()` 会撞上并发闸门
        // （`another generate is already in flight`），定稿直接丢失。
        if (_preemptRequested) {
          _preemptRequested = false;
          final mt = _engineManager.currentMT;
          if (mt is LlamaMTEngine) {
            try {
              await mt.cancel();
            } catch (_) {
              // 取消失败也要继续：宁可这一次冒并发错误，
              // 也不要让定稿永远排不上。
            }
          }
        }

        _sentenceSource = text;
        _runningIsFinal = isFinal;
        _runningSourceText = text;
        _runningStartedAtMs = DateTime.now().millisecondsSinceEpoch;
        _runningProducedToken = false;
        try {
          await _translateCurrentSentence(
            isFinal: isFinal,
            fromCorrection: fromCorrection,
          );
        } finally {
          _runningIsFinal = false;
          _runningSourceText = '';
          _runningStartedAtMs = 0;
          _runningProducedToken = false;
        }
      }
    } finally {
      _mtLoopRunning = false;
    }
  }

  /// 中间态的生成预算（v0.14.0）
  ///
  /// 只覆盖「已经说出来的这部分」的译文长度，不再一律给满 `_maxTokens`。
  ///
  /// 系数取 2.6 是宽松估计：中日互译约 1.0~1.3 token/字，
  /// 中→英约 0.6~0.8 token/字，英文单词约 1.3 token/词。
  /// 再 +24 兜住标点与极短句开销，下限 48 保证「嗯」「好」也够用。
  ///
  /// ⚠️ 这里只影响**中间态**。定稿不传预算，仍用引擎配置的 160，
  /// 因为定稿可能需要补齐整句 + 标点，卡太死会截断。
  int _quickPassTokenBudget(String text) {
    final raw = (text.runes.length * 2.6).ceil() + 24;
    return raw.clamp(48, 160);
  }

  /// 翻译「当前句」的最新版本
  ///
  /// [isFinal] 为 true 表示 ASR 已定稿，本轮翻译完成后要把这句
  /// 归入「前文上下文」并开启新句。
  ///
  /// [fromCorrection] 为 true 表示这次定稿来自二遍校正后的重译
  /// （同一句已经进过前文上下文，不能再加一次）。
  Future<void> _translateCurrentSentence({
    required bool isFinal,
    bool fromCorrection = false,
  }) async {
    // ## 本次翻译的「代号」
    //
    // 必须**同步**自增（在任何 await 之前）：ASR 每 ~300ms 就可能来一次新结果，
    // 两次调用会在 `await mt.cancel()` 处交错。如果等 cancel 之后才取号，
    // 后发起的那次可能拿到更小的号 —— 于是它的 chunk 会被误判成过期结果，
    // 把最新的译文盖掉。
    //
    // 有了它，`onChunk` 才能判断「这个 chunk 属于已被取代的那次推理」
    // 并直接丢弃，避免旧 token 打到屏幕上造成字幕倒退。
    final runId = ++_mtRunId;

    final text = _sentenceSource;
    if (text.isEmpty) return;
    // v0.40.0：送翻译前做 ITN（汉字数字 → 阿拉伯数字）。
    //
    // 只影响送给 MT 的文本，上屏原文保持 ASR 原样（用户要看的是
    // 识别结果，不能被改写）。日语「千九百四十年」→「1940年」
    // 能减少 token 并让译文更自然。
    final mtText = applyItnBeforeTranslate(text, sourceLang: _mtSourceLang);
    final mt = _engineManager.currentMT;
    if (mt == null) {
      _isTranslating = false;
      return;
    }

    // v0.9.1：这里**不再** cancel 上一次推理。
    //
    // 单飞调度（_drainTranslationQueue）保证同一时刻只有一条推理在跑，
    // 走到这里时上一条必然已经结束。再 cancel 一次不仅没必要，
    // 还会在「prefill 超过 cancel 的 5s 等待」时把新请求推进
    // llama.cpp 的并发闸门 -> `another generate is already in flight`。
    _isTranslating = true;
    // 性能埋点：从「开始推理」到「首 token」/「整体结束」的耗时
    _perfRunId = runId;
    _perfRunStartMs = DateTime.now().millisecondsSinceEpoch;
    _perfFirstTokenMs = null;
    final previous = _sentenceTranslation;
    final previousSource = _sentencePreviousSource;

    // 构造请求时**必须**带上上一版译文与前文上下文。
    // 少传任何一个，StreamRevise 模型就退回成普通翻译模型，
    // 「前缀保留 / 增量修订」能力全部失效。
    //
    // previousSource 单独传：Hy-MT2 的模板有独立的
    // `Previous version of the current source:` 槽位，必须先记下
    // 「本轮识别文本」，下一轮才有真正的上一版原文可用。
    // ## 双通道（v0.14.0）：中间结果轻量、定稿完整
    //
    // 真机读数（debug，JIT）：完整 StreamRevise 首字 7217ms / 总 9031ms，
    // 待办覆盖 60/65 = 92% —— 说明中间态根本没跑完就被下一次覆盖，
    // 白白烧掉 CPU，还把 ASR 挤到没时间片。
    //
    // 现在按用途分流：
    // - 中间态：去掉前文上下文块、走短模板、按原文长度收紧 token 预算；
    // - 定稿：原样走完整 StreamRevise（前文 + 上一版原文 + 上一版译文），
    //   前缀修订与补全标点的能力全保留。
    //
    // 注意 `previousTranslation` 两条路径都带：它是前缀复用的唯一输入，
    // 不带的话中间态会和定稿「各说各的」，定稿时字幕会整段跳变。
    final request = StreamTranslateRequest(
      text: mtText,
      previousTranslation: previous,
      previousSource: previousSource,
      recentSources: isFinal
          ? List<String>.from(_recentSources)
          : const <String>[],
      isFinal: isFinal,
      quickPass: !isFinal,
      tokenBudget: isFinal ? null : _quickPassTokenBudget(text),
    );

    // 本轮结束后，本次文本就是「下一轮的上一版原文」。
    //
    // 必须在发起翻译**之前**记：翻译是异步的，中间可能又有新 ASR 结果进来并
    // 覆盖 `_sentenceSource`；用局部变量 `text` 才对应本次请求的那一版。
    if (!isFinal) {
      _sentencePreviousSource = text;
    }

    try {
      // 只有真实引擎才走修订接口；其它实现（测试用 Mock）走通用接口。
      final completer = Completer<MTResult?>();
      if (mt is LlamaMTEngine) {
        unawaited(
          mt.translateStreamRevise(
            request: request,
            onChunk: (chunk) =>
                _onMTChunk(runId: runId, chunk: chunk, sourceText: text),
            onComplete: (result) {
              if (!completer.isCompleted) completer.complete(result);
            },
            onError: (error, stack) {
              if (!completer.isCompleted) completer.completeError(error, stack);
            },
          ),
        );
      } else {
        unawaited(
          mt.translateStream(
            text: mtText,
            onChunk: (chunk) =>
                _onMTChunk(runId: runId, chunk: chunk, sourceText: text),
            onComplete: (result) {
              if (!completer.isCompleted) completer.complete(result);
            },
            onError: (error, stack) {
              if (!completer.isCompleted) completer.completeError(error, stack);
            },
          ),
        );
      }

      final result = await completer.future;
      if (result == null) {
        if (runId == _mtRunId) _isTranslating = false;
        return;
      }

      var translated = result.translatedText.trim();

      // 模型对极短片段可能返回空串（模型卡明确说明这是预期行为）。
      // 此时保留上一版译文继续显示，不要清空 —— 清空会让字幕闪烁。
      if (translated.isEmpty) {
        translated = previous;
      }

      // ## v0.25.0：「把原文原样搬上来」的保护
      //
      // 用户反馈「有时候突然摆烂，直接就是不翻译了，原文就搬上来」。
      // 这在 PLaMo 这类专用翻译模型上确实会发生 —— 模板喂得不对、或者
      // 模型被前文带偏时，它会把 input 原封不动吐回来。此时译文 == 原文，
      // 直接上屏的话用户看到的是「这句没翻」。
      //
      // 处理策略：**不把这份「译文」当结果用**，保留上一版译文继续显示，
      // 让下一次 ASR 更新（模型通常会恢复正常）覆盖掉。
      // 但只在源/目标语言不同时判 —— 同语种翻译本来就该输出原文。
      final sameLang = _mtSourceLang == _mtTargetLang;
      if (!sameLang && translated.isNotEmpty && translated == text.trim()) {
        log(
          '[TranslationService] 模型把原文原样吐回（未翻译），已丢弃: '
          'len=${text.length}',
          name: 'TranslationService',
        );
        translated = previous;
      }
      // v0.28.8：译文必须严格按目标语言（用户要求）
      //
      // 三件事一起挡：
      // 1. 原样吐回原文（整句相同，忽略空白）；
      // 2. 主体文字不是目标语种（目标中文却吐出谚文/西里尔等）；
      // 3. 原文与译文混排（原文片段仍整句残留）。
      //
      // 命中任何一条 → 保留上一版译文继续显示，等下一次更新覆盖。
      // 只在源/目标不同时判 —— 同语种翻译本来就该输出原文。
      if (!sameLang && translated.isNotEmpty) {
        final echo = TargetLanguageGuard.isEchoOfSource(translated, text);
        final offTarget =
            !TargetLanguageGuard.isTargetLanguage(translated, _mtTargetLang);
        final sourceLeaked = text.trim().length >= 3 &&
            translated.contains(text.trim());
        if (echo || offTarget || sourceLeaked) {
          log(
            '[TranslationService] 译文不合格'
            '（echo=$echo offTarget=$offTarget sourceLeaked=$sourceLeaked，'
            '目标=$_mtTargetLang），已丢弃: "$translated"',
            name: 'TranslationService',
          );
          translated = previous;
        }
      }
      // v0.30.0：**译文失控保护**
      //
      // 真机问题：超长句 KV 溢出 / context shift 后，模型会开始复读或乱译，
      // 输出长度远超原文（例如原文 30 字吐出 200+ 字）。这样的译文一旦上屏，
      // 更糟的是它会被当作下一轮的 `previousTranslation` 和「只增不减」基准
      // 固定下来 → 之后每一句都在错的基础上继续错（用户看到的「后面全错」）。
      //
      // 判据：译文长度超过原文长度的 4 倍 + 16（宽松，正常互译最多 2~3 倍）。
      // 命中 → 丢弃本次结果、保留上一版译文，并清空本句的译文链基准，
      // 让下一轮从干净状态重新开始。
      final rawSourceChars = text.trim().runes.length;
      final translatedChars = translated.runes.length;
      if (!sameLang &&
          translated.isNotEmpty &&
          translatedChars > rawSourceChars * 4 + 16) {
        log(
          '[TranslationService] 译文失控（长于原文 4 倍），已丢弃并重置译文链: '
          'src=$rawSourceChars tgt=$translatedChars',
          name: 'TranslationService',
        );
        // 清空本句译文链基准，避免这份烂译文被当作下一轮 previousTranslation
        _sentenceTranslation = '';
        _displayedTranslation = '';
        _lastStreamedPartial = '';
        _pairTranslatedText = '';
        translated = '';
      }
      if (translated.isEmpty) {
        if (runId == _mtRunId) _isTranslating = false;
        return;
      }

      // ## 先确认这次结果还「有效」
      //
      // 上面的 await 可能已经等了很久，期间新的 ASR 结果完全可能再来一次。
      // Llama 引擎靠 cancel 抛 TranslationCancelledException 兜住，
      // 但只要换了引擎实现（Mock / 未来新引擎）就可能没有这层保护 ——
      // 那样旧结果会直接把用户刚看到的更新译文盖回去。
      //
      // 所以出口处必须自己判一次代号，不能依赖引擎的取消语义。
      if (runId != _mtRunId) return;

      // 更新译文链：下一轮请求要带这一版作为 previousTranslation
      //
      // v0.28.6：**不能**无条件赋成 `translated`。非定稿时 `translated` 可能
      // 比屏幕上已有的短（见下），那会把前缀基准倒退回半句，模型下一轮又得
      // 从零重译。正确做法是「屏幕显示什么，译文链就是什么」——
      // 在下面 `_displayedTranslation` 定稿之后统一同步。
      //
      // 同步「屏幕上显示的那一版」：这一轮已经完整结束，它的结果就是
      // 下一轮做前缀比对时的基准。
      //
      // v0.28.4：非定稿结果同样「只增不减」—— 否则一轮推理跑完时
      // 返回的短译文会把屏幕上的长译文盖掉，字幕又缩回去（用户看到的
      // 「一下消失、一下涨很多」）。只有 isFinal 才允许覆盖成更短。
      if (isFinal || translated.length >= _displayedTranslation.length) {
        _displayedTranslation = translated;
      }
      // 不变量：同一句内 `_sentenceTranslation == _displayedTranslation`
      _sentenceTranslation = _displayedTranslation;
      // 主界面预览读的就是它（见 _scheduleDebouncedUpdate 的注释），
      // 必须与屏幕同一份，否则推理完成那一刻预览会缩回半句。
      _currentTranslatedPartial = _displayedTranslation;

      // 推给悬浮窗与 UI（内部有 100ms 防抖）
      //
      // v0.17.0：定稿也必须成对下发。原文那一半用本次推理实际吃的 `text`
      // 覆盖掉基准 —— 它比 `_pairSourceText` 更权威（推理就是拿它跑的），
      // 定稿这一刻屏幕上的原文与译文因此必然是「同一句」。
      //
      // ## v0.23.0：绝不能把基准原文写回旧值（真机「第 1 行卡住」根因）
      //
      // `text` 是**发起这次推理时**的原文快照。推理要跑一两秒，期间 ASR
      // 已经往前跑了好几版，`_pairSourceText` 是最新那一版。
      // 旧实现无条件 `_pairSourceText = text`，等于把原文基准倒退回旧值，
      // 之后每次推送（含 MT 的流式 chunk）都带着这份旧原文上屏 ——
      // 用户看到的就是「第 1 行永远停在那一句，只有第 2 行在流式更新」。
      //
      // 定稿（isFinal）例外：那时 `text` 就是 ASR final 的权威原文。
      _pairBindSession();
      if (isFinal || _pairSourceText.isEmpty || _pairSourceText == text) {
        _pairSourceText = text;
      }
      // v0.28.4：非定稿且更短时不覆盖上屏译文 —— 否则字幕会缩回去。
      if (isFinal ||
          _pairTranslatedText.isEmpty ||
          translated.length >= _pairTranslatedText.length) {
        _pairTranslatedText = translated;
      }
      _scheduleDebouncedUpdate(
        isFinal: isFinal,
        scope: 'mt',
        // v0.28.7：校正重译的整条链（token / 定稿）都作用在**同一张卡片**上，
        // 不能因为原文公共前缀为 0 就追加新卡片
        replaceLast: fromCorrection,
      );

      if (isFinal) {
        _commitSentence(text, translated, fromCorrection: fromCorrection);
      }
    } catch (e, stack) {
      // 「被更新的识别结果打断」是实时字幕的**正常节奏**，不是错误。
      //
      // 不加这个分支的话，用户每说一句话都会看到几十条「MT Error」日志
      // （ASR 每 ~300ms 更新一次 → 每句话都可能取消若干次）。
      if (e is TranslationCancelledException) {
        return;
      }
      // 过期那次推理的错误与用户无关（它本来就已经被丢弃），
      // 报出来只会让状态栏闪一条莫名其妙的红字。
      if (runId != _mtRunId) return;
      _lastError = '翻译错误: $e';
      log(
        '[TranslationService] MT Error: $e\n$stack',
        name: 'TranslationService',
      );
      // v0.30.0：真异常（非取消）→ 本句译文链可能已被污染，清基准
      //
      // 例如 KV 溢出后引擎报错，`_displayedTranslation` 里可能留着半截
      // 失控译文；不清的话下一轮 `previousTranslation` 仍拿它去问模型，
      // 错会继续传染。清掉后下一轮就是一个干净的首译。
      _sentenceTranslation = '';
      _displayedTranslation = '';
      _lastStreamedPartial = '';
      _pairTranslatedText = '';
      notifyListeners();
    } finally {
      // 性能埋点：无论成功 / 失败都记一次整体耗时，便于对比
      if (runId == _perfRunId) {
        _perf.recordMtCompleted(
          totalMs: DateTime.now().millisecondsSinceEpoch - _perfRunStartMs,
          firstTokenMs: _perfFirstTokenMs,
          textLength: text.length,
          isFinal: isFinal,
        );
        // 同时打 logcat：`logcat -s TranslationService:V` 就能取到
        log(
          '[Perf] run=${_perf.mtCompletedRuns} '
          'firstToken=${_perf.lastFirstTokenMs}ms '
          'total=${_perf.lastTotalMs}ms '
          'textLen=${text.length} final=$isFinal',
          name: 'TranslationService',
        );
      }
      // 只有「还是最新那次」才能清标志位。
      //
      // 旧推理被新识别结果取代后也会走到 finally，如果无脑清零，
      // 会把新推理刚设上的 `_isTranslating = true` 抹掉，
      // 界面的「翻译中」转圈就提前熄火了。
      if (runId == _mtRunId) _isTranslating = false;
    }
  }

  /// 接收 MT 的流式 token（`onChunk`）
  ///
  /// ## 为什么必须在 token 级接上屏
  ///
  /// 以前这里是空实现 `(_) {}`，译文只在**整次生成结束后**才推给界面。
  /// 一次生成要 prefill + 逐 token decode，1.8B 模型在手机上动辄一两秒，
  /// 用户看到的就是「一直转圈、字幕半天不出来」。
  ///
  /// 接上之后，观感变成「第一个字立刻出现，然后越写越多」，最后整句定稿时
  /// 再用完整结果覆盖 —— 这正是用户要求的「边识别边部分翻译，
  /// 整句结束再出完整译文」。
  ///
  /// ## 三个必须做的过滤
  ///
  /// 1. **过期推理丢弃**：`runId != _mtRunId` 说明这次推理已经被更新的
  ///    ASR 结果取代。它迟到的 token 会把新译文盖回旧内容，字幕来回跳。
  /// 2. **重复内容丢弃**：StreamRevise 会大段沿用上一版译文，相邻 chunk
  ///    常常完全相同。不比对就白刷一遍 UI 与悬浮窗消息。
  /// 3. **空串丢弃**：模型对极短片段会返回空串（模型卡的已知行为）。
  /// v0.17.0：`sourceText` 已不再参与推送（原文一律从 `_pairSourceText` 取），
  /// 但**保留参数**是有意的：它是这次推理实际吃进去的原文，定稿前的最后
  /// 一次核对仍然拿它比对，也能让调用方保持「chunk 一定伴随它的原文」这一
  /// 契约。旧实现把它原样推给悬浮窗，才是错位的直接来源。
  void _onMTChunk({
    required int runId,
    required MTChunk chunk,
    required String sourceText,
  }) {
    if (runId != _mtRunId) return;
    // 诊断：chunk 的原文与基准里的原文不一致，说明 ASR 已经往前跑了。
    // 只打日志不改行为 —— 这条链路正是「原文/译文不同步」的观察窗口。
    if (sourceText.isNotEmpty && sourceText != _pairSourceText) {
      log(
        '[TranslationService] chunk 原文落后基准: chunk="${sourceText.length}" '
        'chars, pair="${_pairSourceText.length}" chars',
        name: 'TranslationService',
      );
    }
    final partial = chunk.text.trim();
    if (partial.isEmpty) return;
    // v0.28.8：**译文必须按目标语言输出**（用户要求）
    //
    // 流式 chunk 是逐字长出来的，早期可能只有一个汉字/假名，判据会误判；
    // 所以这里只在「已经足够长」时才做目标语种校验（短串放行，等定稿时
    // 再严格校验）。长串里出现主体是别的语种 → 不上屏（保留上一版译文）。
    if (partial.length >= 4 &&
        !TargetLanguageGuard.isTargetLanguage(partial, _mtTargetLang)) {
      log(
        '[TranslationService] 译文越界（目标=$_mtTargetLang），已丢弃 chunk: '
        '"$partial"',
        name: 'TranslationService',
      );
      return;
    }
    // v0.28.5：**只要收到第一个非空 chunk = prefill 已完成**，就标记「这次
    // 推理已经产出了内容」，允许下一个中间态抢占它。
    //
    // 必须放在下面「更短即丢弃」之前：那一步只是**不上屏**，模型确实已经
    // 吐字了。放在后面的话，被丢弃的 chunk 不会置位 → 抢占永远不触发
    // （而「短 chunk 被丢弃」正是常态）。
    if (runId == _mtRunId) _runningProducedToken = true;
    if (partial == _lastStreamedPartial) return;

    // ## 防止「已经翻出来的内容重新再出现一次」
    //
    // 新一轮推理的累计文本从空开始（每来一次 ASR 就开新一轮），所以早期
    // 的 chunk 是上一版译文的**前缀**。直接上屏会让字幕从整句瞬间缩成
    // 两三个字，再慢慢长回来 —— 真机观感就是「一下消失不见，
    // 一下又涨出来一大堆」。详见 [_displayedTranslation]。
    //
    // v0.28.4：判据从「严格更短 + 是前缀」放宽成「只要更短就拒绝」。
    // 真机实测（用户原话）：「输入三个字，有一个能组成词，因为日语翻成
    // 中文不一样，字幕就来回跳，一下不见，一下涨很多」。
    // 原因就在这里：新译文常常**不是**上一版的前缀（StreamRevise 修订过
    // 词），但长度更短 —— 旧判据放它上屏，屏幕就倒退成半句。
    //
    // 现在的规矩：**同一句之内，屏幕上的译文只增不减**。
    // - 新译文比当前显示的短 → 丢弃（不管是前缀还是改写）；
    // - 新译文不短于当前显示的 → 采用（允许改写措辞，这是 StreamRevise 的价值）；
    // 只有整句定稿（isFinal）才允许用完整结果替换，哪怕更短。
    if (partial.length < _displayedTranslation.length) {
      return;
    }
    _displayedTranslation = partial;
    // v0.28.6：译文链必须与屏幕同步。
    //
    // v0.28.5 引入「中间态抢占中间态」后，被抢占的那次推理**可能已经
    // 把 token 推上屏**（`_displayedTranslation` 变长），但 `_sentenceTranslation`
    // （= 下一轮的 `previousTranslation`）只在推理**完整跑完**时才更新。
    // 于是下一轮拿着「旧译文 + 新原文」去问 StreamRevise，前缀对照从
    // 输入层就错位 —— 模型只能重译，字幕卡在已显示长度直到重译长过它。
    //
    // 不变量：同一句内 `_sentenceTranslation == _displayedTranslation`。
    _sentenceTranslation = partial;
    // 性能埋点：首 token 延迟（只在这次推理的第一次有效 chunk 上记）
    if (runId == _perfRunId && _perfFirstTokenMs == null) {
      _perfFirstTokenMs =
          DateTime.now().millisecondsSinceEpoch - _perfRunStartMs;
      // v0.40.0：端到端延迟 = 译文首字 - 本句 ASR 首字
      final anchor = _segmentFirstAsrMs;
      if (anchor != null) {
        _perf.recordE2e(
          DateTime.now().millisecondsSinceEpoch - anchor,
        );
      }
    }
    _lastStreamedPartial = partial;
    _currentTranslatedPartial = partial;
    // 走同一条节流链路：悬浮窗与主界面拿到的东西必须与最终结果同源，
    // 否则会出现「中间态显示了、定稿时却跳一下」的错位。
    //
    // v0.17.0：只补写共用基准里的**译文那一半**，原文那一半由
    // `_onASRResult` 维护 —— 这里**不再**自带 `sourceText`。
    // 旧实现把 `sourceText` 参数原样传下去，它可能比基准里的原文更旧，
    // 于是译文往前跑、原文被这一份旧值钉在原地，就是真机截图那个错位。
    _pairBindSession();
    _pairTranslatedText = partial;
    _scheduleDebouncedUpdate(isFinal: false, scope: 'mt', replaceLast: true);
  }

  /// 静默后质量重译：用完整 StreamRevise 上下文重译一段，并按段号替换
  ///
  /// ## 为什么能提质量
  ///
  /// 草稿阶段（quickPass）为了低延迟去掉了前文上下文与上一版译文；
  /// 静默说明这句真的说完了，此时用完整路径（带 _recentSources）
  /// 再跑一次，模型能看到上下文，措辞更连贯。
  ///
  /// ## 为什么安全
  ///
  /// - 不换模型（仍是同一个 MT 引擎），不接云端；
  /// - 只在「静默 2s 且无新句」时触发，不和实时链路抢单飞 MT；
  /// - 有超时（8s），超时直接放弃，保留草稿；
  /// - 结果与草稿相同/为空/越界时不动，避免无意义刷屏。
  Future<void> _refineSegment(
    String source,
    String draft,
    int segmentId,
  ) async {
    final mt = _engineManager.currentMT;
    if (mt == null) return;
    // 单飞 MT：正在跑实时翻译时不要挤进去（llama.cpp 并发闸门会报
    // 「another generate is already in flight」）。直接放弃本次重译，
    // 保留草稿——反正实时链路已经占据推理资源了。
    if (_mtLoopRunning) return;
    _perf.recordRefineStart();
    final mtText = applyItnBeforeTranslate(source, sourceLang: _mtSourceLang);
    final request = StreamTranslateRequest(
      text: mtText,
      isFinal: true,
      recentSources: List<String>.from(_recentSources),
    );
    try {
      MTResult? result;
      final completer = Completer<MTResult?>();
      if (mt is LlamaMTEngine) {
        unawaited(
          mt.translateStreamRevise(
            request: request,
            onChunk: (_) {},
            onComplete: (r) {
              if (!completer.isCompleted) completer.complete(r);
            },
            onError: (e, st) {
              if (!completer.isCompleted) completer.completeError(e, st);
            },
          ),
        );
      } else {
        unawaited(
          mt.translateStream(
            text: mtText,
            onChunk: (_) {},
            onComplete: (r) {
              if (!completer.isCompleted) completer.complete(r);
            },
            onError: (e, st) {
              if (!completer.isCompleted) completer.completeError(e, st);
            },
          ),
        );
      }
      result = await completer.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () => null,
      );
      if (result == null) return;
      final refined = result.translatedText.trim();
      if (refined.isEmpty || refined == draft) return;
      if (!TargetLanguageGuard.isTargetLanguage(refined, _mtTargetLang)) return;
      if (_disposing || !_isServiceRunning) return;
      // 原地替换该段字幕（按段号，不依赖「它还是最后一条」）
      final idx = _subtitleBuffer.indexWhere((e) => e.segmentId == segmentId);
      if (idx < 0) return;
      final old = _subtitleBuffer[idx];
      _subtitleBuffer[idx] = SubtitleEntry(
        sourceText: old.sourceText,
        translatedText: refined,
        timestamp: old.timestamp,
        isFinal: true,
        sourceLang: old.sourceLang,
        targetLang: old.targetLang,
        sessionSeq: old.sessionSeq,
        segmentId: old.segmentId,
      );
      // v0.40.0：验收埋点 —— 草稿替换成功
      _perf.recordRefineReplaced();
      // 通知悬浮窗：按段号替换对应卡片
      _pendingSourceText = old.sourceText;
      _pendingTranslatedText = refined;
      _pendingIsFinal = true;
      _pendingSegmentId = old.segmentId;
      _pendingReplaceLast = false;
      _sendToOverlay();
      notifyListeners();
    } catch (e) {
      log('[TranslationService] 静默重译失败: $e', name: 'TranslationService');
    }
  }

  /// 定稿一句：归入前文上下文 + 清空本句状态
  ///
  /// [fromCorrection] 为 true 表示这是「二遍校正后的重译定稿」：
  /// 同一句已经在流式定稿时进过 [_recentSources]，不能再加一次
  /// （否则上下文里会出现两条一模一样的句子，prefill 白烧还带偏模型）。
  void _commitSentence(
    String source,
    String translation, {
    bool fromCorrection = false,
  }) {
    _sentenceFinalized = true;
    // v0.40.0：先捕获本句段号——下面清空 _currentSegmentId 后静默重译还要用
    final committedSegmentId = _currentSegmentId;

    // 前文上下文只保留最近 N 句原文（模型卡建议最多 5 句）
    // v0.30.0：超长句进上下文前截断（保留句首，语境靠句首），
    // 防止单条超长句把 KV 预算吃光（真正传给引擎前 buildPrompt 还会再夹一次）。
    if (source.trim().isNotEmpty) {
      // 上下文条目最多保留的字符数（与 text 预算同源，留足余量）
      var contextSource = source.trim();
      if (contextSource.runes.length > 80) {
        contextSource = String.fromCharCodes(
          contextSource.runes.take(80),
        );
      }
      if (!fromCorrection) {
        _recentSources.add(contextSource);
      } else if (_recentSources.isNotEmpty &&
          _recentSources.last != contextSource) {
        // 校正后原文变了：把最后一条换成更准的那份
        _recentSources[_recentSources.length - 1] = contextSource;
      }
      while (_recentSources.length > maxContextSentences) {
        _recentSources.removeAt(0);
      }
    }

    // v0.40.0：定稿落盘前把段号对齐（_pendingSegmentId 可能还停在上一拍）
    _pendingSegmentId = committedSegmentId;
    _addSubtitleEntry(
      sourceText: source,
      translatedText: translation,
      isFinal: true,
    );
    // v0.40.0：验收埋点 —— 完整句比例
    _perf.recordSentenceFinalized(
      complete: !isLikelyIncompleteJapanese(source),
    );

    // 开启新句：清空本句状态，但**保留** _recentSources 作为上下文
    _sentenceSource = '';
    _sentencePreviousSource = '';
    _sentenceTranslation = '';
    _sentenceFinalized = false;
    // v0.40.0：本句结束，下一句会重新分配段号
    _currentSegmentId = 0;
    _segmentFirstAsrMs = null;
    _currentPartialText = '';
    _currentTranslatedPartial = '';
    // 清去重基准：下一句的第一版部分译文即使与这句的最终译文相同，
    // 也必须能显示出来，否则新句开头会「先空一段」。
    _lastStreamedPartial = '';
    // 同理清显示基准：新句的第一版译文必须能上屏，不能被上一句的
    // 长文本误判成「回退」而整句吞掉。
    _displayedTranslation = '';

    // v0.17.0：配对正文也要清 —— 新句的原文还没到，此时若把上一句的
    // 原文留在基准里，下一句第一版译文会顶着上一句的原文上屏（串台）。
    // 注意这里**不**动 `_sessionSeq` / `_pairSessionSeq`：仍在同一会话。
    _pairSourceText = '';
    _pairTranslatedText = '';
    _lastPushedTranslatedLength = 0;
    // v0.29.0：草稿节奏基准也要清 —— 新句的第一条草稿不能被上一句的
    // 「刚发过草稿」误判成「还没到间隔」而卡住。
    _lastDraftEnqueuedAtMs = 0;
    _lastDraftEnqueuedRunes = 0;
    _draftGateTimer?.cancel();
    _draftGateTimer = null;
    // v0.31.0：新句从基线档位开始（自适应档位跨句保留会拖慢下一句的首译）
    _currentDraftGapMs = _adaptiveGapLadderMs.first;
    _adaptiveCalmSamples = 0;

    // v0.28.7：校正结果可能比定稿翻译先回来（离线解码 300~800ms，
    // 定稿翻译 1~2s），那种情况它被暂存在 _pendingCorrection 里等这一刻。
    // 落盘之后立刻补发 —— 不补的话，校正功能在最常见的时序下永远不生效。
    final pendingCorrected = _pendingCorrection;
    final pendingFor = _pendingCorrectionFor;
    _pendingCorrection = null;
    _pendingCorrectionFor = null;
    if (pendingCorrected != null &&
        pendingFor != null &&
        !fromCorrection &&
        pendingFor == source) {
      _applyCorrectedFinal(source, pendingCorrected);
    }

    // v0.40.0：两阶段翻译的第二阶段 —— 静默 2s 后质量重译。
    //
    // 第一阶段的草稿（quickPass）为了低延迟，去掉了前文上下文与
    // 上一版译文；静默说明这句真的说完了，此时用完整 StreamRevise
    // 路径（带上下文）重译一次，结果按段号原地替换草稿。
    // 不换模型、不走云端，只是把同一次推理的质量档位从草稿提到定稿。
    if (!fromCorrection) {
      _scheduleRefine(source, translation, committedSegmentId);
    }
  }

  /// 挂静默重译：到点若仍无新句，则重译该段并原地替换
  void _scheduleRefine(String source, String draft, int segmentId) {
    _refineTimer?.cancel();
    _refineSource = source;
    _refineDraft = draft;
    _refineSegmentId = segmentId;
    _refineTimer = Timer(
      const Duration(milliseconds: _refineQuietMs),
      () {
        _refineTimer = null;
        final src = _refineSource;
        final oldDraft = _refineDraft;
        final segId = _refineSegmentId;
        _refineSource = null;
        _refineDraft = null;
        _refineSegmentId = 0;
        if (src == null || _disposing || !_isServiceRunning) return;
        // 有新句开始了就不重译旧段（避免和实时链路抢单飞 MT）
        if (_sentenceSource.isNotEmpty) return;
        unawaited(_refineSegment(src, oldDraft ?? '', segId));
      },
    );
  }


  /// 前文上下文（供引擎读取，测试也用它做断言）
  List<String> get recentSources => List.unmodifiable(_recentSources);

  /// 当前句的上一版译文（供测试断言「前缀保留」链路是否生效）
  String get currentSentenceTranslation => _sentenceTranslation;

  /// 屏幕上**当前正在显示**的译文
  ///
  /// ## 为什么需要它（v0.13.0，真机「重复出现」根因）
  ///
  /// `MTChunk.text` 是**本次生成**的累计文本（见 `llama_mt.dart` 的
  /// `_buffer.toString()`），而每来一次新的 ASR 结果就会开一轮**新**推理，
  /// 新推理的累计文本从**空**开始。
  ///
  /// 于是真机上看到的序列是：
  ///
  /// ```text
  /// t0  完整一句：「完全没有干巴巴的感觉，有一种独特的风味，每吃一口都愈发美味。」
  /// t1  新一轮开始，第一个 chunk = 「完」        ← 屏幕上瞬间只剩一个字
  /// t2  第二个 chunk = 「完全没」
  /// t3  ……慢慢长回来
  /// ```
  ///
  /// 用户的描述正是：「刚刚那一段的后面已经翻译出来了，他会重新又出现一次」。
  ///
  /// StreamRevise 的语义是「沿用仍然正确的前缀、只补新内容」，所以新一轮
  /// 的早期 chunk 几乎总是上一版译文的**前缀**。对这种情况直接不上屏，
  /// 等它长过已有长度再替换 —— 观感就从「重头再来」变成「继续往后写」。
  ///
  /// 只有当新 chunk **不是**上一版前缀时（= 模型真的改写了旧内容）才立即
  /// 替换，因为那时说明旧内容有错，准确性优先于观感。
  String _displayedTranslation = '';

  /// 清空全部流式翻译状态（服务启动 / 停止时调用）
  ///
  /// 必须清的三处：
  /// - `_sentenceSource` / `_sentenceTranslation`：本句进行中的状态；
  /// - `_recentSources`：前文上下文，跨轮复用会让新对话被旧话题带偏；
  /// - `_sentenceFinalized`：上一轮如果最后一个字定稿后立刻停止，
  ///   这个标志会残留成 true，导致新一轮第一句的中间结果全被忽略。
  void _resetStreamingState() {
    _audioStreamBroken = false;
    // v0.40.0：清掉挂起的残句与定时器
    _refineTimer?.cancel();
    _refineTimer = null;
    _fragmentTimer?.cancel();
    _fragmentTimer = null;
    _heldFragment = null;
    _heldFragmentSegmentId = 0;
    _sentenceSource = '';
    _sentencePreviousSource = '';
    _sentenceTranslation = '';
    _recentSources.clear();
    _sentenceFinalized = false;
    _currentPartialText = '';
    _currentTranslatedPartial = '';
    _isTranslating = false;
    // 让仍在飞的那次推理彻底作废：它的 token 已经不该上屏。
    // 不清的话，停止服务后残余 token 还会往缓冲区里补一条字幕。
    _mtRunId += 1;
    _lastStreamedPartial = '';
    // v0.28.6：显示基准也必须清。
    //
    // `_displayedTranslation` 是「只增不减」的判据（v0.28.4）。若在一句话
    // 说到一半时停止服务，这一轮的中间译文还留在里面；重新开始后，新句的
    // 前几版译文全都比它短 → 被当成「回退」整条丢弃 → 字幕空白到新句长过
    // 旧句为止。它只在 `_commitSentence` 里被清过，停止路径漏了。
    _displayedTranslation = '';
    _perfFirstTokenMs = null;
    _perfRunId = -1;
    _pendingSourceText = '';
    _pendingTranslatedText = '';
    _pendingIsFinal = false;
    // v0.17.0：配对正文基准同样必须清。不清的话，上一轮的原文会
    // 跟着新一轮第一句的译文一起下发 —— 那是比「错位」更严重的串台。
    _pairSourceText = '';
    _pairTranslatedText = '';
    _lastPushedTranslatedLength = 0;
    // v0.29.0：草稿节奏基准同样清零（停止后下一轮重新计时）
    _lastDraftEnqueuedAtMs = 0;
    _lastDraftEnqueuedRunes = 0;
    _draftGateTimer?.cancel();
    _draftGateTimer = null;
    // v0.31.0：自适应降级档位回到基线（新会话从最积极的状态开始）
    _currentDraftGapMs = _adaptiveGapLadderMs.first;
    _adaptiveCalmSamples = 0;
    _pairSessionSeq = -1;
    // v0.27.0：启动门槛的时间锚点也要清（停止后下一轮重新计时）
    _serviceStartMs = null;
    _debounceTimer?.cancel();
    _debounceTimer = null;

    // v0.9.1：连待办队列一起清。
    // 不清的话，停止服务后队列里残留的那条会被下一轮 startService
    // 的 loop 捡起来，把上一轮的句子翻译到新一轮的字幕里。
    _queuedHasWork = false;
    _queuedText = '';
    _queuedIsFinal = false;
    // v0.28.7：校正标记也要清（否则下一轮第一句会被当成「校正重译」，
    // 跳过前文上下文写入）
    _queuedFromCorrection = false;
    // v0.14.0：抢占标志也要清，否则下一轮第一次翻译会白等一次 cancel
    _preemptRequested = false;
    _lastMidPreemptAtMs = 0;
    _runningStartedAtMs = 0;
    _runningProducedToken = false;
    _runningIsFinal = false;

    // v0.28.7：二遍校正的句起点与音频缓冲也要清。
    // 不清的话，上一轮留下的起点会让新一轮第一句取到上一轮的音频。
    _secondPassStartBytes = -1;
    _secondPassSeq++;
    _audioRing.clear();
    // 暂存的校正结果同样作废（它是给上一轮那一句的）
    _pendingCorrection = null;
    _pendingCorrectionFor = null;

    // 让仍在跑的那次推理彻底作废。
    // 不能 await：本方法被同步路径（stopService 的 catch 分支）调用。
    final mt = _engineManager.currentMT;
    if (mt is LlamaMTEngine) {
      unawaited(mt.cancel());
    }
  }

  /// ASR 错误回调
  void _onASRError(Object error, StackTrace stack) {
    _lastError = 'ASR 错误: $error';
    _updateStatus('ASR 出错');
    log(
      '[TranslationService] ASR Error: $error\n$stack',
      name: 'TranslationService',
    );
    notifyListeners();
  }

  /// 调度节流更新（**100ms 节流，不是防抖**）
  ///
  /// ## v0.9.2：从「防抖」改成真正的「节流」
  ///
  /// 旧实现每次调用都 `_debounceTimer?.cancel()` 再重开一个 100ms 计时器。
  /// 这是**防抖（debounce）**语义 —— 等「安静 100ms」才触发。
  ///
  /// 而 MT 的 token 是连续到达的（密集时每 30~80ms 一个），于是：
  ///
  /// ```text
  /// t=0    chunk1 → timer(100ms)
  /// t=50   chunk2 → cancel + timer(100ms)   ← 永远等不到安静期
  /// t=100  chunk3 → cancel + timer(100ms)
  /// ...
  /// t=800  生成结束 → 才终于安静下来 → 一次性刷出整句
  /// ```
  ///
  /// 用户看到的正是「等半天，然后整句一下子蹦出来」，
  /// 而不是「一个字一个字地出现」—— 这正是本轮要修的核心观感问题。
  ///
  /// 现在改成**真节流**：计时器已在跑就只更新待推送值，不重置计时器。
  /// 保证「最多每 100ms 必刷一次」，且不丢最后一批内容：
  /// 计时器回调里读的是待推送字段，所以最后一个 chunk 一定会被带上。
  ///
  /// ## v0.17.1：分离原文/译文推送节奏，彻底解决同步滞后与重叠
  ///
  /// - 原文链（scope='src'）：ASR 频率低（~300ms/次），**每次结果即时推送**，不再只首字。
  /// - 译文流式（scope='mt' && !isFinal）：**0ms 即时推送**，逐字/首字不等待，防止重叠由悬浮窗 100ms 轮询兜底。
  /// - 定稿/其他（isFinal=true 或非流式）：**100ms 节流（防崩红线，勿调低）**。
  ///
  /// 关键点：正文始终从共用基准（_pairSourceText / _pairTranslatedText）取，
  /// 两条链共用一份配对正文，结构上不可能错位。
  ///
  /// - [scope]：`'src'`（原文链）/ `'mt'`（译文链）仅作路由与去重判定。
  void _scheduleDebouncedUpdate({
    required bool isFinal,
    required String scope,
    bool replaceLast = false,
  }) {
    // 合成「配对正文」：两半都从共用基准里取，谁也不许自带私货。
    _pendingSourceText = _pairSourceText;
    _pendingTranslatedText = _pairTranslatedText;
    _pendingIsFinal = isFinal;
    _pendingSegmentId = _currentSegmentId;
    // v0.28.7：校正重译是「原地改最后一张卡片」，不是新句子
    // （`_sendToOverlay` 读完这个标记就复位，是一次性的）
    _pendingReplaceLast = replaceLast;

    // 定稿：无条件即时推送（最高优先级）
    if (isFinal) {
      _pushPendingNow();
      return;
    }

    // 原文链：ASR 每次更新即时推送（频率低，无需节流）
    if (scope == 'src') {
      _pushPendingNow();
      return;
    }

    // 译文流式（scope == 'mt' && !isFinal）：首字必须立即出（弹性撑开窗口），
    // 之后不够 2 字符的增量不刷，避免「一个字一个字跳」的闪跳感；
    // 定稿不受此限，无条件推送。
    final translatedLen = _pairTranslatedText.length;
    final isFirstPush = _lastPushedTranslatedLength == 0;
    if (!isFirstPush &&
        translatedLen - _lastPushedTranslatedLength < 2) {
      // 增量不足，暂不推送：等下一次更大的增量再进来重新判断；
      // 定稿时会无条件推送最终完整译文。
      return;
    }

    // 已有活跃的译文节流定时器 → 只更新待推送值，不重置定时器
    if (_mtDebounceTimer?.isActive ?? false) return;

    _mtDebounceTimer = Timer(const Duration(milliseconds: 200), () {
      _addSubtitleEntry(
        sourceText: _pendingSourceText,
        translatedText: _pendingTranslatedText,
        isFinal: _pendingIsFinal,
      );
      _sendToOverlay();
      notifyListeners();
      // 用**实际推出去的那份**长度记账（定时器期间可能又来了更长的一版）
      _lastPushedTranslatedLength = _pendingTranslatedText.length;
    });

    // 兼容保留：通用 100ms 节流（防崩红线，勿调低）
    // 仅作兜底，实际流式路径由上方 50ms 定时器覆盖
    if (_debounceTimer?.isActive ?? false) return;
    _debounceTimer = Timer(const Duration(milliseconds: 100), () {
      _addSubtitleEntry(
        sourceText: _pendingSourceText,
        translatedText: _pendingTranslatedText,
        isFinal: _pendingIsFinal,
      );
      _sendToOverlay();
      notifyListeners();
    });
  }

  /// 把待推送值**立刻**送到字幕缓冲 / 悬浮窗 / 主界面
  ///
  /// 两条路径共用同一份逻辑，保证「首字快路径」与「常规节流路径」
  /// 推出去的内容、顺序、副作用完全一致 —— 只是触发时机不同。
  /// 分开写两份的话，将来改了其中一份就会出现「首字上屏了但主界面没刷新」
  /// 这类很难查的错位。
  void _pushPendingNow() {
    _addSubtitleEntry(
      sourceText: _pendingSourceText,
      translatedText: _pendingTranslatedText,
      isFinal: _pendingIsFinal,
    );
    // 通过 FlutterScreenOverlay.shareData() 发送给悬浮窗
    _sendToOverlay();
    // 主界面「实时翻译」预览读的是 _currentTranslatedPartial，
    // 只有 notifyListeners 才会重建。不在这里通知的话，
    // 主界面的预览会比悬浮窗慢一整拍（甚至整句才更新）。
    notifyListeners();
  }

  /// 添加字幕条目到缓冲区
  void _addSubtitleEntry({
    required String sourceText,
    required String translatedText,
    required bool isFinal,
  }) {
    final entry = SubtitleEntry(
      sourceText: sourceText,
      translatedText: translatedText,
      timestamp: DateTime.now(),
      isFinal: isFinal,
      sourceLang: _mtSourceLang,
      targetLang: _mtTargetLang,
      sessionSeq: _sessionSeq,
      segmentId: _pendingSegmentId,
    );

    // ## 为什么要区分「插入」与「原地更新」
    //
    // v0.8.0 之前这里只会 `insert(0, entry)`。字幕只在**整句定稿**时才写一次，
    // 所以「一句一条」勉强成立。一旦把 MT 的 token 流接上来（每几十毫秒一次），
    // 同一条字幕会变成几十条历史记录，缓冲区瞬间被一句话塞满，
    // 用户看到的「字幕历史」全是同一句在滚雪球。
    //
    // 现在按顶部条目的状态分流：
    // - 顶部条目还在进行中（`isFinal == false`）→ 原地替换；
    // - 顶部条目已定稿，但本次原文与它相同 → 原地替换（把它升级为定稿）；
    // - 否则 → 这是下一句，插入新条目。
    //
    // 第二条不是多余的：定稿时链路会写两次（一次走
    // `_scheduleDebouncedUpdate(isFinal: true)`，一次走 `_commitSentence()`），
    // 内容相同。不合并就会插入两条一模一样的字幕 ——
    // 这正是用户反复报的「同一句重复」。
    final top = _subtitleBuffer.isEmpty ? null : _subtitleBuffer.first;
    // v0.14.0：跨会话不得合并。上一轮最后一句和新一轮第一句原文相同时，
    // 只判 sourceText 相等会把它们合成一条，历史里就少了一次「新会话」。
    final replaceTop =
        top != null &&
        top.sessionSeq == _sessionSeq &&
        (!top.isFinal || top.sourceText == sourceText);

    if (replaceTop) {
      // 保留原始时间戳：字幕的「出现时刻」应该是这句第一次露头的时间，
      // 而不是最后一次 token 刷新的时间，否则历史里每一行都像刚刚才说。
      _subtitleBuffer[0] = SubtitleEntry(
        sourceText: sourceText,
        translatedText: translatedText,
        timestamp: top.timestamp,
        isFinal: isFinal,
        sourceLang: _mtSourceLang,
        targetLang: _mtTargetLang,
        sessionSeq: _sessionSeq,
        segmentId: top.segmentId,
      );
      notifyListeners();
      return;
    }

    _subtitleBuffer.insert(0, entry);

    // 限制缓冲区大小
    if (_subtitleBuffer.length > _maxSubtitleEntries) {
      _subtitleBuffer.removeRange(_maxSubtitleEntries, _subtitleBuffer.length);
    }

    notifyListeners();
  }

  /// 发送数据到悬浮窗（通过 FlutterScreenOverlay.shareData）
  ///
  /// ## 绝不向外抛异常（v0.16.6）
  ///
  /// 这条路径现在会在**首字**时刻被立即调用（见 `_scheduleDebouncedUpdate`
  /// 的快路径）。纯 Dart 单测里没有初始化 Flutter binding，而
  /// `shareData` 内部要拿 `ServicesBinding.instance`，会直接抛
  /// "Binding has not yet been initialized"。
  ///
  /// 更麻烦的是原来的 catch 分支里还调了 `log()` —— 若 `log()` 自身也需要
  /// binding，异常会在 catch 内部二次抛出，等于 try 形同虚设。
  /// 字幕推送只是「加分项」，任何情况下都不该让整条翻译流水线挂掉，
  /// 所以这里给 catch 再套一层，把兜底日志压成 `debugPrint`
  /// （`debugPrint` 不依赖 binding，也不受 zone 影响）。
  void _sendToOverlay() {
    // ⚠️ `shareData` 返回 Future，异常是在**微任务里**异步抛出的，
    // 外层 try-catch 根本接不住（真机日志栈确认过：
    // `_findBinaryMessenger` → `ServicesBinding.instance` 在这条链上）。
    // 所以必须同时做两件事：
    //   1) 用 try 兜住同步段（参数构造 / codec 可能同步炸）；
    //   2) 对返回的 Future 挂 `catchError`，吞掉异步段。
    // 只做 1 不做 2，异常会变成 unhandled async error ——
    // 单测里直接把用例判红，真机上则刷一堆红字。
    try {
      final sending = FlutterScreenOverlay.shareData({
        // 必须带 type：主 → overlay 方向上除了字幕，还有 settings / state，
        // 不带类型的话 overlay 只能靠「有没有 sourceText 字段」猜，很脆。
        'type': OverlayMessageType.subtitle,
        'sourceText': _pendingSourceText,
        'translatedText': _pendingTranslatedText,
        'isFinal': _pendingIsFinal,
        // v0.28.7：校正重译要覆盖最后一张卡片，而不是追加一张
        if (_pendingReplaceLast)
          OverlaySubtitleField.replaceLast: true,
        // v0.40.0：段落 ID，overlay 据此按 ID 替换卡片
        OverlaySubtitleField.segmentId: _pendingSegmentId,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      });
      // 一次性标记：这一拍推完就复位，别让后面的正常字幕也被当成校正
      _pendingReplaceLast = false;
      sending.catchError((Object e) {
        debugPrint('[Overlay] Send failed (async): $e');
        return null;
      });
      log(
        '[Overlay] Sent: source="$_pendingSourceText", translated="$_pendingTranslatedText"',
        name: 'TranslationService',
      );
    } catch (e) {
      // 这里不能再让 log() 抛出去（见函数注释）
      try {
        log('[Overlay] Send failed: $e', name: 'TranslationService');
      } catch (_) {
        debugPrint('[Overlay] Send failed (log unavailable): $e');
      }
    }
  }

  /// 切换 ASR 语言
  ///
  /// v0.6.0 起会持久化：App 重启后仍是上次选的语言。
  /// 落盘失败不影响本次运行（`saveLanguages` 内部已吞异常）。
  Future<void> setASRLanguage(String language) async {
    _asrLanguage = language;
    await AppSettingsStore.instance.saveLanguages(asrLanguage: language);
    await _engineManager.switchASRLanguage(language);
    notifyListeners();
  }

  /// 切换 MT 语言对
  ///
  /// v0.6.0 起会持久化：App 重启后仍是上次选的语向。
  Future<void> setMTLanguagePair(String sourceLang, String targetLang) async {
    _mtSourceLang = sourceLang;
    _mtTargetLang = targetLang;
    await AppSettingsStore.instance.saveLanguages(
      mtSourceLang: sourceLang,
      mtTargetLang: targetLang,
    );
    await _engineManager.switchMTLanguagePair(sourceLang, targetLang);
    notifyListeners();
  }

  /// 切换翻译模型（决定提示词模板 / 内存需求）
  ///
  /// 只记录选择并落盘，真正的重新加载由调用方决定
  /// （下载页在下载完成后调 [reloadEngines]）。
  Future<void> setMtModelVariant(MtModelVariant variant) async {
    if (_mtModelVariant == variant) return;
    _mtModelVariant = variant;
    await AppSettingsStore.instance.saveModelChoice(mtVariant: variant);
    notifyListeners();
  }

  /// 用户在主界面点选某个已下载的 MT 模型（v0.26.0）
  ///
  /// 与 [setMtModelVariant] 的区别：这个入口来自「引擎设置 → MT 引擎」
  /// 的模型选择器，点一下就应该真的换模型（落盘 + 热重载引擎），
  /// 而不是只记选择等下次冷启动。
  ///
  /// 未下载的模型拒绝切换，原因写在 `_engineNote` 里。
  Future<bool> selectMtModelVariant(MtModelVariant variant) async {
    if (_mtModelVariant == variant) return true;
    final installed = _installedMtVariants.contains(variant) ||
        _installedMtVariants.isEmpty;
    if (!installed) {
      _engineNote =
          '${ModelCatalog.mtSpec(variant).label} 未下载，请先到「模型管理」下载';
      notifyListeners();
      return false;
    }
    _mtModelVariant = variant;
    await AppSettingsStore.instance.saveModelChoice(mtVariant: variant);
    _updateStatus('正在切换翻译模型...');
    notifyListeners();
    if (_installedMtVariants.isEmpty) {
      // 还没 inspect 过（极少见）：只落盘，下次加载时生效
      return true;
    }
    final ok = await reloadEngines();
    return ok;
  }

  /// 选择 ASR 引擎（v0.20.0）
  ///
  /// 与 [switchASREngine] 的区别：这里接的是「用户在界面上选哪个引擎」，
  /// 所以**必须落盘**（下次冷启动还要用它），并且会走 [_selectASREngine]
  /// 的「权重是否齐全」检查，而不是盲目切。
  ///
  /// 返回 false 时原因在 [lastAsrSwitchNote]（如「Whisper 的模型未下载」）。
  Future<bool> selectAsrEngine(String engineId) async {
    // 只有「目标引擎确实已加载并初始化完成」才算已经是当前引擎。
    // 旧实现只看 id 是否相同：一旦上一次切换失败（如模型当时还没下完），
    // `_asrEngine` 已被写成目标 id，之后再点选永远直接 return true，
    // 用户看到的就是「下完了却怎么点都选不了」。
    if (_asrEngine == engineId &&
        _engineManager.currentASRId == engineId &&
        (_engineManager.currentASR?.isInitialized ?? false)) {
      return true;
    }
    final spec = ModelCatalog.engineSpecById(engineId);
    if (engineId != SherpaASREngine.kEngineId && spec == null) {
      _lastAsrSwitchNote = '未知的 ASR 引擎：$engineId';
      notifyListeners();
      return false;
    }
    if (spec != null && !spec.isAvailable) {
      _lastAsrSwitchNote = spec.unavailableReason ?? '该引擎尚未接入';
      notifyListeners();
      return false;
    }

    _asrEngine = engineId;
    await AppSettingsStore.instance.saveModelChoice(asrEngine: engineId);
    _updateStatus('正在切换 ASR 引擎...');
    final ok = await _selectASREngine();
    if (ok) {
      _updateStatus('ASR 引擎已切换：${spec?.label ?? '流式'}');
    } else {
      _updateStatus('ASR 引擎切换失败');
    }
    notifyListeners();
    return ok;
  }

  /// 切换引擎（用于后续接入真实引擎）
  Future<bool> switchASREngine(
    String engineId, {
    Map<String, dynamic> config = const {},
  }) async {
    _updateStatus('正在切换 ASR 引擎...');
    final ok = await _engineManager.switchASREngine(
      engineId: engineId,
      config: {'language': _asrLanguage, ...config},
    );
    if (ok) _updateStatus('ASR 引擎已切换: $engineId');
    return ok;
  }

  Future<bool> switchMTEngine(
    String engineId, {
    Map<String, dynamic> config = const {},
  }) async {
    _updateStatus('正在切换 MT 引擎...');
    final ok = await _engineManager.switchMTEngine(
      engineId: engineId,
      config: {
        'sourceLang': _mtSourceLang,
        'targetLang': _mtTargetLang,
        'promptStyle': _currentMtPromptStyleName,
        'mtFileName': _currentMtFileName,
        'mtAcceleration': _mtAcceleration.name,
        ...config,
      },
    );
    if (ok) _updateStatus('MT 引擎已切换: $engineId');
    return ok;
  }

  void _updateStatus(String message) {
    _statusMessage = message;
    if (!_disposing) notifyListeners();
  }

  void _clearError() {
    _lastError = null;
  }

  // ---------------------------------------------------------------------------
  // 仅测试钩子（`@visibleForTesting` 在这里不适用：需要从 test 目录直接调）
  //
  // 为什么需要它们：这条链路的真实入口是 ASR 回调，它依赖 sherpa 原生库；
  // 而 chunk 分发口 `_onMTChunk` / 字幕写入口 `_addSubtitleEntry` 是私有的。
  // 不想为了可测性把私有成员改成公有（那会让「谁能写字幕」失去约束），
  // 所以开三个显式、带 debug 前缀的入口。
  //
  // 名字一律以 debug 开头：一看就知道不该在业务代码里调。
  // ---------------------------------------------------------------------------

  /// 当前推理代号（用于测试构造「过期 run」）
  int get debugCurrentRunId => _mtRunId;

  /// 直接喂一个 MT chunk，走与真实链路完全相同的分发口
  void debugFeedChunk({
    required int runId,
    required String text,
    required String sourceText,
  }) {
    _onMTChunk(
      runId: runId,
      chunk: MTChunk(text: text, isFinal: false, chunkIndex: 0),
      sourceText: sourceText,
    );
  }

  /// 直接写一条字幕，走与真实链路完全相同的合并 / 定稿逻辑
  void debugSeedSubtitle({
    required String sourceText,
    required String translatedText,
    required bool isFinal,
  }) {
    _addSubtitleEntry(
      sourceText: sourceText,
      translatedText: translatedText,
      isFinal: isFinal,
    );
  }

  /// 清空字幕缓冲区
  void clearSubtitles() {
    _subtitleBuffer.clear();
    notifyListeners();
  }

  /// 直接喂一条 ASR 结果，走与真实链路完全相同的入口（v0.28.7）
  ///
  /// 用于断言「定稿噪声门槛」：1 字符定稿必须被丢弃（不上屏、不翻译），
  /// 2 字符以上照常走完定稿链路。
  void debugFeedAsr({
    required String text,
    required bool isFinal,
  }) {
    _onASRResult(
      ASRResult(
        text: text,
        isFinal: isFinal,
        timestamp: Duration.zero,
      ),
    );
  }

  /// 定稿噪声门槛的口径（测试断言用）
  ///
  /// v0.28.8：长度门槛已撤销（短句必须翻出来），这里保留为「是否丢弃」的
  /// 判据入口，供测试直接验证「非三语种文字才丢」。
  bool debugShouldDropFinal(String text) => _isUnsupportedFinal(text);

  /// 直接调一次「丢弃噪声句」的收尾逻辑（测试断言用）
  void debugDiscardNoiseSentence() => _discardNoiseSentence();

  @override
  void dispose() {
    _disposing = true;
    _debounceTimer?.cancel();
    _mtDebounceTimer?.cancel();
    _draftGateTimer?.cancel();
    _draftGateTimer = null;
    // v0.40.0：残句合并门定时器
    _fragmentTimer?.cancel();
    _fragmentTimer = null;
    // v0.40.0：静默重译定时器
    _refineTimer?.cancel();
    _refineTimer = null;
    _healthCheckTimer?.cancel();
    _healthCheckTimer = null;
    _overlayCommandSub?.cancel();
    _engineManager.removeListener(_onEngineChanged);
    // 先同步关窗（不 await，dispose 是同步的），
    // 避免 App 退出后系统里残留一条无主的悬浮字幕条。
    unawaited(_overlay.hide());
    stopService();
    _engineManager.disposeAll();
    _audioCapture.dispose();
    unawaited(_secondPass.dispose());
    super.dispose();
  }
}

/// 字幕条目数据类
class SubtitleEntry {
  final String sourceText;
  final String translatedText;
  final DateTime timestamp;
  final bool isFinal;
  final String sourceLang;
  final String targetLang;

  /// 所属会话序号（v0.14.0）
  ///
  /// 历史上「停止 → 开始」会把整个缓冲区清空，用户抱怨历史丢了。
  /// 现在改为保留历史、只递增会话序号；UI 在**相邻两条序号不同**处
  /// 画一条「新会话」分隔线，这样既保住了历史，又不会把两轮的内容
  /// 连在一起读。
  ///
  /// 默认 0 是为了兼容老测试里直接构造的条目（它们都属于第一轮）。
  final int sessionSeq;

  /// 段落 ID（v0.40.0）：同一句话的草稿 / 定稿 / 重译共享同一个 ID，
  /// 便于「按 ID 替换」而不依赖「覆盖最后一张」的假设。
  final int segmentId;

  const SubtitleEntry({
    required this.sourceText,
    required this.translatedText,
    required this.timestamp,
    required this.isFinal,
    required this.sourceLang,
    required this.targetLang,
    this.sessionSeq = 0,
    this.segmentId = 0,
  });

  @override
  String toString() =>
      'SubtitleEntry($sourceLang->$targetLang: "$sourceText" -> "$translatedText", final: $isFinal, session: $sessionSeq)';
}
