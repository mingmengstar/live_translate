/// 主界面 UI
/// 深色卡片式设计，包含发光的蓝色播放/停止按钮
library live_translate.ui.main_screen;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:live_translate/core/engine/engine.dart';
import 'package:live_translate/core/i18n/language_registry.dart';
import 'package:live_translate/core/audio/vad/vad_types.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/overlay/overlay_controller.dart';
import 'package:live_translate/core/overlay/overlay_settings.dart';
import 'package:live_translate/core/service/translation_service.dart';

/// 检测是否在测试环境中
bool _isTestEnvironment() {
  // 通过判断 WidgetsBinding 类型来检测测试环境
  try {
    // 在 flutter_test 中，WidgetsBinding.instance 是 TestWidgetsFlutterBinding
    return WidgetsBinding.instance.runtimeType.toString().contains('Test');
  } catch (_) {
    return false;
  }
}

/// 测试环境标记，避免重复检测
final bool _kIsTestEnvironment = _isTestEnvironment();

/// 语言下拉框单个条目的固定高度（dp）
///
/// 为什么必须固定：`DropdownButton` 不设 `itemHeight` 时会按内容撑高，
/// 12 个语种加起来远超一屏，菜单会被压到屏幕边缘并把每一项挤扁。
const double kDropdownItemHeight = 48.0;

/// 语言下拉菜单的最大高度（dp）
///
/// 约等于 6 项 + 上下 padding。超过这个高度就内部滚动，
/// 保证菜单永远完整落在屏幕内，且三个下拉框行为一致。
const double kDropdownMenuMaxHeight = kDropdownItemHeight * 6 + 16;

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with TickerProviderStateMixin {
  late AnimationController _glowController;
  late AnimationController _pulseController;
  late Animation<double> _glowAnimation;
  late Animation<double> _pulseAnimation;

  /// 悬浮窗权限是否已授予（null = 还没查出来）
  ///
  /// 为什么在 State 里缓存：`hasPermission()` 走 MethodChannel 是异步的，
  /// `build()` 里不能 await。查到之前显示「检测中…」而不是误报「未授权」。
  bool? _overlayPermissionGranted;

  @override
  void initState() {
    super.initState();
    _refreshOverlayPermission();

    // 发光动画控制器 - 只在非测试环境创建动画
    if (!_kIsTestEnvironment) {
      _glowController = AnimationController(
        duration: const Duration(seconds: 2),
        vsync: this,
      )..repeat(reverse: true);

      _glowAnimation = Tween<double>(begin: 0.3, end: 1.0).animate(
        CurvedAnimation(parent: _glowController, curve: Curves.easeInOut),
      );

      // 脉冲动画控制器（运行时）
      _pulseController = AnimationController(
        duration: const Duration(milliseconds: 1000),
        vsync: this,
      );

      _pulseAnimation = Tween<double>(begin: 1.0, end: 1.1).animate(
        CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
      );
    } else {
      // 测试环境：创建虚拟控制器避免空指针，不启动动画循环
      _glowController = AnimationController(
        duration: const Duration(milliseconds: 1),
        vsync: this,
      );
      _glowAnimation = AlwaysStoppedAnimation(0.5);

      _pulseController = AnimationController(
        duration: const Duration(milliseconds: 1),
        vsync: this,
      );
      _pulseAnimation = AlwaysStoppedAnimation(1.0);
    }
  }

  @override
  void dispose() {
    _glowController.dispose();
    _pulseController.dispose();
    super.dispose();
  }

  /// 查询一次悬浮窗权限并写进 State
  ///
  /// 失败（测试环境 / 通道不可用）时置 false —— 宁可显示「未授权」
  /// 也不要卡在「检测中…」，因为后者会让用户不知道该做什么。
  Future<void> _refreshOverlayPermission() async {
    final granted = await OverlayController.instance.hasPermission();
    if (!mounted) return;
    setState(() => _overlayPermissionGranted = granted);
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<TranslationService>(
      builder: (context, service, child) {
        // 服务运行时启动脉冲动画（测试环境跳过动画循环）
        if (!_kIsTestEnvironment) {
          if (service.isServiceRunning && !_pulseController.isAnimating) {
            _pulseController.repeat(reverse: true);
          } else if (!service.isServiceRunning &&
              _pulseController.isAnimating) {
            _pulseController.stop();
            _pulseController.reset();
          }
        }

        return Scaffold(
          backgroundColor: const Color(0xFF121212),
          body: SafeArea(
            child: Column(
              children: [
                // 顶部状态栏区域
                _buildHeader(context, service),

                // 主内容区域
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      children: [
                        // 主控制卡片
                        _buildMainControlCard(context, service),

                        const SizedBox(height: 16),

                        // 状态信息卡片
                        _buildStatusCard(context, service),

                        const SizedBox(height: 16),

                        // 悬浮窗原生诊断（v0.12.0）：把 OverlayService 的
                        // 5 条静默失败路径变成屏幕上的布尔值，不再靠 logcat 猜。
                        _buildOverlayDiagnosticsCard(context, service),

                        const SizedBox(height: 16),

                        // 性能埋点：先测后改，见 translation_perf_stats.dart
                        _buildPerfCard(service),

                        const SizedBox(height: 16),

                        // 语言设置卡片
                        _buildLanguageCard(context, service),

                        const SizedBox(height: 16),

                        // 引擎选择卡片
                        _buildEngineCard(context, service),

                        const SizedBox(height: 16),

                        // 字幕历史卡片
                        _buildSubtitleHistoryCard(context, service),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 顶部头部
  Widget _buildHeader(BuildContext context, TranslationService service) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        border: Border(
          bottom: BorderSide(
            color: Colors.blue.withValues(alpha: 0.2),
            width: 1,
          ),
        ),
      ),
      child: Row(
        children: [
          // 返回按钮（作为二级页进入时显示）
          if (Navigator.of(context).canPop())
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: InkWell(
                onTap: () => Navigator.of(context).maybePop(),
                borderRadius: BorderRadius.circular(10),
                child: Container(
                  width: 36,
                  height: 36,
                  alignment: Alignment.center,
                  child: Icon(
                    Icons.arrow_back_rounded,
                    color: Colors.grey[400],
                    size: 20,
                  ),
                ),
              ),
            ),
          // 应用图标和标题
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Colors.blue.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(12),
            ),
            child: const Icon(
              Icons.translate_rounded,
              color: Colors.blue,
              size: 28,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '实时翻译',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.5,
                  ),
                ),
                Text(
                  service.statusMessage,
                  style: TextStyle(color: Colors.grey[400], fontSize: 12),
                ),
              ],
            ),
          ),
          // 状态指示灯
          AnimatedContainer(
            duration: const Duration(milliseconds: 300),
            width: 12,
            height: 12,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: service.isServiceRunning
                  ? Colors.greenAccent
                  : (service.lastError != null
                        ? Colors.redAccent
                        : Colors.grey),
              boxShadow: service.isServiceRunning
                  ? [
                      BoxShadow(
                        color: Colors.greenAccent.withValues(alpha: 0.6),
                        blurRadius: 8,
                        spreadRadius: 2,
                      ),
                    ]
                  : null,
            ),
          ),
        ],
      ),
    );
  }

  /// 主控制卡片（大按钮）
  Widget _buildMainControlCard(
    BuildContext context,
    TranslationService service,
  ) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: Colors.blue.withValues(alpha: 0.2), width: 1),
        boxShadow: [
          BoxShadow(
            color: Colors.blue.withValues(alpha: 0.05),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        children: [
          // 状态文本
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 300),
            child: Text(
              service.isServiceRunning ? '正在监听系统音频...' : '点击开始实时翻译',
              key: ValueKey(service.isServiceRunning),
              style: TextStyle(
                color: service.isServiceRunning
                    ? Colors.blue[300]
                    : Colors.grey[400],
                fontSize: 16,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),

          const SizedBox(height: 32),

          // 发光播放/停止按钮
          AnimatedBuilder(
            animation: Listenable.merge([_glowAnimation, _pulseAnimation]),
            builder: (context, child) {
              final isRunning = service.isServiceRunning;
              final glowIntensity = isRunning
                  ? _pulseAnimation.value * _glowAnimation.value
                  : _glowAnimation.value;
              final scale = isRunning ? _pulseAnimation.value : 1.0;

              return Transform.scale(
                scale: scale,
                child: GestureDetector(
                  onTap: () => service.toggleService(),
                  child: Container(
                    width: 100,
                    height: 100,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: RadialGradient(
                        colors: isRunning
                            ? [
                                Colors.redAccent.withValues(alpha: 0.9),
                                Colors.redAccent.withValues(alpha: 0.6),
                                Colors.redAccent.withValues(alpha: 0.2),
                              ]
                            : [
                                Colors.blue.withValues(alpha: 0.9),
                                Colors.blue.withValues(alpha: 0.6),
                                Colors.blue.withValues(alpha: 0.2),
                              ],
                        stops: const [0.0, 0.5, 1.0],
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: (isRunning ? Colors.redAccent : Colors.blue)
                              .withValues(alpha: 0.4 * glowIntensity),
                          blurRadius: 30 * glowIntensity,
                          spreadRadius: 5 * glowIntensity,
                        ),
                        BoxShadow(
                          color: (isRunning ? Colors.redAccent : Colors.blue)
                              .withValues(alpha: 0.2 * glowIntensity),
                          blurRadius: 60 * glowIntensity,
                          spreadRadius: 15 * glowIntensity,
                        ),
                      ],
                    ),
                    child: Center(
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 200),
                        transitionBuilder: (child, animation) {
                          return RotationTransition(
                            turns: animation,
                            child: ScaleTransition(
                              scale: animation,
                              child: child,
                            ),
                          );
                        },
                        child: Icon(
                          isRunning
                              ? Icons.stop_rounded
                              : Icons.play_arrow_rounded,
                          key: ValueKey(isRunning),
                          color: Colors.white,
                          size: 44,
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),

          const SizedBox(height: 24),

          // 当前识别文本预览
          if (service.currentPartialText.isNotEmpty ||
              service.currentTranslatedPartial.isNotEmpty)
            _buildLivePreview(service),
        ],
      ),
    );
  }

  /// 实时预览区域
  Widget _buildLivePreview(TranslationService service) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF2A2A2A),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: Colors.blue.withValues(alpha: 0.15),
          width: 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.mic_rounded, size: 16, color: Colors.blue[300]),
              const SizedBox(width: 8),
              Text(
                '实时识别',
                style: TextStyle(
                  color: Colors.blue[300],
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 200),
            child: Text(
              service.currentPartialText.isNotEmpty
                  ? service.currentPartialText
                  : '等待语音输入...',
              key: ValueKey(service.currentPartialText),
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.9),
                fontSize: 15,
                height: 1.4,
              ),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (service.currentTranslatedPartial.isNotEmpty) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Icon(
                  Icons.translate_rounded,
                  size: 16,
                  color: Colors.greenAccent[200],
                ),
                const SizedBox(width: 8),
                Text(
                  '实时翻译',
                  style: TextStyle(
                    color: Colors.greenAccent[200],
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: Text(
                service.currentTranslatedPartial,
                key: ValueKey(service.currentTranslatedPartial),
                style: TextStyle(
                  color: Colors.greenAccent[100],
                  fontSize: 15,
                  height: 1.4,
                ),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 状态信息卡片
  Widget _buildStatusCard(BuildContext context, TranslationService service) {
    return _buildCard(
      title: '服务状态',
      icon: Icons.info_outline_rounded,
      child: Column(
        children: [
          _buildStatusRow(
            '运行状态',
            service.isServiceRunning ? '运行中' : '已停止',
            valueColor: service.isServiceRunning
                ? Colors.greenAccent
                : Colors.grey,
          ),
          _buildStatusRow(
            'ASR 引擎',
            service.engineManager.currentASR?.displayName ?? '未选择',
          ),
          _buildStatusRow(
            'MT 引擎',
            service.engineManager.currentMT?.displayName ?? '未选择',
          ),
          // VAD 后端：Silero 模型缺失时会自动降级能量 VAD，
          // 用户需要知道「为什么音频切分效果不如预期」。
          if (service.vadBackendNote != null)
            _buildStatusRow('VAD 后端', service.vadBackendNote!),
          _buildStatusRow(
            '语言方向',
            '${service.mtSourceLang} → ${service.mtTargetLang}',
          ),
          // 悬浮窗状态：窗口没弹出来时这里会显示具体原因（权限被拒 /
          // 服务启动失败），用户不必去翻 logcat 才知道发生了什么。
          _buildStatusRow(
            '悬浮窗',
            service.isOverlayVisible ? '已显示' : (service.overlayNote ?? '未显示'),
            valueColor: service.isOverlayVisible
                ? Colors.greenAccent
                : (service.overlayNote != null
                      ? Colors.orangeAccent
                      : Colors.grey),
          ),
          // 悬浮窗权限：**单独一行，且带一键授权入口**
          //
          // ## 为什么它必须独立于「悬浮窗状态」那行
          //
          // 真机上排查发现：`appops get <pkg> SYSTEM_ALERT_WINDOW` 返回
          // `default`（= 未授权）时，`Settings.canDrawOverlays()` 是 false，
          // 插件 `showOverlay()` 第一句 `checkOverlayPermission()` 就不通过，
          // 直接 `result.error("PERMISSION")` 返回 —— 窗口根本没有被创建。
          //
          // 而「悬浮窗」那行只会显示一句「未获得权限」，用户看完仍然不知道
          // 该点哪里。这里把权限状态与授权按钮并排放出来，
          // 让「授权 → 重试」变成两次点击之内能完成的事。
          _buildOverlayPermissionRow(context, service),
          // 服务在跑但窗口没出来 → 给一个直接补上的入口
          if (service.isServiceRunning && !service.isOverlayVisible)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: () async {
                  final r = await service.retryOverlay();
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(r.ok ? '悬浮窗已显示' : '仍无法显示：${r.reason}'),
                    ),
                  );
                },
                icon: const Icon(Icons.fullscreen_rounded, size: 16),
                label: const Text('重新显示', style: TextStyle(fontSize: 12)),
                style: TextButton.styleFrom(foregroundColor: Colors.blue[300]),
              ),
            ),
          // 引擎选择原因：模型缺失 / 加载失败时会说明为何是 Mock，
          // 避免用户「下载了模型却还在跑 Mock」的困惑。
          if (service.engineNote != null)
            _buildStatusRow('引擎说明', service.engineNote!),
          if (service.lastError != null)
            _buildStatusRow(
              '最后错误',
              service.lastError!,
              valueColor: Colors.redAccent,
              isError: true,
            ),
          const SizedBox(height: 8),
          _buildOverlaySettingsRow(context, service),
        ],
      ),
    );
  }

  /// 悬浮窗显示设置（字号 / 透明度 / 位置）
  ///
  /// 为什么主界面也要有一份：悬浮窗上的按钮只在窗口可见时够得着。
  /// 用户收起窗口、或窗口因权限没弹出来时，仍需能预先调好这些值。
  /// 而且这里的改动会立刻同步到已显示的窗口上（走 shareData）。
  Widget _buildOverlaySettingsRow(
    BuildContext context,
    TranslationService service,
  ) {
    final s = service.overlaySettings;
    // 用 `Wrap` 而不是 `Row`：这一行已经有 5 个控件，最窄的机型
    // （320dp 宽 + 系统字号放大）会直接 RenderFlex overflow。
    // Wrap 让它在放不下时自动折行，不必为每种屏宽调间距。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.tune_rounded, size: 15, color: Colors.grey[500]),
            const SizedBox(width: 8),
            Text(
              '悬浮窗设置',
              style: TextStyle(color: Colors.grey[400], fontSize: 12),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            // 字号 - / 值 / 字号 +
            _buildSettingChip(
              icon: Icons.text_decrease_rounded,
              tooltip: '减小悬浮窗字号',
              onTap: s.canDecreaseFont
                  ? () => service.updateOverlaySettings(s.withSmallerFont)
                  : null,
            ),
            Text(
              s.fontSize.toStringAsFixed(0),
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
            _buildSettingChip(
              icon: Icons.text_increase_rounded,
              tooltip: '增大悬浮窗字号',
              onTap: s.canIncreaseFont
                  ? () => service.updateOverlaySettings(s.withLargerFont)
                  : null,
            ),
            // 背景不透明度
            _buildSettingChip(
              icon: Icons.opacity_rounded,
              tooltip: '悬浮窗背景不透明度（当前 ${(s.opacity * 100).round()}%，'
                  '只影响背景，文字始终清晰）',
              onTap: () => service.updateOverlaySettings(s.withNextOpacity),
              label: '${(s.opacity * 100).round()}%',
            ),
            // 背景色预设
            //
            // 为什么值得给一个专门的 chip 而不是塞进「透明度」：
            // 用户要解决的第一个问题是「它到底有没有出来」。
            // 深色底 + 深色内容 = 看不见，而换到「纯白」就能立刻确认。
            // 这是排查顺序里最靠前的一步，必须一键可达。
            _buildSettingChip(
              icon: Icons.palette_rounded,
              tooltip: '悬浮窗背景色（当前：${s.backgroundColor.label}）',
              onTap: () => service.updateOverlaySettings(s.withNextBackground),
              label: s.backgroundColor.label,
              swatch: s.backgroundColor.background,
            ),
            // 位置
            _buildSettingChip(
              icon: Icons.vertical_align_top_rounded,
              tooltip: '切换悬浮窗位置（当前：${s.position.label}）',
              onTap: () => service.cycleOverlayPosition(),
              label: s.position.label,
            ),
            // 双语字幕上下顺序
            //
            // 这里用 chip 循环切换而不是下拉框，原因有两个：
            // 1. 它只有两个状态，下拉框属于过度设计，还得多点一次；
            // 2. 已有测试断言「语言下拉框恰好 3 个」，
            //    再塞一个 DropdownButton 会让那条守护悄悄失效。
            _buildSettingChip(
              icon: Icons.swap_vert_rounded,
              tooltip: '切换双语字幕上下顺序（当前：${s.order.label}）',
              onTap: () => service.updateOverlaySettings(
                s.copyWith(
                  order: s.order == SubtitleOrder.sourceFirst
                      ? SubtitleOrder.targetFirst
                      : SubtitleOrder.sourceFirst,
                ),
              ),
              label: s.order.label,
            ),
          ],
        ),
      ],
    );
  }

  /// 设置区的小按钮（可带文字标签 / 色块）
  Widget _buildSettingChip({
    required IconData icon,
    required String tooltip,
    required VoidCallback? onTap,
    String? label,
    /// 色块：用于「背景色」chip 直接展示当前颜色
    Color? swatch,
  }) {
    final enabled = onTap != null;
    final color = enabled ? Colors.grey[300]! : Colors.grey[700]!;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: Container(
          height: 28,
          padding: EdgeInsets.symmetric(horizontal: label == null ? 6 : 8),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (swatch != null)
                Container(
                  width: 12,
                  height: 12,
                  margin: const EdgeInsets.only(right: 6),
                  decoration: BoxDecoration(
                    color: swatch,
                    borderRadius: BorderRadius.circular(3),
                    border: Border.all(color: Colors.white24),
                  ),
                )
              else
                Icon(icon, size: 14, color: color),
              if (label != null) ...[
                if (swatch == null) const SizedBox(width: 4),
                Text(label, style: TextStyle(color: color, fontSize: 11)),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 悬浮窗权限行（状态 + 一键授权）
  ///
  /// 权限状态是**异步查询**的（走 MethodChannel 问原生 `canDrawOverlays`），
  /// 所以在 State 里缓存一份，由 [initState] 与授权返回后刷新。
  Widget _buildOverlayPermissionRow(
    BuildContext context,
    TranslationService service,
  ) {
    final granted = _overlayPermissionGranted;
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

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '悬浮窗权限',
              style: TextStyle(color: Colors.grey[500], fontSize: 14),
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              text,
              style: TextStyle(
                color: color,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
              textAlign: TextAlign.end,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (granted == false) ...[
            const SizedBox(width: 4),
            TextButton(
              onPressed: () => _requestOverlayPermission(context, service),
              style: TextButton.styleFrom(
                foregroundColor: Colors.orangeAccent,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('去授权', style: TextStyle(fontSize: 12)),
            ),
          ],
        ],
      ),
    );
  }

  /// 请求悬浮窗权限；用户回来后自动复查 + 若服务在跑则顺便重开窗口
  ///
  /// `requestPermission()` 内部会「跳系统设置页 → 轮询 400ms×60s」，
  /// 所以这里 await 返回 true 时，用户已经在设置里打开了开关并且回到了 App。
  ///
  /// 返回后必须做两件事：
  /// 1. 刷新本页的权限显示（否则界面还停在「未授权」）；
  /// 2. 如果翻译服务已经在跑，立刻重试挂窗口 ——
  ///    用户的预期是「授权完悬浮窗就该出来」，不该再让他去点一次。
  Future<void> _requestOverlayPermission(
    BuildContext context,
    TranslationService service,
  ) async {
    final granted = await OverlayController.instance.requestPermission();
    if (!mounted) return;
    setState(() => _overlayPermissionGranted = granted);

    if (!context.mounted) return;
    if (!granted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('仍未获得「显示在其他应用上层」权限'),
          duration: Duration(seconds: 5),
        ),
      );
      return;
    }

    // 授权成功：服务在跑就立刻把窗口挂出来
    if (service.isServiceRunning) {
      final result = await service.retryOverlay();
      if (!mounted || !context.mounted) return;
      setState(() => _overlayPermissionGranted = granted);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(result.ok ? '悬浮窗已显示' : '仍无法显示：${result.reason}'),
          duration: Duration(seconds: result.ok ? 3 : 6),
        ),
      );
    } else {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('权限已授予，点开始即可显示悬浮窗')),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 悬浮窗原生诊断卡（v0.12.0）
  // ---------------------------------------------------------------------------

  /// 显示 `MainActivity.diagnoseOverlay()` 读到的五项真实状态。
  ///
  /// ## 为什么必须把它搬到屏幕上
  ///
  /// 读插件源码可知，`OverlayService` 的失败路径**全部是静默的**：
  /// `isRunning=false` + `stopSelf()`，不通知 Dart 侧。没有这张卡片，
  /// 真机上「窗口没出来」就只能靠 logcat 一条条猜。
  ///
  /// ## 每一项的三态语义
  ///
  /// `null` 永远是「未知」，**绝不当成 true**：把读不到当已挂载，
  /// 正是历史 P0 的原始症状（界面写着已显示、屏幕是空的）。
  Widget _buildOverlayDiagnosticsCard(
    BuildContext context,
    TranslationService service,
  ) {
    final diag = service.overlayDiagnostics;
    final conclusion = _overlayDiagnosisConclusion(diag);

    // ⚠️ ok 的判据必须同时看「挂载」与「几何」。
    //
    // 真机教训（v0.12.0）：viewAttached=true 就显示绿色「已确证在屏幕上」，
    // 但用户屏幕上什么都看不见 —— 因为窗口虽然 addView 成功，
    // 它的坐标 / 尺寸 / alpha 可能让它在可视区之外。
    // 把这种情况报成「已确证」比不报更糟：它会让排查方向彻底跑偏。
    final geometry = diag?.geometryLooksVisible;
    // v0.12.2：几何合法还不够，必须再加上「内容真的画出来了」。
    // 历史教训（v0.12.0 / v0.12.1 各栽一次）：每当我们以为「到这个判据就够了」，
    // 真机就会给出一个该判据全过、屏幕依然空的组合。所以这里取最严格合取。
    final painted = diag?.contentActuallyPainted;
    final ok = diag?.viewAttached == true &&
        geometry != false &&
        painted != false;

    return _buildCard(
      title: '悬浮窗诊断',
      icon: Icons.bug_report_rounded,
      action: TextButton.icon(
        onPressed: () async {
          await service.refreshOverlayDiagnostics();
          if (!context.mounted) return;
        },
        icon: const Icon(Icons.refresh_rounded, size: 15),
        label: const Text('刷新诊断', style: TextStyle(fontSize: 12)),
        style: TextButton.styleFrom(
          foregroundColor: Colors.blue[300],
          padding: const EdgeInsets.symmetric(horizontal: 8),
          minimumSize: const Size(0, 32),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildSectionHint(
            '这是原生侧读到的真实状态。服务能否启动、View 是否真的挂到 '
            'WindowManager 上，只看这里；「未知」不等于「已挂载」。',
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _buildDiagPill('权限', diag?.permissionGranted),
              _buildDiagPill('服务', diag?.serviceRunning),
              _buildDiagPill('View 创建', diag?.viewExists),
              _buildDiagPill('View 挂载', diag?.viewAttached),
              _buildDiagPill('WindowManager', diag?.windowManagerPresent),
              _buildDiagPill('引擎缓存', diag?.engineCached),
              if (diag?.sdkInt != null)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    'SDK ${diag!.sdkInt}',
                    style: TextStyle(color: Colors.grey[400], fontSize: 10),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                ok ? Icons.check_circle_rounded : Icons.info_outline_rounded,
                size: 14,
                color: ok ? Colors.greenAccent : Colors.orangeAccent,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  conclusion,
                  style: TextStyle(
                    color: ok ? Colors.greenAccent[200] : Colors.orangeAccent[200],
                    fontSize: 11,
                    height: 1.6,
                  ),
                ),
              ),
            ],
          ),
          if (diag == null) ...[
            const SizedBox(height: 4),
            Text(
              '提示：诊断通道不可用只代表「读不到」，不是「没显示」。',
              style: TextStyle(color: Colors.grey[600], fontSize: 10, height: 1.5),
            ),
          ],
          // ---- 几何实测（v0.12.1）----
          //
          // 六项布尔全 true 却看不见时，唯一能继续定位的就是这几个数：
          // 窗口的像素尺寸、屏幕坐标、gravity、alpha、窗口 type。
          if (diag != null && diag.viewAttached == true) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: (geometry == false
                        ? Colors.redAccent
                        : Colors.greenAccent)
                    .withValues(alpha: 0.06),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: (geometry == false
                          ? Colors.redAccent
                          : Colors.greenAccent)
                      .withValues(alpha: 0.25),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    geometry == false
                        ? '⚠️ 几何异常：窗口在，但不在可视区 / 尺寸异常'
                        : '几何实测（窗口真实像素）',
                    style: TextStyle(
                      color: geometry == false
                          ? Colors.redAccent[200]
                          : Colors.grey[300],
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  SelectableText(
                    diag.geometrySummary,
                    style: TextStyle(
                      color: Colors.grey[400],
                      fontSize: 10,
                      height: 1.6,
                      fontFamily: 'monospace',
                    ),
                  ),
                  if (diag.screenY != null && diag.screenHeightPx != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      '顶部 y=${diag.screenY} / 屏幕高=${diag.screenHeightPx}'
                      '（y 为负或 ≥ 屏高 = 跑出可视区）',
                      style: TextStyle(
                        color: Colors.grey[500],
                        fontSize: 10,
                        height: 1.5,
                      ),
                    ),
                  ],
                  // ---- 渲染像素探针（v0.12.2）----
                  //
                  // 这是唯一能区分「窗口不在」和「窗口在但没画东西」的读数。
                  // 0 个非透明像素 = 窗口空着，屏幕上当然什么都没有。
                  const SizedBox(height: 6),
                  SelectableText(
                    '渲染像素：${diag.renderSummary}',
                    style: TextStyle(
                      color: diag.contentActuallyPainted == false
                          ? Colors.redAccent[200]
                          : Colors.grey[400],
                      fontSize: 10,
                      height: 1.6,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
          ],
          // 原始快照：长按可复制，用户直接贴回来即可，
          // 不需要教他开 logcat / 跑 dumpsys。
          if (diag != null) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.04),
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                diag.toString(),
                style: TextStyle(
                  color: Colors.grey[400],
                  fontSize: 10,
                  height: 1.5,
                  fontFamily: 'monospace',
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 单个诊断布尔值的小胶囊（三态：是 / 否 / 未知）
  Widget _buildDiagPill(String label, bool? value) {
    final Color color;
    final String text;
    if (value == null) {
      color = Colors.grey;
      text = '未知';
    } else if (value) {
      color = Colors.greenAccent;
      text = '是';
    } else {
      color = Colors.redAccent;
      text = '否';
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(color: Colors.grey[400], fontSize: 10),
          ),
          const SizedBox(width: 4),
          Text(
            text,
            style: TextStyle(
              color: color,
              fontSize: 10,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  /// 按 HANDOVER P0-2 的四行布尔表给出结论
  static String _overlayDiagnosisConclusion(OverlayDiagnostics? d) {
    if (d == null) return '诊断不可用（从未读取到原生状态），请点右上角「刷新诊断」';
    if (d.permissionGranted == false) {
      return '① 权限未授予 → 悬浮窗不可能显示，先点上方「去授权」';
    }
    if (d.serviceRunning == false) {
      return '② 服务没起来 → OverlayService 未运行（Android 12+ 后台启动限制 / startForegroundService）';
    }
    if (d.viewExists == false) {
      return '③ 死在引擎缓存 → 服务在跑，但 FlutterView 未创建（myCachedEngine 缺失）';
    }
    if (d.viewAttached == false) {
      return '④ addView 失败 → View 已创建但没挂到 WindowManager（BadToken）';
    }
    if (d.viewAttached == true) {
      // ⚠️ 挂载成功 ≠ 看得见（v0.12.1 真机教训）
      //
      // 用户实测：六项布尔全 true（含 viewAttached），屏幕上却什么都没有。
      // 所以这里必须再往下看几何，否则又会给出「已确证」这种错误结论，
      // 把排查方向带偏（v0.12.0 就栽在这句话上）。
      final geo = d.geometryLooksVisible;
      if (geo == false) {
        final reasons = <String>[];
        final lpW = d.lpWidth;
        final lpH = d.lpHeight;
        final sw = d.screenWidthPx;
        final sh = d.screenHeightPx;
        if (lpW != null && lpW > 0 && sw != null && lpW > sw) {
          reasons.add('窗口宽 ${lpW}px 超出屏幕 ${sw}px（dp/px 被重复换算）');
        }
        if (lpH != null && lpH > 0 && sh != null && lpH > sh) {
          reasons.add('窗口高 ${lpH}px 超出屏幕 ${sh}px');
        }
        if (d.lpAlpha != null && d.lpAlpha! <= 0.0) {
          reasons.add('整窗 alpha=${d.lpAlpha}（完全透明）');
        }
        if (d.viewVisible == false) {
          reasons.add('View 被隐藏（visibility≠VISIBLE）');
        }
        final sy = d.screenY;
        if (sy != null && sh != null && (sy >= sh || sy < 0)) {
          reasons.add('窗口 y=$sy 落在屏幕外（0~$sh）');
        }
        if (reasons.isEmpty) reasons.add('尺寸/坐标异常，详见上方几何');
        return '⑤ 已挂载但看不见 → ${reasons.join('；')}';
      }
      if (geo == null) {
        return '✅ viewAttached=true，但几何字段读不到（无法确证可见）';
      }

      // ---- 几何合法之后，还必须证明「里面真的画了东西」（v0.12.2）----
      //
      // 这是本轮补上的最后一环。历史教训是按「几何合法」就下结论
      // 「已确证可见」，但真机上窗口可以几何完全合法、isAttachedToWindow=true，
      // 而 FlutterView 里一个像素都没有 —— 屏幕依旧空的。
      // 现在有了 TextureView 的像素探针，可以把这句话说死：
      final painted = d.contentActuallyPainted;
      if (painted == false) {
        if (d.renderAvailable == false) {
          return '⑥ 窗口在、几何合法，但 Surface 未就绪'
              '（avail=false，首帧没提交）→ overlayMain 没跑起来';
        }
        return '⑥ 窗口在、几何合法，但内容全透明'
            '（采样 ${d.renderNonTransparentPx ?? '?'}/${d.renderSampledPx ?? '?'} 个非透明像素）'
            '→ Flutter 画了但没画出可见像素';
      }
      if (painted == null) {
        return '✅ 已确认挂载且几何合法，但像素探针不可用'
            '（${d.renderSummary}）→ 还不能断言看得见';
      }
      return '✅ 已确证：窗口在可视区，且内容真的画出来了'
          '（${d.renderSummary}）';
    }
    return '诊断字段不完整（viewAttached 未知），不能判定为已显示';
  }

  // ---------------------------------------------------------------------------
  // 性能诊断卡（先测后改，见 HANDOVER P0-1）
  // ---------------------------------------------------------------------------

  Widget _buildPerfCard(TranslationService service) {
    final p = service.perfStats;
    final hasData = p.mtCompletedRuns > 0 || p.asrResultCount > 0;
    return _buildCard(
      title: '性能诊断（实测）',
      icon: Icons.speed_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildSectionHint(
            '这三组数字是调参的唯一依据：没有实测数据，不改 nCtx / maxTokens / '
            'nThreads / ASR 端点参数。开始说几句话后这里会自动出数。',
          ),
          const SizedBox(height: 10),
          _buildStatusRow('ASR 推送频率', p.asrSummary),
          _buildStatusRow('MT 首字延迟', p.firstTokenSummary),
          _buildStatusRow('MT 总耗时', p.totalSummary),
          _buildStatusRow('排队等待', p.queueSummary),
          _buildStatusRow('队列积压', p.backlogSummary),
          if (!hasData) ...[
            const SizedBox(height: 4),
            Text(
              '还没有数据：点「开始」说几句话，这里会实时刷新。',
              style: TextStyle(color: Colors.grey[600], fontSize: 10, height: 1.5),
            ),
          ],
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.04),
              borderRadius: BorderRadius.circular(8),
            ),
            child: SelectableText(
              p.oneLine,
              style: TextStyle(
                color: Colors.grey[400],
                fontSize: 10,
                height: 1.5,
                fontFamily: 'monospace',
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusRow(
    String label,
    String value, {
    Color? valueColor,
    bool isError = false,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(color: Colors.grey[500], fontSize: 14),
            ),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              value,
              style: TextStyle(
                color: valueColor ?? Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
              textAlign: TextAlign.end,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  /// 语言设置卡片
  ///
  /// 三项选择共同决定「听到什么语言 → 翻译成什么语言」：
  /// 识别语言必须等于实际说话的语言，源语言应与识别语言保持一致，
  /// 否则会把已经识别对的文本按错误语种再翻译一遍。
  Widget _buildLanguageCard(BuildContext context, TranslationService service) {
    return _buildCard(
      title: '语言设置',
      icon: Icons.language_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildSectionHint(
            '决定「听什么语言、翻译成什么语言」。'
            '系统内录本身不带语种信息，全靠这里的设置告诉识别与翻译引擎。',
          ),
          const SizedBox(height: 16),

          // ASR 语言选择
          _buildDropdownSetting(
            label: '识别语言 (ASR)',
            hint:
                '告诉语音识别引擎：音频里说的是哪种语言。'
                '选错会直接导致识别结果是乱码或无输出。',
            value: service.asrLanguage,
            items: _languageItems(),
            onChanged: (value) => service.setASRLanguage(value!),
          ),

          const Divider(color: Colors.white10, height: 24),

          // MT 源语言
          _buildDropdownSetting(
            label: '源语言 (MT)',
            hint:
                '告诉翻译引擎：它拿到的文本原本是什么语言。'
                '通常应与上面的识别语言保持一致，不一致会造成「中文再翻成中文」。',
            value: service.mtSourceLang,
            items: _languageItems(excludeCode: service.mtTargetLang),
            onChanged: (value) =>
                service.setMTLanguagePair(value!, service.mtTargetLang),
          ),

          const Divider(color: Colors.white10, height: 24),

          // MT 目标语言
          _buildDropdownSetting(
            label: '目标语言 (MT)',
            hint:
                '告诉翻译引擎：要把文本翻译成哪种语言。'
                '字幕与悬浮窗显示的就是这个语言的结果。',
            value: service.mtTargetLang,
            items: _languageItems(excludeCode: service.mtSourceLang),
            onChanged: (value) =>
                service.setMTLanguagePair(service.mtSourceLang, value!),
          ),
        ],
      ),
    );
  }

  /// 卡片内的灰色说明文字（用于解释每个选择器的作用）
  Widget _buildSectionHint(String text) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.info_outline_rounded, size: 14, color: Colors.grey[600]),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              color: Colors.grey[600],
              fontSize: 11,
              height: 1.6,
            ),
          ),
        ),
      ],
    );
  }

  /// 语言下拉框条目（三个选择器共用）
  ///
  /// v0.7.0 起从 [LanguageRegistry] 生成，不再各自硬编码 `en/ja/zh/ko`。
  /// 旧实现只有 4 种语言，而模型清单已经扩到 12 种 —— 用户下载了
  /// 法语 / 德语 / 西班牙语 / 俄语模型，界面上却**根本选不到**，
  /// 等于白下几百 MB。
  ///
  /// [excludeCode]：要从列表里剔除的语言代码。
  ///
  /// 源语言与目标语言永远不能相同（`LanguageRegistry.mtPairs` 不包含
  /// 自我翻译方向），所以两个下拉框必须互斥 —— 选源语言时把当前目标语言
  /// 剔掉，反之亦然。不做互斥的话，用户随手就能选出 `en → en`，
  /// 而 `switchLanguagePair` 会抛 `ArgumentError`（调用方没 try/catch，
  /// 直接变成未捕获异步异常 + 界面卡在上一个状态）。
  ///
  /// `const` 不能加：`LanguageRegistry.all` 虽然是 `const` 列表，
  /// 但这里要 `map` 成 widget，生成的必然是运行期列表。
  static List<DropdownMenuItem<String>> _languageItems({String? excludeCode}) {
    return LanguageRegistry.all
        .where((language) => language.code != excludeCode)
        .map(
          (language) => DropdownMenuItem<String>(
            value: language.code,
            // 必须限制单行 + 省略：下拉项高度被 `itemHeight` 固定为
            // [kDropdownItemHeight]，长标签（如「西班牙语 (Español)」）
            // 在窄屏上换行会直接溢出。
            child: Text(
              language.displayLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        )
        .toList(growable: false);
  }

  Widget _buildDropdownSetting({
    required String label,
    required String value,
    required List<DropdownMenuItem<String>> items,
    required ValueChanged<String?> onChanged,
    String? hint,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            color: Colors.grey[400],
            fontSize: 13,
            fontWeight: FontWeight.w500,
          ),
        ),
        if (hint != null) ...[
          const SizedBox(height: 4),
          Text(
            hint,
            style: TextStyle(
              color: Colors.grey[600],
              fontSize: 11,
              height: 1.5,
            ),
          ),
        ],
        const SizedBox(height: 8),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          decoration: BoxDecoration(
            color: const Color(0xFF2A2A2A),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white10),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              value: value,
              isExpanded: true,
              dropdownColor: const Color(0xFF2A2A2A),
              style: const TextStyle(color: Colors.white, fontSize: 15),
              icon: Icon(
                Icons.keyboard_arrow_down_rounded,
                color: Colors.grey[400],
              ),
              items: items,
              onChanged: onChanged,
              borderRadius: BorderRadius.circular(12),
              // ---- BUG-1 修复（v0.7.1）----
              //
              // 12 个语种全部展开时，菜单高度由内容撑开，会顶到屏幕边缘
              // 并把每项压扁，且没有稳定的滚动约束 —— 真机表现为
              // 「菜单出来了但滑不动，下面的语言根本选不到」。
              //
              // `itemHeight`：固定每项高度，是 `menuMaxHeight` 生效的前提
              // （两者都不设时 DropdownButton 会退化成「按内容撑满」）。
              // `menuMaxHeight`：把菜单限制在约 6 项高，超出部分内部滚动。
              itemHeight: kDropdownItemHeight,
              menuMaxHeight: kDropdownMenuMaxHeight,
            ),
          ),
        ),
      ],
    );
  }

  /// 引擎选择卡片
  ///
  /// 这里的选项是「用哪套实现来做识别 / 翻译」，
  /// 与上面的语言设置是两件事：语言决定「听什么、译成什么」，
  /// 引擎决定「用谁来做」。
  ///
  /// ## v0.5.0：Mock 已从选择器中移除
  ///
  /// 现在只有真实引擎两个选项。原因：
  /// - Mock 只产出预置假文本，切过去之后字幕条「有内容」但完全不反映真实音频，
  ///   比不显示更有害（用户会以为是识别不准，而不是「根本没在识别」）；
  /// - 引擎注册表里已经没有 `mock_asr` / `mock_mt`（见
  ///   `TranslationService.initialize`），即使列出来也切不过去。
  ///
  /// 模型没下载时这里会显示「未加载」，配合上面的 `engineNote` 说明原因。
  Widget _buildEngineCard(BuildContext context, TranslationService service) {
    return _buildCard(
      title: '引擎选择',
      icon: Icons.memory_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildSectionHint(
            '决定「由谁来完成识别和翻译」。两个都是端侧离线引擎，'
            '需要先在「模型管理」里下载对应的模型文件才能启用。',
          ),
          const SizedBox(height: 16),

          // ASR 引擎选择
          _buildEngineSelector(
            label: 'ASR 引擎',
            hint: '把声音转成文字的组件。模型未就绪时显示「未加载」。',
            currentEngine: service.engineManager.currentASRId,
            availableEngines: service.engineManager.getRegisteredASREngines(),
            engineDisplayNames: const {
              SherpaASREngine.kEngineId: 'Sherpa-ONNX 本地识别',
            },
            onChanged: (engineId) => service.switchASREngine(engineId),
          ),

          const Divider(color: Colors.white10, height: 24),

          // MT 引擎选择
          //
          // ## 显示名必须跟随「当前选中的模型变体」（不是硬编码）
          //
          // 旧实现把标签写死成 `Hy-MT1.5 本地翻译`。那个模型在 v0.8.0
          // 已经被删掉了，但界面文案没跟着改 —— 用户看到的是
          // 「引擎选择里写着 Hy-MT1.5」，而实际跑的是 Hy-MT2/MT3。
          // 这类「界面说的和实际做的不一致」会直接把排错带偏
          // （本次用户就是据此怀疑「引擎是不是写死了数值」）。
          //
          // 现在从 [ModelCatalog] 取当前变体的 label，并附带所选变体名，
          // 让用户一眼看出「引擎 = 哪个模型」。
          _buildEngineSelector(
            label: 'MT 引擎',
            hint: '把识别出的文字翻译成目标语言的组件。模型未就绪时显示「未加载」。',
            currentEngine: service.engineManager.currentMTId,
            availableEngines: service.engineManager.getRegisteredMTEngines(),
            engineDisplayNames: {
              LlamaMTEngine.kEngineId:
                  '${ModelCatalog.mtSpec(service.mtModelVariant).label} · 本地翻译',
            },
            onChanged: (engineId) => service.switchMTEngine(engineId),
          ),

          const Divider(color: Colors.white10, height: 24),

          // VAD 后端选择（v1.1.0）
          //
          // ## 为什么用 Chip 而不是 DropdownButton
          //
          // ① 选项只有两个，点一下就切，下拉框反而多一步；
          // ② `ui_regression_test.dart` 把 `DropdownButton<String>` 的数量
          //    锁死为 3（三个语言下拉框），新增一个下拉框会直接让守护测试红。
          //    这里用 Chip 既避免破守护，也不和「语言下拉框」的样式混淆。
          //
          // ## 切换是「记下选择」而不是「立即重建」
          //
          // 重建 VAD isolate 有 8s 超时兜底，在点按钮的瞬间做会让界面卡住。
          // 选择会落盘，下次 initialize / 下载完成后 reloadEngines 时生效。
          _buildVadBackendSelector(service),
        ],
      ),
    );
  }

  /// VAD 后端选择器（Silero / Ten）
  ///
  /// 只列出 [kVadSelectableBackends]：能量 VAD 是「两个模型都没有」时的
  /// 自动兜底，不应该让用户主动选它 —— 它的切分精度差一个量级，
  /// 摆进选项只会让人误以为它是「轻量版好选择」。
  Widget _buildVadBackendSelector(TranslationService service) {
    final selected = service.vadBackend;
    // 实际生效的后端以 note 为准：选了 Ten 但没下 Ten 时会降级，
    // 这里必须把降级结论显式展示，否则用户会以为「切了没反应」。
    final note = service.vadBackendNote;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'VAD 后端',
          style: TextStyle(
            color: Colors.grey[400],
            fontSize: 13,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '判断「现在有没有人在说话」的模型。不参与喂给识别引擎的音频路径。',
          style: TextStyle(
            color: Colors.grey[600],
            fontSize: 11,
            height: 1.5,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: kVadSelectableBackends.map((backend) {
            final isSelected = backend == selected;
            return FilterChip(
              label: Text(
                vadBackendLabel(backend),
                style: TextStyle(
                  color: isSelected ? Colors.white : Colors.grey[300],
                  fontSize: 13,
                  fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
              selected: isSelected,
              onSelected: (_) => service.setVadBackend(backend),
              selectedColor: Colors.teal.withValues(alpha: 0.3),
              checkmarkColor: Colors.tealAccent,
              backgroundColor: const Color(0xFF2A2A2A),
              side: BorderSide(
                color: isSelected ? Colors.tealAccent : Colors.white10,
                width: 1.5,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 6),
        Text(
          vadBackendDescription(selected),
          style: TextStyle(color: Colors.grey[600], fontSize: 10, height: 1.5),
        ),
        if (note != null) ...[
          const SizedBox(height: 4),
          Text(
            '当前实际：$note',
            style: TextStyle(
              color: Colors.tealAccent.withValues(alpha: 0.75),
              fontSize: 10,
              height: 1.5,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildEngineSelector({
    required String label,
    required String? currentEngine,
    required List<String> availableEngines,
    required Map<String, String> engineDisplayNames,
    required ValueChanged<String> onChanged,
    String? hint,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            color: Colors.grey[400],
            fontSize: 13,
            fontWeight: FontWeight.w500,
          ),
        ),
        if (hint != null) ...[
          const SizedBox(height: 4),
          Text(
            hint,
            style: TextStyle(
              color: Colors.grey[600],
              fontSize: 11,
              height: 1.5,
            ),
          ),
        ],
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: availableEngines.map((engineId) {
            final isSelected = engineId == currentEngine;
            final displayName = engineDisplayNames[engineId] ?? engineId;
            return FilterChip(
              label: Text(
                displayName,
                style: TextStyle(
                  color: isSelected ? Colors.white : Colors.grey[300],
                  fontSize: 13,
                  fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
              selected: isSelected,
              onSelected: (_) => onChanged(engineId),
              selectedColor: Colors.blue.withValues(alpha: 0.3),
              checkmarkColor: Colors.blue,
              backgroundColor: const Color(0xFF2A2A2A),
              side: BorderSide(
                color: isSelected ? Colors.blue : Colors.white10,
                width: 1.5,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
            );
          }).toList(),
        ),
      ],
    );
  }

  /// 字幕历史卡片
  Widget _buildSubtitleHistoryCard(
    BuildContext context,
    TranslationService service,
  ) {
    return _buildCard(
      title: '字幕历史 (${service.subtitleBuffer.length})',
      icon: Icons.history_rounded,
      action: service.subtitleBuffer.isNotEmpty
          ? TextButton.icon(
              onPressed: () => service.clearSubtitles(),
              icon: const Icon(Icons.clear_all_rounded, size: 16),
              label: const Text('清空'),
              style: TextButton.styleFrom(
                foregroundColor: Colors.grey[500],
                textStyle: const TextStyle(fontSize: 12),
              ),
            )
          : null,
      child: service.subtitleBuffer.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 32),
                child: Column(
                  children: [
                    Icon(
                      Icons.subtitles_rounded,
                      size: 48,
                      color: Colors.grey[800],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '暂无字幕记录',
                      style: TextStyle(color: Colors.grey[600], fontSize: 14),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '开始服务后将显示实时翻译结果',
                      style: TextStyle(color: Colors.grey[700], fontSize: 12),
                    ),
                  ],
                ),
              ),
            )
          : ListView.separated(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: service.subtitleBuffer.length.clamp(0, 20),
              separatorBuilder: (_, _) =>
                  const Divider(color: Colors.white10, height: 1),
              itemBuilder: (context, index) {
                final entry = service.subtitleBuffer[index];
                return _buildSubtitleTile(entry);
              },
            ),
    );
  }

  Widget _buildSubtitleTile(SubtitleEntry entry) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: entry.isFinal
                      ? Colors.green.withValues(alpha: 0.2)
                      : Colors.orange.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  '${entry.sourceLang}→${entry.targetLang}',
                  style: TextStyle(
                    color: entry.isFinal
                        ? Colors.greenAccent
                        : Colors.orangeAccent,
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${entry.timestamp.hour.toString().padLeft(2, '0')}:${entry.timestamp.minute.toString().padLeft(2, '0')}:${entry.timestamp.second.toString().padLeft(2, '0')}',
                style: TextStyle(color: Colors.grey[500], fontSize: 11),
              ),
              if (!entry.isFinal) ...[
                const SizedBox(width: 8),
                SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      Colors.orangeAccent,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 6),
          Text(
            entry.sourceText,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.85),
              fontSize: 13,
              height: 1.4,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 4),
          Text(
            entry.translatedText,
            style: TextStyle(
              color: Colors.blue[200],
              fontSize: 13,
              height: 1.4,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }

  /// 通用卡片构建器
  Widget _buildCard({
    required String title,
    required IconData icon,
    required Widget child,
    Widget? action,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white10),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.2),
            blurRadius: 15,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: Colors.blue[300], size: 20),
              const SizedBox(width: 10),
              Text(
                title,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              if (action != null) action,
            ],
          ),
          const SizedBox(height: 16),
          child,
        ],
      ),
    );
  }
}
