/// 滚动收缩标题栏（v0.38.0）
///
/// ## 照搬 LSPosed 的做法
///
/// 用户给的参考应用（LSPosed 2.0.4）里，顶部毛玻璃是**一次渲染完成的渐进
/// 模糊**：模糊半径由着色器按像素的纵向位置连续计算（顶部强、往下衰减到
/// 0），所以既没有分层台阶，也没有多一次离屏渲染。
///
/// Flutter 侧对应的 API 是 `ImageFilter.shader(FragmentShader)`（Impeller
/// 专用），配合 `BackdropFilter` 就能把背景作为 sampler 交给着色器：
/// - 着色器 `shaders/top_progressive_blur.frag` 做 7x7 高斯，半径随纵向
///   连续衰减（smoothstep），一次 pass 出图；
/// - 不再叠多层 `BackdropFilter`，也不再用整页 `setState` 触发重建。
///
/// 不支持 shader filter 的环境（非 Impeller，如 flutter test）回退到
/// 单层普通模糊，行为一致。
library live_translate.ui.widgets.collapsing_title_bar;

import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:live_translate/core/theme/app_theme.dart';

/// 首屏大标题区高度（从状态栏下沿算起，供滚动内容做顶部让位）
const double kLargeTitleBarHeight = 45;

/// 折叠后的标题条高度（不含状态栏）
const double kCollapsedBarHeight = 40;

/// 渐隐过渡带高度（标题条底边往下）
const double kBlurFadeHeight = 26;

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

    // 标题永远在安全区下方：大标题态 6dp，折叠后 4dp。
    final titleTop = sb + 6.0 - (2.0 * progress);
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
              top: titleTop + 28,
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
        ..setFloat(5, 16.0 * dpr)
        ..setFloat(6, 0.22);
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
          sigmaX: 12 * progress,
          sigmaY: 12 * progress,
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                tintBase.withValues(alpha: 0.30 * progress),
                tintBase.withValues(alpha: 0.18 * progress),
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
