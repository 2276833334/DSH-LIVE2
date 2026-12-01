// 三期（插话打断的第二版）的参数：一处可注入的对象，通话按它判断。
//
// Everything here is a value: a call is handed one [VoiceTuning] and judges by
// it — the deadline after which talking on past her counts as taking the turn
// ([confirmAfter]), how many live code points already make words count before
// the recognizer answers ([liveRunes]), and the word lists themselves.
//
// With [enabled] false the call judges as phase 2 does: [active] answers the
// defaults, so custom values written into a tuning that is off change nothing.
//
// The pause tiers and the ducked volume are the native side's own numbers
// (nativemedia/TurnPause.kt: doneMs/forceMs/hangoverMs; PcmStream.DUCKED),
// kept here as the baseline phase 3 measures against. Nothing reads them: the
// pause is still the call setting's (通话设置 → 停顿多久算说完) and the ducking
// is still the native stream's, so they claim no wiring of their own.

import 'package:flutter/foundation.dart';

/// One pause tier, as the native side cuts utterances into turns
/// (TurnPause.kt): quiet before the turn model's "done" is believed, quiet
/// that ends the turn whatever the model says, and quiet that ends it without
/// the model at all.
@immutable
class CallPauseTuning {
  const CallPauseTuning(this.name, {required this.done, required this.force, required this.hangover});

  /// 快, 正常, 耐心 — the call setting's three names.
  final String name;

  /// Quiet before the turn model's "done" is believed.
  final Duration done;

  /// Quiet that ends the turn whatever the model says.
  final Duration force;

  /// Without the turn model (energy gate, or its check failed): quiet that ends the turn.
  final Duration hangover;

  /// 快: how calls were before the pause was a choice.
  static const quick = CallPauseTuning(
    'quick',
    done: Duration(milliseconds: 200),
    force: Duration(milliseconds: 1200),
    hangover: Duration(milliseconds: 650),
  );

  /// 正常: the default.
  static const normal = CallPauseTuning(
    'normal',
    done: Duration(milliseconds: 600),
    force: Duration(milliseconds: 1600),
    hangover: Duration(milliseconds: 950),
  );

  /// 耐心.
  static const patient = CallPauseTuning(
    'patient',
    done: Duration(milliseconds: 1200),
    force: Duration(milliseconds: 2600),
    hangover: Duration(milliseconds: 1400),
  );
}

/// Agreement or a sound: she goes on. Phase 2's list, unchanged.
const _backchannelWords = [
  '嗯哼', '嗯', '哦', '噢', '喔', '啊', '呃', '对', '是的', '是', '好的', '好', '行', '明白', '了解', '可以', '没错', //
  'mhm', 'mmhmm', 'uhhuh', 'okay', 'ok', 'yeah', 'yes', 'yep', 'right', 'sure', 'got it', 'gotit', 'i see', 'isee',
];

/// "Stop": she stops, and nothing is sent. Phase 2's list, unchanged.
const _stopWords = [
  '停', '停下', '停一下', '先停', '先停一下', '等一下', '等等', '等会', '等会儿', '别说了', '不用说了', '打住', '好了好了', //
  'stop', 'wait', 'hold on', 'holdon',
];

// 别念了、停止播报: stop the reading, not the turn. Kept apart from the stop
// words, which end the turn and send nothing. Phase 2's list, unchanged.
const _hushWords = ['别念了', '停止播报', 'stop reading', 'stopreading', 'stop narrating', 'stopnarrating'];

// 查到哪了 / 进行到哪了: progress of the phone task the call follows. Phase 2's
// list, unchanged.
const _progressWords = [
  '查到哪了', '查得怎么样', '查到哪儿了', '进行到哪了', '做到哪了', '进展怎么样', '现在什么进度', '什么进度', //
  'where is it', 'how is it going', 'any progress',
];

// 别做了 / 取消任务: stop the phone task itself.
const _cancelTaskWords = [
  '别做了', '不用做了', '别查了', '不用查了', '不查了', '别搜了', '不用搜了', '停止查询', '停掉查询', '先别查了', '别管了', //
  '取消任务', '取消这个任务', '停下这个任务', '把它停了', '停掉这个任务', //
  'cancel the task', 'stop the task', 'cancel it',
];

/// How a call judges what was said over her, and how long it waits: the
/// parameters phase 3 makes injectable. [const VoiceTuning] is phase 2's
/// behaviour exactly, with [enabled] false.
@immutable
class VoiceTuning {
  const VoiceTuning({
    this.enabled = false,
    this.fastSlowGate = false,
    this.voiceprintGuard = false,
    this.confirmAfter = const Duration(milliseconds: 1600),
    this.liveRunes = 4,
    this.backchannel = _backchannelWords,
    this.stop = _stopWords,
    this.hush = _hushWords,
    this.progress = _progressWords,
    this.cancelTask = _cancelTaskWords,
    this.pauses = const [CallPauseTuning.quick, CallPauseTuning.normal, CallPauseTuning.patient],
    this.duckedVolume = 0.25,
    this.wakeWords = const ['搭档', 'ライバル'],
    this.wakeReplyText = '在呢',
    this.autoStandbySeconds = 30,
  });

  /// Whether the call consumes the values below. Off: [active] answers the
  /// defaults, so this tuning changes nothing about a call.
  final bool enabled;

  /// Fast/slow dual-channel barge-in gate:
  /// - Fast channel (live captions): only explicit emergency stop / hush / active-task cancel stops playback.
  /// - Slow channel (DeepSeek): full utterance is judged against context before cutting in.
  final bool fastSlowGate;

  /// On-device owner voiceprint verification to filter bystander speech.
  final bool voiceprintGuard;

  /// Talking on over her this long is taking the turn, whatever the words
  /// (1.6 s: phase 2's [VoiceCallController.confirmAfter] default).
  final Duration confirmAfter;

  /// Live code points (Unicode runes) of words heard over her that already
  /// count before the recognizer's answer: 4 was phase 2's own count.
  final int liveRunes;

  /// Agreement or a sound: she goes on (嗯、对、好的).
  final List<String> backchannel;

  /// "Stop": she stops, and nothing is sent (停、等一下).
  final List<String> stop;

  /// Stop the reading only: 别念了、停止播报 — the turn goes on behind her.
  final List<String> hush;

  /// Progress of the phone task the call follows: 查到哪了.
  final List<String> progress;

  /// Stop the phone task itself: 别做了、取消任务.
  final List<String> cancelTask;

  /// The native pause tiers, 快/正常/耐心. Baseline metadata: the microphone's
  /// pause still comes from the call setting.
  final List<CallPauseTuning> pauses;

  /// How far her voice is turned down while the person is over it (the native
  /// stream's 0.25). Baseline metadata: the ducking stays native.
  final double duckedVolume;

  /// 唤醒词（Batch 3 §7.1）：待机时只有这些词能把她叫醒。中英日都行。
  final List<String> wakeWords;

  /// 被唤醒时说的那一句。
  final String wakeReplyText;

  /// 安静多久自动进待机；0 表示不自动待机。
  final int autoStandbySeconds;

  /// What a call judges by: this tuning when it is on, phase 2's defaults when
  /// it is off (so a custom value in an off tuning changes nothing).
  VoiceTuning get active => enabled ? this : const VoiceTuning();
}
