package flutter.overlay.window.flutter_overlay_window;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.res.Configuration;
import android.content.res.Resources;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.app.PendingIntent;
import android.graphics.Point;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.PowerManager;
import android.util.DisplayMetrics;
import android.util.Log;
import android.util.TypedValue;
import android.view.Display;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.WindowManager;

import androidx.annotation.Nullable;
import androidx.annotation.RequiresApi;
import androidx.core.app.NotificationCompat;

import java.util.HashMap;
import java.util.Map;
import java.util.Timer;
import java.util.TimerTask;

import io.flutter.embedding.android.FlutterSurfaceView;
import io.flutter.embedding.android.FlutterView;
import io.flutter.FlutterInjector;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.embedding.engine.FlutterEngineCache;
import io.flutter.embedding.engine.FlutterEngineGroup;
import io.flutter.embedding.engine.dart.DartExecutor;
import io.flutter.plugin.common.BasicMessageChannel;
import io.flutter.plugin.common.JSONMessageCodec;
import io.flutter.plugin.common.MethodChannel;

public class OverlayService extends Service implements View.OnTouchListener {
    private final int DEFAULT_NAV_BAR_HEIGHT_DP = 48;
    private final int DEFAULT_STATUS_BAR_HEIGHT_DP = 25;

    private Integer mStatusBarHeight = -1;
    private Integer mNavigationBarHeight = -1;
    private Resources mResources;

    public static final String INTENT_EXTRA_IS_CLOSE_WINDOW = "IsCloseWindow";

    private static OverlayService instance;
    public static boolean isRunning = false;
    private WindowManager windowManager = null;
    private FlutterView flutterView;
    private MethodChannel flutterChannel;
    private BasicMessageChannel<Object> overlayMessageChannel;
    private int clickableFlag = WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE | WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE |
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN;

    private Handler mAnimationHandler = new Handler();
    private float lastX, lastY;
    private int lastYPosition;
    private boolean dragging;
    private static final float MAXIMUM_OPACITY_ALLOWED_FOR_S_AND_HIGHER = 0.8f;
    private Point szWindow = new Point();
    private Timer mTrayAnimationTimer;
    private TrayAnimationTimerTask mTrayTimerTask;
    private PowerManager.WakeLock bookingWakeLock = null;

    @Nullable
    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    private void detachOverlayView() {
        if (windowManager != null && flutterView != null) {
            try {
                windowManager.removeView(flutterView);
            } catch (Throwable t) {
                Log.w("OverlayService", "Failed to remove overlay view", t);
            }
        }
        if (flutterView != null) {
            try {
                flutterView.detachFromFlutterEngine();
            } catch (Throwable t) {
                Log.w("OverlayService", "Failed to detach overlay view from engine", t);
            }
            flutterView = null;
        }
        windowManager = null;
    }

    @RequiresApi(api = Build.VERSION_CODES.M)
    @Override
    public void onDestroy() {
        Log.d("OverLay", "Destroying the overlay window service");
        // Release WakeLock before window teardown (timeout is 12s fallback).
        if (bookingWakeLock != null && bookingWakeLock.isHeld()) {
            try {
                bookingWakeLock.release();
                Log.d("OverlayService", "WakeLock released in onDestroy");
            } catch (Throwable t) {
                Log.w("OverlayService", "WakeLock release failed (non-fatal)", t);
            }
            bookingWakeLock = null;
        }
        // Cancel animation timers before detaching the view so the timer task
        // cannot call updateViewLayout on a removed view.
        if (mTrayAnimationTimer != null) {
            mTrayAnimationTimer.cancel();
            mTrayAnimationTimer = null;
        }
        if (mTrayTimerTask != null) {
            mTrayTimerTask.cancel();
            mTrayTimerTask = null;
        }
        detachOverlayView();
        isRunning = false;
        NotificationManager notificationManager = (NotificationManager) getApplicationContext().getSystemService(Context.NOTIFICATION_SERVICE);
        if (notificationManager != null) {
            notificationManager.cancel(OverlayConstants.NOTIFICATION_ID);
        }
        instance = null;
    }

    @RequiresApi(api = Build.VERSION_CODES.JELLY_BEAN_MR1)
    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        mResources = getApplicationContext().getResources();
        if (intent == null) {
            Log.w("OverlayService", "onStartCommand restarted with null intent; stopping service");
            isRunning = false;
            stopSelf(startId);
            return START_NOT_STICKY;
        }
        int startX = intent.getIntExtra("startX", OverlayConstants.DEFAULT_XY);
        int startY = intent.getIntExtra("startY", OverlayConstants.DEFAULT_XY);
        boolean isCloseWindow = intent.getBooleanExtra(INTENT_EXTRA_IS_CLOSE_WINDOW, false);
        if (isCloseWindow) {
            detachOverlayView();
            stopSelf();
            isRunning = false;
            return START_NOT_STICKY;
        }
        if (windowManager != null || flutterView != null) {
            detachOverlayView();
        }
        isRunning = true;
        Log.d("onStartCommand", "Service started");
        FlutterEngine engine = FlutterEngineCache.getInstance().get(OverlayConstants.CACHED_TAG);
        if (engine == null) {
            Log.e("OverlayService", "Cached Flutter engine missing in onStartCommand; stopping service");
            isRunning = false;
            stopSelf(startId);
            return START_NOT_STICKY;
        }
        engine.getLifecycleChannel().appIsResumed();
        // ==================================================================
        // P0-A 修复（v0.12.5）：FlutterTextureView -> FlutterSurfaceView
        // ==================================================================
        //
        // ## 为什么换渲染表面（有真机读数背书，不是猜的）
        //
        // 真机读数：
        //   backend=texture  avail=true  pixels=0/60480(0.0%)
        //   view=1344x720 lp=1344x720@(0,0) alpha=1.0 vis=true type=2038
        //
        // 关键事实：**关掉 Impeller 回退 Skia 后，这三个读数逐字不变。**
        // 也就是说换 GPU 后端对这个窗口毫无影响 —— 问题不在后端，
        // 而在「TextureView 这条渲染表面能不能被合成到屏幕上」。
        //
        // ## 为什么 TextureView 会是空的
        //
        // TextureView 的内容不是自己画到屏幕上的：它把 SurfaceTexture
        // 的内容作为**硬件层**参与 View 树的绘制，再由 ViewRootImpl
        // 合成。也就是说它依赖「这个窗口真的执行过一次 draw pass」。
        //
        // 而 FlutterView.attachToFlutterEngine() 里调用了
        // `resetWillNotDraw(...)`：非软件渲染且无无障碍时会给 FlutterView
        // 设 `setWillNotDraw(true)`。对一个 TYPE_APPLICATION_OVERLAY 的
        // 无 Activity 窗口，这条路径下 TextureView 的层常常拿不到有效
        // 合成，于是 SurfaceTexture 是「可用但全透明」——
        // 正好就是 avail=true + pixels=0 这个组合。
        //
        // ## 为什么 SurfaceView 能绕过它
        //
        // SurfaceView 有**自己独立的 SurfaceFlinger 层**，内容由系统合成，
        // 完全不依赖宿主 View 树的 draw pass。这正是所有生产级 Flutter
        // 悬浮窗方案（以及系统自己的悬浮 UI）都用 SurfaceView 的原因。
        //
        // `renderTransparently=true` 会让它：
        //   - getHolder().setFormat(PixelFormat.TRANSPARENT)
        //   - setZOrderOnTop(true)
        // 从而支持我们这种「圆角卡片 + 半透明背景」的字幕条。
        //
        // ## 代价
        //
        // - SurfaceView 无法用 getBitmap() 采样，所以像素探针同步改成
        //   「读引擎自己栅格化的最后一帧」（见 MainActivity），
        //   判据强度不降反升：它直接回答「引擎到底有没有画内容」。
        // - 窗口级 alpha 对独立 Surface 不完全生效（字幕条本身是
        //   圆角卡片，影响很小）。
        flutterView = new FlutterView(
                getApplicationContext(),
                new FlutterSurfaceView(getApplicationContext(), true));
        flutterView.attachToFlutterEngine(engine);
        flutterView.setFitsSystemWindows(true);
        flutterView.setFocusable(true);
        flutterView.setFocusableInTouchMode(true);
        flutterView.setBackgroundColor(Color.TRANSPARENT);
        if (flutterChannel == null) {
            Log.e("OverlayService", "Method channel was not initialised before onStartCommand");
            isRunning = false;
            detachOverlayView();
            stopSelf(startId);
            return START_NOT_STICKY;
        }
        flutterChannel.setMethodCallHandler((call, result) -> {
            if (call.method.equals("updateFlag")) {
                Object flagArg = call.argument("flag");
                if (flagArg == null) {
                    result.error("INVALID_ARG", "updateFlag: 'flag' argument is null", null);
                    return;
                }
                updateOverlayFlag(result, flagArg.toString());
            } else if (call.method.equals("updateOverlayPosition")) {
                Integer x = call.argument("x");
                Integer y = call.argument("y");
                if (x == null || y == null) {
                    result.error("INVALID_ARG", "updateOverlayPosition: 'x' or 'y' argument is null", null);
                    return;
                }
                moveOverlay(x, y, result);
            } else if (call.method.equals("resizeOverlay")) {
                Integer width = call.argument("width");
                Integer height = call.argument("height");
                Boolean enableDrag = call.argument("enableDrag");
                if (width == null || height == null || enableDrag == null) {
                    result.error("INVALID_ARG", "resizeOverlay: 'width', 'height', or 'enableDrag' argument is null", null);
                    return;
                }
                resizeOverlay(width, height, enableDrag, result);
            } else if (call.method.equals("resizeOverlayImmediate")) {
                // v0.17.4: 绕过 Dart 侧 200ms/3dp 节流的原生即时 resize
                // 由 overlay 侧收到字幕更新时直接调用，保证「一个字到达 = 一次扩高」
                Integer width = call.argument("width");
                Integer height = call.argument("height");
                Boolean enableDrag = call.argument("enableDrag");
                if (width == null || height == null || enableDrag == null) {
                    result.error("INVALID_ARG", "resizeOverlayImmediate: missing args", null);
                    return;
                }
                resizeOverlayImmediate(width, height, enableDrag, result);
            } else {
                result.notImplemented();
            }
        });
        if (overlayMessageChannel != null) {
            // ==============================================================
            // P0-B 修复（v0.14.0）：必须回包，否则 overlay 侧永久 await
            // ==============================================================
            //
            // 旧实现是 `WindowSetup.messenger.send(message)`（单参、
            // fire-and-forget）。而 overlay 侧发命令用的是
            // `BasicMessageChannel.send()`，它返回一个 Future —— 只有
            // 原生 handler 调用 `reply.reply(...)` 这个 Future 才会完成。
            // 单参 send 从不回包，于是 `overlay_screen.dart` 的
            // `await _sendCommand(...)` 永远挂着，用户看到的就是
            // 「切位置 / 停止翻译 点了没反应」。
            //
            // 改成双参 `send(message, reply)`：把主引擎 Dart 侧
            // （`FlutterScreenOverlay.overlayListener` 注册的 handler）
            // 的返回值原样回给 overlay 侧，未来才会真正完成。
            //
            // 主 App 已退出 / 还没订阅时，Dart 侧没有 handler，
            // Flutter 会以 null 回包，同样不会挂住。
            overlayMessageChannel.setMessageHandler((message, reply) -> {
                BasicMessageChannel<Object> main = WindowSetup.messenger;
                if (main != null) {
                    main.send(message, reply);
                } else {
                    // 主引擎已 detach：明确回一个 null，让 overlay 的
                    // Future 结束，而不是无声挂起。
                    Log.w("OverlayService", "overlay->main dropped: WindowSetup.messenger is null");
                    reply.reply(null);
                }
            });
        }
        windowManager = (WindowManager) getSystemService(WINDOW_SERVICE);
        if (windowManager == null) {
            Log.e("OverlayService", "WindowManager unavailable; stopping service");
            isRunning = false;
            detachOverlayView();
            stopSelf(startId);
            return START_NOT_STICKY;
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.HONEYCOMB) {
            windowManager.getDefaultDisplay().getSize(szWindow);
        } else {
            DisplayMetrics displaymetrics = new DisplayMetrics();
            windowManager.getDefaultDisplay().getMetrics(displaymetrics);
            int w = displaymetrics.widthPixels;
            int h = displaymetrics.heightPixels;
            szWindow.set(w, h);
        }
        int dx = startX == OverlayConstants.DEFAULT_XY ? 0 : startX;
        int dy = startY == OverlayConstants.DEFAULT_XY ? -statusBarHeightPx() : startY;
        WindowManager.LayoutParams params = new WindowManager.LayoutParams(
                WindowSetup.width == -1999 ? -1 : WindowSetup.width,
                WindowSetup.height != -1999 ? WindowSetup.height : screenHeight(),
                0,
                -statusBarHeightPx(),
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.O ? WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY : WindowManager.LayoutParams.TYPE_PHONE,
                WindowSetup.flag | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
                        | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
                        | WindowManager.LayoutParams.FLAG_LAYOUT_INSET_DECOR
                        | WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED,
                PixelFormat.TRANSLUCENT
        );
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && WindowSetup.flag == clickableFlag) {
            params.alpha = MAXIMUM_OPACITY_ALLOWED_FOR_S_AND_HIGHER;
        }
        params.gravity = WindowSetup.gravity;
        // For wakeScreen overlays (e.g. booking), ask the system to turn the
        // screen on when this window appears.  FLAG_TURN_SCREEN_ON is
        // respected on TYPE_APPLICATION_OVERLAY windows on Android 8–13+.
        // The WakeLock below is the belt-and-suspenders fallback.
        if (WindowSetup.wakeScreen) {
            params.flags |= WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
                    | WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED;
        }
        flutterView.setOnTouchListener(this);
        try {
            windowManager.addView(flutterView, params);
        } catch (WindowManager.BadTokenException e) {
            // Window token invalid: Activity was destroyed while service was starting
            // (common during rapid app backgrounding on Android 12+).
            Log.e("OverlayService", "addView failed — window token invalid. Activity may have been destroyed.", e);
            isRunning = false;
            detachOverlayView();
            stopSelf(startId);
            return START_NOT_STICKY;
        } catch (Exception e) {
            Log.e("OverlayService", "addView failed with unexpected error", e);
            isRunning = false;
            detachOverlayView();
            stopSelf(startId);
            return START_NOT_STICKY;
        }
        // WakeLock: acquired AFTER addView so we only wake the screen when the
        // overlay window was successfully added.  ACQUIRE_CAUSES_WAKEUP forces
        // the screen on even from deep sleep.  The 12-second timeout is a
        // safety net; onDestroy() releases it earlier when the overlay closes.
        if (WindowSetup.wakeScreen) {
            try {
                PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
                if (pm != null) {
                    if (bookingWakeLock != null && bookingWakeLock.isHeld()) {
                        bookingWakeLock.release();
                    }
                    @SuppressWarnings("deprecation")
                    PowerManager.WakeLock wl = pm.newWakeLock(
                            PowerManager.SCREEN_BRIGHT_WAKE_LOCK | PowerManager.ACQUIRE_CAUSES_WAKEUP,
                            "lozy:bookingOverlayWakeLock");
                    wl.acquire(12_000L);
                    bookingWakeLock = wl;
                    Log.d("OverlayService", "WakeLock acquired — screen will wake for booking overlay");
                }
            } catch (Throwable t) {
                Log.w("OverlayService", "WakeLock acquisition failed (non-fatal)", t);
            }
        }
        moveOverlay(dx, dy, null);
        return START_STICKY;
    }


    @RequiresApi(api = Build.VERSION_CODES.JELLY_BEAN_MR1)
    private int screenHeight() {
        Display display = windowManager.getDefaultDisplay();
        DisplayMetrics dm = new DisplayMetrics();
        display.getRealMetrics(dm);
        return inPortrait() ?
                dm.heightPixels + statusBarHeightPx() + navigationBarHeightPx()
                :
                dm.heightPixels + statusBarHeightPx();
    }

    private int statusBarHeightPx() {
        if (mStatusBarHeight == -1) {
            int statusBarHeightId = mResources.getIdentifier("status_bar_height", "dimen", "android");

            if (statusBarHeightId > 0) {
                mStatusBarHeight = mResources.getDimensionPixelSize(statusBarHeightId);
            } else {
                mStatusBarHeight = dpToPx(DEFAULT_STATUS_BAR_HEIGHT_DP);
            }
        }

        return mStatusBarHeight;
    }

    int navigationBarHeightPx() {
        if (mNavigationBarHeight == -1) {
            int navBarHeightId = mResources.getIdentifier("navigation_bar_height", "dimen", "android");

            if (navBarHeightId > 0) {
                mNavigationBarHeight = mResources.getDimensionPixelSize(navBarHeightId);
            } else {
                mNavigationBarHeight = dpToPx(DEFAULT_NAV_BAR_HEIGHT_DP);
            }
        }

        return mNavigationBarHeight;
    }


    private void updateOverlayFlag(MethodChannel.Result result, String flag) {
        if (windowManager != null && flutterView != null) {
            WindowSetup.setFlag(flag);
            WindowManager.LayoutParams params = (WindowManager.LayoutParams) flutterView.getLayoutParams();
            params.flags = WindowSetup.flag | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS |
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN |
                    WindowManager.LayoutParams.FLAG_LAYOUT_INSET_DECOR | WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && WindowSetup.flag == clickableFlag) {
                params.alpha = MAXIMUM_OPACITY_ALLOWED_FOR_S_AND_HIGHER;
            } else {
                params.alpha = 1;
            }
            try {
                windowManager.updateViewLayout(flutterView, params);
                result.success(true);
            } catch (Exception e) {
                Log.e("OverlayService", "updateOverlayFlag: updateViewLayout failed (permission revoked or view detached)", e);
                result.success(false);
            }
        } else {
            result.success(false);
        }
    }

    private void resizeOverlay(int width, int height, boolean enableDrag, MethodChannel.Result result) {
        if (windowManager != null && flutterView != null) {
            WindowManager.LayoutParams params = (WindowManager.LayoutParams) flutterView.getLayoutParams();
            params.width = (width == -1999 || width == -1) ? -1 : dpToPx(width);
            // Fixed: was (height != 1999 || height != -1) which is always true.
            params.height = (height == -1999 || height == -1) ? -1 : dpToPx(height);
            WindowSetup.enableDrag = enableDrag;
            // v0.14.0：窗口变高/变矮后位置可能越界（CENTER gravity 尤其明显：
            // 高度变了但 y 偏移是按旧高度拖出来的），这里顺手收一次。
            clampToScreen(params);
            try {
                windowManager.updateViewLayout(flutterView, params);
                result.success(true);
            } catch (Exception e) {
                Log.e("OverlayService", "resizeOverlay: updateViewLayout failed (permission revoked or view detached)", e);
                result.success(false);
            }
        } else {
            result.success(false);
        }
    }

    // v0.17.4: 原生即时 resize —— 完全跳过 Dart 侧节流/容差/补发机制
    // 由 overlay 侧收到字幕更新（_applySubtitle → _scheduleResize(force: true)）时直接调用
    // 保证「一个字到达 = 一次扩高」，解决首字不扩、重叠、抖动
    private void resizeOverlayImmediate(int width, int height, boolean enableDrag, MethodChannel.Result result) {
        if (windowManager != null && flutterView != null) {
            WindowManager.LayoutParams params = (WindowManager.LayoutParams) flutterView.getLayoutParams();
            params.width = (width == -1999 || width == -1) ? -1 : dpToPx(width);
            params.height = (height == -1999 || height == -1) ? -1 : dpToPx(height);
            WindowSetup.enableDrag = enableDrag;
            // 即时路径：不做 200ms/3dp 节流、不启补发定时器、直接 clamp+apply
            clampToScreen(params);
            try {
                windowManager.updateViewLayout(flutterView, params);
                result.success(true);
            } catch (Exception e) {
                Log.e("OverlayService", "resizeOverlayImmediate: updateViewLayout failed", e);
                result.success(false);
            }
        } else {
            result.success(false);
        }
    }

    private static int clampInt(int value, int lo, int hi) {
        if (hi < lo) return lo;
        return value < lo ? lo : (value > hi ? hi : value);
    }

    /**
     * 把窗口偏移收进屏幕可见范围（v0.14.0，修「拖到屏外文字和按钮被裁」）。
     *
     * ## 为什么必须做
     *
     * 窗口带 `FLAG_LAYOUT_NO_LIMITS`，系统**不会**替我们拦越界偏移。
     * 旧实现 ACTION_MOVE 里直接 `params.x += dx`，用户拖两下就能把字幕条
     * 推出屏幕边缘，之后既看不到译文也点不到控制栏 —— 用户只能杀进程。
     *
     * ## 偏移量的方向语义（容易写错，记在这里）
     *
     * `params.x/y` 是**相对 gravity 的偏移**，不是绝对坐标：
     * - LEFT / TOP：正方向才进屏幕 ⇒ 有效区间 `[0, span]`
     * - RIGHT / BOTTOM：正方向同样是「往里」⇒ 也是 `[0, span]`
     * - CENTER_HORIZONTAL / CENTER_VERTICAL：0 就在正中间 ⇒ `[-span/2, span/2]`
     *
     * `span = 屏幕边长 - 窗口边长`。窗口比屏幕还大时 span ≤ 0，固定回 0。
     *
     * ## v0.28.5：`Gravity.BOTTOM` / `Gravity.TOP` 其实是**水平居中**
     *
     * 用户实测：字幕条只能往右拖，往左拖到一半就推不动（左边缘露在屏幕外）。
     *
     * 根因：`SubtitlePosition.bottom/top` 传给插件的是 `bottomCenter` /
     * `topCenter`，`WindowSetup.setGravityFromAlignment` 却写成
     * `Gravity.BOTTOM` 与 `Gravity.TOP` —— **没有 HORIZONTAL 分量**。
     * Android 的 `Gravity.apply` 对缺省的水平分量按 **CENTER_HORIZONTAL**
     * 处理（位置 = 屏幕中点 + params.x），可旧 clamp 只看
     * `params.gravity & HORIZONTAL_GRAVITY_MASK == CENTER_HORIZONTAL` 才走
     * 居中区间，否则按「左对齐、区间 [0, spanX]」处理。
     *
     * 于是同一个 x 被两套坐标系各读一遍：
     * - 系统：x=0 → 居中；x=spanX → 右偏 spanX 像素，左边缘直接出屏；
     * - clamp：x<0 一律判越界推进 0，而 0 在系统里正是**居中**位置。
     * 结果就是「能往右（x 增大到 spanX 出屏）、不能往左（clamp 死守 0，
     * 而 0 不是左边界）」，与真机现象逐点吻合。
     *
     * 修法：缺省水平分量按 CENTER_HORIZONTAL 处理，用系统**实际**的
     * 水平重力判定，而不是要求 mask 恰好等于某个常量。
     */
    private void clampToScreen(WindowManager.LayoutParams params) {
        if (params == null || windowManager == null || flutterView == null) return;

        int sw, sh;
        try {
            // 用 realMetrics：窗口带 FLAG_LAYOUT_IN_SCREEN | FLAG_LAYOUT_NO_LIMITS，
            // 坐标系是含状态栏/导航栏的整块物理屏。
            DisplayMetrics dm = new DisplayMetrics();
            windowManager.getDefaultDisplay().getRealMetrics(dm);
            sw = dm.widthPixels;
            sh = dm.heightPixels;
            szWindow.set(sw, sh);
        } catch (Exception e) {
            sw = szWindow.x;
            sh = szWindow.y;
        }
        if (sw <= 0 || sh <= 0) return;

        // v0.18.4：拖动时必须用 View 的**实际测量尺寸**，而不是 LayoutParams 里可能还是旧值的高度。
        // 原因：resizeOverlay 后 View 需要一帧才能重新布局；若拖动发生在两帧之间，
        // 用 params.height 算 span 会得到旧高度 → spanY 偏大 → clamp 把窗口拉回旧边界 → 回弹。
        // 实际高度取 flutterView.getHeight()（已布局完成的像素高），
        // 未布局时退回 params.height，再退回屏幕高。
        int vw = flutterView.getWidth();
        int vh = flutterView.getHeight();
        if (vw <= 0) vw = params.width > 0 ? params.width : sw;
        if (vh <= 0) vh = params.height > 0 ? params.height : sh;

        final int spanX = Math.max(0, sw - vw);
        final int spanY = Math.max(0, sh - vh);

        final int oldX = params.x;
        final int oldY = params.y;

        if ((params.gravity & Gravity.HORIZONTAL_GRAVITY_MASK) == Gravity.CENTER_HORIZONTAL
                || (params.gravity & Gravity.HORIZONTAL_GRAVITY_MASK) == 0) {
            // 0 == 缺省水平分量：Android 按 CENTER_HORIZONTAL 处理
            // （`Gravity.BOTTOM` / `Gravity.TOP` 就是这种写法）。
            final int half = spanX / 2;
            params.x = clampInt(params.x, -half, half);
        } else {
            params.x = clampInt(params.x, 0, spanX);
        }

        if ((params.gravity & Gravity.VERTICAL_GRAVITY_MASK) == Gravity.CENTER_VERTICAL) {
            final int half = spanY / 2;
            params.y = clampInt(params.y, -half, half);
        } else {
            params.y = clampInt(params.y, 0, spanY);
        }

        if (oldX != params.x || oldY != params.y) {
            Log.d("OverlayService", "[OverlayDrag] clamped (" + oldX + "," + oldY
                    + ") -> (" + params.x + "," + params.y + ")"
                    + " screen=" + sw + "x" + sh + " view=" + vw + "x" + vh
                    + " paramsWH=" + params.width + "x" + params.height);
        }
    }

    private void moveOverlay(int x, int y, MethodChannel.Result result) {
        if (windowManager != null && flutterView != null) {
            WindowManager.LayoutParams params = (WindowManager.LayoutParams) flutterView.getLayoutParams();
            params.x = (x == -1999 || x == -1) ? -1 : dpToPx(x);
            params.y = dpToPx(y);
            try {
                windowManager.updateViewLayout(flutterView, params);
                if (result != null) result.success(true);
            } catch (Exception e) {
                Log.e("OverlayService", "moveOverlay: updateViewLayout failed (permission revoked or view detached)", e);
                if (result != null) result.success(false);
            }
        } else {
            if (result != null) result.success(false);
        }
    }


    public static Map<String, Double> getCurrentPosition() {
        if (instance != null && instance.flutterView != null) {
            WindowManager.LayoutParams params = (WindowManager.LayoutParams) instance.flutterView.getLayoutParams();
            Map<String, Double> position = new HashMap<>();
            position.put("x", instance.pxToDp(params.x));
            position.put("y", instance.pxToDp(params.y));
            return position;
        }
        return null;
    }

    public static boolean moveOverlay(int x, int y) {
        if (instance != null && instance.flutterView != null) {
            if (instance.windowManager != null) {
                WindowManager.LayoutParams params = (WindowManager.LayoutParams) instance.flutterView.getLayoutParams();
                params.x = (x == -1999 || x == -1) ? -1 : instance.dpToPx(x);
                params.y = instance.dpToPx(y);
                instance.windowManager.updateViewLayout(instance.flutterView, params);
                return true;
            } else {
                return false;
            }
        } else {
            return false;
        }
    }


    @Override
    public void onCreate() {
        // Get the cached FlutterEngine
        FlutterEngine flutterEngine = FlutterEngineCache.getInstance().get(OverlayConstants.CACHED_TAG);

        if (flutterEngine == null) {
            // Handle the error if engine is not found
            Log.e("OverlayService", "Flutter engine not found, hence creating new flutter engine");
            FlutterEngineGroup engineGroup = new FlutterEngineGroup(this);
            DartExecutor.DartEntrypoint entryPoint = new DartExecutor.DartEntrypoint(
                FlutterInjector.instance().flutterLoader().findAppBundlePath(),
                "overlayMain"
            );  // "overlayMain" is custom entry point

            flutterEngine = engineGroup.createAndRunEngine(this, entryPoint);

            // Cache the created FlutterEngine for future use
            FlutterEngineCache.getInstance().put(OverlayConstants.CACHED_TAG, flutterEngine);
        }

        // Create the MethodChannel with the properly initialized FlutterEngine
        if (flutterEngine != null) {
            flutterChannel = new MethodChannel(flutterEngine.getDartExecutor(), OverlayConstants.OVERLAY_TAG);
            overlayMessageChannel = new BasicMessageChannel(flutterEngine.getDartExecutor(), OverlayConstants.MESSENGER_TAG, JSONMessageCodec.INSTANCE);
        }

        createNotificationChannel();
        Intent notificationIntent = new Intent(this, FlutterOverlayWindowPlugin.class);
        int pendingFlags;
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.S) {
            pendingFlags = PendingIntent.FLAG_IMMUTABLE;
        } else {
            pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT;
        }
        PendingIntent pendingIntent = PendingIntent.getActivity(this,
                0, notificationIntent, pendingFlags);
        final int notifyIcon = getDrawableResourceId("mipmap", "launcher");
        Notification notification = new NotificationCompat.Builder(this, OverlayConstants.CHANNEL_ID)
                .setContentTitle(WindowSetup.overlayTitle)
                .setContentText(WindowSetup.overlayContent)
                .setSmallIcon(notifyIcon == 0 ? R.drawable.notification_icon : notifyIcon)
                .setContentIntent(pendingIntent)
                .setVisibility(WindowSetup.notificationVisibility)
                // PRIORITY_LOW + silent: no heads-up banner / no sound for the
                // required foreground-service notification (covers pre-O too,
                // where importance is taken from the notification priority).
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setSilent(true)
                .setOnlyAlertOnce(true)
                .build();
        // Guard: on Android 12+ the system throws ForegroundServiceStartNotAllowedException
        // when startForeground() is called but the app no longer has a foreground context
        // (e.g. the Activity finished its paused→stopped transition between the
        // startForegroundService() call and this onCreate() execution).
        // Catching Exception rather than the API-31 class keeps us compatible with
        // lower minSdk compilations while still handling the crash gracefully.
        try {
            startForeground(OverlayConstants.NOTIFICATION_ID, notification);
        } catch (Exception e) {
            Log.e("OverlayService", "startForeground failed — app may have gone to background before service started. Stopping service.", e);
            stopSelf();
            return;
        }
        instance = this;
    }

    private void createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            // IMPORTANCE_LOW: the foreground-service notification is REQUIRED by
            // Android but must NOT heads-up as a banner or make a sound when the
            // overlay shows (esp. unlocked + app in background on HyperOS, where
            // IMPORTANCE_DEFAULT peeked as a banner). LOW = visible only in the
            // shade, no banner, no sound.
            NotificationChannel serviceChannel = new NotificationChannel(
                    OverlayConstants.CHANNEL_ID,
                    "Foreground Service Channel",
                    NotificationManager.IMPORTANCE_LOW
            );
            serviceChannel.setSound(null, null);
            serviceChannel.enableVibration(false);
            NotificationManager manager = getSystemService(NotificationManager.class);
            assert manager != null;
            manager.createNotificationChannel(serviceChannel);
        }
    }

    private int getDrawableResourceId(String resType, String name) {
        return getApplicationContext().getResources().getIdentifier(String.format("ic_%s", name), resType, getApplicationContext().getPackageName());
    }

    private int dpToPx(int dp) {
        return (int) TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP,
                Float.parseFloat(dp + ""), mResources.getDisplayMetrics());
    }

    private double pxToDp(int px) {
        return (double) px / mResources.getDisplayMetrics().density;
    }

    private boolean inPortrait() {
        return mResources.getConfiguration().orientation == Configuration.ORIENTATION_PORTRAIT;
    }

    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        // Recalculate overlay height when the device is rotated so the window
        // dimensions remain valid (portrait vs landscape heights differ).
        if (windowManager == null || flutterView == null) return;
        try {
            WindowManager.LayoutParams params = (WindowManager.LayoutParams) flutterView.getLayoutParams();
            // Only adjust full-height overlays; fixed-size overlays (booking card) are left alone.
            if (params.height < 0) {
                params.height = screenHeight();
                windowManager.updateViewLayout(flutterView, params);
                Log.d("OverlayService", "onConfigurationChanged: overlay height updated to " + params.height);
            }
        } catch (Exception e) {
            Log.e("OverlayService", "onConfigurationChanged: failed to update overlay layout", e);
        }
    }

    @Override
    public boolean onTouch(View view, MotionEvent event) {
        // [OverlayTap] 诊断埋点（v0.14.2）：用户实测「点字幕条没反应」，
        // 之前点击链路 0 日志，无法区分下面三种情况：
        //   A. 触摸事件根本没到这个 View（窗口 FLAG_NOT_TOUCHABLE / alpha / 尺寸为零）
        //   B. 到了这里但被 enableDrag 关掉的分支提前 return
        //   C. 到了 Dart，但 UI 没有可见变化
        // 这条日志打在 guard **之前**，所以只要出现就是 A 已排除。
        if (event.getAction() == MotionEvent.ACTION_DOWN
                || event.getAction() == MotionEvent.ACTION_UP) {
            WindowManager.LayoutParams p = null;
            try {
                if (flutterView != null) {
                    p = (WindowManager.LayoutParams) flutterView.getLayoutParams();
                }
            } catch (Exception ignored) {
            }
            Log.d("OverlayService", "[OverlayTap] native onTouch action="
                    + (event.getAction() == MotionEvent.ACTION_DOWN ? "DOWN" : "UP")
                    + " xy=(" + (int) event.getRawX() + "," + (int) event.getRawY() + ")"
                    + " enableDrag=" + WindowSetup.enableDrag
                    + " dragging=" + dragging
                    + (p == null ? " params=null"
                            : " w=" + p.width + " h=" + p.height
                              + " x=" + p.x + " y=" + p.y
                              + " alpha=" + p.alpha
                              + " flags=0x" + Integer.toHexString(p.flags)));
        }
        // Guard: flutterView may be null if detachOverlayView() ran concurrently
        // (e.g. closeOverlay called while a touch event is being processed).
        if (windowManager == null || flutterView == null || !WindowSetup.enableDrag) {
            if (event.getAction() == MotionEvent.ACTION_DOWN) {
                Log.d("OverlayService", "[OverlayTap] native guard return false"
                        + " (wm=" + (windowManager != null)
                        + " view=" + (flutterView != null)
                        + " enableDrag=" + WindowSetup.enableDrag + ")");
            }
            return false;
        }
        WindowManager.LayoutParams params = (WindowManager.LayoutParams) flutterView.getLayoutParams();
        switch (event.getAction()) {
            case MotionEvent.ACTION_DOWN:
                dragging = false;
                lastX = event.getRawX();
                lastY = event.getRawY();
                break;
            case MotionEvent.ACTION_MOVE:
                float dx = event.getRawX() - lastX;
                float dy = event.getRawY() - lastY;
                if (!dragging && dx * dx + dy * dy < 25) {
                    return false;
                }
                lastX = event.getRawX();
                lastY = event.getRawY();
                // v0.28.5：必须按**掩码**判断，不能整值比较。
                // 居中档现在是 `BOTTOM | CENTER_HORIZONTAL`，整值不再等于
                // `Gravity.BOTTOM` —— 旧写法会让 invertY 变成 false，
                // 拖动方向上下颠倒。
                final int vg = WindowSetup.gravity & Gravity.VERTICAL_GRAVITY_MASK;
                final int hg = WindowSetup.gravity & Gravity.HORIZONTAL_GRAVITY_MASK;
                boolean invertX = hg == Gravity.RIGHT;
                boolean invertY = vg == Gravity.BOTTOM;
                int xx = params.x + ((int) dx * (invertX ? -1 : 1));
                int yy = params.y + ((int) dy * (invertY ? -1 : 1));
                params.x = xx;
                params.y = yy;
                // v0.14.0：必须 clamp。窗口带 FLAG_LAYOUT_NO_LIMITS，系统不拦越界，
                // 旧实现拖两下就能把字幕条推出屏幕，之后文字和按钮全被裁掉。
                clampToScreen(params);
                try {
                    windowManager.updateViewLayout(flutterView, params);
                } catch (Exception e) {
                    Log.e("OverlayService", "onTouch ACTION_MOVE: updateViewLayout failed", e);
                }
                dragging = true;
                break;
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_CANCEL:
                // Re-check flutterView: detachOverlayView() may have run between ACTION_DOWN and ACTION_UP.
                if (flutterView == null || windowManager == null) return false;
                lastYPosition = params.y;
                if (WindowSetup.positionGravity != null && !WindowSetup.positionGravity.equals("none")) {
                    try {
                        windowManager.updateViewLayout(flutterView, params);
                        // Cancel any in-flight animation before starting a new one.
                        if (mTrayAnimationTimer != null) {
                            mTrayAnimationTimer.cancel();
                            mTrayAnimationTimer = null;
                        }
                        mTrayTimerTask = new TrayAnimationTimerTask();
                        mTrayAnimationTimer = new Timer();
                        mTrayAnimationTimer.schedule(mTrayTimerTask, 0, 25);
                    } catch (Exception e) {
                        Log.e("OverlayService", "onTouch ACTION_UP: layout update or timer failed", e);
                    }
                }
                return false;
            default:
                return false;
        }
        return false;
    }

    private class TrayAnimationTimerTask extends TimerTask {
        int mDestX;
        int mDestY;
        // Snapshot layout params at construction time.
        // Guard: flutterView can be null if detachOverlayView() races with ACTION_UP.
        final WindowManager.LayoutParams params;

        public TrayAnimationTimerTask() {
            super();
            if (flutterView == null) {
                // Service is shutting down; provide safe defaults so run() is a no-op.
                params = null;
                mDestX = 0;
                mDestY = 0;
                return;
            }
            params = (WindowManager.LayoutParams) flutterView.getLayoutParams();
            mDestY = lastYPosition;
            switch (WindowSetup.positionGravity) {
                case "auto":
                    mDestX = (params.x + (flutterView.getWidth() / 2)) <= szWindow.x / 2 ? 0 : szWindow.x - flutterView.getWidth();
                    return;
                case "left":
                    mDestX = 0;
                    return;
                case "right":
                    mDestX = szWindow.x - flutterView.getWidth();
                    return;
                default:
                    mDestX = params.x;
                    mDestY = params.y;
                    break;
            }
        }

        @Override
        public void run() {
            if (params == null) {
                // Constructor bailed out because flutterView was null; stop immediately.
                TrayAnimationTimerTask.this.cancel();
                return;
            }
            mAnimationHandler.post(() -> {
                // Guard: flutterView or windowManager may have become null while the
                // timer was scheduled (overlay closed between touch-up and animation tick).
                if (windowManager == null || flutterView == null) {
                    TrayAnimationTimerTask.this.cancel();
                    if (mTrayAnimationTimer != null) mTrayAnimationTimer.cancel();
                    return;
                }
                params.x = (2 * (params.x - mDestX)) / 3 + mDestX;
                params.y = (2 * (params.y - mDestY)) / 3 + mDestY;
                try {
                    windowManager.updateViewLayout(flutterView, params);
                } catch (Exception e) {
                    Log.e("OverlayService", "TrayAnimation: updateViewLayout failed — stopping animation", e);
                    TrayAnimationTimerTask.this.cancel();
                    if (mTrayAnimationTimer != null) mTrayAnimationTimer.cancel();
                    return;
                }
                if (Math.abs(params.x - mDestX) < 2 && Math.abs(params.y - mDestY) < 2) {
                    TrayAnimationTimerTask.this.cancel();
                    mTrayAnimationTimer.cancel();
                }
            });
        }
    }


}
