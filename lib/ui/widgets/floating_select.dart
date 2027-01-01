/// 通用浮层下拉选择器（v0.37.0）
///
/// 与翻译页引擎选择器（`main_screen._openEngineMenu`）同一交互形态，
/// 即用户指定的图5样式：收起只显示当前值，点一下在控件下方浮出
/// 圆角面板，选中行高亮 + 对勾，点面板外任意处关闭。
///
/// v0.37.0 抽成公共组件供「下载」页使用；翻译页自身的实现
/// （测试锁定行为多）暂不迁移，后续统一。
library live_translate.ui.widgets.floating_select;

import 'package:flutter/material.dart';

import 'package:live_translate/core/theme/app_theme.dart';

/// 浮层面板里的一行选项
class FloatingSelectOption {
  const FloatingSelectOption({
    required this.value,
    required this.title,
    this.subtitle,
    this.enabled = true,
    this.key,
  });

  /// 回传给 [FloatingSelect.onChanged] 的值
  final String value;

  /// 行标题
  final String title;

  /// 行副标题（体积 / 说明等，两行内）
  final String? subtitle;

  /// false 时整行变暗且不可点（如未接入的引擎）
  final bool enabled;

  /// 可选的外部 key（测试定位用）
  final Key? key;
}

/// 浮层下拉选择器
class FloatingSelect extends StatelessWidget {
  const FloatingSelect({
    super.key,
    required this.id,
    required this.label,
    required this.options,
    required this.currentText,
    this.currentValue,
    required this.onChanged,
    this.accent = Colors.blue,
    this.hint,
  });

  /// 稳定标识（触发器 key = `select-$id`，面板 key = `select-panel-$id`）
  final String id;

  /// 选择器上方的文字标签
  final String label;

  final List<FloatingSelectOption> options;

  /// 收起态显示的当前值文本
  final String currentText;

  /// 当前选中项的值（与 [FloatingSelectOption.value] 比较，用于高亮与打勾）
  ///
  /// 旧实现直接拿 [currentText]（展示文本）比 option.value，下载页的
  /// 下拉是「文本 ≠ 引擎 id」，永远匹配不上：面板里没有任何一行有选中态，
  /// 用户以为选了没生效 / 选不了。
  final String? currentValue;

  final ValueChanged<String> onChanged;

  final Color accent;

  /// 标签下的一行说明（可选）
  final String? hint;

  Future<void> _open(BuildContext anchorContext) async {
    final anchorBox = anchorContext.findRenderObject() as RenderBox?;
    final overlayState = Overlay.maybeOf(anchorContext, rootOverlay: true);
    final overlayBox = overlayState?.context.findRenderObject() as RenderBox?;
    if (anchorBox == null || !anchorBox.hasSize || overlayBox == null) return;

    final origin = anchorBox.localToGlobal(Offset.zero, ancestor: overlayBox);
    final screenSize = overlayBox.size;
    const edge = 12.0;
    const gap = 6.0;

    final anchorRect = Rect.fromLTWH(
      origin.dx,
      origin.dy,
      anchorBox.size.width,
      anchorBox.size.height,
    );
    final width = anchorBox.size.width
        .clamp(160.0, screenSize.width - edge * 2)
        .toDouble();
    final left = origin.dx
        .clamp(edge, screenSize.width - edge - width)
        .toDouble();
    // 固定向下弹出（与翻译页一致：所有二级菜单一律往下，不往上翻）
    final spaceBelow = screenSize.height - anchorRect.bottom - gap - edge;
    final maxHeight = spaceBelow.clamp(120.0, 460.0).toDouble();

    await showGeneralDialog<void>(
      context: anchorContext,
      useRootNavigator: true,
      barrierDismissible: true,
      barrierLabel: '关闭 $label',
      barrierColor: Colors.black.withValues(alpha: 0.28),
      transitionDuration: const Duration(milliseconds: 120),
      pageBuilder: (dialogContext, animation, secondaryAnimation) {
        Widget buildPanel() {
          return Container(
            key: ValueKey<String>('select-panel-$id'),
            decoration: BoxDecoration(
              color: appColorsOf(anchorContext).cardSunk,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: accent.withValues(alpha: 0.35),
                width: 1.2,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.25),
                  blurRadius: 24,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            // 必须包一层 Material —— 否则 Text 找不到 Material 祖先，
            // debug 模式下会画出黄色双下划线。
            child: Material(
              color: Colors.transparent,
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(14),
                child: DefaultTextStyle(
                  style: TextStyle(
                    color: appColorsOf(anchorContext).textPrimary,
                    fontSize: 13,
                    decoration: TextDecoration.none,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final option in options)
                        _buildRow(anchorContext, dialogContext, option),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        return Stack(
          children: [
            Positioned(
              left: left,
              width: width,
              top: anchorRect.bottom + gap,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxHeight),
                child: buildPanel(),
              ),
            ),
          ],
        );
      },
      transitionBuilder: (context, animation, _, child) => FadeTransition(
        opacity: animation,
        child: child,
      ),
    );
  }

  Widget _buildRow(
    BuildContext anchorContext,
    BuildContext dialogContext,
    FloatingSelectOption option,
  ) {
    final colors = appColorsOf(anchorContext);
    final selected = option.value == (currentValue ?? currentText);
    final disabled = !option.enabled;
    return Container(
      key: option.key ?? ValueKey<String>('select-$id-opt-${option.value}'),
      decoration: BoxDecoration(
        color: selected ? accent.withValues(alpha: 0.16) : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: disabled
              ? null
              : () {
                  Navigator.of(dialogContext).maybePop();
                  onChanged(option.value);
                },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        option.title,
                        style: TextStyle(
                          color: disabled
                              ? colors.textMuted.withValues(alpha: 0.5)
                              : (selected
                                  ? accent.withValues(alpha: 0.95)
                                  : colors.textPrimary),
                          fontSize: 13,
                          fontWeight:
                              selected ? FontWeight.w600 : FontWeight.w400,
                        ),
                      ),
                      if (option.subtitle != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          option.subtitle!,
                          style: TextStyle(
                            color: colors.textMuted,
                            fontSize: 11,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (selected)
                  Icon(Icons.check_rounded, size: 16, color: accent)
                else if (disabled)
                  Icon(
                    Icons.lock_outline_rounded,
                    size: 14,
                    color: colors.textMuted.withValues(alpha: 0.5),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = appColorsOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            color: colors.textSecondary,
            fontSize: 12,
            fontWeight: FontWeight.w500,
          ),
        ),
        if (hint != null) ...[
          const SizedBox(height: 4),
          Text(
            hint!,
            style: TextStyle(color: colors.textMuted, fontSize: 11, height: 1.5),
          ),
        ],
        const SizedBox(height: 8),
        Builder(
          builder: (anchorContext) => InkWell(
            key: ValueKey<String>('select-$id'),
            borderRadius: BorderRadius.circular(12),
            onTap: () => _open(anchorContext),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: colors.cardSunk,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: accent.withValues(alpha: 0.35),
                  width: 1.2,
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      currentText,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Icon(
                    Icons.expand_more_rounded,
                    size: 20,
                    color: colors.textSecondary,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
