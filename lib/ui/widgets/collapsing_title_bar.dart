/// 滚动收缩标题栏（v0.37.0）
///
/// 用户参照 LSposed 管理器给出的目标形态（图1/图2/图3）：
/// - 首屏：顶部留白 + 大号标题，内容与标题之间有呼吸感，不再逼仄；
/// - 向下滚动：大标题随内容一起上移，滑进顶部区域后**被毛玻璃模糊**
///   （图2 的「微微模糊」）；
/// - 滚过标题高度后：顶部稳定显示一条通栏毛玻璃压缩条（图3），
///   玻璃透明度与模糊强度随滚动进度从 0 渐升到 1。
///
/// ## 与 v0.36.0 固定玻璃条（`GlassTopBar`）的区别
///
/// 固定条把首屏内容整体往下顶、占掉一大块空间，用户反馈「靠太紧了，
/// 感觉很逼仄」。本组件首屏只有大标题，玻璃条只在滚过标题后才出现；
/// 且整层包 `IgnorePointer`，不拦截顶部区域的滚动手势，也不再把
/// 底下的按钮盖得点不到（ci_test #37 的 hit test 失败即源于旧固定条）。
library live_translate.ui.widgets.collapsing_title_bar;

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import 'package:live_translate/core/theme/app_theme.dart';

/// 大标题区高度（含标题、副标题与下方留白）
///
/// 滚动内容的顶部 padding 需要让出这么多，保证首屏首条内容
/// 出现在大标题下方（宿主直接引用本常量）。
const double kLargeTitleBarHeight = 124;

/// 滚动后全宽毛玻璃渐变覆盖高度（顶部大区域，不是窄导航条）。
const double kTopGradientBlurHeight = 188;

class CollapsingTitleBar extends StatefulWidget {
  const CollapsingTitleBar({
    super.key,
    required this.title,
    required this.child,
    this.subtitle,
    this.leading,
    this.trailing,
  });

  /// 大标题文本（滚过标题后也是压缩条的文案）
  final String title;

  /// 可选副标题（仅大标题态显示）
  final String? subtitle;

  /// 大标题左侧组件（如品牌图标），仅大标题态显示
  final Widget? leading;

  /// 大标题右侧组件（如模型状态徽章），仅大标题态显示。
  /// 整层在 `IgnorePointer` 内（保证滚动手势穿透），所以这里
  /// 不要放需要点击的组件。
  final Widget? trailing;

  /// 滚动内容（内部自带 Scrollable）。
  /// 顶部让位由宿主用 [kLargeTitleBarHeight] 做内容 padding 实现。
  final Widget child;

  @override
  State<CollapsingTitleBar> createState() => _CollapsingTitleBarState();
}

class _CollapsingTitleBarState extends State<CollapsingTitleBar> {
  double _offset = 0;

  bool _onScroll(ScrollNotification n) {
    if (n.metrics.axis != Axis.vertical) return false;
    final pixels = n.metrics.pixels.clamp(0.0, double.infinity).toDouble();
    // 1px 内的抖动不重建（惯性滚动末段的高频微动）。
    if ((pixels - _offset).abs() < 1.0) return false;
    setState(() => _offset = pixels);
    return false;
  }

  /// 0 = 未滚动（纯大标题），1 = 滚过标题高度（玻璃条完全显示）
  double get _progress =>
      (_offset / kLargeTitleBarHeight).clamp(0.0, 1.0).toDouble();

  @override
  Widget build(BuildContext context) {
    final colors = appColorsOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final progress = _progress;
    final titleTop = 47.0 - (31.0 * progress);
    final titleSize = 32.0 - (15.0 * progress);
    final subtitleOpacity = (1.0 - progress * 1.35).clamp(0.0, 1.0);
    final blurTint = isDark ? colors.scaffold : Colors.white;

    return Stack(
      children: [
        // 滚动内容铺满整屏；滚动偏移在这里监听。
        Positioned.fill(
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScroll,
            child: widget.child,
          ),
        ),

        // 滚动后全宽、较高的顶部虚化区域。
        //
        // 关键区别：
        // 1. 不再用 56dp 窄玻璃条，而是整个顶部 188dp 全宽参与 BackdropFilter；
        // 2. ShaderMask 的 dstIn 渐变让模糊强度沿纵向从顶部向下渐隐，
        //    不是把一层均匀半透明颜色铺在内容上；
        // 3. 不用 Opacity 包 BackdropFilter，避免离屏透明层让 backdrop
        //    采样不到后面的滚动内容；sigma 和底色 alpha 直接按滚动进度计算。
        if (progress > 0.002)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: SizedBox(
                height: kTopGradientBlurHeight,
                child: ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: (bounds) => LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: 0.88 * progress),
                      Colors.black.withValues(alpha: 0.76 * progress),
                      Colors.black.withValues(alpha: 0.34 * progress),
                      Colors.transparent,
                    ],
                    stops: const [0.0, 0.48, 0.76, 1.0],
                  ).createShader(bounds),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(
                      sigmaX: 22 * progress,
                      sigmaY: 22 * progress,
                    ),
                    child: Container(
                      height: kTopGradientBlurHeight,
                      color: blurTint.withValues(alpha: 0.30 * progress),
                    ),
                  ),
                ),
              ),
            ),
          ),

        // 只保留一个标题实例：随滚动上移、字号连续缩小。
        // 不再额外叠一行小标题，避免截图里出现双重/重影文字。
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: SizedBox(
            height: kLargeTitleBarHeight,
            child: Stack(
              children: [
                Positioned(
                  left: 20,
                  right: 20,
                  top: titleTop,
                  child: Row(
                    children: [
                      if (widget.leading != null && progress < 0.99) ...[
                        Opacity(opacity: 1 - progress, child: widget.leading!),
                        const SizedBox(width: 14),
                      ],
                      Expanded(
                        child: Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: colors.textPrimary,
                            fontSize: titleSize,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -1 + 0.5 * progress,
                          ),
                        ),
                      ),
                      if (widget.trailing != null && progress < 0.99)
                        Opacity(
                          opacity: 1 - progress,
                          child: widget.trailing!,
                        ),
                    ],
                  ),
                ),
                if (widget.subtitle != null && subtitleOpacity > 0.01)
                  Positioned(
                    left: 20,
                    right: 20,
                    top: titleTop + 43,
                    child: Opacity(
                      opacity: subtitleOpacity,
                      child: Text(
                        widget.subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 12,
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
}
