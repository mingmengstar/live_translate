/// 悬浮窗显示设置的持久化（字号 / 透明度 / 位置）
///
/// ## 为什么这些值必须由主 App 持有，而不是让 overlay 自己记
///
/// 悬浮窗的窗口是**可以被销毁重建**的，有两条真实路径：
///
/// 1. 用户点「切换位置」—— 位置是 `showOverlay()` 的 `alignment`，
///    只在创建窗口时生效（`moveOverlay()` 只改 x/y 偏移，不改 gravity），
///    所以要换位置就必须关窗重开；
/// 2. 系统低内存回收 overlay 引擎，或用户从最近任务划掉 App 后重开。
///
/// 一旦重建，`_OverlayScreenState` 是全新的，字段回到初始值。
/// 如果设置只存在 State 里，用户刚调好的字号会当场跳回 16。
///
/// 所以：**主 App 是设置的唯一持有者**，overlay 每次起来都先
/// `requestSync` 向主 App 要一份当前值。
///
/// 这条路还有个额外好处：设置能跨进程重启存活（写进 shared_preferences），
/// 用户下次开 App 还是上次的字号。
library live_translate.core.overlay.overlay_settings;

import 'dart:async' show unawaited;
import 'dart:ui' show Color;

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter_screen_overlay/flutter_screen_overlay.dart' as overlay;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:live_translate/core/persistence/sync_snapshot.dart';

/// 字幕条停靠位置（这是**产品语义**，不是插件的 alignment）
///
/// 只暴露三档而不是插件那 9 档：字幕条是宽横条，
/// 左上/右中等位置会把一半屏幕挡住，属于负体验。
enum SubtitlePosition {
  top,
  center,
  bottom;

  /// 映射到插件的 gravity
  overlay.OverlayAlignment get alignment {
    switch (this) {
      case SubtitlePosition.top:
        return overlay.OverlayAlignment.topCenter;
      case SubtitlePosition.center:
        return overlay.OverlayAlignment.center;
      case SubtitlePosition.bottom:
        return overlay.OverlayAlignment.bottomCenter;
    }
  }

  /// 给用户看的中文名
  String get label {
    switch (this) {
      case SubtitlePosition.top:
        return '顶部';
      case SubtitlePosition.center:
        return '居中';
      case SubtitlePosition.bottom:
        return '底部';
    }
  }

  /// 下一档（底部 → 顶部 → 居中 → 底部，循环）
  ///
  /// 顺序按「用户最常用的在两头」排：默认底部，点一下就跳到顶部，
  /// 再点回中间。这样 1 次点击就能从底部切到顶部，不用点两下。
  SubtitlePosition get next {
    switch (this) {
      case SubtitlePosition.bottom:
        return SubtitlePosition.top;
      case SubtitlePosition.top:
        return SubtitlePosition.center;
      case SubtitlePosition.center:
        return SubtitlePosition.bottom;
    }
  }

  String get wire => name;

  static SubtitlePosition fromWire(String? wire) {
    for (final p in SubtitlePosition.values) {
      if (p.wire == wire) return p;
    }
    return SubtitlePosition.bottom;
  }
}

/// 双语字幕的上下顺序
///
/// 悬浮窗是「原文 + 译文」两行。哪一行在上面，不同用户习惯完全不同：
/// - 学语言的人希望「先看原文，再对照译文」→ 原文在上；
/// - 只看译文的人希望「译文显眼」→ 译文在上。
///
/// 这是纯展示偏好，与识别/翻译链路无关，所以只影响渲染顺序。
enum SubtitleOrder {
  /// 原文在上，译文在下
  sourceFirst,

  /// 译文在上，原文在下（**当前默认**）
  ///
  /// v0.13.0 起默认值从 sourceFirst 改成 targetFirst。理由是真机反馈：
  /// 使用时绝大多数时间在读**译文**，译文放上面视线落点更靠上、
  /// 不用往下找；学语言需要对照原文的用户仍可在设置里切回来
  /// （悬浮窗控制栏的 ↕ 按钮 + 主界面「悬浮窗设置」的 chip，两处都保留）。
  targetFirst;

  String get label {
    switch (this) {
      case SubtitleOrder.sourceFirst:
        return '原文在上';
      case SubtitleOrder.targetFirst:
        return '译文在上';
    }
  }

  String get wire => name;

  /// 从持久化 / 消息载荷解析
  ///
  /// 未知值退回 [SubtitleOrder.targetFirst]（与 [OverlaySettings] 的
  /// 默认值保持一致）。两处默认值必须同步，否则「字段缺失时用默认值」
  /// 和「构造函数默认值」会指向不同顺序，窗口重建后顺序会莫名跳一次。
  static SubtitleOrder fromWire(String? wire) {
    for (final o in SubtitleOrder.values) {
      if (o.wire == wire) return o;
    }
    return SubtitleOrder.targetFirst;
  }
}

/// 字幕条背景预设色（**背景与前景成对**，避免白底白字）
///
/// ## 为什么用固定预设而不是取色器
///
/// 1. 悬浮窗只有 34dp 高的控制栏，放不下取色器；
/// 2. 真正需要的是「在白底 App 上要深色、在深色视频上要亮色」这种
///    粗粒度切换，8 个预设已经够覆盖；
/// 3. 固定枚举能保证 `wire` 稳定 —— 主 App 与 overlay 是两个独立引擎，
///    颜色若按 `0xAARRGGBB` 裸整数传，两边解析格式不一致时
///    **不会报错**，只会画出一个看不懂的颜色（本项目最怕的失败模式）。
///
/// 每个预设都自带配套前景色，所以「纯白背景 + 黑字」这种组合是内建保证的，
/// 不需要调用方自己判断亮度。
enum SubtitleBgColor {
  /// 午夜黑（默认）：最不干扰的形态
  midnight('午夜黑', 0xFF101418, 0xFFF2F6FA),

  /// 石板灰
  slate('石板灰', 0xFF2A2F36, 0xFFFFFFFF),

  /// 纯白：最显眼，主要用于「先确认窗口到底出没出来」
  snow('纯白', 0xFFF7FAFC, 0xFF101418),

  /// 青色：深色内容上极度可见
  cyan('青色', 0xFF00D9E8, 0xFF00202A),

  /// 琥珀：暖色高对比
  amber('琥珀', 0xFFFFC400, 0xFF201800),

  /// 深蓝
  navy('深蓝', 0xFF1B3B8F, 0xFFF2F6FA),

  /// 深绿
  forest('深绿', 0xFF0B5D3B, 0xFFF2F6FA),

  /// 品红
  magenta('品红', 0xFFB0136B, 0xFFF7FAFC);

  const SubtitleBgColor(this.label, this._bgArgb, this._fgArgb);

  /// 给用户看的中文名
  final String label;

  final int _bgArgb;
  final int _fgArgb;

  /// 背景色
  Color get background => Color(_bgArgb);

  /// 配套前景色（文字 / 图标 / 边框基准）
  Color get foreground => Color(_fgArgb);

  String get wire => name;

  /// 下一档（循环）
  SubtitleBgColor get next {
    final all = SubtitleBgColor.values;
    return all[(index + 1) % all.length];
  }

  static SubtitleBgColor fromWire(String? wire) {
    for (final c in SubtitleBgColor.values) {
      if (c.wire == wire) return c;
    }
    return SubtitleBgColor.midnight;
  }
}

/// 字幕**文字**颜色的独立预设（v0.23.0）
///
/// ## 为什么背景色自带前景色还不够
///
/// 真机反馈：「看直播时背景是白色，字幕就不好看清」。
/// 原有 [SubtitleBgColor] 的 foreground 是跟着背景走的（深底配白字、
/// 白底配黑字），歌词态下没有背景板，文字直接压在视频画面上 ——
/// 这时用户需要的是**自己指定文字颜色**，而不是被背景预设绑死。
///
/// 与背景色一样用固定枚举而不是取色器：
/// 1. 悬浮窗控制栏只有 34dp，放不下取色器；
/// 2. 枚举的 `wire` 稳定，两个引擎（主 App / overlay）各跑一份代码，
///    裸 ARGB 整数一旦解析不一致就画出一个看不懂的颜色且**不报错**。
enum SubtitleTextColor {
  /// 跟随背景预设（保持旧行为，默认）
  auto('跟随背景', null),

  /// 纯白：深色视频/黑底最稳
  white('纯白', 0xFFFFFFFF),

  /// 亮黄：字幕经典色，暗背景上最抓眼
  yellow('亮黄', 0xFFFFF35C),

  /// 亮青
  cyan('亮青', 0xFF64F5FF),

  /// 亮绿
  green('亮绿', 0xFF7CFF9B),

  /// 橙色
  orange('橙色', 0xFFFFB74D),

  /// 品红
  pink('品红', 0xFFFF7AD9),

  /// 纯黑：**白底直播**场景的答案（白字在白背景上会彻底消失）
  black('纯黑', 0xFF000000);

  const SubtitleTextColor(this.label, this._argb);

  /// 给用户看的中文名
  final String label;

  final int? _argb;

  /// 是否跟随背景预设（没有独立颜色）
  bool get isAuto => _argb == null;

  /// 独立文字颜色；auto 时返回 null（调用方回退到背景预设的前景色）
  Color? get color {
    final argb = _argb;
    return argb == null ? null : Color(argb);
  }

  String get wire => name;

  /// 下一档（循环）
  SubtitleTextColor get next {
    final all = SubtitleTextColor.values;
    return all[(index + 1) % all.length];
  }

  static SubtitleTextColor fromWire(String? wire) {
    for (final c in SubtitleTextColor.values) {
      if (c.wire == wire) return c;
    }
    return SubtitleTextColor.auto;
  }
}

/// 悬浮窗显示设置
class OverlaySettings {
  const OverlaySettings({
    this.fontSize = defaultFontSize,
    this.opacity = defaultOpacity,
    this.position = SubtitlePosition.bottom,
    this.order = SubtitleOrder.targetFirst,
    this.backgroundColor = SubtitleBgColor.midnight,
    this.showSource = true,
    this.showTarget = true,
    this.showRowIcons = true,
    this.autoHideSeconds = defaultAutoHideSeconds,
    this.textColor = SubtitleTextColor.auto,
    this.textShadow = true,
  });

  // ---- 取值范围 ----
  //
  // 这些常量是 overlay 和主 App 的**共同契约**：
  // overlay 用它来 clamp 和判断按钮是否禁用，主 App 用它来校验收到的值。
  // 两端不一致的话，会出现「按钮能点但点了没变化」这种难查的现象。
  static const double minFontSize = 12.0;
  static const double maxFontSize = 24.0;
  static const double fontSizeStep = 1.0;
  static const double defaultFontSize = 16.0;

  static const double minOpacity = 0.25;
  static const double maxOpacity = 1.0;

  /// 背景不透明度的默认值：**必须是不透明**
  ///
  /// 旧默认 0.95 在深色内容上几乎等于看不见。用户排查「悬浮窗到底有没有
  /// 出来」时，一个实心块是第一判据，所以默认拉满。
  static const double defaultOpacity = 1.0;

  /// 背景不透明度循环档位（升序）
  ///
  /// ## v0.9.2：从 4 档扩到 5 档，下限 0.6 → 0.25
  ///
  /// 用户原话是「太挡视线了 → 再透明点」。旧档位最低 0.6，
  /// 在小屏上仍然盖住小半个屏幕，等于没得选。
  ///
  /// 现在最低 0.25，且**只作用于背景**：文字始终不透明，
  /// 所以「几乎全透明背景 + 清晰文字」是可达状态 —— 这才是字幕该有的形态。
  ///
  /// 不提供 0.0：完全透明的背景下只剩边框两根线，用户会以为是渲染 bug。
  static const List<double> opacityLevels = [0.25, 0.4, 0.6, 0.8, 1.0];

  final double fontSize;

  /// 背景不透明度（**只作用于背景，不作用于文字**）
  final double opacity;

  final SubtitlePosition position;

  /// 双语字幕的上下顺序（原文在上 / 译文在上）
  final SubtitleOrder order;

  /// 背景色预设（自带配套前景色，保证对比度）
  final SubtitleBgColor backgroundColor;

  /// 是否显示原文（识别结果）
  ///
  /// 用户要求「能用左边那个符号按钮控制原文/译文的显示与隐藏」。
  /// 关掉后悬浮窗窗口高度会跟着收缩，不留空白。
  final bool showSource;

  /// 是否显示译文（翻译结果）
  final bool showTarget;

  /// 是否显示每行左侧的小图标（麦克风 = 原文，翻译符号 = 译文）
  ///
  /// 用户明确要求的按钮：控制「左侧那两个小图标」的显示与隐藏，
  /// 而不是整行文字。默认开启；关掉后窗口左侧省出 13+7=20dp 给正文，
  /// 较窄的屏上正文能多出几个字符。
  ///
  /// 与 [showSource] / [showTarget] 完全独立：后者管整行，这个只管行首图标。
  final bool showRowIcons;

  /// 字幕在「最后一条推送」之后停留多少秒自动消失（0 = 永不消失）
  ///
  /// 用户要求：「一段话说完之后，字幕还是会留在那里，希望做一个超时消失的限制」。
  /// 流式过程中每次推送都会重置计时器，所以只会在真正说完后开始倒计时。
  final int autoHideSeconds;

  static const int defaultAutoHideSeconds = 6;

  /// 可选档位（秒）。0 = 不自动隐藏。
  static const List<int> autoHideChoices = [3, 6, 10, 20, 0];

  /// 字幕**文字**颜色（v0.23.0）
  ///
  /// 默认 [SubtitleTextColor.auto] = 跟随背景预设的前景色，与旧行为一致。
  /// 用户看白底直播时可以选「纯黑」，此时 foreground 不再绑死背景。
  final SubtitleTextColor textColor;

  /// 是否给字幕文字加描边阴影（v0.23.0，默认开启）
  ///
  /// 歌词态下文字直接压在视频画面上。浅色画面（雪、白墙、白底直播）里
  /// 纯白字几乎看不见，加阴影后边缘有暗边，任何背景都能读。
  final bool textShadow;

  OverlaySettings copyWith({
    double? fontSize,
    double? opacity,
    SubtitlePosition? position,
    SubtitleOrder? order,
    SubtitleBgColor? backgroundColor,
    bool? showSource,
    bool? showTarget,
    bool? showRowIcons,
    int? autoHideSeconds,
    SubtitleTextColor? textColor,
    bool? textShadow,
  }) {
    return OverlaySettings(
      fontSize: fontSize ?? this.fontSize,
      opacity: opacity ?? this.opacity,
      position: position ?? this.position,
      order: order ?? this.order,
      backgroundColor: backgroundColor ?? this.backgroundColor,
      showSource: showSource ?? this.showSource,
      showTarget: showTarget ?? this.showTarget,
      showRowIcons: showRowIcons ?? this.showRowIcons,
      autoHideSeconds: autoHideSeconds ?? this.autoHideSeconds,
      textColor: textColor ?? this.textColor,
      textShadow: textShadow ?? this.textShadow,
    );
  }

  /// 字号 +1（到达上限就不动）
  OverlaySettings get withLargerFont => copyWith(
    fontSize: (fontSize + fontSizeStep).clamp(minFontSize, maxFontSize),
  );

  /// 字号 -1（到达下限就不动）
  OverlaySettings get withSmallerFont => copyWith(
    fontSize: (fontSize - fontSizeStep).clamp(minFontSize, maxFontSize),
  );

  /// 透明度切到下一档
  ///
  /// 找不到当前值落在哪一档时（比如从持久化读到了 0.7），
  /// 取「比它大的第一档」，保证每次点击都有肉眼可见的变化。
  OverlaySettings get withNextOpacity {
    final levels = opacityLevels;
    final idx = levels.indexWhere((l) => (opacity - l).abs() < 0.05);
    if (idx >= 0) {
      return copyWith(opacity: levels[(idx + 1) % levels.length]);
    }
    for (final l in levels) {
      if (l > opacity) return copyWith(opacity: l);
    }
    return copyWith(opacity: levels.first);
  }

  OverlaySettings get withNextPosition => copyWith(position: position.next);

  /// 背景色切到下一档（循环）
  OverlaySettings get withNextBackground =>
      copyWith(backgroundColor: backgroundColor.next);

  bool get canIncreaseFont => fontSize < maxFontSize - 0.001;
  bool get canDecreaseFont => fontSize > minFontSize + 0.001;

  /// 序列化为消息载荷 / JSON 快照字段。
  ///
  /// SharedPreferences 使用的 `overlay.*` 键名与这里的协议字段名不同，
  /// 不能把 prefs map 直接写进 JSON 快照，否则重启读取时会全部落回默认值。

  Map<String, Object?> toMap() => {
    'fontSize': fontSize,
    'opacity': opacity,
    'position': position.wire,
    'order': order.wire,
    'backgroundColor': backgroundColor.wire,
    'showSource': showSource,
    'showTarget': showTarget,
    'showRowIcons': showRowIcons,
    'autoHideSeconds': autoHideSeconds,
    'textColor': textColor.wire,
    'textShadow': textShadow,
  };

  /// 从不可信来源解析
  ///
  /// 消息来自 JSONMessageCodec，数字可能落地成 `int`（当值是整数时），
  /// 直接 `as double` 会抛 type cast 异常 —— 这个坑在本项目
  /// `overlay_screen.dart` 的注释里已经记过一次。统一用 `num` 读再转。
  ///
  /// 任何字段非法都退回默认值，绝不抛异常：设置读坏了不该让悬浮窗崩。
  factory OverlaySettings.fromMap(Map<Object?, Object?> map) {
    final rawFont = map['fontSize'];
    final rawOpacity = map['opacity'];
    final font = rawFont is num
        ? rawFont.toDouble().clamp(minFontSize, maxFontSize)
        : defaultFontSize;
    final opa = rawOpacity is num
        ? rawOpacity.toDouble().clamp(minOpacity, maxOpacity)
        : defaultOpacity;
    return OverlaySettings(
      fontSize: font,
      opacity: opa,
      position: SubtitlePosition.fromWire(map['position'] as String?),
      order: SubtitleOrder.fromWire(map['order'] as String?),
      backgroundColor: SubtitleBgColor.fromWire(
        map['backgroundColor'] as String?,
      ),
      // 字段缺失时按 true 处理：老版本主 App 推过来的载荷没有这两个键，
      // 不能因此把原文/译文全关掉（那会导致屏幕空白）。
      showSource: map['showSource'] as bool? ?? true,
      showTarget: map['showTarget'] as bool? ?? true,
      // 同上：缺失按「显示」处理，老版本载荷不会把图标莫名其妙关掉。
      showRowIcons: map['showRowIcons'] as bool? ?? true,
      // 老版本载荷没有这个键：按默认停留 6 秒处理（用户要的自动消失）
      autoHideSeconds: _clampAutoHide(map['autoHideSeconds']),
      // 老版本载荷没有这两个键：跟随背景 / 开阴影 = 旧观感不变
      textColor: SubtitleTextColor.fromWire(map['textColor'] as String?),
      textShadow: map['textShadow'] as bool? ?? true,
    );
  }

  /// 把任意来源的停留秒数收敛到合法档位；非法/缺失 → 默认值
  static int _clampAutoHide(Object? raw) {
    final v = raw is num ? raw.toInt() : defaultAutoHideSeconds;
    if (v <= 0) return 0; // 0 = 永不消失
    if (v <= 5) return 3;
    if (v <= 8) return 6;
    if (v <= 15) return 10;
    return 20;
  }

  @override
  bool operator ==(Object other) =>
      other is OverlaySettings &&
      (other.fontSize - fontSize).abs() < 0.001 &&
      (other.opacity - opacity).abs() < 0.001 &&
      other.position == position &&
      other.order == order &&
      other.backgroundColor == backgroundColor &&
      other.showSource == showSource &&
      other.showTarget == showTarget &&
      other.showRowIcons == showRowIcons &&
      other.autoHideSeconds == autoHideSeconds &&
      other.textColor == textColor &&
      other.textShadow == textShadow;

  @override
  int get hashCode => Object.hash(
    fontSize.toStringAsFixed(2),
    opacity.toStringAsFixed(2),
    position,
    order,
    backgroundColor,
    showSource,
    showTarget,
    showRowIcons,
    autoHideSeconds,
    textColor,
    textShadow,
  );

  @override
  String toString() =>
      'OverlaySettings(font=$fontSize, bgOpacity=$opacity, '
      'pos=${position.wire}, order=${order.wire}, '
      'bg=${backgroundColor.wire}, '
      'showSrc=$showSource, showDst=$showTarget, icons=$showRowIcons, '
      'autoHide=${autoHideSeconds}s, textColor=${textColor.wire}, '
      'shadow=$textShadow)';
}

/// 设置的读写（单例，带内存缓存）
///
/// 读路径会非常频繁（每次 overlay 起来都要一份），所以内存缓存是必需的；
/// 写路径只在用户点按钮时发生，直接落盘没有性能问题。
class OverlaySettingsStore {
  OverlaySettingsStore._();

  static final OverlaySettingsStore instance = OverlaySettingsStore._();

  static const String _kFontSize = 'overlay.font_size';
  static const String _kOpacity = 'overlay.opacity';
  static const String _kPosition = 'overlay.position';
  static const String _kOrder = 'overlay.order';
  static const String _kBackground = 'overlay.background_color';
  static const String _kShowSource = 'overlay.show_source';
  static const String _kShowTarget = 'overlay.show_target';
  static const String _kShowRowIcons = 'overlay.show_row_icons';
  static const String _kAutoHideSeconds = 'overlay.auto_hide_seconds';
  static const String _kTextColor = 'overlay.text_color';
  static const String _kTextShadow = 'overlay.text_shadow';

  /// 最后一次保存的时间戳（毫秒）
  ///
  /// ## 为什么必须有这个键（v0.16.5）
  ///
  /// 快照和 prefs 是**两条独立的通道**，各自可能落后或领先。
  /// 旧实现「快照优先、读不到才用 prefs」，有个致命副作用：
  /// 只要快照曾经被写过一次默认值（比如冷启动早期 `load()` 还没跑完、
  /// 用户先点了某个开关），此后**每一轮** `load()` 都会拿这份旧快照
  /// 覆盖掉 prefs 里真正的最新值 —— 用户看到的就是「改完重启回默认」，
  /// 而且再怎么改都没用，因为写入的是 prefs、读取的是快照。
  ///
  /// 现在两条通道都带时间戳，`load()` 取**更新**的那一份。
  /// 这样「谁写得更晚谁赢」，不再依赖通道优先级。
  static const String _kSavedAt = 'overlay.saved_at';

  OverlaySettings _cached = const OverlaySettings();
  bool _loaded = false;

  /// 上一次 save() 的快照结果（诊断用）
  ///
  /// 真机排查必须能区分「保存动作根本没发生」与「发生了但写盘失败」。
  /// null = 本次运行还没保存过。
  bool? _lastSaveSnapshotOk;

  /// 上一次 save() 写入的时间戳（0 = 本次运行还没保存过）
  int _lastSaveAt = 0;

  /// 缓存的 SharedPreferences 实例
  ///
  /// 为什么要缓存：`SharedPreferences.getInstance()` 首次调用要起一次
  /// platform channel 往返。用户点开关的路径上多一次 await 就多一个
  /// 「进程被划掉时还没写完」的窗口。`load()` 时拿一次，之后 save 复用。
  SharedPreferences? _prefs;

  /// 当前设置（同步读，永远有值）
  OverlaySettings get current => _cached;

  /// 从持久化恢复（幂等）
  ///
  /// 读取失败（测试环境 / 插件不可用）时静默保留默认值，
  /// 与 `ModelStorage.loadPreferences` 的处理方式保持一致。
  Future<OverlaySettings> load() async {
    if (_loaded) return _cached;
    // 目录还没解析过（比如测试直接调 load）就先补上，
    // 否则 JSON 快照这条路会被静默跳过。
    await prepare();

    // ---- 1) 分别读两条通道，各带自己的时间戳 ----
    //
    // v0.16.5：不再「快照优先」。两条通道谁写得更晚谁赢。
    // 旧实现只要快照里有一份默认值，就会永久压住 prefs 里的真实值，
    // 表现为「怎么改都回默认」，而且日志看起来一切正常。
    final rawSnapshotMap = _snapshot.read();
    final snapshotSettings = rawSnapshotMap == null
        ? null
        : _fromSnapshot(rawSnapshotMap);
    final snapshotAt = _readStamp(rawSnapshotMap);

    SharedPreferences? prefs;
    OverlaySettings? fromPrefs;
    int prefsAt = 0;
    try {
      prefs = await SharedPreferences.getInstance();
      // 顺手缓存：后续 save() 就能少一次跨 channel 往返
      _prefs = prefs;
      if (prefs.containsKey(_kFontSize) ||
          prefs.containsKey(_kOpacity) ||
          prefs.containsKey(_kPosition)) {
        fromPrefs = _fromPrefs(prefs);
        prefsAt = prefs.getInt(_kSavedAt) ?? 0;
      }
    } catch (e) {
      debugPrint('[OverlaySettingsStore] prefs read failed: $e');
    }

    if (snapshotSettings == null && fromPrefs == null) {
      // 两条通道都没有：首次安装 / 两条都坏。留可分辨的原因码。
      debugPrint(
        '[OverlaySettingsStore] snapshot MISSING '
        '(${_snapshot.describeUnavailableReason()}) -> no persisted value, '
        'keeping defaults',
      );
      return _cached;
    }

    // ---- 2) 时间戳裁决 ----
    //
    // 只有「另一方严格更新」才覆盖。相等（含两边都是 0 = 老数据）
    // 时偏向快照：它是同步落盘的权威副本。
    final useSnapshot = fromPrefs == null || snapshotAt >= prefsAt;
    if (useSnapshot && snapshotSettings != null) {
      _cached = snapshotSettings;
      debugPrint(
        '[OverlaySettingsStore] loaded from json snapshot '
        '(at=$snapshotAt, prefsAt=$prefsAt): $_cached',
      );
    } else if (fromPrefs != null) {
      _cached = fromPrefs;
      debugPrint(
        '[OverlaySettingsStore] loaded from prefs '
        '(at=$prefsAt, snapshotAt=$snapshotAt): $_cached',
      );
    }
    _loaded = true;
    return _cached;
  }

  /// 从快照里取时间戳（缺失 / 非法都当 0 = 最旧）
  static int _readStamp(Map<Object?, Object?>? map) {
    final raw = map?[_kSavedAt];
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return 0;
  }

  /// 从 prefs 组装一份设置（调用方已确认至少有一个键存在）
  static OverlaySettings _fromPrefs(SharedPreferences prefs) {
    return OverlaySettings(
      fontSize: (prefs.getDouble(_kFontSize) ?? OverlaySettings.defaultFontSize)
          .clamp(OverlaySettings.minFontSize, OverlaySettings.maxFontSize),
      opacity: (prefs.getDouble(_kOpacity) ?? OverlaySettings.defaultOpacity)
          .clamp(OverlaySettings.minOpacity, OverlaySettings.maxOpacity),
      position: SubtitlePosition.fromWire(prefs.getString(_kPosition)),
      order: SubtitleOrder.fromWire(prefs.getString(_kOrder)),
      backgroundColor: SubtitleBgColor.fromWire(prefs.getString(_kBackground)),
      // 老版本没有这三个键：默认全显示，用户升级后不会突然看不到原文/译文
      showSource: prefs.getBool(_kShowSource) ?? true,
      showTarget: prefs.getBool(_kShowTarget) ?? true,
      showRowIcons: prefs.getBool(_kShowRowIcons) ?? true,
      autoHideSeconds: OverlaySettings._clampAutoHide(
        prefs.getInt(_kAutoHideSeconds) ??
            OverlaySettings.defaultAutoHideSeconds,
      ),
      textColor: SubtitleTextColor.fromWire(prefs.getString(_kTextColor)),
      textShadow: prefs.getBool(_kTextShadow) ?? true,
    );
  }

  /// 从 JSON 快照读取悬浮窗设置。
  ///
  /// 快照使用 [OverlaySettings.toMap] 的协议字段名；旧版本曾误把
  /// SharedPreferences 的 `overlay.*` 键名写入快照，这里明确拒绝把那种
  /// 混合格式当成有效设置，交给 prefs 兼容读取，避免默认值覆盖真实设置。
  static OverlaySettings? _fromSnapshot(Map<Object?, Object?> map) {
    if (!map.containsKey('fontSize') &&
        !map.containsKey('opacity') &&
        !map.containsKey('position') &&
        !map.containsKey('order') &&
        !map.containsKey('backgroundColor') &&
        !map.containsKey('showSource') &&
        !map.containsKey('showTarget') &&
        !map.containsKey('showRowIcons') &&
        !map.containsKey('autoHideSeconds') &&
        !map.containsKey('textColor') &&
        !map.containsKey('textShadow')) {
      return null;
    }
    return OverlaySettings.fromMap(map);
  }

  /// 保存并更新缓存
  ///
  /// 先更新内存再落盘：即使用户立刻关掉 App，本次运行的界面也已经对了。
  ///
  /// ## v0.16.5：两条通道都**不许**阻塞调用方
  ///
  /// 历史三轮修的都不是真根因，这里一次性把结构性缺陷拆掉：
  ///
  /// 1. **prefs 实例缓存**（[_prefs]）。旧实现每次 save 都
  ///    `await SharedPreferences.getInstance()`，冷启动路径上这是一次
  ///    跨 channel 往返；拿不到就整段跳过。现在 `load()` 时缓存实例，
  ///    之后 save 直接同步写，不再有「拿不到实例就什么都没写」的窗口。
  /// 2. **9 个键一次写完**（8 项设置 + 时间戳）。旧实现按 `is bool/double/
  ///    String` 逐个 await，用户中途划掉 App 就只剩半套键 —— 重启读回来
  ///    自然像「没保存」。现在先把整批键值拼好，再顺序刷下去。
  /// 3. **快照彻底 fire-and-forget**。旧实现 `await prepare()` 后再写，
  ///    而真机上 path_provider 长期 pending，`save()` 就永远不返回，
  ///    它后面的代码（含 UI 刷新、广播）一次都没执行过。
  ///    现在快照只是「加分项」：写得到就写，写不到就靠 prefs，
  ///    绝不让调用方等它。
  ///
  /// ## v0.16.6：快照提到 prefs **之前**，且必须同步先写
  ///
  /// v0.16.5 把 prefs 排第一、快照 fire-and-forget，方向仍然反了：
  /// 真机证据是「快照从未生成、prefs 也从未更新」，说明卡点在
  /// `await _ensurePrefs()`（platform channel 往返可能长期不返回），
  /// 它一挂，后面那行同步写就永远执行不到。现在 prefs 的写入也不 await。
  ///
  /// ## v0.18.4：每次 save 前主动 prepare（不再依赖失败预算）
  ///
  /// 真机根因：首次 load 时主线程被模型初始化占满，连续 3 次超时
  /// 导致 `_exhausted=true`，之后哪怕主线程空闲、通道毫秒级可用，
  /// `_snapshot.write()` 也永远返回 false → overlay_settings.json 从未生成。
  ///
  /// 现在：save() 前无条件 `await _snapshot.prepare()`（prepare 内部幂等、
  /// 不再有永久放弃机制），成功即同步写快照，失败仅记录日志、不阻塞。
  Future<void> save(OverlaySettings settings) async {
    _cached = settings;
    _loaded = true;

    // 时间戳：两条通道各自带一份，load() 时按「谁更新谁赢」裁决。
    // 用毫秒时间戳而不是单调计数，是为了跨进程重启后仍然可比。
    final stamp = DateTime.now().millisecondsSinceEpoch;
    // SharedPreferences 与 JSON 快照必须使用两套字段名：
    // prefs 用 `overlay.*` 键，快照用 [OverlaySettings.toMap] 的协议键。
    // 两者混用会让重启时 fromMap 找不到字段，所有值静默回默认。
    final prefsMap = <String, Object>{
      _kFontSize: settings.fontSize,
      _kOpacity: settings.opacity,
      _kPosition: settings.position.wire,
      _kOrder: settings.order.wire,
      _kBackground: settings.backgroundColor.wire,
      _kShowSource: settings.showSource,
      _kShowTarget: settings.showTarget,
      _kShowRowIcons: settings.showRowIcons,
      _kAutoHideSeconds: settings.autoHideSeconds,
      _kTextColor: settings.textColor.wire,
      _kTextShadow: settings.textShadow,
      _kSavedAt: stamp,
    };
    final snapshotMap = <String, Object?>{
      ...settings.toMap(),
      _kSavedAt: stamp,
    };

    // ---- 1) 已就绪时先同步落盘，避免 await 窗口 ----
    //
    // 常规运行中 load()/prepare() 已解析目录；此时必须在 save() 第一次
    // 让出执行权前同步写完，避免用户立即划掉 App 时快照尚未生成。
    // 冷启动/目录暂不可用时才异步 prepare，再尝试一次。
    var snapshotWrote = _snapshot.write(snapshotMap);
    if (!snapshotWrote) {
      await _snapshot.prepare();
      snapshotWrote = _snapshot.write(snapshotMap);
    }
    _lastSaveSnapshotOk = snapshotWrote;
    _lastSaveAt = stamp;
    if (snapshotWrote) {
      debugPrint('[OverlaySettingsStore] snapshot written (sync)');
    } else {
      debugPrint(
        '[OverlaySettingsStore] snapshot write failed '
        '(${_snapshot.describeUnavailableReason()}), prefs only this round',
      );
    }

    // ---- 2) prefs：**不阻塞 save() 返回** ----
    //
    // prefs 只作为兼容读的备份（快照已是权威副本），所以没有任何理由让
    // 调用方等它。实例已缓存时直接写；没有缓存的实例就去拿一次，
    // 拿不到就算了 —— 这条路上任何 await 都不得影响上面的落盘结果。
    final prefs = _prefs;
    if (prefs != null) {
      unawaited(_writePrefs(prefs, prefsMap));
    } else {
      unawaited(_ensurePrefsThenWrite(prefsMap));
    }
  }

  /// 拿一次 prefs 实例并补写（失败只丢兼容通道，不影响快照）
  Future<void> _ensurePrefsThenWrite(Map<String, Object> map) async {
    final prefs = await _ensurePrefs();
    if (prefs == null) {
      debugPrint(
        '[OverlaySettingsStore] save: prefs unavailable, snapshot only',
      );
      return;
    }
    await _writePrefs(prefs, map);
  }

  /// 拿一次 prefs 并缓存（失败返回 null，下次还会重试）
  Future<SharedPreferences?> _ensurePrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _prefs = prefs;
      return prefs;
    } catch (e) {
      debugPrint('[OverlaySettingsStore] prefs unavailable: $e');
      return null;
    }
  }

  /// 把整批键值写进 prefs
  ///
  /// 不做「拿到实例就以为写成功」的假设：任何一次 setXxx 抛异常都要
  /// 留下日志，否则用户只会看到「配置又没保存」而无从归因。
  Future<void> _writePrefs(
    SharedPreferences prefs,
    Map<String, Object> map,
  ) async {
    try {
      for (final e in map.entries) {
        final v = e.value;
        if (v is bool) {
          await prefs.setBool(e.key, v);
        } else if (v is double) {
          await prefs.setDouble(e.key, v);
        } else if (v is int) {
          await prefs.setInt(e.key, v);
        } else if (v is String) {
          await prefs.setString(e.key, v);
        }
      }
      debugPrint('[OverlaySettingsStore] prefs written (${map.length} keys)');
    } catch (e) {
      // 落盘失败只影响下次启动，本次运行不受影响。
      debugPrint('[OverlaySettingsStore] save (prefs) failed: $e');
    }
  }

  /// JSON 快照文件名（存 `ApplicationSupportDirectory` 下）
  static const String kFileName = 'overlay_settings.json';

  /// 同步 JSON 快照（抗「点完开关立刻划掉 App」）
  ///
  /// 与 `shared_preferences` 的区别见 [SyncSnapshot] 的文档：
  /// `prefs.setXxx()` 的 Future 只代表「进内存」，不代表「进磁盘」。
  final SyncSnapshot _snapshot = SyncSnapshot(kFileName);

  /// 启动时调用一次，解析快照目录
  ///
  /// 失败不抛异常：没有目录就退化成「只用 SharedPreferences」，
  /// 与旧行为一致，不会因为存不了 JSON 就启动不了 App。
  Future<void> prepare() => _snapshot.prepare();

  /// 持久化诊断摘要（给设置页显示，真机排查用）
  ///
  /// ## 为什么必须上屏而不是只打日志
  ///
  /// 这个 Bug 已经连续三轮「本地看不出来、真机才复现」。用户没法看
  /// logcat，助手也没法远程看设备，所以必须让**持久化本身的健康状态**
  /// 出现在界面上，才能一句话确认「这次到底写进去了没有」：
  ///
  /// - `snapshot=dirExhausted`：目录彻底拿不到 → 快照这条路整条关闭，
  ///   全靠 prefs；此时如果重启还丢，就说明 prefs 也没写进去；
  /// - `snapshot=ok` + `prefs=9keys`：两条通道都健康，若仍丢，问题就在
  ///   读取端（load 的裁决逻辑），而不在写入端。
  String describePersistence() {
    final snapReason = _snapshot.describeUnavailableReason();
    final prefsKeys = _prefs == null
        ? 'none'
        : <String>[
            _kFontSize,
            _kOpacity,
            _kPosition,
            _kOrder,
            _kBackground,
            _kShowSource,
            _kShowTarget,
            _kShowRowIcons,
            _kAutoHideSeconds,
            _kTextColor,
            _kTextShadow,
            _kSavedAt,
          ].where(_prefs!.containsKey).length.toString();
    final prefsAt = _prefs?.getInt(_kSavedAt);
    // 本次运行最近一次 save() 的结果：null = 从未保存过（用户还没动设置）；
    // true = 字节已同步落盘；false = 目录没就绪、这次只有 prefs 兜着。
    final lastSave = _lastSaveSnapshotOk == null
        ? '未保存(本进程)'
        : '${_lastSaveSnapshotOk! ? '快照OK' : '快照FAIL'}(at=$_lastSaveAt)';
    return 'snapshot=$snapReason · prefs=$prefsKeys/10键 · '
        'savedAt=${prefsAt ?? '无'} · loaded=$_loaded · lastSave=$lastSave';
  }

  /// 仅用于测试：重置缓存
  @visibleForTesting
  void debugReset() {
    _cached = const OverlaySettings();
    _loaded = false;
    _prefs = null;
    _lastSaveSnapshotOk = null;
    _lastSaveAt = 0;
  }

  /// 直接拿快照对象（测试用）。
  @visibleForTesting
  SyncSnapshot get snapshotForTesting => _snapshot;

  /// 恢复默认值（用户点「恢复默认」时调用）
  ///
  /// 只删 `overlay.*` 这组键，不动 `app.*`（语言 / 模型选择）。
  /// 用户抱怨「杀进程再进就恢复默认」，说明这里一旦读到旧值就必须能
  /// 主动清干净，否则用户永远无法从错误的持久化状态里自愈。
  Future<OverlaySettings> resetToDefaults() async {
    _cached = const OverlaySettings();
    _loaded = true;
    // 快照必须一起删，否则下次 load 会先从 JSON 读回旧值，
    // 「恢复默认」等于没做。
    _snapshot.delete();
    try {
      final prefs = _prefs ?? await SharedPreferences.getInstance();
      _prefs = prefs;
      for (final key in <String>[
        _kFontSize,
        _kOpacity,
        _kPosition,
        _kOrder,
        _kBackground,
        _kShowSource,
        _kShowTarget,
        _kShowRowIcons,
        _kAutoHideSeconds,
        _kTextColor,
        _kTextShadow,
        _kSavedAt,
      ]) {
        await prefs.remove(key);
      }
      debugPrint('[OverlaySettingsStore] reset to defaults (prefs cleared)');
    } catch (e) {
      // 清盘失败不影响本次运行
      debugPrint('[OverlaySettingsStore] reset failed: $e');
    }
    return _cached;
  }
}
