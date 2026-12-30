/// 实时性能埋点（**临时诊断设施**）
///
/// ## 这个文件解决什么问题
///
/// HANDOVER P0-1 有一条硬约束：**性能参数必须先测后改**。
/// 用户报「反应太慢、根本达不到实时」，但在此之前项目里
/// `nCtx=2048` / `maxTokens=160` / `nThreads=4` / ASR 端点参数
/// **没有任何一个被实测过**。没有数据就调参，只会把「慢」换成「丢字」。
///
/// 所以先要有三组真实数字：
///
/// 1. 单次 MT 推理的**首 token 延迟** + **总耗时**；
/// 2. ASR 中间结果的**推送频率**（每秒几次 / 相邻间隔）；
/// 3. 翻译待办队列的**排队等待**与**积压覆盖次数**。
///
/// 本类只负责「记录 + 格式化成人类可读的一行」，不参与任何业务决策。
/// 它是临时设施：拿到真机数据、确定优化方向后，可以连同
/// `TranslationService` 里的调用点一起整段删除。
library live_translate.core.service.translation_perf_stats;

/// 翻译链路性能统计
///
/// 所有字段都是**累计值**，由 `TranslationService` 在真实链路里写入。
/// 只保留最近 10 个 ASR 间隔做滑动平均，避免内存随时间增长。
class TranslationPerfStats {
  // ---------------------------------------------------------------------------
  // ASR
  // ---------------------------------------------------------------------------

  /// ASR 结果回调次数（含中间结果与定稿）
  int asrResultCount = 0;

  /// 最近一次 ASR 结果与上一次的间隔（ms）
  int? lastAsrIntervalMs;

  /// 最近若干次的平均间隔（ms）
  int? avgAsrIntervalMs;

  final List<int> _asrIntervals = <int>[];
  int? _lastAsrAtMs;

  // ---------------------------------------------------------------------------
  // MT
  // ---------------------------------------------------------------------------

  /// 完成的 MT 推理次数（只统计真正跑完、拿到结果的）
  int mtCompletedRuns = 0;

  /// 最近一次首 token 延迟（ms）
  int? lastFirstTokenMs;

  /// 首 token 平均延迟（ms）
  int? avgFirstTokenMs;

  int _firstTokenSumMs = 0;
  int _firstTokenSamples = 0;

  /// 最近一次推理总耗时（ms）
  int? lastTotalMs;

  /// 平均总耗时（ms）
  int? avgTotalMs;

  /// 峰值总耗时（ms）
  int? maxTotalMs;

  int _totalSumMs = 0;

  /// 最近一次翻译的原文长度（字符数）
  int lastTextLength = 0;

  /// 最近一次翻译是否为定稿
  bool lastWasFinal = false;

  // ---------------------------------------------------------------------------
  // 队列（单飞调度）
  // ---------------------------------------------------------------------------

  /// `_enqueueTranslation` 被调用的总次数
  int enqueueCount = 0;

  /// 入队时 MT 正在跑或已有待办 → 说明「来晚了、要等」
  int queueBusyEnqueues = 0;

  /// 入队时 MT 正在跑**且**待办槽位已有内容 → 待办被再次覆盖（真正积压）
  int queueOverwrites = 0;

  /// 最近一次从入队到真正开始推理的等待（ms）
  int? lastQueueWaitMs;

  // ---------------------------------------------------------------------------
  // v0.40.0：验收指标
  // ---------------------------------------------------------------------------

  /// 已定稿的句子总数
  int finalizedSentences = 0;

  /// 其中「完整句」的数量（不以助词结尾 / 含句末标点）
  int completeSentences = 0;

  /// 静默重译发起的次数
  int refineAttempts = 0;

  /// 静默重译成功替换草稿的次数（草稿替换成功）
  int refineReplacements = 0;

  /// 端到端延迟样本（ms）：首字 ASR → 对应译文首字
  final List<int> _e2eLatencies = <int>[];

  /// 最近一次端到端延迟（ms）
  int? lastE2eMs;

  /// 排队等待峰值（ms）
  int? maxQueueWaitMs;

  // ---------------------------------------------------------------------------
  // 记录入口
  // ---------------------------------------------------------------------------

  /// 记录一次 ASR 结果（[nowMs] 用 `DateTime.now().millisecondsSinceEpoch`）
  void recordAsrResult(int nowMs) {
    asrResultCount++;
    final prev = _lastAsrAtMs;
    if (prev != null) {
      final interval = nowMs - prev;
      if (interval >= 0) {
        lastAsrIntervalMs = interval;
        _asrIntervals.add(interval);
        if (_asrIntervals.length > 10) _asrIntervals.removeAt(0);
        var sum = 0;
        for (final v in _asrIntervals) {
          sum += v;
        }
        avgAsrIntervalMs = sum ~/ _asrIntervals.length;
      }
    }
    _lastAsrAtMs = nowMs;
  }

  /// ASR 推送频率（次/秒）；没有两次以上样本时为 null
  double? get asrPerSecond {
    final avg = avgAsrIntervalMs;
    if (avg == null || avg <= 0) return null;
    return 1000 / avg;
  }

  /// 记录一次 MT 首 token 延迟
  void recordMtFirstToken({required int firstTokenMs}) {
    lastFirstTokenMs = firstTokenMs;
    _firstTokenSumMs += firstTokenMs;
    _firstTokenSamples++;
    avgFirstTokenMs = _firstTokenSumMs ~/ _firstTokenSamples;
  }

  /// 记录一次完整的 MT 推理
  void recordMtCompleted({
    required int totalMs,
    int? firstTokenMs,
    required int textLength,
    required bool isFinal,
  }) {
    mtCompletedRuns++;
    lastTotalMs = totalMs;
    lastTextLength = textLength;
    lastWasFinal = isFinal;
    _totalSumMs += totalMs;
    avgTotalMs = _totalSumMs ~/ mtCompletedRuns;
    if (maxTotalMs == null || totalMs > maxTotalMs!) {
      maxTotalMs = totalMs;
    }
    if (firstTokenMs != null) {
      recordMtFirstToken(firstTokenMs: firstTokenMs);
    }
  }

  /// 记录一次入队
  void recordEnqueue({
    required bool mtRunning,
    required bool pendingExists,
  }) {
    enqueueCount++;
    if (mtRunning || pendingExists) queueBusyEnqueues++;
    if (mtRunning && pendingExists) queueOverwrites++;
  }

  /// 记录一次排队等待
  void recordQueueWait(int waitMs) {
    lastQueueWaitMs = waitMs;
    if (maxQueueWaitMs == null || waitMs > maxQueueWaitMs!) {
      maxQueueWaitMs = waitMs;
    }
    // v0.31.0：滑动窗口（最近 8 次），供「高压力自适应降级」读取。
    // 单次毛刺不代表持续积压，滑动平均才反映真实趋势。
    _queueWaits.add(waitMs);
    if (_queueWaits.length > 8) _queueWaits.removeAt(0);
    var sum = 0;
    for (final v in _queueWaits) {
      sum += v;
    }
    avgQueueWaitMsRecent = sum ~/ _queueWaits.length;
  }

  /// 最近 8 次排队等待的滑动平均（ms）；不足样本时为 null（v0.31.0）
  int? avgQueueWaitMsRecent;
  final List<int> _queueWaits = [];

  /// 记录一句定稿（v0.40.0）
  void recordSentenceFinalized({required bool complete}) {
    finalizedSentences++;
    if (complete) completeSentences++;
  }

  /// 记录一次静默重译发起（v0.40.0）
  void recordRefineStart() {
    refineAttempts++;
  }

  /// 记录一次静默重译成功替换草稿（v0.40.0）
  void recordRefineReplaced() {
    refineReplacements++;
  }

  /// 记录一次端到端延迟（ms）
  void recordE2e(int ms) {
    if (ms < 0) return;
    lastE2eMs = ms;
    _e2eLatencies.add(ms);
    if (_e2eLatencies.length > 200) _e2eLatencies.removeAt(0);
  }

  /// 端到端延迟中位数（ms）；无样本时为 null
  int? get e2eMedianMs {
    if (_e2eLatencies.isEmpty) return null;
    final sorted = List<int>.from(_e2eLatencies)..sort();
    return sorted[sorted.length ~/ 2];
  }

  /// 完整句比例（0~1）；无定稿时为 null
  double? get completeSentenceRatio {
    if (finalizedSentences == 0) return null;
    return completeSentences / finalizedSentences;
  }

  /// 草稿替换成功率（0~1）；无重译时为 null
  double? get refineSuccessRate {
    if (refineAttempts == 0) return null;
    return refineReplacements / refineAttempts;
  }

  // ---------------------------------------------------------------------------
  // 展示格式
  // ---------------------------------------------------------------------------

  String get asrSummary {
    if (asrResultCount == 0) return '等待语音…';
    final rate = asrPerSecond;
    final rateText = rate == null ? '—' : '${rate.toStringAsFixed(1)} 次/秒';
    return '$asrResultCount 次 · $rateText · 最近间隔 ${lastAsrIntervalMs ?? '—'}ms';
  }

  String get firstTokenSummary {
    if (lastFirstTokenMs == null) return '未测到';
    return '最近 ${lastFirstTokenMs}ms · 平均 ${avgFirstTokenMs ?? '—'}ms';
  }

  String get totalSummary {
    if (lastTotalMs == null) return '未测到';
    return '最近 ${lastTotalMs}ms · 平均 ${avgTotalMs ?? '—'}ms · '
        '峰值 ${maxTotalMs ?? '—'}ms（$mtCompletedRuns 次，'
        '末次 $lastTextLength 字${lastWasFinal ? '，定稿' : '，中间态'}）';
  }

  String get queueSummary {
    if (lastQueueWaitMs == null) return '未测到';
    return '最近排队 ${lastQueueWaitMs}ms · 峰值 ${maxQueueWaitMs ?? '—'}ms';
  }

  String get backlogSummary =>
      '入队 $enqueueCount · 忙时入队 $queueBusyEnqueues · '
      '待办覆盖 $queueOverwrites';

  /// 一行完整摘要（复制到聊天里用）
  /// 验收摘要（v0.40.0）：延迟中位数 / 完整句比例 / 草稿替换成功率
  String get acceptanceSummary {
    final e2e = e2eMedianMs == null ? '—' : '${e2eMedianMs}ms';
    final complete = completeSentenceRatio == null
        ? '—'
        : '${(completeSentenceRatio! * 100).toStringAsFixed(0)}%';
    final refine = refineSuccessRate == null
        ? '—'
        : '${(refineSuccessRate! * 100).toStringAsFixed(0)}%';
    return '端到端中位数[$e2e] 完整句比例[$complete] '        '草稿替换成功率[$refine]';
  }

  String get oneLine =>
      'ASR[$asrSummary] MT首字[$firstTokenSummary] MT总耗时[$totalSummary] '
      '队列[$queueSummary] 积压[$backlogSummary] 验收[$acceptanceSummary]';

  /// 清零全部统计
  void reset() {
    asrResultCount = 0;
    lastAsrIntervalMs = null;
    avgAsrIntervalMs = null;
    _asrIntervals.clear();
    _lastAsrAtMs = null;

    mtCompletedRuns = 0;
    lastFirstTokenMs = null;
    avgFirstTokenMs = null;
    _firstTokenSumMs = 0;
    _firstTokenSamples = 0;
    lastTotalMs = null;
    avgTotalMs = null;
    maxTotalMs = null;
    _totalSumMs = 0;
    lastTextLength = 0;
    lastWasFinal = false;

    enqueueCount = 0;
    queueBusyEnqueues = 0;
    queueOverwrites = 0;
    lastQueueWaitMs = null;
    maxQueueWaitMs = null;
    // v0.31.0：自适应降级的滑动窗口也要清
    avgQueueWaitMsRecent = null;
    _queueWaits.clear();

    // v0.40.0 验收指标
    finalizedSentences = 0;
    completeSentences = 0;
    refineAttempts = 0;
    refineReplacements = 0;
    _e2eLatencies.clear();
    lastE2eMs = null;
  }
}
