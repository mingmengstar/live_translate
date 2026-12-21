import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:live_translate/core/engine/engine_manager.dart';
import 'package:live_translate/core/engine/mock_mt.dart';
import 'package:live_translate/core/engine/mt_acceleration_backend.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/service/app_settings.dart';
import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/ui/main_screen.dart';

class _CapturingMt extends MockMT {
  Map<String, dynamic> received = {};
  bool disposed = false;

  @override
  Future<void> initialize({
    String? modelPath,
    String sourceLang = 'en',
    String targetLang = 'ja',
    Map<String, dynamic> config = const {},
  }) async {
    received = Map.of(config);
    isInitialized = true;
  }

  @override
  Map<String, dynamic> getStatus() => {
    ...super.getStatus(),
    'computeBackend': 'CPU',
    'requestedComputeBackend': received['mtAcceleration'],
    'availableAccelerators': <String>[],
  };

  @override
  Future<void> dispose() async {
    disposed = true;
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = AppSettingsStore.instance;
  late Directory directory;

  setUp(() async {
    await EngineManager().disposeAll();
    store.debugReset();
    SharedPreferences.setMockInitialValues({});
    directory = Directory.systemTemp.createTempSync('mt_acceleration_');
    store.snapshotForTesting.debugUseDirectory(directory.path);
  });

  tearDown(() async {
    await EngineManager().disposeAll();
    store.debugReset();
    store.snapshotForTesting.debugReset();
    directory.deleteSync(recursive: true);
  });

  test(
    'NPU choice writes prefs and disk snapshot, survives cold restoration',
    () async {
      await store.saveModelChoice(
        mtAcceleration: MtAccelerationBackend.hexagonNpu,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('app.mt_acceleration'), 'hexagonNpu');
      final bytes = File(
        '${directory.path}/${AppSettingsStore.kFileName}',
      ).readAsStringSync();
      store.debugReset();
      File(
        '${directory.path}/${AppSettingsStore.kFileName}',
      ).writeAsStringSync(bytes);
      await prefs.setString('app.mt_acceleration', 'cpu');
      await store.load();
      expect(store.mtAcceleration, MtAccelerationBackend.hexagonNpu);
    },
  );

  for (final value in [null, 'removedNpu', 1, <String>[]]) {
    test('invalid or missing snapshot backend $value defaults to CPU', () {
      store.restoreFromSnapshot({'mtAcceleration': value});
      expect(store.mtAcceleration, MtAccelerationBackend.cpu);
    });
  }

  test('legacy prefs restore NPU when snapshot does not exist', () async {
    SharedPreferences.setMockInitialValues({
      'app.mt_acceleration': 'hexagonNpu',
    });
    await store.load();
    expect(store.mtAcceleration, MtAccelerationBackend.hexagonNpu);
  });

  test(
    'manager defaults to saved choice, explicit config wins and old engine disposes',
    () async {
      await store.saveModelChoice(
        mtAcceleration: MtAccelerationBackend.hexagonNpu,
      );
      final manager = EngineManager();
      final engines = <_CapturingMt>[];
      manager.registerMTEngine('test_acceleration', () {
        final engine = _CapturingMt();
        engines.add(engine);
        return engine;
      });
      await manager.switchMTEngine(engineId: 'test_acceleration');
      expect(engines.first.received['mtAcceleration'], 'hexagonNpu');
      await manager.switchMTEngine(
        engineId: 'test_acceleration',
        config: {'mtAcceleration': 'cpu'},
      );
      expect(engines.first.disposed, true);
      expect(engines.last.received['mtAcceleration'], 'cpu');
    },
  );

  test(
    'service passes selected backend and model prompt to manual switch',
    () async {
      final service = TranslationService();
      final engine = _CapturingMt();
      service.engineManager.registerMTEngine(
        'test_service_acceleration',
        () => engine,
      );
      await service.setMtAcceleration(MtAccelerationBackend.hexagonNpu);
      await service.setMtModelVariant(MtModelVariant.hyMt2StreamRevise);
      await service.switchMTEngine('test_service_acceleration');
      expect(engine.received['mtAcceleration'], 'hexagonNpu');
      expect(engine.received['promptStyle'], 'hyMt2Stream');
      await service.engineManager.disposeAll();
      service.dispose();
    },
  );

  test('startup, reload and manual switch each forward backend explicitly', () {
    final source = File(
      'lib/core/service/translation_service.dart',
    ).readAsStringSync();
    expect(
      RegExp("'mtAcceleration': _mtAcceleration.name").allMatches(source),
      hasLength(3),
    );
  });

  testWidgets(
    'UI keeps pending choice distinct from loaded CPU, does not hot-swap on selection',
    (tester) async {
      final service = TranslationService();
      final engine = _CapturingMt();
      service.engineManager.registerMTEngine(
        'test_ui_acceleration',
        () => engine,
      );
      await service.switchMTEngine('test_ui_acceleration');
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: service,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      // v0.27.0：计算后端选项收进了二级菜单 —— 必须先点开菜单再找 chip
      final menu = find.byKey(const ValueKey('engine-menu-mt-backend'));
      await tester.ensureVisible(menu);
      await tester.pumpAndSettle();
      await tester.tap(menu);
      await tester.pumpAndSettle();
      final chip = find.widgetWithText(FilterChip, 'Hexagon NPU');
      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      await tester.tap(chip);
      await tester.pumpAndSettle();
      expect(service.mtAcceleration, MtAccelerationBackend.hexagonNpu);
      expect(store.mtAcceleration, MtAccelerationBackend.hexagonNpu);
      expect(service.engineManager.currentMT, same(engine));
      expect(engine.disposed, false);
      expect(service.mtComputeBackendNote, contains('尚未应用'));
      expect(service.mtComputeBackendNote, contains('当前加载：CPU'));
      expect(tester.widget<FilterChip>(chip).selected, true);
      expect(
        tester
            .widget<Text>(
              find.descendant(of: chip, matching: find.text('Hexagon NPU')),
            )
            .style
            ?.color,
        Colors.white,
      );
      final cpuChip = find.widgetWithText(FilterChip, 'CPU');
      expect(
        tester
            .widget<Text>(
              find.descendant(of: cpuChip, matching: find.text('CPU')),
            )
            .style
            ?.color,
        Colors.grey[300],
      );
      expect(
        find.byKey(const ValueKey('apply-mt-compute-backend')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await service.engineManager.disposeAll();
      service.dispose();
    },
  );
}
