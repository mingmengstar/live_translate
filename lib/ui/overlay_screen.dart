/// 悬浮窗覆盖层 UI
///
/// 独立的 Flutter 引擎入口点（`main()` 之外的 `overlayMain`），
/// 由 `flutter_screen_overlay` 的 OverlayService attach 到系统悬浮窗口上。
///
/// ## 本文件的边界（很重要）
///
/// **窗口创建/销毁由主 App 的 `OverlayController` 独占管理。**
/// 这里只负责「在已经存在的窗口里画字幕条、响应按钮」，
/// 绝不允许调用 `showOverlay()` / `closeOverlay()`。
///
/// 需要关窗或切位置时，发命令给主 App，由主 App 执行。
///
/// ## 本文件是「无状态渲染器」（本轮重构的核心）
 ///
 /// 这里的 `_fontSize` / `_opacity` / `_cards` **都不是权威值**，
 /// 只是主 App 推过来的快照。理由：
 ///
 /// overlay 的 widget 树会随着窗口重建而**整体重建**（`onDestroy` 里
 /// `detachOverlayView()`，下次 `showOverlay()` 再 `new FlutterView`）。
 /// 用户点「切换位置」就会触发一次重建。若设置只活在这个 State 里，
 /// 重建后字号会跳回 16、字幕会清空 —— 用户看到的就是「点一下位置，
 /// 我调好的字号没了」。
 ///
 /// 所以：
 /// - 启动时立刻 `requestSync`，向主 App 要当前设置与状态；
 /// - 每次改设置都**同时**告诉主 App（它会持久化）；
 /// - 收到主 App 的 `settings` / `state` 消息就覆盖本地快照。
 /// - 重建后 `_cards` 为空，主 App 会通过 `_resendLastSubtitle` 补回最后一句
///
/// ## 窗口尺寸假设
///
/// 窗口不是全屏，而是 `OverlayController` 算出来的「字幕条」尺寸
/// （宽 = 屏宽 - 左右边距，高 = 180dp）。因此这里的布局必须
/// **铺满窗口**，不能再套全屏用的 `Align` + 大量边距，否则内容会溢出。
library live_translate.ui.overlay_screen;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:live_translate/core/overlay/overlay_protocol.dart';
import 'package:live_translate/core/overlay/overlay_settings.dart';
import 'package:flutter_screen_overlay/flutter_screen_overlay.dart' as overlay;

/// 悬浮窗入口点（`overlayMain`）已**迁移到 `lib/main.dart`**。
///
/// ## 为什么必须迁走（v0.12.6 根因，勿回退）
///
/// 插件原生侧启动 overlay 引擎时用的是**两参数**构造函数：
///
/// ```java
/// new DartExecutor.DartEntrypoint(bundlePath, "overlayMain")   // library = null
/// ```
///
/// 引擎侧（`engine/src/flutter/runtime/dart_isolate.cc:922-938`）对
/// `library == null` 的解析是**写死**的：
///
/// ```cpp
/// auto library_handle = library_name ? Dart_LookupLibrary(...) : Dart_RootLibrary();
/// auto user_entrypoint_function = ::Dart_GetField(library_handle, entrypoint_handle);
/// ```
///
/// 而 `Dart_GetField` → `Library::InvokeGetter` → `Library::LookupLocalObject`
/// → `LookupEntry`，查的是**该 library 自己的顶层字典**。
/// `LookupLocalObject` 顾名思义**不追 import**：`main.dart` 里
/// `import ... show overlayMain` 只是把名字放进 main.dart 的 import 命名空间，
/// **不会**写进 main.dart 自己的 local entry table。
///
/// 结论：入口点**必须声明在 `main.dart`（root library）本体里**。
/// 放在 `overlay_screen.dart`（还带显式 `library` 指令）时，
/// `Dart_GetField(rootLibrary, "overlayMain")` 返回 not-found，
/// `RunFromLibrary` 里的 `InvokeMainEntrypoint` 失败、引擎日志一行 ERROR 后
/// **Dart isolate 根本不跑** —— 但 `flutterView.attachToFlutterEngine(engine)`
/// 照样成功，于是所有布尔判据（serviceRunning / viewAttached / 引擎已缓存）
/// 全绿，而引擎从未栅格化任何一帧 → 真机读数 `pixels=0`。
///
/// 这也解释了为什么换 SurfaceView / 关 Impeller 都「逐字不变」：
/// 问题从来不在渲染表面，而在**根本没有 Dart 内容可画**。

class OverlayApp extends StatelessWidget {
  const OverlayApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: '实时翻译 - 悬浮窗',
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.transparent,
        // ⚠️ 这里绝对不要再写 `fontFamily: 'NotoSansSC'`（v0.16.2 已删）。
        //
        // 项目里**从来没有**打包过这个字体文件：`pubspec.yaml` 的 assets
        // 只声明了 `assets/models/`，`assets/` 下也没有任何 .ttf/.otf。
        // 指定一个不存在的 fontFamily 时，Flutter 会退回平台默认字体，
        // 而 `_measure()` 里的 TextPainter 与最终 `Text` 的字体回退链
        // 并不保证逐像素一致 —— 尤其中文 + 日文混排时。
        //
        // 结果就是「算出来够高、真渲染却差半行」，用户看到的是文字被裁。
        // 不写 fontFamily = 测量与渲染走同一套系统回退，这是唯一能保证
        // 两者一致的做法。要换字体必须先 really 打包字体资源。
      ),
      home: const OverlayScreen(),
    );
  }
}

class OverlayScreen extends StatefulWidget {
  const OverlayScreen({super.key});

  @override
  State<OverlayScreen> createState() => _OverlayScreenState();
}

/// 单句卡片：原文+译文+状态（v0.18.0 卡片式渲染架构）
@immutable
class _SentenceCard {
  final String sourceText;
  final String translatedText;
  final bool isFinal;
  final bool isPlaceholder; // 译文是否为占位（尚未有真实译文）
  final int timestamp;

  /// 段落 ID（v0.40.0）：同一句的草稿/定稿/重译共用，用于按 ID 替换
  final int segmentId;

  const _SentenceCard({
    required this.sourceText,
    required this.translatedText,
    required this.isFinal,
    required this.isPlaceholder,
    required this.timestamp,
    this.segmentId = 0,
  });

  _SentenceCard copyWith({
    String? sourceText,
    String? translatedText,
    bool? isFinal,
    bool? isPlaceholder,
    int? timestamp,
    int? segmentId,
  }) {
    return _SentenceCard(
      sourceText: sourceText ?? this.sourceText,
      translatedText: translatedText ?? this.translatedText,
      isFinal: isFinal ?? this.isFinal,
      isPlaceholder: isPlaceholder ?? this.isPlaceholder,
      timestamp: timestamp ?? this.timestamp,
      segmentId: segmentId ?? this.segmentId,
    );
  }
}

class _OverlayScreenState extends State<OverlayScreen>
    with WidgetsBindingObserver {
  /// 服务是否在运行（主 App 推过来；用于决定是否显示「点击开始」提示）
  bool _serviceRunning = false;

  /// 显示设置（主 App 是权威，这里是快照）
  OverlaySettings _settings = const OverlaySettings();

  /// 数据监听订阅
  StreamSubscription<dynamic>? _dataSubscription;

  // ---- v0.13.1：歌词式外观 + 弹性窗口 ----
  //
  // 用户原话：「你这个框能不能给它消掉？就类似音乐软件上的歌词，
  // 点它那个字才显示一个透明的框，可以移动、可以设置，而不是常显这个框；
  // 而且这个框的大小是固定的吧？我要求是弹性的。」
  //
  // - [_chromeVisible]：背景板 + 控制栏是否出现。默认 false = 纯文字（歌词态）。
  //   点一下出现，5 秒无操作自动收回。
  // - 拖动由原生 `enableDrag` 提供（见 overlay_controller 的 showOverlay）。
  bool _chromeVisible = false;
  Timer? _chromeTimer;

  /// 点「停止」后的复查定时器（v0.14.0）
  ///
  /// 只用来打一条「主侧到底有没有执行停止」的日志，不改任何状态。
  /// 必须 dispose，否则窗口被回收后会对着已卸载的 State 跑一次回调。
  Timer? _stopProbeTimer;

  /// 空闲自动隐藏计时器（v0.19.0）
  ///
  /// 每次收到字幕推送都会重置；到期后清空卡片，让字幕从屏幕上消失。
  /// 必须是 Timer 而不是 poll —— 空闲时没有任何帧，poll 不会醒。
  Timer? _idleHideTimer;

  /// 上一次已下发的窗口高度（dp）；null = 还没下发过
  double? _appliedWindowHeightDp;

  /// 下发节流。字幕高频推送时需要节流，但单次高度变化不能被永久丢弃。
  DateTime _lastResizeAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 被节流吃掉的那次 resize 的补发定时器
  Timer? _resizeRetryTimer;

  /// 窗口高度夹取范围（dp）。下限很小是因为歌词态可能只剩一行；
  /// 上限留足多句 × 六行 × 字号 24 的极端情况。
  static const double _minWindowHeightDp = 12.0;
  static const double _maxWindowHeightDp = 620.0; // 与 overlay_controller 的 620 对齐

  /// 单段文字最多显示几行（v0.19.0：6 → 2，用户要求原文/译文各占两行）
  ///
  /// 超出两行时不截断尾部（那会让最新流式内容永远看不到），
  /// 而是走 [_tailFitText] 的「滚动窗口」语义：只保留最后两行。
  static const int _kMaxTextLines = 2;

  // ---- 测量与渲染的**唯一**常量来源 ----
  //
  /// 这些值同时被 `_computeCardHeightDp()`（算卡片高度）和
  /// `build()` / `_buildControlBar()` / `_buildSentenceCard()`（真渲染）使用。
  static const double _kPadH = 14.0;
  static const double _kPadTopChrome = 6.0;
  static const double _kPadTopPlain = 4.0;
  static const double _kPadBottomChrome = 10.0;
  static const double _kPadBottomPlain = 6.0;
  static const double _kChromeH = 34.0;
  static const double _kIconW = 13.0;
  static const double _kIconGap = 7.0;
  static const double _kRowGap = 6.0; // 原文与译文行之间的间距
  static const double _kCardGap = 8.0; // 句子卡片之间的间距

  /// 渲染侧额外让出的高度余量（dp）
  static const double _kHeightSlack = 4.0;

  /// 文本阴影向下延伸的高度（dp）
  static const double _kShadowSlack = 4.0;

  /// 设置态描边被 BoxDecoration 向内吃掉的高度（1.5 × 2）
  static const double _kBorderInset = 3.0;

  /// 译文占位行的预留行数（原文出现时，译文先占这么多行高度）
  ///
  /// v0.18.1：从 3 降到 1。占位只是「译文还没来」时的临时槽位，
  /// 预留 3 行会让每张卡片凭空高出一大截（真机上是整片空白），
  /// 而译文一开始流式返回就会按真实行数重算 —— 多预留纯属浪费高度。
  static const int _kPlaceholderLines = 1;

  /// 卡片数量硬上限（超出后从最旧的开始丢）
  ///
  /// ## v0.23.0：12 → 1（真机「第一行卡住、只有第二行在动」根因）
  ///
  /// 旧实现把每句话都留一张卡，最多 12 张，纵向堆叠。窗口高度有
  /// `_maxWindowHeightDp = 620` 的硬顶 —— 长对话里前面的卡片就把 620dp
  /// 填满了，最新的流式卡片被挤到视口外，由 `Clip.hardEdge` 直接裁掉。
  /// 只显示当前一句字幕：新句来了直接替换旧句，不累积旧卡片。
  /// 这样不会出现"旧句卡在上面不动"的情况，每次屏幕上只有当前这一句。
  ///
  /// 卡片高度上限：1 张 × 2 行原文 + 2 行译文，620dp 天花板足够。
  static const int _kMaxCards = 1;

  /// 句子卡片数据结构
  /// 每张卡片 = 一句对话（原文+译文），译文为空时渲染等高占位
  final List<_SentenceCard> _cards = [];

  // ---- v0.40.6：隐藏待播队列 ----
  //
  // ## 为什么需要它（用户真机反馈）
  //
  // 「一下蹦出一堆，然后又一下消失」：新句一到就把当前卡片顶掉（_kMaxCards=1），
  // 正在显示的那句还没看完就没了。
  //
  // 现在主侧推来的**新句子**先进这个待播队列（用户说的「隐藏的空间」），
  // 当前卡片逐字播完之后，再从队列里取下一条上屏。这样：
  // - 每条字幕都能完整看完，不会被新句顶掉；
  // - 每条都是逐字输出，不会一次蹦一长串。
  final List<_SentenceCard> _pendingQueue = [];

  /// 待播队列上限：防止长时间不播（如暂停）时无限堆积内存
  static const int _kMaxPendingQueue = 24;

  /// 当前正在播的卡片是否已经逐字揭示完毕
  bool get _currentRevealDone {
    if (_cards.isEmpty) return true;
    final srcFull = _revealSourceFull.runes.length;
    final tgtFull = _revealTranslatedFull.runes.length;
    return (_sourceRevealedRunes ?? 0) >= srcFull &&
        (_translatedRevealedRunes ?? 0) >= tgtFull;
  }

  /// 当前正在流式更新的卡片索引（通常是最后一张）
  int? _streamingCardIndex;

  /// 待应用的字幕数据（来自主 App 推送）
  String _pendingSource = '';
  String _pendingTranslated = '';
  bool _pendingFinal = false;
  int _pendingTimestamp = 0;

  /// 这条推送是「对最后一张卡片的原地修订」（v0.28.7 定稿二遍校正）
  ///
  /// 校正后的原文与流式原文公共前缀可能为 0，续写判定会当成新句子。
  /// 带了这个标记就无条件覆盖最后一张，不追加。
  bool _pendingReplaceLast = false;

  /// 待应用字幕的段落 ID（v0.40.0）
  int _pendingSegmentId = 0;

  /// 上一次真正收到字幕的**本机**时刻（ms）
  ///
  /// 不能用主侧给的 `timestamp`：那是识别侧的时间基，可能整段不变
  /// （同句流式修订时它常保持不变），拿它判「多久没更新」会恒为 0。
  int _lastPushAtMs = 0;

  // ---- v0.29.0：平滑逐字揭示（借鉴 Tomoru subtitle/stream.go）----
  //
  // ## 为什么需要它（用户真机反馈）
  //
  // 即使主侧把推送节奏调慢了，只要一次推送比上一次多出好几个字，
  // 屏幕上仍然是「整块蹦出来」的观感。Tomoru 的做法不是改推送，而是
  // 在**渲染层**把新到的字按速度平滑放出来：
  //
  // - 新字用 175ms ease-out 淡入（不是瞬间出现）；
  // - 文本一次涨很多时，按「追赶速度」在 85ms 内平滑追平
  //   （backlog pacing），而不是一次性全亮；
  // - 未定稿的译文略透明（0.78），定稿后恢复不透明 ——
  //   用户一眼能看出「这行还在变，还没说完」。

  /// 当前原文行已揭示到的 rune 数（null = 尚未初始化）
  int? _sourceRevealedRunes;

  /// 当前译文行已揭示到的 rune 数（null = 尚未初始化）
  int? _translatedRevealedRunes;

  /// 上一次揭示推进的时刻（用于算追赶速度）
  DateTime _lastRevealTick = DateTime.fromMillisecondsSinceEpoch(0);

  /// 揭示动画的帧驱动定时器（仅在还有字没揭示完时运行）
  Timer? _revealTimer;

  /// 当前正在揭示的原文 / 译文全文（供 timer 回调读取）
  String _revealSourceFull = '';
  String _revealTranslatedFull = '';

  /// 当前揭示的这一句是否已定稿（v0.40.6）
  ///
  /// 定稿不再瞬间全亮，而是用「可读速度」逐字走完；未定稿仍用快速追赶，
  /// 避免实时字幕滞后太多。
  bool _revealIsFinal = false;

  /// 积压文本的追赶时长上限（借鉴 Tomoru catchUpSec = 85ms）
  static const Duration _kRevealCatchUp = Duration(milliseconds: 85);

  /// 定稿后的逐字输出节奏（v0.40.6）
  ///
  /// 用户要求「输出字的时候一个字一个字地出，不要一下子蹦一大长串」。
  /// 定稿是整句一次性到达的，所以这里按固定节奏（每 45ms 一个字）推进，
  /// 而不是按积压量瞬间追平 —— 45ms/字 ≈ 22 字/秒，是中文可舒适跟读的速度。
  static const Duration _kRevealFinalTick = Duration(milliseconds: 45);

  /// 定稿揭示的单帧步长（一次一个字）
  static const int _kRevealFinalStep = 1;

  /// 揭示动画的帧间隔（约 60fps）
  static const Duration _kRevealTick = Duration(milliseconds: 16);

  /// 单帧最多揭示的 rune 数（防止一次放太多显得不连贯）
  static const int _kRevealMaxPerTick = 3;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initializeOverlay();
    // 首帧后收敛一次：创建窗口时给的是「兜底高度」，歌词态实际矮很多。
    // 不收敛的话会留一条摸得到、看不见的死区（还会挡住别人 App 的触摸）。
    _scheduleResize();
    _startResizePoll();
  }

  /// 轮询彻底移除（v0.17.3）：**纯数据驱动**，只要翻译侧推来字幕就立刻算高并扩高。
  ///
  /// 之前的 100ms/400ms 轮询会与翻译侧高频推送（0ms）打架，导致重叠/抖动。
  /// 现在完全靠 _applySubtitle → _scheduleResize(force: true) 单向驱动，无定时器、无节流、
  /// 无容差，**一个字到达 = 一次 resize**，保证首字即扩、逐字即扩、绝不重叠。
  void _startResizePoll() {
    // 故意留空：不再轮询，完全由数据流驱动
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dataSubscription?.cancel();
    _chromeTimer?.cancel();
    _resizeRetryTimer?.cancel();
    _stopProbeTimer?.cancel();
    _idleHideTimer?.cancel();
    _revealTimer?.cancel();
    _revealTimer = null;
    super.dispose();
  }

  /// 初始化悬浮窗数据监听
  Future<void> _initializeOverlay() async {
    try {
      _dataSubscription = overlay.FlutterScreenOverlay.overlayListener.listen(
        _onDataReceived,
        onError: (Object error) {
          debugPrint('[Overlay] Data stream error: $error');
        },
        onDone: () {
          debugPrint('[Overlay] Data stream closed');
        },
      );

      debugPrint('[Overlay] Initialized and listening for data');

      // 主动要一份当前状态。
      //
      // 不发这条的话，经过「切位置 / 系统回收引擎」之后重建的这个 widget
      // 会停在默认字号 16 / 默认透明度，而主 App 里记的是用户调过的值。
      await _sendCommand(OverlayCommand.requestSync);
    } catch (e, stack) {
      debugPrint('[Overlay] Initialization error: $e\n$stack');
    }
  }

  /// 给主 App 发命令
  ///
  /// ## 为什么必须带超时（v0.14.0）
  ///
  /// 修好原生回包（`OverlayService.java` 的 `send(message, reply)`）之后，
  /// 这个 await 才真正会返回。但「会返回」的前提是主引擎还活着 ——
  /// 用户划掉 App、系统回收主 isolate、原生 handler 被 detach 时，
  /// 回包永远不会来。
  ///
  /// 没有超时的话，`_cyclePosition` / `_requestStop` 会永久挂在 await 上；
  /// 之后又点一次按钮，会再挂一个 Future —— 用户感受到的还是「按了没反应」，
  /// 而且没有任何日志可查。
  ///
  /// 1.2s 足够覆盖主侧 `_handleOverlayCommand` 的同步段（真正的重活
  /// `reposition` / `stopService` 是 `unawaited` 出去的，不在此等待范围内）。
  Future<void> _sendCommand(OverlayCommand command) async {
    final sentAt = DateTime.now();
    debugPrint('[OverlayTap] send start: ${command.wire}');
    try {
      final reply = await overlay.FlutterScreenOverlay.shareData(
        buildCommandMessage(command),
      ).timeout(const Duration(milliseconds: 1200));
      final ms = DateTime.now().difference(sentAt).inMilliseconds;
      // reply==null 说明原生已经投递但主引擎没回包（handler detach / 主 isolate 已死）。
      // 这是「命令发出去了但没人执行」的唯一可观测信号。
      debugPrint('[OverlayTap] send ok: ${command.wire} (${ms}ms) reply=$reply');
    } on TimeoutException {
      // 主 App 没回包：命令其实已经投递出去了（Intent/消息都发出去了），
      // 只是回执丢了。不要重试 —— 重试会让「切位置」连做两次。
      debugPrint('[Overlay] Send command timeout (${command.wire})');
    } catch (e) {
      // 主 App 可能已经退出；发不出去不影响本地渲染
      debugPrint('[Overlay] Send command failed (${command.wire}): $e');
    }
  }

  /// 接收主 App 发来的消息
  ///
  /// 注意字段类型：`shareData()` 走 JSONMessageCodec，反序列化后
  /// 最外层是 `Map<Object?, Object?>`，直接 `as Map<String, dynamic>`
  /// 在部分情况下会抛 cast 异常。这里全部用宽松读取。
  void _onDataReceived(dynamic data) {
    if (data is! Map) {
      debugPrint('[Overlay] Ignored non-map payload: $data');
      return;
    }

    final type = data['type'];
    switch (type) {
      case OverlayMessageType.settings:
        _applySettings(data);
      case OverlayMessageType.state:
        _applyState(data);
      case OverlayMessageType.subtitle:
        _applySubtitle(data);
      default:
        // 兼容旧格式（没有 type 字段，直接就是字幕字段）。
        // 主 App 和 overlay 引擎可能不同步（一个是旧进程），
        // 这时宁可当成字幕渲染，也不要让屏幕一直空着。
        if (data.containsKey('sourceText') ||
            data.containsKey('translatedText')) {
          _applySubtitle(data);
        } else {
          debugPrint('[Overlay] Ignored unknown payload type=$type');
        }
    }
  }

  void _applySettings(Map<Object?, Object?> data) {
    final next = OverlaySettings.fromMap(data);
    if (next == _settings) {
      // v0.16.2：值没变也必须重算一次高度。
      //
      // 典型场景：窗口刚创建时用的是 showOverlay 的「初始高度」，
      // overlay 首帧还来不及量；主 App 这时推来一份「和本地快照相同」
      // 的设置（requestSync 的常规回复）。旧实现直接 return，
      // 那次 resize 就永远不发生了 —— 窗口停在初始高度上，
      // 一旦内容比初始高度高就是永久裁字。
      _scheduleResize();
      return;
    }
    debugPrint('[Overlay] Settings applied: $next');
    setState(() => _settings = next);
    // 字号变了 ⇒ 行高变了 ⇒ 窗口高度必须跟着变（用户要的「弹性」）
    _scheduleResize();
    // v0.19.0：停留秒数可能被改（含改成「不自动隐藏」），重排计时器。
    if (_cards.isNotEmpty) _armIdleHideTimer();
  }

  void _applyState(Map<Object?, Object?> data) {
    final running = data['serviceRunning'] as bool? ?? false;
    if (running == _serviceRunning) return;
    setState(() => _serviceRunning = running);
  }

  void _applySubtitle(Map<Object?, Object?> data) {
    _pendingSource = data['sourceText'] as String? ?? '';
    _pendingTranslated = data['translatedText'] as String? ?? '';
    _pendingFinal = data['isFinal'] as bool? ?? false;
    _pendingTimestamp = data['timestamp'] as int? ?? DateTime.now().millisecondsSinceEpoch;
    // v0.28.7：定稿二遍校正的「原地修订」标记
    _pendingReplaceLast =
        data[OverlaySubtitleField.replaceLast] as bool? ?? false;
    // v0.40.0：段落 ID
    _pendingSegmentId = (data[OverlaySubtitleField.segmentId] as num?)?.toInt() ?? 0;

    // 立即应用到卡片结构，无防抖，保证首字即显、逐字即显
    if (!mounted) return;
    _applyPendingToCards();
  }

  /// 将待应用的字幕数据同步到卡片列表
  void _applyPendingToCards() {
    final source = _pendingSource;
    final translated = _pendingTranslated;
    final isFinal = _pendingFinal;
    final timestamp = _pendingTimestamp;
    // v0.28.7：定稿二遍校正 —— 无条件覆盖最后一张，不判续写
    final replaceLast = _pendingReplaceLast;
    _pendingReplaceLast = false;
    // v0.40.0：段落 ID —— 能命中已有卡片时直接原地更新
    final segmentId = _pendingSegmentId;
    _pendingSegmentId = 0;

    if (source.isEmpty && translated.isEmpty) {
      // 空内容不处理
      return;
    }

    // ## 句子归属判定（v0.18.1 按 ASR 语义重写）
    //
    // 真机截图里一句话被拆成 5 张碎片卡片，根因是旧实现用「文本不连续 ⇒ 新句」
    // 猜句子边界。ASR 的部分结果本来就会反复改写前半段（滑动窗口），
    // 任何基于 startsWith 的猜测都会频繁误判。
    //
    // 现在只依赖协议里已有的语义位：
    // 1. `isFinal == false`（部分识别结果）⇒ **永远是当前句的修订**，原地覆盖。
    //    这是硬规则，不看文本内容 —— 部分结果不存在「新句子」这一说。
    // 2. `isFinal == true` 且上一张卡片尚未定稿 ⇒ 定稿当前句，仍原地更新。
    // 3. `isFinal == true` 且上一张已定稿：
    //    - 是同一句的续写（前后缀包含）⇒ 原地更新；
    //    - 否则 ⇒ 真正的新句子，追加新卡片。
    // 4. 兜底：超过 2.5s 没收到任何推送后突然来新内容 ⇒ 视为新句
    //    （主侧漏发 final 时唯一的自愈路径）。
    // v0.40.0：按段落 ID 定位。同一句话的草稿/定稿/重译共用 ID，
    // v0.40.6：同一句的后续更新若命中「待播队列」里的卡片，就地更新队列项。
    //
    // 否则新句入队后，它的定稿/二遍校正会被当成「新句子」再入队一条，
    // 队列里就会出现同一句的两份（一份草稿一份定稿）。
    if (segmentId > 0) {
      final qHit = _pendingQueue.indexWhere((c) => c.segmentId == segmentId);
      if (qHit >= 0) {
        final card = _pendingQueue[qHit];
        _pendingQueue[qHit] = card.copyWith(
          sourceText: source.isEmpty ? card.sourceText : source,
          translatedText:
              translated.isEmpty ? card.translatedText : translated,
          isFinal: isFinal,
          isPlaceholder: translated.isEmpty,
          timestamp: timestamp,
        );
        return;
      }
    }

    // 只要这张卡片还在，就直接原地更新——不依赖「它恰好是最后一张」。
    if (segmentId > 0) {
      final hit = _cards.indexWhere((c) => c.segmentId == segmentId);
      if (hit >= 0) {
        setState(() {
          final card = _cards[hit];
          _cards[hit] = card.copyWith(
            sourceText: source.isEmpty ? card.sourceText : source,
            translatedText:
                translated.isEmpty ? card.translatedText : translated,
            isFinal: isFinal,
            isPlaceholder: translated.isEmpty,
            timestamp: timestamp,
          );
          _streamingCardIndex = hit;
        });
        return;
      }
    }

    bool isNewSentence = false;
    if (_cards.isEmpty) {
      isNewSentence = true;
    } else if (replaceLast) {
      // v0.28.7：定稿二遍校正的原地修订 —— 不判续写、不追加卡片。
      // 校正后的原文与流式原文公共前缀可能为 0（`DEN…` → `秘伝…`），
      // 走续写判定会开一张新卡，屏幕上就同时留着错的那张。
      isNewSentence = false;
    } else {
      final lastCard = _cards.last;
      final prev = lastCard.sourceText;
      final isContinuation = prev.isNotEmpty &&
          source.isNotEmpty &&
          (source.startsWith(prev) ||
              prev.startsWith(source) ||
              _commonPrefix(prev, source) >= 6);
      final stale = DateTime.now().millisecondsSinceEpoch - _lastPushAtMs > 2500;

      // 只有「已定稿 + 不是续写」才开新卡片。
      // `stale` 不单独开新句：它只用于放行「上一句漏了 final」的自愈，
      // 那种情况下文本必然也不是续写，上面的分支已经覆盖。
      isNewSentence = isFinal && lastCard.isFinal && !isContinuation;
      // ## v0.23.0：新句的部分结果先到，也必须开新卡
      //
      // 长对话真机实测：「第 1 行永远停在那一段话不动，第 2 行才是新的流式翻译」。
      // 根因就在这里：上一句已定稿，新句的**部分结果**（isFinal=false）先到，
      // 上面那条规则要求 isFinal 才开新卡 → 落到 else 分支去更新上一张卡片，
      // 而 `copyWith` 里 `translated.isEmpty ? card.translatedText : translated`
      // 把上一句的译文原样留着 → 那一行再也动不了。
      //
      // 上一张已定稿 + 文本不是续写 ⇒ 一定是新句，不管这次来的是不是 final。
      if (!isNewSentence && lastCard.isFinal && !isContinuation) {
        isNewSentence = true;
      }
      if (stale && !isContinuation) {
        // 长时间静默后又来了非续写内容：即使两侧都是部分结果，
        // 也一定已经换了话题（主侧漏发 final 的唯一自愈路径）。
        isNewSentence = true;
      }
    }

    setState(() {
      // v0.28.7：原地修订必须落在最后一张上（空闲隐藏会把索引清成 null，
      // 那时下面的兜底分支会追加新卡片 —— 校正就变成了多出一条）
      if (replaceLast && _cards.isNotEmpty) {
        _streamingCardIndex = _cards.length - 1;
      }
      if (isNewSentence) {
        // v0.40.6：新句子先进入「隐藏待播队列」，不直接顶掉当前卡片。
        //
        // 当前没有卡片（或当前卡片已逐字播完）时立即上屏并开始逐字揭示；
        // 否则先排队，等当前这句播完再切过去 —— 用户要求「不要一下蹦出
        // 一堆、也不要没看完就消失」。
        final incoming = _SentenceCard(
          sourceText: source,
          translatedText: translated.isEmpty ? '' : translated,
          isFinal: isFinal,
          isPlaceholder: translated.isEmpty,
          timestamp: timestamp,
          segmentId: segmentId,
        );
        if (_cards.isEmpty || _currentRevealDone) {
          _cards
            ..clear()
            ..add(incoming);
          _streamingCardIndex = 0;
          _sourceRevealedRunes = null;
          _translatedRevealedRunes = null;
          _stopRevealTimer();
        } else {
          _pendingQueue.add(incoming);
          if (_pendingQueue.length > _kMaxPendingQueue) {
            _pendingQueue.removeRange(
              0,
              _pendingQueue.length - _kMaxPendingQueue,
            );
          }
        }
      } else if (_streamingCardIndex != null &&
          _streamingCardIndex! < _cards.length) {
        // 更新最后一张流式卡片
        final card = _cards[_streamingCardIndex!];
        _cards[_streamingCardIndex!] = card.copyWith(
          sourceText: source,
          translatedText: translated.isEmpty ? card.translatedText : translated,
          isFinal: isFinal,
          isPlaceholder: translated.isEmpty,
          timestamp: timestamp,
        );
      } else {
        // 兜底：当流式索引无效时追加新卡片
        _cards.add(_SentenceCard(
          sourceText: source,
          translatedText: translated,
          isFinal: isFinal,
          isPlaceholder: translated.isEmpty,
          timestamp: timestamp,
        ));
        _streamingCardIndex = _cards.length - 1;
      }

      _lastPushAtMs = DateTime.now().millisecondsSinceEpoch;

      // 卡片数量上限：长对话里无限累积会把窗口顶到 800dp 上限，
      // 之后新卡片只能靠 ClipRect 裁掉，看起来像「字幕卡住不动」。
      // 超过上限时从最旧的丢，并把流式索引同步左移。
      if (_cards.length > _kMaxCards) {
        final drop = _cards.length - _kMaxCards;
        _cards.removeRange(0, drop);
        if (_streamingCardIndex != null) {
          _streamingCardIndex = (_streamingCardIndex! - drop).clamp(
            0,
            _cards.length - 1,
          );
        }
      }
    });

    // 卡片变化后立即触发窗口高度重算
    _scheduleResize();

    // v0.29.0：启动平滑逐字揭示（借鉴 Tomoru subtitle/stream.go）
    if (_cards.isNotEmpty) {
      final top = _cards.last;
      _beginReveal(top.sourceText, top.translatedText, top.isFinal);
    }

    // v0.19.0：每次收到字幕都重置「空闲自动隐藏」倒计时。
    // 流式过程中推送很密，计时器不断被重置，所以不会误清；
    // 只有真正说完（不再有新推送）后才会倒计时到期。
    _armIdleHideTimer();
  }

  // ---- v0.29.0：平滑逐字揭示控制器（借鉴 Tomoru subtitle/stream.go）----

  /// 开始 / 更新揭示：新到的字按「追赶速度」平滑放出来
  ///
  /// 规则（对齐 Tomoru 的 backlog pacing 思路）：
  /// - 全文变短（换句 / 被改写）→ 直接跳到全文（不倒退动画）；
  /// - 全文变长 → 已揭示的 rune 数保持不变，由 [_revealTick] 按速度追上新长度；
  /// - 定稿（isFinal）→ **v0.40.6：不再瞬间全量揭示**。
  ///
  /// ## v0.40.6 为什么改掉「定稿立即全亮」
  ///
  /// 用户真机反馈：「一下子蹦出一堆，然后又一下子消失」。旧实现在
  /// `isFinal == true` 时直接把 `_sourceRevealedRunes / _translatedRevealedRunes`
  /// 设成全文长度 —— 定稿那一拍整句瞬间铺满，紧接着下一句定稿又把它
  /// 顶掉，观感就是「蹦一串 → 没了」。
  ///
  /// 现在定稿也走逐字揭示，只是允许更快的追赶速度（[_kRevealCatchUpFinal]），
  /// 并且**已揭示的字不会因为新内容到来而倒退**（只增不减）。
  void _beginReveal(String source, String translated, bool isFinal) {
    _revealSourceFull = source;
    _revealTranslatedFull = translated;
    _revealIsFinal = isFinal;

    final srcRunes = source.runes.length;
    final tgtRunes = translated.runes.length;

    // 原文：只增不减（ASR 中间结果会改写前半段，变短时直接跳全量）
    final prevSrc = _sourceRevealedRunes;
    if (prevSrc == null) {
      // 首次：先只揭示首个字（如果本来就有内容），让「首字即出」成立
      _sourceRevealedRunes = srcRunes > 0 ? 1 : 0;
    } else if (srcRunes <= prevSrc) {
      _sourceRevealedRunes = srcRunes;
    }

    // 译文：只增不减
    final prevTgt = _translatedRevealedRunes;
    if (prevTgt == null) {
      _translatedRevealedRunes = tgtRunes > 0 ? 1 : 0;
    } else if (tgtRunes <= prevTgt) {
      _translatedRevealedRunes = tgtRunes;
    }

    _ensureRevealTimer();
  }

  /// 启动揭示帧定时器（仅在有未揭示文字时运行）
  void _ensureRevealTimer() {
    final srcFull = _revealSourceFull.runes.length;
    final tgtFull = _revealTranslatedFull.runes.length;
    final srcShown = _sourceRevealedRunes ?? 0;
    final tgtShown = _translatedRevealedRunes ?? 0;
    if (srcShown >= srcFull && tgtShown >= tgtFull) {
      _stopRevealTimer();
      return;
    }
    if (_revealTimer?.isActive ?? false) return;
    _lastRevealTick = DateTime.now();
    // v0.40.6：定稿用 45ms/字 的可读节奏，非定稿仍用 16ms 帧驱动追赶
    _revealTimer = Timer.periodic(
      _revealIsFinal ? _kRevealFinalTick : _kRevealTick,
      (_) => _revealTick(),
    );
  }

  void _stopRevealTimer() {
    _revealTimer?.cancel();
    _revealTimer = null;
  }

  /// 每帧推进揭示：按 backlog 大小动态提速，最多 _kRevealMaxPerTick 字
  ///
  /// v0.40.6：定稿（`_revealIsFinal`）改为「每 [_kRevealFinalTick] 一个字」
  /// 的固定可读节奏 —— 用户要求「一个字一个字地出，不要一下子蹦一大长串」。
  void _revealTick() {
    if (!mounted) {
      _stopRevealTimer();
      return;
    }
    final now = DateTime.now();
    final dtMs = now.difference(_lastRevealTick).inMilliseconds;
    _lastRevealTick = now;
    if (dtMs <= 0) return;

    final srcFull = _revealSourceFull.runes.length;
    final tgtFull = _revealTranslatedFull.runes.length;
    var srcShown = _sourceRevealedRunes ?? 0;
    var tgtShown = _translatedRevealedRunes ?? 0;

    // 定稿：按固定节奏逐字出（45ms/字），不追积压、不瞬间全亮
    if (_revealIsFinal) {
      if (srcShown < srcFull) {
        srcShown = (srcShown + _kRevealFinalStep).clamp(0, srcFull).toInt();
      }
      if (tgtShown < tgtFull) {
        tgtShown = (tgtShown + _kRevealFinalStep).clamp(0, tgtFull).toInt();
      }
      _sourceRevealedRunes = srcShown;
      _translatedRevealedRunes = tgtShown;
      setState(() {});
      _scheduleResize();
      if (srcShown >= srcFull && tgtShown >= tgtFull) {
        _stopRevealTimer();
        if (_pendingQueue.isNotEmpty) {
          _pumpPendingQueue();
        } else {
          // 队列播空：从「这一刻」开始算停留时间，而不是从推送到达时算
          _armIdleHideTimer();
        }
      }
      return;
    }

    // 追赶速度：积压越多越快，但单帧不超过 _kRevealMaxPerTick
    int stepFor(int backlog) {
      if (backlog <= 0) return 0;
      // 以 _kRevealCatchUp(85ms) 追平全部积压为目标
      final catchUpPerTick =
          (backlog * _kRevealTick.inMilliseconds / _kRevealCatchUp.inMilliseconds)
              .ceil();
      final step = catchUpPerTick.clamp(1, _kRevealMaxPerTick).toInt();
      return step > backlog ? backlog : step;
    }

    final srcStep = stepFor(srcFull - srcShown);
    final tgtStep = stepFor(tgtFull - tgtShown);
    if (srcStep > 0) srcShown += srcStep;
    if (tgtStep > 0) tgtShown += tgtStep;

    _sourceRevealedRunes = srcShown.clamp(0, srcFull).toInt();
    _translatedRevealedRunes = tgtShown.clamp(0, tgtFull).toInt();

    setState(() {});
    _scheduleResize();

    if ((_sourceRevealedRunes ?? 0) >= srcFull &&
        (_translatedRevealedRunes ?? 0) >= tgtFull) {
      _stopRevealTimer();
      if (_pendingQueue.isNotEmpty) {
        _pumpPendingQueue();
      } else {
        _armIdleHideTimer();
      }
    }
  }

  /// 从待播队列取下一条上屏（v0.40.6）
  ///
  /// 只有当前卡片逐字播完才会调用 —— 保证每条字幕都能完整显示，
  /// 不会被后来的新句瞬间顶掉。
  void _pumpPendingQueue() {
    if (_pendingQueue.isEmpty) return;
    if (!_currentRevealDone) return;
    final next = _pendingQueue.removeAt(0);
    setState(() {
      _cards
        ..clear()
        ..add(next);
      _streamingCardIndex = 0;
      _sourceRevealedRunes = null;
      _translatedRevealedRunes = null;
    });
    _scheduleResize();
    _beginReveal(next.sourceText, next.translatedText, next.isFinal);
    _armIdleHideTimer();
  }

  /// 把全文按「已揭示 rune 数」截断成当前应显示的文本
  String _revealedText(String full, int? revealedRunes) {
    if (revealedRunes == null) return full;
    final runes = full.runes.toList(growable: false);
    if (revealedRunes >= runes.length) return full;
    if (revealedRunes <= 0) return '';
    return String.fromCharCodes(runes.take(revealedRunes));
  }

  /// 重置空闲隐藏计时器（v0.19.0）
  ///
  /// 用户要求：「一段话说完之后，它那个字幕还是会留在那里，
  /// 我希望做一个超时，然后消失的那个限制」。
  ///
  /// v0.40.6：**还在逐字输出或有待播字幕时绝不隐藏**。
  /// 旧实现每次推送都重排倒计时，但定稿瞬间全亮后再无推送 → 6s 后
  /// 整块清空，用户观感就是「刚蹦出来一堆，然后又一下消失」。
  void _armIdleHideTimer() {
    _idleHideTimer?.cancel();
    if (_pendingQueue.isNotEmpty) return; // 还有字幕没播
    if (_cards.isNotEmpty && !_currentRevealDone) return; // 还在逐字输出
    final seconds = _settings.autoHideSeconds;
    if (seconds <= 0) return; // 0 = 永不自动隐藏
    _idleHideTimer = Timer(Duration(seconds: seconds), () {
      if (!mounted) return;
      if (_cards.isEmpty) return;
      // 到点时如果还有待播内容 / 正在逐字输出，继续等，不打断
      if (_pendingQueue.isNotEmpty || !_currentRevealDone) {
        _armIdleHideTimer();
        return;
      }
      debugPrint('[Overlay] idle hide after ${seconds}s (cards=${_cards.length})');
      setState(() {
        _cards.clear();
        _streamingCardIndex = null;
        _pendingSource = '';
        _pendingTranslated = '';
        _pendingFinal = false;
        _lastPushAtMs = 0;
        // v0.29.0：揭示状态一并清空（否则下一句会沿用上一句的已揭示字数）
        _sourceRevealedRunes = null;
        _translatedRevealedRunes = null;
        _revealSourceFull = '';
        _revealTranslatedFull = '';
        _revealIsFinal = false;
        _stopRevealTimer();
      });
      _scheduleResize();
    });
  }

  /// 改字号
  ///
  /// 先本地生效（用户立刻看到反馈），再通知主 App 持久化。
  /// 这样即使与主 App 的通信失败，本次窗口生命周期内手感也是对的。
  Future<void> _changeFont({required bool larger}) async {
    final next = larger ? _settings.withLargerFont : _settings.withSmallerFont;
    if (next == _settings) return;
    setState(() => _settings = next);
    _scheduleResize();
    await _sendCommand(
      larger ? OverlayCommand.fontIncrease : OverlayCommand.fontDecrease,
    );
  }

  /// 切换「行首图标显示 / 隐藏」
  ///
  /// 用户明确要求的按钮：控制每行左侧那两个小图标（麦克风 / 翻译符号）
  /// 是否显示。**不是**整行文字的显隐 —— 那一组开关在设置页里。
  ///
  /// 与字号同一套路：先本地生效（立刻看到反馈），再回主 App 持久化。
  Future<void> _toggleRowIcons() async {
    setState(() =>
        _settings = _settings.copyWith(showRowIcons: !_settings.showRowIcons));
    _scheduleResize();
    await _sendCommand(OverlayCommand.toggleRowIcons);
  }

  /// 循环透明度
  Future<void> _cycleOpacity() async {
    final next = _settings.withNextOpacity;
    setState(() => _settings = next);
    _scheduleResize();
    await _sendCommand(OverlayCommand.cycleOpacity);
  }

  /// 循环背景色
  ///
  /// 与字号 / 透明度同一套路：先本地生效（立刻看到反馈），
  /// 再通知主 App 持久化 + 广播。
  Future<void> _cycleBackground() async {
    final next = _settings.withNextBackground;
    if (next == _settings) return;
    setState(() => _settings = next);
    _scheduleResize();
    await _sendCommand(OverlayCommand.cycleBackground);
  }

  /// 切换双语字幕的上下顺序（原文在上 ↔ 译文在上）
  ///
  /// 与字号 / 透明度同一套路：先本地生效（立刻看到反馈），
  /// 再通知主 App 持久化 + 广播，保证窗口重建后顺序不会跳回去。
  Future<void> _toggleOrder() async {
    final next = _settings.order == SubtitleOrder.sourceFirst
        ? SubtitleOrder.targetFirst
        : SubtitleOrder.sourceFirst;
    setState(() => _settings = _settings.copyWith(order: next));
    _scheduleResize();
    await _sendCommand(OverlayCommand.toggleOrder);
  }

  // ================= v0.13.1：歌词式交互 =================

  /// 呼出控制栏，并在 5 秒无操作后自动收回
  ///
  /// 必须自动收回：字幕条是长期挂在别人 App 上面的，用户切去视频 App 后
  /// 不会再点它，常亮控制栏就是永久遮挡 —— 正是用户抱怨的「常显这个框」。
  void _showChrome() {
    _chromeTimer?.cancel();
    if (!_chromeVisible) {
      setState(() => _chromeVisible = true);
      _scheduleResize();
    }
    _chromeTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted) return;
      _hideChrome();
    });
  }

  void _hideChrome() {
    _chromeTimer?.cancel();
    if (!_chromeVisible) return;
    setState(() => _chromeVisible = false);
    _scheduleResize();
  }

  void _toggleChrome() {
    // [OverlayTap] 诊断埋点：区分「点击根本没进 Dart」和「进了但无可见变化」。
    // 两条日志必须成对出现，用户 logcat 里只看到前者才是原生侧吞了事件。
    debugPrint(
      '[OverlayTap] dart onTap hit (chromeVisible=$_chromeVisible '
      'running=$_serviceRunning cards=${_cards.length} '
      'streamingIdx=$_streamingCardIndex)',
    );
    if (_chromeVisible) {
      _hideChrome();
    } else {
      _showChrome();
    }
    debugPrint('[OverlayTap] dart onTap done (chromeVisible=$_chromeVisible)');
  }

  void _scheduleResize({bool force = false}) {
    // v0.16.3：`addPostFrameCallback` 只是把回调塞进队列，**不会主动调度新帧**。
    // 轮询兜底（_startResizePoll）与「设置值相同」分支都不会 setState，
    // 界面静止时根本没有下一帧 → 回调永远不执行 → 轮询等于摆设。
    // 必须显式 ensureVisualUpdate()，保证下一帧一定到来。
    WidgetsBinding.instance.addPostFrameCallback((_) => _applyResize(force: force));
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 算「这条字幕需要多高」，然后让原生把窗口收成同样高
  ///
  /// ## 为什么用 TextPainter 算，而不是量 RenderBox
  ///
  /// 窗口高度是**我们自己设的**。在窗口里量子树，量到的上限就是当前窗口高度：
  /// 窗口变小后内容被裁，量出来也跟着变小 → 永远长不回去（自锁）。
  /// TextPainter 只依赖「宽度 + 字号 + 行距」，与窗口高度无关，
  /// 所以既能变矮也能变高，两个方向都收敛。
  ///
  /// ## 卡片式渲染架构（v0.18.0）
  ///
  /// - 不再依赖实时 TextPainter 测高触发 resize，改为**数据驱动**：卡片列表变化 → 立即算总高 → 单次 resizeOverlayImmediate
  /// - 每张卡片 = 固定两行槽位（原文行 + 译文行），译文为空时渲染等高透明占位容器
  /// - 窗口高度 = 所有卡片高度之和，单调增长，避免重叠/抖动
  /// - 译文流式更新只替换内容，高度不变（超出预留由 maxLines+ellipsis 截断）
  Future<void> _applyResize({bool force = false}) async {
    if (!mounted) return;
    final mq = MediaQuery.maybeOf(context);
    if (mq == null) return;

    final widthDp = mq.size.width;
    if (widthDp <= 0) return;

    final desired = _computeTotalHeightDp(widthDp, mq.textScaler);
    final applied = _appliedWindowHeightDp;
    if (!force && applied != null && (desired - applied).abs() < 3.0) return;

    final now = DateTime.now();
    const minGap = Duration(milliseconds: 200);
    final sinceLast = now.difference(_lastResizeAt);
    if (!force && sinceLast < minGap) {
      _resizeRetryTimer?.cancel();
      _resizeRetryTimer = Timer(minGap - sinceLast, () {
        if (!mounted) return;
        unawaited(_applyResize());
      });
      debugPrint(
        '[OverlayResize] throttle defer ${sinceLast.inMilliseconds}ms '
        '-> want=${desired.round()}dp (chrome=$_chromeVisible cards=${_cards.length})',
      );
      return;
    }
    _resizeRetryTimer?.cancel();
    _lastResizeAt = now;
    _appliedWindowHeightDp = desired;

    try {
      if (force) {
        await overlay.FlutterScreenOverlay.resizeOverlayImmediate(
          widthDp.round(),
          desired.round(),
          true,
        );
        debugPrint(
          '[OverlayResize] immediate ${widthDp.round()}x${desired.round()}dp '
          '(chrome=$_chromeVisible cards=${_cards.length})',
        );
      } else {
        await overlay.FlutterScreenOverlay.resizeOverlay(
          widthDp.round(),
          desired.round(),
          true,
        );
        debugPrint(
          '[OverlayResize] applied ${widthDp.round()}x${desired.round()}dp '
          '(chrome=$_chromeVisible cards=${_cards.length})',
        );
      }
    } catch (e) {
      _appliedWindowHeightDp = null;
      debugPrint('[Overlay] resizeOverlay failed (will retry): $e');
    }
  }

  /// 计算所有卡片的总高度（dp）
  double _computeTotalHeightDp(double widthDp, TextScaler scaler) {
    const padH = _kPadH;
    final padTop = _chromeVisible ? _kPadTopChrome : _kPadTopPlain;
    final padBottom = _chromeVisible ? _kPadBottomChrome : _kPadBottomPlain;
    final iconSpace = _settings.showRowIcons ? _kIconW + _kIconGap : 0.0;
    final textWidth = widthDp - padH * 2 - iconSpace;

    double content = 0.0;

    if (_cards.isEmpty) {
      // 空状态：显示提示文本
      final mainFont = _settings.fontSize < 15 ? 15.0 : _settings.fontSize;
      content = _measure(
            _serviceRunning ? '等待语音输入…' : '翻译服务未运行',
            TextStyle(fontSize: mainFont, height: 1.3, fontWeight: FontWeight.w600),
            widthDp - padH * 2 - 22 - 8,
            1,
            scaler,
          ) +
          4.0 +
          _measure(
            _serviceRunning ? '字幕条已就绪 · 播放任何声音就会出现在这里' : '到主界面点开始即可出字幕',
            const TextStyle(fontSize: 11, height: 1.4),
            widthDp - padH * 2,
            1,
            scaler,
          );
    } else {
      // 累加所有卡片高度
      for (int i = 0; i < _cards.length; i++) {
        final card = _cards[i];
        content += _computeCardHeightDp(card, textWidth, scaler);
        if (i < _cards.length - 1) {
          content += _kCardGap;
        }
      }
    }

    final borderInset = _chromeVisible ? _kBorderInset : 0.0;
    final total = padTop +
        (_chromeVisible ? _kChromeH : 0.0) +
        content +
        padBottom +
        _kHeightSlack +
        _kShadowSlack +
        borderInset;
    return total.clamp(_minWindowHeightDp, _maxWindowHeightDp);
  }

  /// 该卡片是否为当前正在流式更新的最后一张（只有它参与揭示动画）
  bool _isLastCard(_SentenceCard card) =>
      _cards.isNotEmpty && identical(_cards.last, card);

  /// 计算单张卡片的高度（dp）
  double _computeCardHeightDp(_SentenceCard card, double textWidth, TextScaler scaler) {
    final sourceStyle = TextStyle(
      fontSize: _settings.fontSize,
      height: 1.35,
      fontWeight: FontWeight.w400,
    );
    final targetStyle = TextStyle(
      fontSize: _settings.fontSize,
      height: 1.35,
      fontWeight: FontWeight.w600,
    );

    // v0.29.0：高度按「当前已揭示的文本」算，窗口随揭示平滑长高，
    // 而不是一次跳到最终高度（否则首字时窗口就弹到满高，看起来像空框）。
    final shownSource = _isLastCard(card) ? _revealedText(card.sourceText, _sourceRevealedRunes) : card.sourceText;
    final shownTarget = _isLastCard(card) ? _revealedText(card.translatedText, _translatedRevealedRunes) : card.translatedText;

    // 原文行高度
    final sourceHeight = (_settings.showSource && shownSource.isNotEmpty)
        ? _measure(shownSource, sourceStyle, textWidth, _kMaxTextLines, scaler)
        : 0.0;

    // 译文行高度：有译文用实际高度，无译文且非最终且显示译文时预留占位高度
    double targetHeight = 0.0;
    if (_settings.showTarget) {
      if (shownTarget.isNotEmpty) {
        targetHeight = _measure(shownTarget, targetStyle, textWidth, _kMaxTextLines, scaler);
      } else if (!card.isFinal && card.isPlaceholder) {
        // 预留占位：按原文行数估算或最少 _kPlaceholderLines 行
        final sourceLines = _estimateLines(card.sourceText, sourceStyle, textWidth, scaler);
        final placeholderLines = sourceLines > _kPlaceholderLines ? sourceLines : _kPlaceholderLines;
        targetHeight = _measure(
          ' ' * placeholderLines, // 空白占位
          targetStyle,
          textWidth,
          placeholderLines,
          scaler,
        );
      }
    }

    double cardHeight = sourceHeight;
    if (sourceHeight > 0 && targetHeight > 0) {
      cardHeight += _kRowGap + targetHeight;
    } else if (targetHeight > 0) {
      cardHeight += targetHeight;
    }

    return cardHeight;
  }

  /// 两段文本的公共前缀长度（按 UTF-16 码元计）
  ///
  /// 只用于判断「这是同一句的又一次识别」而不是「换了一句」。
  /// ASR 滑动窗口会改写句子前半段，前缀长度是唯一稳定的相似度信号。
  static int _commonPrefix(String a, String b) {
    final n = a.length < b.length ? a.length : b.length;
    var i = 0;
    while (i < n && a.codeUnitAt(i) == b.codeUnitAt(i)) {
      i++;
    }
    return i;
  }

  /// 尾部滚动窗口：只保留最后 [maxLines] 行（v0.19.0）
  ///
  /// 用户要求「超过两行之后，它就会消失，然后重新继续流式传输」。
  /// 这里取的是**最后** maxLines 行而不是前 maxLines 行：
  /// 流式字幕的最新内容在末尾，截掉末尾等于「越翻译越看不到」。
  ///
  /// 行数没超时原样返回，不做任何改动（避免无谓的 substring 分配）。
  String _tailFitText(
    String text,
    TextStyle style,
    double maxWidth,
    int maxLines,
  ) {
    if (text.isEmpty || maxWidth <= 0 || maxLines <= 0) return text;
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: maxWidth);
    final metrics = tp.computeLineMetrics();
    if (metrics.length <= maxLines) {
      tp.dispose();
      return text;
    }
    // 第 (总行数 - maxLines) 行的顶部 y
    final startLine = metrics.length - maxLines;
    final dy = metrics[startLine].baseline - metrics[startLine].ascent;
    // x=0 取该行第一个字符的位置（TextPosition 落在行首）
    final pos = tp.getPositionForOffset(Offset(0, dy + 1));
    tp.dispose();
    if (pos.offset <= 0 || pos.offset >= text.length) return text;
    return text.substring(pos.offset);
  }

  /// 估算文本行数
  int _estimateLines(String text, TextStyle style, double maxWidth, TextScaler scaler) {
    if (text.isEmpty || maxWidth <= 0) return 1;
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: _kMaxTextLines,
      textDirection: TextDirection.ltr,
      textScaler: scaler,
    )..layout(maxWidth: maxWidth);
    final lines = tp.computeLineMetrics().length;
    tp.dispose();
    return lines > 0 ? lines : 1;
  }

  /// 单段文字在设定宽度/行数下需要的高度
  double _measure(
    String text,
    TextStyle style,
    double maxWidth,
    int maxLines,
    TextScaler scaler,
  ) {
    if (text.isEmpty || maxWidth <= 0) return 0;
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: maxLines,
      textDirection: TextDirection.ltr,
      textScaler: scaler,
    )..layout(maxWidth: maxWidth);
    final h = tp.height;
    tp.dispose();
    return h;
  }

  /// 请求主 App 停止服务（连悬浮窗一起收）
  ///
  /// ## v0.14.0：加本地兜底（用户实测「点停止没反应」）
  ///
  /// 旧实现只有一句 `await _sendCommand(stopService)`，把全部希望押在
  /// 主引擎回包上。现在先做**本地可见的停止**，再发命令：
  ///
  /// 1. 立刻收起控制栏、清空字幕、`_serviceRunning=false` —— 用户按下去
  ///    必须**当场看到变化**，这是可观测的最低判据；
  /// 2. 再发命令，让主侧真正停服务、关窗口；
  /// 3. 1.5s 后复查：如果窗口还活着且又有新字幕推上来，说明主侧没执行
  ///    （命令丢了 / `stopService()` 早退），打一条带分支结论的日志。
  ///    这条日志是下次定位根因的唯一线索，不要删。
  ///
  /// 不在这里 `closeOverlay()`：窗口生命周期归主侧 `OverlayController`
  /// 独占（历史 P1）。overlay 自己关窗会把承载本 State 的引擎拆掉，
  /// 后面任何 setState 都是 after-dispose。
  Future<void> _requestStop() async {
    debugPrint('[OverlayTap] stop: local fallback applied');
    _chromeTimer?.cancel();
    setState(() {
      _chromeVisible = false;
      _serviceRunning = false;
      _cards.clear();
      _streamingCardIndex = null;
      _pendingSource = '';
      _pendingTranslated = '';
      _pendingFinal = false;
      _lastPushAtMs = 0;
      // v0.29.0：揭示状态一并清空
      _sourceRevealedRunes = null;
      _translatedRevealedRunes = null;
      _revealSourceFull = '';
      _revealTranslatedFull = '';
      _stopRevealTimer();
    });
    _scheduleResize();

    await _sendCommand(OverlayCommand.stopService);

    // 复查：本地已清空，若又被推回字幕，就是主侧没执行停止。
    _stopProbeTimer?.cancel();
    _stopProbeTimer = Timer(const Duration(milliseconds: 1500), () {
      if (!mounted) return;
      final stuck = _serviceRunning || _cards.isNotEmpty;
      debugPrint(
        '[OverlayTap] stop probe: '
        '${stuck ? "主侧未执行停止（命令丢失或 stopService 早退）" : "已停"} '
        '(running=$_serviceRunning cards=${_cards.length})',
      );
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    debugPrint('[Overlay] Lifecycle state: $state');
  }

  @override
  Widget build(BuildContext context) {
    final bg = _settings.backgroundColor;

    // ## 为什么透明度不再套在整棵树上（v0.9.2）
    //
    // 旧实现是 `AnimatedOpacity(opacity: ...)` 包住整个 Container ——
    // 背景和文字一起变透明。用户把透明度调到 0.6 想「少挡点视线」，
    // 结果字也一起糊了，反而更看不清。
    //
    // 现在只让**背景色**带 alpha，文字 / 图标始终不透明：
    // 于是「几乎全透明底 + 清晰白字」成为可达状态，这才是字幕该有的形态。
    //
    // 边框用完全不透明的前景色（而不是半透明白）：即使背景调到 0.25，
    // 一圈清晰的描边也能让用户确认「窗口确实在屏幕上」——
    // 这正是本次要解决的「起来了但看不见」。
    // ## v0.13.1：歌词态 / 设置态
    //
    // 歌词态（默认）：无背景板、无边框、无控制栏、无阴影，只有文字本身。
    // 设置态（点一下）：半透明背景 + 描边 + 控制栏，5 秒无操作自动退回。
    //
    // 这样看视频时得到的是「像歌词一样贴在画面上的字」，
    // 而不是一块长期遮挡的矩形（用户原话：「这个框能不能给它消掉」）。
    final bgColor = _chromeVisible
        ? bg.background.withValues(alpha: _settings.opacity)
        : Colors.transparent;
    // 文字颜色：用户选了具体颜色就用它（白底直播选「纯黑」），
    // 选 auto 时回退到背景预设自带的前景色（旧行为不变）。
    final fg = _settings.textColor.color ?? bg.foreground;

    return Material(
      color: Colors.transparent,
      child: GestureDetector(
        // opaque：背景全透明时，普通命中测试会漏掉文字之间的空白，
        // 用户就「点不出」控制栏了。这一下点击是歌词态唯一入口。
        behavior: HitTestBehavior.opaque,
        onTap: _toggleChrome,
        child: Container(
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(14),
            // 框只属于设置态。歌词态连 1.5px 描边都不画 ——
            // 在深色视频画面上，一条描边依然肉眼可见，就不叫「消掉」了。
            border: _chromeVisible
                ? Border.all(color: fg.withValues(alpha: 0.55), width: 1.5)
                : null,
            boxShadow: _chromeVisible
                ? [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.35),
                      blurRadius: 12,
                      offset: const Offset(0, 4),
                    ),
                  ]
                : const [],
          ),
          // 歌词态**不能**带圆角裁剪：14dp 圆角会把第一行左上/右上角
          // 直接切掉，而歌词态顶部只有 4dp 内边距，切中的正是字，
          // 用户看到的就是「原文最上面被啃掉一块」。只在设置态裁。
          child: ClipRRect(
            borderRadius: BorderRadius.circular(_chromeVisible ? 14 : 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_chromeVisible) _buildControlBar(fg),
                // 保留 Flexible(loose)（原约束 42）：窗口比内容矮时，
                // 由 Text 的 maxLines + ellipsis 裁掉，绝不画出黄黑条纹。
                // 不用 Expanded：它会强制占满剩余高度，让垂直居中失真。
                Flexible(
                  fit: FlexFit.loose,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      // v0.18.1：窗口高度由 resize 异步下发，必然存在「内容已变高、
                      // 窗口还没长起来」的那一帧。旧实现让内容裸奔 —— RenderFlex
                      // 溢出既不裁剪、还会画出黄黑条纹，多张卡片互相叠画（真机截图
                      // 里 8/23/25/71 PIXELS 四条同时出现，就是每张卡片被压扁）。
                      //
                      // 结构说明：
                      // - SingleChildScrollView 给子项**无界高度** ⇒ 卡片按自然高度排，
                      //   绝不被压扁，也就不会溢出、不会画条纹；
                      // - ConstrainedBox(minHeight: 视口高) 保证空状态仍能垂直居中；
                      // - 超出视口的部分被 ScrollView 硬裁剪（宁缺半行，不重叠）；
                      // - physics 必须禁用：窗口高度最终等于内容高度，滚动永不必要，
                      //   允许滚动反而会抢走「点一下呼出控制栏」的 tap。
                      return SingleChildScrollView(
                        physics: const NeverScrollableScrollPhysics(),
                        clipBehavior: Clip.hardEdge,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            minHeight: constraints.maxHeight,
                          ),
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(
                              _kPadH,
                              _chromeVisible ? _kPadTopChrome : _kPadTopPlain,
                              _kPadH,
                              _chromeVisible
                                  ? _kPadBottomChrome
                                  : _kPadBottomPlain,
                            ),
                            child: _buildContent(fg),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 内容区：卡片列表（每卡片 = 一句对话：原文行 + 译文行）
  ///
  /// - 空状态：显示提示文本
  /// - 有卡片时：按时间顺序（旧→新）从上到下排列
  /// - 每张卡片固定两行槽位（原文+译文），译文为空时渲染等高透明占位
  /// - 上下顺序由 [OverlaySettings.order] 决定（原文在上 / 译文在上）
  /// - 窗口高度由 _computeTotalHeightDp 计算，resizeOverlayImmediate 单次下发
  Widget _buildContent(Color fg) {
    if (_cards.isEmpty) {
      // 空状态
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  _serviceRunning
                      ? Icons.graphic_eq_rounded
                      : Icons.pause_circle_outline_rounded,
                  size: 22,
                  color: fg,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    _serviceRunning ? '等待语音输入…' : '翻译服务未运行',
                    style: TextStyle(
                      color: fg,
                      fontSize: (_settings.fontSize < 15) ? 15.0 : _settings.fontSize,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              _serviceRunning
                  ? '字幕条已就绪 · 播放任何声音就会出现在这里'
                  : '到主界面点开始即可出字幕',
              style: TextStyle(
                color: fg.withValues(alpha: 0.72),
                fontSize: 11,
                height: 1.4,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      );
    }

    // 构建卡片列表
    final cardWidgets = <Widget>[];
    for (int i = 0; i < _cards.length; i++) {
      final card = _cards[i];
      cardWidgets.add(_buildSentenceCard(card, fg));
      if (i < _cards.length - 1) {
        cardWidgets.add(SizedBox(height: _kCardGap));
      }
    }

    // 按顺序排列（最旧在上，最新在下）
    // _cards 已按时间顺序存储（push 时 append），直接正序遍历即可
    //
    // v0.18.1 根因修复：**绝不能**给每张卡片套 Flexible。
    // Flexible 会让 N 张卡片去「平分」窗口当前高度，每张只分到 1/N；
    // 卡片内容又比 1/N 高 → 每张都 RenderFlex 溢出（真机截图里
    // BOTTOM OVERFLOWED BY 8/23/25/71 PIXELS 同时出现），
    // 而 RenderFlex 默认既不裁剪还会互相叠画，就是用户看到的文字重叠。
    //
    // 现在按自然高度向下排（Column 无 Flexible = 恒等于内容高度），
    // 窗口还没长起来的那一帧由外层 OverflowBox + ClipRect 兜住。
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.start,
      children: cardWidgets,
    );
  }

  /// 构建单张句子卡片：原文行 + 译文行（译文为空时渲染等高占位）
  Widget _buildSentenceCard(_SentenceCard card, Color fg) {
    final isLast = _isLastCard(card);
    // v0.29.0：最后一张卡片按揭示进度显示（平滑逐字出现）
    final shownSource = isLast
        ? _revealedText(card.sourceText, _sourceRevealedRunes)
        : card.sourceText;
    final shownTranslated = isLast
        ? _revealedText(card.translatedText, _translatedRevealedRunes)
        : card.translatedText;

    final showSource = _settings.showSource && shownSource.isNotEmpty;
    final showTarget = _settings.showTarget;

    final sourceRow = showSource
        ? _buildTextRow(
            text: shownSource,
            color: fg.withValues(alpha: 0.78),
            icon: Icons.mic_rounded,
            maxLines: _kMaxTextLines,
            accent: fg,
          )
        : null;

    // v0.29.0：未定稿译文略透明（preview 分级，借鉴 Tomoru）
    //
    // Tomoru 用 0.55 透明度渲染「还没确认的尾部」。这里整行未定稿用 0.78：
    // 不挡可读性，但用户一眼能看出「这行还在变，还没说完」；
    // 定稿后恢复完全不透明。
    final targetStyleColor = card.isFinal ? fg : fg.withValues(alpha: 0.78);
    final targetRow = showTarget
        ? _buildTextRow(
            text: shownTranslated.isEmpty && card.isPlaceholder
                ? '' // 占位时显示空文本，高度由 Text 的 maxLines+strut 维持
                : shownTranslated,
            color: targetStyleColor,
            icon: Icons.translate_rounded,
            maxLines: card.isPlaceholder ? _kPlaceholderLines : _kMaxTextLines,
            accent: fg,
            emphasize: true,
          )
        : null;

    // 占位时给译文行一个最小高度约束（透明容器）
    Widget buildTargetWithPlaceholder(Widget? row) {
      if (!showTarget) return const SizedBox.shrink();
      if (card.translatedText.isEmpty && card.isPlaceholder) {
        // 译文占位：渲染等高透明容器，高度由 _computeCardHeightDp 预留
        return ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 0),
          child: row,
        );
      }
      return row ?? const SizedBox.shrink();
    }

    final ordered = _settings.order == SubtitleOrder.targetFirst
        ? [buildTargetWithPlaceholder(targetRow), sourceRow]
        : [sourceRow, buildTargetWithPlaceholder(targetRow)];

    final rows = <Widget>[];
    for (final row in ordered) {
      if (row == null) continue;
      if (rows.isNotEmpty) rows.add(SizedBox(height: _kRowGap));
      rows.add(row);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: rows,
    );
  }

  /// 顶部控制栏
  ///
  /// 按钮分两类，行为有本质区别：
  ///
  /// - **本地可生效**：字号 ±、背景不透明度、背景色、上下顺序、原文/译文显隐。
  ///   仍然要发命令回主 App，只是不等回包也能立刻看到效果。
  /// - **必须回主 App 执行**：停止。
  ///   overlay 自己 closeOverlay 会拆掉自己的引擎。
  ///
  /// ## v0.14.0：删「切换位置」、加「原文/译文显隐」
  ///
  /// 位置按钮删掉：字幕条已经能原生拖动（`enableDrag`），拖动后由
  /// `OverlayService` 做屏幕边界 clamp，比「关窗重开换 gravity」直接得多；
  /// 而关窗重开必然丢一次字幕（重建后要等 requestSync 回包）。
  ///
  /// 显隐按钮成对存在，图标随状态反转（实心=显示中，划线=已隐藏）。
  /// 宽度账（最窄 320dp 屏 ⇒ 窗口 296dp）：横向 padding 6×2 + 状态点 18 +
  /// 间隔 6 + 8 个按钮 × 30 = 276dp，剩 20dp 留给标题的 Spacer。
  /// **再加按钮前必须先重算这里。**
  Widget _buildControlBar(Color fg) {
    return Container(
      height: _kChromeH,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        // 用前景色的极低 alpha 叠一层，让控制栏在当前背景上始终可分辨
        color: fg.withValues(alpha: 0.08),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(14)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // 窄屏（< 300dp）放不下标题：宁可不画这行装饰文字，
          // 也不能让 Row 溢出画黄黑条纹（本项目已被这个坑咬过两次）。
          final showTitle = constraints.maxWidth >= 300;
          // 状态指示：最后一张卡片已定稿显示绿色，否则显示强调色
          final isLastFinal = _cards.isNotEmpty && _cards.last.isFinal;
          return Row(
            children: [
              Container(
                width: 18,
                height: 3,
                decoration: BoxDecoration(
                  color: isLastFinal ? Colors.greenAccent : _accentOnBg(fg),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 6),
              if (showTitle)
                Expanded(
                  child: Text(
                    isLastFinal ? '实时翻译' : '识别中…',
                    style: TextStyle(
                      color: fg.withValues(alpha: 0.78),
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                )
              else
                const Spacer(),
              _buildIconButton(
                icon: Icons.text_decrease_rounded,
                onTap: () => _changeFont(larger: false),
                tooltip: '减小字号',
                enabled: _settings.canDecreaseFont,
                color: fg,
              ),
              _buildIconButton(
                icon: Icons.text_increase_rounded,
                onTap: () => _changeFont(larger: true),
                tooltip: '增大字号',
                enabled: _settings.canIncreaseFont,
                color: fg,
              ),
              _buildIconButton(
                icon: Icons.opacity_rounded,
                onTap: _cycleOpacity,
                tooltip: '背景不透明度（当前 ${(_settings.opacity * 100).round()}%）',
                color: fg,
              ),
              // 背景色：图标本身就用当前背景色填充，一眼看出点下去会变什么
              _buildIconButton(
                icon: Icons.palette_rounded,
                onTap: _cycleBackground,
                tooltip: '背景色（当前：${_settings.backgroundColor.label}）',
                color: fg,
                tint: _settings.backgroundColor.background,
              ),
              // 双语顺序：原文在上 / 译文在上
              _buildIconButton(
                icon: Icons.swap_vert_rounded,
                onTap: _toggleOrder,
                tooltip: '切换上下顺序（当前：${_settings.order.label}）',
                color: fg,
              ),
              // 行首图标显隐（用户点名要的「左边那两个小图标」开关）
              // 注意：只管图标，不动文字。整行文字的显隐在设置页里。
              _buildIconButton(
                icon: _settings.showRowIcons
                    ? Icons.label_outline_rounded
                    : Icons.label_off_outlined,
                onTap: _toggleRowIcons,
                tooltip: _settings.showRowIcons ? '隐藏行首图标' : '显示行首图标',
                color: fg,
                dim: !_settings.showRowIcons,
              ),
              _buildIconButton(
                icon: Icons.stop_circle_outlined,
                onTap: _requestStop,
                tooltip: '停止翻译',
                color: fg,
              ),
            ],
          );
        },
      ),
    );
  }

  /// 在当前前景色上挑一个「有辨识度的强调色」
  ///
  /// 深色背景配亮绿，亮色背景配深绿 —— 直接写死 `Colors.greenAccent`
  /// 在白底上会变成几乎看不见的浅绿。
  Color _accentOnBg(Color fg) {
    // 判断前景亮还是暗（fg 是「配好的文字色」，所以亮前景 ⇒ 深背景）
    final isLightFg = fg.computeLuminance() > 0.5;
    return isLightFg
        ? Colors.greenAccent.shade400
        : Colors.green.shade800;
  }

  Widget _buildIconButton({
    required IconData icon,
    required VoidCallback onTap,
    required String tooltip,
    bool enabled = true,
    Color? color,

    /// 图标底色（用于「背景色」按钮直观展示当前颜色）
    Color? tint,

    /// 「当前处于关闭态」：图标降到 45% 不透明度，仍然可点。
    ///
    /// 与 [enabled] 语义不同：`enabled=false` 是「点了也没用」（字号到顶），
    /// 这里只是「这个开关现在是关的」，用户随时能再点回来。
    bool dim = false,
  }) {
    final base = color ?? Colors.grey[300]!;
    var iconColor = enabled ? base : base.withValues(alpha: 0.3);
    if (dim && enabled) iconColor = iconColor.withValues(alpha: 0.45);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: BorderRadius.circular(6),
        child: SizedBox(
          // 30dp 而不是 Material 标准的 48dp：控制栏总高只有 34dp，
          // 8 个按钮必须挤进 296dp 的窄屏窗口（见 `_buildControlBar` 的宽度账）。
          // 触摸热区靠 InkWell 的父级 Row 撑开，实际点中率在真机上够用。
          width: 30,
          height: 30,
          child: Center(
            child: Container(
              width: 18,
              height: 18,
              decoration: tint == null
                  ? null
                  : BoxDecoration(
                      color: tint,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: iconColor.withValues(alpha: 0.8),
                        width: 1,
                      ),
                    ),
              child: Icon(
                icon,
                size: tint == null ? 17 : 12,
                color: iconColor,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 文本行（图标 + 内容）
  ///
  /// v0.13.0：移除了「原文 / 译文」文字标签（用户要求）。少一层 Column
  /// 之后这一行的高度就等于 `fontSize * 1.35 * maxLines`，可直接参与
  /// 窗口高度计算（见 `OverlayController.kOverlayHeightDpFor`）。
  ///
  /// [emphasize] 为 true 时加粗 + 不透明 —— 用于译文，让「哪一行是要读的」
  /// 一眼分明。这是去标签后唯一的区分手段，不要关掉。
  Widget _buildTextRow({
    required String text,
    required Color color,
    required IconData icon,
    required int maxLines,
    Color? accent,
    bool emphasize = false,
  }) {
    final accentColor = accent ?? color;
    final style = TextStyle(
      color: color,
      fontSize: _settings.fontSize,
      height: 1.35,
      fontWeight: emphasize ? FontWeight.w600 : FontWeight.w400,
      // v0.13.1：歌词态没有背景板，白字直接压在视频画面上。
      // 没有阴影时，白字落到浅色场景（雪、白墙、亮窗外）会彻底消失，
      // 用户又会判成「悬浮窗没了」。
      //
      // v0.23.0：阴影改由 [OverlaySettings.textShadow] 控制（默认开）。
      // 用户明确要求「把字幕加上阴影」，同时要能在个别场景关掉。
      shadows: _settings.textShadow
          ? const [
              Shadow(
                color: Color(0xE6000000),
                blurRadius: 6,
                offset: Offset(0, 1),
              ),
            ]
          : null,
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 行首图标可整体关掉（用户要的「左边那两个小图标」开关）。
        // 关掉时必须**完全不占宽度**：不画 Icon，也不留 SizedBox，
        // 否则正文右侧会白白少 20dp，看起来像被裁短了。
        if (_settings.showRowIcons) ...[
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Icon(
              icon,
              size: _kIconW,
              color: accentColor.withValues(alpha: 0.7),
            ),
          ),
          const SizedBox(width: _kIconGap),
        ],
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              // v0.19.0：用户要求「超过两行之后，它就会消失，然后重新继续
              // 流式传输」。语义是滚动窗口：只保留**最后** maxLines 行，
              // 让新流式内容始终可见（末尾省略号会把长句停在开头，看不到后面）。
              final display = _tailFitText(
                text,
                style,
                constraints.maxWidth,
                maxLines,
              );
              return Text(
                display,
                style: style,
                maxLines: maxLines,
                overflow: TextOverflow.ellipsis,
              );
            },
          ),
        ),
      ],
    );
  }
}