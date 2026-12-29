/// 模型管理页：点了一个下载后，其他卡片的下载按钮必须仍然可点（v0.26.0）
library live_translate.test.model_import_download_buttons_test;
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:live_translate/core/model/download_manager.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/model/model_loader.dart';
import 'package:live_translate/core/model/model_mirror.dart';
import 'package:live_translate/core/model/model_storage.dart';
import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/model_import_screen.dart';

class _HangLoader extends ModelLoader {
  _HangLoader()
      : super(storage: ModelStorage.instance, mirrorMode: DownloadMirrorMode.auto);
  @override
  Stream<ModelDownloadProgress> downloadPack(ModelPack pack,
      {String? targetDirectory}) {
    return Stream<ModelDownloadProgress>.fromFuture(
      Completer<ModelDownloadProgress>().future,
    );
  }
}

void main() {
  late DownloadManager manager;
  setUp(() {
    manager = DownloadManager.instance;
    manager.debugReset();
    manager.debugIsolatePersistence = true;
    manager.debugLoaderFactory = (_) => _HangLoader();
  });
  tearDown(() {
    manager.debugReset();
    manager.debugIsolatePersistence = false;
    manager.debugLoaderFactory = null;
  });

  testWidgets('点一个下载后，其他卡片的下载按钮仍可点击', (tester) async {
    tester.view.physicalSize = const Size(1200, 6000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final service = TranslationService();
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: service,
        child: const MaterialApp(home: ModelImportScreen()),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    // v0.36.0：三张模型卡收进了可折叠的「下载模型」栏，默认收起。
    // 先点开折叠栏，才能看到下载按钮。
    await tester.tap(find.byKey(const ValueKey<String>('download-models-toggle')));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    final buttons = find.widgetWithText(FilledButton, '下载并安装');
    final totalBefore = buttons.evaluate().length;
    expect(totalBefore, greaterThanOrEqualTo(2));

    await tester.tap(buttons.first);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.widgetWithText(FilledButton, '开始下载'), findsWidgets);
    await tester.tap(find.widgetWithText(FilledButton, '开始下载').last);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    // 点完一个之后：其他卡片按钮仍然 enabled
    final remaining = find.widgetWithText(FilledButton, '下载并安装');
    final total = remaining.evaluate().length;
    var enabled = 0;
    for (var i = 0; i < total; i++) {
      final w = tester.widget<FilledButton>(remaining.at(i));
      if (w.onPressed != null) enabled++;
    }
    expect(enabled, greaterThan(0),
        reason: '一个在下载时，其他卡片的下载按钮不应该变灰');
    // 并且真的能点下去（能弹出确认框）
    await tester.tap(remaining.first);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.widgetWithText(FilledButton, '开始下载'), findsWidgets);
    await tester.tap(find.text('取消').last);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pump(const Duration(seconds: 1));
    service.dispose();
  });
}
