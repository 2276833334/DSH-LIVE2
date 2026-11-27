# DSH Go Voice Offline Benchmark

1. Enable **声学排障录音留档** (`Acoustic debug WAV capture`) in in-call settings on the device.
2. Pull `<appSupportDir>/voice_debug/samples.jsonl` and `*.wav` from the phone.
3. Annotate `goldText`, `expectedAction`, and optional `env` (`quiet` / `noisy`) on the JSONL rows.
4. Run:
   ```bash
   node tooling/voice_benchmark/eval_asr.mjs <annotated_samples.jsonl>
   ```
