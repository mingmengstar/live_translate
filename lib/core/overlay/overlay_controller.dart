/// 悬浮窗控制器
///
/// 这是**主 App 侧唯一**允许操作悬浮窗的地方。
///
/// 为什么需要单独一层：
/// 1. `flutter_screen_overlay` 的 API 全部是静态方法且会抛 PlatformException，
///    散落在 UI 里会让「窗口没弹出来」这类问题极难定位。集中一层后，
///    每次失败都能拿到 `error.code`（例如 `SERVICE_START` = manifest 没声明
///    OverlayService），可以直接在界面上告诉用户原因。
/// 2. 悬浮窗开关必须和「服务是否运行」严格同步：服务启动 → showOverlay，
///    服务停止 → closeOverlay。放在 UI 的按钮回调里迟早会漏。
/// 3. 悬浮窗权限是 Android 的特殊权限（SYSTEM_ALERT_WINDOW），必须走
///    MainActivity 的 startActivityForResult 路径才能可靠拿到授权结果；
///    插件自带的 requestPermission 依赖 Activity 绑定，在 Service 场景不可靠。
///
/// ## v0.5.0：为什么「窗口不显示」修不掉（根因）
///
/// 旧实现有一个**致命的信任错误**：它把 `showOverlay()` 返回成功
/// 当成「窗口已经显示」，置 `_isShowing = true`。但读插件源码可知：
///
/// ```java
/// } else if (call.method.equals("showOverlay")) {
///     ...
///     try {
///         context.startService(intent);   // 只是「投递了一个 Intent」
///     } catch (Exception e) { ... }
///     result.success(null);              // ← 立刻返回成功
/// }
/// ```
///
/// `startService()` 成功**只代表系统接受了这个 Intent**。真正把 FlutterView
/// 挂到 WindowManager 上是在 `OverlayService.onStartCommand()` 里做的，
/// 而它可能在这里失败（全部被 catch 住、`stopSelf()`、**不通知 Dart 侧**）：
///
/// - `BadTokenException`：Activity 在服务启动瞬间被销毁（热启动常见）；
/// - `WindowManager$BadTokenException`：悬浮窗权限被系统临时收回；
/// - `FlutterEngineCache` 里的引擎被低内存回收（`engine == null` → 直接 stopSelf）；
/// - `startForeground()` 抛 `ForegroundServiceStartNotAllowedException`
///   （应用刚进后台，Android 12+ 的后台启动限制）。
///
/// 这些情况下的表现完全一致：**Dart 侧收到 success，屏幕上什么都没有**，
/// 而且 `_isShowing` 已经被置 true —— 之后每一次 `show()` 都走
/// `if (_isShowing) return success;` 直接短路，**永远不会重试**。
/// 用户只能杀进程重开。这就是「点开始没反应、点重新显示也没反应」的来源。
///
/// ### 修法
///
/// 用插件自己提供的 `isActive()`（原生侧读 `OverlayService.isRunning`）
/// 做**产物级确认**：`showOverlay()` 之后轮询它，只有真的 true 才算成功。
/// 这是唯一能区分「Intent 投递成功」和「View 真的挂上去了」的判据。
///
/// 轮询而不是单次查询的原因：`startService()` 是异步的，
/// `result.success` 返回时 `onCreate` 可能还没跑，立刻查必然是 false。
library live_translate.core.overlay.overlay_controller;

import 'dart:developer';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/services.dart';
import 'package:flutter_screen_overlay/flutter_screen_overlay.dart' as overlay;
import 'package:live_translate/core/overlay/overlay_settings.dart';

/// 悬浮窗显示结果
class OverlayShowResult {
  const OverlayShowResult({
    required this.ok,
    this.reason,
    this.code,
  });

  /// 是否成功显示
  final bool ok;

  /// 失败原因（可直接展示给用户）
  final String? reason;

  /// 机器可读的错误码，便于日志检索
  ///
  /// - `PERMISSION`：没有「显示在其他应用上层」权限
  /// - `SERVICE_START`：前台服务起不来（manifest / 后台启动限制）
  /// - `NOT_ATTACHED`：服务起来了但 FlutterView 没挂上窗口
  /// - `EXCEPTION`：其它异常
  final String? code;

  static const OverlayShowResult success = OverlayShowResult(ok: true);

  @override
  String toString() =>
      ok ? 'OverlayShowResult(ok)' : 'OverlayShowResult(fail: $code/$reason)';
}

/// 悬浮窗真实状态诊断快照（v1.1.0）
///
/// 原生侧 `MainActivity.diagnoseOverlay()` 用反射一次性读出「权限 / 服务 /
/// 窗口挂载 / 引擎缓存」四项，本类负责把它翻译成强类型。
///
/// ## 为什么所有字段都可空
///
/// `null` 在这里的含义是 **「读不到，未知」**，不是 false。原生侧反射失败
/// （插件类被裁剪 / 字段改名 / 非 Android 环境）时就返回 null，调用方必须
/// 按「无法确认」处理。
///
/// **绝不允许把 null 当成 `true`（已挂载）** —— 那正是历史 P0-A 的原始症状：
/// 界面上写着「已显示」，`dumpsys window` 里却一个窗口都没有。
///
/// 反过来，把 null 当成 `false`（未挂载）是**安全**的：最坏结果是多显示一次
/// 失败提示，不会让用户对着空屏幕等。
class OverlayDiagnostics {
  const OverlayDiagnostics({
    this.permissionGranted,
    this.serviceRunning,
    this.viewExists,
    this.viewAttached,
    this.windowManagerPresent,
    this.engineCached,
    this.sdkInt,
    this.viewWidth,
    this.viewHeight,
    this.viewVisible,
    this.viewAlpha,
    this.screenX,
    this.screenY,
    this.lpWidth,
    this.lpHeight,
    this.lpX,
    this.lpY,
    this.lpGravity,
    this.lpAlpha,
    this.lpFlags,
    this.lpType,
    this.screenWidthPx,
    this.screenHeightPx,
    this.renderBackend,
    this.renderAvailable,
    this.renderNonTransparentPx,
    this.renderSampledPx,
  });

  // ---- 几何字段（v0.12.1 新增）----
  //
  // ## 为什么需要这些
  //
  // 真机出现过「六项布尔全 true 但屏幕上看不见」。布尔值到此为止，
  // 无法再区分下面几种完全不同的成因，而它们的修法互不相同：
  //
  // | 观测 | 结论 |
  // |---|---|
  // | viewWidth/Height == 0 | 尺寸塌成 0，对齐后不可见 |
  // | lpY 为负 / screenY < 0 | 被 y 偏移推到屏幕外 |
  // | lpAlpha == 0 | 整窗透明 |
  // | viewVisible == false | 被隐藏 |
  // | lpWidth 远大于 screenWidthPx | dp 被重复换算，撑出可视区 |
  //
  // 全部可空：读不到就是「未知」，绝不猜。

  /// View 的实际像素宽（布局后的测量值）
  final int? viewWidth;

  /// View 的实际像素高
  final int? viewHeight;

  /// `view.visibility == VISIBLE`
  final bool? viewVisible;

  /// `view.alpha`
  final double? viewAlpha;

  /// View 左边缘在屏幕上的 x 像素
  final int? screenX;

  /// View 上边缘在屏幕上的 y 像素（负值/超出屏幕高度 = 跑出可视区）
  final int? screenY;

  /// WindowManager.LayoutParams.width（-1=MATCH_PARENT, -2=WRAP_CONTENT）
  final int? lpWidth;

  /// WindowManager.LayoutParams.height
  final int? lpHeight;

  /// WindowManager.LayoutParams.x
  final int? lpX;

  /// WindowManager.LayoutParams.y
  final int? lpY;

  /// WindowManager.LayoutParams.gravity
  final int? lpGravity;

  /// WindowManager.LayoutParams.alpha
  final double? lpAlpha;

  /// WindowManager.LayoutParams.flags
  final int? lpFlags;

  /// WindowManager.LayoutParams.type（2038 = APPLICATION_OVERLAY）
  final int? lpType;

  /// 屏幕物理宽度
  final int? screenWidthPx;

  /// 屏幕物理高度
  final int? screenHeightPx;

  // ---- 渲染像素探针（v0.12.2 新增）----
  //
  // ## 为什么几何还不够
  //
  // 几何只能证明「窗口的位置和尺寸合法」。真机上出现过完全合法的几何 +
  // `isAttachedToWindow=true`，但屏幕还是空的。那种情况下唯一还没被排除的
  // 可能就是：**View 挂上了，但里面一个像素都没画出来**。
  //
  // 插件 `OverlayService.java:167` 用的是
  // `new FlutterView(ctx, new FlutterTextureView(ctx))` —— 内部是
  // **TextureView**，内容由 View 树自己合成，所以 `getBitmap()` 能读到
  // Flutter 真实绘制的像素。数一遍非透明像素，就能把「看不见」一分为二：
  //
  // | 读数 | 结论 |
  // |---|---|
  // | `renderNonTransparentPx == 0` + `renderAvailable == true` | 画了，但全透明 |
  // | `renderNonTransparentPx == 0` + `renderAvailable == false` | Surface 没就绪（首帧没提交） |
  // | `renderNonTransparentPx > 0` | 内容确实画出来了 → 问题在遮挡/层级 |
  //
  // 全部可空：读不到就是「未知」，绝不猜。

  /// 渲染后端（`texture` / `none`）
  final String? renderBackend;

  /// `TextureView.isAvailable`（Surface 是否就绪）
  final bool? renderAvailable;

  /// 采样的 Bitmap 里「非透明」像素个数（alpha > 8）
  final int? renderNonTransparentPx;

  /// 采样的总像素数（分母，用于算比例）
  final int? renderSampledPx;

  /// **内容是否真的画出来了**（决定性判据）
  ///
  /// 三态，绝不把「读不到」当 `true`：
  /// - `true`：确实有非透明像素 → 内容在，看不见的原因只能是遮挡 / 层级
  /// - `false`：探针可用但一个非透明像素都没有 → **窗口空着**
  /// - `null`：没有 TextureView / 没采样到 / 读不到 → 未知
  ///
  /// ⚠️ 注意 `false` 的含义很强：它同时覆盖「全透明」和「Surface 没就绪」
  /// 两种成因。两者修法不同，所以调用方还要看 [renderAvailable]：
  /// - `renderAvailable == true` 且 0 像素 → 画了但透明
  /// - `renderAvailable == false` 且 0 像素 → 根本没画（首帧没提交）
  bool? get contentActuallyPainted {
    final n = renderNonTransparentPx;
    if (n == null) return null;
    // backend=none 表示压根没找到任何渲染表面，此时数字无意义。
    //
    // v0.12.5：渲染表面已从 TextureView 换成 SurfaceView（见插件
    // OverlayService），后端取值新增 'surface'。两者的数字来源不同：
    //   - texture：TextureView.getBitmap()（层内采样，受合成影响）
    //   - surface：FlutterJNI.getBitmap()（引擎自己栅格化的最后一帧，
    //              不受层合成影响，判据更强）
    // 两种都是可信的「内容有没有画出来」证据，因此都放行。
    if (renderBackend != null &&
        renderBackend != 'texture' &&
        renderBackend != 'surface') {
      return null;
    }
    final sampled = renderSampledPx;
    if (sampled != null && sampled <= 0) return null;
    return n > 0;
  }

  /// 渲染探针摘要（给 UI / logcat 一行）
  String get renderSummary {
    final parts = <String>[];
    parts.add('backend=${renderBackend ?? '?'}');
    parts.add('avail=${renderAvailable ?? '?'}');
    final n = renderNonTransparentPx;
    final s = renderSampledPx;
    if (n == null || s == null) {
      parts.add('pixels=?/?');
    } else if (s <= 0) {
      parts.add('pixels=$n/0');
    } else {
      final pct = (n * 100 / s).toStringAsFixed(1);
      parts.add('pixels=$n/$s($pct%)');
    }
    return parts.join(' ');
  }

  /// 几何是否显示「窗口落在可视区域内且非零尺寸」
  ///
  /// 这是一个**保守**判断：任何一项读不到就返回 null（未知），
  /// 不返回 true —— 免得又制造「界面说没问题、屏幕是空的」。
  bool? get geometryLooksVisible {
    final w = lpWidth;
    final h = lpHeight;
    final sw = screenWidthPx;
    final sh = screenHeightPx;
    if (w == null || h == null || sw == null || sh == null) return null;
    // MATCH_PARENT(-1) / WRAP_CONTENT(-2) 不算异常
    final wOk = w == -1 || w == -2 || (w > 0 && w <= sw * 2);
    final hOk = h == -1 || h == -2 || (h > 0 && h <= sh * 2);
    if (viewVisible == false) return false;
    if (lpAlpha != null && lpAlpha! <= 0.0) return false;
    final sy = screenY;
    if (sy != null && (sy >= sh || sy + (viewHeight ?? 0) <= 0)) return false;
    return wOk && hOk;
  }

  /// 几何摘要（给 UI / logcat 一行）
  String get geometrySummary {
    final parts = <String>[];
    parts.add('view=${viewWidth ?? '?'}x${viewHeight ?? '?'}');
    parts.add('lp=${lpWidth ?? '?'}x${lpHeight ?? '?'}@(${lpX ?? '?'},${lpY ?? '?'})');
    parts.add('grav=${lpGravity ?? '?'}');
    parts.add('screen=${screenWidthPx ?? '?'}x${screenHeightPx ?? '?'}');
    parts.add('pos=(${screenX ?? '?'},${screenY ?? '?'})');
    parts.add('vis=${viewVisible ?? '?'}');
    parts.add('alpha=${lpAlpha ?? '?'}');
    parts.add('type=${lpType ?? '?'}');
    return parts.join(' ');
  }

  /// 「显示在其他应用上层」权限是否真的授予（原生 `Settings.canDrawOverlays`）
  ///
  /// 注意：这是**系统真相**，比 `dumpsys package` 里的 `granted=true`
  /// （那只是 manifest 声明）可信。等价于 `appops get ... SYSTEM_ALERT_WINDOW`。
  final bool? permissionGranted;

  /// `OverlayService.isRunning` 是否为 true
  ///
  /// ⚠️ 这个字段在 `addView()` **之前**就被置 true，所以 true 只代表
  /// 「服务跑到了中途」，不代表窗口挂上了。判断挂载必须看 [viewAttached]。
  final bool? serviceRunning;

  /// `OverlayService.flutterView != null`（**弱判据**）
  ///
  /// ⚠️ 也不是「已挂载」的证据。实测插件源码：
  /// `OverlayService.java:167` 就 `new FlutterView(...)` 赋给该字段，
  /// 而真正的 `windowManager.addView()` 在第 264 行 —— 中间存在一个时间窗。
  ///
  /// 它的用途只有区分两种失败：
  /// - `false`：服务还没走到「建 View」这一步（多半死在引擎缓存 / 权限）
  /// - `true` 且 [viewAttached] 为 false：View 建了但 addView 失败（BadToken）
  final bool? viewExists;

  /// **强判据**：`flutterView.isAttachedToWindow`
  ///
  /// 这是唯一准确的挂载证据：
  /// - `addView()` 成功后才变 true；
  /// - `removeView()` / `detachOverlayView()` 后立刻变回 false。
  ///
  /// 判断「窗口到底在不在屏幕上」只能看这个字段。
  final bool? viewAttached;

  /// `OverlayService.windowManager != null`
  ///
  /// 辅助判据：为 false 说明服务连 WindowManager 都没拿到，
  /// 通常意味着 `onCreate` 早期就失败了。
  final bool? windowManagerPresent;

  /// `FlutterEngineCache` 里是否存在 `myCachedEngine`
  ///
  /// 为 false 时 `OverlayService.onCreate` 会走冷启动分支（约 5s），
  /// 或者直接 `stopSelf`（取决于插件版本）。这是「点了开始要干等很久」
  /// 和「窗口永远不出现」的常见原因。
  final bool? engineCached;

  /// 系统 SDK 版本（用于区分 Android 12+ 后台启动限制等分支）
  final int? sdkInt;

  /// 从原生返回的 Map 构造
  ///
  /// key 必须与 `MainActivity.diagnoseOverlay()` 写入的完全一致：
  /// `permissionGranted` / `serviceRunning` / `overlayViewExists` /
  /// `overlayViewAttached` / `windowManagerPresent` / `overlayEngineCached` /
  /// `sdkInt`。
  ///
  /// 类型转换刻意宽松（`bool` / `int` 两种原生类型都可能出现）：
  /// Platform Channel 传 `Boolean` 过来是 `bool`，传 `Integer` 是 `int`，
  /// 但某些 ROM / 插件版本会包装成 `String`，这里一并兜住。
  /// 任何不认识的值一律给 null，**不做猜测性默认**。
  factory OverlayDiagnostics.fromMap(Map<String, Object?> raw) {
    return OverlayDiagnostics(
      permissionGranted: _asBool(raw['permissionGranted']),
      serviceRunning: _asBool(raw['serviceRunning']),
      viewExists: _asBool(raw['overlayViewExists']),
      viewAttached: _asBool(raw['overlayViewAttached']),
      windowManagerPresent: _asBool(raw['windowManagerPresent']),
      engineCached: _asBool(raw['overlayEngineCached']),
      sdkInt: _asInt(raw['sdkInt']),
      // 几何字段：原生读不到就不传，这里自然得到 null（未知）
      viewWidth: _asInt(raw['viewWidth']),
      viewHeight: _asInt(raw['viewHeight']),
      viewVisible: _asBool(raw['viewVisible']),
      viewAlpha: _asDouble(raw['viewAlpha']),
      screenX: _asInt(raw['screenX']),
      screenY: _asInt(raw['screenY']),
      lpWidth: _asInt(raw['lpWidth']),
      lpHeight: _asInt(raw['lpHeight']),
      lpX: _asInt(raw['lpX']),
      lpY: _asInt(raw['lpY']),
      lpGravity: _asInt(raw['lpGravity']),
      lpAlpha: _asDouble(raw['lpAlpha']),
      lpFlags: _asInt(raw['lpFlags']),
      lpType: _asInt(raw['lpType']),
      screenWidthPx: _asInt(raw['screenWidthPx']),
      screenHeightPx: _asInt(raw['screenHeightPx']),
      // 渲染像素探针：原生没写这个 key 就是 null（未知）
      renderBackend: raw['renderBackend'] as String?,
      renderAvailable: _asBool(raw['renderAvailable']),
      renderNonTransparentPx: _asInt(raw['renderNonTransparentPx']),
      renderSampledPx: _asInt(raw['renderSampledPx']),
    );
  }

  static double? _asDouble(Object? v) {
    if (v is double) return v;
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v);
    return null;
  }

  static bool? _asBool(Object? v) {
    if (v is bool) return v;
    if (v is num) return v != 0;
    if (v is String) {
      final lower = v.toLowerCase();
      if (lower == 'true') return true;
      if (lower == 'false') return false;
    }
    return null;
  }

  static int? _asInt(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v);
    return null;
  }

  /// 是否**确证**窗口挂在屏幕上
  ///
  /// 三态语义，刻意不用 bool：
  /// - `true`：`viewAttached == true`
  /// - `false`：诊断可用且 `viewAttached == false`
  /// - `null`：诊断不可用 / 字段读不到 → 调用方自行决定退化判据
  bool? get isAttached => viewAttached;

  /// 给日志 / 界面用的一行摘要
  @override
  String toString() =>
      'OverlayDiagnostics(perm=$permissionGranted, service=$serviceRunning, '
      'viewExists=$viewExists, viewAttached=$viewAttached, '
      'wm=$windowManagerPresent, engine=$engineCached, sdk=$sdkInt, '
      'render={$renderSummary})';
}

/// 悬浮字幕条的高度（dp）
///
/// 需要容纳：顶部 34dp 控制栏 + 原文一行 + 译文一行 + 内边距。
/// 实际渲染内容超过这个高度时，overlay 侧会裁剪（maxLines + ellipsis），
/// 因此这里是「上限」而不是「精确值」。
/// 字号为默认值（16）时的字幕条高度基线（dp）
///
/// 真实高度由 [kOverlayHeightDpFor] 按字号算，这个常量只作为
/// 「默认字号下应该是多高」的参考值与兜底。
const double kOverlayHeightDp = 180.0;

/// 顶部停靠时为避开状态栏而额外让出的高度（dp）
///
/// ## 为什么必须让（真机实测）
///
/// 插件 `OverlayService.java:289` 把 `params.y` 的初值写死成
/// `-statusBarHeightPx()`，随后第 353 行 `moveOverlay(dx, dy, null)`
/// 用 `params.y = dpToPx(y)` **覆盖**它。我们在调用侧显式传了
/// `startPosition(0,0)` 来抵消双重 dp 换算（否则 dpr=4 时偏移会变成
/// -384px 把窗口推出屏幕），代价就是 `y` 变成 0 ——
/// 于是 gravity=`TOP` 时窗口顶边贴在**屏幕物理 0 点**，正好压住状态栏。
///
/// 窗口是 clickable flag，压住状态栏的直接后果是「从状态栏下拉通知」
/// 的手势被它吃掉。用户原话：「放到上面和那个状态栏重叠的，他根本就移不开」。
///
/// ## v0.13.1：26 → 40（真机实测修正，不要再凭经验估）
///
/// 旧值是按「常见状态栏 24~28dp」估的 26dp，真机上仍然压住状态栏。
/// 用**只读**命令读出来的这台机器实际值：
///
/// ```text
/// dumpsys window windows → StatusBar ... insetsSize=Insets{left=0, top=160, ...}
/// wm size     → 1440x3136
/// wm density  → 640          (densityDpi/160 = 4.0)
/// ```
///
/// 160px ÷ 4.0 = **40dp**，比估值大了 14dp —— 这就是「还是和状态栏冲突」
/// 的全部原因。40 是本机实测值；偏大只是往下挪一点，无副作用，宁可偏大。
const double kOverlayTopAvoidDp = 40.0;

/// 按字号计算字幕条的**初始**窗口高度（dp）
///
/// ## 为什么必须随字号变（真机截图里的 bug）
///
/// 旧实现是写死 180dp。而字号可调到 [OverlaySettings.maxFontSize] = 24，
/// 两行正文 × 2 行上限 × 1.35 行距 ≈ 130dp，再加控制栏 34dp、内边距 16dp
/// 就已经 180dp 打满 —— 24 号字真机直接画出
/// 「BOTTOM OVERFLOWED BY 49 PIXELS」的黄黑条纹。
///
/// ## v0.16.2：从「2 行 × 2 段」改成「与 overlay 上限一致」
///
/// 这里算的是**窗口创建时的初始高度**。它必须 >= overlay 侧
/// `_desiredWindowHeightDp()` 在同样内容下的结果，否则窗口一出生就比
/// 内容矮，`Column` + `Flexible(loose)` 只能裁 — 用户看到的就是
/// 「字幕一出就被切掉半行」，而且必须等 400ms 轮询补发 resize 才恢复。
///
/// overlay 侧单段上限是 `_kMaxTextLines = 2`（v0.19.0 起，用户要求原文/译文
  /// 各占两行）、行距 1.35、内边距 14/6/10、控制栏 34、描边 3、安全余量 3。
  /// 这里按同一套常量算，把「两段各 2 行」作为最坏情形 —— 初始窗口宁可高一点，
  /// 首帧落地后 `overlay` 会立刻用 TextPainter 的真实高度收敛下来。
double kOverlayHeightDpFor(double fontSize) {
  // 与 overlay 侧 `_desiredWindowHeightDp()` 常量逐一对齐：
  // 两段各 2 行（_kMaxTextLines）× 行距 1.35 + 段间 6
  // + 控制栏 34 + 上下内边距 16 + 描边 3 + 安全余量 3
  final content = fontSize * 1.35 * 2 * 2 + 6;
  final total = content + 34 + 16 + 3 + 3;
  // 下限 150dp：字号 12 时的空状态也要放得下；
  // 上限 620dp：与 overlay 侧 `_maxWindowHeightDp` 完全一致。
  // 两个值必须同步改，否则「初始窗口」与「收敛目标」会出现死循环拉扯。
  return total.clamp(150.0, 620.0);
}

/// 计算 `showOverlay(startPosition:)` 该传什么
///
/// - 非顶部：`(0, 0)`，把插件写死的 `-statusBarHeight` 偏移抵消掉
///   （否则 dpr=4 时会被 `dpToPx` 再乘一次，变成 -384px 推出屏幕）；
/// - 顶部：`(0, kOverlayTopAvoidDp)`，在抵消之后再往下挪一个状态栏高度。
///
/// ⚠️ 传给插件的 `startPosition` 是**逻辑 dp**：原生侧 `moveOverlay`
/// 内部只有一层 `dpToPx()`。这是本项目唯一允许出现 dp 字面量的地方，
/// 不要在这里预乘 dpr。
///
/// 抽成独立函数是为了让「首轮 showOverlay」和「自愈重开 showOverlay」
/// 强制走同一条计算 —— 两处手写字面量时，改一处漏一处会导致
/// 「第一次显示正常、自愈重开后位置突然跳一下」，极难排查（约束 30）。
overlay.OverlayPosition effectTopAvoidOffset(SubtitlePosition position) {
  if (position == SubtitlePosition.top) {
    return const overlay.OverlayPosition(0, kOverlayTopAvoidDp);
  }
  return const overlay.OverlayPosition(0, 0);
}

/// 悬浮字幕条左右各留的边距（dp）
const double kOverlaySidePaddingDp = 12.0;

/// 字幕条宽度上限（dp），平板上避免拉成一条超宽的横条
const double kOverlayMaxWidthDp = 720.0;

/// 确认窗口真的挂上去的轮询参数
///
/// ## 为什么从 1.6s 改成 12s（v0.9.1，P0）
///
/// 旧值是 200ms × 8 = 1.6s，依据是「`addView` 在引擎启动前就完成」。
/// 那个前提是**错的**，读插件 `OverlayService` 的实际顺序可知：
///
/// ```text
/// onCreate()        <- 这里才去 FlutterEngineCache 取引擎
///                     取不到就 createAndRunEngine(overlayMain)
///                     插件自己注释：cold-booting overlayMain (~5s)
/// onStartCommand()  <- 之后才 isRunning = true / addView()
/// ```
///
/// 也就是说：**引擎没预热成功时，`isRunning` 要等 5s 量级才会变 true**。
/// `warmUp()` 在 initialize 里是 `unawaited` 的，还可能因为进程被
/// 低内存回收而失效 —— 真机上「点开始后报 NOT_ATTACHED，但过几秒
/// 悬浮窗自己冒出来了」就是这个 1.6s 判早了。
///
/// 现在等 12s（300ms × 40）：宁可多转几圈圈，也不要误报失败。
/// 正常路径下第一轮 300ms 内就会命中 true，响应速度没有变差。
const Duration _kVerifyInterval = Duration(milliseconds: 300);
const int _kVerifyAttempts = 40;

class OverlayController {
  OverlayController._();

  static final OverlayController instance = OverlayController._();

  /// 与 MainActivity 通信的权限通道（复用已有实现，不新增原生代码）
  static const MethodChannel _permissionChannel =
      MethodChannel('live_translate/permissions');

  /// 悬浮窗是否已由本控制器显示（**仅为乐观标记**）
  ///
  /// 注意：这个字段**不能**作为「窗口真的在屏幕上」的依据，
  /// 它只用于短路重复调用。真正的判据永远走 [isActuallyActive]。
  /// 详见文件头「为什么窗口不显示修不掉」一节。
  bool _isShowing = false;

  /// 对外语义：最近一次 show 成功
  bool get isShowing => _isShowing;

  /// 并发保护：正在 show 的过程中再次调用 show 直接返回
  bool _showInFlight = false;

  /// 检查悬浮窗权限（不弹框）
  Future<bool> hasPermission() async {
    try {
      final granted =
          await _permissionChannel.invokeMethod<bool>('checkOverlayPermission');
      return granted == true;
    } on PlatformException catch (e) {
      log('[Overlay] 检查悬浮窗权限失败: $e', name: 'OverlayController');
      return false;
    } on MissingPluginException {
      // 单元测试 / 非 Android 环境
      return false;
    }
  }

  /// 请求悬浮窗权限（会跳到系统设置页）
  ///
  /// ## 为什么会「挂起等用户回来」（BUG-2 修复的关键）
  ///
  /// 旧实现发一次 `requestOverlayPermission` 就等返回值。但原生侧现在
  /// 的行为是「跳系统设置页 → 用户手动开开关 → 回 App 才复查」，
  /// 所以这里必须在**用户回来之后**再确认一次权限，否则会立刻拿到
  /// 一个「还没授权」的 false，把用户刚点开的开关判成失败。
  ///
  /// 做法：发起请求后轮询 [hasPermission]，最多等 60 秒。
  /// 这段时间 App 在后台，Dart 定时器依然会跑，回来就能立刻拿到 true。
  Future<bool> requestPermission() async {
    try {
      await _permissionChannel.invokeMethod<bool>('requestOverlayPermission');
    } on PlatformException catch (e) {
      log('[Overlay] 请求悬浮窗权限失败: $e', name: 'OverlayController');
      return false;
    } on MissingPluginException {
      return false;
    }

    // 原生侧已经授权（无需跳转）或刚跳转完：先查一次，省掉无谓等待
    if (await hasPermission()) return true;

    // 等用户去系统设置里打开开关再回来。
    //
    // 每 400ms 查一次（不重发请求），最多 60 秒：
    // - 400ms 足够快，用户一回来就能继续，不会觉得卡住；
    // - 不用 100ms：设置页期间 App 在后台，频繁跨通道调用没意义。
    const pollInterval = Duration(milliseconds: 400);
    const maxWait = Duration(seconds: 60);
    final deadline = DateTime.now().add(maxWait);

    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(pollInterval);
      if (await hasPermission()) {
        log('[Overlay] 用户已授予悬浮窗权限', name: 'OverlayController');
        return true;
      }
    }

    log(
      '[Overlay] 等待悬浮窗权限超时（${maxWait.inSeconds}s）',
      name: 'OverlayController',
    );
    return false;
  }

  /// 原生侧是否真的认为窗口活着
  ///
  /// 读的是插件 `OverlayService.isRunning`（同一进程的静态字段）。
  /// 这是**唯一**能区分「Intent 投递成功」与「View 真的挂上去了」的判据。
  Future<bool> isActuallyActive() async {
    try {
      return await overlay.FlutterScreenOverlay.isActive();
    } catch (e) {
      // 平台通道不可用（单元测试 / 非 Android）：保守返回 false，
      // 调用方会走「无法确认」分支，不会误报成功。
      log('[Overlay] isActive 查询失败: $e', name: 'OverlayController');
      return false;
    }
  }

  /// 悬浮窗的真实诊断快照（v1.1.0）
  ///
  /// ## 为什么 `isActuallyActive()` 还不够
  ///
  /// 读插件源码可知，`OverlayService.isRunning = true` 是在
  /// **`addView()` 之前** 就置上的（`OverlayService.java` 里紧跟
  /// `if (windowManager != null || flutterView != null) detachOverlayView();`
  /// 之后）。真正的失败分支（`BadTokenException` / 引擎不在缓存 /
  /// 通道未初始化 / WindowManager 拿不到）会把它改回 false 并 `stopSelf`，
  /// 但存在一个时间窗：`isRunning == true` 而窗口尚未成功挂上。
  ///
  /// 于是「先 waitUntilActive 命中 true → 报成功 → 屏幕上什么都没有」
  /// 这条路径在理论上是可能的，也是历史 P0-A 里最难自证的环节。
  ///
  /// 要彻底闭环，唯一可信的证据是「`WindowManager` 是否真的持有那个
  /// FlutterView」——这是插件没有暴露的私有字段。原生侧用反射读出来，
  /// 通过 `diagnoseOverlay` 一次性返回：
  ///
  /// - `permissionGranted`：`Settings.canDrawOverlays()`（系统真相）
  /// - `serviceRunning`：`OverlayService.isRunning`
  /// - `overlayViewAttached`：`flutterView != null`（**关键判据**）
  /// - `windowManagerPresent`：`windowManager != null`
  /// - `overlayEngineCached`：`FlutterEngineCache` 里是否有 `myCachedEngine`
  ///
  /// 任何一项读不到就给 null（未知），**绝不**把「读不到」当成「已挂载」：
  /// 那会重新制造「界面说已显示、屏幕上是空的」这个原始症状。
  ///
  /// 非 Android / 单元测试环境返回 null，调用方按「无法确认」处理。
  Future<OverlayDiagnostics?> diagnose() async {
    try {
      final raw = await _permissionChannel
          .invokeMapMethod<String, Object?>('diagnoseOverlay');
      if (raw == null) return null;
      return OverlayDiagnostics.fromMap(raw);
    } catch (e) {
      log('[Overlay] diagnoseOverlay 不可用: $e', name: 'OverlayController');
      return null;
    }
  }

  /// 窗口是否**确实**挂到了 WindowManager 上
  ///
  /// 优先级：原生 `viewAttached`（`isAttachedToWindow`，最强）
  /// → 退化到插件 `isActive()`。
  ///
  /// 退化不是「等价替代」：`isRunning` 可能先于 `addView` 变 true。
  /// 所以 [OverlayDiagnostics.viewAttached] 为 null（诊断通道不可用）时，
  /// 只能退回一个弱判据，并在日志里明确标注，便于真机上区分。
  Future<bool> isViewReallyAttached() async {
    final diag = await diagnose();
    if (diag != null && diag.viewAttached != null) {
      return diag.viewAttached!;
    }
    log(
      '[Overlay] 无法读取 overlayViewAttached，退化到 isRunning 判据'
      '（该判据可能先于 addView 变 true）',
      name: 'OverlayController',
    );
    return isActuallyActive();
  }

  /// 最近一次诊断快照（供 UI 展示，避免每帧都跨通道查询）
  OverlayDiagnostics? _lastDiagnostics;

  /// 最近一次诊断结果（可能为 null = 从未诊断 / 诊断不可用）
  OverlayDiagnostics? get lastDiagnostics => _lastDiagnostics;

  /// 刷新并缓存诊断快照
  ///
  /// 与 [diagnose] 的区别：这个方法会把结果存下来，供 UI 读写时不产生
  /// 额外的平台通道往返。返回 null 表示诊断不可用（非 Android / 测试环境）。
  Future<OverlayDiagnostics?> refreshDiagnostics() async {
    final diag = await diagnose();
    _lastDiagnostics = diag;
    return diag;
  }

  /// 诊断结论是否显示「窗口确实在屏幕上」
  ///
  /// 三态：
  /// - `true`：确证在屏幕上（`isAttachedToWindow == true`）
  /// - `false`：确证不在（诊断可用且挂载判据为 false）
  /// - `null`：诊断不可用，调用方需自行退化
  bool? get confirmedAttached => _lastDiagnostics?.viewAttached;

  /// 复查「我以为在显示」的窗口是否真的还在屏幕上
  ///
  /// ## 为什么需要这个
  ///
  /// [confirmedAttached] 只是**上一次**查询的快照。窗口可能在此之后被
  /// 系统回收（低内存 / 用户在最近任务里划掉 / ROM 清理后台），而这个类
  /// 不会收到任何通知 —— 于是 UI 会一直显示「已显示」，屏幕却是空的。
  /// 那正是 P0-B 的原始症状，只是换了个位置复现。
  ///
  /// 所以需要一个周期性的「对账」入口，由 `TranslationService` 的健康检查
  /// 调用（30s 一次，频率足够且不会造成通道压力）。
  ///
  /// 发现已脱离时会主动把 [isShowing] 置 false，让上层回到「未显示」，
  /// 用户可以点「重新显示」恢复。
  ///
  /// @return 是否仍然挂载
  Future<bool> verifyStillAttached() async {
    if (!_isShowing) return false;
    final attached = await isViewReallyAttached();
    if (!attached) {
      log(
        '[Overlay] 复查发现窗口已不在屏幕上（可能被系统回收），清除显示标记',
        name: 'OverlayController',
      );
      _isShowing = false;
    }
    return attached;
  }

  /// 预热是否已完成（成功或失败都算「已结束」）
  ///
  /// 为什么要记这个：`initialize()` 里是 `unawaited(warmUp())`，
  /// 用户可能在预热还没回来时就点了「开始」。此时直接 `showOverlay()`
  /// 会走 `OverlayService.onCreate` 的**冷启动分支**（约 5s），
  /// 体验上就是「点了开始要干等很久」。
  ///
  /// 所以 [show] 会先 await 这个 Future（带上限），确保引擎尽量是热的。
  Future<void>? _warmUpFuture;

  /// 预创建悬浮窗引擎（降低首次显示延迟）
  ///
  /// 失败不抛异常：这纯属性能优化，失败也不该阻断主流程。
  Future<void> warmUp() async {
    final existing = _warmUpFuture;
    if (existing != null) return existing;
    final future = _doWarmUp();
    _warmUpFuture = future;
    return future;
  }

  Future<void> _doWarmUp() async {
    try {
      await overlay.FlutterScreenOverlay.warmUp();
      log('[Overlay] 悬浮窗引擎预热完成', name: 'OverlayController');
    } catch (e) {
      // 预热失败不影响后续：showOverlay 会走冷启动分支。
      // 清掉记录，下次还有机会再试一次。
      _warmUpFuture = null;
      log('[Overlay] warmUp 失败（不影响功能）: $e', name: 'OverlayController');
    }
  }

  /// 计算字幕条的目标尺寸（dp）
  ///
  /// 宽度跟随屏幕但左右留边、并设上限，避免平板上一根超长横条；
  /// 拿到屏幕尺寸失败时（如单元测试）退化为固定值，不抛异常。
  ({double width, double height}) _targetSizeDp() {
    double screenWidthDp;
    try {
      final view = PlatformDispatcher.instance.views.first;
      screenWidthDp = view.physicalSize.width / view.devicePixelRatio;
    } catch (_) {
      // 无视图（测试环境）/ 异常：给一个常见手机宽度
      screenWidthDp = 400.0;
    }
    final width = (screenWidthDp - kOverlaySidePaddingDp * 2)
        .clamp(240.0, kOverlayMaxWidthDp);
    return (
      width: width,
      height: kOverlayHeightDpFor(OverlaySettingsStore.instance.current.fontSize),
    );
  }

  /// 显示悬浮字幕窗口
  ///
  /// 设计要点（都是踩过的坑，改动前请读完）：
  ///
  /// 1. **窗口尺寸必须是「字幕条」，不能用 matchParent 全屏**。
  ///    `showOverlay()` 的 height/width 会被 `OverlayService` 直接塞进
  ///    `WindowManager.LayoutParams`（`WindowSize.matchParent = -1` 即
  ///    MATCH_PARENT），**不经过 dp 换算**。全屏窗口 + `defaultFlag`
  ///    意味着整个屏幕都被这个悬浮窗盖住，所有触摸事件都会落在它身上，
  ///    用户回到任何 App 都点不动 —— 这是最容易被忽略的严重问题。
  ///    因此这里固定成一条居中的字幕条尺寸。
  ///
  /// 2. **尺寸要乘 devicePixelRatio**：LayoutParams 用的是像素，Dart 侧
  ///    算出来的是逻辑像素（dp）。不换算的话，在 3x 屏上字幕条会小到只剩
  ///    三分之一高度。
  ///
  /// 3. `defaultFlag`：不可获取焦点（不抢输入法），但**可以接收触摸**，
  ///    否则字幕条上的字号 / 透明度 / 关闭按钮全部点不动。
  ///    （`clickThrough` 会让触摸穿透，那样按钮也点不到，勿用。）
  ///
  /// 4. `enableDrag: false`：位置由设置里的 [SubtitlePosition] 决定，
  ///    避免用户误拖后与状态不一致。
  ///
  /// 5. `wakeScreen: false`：翻译是被动旁路，不该点亮锁屏。
  ///
  /// 6. **位置来自 `settings.position`**：`showOverlay()` 的 `alignment`
  ///    只在创建窗口时生效，`moveOverlay()` 只改 x/y 像素偏移、不改
  ///    gravity。所以「换位置」必然是一次关窗 + 开窗（见 [reposition]）。
  ///
  /// 7. **必须验证窗口真的挂上了**（v0.5.0）。见文件头注释。
  Future<OverlayShowResult> show({
    SubtitlePosition? position,
  }) async {
    // 已经在显示：不要盲目相信自己，向原生确认一次。
    // 原生说不在 → 说明窗口被系统回收了（低内存 / 后台限制），
    // 清掉乐观标记继续往下走，而不是短路返回一个假的成功。
    if (_isShowing) {
      if (await isViewReallyAttached()) {
        return OverlayShowResult.success;
      }
      log(
        '[Overlay] 本地标记为已显示，但窗口实际未挂载，重新创建',
        name: 'OverlayController',
      );
      _isShowing = false;
    }

    // 并发保护：连续点两次「开始」不该起两个窗口
    if (_showInFlight) {
      return const OverlayShowResult(
        ok: false,
        code: 'IN_FLIGHT',
        reason: '悬浮窗正在显示中，请稍候',
      );
    }
    _showInFlight = true;

    try {
      return await _showInternal(position);
    } finally {
      _showInFlight = false;
    }
  }

  Future<OverlayShowResult> _showInternal(SubtitlePosition? position) async {
    if (!await hasPermission()) {
      final granted = await requestPermission();
      if (!granted) {
        return const OverlayShowResult(
          ok: false,
          code: 'PERMISSION',
          reason: '未获得「显示在其他应用上层」权限',
        );
      }
    }

    // LayoutParams 收的是物理像素，这里把逻辑尺寸换算过去
    final dpr = PlatformDispatcher.instance.views.isEmpty
        ? 1.0
        : PlatformDispatcher.instance.views.first.devicePixelRatio;
    final size = _targetSizeDp();
    final effectivePosition =
        position ?? OverlaySettingsStore.instance.current.position;
    final alignment = effectivePosition.alignment;

    // 顶部停靠必须下移，否则窗口顶边贴在屏幕物理 0 点、压住状态栏。
    // 推导见 [kOverlayTopAvoidDp]；首轮与自愈重开强制共用这一个值。
    final startPosition = effectTopAvoidOffset(effectivePosition);

    try {
      await overlay.FlutterScreenOverlay.showOverlay(
        height: (size.height * dpr).round(),
        width: (size.width * dpr).round(),
        alignment: alignment,
        flag: overlay.OverlayFlag.defaultFlag,
        // ⚠️ 必须显式传 startPosition(0,0)，否则吃插件的双重 dp 换算 bug。
        //
        // 读 `OverlayService.java:236-237 / 303 / 391-395` 得到的完整链路：
        // ```java
        // int dy = startY == DEFAULT_XY ? -statusBarHeightPx() : startY;
        // params.y = -statusBarHeightPx();      // 242 行先写死
        // ...
        // moveOverlay(dx, dy, null);            // 303 行再覆盖一次
        // // moveOverlay 内部：
        // params.y = dpToPx(y);                 // 395 行
        // ```
        // `statusBarHeightPx()` 返回的**已经是物理像素**（getDimensionPixelSize），
        // 却在下游被 `dpToPx()` **再乘一次 density**。真机 dpr=4.0，
        // 于是设计上的 -96px 偏移实际变成 -384px，把字幕条整体推离可视区。
        //
        // 传 (0,0) 后：`dx=dy=0` → `dpToPx(0)=0` → 偏移归零，
        // 位置完全交给 gravity（topCenter / center / bottomCenter）决定。
        // 这不是「绕过问题」，而是把插件这个已知缺陷在调用侧抵消掉。
        startPosition: startPosition,
        // 显式指定通知可见性：插件原生侧 `WindowSetup.setNotificationVisibility`
        // 直接对传入值调 `name.equalsIgnoreCase(...)`，**没有 null 保护**。
        // 依赖 Dart 默认值虽然当前可用，但显式传参可以彻底排除
        // 「原生收到 null → NPE → onCreate 崩溃 → 静默 stopSelf」这条路径。
        visibility: overlay.NotificationVisibility.visibilitySecret,
        overlayTitle: '实时翻译正在运行',
        overlayContent: '字幕显示中，点字幕条上的按钮可调节',
        // v0.13.1：用户明确要求「可以移动」。
        // 原生 `OverlayService.onTouch` 在 `WindowSetup.enableDrag == false`
        // 时第一行就 return，所以不开这个开关拖动根本不生效。
        // 开了不会吃掉点击：ACTION_DOWN 恒 return false（不拦截），
        // 只有位移平方 > 25 才进入拖动分支。
        enableDrag: true,
        wakeScreen: false,
      );

      // ---- 关键：确认窗口真的挂上了 ----
      //
      // showOverlay 的 success 只代表 Intent 投递成功。这里轮询原生
      // 的 isRunning，只有真的 true 才敢报成功。
      var mounted = await _waitUntilActive();

      // ---- 自愈重试（v0.9.1）----
      //
      // 仍然有一个现实场景：先前的 `OverlayService` 实例卡在某种
      // 半死状态（isRunning 被上一次 failed addView 置成 false，
      // 但 Service 本身还活着）。此时 `startService` 只会触发
      // `onStartCommand` 的「先 detach 再重加」路径，有时并不会
      // 真正把 isRunning 拉回 true。
      //
      // 做法：彻底关一次再开一次。closeOverlay 对不存在的窗口是安全的。
      if (!mounted) {
        log(
          '[Overlay] 首轮未挂载，执行一次关窗重开自愈',
          name: 'OverlayController',
        );
        try {
          await overlay.FlutterScreenOverlay.closeOverlay();
        } catch (_) {
          // 关窗失败不影响重开
        }
        try {
          await overlay.FlutterScreenOverlay.showOverlay(
            height: (size.height * dpr).round(),
            width: (size.width * dpr).round(),
            alignment: alignment,
            flag: overlay.OverlayFlag.defaultFlag,
            // 与首轮完全一致（含 startPosition 抵消插件双重 dp 换算）。
            // 两条路径不一致时，自愈重开后位置会突然跳一次，极难排查。
            startPosition: startPosition,
            visibility: overlay.NotificationVisibility.visibilitySecret,
            overlayTitle: '实时翻译正在运行',
            overlayContent: '字幕显示中，点字幕条上的按钮可调节',
            enableDrag: true,
            wakeScreen: false,
          );
          mounted = await _waitUntilActive();
        } catch (e) {
          log('[Overlay] 自愈重开失败: $e', name: 'OverlayController');
        }
      }

      if (!mounted) {
        _isShowing = false;
        log(
          '[Overlay] showOverlay 返回成功，但窗口始终未挂载'
          '（OverlayService.isRunning=false）。'
          '常见原因：后台启动限制 / BadToken / 引擎被回收。',
          name: 'OverlayController',
        );
        return const OverlayShowResult(
          ok: false,
          code: 'NOT_ATTACHED',
          reason: '悬浮窗服务已启动，但窗口没有挂到屏幕上。'
              '请确认已授予「显示在其他应用上层」权限，'
              '并把 App 切回前台后重试',
        );
      }

      _isShowing = true;
      log(
        '[Overlay] 悬浮窗已显示 '
        '(${size.width.toStringAsFixed(0)}x${size.height.toStringAsFixed(0)}dp, dpr=$dpr)',
        name: 'OverlayController',
      );
      return OverlayShowResult.success;
    } on PlatformException catch (e) {
      _isShowing = false;
      final reason = _describePlatformError(e);
      log(
        '[Overlay] showOverlay 失败: code=${e.code} message=${e.message}',
        name: 'OverlayController',
      );
      return OverlayShowResult(ok: false, code: e.code, reason: reason);
    } catch (e) {
      _isShowing = false;
      log('[Overlay] showOverlay 异常: $e', name: 'OverlayController');
      return OverlayShowResult(
        ok: false,
        code: 'EXCEPTION',
        reason: '悬浮窗启动异常: $e',
      );
    }
  }

  /// 轮询「窗口真的挂上屏幕」，直到成立或超时
  ///
  /// 为什么需要轮询：`startService()` 是异步的，`showOverlay()` 的
  /// `result.success` 返回时 `OverlayService.onCreate()` 可能还没执行，
  /// 立刻查必然是 false（会误判成失败）。
  ///
  /// ## 为什么不再用 `isActuallyActive()`
  ///
  /// `isActive()` 读的是 `OverlayService.isRunning`，而它在
  /// `OverlayService.java:157` 就被置 true —— 比真正的
  /// `windowManager.addView()`（第 264 行）早了整整一百行。
  /// 拿它当判据的结果就是历史 P0-A：界面报「已显示」，屏幕上空的。
  ///
  /// 现在优先走原生 `viewAttached`（`View.isAttachedToWindow`）：
  /// 只有 addView 成功后才 true。诊断通道不可用（测试 / 非 Android）
  /// 时才退化到 `isActive()`，并在日志里标注。
  ///
  /// ⚠️ 每轮都会打一次平台通道往返。40 轮 × 300ms 是上限，
  /// 正常路径第一轮就命中，不会真的跑满。
  Future<bool> _waitUntilActive() async {
    for (var i = 0; i < _kVerifyAttempts; i++) {
      if (await _checkAttachedOnce()) return true;
      await Future<void>.delayed(_kVerifyInterval);
    }
    // 最后一轮：避免刚好在最后一次 delay 之后才就绪
    return _checkAttachedOnce();
  }

  /// 单次挂载检查，并顺手刷新诊断缓存
  Future<bool> _checkAttachedOnce() async {
    final diag = await diagnose();
    if (diag != null && diag.viewAttached != null) {
      _lastDiagnostics = diag;
      return diag.viewAttached!;
    }
    // 诊断不可用：记一次 null 快照（保持 UI 语义为「未知」），退化到弱判据
    _lastDiagnostics = diag;
    return isActuallyActive();
  }

  /// 关闭悬浮字幕窗口
  ///
  /// 刻意**不**做 `if (!_isShowing) return` 的短路：
  /// `_isShowing` 只是本对象的内存标记，而窗口可能已被系统回收、或
  /// 用户从最近任务划掉 App 后残留。此时标记是 true 但窗口其实没了，
  /// 短路就会让「本次的关闭意图」被忽略。`closeOverlay()` 在窗口不存在时
  /// 本身是安全的（插件里判断了 `OverlayService.isRunning`），代价很低。
  Future<void> hide() async {
    try {
      await overlay.FlutterScreenOverlay.closeOverlay();
    } catch (e) {
      // 关闭失败不影响后续流程：服务可能已被系统回收
      log('[Overlay] closeOverlay 失败: $e', name: 'OverlayController');
    } finally {
      _isShowing = false;
      // 清掉诊断缓存：窗口已经关了，再留着 true 会让 UI 显示「已显示」。
      // 这里刻意置 null（未知）而不是构造一个全 false 的快照 ——
      // 我们并没有真的去查，编一个假快照又回到 P0-B 的老路。
      _lastDiagnostics = null;
    }
  }

  /// 换一个位置显示（关窗 + 重开）
  ///
  /// ## 为什么必须关窗重开，而不是 moveOverlay
  ///
  /// 位置在 Android 侧是 `WindowManager.LayoutParams.gravity`
  /// （插件 `showOverlay()` 的 `alignment` 参数）。而
  /// `moveOverlay(x, y)` 只改 `params.x / params.y` —— 那是**相对当前
  /// gravity 的偏移**，改它不会把窗口从底部挪到顶部。
  ///
  /// 想换 gravity，插件没暴露对应接口，只能 `closeOverlay()` + `showOverlay()`。
  ///
  /// ## 代价可控（实测过源码，不是猜的）
  ///
  /// 看起来「关窗重开」很重，但：
  /// - `OverlayService.onDestroy()` 只做 `detachOverlayView()` 和
  ///   `stopSelf()`，**不会**把引擎从 `FlutterEngineCache` 里移除；
  /// - 所以下次 `showOverlay()` 拿到的还是同一个热引擎，
  ///   **不会**触发 overlayMain 冷启动（否则要等约 5s）。
  ///
  /// ## 但 widget 树会重建
  ///
  /// `detachOverlayView()` 会 `new FlutterView(...)`，
  /// 因此 `_OverlayScreenState` 是全新的 —— 字号、透明度、当前字幕都归零。
  /// 这正是 `overlay_screen.dart` 被写成「无状态渲染器」的原因：
  /// 它起来后会发 `requestSync` 向主 App 要回完整的当前状态。
  ///
  /// 因此本方法**只负责窗口**，不负责把设置推过去 ——
  /// 那是 `TranslationService` 在 `requestSync` 里做的事。
  ///
  /// ## 关窗是异步的
  ///
  /// `closeOverlay()` → `context.stopService()` → `onDestroy()` 也是异步的。
  /// 紧接着 `showOverlay()` 时，旧的 `onStartCommand` 可能还在跑，
  /// 插件会用 `windowManager != null || flutterView != null` 判断并先 detach
  /// 再重建，所以不会冲突；但**必须等一下**让 `isRunning` 回落，
  /// 否则新的验证会读到旧的 true 而误报成功。
  Future<OverlayShowResult> reposition(SubtitlePosition position) async {
    await hide();
    // 等原生侧窗口真的卸下来（最多 900ms），
    // 避免新窗口的验证读到旧窗口的残留状态。
    //
    // 用 isViewReallyAttached 而不是 isActuallyActive：`isRunning` 在
    // detach 之后才被置 false，但 `isAttachedToWindow` 在 removeView 的
    // 瞬间就变 false —— 后者更早，等待时间更短且不会误判。
    for (var i = 0; i < 3; i++) {
      if (!await isViewReallyAttached()) break;
      await Future<void>.delayed(_kVerifyInterval);
    }
    return show(position: position);
  }

  /// 把悬浮窗错误码翻译成用户能看懂的一句话
  ///
  /// `SERVICE_START` 是历史上最容易踩的坑：它几乎总是意味着
  /// `AndroidManifest.xml` 里少了 OverlayService 声明，或者前台服务类型
  /// 没声明 specialUse 权限。必须把这句话讲清楚，否则用户只会看到「失败」。
  String _describePlatformError(PlatformException e) {
    switch (e.code) {
      case 'PERMISSION':
        return '缺少「显示在其他应用上层」权限，请在系统设置中开启';
      case 'SERVICE_START':
        return '悬浮窗服务启动失败（通常是 APK 未声明 OverlayService '
            '或缺少前台服务权限，也可能是应用在后台被系统限制启动）';
      default:
        return '悬浮窗启动失败：${e.code}${e.message == null ? '' : ' / ${e.message}'}';
    }
  }
}