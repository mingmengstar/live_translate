/// 首页
///
/// App 的第一屏，承载：
/// - 当前引擎状态（Mock / 真实引擎）
/// - 模型状态（缺失 / 已就绪）与「导入模型」入口
/// - 「进入翻译控制台」主入口（MainScreen 作为二级页）
library live_translate.ui.home_screen;
import 'dart:async' show unawaited;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:live_translate/core/model/download_manager.dart';
import 'package:live_translate/core/model/model_storage.dart';
import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/download_manager_screen.dart';
import 'package:live_translate/ui/main_screen.dart';
import 'package:live_translate/ui/theme_screen.dart';
import 'package:live_translate/ui/widgets/app_bottom_nav.dart';
import 'package:live_translate/core/theme/app_theme.dart';
import 'package:live_translate/ui/widgets/collapsing_title_bar.dart';

/// 首屏悬浮窗异常提示条的占位高度（v0.37.0）
///
/// 提示条是浮在滚动内容之上的独立层，必须有固定占位，
/// 否则会压住第一张卡片。实际渲染高度超出时由内容自然遮挡。
const double kOverlayAlertHeight = 104;

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    this.themeMode = AppThemeMode.system,
    this.palette = MonetPalette.defaultBlue,
    this.onThemeChanged,
  });

  /// 当前主题模式（v0.33.0，由根 `main.dart` 下发）
  final AppThemeMode themeMode;

  /// 当前莫奈配色（v0.33.0）
  final MonetPalette palette;

  /// 主题变更回调（v0.33.0）。为 null 时（测试里直接 new）不落盘也不广播。
  final void Function(AppThemeMode mode, MonetPalette palette)? onThemeChanged;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  ModelStatus? _modelStatus;
  bool _checkingModels = true;

  /// 当前底部导航 Tab（v0.33.0）：0=翻译 1=下载 2=设置
  int _tabIndex = 0;

  /// v0.36.0：已访问过的 Tab。IndexedStack 会预构建所有子页，
  /// 导致没打开过的「下载」页也在后台跑 _refresh() / 监听队列，
  /// 既浪费又在 flutter test 里干扰 pumpAndSettle。改成首次访问才构建。
  final Set<int> _visitedTabs = <int>{0};

  @override
  void initState() {
    super.initState();
    _refreshModelStatus();
    // v0.21.0：下载在后台跑完之后，用户可能正停在首页。
    // 这里监听队列：一有「待热切换」标记就刷新模型状态并切换引擎，
    // 不用等用户自己回到「模型管理」页。
    _downloads.addListener(_onDownloadsChanged);
    unawaited(_downloads.load());
  }

  final DownloadManager _downloads = DownloadManager.instance;

  void _onDownloadsChanged() {
    if (!mounted) return;
    // 首屏要显示「下载中 N」入口，队列一变就得重建
    setState(() {});
    if (!_downloads.consumeReloadPending()) return;
    unawaited(_handleDownloadFinished());
  }

  Future<void> _handleDownloadFinished() async {
    await _refreshModelStatus();
    if (!mounted) return;
    final service = context.read<TranslationService>();
    try {
      await service.reloadEngines();
    } catch (e) {
      debugPrint('[HomeScreen] reloadEngines after download failed: $e');
    }
  }

  @override
  void dispose() {
    _downloads.removeListener(_onDownloadsChanged);
    super.dispose();
  }

  Future<void> _refreshModelStatus() async {
    if (mounted) setState(() => _checkingModels = true);
    final status = await ModelStorage.instance.inspect();
    if (!mounted) return;
    setState(() {
      _modelStatus = status;
      _checkingModels = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final service = context.watch<TranslationService>();

    // v0.33.0：首页改为三 Tab 容器（翻译 / 下载 / 设置），
    // 底部导航是液态玻璃悬浮胶囊。原首页的「模型状态 / 引擎状态 /
    // 进入控制台」等内容已经并入对应 Tab，不再单独呈现。
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      // v0.37.2：不避让顶部安全区 —— 顶部毛玻璃要从状态栏（屏幕最顶端）
      // 开始铺，否则状态栏那一截是未模糊的裸内容（用户指出的「上面还有
      // 一截」）。标题与内容各自用 MediaQuery.padding.top 自己让位。
      body: SafeArea(
        top: false,
        bottom: false,
        child: Column(
          children: [
            Expanded(
              child: IndexedStack(
                index: _tabIndex,
                children: [
                  _buildTranslateHome(context, service),
                  // v0.36.0：下载 / 设置 Tab 也挂同款毛玻璃标题条，
                  // 内容传 topInset 让出首屏，滚动时从玻璃后透出。
                  if (_visitedTabs.contains(1))
                    CollapsingTitleBar(
                      title: '模型下载',
                      subtitle: '识别 / VAD / 翻译模型按需下载，可自由组合',
                      statusBarHeight: MediaQuery.paddingOf(context).top,
                      child: DownloadTab(
                        topInset: MediaQuery.paddingOf(context).top +
                            kLargeTitleBarHeight +
                            kTitleContentSpacing,
                      ),
                    )
                  else
                    const SizedBox.shrink(),
                  if (_visitedTabs.contains(2))
                    CollapsingTitleBar(
                      title: '设置',
                      subtitle: '外观与偏好，改动立即生效',
                      statusBarHeight: MediaQuery.paddingOf(context).top,
                      child: SettingsTabHost(
                        themeMode: widget.themeMode,
                        palette: widget.palette,
                        onChanged: _handleThemeChanged,
                        topInset: MediaQuery.paddingOf(context).top +
                            kLargeTitleBarHeight +
                            kTitleContentSpacing,
                      ),
                    )
                  else
                    const SizedBox.shrink(),
                ],
              ),
            ),
            AppBottomNav(
              items: const [
                AppNavItem(
                  icon: Icons.translate_outlined,
                  activeIcon: Icons.translate_rounded,
                  label: '翻译',
                ),
                AppNavItem(
                  icon: Icons.download_outlined,
                  activeIcon: Icons.download_rounded,
                  label: '下载',
                ),
                AppNavItem(
                  icon: Icons.settings_outlined,
                  activeIcon: Icons.settings_rounded,
                  label: '设置',
                ),
              ],
              currentIndex: _tabIndex,
              onTap: (i) => setState(() {
                _tabIndex = i;
                _visitedTabs.add(i);
              }),
            ),
          ],
        ),
      ),
    );
  }

  /// 切换主题（v0.33.0）
  void _handleThemeChanged(AppThemeMode mode, MonetPalette palette) {
    ThemeController.instance.apply(mode, palette);
    widget.onThemeChanged?.call(mode, palette);
  }

  /// 翻译 Tab（v0.33.0）
  ///
  /// 顶部固定品牌行（含模型状态徽章与导入入口），下面直接复用
  /// `MainScreen(embedded: true)` —— 引擎选择 / 服务状态 / 语言设置
  /// 这套实现只有一份，避免两处分叉。
  Widget _buildTranslateHome(BuildContext context, TranslationService service) {
    // v0.37.0：固定悬浮玻璃条改为「大标题 + 滚动收缩玻璃」。
    //
    // 用户参照 LSposed 管理器给出的形态：首屏顶部留白 + 大号标题，
    // 向下滚动时标题滑进顶部并被毛玻璃模糊，滚过标题高度后稳定成
    // 一条压缩玻璃条。旧的固定条把内容整体下顶，用户反馈「靠太紧了、
    // 很逼仄」，而且它会盖住滚动到顶部的按钮（ci_test #37 失败原因）。
    final statusBar = MediaQuery.paddingOf(context).top;
    final contentTop =
        statusBar + kLargeTitleBarHeight + kTitleContentSpacing;

    return CollapsingTitleBar(
      title: '实时翻译',
      subtitle: '系统内录 · 端侧实时字幕',
      statusBarHeight: statusBar,
      trailing: _buildStatusBadge(),
      // 悬浮窗异常提示（BUG-2）摆在首屏最上方，随内容滚动，
      // 由 MainScreen 之外的这里插入，保证不被标题层遮挡；
      // 有提示时内容区多让出 kOverlayAlertHeight，避免压住首张卡片。
      child: Stack(
        children: [
          Positioned.fill(
            child: MainScreen(
              embedded: true,
              topInset: contentTop +
                  (service.overlayNote != null ? kOverlayAlertHeight : 0),
            ),
          ),
          if (service.overlayNote != null)
            Positioned(
              top: contentTop,
              left: 16,
              right: 16,
              child: _buildOverlayAlert(service),
            ),
        ],
      ),
    );
  }

  /// 模型状态徽章（v0.37.0：从原品牌行抽出的独立徽章）
  ///
  /// 大标题已由 [CollapsingTitleBar] 承担，原「图标 + 两行文字 + 徽章」
  /// 的品牌行不再需要。徽章本身放在忽略指针的标题层里显示，
  /// 所以去掉了原来的点击重新检测交互（检测在每次进页面时自动跑）。
  Widget _buildStatusBadge() {
    final colors = appColorsOf(context);
    final status = _modelStatus;
    final ready = status?.isReady ?? false;

    final Color badgeColor;
    final String badgeText;
    if (_checkingModels) {
      badgeColor = colors.textMuted;
      badgeText = '检测中';
    } else if (status == null || status.hasError) {
      badgeColor = colors.warning;
      badgeText = '无法检测';
    } else if (ready) {
      badgeColor = colors.success;
      badgeText = '就绪';
    } else {
      badgeColor = colors.warning;
      badgeText = '缺模型';
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: badgeColor.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: badgeColor.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: badgeColor,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            badgeText,
            style: TextStyle(
              color: badgeColor,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  /// 悬浮窗异常提示条（首屏可见）
  ///
  /// ## 为什么必须有这一块（BUG-2）
  ///
  /// 真机复测时用户只说得出「点了开始没出现悬浮窗，不知道它在哪里」。
  /// 原因是失败信息此前只写在控制台页的「服务状态」卡片里 —— 而用户
  /// 点完开始往往就切到别的 App 了，根本不会再回来看这一行。
  ///
  /// 这里把三件事同时摆到首屏：
  /// 1. 一句话结论（[TranslationService.overlayNote]）；
  /// 2. 机器可读错误码（`PERMISSION` / `SERVICE_START` / `NOT_ATTACHED`），
  ///    便于用户直接把码报回来，无需翻 logcat；
  /// 3. 一个「重新显示」按钮，权限补授权后无需停止再启动。
  ///
  /// 错误码到人话的映射刻意放在 UI 层：`TranslationService` 只负责
  /// 透传 code，不该关心怎么措辞。
  Widget _buildOverlayAlert(TranslationService service) {
    final code = service.overlayErrorCode;
    final hint = _overlayCodeHint(code);
    final colors = appColorsOf(context);
    final warn = colors.warning;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: warn.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: warn.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.layers_clear_rounded, size: 16, color: warn),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '悬浮字幕未显示',
                  style: TextStyle(
                    color: warn,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (code != null)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: warn.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    code,
                    style: TextStyle(
                      color: warn,
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            service.overlayNote!,
            style: TextStyle(
              color: colors.textSecondary,
              fontSize: 12,
              height: 1.6,
            ),
          ),
          if (hint != null) ...[
            const SizedBox(height: 6),
            Text(
              hint,
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 11,
                height: 1.6,
              ),
            ),
          ],
          if (service.isServiceRunning) ...[
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: () async {
                  final result = await service.retryOverlay();
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        result.ok
                            ? '悬浮窗已显示'
                            : '仍无法显示：${result.reason}',
                      ),
                    ),
                  );
                },
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('重新显示', style: TextStyle(fontSize: 12)),
                style: TextButton.styleFrom(
                  foregroundColor: warn,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 把悬浮窗错误码翻译成「用户下一步该做什么」
  ///
  /// 只覆盖悬浮窗结果里已知的几个错误码；未知码返回 null，
  /// 让 `overlayNote` 的原文承担说明职责。
  static String? _overlayCodeHint(String? code) {
    switch (code) {
      case 'PERMISSION':
        return '请到「设置 → 应用 → 实时翻译 → 显示在其他应用上层」开启权限后，'
            '回来点上面的「重新显示」。';
      case 'SERVICE_START':
        return '悬浮窗服务被系统拒绝启动。常见原因是应用刚切到后台触发了'
            '后台启动限制，请把 App 切回前台再点「重新显示」。';
      case 'NOT_ATTACHED':
        return '窗口服务起来了但没有挂到屏幕上。通常是权限被系统临时收回，'
            '请确认悬浮窗权限处于开启状态后重试。';
      case 'IN_FLIGHT':
        return '上一次显示还在进行中，稍等一秒再试。';
      case 'NOT_RUNNING':
        return '翻译服务未运行，先在控制台点开始。';
      default:
        return null;
    }
  }
}

