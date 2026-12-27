import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:quick_settings_with_flutter_plugins/quick_settings.dart';
import 'package:live_translate/core/service/translation_service.dart';
import 'package:live_translate/core/service/app_settings.dart';
import 'package:live_translate/core/theme/app_theme.dart';
import 'package:live_translate/core/tile/quick_settings_tile.dart';
import 'package:live_translate/ui/home_screen.dart';
// 悬浮窗 UI 所在文件。这个 import 不是「可选的整洁代码」——
// 它是 release APK 里悬浮窗能不能显示的前提条件，删掉就等于悬浮窗消失。
// 详见下面 kEmbeddedEntrypoints 的注释。
import 'package:live_translate/ui/overlay_screen.dart' show OverlayApp;

/// 悬浮窗入口点 —— **必须声明在本文件（root library）里**。
///
/// ## 绝对不能挪回 `overlay_screen.dart`（v0.12.6 真机根因）
///
/// 插件原生侧（`OverlayService.java` / `FlutterOverlayWindowPlugin.java`）
/// 启动 overlay 引擎时用的是两参数构造函数：
///
/// ```java
/// new DartExecutor.DartEntrypoint(bundlePath, "overlayMain")   // library = null
/// ```
///
/// 引擎侧 `engine/src/flutter/runtime/dart_isolate.cc:922-938`：
///
/// ```cpp
/// auto library_handle = library_name.has_value() && !empty
///                         ? ::Dart_LookupLibrary(...)
///                         : ::Dart_RootLibrary();          // ← 我们走这条
/// auto user_entrypoint_function = ::Dart_GetField(library_handle, entrypoint_handle);
/// ```
///
/// `Dart_GetField` → `Library::InvokeGetter` → `Library::LookupLocalObject`
/// → `LookupEntry`，查的是**root library 自己的顶层条目表**。
/// `LookupLocalObject` **不追 import**：import 只是把名字放进
/// main.dart 的 import 命名空间，不会写进它的 local entry table。
///
/// 所以把 `overlayMain` 定义在 `overlay_screen.dart`（哪怕 main.dart 里
/// `import ... show overlayMain`）时，`Dart_GetField` 找不到它，
/// `RunFromLibrary` 的 `InvokeMainEntrypoint` 失败 → **Dart isolate 根本不跑**。
///
/// 而 `flutterView.attachToFlutterEngine(engine)` 照样成功，
/// 于是 `serviceRunning` / `viewAttached` / 引擎已缓存 全部为 true，
/// 但引擎从未栅格化任何一帧：真机读数正是
/// `backend=surface avail=true pixels=0`，且换渲染表面 / 关 Impeller 都
/// **逐字不变** —— 因为根本没有 Dart 内容可画。
///
/// ## 为什么还要 `@pragma('vm:entry-point')`
///
/// 防止 AOT 把它当「没人调用的死函数」tree-shake 掉。
/// 但注意：pragma 只能保住**已进编译图**的函数，它不能把文件拉进编译图，
/// 也不能影响上面那套「按名字查 root library」的解析。
@pragma('vm:entry-point')
void overlayMain() {
  // 设置系统 UI 覆盖样式
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
    systemNavigationBarColor: Colors.transparent,
    systemNavigationBarIconBrightness: Brightness.light,
  ));

  runApp(const OverlayApp());
}

/// 嵌入到本 App 内的「额外 Dart 入口点」保留表。
///
/// ## 为什么需要这个东西（踩过的 P0，勿删）
///
/// `flutter_screen_overlay` 的原生侧是这样启动悬浮窗 UI 的：
///
/// ```java
/// new DartExecutor.DartEntrypoint(flutterLoader().findAppBundlePath(), "overlayMain")
/// ```
///
/// 也就是说，它在**运行时按字符串名字**去 AOT 快照里找 `overlayMain`。
///
/// 而 Dart 的编译器（`dart compile aot`）是按 **import 图**决定编译单元的：
/// 没有任何文件 import 的文件根本不参与编译，`@pragma('vm:entry-point')`
/// 只是「不要因为看起来没人调用而把它当垃圾删掉」的保命符，它**不能**
/// 把一份没进编译图的文件拉进来。
///
/// 历史事故（v0.3.4）：`overlay_screen.dart` 全项目零 import，
/// 于是 `libapp.so` 里连它的字符串常量都不存在（用 `utf-16-le` 反查
/// `[Overlay] Lifecycle state` 命中 0 次）。表现是：APK 构建成功、
/// 单测全过、悬浮窗 Service 也起来了，但窗口里永远是空的 / 白屏。
///
/// 所以这里用两件事同时保证：
/// 1. 文件头部的 `import ... overlay_screen.dart` → 让它进入编译图；
/// 2. 下面的 const 表持有 `overlayMain` 的 tear-off，并在 `main()` 里被读取
///    → 让 AOT 认为它是一个「可能被调用的活函数」，连同
///    `OverlayApp` / `OverlayScreen` 整棵 widget 树一起保留下来。
///
/// 加新入口点（比如 widget/后台 isolate）时也往这个表里加。
const List<void Function()> kEmbeddedEntrypoints = <void Function()>[
  overlayMain,
];

void main() {
  // 确保 Flutter 绑定初始化
  WidgetsFlutterBinding.ensureInitialized();

  // 触碰一次上面那张表，防止它被当作未使用的常量整条 tree-shake 掉。
  //
  // 注意这里**不能用 `assert(...)`**：assert 在 release 构建里会被整体剥离，
  // 那样「引用」就只在 debug 下存在，release APK 依然会丢掉这个入口点 ——
  // 正是本项目这个 P0 的翻版。必须用一条 release 下也会执行的语句。
  // debugPrint 在 release 中仍保留，顺带在 logcat 留一行可核对的痕迹。
  debugPrint(
    '[Entrypoints] embedded dart entrypoints: ${kEmbeddedEntrypoints.length}',
  );
  
  // 设置 QuickSettings 回调（必须在 runApp 之前调用）
  QuickSettings.setup(
    onTileClicked: onTileClicked,
    onTileAdded: onTileAdded,
    onTileRemoved: onTileRemoved,
  );
  
  runApp(const LiveTranslateApp());
}

class LiveTranslateApp extends StatefulWidget {
  const LiveTranslateApp({super.key});
  
  @override
  State<LiveTranslateApp> createState() => _LiveTranslateAppState();
}

class _LiveTranslateAppState extends State<LiveTranslateApp> {
  late final TranslationService _translationService;
  late final QuickSettingsTileService _tileService;
  bool _isInitialized = false;
  String? _initError;

  /// 界面主题（v0.33.0）
  ///
  /// 放在根 State 而不是 Provider 里：主题变化要重建整个 `MaterialApp`，
  /// 用 Provider 只能重建子树，`Theme.of` 的底色换不掉。
  AppThemeMode _themeMode = AppSettingsStore.defaultThemeMode;
  MonetPalette _palette = AppSettingsStore.defaultThemePalette;
  
  @override
  void initState() {
    super.initState();
    _translationService = TranslationService();
    _tileService = QuickSettingsTileService();
    ThemeController.instance.addListener(_onThemeBroadcast);
    _initializeApp();
    _restoreTheme();
  }

  /// 收到设置页的主题广播 → 重建 `MaterialApp`（v0.33.0）
  void _onThemeBroadcast() {
    final v = ThemeController.instance.value;
    if (!mounted) return;
    if (v.mode == _themeMode && v.palette == _palette) return;
    setState(() {
      _themeMode = v.mode;
      _palette = v.palette;
    });
  }

  /// 恢复上次保存的主题设置（v0.33.0）
  Future<void> _restoreTheme() async {
    try {
      await AppSettingsStore.instance.load();
      if (!mounted) return;
      setState(() {
        _themeMode = AppSettingsStore.instance.themeMode;
        _palette = AppSettingsStore.instance.themePalette;
      });
    } catch (e) {
      debugPrint('[LiveTranslateApp] restore theme failed: $e');
    }
  }

  /// 切换主题并落盘（v0.33.0）
  void _onThemeChanged(AppThemeMode mode, MonetPalette palette) {
    setState(() {
      _themeMode = mode;
      _palette = palette;
    });
    // 落盘失败只影响下次启动，不打断本次切换
    AppSettingsStore.instance.saveThemeMode(mode);
    AppSettingsStore.instance.saveThemePalette(palette);
  }
  
  Future<void> _initializeApp() async {
    try {
      // 初始化翻译服务（注册并启动 Mock 引擎）
      await _translationService.initialize();
      
      // 初始化快捷设置磁贴
      await _tileService.initialize(
        translationService: _translationService,
        onStateChanged: () {
          if (mounted) setState(() {});
        },
      );
      
      if (mounted) {
        setState(() {
          _isInitialized = true;
        });
      }
    } catch (e, stack) {
      debugPrint('[LiveTranslateApp] Initialization error: $e\n$stack');
      if (mounted) {
        setState(() {
          _initError = e.toString();
          _isInitialized = true; // 仍然显示 UI，但会显示错误
        });
      }
    }
  }
  
  @override
  void dispose() {
    ThemeController.instance.removeListener(_onThemeBroadcast);
    _translationService.dispose();
    _tileService.dispose();
    super.dispose();
  }
  
  @override
  Widget build(BuildContext context) {
    final darkTheme = buildAppTheme(dark: true, palette: _palette);
    final lightTheme = buildAppTheme(dark: false, palette: _palette);
    final mode = switch (_themeMode) {
      AppThemeMode.system => ThemeMode.system,
      AppThemeMode.light => ThemeMode.light,
      AppThemeMode.dark => ThemeMode.dark,
    };

    // 初始化期间显示加载界面
    if (!_isInitialized) {
      return MaterialApp(
        debugShowCheckedModeBanner: false,
        title: '实时翻译',
        theme: darkTheme,
        home: const _LoadingScreen(),
      );
    }
    
    // 初始化失败显示错误界面
    if (_initError != null) {
      return MaterialApp(
        debugShowCheckedModeBanner: false,
        title: '实时翻译',
        theme: darkTheme,
        home: _ErrorScreen(error: _initError!, onRetry: _initializeApp),
      );
    }
    
    // 正常运行
    return MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: _translationService),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        title: '实时翻译',
        theme: lightTheme,
        darkTheme: darkTheme,
        themeMode: mode,
        home: HomeScreen(
          themeMode: _themeMode,
          palette: _palette,
          onThemeChanged: _onThemeChanged,
        ),
      ),
    );
  }
}

/// 加载界面
class _LoadingScreen extends StatelessWidget {
  const _LoadingScreen();
  
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: Colors.blue.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(24),
              ),
              child: const Icon(
                Icons.translate_rounded,
                color: Colors.blue,
                size: 48,
              ),
            ),
            const SizedBox(height: 24),
            const Text(
              '实时翻译',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurface,
                fontSize: 28,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.5,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '正在初始化引擎...',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
                fontSize: 14,
              ),
            ),
            const SizedBox(height: 32),
            const CircularProgressIndicator(
              valueColor: AlwaysStoppedAnimation<Color>(Colors.blue),
              strokeWidth: 3,
            ),
          ],
        ),
      ),
    );
  }
}

/// 错误界面
class _ErrorScreen extends StatelessWidget {
  final String error;
  final VoidCallback onRetry;
  
  const _ErrorScreen({required this.error, required this.onRetry});
  
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: Colors.redAccent.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(24),
                ),
                child: const Icon(
                  Icons.error_outline_rounded,
                  color: Colors.redAccent,
                  size: 48,
                ),
              ),
              const SizedBox(height: 24),
              const Text(
                '初始化失败',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurface,
                  fontSize: 24,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  error,
                  style: TextStyle(
                    color: Colors.redAccent[200],
                    fontSize: 13,
                    fontFamily: 'monospace',
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
              const SizedBox(height: 24),
              ElevatedButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}