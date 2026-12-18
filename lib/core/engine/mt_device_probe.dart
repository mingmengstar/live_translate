import 'dart:isolate';

import 'package:llama_cpp_dart/llama_cpp_dart.dart';

import 'mt_acceleration_backend.dart';

/// Probe before loading model weights. Native initialization stays off the UI
/// isolate, using the same library and backend loading API as LlamaEngine.spawn.
Future<List<MtComputeDevice>> probeMtComputeDevices() => Isolate.run(() {
  LlamaLibrary.load(path: LlamaLibrary.defaultFileName());
  // The process-global native registry must not be explicitly freed here;
  // an engine worker may also hold a model using the same backend libraries.
  return LlamaBackends.list()
      .map(
        (device) => MtComputeDevice(
          name: device.name,
          registryName: device.registryName,
        ),
      )
      .toList(growable: false);
});
