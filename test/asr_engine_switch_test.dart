/// 多 ASR 引擎（v0.20.0）守护测试
///
/// 覆盖四件事：
/// 1. **清单完整性**：每个可下载引擎的文件角色/地址/体积都必须合法，
///    文件名不能和流式四件套撞（撞了会互相覆盖 + 加载错权重）；
/// 2. **modelType 正确性**：写错不会报错，只会「解码出空字符串」——
///    这种静默失败必须由测试钉死；
/// 3. **引擎 id 唯一且可查**；
/// 4. **未接入引擎不可选**：Vosk / whisper.cpp 的 APK 里没有原生库，
///    必须标记 unavailable 而不是假装能用。
library live_translate.test.asr_engine_switch_test;

import 'package:flutter_test/flutter_test.dart';

import 'package:live_translate/core/engine/engine.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/model/model_storage.dart';
import 'package:live_translate/core/service/app_settings.dart';

void main() {
  group('ASR 引擎清单', () {
    test('流式引擎 id 与 SherpaASREngine 一致（否则选了切不过去）', () {
      expect(ModelCatalog.streamingEngineId, SherpaASREngine.kEngineId);
      expect(ModelCatalog.streamingEngineSpec().family,
          AsrEngineFamily.streamingZipformer);
    });

    test('每个引擎的文件角色/地址/体积都合法', () {
      for (final spec in ModelCatalog.engineSpecs) {
        expect(spec.label.trim(), isNotEmpty, reason: '${spec.engineId} 缺显示名');
        expect(spec.description.trim(), isNotEmpty,
            reason: '${spec.engineId} 缺说明');

        if (!spec.isAvailable) {
          // 未接入的引擎必须给出原因，且不该有可下载文件
          expect(spec.unavailableReason?.trim(), isNotEmpty,
              reason: '${spec.engineId} 不可用但没写原因');
          expect(spec.files, isEmpty);
          continue;
        }

        expect(spec.files.length, greaterThanOrEqualTo(2),
            reason: '${spec.engineId} 至少要有模型 + 词表两个文件');
        for (final f in spec.files) {
          expect(f.url.startsWith('https://'), isTrue,
              reason: '${f.fileName} 地址不是 https');
          expect(f.sizeBytes, greaterThan(0),
              reason: '${f.fileName} sizeBytes 非法（进度条会算不出比例）');
          expect(f.fileName.trim(), isNotEmpty);
        }
        // 必须有词表，否则 recognizer 建不出来
        expect(spec.fileForRole(ModelFileRole.asrTokens), isNotNull,
            reason: '${spec.engineId} 缺 tokens');
      }
    });

    test('所有引擎的文件名互不冲突（可共存于同一目录）', () {
      final seen = <String, String>{};
      final specs = [
        ModelCatalog.streamingEngineSpec(variant: AsrModelVariant.zhEn),
        ...ModelCatalog.engineSpecs,
      ];
      for (final spec in specs) {
        for (final f in spec.files) {
          final existing = seen[f.fileName];
          expect(existing, isNull,
              reason: '${f.fileName} 同时属于 $existing 和 ${spec.engineId}，'
                  '装两套会互相覆盖');
          seen[f.fileName] = spec.engineId;
        }
      }
    });

    test('离线引擎的权重绝不能用 encoder-/decoder- 前缀', () {
      // 用了就会被 ModelStorage.matchRole 当成流式四件套的一部分，
      // 于是「装了 Whisper」被判定成「流式 ASR 就绪」→ 加载 zipformer 失败。
      for (final spec in ModelCatalog.engineSpecs) {
        for (final f in spec.files) {
          expect(
            f.fileName.startsWith('encoder') || f.fileName.startsWith('decoder'),
            isFalse,
            reason: '${spec.engineId} 的 ${f.fileName} 用了流式前缀，会污染 asrReady',
          );
        }
      }
    });

    test('modelType 必须是 sherpa-onnx 认识的家族名', () {
      const known = {
        'zipformer2',
        'sense_voice',
        'whisper',
        'paraformer',
        'wenet_ctc',
      };
      for (final spec in ModelCatalog.engineSpecs) {
        if (!spec.isAvailable) continue;
        expect(known.contains(spec.modelType), isTrue,
            reason: '${spec.engineId} 的 modelType=${spec.modelType} 不在白名单内');
      }
      expect(ModelCatalog.streamingEngineSpec().modelType, 'zipformer2');
    });

    test('引擎 id 唯一', () {
      final ids = [
        ModelCatalog.streamingEngineId,
        ...ModelCatalog.engineSpecs.map((s) => s.engineId),
      ];
      expect(ids.toSet().length, ids.length, reason: '存在重复引擎 id：$ids');
    });

    test('engineSpecById 能查到自己，未知 id 返回 null', () {
      for (final spec in ModelCatalog.engineSpecs) {
        expect(ModelCatalog.engineSpecById(spec.engineId)?.engineId,
            spec.engineId);
      }
      expect(ModelCatalog.engineSpecById('not_a_engine'), isNull);
      expect(ModelCatalog.engineSpecById(null), isNull);
      expect(ModelCatalog.engineSpecById(''), isNull);
    });

    test('Vosk / whisper.cpp 标记为不可用（APK 没有对应原生库）', () {
      expect(ModelCatalog.voskEngine.isAvailable, isFalse);
      expect(ModelCatalog.whisperCppEngine.isAvailable, isFalse);
      expect(ModelCatalog.voskEngine.unavailableReason, isNotNull);
      expect(ModelCatalog.whisperCppEngine.unavailableReason, isNotNull);
    });

    test('engineOnlyPack 的 id 与语种包不冲突', () {
      final ids = <String>{
        ModelCatalog.asrOnlyPack(variant: AsrModelVariant.zhEn).id,
        for (final spec in ModelCatalog.engineSpecs)
          if (spec.isAvailable) ModelCatalog.engineOnlyPack(spec).id,
      };
      expect(ids.length,
          ModelCatalog.engineSpecs.where((s) => s.isAvailable).length + 1);
    });
  });

  group('ModelStorage 对离线权重的识别', () {
    test('model-*.onnx + tokens-*.txt 视为离线 ASR 就绪', () {
      final spec = ModelCatalog.whisperEngine;
      final status = ModelStatus(
        directoryPath: '/tmp',
        presentFiles: spec.files.map((f) => f.fileName).toList(),
      );
      expect(status.hasOfflineAsrModel, isTrue);
      expect(status.hasAnyAsrEngine, isTrue);
      // 四件套判据仍然不通过（离线引擎本来就没有 joiner）
      expect(status.asrReady, isFalse);
      expect(
        status.hasAllFiles(spec.files.map((f) => f.fileName).toList()),
        isTrue,
      );
    });

    test('只有 tokens 没有 model 不算就绪', () {
      final status = ModelStatus(
        directoryPath: '/tmp',
        presentFiles: ['tokens-whisper-tiny.txt'],
      );
      expect(status.hasOfflineAsrModel, isFalse);
    });

    test('离线词表不会污染流式 asrReady / 按角色取词表（v0.40.5）', () {
      // 日语 ReazonSpeech 的词表同样叫 tokens-ja-reazon.txt，
      // 旧 matchRole('tokens') 会把它当成流式四件套的 tokens。
      final status = ModelStatus(
        directoryPath: '/tmp',
        presentFiles: const [
          'encoder-zh-en-int8.onnx',
          'decoder-zh-en-int8.onnx',
          'joiner-zh-en-int8.onnx',
          'tokens-ja-reazon.txt',
        ],
      );
      expect(status.asrReady, isFalse,
          reason: '只有离线词表，流式四件套不齐，不能判定流式就绪');
      expect(status.fileForRole('tokens'), isNull,
          reason: '流式引擎按角色取词表时不能拿到离线词表');

      // 同时存在流式词表与离线词表时，必须优先返回流式词表
      final both = ModelStatus(
        directoryPath: '/tmp',
        presentFiles: const [
          'tokens-ja-reazon.txt',
          'tokens-zh-en.txt',
        ],
      );
      expect(both.fileForRole('tokens'), 'tokens-zh-en.txt');
      expect(both.asrReady, isFalse);
    });

    test('hasAllFiles 缺一个就 false', () {
      final status = ModelStatus(
        directoryPath: '/tmp',
        presentFiles: ['model-sensevoice-int8.onnx'],
      );
      expect(
        status.hasAllFiles(['model-sensevoice-int8.onnx', 'tokens-sensevoice.txt']),
        isFalse,
      );
    });
  });

  group('ASR 引擎选择持久化', () {
    setUp(() => AppSettingsStore.instance.debugReset());
    tearDown(() => AppSettingsStore.instance.debugReset());

    test('默认是流式引擎', () {
      expect(AppSettingsStore.instance.asrEngine,
          AppSettingsStore.defaultAsrEngine);
      expect(AppSettingsStore.defaultAsrEngine,
          ModelCatalog.streamingEngineId);
    });

    test('选中引擎会往返快照', () async {
      final store = AppSettingsStore.instance;
      await store.saveModelChoice(asrEngine: ModelCatalog.whisperEngine.engineId);
      final snapshot = store.toMap();
      expect(snapshot['asrEngine'], ModelCatalog.whisperEngine.engineId);

      store.debugReset();
      expect(store.asrEngine, AppSettingsStore.defaultAsrEngine);

      store.restoreFromSnapshot(snapshot);
      expect(store.asrEngine, ModelCatalog.whisperEngine.engineId);
    });

    test('未知 / 已删除的引擎 id 退回默认，不抛异常', () {
      AppSettingsStore.instance.restoreFromSnapshot({
        'asrEngine': 'deletedEngine',
      });
      expect(AppSettingsStore.instance.asrEngine,
          AppSettingsStore.defaultAsrEngine);
    });

    test('saveModelChoice 不接受未知引擎 id', () async {
      final store = AppSettingsStore.instance;
      await store.saveModelChoice(asrEngine: 'not_a_real_engine');
      expect(store.asrEngine, AppSettingsStore.defaultAsrEngine);
    });
  });

  group('离线引擎：模型缺失时必须抛异常而不是假装成功', () {
    test('未接入引擎 initialize 抛 StateError', () async {
      final engine = SherpaOfflineASREngine(ModelCatalog.voskEngine);
      await expectLater(
        engine.initialize(language: 'zh'),
        throwsA(isA<StateError>()),
      );
      expect(engine.isInitialized, isFalse);
      await engine.dispose();
    });

    test('权重缺失时 initialize 抛 StateError 且信息可读', () async {
      final engine = SherpaOfflineASREngine(ModelCatalog.senseVoiceEngine);
      // 测试环境没有模型目录，必然缺权重
      await expectLater(
        engine.initialize(language: 'zh'),
        throwsA(isA<StateError>()),
      );
      expect(engine.isInitialized, isFalse);
      expect(engine.lastError, isNotNull);
      await engine.dispose();
    });

    test('getStatus 在未初始化时也可安全调用', () async {
      final engine = SherpaOfflineASREngine(ModelCatalog.paraformerEngine);
      final status = engine.getStatus();
      expect(status['engineId'], ModelCatalog.paraformerEngine.engineId);
      expect(status['family'], AsrEngineFamily.paraformer.name);
      expect(status['isInitialized'], false);
      expect(status['modelReady'], false);
      await engine.dispose();
    });

    test('supportedLanguages 只含该引擎真正覆盖的语种', () {
      // Paraformer / WeNet 没有日语权重
      final para = SherpaOfflineASREngine(ModelCatalog.paraformerEngine);
      expect(para.supportedLanguages.contains('ja'), isFalse);
      expect(para.supportedLanguages.contains('zh'), isTrue);
      // SenseVoice / Whisper 覆盖中日英
      final whisper = SherpaOfflineASREngine(ModelCatalog.whisperEngine);
      expect(whisper.supportedLanguages, containsAll(['zh', 'en', 'ja']));
    });
  });
}