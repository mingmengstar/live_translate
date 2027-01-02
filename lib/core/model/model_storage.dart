/// 模型文件存储与就绪状态检测
///
/// 本文件负责三件事：
/// 1. 决定模型目录（默认在应用私有目录下，**可被用户改成任意路径**）；
/// 2. 按「功能角色」判定模型是否齐全，而不是死抠某个固定文件名；
/// 3. 为首页 / 导入页 / 下载管线 / 推理引擎提供统一的路径解析。
///
/// 为什么要按角色判定：
/// 识别模型按语种拆分（中英、韩语、八语种多语言），文件名各不相同，
/// 但「有 encoder + decoder + joiner + tokens 就算 ASR 就绪」这个语义不变。
/// 所以检测按前缀规则走，任何合规命名的模型都能被认出来。
library live_translate.core.model.model_storage;

import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 模型用途分类
enum ModelKind { asr, vad, mt }

/// 单个模型文件描述
class ModelFileSpec {
  const ModelFileSpec({
    required this.fileName,
    required this.label,
    required this.kind,
  });

  /// 文件名
  final String fileName;

  /// 界面展示名称
  final String label;

  /// 用途分类
  final ModelKind kind;
}

/// 模型目录里一个已下载的文件（文件名 + 字节大小）
class DownloadedModelFile {
  const DownloadedModelFile({
    required this.fileName,
    required this.sizeBytes,
  });

  final String fileName;
  final int sizeBytes;

  /// 界面展示用的可读大小
  String get sizeLabel {
    var v = sizeBytes.toDouble();
    if (v < 1024) return '${v.round()} B';
    v /= 1024;
    if (v < 1024) return '${v.toStringAsFixed(1)} KB';
    v /= 1024;
    if (v < 1024) return '${v.toStringAsFixed(1)} MB';
    v /= 1024;
    return '${v.toStringAsFixed(2)} GB';
  }
}

/// 模型目录检测结果
class ModelStatus {
  const ModelStatus({
    required this.directoryPath,
    required this.presentFiles,
    this.error,
    this.isCustomPath = false,
  });

  /// 运行时模型目录（检测失败时可能为空字符串）
  final String directoryPath;

  /// 已存在且非空的模型文件名
  final List<String> presentFiles;

  /// 检测过程中的错误（null 表示检测正常）
  final String? error;

  /// 目录是否为用户自定义路径
  final bool isCustomPath;

  bool get hasError => error != null;

  /// ASR 四件套（encoder / decoder / joiner / tokens）是否齐全
  ///
  /// 不校验语种一致性：混装不同语种的模型会在加载时由引擎报错，
  /// 这里只负责「文件层面齐不齐」。
  ///
  /// v0.40.5：tokens 只认**流式词表**。离线引擎的词表（tokens-sensevoice.txt /
  /// tokens-ja-reazon.txt …）也以 `tokens-` 开头，旧判据会把「只有离线词表 +
  /// 流式 encoder/decoder/joiner」误判成流式就绪，启动即去加载不匹配的权重。
  bool get asrReady =>
      _matches('encoder') &&
      _matches('decoder') &&
      _matches('joiner') &&
      presentFiles.any(ModelStorage.isStreamingTokensFileName);

  /// 是否装了「离线单文件识别」引擎（SenseVoice / Paraformer / WeNet CTC）
  ///
  /// 这类引擎只有 `model-*.onnx` + `tokens-*.txt`，**没有** decoder / joiner，
  /// 所以不能复用 [asrReady]（那套判据要求四件套齐全）。
  ///
  /// v0.20.0 新增：多引擎接入后，「有没有可用识别模型」不能只认四件套，
  /// 否则用户下载了 SenseVoice 却被告知「识别模型缺失」。
  bool get hasOfflineAsrModel =>
      _matches('model') && _matches('tokens');

  /// 任意一套识别模型是否可用（四件套 或 离线单文件）
  bool get hasAnyAsrEngine => asrReady || hasOfflineAsrModel;

  /// 指定文件名是否全部存在且非空
  ///
  /// 供「按引擎规格判断某个引擎装没装」用 —— 这里只吃文件名列表，
  /// 不反向依赖 `model_catalog.dart`（那会形成循环 import）。
  bool hasAllFiles(List<String> fileNames) {
    if (fileNames.isEmpty) return false;
    for (final name in fileNames) {
      if (!presentFiles.contains(name)) return false;
    }
    return true;
  }

  /// 是否装了 Silero VAD 模型
  bool get hasSileroVad =>
      presentFiles.contains(ModelStorage.sileroVadFileName);

  /// 是否装了 Ten VAD 模型
  bool get hasTenVad => presentFiles.contains(ModelStorage.tenVadFileName);

  /// VAD 模型是否齐全（**任一**后端即可；缺失时可降级到能量 VAD，不阻塞主流程）
  bool get vadReady => hasSileroVad || hasTenVad;

  /// MT 权重是否存在（任意 .gguf 都算）
  bool get mtReady => presentFiles.any(ModelStorage.isMtFileName);

  /// 真实引擎可用的最小集合：ASR + MT（VAD 有能量兜底，不强制）
  bool get isReady => asrReady && mtReady;

  /// 是否存在任意可识别的 ASR 组件（用于区分「完全没装」和「装了一半」）
  bool get hasAnyAsrFile => presentFiles.any(ModelStorage.isAsrFileName);

  int get presentCount => presentFiles.length;

  /// 期望文件数：ASR 4 + MT 1（VAD 可选不计入分母，避免永远差一个）
  int get totalCount => ModelStorage.requiredFiles.length;

  /// 按角色前缀匹配文件（如 `encoder` 命中 `encoder-zh-en-int8.onnx`）
  bool _matches(String role) =>
      presentFiles.any((name) => ModelStorage.matchRole(name, role));

  /// 找出满足某角色的第一个文件名（供引擎加载用）
  ///
  /// v0.40.5：`tokens` 角色**只返回流式词表**。目录里同时存在离线引擎的
  /// tokens-sensevoice.txt / tokens-ja-reazon.txt 时，按文件名排序取第一个
  /// 会拿到离线词表，配给流式权重必然加载失败甚至原生崩溃。
  /// 只有离线词表时返回 null（调用方会按「缺 tokens」处理），
  /// 而不是把离线词表塞给流式引擎。
  String? fileForRole(String role) {
    if (role == 'tokens') {
      for (final name in presentFiles) {
        if (ModelStorage.isStreamingTokensFileName(name)) return name;
      }
      return null;
    }
    for (final name in presentFiles) {
      if (ModelStorage.matchRole(name, role)) return name;
    }
    return null;
  }
}

/// 模型存储路径与状态检测（单例）
class ModelStorage {
  ModelStorage._();

  static final ModelStorage instance = ModelStorage._();

  /// 应用私有目录下的模型子目录名
  static const String directoryName = 'models';

  /// SharedPreferences 中保存自定义目录的键
  static const String prefsCustomPathKey = 'models.custom_directory';

  /// Silero VAD 固定文件名（官方名，不做变体）
  static const String sileroVadFileName = 'silero_vad.onnx';

  /// Ten VAD 固定文件名（sherpa-onnx 官方发布名，332KB）
  ///
  /// v1.1.0 起 VAD 有两个可选后端，落盘文件名各不相同，检测必须同时认。
  /// 只认 Silero 的旧实现会让「下载了 Ten VAD」被判定成「没有 VAD」。
  static const String tenVadFileName = 'ten-vad.onnx';

  /// 旧名兼容：指向 Silero（历史代码 / 测试仍在用）
  static const String vadFileName = sileroVadFileName;

  /// 用户自定义的模型目录（null 表示用默认私有目录）
  String? _customPath;

  /// 是否已从持久化中恢复过自定义路径
  bool _prefsLoaded = false;

  String? get customPath => _customPath;

  bool get isUsingCustomPath => _customPath != null;

  // ---------------------------------------------------------------------------
  // 角色识别规则
  // ---------------------------------------------------------------------------

  /// ASR 四件套的角色前缀
  ///
  /// v0.20.0 起多了一个 `model`：SenseVoice / Paraformer / WeNet CTC 这类
  /// 离线引擎只有「一个大 onnx + tokens」，没有 decoder / joiner。
  static const List<String> asrRoles = [
    'encoder',
    'decoder',
    'joiner',
    'model',
    'tokens',
  ];

  /// 流式 zipformer 各语种变体的词表文件名（v0.40.5）
  ///
  /// 必须与 [ModelCatalog._asrVariants] 里 tokens 角色的文件名一致。
  /// 用来把「流式词表」和「离线引擎专属词表」（tokens-sensevoice.txt /
  /// tokens-whisper-tiny.txt / tokens-ja-reazon.txt …）区分开：
  /// 离线词表同样以 `tokens-` 开头，会被 `matchRole('tokens')` 命中，
  /// 一旦流式引擎回退到「按角色找第一个」，就会拿日语/离线词表去配
  /// 中英流式权重 —— 词表大小不匹配，sherpa-onnx 原生层直接崩溃
  /// （v0.40.5：用户安装 v0.40.2+ 后「打开就闪退」的根因）。
  static const Set<String> streamingTokensFileNames = <String>{
    'tokens.txt',
    'tokens-zh-en.txt',
    'tokens-zh-en-punct.txt',
    'tokens-zh.txt',
    'tokens-en-kroko.txt',
    'tokens-multi.txt',
  };

  /// 判断文件名是否承担某角色
  ///
  /// 匹配规则：去掉扩展名后，以 `encoder` 等前缀开头即算命中。
  /// 这样 `encoder.onnx`（旧约定）和 `encoder-zh-en-int8.onnx`（新约定）
  /// 都能被正确识别，不需要两套逻辑。
  static bool matchRole(String fileName, String role) {
    final lower = fileName.toLowerCase();
    final dotIndex = lower.lastIndexOf('.');
    final stem = dotIndex > 0 ? lower.substring(0, dotIndex) : lower;
    if (role == 'tokens') {
      // 词表可能是 tokens.txt / tokens-zh-en.txt
      return stem == 'tokens' || stem.startsWith('tokens-');
    }
    return stem == role ||
        stem.startsWith('$role-') ||
        stem.startsWith('${role}_');
  }

  /// 是否为**流式 zipformer** 的词表（v0.40.5）
  ///
  /// 离线引擎的词表同样叫 `tokens-xxx.txt`（tokens-sensevoice.txt /
  /// tokens-ja-reazon.txt / tokens-whisper-tiny.txt …），单看前缀分不开。
  /// 流式引擎回退到「按角色取第一个词表」时若拿到离线词表，词表大小与
  /// 权重不匹配，sherpa-onnx 原生层会直接崩（真机表现：打开 App 即闪退）。
  static bool isStreamingTokensFileName(String fileName) =>
      streamingTokensFileNames.contains(fileName.toLowerCase());

  /// 是否为 ASR 相关文件
  static bool isAsrFileName(String fileName) =>
      asrRoles.any((role) => matchRole(fileName, role));

  /// 是否为 VAD 模型文件（Silero / Ten 都算）
  static bool isVadFileName(String fileName) =>
      vadFileNames.contains(fileName.toLowerCase());

  /// 是否为 MT 权重
  static bool isMtFileName(String fileName) =>
      fileName.toLowerCase().endsWith('.gguf');

  // ---------------------------------------------------------------------------
  // 兼容用规格清单（界面展示与既有测试依赖，保持稳定）
  // ---------------------------------------------------------------------------

  static const List<String> asrFileNames = [
    'encoder.onnx',
    'decoder.onnx',
    'joiner.onnx',
    'tokens.txt',
  ];

  static const List<String> vadFileNames = [
    sileroVadFileName,
    tenVadFileName,
  ];

  static const List<String> mtFileNames = [
    'hy-mt3-1.8b-stream-revise-q4_k_m.gguf',
    'hy-mt2-1.8b-stream-revise-q4_k_m.gguf',
    'plamo-3-translate-0.8b-q4_k_m.gguf',
    'plamo-3-translate-2b-q4_k_m.gguf',
    'translategemma-4b-it-q4_k_m.gguf',
    'index-translate-2b-q4_k_m.gguf',
  ];

  /// 模型分发通道中的代表性文件（用于说明「应有这些角色」）
  static const List<ModelFileSpec> requiredFiles = [
    ModelFileSpec(
      fileName: 'encoder.onnx',
      label: 'ASR Encoder（识别声学模型）',
      kind: ModelKind.asr,
    ),
    ModelFileSpec(
      fileName: 'decoder.onnx',
      label: 'ASR Decoder（识别预测网络）',
      kind: ModelKind.asr,
    ),
    ModelFileSpec(
      fileName: 'joiner.onnx',
      label: 'ASR Joiner（识别合并网络）',
      kind: ModelKind.asr,
    ),
    ModelFileSpec(
      fileName: 'tokens.txt',
      label: 'ASR 词表',
      kind: ModelKind.asr,
    ),
    ModelFileSpec(
      fileName: sileroVadFileName,
      label: 'VAD 模型（Silero / Ten 任一，可选，缺失则用能量检测）',
      kind: ModelKind.vad,
    ),
    ModelFileSpec(
      fileName: 'hy-mt3-1.8b-stream-revise-q4_k_m.gguf',
      label: 'Hy-MT3 流式翻译模型',
      kind: ModelKind.mt,
    ),
  ];

  // ---------------------------------------------------------------------------
  // 目录解析
  // ---------------------------------------------------------------------------

  /// 从 SharedPreferences 恢复自定义目录（幂等，可重复调用）
  Future<void> loadPreferences() async {
    if (_prefsLoaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(prefsCustomPathKey);
      if (saved != null && saved.trim().isNotEmpty) {
        _customPath = saved;
      }
      _prefsLoaded = true;
    } catch (_) {
      // 测试环境 / 插件不可用：保持默认目录，不抛异常
    }
  }

  /// 设置自定义模型目录
  ///
  /// [path] 为 null 或空字符串时恢复默认私有目录。
  /// 只做持久化，不校验目录是否存在（目录可能之后才创建）。
  Future<void> setCustomDirectory(String? path) async {
    final normalized =
        (path == null || path.trim().isEmpty) ? null : path.trim();
    _customPath = normalized;
    _prefsLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (normalized == null) {
        await prefs.remove(prefsCustomPathKey);
      } else {
        await prefs.setString(prefsCustomPathKey, normalized);
      }
    } catch (_) {
      // 持久化失败不影响本次运行期的设置
    }
  }

  /// 解析运行时模型目录（不创建）
  Future<Directory> resolveDirectory() async {
    await loadPreferences();
    final custom = _customPath;
    if (custom != null) {
      return Directory(custom);
    }
    final base = await getApplicationSupportDirectory();
    return Directory('${base.path}${Platform.pathSeparator}$directoryName');
  }

  /// 确保模型目录存在（自定义路径会一并创建）
  Future<Directory> ensureDirectory() async {
    final dir = await resolveDirectory();
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  // ---------------------------------------------------------------------------
  // 检测
  // ---------------------------------------------------------------------------

  /// 检测模型文件是否齐全
  ///
  /// 只认「存在且非空」的文件，空文件视为缺失（避免下载中断留下空壳）。
  Future<ModelStatus> inspect() async {
    final Directory dir;
    try {
      dir = await resolveDirectory();
    } catch (e) {
      // 测试环境 / 平台通道不可用时走这里，由 UI 展示「无法检测」
      return ModelStatus(
        directoryPath: '',
        presentFiles: const [],
        error: e.toString(),
        isCustomPath: _customPath != null,
      );
    }

    final present = <String>[];
    try {
      if (await dir.exists()) {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          final name = entity.uri.pathSegments.last;
          if (name.startsWith('.')) continue;
          final lower = name.toLowerCase();
          // v0.40.2：引擎清单里的权重不一定以 encoder/decoder/joiner/model
          // 开头，例如日语 ReazonSpeech 的 ja-encoder-int8.onnx /
          // ja-decoder.onnx / ja-joiner.onnx。旧过滤规则会把它们直接丢掉，
          // 导致「明明下完了却判定未下载、引擎选不了」。
          // 模型目录里的 .onnx 与 tokens-*.txt 一律视为模型文件。
          final relevant = isAsrFileName(name) ||
              isMtFileName(name) ||
              lower == sileroVadFileName ||
              lower == tenVadFileName ||
              lower.endsWith('.onnx') ||
              (lower.startsWith('tokens-') && lower.endsWith('.txt'));
          if (!relevant) continue;
          try {
            final length = await entity.length();
            if (length > 0) present.add(name);
          } on FileSystemException {
            // 单个文件读取失败不影响整体检测
          }
        }
      }
    } on FileSystemException catch (e) {
      return ModelStatus(
        directoryPath: dir.path,
        presentFiles: present,
        error: e.toString(),
        isCustomPath: _customPath != null,
      );
    }

    present.sort();
    return ModelStatus(
      directoryPath: dir.path,
      presentFiles: present,
      isCustomPath: _customPath != null,
    );
  }

  /// 列出模型目录里已下载的权重文件（含大小），供「移除模型」页使用
  Future<List<DownloadedModelFile>> listModelFiles() async {
    final Directory dir;
    try {
      dir = await resolveDirectory();
    } catch (_) {
      return const [];
    }
    final out = <DownloadedModelFile>[];
    try {
      if (await dir.exists()) {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          final name = entity.uri.pathSegments.last;
          if (name.startsWith('.')) continue;
          try {
            final length = await entity.length();
            if (length > 0) {
              out.add(DownloadedModelFile(fileName: name, sizeBytes: length));
            }
          } on FileSystemException {
            // 单个文件读取失败不影响列表
          }
        }
      }
    } on FileSystemException {
      // 目录列举失败：返回已收集到的部分
    }
    out.sort((a, b) => a.fileName.compareTo(b.fileName));
    return out;
  }

  /// 按文件名删除模型目录里的若干文件，返回实际删除的数量
  ///
  /// 只接受纯文件名（拒绝路径分隔符与 `..`），避免误删目录外的文件。
  Future<int> deleteModelFiles(Iterable<String> names) async {
    final Directory dir;
    try {
      dir = await resolveDirectory();
    } catch (_) {
      return 0;
    }
    var removed = 0;
    for (final name in names) {
      if (name.isEmpty ||
          name.contains('/') ||
          name.contains('\\') ||
          name.contains('..')) {
        continue;
      }
      try {
        final file = File('${dir.path}${Platform.pathSeparator}$name');
        if (await file.exists()) {
          await file.delete();
          removed++;
        }
      } catch (_) {
        // 单个文件删除失败不影响其它文件
      }
    }
    return removed;
  }

  /// 按**精确文件名**解析绝对路径（v0.20.0）
  ///
  /// 多引擎并存后，`resolveFileForRole('tokens')` 这种按角色找第一个的做法
  /// 会拿错词表：目录里同时有 `tokens-zh-en.txt` 和 `tokens-sensevoice.txt`
  /// 时，只能靠文件名精确指定。找不到返回 null。
  Future<String?> resolveFileNamed(String fileName) async {
    final status = await inspect();
    if (status.hasError) return null;
    if (!status.presentFiles.contains(fileName)) return null;
    return '${status.directoryPath}${Platform.pathSeparator}$fileName';
  }

  /// 在模型目录中按角色查找文件并返回绝对路径
  ///
  /// 供推理引擎拼装模型参数；找不到返回 null，由引擎决定降级。
  Future<String?> resolveFileForRole(String role) async {
    final status = await inspect();
    if (status.hasError) return null;
    final name = status.fileForRole(role);
    if (name == null) return null;
    return '${status.directoryPath}${Platform.pathSeparator}$name';
  }

  /// 按**精确文件名**解析一组权重，返回到绝对路径的映射（v0.37.0）
  ///
  /// 流式识别现在一次性下载「全部语种」权重，目录里会同时存在
  /// `encoder-zh-en-int8.onnx` / `encoder-zh-int8.onnx` / `encoder-multi-int8.onnx`
  /// 等多套文件。此时 [resolveFileForRole] 的「按角色取第一个」会拿错文件
  /// （可能把中文权重配给日语解码器，加载直接失败），必须按语种精确指定。
  ///
  /// 返回 null 表示清单里有文件不在目录中（调用方自行降级）。
  Future<Map<String, String>?> resolveFileMap(
    Iterable<String> fileNames,
  ) async {
    final status = await inspect();
    if (status.hasError) return null;
    final map = <String, String>{};
    for (final name in fileNames) {
      if (!status.presentFiles.contains(name)) return null;
      map[name] =
          '${status.directoryPath}${Platform.pathSeparator}$name';
    }
    return map;
  }

  /// 查找 Silero VAD 模型绝对路径（缺失返回 null）
  Future<String?> resolveSileroVadModelPath() async {
    final status = await inspect();
    if (status.hasError || !status.hasSileroVad) return null;
    return '${status.directoryPath}${Platform.pathSeparator}$sileroVadFileName';
  }

  /// 查找 Ten VAD 模型绝对路径（缺失返回 null）
  Future<String?> resolveTenVadModelPath() async {
    final status = await inspect();
    if (status.hasError || !status.hasTenVad) return null;
    return '${status.directoryPath}${Platform.pathSeparator}$tenVadFileName';
  }

  /// 查找 VAD 模型绝对路径（兼容旧调用方）
  ///
  /// 优先 Silero，没有再看 Ten。**新代码应当分别解析两个后端**
  /// （[resolveSileroVadModelPath] / [resolveTenVadModelPath]），把两条路径
  /// 都交给 `VadConfig`，由 worker 按用户选择决定用哪个、以及降级链怎么走。
  /// 只取一条会让「用户选了 Ten 但只装了 Silero」这种组合失去降级能力。
  Future<String?> resolveVadModelPath() async {
    final silero = await resolveSileroVadModelPath();
    if (silero != null) return silero;
    return resolveTenVadModelPath();
  }

  /// 查找 MT 权重绝对路径
  ///
  /// ## 必须按「用户选定的变体」解析，不能取第一个 .gguf
  ///
  /// 旧实现遍历目录、返回**第一个** `.gguf`。这在目录里只有一个权重时
  /// 看起来正常，但同时存在两个 StreamRevise 权重
  /// （Hy-MT2 / Hy-MT3，很多用户会都下载来对比）时就会出错：
  ///
  /// - 用户界面选的是 Hy-MT3（`promptStyle = hyMt3Stream`，中文标记）；
  /// - 实际加载的却是按文件名排序在前的 `hy-mt2-...gguf`；
  /// - 于是用 Hy-MT3 的中文模板去喂 Hy-MT2 权重。
  ///
  /// 症状正是历史 BUG「译文是原文 / 乱码 / 无限重复」——
  /// 两个模型的模板互不兼容，混用不会报错，只会输出垃圾。
  ///
  /// ## 为什么用「期望文件名」而不是枚举
  ///
  /// `model_catalog.dart` 已经 import 了本文件；这里反向 import 会造成
  /// 循环依赖。所以由调用方（`LlamaMTEngine`，它本来就 import 了
  /// `ModelCatalog`）把 `ModelCatalog.mtFileFor(variant).fileName` 传进来。
  /// 这样「哪个变体对应哪个文件」仍然只有 `ModelCatalog` 一个事实来源。
  Future<String?> resolveMtModelPath({
    String? expectedFileName,
  }) async {
    final status = await inspect();
    if (status.hasError) return null;
    final dir = status.directoryPath;

    // 1) 优先精确匹配调用方期望的文件名
    if (expectedFileName != null &&
        status.presentFiles.contains(expectedFileName)) {
      return '$dir${Platform.pathSeparator}$expectedFileName';
    }

    // 2) 该变体不在：如果目录里还有别的 gguf，仍然返回它，
    //    否则整个引擎直接不可用。上层会据实际文件名做一致性告警。
    for (final name in status.presentFiles) {
      if (isMtFileName(name)) {
        return '$dir${Platform.pathSeparator}$name';
      }
    }
    return null;
  }

  /// 判断目录里是否存在指定文件名的 MT 权重
  ///
  /// 供上层决定要不要提示「当前选择的模型尚未下载」。
  Future<bool> hasMtFile(String fileName) async {
    final status = await inspect();
    if (status.hasError) return false;
    return status.presentFiles.contains(fileName);
  }
}