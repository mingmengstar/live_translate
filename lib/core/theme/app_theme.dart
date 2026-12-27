/// 应用主题配置（v0.33.0 引入）
///
/// ## 为什么引入
///
/// 之前整个 App 只在 `main.dart` 里硬编码了一份 `_buildDarkTheme()`，
/// 界面上写死 `Color(0xFF121212)` / `Color(0xFF1E1E1E)`，所以：
/// - 无法支持浅色模式；
/// - 无法跟随系统；
/// - 没法换配色（莫奈 / Monet 动态取色）。
///
/// 这里统一用 `ColorScheme` + `ThemeExtension` 提供：
/// 1. 浅色 / 深色 / 跟随系统 三种模式；
/// 2. 「莫奈」配色：一组手工挑的柔和 Material 3 色板，不依赖 Android 12
///    的 `dynamic_color` 插件（该插件是原生侧取色，加它要动 Gradle 与
///    原生代码，且在非 Android 平台不可用，先把配色选择做到最关键）。
///
/// 说明：这里的「莫奈」是 Material You 风格的一组预设色板（7 套），
/// 不是实时从壁纸取色 —— 壁纸取色需要原生通道，后续如需要再加。
library live_translate.core.theme.app_theme;

import 'package:flutter/material.dart';

/// 可选的「莫奈配色」预设
enum MonetPalette {
  /// 默认：Material 3 基线蓝紫（近似 Android 默认）
  defaultBlue('默认 · 蓝紫', Color(0xFF4C6EF5), Color(0xFF7C4DFF)),

  /// 森林绿
  forest('森林绿', Color(0xFF2E7D32), Color(0xFF00897B)),

  /// 落日橙
  sunset('落日橙', Color(0xFFE65100), Color(0xFFFF8F00)),

  /// 樱花粉
  sakura('樱花粉', Color(0xFFD81B60), Color(0xFF8E24AA)),

  /// 海盐青
  ocean('海盐青', Color(0xFF00695C), Color(0xFF00838F)),

  /// 蜜桃色
  peach('蜜桃色', Color(0xFFEF6C58), Color(0xFFF9A825)),

  /// 石墨灰（低饱和）
  graphite('石墨灰', Color(0xFF546E7A), Color(0xFF455A64));

  const MonetPalette(this.label, this.seed, this.accent);

  final String label;
  final Color seed;
  final Color accent;
}

/// 主题模式选项
enum AppThemeMode {
  system('跟随系统'),
  light('浅色'),
  dark('深色');

  const AppThemeMode(this.label);

  final String label;
}

/// 主题扩展：放一些 `ColorScheme` 里没有、但界面到处要用的语义色
@immutable
class AppColors extends ThemeExtension<AppColors> {
  const AppColors({
    required this.scaffold,
    required this.card,
    required this.cardSunk,
    required this.divider,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.success,
    required this.warning,
    required this.primaryGlow,
    required this.runningGlow,
    required this.navBar,
    required this.navIcon,
    required this.navSelected,
  });

  final Color scaffold;
  final Color card;
  final Color cardSunk;
  final Color divider;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color success;
  final Color warning;
  final Color primaryGlow;
  final Color runningGlow;
  final Color navBar;
  final Color navIcon;
  final Color navSelected;

  @override
  AppColors copyWith({
    Color? scaffold,
    Color? card,
    Color? cardSunk,
    Color? divider,
    Color? textPrimary,
    Color? textSecondary,
    Color? textMuted,
    Color? success,
    Color? warning,
    Color? primaryGlow,
    Color? runningGlow,
    Color? navBar,
    Color? navIcon,
    Color? navSelected,
  }) {
    return AppColors(
      scaffold: scaffold ?? this.scaffold,
      card: card ?? this.card,
      cardSunk: cardSunk ?? this.cardSunk,
      divider: divider ?? this.divider,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textMuted: textMuted ?? this.textMuted,
      success: success ?? this.success,
      warning: warning ?? this.warning,
      primaryGlow: primaryGlow ?? this.primaryGlow,
      runningGlow: runningGlow ?? this.runningGlow,
      navBar: navBar ?? this.navBar,
      navIcon: navIcon ?? this.navIcon,
      navSelected: navSelected ?? this.navSelected,
    );
  }

  @override
  AppColors lerp(AppColors? other, double t) {
    if (other == null) return this;
    return AppColors(
      scaffold: Color.lerp(scaffold, other.scaffold, t)!,
      card: Color.lerp(card, other.card, t)!,
      cardSunk: Color.lerp(cardSunk, other.cardSunk, t)!,
      divider: Color.lerp(divider, other.divider, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textMuted: Color.lerp(textMuted, other.textMuted, t)!,
      success: Color.lerp(success, other.success, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      primaryGlow: Color.lerp(primaryGlow, other.primaryGlow, t)!,
      runningGlow: Color.lerp(runningGlow, other.runningGlow, t)!,
      navBar: Color.lerp(navBar, other.navBar, t)!,
      navIcon: Color.lerp(navIcon, other.navIcon, t)!,
      navSelected: Color.lerp(navSelected, other.navSelected, t)!,
    );
  }
}

/// 构建主题
ThemeData buildAppTheme({
  required bool dark,
  MonetPalette palette = MonetPalette.defaultBlue,
}) {
  final colorScheme = ColorScheme.fromSeed(
    seedColor: palette.seed,
    brightness: dark ? Brightness.dark : Brightness.light,
  );

  final appColors = dark
      ? AppColors(
          scaffold: const Color(0xFF0F1115),
          card: const Color(0xFF191C22),
          cardSunk: const Color(0xFF23272F),
          divider: Colors.white.withValues(alpha: 0.08),
          textPrimary: Colors.white,
          textSecondary: Colors.white.withValues(alpha: 0.72),
          textMuted: Colors.white.withValues(alpha: 0.38),
          success: const Color(0xFF4CE08E),
          warning: const Color(0xFFFFB74D),
          primaryGlow: colorScheme.primary,
          runningGlow: Colors.redAccent,
          navBar: const Color(0xFF1B1E25),
          navIcon: Colors.white.withValues(alpha: 0.72),
          navSelected: colorScheme.primary,
        )
      : AppColors(
          scaffold: const Color(0xFFF6F6FA),
          card: Colors.white,
          cardSunk: const Color(0xFFF0F1F6),
          divider: Colors.black.withValues(alpha: 0.07),
          textPrimary: const Color(0xFF1A1B20),
          textSecondary: const Color(0xFF4A4D57),
          textMuted: const Color(0xFF8A8D98),
          success: const Color(0xFF1F9D55),
          warning: const Color(0xFFD97706),
          primaryGlow: colorScheme.primary,
          runningGlow: const Color(0xFFE53935),
          navBar: const Color(0xFFF1F2F6),
          navIcon: const Color(0xFF4A4D57),
          navSelected: colorScheme.primary,
        );

  return ThemeData(
    brightness: dark ? Brightness.dark : Brightness.light,
    useMaterial3: true,
    colorScheme: colorScheme,
    scaffoldBackgroundColor: appColors.scaffold,
    cardTheme: CardThemeData(
      color: appColors.card,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: appColors.divider),
      ),
      margin: EdgeInsets.zero,
    ),
    dividerTheme: DividerThemeData(color: appColors.divider, thickness: 1),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: appColors.cardSunk,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: appColors.divider),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: colorScheme.primary, width: 2),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: appColors.cardSunk,
      contentTextStyle: TextStyle(color: appColors.textPrimary),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
    extensions: <ThemeExtension<dynamic>>[appColors],
  );
}

/// 全局主题控制器（v0.33.0）
///
/// ## 为什么必须有它
///
/// 设置 Tab 在 `MainScreen` 内部，而 `MaterialApp` 在根节点。
/// 设置页改主题时，如果只 `setState` 本页，`Theme.of(context)` 仍然是旧的
/// —— 因为 `MaterialApp` 的 `theme/darkTheme` 是根 State 的属性。
///
/// 所以用一个 `ValueNotifier` 把「当前主题」广播出去：
/// 根 `main.dart` 监听它重建 `MaterialApp`，设置页写它即可。
class ThemeController extends ValueNotifier<ThemeState> {
  ThemeController._()
      : super(
          const ThemeState(
            mode: AppThemeMode.system,
            palette: MonetPalette.defaultBlue,
          ),
        );

  static final ThemeController instance = ThemeController._();

  /// 应用一组主题设置（不落盘，落盘由调用方负责）
  void apply(AppThemeMode mode, MonetPalette palette) {
    if (value.mode == mode && value.palette == palette) return;
    value = ThemeState(mode: mode, palette: palette);
  }
}

/// 主题状态快照（`ValueNotifier` 需要值语义）
@immutable
class ThemeState {
  const ThemeState({required this.mode, required this.palette});

  final AppThemeMode mode;
  final MonetPalette palette;

  @override
  bool operator ==(Object other) =>
      other is ThemeState && other.mode == mode && other.palette == palette;

  @override
  int get hashCode => Object.hash(mode, palette);
}

/// 取当前 `AppColors`（找不到时给出一个兜底深色，免受 `!` 崩溃）
AppColors appColorsOf(BuildContext context) {
  final theme = Theme.of(context);
  return theme.extension<AppColors>() ??
      AppColors(
        scaffold: theme.scaffoldBackgroundColor,
        card: theme.cardColor,
        cardSunk: theme.colorScheme.surfaceContainerHighest,
        divider: theme.dividerColor,
        textPrimary: theme.colorScheme.onSurface,
        textSecondary: theme.colorScheme.onSurface.withValues(alpha: 0.72),
        textMuted: theme.colorScheme.onSurface.withValues(alpha: 0.38),
        success: const Color(0xFF4CE08E),
        warning: const Color(0xFFFFB74D),
        primaryGlow: theme.colorScheme.primary,
        runningGlow: Colors.redAccent,
        navBar: theme.colorScheme.surfaceContainerHighest,
        navIcon: theme.colorScheme.onSurface.withValues(alpha: 0.72),
        navSelected: theme.colorScheme.primary,
      );
}