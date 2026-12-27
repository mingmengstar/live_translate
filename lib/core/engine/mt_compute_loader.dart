import 'mt_acceleration_backend.dart';

/// A successfully prepared runtime. Availability alone does not prove offload.
class MtComputeLoadResult<T> {
  const MtComputeLoadResult({
    required this.runtime,
    required this.backend,
    this.fallbackReason,
  });

  final T runtime;
  final MtAccelerationBackend backend;
  final String? fallbackReason;

  String get description => fallbackReason != null
      ? 'CPU（NPU 回退：$fallbackReason）'
      : backend == MtAccelerationBackend.hexagonNpu
      ? 'Hexagon NPU（已请求把计算层卸载到 NPU；算子分配由运行时决定）'
      : 'CPU';
}

/// Try NPU once, disposing a rejected/failed runtime before loading CPU once.
/// The callbacks keep native loading and inference inside the worker isolate,
/// while allowing lifecycle/fallback tests without a model or Android device.
Future<MtComputeLoadResult<T>> loadMtCompute<T>({
  required MtAccelerationBackend requested,
  required Future<List<MtComputeDevice>> Function() enumerateDevices,
  required Future<T> Function(
    MtAccelerationBackend backend,
    List<String> devices,
  )
  spawn,
  required bool Function(T runtime, String deviceName) hasRequestedNpu,
  required Future<void> Function(T runtime) prepare,
  required Future<void> Function(T runtime) dispose,
}) async {
  Future<T> loadCpu() async {
    final runtime = await spawn(MtAccelerationBackend.cpu, const <String>[]);
    try {
      await prepare(runtime);
      return runtime;
    } catch (error, stack) {
      try {
        await dispose(runtime);
      } catch (disposeError, disposeStack) {
        Error.throwWithStackTrace(
          StateError(
            'CPU 加载失败: $error\n$stack\n'
            'CPU 资源释放也失败: $disposeError\n$disposeStack',
          ),
          stack,
        );
      }
      Error.throwWithStackTrace(StateError('CPU 加载失败: $error\n$stack'), stack);
    }
  }

  if (requested == MtAccelerationBackend.cpu) {
    return MtComputeLoadResult(
      runtime: await loadCpu(),
      backend: MtAccelerationBackend.cpu,
    );
  }

  T? candidate;
  late final String reason;
  try {
    final devices = await enumerateDevices();
    final hexagon = devices.where((device) => device.isHexagon).firstOrNull;
    if (hexagon == null) {
      final available = devices.isEmpty ? '无' : devices.join(', ');
      reason =
          '未枚举到 Hexagon HTP 设备（运行时设备：$available）；'
          '请检查 FastRPC 驱动 libcdsprpc.so 的加载日志';
    } else {
      final runtime = await spawn(requested, [hexagon.name]);
      candidate = runtime;
      if (!hasRequestedNpu(runtime, hexagon.name)) {
        reason = '模型运行时未枚举到所选设备 ${hexagon.name}';
      } else {
        await prepare(runtime);
        return MtComputeLoadResult(runtime: runtime, backend: requested);
      }
    }
  } catch (error, stack) {
    reason = 'NPU 加载或会话创建失败: $error\n$stack';
  }
  if (candidate != null) await dispose(candidate);
  try {
    return MtComputeLoadResult(
      runtime: await loadCpu(),
      backend: MtAccelerationBackend.cpu,
      fallbackReason: reason,
    );
  } catch (cpuError, cpuStack) {
    Error.throwWithStackTrace(
      StateError(
        'CPU 回退失败: $cpuError\n$cpuStack\n'
        'NPU 尝试失败（回退前已释放）: $reason',
      ),
      cpuStack,
    );
  }
}
