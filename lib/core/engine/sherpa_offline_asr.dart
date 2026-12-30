/// Sherpa-ONNX **离线** ASR 引擎（SenseVoice / Whisper / Paraformer / WeNet CTC）
///
/// 与 [SherpaASREngine]（流式 zipformer）实现同一个 [ASREngine] 接口，
/// 所以上层 `EngineManager` / `TranslationService` 完全不需要区分两者 ——
/// 这就是「引擎可自由切换」能落地的关键：换引擎只换 `engineId`。
///
/// ## 与流式引擎的差别（必须让用户知道，不能假装一样）
///
/// | | 流式 zipformer | 本引擎（离线家族） |
/// |---|---|---|
/// | recognizer | `OnlineRecognizer` | `OfflineRecognizer` |
/// | 出字时机 | 逐帧（~100ms 级） | 半句解码（900ms 级）+ 静音定稿 |
/// | 首字延迟 | 最低 | 明显更高 |
/// | 准确率 | 中 | 普遍更高（整段上下文） |
///
/// 所以界面文案与 `backendNote` 都如实写「离线」，不做「和流式一样快」的
/// 虚假承诺。
///
/// ## 钢印级约束落地
/// 1. 推理全在 [sherpaOfflineAsrWorkerEntry] 里（独立 Isolate），
///    本文件只做「投递字节 / 接收文本」；
/// 2. `dispose()` 先通知 worker free 原生 recognizer，再 kill isolate；
/// 3. 模型路径按**精确文件名**解析（`resolveFileNamed`）——
///    多引擎并存时按角色找第一个会拿错权重。
library live_translate.core.engine.sherpa_offline_asr;

import 'dart:async';
import 'dart:developer';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:live_translate/core/i18n/language_registry.dart';
import 'package:live_translate/core/model/model_catalog.dart';
import 'package:live_translate/core/model/model_storage.dart';
import 'asr_engine.dart';
import 'sherpa_offline_asr_worker.dart';

/// 离线 ASR 引擎（一个实例对应一个 [AsrEngineSpec]）
class SherpaOfflineASREngine implements ASREngine {
  SherpaOfflineASREngine(this.spec);

  /// 引擎规格（family / 权重文件名 / modelType 都从这里来）
  final AsrEngineSpec spec;

  @override
  String get engineId => spec.engineId;

  @override
  String get displayName => spec.label;

  @override
  bool isInitialized = false;

  @override
  bool isRunning = false;

  @override
  String currentLanguage = 'en';

  /// 只列该引擎真正覆盖的语种（Paraformer / WeNet 没有日语）
  @override
  List<String> get supportedLanguages => spec.languages
      .where(LanguageRegistry.isKnown)
      .toList(growable: false);

  // ---------------------------------------------------------------------------
  // Isolate 基础设施
  // ---------------------------------------------------------------------------

  Isolate? _isolate;
  SendPort? _workerPort;
  ReceivePort? _hostPort;
  StreamSubscription<dynamic>? _sub;

  bool _modelReady = false;
  String? _lastError;
  String? _backendNote;

  Function(ASRResult)? _onResult;
  Function(Object error, StackTrace stack)? _onError;

  int _pushedBytes = 0;
  int _decodedBytes = 0;

  /// init 时解析出来的绝对路径
  String? _modelPath;
  String? _encoderPath;
  String? _decoderPath;

  /// 离线 transducer 的 joiner 路径（v0.40.0）
  String? _joinerPath;
  String? _tokensPath;

  bool get isModelReady => _modelReady;

  String? get lastError => _lastError;

  String? get backendNote => _backendNote;

  // ---------------------------------------------------------------------------
  // 生命周期
  // ---------------------------------------------------------------------------

  /// 初始化：解析权重路径 → 起 isolate → 加载模型
  ///
  /// 抛异常表示「无法使用该引擎」，由 `EngineManager` 捕获并留下原因。
  @override
  Future<void> initialize({
    String? modelPath,
    String language = 'en',
    Map<String, dynamic> config = const {},
  }) async {
    if (!spec.isAvailable) {
      _lastError = spec.unavailableReason ?? '该引擎尚未接入';
      throw StateError(_lastError!);
    }
    currentLanguage = language;

    // 1) 按精确文件名解析权重（config 可覆盖，便于测试）
    _tokensPath = (config['tokensPath'] as String?) ??
        await _resolveFile(spec.fileForRole(ModelFileRole.asrTokens)?.fileName);
    _modelPath = (config['modelPath'] as String?) ??
        (modelPath != null && modelPath.isNotEmpty ? modelPath : null) ??
        await _resolveFile(spec.fileForRole(ModelFileRole.asrModel)?.fileName);
    _encoderPath = (config['encoderPath'] as String?) ??
        await _resolveFile(spec.fileForRole(ModelFileRole.asrEncoder)?.fileName);
    _decoderPath = (config['decoderPath'] as String?) ??
        await _resolveFile(spec.fileForRole(ModelFileRole.asrDecoder)?.fileName);
    _joinerPath = (config['joinerPath'] as String?) ??
        await _resolveFile(spec.fileForRole(ModelFileRole.asrJoiner)?.fileName);

    final missing = <String>[];
    switch (spec.family!) {
      case AsrEngineFamily.senseVoice:
      case AsrEngineFamily.paraformer:
      case AsrEngineFamily.wenetCtc:
        if (_modelPath == null) missing.add('model');
        break;
      case AsrEngineFamily.whisper:
        if (_encoderPath == null) missing.add('encoder');
        if (_decoderPath == null) missing.add('decoder');
        break;
      case AsrEngineFamily.offlineTransducer:
        // v0.40.0：离线 transducer 四件套（encoder/decoder/joiner）
        if (_encoderPath == null) missing.add('encoder');
        if (_decoderPath == null) missing.add('decoder');
        if (_joinerPath == null) missing.add('joiner');
        break;
      case AsrEngineFamily.streamingZipformer:
        // 流式家族不走本引擎（由 SherpaASREngine 负责）
        _lastError = '流式家族不应由离线引擎加载';
        throw StateError(_lastError!);
    }
    if (_tokensPath == null) missing.add('tokens');

    if (missing.isNotEmpty) {
      _lastError = '缺少模型文件：${missing.join(' / ')}（${spec.label}）';
      throw StateError(_lastError!);
    }

    // 2) 起 isolate 并等待 ready
    //
    // v0.28.9：支持请求 NPU（NNAPI）。请求了非 CPU 后端而加载失败时，
    // **自动回退 CPU 重试一次**。
    final wantProvider = (config['asrProvider'] as String?) ?? 'cpu';
    final threads =
        (config['numThreads'] as num?)?.toInt() ?? spec.numThreads;
    var ready = await _spawnWorker(
      numThreads: threads,
      provider: wantProvider,
    );
    if (!ready && wantProvider != 'cpu') {
      log(
        '[OfflineASR/${spec.engineId}] provider=$wantProvider 加载失败'
        '（${_lastError ?? '未知原因'}），回退 CPU 重试',
        name: 'OfflineASR',
      );
      await _teardown();
      _modelReady = false;
      _lastError = null;
      ready = await _spawnWorker(numThreads: threads, provider: 'cpu');
    }
    if (!ready) {
      throw StateError(_lastError ?? '${spec.label} 加载失败');
    }

    isInitialized = true;
    log(
      '[OfflineASR/${spec.engineId}] 初始化完成: lang=$language, note=$_backendNote',
      name: 'OfflineASR',
    );
  }

  /// 按精确文件名解析路径（fileName 为 null 时直接返回 null）
  Future<String?> _resolveFile(String? fileName) async {
    if (fileName == null) return null;
    return ModelStorage.instance.resolveFileNamed(fileName);
  }

  /// 启动 isolate 并投递 init，等待 ready 消息
  Future<bool> _spawnWorker({required int numThreads, required String provider}) async {
    final hostPort = ReceivePort();
    final completer = Completer<bool>();

    // 兜底超时：离线大权重（~230MB）冷加载在低端机上可能很慢
    final timeout = Timer(const Duration(seconds: 60), () {
      if (!completer.isCompleted) {
        _lastError = '模型加载超时（60s）';
        completer.complete(false);
      }
    });

    try {
      _isolate = await Isolate.spawn(
        sherpaOfflineAsrWorkerEntry,
        hostPort.sendPort,
        debugName: 'sherpa-offline-asr-${spec.engineId}',
        errorsAreFatal: false,
      );
      _hostPort = hostPort;

      _sub = hostPort.listen(
        (Object? raw) {
          if (raw is! Map) return;
          final msg = raw.cast<String, Object?>();
          final type = msg['type'] as String?;

          switch (type) {
            case 'handshake':
              final port = msg['port'];
              if (port is SendPort) {
                _workerPort = port;
                port.send({
                  'type': 'init',
                  'family': spec.family!.name,
                  'modelType': spec.modelType,
                  'model': _modelPath ?? '',
                  'encoder': _encoderPath ?? '',
                  'decoder': _decoderPath ?? '',
                  'joiner': _joinerPath ?? '',
                  'tokens': _tokensPath ?? '',
                  'language': currentLanguage,
                  'numThreads': numThreads,
                  'provider': provider,
                });
              }
              break;

            case 'ready':
              _modelReady = (msg['ok'] as bool?) ?? false;
              _backendNote = msg['note'] as String?;
              if (!_modelReady) {
                _lastError = _backendNote ?? '模型加载失败';
              }
              if (!completer.isCompleted) completer.complete(_modelReady);
              break;

            case 'result':
              final text = (msg['text'] as String?)?.trim() ?? '';
              if (text.isEmpty) break;
              _onResult?.call(
                ASRResult(
                  text: text,
                  isFinal: (msg['isFinal'] as bool?) ?? false,
                  confidence: 1.0,
                  // 离线 worker 不带时间戳；用「已投递音频字节数」
                  // 折算成会话内相对时间（16kHz × 16bit = 32000 B/s）
                  timestamp: Duration(
                    milliseconds: _pushedBytes * 1000 ~/ 32000,
                  ),
                  language: currentLanguage,
                ),
              );
              break;

            case 'error':
              final message = msg['message'] as String? ?? '未知 ASR 错误';
              _lastError = message;
              log('[OfflineASR] worker 错误: $message', name: 'OfflineASR');
              _onError?.call(StateError(message), StackTrace.current);
              break;

            case 'consumed':
              _decodedBytes += (msg['bytes'] as num?)?.toInt() ?? 0;
              break;

            case 'decoded':
              final id = (msg['id'] as num?)?.toInt();
              final text = (msg['text'] as String?) ?? '';
              final waiter = id == null ? null : _decodeWaiters[id];
              if (waiter != null && !waiter.isCompleted) {
                waiter.complete(text.trim().isEmpty ? null : text.trim());
              }
              break;

            case 'done':
              break;

            default:
              break;
          }
        },
        onError: (Object e) {
          _lastError = 'ASR worker 通信异常: $e';
          _onError?.call(e, StackTrace.current);
        },
      );

      return await completer.future;
    } catch (e, s) {
      _lastError = 'ASR isolate 启动失败: $e';
      log('[OfflineASR] 启动失败: $e\n$s', name: 'OfflineASR');
      await _teardown();
      return false;
    } finally {
      timeout.cancel();
    }
  }

  @override
  Future<void> start({
    required Function(ASRResult) onResult,
    required Function(Object error, StackTrace stack) onError,
  }) async {
    if (!isInitialized) {
      throw StateError('${spec.label} 未初始化');
    }
    _onResult = onResult;
    _onError = onError;
    isRunning = true;
    _pushedBytes = 0;
    _decodedBytes = 0;
    log('[OfflineASR/${spec.engineId}] 开始识别', name: 'OfflineASR');
  }

  @override
  Future<void> stop() async {
    if (!isRunning) return;
    isRunning = false;

    // 通知 worker 吐出尾包，并等它把积压音频真正处理完
    //
    // 与流式引擎同一个道理（v0.9.1 的教训）：离线解码比流式更慢，
    // 队列积压更严重。等 worker 追平再 teardown，否则最后一段话被整块丢掉。
    final port = _workerPort;
    if (port != null) {
      try {
        final settled = _decodedBytes >= _pushedBytes;
        port.send({'type': 'flush'});
        if (!settled) {
          final deadline = DateTime.now().add(const Duration(seconds: 3));
          var lastSeen = -1;
          var stallRounds = 0;
          while (DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            if (_decodedBytes >= _pushedBytes) break;
            if (_decodedBytes == lastSeen) {
              stallRounds++;
              if (stallRounds >= 8) break;
            } else {
              stallRounds = 0;
              lastSeen = _decodedBytes;
            }
          }
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      } catch (_) {
        // 忽略
      }
    }
    log(
      '[OfflineASR/${spec.engineId}] 停止识别（累计投递 $_pushedBytes 字节）',
      name: 'OfflineASR',
    );
  }

  @override
  Future<void> pushAudio(List<int> audioData) async {
    if (!isRunning) return;
    final port = _workerPort;
    if (port == null || audioData.isEmpty) return;

    try {
      final pcm = audioData is Uint8List
          ? audioData
          : Uint8List.fromList(audioData);
      _pushedBytes += pcm.length;
      port.send({'type': 'feed', 'pcm': pcm});
    } catch (e) {
      _lastError = '推送音频失败: $e';
      log('[OfflineASR] pushAudio 失败: $e', name: 'OfflineASR');
    }
  }

  /// 结束当前这一句（音频流中断时调用，v0.28.8）
  ///
  /// 离线 worker 的 `flush` 会把当前缓冲解码并以 isFinal 上报，
  /// 然后清空缓冲 —— 断流后的新音频不会和旧缓冲拼成一句。
  @override
  Future<void> flushUtterance() async {
    if (!isRunning) return;
    final port = _workerPort;
    if (port == null) return;
    try {
      port.send({'type': 'flush'});
      log(
        '[OfflineASR/${spec.engineId}] 音频中断：已请求收尾当前句',
        name: 'OfflineASR',
      );
    } catch (e) {
      log('[OfflineASR] flushUtterance 失败: $e', name: 'OfflineASR');
    }
  }

  /// 整段音频一次解码（定稿二遍校正用，v0.28.7）
  ///
  /// 与 [pushAudio] 的 `feed` 路径不同：这里**绕开能量切句**，把整段
  /// PCM 直接交给离线 recognizer 解一次，返回整段文本。
  ///
  /// 不依赖 [isRunning]（校正器不需要「启动识别」这个语义），
  /// 但需要 worker 已就绪。超时/失败返回 null。
  Future<String?> decodeOnce(
    Uint8List pcm, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final port = _workerPort;
    if (!_modelReady || port == null || pcm.isEmpty) return null;
    final id = ++_decodeOnceSeq;
    final completer = Completer<String?>();
    _decodeWaiters[id] = completer;
    try {
      port.send({'type': 'decodeOnce', 'pcm': pcm, 'id': id});
      return await completer.future.timeout(timeout, onTimeout: () => null);
    } catch (e) {
      log('[OfflineASR] decodeOnce 失败: $e', name: 'OfflineASR');
      return null;
    } finally {
      _decodeWaiters.remove(id);
    }
  }

  /// decodeOnce 的请求序号（区分迟到结果）
  int _decodeOnceSeq = 0;

  /// 等待 decodeOnce 结果的 completer 表
  final Map<int, Completer<String?>> _decodeWaiters = {};

  @override
  Future<void> switchLanguage(String language) async {
    if (!supportedLanguages.contains(language)) {
      throw ArgumentError(
        '${spec.label} 不支持的语言: $language'
        '（支持：${supportedLanguages.join(' / ')}）',
      );
    }
    currentLanguage = language;
    log(
      '[OfflineASR/${spec.engineId}] 语言标记切换为 $language'
      '（需重新加载对应权重才真正生效）',
      name: 'OfflineASR',
    );
  }

  @override
  Future<void> dispose() async {
    isRunning = false;
    isInitialized = false;
    _modelReady = false;
    _onResult = null;
    _onError = null;
    await _teardown();
    log('[OfflineASR/${spec.engineId}] 已释放', name: 'OfflineASR');
  }

  /// 彻底释放 isolate / 端口 / 原生资源
  Future<void> _teardown() async {
    final port = _workerPort;
    if (port != null) {
      try {
        port.send({'type': 'dispose'});
      } catch (_) {
        // 忽略
      }
      // 给 worker 时间 free() 原生 recognizer
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }

    await _sub?.cancel();
    _sub = null;
    _hostPort?.close();
    _hostPort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _workerPort = null;
    _backendNote = null;
  }

  @override
  Map<String, dynamic> getStatus() {
    return {
      'engineId': engineId,
      'displayName': displayName,
      'family': spec.family?.name,
      'isInitialized': isInitialized,
      'isRunning': isRunning,
      'modelReady': _modelReady,
      'language': currentLanguage,
      'pushedBytes': _pushedBytes,
      'note': _backendNote,
      'error': _lastError,
    };
  }
}