import 'dart:async';

import 'package:dsh_app/speech/call/browser_call_task.dart';
import 'package:dsh_app/speech/call/voice_call.dart';
import 'package:dsh_app/speech/call/voice_tuning.dart';
import 'package:dsh_app/speech/call/voice_turn_judge.dart';
import 'package:dsh_app/speech/deepseek_speech.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_out.dart';
import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'speech_fakes.dart';

/// A conversation that also follows one phone task: what was said to the task
/// is answered here, and the task's own words arrive on its stream.
class _TaskConversation extends FakeConversation implements CallTaskSource, CallTaskRunner {
  bool cancellingNow = false;
  final askedTask = <String>[];
  String? answer = '任务还在跑，还没有具体步骤。';
  final _said = StreamController<String>.broadcast(sync: true);

  void word(String text) => _said.add(text);

  @override
  CallTaskRunner get tasks => this;

  @override
  bool handles(String text) => text.contains('夸克') || text == '查到哪了' || text == '别做了';

  @override
  Future<String?> take(String text) async {
    askedTask.add(text);
    return answer;
  }

  @override
  Stream<String> get announcements => _said.stream;

  @override
  bool get cancelling => cancellingNow;

  @override
  String? get status => cancellingNow ? '正在取消，等手机确认任务停下来。' : null;
}

class _TaskRig {
  _TaskRig() {
    call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => cloud,
      voice: () {
        final out = FakeOut();
        outs.add(out);
        return out;
      },
      choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
      confirmAfter: const Duration(milliseconds: 60),
      cueAfter: const Duration(milliseconds: 40),
    );
  }

  final audio = FakeAudio();
  final cloud = FakeCloud();
  final conversation = _TaskConversation();
  final outs = <FakeOut>[];
  late final VoiceCallController call;

  static final second = Uint8List(44 + 32000);

  Future<void> say(String text) async {
    cloud.text = text;
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(second, const Duration(seconds: 1)));
    await pumpEventQueue();
  }
}

class _Rig {
  _Rig({
    FakeCloud? cloud,
    bool noRecognizer = false,
    CallStart start = CallStart.ok,
    bool bargeIn = true,
    Duration confirmAfter = const Duration(milliseconds: 60),
    Duration cueAfter = const Duration(milliseconds: 40),
    // 快: the timings these tests were written for.
    CallPause pause = CallPause.quick,
  }) : audio = FakeAudio(start: start),
       cloud = cloud ?? FakeCloud() {
    call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => noRecognizer ? null : (pick != null ? await pick!() : (next ?? this.cloud)),
      voice: () {
        final out = FakeOut();
        outs.add(out);
        return out;
      },
      choices: () async => (bargeIn: bargeIn, speaker: true, spokenHint: '（语音通话）', pause: pause),
      cutNote: (heard) => '（被打断在：$heard）',
      thinkingCue: () async => cues++,
      confirmAfter: confirmAfter,
      cueAfter: cueAfter,
    );
  }

  final FakeAudio audio;
  final FakeCloud cloud;

  /// What the recognition setting names now, when changed during the call.
  FakeCloud? next;

  /// Or, answered later: the recognizer as the provider would find it.
  Future<FakeCloud> Function()? pick;
  final conversation = FakeConversation();
  final outs = <FakeOut>[];
  int cues = 0;
  late final VoiceCallController call;

  static final second = Uint8List(44 + 32000);

  Future<void> say() async {
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(second, const Duration(seconds: 1)));
    await pumpEventQueue();
  }
}

/// 三期: the same task conversation, also offering what it already answers as
/// state — the progress lines and the engine's going away and coming back.
class _ProgressConversation extends _TaskConversation implements CallTaskProgress {
  bool observing = false;
  final observes = <bool>[];
  final _progress = StreamController<String>.broadcast(sync: true);
  final _link = StreamController<String>.broadcast(sync: true);

  void state(String text) => _progress.add(text);

  void linkWord(String text) => _link.add(text);

  @override
  void observeProgress(bool on) {
    observing = on;
    observes.add(on);
  }

  @override
  Stream<String> get progress => _progress.stream;

  @override
  Stream<String> get link => _link.stream;
}

/// 四期: the same task, also handing over where it is as a read-only value —
/// what the call page shows, apart from anything said.
class _StateConversation extends _TaskConversation implements CallTaskProgress, CallTaskStateSource {
  final _taskStates = ValueNotifier<CallTaskState?>(null);
  final observes = <bool>[];

  @override
  void observeProgress(bool on) => observes.add(on);

  @override
  Stream<String> get progress => const Stream<String>.empty();

  @override
  Stream<String> get link => const Stream<String>.empty();

  void state(CallTaskState? next) => _taskStates.value = next;

  @override
  CallTaskState? get taskState => _taskStates.value;

  @override
  ValueListenable<CallTaskState?> get taskStates => _taskStates;

  @override
  void dispose() {
    _taskStates.dispose();
    super.dispose();
  }
}

/// 三期: a call over [_ProgressConversation], judging by [tuning].
class _ProgressRig {
  _ProgressRig({bool enabled = true, VoiceTuning? tuning}) {
    call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => cloud,
      voice: () {
        final out = FakeOut();
        outs.add(out);
        return out;
      },
      choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
      confirmAfter: const Duration(milliseconds: 60),
      cueAfter: const Duration(milliseconds: 40),
      tuning: tuning ?? VoiceTuning(enabled: enabled),
    );
  }

  final audio = FakeAudio();
  final cloud = FakeCloud();
  final conversation = _ProgressConversation();
  final outs = <FakeOut>[];
  late final VoiceCallController call;

  static final second = Uint8List(44 + 32000);

  Future<void> say(String text) async {
    cloud.text = text;
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(second, const Duration(seconds: 1)));
    await pumpEventQueue();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('persistent call stages contain no transcript, reply or audio content', () async {
    const channel = MethodChannel('dsh/diagnostics');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final records = <Map<Object?, Object?>>[];
    final writes = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'recordVoiceStage');
      records.add(call.arguments as Map<Object?, Object?>);
      return writes.future;
    });
    addTearDown(() {
      if (!writes.isCompleted) writes.complete();
      messenger.setMockMethodCallHandler(channel, null);
    });
    final rig = _Rig();
    rig.cloud.text = 'PRIVATE_TRANSCRIPT';
    await rig.call.start();
    await rig.say();
    rig.conversation.reply('PRIVATE_REPLY');
    rig.call.hangUp();
    await pumpEventQueue();
    final stages = records.map((row) => row['stage']).toList();
    expect(
      stages,
      containsAllInOrder([
        'call_started',
        'preparing',
        'capture_started',
        'listening',
        'utterance_ready',
        'recognizing',
        'recognized',
        'reply_received',
        'call_ended',
      ]),
    );
    for (final record in records) {
      expect(record.keys.every((key) => const ['stage', 'backend', 'code'].contains(key)), true);
      expect(record.toString(), isNot(contains('PRIVATE_')));
    }
    rig.call.dispose();
  });

  test('a turn: heard, sent with the hint once, the reply read as it grows', () async {
    final rig = _Rig();
    await rig.call.start();
    expect(rig.call.phase, CallPhase.listening);
    expect(rig.audio.calls, contains('callStart:bargeIn=true'));

    rig.audio.emit(const SpeechStart(over: false));
    expect(rig.call.phase, CallPhase.hearing);
    rig.audio.emit(Utterance(_Rig.second, const Duration(seconds: 1)));
    await pumpEventQueue();
    expect(rig.call.phase, CallPhase.thinking);
    expect(rig.call.heard, '今天天气怎么样');
    expect(rig.conversation.sent, ['（语音通话）\n今天天气怎么样']);

    rig.conversation.reply('北京晴，');
    expect(rig.outs, hasLength(1));
    rig.outs.single.emit(const SpeechOutStarted());
    expect(rig.call.phase, CallPhase.speaking);
    rig.conversation.reply('北京晴，最高二十度。');
    rig.conversation.reply('北京晴，最高二十度。', done: true);
    expect(rig.outs.single.added, ['北京晴，', '最高二十度。']);
    expect(rig.outs.single.finished, isTrue);
    rig.outs.single.emit(const SpeechOutDone());
    expect(rig.call.phase, CallPhase.listening);

    // The next message goes without the hint.
    rig.cloud.text = '那上海呢';
    await rig.say();
    expect(rig.conversation.sent.last, '那上海呢');
  });

  Future<_Rig> speaking({Duration confirmAfter = const Duration(milliseconds: 60)}) async {
    final rig = _Rig(confirmAfter: confirmAfter);
    await rig.call.start();
    await rig.say();
    rig.conversation.reply('好的，我来详细说一说。');
    rig.outs.single.emit(const SpeechOutStarted());
    rig.outs.single.heard = '好的，';
    return rig;
  }

  /// She is speaking on a voice that cannot be turned down (the system one).
  Future<_Rig> speakingNoDuck() async {
    final rig = await speaking();
    rig.outs.single.canDuck = false;
    return rig;
  }

  Future<void> over(_Rig rig, String said) async {
    rig.cloud.text = said;
    rig.audio.emit(const SpeechStart(over: true));
    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
    await pumpEventQueue();
  }

  test('agreement over her: she steps back, then carries on; nothing is sent', () async {
    final rig = await speaking();
    rig.audio.emit(const SpeechStart(over: true));
    expect(rig.outs.single.ducks, [true]);
    expect(rig.call.phase, CallPhase.speaking);
    rig.cloud.text = '嗯嗯，对';
    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
    await pumpEventQueue();
    expect(rig.outs.single.ducks, [true, false]);
    expect(rig.outs.single.stopped, isFalse);
    expect(rig.conversation.interrupts, 0);
    expect(rig.conversation.sent, hasLength(1));
    expect(rig.call.phase, CallPhase.speaking);
  });

  test('words over her: she stops, the turn too, and the next message says where she was cut off', () async {
    final rig = await speaking();
    await over(rig, '换个话题吧');
    expect(rig.outs.single.stopped, isTrue);
    expect(rig.conversation.interrupts, 1);
    expect(rig.conversation.sent.last, '（被打断在：好的，）\n换个话题吧');
  });

  test('the turns: what was said and her reply, cut where she stopped', () async {
    final rig = await speaking();
    expect(rig.call.turns.single.you, '今天天气怎么样');
    expect(rig.call.turns.single.her, '好的，我来详细说一说。');
    await over(rig, '我想问别的');
    expect(rig.call.turns.first.her, '好的，');
    expect(rig.call.turns.first.cut, isTrue);
    expect(rig.call.turns.last.you, '我想问别的');
    expect(rig.call.turns.last.her, isEmpty);
    rig.call.hangUp();
  });

  test('another recognition setting during the call takes the next sentence', () async {
    final rig = _Rig();
    await rig.call.start();
    final other = FakeCloud('换了识别方式');
    rig.next = other;
    await rig.call.refreshRecognizer();
    await rig.say();
    expect(other.heard, hasLength(1));
    expect(rig.cloud.heard, isEmpty);
    expect(rig.conversation.sent.last, endsWith('换了识别方式'));
    rig.call.hangUp();
  });

  test('two quick recognition changes: the later one stays, however the answers come back', () async {
    final rig = _Rig();
    await rig.call.start();
    final slow = Completer<void>();
    final first = FakeCloud('先选的');
    final second = FakeCloud('后选的');
    var calls = 0;
    rig.pick = () async {
      calls++;
      if (calls == 1) {
        await slow.future;
        return first;
      }
      return second;
    };
    final earlier = rig.call.refreshRecognizer();
    await rig.call.refreshRecognizer();
    slow.complete();
    await earlier;
    await rig.say();
    expect(second.heard, hasLength(1));
    expect(first.heard, isEmpty);
    rig.call.hangUp();
  });

  test('a recognition change while the call starts: the latest is used from the first sentence', () async {
    final rig = _Rig();
    final slow = Completer<void>();
    final first = FakeCloud('先选的');
    final second = FakeCloud('后选的');
    var calls = 0;
    rig.pick = () async {
      calls++;
      if (calls == 1) {
        await slow.future;
        return first;
      }
      return second;
    };
    final starting = rig.call.start();
    await pumpEventQueue();
    await rig.call.refreshRecognizer();
    slow.complete();
    await starting;
    await rig.say();
    expect(second.heard, hasLength(1));
    expect(first.heard, isEmpty);
    rig.call.hangUp();
  });

  test('停 over her: she stops and nothing is sent; the next message still says where', () async {
    final rig = await speaking();
    await over(rig, '等一下！');
    expect(rig.outs.single.stopped, isTrue);
    expect(rig.conversation.interrupts, 1);
    expect(rig.conversation.sent, hasLength(1));
    expect(rig.call.phase, CallPhase.listening);
    // What she was still writing is no longer read.
    rig.conversation.reply('好的，我来详细说一说。第一点', done: true);
    expect(rig.outs, hasLength(1));

    rig.cloud.text = '我想问别的';
    await rig.say();
    expect(rig.conversation.sent.last, '（被打断在：好的，）\n我想问别的');
  });

  test('别念了 over her: only the reading stops; the turn goes on and nothing is sent', () async {
    final rig = await speaking();
    await over(rig, '别念了');
    expect(rig.outs.single.stopped, isTrue);
    expect(rig.conversation.interrupts, 0);
    expect(rig.conversation.sent, hasLength(1));
    expect(rig.call.phase, CallPhase.listening);
    // Nothing of the turn was added to the call.
    expect(rig.call.turns.single.you, '今天天气怎么样');
    expect(rig.call.turns.single.cut, isFalse);

    // What she was still writing is not read either.
    rig.conversation.reply('好的，我来详细说一说。第一点', done: true);
    expect(rig.outs, hasLength(1));
    expect(rig.call.phase, CallPhase.listening);

    // The next sentence is heard as usual, with no note about a cut.
    rig.cloud.text = '我想问别的';
    await rig.say();
    expect(rig.conversation.sent.last, '我想问别的');
    expect(rig.conversation.interrupts, 0);
  });

  test('停止播报 seen live over her takes no turn; the recognized words stop only the reading', () async {
    final rig = await speaking();
    rig.audio.emit(const SpeechStart(over: true));
    rig.call.live('停止播报');
    expect(rig.outs.single.stopped, isFalse);
    expect(rig.call.phase, CallPhase.speaking);
    rig.cloud.text = '停止播报';
    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
    await pumpEventQueue();
    expect(rig.outs.single.stopped, isTrue);
    expect(rig.conversation.interrupts, 0);
    expect(rig.conversation.sent, hasLength(1));
    expect(rig.call.phase, CallPhase.listening);
  });

  test('停止播报 while the answer is still being made out: it is not read, not sent either', () async {
    final rig = await speaking();
    final gate = Completer<void>();
    rig.cloud.wait = gate.future;
    rig.cloud.text = '停止播报';
    rig.audio.emit(const SpeechStart(over: true));
    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
    // The reading happens to end while they are still being made out.
    rig.conversation.reply('好的，我来详细说一说。', done: true);
    rig.outs.single.emit(const SpeechOutDone());
    expect(rig.call.phase, CallPhase.listening);
    gate.complete();
    await pumpEventQueue();
    expect(rig.conversation.interrupts, 0);
    expect(rig.conversation.sent, hasLength(1));
    expect(rig.call.turns, hasLength(1));
    expect(rig.call.phase, CallPhase.listening);
    rig.cloud.wait = null;
  });

  test('talking on over her stops the reading at once; the words end the turn when they are made out', () async {
    // Long enough that a busy machine cannot reach it before the first check.
    final rig = await speaking(confirmAfter: const Duration(milliseconds: 500));
    rig.audio.emit(const SpeechStart(over: true));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(rig.outs.single.stopped, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(rig.outs.single.stopped, isTrue);
    // Only the recognized words can say it was not 别念了: the turn waits for them.
    expect(rig.conversation.interrupts, 0);
    expect(rig.call.phase, CallPhase.hearing);

    rig.cloud.text = '换个话题吧';
    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
    await pumpEventQueue();
    expect(rig.conversation.interrupts, 1);
    expect(rig.conversation.sent.last, '（被打断在：好的，）\n换个话题吧');
    rig.call.hangUp();
  });

  test('talking on past the deadline, then 别念了: the turn behind the reading is not touched', () async {
    final rig = await speaking(confirmAfter: const Duration(milliseconds: 100));
    rig.audio.emit(const SpeechStart(over: true));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(rig.outs.single.stopped, isTrue);
    expect(rig.conversation.interrupts, 0);

    rig.cloud.text = '别念了';
    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
    await pumpEventQueue();
    expect(rig.conversation.interrupts, 0);
    expect(rig.conversation.sent, hasLength(1));
    expect(rig.call.turns, hasLength(1));
    expect(rig.call.turns.single.cut, isFalse);
    expect(rig.call.phase, CallPhase.listening);
    rig.call.hangUp();
  });

  test('a voice that cannot be ducked: the reading stops at once, the turn only when the words are known', () async {
    final rig = await speakingNoDuck();
    rig.audio.emit(const SpeechStart(over: true));
    expect(rig.outs.single.stopped, isTrue);
    // Stopped, not ended: [stopReading] has not had its say yet.
    expect(rig.conversation.interrupts, 0);
    expect(rig.call.phase, CallPhase.hearing);

    rig.cloud.text = '别念了';
    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
    await pumpEventQueue();
    expect(rig.conversation.interrupts, 0);
    expect(rig.conversation.sent, hasLength(1));
    expect(rig.call.phase, CallPhase.listening);
  });

  test('a voice that cannot be ducked, ordinary words: the turn is ended once they are made out', () async {
    final rig = await speakingNoDuck();
    rig.audio.emit(const SpeechStart(over: true));
    expect(rig.outs.single.stopped, isTrue);
    expect(rig.conversation.interrupts, 0);

    rig.cloud.text = '我想问别的';
    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
    await pumpEventQueue();
    expect(rig.conversation.interrupts, 1);
    expect(rig.conversation.sent.last, '（被打断在：好的，）\n我想问别的');
    rig.call.hangUp();
  });

  test('what of the reply comes while the reading is stopped for the words is not read', () async {
    final rig = await speakingNoDuck();
    rig.audio.emit(const SpeechStart(over: true));
    expect(rig.outs, hasLength(1));
    final read = List.of(rig.outs.single.added);

    // Still arriving while the words are being made out: none of it is read.
    rig.conversation.reply('好的，我来详细说一说。第一点，');
    expect(rig.outs.single.added, read);

    // 别念了: and none of it is read after either.
    rig.cloud.text = '别念了';
    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
    await pumpEventQueue();
    rig.conversation.reply('好的，我来详细说一说。第一点，第二点。', done: true);
    expect(rig.outs.single.added, read);
    expect(rig.conversation.interrupts, 0);
    expect(rig.call.phase, CallPhase.listening);
  });

  test('the words cannot be made out while the reading is stopped: she carries on, nothing is interrupted', () async {
    final rig = await speakingNoDuck();
    rig.cloud.fail = const DeepSeekSpeechError(DeepSeekSpeechFailure.insufficientBalance);
    rig.audio.emit(const SpeechStart(over: true));
    expect(rig.outs.single.stopped, isTrue);

    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
    await pumpEventQueue();
    expect(rig.conversation.interrupts, 0);
    expect(rig.conversation.sent, hasLength(1));
    expect(rig.call.error, isNull);
    expect(rig.call.phase, CallPhase.listening);
    rig.cloud.fail = null;
    rig.call.hangUp();
  });

  test('a slow answer gets the thinking cue once; a quick one none', () async {
    final rig = _Rig(cueAfter: const Duration(milliseconds: 400));
    await rig.call.start();
    await rig.say();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(rig.cues, 1);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(rig.cues, 1);

    rig.conversation.reply('好。', done: true);
    rig.outs.single
      ..emit(const SpeechOutStarted())
      ..emit(const SpeechOutDone());
    rig.cloud.text = '再说一个';
    await rig.say();
    rig.conversation.reply('行，');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(rig.cues, 1);
    rig.call.hangUp();
  });

  test('风格 A 字幕：说话中不显小耳朵草稿，大耳朵一回来立刻上屏干净字幕', () async {
    final rig = _Rig();
    await rig.call.start();
    rig.audio.emit(const SpeechStart(over: false));
    // 小耳朵边听边出的草稿不上屏：屏幕只显波形与状态文案。
    rig.call.live('今天');
    expect(rig.call.heard, isEmpty);
    rig.call.live('今天天气');
    expect(rig.call.heard, isEmpty, reason: '说话中不跳草稿字');

    // 整句到了也不用草稿占位：等大耳朵的干净结果。
    rig.cloud.text = '今天天气怎么样';
    rig.audio.emit(Utterance(_Rig.second, const Duration(seconds: 1)));
    expect(rig.call.heard, isEmpty, reason: '识别还没回来，屏幕不抢跑');
    await pumpEventQueue();
    expect(rig.call.heard, '今天天气怎么样');
    expect(rig.conversation.sent.single, endsWith('今天天气怎么样'));
  });

  test('over her, a few live words stop the reading at once; agreement does not', () async {
    final rig = await speaking();
    rig.audio.emit(const SpeechStart(over: true));
    rig.call.live('嗯嗯');
    expect(rig.outs.single.stopped, isFalse);
    rig.call.live('换个话题');
    expect(rig.outs.single.stopped, isTrue);
    // The live words are not the recognized ones: the turn waits for those.
    expect(rig.conversation.interrupts, 0);
    expect(rig.call.phase, CallPhase.hearing);

    rig.cloud.text = '换个话题';
    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
    await pumpEventQueue();
    expect(rig.conversation.interrupts, 1);
    expect(rig.conversation.sent.last, endsWith('换个话题'));
    rig.call.hangUp();
  });

  test('the caption follows her voice; all of it once she is skipped', () async {
    final rig = await speaking();
    expect(rig.call.caption, '');
    rig.outs.single.emit(const SpeechOutLevel(0.4));
    expect(rig.call.caption, '好的，');
    rig.call.skip();
    expect(rig.call.caption, '好的，我来详细说一说。');
  });

  test('a knock is not a sentence', () async {
    final rig = _Rig();
    await rig.call.start();
    rig.audio.emit(const SpeechStart(over: false));
    rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 200)));
    await pumpEventQueue();
    expect(rig.cloud.heard, isEmpty);
    expect(rig.call.phase, CallPhase.listening);
  });

  test('nothing recognized: back to listening, nothing sent', () async {
    final rig = _Rig(cloud: FakeCloud(''));
    await rig.call.start();
    await rig.say();
    expect(rig.conversation.sent, isEmpty);
    expect(rig.call.phase, CallPhase.listening);
  });

  test('recognition fails: the call goes on and says why', () async {
    final cloud = FakeCloud()..fail = const DeepSeekSpeechError(DeepSeekSpeechFailure.insufficientBalance);
    final rig = _Rig(cloud: cloud);
    await rig.call.start();
    await rig.say();
    expect(rig.call.phase, CallPhase.listening);
    expect(rig.call.error, isA<DeepSeekSpeechError>());
  });

  test('a reply with nothing to say (tools only) returns to listening', () async {
    final rig = _Rig();
    await rig.call.start();
    await rig.say();
    rig.conversation.reply('', done: true);
    expect(rig.outs, isEmpty);
    expect(rig.call.phase, CallPhase.listening);
  });

  test('no recognizer, no permission: it ends and says so', () async {
    final none = _Rig(noRecognizer: true);
    await none.call.start();
    expect(none.call.phase, CallPhase.ended);
    expect(none.call.ended, CallEnd.noRecognizer);
    expect(none.audio.calls, isNot(contains('callStart:bargeIn=true')));

    final denied = _Rig(start: CallStart.permission);
    await denied.call.start();
    expect(denied.call.ended, CallEnd.permission);
  });

  test('mute, loudspeaker and hang up reach the native side', () async {
    final rig = _Rig(bargeIn: false);
    await rig.call.start();
    expect(rig.audio.calls, contains('callStart:bargeIn=false'));
    rig.call.setMuted(true);
    expect(rig.call.muted, isTrue);
    await rig.call.setSpeaker(false);
    expect(rig.call.speaker, isFalse);
    rig.call.hangUp();
    expect(rig.call.phase, CallPhase.ended);
    expect(rig.audio.calls, containsAllInOrder(['mute:true', 'speaker:false', 'callStop']));
  });

  test('停顿多久算说完: the chosen one opens the call; a change reaches the microphone at once', () async {
    final rig = _Rig(pause: CallPause.normal);
    await rig.call.start();
    expect(rig.audio.calls, contains('callStart:pause=normal'));
    rig.call.setPause(CallPause.patient);
    rig.call.setPause(CallPause.patient);
    expect(rig.audio.calls.where((c) => c.startsWith('callPause:')), ['callPause:patient']);
    rig.call.hangUp();
    rig.call.setPause(CallPause.quick);
    expect(rig.audio.calls.where((c) => c.startsWith('callPause:')), ['callPause:patient']);
  });

  test('耐心: a short 嗯嗯 over her, arriving after the longer pause, does not stop her', () async {
    final rig = _Rig(confirmAfter: const Duration(milliseconds: 60), pause: CallPause.patient);
    await rig.call.start();
    await rig.say();
    rig.conversation.reply('一段很长的回答。');
    rig.outs.single.emit(const SpeechOutStarted());
    rig.audio.emit(const SpeechStart(over: true));
    // Past confirmAfter, within 耐心's extra second: still waiting for the words.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(rig.outs.single.stopped, isFalse);
    rig.cloud.text = '嗯嗯';
    rig.audio.emit(Utterance(_Rig.second, const Duration(seconds: 1)));
    await pumpEventQueue();
    expect(rig.outs.single.stopped, isFalse);
    expect(rig.call.phase, CallPhase.speaking);
    rig.call.hangUp();
  });

  test('changed to 耐心 while talking over her: the confirmation waits the longer pause too', () async {
    final rig = _Rig(confirmAfter: const Duration(milliseconds: 150));
    await rig.call.start();
    await rig.say();
    rig.conversation.reply('一段很长的回答。');
    rig.outs.single.emit(const SpeechOutStarted());
    rig.audio.emit(const SpeechStart(over: true));
    rig.call.setPause(CallPause.patient);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(rig.outs.single.stopped, isFalse);
    rig.call.hangUp();
  });

  test('skip: she stops, the call listens again', () async {
    final rig = _Rig();
    await rig.call.start();
    await rig.say();
    rig.conversation.reply('一段很长的回答。');
    rig.outs.single.emit(const SpeechOutStarted());
    rig.call.skip();
    expect(rig.outs.single.stopped, isTrue);
    expect(rig.call.phase, CallPhase.listening);
    expect(rig.conversation.interrupts, 0);
  });

  test('skip before she begins: none of this reply is read, it goes on in the conversation', () async {
    final rig = _Rig();
    await rig.call.start();
    await rig.say();
    rig.conversation.reply('北京晴，');
    expect(rig.call.phase, CallPhase.thinking);
    rig.call.skip();
    expect(rig.outs.single.stopped, isTrue);
    expect(rig.call.phase, CallPhase.listening);
    rig.conversation.reply('北京晴，最高二十度。', done: true);
    expect(rig.outs.single.added, ['北京晴，']);

    // Before any text: none comes to her voice either.
    await rig.say();
    rig.call.skip();
    rig.conversation.reply('好的。', done: true);
    expect(rig.outs, hasLength(1));
    expect(rig.call.phase, CallPhase.listening);
    expect(rig.conversation.interrupts, 0);
  });

  test('skip while what was said is still being made out: it is sent, its reply not read', () async {
    final rig = _Rig();
    await rig.call.start();
    final gate = Completer<void>();
    rig.cloud.wait = gate.future;
    await rig.say();
    expect(rig.call.phase, CallPhase.thinking);
    rig.call.skip();
    gate.complete();
    await pumpEventQueue();
    expect(rig.conversation.sent.single, endsWith('今天天气怎么样'));
    expect(rig.call.phase, CallPhase.listening);
    rig.conversation.reply('晴。', done: true);
    expect(rig.outs, isEmpty);
    expect(rig.call.phase, CallPhase.listening);

    // The next one is read again.
    rig.cloud.wait = null;
    await rig.say();
    rig.conversation.reply('好的。');
    expect(rig.outs, hasLength(1));
    rig.call.hangUp();
  });
  group('通话里的手机任务', () {
    test('a public-page request goes to the task, not to the chat, and is read in the call', () async {
      final rig = _TaskRig();
      await rig.call.start();
      await rig.say('打开夸克，查公开页面上的营业时间');
      expect(rig.conversation.askedTask, ['打开夸克，查公开页面上的营业时间']);
      expect(rig.conversation.sent, isEmpty, reason: 'nothing of the task goes to the chat');
      // Her answer is said, and kept as the task's own turn.
      expect(rig.outs, hasLength(1));
      expect(rig.outs.single.added.single, contains('还没有具体步骤'));
      expect(rig.outs.single.finished, isTrue);
      expect(rig.call.turns.single.you, '打开夸克，查公开页面上的营业时间');
      expect(rig.call.turns.single.her, contains('还没有具体步骤'));
      rig.outs.single.emit(const SpeechOutDone());
      expect(rig.call.phase, CallPhase.listening);
      rig.call.hangUp();
    });

    test('progress and 取消 are the task\'s words, and the chat never sees them', () async {
      final rig = _TaskRig();
      await rig.call.start();
      await rig.say('打开夸克，查公开页面上的营业时间');
      rig.outs.single.emit(const SpeechOutDone());
      rig.conversation.answer = '到目前为止：正在执行 phone_click。';
      await rig.say('查到哪了');
      expect(rig.conversation.askedTask.last, '查到哪了');
      expect(rig.outs.last.added.single, contains('phone_click'));
      rig.outs.last.emit(const SpeechOutDone());
      rig.conversation.answer = '正在取消。';
      await rig.say('别做了');
      expect(rig.conversation.askedTask.last, '别做了');
      expect(rig.conversation.sent, isEmpty);
      expect(rig.outs.last.added.single, '正在取消。');
      rig.call.hangUp();
    });

    test('what the task says by itself waits for her reply and is never mixed into it', () async {
      final rig = _TaskRig();
      await rig.call.start();
      await rig.say('今天天气怎么样');
      rig.conversation.reply('北京晴，');
      rig.outs.single.emit(const SpeechOutStarted());
      // The task ends while the reply is still being read.
      rig.conversation.word('任务做完了：营业到晚上十点。');
      expect(rig.outs.single.added, ['北京晴，'], reason: 'not read over her');
      expect(rig.call.reply, '北京晴，');
      rig.conversation.reply('北京晴，最高二十度。', done: true);
      rig.outs.single.emit(const SpeechOutDone());
      await pumpEventQueue();
      // Now it is said, as its own line.
      expect(rig.outs, hasLength(2));
      expect(rig.outs.last.added.single, contains('营业到晚上十点'));
      expect(rig.call.reply, contains('营业到晚上十点'));
      // Said under the exchange it belongs to, and her reply is not rewritten.
      expect(rig.call.turns, hasLength(1));
      expect(rig.call.turns.single.her, startsWith('北京晴，最高二十度。'));
      expect(rig.call.turns.single.her, contains('营业到晚上十点'));
      rig.call.hangUp();
    });

    test('a task word while her reply is being read: it stops, the chat turn goes on untouched', () async {
      final rig = _TaskRig();
      await rig.call.start();
      await rig.say('今天天气怎么样');
      rig.conversation.reply('北京晴，');
      rig.outs.single.emit(const SpeechOutStarted());
      await rig.say('查到哪了');
      // Hers stops; the chat turn is not interrupted.
      expect(rig.outs.first.stopped, isTrue);
      expect(rig.conversation.interrupts, 0);
      expect(rig.outs, hasLength(2));
      expect(rig.outs.last.added, contains('任务还在跑，还没有具体步骤。'));
      // What the chat reply still writes is not read over the task's answer.
      rig.conversation.reply('北京晴，最高二十度。', done: true);
      expect(rig.outs.last.added, hasLength(1));
      expect(rig.call.turns.first.her, '北京晴，');
      expect(rig.call.turns.last.you, '查到哪了');
      rig.call.hangUp();
    });

    test('正在取消 is there for the page while the task is being stopped', () async {
      final rig = _TaskRig();
      await rig.call.start();
      expect(rig.call.cancelling, isFalse);
      rig.conversation.cancellingNow = true;
      await rig.say('别做了');
      expect(rig.call.cancelling, isTrue);
      expect(rig.call.taskStatus, contains('正在取消'));
      rig.call.hangUp();
    });

    test('the call ending leaves no task line behind', () async {
      final rig = _TaskRig();
      await rig.call.start();
      await rig.say('今天天气怎么样');
      rig.conversation.reply('北京晴。');
      rig.outs.single.emit(const SpeechOutStarted());
      rig.conversation.word('任务做完了。');
      rig.call.hangUp();
      rig.outs.single.emit(const SpeechOutDone());
      await pumpEventQueue();
      expect(rig.outs, hasLength(1), reason: 'the call is over: nothing new is read');
    });
  });

  // 三期: 插话阈值和口令由一处可注入的配置决定。默认关，关时上面的二期行为一字不改；
  // 打开才消费自定义的阈值与口令。
  group('三期 · 插话阈值与口令来自配置', () {
    test('同一句话，两种阈值：短的提前停播，长的继续念', () async {
      // 四期口径：期限只属于「还听不到字」的那套模式（二期/开关关）。实时模式下
      // VAD 开口与无字超时都不许停播，所以这里比的是二期自己的期限。
      final quick = await _tunedSpeaking(const VoiceTuning(), confirmAfter: const Duration(milliseconds: 120));
      final slow = await _tunedSpeaking(const VoiceTuning(), confirmAfter: const Duration(milliseconds: 900));
      for (final rig in [quick, slow]) {
        rig.audio.emit(const SpeechStart(over: true));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(quick.outs.single.stopped, isTrue, reason: '过了 120 ms：先停播');
      expect(quick.call.phase, CallPhase.hearing);
      expect(slow.outs.single.stopped, isFalse, reason: '还没到 900 ms：仍在念');
      expect(slow.call.phase, CallPhase.speaking);

      // 同一句话落地：两边都结束这一轮，只是停播的时机不同。
      for (final rig in [quick, slow]) {
        rig.cloud.text = '换个话题吧';
        rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      }
      await pumpEventQueue();
      for (final rig in [quick, slow]) {
        expect(rig.conversation.interrupts, 1);
        expect(rig.conversation.sent.last, '换个话题吧');
      }
      quick.call.hangUp();
      slow.call.hangUp();
    });

    test('开关关时，自定义阈值与口令不改变二期行为', () async {
      const off = VoiceTuning(
        enabled: false,
        confirmAfter: Duration(milliseconds: 120),
        stop: ['收工'],
        backchannel: ['收到'],
      );
      final rig = await _tunedSpeaking(off);
      rig.audio.emit(const SpeechStart(over: true));
      // 120 ms 的自定义阈值不起作用：二期的 1.6 s 还没到。
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(rig.outs.single.stopped, isFalse, reason: '开关关：仍按 1.6 s');
      expect(rig.call.phase, CallPhase.speaking);

      // 自定义的「收到」不当成附和：二期没有这个词，就是插话。
      rig.cloud.text = '收到';
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.interrupts, 1);
      expect(rig.conversation.sent.last, '收到');
      rig.call.hangUp();
    });

    test('开关打开：自定义口令生效（收工 是停下，不发送）', () async {
      const on = VoiceTuning(enabled: true, stop: ['收工']);
      final rig = await _tunedSpeaking(on);
      rig.cloud.text = '收工';
      rig.audio.emit(const SpeechStart(over: true));
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.outs.single.stopped, isTrue);
      // 停：不发送任何东西，也不当成新一轮。
      expect(rig.conversation.sent, hasLength(1));
      expect(rig.call.turns, hasLength(1));
      rig.call.hangUp();
    });

    test('开关打开后实时字数阈值可调：两个字就够，默认要四个', () async {
      const on = VoiceTuning(enabled: true, liveRunes: 2);
      final tuned = await _tunedSpeaking(on);
      final plain = await _tunedSpeaking(const VoiceTuning());
      tuned.audio.emit(const SpeechStart(over: true));
      plain.audio.emit(const SpeechStart(over: true));
      tuned.call.live('换个');
      plain.call.live('换个');
      expect(tuned.outs.single.stopped, isTrue, reason: '阈值 2：两个字就停播');
      expect(plain.outs.single.stopped, isFalse, reason: '二期阈值 4：还在等');
      tuned.call.hangUp();
      plain.call.hangUp();
    });
  });

  // 三期 · 停播毫秒与旧回合隔离：控制器把停播那一刻的已播毫秒暂存下来，
  // 确认插话时用同一读数，对外报当前通话最近一次的确认值。
  group('三期 · 停播毫秒与旧回合隔离', () {
    test('确认插话：停播时暂存的毫秒就是对外报的读数，之后语音再变也不改', () async {
      final rig = await _playedSpeaking(tuning: const VoiceTuning(enabled: true));
      final out = rig.outs.single;
      expect(rig.call.cutOffMs, isNull, reason: '还没有插话');

      // 她读到 640 ms 时被明确的口令打断（四期：实时模式只有字能让她停播，VAD 不能）。
      // 停播与确认插话分两步，读数在停播那一刻就取下来。
      out.played = 640;
      out.canDuck = false;
      rig.audio.emit(const SpeechStart(over: true));
      expect(out.stopped, isFalse, reason: 'VAD 开口不是停播的证据');
      rig.call.live('等等，换个条件');
      expect(out.stopped, isTrue, reason: '字到了才停播');
      expect(rig.call.cutOffMs, isNull, reason: '停播不等于确认插话');

      // 停播之后这块语音的读数再变，已经不是停播那一刻的值。
      out.played = 999;
      rig.cloud.text = '换个话题吧';
      rig.audio.emit(Utterance(_PlayedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.interrupts, 1);
      expect(rig.call.cutOffMs, 640, reason: '用的是停播时暂存的同一读数');
      rig.call.hangUp();
    });

    test('附和与别念了不是确认插话：不发布毫秒', () async {
      // 附和：她继续念，没有插话。
      final agree = await _playedSpeaking(tuning: const VoiceTuning(enabled: true));
      agree.outs.single.played = 120;
      agree.audio.emit(const SpeechStart(over: true));
      agree.cloud.text = '嗯嗯，对';
      agree.audio.emit(Utterance(_PlayedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(agree.outs.single.ducks, isEmpty, reason: '实时模式不压音，也没有放回来这一步');
      expect(agree.outs.single.stopped, isFalse);
      expect(agree.call.cutOffMs, isNull, reason: '附和不是插话');

      // 别念了：只停朗读，这一轮继续，也没有插话。
      final hush = await _playedSpeaking(tuning: const VoiceTuning(enabled: true));
      hush.outs.single.played = 280;
      hush.outs.single.canDuck = false;
      hush.audio.emit(const SpeechStart(over: true));
      expect(hush.outs.single.stopped, isFalse, reason: 'VAD 开口不停播');
      hush.call.live('别念了');
      expect(hush.outs.single.stopped, isTrue, reason: '字到了才停播');
      hush.cloud.text = '别念了';
      hush.audio.emit(Utterance(_PlayedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(hush.conversation.interrupts, 0);
      expect(hush.call.cutOffMs, isNull, reason: '纯停播不发布成确认插话');

      agree.call.hangUp();
      hush.call.hangUp();
    });

    test('没有走停播那一步的直接打断：取当前读数', () async {
      // 能压音、还没到期限：停播那一步没发生，插话时直接读正在播放的语音。
      final rig = await _playedSpeaking(tuning: const VoiceTuning(enabled: true));
      rig.outs.single.played = 200;
      rig.audio.emit(const SpeechStart(over: true));
      expect(rig.call.cutOffMs, isNull);
      rig.cloud.text = '换个话题吧';
      rig.audio.emit(Utterance(_PlayedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.interrupts, 1);
      expect(rig.call.cutOffMs, 200, reason: '直接打断取当前值');
      rig.call.hangUp();
    });

    test('新回复开始与挂断都清掉旧值；再开始一次通话也不沿用', () async {
      final rig = await _playedSpeaking(tuning: const VoiceTuning(enabled: true));
      rig.outs.single.played = 640;
      rig.audio.emit(const SpeechStart(over: true));
      rig.cloud.text = '换个话题吧';
      rig.audio.emit(Utterance(_PlayedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.call.cutOffMs, 640);

      // 新回复开始念（新的输出拿到第一段文字）：上一次的读数不再对外。
      rig.cloud.text = '那上海呢';
      await rig.say('那上海呢');
      expect(rig.call.cutOffMs, 640, reason: '新回复还没开始念');
      rig.conversation.reply('上海有小雨。');
      expect(rig.call.cutOffMs, isNull, reason: '新回复开始就清掉');

      // 再插一次，报这一轮的读数。
      final second = rig.outs.last;
      second.emit(const SpeechOutStarted());
      second.played = 320;
      rig.audio.emit(const SpeechStart(over: true));
      rig.cloud.text = '不用了';
      rig.audio.emit(Utterance(_PlayedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.call.cutOffMs, 320);

      rig.call.hangUp();
      expect(rig.call.cutOffMs, isNull, reason: '挂断清掉');

      // 复用同一个控制器再开始：不沿用上一次通话的读数。
      await rig.call.start();
      expect(rig.call.cutOffMs, isNull, reason: '复用控制器也不沿用');
      rig.call.hangUp();
    });

    test('迟到旧音频不出声：打断后旧输出不再收字，换的新输出从零起算', () async {
      final rig = await _playedSpeaking(tuning: const VoiceTuning(enabled: true));
      final old = rig.outs.single;
      old.played = 400;
      rig.audio.emit(const SpeechStart(over: true));
      rig.cloud.text = '换个话题吧';
      rig.audio.emit(Utterance(_PlayedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(old.stopped, isTrue);

      // 旧回合迟到的文字不交给已经停掉的语音。
      final read = List.of(old.added);
      rig.conversation.reply('好的，我来详细说一说。第一点，第二点。', done: true);
      expect(old.added, read, reason: '旧音频不再出声');

      // 新一轮用新的输出，已播从零起算。
      rig.cloud.text = '那上海呢';
      await rig.say('那上海呢');
      rig.conversation.reply('上海有小雨。');
      expect(rig.outs, hasLength(2));
      expect(rig.outs.last.played, isNull, reason: '新的输出还没说它播了多少');
      expect(rig.call.cutOffMs, isNull, reason: '新一轮：没有确认插话');
      rig.call.hangUp();
    });

    test('开关关：仍按二期，读数不对外', () async {
      final rig = await _playedSpeaking(tuning: const VoiceTuning());
      rig.outs.single.played = 640;
      rig.audio.emit(const SpeechStart(over: true));
      rig.cloud.text = '换个话题吧';
      rig.audio.emit(Utterance(_PlayedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      // 二期行为不变：这一轮被打断，下一句带着被打断的位置。
      expect(rig.conversation.interrupts, 1);
      expect(rig.conversation.sent.last, '换个话题吧');
      expect(rig.call.turns.first.cut, isTrue);
      expect(rig.call.cutOffMs, isNull, reason: '开关关：三期读数不对外');
      rig.call.hangUp();
    });

    test('没有计数后端：报未测（null），不伪造 0', () async {
      final rig = await _playedSpeaking(tuning: const VoiceTuning(enabled: true), counts: false);
      rig.audio.emit(const SpeechStart(over: true));
      rig.cloud.text = '换个话题吧';
      rig.audio.emit(Utterance(_PlayedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.interrupts, 1);
      expect(rig.call.cutOffMs, isNull, reason: '没测到就是 null');
      rig.call.hangUp();
    });
  });

  // 三期 T3: 通话只观察既有任务状态，不改变执行动作；开关关时保持二期。
  group('三期 · 进度主动播报与重连复用', () {
    test('有效进度入队：她还在念时不抢播，念完才说', () async {
      final rig = _ProgressRig();
      await rig.call.start();
      expect(rig.conversation.observes, [true], reason: '开关开：观察这个任务已有的状态');
      await rig.say('打开夸克，查公开页面上的营业时间');
      expect(rig.outs.single.added.single, contains('还没有具体步骤'));
      rig.outs.single.emit(const SpeechOutStarted());
      // 任务状态变了，而她的回复还在念。
      rig.conversation.state('到目前为止：正在执行 phone_click。');
      expect(rig.outs.single.added, hasLength(1), reason: '不抢播');
      expect(rig.outs, hasLength(1));
      rig.outs.single.emit(const SpeechOutDone());
      await pumpEventQueue();
      expect(rig.outs, hasLength(2));
      expect(rig.outs.last.added.single, contains('phone_click'));
      rig.call.hangUp();
    });

    test('重复的进度不重复，待播的旧进度被最终结果淘汰', () async {
      final rig = _ProgressRig();
      await rig.call.start();
      await rig.say('打开夸克，查公开页面上的营业时间');
      rig.outs.single.emit(const SpeechOutStarted());
      rig.conversation.state('任务还在跑，还没有具体步骤。');
      rig.conversation.state('任务还在跑，还没有具体步骤。');
      // 最终结果先到：那条还没播的旧进度不再说。
      rig.conversation.word('任务做完了：营业到晚上十点。');
      rig.outs.single.emit(const SpeechOutDone());
      await pumpEventQueue();
      expect(rig.outs, hasLength(2));
      expect(rig.outs.last.added.single, contains('营业到晚上十点'));
      expect(rig.outs.last.added.single, isNot(contains('还没有具体步骤')));
      rig.call.hangUp();
    });

    test('断线与恢复：按原样说，不宣告做完或取消', () async {
      final rig = _ProgressRig();
      await rig.call.start();
      await rig.say('打开夸克，查公开页面上的营业时间');
      rig.outs.single.emit(const SpeechOutStarted());
      rig.conversation.linkWord('本机引擎断开了，手机上这个任务现在的进度暂时查不到；它没有被当成做完或者取消。');
      rig.outs.single.emit(const SpeechOutDone());
      await pumpEventQueue();
      expect(rig.outs.last.added.single, contains('断开'));
      // 断线不宣告终态：既不说做完，也不说取消。
      expect(rig.outs.last.added.single, isNot(contains('任务做完了')));
      expect(rig.outs.last.added.single, isNot(contains('任务没有完成')));
      expect(rig.call.cancelling, isFalse);
      expect(rig.call.taskStatus, isNull, reason: '任务状态仍是二期的原样，不被断线改写');
      // 那一条念完了，恢复的那条才说。
      rig.outs.last.emit(const SpeechOutDone());
      await pumpEventQueue();
      rig.conversation.linkWord('本机引擎重新连上了，还是原来那个手机任务，继续看它的进度。');
      await pumpEventQueue();
      expect(rig.outs.last.added.single, contains('继续'));
      rig.call.hangUp();
    });

    test('开关关：不观察、不主动播，仍按二期的问才答', () async {
      final rig = _ProgressRig(enabled: false);
      await rig.call.start();
      expect(rig.call.taskProgressWatched, isFalse);
      expect(rig.conversation.observes, isEmpty, reason: '关着就不打开观察');
      await rig.say('打开夸克，查公开页面上的营业时间');
      expect(rig.outs.single.added.single, contains('还没有具体步骤'), reason: '二期：被问才答');
      rig.outs.single.emit(const SpeechOutStarted());
      rig.conversation.state('到目前为止：正在执行 phone_click。');
      rig.outs.single.emit(const SpeechOutDone());
      await pumpEventQueue();
      expect(rig.outs, hasLength(1), reason: '开关关：状态不主动播');
      rig.call.hangUp();
    });

    test('通话结束释放观察：回退到默认不观察', () async {
      final rig = _ProgressRig();
      await rig.call.start();
      expect(rig.call.taskProgressWatched, isTrue);
      rig.call.hangUp();
      await pumpEventQueue();
      expect(rig.call.taskProgressWatched, isFalse);
      expect(rig.conversation.observing, isFalse);
      expect(rig.conversation.observes, [true, false]);
    });
  });

  // 四期 P4-A2: 通话页显示的任务状态是同一份只读事实，与三期播报开关无关，
  // 也不把「显示」变成「观察」。
  group('四期 · 页面的只读任务状态', () {
    test('状态与播报开关无关：开关关着也能读，且不打开观察', () async {
      final conversation = _StateConversation();
      final call = VoiceCallController(
        audio: FakeAudio(),
        conversation: conversation,
        recognizer: () async => FakeCloud(),
        voice: FakeOut.new,
        choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
        cueAfter: const Duration(milliseconds: 40),
        tuning: const VoiceTuning(),
      );
      await call.start();
      expect(call.taskProgressWatched, isFalse, reason: '开关关：不观察');
      expect(conversation.observes, isEmpty, reason: '显示不打开三期观察');
      expect(call.taskState, isNull, reason: '没有任务就什么都不显示');

      conversation.state(const CallTaskState(stage: BrowserTaskStage.running));
      await pumpEventQueue();
      expect(call.taskState, const CallTaskState(stage: BrowserTaskStage.running));
      expect(conversation.observes, isEmpty, reason: '读状态不打开观察');
      expect(call.taskProgressWatched, isFalse);

      // 变化通过 ValueListenable 送到页面，不靠播报。
      final seen = <CallTaskState?>[];
      call.taskStates!.addListener(() => seen.add(call.taskStates!.value));
      conversation.state(const CallTaskState(stage: BrowserTaskStage.cancelling));
      conversation.state(const CallTaskState(stage: BrowserTaskStage.cancelled));
      expect(seen, [
        const CallTaskState(stage: BrowserTaskStage.cancelling),
        const CallTaskState(stage: BrowserTaskStage.cancelled),
      ]);
      expect(conversation.observes, isEmpty);
      call.dispose();
      await pumpEventQueue();
    });

    test('开关开着也一样：显示不改写终态，结束由真实终态决定', () async {
      final conversation = _StateConversation();
      final call = VoiceCallController(
        audio: FakeAudio(),
        conversation: conversation,
        recognizer: () async => FakeCloud(),
        voice: FakeOut.new,
        choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
        cueAfter: const Duration(milliseconds: 40),
        tuning: const VoiceTuning(enabled: true),
      );
      await call.start();
      // 未确认不是终态。
      conversation.state(const CallTaskState(stage: BrowserTaskStage.running, unconfirmed: true));
      expect(call.taskState!.unconfirmed, isTrue);
      expect(call.taskState!.ended, isFalse);
      expect(call.cancelling, isFalse);
      // 取消中也不是终态。
      conversation.state(const CallTaskState(stage: BrowserTaskStage.cancelling));
      expect(call.taskState!.ended, isFalse);
      // 真实终态才结束。
      conversation.state(const CallTaskState(stage: BrowserTaskStage.done));
      expect(call.taskState!.ended, isTrue);
      call.dispose();
      await pumpEventQueue();
    });

    test('没有这种能力的对话：状态为空，页面不多画一行', () async {
      final rig = _Rig();
      await rig.call.start();
      expect(rig.call.taskState, isNull);
      expect(rig.call.taskStates, isNull);
      rig.call.hangUp();
      await pumpEventQueue();
    });
  });

  // 三期 P3-T4: 开关只在通话开始时被读一次。这一通按开始时的配置走到底，下一通读新值；
  // 关着时与二期逐条一致。
  group('三期 · 开关只在通话开始时生效', () {
    test('开关在通话开始前设好（应用就是这么做的）：第一轮就按它判定', () async {
      // 建好时是二期；通话开始前改成交给应用的配置。
      final rig = _TunedRig(const VoiceTuning());
      rig.call.tuning = const VoiceTuning(enabled: true, confirmAfter: Duration(milliseconds: 120));
      await rig.call.start();
      await rig.say('今天天气怎么样');
      rig.conversation.reply('好的，我来详细说一说。');
      rig.outs.single.emit(const SpeechOutStarted());
      rig.outs.single.heard = '好的，';

      // 四期口径：实时模式下没有「无字期限」，期限不再能单独停播；开关生效的证据
      // 是它确实在开始时把原生压音关掉了（二期不会发这条）。
      rig.audio.emit(const SpeechStart(over: true));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(rig.audio.duckOnOverAsked, [false], reason: '开始前设好的开关：这一通按实时模式走');
      expect(rig.outs.single.stopped, isFalse, reason: '实时模式：VAD 与空超时都不停播');
      expect(rig.call.phase, CallPhase.speaking);

      rig.cloud.text = '换个话题吧';
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.interrupts, 1);
      rig.call.hangUp();
    });

    test('关着的开关与二期的默认逐条一致（同一段对话，两种来源）', () async {
      Future<_TunedRig> run(VoiceTuning tuning) async {
        final rig = await _tunedSpeaking(tuning);
        rig.audio.emit(const SpeechStart(over: true));
        await Future<void>.delayed(const Duration(milliseconds: 300));
        // 二期 1.6 s 还没到：两种来源都还在念。
        expect(rig.outs.single.stopped, isFalse);
        rig.cloud.text = '好的';
        rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
        await pumpEventQueue();
        rig.call.hangUp();
        return rig;
      }

      final plainDefault = await run(const VoiceTuning());
      final switchedOff = await run(const VoiceTuning(enabled: false));

      expect(switchedOff.conversation.interrupts, plainDefault.conversation.interrupts);
      expect(switchedOff.conversation.sent, plainDefault.conversation.sent);
      expect(switchedOff.conversation.sent, hasLength(1), reason: '附和不打断：只有那句问话发出去了');
      expect(switchedOff.call.turns.length, plainDefault.call.turns.length);
      expect(switchedOff.call.cutOffMs, plainDefault.call.cutOffMs);
      expect(switchedOff.outs.single.ducks, plainDefault.outs.single.ducks);
    });
  });

  // 四期 P4-BUG-01: 一句附和与一句插话的分界，以及「继续」从哪儿接。
  //
  // 单独的一句「嗯」「对」只是一句附和：她不许因此丢掉后半段（停播了就从停下的
  // 那个位置接上念，一个字不跳过）；「等等，换个条件」是明确插话：实时字幕一到就
  // 停播，识别结果一到就结束这一轮；「继续」是她已经停下时的接读口令：不发给模型、
  // 不结束这一轮，从停下的位置补上，并且不越过排队的那句和停播之后才到的文字。
  //
  // 原生侧在她开口时早一步把音量压下去（PcmStream / TurnPause 那一层），Flutter
  // 这一层看不到那次衰减，所以这里只断言控制器自己的行为：她有没有接着出声、从哪
  // 一句接、跳没跳过，不宣称整条链路都没有衰减。
  group('四期 P4-BUG-01 · 附和、插话与继续接读', () {
    test('P4-BUG-01 单独一句「嗯」「对」不误停播：从停下的位置接读，一个字不跳', () async {
      // 系统那一档语音（不能压音）：她一开口就先停下来，说完才知道只是一句附和。
      final noDuck = await speakingNoDuck();
      noDuck.audio.emit(const SpeechStart(over: true));
      expect(noDuck.outs.single.stopped, isTrue, reason: '不能压音：先停下来');
      expect(noDuck.call.phase, CallPhase.hearing);
      // 停播之后才到的文字，也一个字不能跳过。
      noDuck.conversation.reply('好的，我来详细说一说。第一点。');
      noDuck.cloud.text = '嗯';
      noDuck.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(noDuck.conversation.sent, hasLength(1), reason: '附和不是新的一轮');
      expect(noDuck.conversation.interrupts, 0, reason: '附和不结束这一轮');
      expect(noDuck.call.phase, CallPhase.speaking, reason: '接着念，不是停在这里不动');
      expect(noDuck.outs, hasLength(2), reason: '从停下的位置重新出声');
      expect(noDuck.outs.last.added.join(), '我来详细说一说。第一点。', reason: '听过的不重念，没听过的也不跳过');
      noDuck.call.hangUp();

      // 能压音的语音：她本来就只是轻一点，一句「对」不该停。
      final ducked = await speaking();
      ducked.audio.emit(const SpeechStart(over: true));
      ducked.cloud.text = '对';
      ducked.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(ducked.outs.single.stopped, isFalse, reason: '一句「对」不停播');
      expect(ducked.outs.single.ducks, [true, false]);
      expect(ducked.call.phase, CallPhase.speaking);
      expect(ducked.conversation.sent, hasLength(1));
      ducked.call.hangUp();

      // 过了期限才落地的一句「嗯」：照样只是一句附和，后半段不能被吃掉。
      final late = await speaking();
      late.audio.emit(const SpeechStart(over: true));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(late.outs.single.stopped, isTrue, reason: '过了期限：先停播');
      late.cloud.text = '嗯';
      late.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(late.conversation.sent, hasLength(1));
      expect(late.conversation.interrupts, 0);
      expect(late.call.phase, CallPhase.speaking);
      expect(late.outs, hasLength(2), reason: '过了期限的一句「嗯」也要接着念');
      expect(late.outs.last.added.join(), '我来详细说一说。');
      late.call.hangUp();
    });

    test('P4-BUG-01 「嗯，换个条件」与「等等，换个条件」都是插话，「嗯」一个字的不是', () async {
      // 同一个开头的一个字，后面接着实词：不是附和，实时字幕一到就停播。
      final rig = await speaking();
      rig.audio.emit(const SpeechStart(over: true));
      rig.call.live('嗯，换个');
      expect(rig.outs.single.stopped, isTrue, reason: '明确插话及时停播');
      expect(rig.conversation.interrupts, 0, reason: '停播之后才确认这一轮要不要结束');
      rig.cloud.text = '嗯，换个条件';
      rig.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.interrupts, 1);
      expect(rig.conversation.sent.last, '（被打断在：好的，）\n嗯，换个条件');
      rig.call.hangUp();

      // 说得更明白的那种：一样及时停播、一样结束这一轮。
      final plain = await speaking();
      plain.audio.emit(const SpeechStart(over: true));
      plain.call.live('等等，换个');
      expect(plain.outs.single.stopped, isTrue, reason: '「等等」一到就停播');
      plain.cloud.text = '等等，换个条件';
      plain.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(plain.conversation.interrupts, 1);
      expect(plain.conversation.sent.last, '（被打断在：好的，）\n等等，换个条件');
      plain.call.hangUp();

      // 对照：同一个开头只有那一个字，就是附和，不结束这一轮。
      final lone = await speaking();
      lone.audio.emit(const SpeechStart(over: true));
      lone.cloud.text = '嗯';
      lone.audio.emit(Utterance(_Rig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(lone.conversation.interrupts, 0);
      expect(lone.conversation.sent, hasLength(1));
      lone.call.hangUp();
    });

    test('P4-BUG-01 「继续」：从中断点接读，排队的那句与后到的文字都不跳过', () async {
      final rig = _TaskRig();
      await rig.call.start();
      await rig.say('今天天气怎么样');
      rig.conversation.reply('好的，我来详细说一说。');
      rig.outs.single.emit(const SpeechOutStarted());
      rig.outs.single.canDuck = false;
      rig.outs.single.heard = '好的，';
      // 她还在念时到了任务的一句话：排队，等念完再说。
      rig.conversation.word('任务做完了。');
      expect(rig.outs, hasLength(1));

      rig.audio.emit(const SpeechStart(over: true));
      expect(rig.outs.single.stopped, isTrue, reason: '不能压音：有人开口就先停');
      expect(rig.call.phase, CallPhase.hearing);
      // 停播之后才到的文字，也一个字不能跳过。
      rig.conversation.reply('好的，我来详细说一说。第一点。');

      rig.cloud.text = '继续';
      rig.audio.emit(Utterance(_TaskRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.sent, hasLength(1), reason: '「继续」不是发给模型的一句话');
      expect(rig.conversation.interrupts, 0, reason: '「继续」不结束这一轮');
      expect(rig.outs, hasLength(2), reason: '从中断点接着念：一个新的语音');
      expect(rig.outs.last.added.join(), '我来详细说一说。第一点。');
      expect(rig.call.phase, CallPhase.speaking);

      // 念完，排队的那句才说，不越过它。
      rig.conversation.reply('好的，我来详细说一说。第一点。', done: true);
      rig.outs.last.emit(const SpeechOutDone());
      await pumpEventQueue();
      expect(rig.outs, hasLength(3), reason: '排队的那句等念完才说');
      expect(rig.outs.last.added.single, '任务做完了。');
      rig.call.hangUp();
    });

    test('P4-BUG-01 实时模式：VAD 与附和都不提前停播，也不以无字期限强停；字幕长出实词才停，识别结果判这一轮', () async {
      const on = VoiceTuning(enabled: true, confirmAfter: Duration(milliseconds: 60));
      final rig = await _duckSpeaking(on);
      expect(rig.audio.duckOnOverAsked, [false], reason: '实时模式：原生那一层不再自己压音（P4-BUG-01）');
      rig.audio.emit(const SpeechStart(over: true));
      expect(rig.call.phase, CallPhase.speaking, reason: 'VAD 开口不是停播的证据');
      // 实时字幕只报来一句附和：附和本身不是插话的证据，不许因此提前停播，也不压音。
      rig.call.live('嗯');
      expect(rig.outs.single.ducks, isEmpty, reason: '附和与 VAD 都不压音（P4-BUG-01）');
      expect(rig.outs.single.stopped, isFalse, reason: '只有附和：不提前停播');
      expect(rig.conversation.interrupts, 0);

      // 四期：实时模式没有无字期限——字幕断在这里也不强停，等最终转写。
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(rig.outs.single.stopped, isFalse, reason: '没有字的期限不许强停，等最终转写判决');
      expect(rig.call.phase, CallPhase.speaking, reason: '还在念');
      // 识别结果是一句附和：接着念，一个字不跳，全程没有压过音。
      rig.cloud.text = '嗯';
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.interrupts, 0, reason: '一句附和不是插话');
      expect(rig.conversation.sent, hasLength(1));
      expect(rig.outs.single.stopped, isFalse, reason: '附和之后接着念：这一段没停过');
      expect(rig.outs.single.ducks, isEmpty, reason: '原生那一层压音已关，这一层也不压：不留在 25%');
      expect(rig.call.phase, CallPhase.speaking);
      rig.call.hangUp();

      // 反向：字幕直接带上实词，不等期限立刻停。
      final early = await _tunedSpeaking(on);
      early.audio.emit(const SpeechStart(over: true));
      early.call.live('嗯，换个条件');
      expect(early.outs.single.stopped, isTrue, reason: '带上实词就及时停播');
      expect(early.call.phase, CallPhase.hearing);
      early.cloud.text = '嗯，换个条件';
      early.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(early.conversation.interrupts, 1, reason: '真插话照样结束这一轮');
      expect(early.conversation.sent.last, '嗯，换个条件');
      early.call.hangUp();
    });

    test('P4-BUG-01 实时模式：「等等」加新要求仍是插话，一到就停播', () async {
      const on = VoiceTuning(enabled: true, confirmAfter: Duration(milliseconds: 60));
      final rig = await _tunedSpeaking(on);
      rig.audio.emit(const SpeechStart(over: true));
      rig.call.live('等等，换个条件');
      expect(rig.outs.single.stopped, isTrue, reason: '「等等」加新要求：立刻停播，不等期限');
      expect(rig.call.phase, CallPhase.hearing);
      rig.cloud.text = '等等，换个条件';
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.interrupts, 1);
      expect(rig.conversation.sent.last, '等等，换个条件');
      rig.call.hangUp();
    });

    test('P4-BUG-01 开关关（二期）与没有实时字幕时：期限照旧停播，一点不变', () async {
      // 开关关：自定义的实时字数、口令都不改写二期行为。
      final off = await _tunedSpeaking(const VoiceTuning(enabled: false));
      off.audio.emit(const SpeechStart(over: true));
      off.call.live('嗯');
      // 关着的开关按二期的 1.6 s 判：实时字幕不改变它，过了期限照样停播。
      await Future<void>.delayed(const Duration(milliseconds: 1750));
      expect(off.outs.single.stopped, isTrue, reason: '二期：过了期限就停播');
      expect(off.call.phase, CallPhase.hearing);
      off.call.hangUp();

      // 开关开，但这台手机没有实时字幕（live 一次也不来）：期限仍是唯一的证据。
      const on = VoiceTuning(enabled: true, confirmAfter: Duration(milliseconds: 60));
      final blind = await _tunedSpeaking(on);
      blind.audio.emit(const SpeechStart(over: true));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // 四期口径：实时模式下没有「以无字超时强停」这一条——VAD 开口与空超时都只是
      // 声音，不是字。没有字幕证据时她照样念，等最终转写判决。
      expect(blind.outs.single.stopped, isFalse, reason: '实时模式：没有字的超时不许停播');
      expect(blind.call.phase, CallPhase.speaking);
      // 说完的话照样能结束这一轮。
      blind.cloud.text = '换个话题';
      blind.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(blind.conversation.interrupts, 1);
      blind.call.hangUp();
    });

    test('P4-BUG-01 已入队不等于已听：语音一个字也没报听到，就从这一段起点重念', () async {
      final rig = _TaskRig();
      await rig.call.start();
      await rig.say('今天天气怎么样');
      rig.conversation.reply('好的，我来详细说一说。');
      rig.outs.single.emit(const SpeechOutStarted());
      // 全部交给了语音，但它一个字都还没报听到：那是入队，不是听过。
      rig.outs.single.heard = '';
      rig.outs.single.canDuck = false;
      rig.audio.emit(const SpeechStart(over: true));
      expect(rig.outs.single.stopped, isTrue);

      rig.cloud.text = '继续';
      rig.audio.emit(Utterance(_TaskRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.outs, hasLength(2), reason: '「继续」要接着念');
      expect(rig.outs.last.added.join(), '好的，我来详细说一说。', reason: '没听到过的一个字也不许跳过');
      rig.call.hangUp();
    });

    test('P4-BUG-01 语音报的听到与这一段不符（空或非前缀）：不按已交出的文字算，回到这一段起点', () async {
      for (final heard in ['', '完全不是这段']) {
        final rig = _TaskRig();
        await rig.call.start();
        await rig.say('今天天气怎么样');
        rig.conversation.reply('好的，我来详细说一说。');
        rig.outs.single.emit(const SpeechOutStarted());
        rig.outs.single.heard = heard;
        rig.outs.single.canDuck = false;
        rig.audio.emit(const SpeechStart(over: true));
        expect(rig.outs.single.stopped, isTrue);

        rig.cloud.text = '继续';
        rig.audio.emit(Utterance(_TaskRig.second, const Duration(milliseconds: 600)));
        await pumpEventQueue();
        expect(rig.outs, hasLength(2), reason: '听到的不可信（$heard）：仍要接着念');
        expect(rig.outs.last.added.join(), '好的，我来详细说一说。', reason: '宁可重念，不许跳过');
        rig.call.hangUp();
      }
    });

    test('P4-BUG-01 二次接读：续读的语音自己数自己的，不按回复开头算，也不跳段', () async {
      final rig = _TaskRig();
      await rig.call.start();
      await rig.say('今天天气怎么样');
      rig.conversation.reply('好的，我来详细说一说。第一点。第二点。', done: true);
      rig.outs.single.emit(const SpeechOutStarted());
      rig.outs.single.heard = '好的，我来';
      rig.outs.single.canDuck = false;
      rig.audio.emit(const SpeechStart(over: true));
      expect(rig.outs.single.stopped, isTrue);

      rig.cloud.text = '继续';
      rig.audio.emit(Utterance(_TaskRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.outs, hasLength(2));
      expect(rig.outs.last.added.join(), '详细说一说。第一点。第二点。');

      // 第二次停：续读的这段从它自己的第一个字数起（'详细说一说。'），
      // 不能拿回复开头来对，也不能因此跳过没念的部分。
      rig.outs.last.canDuck = false;
      rig.outs.last.heard = '详细说一说。';
      rig.audio.emit(const SpeechStart(over: true));
      expect(rig.outs.last.stopped, isTrue);
      rig.cloud.text = '嗯';
      rig.audio.emit(Utterance(_TaskRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.outs, hasLength(3), reason: '附和之后接着念');
      expect(rig.outs.last.added.join(), '第一点。第二点。', reason: '二次接读的游标不跳段');
      rig.call.hangUp();
    });

    test('P4-BUG-01 没有尾段可接时不留挂起：附和之后回监听，排队的任务那句照样说', () async {
      final rig = _TaskRig();
      await rig.call.start();
      await rig.say('今天天气怎么样');
      rig.conversation.reply('好的。', done: true);
      rig.outs.single.emit(const SpeechOutStarted());
      rig.outs.single.heard = '好的。';
      rig.outs.single.canDuck = false;
      // 念着的时候到了任务的一句话：排队，等念完再说。
      rig.conversation.word('任务做完了。');
      expect(rig.outs, hasLength(1));

      // 不能压音：有人开口就先停；停的是读，这句话一个字也还没念完。
      rig.audio.emit(const SpeechStart(over: true));
      expect(rig.outs.single.stopped, isTrue);
      // 只是一句附和，可是后面没有可接的段落：回监听，排队的那句不许挂死。
      rig.cloud.text = '嗯';
      rig.audio.emit(Utterance(_TaskRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.sent, hasLength(1), reason: '附和不是新的一轮');
      expect(rig.conversation.interrupts, 0);
      expect(rig.call.phase, CallPhase.speaking, reason: '排队的那句这时该说了');
      expect(rig.outs, hasLength(2), reason: '没有尾段可接，也不能把排队的那句挂住');
      expect(rig.outs.last.added.single, '任务做完了。');
      rig.call.hangUp();
    });
    test('P4-BUG-01 实时字幕断流：只有附和、或短于 liveRunes 的实词都不强停，转写落地才判这一轮', () async {
      // 断言的关键：实时模式没有无字期限。字幕断流（断在这一句）之后也不许拿定时器
      // 强停——停播只能来自明确的字：转写里的实词，或者带实词的字幕。
      const on = VoiceTuning(enabled: true, confirmAfter: Duration(milliseconds: 60));
      for (final caption in ['嗯', '换个']) {
        final rig = await _tunedSpeaking(on);
        rig.audio.emit(const SpeechStart(over: true));
        rig.call.live(caption);
        expect(rig.outs.single.stopped, isFalse, reason: '字幕「$caption」时还在念');
        // 字幕到此为止（断流，或短实词之后再没有新证据）：不强停，等最终转写。
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(rig.outs.single.stopped, isFalse, reason: '字幕「$caption」之后再无字幕：不许用无字定时器强停');
        expect(rig.call.phase, CallPhase.speaking);
        // 最终转写落地：一句附和接着念，实词结束这一轮。
        rig.cloud.text = caption == '嗯' ? '嗯' : '换个条件';
        rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
        await pumpEventQueue();
        expect(rig.conversation.interrupts, caption == '嗯' ? 0 : 1, reason: '转写判决负责这一轮');
        rig.call.hangUp();
      }
      // 断流前后各看一次：再来一句附和，仍然不是停播的证据。
      final rig = await _tunedSpeaking(on);
      rig.audio.emit(const SpeechStart(over: true));
      rig.call.live('嗯');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(rig.outs.single.stopped, isFalse);
      rig.call.live('嗯');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(rig.outs.single.stopped, isFalse, reason: '附和永远不是停播的证据');
      rig.call.hangUp();
    });

    test('P4-BUG-01 旧段读完→回监听→新段后到→二次中断：接读的基准是这一段，不是回复开头', () async {
      const on = VoiceTuning(enabled: true);
      final rig = await _tunedSpeaking(on);
      final first = rig.outs.single;
      first.heard = '好的，我来';
      // 第一次停播：四期只有「字」能停——VAD 开口不算，带实词的字幕才算。
      rig.audio.emit(const SpeechStart(over: true));
      expect(first.stopped, isFalse, reason: 'VAD 开口不停播');
      rig.call.live('等等，换个条件');
      expect(first.stopped, isTrue, reason: '字幕带上实词才停播');
      rig.cloud.text = '继续';
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.outs, hasLength(2));
      expect(rig.outs.last.added.join(), '详细说一说。', reason: '从第一次停下的位置接读');

      // 旧段读完 → 回监听（这一轮还没完：后面的字还在写）。
      rig.outs.last.emit(const SpeechOutDone());
      await pumpEventQueue();
      expect(rig.call.phase, CallPhase.listening, reason: '这段读完了');
      expect(rig.conversation.interrupts, 0);

      // 新一段后到：模型又增量写下一句，这一段作为新语音从回复的第 13 个字起念。
      rig.conversation.reply('好的，我来详细说一说。第一点。');
      await pumpEventQueue();
      expect(rig.outs, hasLength(3), reason: '新段要念');
      expect(rig.outs.last.added.join(), '第一点。');
      rig.outs.last.emit(const SpeechOutStarted());
      expect(rig.call.phase, CallPhase.speaking);

      // 二次中断：这一段自己的第一个字起算（'第一'），不能按回复开头算。
      rig.outs.last.heard = '第一';
      rig.audio.emit(const SpeechStart(over: true));
      rig.call.live('等等，换个条件');
      expect(rig.outs.last.stopped, isTrue);
      rig.cloud.text = '继续';
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.outs, hasLength(4), reason: '二次接读');
      expect(rig.outs.last.added.join(), '点。', reason: '从本段停下的位置接，不回到回复开头重念');
      rig.call.hangUp();
    });

    test('P4-BUG-01 续读之后真插话：截断文本是整个已听前缀，不是这一段自己的 heard', () async {
      const on = VoiceTuning(enabled: true);
      final rig = await _tunedSpeaking(on);
      final first = rig.outs.single;
      first.heard = '好的，我来';
      rig.audio.emit(const SpeechStart(over: true));
      rig.call.live('等等，换个条件');
      expect(first.stopped, isTrue);
      rig.cloud.text = '继续';
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.outs.last.added.join(), '详细说一说。');

      // 续读念到一半，真插话：这一轮结束，下一句带着「一直到哪儿都听到了」。
      rig.outs.last.heard = '详细说';
      rig.cloud.text = '换个条件';
      rig.audio.emit(const SpeechStart(over: true));
      rig.call.live('等等，换个条件');
      expect(rig.outs.last.stopped, isTrue);
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.interrupts, 1);
      expect(rig.call.turns.first.her, '好的，我来详细说', reason: '已听前缀是整个回复的一段，不是这一段自己的 heard');
      expect(rig.call.turns.first.cut, isTrue);
      rig.call.hangUp();
    });

    test('P4-BUG-01 识别失败不走接读却清了挂起：之后的新增文字不许自己响起来', () async {
      const on = VoiceTuning(enabled: true);
      final rig = await _tunedSpeaking(on);
      final first = rig.outs.single;
      first.heard = '好的，';
      rig.audio.emit(const SpeechStart(over: true));
      rig.call.live('等等，换个条件');
      expect(first.stopped, isTrue);
      expect(rig.call.phase, CallPhase.hearing);

      // 识别失败：_carryOn() 不带 resume —— 不接读，只回监听。
      rig.cloud.fail = Exception('cloud down');
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.call.phase, CallPhase.listening, reason: '认不出来：回监听');
      expect(rig.outs, hasLength(1), reason: '认不出来不接读');

      // 之后模型又增量写了一句：这一段从没交给任何语音，也不该在失败后自己响起来。
      rig.conversation.reply('好的，我来详细说一说。第二点。', done: true);
      await pumpEventQueue();
      expect(rig.outs, hasLength(1), reason: '不接读的那一段，不许在识别失败后自己响起来');
      expect(rig.call.phase, CallPhase.listening, reason: '她不该抢在那个人说话时开口');
      expect(rig.conversation.sent, hasLength(1), reason: '也没发任何东西');
      // 回复本身照样在通话里看得到，一个字不少。
      expect(rig.call.reply, '好的，我来详细说一说。第二点。');
      rig.call.hangUp();
    });

    // P4-BUG-01 之二：语音回报的读数只有落在这一轮回复的基准上才算数。落不上
    // （空、不是前缀、上一轮回复的句子）时，不许拿它当「已听到哪儿」——上一轮任务
    // 的话或者新回复的字，绝不能串成这一轮的已听前缀。已经有人听过的那一段要留住，
    // 下一句才说得清「被打断在」哪里。
    test('P4-BUG-01 续读的语音回报不可信：留住已确认的前缀，不把别的文字当成已听', () async {
      for (final bogus in ['', '完全不是这段', '上海有小雨']) {
        const on = VoiceTuning(enabled: true);
        final rig = await _tunedSpeaking(on);
        final first = rig.outs.single;
        first.heard = '好的，我来';
        rig.audio.emit(const SpeechStart(over: true));
        rig.call.live('等等，换个条件');
        expect(first.stopped, isTrue);
        rig.cloud.text = '继续';
        rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
        await pumpEventQueue();
        expect(rig.outs.last.added.join(), '详细说一说。', reason: '续读从停下的位置接');

        // 续读的这段报来一段和这一轮回复对不上的文字：这个读数不作数。
        final resumed = rig.outs.last;
        resumed.heard = bogus;
        rig.audio.emit(const SpeechStart(over: true));
        rig.call.live('等等，换个条件');
        expect(resumed.stopped, isTrue);
        rig.cloud.text = '换个条件';
        rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
        await pumpEventQueue();
        expect(rig.conversation.interrupts, 1, reason: '真插话照样结束这一轮');
        expect(
          rig.call.turns.first.her,
          '好的，我来',
          reason: '不可信的回报（$bogus）不许当成已听：留下已确认的前缀，别的文字一个字也不串进来',
        );
        expect(rig.call.turns.first.cut, isTrue);
        rig.call.hangUp();
      }
    });

    test('P4-BUG-01 续读的字幕是整段回复的绝对已听位置：不丢前缀', () async {
      const on = VoiceTuning(enabled: true);
      final rig = await _tunedSpeaking(on);
      final first = rig.outs.single;
      rig.audio.emit(const SpeechStart(over: true));
      rig.call.live('等等，换个条件');
      expect(first.stopped, isTrue);
      rig.cloud.text = '继续';
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.outs.last.added.join(), '我来详细说一说。');

      // 续读的语音自己从它的第一字数起；字幕要说的是整段回复听到哪儿了。
      final resumed = rig.outs.last;
      resumed.heard = '我来详细';
      resumed.emit(const SpeechOutLevel(0.4));
      expect(rig.call.caption, '好的，我来详细', reason: '字幕是这一轮回复的前缀，不是这一段自己的 heard');
      // 念完也是同一个前缀，不会退回这一段的读数。
      resumed.emit(const SpeechOutDone());
      await pumpEventQueue();
      expect(rig.call.caption, '好的，我来详细');
      rig.call.hangUp();
    });

    // 噪声误打断：麦克风听回来的她自己的话、一句咳嗽、一段空识别——都不是这一轮，
    // 也不是口令。判据收束为「完整归一化输入与当前播报的明显连续匹配」：整句都落在
    // 她正在念的那段里才算纯回音，分享其中六个字不算。引用原话后新增的内容必须保留
    // 并转发。
    test('P4-BUG-01 纯回音不结束这一轮也不压音；引用原话后加新要求必须转发', () async {
      const on = VoiceTuning(enabled: true, confirmAfter: Duration(milliseconds: 60));
      // 正面：整句就是她在念的那段（纯回音 / 转述她的原话），不是新要求。
      for (final echo in ['我来详细说一说', '好的我来详细说一说']) {
        final rig = await _tunedSpeaking(on);
        rig.cloud.text = echo;
        rig.audio.emit(const SpeechStart(over: true));
        rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
        await pumpEventQueue();
        expect(rig.conversation.interrupts, 0, reason: '「$echo」整句都是她的话：不是新要求');
        expect(rig.conversation.sent, hasLength(1), reason: '纯回音不发给模型');
        expect(rig.call.turns, hasLength(1), reason: '也不是新的一轮');
        expect(rig.call.phase, CallPhase.speaking, reason: '她接着念，不被回音打断');
        expect(rig.outs.single.stopped, isFalse, reason: '纯回音不停播');
        expect(rig.outs.single.ducks, isEmpty, reason: '实时模式不压音：没有 25% 这一步');
        rig.call.hangUp();
      }

      // 正面二（逐步字幕）：输入仍是她在念的那句时一直保持播放，字幕长出新要求的那一刻
      // 就停播；最终转写同一个要求只转发一次。
      final step = await _tunedSpeaking(on);
      step.audio.emit(const SpeechStart(over: true));
      step.call.live('好的我来详细');
      expect(step.outs.single.stopped, isFalse, reason: '还是她的话：保持播放');
      step.call.live('好的我来详细说一');
      expect(step.outs.single.stopped, isFalse, reason: '仍然是她的话：依旧不打断');
      expect(step.conversation.interrupts, 0, reason: '回音不算插话');
      step.call.live('好的我来详细说一说改成第一点');
      expect(step.outs.single.stopped, isTrue, reason: '长出新要求：立即停播');
      expect(step.conversation.interrupts, 0, reason: '停播之后才由转写判这一轮');
      step.cloud.text = '好的我来详细说一说改成第一点行吗';
      step.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(step.conversation.interrupts, 1, reason: '最终转写只结束这一轮一次');
      expect(step.conversation.sent, hasLength(2), reason: '最终转写只转发一次');
      expect(step.conversation.sent.last, contains('改成第一点行吗'), reason: '新要求完整保留');
      expect(step.outs.single.ducks, isEmpty, reason: '全程不压音');
      step.call.hangUp();

      // 反面一：和她那段共有一段六字以上的连续片段，但整句不是她的话——共片段不是
      // 纯回音的判据，整句都得落在她正念的那段里才算回音。这种句子照样要转发。
      final shared = await _tunedSpeaking(on);
      shared.outs.single.heard = '好的，';
      const mixed = '我来详细说一说改成第一点行吗';
      shared.cloud.text = mixed;
      shared.audio.emit(const SpeechStart(over: true));
      shared.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(shared.conversation.interrupts, 1, reason: '共六字片段不是纯回音证据：整句有自己的要求就转发');
      expect(shared.conversation.sent.last, contains(mixed), reason: '引用她的原话后新增的要求必须保留并转发');
      expect(shared.outs.single.ducks, isEmpty, reason: '不压音');

      // 反面二：引用她的原话之后又提了新要求：原话要保留，新要求必须转发。
      final quoted = await _tunedSpeaking(on);
      quoted.outs.single.heard = '好的，';
      const ask = '你刚才说我来详细说一说是什么意思';
      quoted.cloud.text = ask;
      quoted.audio.emit(const SpeechStart(over: true));
      quoted.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(quoted.conversation.interrupts, 1, reason: '引用后加新要求：结束这一轮');
      expect(quoted.conversation.sent, hasLength(2), reason: '新要求必须发给模型');
      expect(quoted.conversation.sent.last, contains(ask), reason: '引用原话后新增的内容保留并转发');
      expect(quoted.conversation.sent.last, isNot(contains('（被打断在')), reason: '这套 rig 没有配 cutNote：不为它编一个');
      expect(quoted.call.turns, hasLength(2), reason: '插话记录里是新的一轮');
      expect(quoted.call.turns.first.cut, isTrue, reason: '上一轮记成被截断');
      expect(quoted.call.turns.first.her, '好的，', reason: '已确认的前缀不许被新要求冲掉');
      expect(quoted.outs.single.ducks, isEmpty, reason: '不压音');

      // 明确的口令照旧及时停，且一个字也不发。
      final stop = await _tunedSpeaking(on);
      stop.cloud.text = '停一下';
      stop.audio.emit(const SpeechStart(over: true));
      stop.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(stop.outs.single.stopped, isTrue, reason: '「停一下」及时停');
      expect(stop.conversation.sent, hasLength(1), reason: '停：一个字也不发');
      stop.call.hangUp();
    });

    test('P4-BUG-01 空识别与短咳嗽之后接着念：不因 VAD 开口或没有字就停死', () async {
      const on = VoiceTuning(enabled: true, confirmAfter: Duration(milliseconds: 60));
      final rig = await _tunedSpeaking(on);
      // 空转写：认出来了，可一个字也没有（时长够长，确实走完识别那条路）。
      rig.cloud.text = '';
      rig.audio.emit(const SpeechStart(over: true));
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.cloud.heard, hasLength(2), reason: '够长：真的送去识别了');
      expect(rig.conversation.interrupts, 0, reason: '空识别不许结这一轮');
      expect(rig.conversation.sent, hasLength(1));
      expect(rig.outs.single.stopped, isFalse, reason: '空识别不停播');
      expect(rig.outs.single.ducks, isEmpty, reason: '空识别不压音');
      expect(rig.call.turns, hasLength(1), reason: '空识别不是新的一轮');
      expect(rig.call.phase, CallPhase.speaking, reason: '没有字：她接着念');

      // 短咳嗽：太短，不送去识别（识别次数不变）。
      final asked = rig.cloud.heard.length;
      rig.audio.emit(const SpeechStart(over: true));
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 200)));
      await pumpEventQueue();
      expect(rig.cloud.heard, hasLength(asked), reason: '短音不送去识别');
      expect(rig.conversation.interrupts, 0);
      expect(rig.outs.single.stopped, isFalse, reason: '咳嗽不停播');
      expect(rig.outs.single.ducks, isEmpty, reason: '咳嗽不压音');
      expect(rig.call.phase, CallPhase.speaking);

      // 真正的新要求：照旧找到这一轮并发出。
      rig.cloud.text = '换个条件';
      rig.audio.emit(const SpeechStart(over: true));
      rig.audio.emit(Utterance(_TunedRig.second, const Duration(milliseconds: 600)));
      await pumpEventQueue();
      expect(rig.conversation.interrupts, 1);
      expect(rig.conversation.sent.last, '换个条件');
      rig.call.hangUp();
    });

    // 四期 P4-BUG-01 原生压音开关：实时模式在起通话之前就把「别自己压音」交给这一次
    // start（不再是一条单独的命令）；开关关时什么都不设，二期原样。
    test('P4-BUG-01 原生压音开关：实时模式先关再起，开关关时从不下发', () async {
      const on = VoiceTuning(enabled: true);
      final realtime = _TunedRig(on);
      await realtime.call.start();
      expect(realtime.audio.duckOnOverAsked, [false], reason: '实时模式：这一通不要原生自己压音');
      expect(
        realtime.audio.calls.indexOf('callStart:bargeIn=true') > realtime.audio.calls.indexOf('duckOnOverForStart:false'),
        isTrue,
        reason: '值在起通话之前就交给这次 start',
      );
      expect(
        realtime.audio.calls.where((c) => c.startsWith('callDuckOnOver')),
        isEmpty,
        reason: '不再发单独的一条压音命令',
      );
      realtime.call.hangUp();

      final off = _TunedRig(const VoiceTuning());
      await off.call.start();
      expect(off.audio.duckOnOverAsked, [true], reason: '开关关：这一通也逐通显式设置成「照旧自己压音」');
      expect(
        off.audio.calls.where((c) => c.startsWith('callDuckOnOver')),
        isEmpty,
        reason: '开关关：一条单独的命令都不发，二期原样',
      );
      off.call.hangUp();
    });

    // 四期 P4-BUG-01（第二版）：压音开关跟着这一通的 callStart 一起到原生。原生在自己的
    // 重置之后、任何采集启动之前按本次参数赋值，所以值必须和这条消息同一次到达——单独先
    // 发一条命令会被这次 start 里的重置抹掉（首轮的原生证据）。这里从真实的 SpeechAudio
    // 加打桩的 MethodChannel 走一遍：只看线上真发出去的消息，和手机那一侧最终的状态。
    test('P4-BUG-01 原生压音：同一条 callStart 带到原生，重置后生效，失败重拨不残留', () async {
      final phone = _Phone();
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(const MethodChannel('dsh/speech'), phone.handle);
      addTearDown(() => messenger.setMockMethodCallHandler(const MethodChannel('dsh/speech'), null));

      // 实时模式：一条 callStart，本次的值就在里面；原生重置之后按它赋值。
      final realtime = _ChannelCallRig(phone, const VoiceTuning(enabled: true));
      await realtime.call.start();
      expect(phone.startCount, 1, reason: '一通只发一条 callStart，开关不另发一条命令');
      expect(phone.starts.single['duckOnOver'], isFalse, reason: '实时模式：这一次的值在同一条消息里');
      expect(
        phone.sent.where((c) => c.method == 'callDuckOnOver'),
        isEmpty,
        reason: '不再有单独的一条压音命令（项目里已无调用）',
      );
      expect(phone.duckOnOver, isFalse, reason: '原生重置之后按本次参数赋值：这一通真的不自己压音');
      expect(realtime.call.phase, CallPhase.listening);
      realtime.call.hangUp();
      await pumpEventQueue();
      expect(phone.duckOnOver, isTrue, reason: '这一通结束：原生回到默认');

      // 二期与旧模式：payload 与旧版逐字一致，一个字都不多。
      phone.clear();
      final old = _ChannelCallRig(phone, const VoiceTuning());
      await old.call.start();
      expect(phone.starts.single, {'bargeIn': true, 'pause': 'quick'}, reason: '旧模式：payload 不加字段');
      expect(phone.duckOnOver, isTrue, reason: '旧模式：原生照旧自己压音');
      old.call.hangUp();
      await pumpEventQueue();

      // 起不来的这一通：清理时原生回到默认，不把值留给下一通。
      phone.clear();
      phone.answer = 'microphone';
      final failed = _ChannelCallRig(phone, const VoiceTuning(enabled: true));
      await failed.call.start();
      await pumpEventQueue();
      expect(phone.starts.single['duckOnOver'], isFalse, reason: '失败的那一通也是同一条消息带值');
      expect(phone.duckOnOver, isTrue, reason: '清理之后原生回到默认：失败不残留');
      phone.answer = 'ok';

      // 重拨：旧模式照旧不发字段，实时模式重新带上自己的值。
      phone.clear();
      final again = _ChannelCallRig(phone, const VoiceTuning());
      await again.call.start();
      expect(phone.starts.single.containsKey('duckOnOver'), isFalse, reason: '重拨不沿用上一次的值');
      expect(phone.duckOnOver, isTrue);
      again.call.hangUp();
      await pumpEventQueue();

      phone.clear();
      final second = _ChannelCallRig(phone, const VoiceTuning(enabled: true));
      await second.call.start();
      expect(phone.starts.single['duckOnOver'], isFalse, reason: '每一通各自带值');
      expect(phone.duckOnOver, isFalse);
      second.call.hangUp();
      await pumpEventQueue();
    });

  });

  // ── Batch 1 §5.3 / §5.4：语音指挥挂断、拼句缓冲、思考期补话合流 ──────────────

  // ── 通话层：手机操控权限完全跟随 DSH-LIVE 的设置 ──────────────────────────

  group('手机操控权限跟随设置，语音侧不再写死硬拦截', () {
    test('登录 / 付款 / 下载这类句子照常进浏览器任务分支，交手机操控把关', () async {
      // 不带判官：这里验的是词层不再拦，不是纠错。
      final rig = _MergeRig();
      await rig.call.start();

      // 这句里有「登录」与「下载」，以前在语音这一层会被直接打回普通聊天。
      const said = '用浏览器查官网价格，顺便看看登录后的订单';
      rig.cloud.text = said;
      rig.audio.emit(const SpeechStart(over: false));
      rig.audio.emit(Utterance(_MergeRig.wav, const Duration(seconds: 1)));
      await pumpEventQueue();

      // 原话上屏、原话发出去：语音这一层没有因为「登录」把它打回。
      expect(rig.call.heard, said);
      expect(rig.conversation.sent.last, endsWith(said));
      rig.call.hangUp();
    });

    test('明确否定词仍然不进任务：那是用户的明确意愿，不是权限问题', () async {
      // 语音层只保留这一道：用户明说不要用浏览器时，就不当浏览器任务。
      expect(isRefusedBrowserTaskText('别打开夸克'), isTrue);
      expect(isRefusedBrowserTaskText('不要用浏览器'), isTrue);
      expect(isRefusedBrowserTaskText('帮我登录后看订单'), isFalse);
      expect(isRefusedBrowserTaskText('打开夸克下载营业时间表格'), isFalse);
    });
  });

  group('Batch 1 语音指挥挂断（HANGUP）', () {
    /// A call whose slow channel answers with [action].
    _HangupRig hangupRig({
      VoiceJudgeAction action = VoiceJudgeAction.hangup,
      String goodbye = '好的，先挂啦',
      Duration timeout = const Duration(milliseconds: 2500),
    }) => _HangupRig(action: action, goodbye: goodbye, timeout: timeout);

    test('HANGUP：先播告别，播完自动挂断', () async {
      final rig = hangupRig();
      await rig.call.start();
      await rig.say('先挂了拜拜');

      expect(rig.call.turns.last.you, '先挂了拜拜');
      expect(rig.outs, hasLength(1), reason: '告别用的是新的一句播音');
      expect(rig.outs.single.added, ['好的，先挂啦']);
      expect(rig.outs.single.finished, isTrue);
      expect(rig.call.phase, CallPhase.speaking);
      expect(rig.call.ended, isNull, reason: '告别还没播完，不能先挂');

      rig.outs.single.emit(const SpeechOutStarted());
      rig.outs.single.emit(const SpeechOutDone());
      await pumpEventQueue();
      expect(rig.call.phase, CallPhase.ended);
      expect(rig.call.ended, CallEnd.hungUp);
    });

    test('HANGUP：告别迟迟播不完，兜底时限一到照样挂断', () async {
      // 生产值是 2.5 秒；这里按构造参数缩短，验的是「到点必挂」这件事本身。
      final rig = hangupRig(timeout: const Duration(milliseconds: 300));
      await rig.call.start();
      await rig.say('帮我挂了');
      expect(rig.call.ended, isNull);
      expect(rig.outs, hasLength(1));

      // 播音开始却永远不结束：到点也得挂。
      rig.outs.single.emit(const SpeechOutStarted());
      await pumpEventQueue();
      expect(rig.call.ended, isNull, reason: '时限还没到');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await pumpEventQueue();
      expect(rig.call.phase, CallPhase.ended);
      expect(rig.call.ended, CallEnd.hungUp);
    });

    test('HANGUP：告别压根没播（失败）也照样挂断', () async {
      final rig = hangupRig();
      await rig.call.start();
      await rig.say('结束通话');
      rig.outs.single.emit(const SpeechOutFailed('voice'));
      await pumpEventQueue();
      expect(rig.call.ended, CallEnd.hungUp);
    });

    test('TALK 不会挂断：只有 HANGUP 才结束通话', () async {
      final rig = hangupRig(action: VoiceJudgeAction.talk);
      await rig.call.start();
      await rig.say('先挂了拜拜');
      expect(rig.call.ended, isNull);
      expect(rig.conversation.sent.last, endsWith('先挂了拜拜'));
      rig.call.hangUp();
    });

    test('「明天见」这类普通告别不是 HANGUP：解析仍是 TALK', () {
      expect(parseVoiceJudgeAction('{"action":"HANGUP"}', hasActiveTask: false), VoiceJudgeAction.hangup);
      expect(parseVoiceJudgeAction('HANG_UP', hasActiveTask: false), VoiceJudgeAction.hangup);
      expect(parseVoiceJudgeAction('TALK', hasActiveTask: false), VoiceJudgeAction.talk);
      expect(parseVoiceJudgeAction('IGNORE', hasActiveTask: false), VoiceJudgeAction.ignore);
    });
  });

  group('Batch 1 拼句缓冲（识别/裁判期不丢前半句）', () {
    test('第一句还在识别，人又开口：两句合成一句发送，前半句不丢', () async {
      final rig = _MergeRig();
      await rig.call.start();

      // 两句各自压在自己的门后：第一句先开始，两句都还没回。
      final first = Completer<void>();
      final second = Completer<void>();
      rig.cloud.gates.addAll([first.future, second.future]);
      rig.cloud.texts.addAll(['明天天气怎么样', '要不要带伞']);

      rig.cloud.text = '明天天气怎么样';
      rig.audio.emit(const SpeechStart(over: false));
      rig.audio.emit(Utterance(_MergeRig.wav, const Duration(seconds: 1)));
      await pumpEventQueue();
      expect(rig.call.phase, CallPhase.thinking);

      rig.cloud.text = '要不要带伞';
      rig.audio.emit(const SpeechStart(over: false));
      rig.audio.emit(Utterance(_MergeRig.wav, const Duration(seconds: 1)));
      await pumpEventQueue();

      // 第一句先回，但后面还有一句在认：它的文字先存着，不发出去。
      first.complete();
      await pumpEventQueue();
      expect(rig.conversation.sent, isEmpty, reason: '前半句不能单独发，也不能丢');

      // 第二句回来：两半句拼成一句发出。
      second.complete();
      await pumpEventQueue();
      expect(rig.conversation.sent, hasLength(1), reason: '只发拼好的那一句');
      expect(rig.conversation.sent.single, endsWith('明天天气怎么样，要不要带伞'));
      rig.call.hangUp();
    });

    test('两句之间隔太久（超过 3 秒窗口）：前半句作废，只发新的一句', () async {
      final rig = _MergeRig();
      await rig.call.start();

      final gate = Completer<void>();
      rig.cloud.wait = gate.future;
      rig.cloud.text = '明天天气怎么样';
      rig.audio.emit(const SpeechStart(over: false));
      rig.audio.emit(Utterance(_MergeRig.wav, const Duration(seconds: 1)));
      await pumpEventQueue();

      rig.cloud.wait = null;
      rig.cloud.text = '要不要带伞';
      rig.audio.emit(const SpeechStart(over: false));
      rig.audio.emit(Utterance(_MergeRig.wav, const Duration(seconds: 1)));
      await pumpEventQueue();

      // 窗口过了才把第一句交出来：它接不上了。
      await Future<void>.delayed(const Duration(milliseconds: 3100));
      gate.complete();
      await pumpEventQueue();
      expect(rig.conversation.sent.single, endsWith('要不要带伞'));
      expect(rig.conversation.sent.single, isNot(contains('明天天气怎么样')));
      rig.call.hangUp();
    });
  });

  // ── 第 1 轮审查修复：字幕同步与合流竞态 ──────────────────────────────

  group('审查修复：_heard 与合流时序', () {
    test('大耳朵先上屏；Flash 回来就在原地覆盖，不产生第二句', () async {
      // Flash 被压着不回：这时屏幕上就该是大耳朵的原词。
      final gate = Completer<void>();
      final rig = _MergeRig(judge: true, judgeGate: gate.future);
      await rig.call.start();
      rig.cloud.text = '吴当然已经打开了';
      rig.audio.emit(const SpeechStart(over: false));
      rig.audio.emit(Utterance(_MergeRig.wav, const Duration(seconds: 1)));
      await pumpEventQueue();

      expect(rig.call.heard, '吴当然已经打开了', reason: '不等 Flash，先上屏');

      // Flash 回来：原地覆盖，只有这一句。
      gate.complete();
      await pumpEventQueue();
      expect(rig.call.heard, '无障碍已经打开了');
      expect(rig.call.turns, hasLength(1));
      expect(rig.call.turns.single.you, '无障碍已经打开了');
      rig.call.hangUp();
    });

    test('对手机说的一句话：任务入口也同步更新 call.heard', () async {
      final rig = _MergeRig(task: true);
      await rig.call.start();
      rig.cloud.text = '用夸克查一下明天天气';
      rig.audio.emit(const SpeechStart(over: false));
      rig.audio.emit(Utterance(_MergeRig.wav, const Duration(seconds: 1)));
      await pumpEventQueue();

      expect(rig.call.heard, '用夸克查一下明天天气', reason: '手机任务那句也要上屏');
      expect(rig.call.turns.last.you, '用夸克查一下明天天气');
      rig.call.hangUp();
    });

    test('HUSH 路径同样把这句话写进 call.heard', () async {
      final rig = _MergeRig();
      await rig.call.start();
      rig.cloud.text = '讲个故事';
      rig.audio.emit(const SpeechStart(over: false));
      rig.audio.emit(Utterance(_MergeRig.wav, const Duration(seconds: 1)));
      await pumpEventQueue();
      rig.conversation.reply('从前有座山。', done: false);
      await pumpEventQueue();
      rig.outs.last.emit(const SpeechOutStarted());
      await pumpEventQueue();

      rig.cloud.text = '别念了';
      rig.audio.emit(const SpeechStart(over: true));
      rig.audio.emit(Utterance(_MergeRig.wav, const Duration(seconds: 1)));
      await pumpEventQueue();
      expect(rig.call.heard, '别念了', reason: '停在播报的这一句也要看得见');
      expect(rig.outs.last.stopped, isTrue);
      rig.call.hangUp();
    });

    test('合流：先取消旧轮再重发，顺序不颠倒', () async {
      final rig = _MergeRig(order: true);
      await rig.call.start();
      await rig.say('帮我查一下明天的安排');
      expect(rig.call.phase, CallPhase.thinking);

      await rig.say('顺便看看后天');
      // 记录的是「interrupt 之后才 send」：第 2 次 send 之前 interrupts 已经是 1。
      expect((rig.conversation as _OrderedConversation).order, ['send1', 'interrupt', 'send2']);
      expect(rig.conversation.sent.last, endsWith('帮我查一下明天的安排，顺便看看后天'));
      rig.call.hangUp();
    });
  });

  group('Batch 1 思考期补话合流', () {
    Future<_MergeRig> thinking() async {
      final rig = _MergeRig();
      await rig.call.start();
      await rig.say('帮我查一下明天的安排');
      expect(rig.call.phase, CallPhase.thinking);
      expect(rig.conversation.sent, hasLength(1));
      return rig;
    }

    test('她还没张嘴就补一句：取消旧轮，两句拼成一句重发', () async {
      final rig = await thinking();
      await rig.say('顺便看看后天');
      expect(rig.conversation.interrupts, 1, reason: '旧的还没出声的轮次要取消');
      expect(rig.conversation.sent, hasLength(2));
      expect(rig.conversation.sent.last, endsWith('帮我查一下明天的安排，顺便看看后天'));
      expect(rig.call.turns.last.you, '帮我查一下明天的安排，顺便看看后天', reason: '历史里只留完整的一句');
      rig.call.hangUp();
    });

    test('她已经开口了就不合流：那是新的一轮', () async {
      final rig = await thinking();
      // 这一轮已经开始读了：已经张嘴，后面这句不能当补话并进去。
      rig.conversation.reply('明天有三个会。', done: true);
      rig.outs.single.emit(const SpeechOutStarted());
      await pumpEventQueue();
      expect(rig.call.phase, CallPhase.speaking);
      final before = rig.conversation.interrupts;

      await rig.say('顺便看看后天');
      expect(rig.conversation.sent.last, endsWith('顺便看看后天'));
      expect(rig.conversation.sent.length, 2);
      // 这一次的 interrupt 是插话打断，不是合流：合流不会发生。
      expect(rig.conversation.interrupts - before, lessThanOrEqualTo(1));
      expect(rig.call.turns.last.you, '顺便看看后天');
      rig.call.hangUp();
    });

    test('合流最多 3 次：第 4 句不再并进去', () async {
      final rig = await thinking();
      for (var i = 0; i < 5; i++) {
        await rig.say('补第$i句');
      }
      // 首发 1 次 + 合流 3 次 = 4 次发送；后面两句各自是新的一轮。
      expect(rig.conversation.sent.length, 6);
      expect(rig.conversation.interrupts, 3, reason: '只有合流才取消旧轮');
      expect(rig.conversation.sent[3], contains('补第2句'), reason: '第 3 次合流仍然成立');
      expect(rig.conversation.sent[3], contains('补第1句'));
      // 第 4、5 句不再并进去：它们各自以自己的话发出。
      expect(rig.conversation.sent[4], '补第3句');
      expect(rig.conversation.sent[5], '补第4句');
      rig.call.hangUp();
    });
  });

}

/// 四期 P4-BUG-01: the phone's side of `dsh/speech` for one test — what was sent
/// over the channel, and the SpeechPlugin state those messages land on. The
/// start is modelled as SpeechPlugin.startCall does it: the permission check,
/// then `resetCall()`, then this call's own choice, before any capture; a start
/// that fails on the way out resets again. `callStop` (endCall) resets too.
/// Batch 1 §5.3：慢通道给出指定动作（默认 HANGUP）的通话。
class _HangupRig {
  _HangupRig({
    required VoiceJudgeAction action,
    required String goodbye,
    required Duration timeout,
  }) {
    call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => cloud,
      voice: () {
        final out = FakeOut();
        outs.add(out);
        return out;
      },
      choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
      confirmAfter: const Duration(milliseconds: 60),
      cueAfter: const Duration(milliseconds: 40),
      tuning: const VoiceTuning(fastSlowGate: true),
      turnJudge: (_) async => VoiceJudgeResult(action: action, source: 'fake', raw: action.name),
      hangupGoodbye: goodbye,
      hangupGoodbyeTimeout: timeout,
    );
  }

  final audio = FakeAudio();
  final cloud = FakeCloud();
  final conversation = FakeConversation();
  final outs = <FakeOut>[];
  late final VoiceCallController call;

  static final wav = Uint8List(44 + 32000);

  Future<void> say(String text) async {
    cloud.text = text;
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(wav, const Duration(seconds: 1)));
    await pumpEventQueue();
  }
}

/// Batch 1 §5.4：拼句缓冲与思考期合流用的一台通话。
class _MergeRig {
  _MergeRig({bool judge = false, bool order = false, bool task = false, Future<void>? judgeGate}) {
    final conv = order
        ? _OrderedConversation()
        : task
        ? _TaskFilterConversation()
        : _ObservableConversation();
    conversation = conv;
    call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => cloud,
      voice: () {
        final out = FakeOut();
        outs.add(out);
        return out;
      },
      choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
      confirmAfter: const Duration(milliseconds: 60),
      cueAfter: const Duration(milliseconds: 40),
      tuning: VoiceTuning(fastSlowGate: judge || task),
      turnJudge: (judge || task) ? _judge(judge: judge, gate: judgeGate) : null,
    );
  }

  /// [judge] 为真时按「同音纠错」答 TALK，否则按「浏览器任务」答。
  /// [gate] 非空则先把答案压住，用来验证大耳朵先上屏。
  static VoiceTurnJudge _judge({required bool judge, Future<void>? gate}) {
    const talk = VoiceJudgeResult(
      action: VoiceJudgeAction.talk,
      source: 'fake',
      correctedText: '无障碍已经打开了',
    );
    const browser = VoiceJudgeResult(
      action: VoiceJudgeAction.browserTask,
      source: 'fake',
      correctedText: '用夸克查一下明天天气',
      browserApp: '夸克',
    );
    return (ctx) async {
      if (gate != null) await gate;
      return judge ? talk : browser;
    };
  }

  final audio = FakeAudio();
  final cloud = FakeCloud();
  late final _ObservableConversation conversation;
  final outs = <FakeOut>[];
  late final VoiceCallController call;

  static final wav = Uint8List(44 + 32000);

  Future<void> say(String text) async {
    cloud.text = text;
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(wav, const Duration(seconds: 1)));
    await pumpEventQueue();
  }
}

/// The bits every rig conversation here shares: what was sent, how often it was
/// interrupted, and whether a reply was ever fed back.
class _ObservableConversation extends FakeConversation {}

/// Records the order of sends and interrupts, so the merge's "interrupt first,
/// then send" can be checked.
class _OrderedConversation extends _ObservableConversation {
  final order = <String>[];
  int _sends = 0;

  @override
  Future<bool> send(String text) async {
    _sends++;
    order.add('send$_sends');
    return super.send(text);
  }

  @override
  Future<void> interrupt() async {
    order.add('interrupt');
    return super.interrupt();
  }
}

/// A conversation that also follows one phone task.
class _TaskFilterConversation extends _ObservableConversation implements CallTaskSource, CallTaskRunner {
  final asked = <String>[];

  @override
  CallTaskRunner get tasks => this;

  @override
  bool handles(String text) => text.contains('夸克');

  @override
  Future<String?> take(String text) async {
    asked.add(text);
    return '正在查';
  }

  @override
  Stream<String> get announcements => const Stream<String>.empty();

  @override
  bool get cancelling => false;

  @override
  String? get status => null;

  @override
  void dispose() {}
}

class _Phone {
  final sent = <MethodCall>[];
  final starts = <Map<Object?, Object?>>[];
  bool duckOnOver = true;

  /// What `callStart` answers: "ok", "permission" or "microphone".
  String answer = 'ok';

  int get startCount => sent.where((c) => c.method == 'callStart').length;

  void clear() {
    sent.clear();
    starts.clear();
  }

  Future<Object?> handle(MethodCall call) async {
    sent.add(call);
    switch (call.method) {
      case 'callStart':
        final args = (call.arguments as Map).cast<Object?, Object?>();
        starts.add(args);
        return _startCall(args);
      case 'callSpeaker':
        return true;
      case 'callStop':
        // SpeechPlugin.endCall → resetCall: the call's choice goes with it.
        duckOnOver = true;
        return null;
      case 'open':
        return true;
      case 'write':
        return 0;
      case 'waiting':
        return 0;
    }
    return null;
  }

  String _startCall(Map<Object?, Object?> args) {
    if (answer == 'permission') return 'permission';
    duckOnOver = true; // resetCall()
    duckOnOver = (args['duckOnOver'] as bool?) ?? true;
    if (answer != 'ok') {
      duckOnOver = true; // the failed start cleans up on the way out
      return answer;
    }
    return 'ok';
  }
}

/// 四期 P4-BUG-01: a real [SpeechAudio] over the mocked `dsh/speech` channel
/// ([_Phone]), driven through the controller as the app drives it. Nothing here
/// doubles the Dart side: what it asserts is what goes over the wire.
class _ChannelCallRig {
  _ChannelCallRig(this.phone, VoiceTuning tuning) {
    audio = SpeechAudio(const MethodChannel('dsh/speech'));
    call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => FakeCloud(),
      voice: () {
        final out = FakeOut();
        outs.add(out);
        return out;
      },
      choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
      cueAfter: const Duration(milliseconds: 40),
      confirmAfter: const Duration(milliseconds: 60),
      tuning: tuning,
    );
  }

  final _Phone phone;
  final conversation = FakeConversation();
  final outs = <FakeOut>[];
  late final SpeechAudio audio;
  late final VoiceCallController call;
}

/// 三期: a voice that also counts what it played, like DeepSeekOut does.
class _PlayedOut extends FakeOut implements SpeechPlayedProgress {
  /// What this voice has played so far; null when it keeps no count.
  int? played;

  @override
  int? get playedMs => played;
}

/// 三期: a call over [_PlayedOut] voices, so the controller's own reading of the
/// played position can be checked.
class _PlayedRig {
  _PlayedRig(VoiceTuning tuning, {bool counts = true})
    : audio = FakeAudio(),
      cloud = FakeCloud() {
    call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => cloud,
      voice: () {
        final out = _PlayedOut();
        if (!counts) out.played = null;
        outs.add(out);
        return out;
      },
      choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
      cueAfter: const Duration(milliseconds: 40),
      tuning: tuning,
    );
  }

  final FakeAudio audio;
  final FakeCloud cloud;
  final conversation = FakeConversation();
  final outs = <_PlayedOut>[];
  late final VoiceCallController call;

  static final second = Uint8List(44 + 32000);

  Future<void> say(String text) async {
    cloud.text = text;
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(second, const Duration(seconds: 1)));
    await pumpEventQueue();
  }
}

/// A call reading its reply, over a voice that counts its playback.
Future<_PlayedRig> _playedSpeaking({required VoiceTuning tuning, bool counts = true}) async {
  final rig = _PlayedRig(tuning, counts: counts);
  await rig.call.start();
  await rig.say('今天天气怎么样');
  rig.conversation.reply('好的，我来详细说一说。');
  rig.outs.single.emit(const SpeechOutStarted());
  rig.outs.single.heard = '好的，';
  return rig;
}

/// 四期 P4-BUG-01: the phone as it answers the native ducking switch for a
/// start. It records the choice the call hands to its own `callStart` — the one
/// thing the realtime mode must never leave on. Everything else is [FakeAudio].
class _DuckAudio extends FakeAudio {
  final duckOnOverAsked = <bool>[];

  @override
  void duckOnOverForStart(bool on) {
    duckOnOverAsked.add(on);
    calls.add('duckOnOverForStart:$on');
    super.duckOnOverForStart(on);
  }
}

/// 三期: a call whose deadline and words come from one tuning (no explicit
/// confirmAfter — the app passes none either).
class _TunedRig {
  _TunedRig(VoiceTuning tuning, {Duration? confirmAfter})
    : audio = _DuckAudio(),
      cloud = FakeCloud() {
    call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => cloud,
      voice: () {
        final out = FakeOut();
        outs.add(out);
        return out;
      },
      choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
      cueAfter: const Duration(milliseconds: 40),
      confirmAfter: confirmAfter,
      tuning: tuning,
    );
  }

  final _DuckAudio audio;
  final FakeCloud cloud;
  final conversation = FakeConversation();
  final outs = <FakeOut>[];
  late final VoiceCallController call;

  static final second = Uint8List(44 + 32000);

  Future<void> say(String text) async {
    cloud.text = text;
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(second, const Duration(seconds: 1)));
    await pumpEventQueue();
  }
}

/// 四期 P4-BUG-01: a realtime call that is already reading the reply, over a
/// phone whose native ducking switch is on the record ([_DuckAudio]). It is
/// [_tunedSpeaking] and nothing else — a separate name so a test that owns the
/// native switch says so where it asks for the rig.
Future<_TunedRig> _duckSpeaking(VoiceTuning tuning) => _tunedSpeaking(tuning);

/// A call that has said its first exchange and is reading the reply.
Future<_TunedRig> _tunedSpeaking(VoiceTuning tuning, {Duration? confirmAfter}) async {
  final rig = _TunedRig(tuning, confirmAfter: confirmAfter);
  await rig.call.start();
  await rig.say('今天天气怎么样');
  rig.conversation.reply('好的，我来详细说一说。');
  rig.outs.single.emit(const SpeechOutStarted());
  rig.outs.single.heard = '好的，';
  return rig;
}