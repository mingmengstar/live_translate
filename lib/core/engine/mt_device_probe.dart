import 'dart:isolate';

import 'package:llama_cpp_dart/llama_cpp_dart.dart';

import 'mt_acceleration_backend.dart';

/// Prepare native diagnostic capture before any backend or model load. llama.cpp
/// writes its actual parser / allocator errors to C stderr; Flutter Android does
/// not route the worker isolate's stderr to logcat. `freopen` in LlamaLog is
/// process-wide, so enabling it from this short-lived isolate also captures the
/// later `LlamaEngine.spawn` worker, without invoking native callbacks in Dart.
Future<void> captureMtNativeLogFile(String path) => Isolate.run(() {
  LlamaLibrary.load(path: LlamaLibrary.defaultFileName());
  LlamaLog.captureToFile(path);
});

/// Flush and stop writing diagnostics to the temporary capture file.
/// Native logging is process-global, so this redirection also protects other
/// Flutter engines (such as the overlay) from writing into the private log.
Future<void> redirectMtNativeStderrToNull() => Isolate.run(() {
  LlamaLibrary.load(path: LlamaLibrary.defaultFileName());
  // Each Isolate has its own Dart static state, so `restoreStderr()` cannot
  // observe `captureToFile()`'s cached path. Re-open libc's process-wide C
  // stderr explicitly; `freopen` also flushes/closes the captured log file.
  LlamaLog.captureToFile('/dev/null');
});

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
