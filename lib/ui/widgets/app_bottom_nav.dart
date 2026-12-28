/// 底部导航（v0.34.0）
///
/// ## 换库的原因
///
/// v0.33.0 用 `BackdropFilter` 自绘了一个仿液态玻璃底栏，用户看到真机截图后
/// 指定改用开源库 <https://github.com/sdegenaar/liquid_glass_widgets>
/// （pub.dev 上叫 `liquid_glass_widgets`），要的是它那套真正的
/// 透镜折射 / 高光光晕 / 果冻指示器物理，而不是模糊圆角矩形。
///
/// ## 为什么要有一层包装（本文件存在的唯一理由）
///
/// `liquid_glass_widgets` 的玻璃效果建立在 **6 个自定义 fragment shader** 上，
/// 通过 `FragmentProgram.fromAsset` 异步编译加载。有两个现实问题：
///
/// 1. **`flutter test` 里 shader 加载必然失败**。测试环境没有 GPU 资源包，
///    `fromAsset` 抛出的异常会被库内部的 `FlutterError.reportError` 上报 ——
///    在 widget 测试里这等于「本用例失败」，会让 400+ 条现有测试集体挂掉。
///    库虽然对 assetKey 做了 `packages/...` 前缀兜底重试，但兜底后仍然失败，
///    没有任何「加载失败自动退回无 shader」的逻辑。
/// 2. **老设备的 shader 驱动可能编译不过**。库给了
///    `GlassQuality.minimal`（纯 BackdropFilter，零 shader）作为安全档，
///    但那是渲染档位，不是「加载失败后自动降级」。
///
/// 所以这里不直接暴露 `GlassTabBar`，而是提供 `AppBottomNav`：
/// - 真机：用 `GlassTabBar.bottom`（`GlassQuality.premium`，取最高观感）；
/// - 测试：用自绘的 `LiquidBottomNavBar` 回退，保证测试全部可跑。
///
/// 两条路径共用同一份「选中态 / 图标 / 文案」入参，界面语义完全一致，
/// 测试断言的 `翻译 / 下载 / 设置` 三个文案在两边都会渲染出来。
library live_translate.ui.widgets.app_bottom_nav;

import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import 'package:live_translate/core/theme/app_theme.dart';
import 'package:live_translate/ui/widgets/liquid_bottom_nav.dart';

/// 是否处于 `flutter test` 环境
///
/// ## 判据选择
///
/// `flutter test` 会把 widget 树的根设为 `AutomatedTestWidgetsFlutterBinding`
/// 的实例，而真机 / 集成运行时根 binding 是 `WidgetsFlutterBinding`。
/// 用 `runtimeType.toString()` 判名是最稳的：
///
/// - 不依赖 `dart:io`（pubspec 声明了 web 平台，用 `Platform` 会被
///   analyzer 在条件之外的路径上报 `avoid_web_libraries_in_flutter` 类告警）；
/// - 不依赖 `FLUTTER_TEST` 环境变量注入时机（`Platform.environment` 在
///   VM 启动时就固化了，某些 IDE 直跑的场景下不可靠）。
///
/// `liquid_glass_widgets` 自己是用 `FLUTTER_TEST` 环境变量判断的，但那只影响
/// 它内部 assetKey 前缀拼接，跟这里的「要不要走回退」是两件事。
bool get isFlutterTestEnvironment {
  // 直接读 `WidgetsBinding.instance` 会隐含「已 ensureInitialized」，
  // 在某些极早期求值路径（静态字段初始化）下会抛错。用 binding 缓存判断。
  final binding = WidgetsBinding.instance;
  return binding.runtimeType.toString().contains('AutomatedTest');
}

/// 底部导航项
class AppNavItem {
  const AppNavItem({
    required this.icon,
    required this.activeIcon,
    required this.label,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
}

/// 三 Tab 底部导航（翻译 / 下载 / 设置）
///
/// 真机走 `liquid_glass_widgets` 的 `GlassTabBar.bottom`；
/// 测试环境退回自绘实现（原因见文件头注释）。
class AppBottomNav extends StatelessWidget {
  const AppBottomNav({
    super.key,
    required this.items,
    required this.currentIndex,
    required this.onTap,
  });

  final List<AppNavItem> items;
  final int currentIndex;
  final ValueChanged<int> onTap;

  /// 是否强制使用自绘回退实现。
  ///
  /// 默认在 `flutter test` 下为 true；也可以被测试显式覆盖。
  ///
  /// ## 为什么用一个可空静态字段做延迟求值
  ///
  /// 若写成 `static bool forceFallback = isFlutterTestEnvironment;`，
  /// 首次读取字段时会立即求值 —— 那一刻 `WidgetsBinding.instance`
  /// 可能还没初始化（例如某个测试在 `pumpWidget` 之前就断言它），会直接抛错。
  /// 改成可空 + getter 惰性兜底，只有真正读的时候才判定。
  static bool? _forceFallbackOverride;

  /// 是否强制使用自绘回退实现（getter）
  static bool get forceFallback =>
      _forceFallbackOverride ?? isFlutterTestEnvironment;

  /// 显式覆盖回退开关（测试用；传 null 恢复自动判定）
  static set forceFallback(bool? value) => _forceFallbackOverride = value;

  @override
  Widget build(BuildContext context) {
    if (forceFallback) {
      return LiquidBottomNavBar(
        items: [
          for (final it in items)
            LiquidNavItem(
              icon: it.icon,
              activeIcon: it.activeIcon,
              label: it.label,
            ),
        ],
        currentIndex: currentIndex,
        onTap: onTap,
      );
    }

    final colors = appColorsOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    // 选中 / 未选中配色跟随主题。
    // v0.33.2 之前这层写死白色 —— 浅色模式下底栏图标是浅灰，几乎看不见。
    final selectedColor = colors.textPrimary;
    final unselectedColor = colors.textMuted;

    return GlassTabBar.bottom(
      key: const ValueKey<String>('app-bottom-nav'),
      tabs: [
        for (final it in items)
          GlassTab(
            icon: Icon(it.icon),
            activeIcon: Icon(it.activeIcon),
            label: it.label,
            glowColor: colors.primaryGlow,
          ),
      ],
      selectedIndex: currentIndex,
      onTabSelected: onTap,
      selectedIconColor: selectedColor,
      unselectedIconColor: unselectedColor,
      selectedLabelColor: selectedColor,
      unselectedLabelColor: unselectedColor,
      // 悬浮胶囊：不贴底边，左右留白，圆角取半高。
      verticalPadding: 14,
      horizontalPadding: 20,
      barHeight: 62,
      barBorderRadius: 31,
      // 选中胶囊用主题色低透明度 —— 深色下更亮一点，浅色下更淡。
      indicatorColor: colors.primaryGlow.withValues(alpha: isDark ? 0.30 : 0.22),
      quality: GlassQuality.premium,
      maskingQuality: MaskingQuality.high,
    );
  }
}
