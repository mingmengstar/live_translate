/// v0.12.0 诊断上屏守护
///
/// ## 这个文件守什么
///
/// 用户的两条最高优先级反馈：
/// 1. **悬浮窗始终不出现** —— 但失败路径全在原生侧静默吞掉，
///    没有屏幕上的诊断入口就只能靠 logcat 猜；
/// 2. **翻译反应太慢** —— 但性能参数从未实测过，
///    没有实测数字就调参只会把「慢」换成「丢字」。
///
/// 本文件守护这两件事的**可观测性**：
/// - `OverlayDiagnostics` 的三态语义（null ≠ true，null ≠ false）；
/// - `TranslationPerfStats` 的统计口径与格式化；
/// - `TranslationService` 确实把诊断和性能数据暴露给了 UI；
/// - 主界面确实有这两张卡片（否则功能存在但用户看不见 = 没做）。
library live_translate.test.diagnostics_ui_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:live_translate/core/overlay/overlay_controller.dart';
import 'package:live_translate/core/service/translation_perf_stats.dart';
import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/main_screen.dart';

void main() {
  group('OverlayDiagnostics 三态语义（null 绝不能当已挂载）', () {
    test('全部字段缺失 → 所有 getter 都是 null', () {
      const d = OverlayDiagnostics();
      expect(d.permissionGranted, isNull);
      expect(d.serviceRunning, isNull);
      expect(d.viewExists, isNull);
      expect(d.viewAttached, isNull);
      expect(d.windowManagerPresent, isNull);
      expect(d.engineCached, isNull);
      expect(d.sdkInt, isNull);
      // isAttached 必须是三态，不能把未知折叠成 false 或 true
      expect(d.isAttached, isNull);
    });

    test('fromMap 对未知值给 null，不做猜测性默认', () {
      final d = OverlayDiagnostics.fromMap(<String, Object?>{
        'permissionGranted': true,
        'serviceRunning': 'maybe', // 不认识 → null
        'overlayViewExists': 1, // num → true
        'overlayViewAttached': null,
      });
      expect(d.permissionGranted, true);
      expect(d.serviceRunning, isNull);
      expect(d.viewExists, true);
      expect(d.viewAttached, isNull);
      expect(d.isAttached, isNull);
    });

    test('viewAttached=false 时 isAttached 必须明确是 false（不是 null）', () {
      const d = OverlayDiagnostics(viewAttached: false);
      expect(d.isAttached, false);
    });

    test('toString 包含全部五项，便于 logcat / 用户报错', () {
      const d = OverlayDiagnostics(
        permissionGranted: true,
        serviceRunning: false,
        viewExists: false,
        viewAttached: false,
        windowManagerPresent: false,
        engineCached: true,
        sdkInt: 36,
      );
      final text = d.toString();
      for (final key in [
        'perm=',
        'service=',
        'viewExists=',
        'viewAttached=',
        'wm=',
        'engine=',
        'sdk=',
      ]) {
        expect(text.contains(key), isTrue, reason: '诊断摘要缺少 $key');
      }
    });
  });

  group('TranslationPerfStats 统计口径', () {
    test('初始状态全部为空，不能编造数字', () {
      final p = TranslationPerfStats();
      expect(p.asrResultCount, 0);
      expect(p.lastAsrIntervalMs, isNull);
      expect(p.asrPerSecond, isNull);
      expect(p.lastFirstTokenMs, isNull);
      expect(p.lastTotalMs, isNull);
      expect(p.lastQueueWaitMs, isNull);
      expect(p.mtCompletedRuns, 0);
      expect(p.asrSummary, contains('等待'));
      expect(p.firstTokenSummary, contains('未测到'));
      expect(p.totalSummary, contains('未测到'));
      expect(p.queueSummary, contains('未测到'));
    });

    test('ASR 间隔与频率', () {
      final p = TranslationPerfStats();
      p.recordAsrResult(1000);
      expect(p.lastAsrIntervalMs, isNull, reason: '第一次没有参照，不能算间隔');
      p.recordAsrResult(1300);
      expect(p.lastAsrIntervalMs, 300);
      expect(p.avgAsrIntervalMs, 300);
      expect(p.asrPerSecond, closeTo(1000 / 300, 0.001));
      p.recordAsrResult(1600);
      expect(p.asrResultCount, 3);
      expect(p.avgAsrIntervalMs, 300);
    });

    test('MT 首 token / 总耗时 / 峰值', () {
      final p = TranslationPerfStats();
      p.recordMtCompleted(
        totalMs: 2000,
        firstTokenMs: 900,
        textLength: 12,
        isFinal: false,
      );
      expect(p.mtCompletedRuns, 1);
      expect(p.lastFirstTokenMs, 900);
      expect(p.lastTotalMs, 2000);
      expect(p.maxTotalMs, 2000);
      expect(p.avgTotalMs, 2000);

      p.recordMtCompleted(
        totalMs: 1200,
        firstTokenMs: 500,
        textLength: 20,
        isFinal: true,
      );
      expect(p.mtCompletedRuns, 2);
      expect(p.lastFirstTokenMs, 500);
      expect(p.avgFirstTokenMs, 700);
      expect(p.lastTotalMs, 1200);
      expect(p.maxTotalMs, 2000);
      expect(p.avgTotalMs, 1600);
      expect(p.lastWasFinal, isTrue);
      expect(p.lastTextLength, 20);
    });

    test('没有首 token 的推理不能污染首字统计', () {
      final p = TranslationPerfStats();
      p.recordMtCompleted(
        totalMs: 300,
        textLength: 4,
        isFinal: false,
      );
      expect(p.lastFirstTokenMs, isNull);
      expect(p.firstTokenSummary, contains('未测到'));
    });

    test('队列积压：只有「在跑 + 有待办」才算覆盖', () {
      final p = TranslationPerfStats();
      p.recordEnqueue(mtRunning: false, pendingExists: false);
      expect(p.queueBusyEnqueues, 0);
      expect(p.queueOverwrites, 0);

      p.recordEnqueue(mtRunning: true, pendingExists: false);
      expect(p.queueBusyEnqueues, 1);
      expect(p.queueOverwrites, 0, reason: '待办槽位空着不算覆盖');

      p.recordEnqueue(mtRunning: true, pendingExists: true);
      expect(p.queueBusyEnqueues, 2);
      expect(p.queueOverwrites, 1);
      expect(p.enqueueCount, 3);
    });

    test('排队等待：记录最近值与峰值', () {
      final p = TranslationPerfStats();
      p.recordQueueWait(800);
      expect(p.lastQueueWaitMs, 800);
      expect(p.maxQueueWaitMs, 800);
      p.recordQueueWait(200);
      expect(p.lastQueueWaitMs, 200);
      expect(p.maxQueueWaitMs, 800);
    });

    test('oneLine 必须包含三组关键数字，便于用户直接复制', () {
      final p = TranslationPerfStats();
      p.recordAsrResult(0);
      p.recordAsrResult(300);
      p.recordEnqueue(mtRunning: true, pendingExists: true);
      p.recordQueueWait(450);
      p.recordMtCompleted(
        totalMs: 2100,
        firstTokenMs: 850,
        textLength: 15,
        isFinal: false,
      );
      final line = p.oneLine;
      expect(line, contains('ASR['));
      expect(line, contains('MT首字['));
      expect(line, contains('MT总耗时['));
      expect(line, contains('队列['));
      expect(line, contains('积压['));
      expect(line, contains('2100ms'));
      expect(line, contains('850ms'));
      expect(line, contains('次/秒'));
    });

    test('reset 后回到初始态', () {
      final p = TranslationPerfStats();
      p.recordAsrResult(0);
      p.recordAsrResult(100);
      p.recordEnqueue(mtRunning: true, pendingExists: true);
      p.recordQueueWait(50);
      p.recordMtCompleted(
        totalMs: 100,
        firstTokenMs: 20,
        textLength: 3,
        isFinal: true,
      );
      p.reset();
      expect(p.asrResultCount, 0);
      expect(p.mtCompletedRuns, 0);
      expect(p.enqueueCount, 0);
      expect(p.lastTotalMs, isNull);
      expect(p.maxQueueWaitMs, isNull);
    });
  });

  group('TranslationService 暴露诊断数据', () {
    test('初始状态：诊断可读且为空（不能编造已显示）', () {
      final service = TranslationService();
      // 非 Android / 未诊断：必须是 null，而不是一个「全 false」的假快照
      expect(service.overlayDiagnostics, isNull);
      expect(service.perfStats, isNotNull);
      expect(service.perfStats.mtCompletedRuns, 0);
      service.dispose();
    });

    test('perfStats 是同一个实例（UI 与写入方共享数据）', () {
      final service = TranslationService();
      final a = service.perfStats;
      final b = service.perfStats;
      expect(identical(a, b), isTrue);
      service.dispose();
    });
  });

  group('主界面必须真的显示两张诊断卡', () {
    testWidgets('MainScreen 渲染「悬浮窗诊断」与「性能诊断（实测）」',
        (WidgetTester tester) async {
      final service = TranslationService();
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pump();

      // 卡片在首屏之外，ListView 懒加载 —— 必须先滚动
      await tester.drag(find.byType(SingleChildScrollView).first,
          const Offset(0, -700));
      await tester.pumpAndSettle();

      expect(
        find.text('悬浮窗诊断'),
        findsOneWidget,
        reason: '诊断卡不见了，用户又只能靠 logcat 猜悬浮窗为什么不出',
      );
      expect(
        find.text('性能诊断（实测）'),
        findsOneWidget,
        reason: '性能卡不见了，P0-1「先测后改」就没有数据入口',
      );

      service.dispose();
    });

    testWidgets('诊断卡覆盖全部六项布尔值（未知也要显示）',
        (WidgetTester tester) async {
      final service = TranslationService();
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pump();

      await tester.drag(find.byType(SingleChildScrollView).first,
          const Offset(0, -700));
      await tester.pumpAndSettle();

      for (final label in [
        '权限',
        '服务',
        'View 创建',
        'View 挂载',
        'WindowManager',
        '引擎缓存',
      ]) {
        expect(
          find.text(label),
          findsAtLeastNWidgets(1),
          reason: '诊断项「$label」缺失，失败分支就无法定位',
        );
      }

      service.dispose();
    });
  });
}