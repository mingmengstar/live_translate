/// 主界面 UI
/// 深色卡片式设计，包含发光的蓝色播放/停止按钮
library live_translate.ui.main_screen;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:live_translate/core/engine/engine.dart';
import 'package:live_translate/core/engine/mt_acceleration_backend.dart';
import 'package:live_translate/core/i18n/language_registry.dart';
import 'package:live_translate/core/audio/vad/vad_types.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/overlay/overlay_controller.dart';
import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/overlay_settings_screen.dart';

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

                        // NPU 运行监控（v0.22.0）：把「NPU 到底有没有在跑」
                        // 从一句静态的加载描述，变成带真实推理速度的判定。
                        _buildNpuMonitorCard(service),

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
          // ⚠️ 这里**不能**用 AnimatedSwitcher（v0.18.2 真机根因）。
          //
          // 流式识别/翻译是 0ms 级别的逐字推送（见 translation_service
          // `_scheduleDebouncedUpdate`）。AnimatedSwitcher 每收到一个新文本
          // 就按 `ValueKey(文本)` 换一个 child，旧 child 还会留在
          // 默认的 Stack(alignment: center) 里做 200ms 淡出 —— 下一拍新
          // 文本又到了，于是同时挂着十几份长度不同的 Text，垂直居中后
          // 互相叠画。真机截图里「例如」「例如，」「例如，令人惊讶」和
          // 「等待语音输入…」全部叠在一起，就是这个 Stack。
          //
          // 字幕预览要的是「原地替换、逐字长出来」，不是交叉淡入。
          // 直接 Text（无 key）会在同一位置重绘，结构上不可能叠字。
          Text(
            service.currentPartialText.isNotEmpty
                ? service.currentPartialText
                : '等待语音输入...',
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.9),
              fontSize: 15,
              height: 1.4,
            ),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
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
            // 同「实时识别」：不能用 AnimatedSwitcher，否则流式译文同样叠字。
            Text(
              service.currentTranslatedPartial,
              style: TextStyle(
                color: Colors.greenAccent[100],
                fontSize: 15,
                height: 1.4,
              ),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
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
            'ASR 计算后端',
            service.asrBackendStatusLine,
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

  /// 悬浮窗设置入口（v0.15.0 起改为跳转独立页）
  ///
  /// ## 为什么不再把 6 个 chip 直接铺在主界面上
  ///
  /// 这 6 个控件（字号 / 透明度 / 背景色 / 位置 / 顺序 / 授权）挤在
  /// 「服务状态」卡片底部，会把主界面拉长成一屏半的设置面板，
  /// 而真正需要一眼看到的「开始 / 停止」反而被顶到上面。
  /// 用户明确提出要独立入口，所以这里只留一行摘要 + 跳转。
  ///
  /// ## 为什么仍要显示摘要
  ///
  /// 窗口没弹出来时，用户至少能在这儿确认「当前是纯白 25% 顶部译文在上」，
  /// 不必进页面才发现设置没生效。
  Widget _buildOverlaySettingsRow(
    BuildContext context,
    TranslationService service,
  ) {
    final s = service.overlaySettings;
    final summary =
        '${s.fontSize.toStringAsFixed(0)}dp · '
        '${(s.opacity * 100).round()}% · '
        '${s.backgroundColor.label} · '
        '${s.position.label} · '
        '${s.order.label}';

    return InkWell(
      onTap: () => _openOverlaySettings(context),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Icon(Icons.tune_rounded, size: 15, color: Colors.grey[500]),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '悬浮窗设置',
                    style: TextStyle(color: Colors.grey[400], fontSize: 12),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    summary,
                    style: TextStyle(color: Colors.grey[600], fontSize: 11),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            Text('调整', style: TextStyle(color: Colors.blue[300], fontSize: 12)),
            Icon(
              Icons.chevron_right_rounded,
              size: 18,
              color: Colors.blue[300],
            ),
          ],
        ),
      ),
    );
  }

  /// 打开悬浮窗独立设置页
  Future<void> _openOverlaySettings(BuildContext context) async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const OverlaySettingsScreen()));
    // 设置页里可以「去授权」并补挂窗口，回来必须刷新权限显示，
    // 否则主界面还停在「未授权」而窗口其实已经在屏幕上。
    if (mounted) await _refreshOverlayPermission();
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
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('权限已授予，点开始即可显示悬浮窗')));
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
    final ok =
        diag?.viewAttached == true && geometry != false && painted != false;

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
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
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
                    color: ok
                        ? Colors.greenAccent[200]
                        : Colors.orangeAccent[200],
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
              style: TextStyle(
                color: Colors.grey[600],
                fontSize: 10,
                height: 1.5,
              ),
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
                color:
                    (geometry == false ? Colors.redAccent : Colors.greenAccent)
                        .withValues(alpha: 0.06),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color:
                      (geometry == false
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
          Text(label, style: TextStyle(color: Colors.grey[400], fontSize: 10)),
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
              style: TextStyle(
                color: Colors.grey[600],
                fontSize: 10,
                height: 1.5,
              ),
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
          _buildLanguageSetting(
            keyId: 'lang-asr',
            service: service,
            label: '识别语言 (ASR)',
            hint:
                '告诉语音识别引擎：音频里说的是哪种语言。'
                '选错会直接导致识别结果是乱码或无输出。',
            value: service.asrLanguage,
            excludeCode: null,
            onChanged: (value) => service.setASRLanguage(value),
          ),

          const Divider(color: Colors.white10, height: 24),

          // MT 源语言
          _buildLanguageSetting(
            keyId: 'lang-mt-source',
            service: service,
            label: '源语言 (MT)',
            hint:
                '告诉翻译引擎：它拿到的文本原本是什么语言。'
                '通常应与上面的识别语言保持一致，不一致会造成「中文再翻成中文」。',
            value: service.mtSourceLang,
            excludeCode: service.mtTargetLang,
            onChanged: (value) =>
                service.setMTLanguagePair(value, service.mtTargetLang),
          ),

          const Divider(color: Colors.white10, height: 24),

          // MT 目标语言
          _buildLanguageSetting(
            keyId: 'lang-mt-target',
            service: service,
            label: '目标语言 (MT)',
            hint:
                '告诉翻译引擎：要把文本翻译成哪种语言。'
                '字幕与悬浮窗显示的就是这个语言的结果。',
            value: service.mtTargetLang,
            excludeCode: service.mtSourceLang,
            onChanged: (value) =>
                service.setMTLanguagePair(service.mtSourceLang, value),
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

  /// 语言下拉设置（v0.28.3：与引擎选择器统一为同一套浮层面板）
  ///
  /// 旧实现用 Material 的 `DropdownButton`，展开出来是系统样式的黑底菜单，
  /// 和引擎选择器的浮层面板完全不搭 —— 用户明确要求「全部统一成那样子」。
  /// 现在改成同一套 `_openEngineMenu` + `_engineMenuRow`：
  /// 收起只显示当前语言，点一下向下浮出圆角面板，选中项高亮 + 对勾。
  Widget _buildLanguageSetting({
    required String keyId,
    required TranslationService service,
    required String label,
    required String hint,
    required String value,
    required String? excludeCode,
    required ValueChanged<String> onChanged,
  }) {
    final current = LanguageRegistry.byCode(value);
    return _buildEngineMenu(
      id: keyId,
      label: label,
      hint: hint,
      currentText: current?.displayLabel ?? value,
      accent: Colors.lightBlueAccent,
      listenable: service,
      contentBuilder: (close) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final language in LanguageRegistry.all)
            if (language.code != excludeCode)
              _engineMenuRow(
                key: ValueKey<String>('$keyId-${language.code}'),
                title: language.displayLabel,
                selected: language.code == value,
                accent: Colors.lightBlueAccent,
                onTap: () {
                  onChanged(language.code);
                  close();
                },
              ),
        ],
      ),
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
    final asrDisplayNames = <String, String>{
      for (final spec in ModelCatalog.engineSpecs)
        if (spec.isAvailable) spec.engineId: spec.label,
      SherpaASREngine.kEngineId: 'Sherpa-ONNX 流式（zipformer）',
    };
    final asrCurrentId = service.engineManager.currentASRId;
    final mtCurrentLabel = ModelCatalog.mtSpec(service.mtModelVariant).label;
    final installedCount = service.installedMtVariants.length;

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

          // v0.27.0：全部选择器改为二级菜单
          // v0.28.0：二级菜单改为**浮层面板**（原地展开 = 错的方向）
          //
          // 用户反馈：选项平铺太长太乱 —— 5 个 ASR 引擎 + 6 个翻译模型 +
          // 2 个计算后端 + 2 个 VAD 后端全铺在卡片里，一屏放不下，
          // 也看不出「现在用的是哪个」。
          // 收起时只显示当前值，点一下在控件下方浮出面板，点外面关闭。
          _buildEngineMenu(
            id: 'asr',
            label: 'ASR 引擎',
            hint: '把声音转成文字的组件。流式延迟最低；离线家族更准但首字慢。'
                '模型未就绪时显示「未加载」。',
            currentText:
                asrDisplayNames[asrCurrentId] ?? asrCurrentId ?? '未选择',
            accent: Colors.blue,
            listenable: service,
            contentBuilder: (close) => _buildEngineChips(
              currentEngine: asrCurrentId,
              availableEngines: service.engineManager.getRegisteredASREngines(),
              engineDisplayNames: asrDisplayNames,
              onPicked: close,
              onChanged: (engineId) async {
                await service.selectAsrEngine(engineId);
                if (!mounted) return;
                final note = service.lastAsrSwitchNote;
                if (note != null) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(note)),
                  );
                }
              },
            ),
          ),

          const Divider(color: Colors.white10, height: 24),

          // v0.28.9：ASR 计算后端（NPU / CPU）
          // 把 sherpa-onnx 的 provider 从 cpu 换成 nnapi，流式与离线 ASR 都生效。
          // 加载失败会自动回退 CPU，不会让用户失去识别能力。
          _buildEngineMenu(
            id: 'asr-npu',
            label: 'ASR 计算后端',
            currentText: service.asrNpu ? 'NPU（NNAPI）' : 'CPU',
            accent: Colors.lightBlue,
            listenable: service,
            contentBuilder: (close) => _buildAsrNpuOptions(service, onPicked: close),
          ),

          const Divider(color: Colors.white10, height: 24),

          // 翻译模型（v0.26.0 起列出全部变体；v0.27.0 收进二级菜单）
          _buildEngineMenu(
            id: 'mt-model',
            label: '翻译模型（本机已下载 $installedCount 个）',
            currentText: mtCurrentLabel,
            accent: Colors.purple,
            listenable: service,
            contentBuilder: (close) => _buildMtModelChips(service, onPicked: close),
          ),

          const Divider(color: Colors.white10, height: 24),

          // 翻译计算后端（NPU / CPU）+ VAD 后端，同样收进二级菜单
          _buildEngineMenu(
            id: 'mt-backend',
            label: '翻译计算后端',
            currentText: service.mtAcceleration.label,
            accent: Colors.deepPurple,
            listenable: service,
            contentBuilder: (close) => _buildMtAccelerationOptions(service, onPicked: close),
          ),

          const SizedBox(height: 16),

          _buildEngineMenu(
            id: 'vad',
            label: 'VAD 后端',
            currentText: vadBackendLabel(service.vadBackend),
            accent: Colors.teal,
            listenable: service,
            contentBuilder: (close) => _buildVadBackendOptions(service, onPicked: close),
          ),

          const SizedBox(height: 16),

          // v0.28.7：定稿二遍校正
          // 流式识别快但整句容易错字（真机：秘伝→DEN、一口食べる→気に），
          // 打开后用离线模型（SenseVoice）在定稿时重跑这一句。
          _buildEngineMenu(
            id: 'second-pass',
            label: '定稿二遍校正',
            currentText: service.secondPassEnabled ? '开' : '关',
            accent: Colors.amber,
            listenable: service,
            contentBuilder: (close) => _buildSecondPassOptions(service, onPicked: close),
          ),
        ],
      ),
    );
  }

  /// ASR 计算后端选项（v0.28.9）
  Widget _buildAsrNpuOptions(
    TranslationService service, {
    VoidCallback? onPicked,
  }) {
    final enabled = service.asrNpu;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '把语音识别的推理放到 NPU（Android NNAPI）上跑。'
          '支持不佳的机型会自动回退 CPU，不会影响识别。'
          '切换会重新加载 ASR 引擎。',
          style: TextStyle(color: Colors.grey[600], fontSize: 11, height: 1.5),
        ),
        const SizedBox(height: 8),
        _engineMenuRow(
          title: 'CPU（默认，最稳）',
          selected: !enabled,
          accent: Colors.lightBlueAccent,
          onTap: () {
            service.setAsrNpu(false);
            onPicked?.call();
          },
        ),
        _engineMenuRow(
          title: 'NPU（NNAPI 加速）',
          selected: enabled,
          accent: Colors.lightBlueAccent,
          onTap: () {
            service.setAsrNpu(true);
            onPicked?.call();
          },
        ),
      ],
    );
  }

  /// 定稿二遍校正选项（v0.28.7）
  Widget _buildSecondPassOptions(
    TranslationService service, {
    VoidCallback? onPicked,
  }) {
    final enabled = service.secondPassEnabled;
    final note = service.secondPassNote;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '定稿那一句再用离线模型（SenseVoice）重跑一遍，用更准的结果替换'
          '流式原文。需要先在「模型管理」下载 SenseVoice。',
          style: TextStyle(color: Colors.grey[600], fontSize: 11, height: 1.5),
        ),
        const SizedBox(height: 8),
        _engineMenuRow(
          title: '关（只用流式识别）',
          selected: !enabled,
          accent: Colors.amberAccent,
          onTap: () {
            service.setSecondPassEnabled(false);
            onPicked?.call();
          },
        ),
        _engineMenuRow(
          title: '开（定稿再校正一次）',
          selected: enabled,
          accent: Colors.amberAccent,
          onTap: () {
            service.setSecondPassEnabled(true);
            onPicked?.call();
          },
        ),
        if (note != null) ...[
          const SizedBox(height: 4),
          Text(
            '当前实际：$note',
            style: TextStyle(
              color: Colors.amberAccent.withValues(alpha: 0.75),
              fontSize: 10,
              height: 1.5,
            ),
          ),
        ],
      ],
    );
  }

  /// 打开二级菜单浮层面板（v0.28.0）
  ///
  /// v0.27.0 做的是「原地展开」：点一下把卡片往下撑开、页面被拉长、还得滚动，
  /// 用户已明确否决这个方向 —— 要的是**浮在内容之上的圆角面板**：
  /// 点控件后在它下方浮出，点面板外空白处关闭，卡片高度不变。
  Future<void> _openEngineMenu({
    required BuildContext anchorContext,
    required String label,
    required Widget Function(VoidCallback close) contentBuilder,
    Listenable? listenable,
    Color accent = Colors.blue,
    Key? panelKey,
  }) async {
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
    // v0.28.1：固定向下弹出（用户要求：所有二级菜单一律往下，不往上翻）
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
          final body = contentBuilder(
            () => Navigator.of(dialogContext).maybePop(),
          );
          return Container(
            key: panelKey,
            decoration: BoxDecoration(
              color: const Color(0xFF232323),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: accent.withValues(alpha: 0.35),
                width: 1.2,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.45),
                  blurRadius: 24,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            // v0.28.1：必须包一层 Material —— 否则 Text 找不到 Material 祖先，
            // debug 模式下会画出黄色双下划线（用户截图里那条黄线）。
            child: Material(
              color: Colors.transparent,
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(14),
                child: DefaultTextStyle(
                  style: const TextStyle(
                    color: Color(0xFFE6E6E6),
                    fontSize: 13,
                    decoration: TextDecoration.none,
                  ),
                  child: body,
                ),
              ),
            ),
          );
        }

        final panel = listenable == null
            ? buildPanel()
            : AnimatedBuilder(
                animation: listenable,
                builder: (_, __) => buildPanel(),
              );

        return Stack(
          children: [
            Positioned(
              left: left,
              width: width,
              top: anchorRect.bottom + gap,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxHeight),
                child: panel,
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

  /// 二级菜单触发器（v0.28.0：点一下浮出面板，不再把卡片撑开）
  ///
  /// 收起态只显示「当前选中的那一项」，点一下在控件下方浮出圆角面板，
  /// 面板覆盖在页面内容之上，点面板外任意处关闭。卡片高度恒定。
  Widget _buildEngineMenu({
    required String id,
    required String label,
    required String currentText,
    required Widget Function(VoidCallback close) contentBuilder,
    Listenable? listenable,
    String? hint,
    Color accent = Colors.blue,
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
        Builder(
          builder: (anchorContext) => InkWell(
            key: ValueKey<String>('engine-menu-$id'),
            borderRadius: BorderRadius.circular(12),
            onTap: () => _openEngineMenu(
              anchorContext: anchorContext,
              label: label,
              contentBuilder: contentBuilder,
              listenable: listenable,
              accent: accent,
              panelKey: ValueKey<String>('engine-menu-panel-$id'),
            ),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: const Color(0xFF2A2A2A),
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
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Icon(
                    Icons.expand_more_rounded,
                    size: 20,
                    color: Colors.grey[400],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 浮层面板里的一行选项（v0.28.0）
  ///
  /// 参照用户给的样式：整行可点、左侧标题、右侧副标题/勾选；
  /// 选中项整行高亮（深灰底 + 强调色文字 + 右侧对勾），未选中透明。
  /// 禁用时整行变暗且不可点。
  Widget _engineMenuRow({
    required String title,
    String? subtitle,
    required bool selected,
    required VoidCallback? onTap,
    Color accent = Colors.blue,
    Key? key,
  }) {
    final disabled = onTap == null;
    return Container(
      key: key,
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
          onTap: onTap,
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
                        title,
                        style: TextStyle(
                          color: disabled
                              ? Colors.grey[700]
                              : (selected
                                    ? accent.withValues(alpha: 0.95)
                                    : Colors.grey[200]),
                          fontSize: 13,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          style: TextStyle(
                            color: Colors.grey[600],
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
                    color: Colors.grey[700],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// ASR / MT 引擎选项（v0.28.0：浮层面板里的行式列表）
  Widget _buildEngineChips({
    required String? currentEngine,
    required List<String> availableEngines,
    required Map<String, String> engineDisplayNames,
    required ValueChanged<String> onChanged,
    VoidCallback? onPicked,
    Color accent = Colors.blue,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final engineId in availableEngines)
          _engineMenuRow(
            title: engineDisplayNames[engineId] ?? engineId,
            selected: engineId == currentEngine,
            accent: accent,
            onTap: () {
              onChanged(engineId);
              onPicked?.call();
            },
          ),
      ],
    );
  }

  /// MT 计算后端选项（v0.27.0：收进二级菜单，只返回选项内容）
  Widget _buildMtAccelerationOptions(
    TranslationService service, {
    VoidCallback? onPicked,
  }) {
    final note = service.mtComputeBackendNote;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '默认 CPU 保持现有运行方式；选择 Hexagon NPU 后需重新加载翻译引擎。',
          style: TextStyle(color: Colors.grey[600], fontSize: 11, height: 1.5),
        ),
        const SizedBox(height: 8),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final backend in MtAccelerationBackend.values)
              _engineMenuRow(
                key: ValueKey<String>('mt-accel-${backend.name}'),
                title: backend.label,
                selected: service.mtAcceleration == backend,
                accent: Colors.deepPurpleAccent,
                onTap: service.isReloadingEngines
                    ? null
                    : () => service.setMtAcceleration(backend),
              ),
          ],
        ),
        if (note != null) ...[
          const SizedBox(height: 6),
          Text(
            note,
            key: const ValueKey<String>('mt-compute-backend-status'),
            style: TextStyle(
              color: Colors.deepPurpleAccent.withValues(alpha: 0.85),
              fontSize: 10,
              height: 1.5,
            ),
          ),
        ],
        const SizedBox(height: 4),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const ValueKey<String>('apply-mt-compute-backend'),
            onPressed:
                service.isReloadingEngines ||
                    service.engineManager.getRegisteredMTEngines().isEmpty
                ? null
                : () async {
                    await service.reloadEngines();
                    final ok =
                        service.engineManager.currentMT?.isInitialized == true;
                    if (!mounted) return;
                    // v0.22.0：重新加载后直接给出 NPU 监控结论，
                    // 不再只复述「当前加载：…」——用户真正关心的是
                    // 「NPU 到底有没有在跑」，而不是权重被分到了哪。
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          ok
                              ? service.mtNpuStatusLine()
                              : (service.mtLoadError ?? '翻译引擎重新加载失败'),
                        ),
                        duration: Duration(seconds: ok ? 6 : 4),
                      ),
                    );
                    onPicked?.call();
                  },
            icon: const Icon(Icons.restart_alt_rounded, size: 16),
            label: const Text('应用并重新加载翻译引擎'),
          ),
        ),
      ],
    );
  }

  /// VAD 后端选项（Silero / Ten）—— v0.27.0 收进二级菜单，只返回选项内容
  ///
  /// 只列出 [kVadSelectableBackends]：能量 VAD 是「两个模型都没有」时的
  /// 自动兜底，不应该让用户主动选它 —— 它的切分精度差一个量级，
  /// 摆进选项只会让人误以为它是「轻量版好选择」。
  Widget _buildVadBackendOptions(
    TranslationService service, {
    VoidCallback? onPicked,
  }) {
    final selected = service.vadBackend;
    // 实际生效的后端以 note 为准：选了 Ten 但没下 Ten 时会降级，
    // 这里必须把降级结论显式展示，否则用户会以为「切了没反应」。
    final note = service.vadBackendNote;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '判断「现在有没有人在说话」的模型。不参与喂给识别引擎的音频路径。',
          style: TextStyle(color: Colors.grey[600], fontSize: 11, height: 1.5),
        ),
        const SizedBox(height: 8),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final backend in kVadSelectableBackends)
              _engineMenuRow(
                title: vadBackendLabel(backend),
                selected: backend == selected,
                accent: Colors.tealAccent,
                onTap: () {
                  service.setVadBackend(backend);
                  onPicked?.call();
                },
              ),
          ],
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

  /// MT 模型选项 chip（v0.26.0 列出全部变体；v0.27.0 收进二级菜单）
  ///
  /// 列出 [MtModelVariant.values] 全部模型：已下载的可点切换，
  /// 未下载的置灰并提示去「模型管理」下载。旧实现只显示「当前那一个」。
  Widget _buildMtModelChips(TranslationService service, {VoidCallback? onPicked}) {
    final installed = service.installedMtVariants;
    final current = service.mtModelVariant;
    final hasScan = installed.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final v in MtModelVariant.values)
          _engineMenuRow(
            key: ValueKey<String>('mt-variant-${v.name}'),
            title: ModelCatalog.mtSpec(v).label,
            subtitle: (!hasScan || installed.contains(v))
                ? null
                : '未下载 · 请先到「模型管理」下载',
            selected: v == current,
            accent: Colors.purpleAccent,
            onTap: service.isReloadingEngines
                ? null
                : () async {
                    final spec = ModelCatalog.mtSpec(v);
                    final ok = await service.selectMtModelVariant(v);
                    if (!mounted) return;
                    if (!ok) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            service.engineNote ??
                                '${spec.label} 未下载，请先到「模型管理」下载',
                          ),
                        ),
                      );
                      return;
                    }
                    onPicked?.call();
                  },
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
                // v0.14.0：会话分隔。历史上「停止→开始」会清空整个缓冲区，
                // 用户抱怨历史丢了；现在保留历史，用一条分隔线标出「新会话」，
                // 否则两轮的字幕会被当成同一段连续对话来读。
                // 缓冲区是倒序（index 0 最新），所以「上一条」是 index+1。
                final prev = index + 1 < service.subtitleBuffer.length
                    ? service.subtitleBuffer[index + 1]
                    : null;
                final newSession =
                    prev != null && prev.sessionSeq != entry.sessionSeq;
                final tile = _buildSubtitleTile(entry);
                // 缓冲区倒序渲染（index 0 最新、在最上面），所以分隔线要画在
                // 「新会话第一条」的**上方**，否则线会落到旧会话那一段里去。
                if (!newSession) return tile;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Divider(
                              color: Colors.orangeAccent.withValues(
                                alpha: 0.35,
                              ),
                              height: 1,
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Text(
                              '新会话',
                              style: TextStyle(
                                color: Colors.orangeAccent.withValues(
                                  alpha: 0.8,
                                ),
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Divider(
                              color: Colors.orangeAccent.withValues(
                                alpha: 0.35,
                              ),
                              height: 1,
                            ),
                          ),
                        ],
                      ),
                    ),
                    tile,
                  ],
                );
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
              const Spacer(),
              // v0.24.0：能复制译文。长按条目也行，但图标更显眼——
              // 用户要的是「把这句译文贴到别处」，不是整段导出来再找。
              _CopySubtitleButton(text: entry.translatedText),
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

  /// NPU 运行监控卡片（v0.22.0）
  ///
  /// ## 为什么需要这张卡片
  ///
  /// 用户原话：「给 NPU 是否有正常驱动模型做一个检测，就类似于监控那种，
  /// 因为我不知道它是否有正常运行，因为这个设置里面，它如果不运行，
  /// 它是直接回退到 CPU 的，那我也不确定他到底行不行」。
  ///
  /// 旧的「翻译计算后端」区域只显示一句 `当前加载：Hexagon NPU（已请求卸载；
  /// 算子分配由运行时决定）`。这句话**只说明权重被分配给了 HTP 设备**，
  /// 不说明算子真的在 NPU 上跑 —— ggml-backend 会把 HTP 不支持的算子
  /// 静默回落到 CPU，而这一过程 Dart 侧完全不可见。
  ///
  /// 这张卡片给出三样东西：
  /// 1. **结论**（运行中 / 疑似回落 / 已回退 / 未启用），一眼看懂；
  /// 2. **真实数字**（decode token/s 与采样次数），可以自己核对；
  /// 3. **回退原因**（若加载阶段就失败），指出具体卡在哪一步。
  ///
  /// ## 判定口径的诚实性
  ///
  /// `token/s` 不是原生 perf 计数器（`llama_cpp_dart` 的 isolate 协议没有透出
  /// `llama_perf_context`），而是用「`DoneEvent.generatedCount` ÷ 首 token 后的
  /// 墙钟时间」算出来的。它对「NPU 是否生效」足够灵敏（真机 CPU 与 NPU
  /// 的 decode 速度差 1.3~2 倍），但**不是**精确的硬件计数器，所以文案里
  /// 一律用「疑似」而不是「确认」。
  Widget _buildNpuMonitorCard(TranslationService service) {
    final status = service.mtNpuStatus;
    final tps = service.mtTokensPerSecond;
    final samples = service.mtInferenceCount;
    final fallbackReason = service.mtComputeFallbackReason;

    final Color accent;
    final IconData icon;
    final String conclusion;
    if (status == null) {
      accent = Colors.grey;
      icon = Icons.memory_rounded;
      conclusion = '翻译引擎未加载，无法判定 NPU 状态。';
    } else {
      switch (status) {
        case MtNpuStatus.notRequested:
          accent = Colors.blueGrey;
          icon = Icons.developer_board_rounded;
          conclusion = '当前为 CPU 模式，NPU 未参与推理。';
        case MtNpuStatus.active:
          accent = Colors.greenAccent;
          icon = Icons.bolt_rounded;
          conclusion = 'Hexagon NPU 正在驱动翻译模型。';
        case MtNpuStatus.suspectedFallback:
          accent = Colors.orangeAccent;
          icon = Icons.warning_amber_rounded;
          conclusion = '已请求 NPU，但推理速度接近 CPU 水平 —— '
              '算子可能已回落到 CPU。';
        case MtNpuStatus.fallback:
          accent = Colors.redAccent;
          icon = Icons.error_outline_rounded;
          conclusion = 'NPU 加载失败，已自动回退到 CPU。';
      }
    }

    return _buildCard(
      title: 'NPU 运行监控',
      icon: Icons.memory_rounded,
      action: TextButton.icon(
        key: const ValueKey<String>('npu-monitor-refresh'),
        onPressed: () => setState(() {}),
        icon: const Icon(Icons.refresh_rounded, size: 15),
        label: const Text('刷新', style: TextStyle(fontSize: 12)),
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
            '这里的结论来自真实推理速度，而不是「模型被分配到了哪个设备」。'
            'ggml 调度器会把 NPU 不支持的算子静默回落到 CPU，'
            '只有速度能反映实际执行设备。',
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 18, color: accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  conclusion,
                  key: const ValueKey<String>('npu-monitor-conclusion'),
                  style: TextStyle(
                    color: accent,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    height: 1.5,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _buildStatusRow(
            '推理速度',
            tps == null
                ? '尚无样本（说几句话后自动采样）'
                : '${tps.toStringAsFixed(1)} token/s · $samples 次采样',
            valueColor: tps == null ? Colors.grey : accent,
          ),
          if (fallbackReason != null) ...[
            _buildStatusRow(
              '回退原因',
              fallbackReason,
              valueColor: Colors.redAccent,
              isError: true,
            ),
          ],
          if (status == MtNpuStatus.suspectedFallback) ...[
            const SizedBox(height: 4),
            Text(
              '参考：本机 CPU 约 6~9 token/s，NPU 正常时应达到 9 token/s 以上。'
              '若持续偏低，可切回 CPU（NPU 回落时反而更慢）。',
              style: TextStyle(
                color: Colors.grey[600],
                fontSize: 10,
                height: 1.6,
              ),
            ),
          ],
          if (status == MtNpuStatus.active) ...[
            const SizedBox(height: 4),
            Text(
              '采样口径：首 token 之后的墙钟时间 ÷ 生成 token 数。'
              '数值会随句子长度与上下文浮动，属正常现象。',
              style: TextStyle(
                color: Colors.grey[600],
                fontSize: 10,
                height: 1.6,
              ),
            ),
          ],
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

/// 字幕条目上的「复制译文」按钮（v0.24.0）
///
/// 为什么是独立 StatefulWidget：点完要短暂变成对勾并弹 SnackBar 确认，
/// 用 `_MainScreenState` 的字段存「刚复制的是哪一句」会牵动整页重建。
class _CopySubtitleButton extends StatefulWidget {
  const _CopySubtitleButton({required this.text});

  final String text;

  @override
  State<_CopySubtitleButton> createState() => _CopySubtitleButtonState();
}

class _CopySubtitleButtonState extends State<_CopySubtitleButton> {
  bool _copied = false;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    final text = widget.text;
    if (text.trim().isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('这条还没有译文可复制')));
      return;
    }
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('复制失败，请重试')));
      return;
    }
    if (!mounted) return;
    setState(() => _copied = true);
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('译文已复制')));
  }

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: _copy,
      icon: Icon(
        _copied ? Icons.check_rounded : Icons.copy_rounded,
        size: 16,
        color: _copied ? Colors.greenAccent : Colors.grey[500],
      ),
      tooltip: '复制译文',
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
      visualDensity: VisualDensity.compact,
    );
  }
}
