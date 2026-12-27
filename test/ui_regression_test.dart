/// v0.7.1 真机 BUG 回归测试
///
/// 覆盖两个 P0：
/// - **BUG-1**：12 语种下拉框菜单过高且无法滚动 → 必须限制高度并固定项高
/// - **BUG-2**：悬浮窗失败原因不可定位 → 必须把 `error.code` 透出到 UI
///
/// 这两条断言都是「防止回退」性质：只要有人删掉 `menuMaxHeight` /
/// `itemHeight`，或把错误码又只存成一句中文，测试立刻红。
library live_translate.test.ui_regression_test;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/home_screen.dart';
import 'package:live_translate/ui/main_screen.dart';
import 'package:live_translate/ui/overlay_settings_screen.dart';

void main() {
  group('BUG-1 语言选择器可滚动（v0.28.3 起为浮层面板）', () {
    testWidgets('三个语言选择器都以浮层面板的行式列表呈现，可滚动', (
      WidgetTester tester,
    ) async {
      final service = TranslationService();

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pump();

      // v0.28.3：语言选择器不再用 DropdownButton，改为与引擎选择器
      // 同一套浮层面板（收起显示当前值，点一下向下浮出）。
      expect(find.byType(DropdownButton<String>), findsNothing);

      // v0.33.0：语言设置只保留「识别语言」与「目标语言」两项，
      // 「源语言 (MT)」选择器已删除（始终应与识别语言一致）。
      for (final id in ['lang-asr', 'lang-mt-target']) {
        expect(
          find.byKey(ValueKey('engine-menu-$id')),
          findsOneWidget,
          reason: '缺少语言选择器入口 $id',
        );
      }
      expect(
        find.byKey(const ValueKey('engine-menu-lang-mt-source')),
        findsNothing,
        reason: 'v0.33.0 已删除「源语言 (MT)」选择器',
      );

      // 展开识别语言：面板出现、3 个语种全部在面板里
      final menu = find.byKey(const ValueKey('engine-menu-lang-asr'));
      await tester.ensureVisible(menu);
      await tester.pumpAndSettle();
      await tester.tap(menu);
      await tester.pumpAndSettle();

      final panel = find.byKey(const ValueKey('engine-menu-panel-lang-asr'));
      expect(panel, findsOneWidget);
      expect(
        find.descendant(
          of: panel,
          matching: find.byType(SingleChildScrollView),
        ),
        findsOneWidget,
        reason: '面板必须可滚动，否则语种多了会溢出屏幕',
      );
      // 3 个语种（中/英/日）
      expect(
        find.descendant(
          of: panel,
          matching: find.byWidgetPredicate(
            (w) =>
                w.key is ValueKey<String> &&
                (w.key! as ValueKey<String>).value.startsWith('lang-asr-'),
          ),
        ),
        findsNWidgets(3),
      );

      // 点面板外关闭
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('engine-menu-panel-lang-asr')),
        findsNothing,
      );

      service.dispose();
    });

    testWidgets('长语言标签在行式列表里不溢出', (WidgetTester tester) async {
      final service = TranslationService();

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pump();

      final menu = find.byKey(const ValueKey('engine-menu-lang-mt-target'));
      await tester.ensureVisible(menu);
      await tester.pumpAndSettle();
      await tester.tap(menu);
      await tester.pumpAndSettle();

      // 行内文本不设 maxLines 也会自动换行；这里只要求不抛溢出异常
      expect(tester.takeException(), isNull);

      service.dispose();
    });
  });

  group('BUG-2 悬浮窗失败必须可定位', () {
    test('未运行状态下重试返回专门的错误码', () async {
      final service = TranslationService();
      expect(service.isServiceRunning, false);

      final result = await service.retryOverlay();

      expect(result.ok, false);
      // 没有 code 的话，UI 只能显示一句中文，真机复测无法判断根因。
      expect(result.code, 'NOT_RUNNING');
      expect(result.reason, isNotNull);
    });

    test('初始状态不残留悬浮窗问题', () {
      final service = TranslationService();
      expect(service.overlayNote, isNull);
      expect(service.overlayErrorCode, isNull);
    });

    testWidgets('首页在无异常时不显示悬浮窗提示条', (WidgetTester tester) async {
      final service = TranslationService();

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await tester.pump();

      expect(find.text('悬浮字幕未显示'), findsNothing);

      service.dispose();
    });
  });

  // v0.15.0: 悬浮窗设置从主界面抽成独立页。
  // 这一组守的是「不要又搬回去」：主界面一旦重新长出 chip 阵列，
  // 用户抱怨过的「设置把开始按钮顶下去」就会复发。
  group('悬浮窗设置必须独立成页', () {
    test('主界面只留入口，不再内联设置控件', () {
      final main = File('lib/ui/main_screen.dart').readAsStringSync();
      expect(
        main.contains('OverlaySettingsScreen()'),
        true,
        reason: '主界面无法进入悬浮窗设置页',
      );
      expect(main.contains('_openOverlaySettings'), true);
      // 旧的 6 个内联 chip 必须彻底消失（连同 helper）
      expect(
        main.contains('_buildSettingChip('),
        false,
        reason: '内联设置 chip 已迁到独立页',
      );
      // 设置页里也不允许出现窗口生命周期调用（单一所有权）
      final page = File(
        'lib/ui/overlay_settings_screen.dart',
      ).readAsStringSync();
      expect(page.contains('showOverlay('), false, reason: '设置页不得自己开窗');
      expect(page.contains('closeOverlay('), false);
    });

    test('设置页不得新增 DropdownButton（会打乱 3 个的守护）', () {
      final page = File(
        'lib/ui/overlay_settings_screen.dart',
      ).readAsStringSync();
      expect(page.contains('DropdownButton'), false);
      // v0.16.0：设置项从「六项」变为「字号/透明度/背景色/原文显隐/
      // 译文显隐/双语顺序 + 恢复默认」。
      //
      // `SubtitlePosition.values` 不再是设置项：位置改由原生拖动控制
      // （`OverlayService.clampToScreen` 负责边界），删掉了「切换位置」
      // 按钮和卡片 —— 换位置要关窗重开，必然丢一次字幕。
      for (final key in [
        'withSmallerFont',
        'withLargerFont',
        'opacityLevels',
        'SubtitleBgColor.values',
        'showSource',
        'showTarget',
        'SubtitleOrder.values',
        'resetToDefaults',
      ]) {
        expect(page.contains(key), true, reason: '设置页缺少 $key 对应的控件');
      }
    });

    testWidgets('设置页能在无服务状态下渲染', (WidgetTester tester) async {
      final service = TranslationService();
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: OverlaySettingsScreen()),
        ),
      );
      await tester.pump();

      expect(find.text('悬浮窗设置'), findsOneWidget);
      expect(find.text('字幕字号'), findsOneWidget);
      expect(find.text('背景色'), findsOneWidget);

      // ListView 子项懒构建：持久化诊断卡在首屏下方，先滚动到实际位置。
      await tester.scrollUntilVisible(
        find.text('设置保存诊断'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('设置保存诊断'), findsOneWidget);
      expect(find.textContaining('snapshot='), findsOneWidget);
      expect(tester.takeException(), isNull);

      service.dispose();
    });
  });
}
