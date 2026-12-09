# HANDOVER.md — live_translate（实时翻译）
> 唯一交接文档。定位用 grep_code + read_file_part；>80KB 文件禁整篇读。

## 1. 时间与版本基线
- 生成时间（系统 date 实测）：2026-12-09 18:47:49 CST / 10:47:49 UTC（真实命令输出）。
- 仓库 github.com/mingmengstar/live_translate；HEAD 6c49c84（master = origin/master）。
- 版本：Flutter 3.50.1 / Dart 3.14.0 / Gradle 9.5.0 / AGP 9.3.1 / Kotlin 2.4.20。
- 本轮工作区**未提交**：sync_snapshot / overlay_settings / app_settings / MainActivity.kt（见 §5）。
- 上一轮已验证：test 277/277、analyze 0 error/16 info、brace_check 0/0（本轮改动**尚未跑 analyze/test**）。

## 2. 进度看板
【已完成】仅中/英/日 3 语种 6 方向；事实源 lib/core/i18n/language_registry.dart。
【已完成】MT 冻结 Hy-MT2 v4 + Hy-MT3，用户定死不再新增。
【已完成】真实引擎 SherpaASR + LlamaMT + Silero/Ten VAD，全 Isolate；三卡按需下载。
【已完成】100ms 节流；FlutterSurfaceView(ctx,true)；歌词态 / 顶部避让 40dp。
【已完成】悬浮窗设置独立页；6 行、上限 620dp、7 按钮；文字裁剪四项已修。
【真机确认】字体/文字裁剪「勉强算过关」（原文首行不再被裁）。
【本轮已完成】v0.16.5-b 持久化重构（5 文件，见 §4/§5），**未构建、未真机验证**。
【未完成】🔴 悬浮窗设置重启回默认：本轮改为时间戳裁决 + 四级目录回落，待真机定性。
【未完成】停止按钮主侧 stopService 堵点根因未定（仅加日志，禁猜）。
【未完成】仓库未配 4 个 Release Secrets，实际仍走 debug 签名。
【不可行】Faster-Whisper 流式（sherpa_onnx 2.0.3 无）；FireRedVAD（bindings 零符号）。

## 3. 目录（核心）
```
lib/main.dart                              # overlayMain 必须在本体
lib/core/i18n/language_registry.dart
lib/core/persistence/sync_snapshot.dart    # 四级目录回落 + 失败预算（本轮重写）
lib/core/overlay/{overlay_controller,overlay_protocol,overlay_settings}.dart
lib/core/service/{translation_service,app_settings}.dart   # 前者 >80KB 禁整篇读
lib/ui/{main_screen,overlay_screen,overlay_settings_screen}.dart
packages/flutter_screen_overlay/android/.../OverlayService.java   # ~876 行
android/app/src/main/kotlin/com/example/live_translate/MainActivity.kt  # +storage 通道
.github/workflows/{build_debug.yml,build_and_release.yml}
tools/brace_check.py
```

## 4. 核心架构现状
| 组件 | 现状 |
|---|---|
| Mock | 运行时已移除，仅 test/ 引用；缺模型保持「未加载」不降级 |
| ASR/MT/VAD | 全部真实引擎，隔离在 Isolate |
| 悬浮窗通讯 | 主→overlay 正常；overlay→主 已双参回包 |
| 渲染/尺寸 | FlutterSurfaceView(ctx,true)；TextPainter 算高→resizeOverlay；400ms 轮询 |
| 持久化 | v0.16.5：prefs 缓存实例 + 9 键批量写 + 快照 fire-and-forget + 时间戳裁决 |

## 5. 🚨 遗留报错与待修复项
- 🔴 悬浮窗设置重启回默认（最高优先级）。v0.16.4 复测仍复现，已证伪「save 顺序」假设。
  已排除：toMap/fromMap 自洽、save/load 顺序、设置页读 store.current、无 resetToDefaults 误调用。
  真机事实：/data/data/com.example.live_translate 下 overlay_settings.json **从未生成**。
  本轮定性方向：`dirUnavailable` → 判定 path_provider 在该机不可用，改走原生/推导目录。
- 本轮新增关键改动（均未验证）：
  1. sync_snapshot.dart:136-213 —— prepare() 加并发去重 + 连续 3 次失败即放弃（kMaxPrepareFailures）。
  2. sync_snapshot.dart:186-270 —— 四级回落：注入→原生 channel→systemTemp.parent/files→path_provider，每级实测可写。
  3. MainActivity.kt:88-115 —— 新增 `live_translate/storage` 通道（appFilesDir / appCacheDir）。
  4. overlay_settings.dart:437-447, 500-533 —— 新增 `_prefs` 缓存与 `_kSavedAt` 时间戳；load() 按「谁更新谁赢」裁决。
  5. overlay_settings.dart:551-659 —— save() 先 prefs（9 键）后快照，快照 unawaited 不阻塞。
  6. app_settings.dart:161-201 —— saveLanguages 同口径改造，快照 unawaited。
- 🟠 停止早退：lib/core/service/translation_service.dart:1153 `if (!_isServiceRunning)`；[StopProbe] 待抓。
- 🟠 拖动 clamp：OverlayService.java:517-529，静态语义正确，边界待真机。
- 🟢 无已知编译报错；本轮改动后 analyze/test **必须重跑**（禁本地 build）。

## 6. ⚠️ 钢印级开发约束
### 6.1 云端构建红线
必须且只能在 GitHub Actions 构建；**严禁**本地 `flutter build apk/appbundle`、`gradlew assemble*`（debug 同样禁止）。
本地仅允许：阅读/编辑/flutter analyze/flutter test/tools/brace_check.py；不得下载或反编译 APK；真机测试由所有者做。
### 6.2 防崩红线
ASR/MT/VAD 推理必须在 Isolate；悬浮窗必须 100ms 防抖（_scheduleDebouncedUpdate 100ms + Overlay 50ms）。
### 6.3 资源释放
切引擎/关服务必须 dispose：EngineManager.disposeAll、AudioCaptureService.dispose、SherpaASREngine._teardown、
LlamaMTEngine._teardownQuietly、_overlayCommandSub/_chromeTimer/_resizeRetryTimer/_stopProbeTimer/_resizePollTimer.cancel()。
### 6.4 禁止质疑用户
用户说「测试过了」就是测试过了：禁止质疑、否定、推测、脑补；纠错直接认错改，不辩解。
### 6.5 CI 汇报红线
推 CI 后立刻汇报改动进度，禁止等构建结束、禁 gh run watch / sleep 轮询。
### 6.6 小任务汇报红线
每完成一个小任务先简短汇报，再继续下一步；禁止长时间连续调工具无进度反馈。
### 6.7 硬约束（最易踩）
1. overlayMain 必须在 lib/main.dart 本体；overlay_screen.dart 禁 showOverlay( / closeOverlay(。
2. 弹性高度只能 TextPainter；resizeOverlay 传 dp 禁乘 dpr；失败置 `_appliedWindowHeightDp=null`；节流内必须补发。
3. 判据 `contentActuallyPainted != false`；isOverlayVisible 走 `confirmedAttached ?? isShowing`。
4. MT 单飞、cancel()≥30s、_onMTChunk 单调保护不得删；StreamRevise 必带 previousTranslation。
5. 中间结果必须翻译；字幕写入过 _addSubtitleEntry；语言只改 language_registry.dart。
6. main_screen.dart 的 `DropdownButton<String>` 锁死 3 个；新页面禁加（已有测试守护）。
7. 歌词态默认 `_chromeVisible=false`、5s 收回、保留 shadows、`HitTestBehavior.opaque`。
8. 测量与渲染**禁止各写裸字面量**，必须共用 `_k*` 常量（测试守护）。
9. OverlayApp 的 ThemeData **禁止写 fontFamily**（项目未打包字体资源，测试守护）。
10. `_scheduleResize` 必须调 `ensureVisualUpdate()`（测试守护）。
11. 性能参数先测后改（debug 数字不可用）；埋点与诊断卡不得删；CI 禁 continue-on-error。
12. build_debug.yml 只有 workflow_dispatch；手动触发必须 `--ref main -f ref=master`（checkout 才拿 master）。
13. Gradle Kotlin DSL 禁写 `java.util.X`/`java.io.X` 全限定名，必须顶层 import。
14. SyncSnapshot.prepare() 的超时必须在 `FLUTTER_TEST` 下跳过，否则 fake_async 留 pending timer 让用例失败。
15. 坑：中文 Dart 用脚本文件改（勿用含中文 heredoc）；git 用 `GIT_PAGER=cat --no-pager`；禁 am start/截图打断前台。
16. 快照目录解析**禁止**只依赖 path_provider；新加目录来源必须先实测可写（探针文件）。

## 7. 下一步行动计划
1. 第一步：跑 `flutter analyze` + `flutter test`（本地允许），确认本轮 5 文件改动无新 error / 无 pending timer。
   重点复核 sync_snapshot.dart 的 `_isFlutterTest` 跳过逻辑，以及 app_settings.dart 的 `unawaited` 是否引入未捕获异常。
2. 第二步：提交（v0.16.5）+ 推 master 触发 build_debug.yml，**推完立即汇报，禁等结果**；真机抓三条日志定性：
   `[SyncSnapshot:*] snapshot dir ready: <path>` / `[OverlaySettingsStore] prefs written (9 keys)` / `snapshot MISSING (<原因码>)`。
3. 第三步：若仍回默认且日志显示 prefs 已写 9 键 → 问题在读取端（load 裁决），检查 `_kSavedAt` 是否被 resetToDefaults 之外的路径清除。
4. 之后：stopService 早退（translation_service.dart:1153）、OverlayService.java:517 clamp、4 个 Release Secrets。

## 8. 🔑 密钥（仅字段名，禁输出明文）
- GITHUB_TOKEN（Actions Release/Artifact，自动注入）。
- 待配 Release 签名 4 项：KEYSTORE_BASE64、KEY_ALIAS、STORE_PASSWORD、KEY_PASSWORD。
- 签名读取优先级：环境变量 → android/key.properties → debug；key.properties 与 *.jks 已在 .gitignore。
- gh 已登录 mingmengstar（token 在 /root/.config/gh/hosts.yml，勿打印）；模型走 HuggingFace 直链，集中在 model_catalog.dart。
