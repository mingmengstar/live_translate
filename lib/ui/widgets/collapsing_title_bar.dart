/// 滚动收缩标题栏（v0.37.3）
///
/// 参照用户提供的 LSPosed 管理器形态：
/// - 首屏：顶部留白 + 居中大标题，内容在标题下方；
/// - 向下滚动：内容从顶部下方经过，顶部出现**渐变毛玻璃**（顶部最强，
///   向下渐隐到透明）；
/// - 顶部玻璃覆盖状态栏，不留未模糊的裸区。
///
/// ## v0.37.3 关键修复
///
/// 1. **渐变模糊失效**：v0.37.1 用 `ShaderMask(dstIn)` 包住 `BackdropFilter`。
///    `ShaderMask` 自身会插入一层 saveLayer，backdrop 在离屏层里采不到
///    后面滚动的内容，模糊直接消失，只剩一层淡色 —— 用户反馈「压根就没有
///    渐变模糊」。现改为：`BackdropFilter` 直接作用于裁剪区（不再包
///    ShaderMask），另在它**上层**叠一条纵向渐变蒙版做“向透明衰减”的
///    视觉过渡（蒙版颜色 = 页面背景色，从顶部不透明渐变到底部透明）。
/// 2. **标题被挖孔挡住**：v0.37.2 去掉了 `SafeArea` 顶部约束，标题又收缩到
///    top:12，正好落进状态栏/挖孔区。现标题**永不低于安全区下沿**，
///    收缩态也停在安全区下方。
/// 3. 三页顶部让位统一：内容首条一律在 `statusBarHeight + kLargeTitleBarHeight`
///    处开始，不再各页不同。
library live_translate.ui.widgets.collapsing_title_bar;

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import 'package:live_translate/core/theme/app_theme.dart';

/// 大标题区高度（从状态栏下沿算起）
const double kLargeTitleBarHeight = 100;

/// 顶部渐变模糊区高度（自屏幕顶端算起，含状态栏）
const double kTopGradientBlurHeight = 132;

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

  /// 大标题右侧组件（如模型状态徽章）
  final Widget? trailing;

  /// 状态栏高度（宿主用 `MediaQuery.paddingOf(context).top` 传入）。
  /// 模糊层从屏幕最顶端开始铺；标题与内容从安全区下沿开始排。
  final double statusBarHeight;

  /// 滚动内容（内部自带 Scrollable）。首条内容的顶部让位由宿主按
  /// `statusBarHeight + kLargeTitleBarHeight` 计算。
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

  /// 0 = 未滚动，1 = 滚过标题高度（顶部渐变模糊完全呈现）
  double get _progress =>
      (_offset / kLargeTitleBarHeight).clamp(0.0, 1.0).toDouble();

  @override
  Widget build(BuildContext context) {
    final colors = appColorsOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final progress = _progress;
    final sb = widget.statusBarHeight;
    final blurHeight = sb + kTopGradientBlurHeight;

    // 标题位置：安全区下沿起 18dp（大标题态）→ 收到安全区下沿起 8dp。
    // 永不低于 statusBar，避免被挖孔/状态栏挡住（v0.37.3 修复）。
    final titleTop = sb + 18.0 - (progress * 10.0);
    final titleSize = 30.0 - (11.0 * progress);
    final subtitleOpacity = (1.0 - progress * 1.4).clamp(0.0, 1.0);
    final pageBg = colors.scaffold;

    return Stack(
      children: [
        Positioned.fill(
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScroll,
            child: widget.child,
          ),
        ),

        // ---- 顶部渐变毛玻璃 ----
        // BackdropFilter **不被 ShaderMask 包裹**（否则糊不出来），
        // 直接作用于全宽顶部区域；另在上层叠一条页面底色的纵向渐变
        // 蒙版，形成“顶部实、往下渐隐到透明”的渐变模糊观感。
        if (progress > 0.002)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: SizedBox(
                height: blurHeight,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRect(
                      child: BackdropFilter(
                        filter: ImageFilter.blur(
                          sigmaX: 26 * progress,
                          sigmaY: 26 * progress,
                        ),
                        child: ColoredBox(
                          color: (isDark ? colors.scaffold : Colors.white)
                              .withValues(alpha: 0.22 * progress),
                        ),
                      ),
                    ),
                    // 渐变蒙版：用页面底色从顶部不透明到底部全透明，
                    // 让玻璃下半段自然融入内容。
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            pageBg.withValues(alpha: 0.92 * progress),
                            pageBg.withValues(alpha: 0.72 * progress),
                            pageBg.withValues(alpha: 0.30 * progress),
                            pageBg.withValues(alpha: 0.0),
                          ],
                          stops: const [0.0, 0.42, 0.72, 1.0],
                        ),
                      ),
                    ),
                    // 底部收边：一条极淡的分隔线，界定模糊区下沿
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: Container(
                        height: 1,
                        color: colors.divider
                            .withValues(alpha: 0.45 * progress),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),

        // ---- 标题（始终在安全区下方）----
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
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Center(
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
                          opacity: (1 - progress).clamp(0.0, 1.0),
                          child: widget.trailing!,
                        ),
                    ],
                  ),
                ),
                if (widget.subtitle != null && subtitleOpacity > 0.01)
                  Positioned(
                    left: 20,
                    right: 20,
                    top: titleTop + 42,
                    child: Opacity(
                      opacity: subtitleOpacity,
                      child: Center(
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
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
