/// 首页 / 模型状态 Widget 测试
///
/// 覆盖本轮 P0-1 改动：
/// - HomeScreen 能正常渲染（不依赖真实平台通道）
/// - 模型状态检测在测试环境下不崩溃，并给出"无法检测"语义
library live_translate.test.home_screen_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:live_translate/core/engine/mock_mt.dart';
import 'package:live_translate/core/model/model_storage.dart';
import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/home_screen.dart';
import 'package:live_translate/ui/main_screen.dart';
import 'package:live_translate/ui/widgets/app_bottom_nav.dart';
import 'package:live_translate/ui/widgets/liquid_bottom_nav.dart';

class _FailingMT extends MockMT {
  @override
  Future<void> initialize({
    String? modelPath,
    String sourceLang = 'en',
    String targetLang = 'ja',
    Map<String, dynamic> config = const {},
  }) async {
    throw StateError('TEST_FULL_MT_LOAD_ERROR_WITH_DETAILS');
  }
}

void main() {
  group('ModelStorage', () {
    test('必需文件清单覆盖 ASR / VAD / MT 三类', () {
      final kinds =
          ModelStorage.requiredFiles.map((f) => f.kind).toSet();
      expect(kinds.contains(ModelKind.asr), true);
      expect(kinds.contains(ModelKind.vad), true);
      expect(kinds.contains(ModelKind.mt), true);
    });

    test('文件名唯一', () {
      final names =
          ModelStorage.requiredFiles.map((f) => f.fileName).toList();
      expect(names.toSet().length, names.length);
    });

    test('空状态判定为未就绪', () {
      const status = ModelStatus(directoryPath: '/tmp', presentFiles: []);
      expect(status.isReady, false);
      expect(status.asrReady, false);
      expect(status.mtReady, false);
      expect(status.vadReady, false);
      expect(status.presentCount, 0);
    });

    test('ASR + MT 齐全即视为就绪（VAD 可选）', () {
      final status = ModelStatus(
        directoryPath: '/tmp',
        presentFiles: [
          ...ModelStorage.asrFileNames,
          ...ModelStorage.mtFileNames,
        ],
      );
      expect(status.asrReady, true);
      expect(status.mtReady, true);
      expect(status.vadReady, false);
      expect(status.isReady, true);
    });

    test('缺少 MT 模型时不算就绪', () {
      final status = ModelStatus(
        directoryPath: '/tmp',
        presentFiles: [...ModelStorage.asrFileNames],
      );
      expect(status.asrReady, true);
      expect(status.isReady, false);
    });

    test('检测失败时带回错误信息', () {
      const status = ModelStatus(
        directoryPath: '',
        presentFiles: [],
        error: 'MissingPluginException',
      );
      expect(status.hasError, true);
      expect(status.isReady, false);
    });
  });

  group('HomeScreen', () {
    testWidgets('MT 加载失败时可展开并完整显示错误', (WidgetTester tester) async {
      final service = TranslationService();
      service.engineManager.registerMTEngine(
        'test_failing_mt',
        () => _FailingMT(),
      );
      await service.engineManager.switchMTEngine(
        engineId: 'test_failing_mt',
        config: const {},
      );

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await tester.pump();
      // v0.33.0：翻译 Tab 改用 SingleChildScrollView 包裹（原 ListView 已移除）
      await tester.drag(
        find.descendant(
          of: find.byType(MainScreen),
          matching: find.byType(Scrollable),
        ).first,
        const Offset(0, -600),
      );
      await tester.pumpAndSettle();

      final detailsButton = find.byKey(const ValueKey('view_mt_load_error'));
      await tester.scrollUntilVisible(
        detailsButton,
        180,
        scrollable: find.descendant(
          of: find.byType(HomeScreen),
          matching: find.byType(Scrollable),
        ).first,
      );
      expect(detailsButton, findsOneWidget);
      await tester.tap(detailsButton);
      await tester.pumpAndSettle();

      expect(find.text('MT 引擎完整加载错误'), findsOneWidget);
      expect(
        find.textContaining('TEST_FULL_MT_LOAD_ERROR_WITH_DETAILS'),
        findsOneWidget,
      );
      expect(find.text('复制错误'), findsOneWidget);

      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      await service.engineManager.switchMTEngine(engineId: null);
      service.dispose();
    });

    testWidgets('首页渲染基础元素（v0.33.0 三 Tab 结构）', (WidgetTester tester) async {
      final service = TranslationService();

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await tester.pump();

      // 首屏：翻译 Tab。品牌行 + 底部三 Tab 导航
      expect(find.text('实时翻译'), findsWidgets);
      for (final tab in ['翻译', '下载', '设置']) {
        expect(find.text(tab), findsWidgets, reason: '底部导航缺少「$tab」');
      }
      // v0.34.0：底部导航在测试环境必须走自绘回退
      // （liquid_glass_widgets 的 fragment shader 在 flutter test 里加载失败，
      //  会触发 FlutterError.reportError 让整个用例判失败）。
      expect(
        AppBottomNav.forceFallback,
        isTrue,
        reason: '测试环境未启用自绘回退，GlassTabBar 的 shader 会污染测试',
      );
      expect(find.byType(LiquidBottomNavBar), findsOneWidget);

      // 翻译 Tab 内的组件切换 / 状态 / 语言卡片
      await tester.drag(
        find.descendant(
          of: find.byType(MainScreen),
          matching: find.byType(Scrollable),
        ).first,
        const Offset(0, -600),
      );
      await tester.pumpAndSettle();

      expect(find.text('引擎选择'), findsOneWidget);
      expect(find.text('服务状态'), findsOneWidget);
      expect(find.text('语言设置'), findsOneWidget);

      service.dispose();
    });

    testWidgets('首页未加载引擎时显示「未选择」', (WidgetTester tester) async {
      final service = TranslationService();

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await tester.pump();
      await tester.drag(
        find.descendant(
          of: find.byType(MainScreen),
          matching: find.byType(Scrollable),
        ).first,
        const Offset(0, -600),
      );
      await tester.pumpAndSettle();

      // v0.33.0：服务状态卡改为「翻译模型 / ASR 模型」两行，
      // 未注册引擎时 ASR 显示「未选择」。
      expect(find.text('未选择'), findsWidgets);

      service.dispose();
    });
  });
}