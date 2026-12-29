/// 顶部毛玻璃高透悬浮条（v0.36.0）
///
/// 用户反馈：页面顶部是一整块实心色，和下面内容「太突兀」，想要
/// 顶部有毛玻璃高透的效果（内容从玻璃后方透出来）。
///
/// 实现要点：
/// 1. `BackdropFilter` 只对它**已经绘制**的内容做模糊 —— 所以宿主必须把
///    滚动内容铺满整屏（用 [kGlassTopBarHeight] 做顶部 padding），
///    让内容能滚到玻璃条背后，玻璃才有东西可透。
/// 2. 半透明染色 + 细描边，深浅色都成立。
library live_translate.ui.widgets.glass_top_bar;

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import 'package:live_translate/core/theme/app_theme.dart';

/// 顶部毛玻璃条占用高度（包含顶部安全区之外的内容高度）
const double kGlassTopBarHeight = 84;

/// 顶部毛玻璃悬浮条
class GlassTopBar extends StatelessWidget {
  const GlassTopBar({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final tint = isDark
        ? appColorsOf(context).scaffold.withValues(alpha: 0.62)
        : Colors.white.withValues(alpha: 0.62);

    return ClipRRect(
      borderRadius: BorderRadius.circular(22),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          decoration: BoxDecoration(
            color: tint,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(
              color: Colors.white.withValues(alpha: isDark ? 0.12 : 0.7),
            ),
          ),
          padding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
          child: child,
        ),
      ),
    );
  }
}
