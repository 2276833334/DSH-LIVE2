<p align="center">
  <img src="app/assets/brand/dsh-live-icon.png" width="96" height="96" alt="DSH-LIVE Logo" />
</p>

<h1 align="center">DSH-LIVE</h1>

<p align="center">
  <strong>随时随刻，开口即达！</strong><br />
  面向移动端深度定制的 AI 实时语音通话与智能体客户端
</p>

---

## 关于 DSH-LIVE

**DSH-LIVE** 是基于开源 Flutter + Android 原生架构进行深度二次开发与品牌重塑的个人定制版客户端。项目围绕**真机低延迟实时语音交互**、**离线声纹安全鉴权**、**全链路热词自学习**以及**全新 DSH-LIVE 视觉与图标体系**做了大量工程级改造与真机调优。

---

## 核心改造与特性

- **端云协同双通道实时语音通话（Fast / Slow Dual-Channel）**
  - **本地快通道**：基于 `sherpa_onnx`（`1.13.4`）+ `silero_vad.onnx` + `smart-turn-v3.2-cpu.onnx` 实现低延迟端侧流式识别、VAD 端点检测与说话人声纹提取，支持离线模糊指令与实时打断急停。
  - **云端慢通道**：结合云端 ASR 与大模型进行同音词极速纠错、自然语言任务分流与连续对话。
  - **双耳互救与防误触状态机**：Android 原生音频采集（`CallCapture.kt`）与 Dart 通话引擎（`voice_call.dart`）协同，解决流式字幕抢跑擦空问题，并在 `voice_turn_judge.dart` 中内置近/远场判断与高危操作拦截。

- **离线声纹识别与多场景自适应学习**
  - **短词/长句自动分流校验**：按有效人声时长自动切换唤醒词与日常短话校验通道，配合 `-48 dBFS` 静音裁剪，解决短词误拒问题。
  - **多环境样本自适应池**：支持多环境声纹样本追加与高置信度长句自动静默学习，采用 Top-2 均值打分兼顾不同说话距离与嘈杂环境鲁棒性。
  - **多语种离线 KWS 唤醒**：内置离线中英及多语种唤醒词 fast-path（如「搭档」「ライバル」），支持待机/唤醒状态机切换。

- **四层活水热词数据库**
  - 通过原生插件读取常用上下文词条并结合 `modified_beam_search` 动态热词加权，支持通话后自动提炼新热词与黑名单管理。

- **DSH-LIVE 全新品牌与多套桌面图标**
  - 完成全端品牌重塑与全新标语体系，内置默认、Night、Frost、Ink 等 4 套自适应桌面图标、单色图标与通知栏状态图标。

---

## 仓库结构

```text
DSH-LIVE/
├── app/                # Flutter 主工程与 Android 原生层 (app/android)
│   ├── lib/            # Dart 业务层：语音通话、声纹、唤醒词、状态管理与 UI
│   ├── android/        # Kotlin 原生音频采集、声纹/KWS、系统集成与图标资源
│   └── test/           # Flutter 单元与集成测试
├── packages/           # 模块化内部依赖包（客户端协议、远程链路、角色扩展等）
├── runtime/            # 本地运行时桥接与媒体适配层
├── tooling/            # 构建、验证与基准测试脚本
└── docs/               # 架构设计与演进文档
```

---

## 技术栈

- **客户端框架**：Flutter / Dart (`sdk ^3.13.4`)、Riverpod
- **端侧 AI / 语音**：`sherpa_onnx 1.13.4`、ONNX Runtime、Silero VAD、Smart Turn v3.2
- **原生与底层**：Android Kotlin、Node.js Runtime Bridge

---

## 本地构建与测试

### 1. 环境要求
- Flutter / Dart SDK（`^3.13.4`）
- JDK 17 与 Android SDK

### 2. 静态检查与单元测试
```bash
cd app
flutter pub get
flutter analyze
flutter test
```

### 3. Android 单元测试与打包
```bash
cd app/android
./gradlew testArm64DebugUnitTest
```

---

## 开源协议与致谢

本项目基于 [MIT License](LICENSE) 开源，底层基础框架源自开源上游项目并在此基础上进行了大量定制开发与真机语音专项优化。
