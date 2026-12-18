/// Compute backend requested for the local translation model.
const String kHexagonNpuDeviceName = 'HTP0';

enum MtAccelerationBackend {
  /// Keep all model layers on CPU.
  cpu,

  /// Prefer the Snapdragon Hexagon HTP backend; fall back to CPU if unavailable.
  hexagonNpu,
}

extension MtAccelerationBackendProperties on MtAccelerationBackend {
  /// Device names eligible for model-layer offload.
  List<String> get devices => switch (this) {
    MtAccelerationBackend.cpu => const <String>[],
    MtAccelerationBackend.hexagonNpu => const <String>[kHexagonNpuDeviceName],
  };

  /// llama.cpp uses a negative layer count to request all layers.
  int get gpuLayers => switch (this) {
    MtAccelerationBackend.cpu => 0,
    MtAccelerationBackend.hexagonNpu => -1,
  };
  String get label => switch (this) {
    MtAccelerationBackend.cpu => 'CPU',
    MtAccelerationBackend.hexagonNpu => 'Hexagon NPU',
  };

  /// llama_cpp_dart 0.9.0-dev.13 names Hexagon devices `HTP0` and
  /// registers the backend as `HTP` (some builds use the legacy `Hexagon`).
  bool matchesHexagonDevice({
    required String name,
    required String registryName,
  }) =>
      name == kHexagonNpuDeviceName &&
      (registryName == 'HTP' || registryName == 'Hexagon');
}
