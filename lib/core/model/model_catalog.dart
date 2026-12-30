/// 模型清单（下载源唯一事实来源）
///
/// ## v0.8.0：只保留中日英 + 两个 StreamRevise 流式翻译模型
///
/// ### 为什么换成 StreamRevise 系列
///
/// 旧版用 `Hy-MT1.5-1.8B` 做「整句翻译」：等 ASR 吐出一整句（isFinal），
/// 再一次性送进模型。这条路在实时字幕场景下有两个硬伤：
///
/// 1. **延迟等于一整句的说话时长** —— 用户说完才发现译文，不叫实时；
/// 2. 通用翻译指令不携带「上一版译文」，ASR 每次纠错都会让译文跳变。
///
/// 现在换成 `febilly/Hy-MT2` 与 `Hy-MT3` 的 **StreamRevise** 微调版，
/// 它们是为流式字幕**专门训练**的：每次 ASR 局部更新都把
/// 「当前识别文本 + 上一版译文 + 前文上下文 + 进行中/本句结束」
/// 一起喂进去，模型会尽量沿用已经正确的前缀，只改写变化的部分。
///
/// ### ⚠️ 两个模型的提示词格式**不兼容**
///
/// | 模型 | 结构标记 | 目标语言写法 |
/// |---|---|---|
/// | Hy-MT3 | `【背景信息】/【待翻译文本】`（中文标记） | 中文名 `日语` |
/// | Hy-MT2 | `[Background Information]/[Source Text]`（英文标记） | 英文名 `Japanese` |
///
/// 用混了**不会报错**，只会输出原文或乱码 —— 这是最难排查的一类问题。
/// 所以 `MtPromptStyle` 必须由清单显式指定，且渲染逻辑严格分开。
///
/// ### 体积与内存
///
/// 两个模型都是 1.8B / Q4_K_M，约 1.0~1.06 GiB。手机上 n_ctx=2048 时
/// 权重 + KV cache 约 1.2 GiB，因此要求至少 2GB 可用内存。
///
/// ### 校验策略（沿用 v0.6.0）
///
/// 只校验「写入字节数 == 服务端声明字节数」（能挡住截断）。
/// 不算 SHA-256：1GB 级文件在手机上算一次要几十秒，且镜像改写字节会
/// 陷入「下完 → 校验失败 → 重下」死循环。真正的损坏会在 llama.cpp
/// 加载阶段立刻报错。
library live_translate.core.model.model_catalog;

import 'model_storage.dart';

/// 单个可下载文件
class RemoteModelFile {
  const RemoteModelFile({
    required this.fileName,
    required this.url,
    required this.sizeBytes,
    required this.role,
  });

  /// 落盘后的文件名（统一扁平命名，避免官方包内超长名）
  final String fileName;

  /// 直链下载地址
  final String url;

  /// 期望字节数（用于进度预估与下载完整性判定）
  final int sizeBytes;

  /// 该文件属于哪个功能角色
  final ModelFileRole role;

  String get sizeLabel => humanSize(sizeBytes);

  /// 字节数转人类可读体积
  static String humanSize(int bytes) {
    const units = ['B', 'KB', 'MB', 'GB'];
    double value = bytes.toDouble();
    int unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return '${value.toStringAsFixed(value >= 100 || unit == 0 ? 0 : 1)}'
        '${units[unit]}';
  }
}

/// 文件功能角色
enum ModelFileRole {
  /// 语音识别编码器
  asrEncoder,

  /// 语音识别解码器
  asrDecoder,

  /// 语音识别 joiner
  asrJoiner,

  /// 识别词表
  asrTokens,

  /// 单文件识别模型（SenseVoice / Paraformer / WeNet CTC 都是一个大 onnx）
  asrModel,

  /// 语音活动检测
  vad,

  /// 机器翻译权重
  mt,
}

/// ASR 引擎家族 —— 决定 sherpa-onnx 内部用哪个 recognizer 实现
///
/// ## 为什么「引擎」要落到「家族」而不是名字
///
/// 用户截图里列的是 Sherpa-ONNX / Vosk / whisper.cpp / FunASR / WeNet 五个
/// 名字，但真正决定行为的是 sherpa-onnx 里的模型家族：
///
/// | 家族 | recognizer | 是否流式 | 说明 |
/// |---|---|---|---|
/// | [streamingZipformer] | `OnlineRecognizer` | 是 | 逐帧出字，现网在用 |
/// | [senseVoice] | `OfflineRecognizer` | 否 | FunASR 系，中英日韩粤 |
/// | [whisper] | `OfflineRecognizer` | 否 | OpenAI Whisper，多语种 |
/// | [paraformer] | `OfflineRecognizer` | 否 | FunASR 系，中文最强 |
/// | [wenetCtc] | `OfflineRecognizer` | 否 | WeNet CTC，中英粤 |
///
/// 离线家族的共同代价：**必须先攒够一段音频再解码**，做不到逐帧出字，
/// 所以由 `SherpaOfflineASREngine` 用「能量静音切句 + 定时半句解码」模拟
/// 流式（见 `lib/core/engine/sherpa_offline_asr_worker.dart`）。
enum AsrEngineFamily {
  /// 流式 zipformer2 transducer（逐帧出字，现网默认）
  streamingZipformer,

  /// SenseVoice（FunASR 系，离线）
  senseVoice,

  /// Whisper（离线）
  whisper,

  /// Paraformer（FunASR 系，离线）
  paraformer,

  /// WeNet CTC（离线）
  wenetCtc,

  /// 离线 transducer（zipformer transducer 四件套，整段解码）
  ///
  /// v0.40.0：日语专用 ReazonSpeech 模型就是这种结构（encoder/decoder/
  /// joiner/tokens），只能整段解码，不能逐帧流式。
  offlineTransducer,
}

/// 一个可下载、可切换的 ASR 引擎规格
///
/// `engineId` 必须与 `EngineManager` 注册的工厂 id 一致 —— 下载页选的是它，
/// 切换时传的也是它，两边不一致就会出现「选了但切不过去」。
class AsrEngineSpec {
  const AsrEngineSpec({
    required this.engineId,
    required this.label,
    required this.description,
    required this.family,
    required this.files,
    required this.modelType,
    this.languages = const ['zh', 'en', 'ja'],
    this.numThreads = 2,
    this.unavailableReason,
  });

  /// 稳定标识（持久化 / EngineManager 注册用）
  final String engineId;

  /// 界面显示名
  final String label;

  /// 一句话说明（语种覆盖 / 体积 / 取舍）
  final String description;

  /// 用 sherpa-onnx 的哪个 recognizer 家族
  ///
  /// 为 null 表示「还没接入」（需要额外原生库），此时 [unavailableReason]
  /// 必须给出原因，界面会把它灰掉而不是假装能下。
  final AsrEngineFamily? family;

  /// 该引擎需要的模型文件（离线家族是 2~3 个，流式是四件套）
  final List<RemoteModelFile> files;

  /// 传给 sherpa-onnx 的 `modelType`
  ///
  /// 取值必须是原生库真正认识的字符串，写错不会报错只会加载失败：
  /// `zipformer2` / `sense_voice` / `whisper` / `paraformer` / `wenet_ctc`。
  final String modelType;

  /// 覆盖语种代码
  final List<String> languages;

  /// 推理线程数
  final int numThreads;

  /// 不可用原因（仅当 [family] 为 null）
  final String? unavailableReason;

  bool get isAvailable => family != null && unavailableReason == null;

  int get totalBytes => files.fold(0, (sum, f) => sum + f.sizeBytes);

  String get totalSizeLabel => RemoteModelFile.humanSize(totalBytes);

  /// 按角色取文件（取不到返回 null）
  RemoteModelFile? fileForRole(ModelFileRole role) {
    for (final f in files) {
      if (f.role == role) return f;
    }
    return null;
  }
}

/// 一组可直接「一键下载」的模型组合
class ModelPack {
  const ModelPack({
    required this.id,
    required this.label,
    required this.description,
    required this.files,
    this.mtSpec,
  });

  /// 稳定标识（用于持久化选择）
  final String id;

  /// 界面显示名
  final String label;

  /// 一句话说明（语种覆盖、体积权衡等）
  final String description;

  final List<RemoteModelFile> files;

  /// 若包含翻译模型，携带它的规格（提示词模板 / 内存需求）
  final MtModelSpec? mtSpec;

  int get totalBytes => files.fold(0, (sum, f) => sum + f.sizeBytes);

  String get totalSizeLabel => RemoteModelFile.humanSize(totalBytes);

  bool get includesTranslation => files.any((f) => f.role == ModelFileRole.mt);

  List<RemoteModelFile> get asrFiles => files
      .where((f) => f.role != ModelFileRole.mt && f.role != ModelFileRole.vad)
      .toList();

  RemoteModelFile? get mtFile {
    for (final f in files) {
      if (f.role == ModelFileRole.mt) return f;
    }
    return null;
  }
}

/// 识别模型选项（**仅中日英**）
///
/// 每一项都对应 sherpa-onnx 官方 HuggingFace 仓库里的一套
/// `encoder / decoder / joiner / tokens` 四件套。
///
/// 已删除：korean / french / german / spanish / russian。
/// 那些语种的翻译模型根本没训练过，留着只会误导用户。
enum AsrModelVariant {
  /// 中英双语（2023 老版，体积/精度平衡，中英混说最常用）
  zhEn,

  /// 中英双语 + 标点（2026-06 新版，480ms 低延迟）
  zhEnPunct,

  /// 中文（2025-06-30 新版权威模型）
  chinese,

  /// 英语（Kroko 2025-08，比 2023 版更准）
  english,

  /// 多语种（含中/英/日，日语识别用它）
  multilingual,
}

/// 翻译（MT）权重选项 —— 两个 StreamRevise 流式模型 + PLaMo 3 Translate
enum MtModelVariant {
  /// Hy-MT2 1.8B StreamRevise v4（约 1.07GB）
  hyMt2StreamRevise,

  /// Hy-MT3 1.8B StreamRevise（约 1.13GB，更新版）
  hyMt3StreamRevise,

  /// PLaMo 3 Translate 0.8B（Q4_K_M，约 547MB，PFML3 提示词格式）
  plamo3Translate08b,

  /// PLaMo 3 Translate 2B（Q4_K_M，约 1.72GB，PFML3 提示词格式）
  ///
  /// 用户反馈 0.8B「不太够」，要更大但不超 4B。PLaMo 3 Translate 的官方尺寸
  /// 只有 0.8B / 2B / 8B / 31B 四档，2B 是唯一落在 4B 以内的更大一档。
  /// 官方基准里 2B 在日英与多语种翻译上全面胜过 0.8B。
  plamo3Translate2b,

  /// Google TranslateGemma 4B（Q4_K_M，约 2.49GB）
  ///
  /// v0.26.0：用户要「热门、性能强」的 <7B 模型。Google 官方翻译专用模型
  /// （基于 Gemma 3 4B，覆盖 55 语种），HF 下载量最高的翻译 GGUF 之一。
  /// 模板为 chat_template（`<start_of_turn>` 系列，source_lang_code /
  /// target_lang_code），见 `MtPromptStyle.gemmaChat`。
  translateGemma4b,

  /// bilibili Index-Translate 2B（Q4_K_M，约 1.31GB）
  ///
  /// v0.26.0：Index 团队官方 GGUF，150 语种翻译，中文/日文方向表现强，
  /// HF 热度高、体积只有 1.31GB。Qwen 系 chat 模板（`<|im_start|>`，
  /// enable_thinking=false 空 think 前缀），见 `MtPromptStyle.qwenChat`。
  indexTranslate2b,
}

/// 提示词模板风格
///
/// 两个 StreamRevise 模型的模板**结构和语言都不同**，必须严格区分：
/// 用错不会报错，只会输出原文 / 乱码。
enum MtPromptStyle {
  /// Hy-MT3 StreamRevise：中文标记 + 中文语言名
  /// （`【背景信息】` / `【待翻译文本】` / `状态：进行中|本句结束`）
  hyMt3Stream,

  /// Hy-MT2 StreamRevise v4：英文标记 + 英文语言名
  /// （`[Background Information]` / `[Source Text]`）
  hyMt2Stream,

  /// PLaMo 3 Translate：PFML3 标记格式（`<|plamo:tag|>dataset<|plamo:msg|>…`）
  ///
  /// 结构化「文档」格式，不是 chat 对话格式：没有 system/user 角色，
  /// 也没有 `<｜hy_User｜>` 这类包装。输出在最后一个 `<|plamo:msg|>` 之后，
  /// 模型生成到 `<|plamo:tag|>` / `<|plamo:bos|>` 停止。
  plamo3Pfml,

  /// TranslateGemma（Gemma 3 系）：`<bos><start_of_turn>user … <end_of_turn>`
  /// `<start_of_turn>model`，翻译指令里带 source/target 语言代码。
  gemmaChat,

  /// Index-Translate（Qwen 系）：`<|im_start|>user … <|im_end|>`
  /// `<|im_start|>assistant\n` + 空思考前缀（enable_thinking=false）。
  qwenChat,
}

/// 翻译模型规格
class MtModelSpec {
  const MtModelSpec({
    required this.variant,
    required this.label,
    required this.description,
    required this.promptStyle,
    required this.minFreeRamBytes,
  });

  final MtModelVariant variant;

  /// 界面显示名
  final String label;

  /// 一句话说明（体积 / 质量 / 内存权衡）
  final String description;

  /// 提示词模板
  final MtPromptStyle promptStyle;

  /// 建议的最小可用内存（低于此值加载会 OOM）
  final int minFreeRamBytes;

  String get minFreeRamLabel => RemoteModelFile.humanSize(minFreeRamBytes);
}

/// 全局模型清单
class ModelCatalog {
  ModelCatalog._();

  /// Silero VAD（所有语言包共用，约 628KB）
  static const RemoteModelFile sileroVad = RemoteModelFile(
    fileName: 'silero_vad.onnx',
    url: 'https://github.com/k2-fsa/sherpa-onnx/releases/download/'
        'asr-models/silero_vad.onnx',
    sizeBytes: 643854,
    role: ModelFileRole.vad,
  );

  /// Ten VAD（约 324KB，比 Silero 小一半）
  ///
  /// sherpa-onnx 2.x 原生支持的第二套 VAD 后端。特点是 `windowSize` 必须是
  /// **256**（Silero 是 512），且对轻声 / 短促语音更敏感；但对含 BGM 的
  /// 素材更容易误触发，所以是可选项而不是默认值。
  ///
  /// 直链已实测 HEAD 通（见 HANDOVER 第 5 节）。
  static const RemoteModelFile tenVad = RemoteModelFile(
    fileName: 'ten-vad.onnx',
    url: 'https://github.com/k2-fsa/sherpa-onnx/releases/download/'
        'asr-models/ten-vad.onnx',
    sizeBytes: 332211,
    role: ModelFileRole.vad,
  );

  /// 所有可选 VAD 模型后端（下载页遍历这个列表即可）
  static const List<RemoteModelFile> vadFiles = [sileroVad, tenVad];

  // ---------------------------------------------------------------------------
  // 翻译模型（StreamRevise 流式字幕专用 GGUF）
  // ---------------------------------------------------------------------------

  /// Hy-MT2 1.8B StreamRevise v4（Q4_K_M，约 1.07GB）
  ///
  /// 特点：每次 ASR 更新都带上「上一版译文」，模型倾向于沿用正确前缀。
  /// 提示词用**英文**标记与英文语言名。
  static const RemoteModelFile _hyMt2StreamRevise = RemoteModelFile(
    fileName: 'hy-mt2-1.8b-stream-revise-q4_k_m.gguf',
    url: 'https://huggingface.co/'
        'febilly/Hy-MT2-1.8B-StreamRevise-v4-GGUF/'
        'resolve/main/Hy-MT2-1.8B-StreamRevise-v4-Q4_K_M.gguf',
    sizeBytes: 1069288640,
    role: ModelFileRole.mt,
  );

  /// Hy-MT3 1.8B StreamRevise（Q4_K_M，约 1.13GB）
  ///
  /// 比 v4 更新，加入了「进行中 / 本句结束」的标点控制：
  /// 半句时不会乱补句号，定稿时才收尾。
  /// 提示词用**中文**标记与中文语言名。
  static const RemoteModelFile _hyMt3StreamRevise = RemoteModelFile(
    fileName: 'hy-mt3-1.8b-stream-revise-q4_k_m.gguf',
    url: 'https://huggingface.co/'
        'febilly/Hy-MT3-1.8B-StreamRevise-GGUF/'
        'resolve/main/Hy-MT3-1.8B-StreamRevise-Q4_K_M.gguf',
    sizeBytes: 1133080672,
    role: ModelFileRole.mt,
  );

  /// PLaMo 3 Translate 0.8B（Q4_K_M，573126848 字节 ≈ 547MB）
  ///
  /// PFN 的专用翻译模型，**不是 StreamRevise 模型**（没有「进行中 / 本句结束」
  /// 的状态位）。提示词是 PFML3 结构化文档格式（见 `MtPromptStyle.plamo3Pfml`）。
  /// 0.8B 是四个尺寸里最小的（1.78GB BF16 / 547MB Q4_K_M），手机上内存压力
  /// 明显低于 Hy-MT 的 1.8B。
  static const RemoteModelFile _plamo3Translate08b = RemoteModelFile(
    fileName: 'plamo-3-translate-0.8b-q4_k_m.gguf',
    url: 'https://huggingface.co/'
        'pfnet/plamo-3-translate-0.8b-GGUF/'
        'resolve/main/plamo-3-translate-0.8b-Q4_K_M.gguf',
    sizeBytes: 573126848,
    role: ModelFileRole.mt,
  );

  /// PLaMo 3 Translate 2B（Q4_K_M，1807203040 字节 ≈ 1.68GB）
  ///
  /// 与 0.8B 同一套 PFML3 提示词格式，同一套停止标记，
  /// 只是权重更大、翻译质量更高。`variantFromStyle` 只能区分模板风格
  /// （两者都是 `plamo3Pfml`），所以实际加载哪一个要靠文件名判定。
  static const RemoteModelFile _plamo3Translate2b = RemoteModelFile(
    fileName: 'plamo-3-translate-2b-q4_k_m.gguf',
    url: 'https://huggingface.co/'
        'pfnet/plamo-3-translate-2b-GGUF/'
        'resolve/main/plamo-3-translate-2b-Q4_K_M.gguf',
    sizeBytes: 1807203040,
    role: ModelFileRole.mt,
  );

  /// TranslateGemma 4B（Q4_K_M，2489909760 字节 ≈ 2.32GB）
  ///
  /// google/translategemma-4b-it 的 GGUF 量化。官方模型卡是 gated，这里用
  /// mradermacher 的公开量化仓库（gated: false，可直接 HTTP 下载）。
  /// 体积 / 请求大小来自 HF API 的 lfs.size（实测 HEAD content-length 一致）。
  static const RemoteModelFile _translateGemma4b = RemoteModelFile(
    fileName: 'translategemma-4b-it-q4_k_m.gguf',
    url: 'https://huggingface.co/'
        'mradermacher/translategemma-4b-it-GGUF/'
        'resolve/main/translategemma-4b-it.Q4_K_M.gguf',
    sizeBytes: 2489909760,
    role: ModelFileRole.mt,
  );

  /// Index-Translate 2B（Q4_K_M，1312164352 字节 ≈ 1.22GB）
  ///
  /// bilibili Index 团队官方 GGUF（150 语种，支持中/日/英），体积小、
  /// 热度高。Qwen 系 chat 模板，需要 enable_thinking=false 的空思考前缀。
  static const RemoteModelFile _indexTranslate2b = RemoteModelFile(
    fileName: 'index-translate-2b-q4_k_m.gguf',
    url: 'https://huggingface.co/'
        'IndexTeam/Index-Translate-2B-GGUF/'
        'resolve/main/Index-Translate-2B.Q4_K_M.gguf',
    sizeBytes: 1312164352,
    role: ModelFileRole.mt,
  );

  static const Map<MtModelVariant, RemoteModelFile> _mtFiles = {
    MtModelVariant.hyMt2StreamRevise: _hyMt2StreamRevise,
    MtModelVariant.hyMt3StreamRevise: _hyMt3StreamRevise,
    MtModelVariant.plamo3Translate08b: _plamo3Translate08b,
    MtModelVariant.plamo3Translate2b: _plamo3Translate2b,
    MtModelVariant.translateGemma4b: _translateGemma4b,
    MtModelVariant.indexTranslate2b: _indexTranslate2b,
  };

  static const Map<MtModelVariant, MtModelSpec> _mtSpecs = {
    MtModelVariant.hyMt2StreamRevise: MtModelSpec(
      variant: MtModelVariant.hyMt2StreamRevise,
      label: 'Hy-MT2 1.8B 流式',
      description: '约 1.07GB · 流式字幕专用，沿用语向更稳，需 2GB 可用内存。',
      promptStyle: MtPromptStyle.hyMt2Stream,
      minFreeRamBytes: 2 << 30,
    ),
    MtModelVariant.hyMt3StreamRevise: MtModelSpec(
      variant: MtModelVariant.hyMt3StreamRevise,
      label: 'Hy-MT3 1.8B 流式',
      description: '约 1.13GB · 最新版，半句不补标点、定稿才收尾，推荐。',
      promptStyle: MtPromptStyle.hyMt3Stream,
      minFreeRamBytes: 2 << 30,
    ),
    MtModelVariant.plamo3Translate08b: MtModelSpec(
      variant: MtModelVariant.plamo3Translate08b,
      label: 'PLaMo 3 Translate 0.8B',
      description: '约 547MB · PFN 专用翻译模型（PFML3 格式），体积只有 1/2，需 1GB 可用内存。',
      promptStyle: MtPromptStyle.plamo3Pfml,
      minFreeRamBytes: 1 << 30,
    ),
    MtModelVariant.plamo3Translate2b: MtModelSpec(
      variant: MtModelVariant.plamo3Translate2b,
      label: 'PLaMo 3 Translate 2B',
      description: '约 1.68GB · 同为 PFML3 格式，比 0.8B 质量高一档，需 2GB 可用内存。',
      promptStyle: MtPromptStyle.plamo3Pfml,
      minFreeRamBytes: 2 << 30,
    ),
    MtModelVariant.translateGemma4b: MtModelSpec(
      variant: MtModelVariant.translateGemma4b,
      label: 'TranslateGemma 4B（Google）',
      description: '约 2.32GB · Google 翻译专用模型（55 语种），HF 最热门翻译模型之一，质量最高，需 3GB 可用内存。',
      promptStyle: MtPromptStyle.gemmaChat,
      minFreeRamBytes: 3 << 30,
    ),
    MtModelVariant.indexTranslate2b: MtModelSpec(
      variant: MtModelVariant.indexTranslate2b,
      label: 'Index-Translate 2B（bilibili）',
      description: '约 1.22GB · 150 语种，中/日/英方向强，体积小、速度快，需 2GB 可用内存。',
      promptStyle: MtPromptStyle.qwenChat,
      minFreeRamBytes: 2 << 30,
    ),
  };

  /// 翻译模型规格
  static MtModelSpec mtSpec(MtModelVariant variant) =>
      _mtSpecs[variant] ?? _mtSpecs[MtModelVariant.hyMt3StreamRevise]!;

  /// 翻译模型文件
  static RemoteModelFile mtFileFor(MtModelVariant variant) =>
      _mtFiles[variant] ?? _hyMt3StreamRevise;

  /// 翻译模型显示名（UI 用）
  static final Map<MtModelVariant, String> mtVariantLabels = {
    for (final entry in _mtSpecs.entries) entry.key: entry.value.label,
  };

  /// 翻译模型说明（UI 用）
  static final Map<MtModelVariant, String> mtVariantDetails = {
    for (final entry in _mtSpecs.entries) entry.key: entry.value.description,
  };

  /// 默认翻译模型（Hy-MT3，最新且标点控制更好）
  static const RemoteModelFile defaultMt = _hyMt3StreamRevise;

  // ---------------------------------------------------------------------------
  // 识别模型（sherpa-onnx zipformer transducer 四件套）
  // ---------------------------------------------------------------------------

  static const Map<AsrModelVariant, List<RemoteModelFile>> _asrVariants = {
    AsrModelVariant.zhEn: [
      RemoteModelFile(
        fileName: 'encoder-zh-en-int8.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20/'
            'resolve/main/encoder-epoch-99-avg-1.int8.onnx',
        sizeBytes: 181895032,
        role: ModelFileRole.asrEncoder,
      ),
      RemoteModelFile(
        fileName: 'decoder-zh-en-int8.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20/'
            'resolve/main/decoder-epoch-99-avg-1.int8.onnx',
        sizeBytes: 13091040,
        role: ModelFileRole.asrDecoder,
      ),
      RemoteModelFile(
        fileName: 'joiner-zh-en-int8.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20/'
            'resolve/main/joiner-epoch-99-avg-1.int8.onnx',
        sizeBytes: 3228404,
        role: ModelFileRole.asrJoiner,
      ),
      RemoteModelFile(
        fileName: 'tokens-zh-en.txt',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20/'
            'resolve/main/tokens.txt',
        sizeBytes: 56317,
        role: ModelFileRole.asrTokens,
      ),
    ],
    AsrModelVariant.zhEnPunct: [
      RemoteModelFile(
        fileName: 'encoder-zh-en-punct-int8.onnx',
        url: 'https://huggingface.co/'
            'lorneluo/sherpa-onnx-x-asr-480ms-streaming-zipformer-'
            'transducer-zh-en-punct-int8-2026-06-05/'
            'resolve/main/encoder.int8.onnx',
        sizeBytes: 155278641,
        role: ModelFileRole.asrEncoder,
      ),
      RemoteModelFile(
        fileName: 'decoder-zh-en-punct.onnx',
        url: 'https://huggingface.co/'
            'lorneluo/sherpa-onnx-x-asr-480ms-streaming-zipformer-'
            'transducer-zh-en-punct-int8-2026-06-05/'
            'resolve/main/decoder.onnx',
        sizeBytes: 11309084,
        role: ModelFileRole.asrDecoder,
      ),
      RemoteModelFile(
        fileName: 'joiner-zh-en-punct-int8.onnx',
        url: 'https://huggingface.co/'
            'lorneluo/sherpa-onnx-x-asr-480ms-streaming-zipformer-'
            'transducer-zh-en-punct-int8-2026-06-05/'
            'resolve/main/joiner.int8.onnx',
        sizeBytes: 2581422,
        role: ModelFileRole.asrJoiner,
      ),
      RemoteModelFile(
        fileName: 'tokens-zh-en-punct.txt',
        url: 'https://huggingface.co/'
            'lorneluo/sherpa-onnx-x-asr-480ms-streaming-zipformer-'
            'transducer-zh-en-punct-int8-2026-06-05/'
            'resolve/main/tokens.txt',
        sizeBytes: 58806,
        role: ModelFileRole.asrTokens,
      ),
    ],
    AsrModelVariant.chinese: [
      RemoteModelFile(
        fileName: 'encoder-zh-int8.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-zh-int8-2025-06-30/'
            'resolve/main/encoder.int8.onnx',
        sizeBytes: 161141793,
        role: ModelFileRole.asrEncoder,
      ),
      RemoteModelFile(
        fileName: 'decoder-zh.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-zh-int8-2025-06-30/'
            'resolve/main/decoder.onnx',
        sizeBytes: 5165083,
        role: ModelFileRole.asrDecoder,
      ),
      RemoteModelFile(
        fileName: 'joiner-zh-int8.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-zh-int8-2025-06-30/'
            'resolve/main/joiner.int8.onnx',
        sizeBytes: 1033416,
        role: ModelFileRole.asrJoiner,
      ),
      RemoteModelFile(
        fileName: 'tokens-zh.txt',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-zh-int8-2025-06-30/'
            'resolve/main/tokens.txt',
        sizeBytes: 20628,
        role: ModelFileRole.asrTokens,
      ),
    ],
    AsrModelVariant.english: [
      RemoteModelFile(
        fileName: 'encoder-en-kroko.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06/'
            'resolve/main/encoder.onnx',
        sizeBytes: 70092599,
        role: ModelFileRole.asrEncoder,
      ),
      RemoteModelFile(
        fileName: 'decoder-en-kroko.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06/'
            'resolve/main/decoder.onnx',
        sizeBytes: 617488,
        role: ModelFileRole.asrDecoder,
      ),
      RemoteModelFile(
        fileName: 'joiner-en-kroko.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06/'
            'resolve/main/joiner.onnx',
        sizeBytes: 336817,
        role: ModelFileRole.asrJoiner,
      ),
      RemoteModelFile(
        fileName: 'tokens-en-kroko.txt',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06/'
            'resolve/main/tokens.txt',
        sizeBytes: 6310,
        role: ModelFileRole.asrTokens,
      ),
    ],
    AsrModelVariant.multilingual: [
      RemoteModelFile(
        fileName: 'encoder-multi-int8.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-'
            'ar_en_id_ja_ru_th_vi_zh-2025-02-10/'
            'resolve/main/encoder-epoch-75-avg-11-chunk-16-left-128.int8.onnx',
        sizeBytes: 296583597,
        role: ModelFileRole.asrEncoder,
      ),
      RemoteModelFile(
        fileName: 'decoder-multi.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-'
            'ar_en_id_ja_ru_th_vi_zh-2025-02-10/'
            'resolve/main/decoder-epoch-75-avg-11-chunk-16-left-128.onnx',
        sizeBytes: 33837085,
        role: ModelFileRole.asrDecoder,
      ),
      RemoteModelFile(
        fileName: 'joiner-multi-int8.onnx',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-'
            'ar_en_id_ja_ru_th_vi_zh-2025-02-10/'
            'resolve/main/joiner-epoch-75-avg-11-chunk-16-left-128.int8.onnx',
        sizeBytes: 8257421,
        role: ModelFileRole.asrJoiner,
      ),
      RemoteModelFile(
        fileName: 'tokens-multi.txt',
        url: 'https://huggingface.co/'
            'csukuangfj/sherpa-onnx-streaming-zipformer-'
            'ar_en_id_ja_ru_th_vi_zh-2025-02-10/'
            'resolve/main/tokens.txt',
        sizeBytes: 195244,
        role: ModelFileRole.asrTokens,
      ),
    ],
  };

  /// 语种显示名
  static const Map<AsrModelVariant, String> asrVariantLabels = {
    AsrModelVariant.zhEn: '中英双语',
    AsrModelVariant.zhEnPunct: '中英双语（带标点）',
    AsrModelVariant.chinese: '中文',
    AsrModelVariant.english: '英语',
    AsrModelVariant.multilingual: '中日英（多语种）',
  };

  /// 语种覆盖说明
  static const Map<AsrModelVariant, String> asrVariantDetails = {
    AsrModelVariant.zhEn: '中文 + 英语混说，约 197MB，2023 稳定版',
    AsrModelVariant.zhEnPunct: '中文 + 英语，480ms 低延迟，自带标点，2026-06 新模型，约 165MB',
    AsrModelVariant.chinese: '仅中文，2025-06-30 权威版，约 167MB',
    AsrModelVariant.english: '仅英语，Kroko 2025-08 新版，约 68MB',
    AsrModelVariant.multilingual: '中日英通用（含日语），约 340MB',
  };

  static List<RemoteModelFile> asrFilesFor(AsrModelVariant variant) =>
      _asrVariants[variant] ?? const [];

  // ---------------------------------------------------------------------------
  // ASR 引擎清单（v0.20.0：多引擎可自由下载 / 切换）
  //
  // 每个引擎 = 一套 sherpa-onnx 里的 recognizer 家族 + 它需要的权重文件。
  // 文件名一律带 `model-` / `tokens-` 前缀，**绝不**用 `encoder-` / `decoder-`，
  // 否则 `ModelStorage.matchRole` 会把 whisper 的 encoder 当成流式引擎的
  // encoder（两套权重结构完全不同，加载必炸）。
  // ---------------------------------------------------------------------------

  /// 流式引擎 id（必须与 `SherpaASREngine.kEngineId` 一致，有测试守护）
  static const String streamingEngineId = 'sherpa_asr';

  /// 日语专用 ReazonSpeech 离线 transducer（v0.40.0）
  ///
  /// ## 为什么需要它
  ///
  /// sherpa-onnx 官方**没有**日语特化的流式 ONNX 模型：fujielab 的
  /// 日语流式 zipformer 只有 PyTorch model.pt（无 ONNX 导出），
  /// ReazonSpeech k2-v2 是离线 transducer。现网流式只能靠多语种
  /// zipformer（ar_en_id_ja_ru_th_vi_zh）兼顾日语。
  ///
  /// 所以本模型定位是「日语二遍校正」：流式照旧出草稿，定稿时用这个
  /// 日语专用模型整段重解，把 CER 降下来。不占实时链路。
  ///
  /// 文件名一律 `ja-` 前缀（不能带 encoder-/decoder-，否则会污染流式
  /// 四件套的就绪判定）。
  static const AsrEngineSpec japaneseReazonEngine = AsrEngineSpec(
    engineId: 'sherpa_ja_reazon',
    label: '日语 ReazonSpeech · 离线',
    description: '日语专用（ReazonSpeech 训练），约 176MB。整段解码，不能流式；'
        '用作日语定稿二遍校正，CER 明显低于多语种流式模型。',
    family: AsrEngineFamily.offlineTransducer,
    modelType: 'zipformer2',
    languages: ['ja'],
    files: [
      RemoteModelFile(
        fileName: 'ja-encoder-int8.onnx',
        url: 'https://huggingface.co/'
            'DeL-TaiseiOzaki/sherpa-onnx-zipformer-ja-reazonspeech-2024-08-01/'
            'resolve/main/encoder-epoch-99-avg-1.int8.onnx',
        sizeBytes: 154670139,
        role: ModelFileRole.asrEncoder,
      ),
      RemoteModelFile(
        fileName: 'ja-decoder.onnx',
        url: 'https://huggingface.co/'
            'DeL-TaiseiOzaki/sherpa-onnx-zipformer-ja-reazonspeech-2024-08-01/'
            'resolve/main/decoder-epoch-99-avg-1.onnx',
        sizeBytes: 11767836,
        role: ModelFileRole.asrDecoder,
      ),
      RemoteModelFile(
        fileName: 'ja-joiner.onnx',
        url: 'https://huggingface.co/'
            'DeL-TaiseiOzaki/sherpa-onnx-zipformer-ja-reazonspeech-2024-08-01/'
            'resolve/main/joiner-epoch-99-avg-1.onnx',
        sizeBytes: 10720115,
        role: ModelFileRole.asrJoiner,
      ),
      RemoteModelFile(
        fileName: 'tokens-ja-reazon.txt',
        url: 'https://huggingface.co/'
            'DeL-TaiseiOzaki/sherpa-onnx-zipformer-ja-reazonspeech-2024-08-01/'
            'resolve/main/tokens.txt',
        sizeBytes: 45754,
        role: ModelFileRole.asrTokens,
      ),
    ],
  );

  /// SenseVoice（FunASR 系，离线）
  static const AsrEngineSpec senseVoiceEngine = AsrEngineSpec(
    engineId: 'sherpa_sensevoice',
    label: 'SenseVoice · FunASR',
    description: '中/英/日/韩/粤，自带标点，约 229MB。离线整句识别：攒够一小段才出字。',
    family: AsrEngineFamily.senseVoice,
    modelType: 'sense_voice',
    files: [
      RemoteModelFile(
        fileName: 'model-sensevoice-int8.onnx',
        url: 'https://huggingface.co/csukuangfj/'
            'sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/'
            'resolve/main/model.int8.onnx',
        sizeBytes: 239233841,
        role: ModelFileRole.asrModel,
      ),
      RemoteModelFile(
        fileName: 'tokens-sensevoice.txt',
        url: 'https://huggingface.co/csukuangfj/'
            'sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/'
            'resolve/main/tokens.txt',
        sizeBytes: 315894,
        role: ModelFileRole.asrTokens,
      ),
    ],
  );

  /// Whisper tiny（离线，多语种）
  static const AsrEngineSpec whisperEngine = AsrEngineSpec(
    engineId: 'sherpa_whisper',
    label: 'Whisper tiny · sherpa-onnx',
    description: '中/英/日等 99 语种，约 99MB。离线整句识别，抗噪好，但首字比流式慢。',
    family: AsrEngineFamily.whisper,
    modelType: 'whisper',
    files: [
      RemoteModelFile(
        fileName: 'model-whisper-tiny-encoder.onnx',
        url: 'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/'
            'resolve/main/tiny-encoder.int8.onnx',
        sizeBytes: 12937772,
        role: ModelFileRole.asrEncoder,
      ),
      RemoteModelFile(
        fileName: 'model-whisper-tiny-decoder.onnx',
        url: 'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/'
            'resolve/main/tiny-decoder.int8.onnx',
        sizeBytes: 89855401,
        role: ModelFileRole.asrDecoder,
      ),
      RemoteModelFile(
        fileName: 'tokens-whisper-tiny.txt',
        url: 'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/'
            'resolve/main/tiny-tokens.txt',
        sizeBytes: 816730,
        role: ModelFileRole.asrTokens,
      ),
    ],
  );

  /// Paraformer（FunASR 系，中文最强）
  static const AsrEngineSpec paraformerEngine = AsrEngineSpec(
    engineId: 'sherpa_paraformer',
    label: 'Paraformer · FunASR',
    description: '中文（含英文词），约 232MB。中文准确率最高的一档，离线整句识别。',
    family: AsrEngineFamily.paraformer,
    modelType: 'paraformer',
    languages: ['zh', 'en'],
    files: [
      RemoteModelFile(
        fileName: 'model-paraformer-zh-int8.onnx',
        url: 'https://huggingface.co/csukuangfj/'
            'sherpa-onnx-paraformer-zh-2023-09-14/resolve/main/'
            'model.int8.onnx',
        sizeBytes: 243371218,
        role: ModelFileRole.asrModel,
      ),
      RemoteModelFile(
        fileName: 'tokens-paraformer-zh.txt',
        url: 'https://huggingface.co/csukuangfj/'
            'sherpa-onnx-paraformer-zh-2023-09-14/resolve/main/tokens.txt',
        sizeBytes: 75756,
        role: ModelFileRole.asrTokens,
      ),
    ],
  );

  /// WeNet CTC（中英粤）
  static const AsrEngineSpec wenetEngine = AsrEngineSpec(
    engineId: 'sherpa_wenet',
    label: 'WeNet CTC',
    description: '中/英/粤，约 129MB。CTC 结构轻、解码快，离线整句识别。',
    family: AsrEngineFamily.wenetCtc,
    modelType: 'wenet_ctc',
    languages: ['zh', 'en'],
    files: [
      RemoteModelFile(
        fileName: 'model-wenet-zh-en-int8.onnx',
        url: 'https://huggingface.co/csukuangfj/'
            'sherpa-onnx-wenetspeech-yue-u2pp-conformer-ctc-zh-en-'
            'cantonese-int8-2025-09-10/resolve/main/model.int8.onnx',
        sizeBytes: 134698500,
        role: ModelFileRole.asrModel,
      ),
      RemoteModelFile(
        fileName: 'tokens-wenet-zh-en.txt',
        url: 'https://huggingface.co/csukuangfj/'
            'sherpa-onnx-wenetspeech-yue-u2pp-conformer-ctc-zh-en-'
            'cantonese-int8-2025-09-10/resolve/main/tokens.txt',
        sizeBytes: 85361,
        role: ModelFileRole.asrTokens,
      ),
    ],
  );

  /// Vosk（**未接入**：APK 里没有 libvosk）
  static const AsrEngineSpec voskEngine = AsrEngineSpec(
    engineId: 'vosk_asr',
    label: 'Vosk',
    description: '需要额外的 libvosk 原生库，当前 APK 未打包，选了也切不过去。',
    family: null,
    modelType: '',
    files: [],
    unavailableReason: 'APK 未内置 libvosk 原生库，需先引入依赖并重新构建才能启用',
  );

  /// whisper.cpp（**未接入**：APK 里没有 whisper.cpp 原生库）
  static const AsrEngineSpec whisperCppEngine = AsrEngineSpec(
    engineId: 'whisper_cpp_asr',
    label: 'whisper.cpp',
    description: '需要额外的 whisper.cpp 原生库，当前 APK 未打包。',
    family: null,
    modelType: '',
    files: [],
    unavailableReason:
        'APK 未内置 whisper.cpp 原生库；权重同为 whisper 系列，'
        '请改用上面的「Whisper tiny · sherpa-onnx」',
  );

  /// 全部可选 ASR 引擎（下载页按这个顺序展示）
  ///
  /// 流式引擎的权重随「识别语种」变，所以它的 spec 由
  /// [streamingEngineSpec] 动态生成，这里只放固定权重的那几个。
  static const List<AsrEngineSpec> engineSpecs = [
    japaneseReazonEngine,
    senseVoiceEngine,
    whisperEngine,
    paraformerEngine,
    wenetEngine,
    voskEngine,
    whisperCppEngine,
  ];

  /// 流式引擎的 spec（权重取当前语种变体）
  static AsrEngineSpec streamingEngineSpec({
    AsrModelVariant variant = AsrModelVariant.zhEn,
  }) {
    return AsrEngineSpec(
      engineId: streamingEngineId,
      label: 'Sherpa-ONNX 流式（zipformer）',
      description:
          '${asrVariantLabels[variant] ?? ''} · ${asrVariantDetails[variant] ?? ''}'
          '\n逐帧出字，延迟最低（现网默认）。',
      family: AsrEngineFamily.streamingZipformer,
      modelType: 'zipformer2',
      // v0.37.2：恢复按语种下载后，spec 回到「当前语种那一套」。
      // 全语种合并包（asrAllVariantsPack）保留但不再作为默认下载入口。
      files: asrFilesFor(variant),
    );
  }

  /// 某个引擎的可下载包
  ///
  /// packId 带 `asr-engine-` 前缀：与「按语种下载」的 `asr-only-*` 区分，
  /// 否则两边的断点续传 `.part` 归属会串（和 v1.1.0 加 `asr-only-` 同一个原因）。
  static ModelPack engineOnlyPack(AsrEngineSpec spec) {
    return ModelPack(
      id: 'asr-engine-${spec.engineId}-${spec.files.length}',
      label: spec.label,
      description: spec.description,
      files: spec.files,
    );
  }

  /// 按引擎 id 取 spec（未知 id 返回 null，由调用方决定降级）
  static AsrEngineSpec? engineSpecById(String? engineId) {
    if (engineId == null || engineId.isEmpty) return null;
    for (final spec in engineSpecs) {
      if (spec.engineId == engineId) return spec;
    }
    return null;
  }

  /// VAD 后端枚举名 → 清单里对应的可下载文件
  ///
  /// 用字符串而不是 `VadBackend` 枚举做参数，是为了让本文件（模型清单，
  /// 纯数据层）不反向依赖 `core/audio/vad/vad_types.dart`。
  /// 传进来的值不认识时退回 Silero，行为与 v1.0 一致。
  static RemoteModelFile vadFileForBackend(String? backendName) {
    if (backendName == 'ten') return tenVad;
    return sileroVad;
  }

  /// 组装一个可下载包
  ///
  /// [withTranslation] 为 true 时附带翻译模型（由 [mtVariant] 决定是哪一份）。
  /// [withVad] 为 true 时附带 VAD（+约 630KB / 324KB）。
  /// [vadBackend] 选哪个 VAD 后端（`'silero'` / `'ten'`），null 或未知值走 Silero。
  static ModelPack pack({
    AsrModelVariant variant = AsrModelVariant.multilingual,
    MtModelVariant mtVariant = MtModelVariant.hyMt3StreamRevise,
    bool withTranslation = true,
    bool withVad = true,
    String? vadBackend,
  }) {
    final mt = withTranslation ? mtFileFor(mtVariant) : null;
    final vad = withVad ? vadFileForBackend(vadBackend) : null;
    final files = <RemoteModelFile>[
      ...asrFilesFor(variant),
      if (vad != null) vad,
      if (mt != null) mt,
    ];
    final parts = <String>[asrVariantLabels[variant] ?? ''];
    if (vad != null) parts.add(vadBackend == 'ten' ? 'Ten VAD' : 'VAD');
    if (mt != null) parts.add(mtSpec(mtVariant).label);
    return ModelPack(
      // packId 必须带上 VAD 后端，否则「切后端重下」会被当成同一个包，
      // 断点续传的 .part 与 packId 归属会串。
      id: '${variant.name}'
          '${withVad ? '+vad-${vadBackend == 'ten' ? 'ten' : 'silero'}' : ''}'
          '${withTranslation ? '+mt-${mtVariant.name}' : ''}',
      label: parts.where((p) => p.isNotEmpty).join(' + '),
      description: asrVariantDetails[variant] ?? '',
      files: files,
      mtSpec: mt == null ? null : mtSpec(mtVariant),
    );
  }

  // ---------------------------------------------------------------------------
  // 按需下载（v1.1.0：ASR / VAD / MT 三者独立，不再一键打包）
  // ---------------------------------------------------------------------------

  /// 只含识别四件套（不含 VAD、不含 MT）
  ///
  /// 为什么不再用一个大包：识别模型 60~340MB，VAD 0.3MB，MT 1.0~1.1GB。
  /// 三者增减互不相干，混在一个包里会出现「只想补下 324KB 的 VAD，
  /// 却要先点一个「合计约 1.4GB」的按钮」这种荒谬体验。
  static ModelPack asrOnlyPack({
    AsrModelVariant variant = AsrModelVariant.multilingual,
  }) {
    final files = asrFilesFor(variant);
    return ModelPack(
      // packId 必须带 `asr-only`：与整体包区分，否则断点续传的 .part 归属会串
      id: 'asr-only-${variant.name}',
      label: asrVariantLabels[variant] ?? variant.name,
      description: asrVariantDetails[variant] ?? '',
      files: files,
    );
  }

  /// 流式识别的「全部语种」合并包（v0.37.0）
  ///
  /// 用户确认：「识别语种那个也删掉，那一栏默认就是，他有多少种就下全了
  /// 就行了」。所以流式引擎不再让用户挑单语种，而是一次性下载全部变体
  /// 的四件套。识别时由引擎按语言设置选对应的一套。
  ///
  /// packId 带 `asr-all-` 前缀，与 `asr-only-*` / `asr-engine-*` 区分，
  /// 避免断点续传的 `.part` 归属串台。
  static ModelPack asrAllVariantsPack() {
    final files = <RemoteModelFile>[
      for (final variant in AsrModelVariant.values) ...asrFilesFor(variant),
    ];
    return ModelPack(
      id: 'asr-all-variants',
      label: '流式识别 · 全部语种',
      description:
          '一次下齐 ${AsrModelVariant.values.length} 套语种权重，识别时按语言自动选',
      files: files,
    );
  }

  /// 只含一个 VAD 模型（Silero 或 Ten）
  static ModelPack vadOnlyPack({String? backendName}) {
    final file = vadFileForBackend(backendName);
    final isTen = file.fileName == tenVad.fileName;
    return ModelPack(
      id: 'vad-only-${isTen ? 'ten' : 'silero'}',
      label: isTen ? 'Ten VAD' : 'Silero VAD',
      description: isTen
          ? '约 324KB · 对轻声/短促语音更敏感，安静环境更准'
          : '约 628KB · 通用场景最稳，含背景音乐时误触发少',
      files: [file],
    );
  }

  /// 只含一个翻译权重（StreamRevise 流式版）
  static ModelPack mtOnlyPack({
    MtModelVariant mtVariant = MtModelVariant.hyMt3StreamRevise,
  }) {
    final spec = mtSpec(mtVariant);
    return ModelPack(
      id: 'mt-only-${mtVariant.name}',
      label: spec.label,
      description: spec.description,
      files: [mtFileFor(mtVariant)],
      mtSpec: spec,
    );
  }

  /// 按语种代码推荐最合适的识别模型
  ///
  /// 用于「用户先选语言，再一键下载对应模型」的引导流程。
  static AsrModelVariant recommendedFor(String languageCode) {
    switch (languageCode) {
      case 'ja':
        return AsrModelVariant.multilingual;
      case 'zh':
        return AsrModelVariant.chinese;
      case 'en':
        return AsrModelVariant.english;
      default:
        // 中日英任意组合场景的默认：多语种模型一套覆盖三种语言
        return AsrModelVariant.multilingual;
    }
  }
}

/// 清单与 ModelStorage 的语义对齐检查
///
/// `ModelStorage.requiredFiles` 是「历史遗留的固定命名」，
/// 而清单用的是分语种命名。两边必须能对上，否则检测永远不通过。
extension ModelCatalogAlignment on ModelCatalog {
  /// 判断某文件是否被 ModelStorage 视为必需
  static bool isTrackedByStorage(RemoteModelFile file) {
    return ModelStorage.requiredFiles
        .any((spec) => spec.fileName == file.fileName);
  }
}