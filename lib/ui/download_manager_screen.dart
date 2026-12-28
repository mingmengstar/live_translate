/// 下载管理页（v0.21.0）
///
/// 用户诉求原文：「做一个下载管理，就是想要什么，它可以同时下载，然后后台下载」。
///
/// 这一页就是那个「下载管理」：
/// - **队列**：每个包一行，带真实字节进度、速度、剩余时间；
/// - **并发**：最多 2 个包同时下（其余排队），不再「一次只能下一个」；
/// - **后台**：页面只是订阅者，返回 / 切 App / 锁屏都不影响下载
///   （前台服务保活，见 `DownloadForegroundService`）；
/// - **断点续传**：取消 / 失败的任务保留 `.part`，点「继续」接着下；
/// - **下载源**：官方 / 自动 / 优先镜像 三档，专门解决
///   `Failed host lookup: 'huggingface.co'` 这类 DNS 被掐的网络。
library live_translate.ui.download_manager_screen;

import 'package:flutter/material.dart';

import 'package:live_translate/core/model/download_manager.dart';
import 'package:live_translate/core/model/model_mirror.dart';
import 'package:live_translate/core/service/app_settings.dart';
import 'package:live_translate/core/theme/app_theme.dart';

class DownloadManagerScreen extends StatefulWidget {
  const DownloadManagerScreen({
    super.key,
    this.embedInTab = false,
    this.onOpenModelImport,
  });

  /// v0.33.0：作为「下载」Tab 嵌入时，隐藏 AppBar 的返回按钮。
  final bool embedInTab;

  /// 「模型管理」入口（v0.34.0）。
  ///
  /// 用户要求把首页右上角的下载小图标挪到下载 Tab，这个回调由
  /// `HomeScreen` 注入；为 null 时不渲染按钮（独立打开本页的场景）。
  final Future<void> Function()? onOpenModelImport;

  @override
  State<DownloadManagerScreen> createState() => _DownloadManagerScreenState();
}

/// 下载 Tab（v0.33.0，v0.34.0 加入「模型管理」入口）
///
/// 底部导航的「下载」页。用户要求把原首页右上角的「下载小图标」
/// （模型管理与导入入口）挪到这里，所以这个 Tab 除了下载队列，
/// 还负责把用户带到「模型管理」页去挑要下的模型。
class DownloadTab extends StatelessWidget {
  const DownloadTab({super.key, this.onOpenModelImport});

  /// 打开「模型管理 / 导入」页。为 null 时不显示该入口。
  final Future<void> Function()? onOpenModelImport;

  @override
  Widget build(BuildContext context) {
    return DownloadManagerScreen(
      embedInTab: true,
      onOpenModelImport: onOpenModelImport,
    );
  }
}

class _DownloadManagerScreenState extends State<DownloadManagerScreen> {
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
    final colors = appColorsOf(context);
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      appBar: AppBar(
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        elevation: 0,
        automaticallyImplyLeading: !widget.embedInTab,
        title: const Text('下载管理'),
        actions: [
          // 「模型管理」入口（v0.34.0 从首页标题行迁入）
          if (widget.onOpenModelImport != null)
            IconButton(
              key: const ValueKey<String>('open-model-import'),
              onPressed: () => widget.onOpenModelImport!(),
              tooltip: '模型管理与导入',
              icon: Icon(
                Icons.cloud_download_outlined,
                size: 20,
                color: colors.textSecondary,
              ),
            ),
          ListenableBuilder(
            listenable: DownloadManager.instance,
            builder: (context, _) {
              final manager = DownloadManager.instance;
              if (manager.tasks.isEmpty) return const SizedBox.shrink();
              return TextButton(
                onPressed: () => manager.clearFinished(),
                child: Text(
                  '清理已完成',
                  style: TextStyle(color: colors.textSecondary, fontSize: 12),
                ),
              );
            },
          ),
        ],
      ),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: DownloadManager.instance,
          builder: (context, _) {
            final manager = DownloadManager.instance;
            final tasks = manager.tasks;
            return ListView(
              padding: const EdgeInsets.all(16),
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
                const SizedBox(height: 20),
              ],
            );
          },
        ),
      ),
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
    } else if (manager.tasks.any((t) => t.state == DownloadTaskState.completed)) {
      accent = Colors.greenAccent;
      title = '下载已完成';
      subtitle = '模型文件已就位，可以回到「模型管理」切换引擎。';
    } else {
      accent = Colors.grey;
      title = '当前没有下载任务';
      subtitle = '去「模型管理」选择要下载的模型，下载会出现在这里。';
    }

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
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
            style: TextStyle(color: colors.textMuted, fontSize: 11, height: 1.6),
          ),
        ],
      ),
    );
  }

  /// 并发数选择（v0.22.0）
  ///
  /// ## 为什么必须让用户能调
  ///
  /// 真机反馈原话：「能不能改一下就是同时下载多个模型或者其他的组件」。
  /// 旧版并发写死为 2，而 ASR / VAD / MT 是三条独立通道 —— 三个都点时
  /// 永远有一个在排队，用户看到的就是「同时点了却没同时下」。
  ///
  /// 默认 3（三通道各一个），可调 1~4。不开放更大值：移动网络总带宽
  /// 有限，连接越多互相拖慢越明显，弱网上还容易集体超时。
  Widget _buildConcurrencyCard() {
    final colors = appColorsOf(context);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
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
            style: TextStyle(color: colors.textMuted, fontSize: 11, height: 1.6),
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
                        color: selected ? colors.textPrimary : colors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                    selected: selected,
                    onSelected: (_) =>
                        DownloadManager.instance.setMaxConcurrent(n),
                    selectedColor:
                        Colors.lightBlueAccent.withValues(alpha: 0.3),
                    backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
                    side: BorderSide(
                      color: selected ? Colors.lightBlueAccent : colors.divider,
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
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.public_rounded, size: 18, color: Colors.tealAccent),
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
            style: TextStyle(color: colors.textMuted, fontSize: 11, height: 1.6),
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
                    color: selected ? colors.textPrimary : colors.textSecondary,
                    fontSize: 12,
                  ),
                ),
                selected: selected,
                onSelected: (_) => _setMirror(m.$1),
                selectedColor: Colors.teal.withValues(alpha: 0.35),
                backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
                side: BorderSide(
                  color: selected ? Colors.tealAccent : colors.divider,
                ),
              );
            }).toList(),
          ),
          const SizedBox(height: 8),
          Text(
            modes.firstWhere((m) => m.$1 == _mirror).$3,
            style: TextStyle(color: colors.textMuted, fontSize: 10, height: 1.5),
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
        color: Theme.of(context).cardColor,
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
            '在「模型管理」点任意「下载并安装」后，任务会出现在这里，\n'
            '并且支持同时下载、后台下载、断点续传。',
            textAlign: TextAlign.center,
            style: TextStyle(color: colors.textMuted, fontSize: 11, height: 1.6),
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
        color: Theme.of(context).cardColor,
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
                    color: appColorsOf(context).textPrimary,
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
              backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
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
              if (task.state == DownloadTaskState.completed ||
                  task.canResume)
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