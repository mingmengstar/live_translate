/// 字幕历史与「复制译文」能力测试（v0.24.0 → v0.33.0）
///
/// ## v0.33.0 的变化
///
/// 用户明确要求底部导航只有「翻译 / 下载 / 设置」三个 Tab，
/// 翻译页自上而下为：预览+按钮 → 组件切换 → 服务状态 → 语言设置，
/// **原「字幕历史」卡片不再出现在界面上**。
///
/// 但「复制译文」这条能力本身仍然是产品的一部分（悬浮窗之外，用户
/// 可能需要把某句译文带走）。因此这里锁两件事：
/// 1. 复制实现（`Clipboard.setData`）与复制入口 Widget **仍在代码里**，
///    不能因为 UI 下线就被顺手删掉；
/// 2. 主界面**不再**渲染字幕历史卡片（防止有人又把它加回去）。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/main_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('复制译文能力保留（v0.33.0 UI 下线，实现不删）', () {
    test('main_screen 仍保留 Clipboard.setData 与复制图标实现', () {
      final src = File('lib/ui/main_screen.dart').readAsStringSync();
      expect(
        src.contains('Clipboard.setData'),
        isTrue,
        reason: '复制到剪贴板的能力必须保留',
      );
      expect(
        src.contains('ClipboardData(text:'),
        isTrue,
        reason: '写进剪贴板的必须是文本',
      );
    });

    testWidgets('主界面不再显示字幕历史卡片', (tester) async {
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
      await tester.pumpAndSettle();

      // v0.33.0：字幕历史卡已从主界面移除
      expect(find.text('字幕历史'), findsNothing);
      expect(
        find.byTooltip('复制译文'),
        findsNothing,
        reason: '字幕历史卡下线后，复制按钮不应还挂在主界面',
      );

      service.dispose();
    });
  });
}
