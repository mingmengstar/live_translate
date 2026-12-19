/// NPU 运行监控守护测试（v0.22.0）
///
/// 用户诉求原话：「给 NPU 是否有正常驱动模型做一个检测，就类似于监控那种，
/// 因为我不知道它是否有正常运行，因为这个设置里面，它如果不运行，
/// 它是直接回退到 CPU 的，那我也不确定他到底行不行」。
///
/// 这组测试钉死三件事：
/// 1. **判定逻辑**：`MtNpuStatus` 的四态必须与 `getStatus()` 里的字段一致，
///    不能把「请求了 NPU」当成「NPU 在跑」；
/// 2. **速度口径**：`MtInferencePerf.tokensPerSecond` 必须用「首 token 之后的
///    墙钟时间」做分母，否则 prefill 会被算进 decode 速度，NPU 判定永远偏低；
/// 3. **UI 可见**：主界面必须真的有这张「NPU 运行监控」卡片，且文案不能
///    把「疑似回落」说成「已确认」—— 用户会据此决定要不要切回 CPU。
library live_translate.test.npu_monitor_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:live_translate/core/engine/engine_manager.dart';
import 'package:live_translate/core/engine/llama_mt.dart';
import 'package:live_translate/core/engine/mock_mt.dart';
import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/main_screen.dart';

/// 可控 `getStatus()` 的 MT 引擎替身
///
/// 真实 `LlamaMTEngine` 的 `npuStatus` 由私有字段推导，测试无法注入；
/// 覆盖四态只能替换 `getStatus()` 的返回值。其余行为沿用 [MockMT]。
class _StatusMt extends MockMT {
  _StatusMt(this._status);

  final Map<String, dynamic> _status;

  @override
  Map<String, dynamic> getStatus() => {...super.getStatus(), ..._status};
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MtInferencePerf 速度口径', () {
    test('decode 速度用首 token 之后的时间，不含 prefill', () {
      const perf = MtInferencePerf(
        generatedTokens: 11,
        decodeMs: 1000,
        prefillMs: 3000,
      );
      // 10 个 token / 1000ms = 10 token/s；若错误地把 prefill 算进去，
      // 会得到 11/4000 ≈ 2.75 token/s，NPU 判定会被永久拉低。
      expect(perf.tokensPerSecond, closeTo(10.0, 0.01));
    });

    test('只有首 token 时无法计算 decode 速度（返回 null）', () {
      const perf = MtInferencePerf(
        generatedTokens: 1,
        decodeMs: 500,
        prefillMs: 200,
      );
      expect(perf.tokensPerSecond, isNull);
    });

    test('decodeMs 为 0 时不除零', () {
      const perf = MtInferencePerf(
        generatedTokens: 5,
        decodeMs: 0,
        prefillMs: 100,
      );
      expect(perf.tokensPerSecond, isNull);
    });
  });

  group('TranslationService NPU 监控读取', () {
    late TranslationService service;

    setUp(() async {
      await EngineManager().disposeAll();
      service = TranslationService();
    });

    tearDown(() async {
      await EngineManager().disposeAll();
      service.dispose();
    });

    /// 注册一个返回指定状态的 MT 引擎并切过去
    Future<void> loadWith(Map<String, dynamic> status) async {
      service.engineManager.registerMTEngine(
        'test_npu_status',
        () => _StatusMt(status),
      );
      await service.switchMTEngine('test_npu_status');
    }

    test('未加载引擎时 NPU 状态为 null，文案说明原因', () {
      expect(service.mtNpuStatus, isNull);
      expect(service.mtNpuStatusLine(), contains('未加载'));
    });

    test('CPU 模式：状态为 notRequested，文案提示如何切换', () async {
      await loadWith({
        'npuStatus': 'notRequested',
        'tokensPerSecond': 6.5,
        'inferenceCount': 4,
      });
      expect(service.mtNpuStatus, MtNpuStatus.notRequested);
      final line = service.mtNpuStatusLine();
      expect(line, contains('CPU 模式'));
      expect(line, contains('6.5 token/s'));
      expect(line, contains('4 次采样'));
    });

    test('NPU 运行中：状态 active，文案给出真实速度', () async {
      await loadWith({
        'npuStatus': 'active',
        'tokensPerSecond': 11.2,
        'inferenceCount': 9,
      });
      expect(service.mtNpuStatus, MtNpuStatus.active);
      expect(service.mtNpuStatusLine(), contains('11.2 token/s'));
    });

    test('疑似回落：文案必须是「疑似」而不是「确认」，且带速度数字', () async {
      await loadWith({
        'npuStatus': 'suspectedFallback',
        'tokensPerSecond': 5.1,
        'inferenceCount': 7,
      });
      expect(service.mtNpuStatus, MtNpuStatus.suspectedFallback);
      final line = service.mtNpuStatusLine();
      expect(line, contains('疑似'));
      expect(line, contains('5.1 token/s'));
      expect(line, isNot(contains('已确认')));
    });

    test('加载失败回退：状态 fallback，带出回退原因', () async {
      await loadWith({
        'npuStatus': 'fallback',
        'tokensPerSecond': null,
        'inferenceCount': 0,
        'computeFallbackReason': '未枚举到 Hexagon HTP 设备',
      });
      expect(service.mtNpuStatus, MtNpuStatus.fallback);
      final line = service.mtNpuStatusLine();
      expect(line, contains('已回退 CPU'));
      expect(line, contains('未枚举到 Hexagon HTP 设备'));
    });

    test('未知状态字符串按 null 处理，不抛异常', () async {
      await loadWith({
        'npuStatus': 'deletedStatus',
        'tokensPerSecond': 1.0,
        'inferenceCount': 1,
      });
      expect(service.mtNpuStatus, isNull);
      expect(service.mtNpuStatusLine(), contains('未加载'));
    });
  });

  group('主界面 NPU 监控卡片', () {
    testWidgets('卡片存在且带结论文案与刷新入口', (tester) async {
      final service = TranslationService();
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pump();
      expect(find.text('NPU 运行监控'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('npu-monitor-conclusion')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('npu-monitor-refresh')),
        findsOneWidget,
      );
      // 未加载引擎时必须是灰色「无法判定」，不能误报成绿色「运行中」
      final conclusion = tester.widget<Text>(
        find.byKey(const ValueKey<String>('npu-monitor-conclusion')),
      );
      expect(conclusion.data, contains('未加载'));
      expect(conclusion.style?.color, Colors.grey);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await EngineManager().disposeAll();
      service.dispose();
    });
  });
}