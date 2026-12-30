/// 设置 Tab 页（v0.33.0）
///
/// 承载：
/// - 浅色 / 深色 / 跟随系统；
/// - 莫奈配色（7 套预设色板）；
/// - 开源标识（致谢列表）。
///
/// 持久化走 `AppSettingsStore`（`app.theme_mode` / `app.theme_palette`），
/// 主题变化通过回调通知根 Widget 重建 `MaterialApp`。
library live_translate.ui.theme_screen;

import 'package:flutter/material.dart';

import 'package:live_translate/core/service/app_settings.dart';
import 'package:live_translate/core/theme/app_theme.dart';

/// 设置 Tab 的宿主（由 `MainScreen` 直接持有状态）
///
/// ## 为什么分两层
///
/// `SettingsTab` 本身无状态、无持久化副作用，方便测试；
/// `SettingsTabHost` 持有当前主题快照并把变更往上广播
/// （写 `AppSettingsStore` + `ThemeController`）。
class SettingsTabHost extends StatefulWidget {
  const SettingsTabHost({
    super.key,
    required this.themeMode,
    required this.palette,
    required this.onChanged,
    this.topInset = 0,
  });

  final AppThemeMode themeMode;
  final MonetPalette palette;
  final void Function(AppThemeMode mode, MonetPalette palette) onChanged;

  /// v0.36.0：顶部毛玻璃条高度，滚动内容顶部让出。
  final double topInset;

  @override
  State<SettingsTabHost> createState() => _SettingsTabHostState();
}

class _SettingsTabHostState extends State<SettingsTabHost> {
  @override
  Widget build(BuildContext context) {
    return SettingsTab(
      themeMode: widget.themeMode,
      palette: widget.palette,
      onThemeChanged: widget.onChanged,
      topInset: widget.topInset,
    );
  }
}

class SettingsTab extends StatefulWidget {
  const SettingsTab({
    super.key,
    required this.themeMode,
    required this.palette,
    required this.onThemeChanged,
    this.topInset = 0,
  });

  final AppThemeMode themeMode;
  final MonetPalette palette;
  final void Function(AppThemeMode mode, MonetPalette palette) onThemeChanged;

  /// v0.36.0：顶部毛玻璃条高度。
  final double topInset;

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  @override
  Widget build(BuildContext context) {
    final colors = appColorsOf(context);
    // v0.37.3：不再套 SafeArea(top) —— topInset 已含状态栏高度，
    // 再避让一次会把顶部留白翻倍（用户反馈「设置那里留太多空」）。
    return SafeArea(
      top: false,
      bottom: false,
      child: ListView(
        padding: EdgeInsets.fromLTRB(16, widget.topInset, 16, 120),
        children: [
          _sectionTitle(context, '外观'),
          const SizedBox(height: 10),
          _buildThemeModeCard(context),
          const SizedBox(height: 16),
          _buildPaletteCard(context),
          const SizedBox(height: 24),
          _sectionTitle(context, '关于'),
          const SizedBox(height: 10),
          _buildAboutCard(context),
          const SizedBox(height: 16),
          _buildOpenSourceCard(context),
          const SizedBox(height: 24),
          Center(
            child: Text(
              '实时翻译 v0.33.0',
              style: TextStyle(color: colors.textMuted, fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(BuildContext context, String text) {
    final colors = appColorsOf(context);
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Text(
        text,
        style: TextStyle(
          color: colors.textSecondary,
          fontSize: 13,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.4,
        ),
      ),
    );
  }

  Widget _card(BuildContext context, List<Widget> children) {
    final colors = appColorsOf(context);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.card,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: colors.divider),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
    );
  }

  Widget _buildThemeModeCard(BuildContext context) {
    final colors = appColorsOf(context);
    return _card(context, [
      Text(
        '深浅模式',
        style: TextStyle(
          color: colors.textPrimary,
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 12),
      SegmentedButton<AppThemeMode>(
        segments: [
          for (final m in AppThemeMode.values)
            ButtonSegment<AppThemeMode>(
              value: m,
              label: Text(m.label, style: const TextStyle(fontSize: 12)),
              icon: Icon(
                m == AppThemeMode.system
                    ? Icons.brightness_auto_rounded
                    : m == AppThemeMode.light
                        ? Icons.light_mode_rounded
                        : Icons.dark_mode_rounded,
                size: 16,
              ),
            ),
        ],
        selected: {widget.themeMode},
        onSelectionChanged: (set) {
          widget.onThemeChanged(set.first, widget.palette);
        },
        showSelectedIcon: false,
      ),
    ]);
  }

  Widget _buildPaletteCard(BuildContext context) {
    final colors = appColorsOf(context);
    return _card(context, [
      Text(
        '莫奈配色',
        style: TextStyle(
          color: colors.textPrimary,
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 4),
      Text(
        'Material You 风格的预设色板（先做预设，未接壁纸实时取色）',
        style: TextStyle(color: colors.textMuted, fontSize: 11, height: 1.5),
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 10,
        runSpacing: 10,
        children: [
          for (final p in MonetPalette.values) _paletteChip(context, p),
        ],
      ),
    ]);
  }

  Widget _paletteChip(BuildContext context, MonetPalette p) {
    final colors = appColorsOf(context);
    final selected = widget.palette == p;
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: () => widget.onThemeChanged(widget.themeMode, p),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: selected
              ? p.seed.withValues(alpha: 0.18)
              : colors.cardSunk,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected ? p.seed : colors.divider,
            width: selected ? 1.6 : 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  colors: [p.seed, p.accent],
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              p.label,
              style: TextStyle(
                color: selected ? p.seed : colors.textPrimary,
                fontSize: 12,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAboutCard(BuildContext context) {
    final colors = appColorsOf(context);
    return _card(context, [
      Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              Icons.translate_rounded,
              color: Theme.of(context).colorScheme.primary,
              size: 24,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '实时翻译',
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Text(
                  '端侧实时字幕 · 完全离线',
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
                ),
              ],
            ),
          ),
        ],
      ),
    ]);
  }

  Widget _buildOpenSourceCard(BuildContext context) {
    final colors = appColorsOf(context);
    return _card(context, [
      Text(
        '开源标识',
        style: TextStyle(
          color: colors.textPrimary,
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 4),
      Text(
        '本项目使用以下开源组件，感谢作者们的贡献：',
        style: TextStyle(color: colors.textMuted, fontSize: 11),
      ),
      const SizedBox(height: 12),
      _ossRow(context, 'Flutter & Dart', 'BSD-3-Clause', '跨平台应用框架'),
      _ossRow(context, 'llama.cpp / llama_cpp_dart', 'MIT', '翻译模型推理'),
      _ossRow(context, 'sherpa-onnx', 'Apache-2.0', '语音识别引擎'),
      _ossRow(context, 'Kyant0/AndroidLiquidGlass', 'Apache-2.0', '液态玻璃底部导航视觉参考'),
      _ossRow(context, 'Hy-MT2 / Hy-MT3', '见模型卡', '流式翻译模型'),
      _ossRow(context, 'Provider', 'MIT', '状态管理'),
      _ossRow(context, 'shared_preferences', 'BSD-3-Clause', '设置持久化'),
    ]);
  }

  Widget _ossRow(
    BuildContext context,
    String name,
    String license,
    String note,
  ) {
    final colors = appColorsOf(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                Text(
                  note,
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: colors.cardSunk,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              license,
              style: TextStyle(color: colors.textSecondary, fontSize: 10),
            ),
          ),
        ],
      ),
    );
  }
}
