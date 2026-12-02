# HANDOVER.md — live_translate（实时翻译）

> 本文件是**唯一**交接文档。不要再造第二份（历史 `PROJECT_STATE.md` 已废弃并删除）。
> **`PROJECT_STATE.md` 的删除是本轮遗留的未提交改动（`D PROJECT_STATE.md`），不要混进业务提交，也不要恢复它。**

---

## 1. 项目生成时间（系统 `date` 实测，非模型记忆时间）

```
2026-12-03 02:41:19 CST (Thursday)
```

**仓库**：`https://github.com/mingmengstar/live_translate.git`

| 项 | 值 |
|---|---|
| 本地 HEAD | `c91b285`（master，已推送） |
| 上一版 tag | `v0.12.0-ci-test-27`（`90af72c`，release CI success） |
| 平台版本 | pubspec `1.0.0+1`；真机 versionCode=2001 / versionName=1.0.0 |
| 工具链 | Flutter 3.50.1 / Dart 3.14.0 / Gradle 9.5.0 / AGP 9.3.1 / Kotlin 2.4.20 |
| 最近 debug CI | Run `46941265898` **success（20 步全绿）**，产物 `debug-apk-6` 83.5MB，日志第 119 行已核实 checkout 到 `c91b285` |
| 上一轮 debug CI | Run `46785836980` success（Impeller 实验，已证伪并回滚） |

---

## 2. 当前进度看板

### ✅ 已完成（能力已真机验证）

| 模块 | 状态 |
|---|---|
| 语言体系 | 仅中/英/日 3 语种 6 方向，`language_registry.dart` 唯一事实来源 |
| 翻译模型 | 冻结为 Hy-MT2 v4 / Hy-MT3 两个 StreamRevise，**用户要求不再改动** |
| ASR | 真实引擎 `SherpaASREngine`，流式 zipformer2，Isolate 推理 |
| MT | 真实引擎 `LlamaMTEngine` + `llama_cpp_dart 0.9.0-dev.12`（仅 arm64 有原生库） |
| VAD | Silero + Ten 双后端，可切换/降级/持久化 |
| 按需下载 | ASR / VAD / MT 三张独立卡片，可自由组合 |
| 上屏节流 | 100ms **真节流**（非防抖） |
| 悬浮窗**通信** | ✅ 三向全通（settings / state / subtitle），overlay 的 `requestSync` 能拿到主 App 设置 |
| 可观测性 | 诊断卡六项布尔 + 几何实测 + **渲染像素探针** + 性能卡五组数字，全部上屏 |
| 诊断假阳性修复 | ✅ `viewAttached=true` 不再报「已确证」；`几何合法` 也不再报「已确证」 |
| **渲染表面** | ✅ **本轮更换（v0.12.5）**：插件 fork 后改用 `FlutterSurfaceView(ctx, true)`，替代 `FlutterTextureView` |
| **像素判据升级** | ✅ **本轮**：SurfaceView 不可采样 → 改读 `FlutterJNI.getBitmap()`（引擎栅格化结果），判据更强 |
| 插件双重 dp 换算 | ✅ 已修复：两处 `showOverlay` 显式传 `startPosition(0,0)` |
| Debug 流水线 | ✅ 已打通（见第 8 节，含三个必踩的坑） |

### ❌ 未完成 / 待修复

| 问题 | 严重度 | 状态 |
|---|---|---|
| **悬浮窗屏幕上仍看不见** | 🔴 最高 | **本轮已换渲染表面，等待真机读数确认**（见 P0-A）。上一轮 Impeller 实验**已证伪并回滚** |
| **翻译太慢，达不到「实时」** | 🔴 最高 | 用户反馈本轮 debug 包「确实快了」；但 **debug 数字仍不可用于调参**，需 release 包取数 |
| 悬浮窗独立设置页 | 🟠 高 | 用户明确要求，未动 |
| 字幕历史未持久化 | 🟠 中 | `startService()` 里 `_subtitleBuffer.clear()`，历史全丢 |
| 字幕过长被截断 | 🟠 中 | `maxLines:2` + `kOverlayHeightDp=180`，需同步放宽 |
| Release 签名 | ❌ 未完成 | 仍是 debug 签名 |
| Built-in Kotlin 迁移 | ⚠️ 技术债 | AGP 10 将移除 |
| Faster-Whisper 流式 | ⚠️ 做不到 | `sherpa_onnx 2.0.3` 无流式 Whisper |
| FireRedVAD | ⚠️ 不存在 | bindings 零符号 |

---

## 3. 项目目录结构（极简，只列核心业务文件）

```
live_translate/
├── HANDOVER.md                          # 本文档（勿混进业务提交）
├── pubspec.yaml                         # llama_cpp_dart 精确锁 0.9.0-dev.12（不用 ^）
│                                        # flutter_screen_overlay 指向本地 fork（见下）
├── packages/
│   └── flutter_screen_overlay/          # ✦v0.12.5 fork：TextureView → SurfaceView
│       └── android/.../OverlayService.java   # 唯一改动点（渲染表面）
├── tools/
│   └── brace_check.py                   # Kotlin/Java 括号配平自检（禁本地编译的替代）
├── .github/workflows/
│   ├── build_and_release.yml            # release 唯一入口（tag v* 触发 + 产物门禁）
│   └── build_debug.yml                  # debug 专用（workflow_dispatch，只在 main 分支生效）
├── lib/
│   ├── main.dart                        # 入口 + kEmbeddedEntrypoints（勿删 overlay_screen import）
│   ├── core/
│   │   ├── i18n/language_registry.dart          # 语言唯一事实来源
│   │   ├── engine/
│   │   │   ├── engine_manager.dart              # 引擎单例 / 切换 / 释放
│   │   │   ├── sherpa_asr.dart                  # ASR 宿主侧
│   │   │   ├── sherpa_asr_worker.dart           # ASR isolate（端点 rule1/2/3）
│   │   │   ├── llama_mt.dart                    # MT（nCtx 2048 / maxTokens 160 / 贪心）
│   │   │   └── mock_asr.dart / mock_mt.dart     # 仅 test 引用，运行时零注册
│   │   ├── audio/
│   │   │   ├── audio_capture_service.dart       # 连续 PCM 直喂 ASR + 断流重连
│   │   │   └── vad/{model_vad_backend,vad_types,vad_isolate_worker}.dart
│   │   ├── overlay/
│   │   │   ├── overlay_controller.dart          # ✦窗口唯一所有者 + 诊断/几何/像素判据
│   │   │   ├── overlay_protocol.dart            # 双向协议（禁止裸字符串）
│   │   │   └── overlay_settings.dart            # SubtitleOrder / BgColor / Position
│   │   ├── model/model_catalog.dart             # 模型下载直链唯一出处
│   │   └── service/
│   │       ├── translation_service.dart         # 单飞调度 + 100ms 节流 + 性能埋点
│   │       ├── translation_perf_stats.dart      # 性能统计
│   │       └── app_settings.dart                # 语言/模型/VAD 持久化
│   └── ui/
│       ├── home_screen.dart                     # 首屏
│       ├── main_screen.dart                     # ✦控制台（诊断卡 + 几何 + 渲染像素 + 性能卡）
│       ├── model_import_screen.dart             # 三张独立下载卡片
│       └── overlay_screen.dart                  # ✦悬浮窗渲染器（无状态，禁止 show/close）
├── android/app/src/main/
│   ├── AndroidManifest.xml                      # OverlayService + specialUse + mediaProjection
│   └── kotlin/com/example/live_translate/
│       ├── MainActivity.kt                      # ✦diagnoseOverlay（几何 + surface/texture 双探针）
│       └── AudioCaptureService.kt               # 读回真实采样率 + 重采样
└── test/                                        # 17 文件 / 251 条
```

---

## 4. 核心架构现状

| 组件 | 现状 |
|---|---|
| **Mock** | ⛔ 运行时已彻底移除。类仍在，**只被 `test/` 引用**；缺模型保持「未加载」，**不降级 Mock** |
| **ASR / MT / VAD** | ✅ 全部真实引擎，Isolate 推理 |
| **悬浮窗通信** | ✅ 正常（`BasicMessageChannel` + `type` 分流，`overlayListener` 已订阅） |
| **悬浮窗可见性** | 🔴 **未解决**，但根因已收敛到「Flutter 未向 TextureView 提交像素」（见 P0-A） |
| **渲染后端** | 插件 `OverlayService.java:167` 用 `new FlutterView(ctx, new FlutterTextureView(ctx))`，实测 `renderBackend=texture`、`avail=true` |

### 关键设计（勿破坏）

- `overlay_screen.dart` 是**无状态渲染器**：重建后先 `requestSync` 向主 App 要状态，**主 App 是权威**。
- 切位置必须**关窗重开**（位置是 `showOverlay()` 的 `alignment`/Android gravity）。
- **`showOverlay()` 返回 success ≠ 窗口已显示**（插件只 `startService(intent)` 就返回）。
- **`OverlayService.isRunning`、`flutterView != null`、`viewAttached=true`、`几何合法` 全都不是「看得见」的判据。**
- **唯一可用的可见性判据是 `contentActuallyPainted`**（TextureView 非透明像素数 > 0）。
- **两个 StreamRevise 提示词不兼容**：Hy-MT3 用中文标记，Hy-MT2 用英文标记。混用不报错，只输出原文/乱码。
- **StreamRevise 必须带 `previousTranslation`**，否则退化成普通翻译。
- **`MTChunk.text` 是累计文本，不是增量**。
- **MT 单飞调度**：最新优先、不打断在跑推理；代价是「中间态比 ASR 慢一拍」。
- **Ten VAD 的 `windowSize` 必须是 256**（Silero 512）。给错不报错，只会全判错。

---

## 5. 🚨 遗留报错与待修复项

> **当前无编译错误**：`flutter analyze lib test` = 9 issues 全 info（0 error / 0 warning）；`flutter test` = 246/246 passed。

### 🔴 P0-A｜悬浮窗「已挂载但看不见」（最高优先）— **已定位到渲染表面，待真机确认**

> **⚠️ 先读这段，否则会重复走弯路**
>
> 上一轮（`a0334d3`）的判断是「Impeller 是根因，关掉回退 Skia」。
> **这个实验已经被真机证伪**，本版已回滚（manifest 里已无 `EnableImpeller`）。

**实验一：关 Impeller（❌ 已证伪，已回滚）**

改 `AndroidManifest.xml` 加 `EnableImpeller=false`，真机读数：

```
改之前: backend=texture  avail=true  pixels=0/60480(0.0%)
改之后: backend=texture  avail=true  pixels=0/60480(0.0%)   ← 逐字相同
```

**读数一字不差**。换 GPU 后端对结果毫无影响 → **Impeller 不是根因**。

**实验二：换渲染表面（✅ 本轮修复，待确认）**

「逐字不变」本身就是最强线索：既然不是后端，那就是**渲染表面类型**。

| 对照 | 渲染表面 | 结果 |
|---|---|---|
| 主 App 界面 | `FlutterSurfaceView` | ✅ 一直正常显示 |
| 悬浮窗 | `FlutterTextureView` | ❌ 永远 0 像素 |

**同一进程、同一引擎版本、同一设备**，唯一差别就是渲染表面。

**为什么 TextureView 会空**

TextureView 的内容不是自己画上屏的：它把 `SurfaceTexture` 作为
**硬件层**参与宿主 View 树的绘制，再由 `ViewRootImpl` 合成 ——
也就是说它**依赖这个窗口真的执行过一次 draw pass**。
而 `TYPE_APPLICATION_OVERLAY` + 无 Activity 的窗口拿不到这条路径，
于是 `SurfaceTexture` 呈现为「就绪但全透明」，正是 `avail=true` + `pixels=0`。

**为什么 SurfaceView 能绕过**

`SurfaceView` 有**独立的 SurfaceFlinger 层**，内容由系统直接合成，
完全不依赖宿主 View 树的 draw pass。这也是所有生产级 Flutter 悬浮窗
方案（以及系统自己的悬浮 UI）都用 SurfaceView 的原因。

**改动内容（`c91b285`）**

1. fork 插件到 `packages/flutter_screen_overlay/`（上游 1.0.7 已是最新，无修复版本）
2. `OverlayService.java`：
   ```java
   flutterView = new FlutterView(
       getApplicationContext(),
       new FlutterSurfaceView(getApplicationContext(), true));  // true = 透明模式
   ```
3. `pubspec.yaml` 改 `path: packages/flutter_screen_overlay`
4. **探针同步改造**（否则判据会失效）：
   SurfaceView 不能用 `getBitmap()` 采样，改读
   `FlutterJNI.getBitmap()`（引擎最近一次栅格化的结果），
   `renderBackend` 新增取值 `'surface'`。
5. `contentActuallyPainted` 同时接受 `'texture'` 与 `'surface'`

**本轮已核对的两个实现坑（别再踩）**

- `FlutterRenderer.flutterJNI` 是 **private final 且无 getter**
  （`FlutterRenderer.java:96`）→ 必须 `getDeclaredField` + `isAccessible`，
  用 `getMethod("getFlutterJNI")` 会抛 `NoSuchMethodException` 并被 catch 吞掉，
  探针会「看起来在工作、其实永远没数」
- `FlutterJNI.getBitmap()` 内含 `ensureRunningOnMainThread()`
  （`FlutterJNI.java:1715`）→ 非主线程调用直接抛，已加显式线程判断

**怎么判断这次是否成功（纯数字）**

装 `debug-apk-6` → 点开始 → 看诊断卡「渲染像素」：

| 读数 | 结论 |
|---|---|
| `backend=surface` 且 `pixels>0`，屏幕上看得见 | ✅ 修好了 |
| `backend=surface` 且 `pixels>0`，但屏幕仍空 | 引擎画了 → 问题在层合成/遮挡，转查 `FLAG_HARDWARE_ACCELERATED` 与层级 |
| `backend=surface` 但 `pixels=0` | 引擎根本没画 → 转查 `overlayMain` 是否真在跑（logcat 抓 `[Overlay] Initialized and listening`） |
| `backend=texture`（没变） | fork 没生效 → 检查 pubspec path 依赖与 `flutter pub get` |

**已知代价**

- SurfaceView 的窗口级 alpha 不完全生效（字幕条本身是圆角卡片，影响很小）
- 上游插件更新时需要把本 fork 的 OverlayService 改动重新套用

**如果这次仍然失败**：不要再猜渲染层了。下一步应该是
用 `dumpsys SurfaceFlinger --list` 确认这个 overlay 层是否真的被创建、
以及 `logcat -s FlutterTextureView:V FlutterView:V OverlayService:V`
看引擎侧有没有报错。

### 🔴 P0-B｜翻译太慢，达不到「实时」

**本轮首次拿到真机数字（⚠️ debug 包，走 JIT，绝对不可用于调参）**

```
ASR 推送频率  82 次 · 2.4 次/秒 · 最近间隔 964ms
MT 首字延迟   最近 10200ms · 平均 7217ms
MT 总耗时     最近 11064ms · 平均 9031ms · 峰值 13645ms（5 次，末次 17 字，定稿）
排队等待      最近 1473ms · 峰值 3170ms
队列积压      入队 65 · 忙时入队 64 · 待办覆盖 60
```

**判读（这是本轮唯一有价值的性能结论）**

- ASR 2.4 次/秒 → **ASR 不是瓶颈**，不要动 `rule1/rule2/rule3`。
- **`待办覆盖 60/65` = 92% 的入队都发生在「MT 正在跑 + 已有待办」时** → 单飞队列**持续积压**，这是首要问题。
- 首字 7.2s、总耗时 9.0s，且「总耗时 − 首字 ≈ 1.8s」→ **瓶颈在 prefill（首字），不在 decode**。
- ⚠️ 但 debug 数字整体放大约 3~5 倍，**release 数字出来前禁止改 `nCtx`/`maxTokens`/`nThreads`**。

### ⚠️ 工程坑（必读，否则重蹈覆辙）

1. **仓库默认分支是 `main`，不是 `master`**；`workflow_dispatch` 要求 workflow 文件位于**默认分支**才能被 API 触发，否则 `HTTP 404`。
2. **`main` 落后 `master` 33 个提交**。所以 debug workflow 里**必须显式** `ref: ${{ github.event.inputs.ref || 'master' }}`。
3. **复核 CI 是否构建了新代码，只看日志里的 checkout SHA，不看 `run.head_sha`**：`head_sha` 永远是 `main` 的 SHA（`12c7024`），会骗人。
4. **本环境 heredoc 不可靠**：用 `create_file` 或 `python3 -c`（单行）写文件。
5. **字符串插值 `$lpW` 紧跟 `px` 会被解析成变量名 `lpWpx`** → `Undefined name`。必须写 `\${lpW}px`。

---

## 6. 🔑 密钥与配置继承（安全脱敏）

> **安全红线：本节仅列字段名。严禁索取、写入或输出任何明文。明文由项目所有者线下保管。**
> **历史事故**：2026-11-25 曾有 PAT 在聊天中明文粘贴，**视为已泄露，必须吊销重建**。

| 字段名 | 用途 | 状态 |
|---|---|---|
| `GITHUB_TOKEN` | Actions 创建 Release / 上传 Artifact | 仓库级自动可用（`${{ secrets.GITHUB_TOKEN }}`） |
| `KEYSTORE_BASE64` | Release 签名 keystore 的 base64 | **需配置** |
| `KEY_ALIAS` | 签名 key 别名 | **需配置** |
| `STORE_PASSWORD` | keystore 密码 | **需配置** |
| `KEY_PASSWORD` | key 密码 | **需配置** |

**模型分发**：全部走 HuggingFace `resolve/main` 直链，公开源、无需密钥。完整地址集中在
`lib/core/model/model_catalog.dart`，**不要在别处重复硬编码**。

**真机环境（实测）**：`RMX5200` / SDK 36 / `arm64-v8a` / 1440×3136 @640dpi（**dpr = 4.0**）/
`appops SYSTEM_ALERT_WINDOW = allow`。

---

## 7. ⚠️ 钢印级开发约束（不可违反）

### 7.1 云端构建红线（最高优先）

**必须且只能在 GitHub Actions 构建。**
严禁在本地/对话环境执行 `flutter build apk`、`flutter build appbundle`、`gradlew`、
`./gradlew assemble*` 或任何编译打包命令。**debug 构建也一样。**
本地**只允许**：静态阅读、文本编辑、`dart analyze`、`flutter test`（不产 APK）。
**助手不得下载、反编译或检查 APK 产物；真机安装与测试由所有者执行，不要问「你有没有手机」。**

### 7.2 防崩红线

- ASR / MT / VAD 推理**必须在 Isolate** 执行，严禁阻塞 UI 线程。
- 悬浮窗更新必须保留 **100ms 节流**：`_scheduleDebouncedUpdate`（100ms）+ `OverlayScreen`（50ms）双重保险。
  **必须是节流（throttle）不是防抖（debounce）**——写成防抖时 token 密集就永远不刷新。
- 模型下载进度必须走 **200ms 节流**（`_ProgressThrottle`）。

### 7.3 资源释放

切引擎 / 关服务必须 `dispose()` 全部资源：
`EngineManager.disposeAll`、`AudioCaptureService.dispose`（含 `VadService.dispose` + 重连计时器）、
`SherpaASREngine._teardown`（先 free stream 再 free recognizer）、
`LlamaMTEngine._teardownQuietly`（先解锁 `_activeDone` → 等 `_inflight` → cancel 流 → session → engine）、
`_overlayCommandSub.cancel()`、`ModelLoader.dispose()`、`ModelVadBackend.dispose()`。

### 7.4 编号约束清单（挑选最易踩的）

1. **Android 14 内录顺序**：`startForeground(TYPE_MEDIA_PROJECTION)` 必须在 `getMediaProjection()` **之前**；token 只能消费一次。
2. **版本锁定**：Gradle 9.5.0 / AGP 9.3.1 / Kotlin 2.4.20 / Flutter ≥3.47 / Dart ≥3.13。`llama_cpp_dart` 固定 `0.9.0-dev.12`，`sherpa_onnx ^2.0.3`。
3. **Mock 不得注册进运行时**（可提供 Mock 供 CI 跑通）。
4. **CI 纪律**：严禁 `continue-on-error: true`；报错先抓完整日志通读再改，**禁止盲改连推**；每次只推一个焦点改动。
5. **悬浮窗单一所有权**：create/destroy **只能**由 `overlay_controller.dart` 触发；`overlay_screen.dart` 内绝不允许 `showOverlay(` / `closeOverlay(`。
6. **`overlay_screen.dart` 必须始终被 `main.dart` import**，`overlayMain` tear-off 必须在 **release 可执行**语句里引用（**不能放 `assert`**）。
7. **产物校验必须带对照组**，判据必须是纯字面量（不得含 `${}` 插值）。
8. **不要提交 `HANDOVER.md` 历史改动**，也不要把 `PROJECT_STATE.md` 的删除混进业务提交。
9. **语言相关改动只改 `language_registry.dart`**。
10. **Maven 顺序勿回退**：`google()` / `mavenCentral()` 必须在阿里云/华为云镜像**之前**。
11. **下拉框必须成对设置** `itemHeight` + `menuMaxHeight`；`main_screen.dart` 的 `DropdownButton<String>` 数量**被测试锁死为 3**，新增选择器请用 Chip。
12. **两个 StreamRevise 提示词必须严格分离**，`promptStyle` 由 `ModelCatalog` 显式指定。
13. **翻译请求必须携带 `previousTranslation`**；`previousSource` 绝不能拿 `previousTranslation` 顶替。
14. **中间结果必须翻译**（`_onASRResult` 不得只在 `isFinal` 时调 MT）。
15. **Hy 包装只能由 `wrapAsHyChat()` 生成**，禁止手写 `｜`/`▁`。
16. **MT 权重按变体精确解析**：`resolveMtModelPath(expectedFileName: ...)`。
17. **MT 推理必须单飞**；`cancel()` 等待上限不得低于 30s。
18. **ASR 停止前必须等积压消化**：`stop()` 依赖 `_decodedBytes >= _pushedBytes`。
19. **所有字幕写入必须经过 `_addSubtitleEntry`**（负责同句合并与去重）。
20. **悬浮窗透明度只能作用于背景**，不要套回整棵树；`SubtitleBgColor` 前景/背景必须成对。
21. **ASR 端点不得回退**：`rule1 ≥ 1.2s`、`rule3 ≥ 25s`。
22. **VAD 后端必须走 `ModelVadBackend`**；`VadModelConfig` 的 silero/ten 两组不得同时给路径；Ten 用 256。
23. **MT 模型范围已冻结**：仅 Hy-MT2 v4 / Hy-MT3。
24. **`isOverlayVisible` 不得退回只读 `_isShowing`**：必须走 `confirmedAttached ?? isShowing`。
25. **悬浮窗对账失败不得计入 `_consecutiveHealthFailures`**。
26. **切勿把 `flutterView != null` 当挂载判据**；**切勿把 `OverlayDiagnostics` 的 null 当 true**。
27. **切勿把 `viewAttached=true` 当「看得见」**。
28. **切勿把「几何合法」当「看得见」** → 现在必须 `contentActuallyPainted != false`。
    **切勿把 `contentActuallyPainted == null` 当成 true**；`renderBackend != 'texture'` 时像素数字一律无意义，必须返回 null。
29. **`TextureView.getBitmap()` 前必须先判 `isAvailable`**：false 时调用会抛 `IllegalStateException`，而 `avail=false` **本身就是答案**，别让它变成异常日志。
30. **两处 `showOverlay` 的 `startPosition` 必须一致**（首轮 + 自愈重开），否则重开后位置跳变且极难排查。
31. **性能参数必须先测后改**（`nCtx`/`maxTokens`/`nThreads`/端点参数）。**debug 数字不可用**。
32. **性能埋点与悬浮窗诊断卡不得删除**（是唯一数据源与唯一失败可见出口）。
33. **`_buildCard` 的参数名是 `action:` 不是 `trailing:`**（`home_screen.dart` 另有一套带 `trailing`）。
34. **overlay 必须用 `FlutterSurfaceView(ctx, true)`，不得改回 `FlutterTextureView`**（v0.12.5）。
    TextureView 在 `TYPE_APPLICATION_OVERLAY` + 无 Activity 的窗口里拿不到有效合成，
    真机表现恒为 `avail=true` + `pixels=0`。`test/overlay_render_surface_test.dart` 已锁死此约束。
35. **`pubspec.yaml` 的 `flutter_screen_overlay` 必须指向 `path: packages/flutter_screen_overlay`**。
    指回 pub 版本会丢掉 SurfaceView 修复，悬浮窗重新变空。测试已锁。
36. **`FlutterRenderer.flutterJNI` 必须用 `getDeclaredField` + `isAccessible` 读**：
    它是 `private final` 且**没有 getter**。用 `getMethod("getFlutterJNI")` 会抛
    `NoSuchMethodException`，被 catch 吞掉后探针会「看起来在工作、其实永远没数」。
37. **调用 `FlutterJNI.getBitmap()` 前必须确认在主线程**：它内含
    `ensureRunningOnMainThread()`，非主线程直接抛 `RuntimeException`。
38. **`contentActuallyPainted` 必须同时接受 `'texture'` 与 `'surface'` 两种 backend**。
    只认一个会让判据恒为 null，「已确证可见」永远无法成立。
39. **不要再把 Impeller 当 P0-A 的根因**：已用真机实测证伪（关掉前后读数逐字相同）。
    `AndroidManifest.xml` 里已无 `EnableImpeller`，不要加回去。

---

## 8. 下一步行动计划

### 第零步（**唯一动作，先别做别的**）：确认 P0-A 是否已修好

装 `debug-apk-6`（CI Run `46941265898`）→ 点开始 → 看诊断卡「渲染像素」。

| 读数 | 结论 | 下一步 |
|---|---|---|
| `backend=surface` 且 `pixels>0`，看得见 | ✅ 修好了 | 进第二步 |
| `backend=surface` 且 `pixels>0`，屏幕仍空 | 引擎画了，层没合成 | 查 `FLAG_HARDWARE_ACCELERATED`、窗口层级、`dumpsys SurfaceFlinger --list` |
| `backend=surface` 但 `pixels=0` | 引擎没画 | 抓 logcat `[Overlay] Initialized and listening`，确认 overlayMain 在跑 |
| `backend=texture` | fork 没生效 | 查 pubspec path 依赖 |

**注意**：`debug-apk-6` 里 `renderBackend` 应该是 `surface`。
如果还是 `texture`，说明 fork 没被用上，先解决这个再看像素。

### 第二步：悬浮窗独立设置页（用户已要求）

位置/字号/透明度/背景色/双语顺序抽到独立入口。**新增选择器用 Chip 不用下拉框**（第 7.4 节第 11 条）。

### 第三步：性能（**必须用 release 包取数**）

用户反馈 debug 包「确实快了」，但 debug 走 JIT，**数字不可用于调参**。
拿到 release 数字后，按 P0-B 判读表动手。已知方向：
**`待办覆盖 92%` → 单飞队列积压是首要矛盾** → 中间结果走轻量快译、只有定稿才走完整 StreamRevise。
**每改一项都要重测对比，不要一次改三个参数。**

### 第四步：字幕历史持久化 + 长文本自适应

`startService` 改为追加会话分隔而非 `clear()`；`maxLines` 与 `_targetSizeDp()` 高度**同步放宽**。

### 第五步：补 Release 签名出正式版

配置 4 个签名 Secrets（见第 6 节字段名）→ 改 `android/app/build.gradle.kts` 的 `signingConfig` → 推 tag。

---

## 9. 验证基线（接手后可复现）

```bash
cd <workspace>/live_translate
export GIT_PAGER=cat PAGER=cat     # 必需，否则 git 命令会卡死终端
dart analyze lib test              # 期望：9 issues 全 info，0 error / 0 warning
flutter test                       # 期望：251/251 passed
python3 tools/brace_check.py       # 期望：两个文件 brace=0 paren=0
```

> v0.12.5 实测通过（`c91b285`）。Kotlin/Java 侧无法本地编译验证（禁止本地 gradle），
> 改用括号配平自检 + 人工审读，最终由 CI 的 `Build Debug APK` 步骤背书
> （Run `46941265898` 20 步全绿）。

## 10. 环境坑（后来者必读）

1. **`git log`/`git diff` 会卡死终端**：先 `export GIT_PAGER=cat PAGER=cat`，并加 `| cat`。
2. **`gh run view --json` 会被终端打散**：必须重定向到文件再解析，且必须在仓库目录内执行。
3. **`gh run list --json` 没有 `headTag` 字段**，tag 触发用 `headBranch` 看。
4. 不要 `ls -R` / `find /` 全盘扫描，会超时。
5. **`logcat | grep` 会把自己的输出也抓进去**：用 `logcat -d --pid=<pid>` 或 `-s <Tag>:V`。
6. **`appops get <pkg> SYSTEM_ALERT_WINDOW` 才是授权真相**（`dumpsys package granted=true` 只是声明）。
7. **验证悬浮窗是否真在屏幕上**：`dumpsys window windows` 里找 `ty=APPLICATION_OVERLAY`；注意 App 在后台时窗口可能已关闭。
8. **`edit_file` 对含中文注释的 Dart 片段会反复匹配失败**：改用 `python3 -c` 精确 `str.replace` + `assert count == 1`。
9. **长命令必须显式传 `timeoutMs`**（前台默认 15s）。
10. **`date` 在 proot terminal 里可能超时**，改用 `super_admin:shell`。
11. **`create_file` 不能覆盖已存在文件**：先 `delete_file`。
12. **插件源码在** `/root/.pub-cache/hosted/pub.flutter-io.cn/flutter_screen_overlay-1.0.7/`（不是 `pub.dev`）。
13. **查 `sherpa_onnx` 能力边界先读 bindings**：从 `.dart_tool/package_config.json` 找包目录再 grep。
14. **禁止用 `am start` / 截图 / 点击去「检查」用户设备**——用户在前台看视频，会打断他。优先用只读的 `dumpsys`。
15. **`grep_code` 对超大 Kotlin 文件会返回错乱上下文**：定位用 `grep_code` 拿行号，读取一律用 `read_file_part`。
16. **`edit_file` 改 Kotlin 大块缩进极易漏括号**：改完必须跑括号配平自检（去掉注释与字符串后 `{}` 深度应为 0）。
17. **`OverlayService` 的 `params.y` 是双重换算的**：`startPosition` 传的是逻辑 dp，插件内部会 `dpToPx()`；而默认值 `-statusBarHeightPx()` 已是物理像素却又被 `dpToPx()`。任何涉及 y 的调试都要先意识到这件事。
18. **`flutter test` 里 `stripDartComments` 会扫源码文本**：改协议枚举必须在 `translation_service.dart` 里同时补上对应 `case`，否则 246 条基线会红。

---

> **交接人最后提示（v0.12.5，`c91b285`）**
>
> 本轮做了**两件事，一负一正**，必须如实区分：
>
> **1. 上一轮的 Impeller 方案被真机证伪了（负）**
>
> 关掉 Impeller 回退 Skia 后，读数 `backend=texture avail=true pixels=0/60480`
> **逐字不变**。这证明 Impeller 不是根因，本版已回滚（manifest 里已无该 meta-data）。
> 这是本轮最有价值的一条信息 —— 一个假设被干净地排除了。
>
> **2. 换渲染表面（正，但尚未真机确认）**
>
> 「逐字不变」指向渲染表面类型：主界面用 SurfaceView 一直正常，
> 悬浮窗用 TextureView 永远 0 像素 —— 同一进程同一引擎，唯一差别就在这里。
> 已 fork 插件改用 `FlutterSurfaceView(ctx, true)`，并同步把像素判据
> 升级为读引擎自身栅格化结果（比原来更强）。
>
> **但必须说清楚：悬浮窗是否真的能看见了，我还没有真机读数。**
> 请把「已换渲染表面」和「已修好」严格分开，不要当功能进展汇报。
>
> 下一步只有一个动作：**装 `debug-apk-6`，看 `renderBackend` 是否变成
> `surface`、`pixels` 是否变成正数。**
> 在拿到新读数之前，不要再改渲染层、不要再猜。
>
> **切勿本地构建；切勿索取或输出密钥明文；切勿把 `HANDOVER.md` / `PROJECT_STATE.md` 混进业务提交；
> 切勿再造第二份交接文档；切勿在未实测的情况下调性能参数；
> 切勿把 `showOverlay()` 的 success / `viewAttached=true` / 「几何合法」/ `contentActuallyPainted==null`
> 当成「窗口看得见」；
> 切勿把 overlay 改回 `FlutterTextureView`（已证伪的路径）；
> 切勿把 `pubspec.yaml` 的 overlay 依赖指回 pub 版本（会丢掉 SurfaceView 修复）；
> 切勿再往 manifest 加 `EnableImpeller`；
> 切勿在 `language_registry.dart` 之外硬编码语言列表；切勿混用两个 StreamRevise 模板；
> 切勿手写 `｜`/`▁`；切勿把 `MTChunk.text` 改成增量；切勿把 100ms 节流改回防抖；
> 切勿新增第 4 个 `DropdownButton<String>`；切勿删除性能埋点与诊断卡；
> 切勿改动 MT 模型范围（已冻结 Hy-MT2 v4 / Hy-MT3）。**
