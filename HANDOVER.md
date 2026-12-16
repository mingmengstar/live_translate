# HANDOVER.md — live_translate（实时翻译）

## 1. 生成时间与版本基线
- 生成时间（系统 `date -u` 实测）：2026-12-16 01:44:32 UTC
- 仓库：github.com/mingmengstar/live_translate
- master/main 最新提交：`4315289`（build_debug: force native assets hook + hard gate native libs）
- CI：build_debug.yml **#44 success**（head_sha=4315289，arm64，硬校验通过 7 个 .so）；build_and_release.yml #42 success（仅 Create Release 缺签名密钥，编译与 native libs 校验全过）
- 关键：Hexagon NPU AAR（`native/llama-cpp-dart-hexagon.aar`，33.7 MB）已接入，`pubspec.yaml` hook 生效，`llama_mt.dart` 已配置 `nCtx=768`、`gpuLayers=99`、`maxTokens=160`

## 2. 进度看板

### 【已完成】
- 三语种 6 向（中/英/日）；翻译模型冻结 Hy-MT2 v4 + Hy-MT3 StreamRevise
- 真实 Sherpa ASR、Llama MT、Silero/Ten VAD；推理在 Isolate；ASR/VAD/MT 可独立下载组合
- 悬浮窗主↔overlay 双向通讯、独立设置页、窗口诊断卡、设置保存诊断卡
- 模型权重与 Prompt 模板不匹配直接拒载（v0.17.6）
- v0.18.1 修卡片溢出/重叠（Flexible split + isFinal 句归属）
- v0.18.2 修主界面预览叠字，含回归测试 `test/main_live_preview_test.dart`
- v0.18.3 删未用 `_lastPushedSource` 字段（analyze 通过，285 单测全过）
- Hexagon NPU 变更已合并到 master/main，CI 验证编译通过、native libs 存在（libllama.so / libmtmd.so / libggml*.so / libggml-hexagon.so / libggml-opencl.so 均在 arm64 APK 内）
- build_debug.yml 新增 `--dart-define=FLUTTER_BUILD_CODE_ASSETS=true` 强制 native assets hook，步骤 15 硬校验 7 个 .so（缺库直接 fail）

### 【未完成】
- 🔴 翻译首字延迟未达标（目标 ≤100ms；CPU 实测 5–6s，Hexagon 预期 1–2s，**无真机 `[Perf] firstToken` 数据**）
- 🔴 悬浮窗卡片式字幕真机表现待验证（重叠/同步/扩高/首字撑开）
- 🟡 stopService 早退（`translation_service.dart:1240-1252`，`_isServiceRunning == false` 直接 return）
- 🟡 OverlayService 拖动 clamp 回弹（`packages/flutter_screen_overlay/android/.../OverlayService.java:520-566`）
- 🟡 `overlay_settings.json` 从未生成（真机文件不存在，`save()` 中 `_ensurePrefs()` 挡住同步快照写）

## 3. 极简目录（仅核心业务文件）
```
lib/main.dart                             主入口 + overlayMain（必须留在 root library）
lib/ui/overlay_screen.dart                悬浮窗渲染器（卡片式）
lib/ui/overlay_settings_screen.dart       悬浮窗独立设置页
lib/ui/main_screen.dart                   主界面（v0.18.2 改动点：实时预览）
lib/core/overlay/overlay_controller.dart  窗口生命周期 + resize + 诊断
lib/core/overlay/overlay_protocol.dart    主↔overlay 消息协议（唯一事实来源）
lib/core/overlay/overlay_settings.dart    设置模型 + 持久化
lib/core/service/translation_service.dart 翻译流水线 + 字幕推送
lib/core/engine/llama_mt.dart             Llama MT 推理（Isolate + NPU）
test/main_live_preview_test.dart          主界面叠字回归守护
test/overlay_render_surface_test.dart     悬浮窗渲染根因守护
.github/workflows/build_debug.yml         CI 构建（唯一允许的构建方式）
.github/workflows/build_and_release.yml   Release 构建（含硬门禁）
native/llama-cpp-dart-hexagon.aar         Hexagon NPU AAR（33.7 MB）
```

## 4. 核心架构现状
- 引擎：**真实引擎**（SherpaASR / LlamaMT / Silero-Ten VAD），缺模型直接报错，**无 Mock 降级**
- 推理线程：全部在 Isolate，主线程只做 UI
- 悬浮窗通讯：主→overlay（settings/state/subtitle）、overlay→主（command）双向通道此前真机验证正常
- 渲染：overlay 是独立 FlutterEngine，窗口尺寸由主侧 `OverlayController` 独占管理
- 数据流：`translation_service._sendToOverlay()` 推 `{type, sourceText, translatedText, isFinal, timestamp}`；**协议无句子序号字段**，句子归属只能靠 `isFinal` 语义位
- 推送节奏：原文链即时推、译文流式 0ms 推、定稿即时推（见 `_scheduleDebouncedUpdate`）

## 5. 🚨 遗留报错与待修复项

### 🔴 翻译首字延迟（完全未达标）
- 现状：CPU 实测 5–6 秒；Hexagon 预期 1–2s，**无任何真机 `[Perf] firstToken` 数据**
- 待办：真机装 #44 debug-apk 或 #42 release-apk，跑一次翻译，抓 logcat：`[Perf] firstToken`、`[OverlayResize] immediate`、`[OverlayResize] throttle defer`
- 若 Hexagon 后仍 >500ms：再降 `nCtx` 到 512 或拆 quickPass prompt；**严禁无数据盲调**

### 🔴 悬浮窗卡片式字幕真机表现待验证
- 需确认：首字撑开、双语上下顺序可切、透明度可调、无重叠/溢出

### 🟡 stopService 早退
- 位置：`lib/core/service/translation_service.dart:1240-1252`
- 描述：`_isServiceRunning == false` 时直接 return，只打 `[StopProbe]` 日志；状态不一致时用户点停止无反应
- 待办：先看 `[StopProbe]` 真机日志命中哪条分支，再改行为

### 🟡 OverlayService 拖动 clamp
- 位置：`packages/flutter_screen_overlay/android/src/main/java/flutter/overlay/flutter_overlay_window/OverlayService.java:520-566`
- 描述：`clampToScreen()` 的 x/y 边界可能与 resize 后新高度不同步，拖到边缘回弹

### 🟡 overlay_settings.json 从未生成
- 根因线索：`save()` 中 `await _ensurePrefs()` 挡住同步快照写；`load()` 排在模型加载后、300ms 超时被跳过
- 状态：`overlay_settings_test.dart` 已覆盖「save() 返回时快照必须已落盘」，但真机文件仍不存在，需查路径权限

## 6. ⚠️ 钢印级开发约束

### 云端构建红线（最高优先级）
- **严禁**执行 `flutter build apk` / `flutter build appbundle` / `gradlew assemble*` 等任何本地打包命令
- 编译、打包、Release **必须**由 GitHub Actions 完成（`.github/workflows/build_debug.yml` / `build_and_release.yml`）
- 本地仅允许 `flutter analyze` 与 `flutter test`
- 下一个 Agent：如果你打算在本地跑 build，立刻停手

### 资源释放
- 切引擎 / 关服务必须 `dispose()`：EngineManager、AudioCaptureService、Sherpa、Llama
- 必须取消 `_overlayCommandSub` 与全部定时器（`_chromeTimer`/`_resizeRetryTimer`/`_stopProbeTimer`/`_debounceTimer`/`_mtDebounceTimer`）

### 禁止质疑用户
- 用户说测试过就是测试过；不脑补、不辩解、不否定用户结论
- 单测/analyze 通过 ≠ 功能真机可用；用户确认前不得说「已修复」

### CI 汇报红线
- 推送并触发 CI 后**立刻**汇报修改进度，不等待构建完成、不下载/反编译构建产物

### 小任务汇报红线
- 每完成一个小任务先简短汇报，再继续下一步；禁止长时间连续调用工具无进度反馈

### 文件重写规则
- 重写已存在文件：先 `delete_file` 再 `create_file`，**禁止** `apply_file` 整文件覆盖

### 产品范围（不可动）
- 仅中/英/日 3 语种 6 方向；翻译模型只保留 Hy-MT2 v4 + Hy-MT3 StreamRevise，已定死
- ASR（Faster-Whisper 流式等）/ VAD（TEN VAD、FireRedVAD 等）必须保持可插拔、可独立下载

### 验收口径
- 实时翻译 = 边识别边部分翻译，整句结束后再出完整译文
- 首字响应：识别出第一个字就必须把那行撑开，不能等字符堆到中间才展开
- 悬浮窗支持双语显示、上下顺序可设置切换、黑色区块可调透明度

### 真机测试纪律
- 用户在真机测试期间（前台看视频等）只做后台操作，不得拉 App 到前台、不得截图/点击打断

## 7. 密钥字段名（无明文）
- CI 触发 PAT 字段名：`GITHUB_PAT`
- 存放位置：`.github/ci_secrets.local`（已 gitignore，绝不入库）
- 用途：`workflow_dispatch` 触发 `build_debug.yml` / `build_and_release.yml`（inputs: `abi=arm64-v8a`, `ref=main`, `version=...`）
- 明文由用户线下保管，本文档不含任何密钥明文

## 8. 下一步行动计划

### 第一件事：真机抓首字延迟数据
- 装 #44 debug-apk 或 #42 release-apk（含 Hexagon NPU + native libs）
- 跑一次翻译，抓 logcat：`[Perf] firstToken`、`[OverlayResize] immediate`、`[OverlayResize] throttle defer`
- 记录数值，决定是否降 `nCtx` / 拆 quickPass

### 第二步：黄项收尾
- `stopService` 早退 → 先读 `[StopProbe]` 日志再改
- `overlay_settings.json` 未生成 → 查真机文件路径与权限
- OverlayService 拖动 clamp → 读真机触摸坐标与 resize 高度同步时机