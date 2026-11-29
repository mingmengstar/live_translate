/// VAD 多后端（Silero / Ten）回归测试
///
/// 这组断言全部是「防静默失败」性质。VAD 换后端不换 API ——
/// `VadModelConfig` 里同时带 silero / ten 两组参数，原生按「哪个 model
/// 路径非空」选用。所以任何一处漏传都不会报错，只会**行为不对**：
///
/// - `VadService._configToMap()` 漏 key → worker 读到 null 套默认值 →
///   用户选了 Ten 却还在跑 Silero；
/// - `ModelStorage.vadReady` 只认 `silero_vad.onnx` → 下了 Ten 被判「没 VAD」；
/// - `ModelCatalog.pack()` 不带后端 → 用户想下 Ten，下到的却是 Silero；
/// - `Ten VAD` 的 `windowSize` 抄成 512 → 输出全 0 或恒判语音。
///
/// 每一条都对应上面一种失败模式，删掉任何一条都会让那类问题重新变成
/// 「只有真机上才看得出来」。
library live_translate.test.vad_backend_test;

import 'package:flutter_test/flutter_test.dart';

import 'package:live_translate/core/audio/vad/model_vad_backend.dart';
import 'package:live_translate/core/audio/vad/vad_types.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/model/model_storage.dart';
import 'package:live_translate/core/service/app_settings.dart';

void main() {
  group('VadBackend 枚举与可选项', () {
    test('可选项只有两个模型后端，不含能量 VAD', () {
      expect(kVadSelectableBackends, [VadBackend.silero, VadBackend.ten]);
      // 能量 VAD 是「两个模型都没有」时的自动兜底，不是用户选项。
      // 列进选项会让人误以为它是「轻量版好选择」。
      expect(kVadSelectableBackends.contains(VadBackend.energy), isFalse);
    });

    test('每个后端都有非空显示名与说明（UI 不能出现空白项）', () {
      for (final backend in VadBackend.values) {
        expect(vadBackendLabel(backend).trim(), isNotEmpty);
        expect(vadBackendDescription(backend).trim(), isNotEmpty);
      }
    });

    test('wire 编解码可往返（跨 isolate 只传字符串）', () {
      for (final backend in VadBackend.values) {
        expect(vadBackendFromWire(vadBackendToWire(backend)), backend);
      }
    });

    test('未知 wire 值退回能量 VAD（不能抛异常）', () {
      expect(vadBackendFromWire(''), VadBackend.energy);
      expect(vadBackendFromWire('firered'), VadBackend.energy);
    });
  });

  group('VadConfig 双后端字段', () {
    test('默认不指定后端（走旧 preferSilero 逻辑）', () {
      const config = VadConfig();
      expect(config.preferredBackend, isNull);
      expect(config.sileroModelPath, isNull);
      expect(config.tenVadModelPath, isNull);
      // 旧字段必须保留默认 true，否则既有调用方行为突变
      expect(config.preferSilero, isTrue);
    });

    test('copyWith 能各自独立设置两条模型路径', () {
      const base = VadConfig();
      final onlySilero = base.copyWith(sileroModelPath: '/m/silero_vad.onnx');
      expect(onlySilero.sileroModelPath, '/m/silero_vad.onnx');
      expect(onlySilero.tenVadModelPath, isNull);

      final onlyTen = base.copyWith(tenVadModelPath: '/m/ten-vad.onnx');
      expect(onlyTen.sileroModelPath, isNull);
      expect(onlyTen.tenVadModelPath, '/m/ten-vad.onnx');

      final both = base.copyWith(
        sileroModelPath: '/m/silero_vad.onnx',
        tenVadModelPath: '/m/ten-vad.onnx',
        preferredBackend: VadBackend.ten,
      );
      expect(both.sileroModelPath, isNotNull);
      expect(both.tenVadModelPath, isNotNull);
      expect(both.preferredBackend, VadBackend.ten);
    });
  });

  group('窗口大小（给错不报错，只会静默判错）', () {
    test('Silero 是 512，Ten 是 256', () {
      // 抄错的后果：模型输出全 0 或恒判语音，排查起来毫无线索。
      expect(kSileroWindowSize, 512);
      expect(kTenVadWindowSize, 256);
    });

    test('两个常量不能相等（否则说明有人复制粘贴忘了改）', () {
      expect(kSileroWindowSize == kTenVadWindowSize, isFalse);
    });
  });

  group('ModelStorage 双 VAD 检测', () {
    test('文件名常量与清单一致', () {
      expect(ModelStorage.sileroVadFileName, ModelCatalog.sileroVad.fileName);
      expect(ModelStorage.tenVadFileName, ModelCatalog.tenVad.fileName);
      // 旧名必须仍然指向 Silero，否则历史调用方全部失效
      expect(ModelStorage.vadFileName, ModelStorage.sileroVadFileName);
    });

    test('只装 Silero 时 vadReady 为真、hasTenVad 为假', () {
      final status = ModelStatus(
        directoryPath: '/tmp',
        presentFiles: [ModelStorage.sileroVadFileName],
      );
      expect(status.hasSileroVad, isTrue);
      expect(status.hasTenVad, isFalse);
      expect(status.vadReady, isTrue);
    });

    test('只装 Ten 时 vadReady 也为真（旧实现这里是 false）', () {
      final status = ModelStatus(
        directoryPath: '/tmp',
        presentFiles: [ModelStorage.tenVadFileName],
      );
      expect(status.hasSileroVad, isFalse);
      expect(status.hasTenVad, isTrue);
      expect(
        status.vadReady,
        isTrue,
        reason: '只认 silero_vad.onnx 的旧实现会把「装了 Ten」判成「没有 VAD」',
      );
    });

    test('两个都没装时 vadReady 为假（不是崩，是兜底能量 VAD）', () {
      const status = ModelStatus(directoryPath: '/tmp', presentFiles: []);
      expect(status.vadReady, isFalse);
      expect(status.hasSileroVad, isFalse);
      expect(status.hasTenVad, isFalse);
    });

    test('isVadFileName 两个后端都认，别的文件名不认', () {
      expect(ModelStorage.isVadFileName('silero_vad.onnx'), isTrue);
      expect(ModelStorage.isVadFileName('ten-vad.onnx'), isTrue);
      expect(ModelStorage.isVadFileName('ten-vad.int8.onnx'), isFalse);
      expect(ModelStorage.isVadFileName('encoder-multi-int8.onnx'), isFalse);
      expect(ModelStorage.isVadFileName('tokens-multi.txt'), isFalse);
    });

    test('VAD 不是 ASR / MT，不会污染 asrReady / mtReady', () {
      final status = ModelStatus(
        directoryPath: '/tmp',
        presentFiles: ModelStorage.vadFileNames.toList(),
      );
      expect(status.asrReady, isFalse);
      expect(status.mtReady, isFalse);
      expect(status.hasAnyAsrFile, isFalse);
    });
  });

  group('ModelCatalog Ten VAD 条目', () {
    test('直链与字节数与 HANDOVER 实测一致', () {
      expect(ModelCatalog.tenVad.url, contains('k2-fsa/sherpa-onnx'));
      expect(ModelCatalog.tenVad.url.endsWith('ten-vad.onnx'), isTrue);
      // 332,211 字节是实测 HEAD 的 Content-Length；
      // 写错会让下载完整性判定永远失败（written != sizeBytes → 无限重试）。
      expect(ModelCatalog.tenVad.sizeBytes, 332211);
      expect(ModelCatalog.tenVad.role, ModelFileRole.vad);
    });

    test('所有 VAD 条目都是 https 且体积为正', () {
      expect(ModelCatalog.vadFiles.length, 2);
      for (final file in ModelCatalog.vadFiles) {
        expect(file.url.startsWith('https://'), isTrue);
        expect(file.sizeBytes, greaterThan(0));
        expect(file.role, ModelFileRole.vad);
      }
    });

    test('两个 VAD 文件名唯一（否则落盘互相覆盖）', () {
      final names = ModelCatalog.vadFiles.map((f) => f.fileName).toList();
      expect(names.toSet().length, names.length);
    });

    test('Ten 比 Silero 小（不符合说明文字就该改文案或地址）', () {
      expect(
        ModelCatalog.tenVad.sizeBytes,
        lessThan(ModelCatalog.sileroVad.sizeBytes),
      );
    });

    test('vadFileForBackend 按名解析，未知值退回 Silero', () {
      expect(ModelCatalog.vadFileForBackend('ten').fileName, 'ten-vad.onnx');
      expect(
        ModelCatalog.vadFileForBackend('silero').fileName,
        'silero_vad.onnx',
      );
      expect(ModelCatalog.vadFileForBackend(null).fileName, 'silero_vad.onnx');
      expect(
        ModelCatalog.vadFileForBackend('energy').fileName,
        'silero_vad.onnx',
        reason: 'energy 不是可下载模型，退回 Silero 而不是崩',
      );
    });
  });

  group('ModelCatalog.pack 带 VAD 后端', () {
    test('默认（不传后端）仍打包 Silero，行为与 v1.0 一致', () {
      final pack = ModelCatalog.pack();
      final vad = pack.files.where((f) => f.role == ModelFileRole.vad).toList();
      expect(vad.length, 1);
      expect(vad.single.fileName, 'silero_vad.onnx');
      expect(pack.files.length, 6);
    });

    test('指定 ten 时打包 Ten VAD', () {
      final pack = ModelCatalog.pack(vadBackend: 'ten');
      final vad = pack.files.where((f) => f.role == ModelFileRole.vad).toList();
      expect(vad.single.fileName, 'ten-vad.onnx');
      expect(pack.files.length, 6);
    });

    test('不同 VAD 后端的 packId 不同（否则续传归属会串）', () {
      expect(
        ModelCatalog.pack().id,
        isNot(ModelCatalog.pack(vadBackend: 'ten').id),
      );
    });

    test('关掉 VAD 时不管选哪个后端都不含 VAD 文件', () {
      for (final backend in ['silero', 'ten']) {
        final pack = ModelCatalog.pack(withVad: false, vadBackend: backend);
        expect(pack.files.any((f) => f.role == ModelFileRole.vad), isFalse);
      }
    });
  });

  group('按需下载：ASR / VAD / MT 三条独立通道', () {
    test('ASR 包只有四件套，不含 VAD 与 MT', () {
      final pack = ModelCatalog.asrOnlyPack(variant: AsrModelVariant.chinese);
      expect(pack.files.length, 4);
      expect(pack.files.any((f) => f.role == ModelFileRole.vad), isFalse);
      expect(pack.files.any((f) => f.role == ModelFileRole.mt), isFalse);
      expect(pack.mtSpec, isNull);
    });

    test('VAD 包只有一个文件（所以「只想补 324KB」不再是 1.4GB 按钮）', () {
      final silero = ModelCatalog.vadOnlyPack(backendName: 'silero');
      final ten = ModelCatalog.vadOnlyPack(backendName: 'ten');
      expect(silero.files.length, 1);
      expect(ten.files.length, 1);
      expect(silero.files.single.fileName, 'silero_vad.onnx');
      expect(ten.files.single.fileName, 'ten-vad.onnx');
      expect(ten.totalBytes, ModelCatalog.tenVad.sizeBytes);
    });

    test('MT 包只有一份权重，且带 mtSpec（提示词模板靠它）', () {
      for (final variant in MtModelVariant.values) {
        final pack = ModelCatalog.mtOnlyPack(mtVariant: variant);
        expect(pack.files.length, 1);
        expect(pack.files.single.role, ModelFileRole.mt);
        expect(pack.mtSpec, isNotNull);
        expect(pack.mtSpec!.variant, variant);
      }
    });

    test('三个通道的 packId 互不相同，也不同于整体包', () {
      // packId 是断点续传 / 进度归属的判断依据。撞了会出现
      // 「下 ASR 时 VAD 卡片也跳进度」这种串台。
      final ids = <String>{
        ModelCatalog.asrOnlyPack().id,
        ModelCatalog.vadOnlyPack(backendName: 'silero').id,
        ModelCatalog.vadOnlyPack(backendName: 'ten').id,
        ModelCatalog.mtOnlyPack().id,
        ModelCatalog.pack().id,
      };
      expect(ids.length, 5, reason: 'packId 出现重复：$ids');
    });

    test('每个独立包内部文件名唯一', () {
      final packs = [
        ModelCatalog.asrOnlyPack(variant: AsrModelVariant.multilingual),
        ModelCatalog.vadOnlyPack(backendName: 'silero'),
        ModelCatalog.vadOnlyPack(backendName: 'ten'),
        ModelCatalog.mtOnlyPack(mtVariant: MtModelVariant.hyMt3StreamRevise),
      ];
      for (final pack in packs) {
        final names = pack.files.map((f) => f.fileName).toList();
        expect(names.toSet().length, names.length);
      }
    });

    test('每个独立包的 label / description 都非空（UI 不能出现空白卡片）', () {
      final packs = [
        for (final v in AsrModelVariant.values) ModelCatalog.asrOnlyPack(variant: v),
        for (final b in ['silero', 'ten']) ModelCatalog.vadOnlyPack(backendName: b),
        for (final v in MtModelVariant.values) ModelCatalog.mtOnlyPack(mtVariant: v),
      ];
      for (final pack in packs) {
        expect(pack.label.trim(), isNotEmpty);
        expect(pack.description.trim(), isNotEmpty);
        expect(pack.totalBytes, greaterThan(0));
      }
    });
  });

  group('AppSettingsStore VAD 后端持久化', () {
    setUp(() => AppSettingsStore.instance.debugReset());

    test('默认是 Silero（主场景是看视频，Ten 对 BGM 更易误触发）', () {
      expect(AppSettingsStore.instance.vadBackend, VadBackend.silero);
      expect(AppSettingsStore.defaultVadBackend, VadBackend.silero);
    });

    test('saveModelChoice 能单独改后端，且不影响其他字段', () async {
      final store = AppSettingsStore.instance;
      await store.saveModelChoice(vadBackend: VadBackend.ten);
      expect(store.vadBackend, VadBackend.ten);
      // 其他字段不受影响
      expect(store.withVad, isTrue);
    });

    test('写入 energy 会被拦下（不是用户可选方案）', () async {
      final store = AppSettingsStore.instance;
      await store.saveModelChoice(vadBackend: VadBackend.energy);
      expect(
        store.vadBackend,
        VadBackend.silero,
        reason: 'energy 若被存进去，下拉框的 value 会不在 items 里直接抛断言',
      );
    });

    test('debugReset 能把后端还原成 Silero', () async {
      final store = AppSettingsStore.instance;
      await store.saveModelChoice(vadBackend: VadBackend.ten);
      store.debugReset();
      expect(store.vadBackend, VadBackend.silero);
    });
  });
}
