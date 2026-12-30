/// 滚动收缩标题栏（v0.37.6）
///
/// 形态参照 LSPosed 管理器：大标题居中；滚动后收成一条很矮的居中标题，
/// 顶部毛玻璃**自上而下连续衰减**（羽化过渡），没有可见分界线。
///
/// ## v0.37.6 修正（用户反馈「明显一条分界线」「要无级不要分层」）
///
/// 上一版用 6 层递减模糊带叠加，每层都有矩形硬边，累积后依然是一条
/// 明显分界。现改为**细条带连续插值**：
/// - 把模糊区切成 [kBlurStrips] 条 2dp 高的薄片；
/// - 每条薄片的 sigma 按纵向位置**连续**从强衰减到 0（不是 6 个台阶）；
/// - 薄片之间向下重叠 1dp，消除片间接缝。
///
/// 这样得到的不是「一块玻璃」，而是从清晰到模糊连续过渡的羽化边缘。
library live_translate.ui.widgets.collapsing_title_bar;

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import 'package:live_translate/core/theme/app_theme.dart';

/// 首屏大标题区高度（从状态栏下沿算起，供滚动内容做顶部让位）
const double kLargeTitleBarHeight = 68;

/// 折叠后的标题条高度（不含状态栏）——很矮
const double kCollapsedBarHeight = 42;

/// 羽化过渡带高度（标题条底边往下）
const double kBlurFadeHeight = 30;

/// 模糊薄片数量：越多过渡越连续（每条 1px~2dp）
const int kBlurStrips = 30;

class CollapsingTitleBar extends StatefulWidget {
  const CollapsingTitleBar({
    super.key,
    required this.title,
    required this.child,
    this.subtitle,
    this.trailing,
    this.statusBarHeight = 0,
  });

  final String title;
  final String? subtitle;

  /// 大标题右侧组件（如模型状态徽章），随滚动淡出
  final Widget? trailing;

  /// 状态栏高度（宿主用 `MediaQuery.paddingOf(context).top` 传入）。
  final double statusBarHeight;

  /// 滚动内容（内部自带 Scrollable）。
  final Widget child;

  @override
  State<CollapsingTitleBar> createState() => _CollapsingTitleBarState();
}

class _CollapsingTitleBarState extends State<CollapsingTitleBar> {
  double _offset = 0;

  bool _onScroll(ScrollNotification n) {
    if (n.metrics.axis != Axis.vertical) return false;
    final pixels = n.metrics.pixels.clamp(0.0, double.infinity).toDouble();
    if ((pixels - _offset).abs() < 1.0) return false;
    setState(() => _offset = pixels);
    return false;
  }

  double get _progress =>
      (_offset / kLargeTitleBarHeight).clamp(0.0, 1.0).toDouble();

  @override
  Widget build(BuildContext context) {
    final colors = appColorsOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final progress = _progress;
    final sb = widget.statusBarHeight;

    // 标题永远在安全区下方：大标题态 12dp，折叠后贴到 4dp。
    final titleTop = sb + 12.0 - (8.0 * progress);
    final titleSize = 26.0 - (11.0 * progress);
    final subtitleOpacity = (1.0 - progress * 1.8).clamp(0.0, 1.0);
    final tintBase = isDark ? colors.scaffold : Colors.white;

    final barBottom = sb + kCollapsedBarHeight;
    final blurBottom = barBottom + kBlurFadeHeight;

    // 薄片高度：固定 2dp，重叠 1dp 消除接缝
    const stripH = 2.0;
    final stripCount =
        ((blurBottom - 0) / stripH).ceil().clamp(1, kBlurStrips * 3);

    return Stack(
      children: [
        Positioned.fill(
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScroll,
            child: widget.child,
          ),
        ),

        if (progress > 0.002)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: SizedBox(
                height: blurBottom,
                child: Stack(
                  children: [
                    // ---- 细条带连续衰减的模糊（无级）----
                    // 每条薄片的 sigma 只取决于它在纵向的位置：
                    // 顶部最强（16），往下连续衰减到 0（羽化到底）。
                    // 用 pow 曲线让衰减是「平滑起步、尾部渐弱」，
                    // 视觉上就是连续的渐隐，而不是台阶。
                    for (var i = 0; i < stripCount; i++)
                      _blurStrip(
                        index: i,
                        stripH: stripH,
                        blurBottom: blurBottom,
                        barBottom: barBottom,
                        progress: progress,
                      ),

                    // ---- 极淡的底色，仅用于文字可读（不再盖住模糊）----
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            tintBase.withValues(alpha: 0.22 * progress),
                            tintBase.withValues(alpha: 0.14 * progress),
                            tintBase.withValues(alpha: 0.06 * progress),
                            tintBase.withValues(alpha: 0.0),
                          ],
                          stops: [
                            0.0,
                            barBottom / blurBottom,
                            0.9,
                            1.0,
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),

        // ---- 标题（始终在安全区下方，居中）----
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: SizedBox(
            height: sb + kLargeTitleBarHeight,
            child: Stack(
              children: [
                Positioned(
                  left: 16,
                  right: 16,
                  top: titleTop,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: colors.textPrimary,
                          fontSize: titleSize,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -1 + 0.5 * progress,
                        ),
                      ),
                      if (widget.trailing != null && progress < 0.99)
                        Positioned(
                          right: 0,
                          child: Opacity(
                            opacity: (1 - progress).clamp(0.0, 1.0),
                            child: widget.trailing!,
                          ),
                        ),
                    ],
                  ),
                ),
                if (widget.subtitle != null && subtitleOpacity > 0.01)
                  Positioned(
                    left: 20,
                    right: 20,
                    top: titleTop + 32,
                    child: Opacity(
                      opacity: subtitleOpacity,
                      child: Text(
                        widget.subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 11,
                          letterSpacing: 0.3,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 一条模糊薄片（v0.37.6）
  ///
  /// sigma 只由它在纵向的位置决定：标题条区域保持满强度，羽化带内
  /// 用 smoothstep 连续衰减到 0。薄片之间向下重叠 1dp 消除接缝，
  /// 叠出来的就是无级渐隐，而不是台阶。
  Widget _blurStrip({
    required int index,
    required double stripH,
    required double blurBottom,
    required double barBottom,
    required double progress,
  }) {
    final top = index * stripH;
    final t = (top / blurBottom).clamp(0.0, 1.0);
    final bodyEnd = barBottom / blurBottom;
    final double fall;
    if (t <= bodyEnd) {
      fall = 1.0;
    } else {
      final u = ((t - bodyEnd) / (1 - bodyEnd)).clamp(0.0, 1.0);
      fall = 1.0 - u * u * (3 - 2 * u);
    }
    final sigma = 16.0 * progress * fall;
    if (sigma <= 0.05) return const SizedBox.shrink();
    return Positioned(
      top: top,
      left: 0,
      right: 0,
      height: stripH + 1.0,
      child: ClipRect(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }
}
