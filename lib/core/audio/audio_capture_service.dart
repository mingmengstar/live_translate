/// 音频捕获服务
///
/// 职责：拿系统内录 PCM → 丢给 VAD isolate（做电平/语音状态指示）→
/// 同时把**连续的原始 PCM** 交给 ASR。
///
/// ## v0.8.0 关键变更：取消「VAD 切段后再喂 ASR」
///
/// ### 旧实现的根本性错误
///
/// 旧链路是 `PCM → VAD 分段 → 只把语音段的 PCM 喂给 ASR`。
/// 这看起来合理，实际是 BUG-3（识别重复 + 识别不出）的主因：
///
/// 1. **VAD 把静音帧全部吃掉了**。`VadSegmenter` 只输出语音缓冲
///    （外加 3 帧前导 / 2 帧尾部 pad），段与段之间的静音**从不进入 ASR**。
/// 2. 而流式识别器的端点检测**恰恰靠「看到连续静音」**来判断一句话结束
///    （`rule1MinTrailingSilence`）。流里永远凑不出静音 → `isEndpoint()`
///    几乎恒为 false → **句子永不 finalize**。
/// 3. 流长时间不 reset，zipformer 流式解码会反复吐出同一批 token
///    → 用户看到的就是「**反复重复同一句**」。
/// 4. 每段又都从半句话开始、上下文被截断 → 「**识别不出内容**」。
///
/// 两个现象是**同一个根因**。
///
/// ### 现在的分工
///
/// | 组件 | 职责 |
/// |---|---|
/// | VAD | 只做「现在有没有人在说话」的状态指示 + 电平显示，供 UI 用 |
/// | ASR | 吃**连续**音频流，自己用内置端点检测切句 |
///
/// 这样只需维护**一套**切分逻辑（识别器自带的），不会互相打架。
///
/// ## 其它关键点（勿删）
///
/// 1. **不再依赖 `system_audio_recorder` 插件**（0.0.1 版在 Android 14 上必崩），
///    改用本项目自研的 `AudioCaptureService.kt` + MethodChannel / EventChannel。
/// 2. **VAD 全部搬进 isolate**，主线程不再算 RMS / 拼缓冲。
/// 3. 修掉了旧实现的 int16 符号扩展 bug（负样本被当正数，RMS 虚高 → 持续误触发）。
/// 4. `stop()` 会 `flush()` 吐出最后一段，不会把用户刚说完的话丢掉。
/// 5. `dispose()` 干净释放 isolate / 端口 / 流订阅（钢印级资源释放要求）。
///
/// ### 为什么弃用 system_audio_recorder 0.0.1
///
/// 该插件在 Android 14+ 有多处致命缺陷，导致用户点「录制整个屏幕」后**闪退**：
/// - `ForegroundService` 未在插件清单声明（只写在 example 里）；
/// - `ActivityCompat.requestPermissions(this as Activity, ...)` ——
///   `this` 是 Service，必然 `ClassCastException`；
/// - 前台通知未调用 `setSmallIcon()`，`startForeground()` 抛 "Invalid notification"；
/// - 清单缺 `foregroundServiceType`，Android 14 抛
///   `MissingForegroundServiceTypeException`；
/// - 以上异常全被 `try/catch` 吞掉 → 前台服务从未真正启动 →
///   `getMediaProjection()` 抛 `SecurityException` → **进程崩溃**。
///
/// 因此改为自研实现：严格按「先 `startForeground(TYPE_MEDIA_PROJECTION)`
/// 再 `getMediaProjection()`」的顺序。
library live_translate.core.audio.audio_capture_service;

import 'dart:async';
import 'dart:developer';

import 'package:flutter/services.dart';

import 'vad/vad_service.dart';
import 'vad/vad_types.dart';

// 兼容旧导入路径：老代码可从本文件 import VadConfig / VadState
export 'vad/vad_types.dart' show VadBackend, VadSegment, VadState, VadConfig;

/// 音频捕获服务（单例）
class AudioCaptureService {
  static final AudioCaptureService _instance = AudioCaptureService._internal();
  factory AudioCaptureService() => _instance;
  AudioCaptureService._internal();

  /// 原生内录控制通道（自研 AudioCaptureService.kt）
  static const MethodChannel _controlChannel =
      MethodChannel('live_translate/audio_capture');

  /// 原生 PCM 数据流通道（20ms 一块，PCM16 单声道）
  static const EventChannel _audioStreamChannel =
      EventChannel('live_translate/audio_stream');

  // 配置
  VadConfig _config = const VadConfig();

  // 状态
  bool _isRecording = false;
  bool _isStarting = false;

  // VAD 子服务
  final VadService _vad = VadService();

  // 回调
  /// 连续 PCM 回调（**原始音频，不做任何切分**）
  ///
  /// v0.8.0：从「VAD 语音段回调」改为「连续原始 PCM 回调」。
  /// 详见文件头「取消 VAD 切段后再喂 ASR」。
  Function(Uint8List)? _onAudioChunk;

  /// 音频流状态回调（v0.28.8）：true = 链路恢复/正常，false = 意外断流
  ///
  /// 用途：断流时让上层**把当前半句收尾定稿**并重置识别器状态 ——
  /// 流式 ASR 靠「句尾静音」触发端点，流一断就永远等不到端点，
  /// 半句卡在未定稿；恢复后新音频接在旧状态上，解码器把两段不连续的
  /// 声音当同一句，吐出一截乱码（用户真机反馈的「断了之后后面一小段
  /// 都在乱翻译」）。
  void Function(bool connected)? _onStreamStateChanged;

/// 音频流订阅
  StreamSubscription<dynamic>? _audioSubscription;

  // ---------------------------------------------------------------------------
  // 断流重连（v0.6.0）
  // ---------------------------------------------------------------------------

  /// 断流重连计时器
  ///
  /// 为什么必须有：`EventChannel` 在两种真实场景下会静默断流 ——
  ///
  /// 1. 用户锁屏后系统回收了 `MediaProjection`（部分厂商 ROM 会这样做），
  ///    原生侧 `stopSelf()`，Dart 这边只收到 `onDone`；
  /// 2. 屏幕旋转 / 切到其他 App 触发 `Activity` 重建，
  ///    `MethodChannel` 的 handler 被重设，旧 EventSink 变成孤儿。
  ///
  /// 两种情况下 `_isRecording` 都还是 `true`，但**再也没有 PCM 进来**。
  /// 旧实现只在 `onError` 里打一行日志，表现就是「界面显示运行中，
  /// 字幕永远停在上一句」—— 用户完全无法自救，只能杀进程重开。
  Timer? _reconnectTimer;

  /// 已尝试重连次数（成功后清零）
  int _reconnectAttempts = 0;

  /// 重连退避上限（秒）
  ///
  /// 1s → 2s → 4s → 8s → 15s 封顶：弱网 / 边充边录时偶发断流，
  /// 前几次快速重试能立刻恢复；如果真的是授权被撤销，
  /// 无限快重试只会把 CPU 打满。
  static const int _maxReconnectDelaySeconds = 15;

  /// 是否正在重连（UI 可展示「重连中」）
  bool _isReconnecting = false;

  /// 静默看门狗（v0.28.8）
  ///
  /// ## 为什么「没有事件」也必须被发现
  ///
  /// 上面说的两种断流至少还会给 onDone / onError。但真机还有一种更隐蔽的：
  /// 切后台后 `MediaProjection` 被系统静默回收 / `AudioRecord.read` 卡死，
  /// **EventChannel 既不报错也不关闭**，只是再也不来 PCM。
  ///
  /// 旧实现对此毫无察觉：`_isRecording` 仍为 true，UI 显示「运行中」，
  /// 但字幕永远停住；用户再切回来时，ASR 里残留着断流前的半句状态，
  /// 新音频接上去就解出一截乱码（用户真机反馈「断流后后面一小段都在乱译」）。
  ///
  /// 这里用「上次收到 PCM 的时刻」做看门狗：超过 [audioSilenceTimeout]
  /// 没有数据就当作断流处理（触发收尾 + 重连）。
  ///
  /// 注意阈值不能太小：静音时 AudioRecord 仍会持续返回「近零样本」的 PCM，
  /// 所以「没有 PCM」= 链路真的死了，而不是「没人说话」。
  static const Duration audioSilenceTimeout = Duration(seconds: 3);

  Timer? _silenceWatchdog;

  /// 上一次收到 PCM 的时刻（watchdog 判据）
  DateTime? _lastAudioAt;

  /// 看门狗轮询周期
  static const Duration _watchdogTick = Duration(milliseconds: 500);

  /// 最近一次重连错误（UI 可展示）
  String? _lastReconnectError;

  /// 是否正在重连
  bool get isReconnecting => _isReconnecting;

  /// 最近一次重连失败原因
  String? get lastReconnectError => _lastReconnectError;

  /// 已连续重连次数
  int get reconnectAttempts => _reconnectAttempts;

  /// 是否正在录音
  bool get isRecording => _isRecording;

  /// 当前 VAD 状态
  VadState get vadState => _vad.state;

  /// 当前 VAD 后端（Silero / 能量）
  VadBackend get vadBackend => _vad.backend;

  /// VAD 后端说明（UI 可展示当前用的是哪种 VAD）
  String? get vadBackendNote => _vad.backendNote;

  /// 当前配置
  VadConfig get config => _config;

  /// 初始化音频捕获服务
  ///
  /// 三个 VAD 参数共同决定「用哪个后端」：
  ///
  /// - [sileroModelPath]：Silero 模型绝对路径（没下载就传 null）
  /// - [tenVadModelPath]：Ten 模型绝对路径（没下载就传 null）
  /// - [preferredBackend]：用户显式选择的后端；null 表示走旧逻辑
  ///   （`preferSilero ? silero : energy`）
  ///
  /// **不要只传一条路径**：worker 的降级链是「先试另一个模型后端，再退能量
  /// VAD」。只给一条时，用户选了 Ten 但没下 Ten 就只能直接退到能量 VAD，
  /// 症状（切分变差）与他想解决的问题混在一起，无法归因。
  ///
  /// [onAudioChunk] 收到的是**连续原始 PCM**，不做任何切分 —— ASR 自己
  /// 用内置端点检测切句（v0.8.0，见文件头）。
  ///
  /// 注意：这里**不会**请求屏幕录制授权。授权由 [start] 在用户点击开始后触发，
  /// 避免「一打开应用就弹录制选择框」。
  Future<void> initialize({
    VadConfig? config,
    String? sileroModelPath,
    String? tenVadModelPath,
    VadBackend? preferredBackend,
    required Function(Uint8List) onAudioChunk,
    void Function(bool connected)? onStreamStateChanged,
  }) async {
    // 先把旧配置存下来：判断“要不要重启 VAD”时要比对新旧后端参数
    final previous = _config;
    _config = (config ?? const VadConfig()).copyWith(
      sileroModelPath: sileroModelPath ?? config?.sileroModelPath,
      tenVadModelPath: tenVadModelPath ?? config?.tenVadModelPath,
      preferredBackend: preferredBackend ?? config?.preferredBackend,
    );
    _onAudioChunk = onAudioChunk;
    _onStreamStateChanged = onStreamStateChanged;

    // ---- 关键：VAD 已在跑时，若后端参数变了必须先重启 ----
    //
    // `VadService.start()` 第一行是 `if (_starting || isReady) return isReady;`
    // —— 它在 isolate 已就绪时**直接返回**，一个字段都不会重新投递。
    //
    // 所以不做这一步的话，「用户切到 Ten VAD → 重新 initialize」看上去
    // 完全成功（没有异常、没有日志），而底层一直在跑旧的 Silero。
    // 这正是本项目最怕的一类静默失败。
    if (_vad.isReady && _vadBackendInputsChanged(previous, _config)) {
      log(
        '[AudioCapture] VAD 后端参数变化，重启 VAD isolate '
        '(prefer ${previous.preferredBackend?.name ?? 'auto'} → '
        '${_config.preferredBackend?.name ?? 'auto'})',
        name: 'AudioCapture',
      );
      await _vad.dispose();
    }

    // 启动 VAD isolate（失败不抛异常，降级继续）
    //
    // v0.8.0：VAD 不再决定「喂给 ASR 哪些音频」，只提供状态 / 电平。
    // 所以 onSegment 留空，只保留 onStateChanged 与 onLevel 供 UI 使用。
    final ready = await _vad.start(
      config: _config,
      callbacks: VadCallbacks(
        onReady: (backend, note) {
          log('[AudioCapture] VAD 就绪: $backend ($note)', name: 'AudioCapture');
        },
        onError: (message) {
          log('[AudioCapture] VAD 警告: $message', name: 'AudioCapture');
        },
      ),
    );

    if (!ready) {
      log('[AudioCapture] VAD isolate 未就绪，语音状态指示不可用', name: 'AudioCapture');
    }

    // 屏幕录制授权推迟到 start() 中按需请求
    log(
      '[AudioCapture] 初始化完成: ${_config.sampleRate}Hz, '
      '${_config.frameDurationMs}ms/帧, VAD=${_vad.backend} '
      '(prefer=${_config.preferredBackend?.name ?? 'auto'}, '
      'silero=${_config.sileroModelPath != null}, '
      'ten=${_config.tenVadModelPath != null})',
      name: 'AudioCapture',
    );
  }

  /// 判断「影响后端选择」的参数是否变了
  ///
  /// 只看三个字段：两条模型路径 + 用户指定后端。
  /// 阈值 / 时长类参数不走重启（它们只影响切分细节，不需要重建 isolate），
  /// 避免为了一次阈值微调白白丢掉 isolate 与模型加载状态。
  static bool _vadBackendInputsChanged(VadConfig a, VadConfig b) {
    return a.preferredBackend != b.preferredBackend ||
        a.sileroModelPath != b.sileroModelPath ||
        a.tenVadModelPath != b.tenVadModelPath;
  }

  /// 开始捕获系统音频
  ///
  /// 用户主动触发；先弹屏幕录制授权框，授权成功后才启动前台服务。
  Future<void> start() async {
    if (_isRecording || _isStarting) return;
    _isStarting = true;

    try {
      // 1) 请求屏幕录制（系统内录）授权 —— 必须由用户手动确认
      final granted = await _requestProjection();
      if (!granted) {
        throw StateError('未获得屏幕录制授权');
      }

      // 2) 启动前台服务并开始采集
      final started = await _controlChannel.invokeMethod<bool>(
        'startCapture',
        {'sampleRate': _config.sampleRate},
      );

      if (started != true) {
        throw StateError('启动系统录音失败');
      }

      _isRecording = true;
      _vad.reset();
      _lastAudioAt = DateTime.now();
      _startSilenceWatchdog();

      // 3) 监听 PCM 数据流
      _audioSubscription?.cancel();
      _audioSubscription = _audioStreamChannel.receiveBroadcastStream().listen(
        _onAudioDataReceived,
        onError: (Object error) {
          log('[AudioCapture] 音频流错误: $error', name: 'AudioCapture');
          _onStreamBroken('音频流异常: $error');
        },
        onDone: () {
          log('[AudioCapture] 音频流结束', name: 'AudioCapture');
          // 只有「本应在录但流结束了」才算异常：主动 stop() 时
          // _isRecording 已经先被置 false，不会误触发重连。
          _onStreamBroken('音频流已结束');
        },
        cancelOnError: false,
      );

      log('[AudioCapture] 开始捕获系统音频', name: 'AudioCapture');
    } catch (e, stack) {
      _isRecording = false;
      log('[AudioCapture] 启动失败: $e\n$stack', name: 'AudioCapture');
      rethrow;
    } finally {
      _isStarting = false;
    }
  }

  /// 请求屏幕录制授权（系统弹窗由 MainActivity 处理）
  Future<bool> _requestProjection() async {
    try {
      final granted =
          await _controlChannel.invokeMethod<bool>('requestProjection');
      return granted == true;
    } on PlatformException catch (e) {
      log('[AudioCapture] 请求屏幕录制授权失败: $e', name: 'AudioCapture');
      return false;
    } on MissingPluginException {
      log('[AudioCapture] 原生内录通道不可用（非 Android 平台？）',
          name: 'AudioCapture');
      return false;
    }
  }

  /// 接收音频数据（从 EventChannel）
  ///
  /// v0.8.0：**连续**把原始 PCM 转发给 ASR（不再等 VAD 切段），
  /// 同时仍把数据喂给 VAD 供状态指示使用。
  /// 主线程只做一次 send，零计算。
  void _onAudioDataReceived(dynamic data) {
    if (!_isRecording || data == null) return;
    // 收到真实数据即视为链路恢复：清掉重连计数，
    // 否则「偶发断流 → 已重连 3 次」会一直留着，下次断流直接跳到 8s 退避。
    if (_reconnectAttempts != 0 || _isReconnecting) {
      _reconnectAttempts = 0;
      _isReconnecting = false;
      _lastReconnectError = null;
      log('[AudioCapture] 音频链路已恢复', name: 'AudioCapture');
      // v0.28.8：通知上层「流回来了」——它据此清掉断流时留下的句起点，
      // 并恢复接收新句子（断流期间到达的半截文本已被丢弃）。
      _onStreamStateChanged?.call(true);
    }
    final Uint8List? pcm = data is Uint8List
        ? data
        : (data is List<int> ? Uint8List.fromList(data) : null);
    if (pcm == null || pcm.isEmpty) return;
    _lastAudioAt = DateTime.now();

    // 1) 连续喂 ASR：这就是 v0.8.0 的核心改动 —— 不切分、不丢静音
    _onAudioChunk?.call(pcm);
    // 2) 同时喂 VAD：只用于「有没有人在说话」的状态与电平显示
    _vad.feed(pcm);
  }

  // ---------------------------------------------------------------------------
  // 断流重连
  // ---------------------------------------------------------------------------

  /// 音频流中断的处理入口（`onError` / `onDone` 都会走这里）
  ///
  /// ## 为什么要区分「主动停止」和「意外断流」
  ///
  /// `stop()` 里会先 `_isRecording = false` 再 `cancel()` 订阅，
  /// 所以主动停止时走到这里 `_isRecording` 已经是 false，直接返回。
  /// 只有「本来在录、流却没了」才需要重连。
  ///
  /// ## 为什么先「停干净」再重连
  ///
  /// 断流后原生侧的 `MediaProjection` 可能还活着但已失效。
  /// 直接 `start()` 会命中「MediaProjection token 只能消费一次」
  /// 的钢印级约束（见 HANDOVER 第 7 节）→ `SecurityException`。
  /// 所以必须先 `stopCapture` 释放，再重新走完整启动流程
  /// （重新申请授权 → startForeground → getMediaProjection）。
  void _onStreamBroken(String reason) {
    if (!_isRecording) return;
    // 已经在重连队列里：不要叠加计时器，否则一次断流会排出好几次重连
    if (_reconnectTimer?.isActive ?? false) return;

    _isReconnecting = true;
    _lastReconnectError = reason;
    _reconnectAttempts++;
    // v0.28.8：通知上层「流断了」——它必须把当前半句收尾定稿并重置
    // 识别器状态，否则恢复后的新音频会接在旧状态上解出乱码。
    _onStreamStateChanged?.call(false);

    // 指数退避：1s, 2s, 4s, 8s, 15s, 15s...
    //
    // 注意 `clamp` 返回 `num`，不能直接做 `<<` 的左操作数（类型错误），
    // 所以先算好指数再取位移。
    final shift = (_reconnectAttempts - 1).clamp(0, 4);
    final seconds = (1 << shift).clamp(1, _maxReconnectDelaySeconds);

    log(
      '[AudioCapture] $reason，${seconds}s 后尝试第 $_reconnectAttempts 次重连',
      name: 'AudioCapture',
    );

    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(seconds: seconds), _attemptReconnect);
  }

  /// 执行一次重连
  Future<void> _attemptReconnect() async {
    // 期间用户可能已经手动停止
    if (!_isRecording) {
      _isReconnecting = false;
      return;
    }

    try {
      log('[AudioCapture] 正在重连音频链路...', name: 'AudioCapture');

      // 1) 释放可能已失效的订阅与原生采集（吞异常：本来就已经坏了）
      try {
        await _audioSubscription?.cancel();
      } catch (_) {}
      _audioSubscription = null;
      try {
        await _controlChannel.invokeMethod<bool>('stopCapture');
      } catch (_) {}

      // 2) 重新走完整启动流程（含重新申请授权）
      //
      // 直接调 start() 会命中 `_isStarting` / `_isRecording` 的保护，
      // 所以先把标志位放掉（start() 内部还会再置一次）。
      _isRecording = false;
      await start();

      if (_isRecording) {
        // 起成功了，但要看是否真的恢复：等第一个数据块回来才算数，
        // 这里先复位「重连中」，由 _onAudioDataReceived 清计数。
        log('[AudioCapture] 重连成功，等待音频数据确认',
            name: 'AudioCapture');
      } else {
        _onStreamBroken('重连未成功恢复录制');
      }
    } catch (e) {
      _lastReconnectError = '$e';
      log('[AudioCapture] 重连失败: $e', name: 'AudioCapture');
      // 继续排下一次（_isRecording 可能已被 start() 的 catch 置 false）
      if (_isRecording) {
        _isReconnecting = false;
        _onStreamBroken('重连失败: $e');
      }
    }
  }

  /// 停止捕获
  Future<void> stop() async {
    if (!_isRecording) return;

    // 先置 false：这样 onDone / onError 回调里的 _onStreamBroken 会直接返回，
    // 不会把「用户主动停止」误判成「断流」去重连。
    _isRecording = false;

    // 取消待执行的重连
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _isReconnecting = false;
    _reconnectAttempts = 0;
    _stopSilenceWatchdog();

    try {
      await _audioSubscription?.cancel();
      _audioSubscription = null;

      await _controlChannel.invokeMethod<bool>('stopCapture');

      // v0.8.0：这里**不再**调用 `_vad.flush()` 来「保住最后一句」。
      //
      // 旧实现的问题：`_isRecording` 已经在上面被置为 false，
      // 而 `onSegment` 回调里有 `if (_isRecording)` 判断，
      // 所以 flush 吐出的语音段被无条件丢弃 —— 注释写的
      // 「避免丢掉用户最后一句」实际从未生效。
      //
      // 现在喂给 ASR 的是连续原始 PCM，最后一句由 ASR 侧的
      // `SherpaASREngine.stop()` → worker `flush` 负责吐出，
      // 不依赖这里的 VAD flush。VAD 只做状态指示，无需 flush。

      log('[AudioCapture] 停止捕获', name: 'AudioCapture');
    } catch (e, stack) {
      log('[AudioCapture] 停止失败: $e\n$stack', name: 'AudioCapture');
    }
  }

  /// 释放资源（钢印级：必须彻底释放）
  Future<void> dispose() async {
    await stop();
    // 保险：即使 stop() 因为 _isRecording 已为 false 提前 return，
    // 也要保证重连计时器不会在 dispose 之后还把服务拉起来。
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _isReconnecting = false;
    _stopSilenceWatchdog();
    await _vad.dispose();
    _onAudioChunk = null;
    _onStreamStateChanged = null;
  }

  // ---------------------------------------------------------------------------
  // 静默看门狗（v0.28.8）
  // ---------------------------------------------------------------------------

  void _startSilenceWatchdog() {
    _silenceWatchdog?.cancel();
    _silenceWatchdog = Timer.periodic(_watchdogTick, (_) {
      if (!_isRecording) return;
      final last = _lastAudioAt;
      if (last == null) return;
      if (DateTime.now().difference(last) < audioSilenceTimeout) return;
      // 超过阈值没有任何 PCM：EventChannel 没报错也没关闭，但链路已死。
      // 当作断流处理：收尾当前句 + 走重连流程。
      log(
        '[AudioCapture] 超过 ${audioSilenceTimeout.inSeconds}s 没有 PCM，'
        '判定为静默断流',
        name: 'AudioCapture',
      );
      _lastAudioAt = DateTime.now(); // 防止每个 tick 都触发
      _onStreamBroken('音频流静默超时');
    });
  }

  void _stopSilenceWatchdog() {
    _silenceWatchdog?.cancel();
    _silenceWatchdog = null;
    _lastAudioAt = null;
  }
}