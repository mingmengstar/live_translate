/// 下载队列面板（v0.35.0）
///
/// ## 这个文件为什么存在
///
/// v0.34.0 时「下载管理」和「模型管理」是两个各自独立的页面：
/// - 底部导航「下载」Tab 里是 `DownloadManagerScreen`（队列 / 并发 / 下载源）；
/// - 「下载」Tab 右上角还有一个下载图标，点进去是 `ModelImportScreen`
///   （模型状态 / 三张下载卡 / 目录 / 文件清单）。
///
/// 两个入口都是「下载」，用户反馈这是重复的：
/// 「这个底栏是下载嘛，你又有一个下载的小标在那里，那不就是冲突了吗？
///   我想的是把它两个整合在一起，做成一个栏」。
///
/// 所以 v0.35.0 把这两页合成一页：`ModelImportScreen`（模型管理）作为
/// 主体，本文件提供的那几块卡片（概览 / 并发 / 下载源 / 任务列表）
/// 直接内嵌在它下面。本文件不再自带 Scaffold，只输出可内嵌的卡片列表。
library live_translate.ui.download_queue_panel;

import 'package:flutter/material.dart';

import 'package:live_translate/core/model/download_manager.dart';
import 'package:live_translate/core/model/model_mirror.dart';
import 'package:live_translate/core/service/app_settings.dart';
import 'package:live_translate/core/theme/app_theme.dart';

/// 下载队列面板
///
/// 内嵌用：输出「概览 + 并发 + 下载源 + 任务列表」这一组卡片，
/// 供 `ModelImportScreen`（合并后的下载 Tab）在模型卡片之后渲染。
class DownloadQueuePanel extends StatefulWidget {
  const DownloadQueuePanel({super.key});

  @override
  State<DownloadQueuePanel> createState() => _DownloadQueuePanelState();
}

class _DownloadQueuePanelState extends State<DownloadQueuePanel> {
  DownloadMirrorMode _mirror = AppSettingsStore.instance.downloadMirror;

  @override
  void initState() {
    super.initState();
    DownloadManager.instance.load();
    _restoreMirror();
  }

  /// 冷启动直接进本页时，AppSettingsStore 可能还没 load 过 ——
  /// 那样读到的是默认值，用户上次选的「优先镜像」会被吞掉。
  Future<void> _restoreMirror() async {
    await AppSettingsStore.instance.load();
    if (!mounted) return;
    setState(() => _mirror = AppSettingsStore.instance.downloadMirror);
    DownloadManager.instance.setMirrorMode(_mirror);
  }

  Future<void> _setMirror(DownloadMirrorMode mode) async {
    setState(() => _mirror = mode);
    await AppSettingsStore.instance.saveDownloadMirror(mode);
    DownloadManager.instance.setMirrorMode(mode);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: DownloadManager.instance,
      builder: (context, _) {
        final manager = DownloadManager.instance;
        final tasks = manager.tasks;
        return Column(
          // stretch：内嵌在 ListView 里时卡片必须撑满宽度，
          // 用 start 会让卡片按内容收缩，右侧留白很难看。
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildSummaryCard(manager),
            const SizedBox(height: 14),
            _buildConcurrencyCard(),
            const SizedBox(height: 14),
            _buildMirrorCard(),
            const SizedBox(height: 14),
            if (tasks.isEmpty)
              _buildEmptyCard()
            else
              ...tasks.map(_buildTaskCard),
          ],
        );
      },
    );
  }

  /// 顶部概览：一句话说清「现在在干什么」
  Widget _buildSummaryCard(DownloadManager manager) {
    final colors = appColorsOf(context);
    final running = manager.tasks
        .where((t) => t.state == DownloadTaskState.running)
        .length;
    final queued =
        manager.tasks.where((t) => t.state == DownloadTaskState.queued).length;
    final String title;
    final String subtitle;
    final Color accent;
    if (running > 0) {
      accent = Colors.blue;
      title = '正在下载 $running 个任务';
      subtitle = queued > 0
          ? '另有 $queued 个排队中。可以切到别的 App 或锁屏，下载会在后台继续。'
          : '可以切到别的 App 或锁屏，下载会在后台继续。';
    } else if (queued > 0) {
      accent = Colors.blue;
      title = '$queued 个任务排队中';
      subtitle = '马上开始';
    } else if (manager.tasks
        .any((t) => t.state == DownloadTaskState.completed)) {
      accent = Colors.greenAccent;
      title = '下载已完成';
      subtitle = '模型文件已就位，可以回到上面的卡片切换引擎。';
    } else {
      accent = Colors.grey;
      title = '当前没有下载任务';
      subtitle = '在上面选好要下的模型，点「下载并安装」后任务会出现在这里。';
    }

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: accent.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.download_rounded, size: 18, color: accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: accent,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            subtitle,
            style: TextStyle(
                color: colors.textMuted, fontSize: 11, height: 1.6),
          ),
        ],
      ),
    );
  }

  /// 并发数选择
  ///
  /// 默认 3（三通道各一个），可调 1~4。不开放更大值：移动网络总带宽有限，
  /// 连接越多互相拖慢越明显，弱网上还容易集体超时。
  Widget _buildConcurrencyCard() {
    final colors = appColorsOf(context);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.stacked_line_chart_rounded,
                  size: 18, color: Colors.lightBlueAccent),
              const SizedBox(width: 8),
              Text(
                '同时下载',
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '同时下载的任务数。默认 3，正好让识别 / VAD / 翻译模型一起下；'
            '网络较慢时调小可减少互相抢带宽。',
            style: TextStyle(
                color: colors.textMuted, fontSize: 11, height: 1.6),
          ),
          const SizedBox(height: 10),
          ListenableBuilder(
            listenable: DownloadManager.instance,
            builder: (context, _) {
              final current = DownloadManager.instance.maxConcurrent;
              return Wrap(
                spacing: 8,
                runSpacing: 8,
                children: DownloadManager.concurrencyOptions.map((n) {
                  final selected = n == current;
                  return ChoiceChip(
                    key: ValueKey<String>('download-concurrency-$n'),
                    label: Text(
                      '$n 个',
                      style: TextStyle(
                        color: selected
                            ? colors.textPrimary
                            : colors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                    selected: selected,
                    onSelected: (_) =>
                        DownloadManager.instance.setMaxConcurrent(n),
                    selectedColor:
                        Colors.lightBlueAccent.withValues(alpha: 0.3),
                    backgroundColor:
                        Theme.of(context).colorScheme.surfaceContainerHighest,
                    side: BorderSide(
                      color: selected
                          ? Colors.lightBlueAccent
                          : colors.divider,
                    ),
                  );
                }).toList(),
              );
            },
          ),
        ],
      ),
    );
  }

  /// 下载源选择（解决 huggingface.co DNS 被掐）
  Widget _buildMirrorCard() {
    final colors = appColorsOf(context);
    const modes = [
      (DownloadMirrorMode.auto, '自动', '先用官方源，失败自动换镜像'),
      (DownloadMirrorMode.mirrorFirst, '优先镜像', '直接走 hf-mirror.com，适合官方源打不开'),
      (DownloadMirrorMode.officialOnly, '只用官方', '不换镜像，排查问题时用'),
    ];
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.public_rounded, size: 18, color: Colors.tealAccent),
              const SizedBox(width: 8),
              Text(
                '下载源',
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '模型都托管在 huggingface.co。如果你的网络解析不了这个域名，'
            '选「优先镜像」即可走 hf-mirror.com。',
            style: TextStyle(
                color: colors.textMuted, fontSize: 11, height: 1.6),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: modes.map((m) {
              final selected = m.$1 == _mirror;
              return ChoiceChip(
                label: Text(
                  m.$2,
                  style: TextStyle(
                    color:
                        selected ? colors.textPrimary : colors.textSecondary,
                    fontSize: 12,
                  ),
                ),
                selected: selected,
                onSelected: (_) => _setMirror(m.$1),
                selectedColor: Colors.teal.withValues(alpha: 0.35),
                backgroundColor:
                    Theme.of(context).colorScheme.surfaceContainerHighest,
                side: BorderSide(
                  color: selected ? Colors.tealAccent : colors.divider,
                ),
              );
            }).toList(),
          ),
          const SizedBox(height: 8),
          Text(
            modes.firstWhere((m) => m.$1 == _mirror).$3,
            style:
                TextStyle(color: colors.textMuted, fontSize: 10, height: 1.5),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyCard() {
    final colors = appColorsOf(context);
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: colors.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.divider),
      ),
      child: Column(
        children: [
          Icon(Icons.inbox_rounded, size: 36, color: colors.textMuted),
          const SizedBox(height: 10),
          Text(
            '还没有下载任务',
            style: TextStyle(color: colors.textSecondary, fontSize: 13),
          ),
          const SizedBox(height: 6),
          Text(
            '在上面点任意「下载并安装」后，任务会出现在这里，\n'
            '并且支持同时下载、后台下载、断点续传。',
            textAlign: TextAlign.center,
            style: TextStyle(
                color: colors.textMuted, fontSize: 11, height: 1.6),
          ),
        ],
      ),
    );
  }

  Widget _buildTaskCard(DownloadTask task) {
    final colors = appColorsOf(context);
    final accent = switch (task.state) {
      DownloadTaskState.completed => Colors.greenAccent,
      DownloadTaskState.failed => Colors.redAccent,
      DownloadTaskState.cancelled => Colors.orangeAccent,
      DownloadTaskState.running => Colors.blue,
      DownloadTaskState.queued => Colors.grey,
    };
    final manager = DownloadManager.instance;
    final statusText = switch (task.state) {
      DownloadTaskState.queued => '排队中',
      DownloadTaskState.running =>
        '正在下载 ${task.currentFileName ?? ''}'.trim(),
      DownloadTaskState.completed => '已完成',
      DownloadTaskState.failed => '下载失败',
      DownloadTaskState.cancelled => '已暂停（已下载部分会保留）',
    };

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: accent.withValues(alpha: 0.28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  task.label,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                '${task.percent}%',
                style: TextStyle(
                  color: accent,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            statusText,
            style: TextStyle(color: accent, fontSize: 11),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: task.fraction,
              minHeight: 6,
              backgroundColor:
                  Theme.of(context).colorScheme.surfaceContainerHighest,
              valueColor: AlwaysStoppedAnimation<Color>(accent),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 10,
            runSpacing: 2,
            children: [
              Text(
                task.sizeLine,
                style: TextStyle(
                  color: colors.textMuted,
                  fontSize: 10,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              if (task.speedLabel.isNotEmpty)
                Text(
                  task.speedLabel,
                  style: TextStyle(color: colors.textMuted, fontSize: 10),
                ),
              if (task.remainingLabel.isNotEmpty)
                Text(
                  task.remainingLabel,
                  style: TextStyle(color: colors.textMuted, fontSize: 10),
                ),
              if (task.fileCount > 0 && task.state == DownloadTaskState.running)
                Text(
                  '文件 ${task.fileIndex}/${task.fileCount}',
                  style: TextStyle(color: colors.textMuted, fontSize: 10),
                ),
            ],
          ),
          if (task.error != null) ...[
            const SizedBox(height: 8),
            Text(
              task.error!,
              style: TextStyle(
                color: task.state == DownloadTaskState.failed
                    ? Colors.redAccent
                    : colors.textMuted,
                fontSize: 10,
                height: 1.5,
              ),
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              if (task.state == DownloadTaskState.running ||
                  task.state == DownloadTaskState.queued)
                OutlinedButton.icon(
                  onPressed: () => manager.cancel(task.packId),
                  icon: const Icon(Icons.pause_rounded, size: 16),
                  label: const Text('暂停', style: TextStyle(fontSize: 12)),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.orangeAccent,
                    side: BorderSide(
                      color: Colors.orangeAccent.withValues(alpha: 0.4),
                    ),
                  ),
                ),
              if (task.canResume)
                FilledButton.icon(
                  onPressed: () => manager.resume(task.packId),
                  icon: const Icon(Icons.play_arrow_rounded, size: 16),
                  label: const Text('继续', style: TextStyle(fontSize: 12)),
                  style: FilledButton.styleFrom(backgroundColor: Colors.blue),
                ),
              const SizedBox(width: 8),
              if (task.state == DownloadTaskState.completed || task.canResume)
                TextButton(
                  onPressed: () => manager.remove(task.packId),
                  child: Text(
                    '移除',
                    style: TextStyle(color: colors.textMuted, fontSize: 12),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
