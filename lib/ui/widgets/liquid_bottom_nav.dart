/// 液态玻璃底部导航栏（v0.33.0 引入）
///
/// ## 参考
///
/// 视觉效果参照 Kyant0/AndroidLiquidGlass（Compose Multiplatform 的
/// Liquid Glass / Backdrop 库）的 `LiquidBottomTabs`：
/// - 悬浮胶囊形态，不贴屏幕底边；
/// - 背景半透明 + 模糊，让内容透出来；
/// - 顶部与边缘的高光描边（specular highlight），模拟玻璃折射边；
/// - 选中的 Tab 有一个独立的高亮胶囊指示器，可滑动切换。
///
/// ## 为什么不能直接用那个库
///
/// 它是 Kotlin / Jetpack Compose（多平台 Compose）库，渲染依赖 Compose
/// 的 `RuntimeShader` + `Backdrop` 管线，**无法在 Flutter 的 Widget 树里作为
/// 依赖使用**。这里用 Flutter 原生能力还原其核心观感：
/// 1. `BackdropFilter(ImageFilter.blur)` 做背景模糊；
/// 2. 线性渐变 + 半透明色做玻璃质感；
/// 3. 顶部/左上高光描边做折射边；
/// 4. 选中态胶囊用渐变 + 外发光。
///
/// 制作中注意：测试环境里不要跑无限循环动画，否则 `pumpAndSettle` 会卡死。
library live_translate.ui.widgets.liquid_bottom_nav;

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:live_translate/core/theme/app_theme.dart';

/// 一个 Tab 的定义
class LiquidNavItem {
  const LiquidNavItem({
    required this.icon,
    required this.activeIcon,
    required this.label,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
}

/// 液态玻璃底部导航
class LiquidBottomNavBar extends StatelessWidget {
  const LiquidBottomNavBar({
    super.key,
    required this.items,
    required this.currentIndex,
    required this.onTap,
  });

  final List<LiquidNavItem> items;
  final int currentIndex;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context) {
    final colors = appColorsOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final glassTint = isDark
        ? const Color(0xFF1C2029).withValues(alpha: 0.72)
        : Colors.white.withValues(alpha: 0.72);
    final highlight = Colors.white.withValues(alpha: isDark ? 0.28 : 0.9);
    final borderTint = Colors.white.withValues(alpha: isDark ? 0.14 : 0.75);

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 6, 24, 14),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(34),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
          child: Container(
            height: 66,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(34),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  glassTint,
                  glassTint.withValues(alpha: isDark ? 0.58 : 0.55),
                ],
              ),
              border: Border.all(color: borderTint, width: 1),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.35 : 0.12),
                  blurRadius: 24,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                // 顶部高光（玻璃折射边）
                Positioned(
                  top: 0,
                  left: 20,
                  right: 20,
                  child: Container(
                    height: 1.2,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(2),
                      gradient: LinearGradient(
                        colors: [
                          highlight.withValues(alpha: 0),
                          highlight,
                          highlight.withValues(alpha: 0),
                        ],
                      ),
                    ),
                  ),
                ),
                // 三个 Tab 与滑动指示器
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final slot = constraints.maxWidth / items.length;
                      return Stack(
                        children: [
                          // 选中指示器
                          AnimatedPositioned(
                            duration: const Duration(milliseconds: 260),
                            curve: Curves.easeOutCubic,
                            top: 8,
                            bottom: 8,
                            left: slot * currentIndex + 6,
                            width: slot - 12,
                            child: Container(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(24),
                                gradient: LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: [
                                    colors.navSelected.withValues(alpha: 0.30),
                                    colors.navSelected.withValues(alpha: 0.14),
                                  ],
                                ),
                                border: Border.all(
                                  color: colors.navSelected.withValues(alpha: 0.35),
                                  width: 1,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: colors.navSelected.withValues(alpha: 0.25),
                                    blurRadius: 14,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          // Tab 内容
                          Row(
                            children: [
                              for (var i = 0; i < items.length; i++)
                                Expanded(
                                  child: _NavItemButton(
                                    item: items[i],
                                    selected: i == currentIndex,
                                    onTap: () => onTap(i),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NavItemButton extends StatelessWidget {
  const _NavItemButton({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  final LiquidNavItem item;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = appColorsOf(context);
    final color = selected ? colors.navSelected : colors.navIcon;

    return Semantics(
      button: true,
      selected: selected,
      label: item.label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(24),
        child: SizedBox(
          height: 66,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(selected ? item.activeIcon : item.icon, size: 24, color: color),
              const SizedBox(height: 3),
              Text(
                item.label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: color,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}