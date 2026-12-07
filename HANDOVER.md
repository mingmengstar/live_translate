# HANDOVER.md — live_translate（实时翻译）
> 唯一交接文档。定位用 grep_code + read_file_part；禁止整篇读 >80KB 文件。

## 1. 时间与版本基线
- 生成时间（系统 date 实测）：2026-12-07 18:50:36 UTC（真实命令输出，非训练数据）。
- 仓库 github.com/mingmengstar/live_translate；HEAD 97d6385（master = origin/master）；默认分支 main，开发线 master。
- 最近提交：97d6385 v0.16.3、0f3e65b v0.16.2、100a050 v0.16.1。
- 版本：Flutter 3.50.1 / Dart 3.14.0 / Gradle 9.5.0 / AGP 9.3.1 / Kotlin 2.4.20。
- 本轮已验证：flutter test 272/272 通过；analyze 0 error / 16 info（全为既有 info）；brace_check 0/0。
- CI：v0.16.2 debug run 47893668045 success（确认 checkout ref=master）；v0.16.3 debug 已触发。

## 2. 进度看板
【已完成】仅中/英/日 3 语种 6 方向；事实源 lib/core/i18n/language_registry.dart。
【已完成】MT 冻结 Hy-MT2 v4 + Hy-MT3，用户定死不再新增。
【已完成】真实引擎 SherpaASR + LlamaMT 0.9.0-dev.12 + Silero/Ten VAD，全 Isolate；三卡按需下载。
【已完成】100ms 节流；FlutterSurfaceView(ctx,true)；歌词态 / 顶部避让 40dp。
【已完成】悬浮窗设置独立页；6 行、上限 620dp、7 按钮、双快照持久化。
【已完成】v0.16.2：删 fontFamily、初始高度上限 620、Column 顶部对齐、设置值相同也 resize、常量单源、设置页 initState load。
【已完成】v0.16.3：_scheduleResize 补 ensureVisualUpdate（修 400ms 轮询兜底不执行）；stopService 早退加 [StopProbe] 日志。
【已完成】守护测试 11 条（test/overlay_render_surface_test.dart），含本轮新增 6 条。
【未完成】v0.16.2/v0.16.3 全部**零真机验证**；判据修好 ≠ 功能可用。
【未完成】仓库未配 4 个 Release Secrets，实际仍走 debug 签名。
【未完成】停止按钮主侧 stopService 堵点根因未定（已有 [StopProbe] 日志，禁猜）。
【不可行】Faster-Whisper 流式（sherpa_onnx 2.0.3 无）；FireRedVAD（bindings 零符号）。

## 3. 目录（核心）
```
lib/main.dart                              # overlayMain 必须在本体
lib/core/i18n/language_registry.dart
lib/core/persistence/sync_snapshot.dart    # 同步 JSON 落盘
lib/core/overlay/{overlay_controller,overlay_protocol,overlay_settings}.dart
lib/core/service/{translation_service,app_settings}.dart  # 前者 >80KB 禁整篇读
lib/ui/{main_screen,overlay_screen,overlay_settings_screen}.dart
packages/flutter_screen_overlay/android/.../OverlayService.java   # ~876 行
android/app/build.gradle.kts               # Release 签名三级回落
.github/workflows/{build_debug.yml,build_and_release.yml}
tools/brace_check.py
```

## 4. 核心架构现状
| 组件 | 现状 |
|---|---|
| Mock | 运行时已移除，仅 test/ 引用；缺模型保持「未加载」不降级 |
| ASR/MT/VAD | 全部真实引擎，隔离在 Isolate |
| 悬浮窗通讯 | 主→overlay 正常；overlay→主 已双参回包 |
| 渲染/尺寸 | FlutterSurfaceView(ctx,true)；TextPainter 算高→resizeOverlay；400ms 轮询兜底（v0.16.3 已补帧调度） |
| 持久化 | 双 JSON 同步快照 + prefs 双写；prepare 失败可重试 |

## 5. 🚨 遗留报错与待修复项
- 🔴 真机验证缺口：v0.16.2 文字裁剪 4 项 + 设置持久化 1 项 + v0.16.3 轮询修复，全部零真机数据。
- 🟠 停止早退：lib/core/service/translation_service.dart:1153 `if (!_isServiceRunning)`；已加 [StopProbe] 日志，根因待真机。
- 🟠 拖动 clamp：OverlayService.java:517-529，静态核对语义正确（CENTER 用 ±span/2，span=0 安全），边界待真机。
- ✅ 轮询副作用：lib/ui/overlay_screen.dart dispose 已 cancel `_resizePollTimer`；v0.16.3 已修 `_scheduleResize` 不调度帧问题。
- 🟢 无已知编译报错；Dart 侧 analyze 已 0 error。

## 6. ⚠️ 钢印级开发约束
### 6.1 云端构建红线
必须且只能在 GitHub Actions 构建；**严禁**本地 `flutter build apk/appbundle`、`gradlew assemble*`（debug 同样禁止）。
本地仅允许：阅读/编辑/dart analyze/flutter test/tools/brace_check.py；不得下载或反编译 APK；真机测试由所有者做。
### 6.2 防崩红线
ASR/MT/VAD 推理必须在 Isolate；悬浮窗必须 100ms 节流（_scheduleDebouncedUpdate 100ms + Overlay 50ms）。
### 6.3 资源释放
切引擎/关服务必须 dispose：EngineManager.disposeAll、AudioCaptureService.dispose、SherpaASREngine._teardown、LlamaMTEngine._teardownQuietly、_overlayCommandSub/_chromeTimer/_resizeRetryTimer/_stopProbeTimer/_resizePollTimer.cancel()。
### 6.4 禁止质疑用户
用户说「测试过了」就是测试过了：禁止质疑、否定、推测、脑补场景；纠错时直接认错改，不辩解。
### 6.5 CI 汇报红线
推 CI 后立刻汇报改动进度，禁止等构建结束、禁 gh run watch / sleep 轮询。
### 6.6 小任务汇报红线
每完成一个小任务先简短汇报，再继续下一步；禁止长时间连续调工具无进度反馈。
### 6.7 硬约束（最易踩）
1. overlayMain 必须在 lib/main.dart 本体；overlay_screen.dart 禁 showOverlay( / closeOverlay(。
2. 弹性高度只能 TextPainter；resizeOverlay 传 dp 禁乘 dpr；失败置 `_appliedWindowHeightDp=null`；节流窗口内必须补发。
3. 判据 `contentActuallyPainted != false`；isOverlayVisible 走 `confirmedAttached ?? isShowing`。
4. MT 单飞、cancel()≥30s、_onMTChunk 单调保护不得删；StreamRevise 必带 previousTranslation。
5. 中间结果必须翻译；字幕写入过 _addSubtitleEntry；语言只改 language_registry.dart。
6. main_screen.dart 的 `DropdownButton<String>` 锁死 3 个；新页面禁加（已有测试守护）。
7. 歌词态默认 `_chromeVisible=false`、5s 收回、保留 shadows、`HitTestBehavior.opaque`。
8. 测量与渲染**禁止各写裸字面量**，必须共用 `_k*` 常量（新增测试守护）。
9. OverlayApp 的 ThemeData **禁止写 fontFamily**：项目未打包字体资源（新增测试守护）。
10. `_scheduleResize` 必须调 `ensureVisualUpdate()`：addPostFrameCallback 不主动调度帧（新增测试守护）。
11. 性能参数先测后改（debug 数字不可用）；埋点与诊断卡不得删；CI 禁 continue-on-error。
12. build_debug.yml 只有 workflow_dispatch，push 不触发；手动触发必须 `--ref main -f ref=master`。
13. Gradle Kotlin DSL 禁写 `java.util.X` / `java.io.X` 全限定名（java 被解析成扩展），必须顶层 import。
14. 坑：改中文 Dart 用脚本文件（勿用含中文 heredoc）；git 用 `GIT_PAGER=cat --no-pager`；禁 am start / 截图打断用户前台。

## 7. 下一步行动计划
1. 等 v0.16.3 debug CI 成功后，真机验三项 —— ①原文首行是否还裁；②改字号后窗口是否跟着变高；③改设置后划掉重进是否保留（日志 `[OverlaySettingsStore] loaded from json snapshot` / `snapshot written after prepare retry`）。
2. 真机点停止无反应时抓 `[StopProbe] stopService early-return` 日志定性（有=主侧收到但状态已 false；无=命令没到主侧）。
3. OverlayService.java:517 clamp 真机边界核对（居中态拖到四角）。
4. 最后：配 4 个 Release Secrets，跑一次 Release 确认签名生效。

## 8. 🔑 密钥（仅字段名，禁输出明文）
- GITHUB_TOKEN（Actions Release/Artifact，自动注入）。
- 待配 Release 签名 4 项：KEYSTORE_BASE64、KEY_ALIAS、STORE_PASSWORD、KEY_PASSWORD。
- 签名读取优先级：环境变量 → android/key.properties → debug；key.properties 与 *.jks 已在 .gitignore。
- gh 已登录 mingmengstar（token 在 /root/.config/gh/hosts.yml，勿打印）；模型走 HuggingFace 直链，集中在 model_catalog.dart。
