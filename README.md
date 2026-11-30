# DSH-LIVE2 (DSH Go)

> **DSH — DeepSeek Harness on your phone**  
> 一款基于 Flutter 与 Android 原生（Kotlin / ONNX Runtime）构建的移动端 AI 语音通话与智能体客户端，集成端云协同双耳语音识别、离线声纹识别、活水热词自学习与安全意图路由。

---

## 核心特性

- **端云协同双通道语音通话（Fast / Slow Dual-Channel）**
  - **本地快通道（Fast Channel）**：基于 `sherpa_onnx`（`1.13.4`）+ `silero_vad.onnx` + `smart-turn-v3.2-cpu.onnx` 实现低延迟端侧流式语音识别、VAD 端点检测与说话人声纹提取，支持离线模糊指令与急停控制。
  - **云端慢通道（Slow Channel）**：结合云端 ASR 与大模型（DeepSeek Flash / 主大脑）进行同音词极速纠错、自然语言任务分流与上下文对话。
  - **双耳互救与状态机保护**：Android 原生音频采集（`CallCapture.kt`）与 Dart 通话引擎（`voice_call.dart`）协同，解决流式字幕抢跑擦空问题，并在 `voice_turn_judge.dart` 中内置近/远场判断与高危操作安全拦截（登录、付款、删数据等）。

- **四层活水热词数据库与 AI 自迭代**
  - 通过 `SpeechPlugin.kt` 读取本机已安装应用名称（零额外敏感权限），结合 `voice_hotword_db.dart`、`voice_hotword_learner.dart` 与 `streaming_asr.dart` 实现动态热词加权（`modified_beam_search`）。
  - 通话结束后自动提炼新热词并支持黑名单过滤，在设置页提供轻量级热词管理与历史日志学习入口。

- **多端与模块化架构**
  - 内置本地运行时桥接（`runtime/`）、SSH 远程连接（`packages/dartssh2`）、P2P/托管链接（`packages/dsh_remote`）与角色/伴侣扩展（`packages/dsh_tavern`）。

---

## 仓库目录结构

```text
DSH-LIVE2/
├── app/                # Flutter 主工程 (dsh_app) 与 Android 原生层 (app/android)
│   ├── lib/            # Dart 业务代码：语音通话、声纹、热词库、状态管理 (Riverpod)、UI
│   ├── android/        # Kotlin 原生插件、音频采集与 ONNX 推理资源
│   └── test/           # Flutter 单元与集成测试
├── packages/           # 内部拆分包
│   ├── dsh_client/     # 核心客户端协议与通信封装
│   ├── dsh_remote/     # 远程连接与托管分享加密链路
│   ├── dsh_tavern/     # 角色/伴侣扩展模块
│   └── dartssh2/       # 定制 SSH2 客户端包
├── runtime/            # 本地 Node 运行时与媒体/系统适配层
├── tooling/            # 构建、打包与验证脚本
└── docs/               # 架构设计与演进文档
```

---

## 技术栈

- **客户端框架**：Flutter / Dart (`sdk ^3.13.4`)、Riverpod (`flutter_riverpod ^3.4.3`)
- **端侧 AI / 语音**：`sherpa_onnx 1.13.4`、ONNX Runtime、Silero VAD、Smart Turn v3.2
- **原生与底层**：Android Kotlin、Node.js Runtime Bridge
- **测试体系**：Flutter Test（Dart 单测与集成测试）、Android Kotlin 单元测试、Node 桥接测试

---

## 本地构建与测试

### 1. 环境要求
- Flutter / Dart SDK（`^3.13.4`）
- JDK 17 与 Android SDK（用于构建 Android APK 与运行 Kotlin 单测）

### 2. 静态检查与单元测试
```bash
cd app
flutter pub get
flutter analyze
flutter test
```

### 3. Android 单元测试
```bash
cd app/android
./gradlew testArm64DebugUnitTest
```

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
