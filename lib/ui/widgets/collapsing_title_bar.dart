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
    final tint = isDark
        ? colors.scaffold.withValues(alpha: 0.72)
        : Colors.white.withValues(alpha: 0.72);

    return Stack(
      children: [
        // 滚动内容铺满整屏；滚动偏移在这里监听。
        Positioned.fill(
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScroll,
            child: widget.child,
          ),
        ),

        // 大标题：随滚动一起上移（Transform.translate），
        // 滑进玻璃条矩形范围后被其 backdrop 模糊 —— 正是图2 的效果。
        // IgnorePointer：大标题层不拦截该区域的滚动手势。
        // 注意：BackdropFilter 不受 Opacity 影响，进度为 0 时必须
        // 条件移除整层，否则静止在顶部也会有一层隐形模糊。
        if (_offset < kLargeTitleBarHeight)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: Transform.translate(
                offset: Offset(0, -_offset),
                child: SizedBox(
                  height: kLargeTitleBarHeight,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.end,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            if (widget.leading != null) ...[
                              widget.leading!,
                              const SizedBox(width: 14),
                            ],
                            Expanded(
                              child: Text(
                                widget.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: colors.textPrimary,
                                  fontSize: 32,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -1,
                                ),
                              ),
                            ),
                            if (widget.trailing != null) widget.trailing!,
                          ],
                        ),
                        if (widget.subtitle != null) ...[
                          const SizedBox(height: 6),
                          Text(
                            widget.subtitle!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: colors.textMuted,
                              fontSize: 12,
                              letterSpacing: 0.3,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),

        // 通栏压缩玻璃条：滚过标题后稳定在顶部（图3）。
        // tint 透明度与模糊 sigma 都随滚动进度渐升（图2 → 图3 的过渡）。
        if (_progress > 0.005)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: Opacity(
                opacity: _progress,
                child: ClipRect(
                  child: BackdropFilter(
                    filter: ImageFilter.blur(
                      sigmaX: 18 * _progress,
                      sigmaY: 18 * _progress,
                    ),
                    child: Container(
                      height: 56,
                      decoration: BoxDecoration(
                        color: tint,
                        border: Border(
                          bottom: BorderSide(
                            color: colors.divider.withValues(alpha: 0.6),
                          ),
                        ),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      alignment: Alignment.centerLeft,
                      child: Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.textPrimary,
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
