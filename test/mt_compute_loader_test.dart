import 'package:flutter_test/flutter_test.dart';
import 'package:live_translate/core/engine/mt_acceleration_backend.dart';
import 'package:live_translate/core/engine/mt_compute_loader.dart';
import 'package:live_translate/core/engine/mt_model_params.dart';
import 'package:llama_cpp_dart/llama_cpp_dart.dart';

void main() {
  const cpu = MtAccelerationBackend.cpu;
  const npu = MtAccelerationBackend.hexagonNpu;
  const htp0 = MtComputeDevice(name: 'HTP0', registryName: 'HTP');
  const htp1 = MtComputeDevice(name: 'HTP1', registryName: 'HTP');
  Future<List<MtComputeDevice>> enumerateHtp() async => [htp0];

  test(
    'CPU load errors retain the active backend and device arguments',
    () async {
      final calls = <String>[];
      await expectLater(
        loadMtCompute<String>(
          requested: cpu,
          enumerateDevices: () async => throw StateError('must not probe'),
          spawn: (backend, devices) async {
            calls.add('spawn:${backend.name}:${devices.join(",")}');
            return 'cpu-runtime';
          },
          hasRequestedNpu: (_, _) => throw StateError('must not check NPU'),
          prepare: (_) async => throw StateError(
            'cpu native loader returned null for /model.gguf',
          ),
          dispose: (runtime) async => calls.add('dispose:$runtime'),
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('CPU 加载失败'),
              contains('cpu native loader returned null'),
              contains('model.gguf'),
            ),
          ),
        ),
      );
      expect(calls, ['spawn:cpu:', 'dispose:cpu-runtime']);
    },
  );

  test('CPU mode actively excludes native accelerator selection', () {
    final params = buildMtModelParams(path: '/model.gguf', backend: cpu);
    expect(params.gpuLayers, 0);
    expect(params.devices, isEmpty);
    expect(params.splitMode, SplitMode.none);
    expect(params.mainGpu, -1);
    // llama.cpp interprets an empty devices pointer as “use all devices”.
    // mainGpu=-1 with splitMode=none clears that implicit device list.
  });

  test('NPU mode pins the explicitly probed device', () {
    final params = buildMtModelParams(
      path: '/model.gguf',
      backend: npu,
      devices: const <String>['HTP1'],
    );
    expect(params.gpuLayers, -1);
    expect(params.devices, ['HTP1']);
    expect(params.splitMode, SplitMode.layer);
    expect(params.mainGpu, 0);
  });

  test('matches only indexed HTP devices owned by HTP/Hexagon', () {
    expect(htp0.isHexagon, isTrue);
    expect(htp1.isHexagon, isTrue);
    expect(
      const MtComputeDevice(name: 'HTP', registryName: 'HTP').isHexagon,
      isFalse,
    );
    expect(
      const MtComputeDevice(name: 'HTP0', registryName: 'OpenCL').isHexagon,
      isFalse,
    );
    expect(
      const MtComputeDevice(name: 'OpenCL0', registryName: 'HTP').isHexagon,
      isFalse,
    );
    expect(
      cpu.matchesHexagonDevice(name: 'HTP0', registryName: 'HTP'),
      isFalse,
    );
  });

  test(
    'CPU selection skips device enumeration and never requests offload',
    () async {
      final calls = <String>[];
      final result = await loadMtCompute<String>(
        requested: cpu,
        enumerateDevices: () async => throw StateError('must not probe NPU'),
        spawn: (backend, devices) async {
          calls.add('spawn:${backend.name}');
          expect(backend.gpuLayers, 0);
          expect(devices, isEmpty);
          return 'cpu';
        },
        hasRequestedNpu: (_, _) => throw StateError('must not check NPU'),
        prepare: (runtime) async => calls.add('prepare:$runtime'),
        dispose: (runtime) async => calls.add('dispose:$runtime'),
      );
      expect(calls, ['spawn:cpu', 'prepare:cpu']);
      expect(result.backend, cpu);
      expect(result.fallbackReason, isNull);
    },
  );

  test('enumerated exact device is selected and prepared', () async {
    final result = await loadMtCompute<String>(
      requested: npu,
      enumerateDevices: () async => [htp1],
      spawn: (backend, devices) async {
        expect(backend, npu);
        expect(devices, ['HTP1']);
        expect(backend.gpuLayers, -1);
        return 'npu';
      },
      hasRequestedNpu: (_, name) => name == 'HTP1',
      prepare: (_) async {},
      dispose: (_) async => fail('successful runtime must remain alive'),
    );
    expect(result.backend, npu);
    expect(result.description, contains('算子分配由运行时决定'));
  });

  test(
    'no HTP reports enumerated devices and falls back once to CPU',
    () async {
      final calls = <String>[];
      final result = await loadMtCompute<String>(
        requested: npu,
        enumerateDevices: () async => const [
          MtComputeDevice(name: 'OpenCL0', registryName: 'OpenCL'),
        ],
        spawn: (backend, devices) async {
          calls.add('spawn:${backend.name}');
          expect(devices, isEmpty);
          return 'cpu';
        },
        hasRequestedNpu: (_, _) => false,
        prepare: (runtime) async => calls.add('prepare:$runtime'),
        dispose: (runtime) async => calls.add('dispose:$runtime'),
      );
      expect(result.backend, cpu);
      expect(result.fallbackReason, contains('OpenCL0/OpenCL'));
      expect(result.fallbackReason, contains('libcdsprpc.so'));
      expect(calls, ['spawn:cpu', 'prepare:cpu']);
    },
  );

  for (final failure in [
    'enumerate',
    'spawn',
    'runtime-missing-device',
    'session',
  ]) {
    test(
      '$failure disposes rejected runtime before a single CPU fallback',
      () async {
        final calls = <String>[];
        final result = await loadMtCompute<String>(
          requested: npu,
          enumerateDevices: () async {
            if (failure == 'enumerate') throw StateError('probe failed');
            return [htp0];
          },
          spawn: (backend, devices) async {
            calls.add('spawn:${backend.name}');
            if (backend == npu && failure == 'spawn') {
              throw StateError('NPU unavailable');
            }
            return backend.name;
          },
          hasRequestedNpu: (_, _) => failure != 'runtime-missing-device',
          prepare: (runtime) async {
            calls.add('prepare:$runtime');
            if (runtime == npu.name && failure == 'session') {
              throw StateError('cannot create NPU context');
            }
          },
          dispose: (runtime) async => calls.add('dispose:$runtime'),
        );
        expect(result.backend, cpu);
        expect(result.fallbackReason, isNotNull);
        expect(calls.where((call) => call == 'spawn:cpu'), hasLength(1));
        expect(calls.last, 'prepare:cpu');
        if (failure == 'enumerate') {
          expect(calls, ['spawn:cpu', 'prepare:cpu']);
        } else {
          expect(
            calls.indexOf('dispose:hexagonNpu'),
            lessThan(calls.indexOf('spawn:cpu')),
          );
        }
      },
    );
  }

  test(
    'CPU failure retains native loader details and original stack',
    () async {
      await expectLater(
        loadMtCompute<String>(
          requested: cpu,
          enumerateDevices: () async => throw StateError('must not probe'),
          spawn: (backend, devices) async => 'cpu',
          hasRequestedNpu: (_, _) => false,
          prepare: (_) async =>
              throw StateError('CPU 引擎加载失败: native GGUF parser detail'),
          dispose: (_) async {},
        ),
        throwsA(
          isA<StateError>()
              .having(
                (error) => error.message,
                'message',
                contains('native GGUF parser detail'),
              )
              .having((error) => error.stackTrace, 'stackTrace', isNotNull),
        ),
      );
    },
  );

  test(
    'CPU session failure disposes CPU and propagates without retry loop',
    () async {
      final calls = <String>[];
      await expectLater(
        loadMtCompute<String>(
          requested: npu,
          enumerateDevices: enumerateHtp,
          spawn: (backend, _) async {
            calls.add('spawn:${backend.name}');
            if (backend == npu) throw StateError('NPU failed');
            return 'cpu';
          },
          hasRequestedNpu: (_, _) => false,
          prepare: (_) async => throw StateError('CPU failed too'),
          dispose: (runtime) async => calls.add('dispose:$runtime'),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('CPU failed too'),
          ),
        ),
      );
      expect(calls, ['spawn:hexagonNpu', 'spawn:cpu', 'dispose:cpu']);
    },
  );
}
