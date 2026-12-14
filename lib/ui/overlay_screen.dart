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
/// 这里的 `_fontSize` / `_opacity` / `_sourceText` **都不是权威值**，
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

class _OverlayScreenState extends State<OverlayScreen>
    with WidgetsBindingObserver {
  /// 当前字幕
  String _sourceText = '';
  String _translatedText = '';
  bool _isFinal = false;

  /// 服务是否在运行（主 App 推过来；用于决定是否显示「点击开始」提示）
  bool _serviceRunning = false;

  /// 显示设置（主 App 是权威，这里是快照）
  OverlaySettings _settings = const OverlaySettings();

  /// 数据监听订阅
  StreamSubscription<dynamic>? _dataSubscription;

  /// 防抖定时器（虽然主引擎已做 100ms 节流，这里再加一层保险）
  Timer? _debounceTimer;

  // ---- v0.13.1：歌词式外观 + 弹性窗口 ----
  //
  // 用户原话：「你这个框能不能给它消掉？就类似音乐软件上的歌词，
  // 点它那个字才显示一个透明的框，可以移动、可以设置，而不是常显这个框；
  // 而且这个框的大小是固定的吧？我要求是弹性的。」
  //
  // - [_chromeVisible]：背景板 + 控制栏是否出现。默认 false = 纯文字（歌词态）。
  //   点一下出现，5 秒无操作自动收回。
  // - [_desiredWindowHeightDp]：按文字精确算窗口该多高，再 `resizeOverlay` 下发。
  // - 拖动由原生 `enableDrag` 提供（见 overlay_controller 的 showOverlay）。
  bool _chromeVisible = false;
  Timer? _chromeTimer;

  /// 上一次已下发的窗口高度（dp）；null = 还没下发过
  double? _appliedWindowHeightDp;

  /// 下发节流。字幕 50ms 就来一次，不能每次都改窗口。
  DateTime _lastResizeAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 被节流吃掉的那次 resize 的补发定时器（v0.14.1）
  ///
  /// 旧实现是「节流窗口内直接 return」，那会把这次高度变化**永久丢弃**。
  /// 典型场景就是点一下呼出控制栏：高度只变一次，正好撞上 200ms
  /// 节流就直接没了 —— 窗口长不回去，控制栏被 Flexible 裁掉，
  /// 用户看到的就是「点了没反应 / 点开是空的」。
  Timer? _resizeRetryTimer;

  /// 点「停止」后的复查定时器（v0.14.0）
  ///
  /// 只用来打一条「主侧到底有没有执行停止」的日志，不改任何状态。
  /// 必须 dispose，否则窗口被回收后会对着已卸载的 State 跑一次回调。
  Timer? _stopProbeTimer;

  /// 遮挡轮询定时器（v0.16.0，用户点名要的「轮询检测有没有被遮挡」）
  ///
  /// 之前只有「文字到达」这一个入口会重算高度，于是：
  /// - 首字还没来 → 窗口偏矮，谁也不知道该长高；
  /// - 中途某次 resize 被节流吃掉 / resizeOverlay 抛了 → 之后再没有
  /// 窗口高度夹取范围（dp）。下限很小是因为歌词态可能只剩一行；
  /// 上限留足两段 × 六行 × 字号 24 的极端情况。
  ///
  /// v0.15.0：400 → 620。原来 400 在「两段各 5 行 + 控制栏」时会把
  /// 最后一行顶出窗口，表现就是用户截图里那种「译文底部被切掉半行」。
  /// 620 = 控制栏 40 + 2 × 6 行 × 24 × 1.35 + 内边距，覆盖到字号上限。
  static const double _minWindowHeightDp = 12.0;
  static const double _maxWindowHeightDp = 620.0;

  /// 单段文字最多显示几行（v0.14.1：2 → 4；v0.15.0：4 → 6）
  ///
  /// 原来是硬编码 2，长句被截成两行加省略号，用户看不到后半句译文。
  /// 现在放宽到 6 行，窗口高度仍由 TextPainter 按实际行数算，
  /// 并受 [_maxWindowHeightDp] 兜底，不会顶出黄黑条纹。
  static const int _kMaxTextLines = 6;

  // ---- v0.16.2：测量与渲染的**唯一**常量来源 ----
  //
  // 这些值同时被 `_desiredWindowHeightDp()`（算窗口高度）和
  // `build()` / `_buildControlBar()` / `_buildTextRow()`（真渲染）使用。
  // 历史上这些数字是两处各写一份字面量，任何一侧微调都会造成
  // 「算够了却仍裁掉半行」——用户反复反馈的文字显示不全就是这么来的。
  // **改这里就是改全部，不要再去写裸字面量。**
  static const double _kPadH = 14.0;
  static const double _kPadTopChrome = 6.0;
  static const double _kPadTopPlain = 4.0;
  static const double _kPadBottomChrome = 10.0;
  static const double _kPadBottomPlain = 6.0;
  static const double _kChromeH = 34.0;
  static const double _kIconW = 13.0;
  static const double _kIconGap = 7.0;
  static const double _kRowGap = 6.0;

  /// 渲染侧额外让出的高度余量（dp）
  ///
  /// TextPainter 与实际 Text 的双向字体回退不保证逐像素一致，
  /// 中文/日文全角标点的 ascent/descent 常比西文高。留 4dp 兜住这点误差
  /// ——半行字大约 8~12dp，4dp 不足以救整行，但足以让「最后一行刚好
  /// 卡在边界」的情况不再被 ellipsis 切掉。
  static const double _kHeightSlack = 4.0;

  /// 文本阴影向下延伸的高度（dp）
  ///
  /// `_buildTextRow` 给 Text 加了 `blurRadius: 6, offset: (0,1)`，
  /// 阴影实渲染会向下溢出约 7 逻辑像素 ≈ 3~4dp（随字号/缩放变化）。
  /// TextPainter 测高**不含阴影**，必须在总高度里显式补偿，
  /// 否则最后一行译文的阴影会被窗口底边裁掉，表现为「显示不全」。
  static const double _kShadowSlack = 4.0;

  /// 设置态描边被 BoxDecoration 向内吃掉的高度（1.5 × 2）
  static const double _kBorderInset = 3.0;
  String _pendingSource = '';
  String _pendingTranslated = '';
  bool _pendingFinal = false;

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
    _debounceTimer?.cancel();
    _chromeTimer?.cancel();
    _resizeRetryTimer?.cancel();
    _stopProbeTimer?.cancel();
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

    // 流式输出（非最终结果）高频到达，主引擎已 100ms 节流。
    // 这里不再加额外防抖，直接应用并强制 resize，保证窗口高度跟上文本增长，
    // 避免换行时文本重叠/挤压。
    // 最终结果（_pendingFinal=true）保留 50ms 防抖，避免定稿瞬间抖动。
    final isStreaming = !_pendingFinal;
    final sourceJustAppeared =
        _sourceText.isEmpty && _pendingSource.isNotEmpty;
    final targetJustAppeared =
        _translatedText.isEmpty && _pendingTranslated.isNotEmpty;

    _debounceTimer?.cancel();
    _debounceTimer = Timer(
      Duration(milliseconds: (isStreaming || sourceJustAppeared || targetJustAppeared) ? 0 : 50),
      () {
        if (!mounted) return;
        setState(() {
          _sourceText = _pendingSource;
          _translatedText = _pendingTranslated;
          _isFinal = _pendingFinal;
        });
        // 流式输出每次强制 resize，跳过 200ms 节流与 3dp 容差；
        // 首字/首译文到达也强制；仅最终结果走常规节流。
        _scheduleResize(force: isStreaming || sourceJustAppeared || targetJustAppeared);
      },
    );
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
      'running=$_serviceRunning src=${_sourceText.length} '
      'dst=${_translatedText.length})',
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
  /// ## v0.17.4：双通道 resize
  ///
  /// - 常规路径（`force=false`）：保留 200ms/3dp 节流、补发定时器，用于字号/透明度/控制栏等低频变化。
  /// - 即时路径（`force=true`）：**完全跳过节流/容差/补发**，直调原生 `resizeOverlayImmediate`。
  ///   由 `_applySubtitle` 收到字幕更新时触发，保证「一个字到达 = 一次扩高」。
  ///   解决首字不扩、重叠、抖动，绕过 Dart 侧所有容差机制。
  Future<void> _applyResize({bool force = false}) async {
    if (!mounted) return;
    final mq = MediaQuery.maybeOf(context);
    if (mq == null) return;

    final widthDp = mq.size.width;
    if (widthDp <= 0) return;

    final desired = _desiredWindowHeightDp(widthDp, mq.textScaler);
    final applied = _appliedWindowHeightDp;
    if (!force && applied != null && (desired - applied).abs() < 3.0) return;

    final now = DateTime.now();
    const minGap = Duration(milliseconds: 200);
    final sinceLast = now.difference(_lastResizeAt);
    if (!force && sinceLast < minGap) {
      // 节流窗口内：**不能直接 return**。
      //
      // 字幕高频推送时确实要节流，但「呼出控制栏」「字号变化」这类
      // **单次**高度变化走的是同一个入口。撞上节流就被丢掉，窗口永远
      // 长不回去，控制栏被 Flexible 裁掉 —— 表现就是「点了没反应」。
      // 改成延到窗口外补发，保证最后一次请求一定被执行。
      _resizeRetryTimer?.cancel();
      _resizeRetryTimer = Timer(minGap - sinceLast, () {
        if (!mounted) return;
        unawaited(_applyResize());
      });
      // [OverlayResize] 这个分支就是「点了控制栏但窗口没变高」的高发点：
      // 只要看到这条日志、后面却没有 applied，说明补发没跑到。
      debugPrint(
        '[OverlayResize] throttle defer ${sinceLast.inMilliseconds}ms '
        '-> want=${desired.round()}dp (chrome=$_chromeVisible)',
      );
      return;
    }
    _resizeRetryTimer?.cancel();
    _lastResizeAt = now;
    _appliedWindowHeightDp = desired;

    try {
      // 单位：原生 `resizeOverlay` / `resizeOverlayImmediate` 内部只有一层 `dpToPx()`，
      // 所以这里必须传**逻辑 dp**（MediaQuery / TextPainter 给的都是 dp）。
      // 千万别再乘 devicePixelRatio，否则会大 4 倍。
      if (force) {
        // v0.17.4: 即时路径 —— 绕过 Dart 侧所有节流/容差/补发
        await overlay.FlutterScreenOverlay.resizeOverlayImmediate(
          widthDp.round(),
          desired.round(),
          true,
        );
        debugPrint(
          '[OverlayResize] immediate ${widthDp.round()}x${desired.round()}dp '
          '(chrome=$_chromeVisible)',
        );
      } else {
        await overlay.FlutterScreenOverlay.resizeOverlay(
          widthDp.round(),
          desired.round(),
          true,
        );
        debugPrint(
          '[OverlayResize] applied ${widthDp.round()}x${desired.round()}dp '
          '(chrome=$_chromeVisible)',
        );
      }
    } catch (e) {
      // 窗口正好被回收时会抛。必须把已下发值清掉，否则下次相同高度会被
      // 「变化 < 3dp 就跳过」直接挡掉，窗口永远停在旧尺寸上。
      _appliedWindowHeightDp = null;
      debugPrint('[Overlay] resizeOverlay failed (will retry): $e');
    }
  }

  /// 按文字精确算窗口高度（dp）
  ///
  /// 这里的每个常量都必须与 `build()` / `_buildControlBar()` / `_buildTextRow()`
  /// 里的实际值**逐一对齐**，否则会差出半行来：
  /// 内边距 14/6/10（设置态）或 14/4/6（歌词态）、控制栏 34、
  /// 图标 13 + 间距 7（仅在 [OverlaySettings.showRowIcons] 开启时占宽）、两行之间 6。
  double _desiredWindowHeightDp(double widthDp, TextScaler scaler) {
    // 全部来自上面那组 `_k*` 常量：与真实渲染共用同一份定义。
    // 任何一侧想改尺寸，改常量即可，绝不会出现「量一套、画另一套」。
    const padH = _kPadH;

    final padTop = _chromeVisible ? _kPadTopChrome : _kPadTopPlain;
    final padBottom = _chromeVisible ? _kPadBottomChrome : _kPadBottomPlain;
    // 行首图标关掉后，正文可以左移并多吃 20dp 宽度 —— 必须与
    // `_buildTextRow()` 里真实的 SizedBox 宽度逐字对齐，否则会多留空白。
    final iconSpace = _settings.showRowIcons ? _kIconW + _kIconGap : 0.0;
    final textWidth = widthDp - padH * 2 - iconSpace;

    double content;

    if (_sourceText.isEmpty && _translatedText.isEmpty) {
      // 空状态：一行主信息（字号下限 15）+ 4 + 一行副信息（11）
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
      // 显隐必须参与高度计算，否则隐藏一行后窗口下方会留一条空白 ——
      // 用户会以为「字幕被裁了」，而这正是上一轮抱怨的形态。
      final source = (_sourceText.isEmpty || !_settings.showSource)
          ? 0.0
          : _measure(
              _sourceText,
              TextStyle(
                fontSize: _settings.fontSize,
                height: 1.35,
                fontWeight: FontWeight.w400,
              ),
              textWidth,
              _kMaxTextLines,
              scaler,
            );
      final target = (_translatedText.isEmpty || !_settings.showTarget)
          ? 0.0
          : _measure(
              _translatedText,
              TextStyle(
                fontSize: _settings.fontSize,
                height: 1.35,
                fontWeight: FontWeight.w600,
              ),
              textWidth,
              _kMaxTextLines,
              scaler,
            );
      content = source + target;
      if (source > 0 && target > 0) {
        content += _kRowGap;
      } else if (source > 0 &&
          target <= 0 &&
          _settings.showTarget &&
          !_isFinal) {
        // 预判预留（v0.17.7：1 行 → 3 行）：
        // 流式译文增长极快（首字后几十 ms 就能多行），只预留 1 行会导致
        // 窗口高度跟不上，出现重叠/裁切。改为预留 3 行，覆盖绝大多数
        // 中间态长度，配合 resizeOverlayImmediate 的即时扩高，彻底消除重叠。
        final threeLines = _measure(
          '国国国',
          TextStyle(
            fontSize: _settings.fontSize,
            height: 1.35,
            fontWeight: FontWeight.w600,
          ),
          textWidth,
          3,
          scaler,
        );
        content += _kRowGap + threeLines;
      }
    }

    // 安全余量 + 描边内缩 + 阴影溢出补偿：
    //
    // v0.16.2：余量常量统一到 `_kHeightSlack`（4dp），并在设置态
    // 额外补回 `_kBorderInset`（1.5dp 描边 × 2，BoxDecoration 向内吃）。
    // v0.17.7：新增 `_kShadowSlack`（4dp），覆盖 Text 阴影 `blurRadius:6, offset:(0,1)`
    // 向下溢出的部分。TextPainter 测高不含阴影，不补会导致最后一行译文阴影被裁。
    // 这三项都是「测量值 < 实际占用」的补偿，必须加，否则最后一行
    // 会被 ellipsis 切成半行 —— 用户截图里的「文字显示不全」正是这个。
    //
    // 注意顺序：先加真实内边距，再加补偿；补偿不能乘进任何 clamp，
    // 否则字号很大时会被 max 截掉而失效。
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
      _sourceText = '';
      _translatedText = '';
      _isFinal = false;
      _pendingSource = '';
      _pendingTranslated = '';
      _pendingFinal = false;
    });
    _scheduleResize();

    await _sendCommand(OverlayCommand.stopService);

    // 复查：本地已清空，若又被推回字幕，就是主侧没执行停止。
    _stopProbeTimer?.cancel();
    _stopProbeTimer = Timer(const Duration(milliseconds: 1500), () {
      if (!mounted) return;
      final stuck = _serviceRunning || _sourceText.isNotEmpty;
      debugPrint(
        '[OverlayTap] stop probe: '
        '${stuck ? "主侧未执行停止（命令丢失或 stopService 早退）" : "已停"} '
        '(running=$_serviceRunning src=${_sourceText.length})',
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
    final fg = bg.foreground;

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
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      _kPadH,
                      _chromeVisible ? _kPadTopChrome : _kPadTopPlain,
                      _kPadH,
                      _chromeVisible ? _kPadBottomChrome : _kPadBottomPlain,
                    ),
                    child: _buildContent(fg),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 内容区：原文 + 译文 / 空状态
  ///
  /// 上下顺序由 [OverlaySettings.order] 决定（原文在上 / 译文在上）。
  /// 两行都缺时显示空状态提示。
  ///
  /// ## v0.9.2：空状态必须是「一眼可见」的
  ///
  /// 旧空状态是一行 `Colors.grey[500]` 的小字。半透明深灰底 + 中灰字，
  /// 在深色内容背景上等于什么都没画 —— 用户据此判断「悬浮窗没显示」，
  /// 于是把整条链路（权限 / 前台服务 / 引擎 / 挂载校验）全部怀疑一遍。
  ///
  /// 现在空状态本身就承担「这是一条字幕条」的视觉声明：
  /// 大号图标 + 主信息 + 副信息，全部使用**当前预设的前景色**（不透明）。
  Widget _buildContent(Color fg) {
    if (_sourceText.isEmpty && _translatedText.isEmpty) {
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
                    // 字号跟随设置，但下限抬到 15：空状态是「窗口在不在」的
                    // 判据，太小就失去意义。
                    style: TextStyle(
                      color: fg,
                      fontSize: (_settings.fontSize < 15)
                          ? 15
                          : _settings.fontSize,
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

    // v0.13.0：不再渲染「原文 / 译文」两行文字标签。
    //
    // 用户明确要求「那两个字就不要了」——它们是纯装饰，却各自占掉一整行
    // 高度（fontSize * 0.65 的字号 + 行距）。去掉之后同一块窗口能多显示
    // 近一行正文，而且字号调到 24 时也不会再顶出
    // 「BOTTOM OVERFLOWED BY 49 PIXELS」的黄黑条纹。
    //
    // 靠什么区分哪行是译文：译文用了 w600 加粗 + 更高不透明度，
    // 左侧图标也不同（麦克风 = 原文，翻译符号 = 译文）。
    final sourceRow = (_sourceText.isEmpty || !_settings.showSource)
        ? null
        : _buildTextRow(
            text: _sourceText,
            color: fg.withValues(alpha: 0.78),
            icon: Icons.mic_rounded,
            maxLines: _kMaxTextLines,
            accent: fg,
          );

    // 译文用「提亮 + 加粗」而不是写死蓝色：
    // 写死 `Colors.blue[100]` 在纯白 / 琥珀背景下几乎不可见。
    final targetRow = (_translatedText.isEmpty || !_settings.showTarget)
        ? null
        : _buildTextRow(
            text: _translatedText,
            color: fg,
            icon: Icons.translate_rounded,
            maxLines: _kMaxTextLines,
            accent: fg,
            emphasize: true,
          );

    // 按用户设置的顺序排列；只存在一行时不用加分隔间距
    final rows = <Widget>[];
    final ordered = _settings.order == SubtitleOrder.targetFirst
        ? [targetRow, sourceRow]
        : [sourceRow, targetRow];
    for (final row in ordered) {
      if (row == null) continue;
      if (rows.isNotEmpty) rows.add(const SizedBox(height: _kRowGap));
      rows.add(row);
    }

    // ## 为什么每行都要包 Flexible(loose)
    //
    // 窗口高度是**固定**的（由 OverlayController 算好的 dp），而字号是
    // **用户可调**的（12~24）。旧实现把 rows 直接塞进 Column：字号 16 时
    // 勉强够，调到 24 就必然超出窗口高度 —— 真机截图里那条
    // 「BOTTOM OVERFLOWED BY 49 PIXELS」黄黑条纹就是它。
    //
    // Flexible(fit: loose) 允许子项**比固有高度更矮**，超出的部分由
    // Text 自己的 maxLines + ellipsis 裁掉。于是无论窗口多矮、字号多大，
    // 最坏情况是「少显示半行」，而不是画出调试条纹。
    //
    // ## v0.16.2：mainAxisAlignment 从 end 改成 start（关键）
    //
    // 旧值是 `MainAxisAlignment.end`（底部对齐）。窗口一旦比内容高
    // （启动首帧、轮询还没补发 resize、或某次 resize 失败），
    // Column 会把剩余空间全留在**顶部**；而窗口高度是硬的，
    // 于是被裁掉的就是**最上面那一行**。
    //
    // 用户看到的现象正是「原文第一行不见了 / 只看到译文」。
    // 改成 start 之后，多余空间留在底部，被裁的后果只是「底下多一块
    // 透明空白」，绝不吞掉已有的字。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.start,
      children: [
        for (final row in rows)
          Flexible(fit: FlexFit.loose, child: row),
      ],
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
          return Row(
            children: [
              // 状态指示
              Container(
                width: 18,
                height: 3,
                decoration: BoxDecoration(
                  color: _isFinal ? Colors.greenAccent : _accentOnBg(fg),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 6),
              if (showTitle)
                Expanded(
                  child: Text(
                    _isFinal ? '实时翻译' : '识别中…',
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
          child: Text(
            text,
            style: TextStyle(
              color: color,
              fontSize: _settings.fontSize,
              height: 1.35,
              fontWeight: emphasize ? FontWeight.w600 : FontWeight.w400,
              // v0.13.1：歌词态没有背景板，白字直接压在视频画面上。
              // 没有阴影时，白字落到浅色场景（雪、白墙、亮窗外）会彻底消失，
              // 用户又会判成「悬浮窗没了」。有背景板时阴影藏在板子后面，
              // 看不出来，所以无条件开着。
              shadows: const [
                Shadow(
                  color: Color(0xE6000000),
                  blurRadius: 6,
                  offset: Offset(0, 1),
                ),
              ],
            ),
            maxLines: maxLines,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}