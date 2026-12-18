/// An enumerated device, independent of the native runtime for loader tests.
class MtComputeDevice {
  const MtComputeDevice({required this.name, required this.registryName});

  final String name;
  final String registryName;

  bool get isHexagon =>
      RegExp(r'^HTP[0-9]+$').hasMatch(name) &&
      (registryName == 'HTP' || registryName == 'Hexagon');

  @override
  String toString() => '$name/$registryName';
}

/// Compute backend requested for the local translation model.

enum MtAccelerationBackend {
  /// Keep all model layers on CPU.
  cpu,

  /// Prefer the Snapdragon Hexagon HTP backend; fall back to CPU if unavailable.
  hexagonNpu,
}

extension MtAccelerationBackendProperties on MtAccelerationBackend {
  /// llama.cpp uses a negative layer count to request all layers.
  int get gpuLayers => switch (this) {
    MtAccelerationBackend.cpu => 0,
    MtAccelerationBackend.hexagonNpu => -1,
  };
  String get label => switch (this) {
    MtAccelerationBackend.cpu => 'CPU',
    MtAccelerationBackend.hexagonNpu => 'Hexagon NPU',
  };

  /// Match the upstream HTP device family and registry together; a device
  /// name alone must never mistake an OpenCL GPU for a Hexagon NPU.
  bool matchesHexagonDevice({
    required String name,
    required String registryName,
  }) =>
      this == MtAccelerationBackend.hexagonNpu &&
      MtComputeDevice(name: name, registryName: registryName).isHexagon;
}
