/// 下载 Tab 入口（v0.35.0）
///
/// ## 历史
///
/// v0.21.0 起这里是独立的「下载管理」页（队列 / 并发 / 下载源 / 任务）。
/// v0.33.0 三 Tab 改版后它成了底部导航「下载」Tab 的内容。
/// v0.34.0 又在「下载」Tab 右上角挂了一个下载图标，点进去是「模型管理」页
/// —— 两个入口都叫「下载」，用户指出这是重复的：
/// 「这个底栏是下载嘛，你又有一个下载的小标在那里，那不就是冲突了吗？
///   我想的是把它两个整合在一起，做成一个栏」。
///
/// ## 现在
///
/// v0.35.0 把两页合成了一页：
/// - `ModelImportScreen`（模型状态 / 三张下载卡 / 目录 / 文件清单）是主体；
/// - 原来的下载队列卡片抽成 `DownloadQueuePanel`，内嵌在模型卡片之后。
///
/// 所以这里只剩一个入口类 `DownloadTab`，直接返回合并后的页面；
/// 不再有独立的 `DownloadManagerScreen`（避免两处 UI 分叉）。
library live_translate.ui.download_manager_screen;

import 'package:flutter/material.dart';

import 'package:live_translate/ui/model_import_screen.dart';

/// 下载 Tab（v0.35.0：模型管理 + 下载队列合并为同一页）
class DownloadTab extends StatelessWidget {
  const DownloadTab({super.key, this.topInset = 0});

  /// v0.36.0：顶部毛玻璃条高度。
  final double topInset;

  @override
  Widget build(BuildContext context) {
    return ModelImportScreen(embedded: true, topInset: topInset);
  }
}
