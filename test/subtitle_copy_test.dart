/// 字幕历史「复制译文」测试（v0.24.0）
///
/// 用户需求：字幕历史里能直接把某一句的译文复制走。
/// 锁三件事：
/// 1. 每条字幕右侧有复制按钮（图标可见，不靠长按猜）；
/// 2. 点一下真的把译文写进系统剪贴板；
/// 3. 译文的粘贴框/按钮触发的是 Clipboard.setData，不是只弹个提示。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/main_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('字幕历史复制译文（v0.24.0）', () {
    test('main_screen 用 Clipboard.setData 写剪贴板且带复制入口', () {
      final src = File('lib/ui/main_screen.dart').readAsStringSync();
      expect(
        src.contains('Clipboard.setData'),
        isTrue,
        reason: '复制译文必须真的写进剪贴板',
      );
      expect(
        src.contains('ClipboardData(text:'),
        isTrue,
        reason: '写进剪贴板的必须是译文文本',
      );
      expect(
        src.contains('Icons.copy'),
        isTrue,
        reason: '字幕条目上必须有可见的复制图标（不能只靠长按）',
      );
    });

    testWidgets('点字幕条目复制按钮 → 译文进入剪贴板并提示已复制', (tester) async {
      final service = TranslationService();
      service.debugSeedSubtitle(
        sourceText: 'hello world',
        translatedText: '你好世界',
        isFinal: true,
      );

      await tester.pumpWidget(
        ChangeNotifierProvider<TranslationService>.value(
          value: service,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pump();

      // 历史卡片里应该能看到这条字幕
      expect(find.text('你好世界'), findsWidgets);

      // 目录：先滚到字幕历史卡片
      final copyFinder = find.byTooltip('复制译文');
      await tester.scrollUntilVisible(
        copyFinder.first,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();

      expect(copyFinder, findsWidgets, reason: '每条字幕都应有复制按钮');

      // 记录 Clipboard 调用
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          calls.add(call);
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      await tester.tap(copyFinder.first);
      await tester.pump();

      final setData = calls.where((c) => c.method == 'Clipboard.setData');
      expect(setData, isNotEmpty, reason: '点击必须调用 Clipboard.setData');
      final args = setData.first.arguments as Map;
      expect(args['text'], '你好世界', reason: '剪贴板内容必须是译文');

      service.dispose();
    });
  });
}
