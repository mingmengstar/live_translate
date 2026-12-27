/// 语言与引擎选择的持久化
///
/// ## 为什么需要单独一个 Store
///
/// `OverlaySettingsStore` 只管悬浮窗的显示（字号/透明度/位置），
/// 而「源语言 / 目标语言 / 识别语种 / 翻译模型」是**业务语义**设置，
/// 生命周期和用途都不一样：
///
/// - 悬浮窗设置：窗口重建时要回读（`requestSync`），读得极频繁；
/// - 语言设置：只在 App 冷启动时读一次，之后由用户操作驱动。
///
/// 硬塞进同一个类会让两边的 `load()` 互相牵连 —— 比如悬浮窗那边
/// 失败重试时会把语言设置也一起重置。
///
/// ## 默认值策略
///
/// 首次启动（没有任何持久化）时的默认值必须**可用**：
/// - `en -> zh`：英语听中文，是「实时字幕」最常见的用法；
/// - 识别语种 = `zhEn`：中英双语模型覆盖面最广，且体积适中。
///
/// 不能默认成 `ja`：本项目没有任何日语专用识别模型，
/// 默认成日语会让新用户第一次打开就看到「模型缺失」。
library live_translate.core.service.app_settings;

import 'dart:async' show unawaited;

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:live_translate/core/audio/vad/vad_types.dart';
import 'package:live_translate/core/engine/mt_acceleration_backend.dart';
import 'package:live_translate/core/theme/app_theme.dart'
    show AppThemeMode, MonetPalette;
import 'package:live_translate/core/i18n/language_registry.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/model/model_mirror.dart';
import 'package:live_translate/core/persistence/sync_snapshot.dart';

/// 语言与引擎选择的持久化（单例，带内存缓存）
class AppSettingsStore {
  AppSettingsStore._();

  static final AppSettingsStore instance = AppSettingsStore._();

  // ---- 持久化键 ----
  //
  // 统一加 `app.` 前缀，避免和 overlay.* / models.* 混在一起看不出归属。
  static const String _kAsrLanguage = 'app.asr_language';
  static const String _kMtSourceLang = 'app.mt_source_lang';
  static const String _kMtTargetLang = 'app.mt_target_lang';
  static const String _kAsrVariant = 'app.asr_variant';
  static const String _kMtVariant = 'app.mt_variant';
  static const String _kWithVad = 'app.with_vad';
  static const String _kVadBackend = 'app.vad_backend';
  static const String _kMtAcceleration = 'app.mt_acceleration';

  /// 选中的 ASR **引擎** id（v0.20.0）
  ///
  /// 与 [_kAsrVariant]（下载哪套流式语种权重）是两件事：
  /// 一个是「用哪个引擎」，一个是「那套引擎用哪份权重」。
  static const String _kAsrEngine = 'app.asr_engine';

  /// 模型下载源策略（v0.21.0）
  ///
  /// 真机事实：部分网络把 `huggingface.co` 的 DNS 掐掉，
  /// 用户必须能切到镜像源才能把模型下下来。
  static const String _kDownloadMirror = 'app.download_mirror';

  /// 定稿二遍校正开关（v0.28.7）
  ///
  /// 开 = 定稿时用离线模型（SenseVoice）重跑这一句，用更准的结果覆盖
  /// 流式原文。需要用户已下载 SenseVoice 权重；没下就自动降级不生效。
  static const String _kSecondPass = 'app.second_pass';

  /// ASR 计算后端走 NPU（NNAPI）开关（v0.28.9）
  ///
  /// 开 = 把 sherpa-onnx 的 `provider` 从 `cpu` 换成 `nnapi`，
  /// 流式 zipformer 与离线 SenseVoice 都会尝试走 NNAPI。
  /// 真机若不支持（API < 27 / 算子不兼容），sherpa 会打印
  /// 「Fallback to cpu!」，引擎侧也会在初始化失败时**自动回退 CPU**，
  /// 不会让用户失去识别能力。
  static const String _kAsrNpu = 'app.asr_npu';

  /// 界面主题模式（v0.33.0）
  ///
  /// 取值 `AppThemeMode.name`：`system` / `light` / `dark`。
  static const String _kThemeMode = 'app.theme_mode';

  /// 莫奈配色预设（v0.33.0）
  ///
  /// 取值 `MonetPalette.name`。未知值一律退回默认。
  static const String _kThemePalette = 'app.theme_palette';

  /// JSON 快照文件名（存 `ApplicationSupportDirectory` 下）
  static const String kFileName = 'app_settings.json';

  /// 同步 JSON 快照（抗「点完开关立刻划掉 App」）
  ///
  /// 与 `shared_preferences` 的区别见 [SyncSnapshot] 的文档：
  /// `prefs.setXxx()` 的 Future 只代表「进内存」，不代表「进磁盘」。
  final SyncSnapshot _snapshot = SyncSnapshot(kFileName);

  // ---- 默认值 ----
  static const String defaultAsrLanguage = 'en';
  static const String defaultMtSourceLang = 'en';
  static const String defaultMtTargetLang = 'zh';
  static const AsrModelVariant defaultAsrVariant = AsrModelVariant.zhEn;
  static const MtModelVariant defaultMtVariant =
      MtModelVariant.hyMt3StreamRevise;
  static const bool defaultWithVad = true;

  /// 默认 VAD 后端：Silero
  ///
  /// 不默认 Ten：Ten 对轻声音节更敏感，但对含背景音乐的素材（看视频、听播客）
  /// 更容易误触发，「边看视频边看字幕」是本项目的主场景，所以默认用更稳的。
  static const VadBackend defaultVadBackend = VadBackend.silero;

  /// 默认走 Hexagon NPU（v0.32.0 起）
  ///
  /// 用户已拍板：ASR 固定 CPU、NPU 算力留给翻译模型。NPU 加载失败
  /// （无 HTP 设备 / FastRPC 不可用 / 会话创建失败）时 loadMtCompute
  /// 会自动回退 CPU 并给出原因，不会让用户失去翻译能力。
  static const MtAccelerationBackend defaultMtAcceleration =
      MtAccelerationBackend.hexagonNpu;

  /// 默认 ASR 引擎：流式 zipformer（延迟最低，现网已验证）
  ///
  /// 不默认 SenseVoice / Whisper：离线家族首字延迟明显更高，
  /// 拿它当默认会让所有老用户升级后突然变慢。
  static const String defaultAsrEngine = ModelCatalog.streamingEngineId;

  /// 默认下载源策略：先官方、失败自动换镜像
  ///
  /// 不默认「优先镜像」：官方能通时走官方更快更可信；
  /// 但 auto 在官方 DNS 抽风时会自动兜底，不用用户手动救。
  static const DownloadMirrorMode defaultDownloadMirror =
      DownloadMirrorMode.auto;

  /// 默认关闭二遍校正
  ///
  /// 不开的原因：它要多加载一个 229MB 的离线模型、多占一份内存与 CPU，
  /// 且只在用户已下载 SenseVoice 时才有意义。默认开会让没下模型的人
  /// 白等一次加载失败。
  static const bool defaultSecondPass = false;

  /// 默认 ASR 计算后端走 CPU
  ///
  /// 不默认开 NNAPI：不同厂商 NPU 对 zipformer 算子的支持参差，
  /// 有的机型会「加载成功但推理变慢」或直接回落 CPU。
  /// 默认 CPU 保住已验证的路径，由用户显式开启再试 NPU。
  static const bool defaultAsrNpu = false;

  /// 默认主题模式：跟随系统
  static const AppThemeMode defaultThemeMode = AppThemeMode.system;

  /// 默认莫奈配色：Material 3 基线蓝紫
  static const MonetPalette defaultThemePalette = MonetPalette.defaultBlue;

  // ---- 内存缓存 ----
  String _asrLanguage = defaultAsrLanguage;
  String _mtSourceLang = defaultMtSourceLang;
  String _mtTargetLang = defaultMtTargetLang;
  AsrModelVariant _asrVariant = defaultAsrVariant;
  MtModelVariant _mtVariant = defaultMtVariant;
  bool _withVad = defaultWithVad;
  VadBackend _vadBackend = defaultVadBackend;
  MtAccelerationBackend _mtAcceleration = defaultMtAcceleration;
  String _asrEngine = defaultAsrEngine;
  DownloadMirrorMode _downloadMirror = defaultDownloadMirror;
  bool _secondPass = defaultSecondPass;
  bool _asrNpu = defaultAsrNpu;
  AppThemeMode _themeMode = defaultThemeMode;
  MonetPalette _themePalette = defaultThemePalette;
  bool _loaded = false;

  String get asrLanguage => _asrLanguage;
  String get mtSourceLang => _mtSourceLang;
  String get mtTargetLang => _mtTargetLang;
  AsrModelVariant get asrVariant => _asrVariant;
  MtModelVariant get mtVariant => _mtVariant;
  bool get withVad => _withVad;

  /// 用户选定的 VAD 后端（只可能是 [kVadSelectableBackends] 里的值）
  VadBackend get vadBackend => _vadBackend;

  /// Requested local MT compute backend.
  MtAccelerationBackend get mtAcceleration => _mtAcceleration;

  /// 选中的 ASR 引擎 id（默认流式 zipformer）
  String get asrEngine => _asrEngine;

  /// 模型下载源策略（默认「先官方，失败自动换镜像」）
  DownloadMirrorMode get downloadMirror => _downloadMirror;

  /// 定稿二遍校正开关（v0.28.7）
  bool get secondPass => _secondPass;

  /// ASR 是否尝试走 NPU（NNAPI）执行后端（v0.28.9）
  bool get asrNpu => _asrNpu;

  /// 界面主题模式（v0.33.0：跟随系统 / 浅色 / 深色）
  AppThemeMode get themeMode => _themeMode;

  /// 莫奈配色预设（v0.33.0）
  MonetPalette get themePalette => _themePalette;

  /// 是否已从持久化恢复
  bool get isLoaded => _loaded;

  /// 从持久化恢复（幂等）
  ///
  /// 读取失败（测试环境 / 插件不可用）时静默保留默认值，
  /// 与 `OverlaySettingsStore.load` 保持一致。
  Future<void> load() async {
    if (_loaded) return;
    // 目录还没解析过（比如测试直接调 load / 冷启动首读）就先补上，
    // 否则 JSON 快照这条路会被静默跳过，等于白改。
    await prepare();
    // ---- 1) 优先读 JSON 快照 ----
    //
    // 它是同步落盘的权威副本，能扛住「点完下拉框立刻划掉 App」。
    final snapshotMap = _snapshot.read();
    if (snapshotMap != null) {
      restoreFromSnapshot(snapshotMap);
      _loaded = true;
      debugPrint('[AppSettingsStore] loaded from json snapshot');
      return;
    }
    // ---- 2) 退回 SharedPreferences（老用户 / 首次写之前）----
    try {
      final prefs = await SharedPreferences.getInstance();
      // 语言代码必须过一遍 [LanguageRegistry]：
      //
      // DropdownButton 的 `value` 必须能在 `items` 里找到，否则会直接抛
      // 断言（debug）或渲染异常（release）。持久化里完全可能残留一个
      // 「上一个版本的代码认识、这一版已经删掉」的语种代码，
      // 那种情况必须静默退回默认值，不能白屏。
      _asrLanguage = _knownOrDefault(
        prefs.getString(_kAsrLanguage),
        defaultAsrLanguage,
      );
      _mtSourceLang = _knownOrDefault(
        prefs.getString(_kMtSourceLang),
        defaultMtSourceLang,
      );
      _mtTargetLang = _knownOrDefault(
        prefs.getString(_kMtTargetLang),
        defaultMtTargetLang,
      );
      // 源语言 == 目标语言是非法状态：界面上的两个下拉框互斥（各自剔除
      // 对方的当前值），一旦相等，两边的 `value` 都不在 `items` 里，
      // DropdownButton 会直接抛断言。
      //
      // v0.7.0 之前的下拉框只有 4 项且不互斥，用户完全可能存下 `en→en`。
      // 升级后必须能自动纠正，不能让老用户一打开就崩。
      if (_mtSourceLang == _mtTargetLang) {
        _mtTargetLang = _mtSourceLang == defaultMtTargetLang
            ? defaultMtSourceLang
            : defaultMtTargetLang;
      }
      _asrVariant = _asrVariantFromWire(prefs.getString(_kAsrVariant));
      _mtVariant = _mtVariantFromWire(prefs.getString(_kMtVariant));
      _withVad = prefs.getBool(_kWithVad) ?? defaultWithVad;
      _vadBackend = _vadBackendFromWire(prefs.getString(_kVadBackend));
      _mtAcceleration = _mtAccelerationFromWire(
        prefs.getString(_kMtAcceleration),
      );
      _asrEngine = _asrEngineFromWire(prefs.getString(_kAsrEngine));
      _downloadMirror = _downloadMirrorFromWire(
        prefs.getString(_kDownloadMirror),
      );
      _secondPass = prefs.getBool(_kSecondPass) ?? defaultSecondPass;
      _themeMode = _themeModeFromWire(prefs.getString(_kThemeMode));
      _themePalette = _themePaletteFromWire(prefs.getString(_kThemePalette));
      _loaded = true;
    } catch (_) {
      // 保持默认值，但**不**置 _loaded，下次还能再试一次
    }
  }

  /// 保存语言对
  ///
  /// 先更新内存再落盘：即使用户立刻关掉 App，本次运行的界面也已经对了。
  Future<void> saveLanguages({
    String? asrLanguage,
    String? mtSourceLang,
    String? mtTargetLang,
  }) async {
    // 写入同样要过白名单：调用方传进来的可能是任意字符串
    // （比如从下拉框以外的入口，或未来某个「自定义语言」功能）。
    // 存进一个未知代码，下次启动下拉框就会崩。
    if (asrLanguage != null && asrLanguage.trim().isNotEmpty) {
      _asrLanguage = _knownOrDefault(asrLanguage, _asrLanguage);
    }
    if (mtSourceLang != null && mtSourceLang.trim().isNotEmpty) {
      _mtSourceLang = _knownOrDefault(mtSourceLang, _mtSourceLang);
    }
    if (mtTargetLang != null && mtTargetLang.trim().isNotEmpty) {
      _mtTargetLang = _knownOrDefault(mtTargetLang, _mtTargetLang);
    }
    _loaded = true;
    // v0.16.5：与 OverlaySettingsStore 统一顺序 —— **先 prefs，后快照**，
    // 且快照不 await。理由见 overlay_settings.dart 的 save()：
    // 快照目录解析可能长期 pending，绝不能挡在 prefs 写入前面。
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kAsrLanguage, _asrLanguage);
      await prefs.setString(_kMtSourceLang, _mtSourceLang);
      await prefs.setString(_kMtTargetLang, _mtTargetLang);
    } catch (_) {
      // 落盘失败只影响下次启动，本次运行不受影响
    }
    unawaited(_writeSnapshot());
  }

  /// 写快照（fire-and-forget；失败只是丢掉「加分项」）
  ///
  /// `prepare()` 内部有失败预算（连续 3 次失败即彻底放弃），
  /// 所以这里最多付有限次代价，绝不会无限重试。
  Future<void> _writeSnapshot() async {
    if (_snapshot.write(toMap())) return;
    await _snapshot.prepare();
    _snapshot.write(toMap());
  }

  /// 保存「下载哪种识别模型 / 翻译模型 / 要不要 VAD / 用哪个 VAD 后端」
  Future<void> saveModelChoice({
    AsrModelVariant? asrVariant,
    MtModelVariant? mtVariant,
    bool? withVad,
    VadBackend? vadBackend,
    MtAccelerationBackend? mtAcceleration,
    String? asrEngine,
  }) async {
    if (asrVariant != null) _asrVariant = asrVariant;
    if (mtVariant != null) _mtVariant = mtVariant;
    if (withVad != null) _withVad = withVad;
    // 写入也要过白名单：能量 VAD 不是「用户能选的方案」，不应被持久化成选择值
    if (vadBackend != null && kVadSelectableBackends.contains(vadBackend)) {
      _vadBackend = vadBackend;
    }
    if (mtAcceleration != null) _mtAcceleration = mtAcceleration;
    // 引擎 id 同样过白名单：写进一个不存在的 id，下次启动就会「切不过去」
    if (asrEngine != null && _isKnownAsrEngine(asrEngine)) {
      _asrEngine = asrEngine;
    }
    _loaded = true;
    // 同上：先同步落盘，再走 prefs 兼容写。
    //
    // v0.16.4：**先 prefs 后快照**。旧实现把 `await prepare()` 放在 prefs 之前，
    // 而 prepare 里的 path_provider 调用在插件未就绪时会长期 pending 而不是
    // 抛异常，于是下面的 prefs 写入永远执行不到 —— 这正是真机上
    // FlutterSharedPreferences.xml 时间戳长期不更新的原因。
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kAsrVariant, _asrVariant.name);
      await prefs.setString(_kMtVariant, _mtVariant.name);
      await prefs.setBool(_kWithVad, _withVad);
      await prefs.setString(_kVadBackend, _vadBackend.name);
      await prefs.setString(_kMtAcceleration, _mtAcceleration.name);
      await prefs.setString(_kAsrEngine, _asrEngine);
    } catch (_) {
      // 同上
    }
    if (!_snapshot.write(toMap())) {
      // 目录晚到：补一次 prepare 再写。prepare 内部已带超时与失败预算，
      // 不会挂死，也不会无限重试。
      await prepare();
      _snapshot.write(toMap());
    }
  }

  /// 保存模型下载源策略（v0.21.0）
  ///
  /// 强制用镜像的网络（校园网 / 运营商 DNS 拒解析 huggingface.co）必须
  /// 能把「优先镜像」记住，否则每次下载都要重新切一次。
  Future<void> saveDownloadMirror(DownloadMirrorMode mode) async {
    _downloadMirror = mode;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kDownloadMirror, mode.name);
    } catch (_) {
      // 同 saveModelChoice：落盘失败只影响下次启动
    }
    if (!_snapshot.write(toMap())) {
      await prepare();
      _snapshot.write(toMap());
    }
  }

  /// 保存定稿二遍校正开关（v0.28.7）
  Future<void> saveSecondPass(bool enabled) async {
    _secondPass = enabled;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kSecondPass, enabled);
    } catch (_) {
      // 同 saveModelChoice：落盘失败只影响下次启动
    }
    if (!_snapshot.write(toMap())) {
      await prepare();
      _snapshot.write(toMap());
    }
  }

  /// 保存 ASR 计算后端（CPU / NNAPI）开关（v0.28.9）
  Future<void> saveAsrNpu(bool enabled) async {
    _asrNpu = enabled;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kAsrNpu, enabled);
    } catch (_) {
      // 同上：落盘失败只影响下次启动
    }
    if (!_snapshot.write(toMap())) {
      await prepare();
      _snapshot.write(toMap());
    }
  }

  /// 保存界面主题模式（v0.33.0）
  Future<void> saveThemeMode(AppThemeMode mode) async {
    _themeMode = mode;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kThemeMode, mode.name);
    } catch (_) {
      // 同上：落盘失败只影响下次启动
    }
    if (!_snapshot.write(toMap())) {
      await prepare();
      _snapshot.write(toMap());
    }
  }

  /// 保存莫奈配色预设（v0.33.0）
  Future<void> saveThemePalette(MonetPalette palette) async {
    _themePalette = palette;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kThemePalette, palette.name);
    } catch (_) {
      // 同上：落盘失败只影响下次启动
    }
    if (!_snapshot.write(toMap())) {
      await prepare();
      _snapshot.write(toMap());
    }
  }

  /// 序列化为 JSON 快照
  ///
  /// 字段名沿用 prefs 的短名（不带 `app.` 前缀）：快照文件自己就属于这个 Store，
  /// 加前缀只是噪音。枚举一律写 `name`，与 prefs 里的 wire 值完全一致。
  Map<String, Object?> toMap() => {
    'asrLanguage': _asrLanguage,
    'mtSourceLang': _mtSourceLang,
    'mtTargetLang': _mtTargetLang,
    'asrVariant': _asrVariant.name,
    'mtVariant': _mtVariant.name,
    'withVad': _withVad,
    'vadBackend': _vadBackend.name,
    'mtAcceleration': _mtAcceleration.name,
    'asrEngine': _asrEngine,
    'downloadMirror': _downloadMirror.name,
    'secondPass': _secondPass,
    'asrNpu': _asrNpu,
    'themeMode': _themeMode.name,
    'themePalette': _themePalette.name,
  };

  /// 从快照恢复
  ///
  /// 校验规则必须和 prefs 分支**逐条一致**：快照是同步落盘的权威副本，
  /// 但同样可能残留旧版本写下的语种 / 枚举名，读坏了不能让下拉框崩。
  ///
  /// 公开是为了让测试能直接验证容错分支（不依赖真实文件系统）。
  void restoreFromSnapshot(Map<Object?, Object?> map) {
    Object? raw(String key) => map[key];

    String? asString(Object? v) => v is String ? v : null;

    _asrLanguage = _knownOrDefault(
      asString(raw('asrLanguage')),
      defaultAsrLanguage,
    );
    _mtSourceLang = _knownOrDefault(
      asString(raw('mtSourceLang')),
      defaultMtSourceLang,
    );
    _mtTargetLang = _knownOrDefault(
      asString(raw('mtTargetLang')),
      defaultMtTargetLang,
    );
    // 与 prefs 分支同样的自愈：源==目标会让两个下拉框同时抛断言。
    if (_mtSourceLang == _mtTargetLang) {
      _mtTargetLang = _mtSourceLang == defaultMtTargetLang
          ? defaultMtSourceLang
          : defaultMtTargetLang;
    }
    _asrVariant = _asrVariantFromWire(asString(raw('asrVariant')));
    _mtVariant = _mtVariantFromWire(asString(raw('mtVariant')));
    final rawVad = raw('withVad');
    _withVad = rawVad is bool ? rawVad : defaultWithVad;
    _vadBackend = _vadBackendFromWire(asString(raw('vadBackend')));
    _mtAcceleration = _mtAccelerationFromWire(asString(raw('mtAcceleration')));
    _asrEngine = _asrEngineFromWire(asString(raw('asrEngine')));
    _downloadMirror = _downloadMirrorFromWire(asString(raw('downloadMirror')));
    final rawSecondPass = raw('secondPass');
    _secondPass = rawSecondPass is bool ? rawSecondPass : defaultSecondPass;
    final rawAsrNpu = raw('asrNpu');
    _asrNpu = rawAsrNpu is bool ? rawAsrNpu : defaultAsrNpu;
    _themeMode = _themeModeFromWire(asString(raw('themeMode')));
    _themePalette = _themePaletteFromWire(asString(raw('themePalette')));
  }

  /// 启动时调用一次，解析快照目录
  ///
  /// 失败不抛异常：没有目录就退化成「只用 SharedPreferences」，
  /// 与旧行为一致，不会因为存不了 JSON 就启动不了 App。
  Future<void> prepare() => _snapshot.prepare();

  /// 直接拿快照对象（测试用）
  ///
  /// 只为了让测试能 `debugReset()` 那份目录缓存：widget 测试里
  /// `getApplicationSupportDirectory()` 不可用，快照会一直处于未就绪状态，
  /// 沿用上一个测试的路径会让断言飘。生产代码不应调用。
  @visibleForTesting
  SyncSnapshot get snapshotForTesting => _snapshot;

  /// 仅用于测试：重置缓存
  void debugReset() {
    _asrLanguage = defaultAsrLanguage;
    _mtSourceLang = defaultMtSourceLang;
    _mtTargetLang = defaultMtTargetLang;
    _asrVariant = defaultAsrVariant;
    _mtVariant = defaultMtVariant;
    _withVad = defaultWithVad;
    _vadBackend = defaultVadBackend;
    _mtAcceleration = defaultMtAcceleration;
    _asrEngine = defaultAsrEngine;
    _downloadMirror = defaultDownloadMirror;
    _secondPass = defaultSecondPass;
    _asrNpu = defaultAsrNpu;
    _themeMode = defaultThemeMode;
    _themePalette = defaultThemePalette;
    _loaded = false;
    // 快照也要清掉，否则下次 load 会先从 JSON 读回旧值，
    // 「重置」等于没做（测试之间互相污染更难查）。
    _snapshot.delete();
  }

  // ---- 解析辅助 ----

  /// 语言代码校验：空值 / 未知值一律退回 [fallback]
  ///
  /// 与 [_nonEmpty] 的区别只在于「多一道 LanguageRegistry 白名单」。
  /// 不能只判非空 —— 一个已经不在清单里的代码会让下拉框直接崩。
  static String _knownOrDefault(String? raw, String fallback) {
    final value = raw?.trim();
    if (value == null || value.isEmpty) return fallback;
    return LanguageRegistry.isKnown(value) ? value : fallback;
  }

  /// 未知 / 已删除的枚举值必须退回默认，不能抛异常
  ///
  /// `Enum.byName` 在值不存在时会抛 `ArgumentError`。持久化数据是
  /// 「上一次运行的代码写的」，用户升级 App 后完全可能读到已经删掉的
  /// 枚举名 —— 那种情况下必须能用，不能白屏。
  static AsrModelVariant _asrVariantFromWire(String? wire) {
    for (final v in AsrModelVariant.values) {
      if (v.name == wire) return v;
    }
    return defaultAsrVariant;
  }

  static MtModelVariant _mtVariantFromWire(String? wire) {
    for (final v in MtModelVariant.values) {
      if (v.name == wire) return v;
    }
    return defaultMtVariant;
  }

  /// VAD 后端解析：只接受用户可选项
  ///
  /// 持久化里可能残留 `energy`（旧版本或手工改过）——
  /// 那不是一个可选方案，必须退回默认而不是原样返回，
  /// 否则 UI 下拉框会拿到一个不在 items 里的值直接抛断言。
  static VadBackend _vadBackendFromWire(String? wire) {
    for (final b in kVadSelectableBackends) {
      if (b.name == wire) return b;
    }
    return defaultVadBackend;
  }

  static MtAccelerationBackend _mtAccelerationFromWire(String? wire) {
    for (final backend in MtAccelerationBackend.values) {
      if (backend.name == wire) return backend;
    }
    return defaultMtAcceleration;
  }

  /// ASR 引擎 id 是否被本版本认识
  ///
  /// 认的是「清单里存在的引擎 id」而不是枚举名 —— 引擎清单是唯一事实来源，
  /// 在这里再维护一份白名单就会两边不同步。
  static bool _isKnownAsrEngine(String wire) {
    if (wire == ModelCatalog.streamingEngineId) return true;
    return ModelCatalog.engineSpecById(wire) != null;
  }

  /// ASR 引擎解析：未知 / 已删除的 id 一律退回默认（流式）
  ///
  /// 与其它枚举同样的道理：持久化里可能残留上一个版本写过、这一版已删掉的
  /// 引擎 id。那种情况必须能降级，不能让「切引擎」直接抛异常。
  static String _asrEngineFromWire(String? wire) {
    final value = wire?.trim();
    if (value == null || value.isEmpty) return defaultAsrEngine;
    return _isKnownAsrEngine(value) ? value : defaultAsrEngine;
  }

  /// 下载源策略解析：未知 / 空值退回默认（先官方后镜像）
  static DownloadMirrorMode _downloadMirrorFromWire(String? wire) {
    for (final mode in DownloadMirrorMode.values) {
      if (mode.name == wire) return mode;
    }
    return defaultDownloadMirror;
  }

  /// 主题模式解析：未知值退回「跟随系统」
  static AppThemeMode _themeModeFromWire(String? wire) {
    for (final mode in AppThemeMode.values) {
      if (mode.name == wire) return mode;
    }
    return defaultThemeMode;
  }

  /// 莫奈配色解析：未知值退回默认蓝紫
  static MonetPalette _themePaletteFromWire(String? wire) {
    for (final p in MonetPalette.values) {
      if (p.name == wire) return p;
    }
    return defaultThemePalette;
  }
}
