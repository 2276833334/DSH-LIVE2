import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_app/speech/call/browser_call_task.dart';
import 'package:dsh_app/speech/call/voice_call.dart';
import 'package:dsh_app/speech/call/voice_tuning.dart';
import 'package:dsh_app/speech/deepseek_speech.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_out.dart';
import 'package:flutter_test/flutter_test.dart';

import 'speech_fakes.dart';

/// Slow-chunk DeepSeek TTS fake for integration tests with real [DeepSeekOut]
/// and real [SpeechChunker] (40 ms PCM per chunk, controlled playback ticks).
class _ChunkedDeepSeek implements DeepSeekSpeech {
  final asked = <String>[];

  @override
  DeepSeekSpeechRoute get route => DeepSeekSpeechRoute.apiKey;

  @override
  Stream<Uint8List> synthesize(String text, {String voice = 'stella'}) async* {
    asked.add(text);
    // 160 ms of 24 kHz PCM16 per synthesized piece (4 x 40 ms ticks).
    final chunk = Uint8List(deepSeekTtsRate * 2 * 40 ~/ 1000);
    for (var i = 0; i < 4; i++) {
      yield chunk;
    }
  }

  @override
  Future<String> transcribe(Uint8List wav) async => '';

  @override
  void close() {}
}

class _RealOutRig {
  _RealOutRig({VoiceTuning tuning = const VoiceTuning(), bool liveCaptionsAvailable = true}) {
    call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => cloud,
      voice: () {
        final out = DeepSeekOut(() async => tts, audio, call: true, levels: true);
        outs.add(out);
        return out;
      },
      choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
      confirmAfter: const Duration(milliseconds: 60),
      cueAfter: const Duration(milliseconds: 40),
      tuning: tuning,
    )..setLiveCaptionsAvailable(liveCaptionsAvailable);
  }

  final audio = FakeAudio();
  final cloud = FakeCloud();
  final tts = _ChunkedDeepSeek();
  final conversation = FakeConversation();
  final outs = <DeepSeekOut>[];
  late final VoiceCallController call;

  static final wav = Uint8List(44 + 32000);

  Future<void> say(String text) async {
    cloud.text = text;
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(wav, const Duration(seconds: 1)));
    await pumpEventQueue();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('multiline reply with newlines resumes at exact spot with real DeepSeekOut', () async {
    final rig = _RealOutRig(tuning: const VoiceTuning(enabled: true));
    await rig.call.start();
    await rig.say('说说看');

    const fullReply = '第一句话说完了。\n第二句话也很长。\n第三句话收尾。';
    rig.conversation.reply(fullReply, done: true);
    await pumpEventQueue();

    final firstOut = rig.outs.single;
    rig.audio.emit(PlayEvent(firstOut.id, PlayPhase.start));
    // Play through all 4 ticks (160 ms) of the first piece ('第一句话说完了。'),
    // plus 2 ticks (80 ms) into the second piece ('第二句话也很长。').
    for (var i = 0; i < 6; i++) {
      rig.audio.emit(PlayLevel(firstOut.id, 0.5));
    }
    await pumpEventQueue();
    final heardBeforeStop = firstOut.heard;
    expect(heardBeforeStop, startsWith('第一句话说完了。第二句'));
    expect(heardBeforeStop, isNot(contains('\n')));

    // Interrupt with live words, then say '继续'.
    rig.audio.emit(const SpeechStart(over: true));
    rig.call.live('等等，换个条件');
    expect(firstOut.ended, isTrue);

    rig.cloud.text = '继续';
    rig.audio.emit(Utterance(_RealOutRig.wav, const Duration(milliseconds: 600)));
    await pumpEventQueue();

    expect(rig.outs, hasLength(2));
    // First DeepSeekOut asked 2 pieces ('第一句话说完了。', '第二句话也很长。\n第三句话收尾。').
    // Resumed DeepSeekOut should ask only the remaining tail, never restarting from piece 1.
    final resumedText = rig.tts.asked.skip(2).join();
    expect(resumedText, isNot(contains('第一句话说完了')));
    expect(resumedText, endsWith('第三句话收尾。'));
    rig.call.hangUp();
  });

  test('markdown reply suppresses 1-char homophone echo while forwarding quoted + new request', () async {
    final rig = _RealOutRig(tuning: const VoiceTuning(enabled: true));
    await rig.call.start();
    await rig.say('查一下');

    rig.conversation.reply('请打开[官网](https://example.com/docs)查看营业时间吧。');
    await pumpEventQueue();
    rig.audio.emit(PlayEvent(rig.outs.single.id, PlayPhase.start));

    // Pure echo of speakable text with 1 homophone typo ('查坎' vs '查看'): suppressed!
    rig.cloud.text = '打开官网查坎营业时间吧';
    rig.audio.emit(const SpeechStart(over: true));
    rig.audio.emit(Utterance(_RealOutRig.wav, const Duration(milliseconds: 800)));
    await pumpEventQueue();
    expect(rig.conversation.interrupts, 0);
    expect(rig.conversation.sent, hasLength(1));

    // Quoted + new request: must interrupt and forward.
    rig.cloud.text = '你说的打开官网查看营业时间是什么意思啊';
    rig.audio.emit(const SpeechStart(over: true));
    rig.audio.emit(Utterance(_RealOutRig.wav, const Duration(milliseconds: 900)));
    await pumpEventQueue();
    expect(rig.conversation.interrupts, 1);
    expect(rig.conversation.sent.last, '你说的打开官网查看营业时间是什么意思啊');
    rig.call.hangUp();
  });

  test('realtime tuning without live captions falls back to safe ducking and timeout', () async {
    final rig = _RealOutRig(
      tuning: const VoiceTuning(enabled: true, confirmAfter: Duration(milliseconds: 60)),
      liveCaptionsAvailable: false,
    );
    await rig.call.start();
    expect(rig.audio.calls, isNot(contains('duckOnOverForStart:false')));
    await rig.say('你好');
    rig.conversation.reply('好的，我来详细说一说。', done: true);
    await pumpEventQueue();
    rig.audio.emit(PlayEvent(rig.outs.single.id, PlayPhase.start));

    rig.audio.emit(const SpeechStart(over: true));
    expect(rig.audio.calls, contains('duck:${rig.outs.single.id}:true'));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(rig.outs.single.ended, isTrue);
    expect(rig.call.phase, CallPhase.hearing);
    rig.call.hangUp();
  });

  test('short cough with long total duration but <150ms speechDuration skips cloud ASR', () async {
    final rig = _RealOutRig();
    await rig.call.start();
    final before = rig.cloud.heard.length;
    rig.audio.emit(const SpeechStart(over: false));
    rig.audio.emit(Utterance(_RealOutRig.wav, const Duration(milliseconds: 920), speechDuration: const Duration(milliseconds: 120)));
    await pumpEventQueue();
    expect(rig.cloud.heard.length, before);
    expect(rig.call.phase, CallPhase.listening);
    rig.call.hangUp();
  });

  test('crisp 220ms short command like 等等 is NOT cough-skipped', () async {
    final rig = _RealOutRig();
    await rig.call.start();
    await rig.say('你好');
    rig.conversation.reply('好的，我来详细说一说今天的情况。', done: true);
    await pumpEventQueue();
    rig.audio.emit(PlayEvent(rig.outs.single.id, PlayPhase.start));

    rig.cloud.text = '等等';
    rig.audio.emit(const SpeechStart(over: true));
    rig.audio.emit(Utterance(_RealOutRig.wav, const Duration(milliseconds: 800), speechDuration: const Duration(milliseconds: 220)));
    await pumpEventQueue();
    expect(rig.outs.single.ended, isTrue);
    expect(rig.call.phase, CallPhase.listening);
    rig.call.hangUp();
  });

  test('task announcement does not clobber user heard transcript', () async {
    final conversation = _RealTaskConversation();
    final audio = FakeAudio();
    final cloud = FakeCloud('你好');
    final outs = <FakeOut>[];
    final call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => cloud,
      voice: () {
        final out = FakeOut();
        outs.add(out);
        return out;
      },
      choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
    );
    await call.start();
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(_RealOutRig.wav, const Duration(seconds: 1)));
    await pumpEventQueue();
    expect(call.heard, '你好');
    conversation.reply('好的。', done: true);
    await pumpEventQueue();
    outs.single.emit(const SpeechOutDone());
    await pumpEventQueue();

    conversation.word('任务做完了：营业到十点。');
    await pumpEventQueue();
    expect(call.heard, '你好');
    expect(call.reply, '任务做完了：营业到十点。');
    call.hangUp();
  });

  test('CallInfo updates telemetry and onAcousticSample records utterance metadata', () async {
    final samples = <AcousticSample>[];
    final audio = FakeAudio();
    final cloud = FakeCloud('打开官网');
    final conversation = FakeConversation();
    final call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => cloud,
      voice: FakeOut.new,
      choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
      onAcousticSample: (s) async => samples.add(s),
    );
    await call.start();
    audio.emit(const CallInfo(echoCancelled: true, gate: 'neural'));
    expect(call.echoCancelled, isTrue);
    expect(call.gateKind, 'neural');

    audio.emit(const SpeechStart(over: false));
    call.live('打开');
    audio.emit(Utterance(_RealOutRig.wav, const Duration(milliseconds: 950), speechDuration: const Duration(milliseconds: 420)));
    await pumpEventQueue();

    expect(samples, hasLength(1));
    expect(samples.single.echoCancelled, isTrue);
    expect(samples.single.gateKind, 'neural');
    expect(samples.single.speechMs, 420);
    expect(samples.single.liveCaption, '打开');
    expect(samples.single.rawText, '打开官网');
    expect(samples.single.action, 'chat');
    call.hangUp();
  });
}

class _RealTaskConversation extends FakeConversation implements CallTaskSource, CallTaskRunner {
  final _said = StreamController<String>.broadcast(sync: true);

  void word(String text) => _said.add(text);

  @override
  CallTaskRunner get tasks => this;

  @override
  bool handles(String text) => false;

  @override
  Future<String?> take(String text) async => null;

  @override
  Stream<String> get announcements => _said.stream;

  @override
  bool get cancelling => false;

  @override
  String? get status => null;
}
