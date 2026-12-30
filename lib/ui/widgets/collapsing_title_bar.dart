/// 滚动收缩标题栏（v0.37.7）
///
/// 形态参照 LSPosed 管理器：大标题居中；滚动后收成一条很矮的居中标题，
/// 顶部毛玻璃自上而下渐隐。
///
/// ## v0.37.7 关键修正（用户反馈「性能消耗太大，卡到 30 帧」）
///
/// 1. **性能**：
///    - 上一版用 30 层 `BackdropFilter` 做无级插值 —— 每层都是一次
///      离屏渲染 + 模糊，30 层直接把帧率打到 30。现回到**单层**
///      `BackdropFilter`（真实模糊一次），渐变观感交给上层的底色渐变。
///    - 更致命的是：滚动监听里每 1px 就 `setState`，导致**整页**（滚动
///      内容 + 30 层模糊）每帧重建。现改用 `ValueNotifier` 驱动，只有
///      顶部这层小区域会重建，滚动内容不参与。
/// 2. **高度**：首屏大标题区 68 → 45dp；折叠标题条 42dp。
library live_translate.ui.widgets.collapsing_title_bar;

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import 'package:live_translate/core/theme/app_theme.dart';

/// 首屏大标题区高度（从状态栏下沿算起，供滚动内容做顶部让位）
const double kLargeTitleBarHeight = 45;

/// 折叠后的标题条高度（不含状态栏）
const double kCollapsedBarHeight = 40;

/// 渐隐过渡带高度（标题条底边往下）
const double kBlurFadeHeight = 24;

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

  /// 状态栏高度（宿主用 `MediaQuery.paddingOf(context).top` 传入）
  final double statusBarHeight;

  /// 滚动内容（内部自带 Scrollable）
  final Widget child;

  @override
  State<CollapsingTitleBar> createState() => _CollapsingTitleBarState();
}

class _CollapsingTitleBarState extends State<CollapsingTitleBar> {
  /// 滚动偏移用 ValueNotifier 承载：
  /// 这样滚动时只重建顶部这层小区域，不会带着整页内容一起重建
  /// （上一版 `setState` 每 1px 重建整页，是掉到 30 帧的主因）。
  final ValueNotifier<double> _offset = ValueNotifier<double>(0);

  @override
  void dispose() {
    _offset.dispose();
    super.dispose();
  }

  bool _onScroll(ScrollNotification n) {
    if (n.metrics.axis != Axis.vertical) return false;
    final pixels = n.metrics.pixels.clamp(0.0, double.infinity).toDouble();
    if ((pixels - _offset.value).abs() < 1.0) return false;
    _offset.value = pixels;
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        // 滚动内容铺满整屏；滚动偏移在这里监听。
        Positioned.fill(
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScroll,
            child: widget.child,
          ),
        ),

        // 只重建顶部这一小层（模糊 + 标题）。
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: IgnorePointer(
            child: ValueListenableBuilder<double>(
              valueListenable: _offset,
              builder: (context, offset, _) => _buildTopOverlay(context, offset),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTopOverlay(BuildContext context, double offset) {
    final colors = appColorsOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final sb = widget.statusBarHeight;
    final progress =
        (offset / kLargeTitleBarHeight).clamp(0.0, 1.0).toDouble();

    // 标题永远在安全区下方：大标题态 6dp，折叠后 4dp。
    final titleTop = sb + 6.0 - (2.0 * progress);
    final titleSize = 24.0 - (9.0 * progress);
    final subtitleOpacity = (1.0 - progress * 1.8).clamp(0.0, 1.0);
    final tintBase = isDark ? colors.scaffold : Colors.white;

    final barBottom = sb + kCollapsedBarHeight;
    final blurBottom = barBottom + kBlurFadeHeight;

    return SizedBox(
      height: sb + kLargeTitleBarHeight,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // ---- 单层真实模糊（性能）----
          // 只用一个 BackdropFilter：多一层就是多一次离屏模糊。
          // 渐隐过渡交给下面的底色渐变，不再叠几十层。
          if (progress > 0.002)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: blurBottom,
              child: ClipRect(
                child: BackdropFilter(
                  filter: ImageFilter.blur(
                    sigmaX: 12 * progress,
                    sigmaY: 12 * progress,
                  ),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      // 底部渐隐：从顶部淡淡一层底色，向下透明。
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          tintBase.withValues(alpha: 0.30 * progress),
                          tintBase.withValues(alpha: 0.18 * progress),
                          tintBase.withValues(alpha: 0.0),
                        ],
                        stops: [
                          0.0,
                          barBottom / blurBottom,
                          1.0,
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),

          // ---- 标题（始终在安全区下方，居中）----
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
              top: titleTop + 28,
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
    );
  }
}
