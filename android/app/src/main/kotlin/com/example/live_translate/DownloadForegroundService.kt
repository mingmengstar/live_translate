package com.example.live_translate

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/**
 * 模型下载前台服务（v0.21.0）
 *
 * ## 为什么必须有它
 *
 * 用户反馈：模型动辄 100MB~1.1GB，手机上要下十几分钟到半小时。
 * 下载逻辑在 Dart 侧（`DownloadManager` → `ModelLoader`），而 Dart 跑在
 * Flutter 引擎所在进程里 —— 用户一旦切到别的 App 或锁屏，Android 会把
 * 进程放进 cached 状态，**网络与定时器都会被冻结**，下载随即停摆；
 * 更糟的是进程可能被直接杀掉，1GB 白下。
 *
 * 前台服务的作用就是「告诉系统这个进程还在干活」：
 * 挂上通知栏常驻通知，进程优先级提到 foreground，不再被冻结 / 回收。
 *
 * ## 设计约束（踩过的坑）
 *
 * 1. **必须先 startForeground 再干活**：Android 14+ 要求
 *    `startForeground()` 在 5 秒内调用且带类型，否则
 *    `MissingForegroundServiceTypeException`；
 * 2. **通知必须有合法 smallIcon**：否则 `Invalid notification` 直接崩
 *    （`ic_notification_translate` 与 AudioCaptureService 共用同一个图标）；
 * 3. **清单必须声明 `foregroundServiceType="dataSync"`** 与
 *    `FOREGROUND_SERVICE_DATA_SYNC` 权限，否则 SecurityException；
 * 4. **不持有下载逻辑**：下载在 Dart 侧，本服务只负责「保活 + 显示进度」。
 *    Dart 侧通过 MethodChannel 调用 `start` / `update` / `stop`。
 */
class DownloadForegroundService : Service() {

    companion object {
        private const val TAG = "DownloadFgService"
        private const val CHANNEL_ID = "live_translate_download"
        private const val CHANNEL_NAME = "模型下载"
        private const val NOTIFICATION_ID = 4712

        private const val EXTRA_TITLE = "title"
        private const val EXTRA_PROGRESS = "progress"
        private const val EXTRA_MAX = "max"

        /** 服务是否在跑（Dart 侧可用它决定要不要再 start） */
        @Volatile
        var isRunning: Boolean = false
            private set

        /** 启动 / 更新前台服务；失败返回 false（调用方应继续下载，只是不保活） */
        fun start(context: Context, title: String): Boolean {
            return try {
                val intent = Intent(context, DownloadForegroundService::class.java).apply {
                    putExtra(EXTRA_TITLE, title)
                    putExtra(EXTRA_PROGRESS, 0)
                    putExtra(EXTRA_MAX, 0)
                }
                ContextCompat.startForegroundService(context, intent)
                true
            } catch (e: Exception) {
                Log.w(TAG, "start 失败: ${e.message}", e)
                false
            }
        }

        /** 正在跑的实例（更新通知时直接用，不用再走 startService 往返） */
        @Volatile
        private var runningInstance: DownloadForegroundService? = null

        /** 更新通知进度（progress <= 0 或 max <= 0 时显示不确定进度条） */
        fun update(context: Context, title: String, progress: Int, max: Int) {
            if (!isRunning) return
            // 优先走实例内直接更新：Android 8+ 从后台调 startService 可能抛
            // IllegalStateException（应用在后台时被禁），下载就会「通知栏卡住」。
            val service = runningInstance
            if (service != null) {
                try {
                    val manager =
                        service.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                    manager.notify(
                        NOTIFICATION_ID,
                        service.buildNotification(title, progress, max)
                    )
                    return
                } catch (e: Exception) {
                    Log.w(TAG, "update(notify) 失败: ${e.message}", e)
                }
            }
            try {
                val intent = Intent(context, DownloadForegroundService::class.java).apply {
                    putExtra(EXTRA_TITLE, title)
                    putExtra(EXTRA_PROGRESS, progress)
                    putExtra(EXTRA_MAX, max)
                }
                context.startService(intent)
            } catch (e: Exception) {
                Log.w(TAG, "update 失败: ${e.message}", e)
            }
        }

        /** 停止服务（下载全部结束时调用） */
        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, DownloadForegroundService::class.java))
            } catch (e: Exception) {
                Log.w(TAG, "stop 失败: ${e.message}")
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val title = intent?.getStringExtra(EXTRA_TITLE) ?: "正在下载模型"
        val progress = intent?.getIntExtra(EXTRA_PROGRESS, 0) ?: 0
        val max = intent?.getIntExtra(EXTRA_MAX, 0) ?: 0

        // 1) 先无条件进前台：Android 14+ 的 5 秒窗口 + 类型校验
        if (!enterForeground(title, progress, max)) {
            stopSelf()
            return START_NOT_STICKY
        }
        runningInstance = this
        isRunning = true
        return START_NOT_STICKY
    }

    private fun enterForeground(title: String, progress: Int, max: Int): Boolean {
        return try {
            createNotificationChannel()
            val notification = buildNotification(title, progress, max)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            true
        } catch (e: Exception) {
            Log.e(TAG, "enterForeground 失败: ${e.message}", e)
            false
        }
    }

    private fun createNotificationChannel() {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            CHANNEL_NAME,
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "下载识别 / 翻译模型时的进度通知"
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(title: String, progress: Int, max: Int): Notification {
        val contentIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("实时翻译")
            .setContentText(title)
            .setSmallIcon(R.drawable.ic_notification_translate)
            .setContentIntent(contentIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
        if (max > 0) {
            builder.setProgress(max, progress.coerceIn(0, max), false)
        } else {
            builder.setProgress(0, 0, true)
        }
        return builder.build()
    }

    override fun onDestroy() {
        Log.i(TAG, "onDestroy")
        isRunning = false
        runningInstance = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }
}
