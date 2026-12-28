/// 悬浮窗独立设置页
///
/// ## 为什么要从主界面抽出来
///
/// 浮动字幕的调节项已经有 6 个（字号 / 透明度 / 背景色 / 位置 / 顺序 / 权限），
/// 全塞在「服务状态」卡片底部之后，主界面变成一屏半的设置面板，
/// 而真正的操作按钮（开始/停止）被挤到上面看不见的地方。
/// 用户明确要求「悬浮窗相关的设置单独一个入口」。
///
/// ## 本文件的边界
///
/// **只改设置，不碰窗口生命周期。** 这里不自己创建或销毁窗口：窗口的创建与销毁由 `OverlayController` 独占管理，
/// 页面里只通过 `TranslationService` 下设置。切位置是唯一的例外，
/// 因为它必须关窗重开（gravity 不能原地改），也走 service 的专用方法。
///
/// 也**不用下拉框**：主界面已有测试断言「语言下拉框恰好 3 个」，
/// 这里再加一个下拉框会让那条守护悄悄失效。选项数量都很少，用等宽分段按钮更直观。
library live_translate.ui.overlay_settings_screen;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:live_translate/core/overlay/overlay_controller.dart';
import 'package:live_translate/core/overlay/overlay_settings.dart';
import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/core/theme/app_theme.dart';

class OverlaySettingsScreen extends StatefulWidget {
  const OverlaySettingsScreen({super.key});

  @override
  State<OverlaySettingsScreen> createState() => _OverlaySettingsScreenState();
}

class _OverlaySettingsScreenState extends State<OverlaySettingsScreen> {
  /// 悬浮窗权限（null = 还没查出来）
  ///
  /// 与主界面同一套三态语义：查不到就是「检测中」，绝不折叠成「已授权」。
  bool? _permissionGranted;

  @override
  void initState() {
    super.initState();
    _refreshPermission();
    // v0.16.2：进页面先确保「权威设置已从磁盘恢复」。
    //
    // `TranslationService.initialize()` 里确实 await 过 load()，但那条路径
    // 一旦在冷启动早期失败（path_provider 未就绪 / prefs 抛异常），
    // `_loaded` 会保持 false，内存里只剩默认值。此后用户进设置页：
    // 看到的是默认值（16dp / 25% / 原文在上…），随手点任何一个按钮，
    // 就会把**默认值**当成新设置写回磁盘 —— 用户原本调好的值被彻底覆盖。
    // 这就是「明明保存过，重启全没了」的第二个来源。
    //
    // load() 内部幂等：已加载立即返回；未加载则重试 prepare() + 读快照。
    unawaited(_ensureSettingsLoaded());
  }

  /// 确保设置已从磁盘恢复（幂等；失败只打日志，不阻塞页面）
  Future<void> _ensureSettingsLoaded() async {
    try {
      await OverlaySettingsStore.instance.load();
    } catch (e) {
      debugPrint('[OverlaySettingsScreen] ensureLoaded failed: $e');
    }
    if (!mounted) return;
    // store 不是 ChangeNotifier，恢复完成后必须自己触发一次重建，
    // 否则页面仍停在上面 setState 之前的默认值上。
    setState(() {});
  }

  Future<void> _refreshPermission() async {
    final granted = await OverlayController.instance.hasPermission();
    if (!mounted) return;
    setState(() => _permissionGranted = granted);
  }

  Future<void> _requestPermission(TranslationService service) async {
    final granted = await OverlayController.instance.requestPermission();
    if (!mounted) return;
    setState(() => _permissionGranted = granted);

    if (!granted) {
      _toast('仍未获得「显示在其他应用上层」权限');
      return;
    }
    // 授权成功且服务在跑 → 直接补挂窗口，不让用户再点一次
    if (service.isServiceRunning) {
      final r = await service.retryOverlay();
      if (!mounted) return;
      _toast(r.ok ? '悬浮窗已显示' : '仍无法显示：${r.reason}');
    } else {
      _toast('权限已授予，回到主界面点开始即可显示');
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 4)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<TranslationService>(
      builder: (context, service, child) {
        final s = service.overlaySettings;
        // v0.34.0：跟随全局深浅模式，不再写死 0xFF121212。
        // 用户反馈：设置页在浅色模式下仍是黑底白字，与其他 Tab 不同步。
        final colors = appColorsOf(context);
        return Scaffold(
          backgroundColor: colors.scaffold,
          appBar: AppBar(
            backgroundColor: colors.scaffold,
            elevation: 0,
            title: const Text('悬浮窗设置', style: TextStyle(fontSize: 16)),
            foregroundColor: colors.textPrimary,
          ),
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
              children: [
                _buildPreview(s),
                const SizedBox(height: 16),
                _buildPermissionCard(service),
                const SizedBox(height: 12),
                _buildFontCard(service, s),
                const SizedBox(height: 12),
                _buildOpacityCard(service, s),
                const SizedBox(height: 12),
                _buildBackgroundCard(service, s),
                const SizedBox(height: 12),
                _buildTextColorCard(service, s),
                const SizedBox(height: 12),
                _buildVisibilityCard(service, s),
                const SizedBox(height: 12),
                _buildOrderCard(service, s),
                const SizedBox(height: 12),
                _buildAutoHideCard(service, s),
                const SizedBox(height: 12),
                _buildDiagnosticsCard(service),
                const SizedBox(height: 12),
                _buildPersistenceCard(service),
                const SizedBox(height: 16),
                Center(
                  child: TextButton.icon(
                    onPressed: () => _resetToDefaults(service),
                    icon: const Icon(Icons.restore_rounded, size: 16),
                    label: const Text('恢复默认值', style: TextStyle(fontSize: 12)),
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.orangeAccent,
                      minimumSize: const Size(0, 34),
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '以上改动会立刻同步到已显示的悬浮窗；'
                  '窗口没显示时也会保存，下次显示直接生效。',
                  style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 11),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 预览
  // ---------------------------------------------------------------------------

  /// 用当前设置渲染一条假字幕
  ///
  /// 为什么必须有：调字号 / 透明度 / 背景色时，窗口可能因为权限或服务未运行
  /// 根本没显示。没有预览，用户就是在「盲调」，改完不知道效果对不对。
  Widget _buildPreview(OverlaySettings s) {
    final bg = s.backgroundColor.background.withValues(alpha: s.opacity);
    // v0.23.0：预览必须跟着「文字颜色 + 阴影」走，否则用户改完看不到效果。
    final fg = s.textColor.color ?? s.backgroundColor.foreground;
    final shadows = s.textShadow
        ? const [Shadow(color: Color(0xE6000000), blurRadius: 6, offset: Offset(0, 1))]
        : null;

    Widget line(String text, double size, Color color) => Text(
      text,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: color,
        fontSize: size,
        height: 1.35,
        shadows: shadows,
      ),
    );

    final source = line(
      'Hello, this is a preview.',
      s.fontSize * 0.85,
      fg.withValues(alpha: 0.72),
    );
    final target = line('你好，这是预览效果。', s.fontSize, fg);
    // 预览必须跟着显隐走：开关拨了但预览不变，用户无从判断改的是哪一行。
    // v0.15.0：行首图标同样要跟 `showRowIcons` 走，否则拨了开关
    // 预览里图标还在，用户会以为开关没生效（真机上改的是悬浮窗）。
    Widget withIcon(IconData icon, Widget text) {
      if (!s.showRowIcons) return text;
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Icon(icon, size: 13, color: fg.withValues(alpha: 0.7)),
          ),
          const SizedBox(width: 7),
          Expanded(child: text),
        ],
      );
    }

    final sourceRow = withIcon(Icons.mic_rounded, source);
    final targetRow = withIcon(Icons.translate_rounded, target);
    final parts = [
      if (s.order == SubtitleOrder.sourceFirst && s.showSource) sourceRow,
      if (s.order == SubtitleOrder.sourceFirst && s.showTarget) targetRow,
      if (s.order == SubtitleOrder.targetFirst && s.showTarget) targetRow,
      if (s.order == SubtitleOrder.targetFirst && s.showSource) sourceRow,
    ];

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: fg.withValues(alpha: 0.12)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.visibility_rounded,
                size: 13,
                color: fg.withValues(alpha: 0.5),
              ),
              const SizedBox(width: 6),
              Text(
                '预览',
                style: TextStyle(
                  color: fg.withValues(alpha: 0.5),
                  fontSize: 11,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (parts.isEmpty)
            Text(
              '两行都已隐藏',
              style: TextStyle(color: fg.withValues(alpha: 0.6), fontSize: 12),
            )
          else
            ..._joinPreviewParts(parts),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 权限
  // ---------------------------------------------------------------------------

  /// 把预览行用 4dp 间距拼接（只在两行都有时才需要间距）
  List<Widget> _joinPreviewParts(List<Widget> parts) {
    final out = <Widget>[];
    for (final p in parts) {
      if (out.isNotEmpty) out.add(const SizedBox(height: 4));
      out.add(p);
    }
    return out;
  }

  Widget _buildPermissionCard(TranslationService service) {
    final granted = _permissionGranted;
    final Color color;
    final String text;
    if (granted == null) {
      color = Colors.grey;
      text = '检测中…';
    } else if (granted) {
      color = Colors.greenAccent;
      text = '已授权';
    } else {
      color = Colors.redAccent;
      text = '未授权（悬浮窗不能显示）';
    }

    return _card(
      title: '悬浮窗权限',
      icon: Icons.layers_rounded,
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                color: color,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          if (granted == false)
            TextButton(
              onPressed: () => _requestPermission(service),
              style: TextButton.styleFrom(
                foregroundColor: Colors.orangeAccent,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('去授权', style: TextStyle(fontSize: 12)),
            )
          else if (granted == true &&
              service.isServiceRunning &&
              !service.isOverlayVisible)
            TextButton(
              onPressed: () async {
                final r = await service.retryOverlay();
                if (!mounted) return;
                _toast(r.ok ? '悬浮窗已显示' : '仍无法显示：${r.reason}');
              },
              style: TextButton.styleFrom(
                foregroundColor: Colors.blue[300],
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('重新显示', style: TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 字号
  // ---------------------------------------------------------------------------

  Widget _buildFontCard(TranslationService service, OverlaySettings s) {
    return _card(
      title: '字幕字号',
      icon: Icons.format_size_rounded,
      trailing: Text(
        '${s.fontSize.toStringAsFixed(0)} dp',
        style: TextStyle(color: appColorsOf(context).textPrimary, fontSize: 13),
      ),
      child: Row(
        children: [
          // 用 store 当前值算，而不是 build() 捕获的 s：连点「大一点」
          // 时闭包里的 s 是点击前的旧值，会把前一次的增长覆盖掉。
          _button(
            icon: Icons.text_decrease_rounded,
            label: '小一点',
            onTap: OverlaySettingsStore.instance.current.canDecreaseFont
                ? () => service.updateOverlaySettings(
                    OverlaySettingsStore.instance.current.withSmallerFont,
                  )
                : null,
          ),
          const SizedBox(width: 8),
          _button(
            icon: Icons.text_increase_rounded,
            label: '大一点',
            onTap: OverlaySettingsStore.instance.current.canIncreaseFont
                ? () => service.updateOverlaySettings(
                    OverlaySettingsStore.instance.current.withLargerFont,
                  )
                : null,
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 背景不透明度
  // ---------------------------------------------------------------------------

  Widget _buildOpacityCard(TranslationService service, OverlaySettings s) {
    return _card(
      title: '背景不透明度',
      icon: Icons.opacity_rounded,
      // 只影响背景板，文字始终不透明 —— 这一点必须在界面上说清，
      // 否则用户会以为「调低透明度 = 字也变淡」。
      subtitle: '只影响背景板，文字始终清晰',
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final level in OverlaySettings.opacityLevels)
            _segment(
              label: '${(level * 100).round()}%',
              selected: (s.opacity - level).abs() < 0.05,
              onTap: () => service.updateOverlaySettings(
                OverlaySettingsStore.instance.current.copyWith(opacity: level),
              ),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 背景色
  // ---------------------------------------------------------------------------

  Widget _buildBackgroundCard(TranslationService service, OverlaySettings s) {
    return _card(
      title: '背景色',
      icon: Icons.palette_rounded,
      subtitle: '每个预设都自带配套文字颜色，不会出现看不清的组合',
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final preset in SubtitleBgColor.values)
            _segment(
              label: preset.label,
              selected: s.backgroundColor == preset,
              swatch: preset.background,
              onTap: () => service.updateOverlaySettings(
                OverlaySettingsStore.instance.current.copyWith(
                  backgroundColor: preset,
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 文字颜色 + 阴影（v0.23.0）
  // ---------------------------------------------------------------------------

  /// 字幕文字颜色与描边阴影
  ///
  /// 真机诉求：「悬浮窗字幕只有默认白色，看直播时背景是白色就不好看清」+
  /// 「顺便给字幕加上阴影」。这两个都是**纯文字层**的视觉参数，
  /// 与背景板无关（歌词态根本没有背景板）。
  Widget _buildTextColorCard(TranslationService service, OverlaySettings s) {
    final effective = s.textColor.color ?? s.backgroundColor.foreground;
    return _card(
      title: '字幕文字颜色',
      icon: Icons.format_color_text_rounded,
      subtitle: '白底直播建议选「纯黑」；阴影开着更容易在花背景上辨认',
      trailing: Text(
        s.textColor.label,
        style: TextStyle(color: appColorsOf(context).textPrimary, fontSize: 12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final preset in SubtitleTextColor.values)
                _segment(
                  label: preset.label,
                  selected: s.textColor == preset,
                  swatch: preset.color ?? s.backgroundColor.foreground,
                  onTap: () => service.updateOverlaySettings(
                    OverlaySettingsStore.instance.current.copyWith(
                      textColor: preset,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  '文字阴影（描边）',
                  style: TextStyle(
                    color: appColorsOf(context).textPrimary.withValues(
                      alpha: s.textShadow ? 1.0 : 0.55,
                    ),
                    fontSize: 13,
                  ),
                ),
              ),
              Switch(
                value: s.textShadow,
                onChanged: (v) => service.updateOverlaySettings(
                  OverlaySettingsStore.instance.current.copyWith(textShadow: v),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Container(
                width: 14,
                height: 14,
                decoration: BoxDecoration(
                  color: effective,
                  borderRadius: BorderRadius.circular(3),
                  border: Border.all(
                    color: appColorsOf(context).divider,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '当前生效的文字颜色',
                style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 11),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 原文 / 译文显隐
  // ---------------------------------------------------------------------------

  /// 两行字幕各自能否显示。
  ///
  /// ## 为什么这里不能用 `copyWith(showSource: false)` 直接关掉两行
  ///
  /// 两行都关掉 = 窗口里什么都没有，用户会立刻判成「悬浮窗又不见了」——
  /// 这是本项目历史上最贵的一类误判。所以这里做**互斥保护**：
  /// 关一行可以，关到第二行时改为打开另一行（等价于「至少留一行」）。
  /// 与 `translation_service` 的 `_handleOverlayCommand` 保持同一语义，
  /// 否则主侧会把值改回来，界面表现为「点了没反应」。
  Widget _buildVisibilityCard(TranslationService service, OverlaySettings s) {
    final bothOff = !s.showSource && !s.showTarget;
    return _card(
      title: '字幕内容',
      icon: Icons.visibility_rounded,
      subtitle: '至少保留一行；关掉的这一行不再占用窗口高度',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '原文（识别结果）',
                  style: TextStyle(
                    color: appColorsOf(context).textPrimary.withValues(
                      alpha: s.showSource ? 1.0 : 0.55,
                    ),
                    fontSize: 13,
                  ),
                ),
              ),
              Switch(
                value: s.showSource,
                onChanged: (v) => _setVisibility(service, source: v),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: Text(
                  '译文（翻译结果）',
                  style: TextStyle(
                    color: appColorsOf(context).textPrimary.withValues(
                      alpha: s.showTarget ? 1.0 : 0.55,
                    ),
                    fontSize: 13,
                  ),
                ),
              ),
              Switch(
                value: s.showTarget,
                onChanged: (v) => _setVisibility(service, target: v),
              ),
            ],
          ),
          if (bothOff)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '两行都关掉会导致窗口空白，已自动保留原文。',
                style: TextStyle(color: Colors.orangeAccent, fontSize: 11),
              ),
            ),
          const SizedBox(height: 10),
          Divider(color: appColorsOf(context).divider, height: 1),
          const SizedBox(height: 10),
          // ---- 行首图标（用户点名要的开关）----
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '行首图标',
                      style: TextStyle(
                        color: appColorsOf(context).textPrimary.withValues(
                          alpha: s.showRowIcons ? 1.0 : 0.55,
                        ),
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '每行左侧的 🎤 / 文A 小图标；关掉后正文可用宽度多 20dp',
                      style: TextStyle(
                        color: appColorsOf(context).textMuted,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
              Switch(
                value: s.showRowIcons,
                onChanged: (v) => service.updateOverlaySettings(
                  OverlaySettingsStore.instance.current.copyWith(
                    showRowIcons: v,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 设置显隐（带「至少留一行」保护）
  ///
  /// ## v0.15.0：必须基于**最新**设置算，不能用 build() 里的旧快照
  ///
  /// 旧实现把 `build()` 捕获的 `s` 传进来。用户连点两个开关时，第二次
  /// 点击回调里闭包持有的还是**第一次点击之前**的 `s`，于是
  /// `s.copyWith(...)` 会把第一项刚改的值又写回旧值 —— 表现是
  /// 「改一个生效，改第二个把第一个弹回去」，用户会说「配置存不住」。
  ///
  /// 权威值永远从 `OverlaySettingsStore.instance.current` 读。
  Future<void> _setVisibility(
    TranslationService service, {
    bool? source,
    bool? target,
  }) async {
    var next = OverlaySettingsStore.instance.current.copyWith(
      showSource: source,
      showTarget: target,
    );
    if (!next.showSource && !next.showTarget) {
      // 两个都关 → 以「这次想关的那个」为代价，把另一个打开
      next = source == false
          ? next.copyWith(showTarget: true)
          : next.copyWith(showSource: true);
      _toast('至少保留一行字幕');
    }
    await service.updateOverlaySettings(next);
  }

  /// 恢复默认值（只清 overlay.*，不动语言/模型选择）
  Future<void> _resetToDefaults(TranslationService service) async {
    final next = await OverlaySettingsStore.instance.resetToDefaults();
    await service.updateOverlaySettings(next);
    if (!mounted) return;
    _toast('已恢复默认设置');
  }

  // ---------------------------------------------------------------------------
  // 双语顺序
  // ---------------------------------------------------------------------------

  Widget _buildOrderCard(TranslationService service, OverlaySettings s) {
    return _card(
      title: '双语顺序',
      icon: Icons.swap_vert_rounded,
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final order in SubtitleOrder.values)
            _segment(
              label: order.label,
              selected: s.order == order,
              onTap: s.order == order
                  ? null
                  : () => service.updateOverlaySettings(
                      OverlaySettingsStore.instance.current.copyWith(
                        order: order,
                      ),
                    ),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 字幕停留时间（v0.19.0）
  // ---------------------------------------------------------------------------

  /// 用户要求：「一段话说完之后，字幕还是会留在那里，希望做一个超时消失的限制」
  Widget _buildAutoHideCard(TranslationService service, OverlaySettings s) {
    return _card(
      title: '字幕停留时间',
      icon: Icons.timer_outlined,
      subtitle: '最后一条字幕后等待多久自动消失；说话过程中会不断重置',
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final sec in OverlaySettings.autoHideChoices)
            _segment(
              label: sec == 0 ? '不隐藏' : '$sec 秒',
              selected: s.autoHideSeconds == sec,
              onTap: s.autoHideSeconds == sec
                  ? null
                  : () => service.updateOverlaySettings(
                      OverlaySettingsStore.instance.current.copyWith(
                        autoHideSeconds: sec,
                      ),
                    ),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 原生诊断摘要
  // ---------------------------------------------------------------------------

  Widget _buildPersistenceCard(TranslationService service) {
    final store = OverlaySettingsStore.instance;
    final current = store.current;
    return _card(
      title: '设置保存诊断',
      icon: Icons.save_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            store.describePersistence(),
            style: TextStyle(
              color: appColorsOf(context).textSecondary,
              fontSize: 12,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '当前已恢复：${current.toString()}',
            style: TextStyle(
              color: appColorsOf(context).textMuted,
              fontSize: 11,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '操作后请重启 App 再看本诊断；若只在本次运行变化，表示写入未落盘。',
            style: TextStyle(
              color: appColorsOf(context).textMuted,
              fontSize: 11,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDiagnosticsCard(TranslationService service) {
    final diag = service.overlayDiagnostics;

    // 三态：null 永远是「未知」，不折算成 true。这条判据被真机反复教育过。
    String tri(bool? v) => v == null ? '未知' : (v ? '是' : '否');

    return _card(
      title: '窗口诊断',
      icon: Icons.bug_report_rounded,
      trailing: TextButton.icon(
        onPressed: () => service.refreshOverlayDiagnostics(),
        icon: const Icon(Icons.refresh_rounded, size: 15),
        label: const Text('刷新', style: TextStyle(fontSize: 12)),
        style: TextButton.styleFrom(
          foregroundColor: Colors.blue[300],
          padding: EdgeInsets.zero,
          minimumSize: const Size(0, 28),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '挂载：${tri(diag?.viewAttached)}　'
            '几何可见：${tri(diag?.geometryLooksVisible)}　'
            '已绘制：${tri(diag?.contentActuallyPainted)}',
            style: TextStyle(
              color: appColorsOf(context).textSecondary,
              fontSize: 12,
              height: 1.5,
            ),
          ),
          // 原始摘要（原生侧读到的五项）。出问题时用户可以直接复制这一段。
          const SizedBox(height: 6),
          Text(
            diag == null ? '尚未读取到原生状态' : diag.toString(),
            style: TextStyle(
              color: appColorsOf(context).textMuted,
              fontSize: 11,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 基础组件
  // ---------------------------------------------------------------------------

  Widget _card({
    required String title,
    required IconData icon,
    required Widget child,
    String? subtitle,
    Widget? trailing,
  }) {
    // v0.34.0：卡片底色 / 描边 / 文字全部跟随主题。
    // 旧实现用 `Colors.white.withValues(alpha: 0.04)` 造「半透明白卡」，
    // 在浅色主题下等于在浅底上再叠一层几乎看不见的白，整页发灰且
    // 标题（grey[300]）比背景还亮 —— 真机截图里就是「字看不见」。
    final colors = appColorsOf(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      decoration: BoxDecoration(
        color: colors.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: colors.textMuted),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(color: colors.textPrimary, fontSize: 13),
                ),
              ),
              if (trailing != null) trailing,
            ],
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 6),
            Text(
              subtitle,
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 11,
                height: 1.4,
              ),
            ),
          ],
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }

  Widget _button({
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
  }) {
    final colors = appColorsOf(context);
    final enabled = onTap != null;
    final color = enabled ? colors.textPrimary : colors.textMuted;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          height: 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: colors.cardSunk,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 6),
              Text(label, style: TextStyle(color: color, fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _segment({
    required String label,
    required bool selected,
    required VoidCallback? onTap,
    Color? swatch,
  }) {
    // 选中态用边框 + 提亮，不靠颜色区分 —— 深色底上单靠色差在户外几乎看不出。
    final colors = appColorsOf(context);
    final active = selected;
    final fg = active ? colors.textPrimary : colors.textSecondary;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: active ? colors.cardSunk : colors.card,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active
                ? colors.primaryGlow.withValues(alpha: 0.7)
                : colors.divider,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (swatch != null) ...[
              Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: swatch,
                  borderRadius: BorderRadius.circular(3),
                  border: Border.all(color: appColorsOf(context).divider),
                ),
              ),
              const SizedBox(width: 6),
            ],
            Text(
              label,
              style: TextStyle(
                color: fg,
                fontSize: 12,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
