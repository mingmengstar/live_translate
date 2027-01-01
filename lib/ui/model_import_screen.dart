/// 模型管理 / 导入 / 按需下载页
///
/// 本页提供三条互补的路径：
/// 1. **按需下载**：识别 / VAD / 翻译三张独立卡片，各自一个按钮，
///    体积差三个数量级（165MB~340MB / 324KB~628KB / 1.0~1.1GB），
///    不应强迫用户为了补 324KB 而点一个 1.4GB 的按钮；
/// 2. **自由目录**：模型目录不再固定，用户可选任意文件夹（含 SD 卡 / 下载目录）；
/// 3. **手动放置**：给习惯 ADB / 文件管理器的用户保留说明。
///
/// 所有进度条都绑定真实字节数，不做假动画。
library live_translate.ui.model_import_screen;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import 'package:live_translate/core/audio/vad/vad_types.dart';
import 'package:live_translate/core/model/download_manager.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/model/model_storage.dart';
import 'package:live_translate/core/service/app_settings.dart';
import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/core/theme/app_theme.dart';
import 'package:live_translate/ui/download_queue_panel.dart';
import 'package:live_translate/ui/widgets/floating_select.dart';

class ModelImportScreen extends StatefulWidget {
  const ModelImportScreen({super.key, this.embedded = false, this.topInset = 0});

  /// v0.35.0：作为底部导航「下载」Tab 嵌入时为 true。
  ///
  /// 嵌入时不再套自己的 Scaffold / AppBar —— 外框由 HomeScreen 提供，
  /// 否则会在 Tab 里多出一条标题栏。
  final bool embedded;

  /// v0.36.0：外部毛玻璃顶栏的高度。滚动内容顶部让出这么多，
  /// 首屏不被玻璃条盖住，滚动时内容能从玻璃条背后经过。
  final double topInset;

  @override
  State<ModelImportScreen> createState() => _ModelImportScreenState();
}

class _ModelImportScreenState extends State<ModelImportScreen> {
  ModelStatus? _status;
  bool _loading = true;

  /// v0.36.0：模型下载卡片（ASR / VAD / MT）收进一个可折叠栏，
  /// 默认收起（用户要求「点一下，下面会展示有什么模型」）。
  bool _modelsExpanded = false;

  /// v0.40.2：「移除模型」折叠栏的状态
  bool _removeExpanded = false;
  bool _removing = false;

  /// 模型目录里当前已下载的全部文件（含大小）
  List<DownloadedModelFile> _modelFiles = const [];

  /// 在「移除模型」列表里勾选的文件名集合
  final Set<String> _selectedForRemoval = <String>{};

  /// 当前选择的识别模型语种
  AsrModelVariant _variant = AsrModelVariant.zhEn;

  /// 当前选择的识别**引擎**（v0.20.0）
  ///
  /// 与 `_variant` 是两层：引擎决定用哪个 recognizer，语种只在流式引擎下
  /// 才需要选（离线引擎的权重是固定的多语种）。
  String _asrEngineId = ModelCatalog.streamingEngineId;

  /// 当前选择的翻译模型
  MtModelVariant _mtVariant = MtModelVariant.hyMt3StreamRevise;

  /// 是否附带 VAD
  bool _withVad = true;

  /// 下载哪个 VAD 后端（Silero / Ten）
  VadBackend _vadBackend = AppSettingsStore.defaultVadBackend;

  /// 队列区域的滚动锚点（v0.35.0：点 SnackBar 的「查看」滚到这里）
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _queueKey = GlobalKey();

  /// 滚到内嵌的下载队列区域
  void _scrollToQueue() {
    final ctx = _queueKey.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeOutCubic,
      alignment: 0.08,
    );
  }

  /// v0.21.0：下载状态全部来自全局 [DownloadManager]（单例）
  ///
  /// 页面不再自己持有 ModelLoader —— 那是「离开页面下载就断」的根因。
  final DownloadManager _downloads = DownloadManager.instance;

  @override
  void initState() {
    super.initState();
    // 恢复上次选择的模型组合（幂等，失败保持默认值）
    _restoreSelection();
    _refresh();
    // 订阅队列状态：进度变化会重建本页
    _downloads.addListener(_onDownloadsChanged);
    unawaited(_downloads.load());
    _downloads.setMirrorMode(AppSettingsStore.instance.downloadMirror);
  }

  void _onDownloadsChanged() {
    if (!mounted) return;
    setState(() {});
    _maybeReloadEngines();
  }

  /// 下载刚完成时热切换引擎（v0.21.0）
  ///
  /// ## 为什么不再在本页监听下载流
  ///
  /// 旧实现在下载流的 `onDone` 里调 `reloadEngines()`，现在下载跑在
  /// 全局队列里（页面销毁也不停），`onDone` 不再属于本页。
  /// 改成读 `DownloadManager` 里的「待热切换」标记：谁看到谁做，
  /// 做完 `consumeReloadPending()` 清标记，不会重复触发。
  Future<void> _maybeReloadEngines() async {
    if (!_downloads.consumeReloadPending()) return;
    // 刷新文件清单（模型目录里刚多出新文件）
    await _refresh();
    if (!mounted) return;
    await _reloadEnginesAfterDownload();
  }

  /// 从持久化恢复「上次选了哪个语种 / 哪个翻译模型 / 要不要 VAD」
  ///
  /// 不恢复的话，用户每次进来都得从默认值重新选一遍 ——
  /// 而下载 4.3GB 的 7B 模型显然不是「随手点一下」的操作。
  Future<void> _restoreSelection() async {
    final store = AppSettingsStore.instance;
    await store.load();
    if (!mounted) return;
    setState(() {
      _variant = store.asrVariant;
      _asrEngineId = store.asrEngine;
      _mtVariant = store.mtVariant;
      _withVad = store.withVad;
      _vadBackend = store.vadBackend;
    });
    // 下载源必须等 load() 之后再同步给队列：在 initState 里同步读
    // 拿到的是默认值（auto），用户上次选的「优先镜像」会被吞掉。
    _downloads.setMirrorMode(store.downloadMirror);
  }

  @override
  void dispose() {
    // v0.21.0：**不能**在这里取消下载 —— 用户点完下载返回首页是常态，
    // 旧实现在这里 `_loader?.cancel()` 直接把下载掐了，这才是
    // 「1GB 下到一半就没了」的根因。现在只解除监听，下载继续跑。
    _downloads.removeListener(_onDownloadsChanged);
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    final status = await ModelStorage.instance.inspect();
    final files = await ModelStorage.instance.listModelFiles();
    if (!mounted) return;
    setState(() {
      _status = status;
      _modelFiles = files;
      // 已不存在的文件从勾选集合里剔除（例如刚被移除）
      final existing = files.map((f) => f.fileName).toSet();
      _selectedForRemoval.removeWhere((name) => !existing.contains(name));
      _loading = false;
    });
  }

  Future<void> _copyPath() async {
    final path = _status?.directoryPath;
    if (path == null || path.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: path));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('模型目录路径已复制')),
    );
  }

  // ---------------------------------------------------------------------------
  // 目录选择（自由路径）
  // ---------------------------------------------------------------------------

  /// 选择任意目录作为模型目录
  ///
  /// 说明：Android 10+ 的分区存储不允许直接把任意 URI 当普通路径读写，
  /// 因此这里允许用户**手输绝对路径**（如 SD 卡或 Download 下的目录），
  /// 同时提供「填入常见路径」快捷项，避免用户无路可循。
  ///
  /// ## 为什么要这么小心地处理键盘（v0.5.0 修复）
  ///
  /// 旧实现是 `AlertDialog(content: Column(...))`。这有个真机必现的 UI 问题：
  ///
  /// - `AlertDialog` 把 `content` 放进一个 `Flexible` 里；
  /// - 输入法弹出时 `windowSoftInputMode="adjustResize"` 会让可用高度骤减；
  /// - 但 `Column(mainAxisSize: MainAxisSize.min)` **不会自动滚动**，
  ///   只能被压缩 —— 于是文字被挤得上下位移，`Wrap` 里的路径芯片挤成
  ///   两行/三行，整个对话框「变形」。
  ///
  /// 三条修复（缺一不可）：
  /// 1. `content` 外面套 `SingleChildScrollView` —— 空间不够就滚动，
  ///    而不是压缩子节点（这是标准做法）；
  /// 2. `insetPadding` 给足左右/上下留白，避免边距被键盘顶到 0；
  /// 3. 用 `MediaQuery.viewInsetsOf(context).bottom` 让对话框整体上移，
  ///    输入框不会被键盘盖住。
  ///
  /// 另外顺手补上 `controller.dispose()`：`TextEditingController` 是
  /// 需要释放的资源，旧实现每打开一次对话框就漏一个。
  Future<void> _pickDirectory() async {
    final controller = TextEditingController(
      text: _status?.directoryPath ?? '',
    );

    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: appColorsOf(context).card,
          // 内边距：左右至少 16，避免贴到屏幕边缘。
          // 上下留白交给 Dialog 自带的 AnimatedPadding 处理 ——
          // 它会读 viewInsets 把对话框整体推到键盘上方，
          // 这里再手算一次反而会叠加、把小屏挤得更惨。
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 24,
          ),
          title: Text('设置模型目录',
              style: TextStyle(color: appColorsOf(context).textPrimary)),
          // 关键：可滚动 + min 尺寸。两者必须同时存在，
          // 只写 min 会被压缩，只写 scroll 会让对话框占满高度。
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '填写模型所在的绝对路径，App 会从中读取模型文件。'
                  '留空则恢复默认的私有目录。',
                  style: TextStyle(
                    color: appColorsOf(context).textMuted,
                    fontSize: 12,
                    height: 1.6,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: controller,
                  autofocus: true,
                  style: TextStyle(
                      color: appColorsOf(context).textPrimary, fontSize: 13),
                  // 单行：路径是单行的，允许多行会让回车变成换行而不是提交
                  maxLines: 1,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (value) =>
                      Navigator.of(dialogContext).pop(value),
                  decoration: InputDecoration(
                    hintText: '/storage/emulated/0/Download/models',
                    hintStyle: TextStyle(color: appColorsOf(context).textMuted, fontSize: 12),
                    filled: true,
                    fillColor: appColorsOf(context).cardSunk,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide.none,
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 12,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  '常见位置',
                  style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 11),
                ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    '/storage/emulated/0/Download/models',
                    '/storage/emulated/0/Android/data/com.example.live_translate/files/models',
                  ].map((p) {
                    return ActionChip(
                      label: Text(
                        '${p.split('/').take(5).join('/')}/…',
                        style: TextStyle(color: appColorsOf(context).textSecondary, fontSize: 10),
                      ),
                      backgroundColor: appColorsOf(context).cardSunk,
                      side: BorderSide(color: appColorsOf(context).divider),
                      onPressed: () {
                        controller.text = p;
                        // 手动把光标放到末尾：赋值不会自动移动光标，
                        // 用户接着输入就会插到中间，很别扭。
                        controller.selection = TextSelection.fromPosition(
                          TextPosition(offset: controller.text.length),
                        );
                      },
                    );
                  }).toList(),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text('取消',
                  style: TextStyle(color: appColorsOf(context).textMuted)),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop('__reset__'),
              child: const Text('恢复默认', style: TextStyle(color: Colors.orangeAccent)),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(controller.text),
              child: const Text('应用'),
            ),
          ],
        );
      },
    );

    // 对话框已关闭，控制器不再需要；不释放会一直持有监听与文本缓冲
    controller.dispose();

    if (result == null) return;

    if (result == '__reset__') {
      await ModelStorage.instance.setCustomDirectory(null);
    } else {
      final path = result.toString().trim();
      await ModelStorage.instance.setCustomDirectory(path.isEmpty ? null : path);
    }

    if (!mounted) return;
    await _refresh();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ModelStorage.instance.isUsingCustomPath
              ? '已切换模型目录为 ${ModelStorage.instance.customPath}'
              : '已恢复默认模型目录',
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 下载（ASR / VAD / MT 三条独立通道）
  //
  // v1.1.0：用户明确要求「三者分开下载、可自由组合」。三个包体积差三个数量级
  // （324KB / 165MB / 1.1GB），混在一个按钮里会让「只想补下 VAD」变成
  // 「点一个合计约 1.4GB 的按钮」。
  // ---------------------------------------------------------------------------

  /// 下载指定的包（可一次传入多个，v0.22.0）
  ///
  /// 三条通道共用这一个入口：确认弹窗、进度、取消、热重载全部一致，
  /// 避免三份几乎相同的代码在改一边时忘记另一边。
  ///
  /// ## v0.22.0：支持一次入队多个包
  ///
  /// 真机反馈原话：「能不能改一下就是同时下载多个模型或者其他的组件」。
  /// 以前每个包各弹一次确认框、各点一次「开始下载」，三个组件要点三次。
  /// 现在把「下载全部缺失组件」做成一个动作，一个确认框列出全部待下项。
  ///
  /// 幂等：已在队列里（下载中 / 排队）或已完成的包会被跳过，不会重复起任务。
  /// [redownload] 为 true 时允许「已安装」的包重新下载（v0.26.0）。
  ///
  /// 旧实现一律跳过已完成的包，于是卡片的「重新下载」按钮点完确认框
  /// 没有任何反应 —— 用户感知就是「按不动 / 灰掉」。
  Future<void> _startDownload(
    List<ModelPack> packs, {
    bool redownload = false,
  }) async {
    // 过滤掉「没必要再下」的包，确认框里只列真正会下载的。
    final pending = <ModelPack>[];
    for (final pack in packs) {
      final task = _downloads.taskOf(pack.id);
      if (task != null) {
        if (task.isActive) continue;
        if (task.state == DownloadTaskState.completed && !redownload) {
          continue;
        }
      }
      pending.add(pack);
    }
    if (pending.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('这些组件已在下载队列或已安装')),
      );
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: appColorsOf(context).card,
        title: Text(
          pending.length == 1 ? '开始下载' : '开始下载 ${pending.length} 个组件',
          style: TextStyle(color: appColorsOf(context).textPrimary),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final pack in pending) ...[
                Text(
                  pack.label,
                  style: TextStyle(
                    color: appColorsOf(context).textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '共 ${pack.files.length} 个文件，合计约 ${pack.totalSizeLabel}。',
                  style: TextStyle(
                    color: appColorsOf(context).textSecondary,
                    fontSize: 12,
                    height: 1.6,
                  ),
                ),
                const SizedBox(height: 10),
              ],
              Text(
                '下载完成后会比对文件大小做完整性检查。'
                '中途取消可保留已下载部分，下次继续。',
                style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 11, height: 1.6),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text('取消',
                style: TextStyle(color: appColorsOf(context).textMuted)),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('开始下载'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    // 记住这次选的组合：下次进来还是它，不用重新点
    unawaited(AppSettingsStore.instance.saveModelChoice(
      asrVariant: _variant,
      mtVariant: _mtVariant,
      withVad: _withVad,
      vadBackend: _vadBackend,
      asrEngine: _asrEngineId,
    ));

    // v0.21.0：交给全局队列。页面不再自己持有下载器 ——
    // 这样用户点完「下载」立刻返回首页 / 切到别的 App，下载照样继续
    // （前台服务保活，见 DownloadForegroundService）。
    // v0.22.0：一次可入队多个，队列按并发数同时跑。
    final manager = DownloadManager.instance;
    for (final pack in pending) {
      await manager.enqueue(pack, force: redownload);
    }

    if (!mounted) return;
    final names = pending.map((p) => p.label).join('、');
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          pending.length == 1
              ? '已加入下载队列：${pending.first.label}'
              : '已加入下载队列（${pending.length} 个）：$names',
        ),
        duration: const Duration(seconds: 4),
        // v0.35.0：下载队列已内嵌在本页，不再跳转「下载管理」页；
        // 点「查看」直接把列表滚到队列区域。
        action: SnackBarAction(
          label: '查看',
          onPressed: _scrollToQueue,
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  /// 「下载全部缺失组件」（v0.22.0）
  ///
  /// 把当前选择下**还没装好、也没在队列里**的组件一次性全部入队。
  /// 并发由 `DownloadManager` 按用户设置调度（默认 3 个同时下）。
  ///
  /// 不走 `ModelCatalog.pack()` 那个老接口：它会把所有文件揉成一个
  /// 大包，无法按组件分别显示进度、也无法单独重试。
  Future<void> _downloadAllMissing() async {
    final packs = <ModelPack>[];
    final asrPack = _currentAsrPack();
    final vadPack = ModelCatalog.vadOnlyPack(backendName: _vadBackend.name);
    final mtPack = ModelCatalog.mtOnlyPack(mtVariant: _mtVariant);

    if (!_isEngineInstalled(_asrEngineId)) packs.add(asrPack);
    if (!_isVadInstalled(_vadBackend)) packs.add(vadPack);
    if (!(_status?.presentFiles.contains(
          ModelCatalog.mtFileFor(_mtVariant).fileName,
        ) ??
        false)) {
      packs.add(mtPack);
    }
    await _startDownload(packs);
  }

  /// 当前选择的识别包（流式 / 离线引擎）
  ///
  /// v0.37.2：恢复按语种下载（用户要求「还是选定语种下载吧」）。
  ModelPack _currentAsrPack() {
    final isStreaming = _asrEngineId == ModelCatalog.streamingEngineId;
    if (!isStreaming) {
      final spec = ModelCatalog.engineSpecById(_asrEngineId);
      return ModelCatalog.engineOnlyPack(spec!);
    }
    return ModelCatalog.asrOnlyPack(variant: _variant);
  }

  /// 指定 VAD 后端是否已装
  bool _isVadInstalled(VadBackend backend) {
    final status = _status;
    return backend == VadBackend.ten
        ? (status?.hasTenVad ?? false)
        : (status?.hasSileroVad ?? false);
  }

  /// 取消某个包的下载（从卡片上点「取消」时用）
  void _cancelDownload(ModelPack pack) {
    DownloadManager.instance.cancel(pack.id);
    if (mounted) setState(() {});
  }

  /// 下载完成后把引擎热切换成刚下好的真实引擎
  ///
  /// ## 为什么不能只弹提示
  ///
  /// 下载完成时 `TranslationService` 里很可能还是「未加载」状态
  /// （用户在下载前就打开过 App）。只弹一句「已切换到真实引擎」而不做事，
  /// 用户回到主界面依然看到「未加载」，会以为下载白做了。
  ///
  /// ## 失败也要说清楚
  ///
  /// 常见失败：
  /// - `armeabi-v7a` / `x86_64` 的 APK 里没有 llama.cpp 原生库 → MT 加载必失败；
  /// - 下载的是「只识别」包 → 没有 MT 权重。
  ///
  /// 这两种情况下 `reloadEngines()` 返回 false，但 `engineNote` 里
  /// 有具体原因，直接展示给用户，不要糊一句「切换失败」。
  Future<void> _reloadEnginesAfterDownload() async {
    // 本页是从 HomeScreen push 上来的，Provider 在祖先上，
    // 用 `read` 取实例（`watch` 会在这里造成无谓重建）。
    final service = context.read<TranslationService>();
    try {
      final ok = await service.reloadEngines();
      if (!mounted) return;

      final note = service.engineNote;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ok
                ? '模型下载完成，已切换到真实引擎'
                : '模型已下载，但引擎未能加载：${note ?? '原因未知'}',
          ),
          duration: Duration(seconds: ok ? 4 : 8),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('模型已下载，但切换引擎失败：$e')),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final colors = appColorsOf(context);
    final body = RefreshIndicator(
      onRefresh: _refresh,
      color: Colors.blue,
      child: ListView(
        controller: _scrollController,
        padding: EdgeInsets.fromLTRB(16, widget.topInset, 16, 16),
        children: [
          _buildStatusCard(),
          const SizedBox(height: 16),
          _buildDownloadAllCard(),
          const SizedBox(height: 16),
          _buildDownloadCard(),
          const SizedBox(height: 16),
          // v0.40.2：已下载模型的查看与多选移除（用户要求放在下载 Tab 里）
          _buildRemoveModelsCard(),
          const SizedBox(height: 16),
          // v0.35.0：下载队列（概览 / 并发 / 下载源 / 任务列表）
          // 与模型管理合并到同一页 —— 用户反馈「底栏是下载，右上角
          // 又有一个下载小标，冲突了」，所以两页合成一页，不再有
          // 单独的「下载管理」入口图标。
          KeyedSubtree(
            key: _queueKey,
            child: const DownloadQueuePanel(),
          ),
          const SizedBox(height: 16),
          _buildDirectoryCard(),
          const SizedBox(height: 16),
          _buildFileListCard(),
          const SizedBox(height: 24),
        ],
      ),
    );

    // 嵌入 Tab：外框（含底部导航）由 HomeScreen 提供，不再套 Scaffold。
    if (widget.embedded) {
      return body;
    }

    return Scaffold(
      backgroundColor: colors.scaffold,
      appBar: AppBar(
        backgroundColor: colors.scaffold,
        elevation: 0,
        title: const Text('模型管理'),
        actions: [
          IconButton(
            onPressed: _loading ? null : _refresh,
            icon: const Icon(Icons.refresh_rounded),
            tooltip: '重新检测',
          ),
        ],
      ),
      body: SafeArea(child: body),
    );
  }

  /// 当前检测状态
  Widget _buildStatusCard() {
    final status = _status;
    final ready = status?.isReady ?? false;

    final Color accent;
    final String title;
    final String subtitle;
    if (_loading) {
      accent = Colors.grey;
      title = '正在检测...';
      subtitle = '扫描模型目录';
    } else if (status == null || status.hasError) {
      accent = Colors.orangeAccent;
      title = '无法检测模型';
      subtitle = status?.error ?? '未知错误';
    } else if (ready) {
      accent = Colors.greenAccent;
      title = '模型已就绪';
      subtitle = '识别与翻译组件均已检测到，可以启用真实引擎';
    } else if (!status.hasAnyAsrFile && !status.mtReady) {
      accent = Colors.orangeAccent;
      title = '尚未安装模型';
      subtitle = '尚未安装任何模型。下方三张卡片可分别下载识别 / VAD / 翻译模型，'
          '三者可以只装其中一项。';
    } else {
      accent = Colors.orangeAccent;
      title = '模型不完整';
      // v1.1.0：三个组件独立下载，必须逐项说明缺什么，
      // 不能只报一个「已检测 N 个文件」——用户无法据此判断该点哪个按钮。
      final missing = <String>[
        if (!status.asrReady) '识别模型',
        if (!status.mtReady) '翻译模型',
      ];
      subtitle = missing.isEmpty
          ? '已检测 ${status.presentCount} 个相关文件'
          : '已检测 ${status.presentCount} 个相关文件，'
              '还缺 ${missing.join(' 与 ')}。可以只补缺的那一项。';
    }

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: appColorsOf(context).card,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: accent.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (_loading)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: Icon(Icons.hourglass_top_rounded,
                      size: 18, color: Colors.grey),
                )
              else
                Icon(
                  ready ? Icons.check_circle_rounded : Icons.error_outline_rounded,
                  color: accent,
                  size: 20,
                ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: accent,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (!_loading && status != null && !status.hasError)
                Row(
                  children: [
                    if (status.asrReady)
                      _miniBadge('ASR', Colors.greenAccent),
                    if (status.mtReady) _miniBadge('MT', Colors.greenAccent),
                    if (status.hasSileroVad)
                      _miniBadge('Silero', Colors.blueAccent),
                    if (status.hasTenVad) _miniBadge('Ten', Colors.tealAccent),
                  ],
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            subtitle,
            style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 12, height: 1.5),
          ),
        ],
      ),
    );
  }

  Widget _miniBadge(String label, Color color) {
    return Container(
      margin: const EdgeInsets.only(left: 4),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(color: color, fontSize: 9, fontWeight: FontWeight.w700),
      ),
    );
  }

  /// 「下载全部缺失组件」入口（v0.22.0）
  ///
  /// ## 为什么需要它
  ///
  /// 用户原话：「能不能改一下就是同时下载多个模型或者其他的组件」。
  /// 三个组件各自一张卡片、各自一个按钮时，用户要点三次、确认三次。
  /// 这个入口把「还没装的」一次全部入队，由 `DownloadManager` 按并发数
  /// （默认 3）同时下载。
  ///
  /// 全部装好时按钮隐藏：留一个「点了没反应」的按钮只会让人怀疑 App 坏了。
  Widget _buildDownloadAllCard() {
    final missing = _missingComponents();
    if (missing.isEmpty) return const SizedBox.shrink();

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Colors.blue.withValues(alpha: 0.18),
            appColorsOf(context).card,
          ],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: Colors.blue.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.cloud_download_rounded,
                  size: 18, color: Colors.blue),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '一键下载缺失组件',
                  style: TextStyle(
                    color: appColorsOf(context).textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '将同时下载：${missing.join('、')}。'
            '可在「下载管理」里调整同时下载的数量（默认 3 个）。',
            style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 11, height: 1.6),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            height: 46,
            child: FilledButton.icon(
              key: const ValueKey<String>('download-all-missing'),
              // v0.26.0：不再因为「正在刷新文件清单」而禁用 —— 刷新只是一瞬间，
              // 禁用后按钮会闪灰，用户以为按不动。
              onPressed: _downloadAllMissing,
              icon: const Icon(Icons.download_for_offline_rounded, size: 18),
              label: const Text('下载全部缺失组件'),
              style: FilledButton.styleFrom(
                backgroundColor: Colors.blue,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 当前还缺哪些组件（名称列表，供「一键下载」按钮显示）
  List<String> _missingComponents() {
    final missing = <String>[];
    if (!_isEngineInstalled(_asrEngineId)) {
      missing.add(ModelCatalog.engineSpecById(_asrEngineId)?.label ?? '识别模型');
    }
    if (!_isVadInstalled(_vadBackend)) {
      missing.add(_vadBackend == VadBackend.ten ? 'Ten VAD' : 'Silero VAD');
    }
    if (!(_status?.presentFiles.contains(
          ModelCatalog.mtFileFor(_mtVariant).fileName,
        ) ??
        false)) {
      missing.add(ModelCatalog.mtSpec(_mtVariant).label);
    }
    return missing;
  }

  // ---------------------------------------------------------------------------
  // 三块独立下载卡片（ASR / VAD / MT）
  //
  // 用户要求：三者分开下载、可自由组合。所以每块卡片自带选择器与下载按钮，
  // 不再有「一键装齐」的入口（那个入口已沉到 `ModelCatalog.pack()`，
  // 仍保留给测试与旧调用方）。
  // ---------------------------------------------------------------------------

  Widget _buildDownloadCard() {
    final colors = appColorsOf(context);
    return Container(
      decoration: BoxDecoration(
        color: colors.card,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: colors.divider),
      ),
      child: Column(
        children: [
          // 折叠栏标题：点一下展开 / 收起三张模型卡
          InkWell(
            key: const ValueKey<String>('download-models-toggle'),
            borderRadius: BorderRadius.circular(18),
            onTap: () =>
                setState(() => _modelsExpanded = !_modelsExpanded),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 14, 16),
              child: Row(
                children: [
                  const Icon(Icons.download_for_offline_rounded,
                      size: 18, color: Colors.blue),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '下载模型',
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    _modelsExpanded ? '收起' : '展开',
                    style: TextStyle(
                        color: colors.textMuted, fontSize: 12),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    _modelsExpanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 20,
                    color: colors.textMuted,
                  ),
                ],
              ),
            ),
          ),
          if (_modelsExpanded) ...[
            Divider(height: 1, color: colors.divider),
            Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                children: [
                  _buildAsrDownloadCard(),
                  const SizedBox(height: 12),
                  _buildVadDownloadCard(),
                  const SizedBox(height: 12),
                  _buildMtDownloadCard(),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 识别模型下载卡片
  ///
  /// ## v0.20.0：先选「引擎」，再选「语种」
  ///
  /// 两层选择的含义不同：
  /// - **引擎**决定用 sherpa-onnx 里哪个 recognizer（流式 zipformer /
  ///   SenseVoice / Whisper / Paraformer / WeNet CTC）—— 决定延迟与准确率档位；
  /// - **语种**只在流式引擎下有意义（离线引擎的权重是固定的，语种靠它自带
  ///   的多语种能力覆盖）。
  ///
  /// 所以选了离线引擎时，语种选择器会收起并显示一句说明，而不是留一个
  /// 「点了没反应」的控件。
  Widget _buildAsrDownloadCard() {
    final isStreaming = _asrEngineId == ModelCatalog.streamingEngineId;
    final engineSpec = ModelCatalog.engineSpecById(_asrEngineId);
    final pack = isStreaming
        ? ModelCatalog.asrOnlyPack(variant: _variant)
        : ModelCatalog.engineOnlyPack(engineSpec!);
    final done = _isEngineInstalled(_asrEngineId);

    // v0.37.0：引擎选项从平铺 ChoiceChip 改成浮层下拉（图5 形态）。
    // 用户要求「把那一堆摊开的，搞成像图5那样子，你要哪个选哪个，
    // 然后下载就可以了」。
    final choices = _allEngineChoices();
    final currentLabel = ModelCatalog.engineSpecById(_asrEngineId)?.label ??
        ModelCatalog.streamingEngineSpec(variant: _variant).label;

    return _downloadCardShell(
      accent: Colors.blue,
      icon: Icons.record_voice_over_rounded,
      title: '识别模型',
      subtitle: '把声音转成文字。缺这个就什么都做不了，体积 99~340MB。',
      done: done,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FloatingSelect(
            id: 'asr-engine',
            label: '识别引擎',
            currentText: currentLabel,
            currentValue: _asrEngineId,
            accent: Colors.blue,
            options: [
              for (final spec in choices)
                FloatingSelectOption(
                  value: spec.engineId,
                  title: spec.label,
                  subtitle: spec.isAvailable
                      ? _engineSizeHint(spec)
                      : (spec.unavailableReason ?? '该引擎尚未接入'),
                  enabled: spec.isAvailable,
                  key: ValueKey<String>('asr-engine-opt-${spec.engineId}'),
                ),
            ],
            onChanged: (id) => setState(() => _asrEngineId = id),
          ),
          // v0.37.2：语种选择恢复（仅流式引擎需要），
          // 但不再是摊开的 chip，而是与其他组件一致的浮层下拉。
          if (isStreaming) ...[
            const SizedBox(height: 14),
            FloatingSelect(
              id: 'asr-variant',
              label: '识别语种',
              currentText:
                  ModelCatalog.asrVariantLabels[_variant] ?? _variant.name,
              currentValue: _variant.name,
              accent: Colors.blue,
              options: [
                for (final v in AsrModelVariant.values)
                  FloatingSelectOption(
                    value: v.name,
                    title: ModelCatalog.asrVariantLabels[v] ?? v.name,
                    subtitle: ModelCatalog.asrVariantDetails[v],
                    key: ValueKey<String>('asr-variant-opt-${v.name}'),
                  ),
              ],
              onChanged: (name) => setState(() {
                _variant = AsrModelVariant.values.firstWhere(
                  (v) => v.name == name,
                  orElse: () => _variant,
                );
              }),
            ),
          ],
          const SizedBox(height: 6),
          Text(
            engineSpec?.isAvailable == false
                ? (engineSpec?.unavailableReason ?? '该引擎尚未接入')
                : (isStreaming
                    ? '会一次下齐全部语种权重（不用再选语种），'
                        '识别时按「语言设置」自动选用对应那套。'
                    : (engineSpec?.description ?? '')),
            style: TextStyle(
                color: appColorsOf(context).textMuted,
                fontSize: 11,
                height: 1.5),
          ),
          const SizedBox(height: 14),
          _buildSizeLine(pack),
          const SizedBox(height: 12),
          _buildDownloadButton(pack, accent: Colors.blue, installed: done),
        ],
      ),
    );
  }

  /// 下拉选项里的体积提示（v0.37.0）
  String _engineSizeHint(AsrEngineSpec spec) {
    final bytes = spec.files.fold<int>(0, (sum, f) => sum + f.sizeBytes);
    final mb = (bytes / (1024 * 1024)).round();
    return '约 ${mb}MB · ${spec.files.length} 个权重文件';
  }

  /// 选择器里要列出的全部引擎：流式排第一，其余按清单顺序
  List<AsrEngineSpec> _allEngineChoices() {
    return <AsrEngineSpec>[
      ModelCatalog.streamingEngineSpec(variant: _variant),
      ...ModelCatalog.engineSpecs,
    ];
  }

  /// 下载页选了识别引擎：立即落盘；该引擎已装好就立刻切换生效
  ///
  /// 旧实现只 setState 改页内字段（仅用于决定「下哪个包」），
  /// 于是用户下完日语 ReazonSpeech 后回来选它并不会真正切过去，
  /// 翻译页仍跑旧引擎 —— 观感就是「模型下好了却选不了」。
  void _onAsrEnginePicked(String id) {
    setState(() => _asrEngineId = id);
    unawaited(AppSettingsStore.instance.saveModelChoice(asrEngine: id));
    if (!_isEngineInstalled(id) || !mounted) return;
    final service = context.read<TranslationService>();
    unawaited(service.selectAsrEngine(id).then((ok) {
      if (!mounted || ok) return;
      final note = service.lastAsrSwitchNote;
      if (note != null) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(note)));
      }
    }));
  }

  /// 某个引擎的权重是否已全部装好
  ///
  /// 流式引擎按**当前语种**那套四件套判定是否已装（v0.37.2 恢复）。
  bool _isEngineInstalled(String engineId) {
    final status = _status;
    if (status == null) return false;
    if (engineId == ModelCatalog.streamingEngineId) {
      final names = ModelCatalog.asrFilesFor(_variant)
          .map((f) => f.fileName)
          .toList(growable: false);
      return status.hasAllFiles(names);
    }
    final spec = ModelCatalog.engineSpecById(engineId);
    if (spec == null || spec.files.isEmpty) return false;
    return status.hasAllFiles(
      spec.files.map((f) => f.fileName).toList(growable: false),
    );
  }

  /// VAD 模型下载卡片
  Widget _buildVadDownloadCard() {
    final pack = ModelCatalog.vadOnlyPack(backendName: _vadBackend.name);
    final status = _status;
    final installed = _vadBackend == VadBackend.ten
        ? (status?.hasTenVad ?? false)
        : (status?.hasSileroVad ?? false);

    return _downloadCardShell(
      accent: Colors.teal,
      icon: Icons.graphic_eq_rounded,
      title: 'VAD 模型',
      subtitle: '只用于「有没有人在说话」的状态指示，不参与识别路径。约 324KB ~ 628KB。',
      done: installed,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FloatingSelect(
            id: 'vad-backend',
            label: 'VAD 后端',
            currentText: vadBackendLabel(_vadBackend),
            currentValue: _vadBackend.name,
            accent: Colors.teal,
            options: [
              for (final backend in kVadSelectableBackends)
                FloatingSelectOption(
                  value: backend.name,
                  title: vadBackendLabel(backend),
                  subtitle: vadBackendDescription(backend),
                  key: ValueKey<String>('vad-backend-opt-${backend.name}'),
                ),
            ],
            onChanged: (name) => setState(() {
              _vadBackend = kVadSelectableBackends.firstWhere(
                (b) => b.name == name,
                orElse: () => _vadBackend,
              );
            }),
          ),
          const SizedBox(height: 6),
          Text(
            vadBackendDescription(_vadBackend),
            style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 10, height: 1.5),
          ),
          const SizedBox(height: 10),
          _buildSizeLine(pack),

          const SizedBox(height: 12),
          _buildDownloadButton(pack, accent: Colors.teal, installed: installed),
        ],
      ),
    );
  }

  /// 翻译模型下载卡片
  Widget _buildMtDownloadCard() {
    final pack = ModelCatalog.mtOnlyPack(mtVariant: _mtVariant);
    final status = _status;
    // 「已装」要按当前选的变体判断，不能用 mtReady：
    // 目录里有 Hy-MT2 不代表用户选的 Hy-MT3 已下好。
    final expected = ModelCatalog.mtFileFor(_mtVariant).fileName;
    final installed = status?.presentFiles.contains(expected) ?? false;

    return _downloadCardShell(
      accent: Colors.purple,
      icon: Icons.translate_rounded,
      title: '翻译模型',
      subtitle: '把识别结果译成目标语言。没有它只能看原文。约 547MB~2.32GB，需 1~3GB 可用内存。',
      done: installed,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FloatingSelect(
            id: 'mt-model',
            label: '翻译模型',
            currentText: ModelCatalog.mtSpec(_mtVariant).label,
            currentValue: _mtVariant.name,
            accent: Colors.purple,
            options: [
              for (final v in MtModelVariant.values)
                FloatingSelectOption(
                  value: v.name,
                  title: ModelCatalog.mtSpec(v).label,
                  subtitle: ModelCatalog.mtSpec(v).description,
                  key: ValueKey<String>('mt-model-opt-${v.name}'),
                ),
            ],
            onChanged: (name) => setState(() {
              _mtVariant = MtModelVariant.values.firstWhere(
                (v) => v.name == name,
                orElse: () => _mtVariant,
              );
            }),
          ),
          const SizedBox(height: 6),
          Text(
            ModelCatalog.mtSpec(_mtVariant).description,
            style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 10, height: 1.5),
          ),
          const SizedBox(height: 10),
          _buildSizeLine(pack),

          const SizedBox(height: 12),
          _buildDownloadButton(pack, accent: Colors.purple, installed: installed),
        ],
      ),
    );
  }

  /// 三张卡片共用的外壳（边框色、已就绪徽章、标题行）
  Widget _downloadCardShell({
    required Color accent,
    required IconData icon,
    required String title,
    required String subtitle,
    required bool done,
    required Widget child,
  }) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            accent.withValues(alpha: 0.12),
            appColorsOf(context).card,
          ],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: done
              ? Colors.greenAccent.withValues(alpha: 0.45)
              : accent.withValues(alpha: 0.25),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: appColorsOf(context).textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (done) _miniBadge('已装', Colors.greenAccent),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            subtitle,
            style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 11, height: 1.6),
          ),
          const SizedBox(height: 14),
          child,
        ],
      ),
    );
  }

  Widget _buildSizeLine(ModelPack pack) {
    return Row(
      children: [
        Icon(Icons.data_usage_rounded,
            size: 14, color: appColorsOf(context).textMuted),
        const SizedBox(width: 6),
        Text(
          '约 ${pack.totalSizeLabel} · ${pack.files.length} 个文件',
          style: TextStyle(
            color: appColorsOf(context).textSecondary,
            fontSize: 12,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }

  /// 下载按钮 + 进度
  ///
  /// 进度只显示在「当前正在下的那个包」上：三张卡片共用一个 `_progress`，
  /// 靠 packId 判断归属。不判断的话，下 ASR 时 VAD 卡片也会跳出进度条，
  /// 用户会以为两个在同时下。
  Widget _buildDownloadButton(ModelPack pack,
      {required Color accent, bool installed = false}) {
    // v0.21.0：改成「每个包各自一条队列任务」——
    // 三张卡片可以同时点，不再互相阻塞（旧的 `_downloading` 是全局单例锁）。
    final task = _downloads.taskOf(pack.id);
    final running =
        task != null && task.state == DownloadTaskState.running;
    final queued = task != null && task.state == DownloadTaskState.queued;
    final done = task != null && task.state == DownloadTaskState.completed;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (task != null) ...[
          _buildTaskProgress(task),
          const SizedBox(height: 12),
        ],
        SizedBox(
          width: double.infinity,
          height: 46,
          child: _buildActionButton(
            pack: pack,
            accent: accent,
            task: task,
            running: running,
            queued: queued,
            done: done,
            installed: installed,
          ),
        ),
      ],
    );
  }

  Widget _buildActionButton({
    required ModelPack pack,
    required Color accent,
    required DownloadTask? task,
    required bool running,
    required bool queued,
    required bool done,
    required bool installed,
  }) {
    if (running || queued) {
      return OutlinedButton.icon(
        onPressed: () => _cancelDownload(pack),
        icon: const Icon(Icons.pause_rounded, size: 18),
        label: Text(queued ? '取消（排队中）' : '暂停下载'),
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.orangeAccent,
          side: BorderSide(color: Colors.orangeAccent.withValues(alpha: 0.5)),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      );
    }
    if (task != null && task.canResume) {
      return OutlinedButton.icon(
        onPressed: () => _downloads.resume(pack.id),
        icon: const Icon(Icons.play_arrow_rounded, size: 18),
        label: const Text('继续下载'),
        style: OutlinedButton.styleFrom(
          foregroundColor: accent,
          side: BorderSide(color: accent.withValues(alpha: 0.5)),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      );
    }
    // 已下载完成（按磁盘权重判定，不是只看本次任务的瞬时状态）：
    // 按钮置灰并显示「已下载」，不再给一个看起来还能再点的下载按钮。
    if (installed) {
      return FilledButton.icon(
        onPressed: null,
        icon: const Icon(Icons.check_circle_rounded, size: 18),
        label: const Text('已下载'),
        style: FilledButton.styleFrom(
          disabledBackgroundColor: Colors.grey.withValues(alpha: 0.22),
          disabledForegroundColor: Colors.grey,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      );
    }
    return FilledButton.icon(
      onPressed: () => _startDownload([pack], redownload: done),
      icon: Icon(
        done ? Icons.refresh_rounded : Icons.download_rounded,
        size: 18,
      ),
      label: Text(done ? '重新下载' : '下载并安装'),
      style: FilledButton.styleFrom(
        backgroundColor: accent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
        ),
      ),
    );
  }

  /// 队列任务进度（替代旧的 ModelDownloadProgress 渲染）
  Widget _buildTaskProgress(DownloadTask task) {
    final accent = switch (task.state) {
      DownloadTaskState.completed => Colors.greenAccent,
      DownloadTaskState.failed => Colors.redAccent,
      DownloadTaskState.cancelled => Colors.orangeAccent,
      DownloadTaskState.running => Colors.blue,
      DownloadTaskState.queued => Colors.grey,
    };
    final statusText = switch (task.state) {
      DownloadTaskState.queued => '排队中…',
      DownloadTaskState.running => '正在下载 ${task.currentFileName ?? ''}'.trim(),
      DownloadTaskState.completed => '全部完成并通过校验',
      DownloadTaskState.failed => '下载失败',
      DownloadTaskState.cancelled => '已暂停（已下载部分会保留）',
    };
    final meta = <String>[
      task.sizeLine,
      if (task.speedLabel.isNotEmpty) task.speedLabel,
      if (task.remainingLabel.isNotEmpty) task.remainingLabel,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                statusText,
                style: TextStyle(
                  color: accent,
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Text(
              '${task.percent}%',
              style: TextStyle(
                color: accent,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: task.fraction,
            minHeight: 6,
            backgroundColor: appColorsOf(context).cardSunk,
            valueColor: AlwaysStoppedAnimation<Color>(accent),
          ),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 10,
          runSpacing: 2,
          children: [
            Text(
              meta.join(' · '),
              style: TextStyle(
                color: appColorsOf(context).textMuted,
                fontSize: 10,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            if (task.fileCount > 0 && task.state == DownloadTaskState.running)
              Text(
                '文件 ${task.fileIndex}/${task.fileCount}',
                style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 10),
              ),
          ],
        ),
        if (task.error != null) ...[
          const SizedBox(height: 6),
          Text(
            task.error!,
            style: TextStyle(
              color: task.state == DownloadTaskState.failed
                  ? Colors.redAccent
                  : appColorsOf(context).textMuted,
              fontSize: 10,
              height: 1.5,
            ),
          ),
        ],
      ],
    );
  }

  /// 目录设置卡片（自由路径）
  Widget _buildDirectoryCard() {
    final status = _status;
    final isCustom = status?.isCustomPath ?? false;
    final path = status?.directoryPath ?? '';

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: appColorsOf(context).card,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: isCustom
              ? Colors.greenAccent.withValues(alpha: 0.3)
              : appColorsOf(context).divider,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isCustom ? Icons.folder_special_rounded : Icons.folder_rounded,
                size: 18,
                color: isCustom ? Colors.greenAccent : Colors.blue[300],
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '模型目录',
                  style: TextStyle(
                    color: appColorsOf(context).textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                // v0.24.0：下载中也可以改目录 —— 新任务会用新目录，
                // 已在跑的任务按原路径继续（各自持有自己的目录参数）。
                onPressed: _pickDirectory,
                icon: const Icon(Icons.edit_location_alt_rounded, size: 16),
                label: const Text('更改', style: TextStyle(fontSize: 12)),
                style: TextButton.styleFrom(
                  foregroundColor: Colors.blue[300],
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            isCustom
                ? '正在使用自定义目录（重启后仍然生效）'
                : '默认存储在应用私有目录；也可以改成 SD 卡或 Download 下的任意文件夹。',
            style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 11, height: 1.6),
          ),
          if (path.isNotEmpty) ...[
            const SizedBox(height: 10),
            InkWell(
              onTap: _copyPath,
              borderRadius: BorderRadius.circular(8),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: appColorsOf(context).cardSunk,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.folder_open_rounded,
                      size: 16,
                      color: appColorsOf(context).textSecondary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        path,
                        style: TextStyle(
                          color: appColorsOf(context).textSecondary,
                          fontSize: 11,
                          fontFamily: 'monospace',
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Icon(Icons.copy_rounded,
                        size: 14, color: appColorsOf(context).textMuted),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 文件清单（按角色展示，兼容分语种命名）
  /// 「移除模型」卡片（v0.40.2）
  ///
  /// 下载出错的文件难以定位、手动删目录又怕删到别的组件。
  /// 这里直接列出模型目录里全部已下载的权重（文件名 + 大小 + 类别），
  /// 支持多选后一次性移除。
  Widget _buildRemoveModelsCard() {
    final colors = appColorsOf(context);
    final files = _modelFiles;
    final allSelected =
        files.isNotEmpty && _selectedForRemoval.length == files.length;

    return Container(
      decoration: BoxDecoration(
        color: colors.card,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: colors.divider),
      ),
      child: Column(
        children: [
          InkWell(
            key: const ValueKey<String>('remove-models-toggle'),
            borderRadius: BorderRadius.circular(18),
            onTap: () => setState(() => _removeExpanded = !_removeExpanded),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 14, 16),
              child: Row(
                children: [
                  const Icon(Icons.delete_outline_rounded,
                      size: 18, color: Colors.redAccent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '移除模型',
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    '${files.length} 个文件 · ${_removeExpanded ? '收起' : '展开'}',
                    style: TextStyle(color: colors.textMuted, fontSize: 12),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    _removeExpanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 20,
                    color: colors.textMuted,
                  ),
                ],
              ),
            ),
          ),
          if (_removeExpanded) ...[
            Divider(height: 1, color: colors.divider),
            Padding(
              padding: const EdgeInsets.all(14),
              child: files.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        '模型目录里还没有已下载的模型文件。',
                        style: TextStyle(color: colors.textMuted, fontSize: 12),
                      ),
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            TextButton(
                              key: const ValueKey<String>('remove-select-all'),
                              onPressed: () => setState(() {
                                if (allSelected) {
                                  _selectedForRemoval.clear();
                                } else {
                                  _selectedForRemoval.addAll(
                                    files.map((f) => f.fileName),
                                  );
                                }
                              }),
                              child: Text(allSelected ? '取消全选' : '全选'),
                            ),
                            const Spacer(),
                            Text(
                              '已选 ${_selectedForRemoval.length} 个',
                              style: TextStyle(
                                  color: colors.textMuted, fontSize: 12),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        ...files.map(_buildRemovalRow),
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          height: 44,
                          child: FilledButton.icon(
                            key: const ValueKey<String>(
                                'remove-selected-models'),
                            onPressed:
                                _selectedForRemoval.isEmpty || _removing
                                    ? null
                                    : _confirmRemoveSelected,
                            icon: const Icon(Icons.delete_forever_rounded,
                                size: 18),
                            label: Text(
                              _selectedForRemoval.isEmpty
                                  ? '移除所选模型'
                                  : '移除所选（${_selectedForRemoval.length}）',
                            ),
                            style: FilledButton.styleFrom(
                              backgroundColor: Colors.redAccent,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRemovalRow(DownloadedModelFile f) {
    final colors = appColorsOf(context);
    final checked = _selectedForRemoval.contains(f.fileName);
    final lower = f.fileName.toLowerCase();
    final String kind;
    if (lower.endsWith('.gguf')) {
      kind = '翻译模型';
    } else if (lower == ModelStorage.sileroVadFileName ||
        lower == ModelStorage.tenVadFileName) {
      kind = 'VAD';
    } else {
      kind = '识别模型';
    }
    return InkWell(
      key: ValueKey<String>('remove-option-${f.fileName}'),
      onTap: () => _toggleRemoval(f.fileName),
      child: Row(
        children: [
          Checkbox(
            value: checked,
            onChanged: (_) => _toggleRemoval(f.fileName),
            visualDensity: VisualDensity.compact,
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  f.fileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 11,
                    fontFamily: 'monospace',
                  ),
                ),
                Text(
                  '$kind · ${f.sizeLabel}',
                  style: TextStyle(color: colors.textMuted, fontSize: 10),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _toggleRemoval(String name) {
    setState(() {
      if (!_selectedForRemoval.remove(name)) {
        _selectedForRemoval.add(name);
      }
    });
  }

  Future<void> _confirmRemoveSelected() async {
    final names = _selectedForRemoval.toList(growable: false);
    if (names.isEmpty) return;
    final totalBytes = _modelFiles
        .where((f) => _selectedForRemoval.contains(f.fileName))
        .fold<int>(0, (sum, f) => sum + f.sizeBytes);
    final preview = names.take(6).join('\n');
    final more = names.length > 6 ? '\n…等共 ${names.length} 个文件' : '';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('移除所选模型'),
        content: Text(
          '将永久删除以下 ${names.length} 个文件（约 ${_humanBytes(totalBytes)}）：\n'
          '$preview$more\n\n'
          '删除后对应模型需要重新下载；若该模型正在使用，请先停止翻译服务。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            child: const Text('确认移除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _removing = true);
    final removed = await ModelStorage.instance.deleteModelFiles(names);
    await _refresh();
    if (!mounted) return;
    setState(() => _removing = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已移除 $removed 个文件，对应模型需重新下载')),
    );
  }

  String _humanBytes(int bytes) {
    var v = bytes.toDouble();
    if (v < 1024) return '${v.round()} B';
    v /= 1024;
    if (v < 1024) return '${v.toStringAsFixed(1)} KB';
    v /= 1024;
    if (v < 1024) return '${v.toStringAsFixed(1)} MB';
    v /= 1024;
    return '${v.toStringAsFixed(2)} GB';
  }

  Widget _buildFileListCard() {
    final status = _status;

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: appColorsOf(context).card,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: appColorsOf(context).divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.description_rounded, size: 18, color: Colors.blue[300]),
              const SizedBox(width: 8),
              Text(
                '已检测到的文件',
                style: TextStyle(
                  color: appColorsOf(context).textPrimary,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              if (status != null && !status.hasError)
                Text(
                  '${status.presentCount} 个',
                  style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 11),
                ),
            ],
          ),
          const SizedBox(height: 10),
          _buildRoleRow(
            role: 'encoder',
            label: '识别编码器',
            status: status,
          ),
          _buildRoleRow(
            role: 'decoder',
            label: '识别解码器',
            status: status,
          ),
          _buildRoleRow(
            role: 'joiner',
            label: '识别合并网络',
            status: status,
          ),
          _buildRoleRow(
            role: 'tokens',
            label: '识别词表',
            status: status,
          ),
          _buildRoleRow(
            role: ModelStorage.sileroVadFileName,
            label: 'Silero VAD',
            status: status,
            optional: true,
          ),
          _buildRoleRow(
            role: ModelStorage.tenVadFileName,
            label: 'Ten VAD',
            status: status,
            optional: true,
          ),
          _buildRoleRow(
            role: '.gguf',
            label: '翻译模型',
            status: status,
          ),
          if (status != null && status.presentFiles.isNotEmpty) ...[
            const SizedBox(height: 10),
            Divider(color: appColorsOf(context).divider, height: 1),
            const SizedBox(height: 10),
            Text(
              '实际文件',
              style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 10),
            ),
            const SizedBox(height: 4),
            ...status.presentFiles.map(
              (name) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(
                  '· $name',
                  style: TextStyle(
                    color: appColorsOf(context).textMuted,
                    fontSize: 10,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRoleRow({
    required String role,
    required String label,
    required ModelStatus? status,
    bool optional = false,
  }) {
    bool exists;
    bool ready;

    if (role == ModelStorage.sileroVadFileName) {
      exists = status?.hasSileroVad ?? false;
      ready = exists;
    } else if (role == ModelStorage.tenVadFileName) {
      exists = status?.hasTenVad ?? false;
      ready = exists;
    } else if (role == '.gguf') {
      exists = status?.mtReady ?? false;
      ready = exists;
    } else {
      exists = status?.presentFiles
              .any((name) => ModelStorage.matchRole(name, role)) ??
          false;
      ready = exists;
    }

    final color = ready
        ? Colors.greenAccent
        : (optional ? appColorsOf(context).textMuted : Colors.orangeAccent);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Icon(
            ready ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
            size: 15,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: ready
                    ? appColorsOf(context).textPrimary
                    : appColorsOf(context).textSecondary,
                fontSize: 12,
              ),
            ),
          ),
          if (optional && !ready)
            Text(
              '可选',
              style: TextStyle(color: appColorsOf(context).textMuted, fontSize: 9),
            ),
        ],
      ),
    );
  }
}