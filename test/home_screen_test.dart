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
      await tester.drag(find.byType(ListView), const Offset(0, -600));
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

    testWidgets('首页渲染基础元素', (WidgetTester tester) async {
      final service = TranslationService();

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await tester.pump();

      // 首屏可见部分
      expect(find.text('实时翻译'), findsOneWidget);
      expect(find.text('模型状态'), findsOneWidget);

      // 下方内容需滚动后才会被 ListView 懒加载
      await tester.drag(find.byType(ListView), const Offset(0, -600));
      await tester.pumpAndSettle();

      expect(find.text('引擎状态'), findsOneWidget);
      expect(find.text('进入翻译控制台'), findsOneWidget);
      expect(find.text('模型管理与导入'), findsOneWidget);

      service.dispose();
    });

    testWidgets('首页展示 Mock 模式标签', (WidgetTester tester) async {
      final service = TranslationService();

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await tester.pump();

      // v0.5.0：Mock 引擎已从运行时移除，未初始化时显示「未加载」。
      // 一共三处：右上角徽章 + 「ASR 引擎」行 + 「MT 引擎」行。
      expect(find.text('未加载'), findsNWidgets(3));

      service.dispose();
    });
  });
}