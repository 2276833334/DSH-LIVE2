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

/// 日常对话短句（可选）：唤醒后用它们判断「这句话是机主说的」。
const _chatPrompts = [
  '今天天气真不错，我想出去走走。',
  '帮我查一下明天下午的日程安排。',
];

/// 每个唤醒词录几遍：三遍，与旧版日常样本的数量一致。
const _wakeRepeats = 3;

/// 当前要录的唤醒词。
///
/// Batch 2 只有这一个：待机唤醒词列表要到 Batch 3 才进设置，那时这里换成
/// `CallSettings.wakeWords`，页面结构不用动。
const _wakeWords = ['搭档'];

class VoiceprintPage extends ConsumerStatefulWidget {
  const VoiceprintPage({super.key});

  @override
  ConsumerState<VoiceprintPage> createState() => _VoiceprintPageState();
}

class _VoiceprintPageState extends ConsumerState<VoiceprintPage> {
  /// 唤醒词样本：唤醒词列表 × [_wakeRepeats]。唤醒词很短，分数天生偏低，
  /// 所以单独存一组、单独比。
  final List<Float32List?> _wakeSamples = [
    for (final _ in _wakeWords)
      for (var r = 0; r < _wakeRepeats; r++) null,
  ];

  /// 日常短话样本，可有可无；有它，唤醒后能更高分地直通。
  final List<Float32List?> _chatSamples = [for (final _ in _chatPrompts) null];

  /// 正在录哪一格：`wake:2` / `chat:1`。
  String? _recordingSlot;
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

  bool get _hasAnySample =>
      _wakeSamples.any((s) => s != null) || _chatSamples.any((s) => s != null);

  /// 唤醒词的哪个下标（第几个词）与第几遍。
  ({int word, int repeat}) _wakeSlot(int index) =>
      (word: index ~/ _wakeRepeats, repeat: index % _wakeRepeats);

  Future<void> _startRecord({String? slot, bool verify = false}) async {
    if (_busy || _recordingSlot != null || _verifyingSample) return;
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
      _recordingSlot = slot;
      _verifyingSample = verify;
      _level = 0;
      _notice = null;
      if (verify) _verifyResult = null;
    });
    // 通话同通道（Batch 2 §6.1 / §6.4）：录入和「验证一下是不是我」都走通话那条
    // 录音链路 —— 同一套音频模式、外放路由与回声消除。声纹分数是在这条链路上
    // 产生的，就只能在这条链路上比。
    await startCallChannelRecording(bridge, maxSeconds: 8);
  }

  Future<void> _stopRecord() async {
    final slot = _recordingSlot;
    final verify = _verifyingSample;
    if (slot == null && !verify) return;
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
        final sensitivity = ref.read(callSettingsProvider).voiceprintSensitivity;
        final (:match, :mode) = await controller.verifyAutoWav(wav, sensitivity: sensitivity);
        if (!mounted) return;
        final modeLabel = mode == VoiceprintVerifyMode.wake ? '唤醒词短句' : '日常短话';
        final detail = match.score == null ? '' : '（匹配度 ${(match.score! * 100).round()}% · $modeLabel）';
        setState(() {
          _verifyResult = switch (match.kind) {
            SpeakerMatchKind.owner => '识别结果：机主本人$detail',
            SpeakerMatchKind.uncertain => '识别结果：不确定$detail，建议在安静环境重录',
            SpeakerMatchKind.stranger => '识别结果：非机主旁人$detail',
            SpeakerMatchKind.skipped => '声音太短（不到 0.35 秒）或模型未就绪，请靠近手机再试一次',
          };
        });
        return;
      }
      if (slot == null) return;
      if (slot == 'append:chat') {
        final embedding = await controller.extractSampleFromWav(wav, short: false);
        if (!mounted) return;
        if (embedding == null) {
          setState(() => _notice = '这句话太短或声音太轻，请完整说一句 1 秒以上的话');
          return;
        }
        final count = await controller.appendChatSample(
          embedding,
          sensitivity: ref.read(callSettingsProvider).voiceprintSensitivity,
        );
        if (!mounted) return;
        setState(() => _notice = '已追加环境样本（当前日常样本共 ${count ?? 1} 条），下一通通话自动生效');
        return;
      }
      final isWake = slot.startsWith('wake:');
      final index = int.parse(slot.split(':').last);
      final embedding = await controller.extractSampleFromWav(wav, short: isWake);
      if (!mounted) return;
      if (embedding == null) {
        setState(() => _notice = isWake ? '没听清，请靠近手机把这个词再说一遍' : '这句话太短或声音太轻，请完整读完提示句子');
        return;
      }
      setState(() {
        if (isWake) {
          _wakeSamples[index] = embedding;
        } else {
          _chatSamples[index] = embedding;
        }
        _notice = null;
      });
      await _saveEnrollment();
    } catch (e) {
      if (mounted) setState(() => _notice = '处理失败：$e');
    } finally {
      if (mounted) {
        setState(() {
          _recordingSlot = null;
          _verifyingSample = false;
          _busy = false;
          _level = 0;
        });
      }
    }
  }

  /// 两组样本各存各的：唤醒词一组、日常短话一组；哪组还没录就留空。
  Future<void> _saveEnrollment() async {
    final controller = ref.read(voiceprintProvider.notifier);
    final wake = [for (final s in _wakeSamples) ?s];
    final chat = [for (final s in _chatSamples) ?s];
    if (wake.isEmpty && chat.isEmpty) return;
    await controller.saveEnrollment(
      chat,
      wakeSamples: wake,
      sensitivity: ref.read(callSettingsProvider).voiceprintSensitivity,
    );
    if (!mounted) return;
    final parts = <String>[
      if (wake.isNotEmpty) '唤醒词 ${wake.length}/${_wakeSamples.length} 遍',
      if (chat.isNotEmpty) '日常短话 ${chat.length}/${_chatSamples.length} 句',
    ];
    setState(() => _notice = '已保存（${parts.join('、')}），下一通通话自动生效');
  }

  Future<void> _setSensitivity(VoiceprintSensitivity value) async {
    final calls = ref.read(callSettingsProvider.notifier);
    await calls.edit((saved) => saved.copyWith(voiceprintSensitivity: value));
    if (!mounted) return;
    await ref.read(voiceprintProvider.notifier).setSensitivity(value);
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
        if (vp.modelReady) ...[
          SettingsSection(
            title: '声纹灵敏度',
            footer: const Text('宽松更容易认成机主，严格更挑；换档对下一句立即生效，不用重录。'),
            children: [
              SettingsTile(
                key: const ValueKey('voiceprint-sensitivity'),
                title: '灵敏档位',
                value: SegmentedButton<VoiceprintSensitivity>(
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(value: VoiceprintSensitivity.loose, label: Text('宽松')),
                    ButtonSegment(value: VoiceprintSensitivity.balanced, label: Text('适中')),
                    ButtonSegment(value: VoiceprintSensitivity.strict, label: Text('严格')),
                  ],
                  selected: {call.voiceprintSensitivity},
                  onSelectionChanged: (values) => unawaited(_setSensitivity(values.first)),
                ),
              ),
            ],
          ),
          SettingsSection(
            title: '① 唤醒词同通道录入',
            footer: _notice != null
                ? Text(_notice!, style: TextStyle(color: theme.colorScheme.primary))
                : inCall
                ? Text('当前正在通话中，请先挂断通话后再录音录入声纹', style: TextStyle(color: theme.colorScheme.error))
                : const Text('每个词录 3 遍：一遍靠近手机，两遍把手机放在桌上正常说话。'),
            children: [
              if (vp.enrolled)
                SettingsTile(
                  title: '当前声纹状态',
                  value: Text(
                    vp.profile == null
                        ? '已录入'
                        : '已录入（唤醒词 ${vp.profile!.wakeSamples.length} 条 · 日常 ${vp.profile!.chatSamples.length} 条${vp.profile!.adaptiveSamples.isNotEmpty ? ' · 自适应 ${vp.profile!.adaptiveSamples.length} 条' : ''}）',
                  ),
                ),
              if (_hasAnySample || vp.enrolled)
                SettingsTile(
                  key: const ValueKey('voiceprint-verify-test'),
                  title: _verifyingSample ? '正在录音…点击「说完了」' : '验证一下是不是我',
                  subtitle: _verifyResult ?? '说一声唤醒词或一句日常话，按说话长短自动测试真实匹配度',
                  onTap: inCall || _busy
                      ? null
                      : _verifyingSample
                      ? () => unawaited(_stopRecord())
                      : () => unawaited(_startRecord(verify: true)),
                ),
              if (_hasAnySample || vp.enrolled)
                SettingsTile(
                  key: const ValueKey('voiceprint-clear'),
                  title: '清除已录入声纹',
                  onTap: () {
                    setState(() {
                      for (var i = 0; i < _wakeSamples.length; i++) {
                        _wakeSamples[i] = null;
                      }
                      for (var i = 0; i < _chatSamples.length; i++) {
                        _chatSamples[i] = null;
                      }
                      _verifyResult = null;
                      _notice = '已清除机主声纹';
                    });
                    unawaited(ref.read(voiceprintProvider.notifier).clearEnrollment());
                  },
                ),
              for (var i = 0; i < _wakeSamples.length; i++)
                SettingsTile(
                  key: ValueKey('voiceprint-wake-$i'),
                  title: '第 ${i + 1} 条：「${_wakeWords[_wakeSlot(i).word]}」第 ${_wakeSlot(i).repeat + 1} 遍',
                  subtitle: _recordingSlot == 'wake:$i'
                      ? '正在录音（音量 ${(_level * 100).round()}%），念完后点右侧「说完了」'
                      : _wakeSamples[i] != null
                      ? '已录入（点击可重录）'
                      : '点击开始录音',
                  value: Text(_recordingSlot == 'wake:$i' ? '说完了' : (_wakeSamples[i] != null ? '已录' : '录音')),
                  onTap: inCall || _busy
                      ? null
                      : _recordingSlot == 'wake:$i'
                      ? () => unawaited(_stopRecord())
                      : () => unawaited(_startRecord(slot: 'wake:$i')),
                ),
            ],
          ),
          SettingsSection(
            title: '② 日常对话短句（可选）',
            footer: const Text('录了它们，唤醒后说话更高分，能跳过慢通道直接回答。'),
            children: [
              for (var i = 0; i < _chatSamples.length; i++)
                SettingsTile(
                  key: ValueKey('voiceprint-chat-$i'),
                  title: '第 ${i + 1}/${_chatSamples.length} 句：${_chatPrompts[i]}',
                  subtitle: _recordingSlot == 'chat:$i'
                      ? '正在录音（音量 ${(_level * 100).round()}%），读完后点右侧「说完了」'
                      : _chatSamples[i] != null
                      ? '已录入（点击可重录）'
                      : '点击开始录音',
                  value: Text(_recordingSlot == 'chat:$i' ? '说完了' : (_chatSamples[i] != null ? '已录' : '录音')),
                  onTap: inCall || _busy
                      ? null
                      : _recordingSlot == 'chat:$i'
                      ? () => unawaited(_stopRecord())
                      : () => unawaited(_startRecord(slot: 'chat:$i')),
                ),
              if (vp.enrolled)
                SettingsTile(
                  key: const ValueKey('voiceprint-append-env'),
                  title: _recordingSlot == 'append:chat' ? '正在录音…点击「说完了」' : '追加一条当前环境样本',
                  subtitle: _recordingSlot == 'append:chat'
                      ? '正在录音（音量 ${(_level * 100).round()}%），说完后点右侧「说完了」'
                      : '在嘈杂或远距离环境补录一句（不覆盖旧样本，最多 12 条）',
                  value: Text(_recordingSlot == 'append:chat' ? '说完了' : '追加'),
                  onTap: inCall || _busy
                      ? null
                      : _recordingSlot == 'append:chat'
                      ? () => unawaited(_stopRecord())
                      : () => unawaited(_startRecord(slot: 'append:chat')),
                ),
            ],
          ),
        ],
      ],
    );
  }
}
