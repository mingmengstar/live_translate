/// 滚动收缩标题栏（v0.37.4）
///
/// 形态参照 LSPosed 管理器：
/// - 首屏：大标题居中，内容在其下方，留白舒适；
/// - 向下滚动：标题缩成一条紧凑的居中标题条，内容从其下方经过并被
///   毛玻璃模糊，模糊区向下渐隐到透明，**没有硬边、没有分隔线**。
///
/// ## v0.37.4 关键修正（用户反馈「这么长，还他妈有一条黑线」）
///
/// 1. **太厚**：v0.37.3 的模糊区高度是「状态栏 + 132」≈ 172dp，占掉屏幕
///    五分之一。现压到「状态栏 + 52（标题条）+ 30（渐隐）」≈ 122dp。
/// 2. **黑线**：上一版在模糊区底部画了一条 1dp 的分隔线，在浅色背景上
///    就是一条刺眼的黑线。直接删掉，改为纯渐变收边。
/// 3. **看不出模糊**：上一版渐变蒙版的底色不透明度高达 0.92，等于用页面
///    底色把模糊后的内容糊死了，看上去就是一片空白。现降到 0.42 起，
///    让内容真的透过来。
library live_translate.ui.widgets.collapsing_title_bar;

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import 'package:live_translate/core/theme/app_theme.dart';

/// 首屏大标题区高度（从状态栏下沿算起，供滚动内容做顶部让位）
const double kLargeTitleBarHeight = 96;

/// 折叠后的标题条高度（不含状态栏）
const double kCollapsedBarHeight = 52;

/// 标题条下方的渐隐拖尾高度
const double kTopBlurFade = 28;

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

  /// 0 = 未滚动，1 = 滚过标题高度（顶部毛玻璃完全呈现）
  double get _progress =>
      (_offset / kLargeTitleBarHeight).clamp(0.0, 1.0).toDouble();

  @override
  Widget build(BuildContext context) {
    final colors = appColorsOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final progress = _progress;
    final sb = widget.statusBarHeight;

    // 标题条（折叠态）与首屏大标题的纵向位置——都不低于状态栏下沿，
    // 避免被穿孔屏挖孔挡住。
    final collapsedTop = sb + 12.0;
    final expandedTop = sb + 16.0;
    final titleTop = expandedTop + (collapsedTop - expandedTop) * progress;
    final titleSize = 30.0 - (12.0 * progress);
    final subtitleOpacity = (1.0 - progress * 1.4).clamp(0.0, 1.0);

    final barTop = 0.0;
    final blurHeight = sb + kCollapsedBarHeight + kTopBlurFade;
    final tintBase = isDark ? colors.scaffold : Colors.white;

    return Stack(
      children: [
        Positioned.fill(
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScroll,
            child: widget.child,
          ),
        ),

        // ---- 顶部渐变毛玻璃 ----
        // BackdropFilter 不能包在 ShaderMask 里（会插离屏层，采不到内容），
        // 所以：先整块做真实模糊，再上层叠一条「页面底色 → 透明」的纵向
        // 渐变蒙版做视觉收边。不用分隔线（上一版那条黑线就是这么来的）。
        if (progress > 0.002)
          Positioned(
            top: barTop,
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
                          sigmaX: 22 * progress,
                          sigmaY: 22 * progress,
                        ),
                        child: const SizedBox.expand(),
                      ),
                    ),
                    // 渐隐蒙版：顶部薄薄一层底色，往下迅速透明。
                    // 数值刻意压低（0.42 起），否则会把模糊后的内容糊死，
                    // 看上去就是一片空白（v0.37.3 的毛病）。
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            tintBase.withValues(alpha: 0.42 * progress),
                            tintBase.withValues(alpha: 0.30 * progress),
                            tintBase.withValues(alpha: 0.0),
                          ],
                          stops: const [0.0, 0.62, 1.0],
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
                    top: titleTop + 40,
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
