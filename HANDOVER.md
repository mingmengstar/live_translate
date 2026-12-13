# HANDOVER.md — live_translate（实时翻译）

## 1. 生成时间与版本基线
- 生成时间（系统 `date -u` 实测）：2026-12-13 19:22:30 UTC。
- 仓库：github.com/mingmengstar/live_translate；`master` 最新提交：f7fec3c（已推送 origin/master）。
- 本轮改动：v0.17.1 重写 `_scheduleDebouncedUpdate` 分离原文/译文推送节奏，解决流式同步滞后与重叠。

## 2. 进度看板
- 【已完成】三语种（中/英/日）6 方向；翻译模型冻结 Hy-MT2 v4 + Hy-MT3 StreamRevise。
- 【已完成】真实 Sherpa ASR、Llama MT、Silero/Ten VAD；推理在 Isolate；模型可独立下载。
- 【已完成】悬浮窗双向通讯、独立设置页、设置同步防抖、窗口诊断、设置保存诊断卡。
- 【已完成】持久化真机根因定位（root 直查真机文件 + kernel_blob 字符串反查确认装的是 4224275 代码）。
- 【已完成】v0.16.6 三处修复：save() 同步快照提到任何 await 前；load() 提前到模型加载前；SyncSnapshot 成功过则不永久禁写。
- 【已完成】v0.17.1 流式同步/重叠修复：原文链即时推、译文流式 50ms 节流、定稿/兜底 100ms 节流，保留 isActive 守卫。
- 【已验证】flutter test 280 条全过；analyze 18 条 info 无 error/warning。
- 【未完成】f7fec3c 正在 CI 构建中（run 49150718266），无新真机诊断结果。
- 【未完成】stopService 早退、OverlayService 拖动 clamp、首字性能待证据定位。

## 3. 极简核心目录
```
lib/main.dart
lib/core/overlay/overlay_settings.dart
lib/core/overlay/overlay_controller.dart
lib/core/persistence/sync_snapshot.dart
lib/core/service/translation_service.dart
lib/core/service/app_settings.dart
lib/ui/overlay_settings_screen.dart
lib/ui/overlay_screen.dart
test/overlay_settings_test.dart
test/streaming_throttle_test.dart
.github/workflows/build_debug.yml
```

## 4. 核心架构现状
- 真实引擎（SherpaASR/LlamaMT/Silero-Ten VAD），缺模型不 Mock 降级；推理在 Isolate。
- 悬浮窗主→overlay 设置/字幕、overlay→主命令通讯此前真机验证正常。
- 真机证据（root 实测，2026-12-09 安装包）：`files/app_settings.json` 存在而 `overlay_settings.json` 从未生成；prefs `overlay.*` 仅 5 个旧键（无 `overlay.saved_at`、无 3 个 `show_*`），mtime 早于安装时间 → 写入端从未成功。
- 根因：save() 的 `await _ensurePrefs()`（channel 往返可能长挂）挡住后面的同步快照写；load() 排在模型加载后，高负载期 300ms 超时耗尽 3 次失败预算后 `_snapshot.write()` 恒 false。

## 5. 🚨 遗留问题与待修复项
- 🔴 持久化重启回默认：v0.16.6 已按根因修复，需真机验证新包（改设置→重启→看诊断卡）。
- 诊断卡新增 `lastSave=` 字段：`快照OK/快照FAIL(时间戳)` 或 `未保存(本进程)`，真机据此判据。
- 待查：`lib/core/service/translation_service.dart` stopService 早退（原 :1153，行号因插入有偏移）；`packages/flutter_screen_overlay/.../OverlayService.java:517-529` 拖动 clamp；首字性能需比对 `[Perf] firstToken` 与 ASR 时间戳。
- analyze 18 条 info（material.dart deprecated、sync_snapshot.dart 插值冗余等），无阻断。
- Actions 触发需 GitHub PAT；本环境 `gh` 已登录可触发。

## 6. ⚠️ 钢印级开发约束
- **云端构建红线：严禁本地 `flutter build apk/appbundle`、`gradlew assemble*`；构建/打包/Release 必须由 GitHub Actions 完成。**
- `build_debug.yml` 为 `workflow_dispatch`（调度分支 main，`ref` 参数指定实际提交）；触发后必须核对 Actions run 的检出 SHA 确实是目标提交。
- ASR/MT/VAD 推理必须在 Isolate；悬浮窗更新 100ms 防抖（overlay 内 50ms）。
- 切引擎/关服务必须 dispose EngineManager、AudioCaptureService、Sherpa/Llama；取消 `_overlayCommandSub` 与各定时器。
- 不得质疑用户：用户说测试过就是测试过；接受反馈，不脑补、不辩解。
- 推送并触发 CI 后立刻汇报，不等待构建完成。
- 每完成一个小任务先简短汇报再继续；禁止长时间无状态连续调用工具。
- 不打断用户前台、不启动 App、不截图、不下载/反编译 APK 产物；真机测试归用户。
- 单测/analyze 通过 ≠ 功能真机可用；用户确认前不得说「已修复」。
- 保持三语种六方向及冻结的两种 MT；不改产品范围。

## 7. 下一步行动计划
1. 第一件事：等待 CI 完成（run 49150718266），核对 run 检出 SHA 为 f7fec3c。
2. 第二步：用户装新包后改设置→重启→回传「设置保存诊断」卡全文（snapshot/prefs/savedAt/loaded/lastSave）；若 lastSave=快照OK 但重启仍丢，再查读取端裁决。
3. 验证通过后按遗留清单取证 stopService 早退、拖动 clamp、首字性能（比对 `[Perf] firstToken` 与 ASR 时间戳），每项独立小步提交。

## 8. 密钥字段名（脱敏）
- GitHub Actions 自动令牌：`GITHUB_TOKEN`；不得打印或写入明文。
- Release Secrets：`KEYSTORE_BASE64`、`KEY_ALIAS`、`STORE_PASSWORD`、`KEY_PASSWORD`；仅字段名，明文由用户线下保管。