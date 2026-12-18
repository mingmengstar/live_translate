import 'package:flutter_test/flutter_test.dart';
import 'package:live_translate/core/engine/mt_acceleration_backend.dart';
import 'package:live_translate/core/engine/mt_compute_loader.dart';

void main() {
  const cpu = MtAccelerationBackend.cpu;
  const npu = MtAccelerationBackend.hexagonNpu;

  test('HTP0 accepts current and legacy registry names, rejects OpenCL', () {
    for (final registry in ['HTP', 'Hexagon']) {
      expect(
        npu.matchesHexagonDevice(name: 'HTP0', registryName: registry),
        true,
      );
    }
    expect(
      npu.matchesHexagonDevice(name: 'HTP0', registryName: 'OpenCL'),
      false,
    );
    expect(
      npu.matchesHexagonDevice(name: 'OpenCL0', registryName: 'HTP'),
      false,
    );
  });

  test(
    'CPU selection never requests offload or evaluates NPU availability',
    () async {
      final calls = <String>[];
      final result = await loadMtCompute<String>(
        requested: cpu,
        spawn: (backend) async {
          calls.add('spawn:${backend.name}');
          expect(backend.gpuLayers, 0);
          expect(backend.devices, isEmpty);
          return 'cpu';
        },
        hasRequestedNpu: (_) => throw StateError('must not probe NPU'),
        prepare: (runtime) async => calls.add('prepare:$runtime'),
        dispose: (runtime) async => calls.add('dispose:$runtime'),
      );
      expect(calls, ['spawn:cpu', 'prepare:cpu']);
      expect(result.backend, cpu);
      expect(result.fallbackReason, isNull);
    },
  );

  test('visible NPU and prepared session retain requested backend', () async {
    final result = await loadMtCompute<String>(
      requested: npu,
      spawn: (backend) async {
        expect(backend.devices, ['HTP0']);
        expect(backend.gpuLayers, -1);
        return 'npu';
      },
      hasRequestedNpu: (_) => true,
      prepare: (_) async {},
      dispose: (_) async => fail('successful runtime must remain alive'),
    );
    expect(result.backend, npu);
    expect(result.description, contains('算子分配由运行时决定'));
  });

  for (final failure in ['spawn', 'missing-device', 'session']) {
    test('$failure disposes candidate before one CPU fallback', () async {
      final calls = <String>[];
      final result = await loadMtCompute<String>(
        requested: npu,
        spawn: (backend) async {
          calls.add('spawn:${backend.name}');
          if (backend == npu && failure == 'spawn') {
            throw StateError('NPU unavailable');
          }
          return backend.name;
        },
        hasRequestedNpu: (_) => failure != 'missing-device',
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
      if (failure != 'spawn') {
        expect(
          calls.indexOf('dispose:hexagonNpu'),
          lessThan(calls.indexOf('spawn:cpu')),
        );
      }
    });
  }

  test(
    'CPU session failure disposes CPU and propagates without retry loop',
    () async {
      final calls = <String>[];
      await expectLater(
        loadMtCompute<String>(
          requested: npu,
          spawn: (backend) async {
            calls.add('spawn:${backend.name}');
            if (backend == npu) throw StateError('NPU failed');
            return 'cpu';
          },
          hasRequestedNpu: (_) => false,
          prepare: (_) async => throw StateError('CPU failed too'),
          dispose: (runtime) async => calls.add('dispose:$runtime'),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'CPU failed too',
          ),
        ),
      );
      expect(calls, ['spawn:hexagonNpu', 'spawn:cpu', 'dispose:cpu']);
    },
  );
}
