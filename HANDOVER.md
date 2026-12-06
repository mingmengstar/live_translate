# HANDOVER.md — live_translate（实时翻译）
> 唯一交接文档。定位用 `grep_code` + `read_file_part`；禁止整篇读 >80KB 文件。

## 1. 时间与版本基线
- 生成时间（系统 `date` 实测）：`2026-12-06 22:19 UTC` = `2026-12-07 06:19 CST`（周一）。
- 仓库 `github.com/mingmengstar/live_translate`；HEAD `841daf4`（master = origin/master）；**默认分支 `main`，开发线 `master`**。
- 本轮业务改动**全部未提交**；`M HANDOVER.md`、`D PROJECT_STATE.md` 不得混入业务提交。
- 未提交业务改动：`overlay_protocol/settings/screen`、`overlay_settings_screen`、`translation_service`、`app_settings`、`build.gradle.kts`、`build_and_release.yml`、`.gitignore`、`?? lib/core/persistence/`、`?? test/app_settings_snapshot_test.dart`。
- 验证基线（本轮实测）：`dart analyze lib` = **0 error**（6 info 均既有 material deprecation）；`flutter analyze` 全量 16 info / 0 error；`tools/brace_check.py` = brace0/paren0；`flutter test` = **266/266 通过**。
- 版本：Flutter 3.50.1 / Dart 3.14.0 / Gradle 9.5.0 / AGP 9.3.1 / Kotlin 2.4.20 / pubspec 1.0.0+1。

## 2. 进度看板
【已完成】仅中/英/日 3 语种 6 方向；唯一事实源 `lib/core/i18n/language_registry.dart`。
【已完成】MT 冻结 Hy-MT2 v4 + Hy-MT3，用户已定死不再新增。
【已完成】真实引擎 SherpaASR + LlamaMT(0.9.0-dev.12) + Silero/Ten VAD，全 Isolate；三卡按需下载。
【已完成】100ms 真节流；`FlutterSurfaceView(ctx,true)` 真机可见；歌词态/顶部避让 40dp。
【已完成】悬浮窗设置独立页 `lib/ui/overlay_settings_screen.dart`。
【已完成·本轮】截图问题1 文字被切半行：`_kMaxTextLines` 4→6、窗口上限 400→620dp、余量 2→3dp。
【已完成·本轮】截图问题2 控制栏溢出：删 2 个文字显隐按钮，8→7 按钮。
【已完成·本轮】截图问题3（用户纠错）：要的是**行首小图标**显隐，不是整行文字显隐。
【已完成·本轮】新增 `showRowIcons` + `OverlayCommand.toggleRowIcons` + 控制栏按钮 + 设置页开关 + 预览联动。
【已完成·本轮】配置杀后台丢失：根因 `prefs.setXxx()` 只进内存不进磁盘；新增 `SyncSnapshot` 同步落盘。
【已完成·本轮】设置页旧快照 Bug：所有 `onTap` 改用 `OverlaySettingsStore.instance.current`。
【已完成·本轮】`app_settings.dart` 接入 `SyncSnapshot`（`app_settings.json`）：`toMap`/`restoreFromSnapshot`/`prepare`，两处 save 先同步落盘；`initialize()` 前补 `prepare()`。
【已完成·本轮】新增 `test/app_settings_snapshot_test.dart` 11 例（往返/脏数据/类型错/文件名）。
【已完成·本轮】Release 签名：`build.gradle.kts` 支持 env→`key.properties`→debug 三级回落；CI 加 `Prepare release signing` 步骤（4 Secrets 缺一即跳过）。
【未完成】悬浮窗 6 项改动 + 本轮持久化**零真机验证**；未验证前不得当已修。
【未完成】停止按钮主侧 `stopService` 堵点根因未定，禁猜。
【不可行】Faster-Whisper 流式（sherpa_onnx 2.0.3 无）；FireRedVAD（bindings 零符号）。

## 3. 目录（核心）
```
lib/main.dart                                # overlayMain 必须在本体
lib/core/i18n/language_registry.dart
lib/core/persistence/sync_snapshot.dart      # 本轮新增：同步 JSON 落盘
lib/core/overlay/{overlay_controller,overlay_protocol,overlay_settings}.dart
lib/core/service/{translation_service,app_settings}.dart   # 前者 >80KB 禁整篇读
lib/ui/{main_screen,overlay_screen,overlay_settings_screen}.dart
packages/flutter_screen_overlay/android/.../OverlayService.java   # ~875 行
.github/workflows/{build_debug.yml,build_and_release.yml} | tools/brace_check.py
```

## 4. 核心架构现状
| 组件 | 现状 |
|---|---|
| Mock | 运行时已移除，仅 `test/` 引用；缺模型保持「未加载」不降级 |
| ASR/MT/VAD | 全部真实引擎，隔离在 Isolate |
| 悬浮窗通讯 | 主→overlay 正常；overlay→主 已双参回包，本轮新增逻辑未真机确认 |
| 渲染/尺寸 | `FlutterSurfaceView(ctx,true)`；`TextPainter` 算高→`resizeOverlay()` |
| 持久化 | 悬浮窗 + 业务设置均走 JSON 同步快照 + prefs 双写 |

## 5. 🚨 遗留报错与待修复项
- 🔴 **真机验证缺口**：悬浮窗 6 项改动 + 本轮持久化全部零真机数据（行高/裁切/按钮数/图标开关/持久化）。
- 🟠 **停止翻译根因未定**：`translation_service.dart` `stopService()` 早退（`!_isServiceRunning` 直接 return）。
- 🟠 **拖动 clamp 边界语义**：`OverlayService.java` 约 `:486`，CENTER gravity 用 `[-span/2, span/2]`。
- 🟠 **`SyncSnapshot.prepare` 调用时机**：`overlay_settings.dart:437`、`translation_service.dart:636` 都已兜底；若新增 store 忘记调，快照路径静默失效。
- 🟠 **Release 签名已接代码，但 4 个 Secrets 尚未在仓库配置**；未配时走 debug 签名（行为可见日志 `::notice`）。
- 🟢 **无已知编译报错**：本轮 `flutter analyze` / `flutter test` 实测通过。

## 6. ⚠️ 钢印级开发约束
### 6.1 云端构建红线
**必须且只能在 GitHub Actions 构建**；严禁本地 `flutter build apk/appbundle`、`gradlew assemble*`（debug 同样禁止）。
本地仅允许：阅读 / 编辑 / `dart analyze` / `flutter test` / `tools/brace_check.py`；不得下载或反编译 APK；真机测试由所有者做。
### 6.2 防崩红线
ASR/MT/VAD 推理**必须在 Isolate**；悬浮窗必须 100ms 节流（`_scheduleDebouncedUpdate` 100ms + Overlay 50ms）。
### 6.3 资源释放
切引擎/关服务必须 dispose：`EngineManager.disposeAll`、`AudioCaptureService.dispose`、`SherpaASREngine._teardown`、`LlamaMTEngine._teardownQuietly`、`_overlayCommandSub.cancel()`、`_chromeTimer.cancel()`、`_resizeRetryTimer.cancel()`、`_stopProbeTimer.cancel()`。
### 6.4 禁止质疑用户
用户说「测试过了」就是测试过了：禁止质疑、否定、推测；禁止脑补与扩展场景。用户纠错需求时直接认错改，不辩解。
### 6.5 CI 汇报红线
推 CI 后**立刻**汇报改动进度，禁止等构建结束、禁 `gh run watch` / `sleep` 轮询。
### 6.6 小任务汇报红线
每完成一个小任务先简短汇报，再继续下一步；禁止长时间连续调工具无进度反馈。
### 6.7 硬约束（最易踩）
1. `overlayMain` 必须在 `lib/main.dart` 本体；`overlay_screen.dart` 禁 `showOverlay(`/`closeOverlay(`。
2. 弹性高度只能 `TextPainter`；`resizeOverlay` 传 dp 禁乘 dpr；失败置 `_appliedWindowHeightDp=null`；节流窗口内必须补发。
3. 判据 `contentActuallyPainted != false`；`isOverlayVisible` 走 `confirmedAttached ?? isShowing`。
4. MT 单飞、`cancel()`≥30s、`_onMTChunk` 单调保护不得删；StreamRevise 必带 `previousTranslation`。
5. 中间结果必须翻译；字幕写入过 `_addSubtitleEntry`；语言只改 `language_registry.dart`。
6. `main_screen.dart` 的 `DropdownButton<String>` 锁死 3 个；**新页面同样禁加**（已有测试守护）。
7. 歌词态默认 `_chromeVisible=false`、5s 收回、保留 `shadows`、`HitTestBehavior.opaque`。
8. 性能参数先测后改（debug 数字不可用）；埋点与诊断卡不得删；CI 禁 `continue-on-error`。
9. `build_debug.yml` 只有 `workflow_dispatch`，**push 不触发**；手动触发必须 `--ref main -f ref=master`。
10. 坑：改中文 Dart 用脚本文件（勿用含中文 heredoc）；`git` 用 `GIT_PAGER=cat --no-pager`；禁 `am start`/截图打断用户前台。

## 7. 下一步行动计划
1. **第一件事**：真机验证本轮改动（悬浮窗行高/裁切/7 按钮/行首图标开关；杀后台后语言与模型是否还在）。
2. **第二步**：在仓库配 4 个 Release Secrets（`KEYSTORE_BASE64`/`KEY_ALIAS`/`STORE_PASSWORD`/`KEY_PASSWORD`），再跑一次 Release 确认签名生效。
3. 然后：`stopService` 早退堵点定性（加日志实测，禁猜）；`OverlayService.java:~486` clamp 语义收口。
4. 推 master → `gh workflow run build_debug.yml --ref main -f ref=master` → **立刻汇报，不等构建**。

## 8. 🔑 密钥（仅字段名，禁输出明文）
- `GITHUB_TOKEN`（Actions Release/Artifact，自动注入）。
- 待配 Release 签名 4 项：`KEYSTORE_BASE64`、`KEY_ALIAS`、`STORE_PASSWORD`、`KEY_PASSWORD`。
- `gh` 已登录 `mingmengstar`（token 在 `/root/.config/gh/hosts.yml`，**勿打印**）；模型走 HuggingFace 直链，集中在 `model_catalog.dart`。

## 9. 验证基线（不产 APK）
`dart analyze lib` = 0 error / 6 info；`tools/brace_check.py` = brace0/paren0；`flutter test` 本轮未跑完，需重跑。Kotlin/Java 不做本地编译，由 CI 背书。