import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../speech/speech_settings.dart';
import '../../../state/voice_state.dart';
import '../../../state/voiceprint_state.dart';
import '../../../voice/speaker_voiceprint.dart';
import '../../chat/voice/voice_bridge.dart';
import '../../settings/settings_widgets.dart';
import '../../shell/page_frame.dart';
import 'voice_call_session.dart';

const _enrollPrompts = [
  '今天天气真不错，我想出去走走。',
  '帮我查一下明天下午的日程安排。',
  '如果我说停或者别念了，你就先停下来。',
];

class VoiceprintPage extends ConsumerStatefulWidget {
  const VoiceprintPage({super.key});

  @override
  ConsumerState<VoiceprintPage> createState() => _VoiceprintPageState();
}

class _VoiceprintPageState extends ConsumerState<VoiceprintPage> {
  final List<Float32List?> _samples = [null, null, null];
  int? _recordingIndex;
  bool _verifyingSample = false;
  bool _busy = false;
  double _level = 0;
  String? _notice;
  String? _verifyResult;
  StreamSubscription<VoiceEvent>? _voiceSub;

  @override
  void dispose() {
    unawaited(_voiceSub?.cancel());
    super.dispose();
  }

  bool get _inActiveCall {
    final session = ref.read(voiceCallSessionsProvider).current;
    return session != null && session.call.phase.name != 'ended';
  }

  Future<void> _startRecord({int? enrollIndex, bool verify = false}) async {
    if (_busy || _recordingIndex != null || _verifyingSample) return;
    if (_inActiveCall) {
      setState(() => _notice = '当前正在通话中，请先挂断通话后再录音录入声纹');
      return;
    }
    final bridge = ref.read(voiceBridgeProvider);
    final perm = await bridge.requestPermission();
    if (!mounted) return;
    if (perm != VoicePermission.granted) {
      setState(() => _notice = '需要麦克风权限才能录入声纹');
      return;
    }
    unawaited(_voiceSub?.cancel());
    _voiceSub = bridge.events.listen((event) {
      if (!mounted) return;
      if (event is VoiceLevel) {
        setState(() => _level = event.value);
      }
    });
    setState(() {
      _recordingIndex = enrollIndex;
      _verifyingSample = verify;
      _level = 0;
      _notice = null;
      if (verify) _verifyResult = null;
    });
    await bridge.startRecorder(maxSeconds: 8);
  }

  Future<void> _stopRecord() async {
    final index = _recordingIndex;
    final verify = _verifyingSample;
    if (index == null && !verify) return;
    setState(() => _busy = true);
    try {
      final wav = await ref.read(voiceBridgeProvider).stop();
      await _voiceSub?.cancel();
      _voiceSub = null;
      if (!mounted) return;
      if (wav == null || wav.length < 44) {
        setState(() => _notice = '没有录到声音，请靠近手机再试一次');
        return;
      }
      final controller = ref.read(voiceprintProvider.notifier);
      if (verify) {
        final match = await controller.verifyWav(wav);
        if (!mounted) return;
        final pct = match.score == null ? '' : '（匹配度 ${(match.score! * 100).round()}%）';
        setState(() {
          _verifyResult = switch (match.kind) {
            SpeakerMatchKind.owner => '识别结果：机主本人$pct',
            SpeakerMatchKind.uncertain => '识别结果：不确定$pct，建议在安静环境重录',
            SpeakerMatchKind.stranger => '识别结果：非机主旁人$pct',
            SpeakerMatchKind.skipped => '声音太短或模型未就绪，请完整读完一句话',
          };
        });
        return;
      }
      if (index != null) {
        final embedding = await controller.extractSampleFromWav(wav);
        if (!mounted) return;
        if (embedding == null) {
          setState(() => _notice = '这句话太短或声音太轻，请完整读完提示句子');
          return;
        }
        setState(() {
          _samples[index] = embedding;
          _notice = null;
        });
        if (_samples.every((s) => s != null)) {
          await controller.saveEnrollment([for (final s in _samples) s!]);
          if (!mounted) return;
          setState(() => _notice = '机主声纹已保存，下一通通话自动生效');
        }
      }
    } catch (e) {
      if (mounted) setState(() => _notice = '处理失败：$e');
    } finally {
      if (mounted) {
        setState(() {
          _recordingIndex = null;
          _verifyingSample = false;
          _busy = false;
          _level = 0;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final vp = ref.watch(voiceprintProvider);
    final call = ref.watch(callSettingsProvider);
    final calls = ref.read(callSettingsProvider.notifier);
    final theme = Theme.of(context);
    final inCall = _inActiveCall;

    return AppPage.list(
      title: '机主声纹锁定',
      children: [
        SettingsSection(
          title: '开关与状态',
          children: [
            SettingsSwitchTile(
              key: const ValueKey('voiceprint-guard-switch'),
              title: '开启机主声纹防旁人',
              subtitle: '录入后，旁人聊天不打断播报也不会误触发回复（下一通生效）',
              value: call.voiceprintGuard,
              onChanged: (on) => unawaited(calls.edit((saved) => saved.copyWith(voiceprintGuard: on))),
            ),
          ],
        ),
        SettingsSection(
          title: '本地离线声纹模型（约 27 MB）',
          footer: const Text('纯本地运行，不上传任何音频或声纹数据。'),
          children: [
            SettingsTile(
              title: '模型状态',
              value: Text(switch (vp.modelPhase) {
                VoiceprintModelPhase.loading => '检查中…',
                VoiceprintModelPhase.notInstalled => '未下载',
                VoiceprintModelPhase.downloading =>
                  '下载中 ${((vp.doneBytes / vp.totalBytes) * 100).clamp(0, 100).toStringAsFixed(0)}%',
                VoiceprintModelPhase.verifying => '校验中…',
                VoiceprintModelPhase.ready => '已就绪（纯本地离线）',
                VoiceprintModelPhase.error => '下载失败',
              }),
              subtitle: vp.modelPhase == VoiceprintModelPhase.error ? (vp.error ?? '请检查网络后重试') : null,
            ),
            if (vp.modelPhase == VoiceprintModelPhase.notInstalled || vp.modelPhase == VoiceprintModelPhase.error)
              SettingsTile(
                key: const ValueKey('voiceprint-download'),
                title: vp.modelPhase == VoiceprintModelPhase.error ? '重试下载声纹模型' : '下载声纹模型（约 27 MB）',
                onTap: () => unawaited(ref.read(voiceprintProvider.notifier).downloadModel()),
              ),
            if (vp.modelPhase == VoiceprintModelPhase.downloading)
              SettingsTile(
                key: const ValueKey('voiceprint-cancel-download'),
                title: '取消下载',
                onTap: () => unawaited(ref.read(voiceprintProvider.notifier).cancelDownload()),
              ),
            if (vp.modelReady)
              SettingsTile(
                key: const ValueKey('voiceprint-delete-model'),
                title: '删除本地声纹模型',
                onTap: () => unawaited(ref.read(voiceprintProvider.notifier).deleteModel()),
              ),
          ],
        ),
        if (vp.modelReady)
          SettingsSection(
            title: '录入机主声纹（3 句短话，约 15 秒）',
            footer: _notice != null
                ? Text(_notice!, style: TextStyle(color: theme.colorScheme.primary))
                : inCall
                ? Text('当前正在通话中，请先挂断通话后再录音录入声纹', style: TextStyle(color: theme.colorScheme.error))
                : null,
            children: [
              if (vp.enrolled) ...[
                SettingsTile(
                  title: '当前声纹状态',
                  value: const Text('已录入'),
                ),
                SettingsTile(
                  key: const ValueKey('voiceprint-verify-test'),
                  title: _verifyingSample ? '正在录音…点击「说完了」' : '验证一下是不是我',
                  subtitle: _verifyResult ?? '说一句 1 秒以上的话，测试匹配度',
                  onTap: inCall || _busy
                      ? null
                      : _verifyingSample
                      ? () => unawaited(_stopRecord())
                      : () => unawaited(_startRecord(verify: true)),
                ),
                SettingsTile(
                  key: const ValueKey('voiceprint-clear'),
                  title: '清除已录入声纹',
                  onTap: () {
                    setState(() {
                      for (var i = 0; i < _samples.length; i++) {
                        _samples[i] = null;
                      }
                      _verifyResult = null;
                      _notice = '已清除机主声纹';
                    });
                    unawaited(ref.read(voiceprintProvider.notifier).clearEnrollment());
                  },
                ),
              ],
              for (var i = 0; i < _enrollPrompts.length; i++)
                SettingsTile(
                  key: ValueKey('voiceprint-enroll-$i'),
                  title: '第 ${i + 1}/3 句：${_enrollPrompts[i]}',
                  subtitle: _recordingIndex == i
                      ? '正在录音（音量 ${(_level * 100).round()}%），读完后点右侧「说完了」'
                      : _samples[i] != null
                      ? '已录入（点击可重录）'
                      : '点击开始录音',
                  value: Text(_recordingIndex == i ? '说完了' : (_samples[i] != null ? '已录' : '录音')),
                  onTap: inCall || _busy
                      ? null
                      : _recordingIndex == i
                      ? () => unawaited(_stopRecord())
                      : () => unawaited(_startRecord(enrollIndex: i)),
                ),
            ],
          ),
      ],
    );
  }
}
