import 'package:llama_cpp_dart/llama_cpp_dart.dart';

import 'mt_acceleration_backend.dart';

/// Build llama.cpp parameters without allowing a CPU request to auto-select a
/// registered accelerator. In llama.cpp's API, `devices: []` means "all
/// available devices"; `mainGpu: -1` with `SplitMode.none` explicitly clears
/// that device list after native backend discovery.
ModelParams buildMtModelParams({
  required String path,
  required MtAccelerationBackend backend,
  List<String> devices = const <String>[],
}) {
  final cpuOnly = backend == MtAccelerationBackend.cpu;
  return ModelParams(
    path: path,
    gpuLayers: backend.gpuLayers,
    devices: devices,
    splitMode: cpuOnly ? SplitMode.none : SplitMode.layer,
    mainGpu: cpuOnly ? -1 : 0,
  );
}
