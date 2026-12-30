/// 滚动收缩标题栏（v0.37.5）
///
/// 形态参照 LSPosed 管理器：大标题居中，滚动后收成一条很矮的居中标题，
/// 顶部毛玻璃向下**羽化渐隐**，不是一刀切的玻璃板。
///
/// ## v0.37.5 修正（用户反馈「还是太高」「边缘太锐利，别人的有羽化效果」）
///
/// 1. **更矮**：折叠态只留 `状态栏 + 44dp`，标题距顶部约 4dp。
/// 2. **羽化边缘**：单层 `BackdropFilter` 在矩形边界处会硬切，看着就是
///    一块玻璃板。这里改成**多层递减的模糊带**：从顶到底铺 6 条高度
///    依次递减的模糊区，sigma 也从强到弱，越靠下模糊越轻 —— 累积起来
///    就成了自上而下渐弱的羽化过渡（LSPosed 的 AGSL 着色器也是这个
///    思路：沿纵向用 smoothstep 把模糊半径衰减到 0）。
library live_translate.ui.widgets.collapsing_title_bar;

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import 'package:live_translate/core/theme/app_theme.dart';

/// 首屏大标题区高度（从状态栏下沿算起，供滚动内容做顶部让位）
const double kLargeTitleBarHeight = 82;

/// 折叠后的标题条高度（不含状态栏）——很矮
const double kCollapsedBarHeight = 44;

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

    // 标题永远在安全区下方：大标题态 14dp，折叠后贴到 4dp。
    final titleTop = sb + 14.0 - (10.0 * progress);
    final titleSize = 28.0 - (12.0 * progress);
    final subtitleOpacity = (1.0 - progress * 1.6).clamp(0.0, 1.0);
    final tintBase = isDark ? colors.scaffold : Colors.white;
    final barBottom = sb + kCollapsedBarHeight;

    // 羽化带宽：从标题条底边再往下 26dp 逐渐消失。
    const feather = 26.0;
    final blurBottom = barBottom + feather;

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
                    // ---- 多层羽化模糊带 ----
                    // 每层从顶部开始，高度递减、sigma 递减。
                    // 累积效果：顶部最模糊，越往下越轻，到最底一层完全
                    // 消失 —— 边缘是“羽化”出来的，不是硬切。
                    for (var i = 0; i < 6; i++)
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        height: barBottom + feather * (1 - i / 6),
                        child: ClipRect(
                          child: BackdropFilter(
                            filter: ImageFilter.blur(
                              sigmaX: (16 - i * 2.4) * progress,
                              sigmaY: (16 - i * 2.4) * progress,
                            ),
                            child: const SizedBox.expand(),
                          ),
                        ),
                      ),

                    // ---- 底色渐变（保证文字可读 + 掩饰硬边）----
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            tintBase.withValues(alpha: 0.30 * progress),
                            tintBase.withValues(alpha: 0.22 * progress),
                            tintBase.withValues(alpha: 0.10 * progress),
                            tintBase.withValues(alpha: 0.0),
                          ],
                          stops: [
                            0.0,
                            barBottom / blurBottom,
                            0.88,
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
                    top: titleTop + 36,
                    child: Opacity(
                      opacity: subtitleOpacity,
                      child: Text(
                        widget.subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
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
