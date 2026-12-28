/// 底部导航回退开关测试（v0.34.0）
///
/// ## 这条测试在守什么
///
/// v0.34.0 把底部导航换成了 `liquid_glass_widgets` 的 `GlassTabBar.bottom`。
/// 那个库的所有玻璃效果都建立在自定义 fragment shader 上，加载走
/// `FragmentProgram.fromAsset`：**在 `flutter test` 里必然失败**，失败会被
/// 库内部用 `FlutterError.reportError` 上报 —— 在 widget 测试里等于用例失败。
///
/// 所以 `AppBottomNav` 有一道「测试环境走自绘回退」的开关
/// （`AppBottomNav.forceFallback`）。这道开关一旦失效，整套 UI 测试都会被
/// shader 报错拖垮，而报错信息看起来和底栏毫无关系（是一堆 shader 资源
/// 找不到），极难定位。这里直接把开关本身钉死。
library live_translate.test.bottom_nav_fallback_test;

import 'package:flutter_test/flutter_test.dart';

import 'package:live_translate/ui/widgets/app_bottom_nav.dart';

void main() {
  // 必须在断言 binding 类型之前确保 binding 已初始化，
  // 否则 WidgetsBinding.instance 的访问本身就会抛错。
  TestWidgetsFlutterBinding.ensureInitialized();

  group('底部导航回退开关', () {
    test('测试环境必须被识别出来', () {
      expect(
        isFlutterTestEnvironment,
        isTrue,
        reason: 'flutter test 的根 binding 应为 AutomatedTestWidgetsFlutterBinding；'
            '若为 false，说明判据失效，GlassTabBar 会在测试里跑真实 shader',
      );
    });

    test('forceFallback 在测试环境下为 true', () {
      // getter 惰性判定：未显式覆盖时直接跟随 isFlutterTestEnvironment。
      expect(AppBottomNav.forceFallback, isTrue);
    });

    test('手动覆盖后能恢复自动判定', () {
      AppBottomNav.forceFallback = false;
      expect(AppBottomNav.forceFallback, isFalse);
      AppBottomNav.forceFallback = null; // null = 恢复自动判定
      expect(AppBottomNav.forceFallback, isTrue);
    });
  });
}
