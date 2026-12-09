/// SyncSnapshot 往返测试（诊断「重启回默认」）
///
/// ## v0.16.4：为什么必须用临时目录注入，而不是真跑 path_provider
///
/// 旧版本这条测试写的是「`flutter test` 默认有临时目录实现，
/// `getApplicationSupportDirectory()` 会返回真实可写目录」——**这是错的**。
/// 实测（v0.16.4）：
///
/// ```
/// [SyncSnapshot:roundtrip_probe.json] prepare failed (will retry):
///   MissingPluginException(No implementation found for method
///   getApplicationSupportDirectory on channel plugins.flutter.io/path_provider)
/// [probe] write returned false
/// ```
///
/// `flutter test` 是纯 Dart VM，没有插件注册，所以这条测试**从来没测到过
/// 真实落盘**，它一直红着（或被人忽略），等于没有守护。
///
/// 现在改成 [SyncSnapshot.debugUseDirectory] 注入临时目录：绕开插件，
/// 但仍然测「真的写文件、真的读回来、模拟重启后还在」，这才是核心诉求。
library live_translate.test.sync_snapshot_roundtrip_test;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translate/core/overlay/overlay_settings.dart';
import 'package:live_translate/core/persistence/sync_snapshot.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('live_translate_snap_');
  });

  tearDown(() {
    if (tmpDir.existsSync()) {
      tmpDir.deleteSync(recursive: true);
    }
  });

  test('SyncSnapshot 写后读必须一致（prepare → write → read）', () async {
    final snap = SyncSnapshot('roundtrip_probe.json');
    snap.debugReset();
    snap.debugUseDirectory(tmpDir.path);
    await snap.prepare();

    final payload = <String, Object?>{
      'fontSize': 19.0,
      'opacity': 0.4,
      'position': 'top',
      'showSource': false,
    };

    expect(snap.write(payload), true, reason: 'prepare() 之后 write 必须成功落盘');
    expect(
      File('${tmpDir.path}/roundtrip_probe.json').existsSync(),
      true,
      reason: 'write 返回 true 就必须真的产生文件',
    );

    final back = snap.read();
    expect(back, isNotNull, reason: '刚写的快照必须能读回来');
    expect(back!['fontSize'], 19.0);
    expect(back['position'], 'top');
    expect(back['showSource'], false);

    // 模拟「进程重启」：清掉内存缓存，重新 prepare 再读（文件还在原地）
    snap.debugReset();
    snap.debugUseDirectory(tmpDir.path);
    await snap.prepare();
    final afterRestart = snap.read();
    expect(afterRestart, isNotNull, reason: '重启后快照必须还在（这是核心诉求）');
    expect(afterRestart!['fontSize'], 19.0, reason: '重启后字号必须保持');
  });

  test('prepare 未拿到目录时 write 返回 false 且不抛异常（退化到 prefs）', () {
    final snap = SyncSnapshot('never_prepared.json');
    snap.debugReset();
    // 不注入目录、也不 prepare：模拟 path_provider 不可用
    expect(
      snap.write(<String, Object?>{'a': 1}),
      false,
      reason: '没有目录时 write 必须安全失败，绝不能让调用方崩',
    );
    expect(snap.read(), isNull);
    expect(snap.describeUnavailableReason(), 'dirUnavailable');
  });

  test('describeUnavailableReason 能区分 fileMissing / ok', () async {
    final snap = SyncSnapshot('probe_reason.json');
    snap.debugReset();
    snap.debugUseDirectory(tmpDir.path);
    await snap.prepare();

    expect(
      snap.describeUnavailableReason(),
      'fileMissing',
      reason: '目录有了但文件还没写，必须是 fileMissing',
    );

    snap.write(<String, Object?>{'k': 'v'});
    expect(snap.describeUnavailableReason(), 'ok');
  });

  test('OverlaySettings.toMap/fromMap 往返必须保真（全部 8 个字段）', () {
    const original = OverlaySettings(
      fontSize: 21.0,
      opacity: 0.25,
      position: SubtitlePosition.top,
      order: SubtitleOrder.sourceFirst,
      backgroundColor: SubtitleBgColor.midnight,
      showSource: false,
      showTarget: true,
      showRowIcons: false,
    );

    final map = original.toMap();
    final restored = OverlaySettings.fromMap(map);

    expect(restored, original, reason: '序列化往返必须逐字段相等');
    expect(restored.fontSize, 21.0);
    expect(restored.opacity, 0.25);
    expect(restored.position, SubtitlePosition.top);
    expect(restored.order, SubtitleOrder.sourceFirst);
    expect(restored.showSource, false);
    expect(restored.showRowIcons, false);
  });

  test('JSON 解码后的 int 型 double 字段不得回退默认值', () {
    // jsonDecode 会把 19.0 解成 int 19；fromMap 必须用 num 读，
    // 否则 19.0 会静默变回 16.0（默认值）—— 表现就是「重启回默认」。
    final restored = OverlaySettings.fromMap(<Object?, Object?>{
      'fontSize': 19, // int，不是 double
      'opacity': 0, // int 0，非法值应被 clamp 到 minOpacity
      'position': 'center',
      'order': 'sourceFirst',
      'backgroundColor': 'midnight',
      'showSource': true,
      'showTarget': false,
      'showRowIcons': false,
    });

    expect(restored.fontSize, 19.0, reason: 'int 型字号必须被正确还原成 19.0');
    expect(restored.position, SubtitlePosition.center);
    expect(restored.order, SubtitleOrder.sourceFirst);
    expect(restored.showTarget, false);
    expect(restored.showRowIcons, false);
  });
}