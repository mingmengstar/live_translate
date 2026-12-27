/// 业务设置（语言 / 模型 / VAD）的 JSON 快照落盘测试
///
/// ## 为什么必须单独测
///
/// 用户反复反馈「杀掉后台再进，配置全回默认」。根因是 `prefs.setXxx()`
/// 的 Future 只等到「写入内存」，不代表字节已经落盘；进程被划掉时
/// 那次异步刷盘经常还没发生。修法是 `SyncSnapshot` 同步写一份 JSON。
///
/// 但这条路只要有一个环节错，就会**静默**退回旧行为 ——
/// 表现和没改一模一样，线上又没人能立刻发现。所以三个点必须钉死：
/// 1. `toMap()` / `restoreFromSnapshot()` 必须无损往返（含全部业务设置）；
/// 2. 快照里的脏数据（旧语种 / 旧枚举名 / 错误类型）必须退回默认，不能抛；
/// 3. 快照坏了（半截 JSON）不能锁死设置，必须还能从 prefs 读。
library live_translate.test.app_settings_snapshot_test;

import 'package:flutter_test/flutter_test.dart';

import 'package:live_translate/core/audio/vad/vad_types.dart';
import 'package:live_translate/core/engine/mt_acceleration_backend.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/service/app_settings.dart';

void main() {
  setUp(() => AppSettingsStore.instance.debugReset());
  tearDown(() => AppSettingsStore.instance.debugReset());

  group('快照往返（toMap → restoreFromSnapshot）', () {
    test('8 个字段全部无损往返', () async {
      final store = AppSettingsStore.instance;
      await store.saveLanguages(
        asrLanguage: 'ja',
        mtSourceLang: 'zh',
        mtTargetLang: 'en',
      );
      await store.saveModelChoice(
        // 日语识别用多语种模型（没有日语专用 ASR 权重）
        asrVariant: AsrModelVariant.multilingual,
        mtVariant: MtModelVariant.hyMt2StreamRevise,
        withVad: false,
        vadBackend: VadBackend.ten,
        mtAcceleration: MtAccelerationBackend.hexagonNpu,
      );

      final snapshot = store.toMap();

      // 模拟「进程被杀后重新启动」：内存清空，只留快照字节。
      store.debugReset();
      expect(store.asrLanguage, AppSettingsStore.defaultAsrLanguage);

      store.restoreFromSnapshot(snapshot);

      expect(store.asrLanguage, 'ja');
      expect(store.mtSourceLang, 'zh');
      expect(store.mtTargetLang, 'en');
      expect(store.asrVariant, AsrModelVariant.multilingual);
      expect(store.mtVariant, MtModelVariant.hyMt2StreamRevise);
      expect(store.withVad, isFalse);
      expect(store.vadBackend, VadBackend.ten);
      expect(store.mtAcceleration, MtAccelerationBackend.hexagonNpu);
    });

    test('快照里的键名稳定（改名会让老用户的配置静默丢失）', () async {
      final store = AppSettingsStore.instance;
      await store.saveLanguages(asrLanguage: 'ja');

      expect(store.toMap().keys.toSet(), {
        'asrLanguage',
        'mtSourceLang',
        'mtTargetLang',
        'asrVariant',
        'mtVariant',
        'withVad',
        'vadBackend',
        'mtAcceleration',
        // v0.20.0：多 ASR 引擎可切换，选中的引擎 id 必须落盘
        'asrEngine',
        // v0.21.0：下载源策略（官方 / 自动 / 优先镜像）也要记住，
        // 否则 DNS 不通的网络每次都要重新切一次
        'downloadMirror',
        // v0.28.7：定稿二遍校正开关（用离线模型重跑定稿那一句）
        'secondPass',
        // v0.28.9：ASR 计算后端（NPU/NNAPI）开关
        'asrNpu',
        // v0.33.0：界面主题模式与莫奈配色
        'themeMode',
        'themePalette',
      }, reason: '键名是磁盘格式的一部分，改动必须配迁移逻辑');
    });
  });

  group('快照容错（旧版本 / 手工改坏的文件不能让 App 崩）', () {
    test('已删除的语种代码退回默认，不会让下拉框抛断言', () {
      // 'ko' 在 v0.8.0 已被移除。留着它 DropdownButton 的 value
      // 找不到 item，会直接抛断言。
      AppSettingsStore.instance.restoreFromSnapshot({
        'asrLanguage': 'ko',
        'mtSourceLang': 'xx',
        'mtTargetLang': 'zh',
      });

      expect(AppSettingsStore.instance.asrLanguage, 'en');
      expect(AppSettingsStore.instance.mtSourceLang, 'en');
      expect(AppSettingsStore.instance.mtTargetLang, 'zh');
    });

    test('源语言 == 目标语言时自愈（否则两个下拉框同时崩）', () {
      AppSettingsStore.instance.restoreFromSnapshot({
        'mtSourceLang': 'ja',
        'mtTargetLang': 'ja',
      });

      final store = AppSettingsStore.instance;
      expect(store.mtSourceLang, isNot(store.mtTargetLang));
    });

    test('未知枚举名退回默认，不抛 ArgumentError', () {
      AppSettingsStore.instance.restoreFromSnapshot({
        'asrVariant': 'deletedVariant',
        'mtVariant': 'deletedVariant',
        'vadBackend': 'deletedBackend',
        'mtAcceleration': 'deletedBackend',
      });

      final store = AppSettingsStore.instance;
      expect(store.asrVariant, AppSettingsStore.defaultAsrVariant);
      expect(store.mtVariant, AppSettingsStore.defaultMtVariant);
      expect(store.vadBackend, AppSettingsStore.defaultVadBackend);
      expect(store.mtAcceleration, AppSettingsStore.defaultMtAcceleration);
    });

    test('energy 后端不能被恢复成用户选择（它不是可选方案）', () {
      AppSettingsStore.instance.restoreFromSnapshot({'vadBackend': 'energy'});
      expect(AppSettingsStore.instance.vadBackend, VadBackend.silero);
    });

    test('字段类型不对时退回默认，不抛异常', () {
      // 手工改文件 / 上一个版本用数字存 bool 都可能出现这种数据
      AppSettingsStore.instance.restoreFromSnapshot({
        'withVad': 'true',
        'asrLanguage': 42,
        'mtSourceLang': null,
        'mtVariant': ['hyMt3StreamRevise'],
      });

      final store = AppSettingsStore.instance;
      expect(store.withVad, AppSettingsStore.defaultWithVad);
      expect(store.asrLanguage, AppSettingsStore.defaultAsrLanguage);
      expect(store.mtSourceLang, AppSettingsStore.defaultMtSourceLang);
      expect(store.mtVariant, AppSettingsStore.defaultMtVariant);
    });

    test('空 map 全部退回默认（半截快照的情况）', () {
      AppSettingsStore.instance.restoreFromSnapshot({});

      final store = AppSettingsStore.instance;
      expect(store.asrLanguage, AppSettingsStore.defaultAsrLanguage);
      expect(store.mtSourceLang, AppSettingsStore.defaultMtSourceLang);
      expect(store.mtTargetLang, AppSettingsStore.defaultMtTargetLang);
      expect(store.asrVariant, AppSettingsStore.defaultAsrVariant);
      expect(store.mtVariant, AppSettingsStore.defaultMtVariant);
      expect(store.withVad, AppSettingsStore.defaultWithVad);
      expect(store.vadBackend, AppSettingsStore.defaultVadBackend);
      expect(store.mtAcceleration, AppSettingsStore.defaultMtAcceleration);
    });
  });

  group('快照文件本体', () {
    test('文件名固定为 app_settings.json（改名等于丢配置）', () {
      expect(AppSettingsStore.kFileName, 'app_settings.json');
    });

    test('未 prepare 时读快照返回 null，不抛', () {
      // 测试环境没有真实目录：这条路必须安静失败，
      // 上层据此退回 prefs，而不是整个 load() 崩掉。
      final snapshot = AppSettingsStore.instance.snapshotForTesting;
      expect(() => snapshot.read(), returnsNormally);
    });

    test('debugReset 之后快照读写不会污染下一个用例', () {
      final snapshot = AppSettingsStore.instance.snapshotForTesting;
      snapshot.debugReset();
      AppSettingsStore.instance.debugReset();
      expect(AppSettingsStore.instance.isLoaded, isFalse);
    });
  });
}
