# HANDOVER.md — live_translate（实时翻译）

## 1. 真实生成时间与版本基线

**生成时间（系统 `date` 实测，非模型记忆时间）**

- `2026-11-30 16:57:49 UTC (Monday)`
- `2026-12-01 00:57:49 CST (Tuesday)`

**仓库**：`https://github.com/mingmengstar/live_translate.git`

| 项 | 值 |
|---|---|
| 本地 HEAD | `90af72c`（master，**已推送**）= tag `v0.12.0-ci-test-27` |
| 上一版 HEAD | `316c491` = tag `v0.11.0-ci-test-26` |
| 平台版本号 | pubspec `version: 1.0.0+1`（真机安装版 versionCode=2001 / versionName=1.0.0） |
| 工具链（实测） | Flutter 3.50.1 stable / Dart 3.14.0 / DevTools 2.61.0 |
| 上次 CI | Run `46466089425` **success**，27 步全绿（release）；Run `46472612472` **success**，17 步全绿（debug） |
| 上次 Release | `https://github.com/mingmengstar/live_translate/releases/tag/v0.12.0-ci-test-27` |
| Debug 流水线 | `.github/workflows/build_debug.yml`（仅 `workflow_dispatch`，产物走 artifact） |

> **⚠️ 仓库默认分支是 `main`（不是 `master`），且 `main` 落后 `master` 33 个提交。**
> debug 流水线的 workflow 文件放在 `main`（触发要求），但内部显式
> `checkout -B master` 构建最新代码。详见第 8 节「第一步-B」。

**Release 产物（已上传，所有者自取）**

| 文件 | 体积 |
|---|---|
| `app-arm64-v8a-release.apk` | 53,609,429 B |
| `app-armeabi-v7a-release.apk` | 36,160,595 B |
| `app-x86_64-release.apk` | 52,252,688 B |

> 真机 `RMX5200` 的 `primaryCpuAbi=arm64-v8a`，**装 arm64 那个**（v7a / x86_64 没有 llama.cpp 原生库，MT 会加载失败）。

**⚠️ 本轮工作区状态（下一个 Agent 必须先看清再动手）**

```
M  HANDOVER.md                              # 本文档（勿混进业务提交）
 D PROJECT_STATE.md                         # 历史遗留删除（勿混进业务提交）
```

业务改动**已全部提交并推送**（commit `90af72c`，4 文件 / +898 行）：
`translation_perf_stats.dart`（新增）、`translation_service.dart`、`main_screen.dart`、
`test/diagnostics_ui_test.dart`（新增）。

**本地验证基线（本轮实测，可复现）**

```
export GIT_PAGER=cat PAGER=cat
dart analyze lib test    # 9 issues，全 info，0 error / 0 warning
flutter test             # 246/246 All tests passed（原 230 + 新增 16）
```

> 9 条 info 全部是 `package:flutter/material.dart` 弃用提示（Flutter 3.47+ 建议换 `material_ui`），
> 与业务无关，**不要为了消 info 去动 import**。

---

## 2. 当前进度看板

### ✅ 已完成（并已真机验证过能力的）

| 模块 | 状态 |
|---|---|
| 语言体系收敛 | 仅中日英 3 语种 / 6 方向，`language_registry.dart` 唯一事实来源 |
| 翻译模型范围 | 冻结为 Hy-MT2 v4 / Hy-MT3 两个 StreamRevise，**用户要求不再改动** |
| ASR 引擎 | 真实：`SherpaASREngine`，流式 zipformer2，Isolate 推理 |
| MT 引擎 | 真实（仅 arm64）：`LlamaMTEngine` + `llama_cpp_dart 0.9.0-dev.12` |
| VAD 双后端 | Silero + Ten 全链路接线，可切换、可降级、可持久化 |
| 按需下载 | ASR / VAD / MT 三张独立卡片，可自由组合 |
| 悬浮窗背景 | 背景与文字分离、8 色预设、不透明度 0.25~1.0 |
| 悬浮窗权限 UI | 主界面独立权限行 + 一键「去授权」 |
| 上屏节流 | 100ms **真节流**（非防抖） |
| 悬浮窗挂载判据 | v0.11.0 改用 `View.isAttachedToWindow`（判据已正确，但窗口仍不出） |
| 静态基线 | `dart analyze lib test` = 9 info / 0 error / 0 warning |
| 测试基线 | `flutter test` = 246/246 |

### ✅ 本轮（v0.12.0 / ci-test-27）已完成：可观测性补齐 + 已构建

| 新增项 | 文件 | 说明 |
|---|---|---|
| 性能统计类 | `lib/core/service/translation_perf_stats.dart`（新） | ASR 推送频率 / MT 首字延迟 / MT 总耗时 / 排队等待 / 队列积压，输出 `oneLine` 摘要 |
| 性能埋点接线 | `translation_service.dart` | `_onASRResult` / `_enqueueTranslation` / `_drainTranslationQueue` / `_translateCurrentSentence` / `_onMTChunk` / `finally` 六处埋点；每轮推理与停止时打 `[Perf]` logcat |
| 诊断 getter | `translation_service.dart` | `overlayDiagnostics`（读 `OverlayController.lastDiagnostics`）+ `refreshOverlayDiagnostics()` |
| **悬浮窗诊断卡** | `main_screen.dart` | 六项布尔胶囊（权限/服务/View创建/View挂载/WindowManager/引擎缓存）+ 四行布尔表结论 + 可复制原始快照 + 「刷新诊断」按钮 |
| **性能诊断卡** | `main_screen.dart` | 五组实测数字 + 可复制 `oneLine` |
| 守护测试 | `test/diagnostics_ui_test.dart`（新） | 16 条：诊断三态语义、统计口径、UI 卡片必须存在 |

**构建状态（本轮实测）**：CI Run `46466089425` **success**，27 步全绿；
Release `v0.12.0-ci-test-27` 三个 ABI 的 APK 均已上传（arm64 = 53,609,429 B）。
**APK 已落地，等所有者真机取数。**

> **⚠️ 本轮只做到「判据与可观测性」**。用户点名的两个 P0（慢、悬浮窗不出）**功能上没有改善**，
> 因为这轮的目标就是「先把失败变成屏幕上的数字」。**不要把它当功能进展汇报。**

### 🔍 接手者（本轮）新查到的、文档里原本没有的证据

1. **`OverlayService` 带「缓存引擎缺失时自己 createAndRunEngine」的兜底**
   （`OverlayService.java:440-452`）：`onCreate` 里 cache 为 null 时**不会**直接 `stopSelf`，
   而是现建 `FlutterEngineGroup` + `overlayMain` 再塞回 cache。
   → 这意味着「引擎缓存=false」**不等于**必然失败；真正卡死的是
   `onStartCommand` 里 **cache 仍为 null** 那一次（第 155 行附近），以及 `flutterChannel == null`。
   **`MainActivity.diagnoseOverlay()` 目前读不到 `flutterChannel`**，这是一个观测盲区。

2. **`appops` 的 duration 是「窗口真的画上去了」的强证据**
   ```bash
   appops get com.example.live_translate SYSTEM_ALERT_WINDOW
   → Uid mode: SYSTEM_ALERT_WINDOW: allow
     SYSTEM_ALERT_WINDOW: allow; time=+17h34m47s654ms ago; duration=+14s259ms
   ```
   `duration=14.26s` 说明**曾经有一次窗口成功 addView 并存活了 14 秒**。
   这反驳了「从来一次都没起来」的假设 —— 失败是**间歇性**的（时序 / 竞态），
   不是「永远起不来」。**排查方向应从「代码路径错」转向「时序窗口」**。

3. **`ContextCompat.startForegroundService` 的正确用法在本项目里已有先例**
   （`AudioCaptureService.kt:113`），而插件的 `FlutterOverlayWindowPlugin.java:121` 用的是
   `context.startService(intent)`。**这仍是「服务=false」时的首选修法**，且改动面小。

4. **`showOverlay()` 的 `flag` 是 `defaultFlag`（可接收触摸、不可获焦）**，
   且宽度按 `screenWidthDp - 24dp` 计算并 clamp 到 240~720dp，高度固定 180dp
   （`overlay_controller.dart:512-523 / 606-624`）。尺寸换算已乘 `dpr`，此处无 bug。

### ❌ 未完成 / 待修复（按严重度）

| 问题 | 严重度 | 说明 |
|---|---|---|
| **翻译反应太慢，达不到「实时」** | 🔴 最高（用户点名） | 用户原话「根本无法达到所谓的实时」。属核心功能不成立 |
| **悬浮窗始终不出现** | 🔴 最高 | 用户实测「不管怎么测试都无法出现」。证据链指向「服务没起来」 |
| 悬浮窗需拆为独立设置页 | 🟠 高 | 用户明确要求。**已约定本轮不改** |
| 字幕历史未起作用 | 🟠 中 | `startService()` 一进来 `_subtitleBuffer.clear()`，历史全丢，无持久化 |
| 字幕过长遮挡文本 | 🟠 中 | `maxLines: 2` + `kOverlayHeightDp = 180`，长句被截断 |
| Release 签名 | ❌ 未完成 | 仍是 debug 签名（`android/app/build.gradle.kts:34`） |
| Built-in Kotlin 迁移 | ⚠️ 技术债 | `android/gradle.properties` 两处，AGP 10 将移除 |
| Faster-Whisper 流式 | ⚠️ 不可能 | `sherpa_onnx 2.0.3` 无流式 Whisper，仅离线 |
| FireRedVAD | ⚠️ 不存在 | bindings 零符号，可用 VAD 只有 silero / ten |

---

## 3. 项目目录结构（极简）

```
live_translate/
├── HANDOVER.md                                 # 本文档（勿提交）
├── pubspec.yaml                                # llama_cpp_dart 精确锁 0.9.0-dev.12
├── .github/workflows/build_and_release.yml     # 唯一构建入口（含 3 道产物门禁）
├── tools/verify_overlay_aot.py                 # AOT 校验（带对照组，STALE_WARN 机制）
├── lib/
│   ├── main.dart                               # 入口 + kEmbeddedEntrypoints（勿删 import）
│   ├── core/
│   │   ├── i18n/language_registry.dart         # ✦ 语言唯一事实来源（仅 zh/en/ja）
│   │   ├── engine/
│   │   │   ├── engine_manager.dart             # ✦ 引擎单例 / 切换 / 释放
│   │   │   ├── sherpa_asr.dart                 # ASR 宿主侧（含积压记账）
│   │   │   ├── sherpa_asr_worker.dart          # ✦ ASR isolate：端点 rule1/2/3
│   │   │   ├── llama_mt.dart                   # ✦ MT：nCtx 2048 / maxTokens 160 / 贪心
│   │   │   └── mock_asr.dart / mock_mt.dart    # ⛔ 仅 test/ 引用，运行时零注册
│   │   ├── audio/
│   │   │   ├── audio_capture_service.dart      # ✦ 连续 PCM 直喂 ASR + 断流重连
│   │   │   └── vad/{model_vad_backend,vad_types,vad_isolate_worker}.dart
│   │   ├── model/{model_catalog,model_loader,model_storage}.dart
│   │   ├── overlay/
│   │   │   ├── overlay_controller.dart         # ✦ 权限轮询 + 12s 挂载校验 + 诊断缓存
│   │   │   ├── overlay_protocol.dart           # ✦ 双向协议（禁止裸字符串）
│   │   │   └── overlay_settings.dart           # ✦ SubtitleOrder / SubtitleBgColor
│   │   └── service/
│   │       ├── translation_service.dart        # ✦单飞调度 + 100ms 节流 + 健康检查 + 性能埋点
│   │       ├── translation_perf_stats.dart     # 🆕 性能统计（临时诊断设施）
│   │       └── app_settings.dart               # 语言 / 模型 / VAD 后端持久化
│   └── ui/
│       ├── home_screen.dart                    # 首屏 + 悬浮窗异常提示条
│       ├── main_screen.dart                    # ✦ 控制台（含🆕悬浮窗诊断卡 / 性能诊断卡）
│       ├── model_import_screen.dart            # 三张独立下载卡片
│       └── overlay_screen.dart                 # ✦ 悬浮窗渲染器（无状态）
├── android/app/src/main/
│   ├── AndroidManifest.xml                     # OverlayService + specialUse + mediaProjection
│   └── kotlin/com/example/live_translate/
│       ├── MainActivity.kt                     # ✦ 含 diagnoseOverlay（反射读插件私有字段）
│       └── AudioCaptureService.kt              # 读回真实采样率 + 重采样
└── test/                                       # 16 个文件 / 246 条
    └── diagnostics_ui_test.dart                # 🆕 诊断上屏守护（16 条）
```

---

## 4. 核心架构现状

| 组件 | 现状 | 说明 |
|---|---|---|
| **ASR** | ✅ 真实引擎 | `SherpaASREngine`，离线流式 zipformer2，Isolate 推理，仅中日英 |
| **MT** | ✅ 真实引擎 | `LlamaMTEngine`，**仅 arm64 有原生库**（v7a / x86_64 上加载失败，不崩溃） |
| **VAD** | ✅ 真实，双后端 | Silero / Ten 可选；能量 VAD 仅兜底，不在 UI 选项里 |
| **Mock** | ⛔ 运行时已移除 | 类仍在，**只被 test/ 引用**，不注册进运行时；缺模型保持「未加载」，**不降级 Mock** |
| **悬浮窗通信** | ✅ 双向正常 | 单条 `BasicMessageChannel` + `type` 分流；`overlayListener` 已订阅；设置/状态/字幕三向都通 |
| **悬浮窗显示** | 🔴 **仍不出现** | 通信通 ≠ 窗口在。失败路径全在原生侧静默吞掉 |
| **可观测性** | ✅ 本轮已补齐 | 悬浮窗六项布尔 + 五组性能数字**已在屏幕上**，不再只能靠 logcat |

**关键设计（勿破坏）**

- `overlay_screen.dart` 是**无状态渲染器**：重建后先 `requestSync` 向主 App 要状态，**主 App 是权威**。
- 切位置必须**关窗重开**：位置是 `showOverlay()` 的 `alignment`（Android gravity）。
- **`showOverlay()` 返回 success ≠ 窗口已显示**：插件只 `startService(intent)` 就 `result.success(null)`。
- **`OverlayService.isRunning` 和 `flutterView != null` 都不是挂载判据**（前者在 addView 前就置 true，后者在 addView 前就非 null）。
- **两个 StreamRevise 提示词不兼容**：Hy-MT3 用中文标记+中文语言名；Hy-MT2 用英文标记+英文语言名。混用**不报错**，只输出原文/乱码。
- **StreamRevise 必须带 `previousTranslation`**，否则退化成普通翻译模型。
- **`MTChunk.text` 是累计文本，不是增量**。
- **MT 单飞调度**：最新优先、不打断在跑推理；代价是「中间态比 ASR 慢一拍」。
- **Ten VAD 的 `windowSize` 必须是 256**（Silero 512）。给错不报错，只输出全 0 或恒判语音。
- 新增/修改语种**只改** `language_registry.dart`。

### ⚡ 性能现状（与「慢」直接相关）

| 参数 | 当前值 | 位置 |
|---|---|---|
| `nCtx` | **2048** | `llama_mt.dart:40` 附近（`ContextParams.nCtx`） |
| `maxTokens` | **160** | `llama_mt.dart:14 / 47` |
| `nBatch` / `nUbatch` | 128 / 128 | `llama_mt.dart:41-42` |
| `nThreads` | 4 | `llama_mt.dart:43` |
| 采样 | temperature 0 / topK 1 / repeatPenalty 1.0（严格贪心） | `llama_mt.dart:23-28` |
| ASR `rule1` / `rule2` / `rule3` | 1.4s / 1.0s / 30s | `sherpa_asr_worker.dart:182-184` |
| 上屏节流 | 100ms | `translation_service.dart` 的 `_scheduleDebouncedUpdate` |
| 前文上下文 | 3 句 | `translation_service.dart` `maxContextSentences` |

**这些值仍然没有任何一个被实测过。** 本轮把测量手段做完了（性能诊断卡 + `[Perf]` logcat），
**但还没拿到真机数字**。在拿到数字前**禁止调参**（见第 7 节约束 40）。

---

## 5. 🚨 遗留报错与待修复项

> **当前无编译错误**：`dart analyze lib test` = 9 issues 全 info，`flutter test` = 246/246。

### 🔴 P0-A｜翻译反应太慢，达不到实时（用户点名最高优先）

**用户原话**：「他反应的实在是太慢了，根本无法达到所谓的实时」。

- 单飞调度存在（`_enqueueTranslation` / `_drainTranslationQueue`），**不打断在跑推理**；
- 代价被注释承认：「中间态比 ASR 慢一拍」；
- 1.8B Q4_K_M 模型，`nCtx=2048` + `maxTokens=160` + 4 线程。

**本轮已完成的事**：把三项测量手段做进 App——
1. `lib/core/service/translation_perf_stats.dart`（新）负责统计；
2. `translation_service.dart` 六处埋点：ASR 推送、入队/覆盖、排队等待、首 token、总耗时；
3. `main_screen.dart` 的「性能诊断（实测）」卡实时显示，并给出**可复制的 `oneLine` 摘要**；
4. logcat 也会打 `[Perf] run=N firstToken=Xms total=Yms ...` 与停止时的 `[Perf] 汇总 ...`。

**本轮还没做的事**：**一次真机都没跑过**。三组数字目前是空白。

**下一个 Agent 必须先拿到（禁止未测就改参数）**：

| 需要的数据 | 从哪取 |
|---|---|
| 单次 MT 首 token 延迟 / 总耗时 | 主界面「性能诊断（实测）」→ MT 首字延迟 / MT 总耗时 |
| ASR 中间结果推送频率 | 同上 → ASR 推送频率（`N 次 · X 次/秒 · 最近间隔 Yms`） |
| 队列积压深度 | 同上 → 队列积压（`入队 N · 忙时入队 M · 待办覆盖 K`） |

**待验证假设（方向，不是结论）**
- 若单次推理 2~3 秒而 ASR 每几百毫秒推一次 → 单飞队列持续积压，永远慢半拍（看「待办覆盖 K」是否很大）；
- 若是首 token 延迟高 → 瓶颈在 prefill，与 `nCtx` / prompt 长度有关；
- 若是总耗时高 → 瓶颈在 decode，与 `maxTokens` / 线程数有关。

### 🔴 P0-B｜悬浮窗始终不出现（用户实测确认）

**用户原话**：「悬浮窗人就是没有出现，我不知道你上在哪里，我不管怎么测试他都无法出现」。

**⚠️ 必须继承的教训**：v0.11.0 修的是「能否准确判断窗口挂没挂上」，**不是「让窗口真的挂上」**。
判据修对 ≠ 问题解决。**本轮同样只修了「能不能看见失败」，窗口依然没出来。**

**已核实的证据链（指向「服务没起来」）**

```bash
dumpsys activity services com.example.live_translate
→ 查不到任何 ServiceRecord        # OverlayService 根本没起来，或起来后立刻 stopSelf

dumpsys window windows | grep APPLICATION_OVERLAY
→ 完全没有 com.example.live_translate 的窗口

appops get com.example.live_translate SYSTEM_ALERT_WINDOW
→ 现为 allow（权限本身已授予，所以不是 PERMISSION 分支）
```

**已读插件源码（`flutter_screen_overlay-1.0.7`）的 5 条静默失败路径**
（每条都是 `isRunning=false` + `stopSelf`，**且不通知 Dart 侧**）：

1. `checkOverlayPermission()` 不通过 → `result.error("PERMISSION")`，窗口从未创建；
2. `startService()` 抛异常（Android 12+ 后台启动限制）→ `result.error("SERVICE_START")`；
3. `FlutterEngineCache` 取不到 `myCachedEngine` → `isRunning=false` + `stopSelf`；
4. `flutterChannel == null` → `isRunning=false` + `detachOverlayView()` + `stopSelf`；
5. `windowManager.addView()` 抛 `BadTokenException` → `isRunning=false` + `stopSelf`。

**关键源码位置（实测行号，插件路径
`/root/.pub-cache/hosted/pub.flutter-io.cn/flutter_screen_overlay-1.0.7/`）**

```
FlutterOverlayWindowPlugin.java:121  context.startService(intent)   ← 不是 startForegroundService
OverlayService.java:157              isRunning = true               ← addView 之前就置 true
OverlayService.java:167              flutterView = new FlutterView(...)  ← 此处已非 null
OverlayService.java:264              windowManager.addView(flutterView, params)  ← 真正挂载点
OverlayService.java:271              catch → detachOverlayView() → 置 null
OverlayService.java:494              startForeground(...)           ← 失败时 catch 吞掉 + stopSelf
```

**本轮已完成的事**：把 `OverlayController.lastDiagnostics` **搬到主界面**——
「悬浮窗诊断」卡显示六项布尔（权限 / 服务 / View 创建 / View 挂载 / WindowManager / 引擎缓存），
并按四行布尔表直接给出中文结论，同时给一份**可长按复制的原始快照**。
`refreshOverlayDiagnostics()` 还会打一行 `[OverlayDiag] ...` 到 logcat。
（另：`_syncOverlayWithServiceState()` 与 `retryOverlay()` 后都会自动 `refreshDiagnostics()`。）

**本轮还没做的**：**一次真机都没跑过**，所以**不确定**失败落在哪一行。

**下一步必做（按顺序，禁止跳步）**

1. 真机装本轮 APK → 控制台 → 点「开始」→ 看「悬浮窗诊断」卡；
2. 按四行布尔表定位：

| 观测 | 结论 | 方向 |
|---|---|---|
| `权限=false` | 权限没给 | `appops get` 复查（`dumpsys package` 的 `granted=true` 只是 manifest 声明） |
| `服务=false` | 服务没起来 | Android 12+ 后台启动限制 / 改 `startForegroundService` |
| `服务=true` + `View 创建=false` | 死在引擎缓存 | `warmUp()` 是否被进程回收 |
| `View 创建=true` + `View 挂载=false` | addView 失败 | BadToken，抓 addView 异常栈 |

3. 针对性修（**不要再改判据**，判据已经对了）：若落 `服务=false`，
   兜底方案是把插件的 `context.startService(intent)` 换成
   `startForegroundService` + 显式 `startForeground`，或绕开插件自建 `WindowManager` 通道。

### 🟠 P0-C｜悬浮窗需要独立设置页（用户已明确要求）

用户原话：「你现在把悬浮窗单独改出来一个设置，当然不是现在改」。
把位置 / 字号 / 透明度 / 背景色 / 双语顺序从当前内嵌位置拆出为**独立设置入口或页面**。
**本轮未动。** 注意：`ui_regression_test.dart` 把 `DropdownButton<String>` 数量锁死为 3，新增选择器**用 Chip 不用下拉框**。

### 🟠 P0-D｜字幕历史未起作用

`startService()` 里 `_subtitleBuffer.clear()`（`translation_service.dart` 内 `startService` 分支）一进就把历史全清；
纯内存态（上限 50 条），无持久化，App 重启即空。
**修法**：落盘（`SharedPreferences` 或 JSON），`startService` 改为「追加会话分隔」而非 `clear()`，并支持点击历史条目重新翻译。

### 🟠 P0-E｜字幕过长遮挡文本

`overlay_screen.dart` 的 `maxLines: 2` + `ellipsis`，窗口高度固定 `kOverlayHeightDp = 180`
（`overlay_controller.dart:229`）。长句（20~30 秒语音）被截断。
**修法**：`maxLines` 与 `_targetSizeDp()` 的高度**必须同步改**，否则内容溢出会画黄黑条纹。

### ⚠️ 能力边界（不知道会写出跑不起来的代码）

| 需求 | 现实 | 结论 |
|---|---|---|
| Faster-Whisper 流式 | `OnlineModelConfig` 只支持 transducer / paraformer / zipformer2Ctc / nemoCtc / toneCtc；`whisper` 仅在 `OfflineModelConfig` | ❌ 做不到流式 Whisper。替代：离线 Whisper 做「VAD 切段→整段识别」，或换 `zipformer2Ctc` |
| FireRedVAD | bindings 零 `FireRedVad` 符号（只有 `fireRedAsr` / `fireRedAsrCtc`，是 ASR） | ❌ 不存在。可用 VAD 只有 silero / ten |
| 可用流式 ASR | zipformer transducer 四件套（在用）、`zipformer2Ctc`、`paraformer` | ✅ 可扩展 |
| 可用离线 ASR | whisper tiny/base/small、senseVoice、moonshine、fireRedAsr | ✅ 但非流式 |

### 🟢 历史坑位（后来者必读）

1. `flush()` 的 `inputFinished()` 不可逆：`reset()` 不清该标志，必须 free 旧流 + `createStream()` 重建。
2. `rule3MinUtteranceLength` 单位是**秒**，不是 token 数。
3. **假阴性**：只用 `utf-16-le` 搜 AOT 字符串。Dart 对纯 ASCII 串用 Latin-1 单字节存。
4. **假阳性**：用前缀串做判据。overlay 是 `等待语音输入…`（U+2026），`main_screen.dart` 是三个 ASCII 点。
5. **假阳性**：负对照用裸子串。`updateOpacity` 确实存在于 libapp.so，但来自框架。
6. Widget 测试 `tap()` 坐标落在渲染树外只打 warning 就跳过。必须先 `ensureVisible()`。
7. `resolveMtModelPath` 曾取第一个 `.gguf`：目录有多个权重时必然错配。
8. 内录采样率不可信任请求值：必须读回 `record.sampleRate` 并重采样。
9. **`MTChunk.text` 的累计语义是硬契约**：改成增量会让屏幕只显示最后半截，且不报错。
10. **`cancel()` 超时太短会撞并发闸门**：`llama_cpp_dart` worker 只认 `inFlightGenerateId`。
11. **`SherpaASR.stop()` 等太短会丢积压音频**：必须按字节回执等到追平。
12. **`appops get` 才是授权真相**：`dumpsys package ... granted=true` 只是 manifest 声明。
13. **100ms 窗口必须写成节流**：写成防抖时 token 密集就永远不刷新。
14. **AOT 门禁判据必须是纯字面量**：带 `${}` 插值的 tooltip 在 AOT 里被拆成多片段。
15. **`VadModelConfig` 两组 model 不能同时给路径**：原生侧判断顺序未定义。
16. **Ten VAD 的 `windowSize` 是 256**：抄 Silero 的 512 不报错，只会全判错。
17. **`flutterView != null` 不是挂载判据**：`OverlayService.java:167` 就赋值了，第 264 行才 addView。
18. **`OverlayDiagnostics` 的 null 不是 false 也不是 true**：null = 读不到/未知，绝不当已挂载。
19. **本环境 heredoc 不可靠**：`cat > file <<'EOF'` 甚至 `python3 - <<'PYEOF'` 都会把内容里的 `\n`
    当成真实换行，导致 Dart 字符串断开（本轮踩到，`main_screen.dart` 报 3 处 `unterminated_string_literal`）。
    **正确做法**：用 `create_file` 工具写文件，或先 `create_file` 一个 `.py` 脚本再 `python3 xxx.py`。

---

## 6. 🔑 密钥与配置继承（安全脱敏）

> **安全红线：本节仅列字段名。绝对禁止写入、索取或输出任何明文。明文由项目所有者线下保管。**

| 字段名 | 用途 | 状态 |
|---|---|---|
| `GITHUB_TOKEN` | Actions 创建 Release、上传 Artifact | 工作流引用 `${{ secrets.GITHUB_TOKEN }}`，**仓库级自动可用** |
| `KEYSTORE_BASE64` | Release 签名 `keystore.jks` 的 base64 | **需配置** |
| `KEY_ALIAS` | 签名 key 别名 | **需配置** |
| `STORE_PASSWORD` | keystore 密码 | **需配置** |
| `KEY_PASSWORD` | key 密码 | **需配置** |

> ⚠️ 历史事件：2026-11-25 曾有 PAT 在聊天中明文粘贴，**视为已泄露，必须吊销重建**。
> 下一个 Agent：**不得索取、不得输出任何凭据明文**，也不得把密钥写进仓库任何文件。

### 模型分发配置（公开源，无需密钥）

**旧的 GitHub Release `v1.0.0-models` 通道已废弃，不要再用。** 全部走 HuggingFace `resolve/main` 直链。

| 用途 | 源仓库 | 体积 |
|---|---|---|
| MT Hy-MT3 StreamRevise | `febilly/Hy-MT3-1.8B-StreamRevise-GGUF` | 1,133,080,672 B |
| MT Hy-MT2 StreamRevise v4 | `febilly/Hy-MT2-1.8B-StreamRevise-v4-GGUF` | 1,069,288,640 B |
| VAD Silero | GitHub `k2-fsa/sherpa-onnx` → `silero_vad.onnx` | 643,854 B |
| VAD Ten | GitHub `k2-fsa/sherpa-onnx` → `ten-vad.onnx` | 332,211 B |
| ASR 中英双语（2023） | `csukuangfj/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20` | ~197MB |
| ASR 中英+标点（2026-06） | `lorneluo/sherpa-onnx-x-asr-480ms-streaming-zipformer-transducer-zh-en-punct-int8-2026-06-05` | ~165MB |
| ASR 中文 | `csukuangfj/sherpa-onnx-streaming-zipformer-zh-int8-2025-06-30` | ~167MB |
| ASR 英语 | `csukuangfj/sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06` | ~68MB |
| ASR 多语种（含日语） | `csukuangfj/sherpa-onnx-streaming-zipformer-ar_en_id_ja_ru_th_vi_zh-2025-02-10` | ~340MB |

- **日语识别用 `multilingual`**（中英模型认不出假名）。
- 完整地址集中在 `lib/core/model/model_catalog.dart`，**不要在别处重复硬编码**。
- 两个 StreamRevise 模型均为 Q4_K_M，约 1.0~1.13 GiB，**需 ≥2GB 可用内存**。

### 真机模型目录（实测）

`/data/user/0/com.example.live_translate/files/models/` 曾有：
`encoder-multi-int8.onnx` / `decoder-multi.onnx` / `joiner-multi-int8.onnx` /
`tokens-multi.txt` / `silero_vad.onnx` / `hy-mt3-1.8b-stream-revise-q4_k_m.gguf`

### 真机环境（本轮实测）

`RMX5200` / SDK 36 / `primaryCpuAbi=arm64-v8a` / 已装 `com.example.live_translate` 1.0.0 (2001) /
`appops SYSTEM_ALERT_WINDOW = allow`。

---

## 7. ⚠️ 钢印级开发约束（不可违反）

### 7.1 云端构建红线（最高优先）

**必须且只能在 GitHub Actions 构建。**
严禁在本地 / 对话环境执行 `flutter build apk`、`flutter build appbundle`、`gradlew`、
`./gradlew assemble*` 或任何编译打包命令。

本地**只允许**：静态代码阅读、文本编辑、`dart analyze`、`flutter test`（不产 APK）。

- **CI 触发**：`push` tag `v*` 或 `workflow_dispatch`。**推 master 不触发构建。**
- 正确闭环是「CI 构建 + 项目所有者下载 APK 自测」，每轮约 6~10 分钟。
- **助手不得下载、反编译或检查 APK 产物；真机安装与测试由所有者执行，不要问「你有没有手机」。**

### 7.2 防崩红线

- ASR / MT / VAD 推理必须在 **Isolate** 执行，严禁阻塞 UI 线程。
- 悬浮窗更新必须保留 **100ms 节流**：`TranslationService._scheduleDebouncedUpdate`（100ms）
  + `OverlayScreen`（50ms）双重保险，**勿移除**。
  **必须是节流（throttle）不是防抖（debounce）**——写成防抖时 token 密集就永远不刷新。
- 模型下载进度必须走 **200ms 节流**（`_ProgressThrottle`）。

### 7.3 资源释放

切引擎 / 关服务必须 `dispose()` 全部资源 ——
`EngineManager.disposeAll`、`AudioCaptureService.dispose`（含 `VadService.dispose` + 重连计时器）、
`SherpaASREngine._teardown`（先 free stream 再 free recognizer）、
`LlamaMTEngine._teardownQuietly`（先解锁 `_activeDone` → 等 `_inflight` → cancel 流 → session → engine）、
`_overlayCommandSub.cancel()`、`ModelLoader.dispose()`（释放 `HttpClient` 连接池）、
`ModelVadBackend.dispose()`（free VoiceActivityDetector）。

### 7.4 编号约束清单

1. **Android 14 内录顺序**：`startForeground(TYPE_MEDIA_PROJECTION)` 必须在 `getMediaProjection()` **之前**；MediaProjection token **只能消费一次**。
2. **版本锁定**：Gradle 9.5.0 / AGP 9.3.1 / Kotlin 2.4.20 / Flutter ≥ 3.47 / Dart ≥ 3.13，禁止随意升降级。`llama_cpp_dart` 固定 `0.9.0-dev.12`（精确版本，不用 `^`）。`sherpa_onnx` 保持 `^2.0.3`。
3. **Mock 先行**：新增引擎需提供 Mock 以便 CI 无模型可跑通，但 **Mock 不得注册进运行时**。
4. **CI 诊断纪律**：严禁给构建步骤加 `continue-on-error: true`；报错先抓完整日志通读再改，**禁止盲改连推**；每次只推一个焦点改动；涉及原生库/依赖/manifest/AOT 的改动必须加「产物级校验」。
5. **悬浮窗单一所有权**：窗口 create/destroy **只能**由 `overlay_controller.dart` 触发。`overlay_screen.dart` 内绝不允许出现 `showOverlay(` / `closeOverlay(`。
6. **`overlay_screen.dart` 必须始终被 `main.dart` import**，`overlayMain` 的 tear-off 必须在 **release 可执行**语句里引用（**不能放 `assert`**，assert 在 release 被剥离）。
7. **产物校验必须带对照组**，字符串要完整、必要时带标识符边界。对照组不命中应报 INCONCLUSIVE 而不是 FAIL。**判据必须是纯字面量，不得含 `${}` 插值**。
8. **不要提交 `HANDOVER.md` 的历史未提交改动**，也不要把 `PROJECT_STATE.md` 的删除混进业务提交。
9. **语言相关改动只改 `language_registry.dart`**，禁止在其它文件重新硬编码语言代码列表。
10. **Maven 仓库顺序勿回退**：`google()` / `mavenCentral()` 必须保持在阿里云 / 华为云镜像**之前**。
11. **下拉框改动必须成对设置** `itemHeight` + `menuMaxHeight`，菜单项文本必须单行省略。`main_screen.dart` 语言下拉框数量**被测试锁死为 3**，新增选择器请用 Chip。
12. **两个 StreamRevise 模型的提示词必须严格分离**，`promptStyle` 由 `ModelCatalog` 显式指定。
13. **翻译请求必须携带 `previousTranslation`**。
14. **中间结果必须翻译**（`_onASRResult` 不得只在 `isFinal` 时调用 MT）。
15. **Hy 包装只能由 `wrapAsHyChat()` 生成**，禁止在别处手写 `｜`/`▁`。
16. **`previousSource` 绝不能用 `previousTranslation` 顶替**。
17. **MT 权重必须按变体精确解析**：`resolveMtModelPath(expectedFileName: ...)`。
18. **内录采样率必须读回真实值**：`AudioRecord.sampleRate` 才是真相。
19. **`MTChunk.text` 必须是累计文本**。
20. **所有字幕写入必须经过 `_addSubtitleEntry`**：它负责同句合并与去重。
21. **MT 推理必须单飞**：禁止恢复「每次 ASR 变化就 cancel + 立刻重发」。
22. **`cancel()` 的等待上限不得低于 30s**。
23. **ASR 停止前必须等积压消化**：`sherpa_asr.dart` 的 `stop()` 依赖 `_decodedBytes >= _pushedBytes`。
24. **悬浮窗透明度只能作用于背景**：不要再把 `AnimatedOpacity` 套回整棵树。
25. **`SubtitleBgColor` 的前景/背景必须成对定义**：单测断言亮度差 > 0.4。
26. **ASR 端点参数不得回退**：`rule1 ≥ 1.2s`、`rule3 ≥ 25s`。
27. **VAD 后端选择必须走 `ModelVadBackend`**，不要新增对 `SileroVadBackend` 的直接调用。
28. **`VadModelConfig` 的 silero / ten 两组参数不得同时给 model 路径**。
29. **Ten VAD 必须用 `windowSize: 256`**，Silero 用 512。
30. **VAD 降级链必须是「先试另一个模型后端，再退能量 VAD」**。
31. **MT 模型范围已冻结**：仅 Hy-MT2 v4 / Hy-MT3 两个。
32. **`vadReady` 必须是「Silero 或 Ten 任一」**。
33. **`VadService._configToMap()` 与 `vad_isolate_worker.dart` 的 `_parse()` 必须同步增删 key**。
34. **`reloadEngines()` 不得要求三者齐全**：按已装组件逐个加载。
35. **`isOverlayVisible` 不得退回只读 `_isShowing`**：必须走 `confirmedAttached ?? isShowing`。
36. **悬浮窗对账失败不得计入 `_consecutiveHealthFailures`**：会误触发引擎重载。
37. **切勿把 `flutterView != null` 当挂载判据**（addView 前就非 null）。
38. **切勿把 `OverlayDiagnostics` 的 null 当 true**（null = 未知）。
39. **切勿再造第二份交接文档**（`HANDOVER` 只能有一份）。
40. **性能参数改动必须先测后改**：`nCtx` / `maxTokens` / `nThreads` / 端点参数 都是权衡结果，注释里写着理由。**没有实测数据不得调参**，否则会把「慢」换成「丢字」。
41. **（本轮新增）性能埋点不得删除**，直到「慢」被实测定位并修复：`translation_perf_stats.dart` + `translation_service.dart` 里六处 `_perf.*` 调用 + `main_screen.dart` 的「性能诊断（实测）」卡。它是调参的唯一数据源。
42. **（本轮新增）悬浮窗诊断卡不得删除**：`main_screen.dart` 的「悬浮窗诊断」卡是插件 5 条静默失败路径的唯一屏幕可见出口。
43. **（本轮新增）`_buildCard` 的参数名是 `action:`，不是 `trailing:`**（`main_screen.dart` 末尾定义，`home_screen.dart` 另有一套带 `trailing`）。改错会报 `undefined_named_parameter`。

---

## 8. 下一步行动计划

### 第一步：✅ 已完成（v0.12.0 / ci-test-27）

本轮已实测复现基线、提交、打 tag、推送并跑完 CI：

```
dart analyze lib test → 9 issues（全 info，0 error / 0 warning）
flutter test          → 246/246 passed
commit 90af72c        → 4 files changed, 898 insertions(+)
tag v0.12.0-ci-test-27 → 已推送
CI Run 46466089425    → success，27 步全绿
```

**无需重跑第一步。** 若下次要再出包，只把 tag 递增（`v0.13.0-ci-test-28`），
`git add` 时**仍然绝不加** `HANDOVER.md` / `PROJECT_STATE.md`。

**Release（所有者自取）**：
`https://github.com/mingmengstar/live_translate/releases/tag/v0.12.0-ci-test-27`
→ 装 `app-arm64-v8a-release.apk`。

### 第一步-B：✅ debug 流水线已打通（所有者要求「先出 debug 好测」）

**新增文件**：`.github/workflows/build_debug.yml`（与 release 流程完全独立）

| 项 | 值 |
|---|---|
| 触发方式 | 仅 `workflow_dispatch`（不随 push 触发，不会污染日常提交） |
| 输入 | `abi`（all / arm64-v8a）、`ref`（默认 `master`） |
| CI Run | `46538682761` **success**，17 步全绿，**0 warning**（`46472612472` 为首次成功） |
| 产物 | artifact `debug-apk-2`，169,738,998 B（未创建 Release，14 天保留） |
| arm64 debug APK | 125,732,619 B，md5 `2cd20a064539af585b1cc66b08984e65` |
| 已落到手机 | `/sdcard/Download/live_translate-debug-arm64.apk` |

> `actions/checkout` / `actions/upload-artifact` 已升到 **v7**：
> v4 会触发 `Node.js 20 is deprecated` 警告（GitHub 强制在 Node 24 上跑）。
> 那次警告**不影响构建**，但升级后 Run 页面已无任何 annotation。
> **注意：`build_and_release.yml` 仍用 v4，同样会出这条警告（无害），本轮未动它。**

**⚠️ 这一节踩到的坑，后来者必读（否则一定重复浪费一小时）**

1. **仓库默认分支是 `main`，不是 `master`。**
   ```bash
   gh api repos/mingmengstar/live_translate --jq '.default_branch'   # → main
   ```
   `workflow_dispatch` 有条硬规则：**workflow 文件必须存在于默认分支**才能被
   `gh workflow run` / REST `dispatches` 触发。只提交到 `master` 会拿到
   `HTTP 404: Not Found (actions/workflows/build_debug.yml)`。

2. **`main` 落后 `master` 33 个提交，是旧代码。**
   ```
   git rev-list --left-right --count origin/main...origin/master   # → 0  33
   git show origin/main:pubspec.yaml | grep llama_cpp_dart        # → ^0.2.2  ← 旧版
   master 上是精确锁定的 0.9.0-dev.12
   ```
   所以**绝不能**让 debug 构建 checkout 默认分支，否则构建出来的是
   `llama_cpp_dart ^0.2.2` 的老代码，测出来的现象全部无效。

3. **解法（已落地）**：workflow 里显式写 `ref: ${{ github.event.inputs.ref || 'master' }}`，
   默认分支只当「装配入口」，构建源永远是 `master`。
   日志可自证：
   ```
   Job defined at: .../.github/workflows/build_debug.yml@refs/heads/main
   git checkout --progress --force -B master refs/remotes/origin/master
   ```
   → workflow 定义来自 `main`，**实际代码来自 `master`**，这是预期行为。

4. **debug 包必需 llama.cpp 原生库**，否则「慢」其实是「MT 根本没加载」。
   本 workflow 加了只报告不拦的检查，实测 arm64 debug 包内含：
   `libllama.so` / `libggml.so` / `libggml-base.so` / `libggml-cpu.so` / `libmtmd.so`
   → **debug 包能真实翻译**，数字有意义（但仍受 JIT 拖慢，见下）。

5. **debug 为什么不能拿来判断「实时」**：
   debug 走 Dart VM 的 **JIT**，没有 AOT 优化。`[Perf]` 的
   `firstToken` / `total` 在 debug 下会明显高于 release。
   **debug 只用于判断功能是否成立**（窗口出不出、布尔值、有没有译文），
   **性能结论必须回到 release 包上取**。这条已写进 workflow 头部注释与 Run Summary。

**重新触发 debug 构建（任选其一）**

```bash
# 方式 A：gh（网络抖动时会 GraphQL EOF，重试即可）
cd <workspace>/live_translate
gh workflow run build_debug.yml -f abi=all -f ref=master

# 方式 B：直接 REST（更稳，推荐）
WID=$(gh api repos/mingmengstar/live_translate/actions/workflows \
        --jq '.workflows[] | select(.path|test("build_debug")) | .id')
gh api -X POST "repos/mingmengstar/live_translate/actions/workflows/$WID/dispatches" \
   -f ref=main -f 'inputs[abi]=all' -f 'inputs[ref]=master'
```

> 注意 `-f ref=main`：这里的 `ref` 是「用哪个分支的 workflow 定义」，
> 必须是默认分支 `main`；构建源码由 `inputs[ref]=master` 决定。两者不要混。

**下载 debug APK**：Run `46472612472` 页面底部 **Artifacts** → `debug-apk-1`。

**⏳ 现在卡在这里（唯一阻塞项）**：需要所有者真机取两组数，助手无法代做：

1. 装 arm64 APK → 控制台点「开始」→ **把「悬浮窗诊断」卡的六项布尔 + 原始快照贴回来**；
2. 说几句话 → **把「性能诊断（实测）」卡的五行数字（或 `oneLine`）贴回来**。

> **debug 包上只需取第 1 组（悬浮窗诊断）。** 第 2 组（性能）**请用 release 包取**，
> debug 的 JIT 数字不可用于调参。

> 补充取数手段（所有者不方便截图时）：`logcat -s TranslationService:V OverlayController:V OverlayService:V`
> 能直接看到 `[OverlayDiag] ...`、`[Perf] run=...`、`[Perf] 汇总 ...` 三行。
> 另：`appops get com.example.live_translate SYSTEM_ALERT_WINDOW` 里的 `duration` 只要涨，
> 就说明窗口**确实画上去过**（本轮已观测到 `duration=+14s259ms`）。

### 第二步：按诊断结果修悬浮窗（**不要重复 v0.11.0 的错误**）

拿到六项布尔后按第 5 节 P0-B 的四行布尔表定位，然后：

- 落 `服务=false` → 改启动方式：插件 `FlutterOverlayWindowPlugin.java:121` 用的是 `startService`，
  需要 `startForegroundService` + 显式 `startForeground`；
  最省事的做法是在 `MainActivity.kt` 里补一个「预热 + 前台启动」的通道方法，
  **或**绕开插件自建 `WindowManager` 通道（成本高，最后手段）。
- 落 `View 创建=false` → 查 `warmUp()` 是否被执行、`FlutterEngineCache` 是否被回收。
- 落 `View 挂载=false` → 抓 `addView` 的异常栈（BadToken）。
- **不要再改挂载判据** —— 判据（`isAttachedToWindow`）已经对了。

**修改文件预判**：`android/app/src/main/kotlin/com/example/live_translate/MainActivity.kt`
（若需改 startForegroundService）或 `lib/core/overlay/overlay_controller.dart`（若需换启动路径）。

### 第三步：按实测数字决定「慢」怎么修

拿到三组数字后只做一次判断：

| 观测 | 结论 | 动作 |
|---|---|---|
| 「待办覆盖」次数极大（每条待办都被覆盖） | 单飞队列持续积压 | 中间结果走「轻量快译」通道 / 定稿才走完整 StreamRevise |
| 首 token 延迟 ≥ 1.5s | prefill 瓶颈 | 先量 prompt 实际 token 数，再考虑降 `nCtx` |
| 总耗时高但首 token 快 | decode 瓶颈 | 考虑降 `maxTokens`（96 等）/ 提 `nThreads` |
| ASR 推送 < 1 次/秒 | 瓶颈在 ASR 侧 | 查 `rule1/2/3` 与 isolate 调度，别碰 MT 参数 |

**每改一项都要重新测一次并对比**，不要一次改三个参数。

### 第四步：悬浮窗独立设置页（用户已要求）

把位置 / 字号 / 透明度 / 背景色 / 双语顺序抽到独立入口。
注意：新增选择器**用 Chip 不用下拉框**（测试锁死 `DropdownButton<String>` 数量为 3）。

### 第五步：字幕历史持久化 + 长文本自适应（P0-D / P0-E）

- 字幕历史落盘，`startService` 不再 `clear()`；
- `maxLines` 与 `_targetSizeDp()` 高度同步放宽。

### 第六步：补 Release 签名，出正式 v1.0.0

配置 4 个签名 Secrets（字段名见第 6 节）→ 改 `android/app/build.gradle.kts:34` 的 `signingConfig` → 推 tag。
**不要索取密钥明文**，由所有者自行在仓库设置里填。

---

## 9. 验证基线（接手后可复现）

```bash
cd <workspace>/live_translate
export GIT_PAGER=cat PAGER=cat     # 必需，否则 git 命令会卡死终端
dart analyze lib test              # 期望：9 issues 全 info，0 error / 0 warning
flutter test                       # 期望：246/246 passed
```

| 检查项 | 期望值 |
|---|---|
| `dart analyze lib test` | 9 issues（全 info） |
| `flutter test` | 246/246 passed |
| 测试文件数 | 16 个 |

---

## 10. 环境坑（后来者必读）

1. **`git log` / `git diff` 会卡死终端**：所有 git 命令前先 `export GIT_PAGER=cat PAGER=cat`，并加 `| cat`。
2. **`gh run list` / `gh run view` 的 JSON 会被终端打散**：必须 `--json ... > /tmp/x.json` 重定向后再解析，且**必须在仓库目录内执行**。
3. **`gh run list --json` 没有 `headTag` 字段**：tag 触发的运行用 `headBranch` 看。
4. 不要用 `ls -R` / `find /` 全盘扫描，会超时。用精确路径或 `grep -n`。
5. **`flutter` 以 root 运行会打印警告**，无害，忽略。
6. **`logcat | grep` 会把自己的输出也抓进去**：用 `logcat -s <Tag>:V` 或按 PID 过滤。
7. **`appops get <pkg> SYSTEM_ALERT_WINDOW` 才是授权真相**（`allow` 才是真授权）。
8. **验证悬浮窗是否真在屏幕上**：`dumpsys window windows` 里找 `ty=APPLICATION_OVERLAY`。
9. **设备模型目录可直接读**：`/data/user/0/com.example.live_translate/files/models/`。
10. **`edit_file` 对含中文注释的 Dart 片段会反复匹配失败**：改用 `python3` 精确 `str.replace` + `assert count == 1`。
11. **长命令必须显式传 `timeoutMs`**：`super_admin:terminal` 前台默认 15s。
12. **`date` 在 `terminal`（proot）里可能超时**，改用 `super_admin:shell`。
13. **`create_file` 不能覆盖已存在文件**：必须先 `delete_file` 再创建。
14. **`gh run download` 在本环境可能超时**：拉产物不是助手职责，直接给 Release URL。
15. **`sherpa_onnx` 能力边界必须先查 bindings 再写代码**：从 `.dart_tool/package_config.json` 找到包目录，`grep -n '<关键词>' lib/src/sherpa_onnx_bindings.dart`。
16. **插件源码在 pub cache 的 `pub.flutter-io.cn` 镜像下**：`/root/.pub-cache/hosted/pub.flutter-io.cn/flutter_screen_overlay-1.0.7/`（不是 `pub.dev`）。
17. **heredoc 完全不可靠（本轮实测）**：`python3 - <<'PYEOF' ... PYEOF` 会把脚本里的 `\n`
    变成真实换行，写进 Dart 就是 `unterminated_string_literal`。
    **用 `create_file` 工具写文件；要跑 python 就先用 `create_file` 落一个 `.py` 再 `python3 file.py`。**
18. **写入前先备份判断**：本环境 `create_file` 对已存在文件报错，覆盖大文件请先 `delete_file`。

---

> **交接人最后提示**：截至 **2026-11-30 16:57:49 UTC**，代码 HEAD 是 `90af72c`
> （tag `v0.12.0-ci-test-27`，CI Run `46466089425` success，27 步全绿），
> **本轮改动已提交、已推送、已构建，三个 ABI 的 APK 均在 Release 里**。
>
> **用户实测反馈（最高优先级，必须完整继承）**：
> 1. **「反应实在是太慢了，根本无法达到所谓的实时」** —— 功能层面不成立；
> 2. **「悬浮窗就是没有出现，不管怎么测试都无法出现」**；
> 3. **「把悬浮窗单独改出来一个设置」** —— 已约定不改，后续执行。
>
> **必须写进脑子的一条教训**：v0.11.0 只修了「能否准确判断窗口挂没挂上」，**没有让窗口真的挂上**；
> v0.12.0 只修了「能不能看见失败」，**同样没有让窗口真的挂上**。判据修对 ≠ 问题解决，
> 可观测性补齐 ≠ 功能进展。**下一个 Agent 不要把这些当进展。**
>
> **当前唯一阻塞**：等所有者把两组真机数字贴回来（第 8 节第一步末尾）。
> **在拿到数字之前禁止调任何性能参数**（约束 40）。
> 唯一可以**先做**的是：把 `flutterChannel == null` 这个观测盲区补进
> `MainActivity.diagnoseOverlay()`（纯增字段，不动行为），以及按第 5 节 P0-C 拆悬浮窗设置页。
>
> **切勿本地构建；切勿索取或输出密钥明文；
> 切勿把 `HANDOVER.md` / `PROJECT_STATE.md` 混进业务提交；
> 切勿再造第二份交接文档；
> 切勿在未实测的情况下调 `nCtx` / `maxTokens` / `nThreads` / ASR 端点参数；
> 切勿把 `showOverlay()` 的 success 当成「窗口已显示」；
> 切勿把 `OverlayService.isRunning` 或 `flutterView != null` 或 `OverlayDiagnostics` 的 null 当成「窗口已挂载」；
> 切勿在 `language_registry.dart` 之外硬编码语言列表；
> 切勿混用两个 StreamRevise 的提示词模板；
> 切勿手写 `｜`/`▁`（必须用 `wrapAsHyChat`）；
> 切勿把 `MTChunk.text` 改成增量语义；
> 切勿绕过 `_addSubtitleEntry` 直接往缓冲区插字幕；
> 切勿把 100ms 窗口改回防抖；
> 切勿新增第 4 个 `DropdownButton<String>`；
> 切勿删除性能埋点与悬浮窗诊断卡；
> 切勿改动 MT 模型范围（已冻结为 Hy-MT2 v4 / Hy-MT3）。**
