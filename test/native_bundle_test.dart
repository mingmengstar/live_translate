/// 翻译原生库防回归测试。
/// 校验 Dart FFI 版本、项目使用的 Hexagon AAR、原生库及 native-assets 钩子。
library live_translate.test.native_bundle_test;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translate/core/engine/mt_acceleration_backend.dart';
import 'package:live_translate/core/engine/mt_compute_loader.dart';
import 'package:live_translate/core/engine/mt_device_probe.dart';

import 'package:live_translate/core/engine/mt_model_params.dart';
import 'package:llama_cpp_dart/llama_cpp_dart.dart';

import 'package:live_translate/core/service/app_settings.dart';

/// Dart FFI 与 Hexagon AAR 必须来自同一个 release，不能只检查 >= 0.9.0。
/// dev.12 绑定 + dev.13 AAR 会把 0x10000 当作指针，加载时 SIGSEGV。
const String kLlamaCppVersion = '0.9.0-dev.13';

/// 官方 v0.9.0-dev.13 release 的 llama-cpp-dart-hexagon.aar。
/// 来源：https://github.com/netdur/llama_cpp_dart/releases/tag/v0.9.0-dev.13
/// llama.cpp pin: 7258196b (b13023)。升级版本时必须重新核对官方 digest。
const String kHexagonAarSha256 =
    '1c6d2d1c1848d19373bf294c33592799a32b29e89eb88f38866783a2b6c39351';

/// 通过 `.dart_tool/package_config.json` 找到某个依赖在磁盘上的实际根目录
///
/// 不硬编码 `~/.pub-cache`，因为 CI / 本地 / 国内镜像（pub.flutter-io.cn）
/// 的缓存路径都不一样。
Directory? _packageRoot(String packageName) {
  final configFile = File('.dart_tool/package_config.json');
  if (!configFile.existsSync()) return null;

  final decoded = jsonDecode(configFile.readAsStringSync());
  if (decoded is! Map<String, Object?>) return null;

  final packages = decoded['packages'];
  if (packages is! List) return null;

  for (final entry in packages) {
    if (entry is! Map) continue;
    if (entry['name'] != packageName) continue;
    final rootUri = entry['rootUri'];
    if (rootUri is! String) return null;

    // rootUri 可能是绝对 file:// 也可能是相对项目根的 ../ 路径
    final asUri = Uri.parse(rootUri);
    if (asUri.isScheme('file')) {
      return Directory.fromUri(asUri);
    }
    final projectRoot = Directory.current.uri;
    return Directory.fromUri(projectRoot.resolveUri(asUri));
  }
  return null;
}

/// 读 pubspec.lock 里某个包的锁定版本
String? _lockedVersion(String packageName) {
  final lock = File('pubspec.lock');
  if (!lock.existsSync()) return null;

  final lines = lock.readAsLinesSync();
  var inPackage = false;
  for (final line in lines) {
    // 顶层包名行形如 `  llama_cpp_dart:`（两个空格缩进）
    if (RegExp(r'^  [A-Za-z0-9_]+:$').hasMatch(line)) {
      inPackage = line.trim() == '$packageName:';
      continue;
    }
    if (!inPackage) continue;
    final match = RegExp(r'^    version: "([^"]+)"$').firstMatch(line);
    if (match != null) return match.group(1);
  }
  return null;
}

void main() {
  group('llama_cpp_dart Android 原生库', () {
    test('Dart FFI 锁定版本与 Hexagon AAR release 一致', () {
      expect(
        _lockedVersion('llama_cpp_dart'),
        kLlamaCppVersion,
        reason:
            'Hexagon AAR 固定为 $kLlamaCppVersion；'
            '旧版 FFI 的参数布局不同，不能与这个原生库混用。',
      );
    });

    test('CPU loader parameters explicitly exclude all native devices', () {
      final params = buildMtModelParams(
        path: '/model.gguf',
        backend: MtAccelerationBackend.cpu,
      );
      expect(params.gpuLayers, 0);
      expect(params.devices, isEmpty);
      expect(params.splitMode, SplitMode.none);
      expect(params.mainGpu, -1);
    });

    test('NPU loader parameters retain the enumerated HTP device', () {
      final params = buildMtModelParams(
        path: '/model.gguf',
        backend: MtAccelerationBackend.hexagonNpu,
        devices: const ['HTP0'],
      );
      expect(params.gpuLayers, -1);
      expect(params.devices, ['HTP0']);
      expect(params.splitMode, SplitMode.layer);
      expect(params.mainGpu, 0);
    });

    test('native diagnostic capture has an Isolate-based loader hook', () {
      final probe = File(
        'lib/core/engine/mt_device_probe.dart',
      ).readAsStringSync();
      expect(probe, contains('LlamaLog.captureToFile(path)'));
      expect(probe, contains('Future<void> captureMtNativeLogFile'));
      expect(probe, contains('Isolate.run'));
      expect(probe, contains('redirectMtNativeStderrToNull'));
      expect(captureMtNativeLogFile, isA<Function>());
    });

    test(
      'CPU loader diagnostics keep the failing backend and full native error',
      () async {
        final calls = <String>[];
        await expectLater(
          loadMtCompute<String>(
            requested: MtAccelerationBackend.cpu,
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

    test(
      'actual Hexagon AAR checksum matches the official release SHA-256',
      () async {
        final aar = File('native/llama-cpp-dart-hexagon.aar');
        expect(aar.existsSync(), isTrue);
        final digest = await sha256.bind(aar.openRead()).first;
        expect(
          digest.toString(),
          kHexagonAarSha256,
          reason:
              'android_aar 覆盖了依赖自带的 AAR，必须检查实际输入；'
              '替换二进制时须同步升级 Dart 绑定并核对官方 release。',
        );
      },
    );

    test('包根目录可定位（package_config.json 正常）', () {
      final root = _packageRoot('llama_cpp_dart');
      expect(
        root,
        isNotNull,
        reason: '读不到 .dart_tool/package_config.json 里的 llama_cpp_dart 条目',
      );
      expect(root!.existsSync(), isTrue);
    });

    test('自带 AAR 存在且内含 libllama.so + libmtmd.so', () {
      final root = _packageRoot('llama_cpp_dart');
      if (root == null) {
        fail('无法定位 llama_cpp_dart 包目录');
      }

      final aar = File(
        '${root.path}${Platform.pathSeparator}native'
        '${Platform.pathSeparator}android'
        '${Platform.pathSeparator}llama-cpp-dart.aar',
      );

      expect(
        aar.existsSync(),
        isTrue,
        reason:
            '${aar.path} 不存在。没有这个 AAR，native assets 钩子就无从'
            '解包，APK 里不会有 libmtmd.so。',
      );

      // AAR 是 zip：直接按字节找两个库的条目名，不引入额外依赖。
      // 条目名会以明文出现在 zip 的 central directory 里。
      final bytes = aar.readAsBytesSync();
      final asLatin1 = latin1.decode(bytes, allowInvalid: true);

      expect(
        asLatin1.contains('libllama.so'),
        isTrue,
        reason: 'AAR 里没有 libllama.so，翻译引擎无法启动',
      );
      expect(
        asLatin1.contains('libmtmd.so'),
        isTrue,
        reason: 'AAR 里没有 libmtmd.so —— 正是历史上导致 P0-4 的那个库',
      );
    });

    test('存在 native assets 构建钩子 hook/build.dart', () {
      final root = _packageRoot('llama_cpp_dart');
      if (root == null) {
        fail('无法定位 llama_cpp_dart 包目录');
      }

      final hook = File(
        '${root.path}${Platform.pathSeparator}hook'
        '${Platform.pathSeparator}build.dart',
      );

      expect(
        hook.existsSync(),
        isTrue,
        reason:
            '没有 hook/build.dart，Flutter 不会把 AAR 解成 code asset，'
            '即使 pubspec 依赖了带 .so 的版本也没用。',
      );

      final content = hook.readAsStringSync();
      expect(
        content.contains('buildCodeAssets'),
        isTrue,
        reason: '钩子没有检查 buildCodeAssets，可能不会真正产出 code asset',
      );
      // ABI → 目录名的映射与 AAR 解包逻辑在包的 lib/ 里，由钩子 import 进来。
      // 这里只确认钩子确实调用了它（否则 AAR 存在也不会被解包）。
      expect(
        content.contains('extractAndroidLibraries'),
        isTrue,
        reason: '钩子没有调用 AAR 解包逻辑，native 库不会被产出',
      );

      final helper = File(
        '${root.path}${Platform.pathSeparator}lib'
        '${Platform.pathSeparator}src${Platform.pathSeparator}hook'
        '${Platform.pathSeparator}android_native_assets.dart',
      );
      expect(helper.existsSync(), isTrue, reason: '缺少 ABI/解包实现，钩子即使调用也跑不起来');
      expect(
        helper.readAsStringSync().contains('arm64-v8a'),
        isTrue,
        reason: '解包实现里应出现 arm64-v8a 的 ABI 映射',
      );
    });
  });

  group('本项目的 pubspec 约束', () {
    for (final library in ['libOpenCL.so', 'libcdsprpc.so']) {
      test('Hexagon AAR 的 vendor $library 在应用清单中声明为可选', () {
        final pubspec = File('pubspec.yaml').readAsStringSync();
        expect(
          pubspec.contains('android_aar: native/llama-cpp-dart-hexagon.aar'),
          isTrue,
          reason: '本测试针对 Hexagon AAR；若切换成 CPU-only AAR，应同步调整此依赖检查。',
        );

        final manifestFile = File(
          'android${Platform.pathSeparator}app${Platform.pathSeparator}'
          'src${Platform.pathSeparator}main${Platform.pathSeparator}'
          'AndroidManifest.xml',
        );
        expect(manifestFile.existsSync(), isTrue);
        final manifest = manifestFile.readAsStringSync();
        final declaresOptionalLibrary = RegExp(
          r'<uses-native-library\b'
          '(?=[^>]*\\bandroid:name="${RegExp.escape(library)}")'
          r'(?=[^>]*\bandroid:required="false")[^>]*/>',
        ).hasMatch(manifest);

        expect(
          declaresOptionalLibrary,
          isTrue,
          reason:
              'Android 12+ 默认禁止应用访问 vendor 原生库；'
              '声明为 optional 可开放设备提供的 $library，且允许无此驱动的设备安装。',
        );
      });
    }

    test('pubspec.yaml 未把 llama_cpp_dart 降回 0.2.x', () {
      final pubspec = File('pubspec.yaml');
      expect(pubspec.existsSync(), isTrue);

      final content = pubspec.readAsStringSync();
      expect(
        content.contains('llama_cpp_dart: $kLlamaCppVersion'),
        isTrue,
        reason: 'pubspec.yaml 必须精确锁定与当前 Hexagon AAR 配套的版本。',
      );
    });

    test('Android 打包必须解压 jniLibs（useLegacyPackaging = true）', () {
      // 真机证据（Run #58 包，code_cache/llama_mt_native.log:1016）：
      //   ggml-hex: HTP0 failed to open session : uri file:///libggml-htp-v81.so ... error 0x80000406
      // HTP 设备枚举与 33 层分配都成功，只有 FastRPC 打开会话失败。
      // llama.cpp 的 htp_lib_dir() 用 dladdr 反查 libggml-hexagon.so 的磁盘目录；
      // extractNativeLibs=false 时 .so 只存在于 APK 内、磁盘无 lib/arm64 目录 →
      // 反查为空 → 会话 URI 退化成裸文件名 → Hexagon NPU 永远只能「NPU 回退」。
      final gradle = File(
        'android${Platform.pathSeparator}app'
        '${Platform.pathSeparator}build.gradle.kts',
      );
      expect(gradle.existsSync(), isTrue);
      final content = gradle.readAsStringSync();
      expect(
        RegExp(r'useLegacyPackaging\s*=\s*true').hasMatch(content),
        isTrue,
        reason: 'gradle 必须打开 packaging.jniLibs.useLegacyPackaging=true，'
            '否则 Hexagon HTP 会话打不开、NPU 静默回退 CPU。',
      );
      expect(
        RegExp(r'useLegacyPackaging\s*=\s*false').hasMatch(content),
        isFalse,
        reason: '禁止把它改回 false。',
      );
    });

    test('llama_mt.dart 不再使用 0.2.x 的旧 API', () {
      final source = File(
        'lib${Platform.pathSeparator}core'
        '${Platform.pathSeparator}engine'
        '${Platform.pathSeparator}llama_mt.dart',
      );
      expect(source.existsSync(), isTrue);

      final content = source.readAsStringSync();
      // 这些名字在 0.9.x 里已经不存在，残留即说明迁移没做完
      for (final removed in <String>[
        'LlamaParent',
        'sendPrompt',
        'LlamaLoad(',
        'LlamaFlashAttnType',
      ]) {
        expect(
          content.contains(removed),
          isFalse,
          reason:
              'llama_mt.dart 仍引用 0.2.x 的 `$removed`，'
              '在 0.9.x 上无法编译/行为不符',
        );
      }

      // 新 API 必须真的被用上
      expect(content.contains('LlamaEngine.spawn'), isTrue);
      expect(content.contains('createSession'), isTrue);

      // v0.32.0：默认后端改为 Hexagon NPU（用户拍板 NPU 留给 MT，失败自动回退 CPU）。
      // NPU 使用 Isolate 运行时枚举而非固定设备名。
      expect(
        AppSettingsStore.defaultMtAcceleration,
        MtAccelerationBackend.hexagonNpu,
      );
      expect(MtAccelerationBackend.hexagonNpu.gpuLayers, -1);
      final probe = File(
        'lib/core/engine/mt_device_probe.dart',
      ).readAsStringSync();
      expect(probe.contains('Isolate.run'), isTrue);
      expect(probe.contains('LlamaBackends.list()'), isTrue);
      expect(
        content.contains('enumerateDevices: probeMtComputeDevices'),
        isTrue,
      );
      expect(content.contains('MtAccelerationBackend.cpu'), isTrue);
      expect(content.contains('config[\'mtAcceleration\']'), isTrue);
      expect(content.contains('availableAccelerators'), isTrue);
      expect(content.contains('loadMtCompute<LlamaEngine>'), isTrue);
      expect(content.contains('devices: devices'), isTrue);
      expect(
        content.contains("_requestedComputeBackend = requestedBackend"),
        isTrue,
      );
      expect(
        content.contains("'computeFallbackReason': _fallbackReason"),
        isTrue,
      );
      expect(
        content.contains('expired = true;') &&
            content.contains('await engine.dispose();'),
        isTrue,
        reason: '超时后若 spawn 迟到完成，必须释放 isolate，而不能遗留 worker',
      );

      final configPaths = File(
        'lib${Platform.pathSeparator}core${Platform.pathSeparator}service'
        '${Platform.pathSeparator}translation_service.dart',
      ).readAsStringSync();
      expect(
        RegExp(
          "'mtAcceleration': _mtAcceleration.name",
        ).allMatches(configPaths),
        hasLength(3),
        reason: '冷启动、热重载和手动切换都必须显式传所选加速后端',
      );
    });
  });
}
