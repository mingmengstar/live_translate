/// 滚动收缩标题栏（v0.39.0）
///
/// 形态参照 LSPosed 管理器：大标题居中，向下滚动时标题收成一条很矮的
/// 居中标题，背景做渐进模糊（顶部强 → 向下衰减到 0）。
///
/// ## v0.39.0 三处修正（用户截图反馈）
/// 1. 模糊范围太大：标题条下沿 40dp + 羽化 26dp = 66dp，整块顶部糊成一片。
///    现在折叠条 34dp + 羽化 12dp = 46dp，并且最大模糊半径从 16dp 降到
///    9dp，模糊只贴在标题条附近，不再盖住下面的卡片。
/// 2. 砂面玻璃感：旧版 7x7 轴对齐网格核在大半径时采样点摊成规则点阵，
///    叠在文字上就是一层细密纱纹；着色器改为同心圆环采样（逐环错角），
///    出图就是普通高斯模糊。
/// 3. 标题与下方内容挨太紧：大标题态标题距状态栏 10dp，折叠态 8dp，
///    标题字号 24→15，条高 34dp，文字下沿到内容有明确留白。
library live_translate.ui.widgets.collapsing_title_bar;

import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:live_translate/core/theme/app_theme.dart';

/// 首屏大标题区高度（从状态栏下沿算起，供滚动内容做顶部让位）
const double kLargeTitleBarHeight = 45;

/// 折叠后的标题条高度（不含状态栏）
const double kCollapsedBarHeight = 34;

/// 渐隐过渡带高度（标题条底边往下）
const double kBlurFadeHeight = 12;

/// 大标题区（含副标题）下沿到内容顶部的间距（v0.39.1）
///
/// 之前内容起点只让到 `kLargeTitleBarHeight + 2`，而标题 + 副标题实际占到
/// 状态栏下约 52dp，副标题直接压在首张卡片顶边上。现在统一用这个常量留白。
const double kTitleContentSpacing = 18;

class CollapsingTitleBar extends StatefulWidget {
  const CollapsingTitleBar({
    super.key,
    required this.title,
    required this.child,
    this.subtitle,
    this.trailing,
    this.statusBarHeight = 0,
  });

  final String title;
  final String? subtitle;

  /// 大标题右侧组件（如模型状态徽章），随滚动淡出
  final Widget? trailing;

  /// 状态栏高度（宿主用 `MediaQuery.paddingOf(context).top` 传入）
  final double statusBarHeight;

  /// 滚动内容（内部自带 Scrollable）
  final Widget child;

  @override
  State<CollapsingTitleBar> createState() => _CollapsingTitleBarState();
}

class _CollapsingTitleBarState extends State<CollapsingTitleBar> {
  /// 滚动偏移用 ValueNotifier 承载：滚动时只重建顶部小层，不重建整页。
  final ValueNotifier<double> _offset = ValueNotifier<double>(0);

  /// 渐进模糊着色器（首次异步加载）。
  ui.FragmentShader? _shader;
  bool _shaderRequested = false;

  @override
  void initState() {
    super.initState();
    _loadShader();
  }

  Future<void> _loadShader() async {
    if (_shaderRequested) return;
    _shaderRequested = true;
    try {
      final program =
          await ui.FragmentProgram.fromAsset('shaders/top_progressive_blur.frag');
      final shader = program.fragmentShader();
      if (!mounted) {
        shader.dispose();
        return;
      }
      setState(() => _shader = shader);
    } catch (_) {
      // 资源缺失 / 后端不支持时静默回退到普通模糊。
    }
  }

  @override
  void dispose() {
    _shader?.dispose();
    _offset.dispose();
    super.dispose();
  }

  bool _onScroll(ScrollNotification n) {
    if (n.metrics.axis != Axis.vertical) return false;
    final pixels = n.metrics.pixels.clamp(0.0, double.infinity).toDouble();
    if ((pixels - _offset.value).abs() < 1.0) return false;
    _offset.value = pixels;
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        Positioned.fill(
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScroll,
            child: widget.child,
          ),
        ),
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: IgnorePointer(
            child: ValueListenableBuilder<double>(
              valueListenable: _offset,
              builder: (context, offset, _) => _buildTopOverlay(context, offset),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTopOverlay(BuildContext context, double offset) {
    final colors = appColorsOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final sb = widget.statusBarHeight;
    final progress =
        (offset / kLargeTitleBarHeight).clamp(0.0, 1.0).toDouble();

    // 标题始终在安全区下方并留出呼吸间距：大标题态 10dp，折叠后 8dp。
    final titleTop = sb + 10.0 - (2.0 * progress);
    final titleSize = 24.0 - (9.0 * progress);
    final subtitleOpacity = (1.0 - progress * 1.8).clamp(0.0, 1.0);

    final barBottom = sb + kCollapsedBarHeight;
    final blurBottom = barBottom + kBlurFadeHeight;
    final dpr = MediaQuery.devicePixelRatioOf(context);

    return SizedBox(
      height: sb + kLargeTitleBarHeight,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          if (progress > 0.002)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: blurBottom,
              child: _buildBlurLayer(
                progress: progress,
                barBottom: barBottom,
                blurBottom: blurBottom,
                dpr: dpr,
                isDark: isDark,
                colors: colors,
              ),
            ),

          // ---- 标题（始终在安全区下方，居中）----
          Positioned(
            left: 16,
            right: 16,
            top: titleTop,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: titleSize,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -1 + 0.5 * progress,
                  ),
                ),
                if (widget.trailing != null && progress < 0.99)
                  Positioned(
                    right: 0,
                    child: Opacity(
                      opacity: (1 - progress).clamp(0.0, 1.0),
                      child: widget.trailing!,
                    ),
                  ),
              ],
            ),
          ),

          if (widget.subtitle != null && subtitleOpacity > 0.01)
            Positioned(
              left: 20,
              right: 20,
              top: titleTop + 32,
              child: Opacity(
                opacity: subtitleOpacity,
                child: Text(
                  widget.subtitle!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: colors.textMuted,
                    fontSize: 11,
                    letterSpacing: 0.3,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 单次渲染的渐进模糊层（Impeller），不支持时回退单层普通模糊。
  Widget _buildBlurLayer({
    required double progress,
    required double barBottom,
    required double blurBottom,
    required double dpr,
    required bool isDark,
    required AppColors colors,
  }) {
    final shader = _shader;
    final supported = ui.ImageFilter.isShaderFilterSupported;
    final tintBase = isDark ? colors.scaffold : Colors.white;

    // 着色器路径：一次 pass 出渐进模糊。
    if (shader != null && supported) {
      // 引擎会把第一个 vec2（u_size）自动填为纹理尺寸，无需手设。
      // 其余 float uniform 按声明顺序编号（sampler 不占 float 位）：
      //   0,1 = u_size（引擎注入）
      //   2   = u_progress
      //   3   = u_barBottom
      //   4   = u_fade
      //   5   = u_strength
      //   6   = u_tint
      shader
        ..setFloat(2, progress)
        ..setFloat(3, barBottom * dpr)
        ..setFloat(4, kBlurFadeHeight * dpr)
        ..setFloat(5, 9.0 * dpr)
        ..setFloat(6, 0.08);
      return ClipRect(
        child: BackdropFilter(
          filter: ui.ImageFilter.shader(shader),
          child: const SizedBox.expand(),
        ),
      );
    }

    // 回退路径（非 Impeller / 测试环境）：单层普通模糊 + 渐隐底色。
    return ClipRect(
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(
          sigmaX: 8 * progress,
          sigmaY: 8 * progress,
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                tintBase.withValues(alpha: 0.16 * progress),
                tintBase.withValues(alpha: 0.10 * progress),
                tintBase.withValues(alpha: 0.0),
              ],
              stops: [
                0.0,
                barBottom / blurBottom,
                1.0,
              ],
            ),
          ),
        ),
      ),
    );
  }
}
