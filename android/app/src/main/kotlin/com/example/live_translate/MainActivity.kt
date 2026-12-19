package com.example.live_translate

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.View
import androidx.annotation.NonNull
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.GeneratedPluginRegistrant

class MainActivity : FlutterActivity() {
    
    private val CHANNEL = "live_translate/permissions"
    private val AUDIO_CAPTURE_CHANNEL = "live_translate/audio_capture"
    private val AUDIO_STREAM_CHANNEL = "live_translate/audio_stream"

    /// 存储路径通道（Dart 侧 SyncSnapshot 用）
    ///
    /// ## 为什么要自建这条通道，而不是继续用 path_provider
    ///
    /// 真机事实（v0.16.4）：`getApplicationSupportDirectory()` 在这台设备上
    /// 从来没成功过，日志原因码恒为 `dirUnavailable`，于是 JSON 快照
    /// 从来没写过，用户「改完设置重启回默认」。
    ///
    /// `Context.getFilesDir()` 是**不需要任何插件**就能拿到的绝对路径，
    /// 由宿主 Activity 直接回给 Dart 侧，把 path_provider 从关键路径上摘掉。
    /// 返回的是 App 私有目录（`/data/user/0/<pkg>/files`），无需任何权限。
    private val STORAGE_CHANNEL = "live_translate/storage"
    /// 模型下载保活通道（v0.21.0）
    ///
    /// 只有三件事：start / update / stop 前台服务。
    /// 真正的下载逻辑在 Dart 侧（DownloadManager），原生侧不碰网络 ——
    /// 两边职责分开才不会出现「Dart 取消了原生还在下」这种撕裂。
    private val DOWNLOAD_CHANNEL = "live_translate/download"
    private val OVERLAY_PERMISSION_REQUEST_CODE = 1001
    private val AUDIO_PERMISSION_REQUEST_CODE = 1002
    private val NOTIFICATION_PERMISSION_REQUEST_CODE = 1003
    private val MEDIA_PROJECTION_REQUEST_CODE = 1004
    
    private var pendingOverlayPermissionCallback: ((Boolean) -> Unit)? = null
    private var pendingAudioPermissionCallback: ((Boolean) -> Unit)? = null
    private var pendingNotificationPermissionCallback: ((Boolean) -> Unit)? = null
    private var pendingProjectionCallback: ((Boolean) -> Unit)? = null
    
    override fun configureFlutterEngine(@NonNull flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        GeneratedPluginRegistrant.registerWith(flutterEngine)

        // 系统内录控制通道（替代损坏的 system_audio_recorder 插件）
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_CAPTURE_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "requestProjection" -> {
                    requestMediaProjection { granted -> result.success(granted) }
                }
                "startCapture" -> {
                    val sampleRate = call.argument<Int>("sampleRate") ?: 16000
                    result.success(AudioCaptureService.startCapture(applicationContext, sampleRate))
                }
                "stopCapture" -> {
                    AudioCaptureService.stopCapture(applicationContext)
                    result.success(true)
                }
                "isCapturing" -> {
                    result.success(AudioCaptureService.isCapturing)
                }
                else -> result.notImplemented()
            }
        }

        // PCM 数据流（20ms 一块，PCM16 单声道）
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_STREAM_CHANNEL).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    AudioCaptureService.attachSink(events)
                }
                override fun onCancel(arguments: Any?) {
                    AudioCaptureService.attachSink(null)
                }
            }
        )
        
        // 存储路径通道：给 Dart 侧 SyncSnapshot 一个不依赖 path_provider 的目录
        //
        // 这条通道存在的唯一原因见 STORAGE_CHANNEL 的注释：真机上
        // path_provider 拿不到目录，导致 JSON 快照从来没写过，
        // 用户「改完设置、重启回默认」。Context.getFilesDir() 一定可用。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STORAGE_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "appFilesDir" -> {
                    try {
                        val dir = filesDir
                        if (!dir.exists()) dir.mkdirs()
                        result.success(dir.absolutePath)
                    } catch (e: Throwable) {
                        android.util.Log.w("MainActivity", "读取 filesDir 失败: ${e.message}", e)
                        result.error("FILES_DIR_UNAVAILABLE", e.message, null)
                    }
                }
                "appCacheDir" -> {
                    try {
                        result.success(cacheDir.absolutePath)
                    } catch (e: Throwable) {
                        android.util.Log.w("MainActivity", "读取 cacheDir 失败: ${e.message}", e)
                        result.error("CACHE_DIR_UNAVAILABLE", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        // 模型下载保活通道（v0.21.0）
        //
        // Dart 侧 DownloadManager 在开始下载时调 start，进度变化时调 update，
        // 全部结束时调 stop。原生侧只负责前台服务，不参与下载本身。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DOWNLOAD_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val title = call.argument<String>("title") ?: "正在下载模型"
                    result.success(DownloadForegroundService.start(applicationContext, title))
                }
                "update" -> {
                    val title = call.argument<String>("title") ?: "正在下载模型"
                    val progress = call.argument<Int>("progress") ?: 0
                    val max = call.argument<Int>("max") ?: 0
                    DownloadForegroundService.update(applicationContext, title, progress, max)
                    result.success(true)
                }
                "stop" -> {
                    DownloadForegroundService.stop(applicationContext)
                    result.success(true)
                }
                "isRunning" -> {
                    result.success(DownloadForegroundService.isRunning)
                }
                else -> result.notImplemented()
            }
        }

        // 设置权限检查 MethodChannel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "checkOverlayPermission" -> {
                    result.success(checkOverlayPermission())
                }
                "requestOverlayPermission" -> {
                    requestOverlayPermission { granted ->
                        result.success(granted)
                    }
                }
                "checkAudioPermission" -> {
                    result.success(checkAudioPermission())
                }
                "requestAudioPermission" -> {
                    requestAudioPermission { granted ->
                        result.success(granted)
                    }
                }
                "checkNotificationPermission" -> {
                    result.success(checkNotificationPermission())
                }
                "requestNotificationPermission" -> {
                    requestNotificationPermission { granted ->
                        result.success(granted)
                    }
                }
                "showOverlayPermissionNotification" -> {
                    showOverlayPermissionNotification()
                    result.success(true)
                }
                "openOverlaySettings" -> {
                    openOverlaySettings()
                    result.success(true)
                }
                "diagnoseOverlay" -> {
                    result.success(diagnoseOverlay())
                }
                else -> result.notImplemented()
            }
        }
    }
    
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 预检查权限
        checkAndRequestPermissions()
    }

    /// 回到前台时复查悬浮窗权限（BUG-2 双保险）
    ///
    /// 用户在系统设置页授权后返回 App，部分 ROM 不会回调
    /// `onActivityResult`，但 `onResume` 一定会走到。
    override fun onResume() {
        super.onResume()
        resolvePendingOverlayPermission()
    }
    
    /// 检查并请求必要权限
    private fun checkAndRequestPermissions() {
        // 检查音频录制权限
        if (!checkAudioPermission()) {
            requestAudioPermission { _ -> }
        }
        
        // 检查通知权限 (Android 13+)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (!checkNotificationPermission()) {
                requestNotificationPermission { _ -> }
            }
        }
    }
    
    /// 检查悬浮窗权限
    private fun checkOverlayPermission(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            return Settings.canDrawOverlays(this)
        }
        return true // Android 6.0 以下默认有权限
    }
    
    /// 请求悬浮窗权限
    ///
    /// ## 为什么不能只靠 startActivityForResult 的返回值（BUG-2 根因之一）
    ///
    /// 旧实现把结果完全押在 `onActivityResult` 上：
    ///
    /// - 用户被跳转到「显示在其他应用上层」系统设置页；
    /// - 授权后按返回键回到 App；
    /// - 部分 ROM（尤其 MIUI / HyperOS / EMUI）**不会**稳定回调
    ///   `onActivityResult`，或回调时 `Settings.canDrawOverlays()` 还
    ///   没同步完成 → 回调里读到 `false`；
    /// - 于是 Dart 侧收到 `PERMISSION`，悬浮窗永远起不来，而用户
    ///   明明已经在设置里打开了开关。
    ///
    /// 现在改成「跳设置页 + 回前台时复查」双保险，并且**授权结果以
    /// `Settings.canDrawOverlays()` 为准**，而不是以 resultCode 为准。
    private fun requestOverlayPermission(callback: (Boolean) -> Unit) {
        if (checkOverlayPermission()) {
            callback(true)
            return
        }

        pendingOverlayPermissionCallback = callback

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                val intent = Intent(
                    Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                    Uri.parse("package:$packageName")
                )
                // NEW_TASK：某些 ROM 上该设置页需要独立任务栈，
                // 否则 startActivityForResult 会立刻返回 RESULT_CANCELED。
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                startActivity(intent)
            } catch (e: Exception) {
                android.util.Log.e("MainActivity", "打开悬浮窗权限页失败: ${e.message}", e)
                pendingOverlayPermissionCallback = null
                callback(false)
            }
        } else {
            callback(true)
        }
    }

    /// 回前台时补一次权限复查（BUG-2 双保险）
    ///
    /// 只处理「有一个悬浮窗权限请求在等结果」的情况，避免误触发
    /// 其它渠道的回调。授权与否一律以系统真实权限为准。
    private fun resolvePendingOverlayPermission() {
        val cb = pendingOverlayPermissionCallback ?: return
        if (checkOverlayPermission()) {
            pendingOverlayPermissionCallback = null
            cb(true)
        }
        // 仍未授权就继续等：用户可能只是切出去看了一眼又回来了，
        // 不能在这里武断地回 false（那正是旧实现的表现）。
    }
    
    /// 检查音频权限
    private fun checkAudioPermission(): Boolean {
        return ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
    }
    
    /// 请求音频权限
    private fun requestAudioPermission(callback: (Boolean) -> Unit) {
        if (checkAudioPermission()) {
            callback(true)
            return
        }
        
        // 保存回调以便在 onRequestPermissionsResult 中使用
        pendingAudioPermissionCallback = callback
        ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.RECORD_AUDIO), AUDIO_PERMISSION_REQUEST_CODE)
    }
    
    /// 检查通知权限
    private fun checkNotificationPermission(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        }
        return true
    }
    
    /// 请求通知权限
    private fun requestNotificationPermission(callback: (Boolean) -> Unit) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (checkNotificationPermission()) {
                callback(true)
                return
            }
            // 保存回调以便在 onRequestPermissionsResult 中使用
            pendingNotificationPermissionCallback = callback
            ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_PERMISSION_REQUEST_CODE)
        } else {
            callback(true)
        }
    }
    
    /// 显示悬浮窗权限引导通知（高优先级）
    private fun showOverlayPermissionNotification() {
        // 这里应该创建一个高优先级通知，引导用户开启悬浮窗权限
        // 实际实现需要 NotificationManager 和 NotificationChannel
        // 简化版：直接跳转设置页
        openOverlaySettings()
    }
    
    /// 请求屏幕录制（系统内录）授权
    ///
    /// 注意：Android 14+ 的 MediaProjection 授权 token **只能用一次**，
    /// 因此这里不做缓存复用，每次开始录制都重新弹一次系统授权框。
    /// 否则复用过期的 data 会让 getMediaProjection() 抛 SecurityException。
    private fun requestMediaProjection(callback: (Boolean) -> Unit) {
        pendingProjectionCallback = callback
        // 清掉旧凭证，防止误用已消费的 token
        AudioCaptureService.grantedResultCode = Activity.RESULT_CANCELED
        AudioCaptureService.grantedResultData = null
        try {
            val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            startActivityForResult(manager.createScreenCaptureIntent(), MEDIA_PROJECTION_REQUEST_CODE)
        } catch (e: Exception) {
            android.util.Log.e("MainActivity", "请求屏幕录制失败: ${e.message}", e)
            pendingProjectionCallback = null
            callback(false)
        }
    }

    /// 悬浮窗诊断：一次性返回「权限 / 服务 / 窗口挂载 / 引擎缓存」四项真实状态
    ///
    /// ## 为什么必须用反射读私有字段
    ///
    /// 历史问题（HANDOVER P0-A/P0-B）：
    /// - `showOverlay()` 返回 success 只代表 `startService(intent)` 没抛异常；
    /// - 插件自己导出的 `isOverlayActive` 读的是 `OverlayService.isRunning`，
    ///   而该字段在 `onStartCommand` 里是 **addView 之前** 置 true 的
    ///   （OverlayService.java 第 157 行），所以它也可能是「执行到一半」；
    /// - 于是 Dart 侧看到「已显示」，`dumpsys window` 里却没有窗口。
    ///
    /// ## ⚠️ `flutterView != null` 也不是可靠判据（实测插件源码）
    ///
    /// ```
    /// OverlayService.java:167  flutterView = new FlutterView(...)      ← 非 null
    /// OverlayService.java:264  windowManager.addView(flutterView, ...) ← 真正挂载
    /// OverlayService.java:271  catch → detachOverlayView() → 置 null
    /// ```
    ///
    /// 也就是说 167~264 之间存在一个时间窗：`flutterView != null` 但窗口
    /// **还没挂上去**。若拿它当判据，会重新制造「界面说已显示、屏幕上空的」。
    ///
    /// 唯一准确的判据是 `View.isAttachedToWindow`：它只在 `addView()` 成功
    /// 后才返回 true，`removeView()` 后立刻变回 false。
    ///
    /// 所以这里同时返回两个字段：
    /// - `overlayViewExists`：`flutterView != null`（弱判据，仅用于区分
    ///   「服务还没建 View」与「View 建了但没挂上」）
    /// - `overlayViewAttached`：`flutterView.isAttachedToWindow`（**强判据**）
    ///
    /// 读不到就给 null（未知），由 Dart 侧按「未知」处理，
    /// **绝不**把「读不到」当成「已挂载」。
    private fun diagnoseOverlay(): Map<String, Any?> {
        val info = mutableMapOf<String, Any?>()

        info["permissionGranted"] = checkOverlayPermission()

        // 服务与引擎状态：读插件的静态字段，读不到就给 null（未知）
        var running: Boolean? = null
        var engineCached: Boolean? = null
        var viewExists: Boolean? = null
        var viewAttached: Boolean? = null
        var windowManagerPresent: Boolean? = null

        try {
            val serviceClass = Class.forName(
                "flutter.overlay.window.flutter_overlay_window.OverlayService"
            )
            running = serviceClass.getField("isRunning").getBoolean(null)

            val instanceField = serviceClass.getDeclaredField("instance")
            instanceField.isAccessible = true
            val instance = instanceField.get(null)

            if (instance != null) {
                val viewField = serviceClass.getDeclaredField("flutterView")
                viewField.isAccessible = true
                val view = viewField.get(instance) as? View
                viewExists = view != null
                // 强判据：只有 addView 成功后 isAttachedToWindow 才是 true。
                // view 为 null 时明确是「没挂载」，不是「未知」。
                viewAttached = view?.isAttachedToWindow ?: false

                val wmField = serviceClass.getDeclaredField("windowManager")
                wmField.isAccessible = true
                windowManagerPresent = wmField.get(instance) != null
            } else {
                // 服务实例不存在：明确表示「没挂载」，不是「未知」
                viewExists = false
                viewAttached = false
                windowManagerPresent = false
            }
        } catch (e: Throwable) {
            android.util.Log.w("MainActivity", "diagnoseOverlay 读取插件状态失败: ${e.message}", e)
        }

        try {
            val cacheClass = Class.forName("io.flutter.embedding.engine.FlutterEngineCache")
            val getInstance = cacheClass.getMethod("getInstance")
            val cache = getInstance.invoke(null)
            val get = cacheClass.getMethod("get", String::class.java)
            // "myCachedEngine" 是插件 OverlayConstants.CACHED_TAG 的字面值。
            // 刻意写字面量而不是引用插件类：插件未进 classpath 时
            // 反射读不到会抛异常，这里必须保证诊断本身永不崩。
            engineCached = get.invoke(cache, "myCachedEngine") != null
        } catch (e: Throwable) {
            android.util.Log.w("MainActivity", "diagnoseOverlay 读取引擎缓存失败: ${e.message}", e)
        }

        info["serviceRunning"] = running
        info["overlayViewExists"] = viewExists
        info["overlayViewAttached"] = viewAttached
        info["windowManagerPresent"] = windowManagerPresent
        info["overlayEngineCached"] = engineCached
        info["sdkInt"] = Build.VERSION.SDK_INT

        // ---- 几何诊断（v0.12.1 新增）----
        //
        // ## 为什么必须加这一段
        //
        // 真机实测出现过这样的组合：六项布尔全 true（含 viewAttached，
        // 即 addView 确实成功），但屏幕上什么都看不见。
        // 那一刻所有「服务没起来 / 引擎丢了 / addView 失败」的解释都被排除，
        // 只剩一种可能：**窗口在，但几何或可见性让它不出现在可视区域**。
        //
        // 光凭布尔值无法继续定位，必须拿到真实像素坐标：
        // - width/height == 0            → 尺寸塌成 0（对齐后就是不可见）
        // - y / top 落在屏幕外            → 被 y 偏移（-statusBarHeight）推出去
        // - alpha == 0                   → 整窗透明
        // - visibility != VISIBLE         → 被系统或自身隐藏
        // - width/height 远大于屏幕       → dp 被重复换算，撑爆可视区
        //
        // 这些值直接来自 View 与 LayoutParams，不依赖任何插件私有语义。
        try {
            val serviceClass = Class.forName(
                "flutter.overlay.window.flutter_overlay_window.OverlayService"
            )
            val instanceField = serviceClass.getDeclaredField("instance")
            instanceField.isAccessible = true
            val instance = instanceField.get(null)
            val viewField = serviceClass.getDeclaredField("flutterView")
            viewField.isAccessible = true
            val view = viewField.get(instance) as? View

            if (view != null) {
                info["viewWidth"] = view.width
                info["viewHeight"] = view.height
                info["viewVisible"] = view.visibility == View.VISIBLE
                info["viewAlpha"] = view.alpha

                // 视图在屏幕上的真实矩形（相对屏幕左上角）
                val loc = IntArray(2)
                view.getLocationOnScreen(loc)
                info["screenX"] = loc[0]
                info["screenY"] = loc[1]

                // WindowManager 实际生效的 LayoutParams：这才是窗口的权威几何
                val lp = view.layoutParams as? android.view.WindowManager.LayoutParams
                if (lp != null) {
                    info["lpWidth"] = lp.width
                    info["lpHeight"] = lp.height
                    info["lpX"] = lp.x
                    info["lpY"] = lp.y
                    info["lpGravity"] = lp.gravity
                    info["lpAlpha"] = lp.alpha
                    info["lpFormat"] = lp.format
                    info["lpFlags"] = lp.flags
                    info["lpType"] = lp.type
                }

                // 屏幕尺寸：用于判断窗口是否被推到可视区之外
                val dm = android.util.DisplayMetrics()
                @Suppress("DEPRECATION")
                windowManager.defaultDisplay.getRealMetrics(dm)
                info["screenWidthPx"] = dm.widthPixels
                info["screenHeightPx"] = dm.heightPixels
                info["densityDpi"] = dm.densityDpi

                // ---- 渲染像素探针（v0.12.2 新增）----
                //
                // ## 为什么还需要这一段
                //
                // 几何诊断只能证明「窗口的位置和尺寸合法」，证明不了
                // 「窗口里画了东西」。真机上完全可能出现：
                // 窗口在 WindowManager 里、几何全部合法、isAttachedToWindow=true，
                // 但 FlutterView 内部一个像素都没画出来 —— 屏幕就是空的。
                //
                // 插件 `OverlayService.java:167` 是这样建 View 的：
                // ```java
                // flutterView = new FlutterView(ctx, new FlutterTextureView(ctx));
                // ```
                // 内部是 **TextureView**（不是 SurfaceView）。TextureView 的内容
                // 由 View 树自己合成，所以 `TextureView.getBitmap()` 真的能读到
                // Flutter 绘制出来的像素。这就是「窗口在但看不见」的决定性判据：
                //
                // - 非透明像素 == 0  且 available == true  → **画了，但是全透明**
                // - 非透明像素 == 0  且 available == false → **Surface 没就绪**（首帧没提交）
                // - 非透明像素 > 0                        → 内容确实画出来了，
                //                                            那看不见的原因只能是
                //                                            被遮挡 / 层级 / 用户在别的界面
                //
                // 读不到就一律不写这个 key（Dart 侧得到 null = 未知），
                // 绝不用猜测值填空。
                try {
                    // v0.12.5：渲染表面已换成 FlutterSurfaceView。
                    // 先识别实际用的是哪种后端，Dart 侧据此判断数字是否可信。
                    val surfaceView = findSurfaceView(view)
                    val textureView = findTextureView(view)

                    if (surfaceView != null) {
                        // ---- SurfaceView 路径（当前生产路径）----
                        //
                        // SurfaceView 有独立 SurfaceFlinger 层，**不能**用
                        // getBitmap() 采样。所以「内容到底有没有画出来」
                        // 改问引擎自己：FlutterJNI.getBitmap() 读的是
                        // 引擎最近一次栅格化的结果，与用哪种 View 无关。
                        //
                        // 这个判据比原来的 TextureView 采样**更强**：
                        // 它直接回答「Flutter 有没有产出内容」，
                        // 不受「层是否被合成」干扰，能把两种失败分开：
                        //   enginePixels>0 且屏幕仍空 → 层/合成问题
                        //   enginePixels=0            → 引擎根本没画（overlayMain 没跑）
                        info["renderBackend"] = "surface"
                        info["renderAvailable"] =
                            surfaceView.holder?.surface?.isValid == true
                        info["renderSurfaceViewVisible"] = surfaceView.isShown

                        try {
                            val engine = Class.forName(
                                "io.flutter.embedding.engine.FlutterEngineCache"
                            ).getMethod("getInstance").invoke(null)
                            val cached = engine.javaClass
                                .getMethod("get", String::class.java)
                                .invoke(engine, "myCachedEngine")
                            if (cached != null) {
                                // FlutterEngine.getRenderer() 是 public
                                val renderer = cached.javaClass
                                    .getMethod("getRenderer").invoke(cached)
                                // ⚠️ FlutterRenderer 里的 flutterJNI 是
                                // `private final` 字段，**没有 getter**
                                // （已核对 flutter 3.50.1 源码：
                                //  FlutterRenderer.java:96 只有字段声明）。
                                // 所以必须走 getDeclaredField + isAccessible，
                                // 用 getMethod("getFlutterJNI") 会直接抛
                                // NoSuchMethodException，被 catch 吞掉后
                                // 探针就永远没有读数。
                                val jniField = renderer.javaClass
                                    .getDeclaredField("flutterJNI")
                                jniField.isAccessible = true
                                val jni = jniField.get(renderer)
                                if (jni != null) {
                                    // ⚠️ FlutterJNI.getBitmap() 内部第一句就是
                                    // `ensureRunningOnMainThread()`，非主线程调用
                                    // 直接抛 RuntimeException（已核对
                                    // FlutterJNI.java:1715-1721）。这里显式检查，
                                    // 避免它变成一条被吞掉的异常日志 ——
                                    // 那样探针会「看起来工作、其实永远没数」。
                                    val onMainThread =
                                        android.os.Looper.myLooper() ==
                                            android.os.Looper.getMainLooper()
                                    if (!onMainThread) {
                                        android.util.Log.w(
                                            "MainActivity",
                                            "引擎帧采样跳过：不在主线程（${Thread.currentThread().name}）"
                                        )
                                    } else {
                                        val bmp = jni.javaClass
                                            .getMethod("getBitmap")
                                            .invoke(jni) as? android.graphics.Bitmap
                                        if (bmp != null) {
                                            val w = bmp.width
                                            val h = bmp.height
                                            if (w > 0 && h > 0) {
                                                val pixels = IntArray(w * h)
                                                bmp.getPixels(pixels, 0, w, 0, 0, w, h)
                                                var nonTransparent = 0
                                                for (p in pixels) {
                                                    if (((p ushr 24) and 0xFF) > 8) {
                                                        nonTransparent++
                                                    }
                                                }
                                                info["renderNonTransparentPx"] = nonTransparent
                                                info["renderSampledPx"] = w * h
                                                info["renderBitmapW"] = w
                                                info["renderBitmapH"] = h
                                                bmp.recycle()
                                            }
                                        }
                                    }
                                }
                            }
                        } catch (e: Throwable) {
                            android.util.Log.w(
                                "MainActivity",
                                "引擎帧采样失败（不影响其它判据）: ${e.message}",
                                e
                            )
                        }
                    } else if (textureView != null) {
                        // ---- TextureView 路径（兼容旧插件版本）----
                        info["renderBackend"] = "texture"
                        val available = textureView.isAvailable
                        info["renderAvailable"] = available
                        // ⚠️ 必须先判 isAvailable 再采样。
                        // TextureView.getBitmap() 在 Surface 未就绪时会抛
                        // IllegalStateException。虽然外面有 catch 兜底，
                        // 但那条路径会把「首帧没提交」这个**我们要的结论**
                        // 变成一条异常日志 —— 既刷屏又掩盖真相。
                        // avail=false 本身就是答案，不需要再去采样。
                        if (available) {
                            val outW = textureView.width
                            val outH = textureView.height
                            if (outW > 0 && outH > 0) {
                                // 降采样：只需要判断「有没有像素」，不需要原分辨率，
                                // 免得每次诊断都分配一张 1440x720 的 Bitmap。
                                val maxDim = 320
                                val scale = Math.max(1, Math.max(outW, outH) / maxDim)
                                val bw = Math.max(1, outW / scale)
                                val bh = Math.max(1, outH / scale)
                                val bmp = textureView.getBitmap(bw, bh)
                                if (bmp != null) {
                                    val pixels = IntArray(bw * bh)
                                    bmp.getPixels(pixels, 0, bw, 0, 0, bw, bh)
                                    var nonTransparent = 0
                                    // alpha 阈值 8：抗锯齿边缘会有极低 alpha 的
                                    // 半透明像素，那不算「画了东西」。
                                    for (p in pixels) {
                                        if (((p ushr 24) and 0xFF) > 8) nonTransparent++
                                    }
                                    info["renderNonTransparentPx"] = nonTransparent
                                    info["renderSampledPx"] = bw * bh
                                    info["renderBitmapW"] = bw
                                    info["renderBitmapH"] = bh
                                    bmp.recycle()
                                }
                            }
                        }
                    } else {
                        info["renderBackend"] = "none"
                    }
                } catch (e: Throwable) {
                    android.util.Log.w("MainActivity", "渲染像素探针失败: ${e.message}", e)
                }
            }
        } catch (e: Throwable) {
            android.util.Log.w("MainActivity", "diagnoseOverlay 几何诊断失败: ${e.message}", e)
        }

        return info
    }

    /// 在 View 树里找 TextureView
    ///
    /// ## 为什么需要递归
    ///
    /// 插件建的是 `new FlutterView(ctx, new FlutterTextureView(ctx))`。
    /// `FlutterView` 真实类型在不同 Flutter 版本里是 `FlutterTextureView`
    /// 的直接或间接容器，我们**不去赌它的继承链**：直接按 `TextureView`
    /// 类型做深度优先搜索，找到第一个就返回。
    ///
    /// 找不到返回 null —— 调用方据此把 `renderBackend` 写成 `none`，
    /// Dart 侧得到 null（未知），绝不当成「画了」。
    private fun findTextureView(root: View): android.view.TextureView? {
        if (root is android.view.TextureView) return root
        if (root is android.view.ViewGroup) {
            for (i in 0 until root.childCount) {
                val found = findTextureView(root.getChildAt(i))
                if (found != null) return found
            }
        }
        return null
    }

    /// 在 View 树里找 SurfaceView
    ///
    /// ## v0.12.5：渲染表面已换成 SurfaceView
    ///
    /// `FlutterTextureView` 在 `TYPE_APPLICATION_OVERLAY` 这类无 Activity 的
    /// 窗口里拿不到有效合成：真机读数是 `avail=true` + `pixels=0`，
    /// 而且换 Impeller/Skia 后端读数逐字不变 —— 证明问题不在 GPU 后端，
    /// 而在 TextureView 这条「依赖宿主 View 树 draw pass」的路径。
    ///
    /// 现在插件已改用 `FlutterSurfaceView(ctx, true)`（透明模式），
    /// 它拥有独立的 SurfaceFlinger 层，不依赖宿主 draw pass。
    ///
    /// SurfaceView **无法** `getBitmap()` 采样（那是 TextureView 的能力），
    /// 所以像素判据改走引擎自身的栅格化结果（见下面的 engineFrame 段）。
    /// 这里只负责**识别出用的是哪种后端**，供 Dart 侧判断数字是否可信。
    private fun findSurfaceView(root: View): android.view.SurfaceView? {
        if (root is android.view.SurfaceView) return root
        if (root is android.view.ViewGroup) {
            for (i in 0 until root.childCount) {
                val found = findSurfaceView(root.getChildAt(i))
                if (found != null) return found
            }
        }
        return null
    }

    /// 打开悬浮窗权限设置页
    private fun openOverlaySettings() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val intent = Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName"))
            startActivity(intent)
        }
    }
    
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == OVERLAY_PERMISSION_REQUEST_CODE) {
            // 以系统真实权限为准，而不是 resultCode：
            // 部分 ROM 在「用户在设置页打开开关」后仍回 RESULT_CANCELED。
            val granted = checkOverlayPermission()
            val cb = pendingOverlayPermissionCallback
            pendingOverlayPermissionCallback = null
            cb?.invoke(granted)
        } else if (requestCode == MEDIA_PROJECTION_REQUEST_CODE) {
            val granted = resultCode == Activity.RESULT_OK && data != null
            if (granted) {
                // 保存凭证，供前台服务使用
                AudioCaptureService.grantedResultCode = resultCode
                AudioCaptureService.grantedResultData = data
            }
            pendingProjectionCallback?.invoke(granted)
            pendingProjectionCallback = null
        }
    }
    
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        
        when (requestCode) {
            AUDIO_PERMISSION_REQUEST_CODE -> {
                val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
                pendingAudioPermissionCallback?.invoke(granted)
                pendingAudioPermissionCallback = null
            }
            NOTIFICATION_PERMISSION_REQUEST_CODE -> {
                val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
                pendingNotificationPermissionCallback?.invoke(granted)
                pendingNotificationPermissionCallback = null
            }
        }
    }
}