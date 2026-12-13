# HANDOVER.md — live_translate（实时翻译）

## 1. 生成时间与版本基线
- 生成时间（系统 `date -u` 实测）：2026-12-14 06:54:01 UTC
- 仓库：github.com/mingmengstar/live_translate；`master` 最新提交：4c685e9（已推送 origin/master）
- 本轮改动：v0.17.4 极限榨干首字延迟 + 原生即时resize双通道

## 2. 进度看板
- 【已完成】三语种 6 方向；翻译模型冻结 Hy-MT2 v4 + Hy-MT3 StreamRevise
- 【已完成】真实 Sherpa ASR、Llama MT、Silero/Ten VAD；推理在 Isolate；模型可独立下载
- 【已完成】悬浮窗双向通讯、独立设置页、窗口诊断、设置保存诊断卡
- 【已完成】持久化根因定位（root 直查真机文件确认装的是 4224275 代码）
- 【已验证】flutter test 280 条全过；analyze 18 条 info 无 error/warning
- 【🔴 未完成】**翻译首字延迟 5–6 秒（承诺 ≤100 ms/≤20 ms），完全未达标** —— v0.17.4 已改 nCtx 512/nThreads 7/maxTokens 64，等 CI 跑完真机验证
- 【🔴 未完成】**悬浮窗字幕重叠/扩高失效，纯数据驱动方案真机无效** —— v0.17.4 新增原生即时 resizeOverlayImmediate 双通道，等 CI 跑完真机验证
- 【未完成】stopService 早退、OverlayService 拖动 clamp、首字性能待证据定位
- 【未完成】4c685e9 CI 已触发（仅 arm64），等待构建完成

## 3. 极简核心目录
```
lib/main.dart
lib/core/overlay/overlay_settings.dart
lib/core/overlay/overlay_controller.dart
lib/core/persistence/sync_snapshot.dart
lib/core/service/translation_service.dart
lib/core/engine/llama_mt.dart
lib/ui/overlay_settings_screen.dart
lib/ui/overlay_screen.dart
test/overlay_settings_test.dart
test/streaming_throttle_test.dart
.github/workflows/build_debug.yml
```

## 4. 核心架构现状
- 真实引擎（SherpaASR/LlamaMT/Silero-Ten VAD），缺模型不 Mock 降级；推理在 Isolate
- 悬浮窗主→overlay 设置/字幕、overlay→主命令通讯此前真机验证正常
- 真机证据（2026-12-09）：`overlay_settings.json` 从未生成；prefs `overlay.*` 仅 5 个旧键 → 写入端从未成功
- 根因：save() 的 `await _ensurePrefs()` 挡住同步快照写；load() 排在模型加载后，300ms 超时耗尽失败预算

## 5. 🚨 遗留报错与待修复项
- 🔴 **翻译首字 5–6 秒**：`lib/core/engine/llama_mt.dart:389-397`（v0.17.4 已改 nCtx 512/nThreads 7/maxTokens 64，等真机验证）
- 🔴 **字幕重叠/扩高失效**：`lib/ui/overlay_screen.dart:234-240`（v0.17.4 新增 resizeOverlayImmediate 原生即时路径，等真机验证）
- 🟡 stopService 早退：`lib/core/service/translation_service.dart`（行号因插入有偏移，约 1153）
- 🟡 OverlayService 拖动 clamp：`packages/flutter_screen_overlay/.../OverlayService.java:517-529`
- analyze 18 条 info（material.dart deprecated、sync_snapshot.dart 插值冗余等），无阻断

## 6. ⚠️ 钢印级开发约束
- **云端构建红线：严禁本地 `flutter build apk/appbundle`、`gradlew assemble*`；构建/打包/Release 必须由 GitHub Actions 完成。**
- 切引擎/关服务必须 dispose EngineManager、AudioCaptureService、Sherpa/Llama；取消 `_overlayCommandSub` 与各定时器
- 禁止质疑用户：用户说测试过就是测试过；接受反馈，不脑补、不辩解
- 推送并触发 CI 后立刻汇报，不等待构建完成
- 每完成一个小任务先简短汇报再继续；禁止长时间无状态连续调用工具
- 单测/analyze 通过 ≠ 功能真机可用；用户确认前不得说「已修复」
- 保持三语种六方向及冻结的两种 MT；不改产品范围

## 7. 密钥字段名（无明文）
- CI 触发 PAT 字段名：`GITHUB_PAT`（存放于 `.github/ci_secrets.local`，**已在 .gitignore 排除**，绝不入库）

## 8. 下一步行动计划
1. 第一件事：等待 CI 完成（仅 arm64），核对 run 检出 SHA 为 4c685e9
2. 第二步：用户装新包后实测首字延迟与字幕重叠，**若仍 5–6 秒/重叠，直接回传 logcat `[Perf] firstToken` 与 `[OverlayResize] immediate` 原始行**，据此重新定位根因