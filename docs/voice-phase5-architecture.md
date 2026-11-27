# DSH Go 语音通话五期架构演进 RFC

> 状态：预研与验证指引（基于一至四期代码审查与优化基线）

## 1. 背景与当前瓶颈
当前四期采用「端侧采音/VAD → 切段 WAV → HTTP 整段云端 ASR → 文本 LLM → 切片流式 TTS」的 5 跳级联架构，并旁路了 2023 年本地 Zipformer 流式模型做实时字幕。虽然通过四期优化补齐了无模型回退、换行续读定位、短音净时长过滤、流式解码器 reset、硬件播放头采样与模糊命令容错，但仍受限于两项结构性天花板：
1. **双 ASR 割裂**：实时字幕（Zipformer）与最终转写（DeepSeek/OpenAI HTTP）模型不同源，用户可见字幕先出错再跳变。
2. **Android 通话 DSP 链路不可控**：`VOICE_COMMUNICATION` + 系统 `AcousticEchoCanceler`/`NoiseSuppressor` 在部分机型上会压缩频带或吞字头。

## 2. 第一阶段决策：vivo V2454A 原声诊断（P1 落地后执行）
开启通话设置中的 **声学排障录音留档**（`acousticCapture`），在安静室内与外放场景各录 15–20 句并导出 `<appSupportDir>/voice_debug/samples.jsonl` 与 `*.wav`：
1. **人耳盲听原始 WAV**：
   - 若 WAV 本身发闷、字头被吞或带抽吸噪声 → 根因在 Android `VOICE_COMMUNICATION` DSP；对比 `MediaRecorder.AudioSource.VOICE_RECOGNITION`（关闭系统 NS）与软件 AEC3。
   - 若 WAV 清晰但 `rawText` 错字多 → 根因在云端 ASR 模型或缺少热词 `prompt`/`language`；使用 `node tooling/voice_benchmark/eval_asr.mjs` 对照 SenseVoice / Whisper / DeepSeek ASR 的 CER。

## 3. 第二阶段演进：声学层与单轨流式 ASR
1. **声学层（WebRTC APM / AEC3）**：
   - 将回音消除从 Dart 文本启发式（`echoesReading`）下沉至原生音频层：引入 WebRTC AudioProcessing（AEC3 + NS + AGC2），以 `PcmStream` 即将写入 `AudioTrack` 的 24 kHz→16 kHz 下采样参考信号喂给 `ProcessReverseStream`，再用 `ProcessStream` 清洗麦克风输入。
2. **单轨 WebSocket 流式 ASR**：
   - 以单一支持 `partial + final` 同源输出的云端 WebSocket ASR（如 FunASR / DeepSeek Streaming ASR / OpenAI Realtime Transcription）替代「本地 198 MB Zipformer + 云端 HTTP 整段 WAV」双轨方案：
     - 消除 198 MB 本地模型下载门槛；
     - 消除字幕跳变与跨模型语义不一致；
     - 打断判断直接基于同一条流的稳定增量词。
