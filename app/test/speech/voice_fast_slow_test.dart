import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:dsh_app/speech/call/browser_call_task.dart';
import 'package:dsh_app/speech/call/turn_words.dart';
import 'package:dsh_app/speech/call/voice_acoustics.dart';
import 'package:dsh_app/speech/call/voice_call.dart';
import 'package:dsh_app/speech/call/voice_tuning.dart';
import 'package:dsh_app/speech/call/voice_turn_judge.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_out.dart';
import 'package:dsh_app/voice/voice_hotword_learner.dart';

import 'speech_fakes.dart';

Uint8List _pcmWav(List<int> samples) {
  final pcmBytes = samples.length * 2;
  final out = Uint8List(44 + pcmBytes);
  final bd = ByteData.sublistView(out);
  void ascii(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      out[at + i] = s.codeUnitAt(i);
    }
  }

  ascii(0, 'RIFF');
  bd.setUint32(4, 36 + pcmBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, 1, Endian.little);
  bd.setUint16(22, 1, Endian.little);
  bd.setUint32(24, 16000, Endian.little);
  bd.setUint32(28, 32000, Endian.little);
  bd.setUint16(32, 2, Endian.little);
  bd.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  bd.setUint32(40, pcmBytes, Endian.little);
  for (var i = 0; i < samples.length; i++) {
    bd.setInt16(44 + i * 2, samples[i], Endian.little);
  }
  return out;
}

Uint8List _toneWav({required int amplitude, int frames = 20, int trailingSilentFrames = 0}) {
  final total = (frames + trailingSilentFrames) * 320;
  final samples = List<int>.filled(total, 0);
  for (var i = 0; i < frames * 320; i++) {
    samples[i] = i.isEven ? amplitude : -amplitude;
  }
  return _pcmWav(samples);
}

Future<void> _pump() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('voice_acoustics', () {
    test('classifies near, medium, far, and trailing-silence near speech', () {
      final near = analyzeWavAcoustics(_toneWav(amplitude: 6000));
      expect(near.proximity, VoiceProximity.near);
      expect(near.isFarField, isFalse);

      final medium = analyzeWavAcoustics(_toneWav(amplitude: 1200));
      expect(medium.proximity, VoiceProximity.medium);
      expect(medium.isFarField, isFalse);

      final far = analyzeWavAcoustics(_toneWav(amplitude: 300));
      expect(far.proximity, VoiceProximity.far);
      expect(far.isFarField, isTrue);

      final nearWithSilence = analyzeWavAcoustics(_toneWav(amplitude: 6000, frames: 10, trailingSilentFrames: 40));
      expect(nearWithSilence.proximity, VoiceProximity.near);

      final bad = analyzeWavAcoustics(Uint8List.fromList([1, 2, 3, 4]));
      expect(bad.proximity, VoiceProximity.unknown);
      expect(bad.isFarField, isFalse);
    });
  });

  group('turn_words fast & protocol intent', () {
    test('fastEmergencyStopCaption matches emergency stops and prefixes without false positives', () {
      expect(fastEmergencyStopCaption('停'), isTrue);
      expect(fastEmergencyStopCaption('停，等一下'), isTrue);
      expect(fastEmergencyStopCaption('等等，换个地方查'), isTrue);
      expect(fastEmergencyStopCaption('别念了'), isTrue);
      expect(fastEmergencyStopCaption('别晾了'), isTrue);
      expect(fastEmergencyStopCaption('别查了', hasActiveTask: true), isTrue);

      expect(fastEmergencyStopCaption('别查了', hasActiveTask: false), isFalse);
      expect(fastEmergencyStopCaption('停车场在哪'), isFalse);
      expect(fastEmergencyStopCaption('你今晚吃啥'), isFalse);
      expect(fastEmergencyStopCaption('帮我递一下纸巾'), isFalse);
    });

    test('classifyQuickIntent covers homophones and priority', () {
      expect(classifyQuickIntent('别晾了'), QuickCallIntent.hush);
      expect(classifyQuickIntent('算了别查了', hasActiveTask: true), QuickCallIntent.cancelTask);
      expect(classifyQuickIntent('查到哪了', hasActiveTask: true), QuickCallIntent.taskProgress);
      expect(classifyQuickIntent('继续', speaking: true), QuickCallIntent.resume);
      expect(classifyQuickIntent('等一下'), QuickCallIntent.stop);
      expect(classifyQuickIntent('嗯嗯'), QuickCallIntent.backchannel);
      expect(classifyQuickIntent('不对我说的不是这个'), QuickCallIntent.none);
    });
  });

  group('voice_turn_judge', () {
    test('parseVoiceJudgeAction handles all 5 labels and malformed fallback', () {
      expect(parseVoiceJudgeAction('IGNORE', hasActiveTask: false), VoiceJudgeAction.ignore);
      expect(parseVoiceJudgeAction('TALK', hasActiveTask: false), VoiceJudgeAction.talk);
      expect(parseVoiceJudgeAction('HUSH', hasActiveTask: false), VoiceJudgeAction.hush);
      expect(parseVoiceJudgeAction('STOP', hasActiveTask: false), VoiceJudgeAction.stop);
      expect(parseVoiceJudgeAction('CANCEL_TASK', hasActiveTask: true), VoiceJudgeAction.cancelTask);
      expect(parseVoiceJudgeAction('CANCEL_TASK', hasActiveTask: false), VoiceJudgeAction.talk);
      expect(parseVoiceJudgeAction('something unexpected', hasActiveTask: false), VoiceJudgeAction.talk);
    });

    test('judgeVoiceTurnWithClientOrKey falls back to direct API key when rpcCall is null', () async {
      final client = MockClient((request) async {
        expect(request.headers['x-api-key'], 'sk-test-key');
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body['model'], 'deepseek-flash');
        expect(body['thinking'], {'type': 'disabled'});
        return http.Response(
          jsonEncode({
            'content': [
              {'type': 'text', 'text': 'IGNORE'},
            ],
          }),
          200,
        );
      });

      final result = await judgeVoiceTurnWithClientOrKey(
        context: const VoiceJudgeContext(
          utterance: '帮我递一下纸巾',
          speaking: true,
          currentReading: '明天上海天气晴朗',
          recentTurns: [VoiceJudgeTurn(you: '明天天气怎么样', her: '明天上海天气晴朗')],
          proximity: VoiceProximity.near,
          rmsDbfs: -20.0,
          hasActiveTask: false,
        ),
        rpcCall: null,
        apiKey: 'sk-test-key',
        httpClient: () => client,
      );

      expect(result.action, VoiceJudgeAction.ignore);
      expect(result.source, 'direct');
    });
  });

  group('VoiceCallController fast/slow dual channel', () {
    late FakeAudio audio;
    late FakeConversation conversation;
    late FakeCloud cloud;
    late List<FakeOut> outs;
    late List<VoiceJudgeContext> judged;
    late VoiceJudgeAction nextAction;

    VoiceCallController makeController({
      VoiceTuning tuning = const VoiceTuning(fastSlowGate: true, idleFarFieldGuard: true),
      bool failJudge = false,
    }) {
      audio = FakeAudio();
      conversation = FakeConversation();
      cloud = FakeCloud();
      outs = [];
      judged = [];
      nextAction = VoiceJudgeAction.talk;
      return VoiceCallController(
        audio: audio,
        conversation: conversation,
        recognizer: () async => cloud,
        voice: () {
          final out = FakeOut();
          outs.add(out);
          return out;
        },
        choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.normal),
        tuning: tuning,
        turnJudge: (ctx) async {
          judged.add(ctx);
          if (failJudge) throw StateError('judge failed');
          return VoiceJudgeResult(action: nextAction, source: 'fake', raw: nextAction.name, latencyMs: 12);
        },
      );
    }

    test('during playback: bystander 8+ chars does NOT fast-stop; slow IGNORE resumes cleanly', () async {
      final call = makeController();
      await call.start();

      cloud.text = '讲个故事';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();
      conversation.reply('从前有座山，山里有座庙，庙里有个老和尚在讲故事。', done: false);
      await _pump();
      outs.last.emit(const SpeechOutStarted());
      await _pump();
      expect(call.phase, CallPhase.speaking);

      nextAction = VoiceJudgeAction.ignore;
      cloud.text = '帮我递一下纸巾好吗';
      audio.emit(const SpeechStart(over: true));
      call.live('帮我递一下纸巾好吗');
      await _pump();
      // Fast channel must NOT stop playback on non-emergency 9-char speech.
      expect(outs.last.stopped, isFalse);
      expect(call.phase, CallPhase.speaking);

      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();

      expect(judged.length, 1);
      expect(judged.single.speaking, isTrue);
      expect(outs.last.stopped, isFalse);
      expect(conversation.sent, ['讲个故事']);
      expect(call.turns.length, 1);
      expect(call.phase, CallPhase.speaking);
      call.hangUp();
    });

    test('during playback: genuine interruption -> slow TALK cuts playback and sends', () async {
      final call = makeController();
      await call.start();

      cloud.text = '讲个故事';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();
      conversation.reply('今天北京晴朗，最高气温二十五度。', done: false);
      await _pump();
      outs.last.emit(const SpeechOutStarted());
      await _pump();

      nextAction = VoiceJudgeAction.talk;
      cloud.text = '不对，我说的不是这个';
      audio.emit(const SpeechStart(over: true));
      call.live('不对我说的不是这个');
      await _pump();
      expect(outs.last.stopped, isFalse);

      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();

      expect(judged.length, 1);
      expect(outs.last.stopped, isTrue);
      expect(conversation.sent.length, 2);
      expect(conversation.sent.last, '不对，我说的不是这个');
      call.hangUp();
    });

    test('during playback: one-breath emergency stop cuts immediately in fast channel and skips slow judge', () async {
      final call = makeController();
      await call.start();

      cloud.text = '讲个故事';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();
      conversation.reply('从前有座山，山里有座庙。', done: false);
      await _pump();
      outs.last.emit(const SpeechOutStarted());
      await _pump();

      cloud.text = '等等，换个方案';
      audio.emit(const SpeechStart(over: true));
      call.live('等等，换个方案');
      await _pump();
      expect(outs.last.stopped, isTrue);

      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();

      expect(judged, isEmpty);
      expect(conversation.sent.last, '等等，换个方案');
      call.hangUp();
    });

    test('Scheme B idle far-field guard: near-field skips judge; far-field invokes judge', () async {
      final call = makeController();
      await call.start();

      // Near-field idle: direct pass-through without calling judge.
      cloud.text = '你好';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();
      expect(judged, isEmpty);
      expect(conversation.sent, ['你好']);
      conversation.reply('你好呀', done: true);
      await _pump();
      outs.last.emit(const SpeechOutStarted());
      outs.last.emit(const SpeechOutDone());
      await _pump();

      // Far-field idle + IGNORE: dropped silently.
      nextAction = VoiceJudgeAction.ignore;
      cloud.text = '电视里在放新闻';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 300), const Duration(milliseconds: 600)));
      await _pump();
      expect(judged.length, 1);
      expect(judged.single.speaking, isFalse);
      expect(judged.single.proximity, VoiceProximity.far);
      expect(conversation.sent, ['你好']);
      expect(call.phase, CallPhase.listening);

      // Far-field idle + TALK: sent to conversation.
      nextAction = VoiceJudgeAction.talk;
      cloud.text = '帮我定个闹钟';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 300), const Duration(milliseconds: 600)));
      await _pump();
      expect(judged.length, 2);
      expect(conversation.sent, ['你好', '帮我定个闹钟']);
      call.hangUp();
    });

    test('slow judge error fails open to TALK', () async {
      final call = makeController(failJudge: true);
      await call.start();

      cloud.text = '帮我查一下';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 300), const Duration(milliseconds: 600)));
      await _pump();
      expect(judged.length, 1);
      expect(conversation.sent, ['帮我查一下']);
      call.hangUp();
    });

    test('isolated punctuation is never sent to chat or slow judge', () async {
      final call = makeController();
      await call.start();

      cloud.text = '.';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();
      expect(judged, isEmpty);
      expect(conversation.sent, isEmpty);
      expect(call.phase, CallPhase.listening);

      cloud.text = '。';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();
      expect(judged, isEmpty);
      expect(conversation.sent, isEmpty);
      call.hangUp();
    });

    test('dual-ear rescue uses last non-empty liveCaption when cloud returns empty or punctuation', () async {
      final call = makeController();
      await call.start();

      cloud.text = '.';
      audio.emit(const SpeechStart(over: false));
      call.live('哈喽哈喽');
      call.live(''); // simulates premature reset before Utterance arrives
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();

      expect(conversation.sent, ['哈喽哈喽']);
      call.hangUp();
    });

    test('buildVoiceJudgePrompt does not misreport near-field idle as far-field', () {
      final prompt = buildVoiceJudgePrompt(
        const VoiceJudgeContext(
          utterance: '哈喽哈喽',
          speaking: false,
          currentReading: '',
          recentTurns: [],
          proximity: VoiceProximity.near,
          rmsDbfs: -12.0,
          hasActiveTask: false,
        ),
      );
      expect(prompt.user, contains('近中场人声'));
      expect(prompt.user, isNot(contains('远场弱声')));
    });

    test('parseVoiceJudgeResponse parses compact JSON and plain-label fallback', () {
      final browser = parseVoiceJudgeResponse(
        '{"action":"BROWSER_TASK","text":"用夸克查一下故宫门票多少钱","app":"跨克"}',
        hasActiveTask: false,
        source: 'test',
        latencyMs: 10,
      );
      expect(browser.action, VoiceJudgeAction.browserTask);
      expect(browser.correctedText, '用夸克查一下故宫门票多少钱');
      expect(browser.browserApp, '夸克');

      final talk = parseVoiceJudgeResponse(
        '{"action":"TALK","text":"无障碍已经打开了，放一首温柔翻唱"}',
        hasActiveTask: false,
        source: 'test',
        latencyMs: 10,
      );
      expect(talk.action, VoiceJudgeAction.talk);
      expect(talk.correctedText, '无障碍已经打开了，放一首温柔翻唱');

      final progress = parseVoiceJudgeResponse('TASK_PROGRESS', hasActiveTask: true, source: 'test', latencyMs: 5);
      expect(progress.action, VoiceJudgeAction.taskProgress);
    });
  });

  group('VoiceCallController A1 smart routing', () {
    test('smart router triggers browser task, blocks refused tasks, and applies homophone correction', () async {
      final audio = FakeAudio();
      final conversation = _SmartFakeConversation();
      final cloud = FakeCloud();
      final outs = <FakeOut>[];
      late VoiceJudgeResult nextResult;

      final call = VoiceCallController(
        audio: audio,
        conversation: conversation,
        recognizer: () async => cloud,
        voice: () {
          final out = FakeOut();
          outs.add(out);
          return out;
        },
        choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.normal),
        tuning: const VoiceTuning(fastSlowGate: true, idleFarFieldGuard: true),
        turnJudge: (_) async => nextResult,
      );
      await call.start();

      // 1. Natural browser task routed via smart judge.
      nextResult = const VoiceJudgeResult(
        action: VoiceJudgeAction.browserTask,
        source: 'test',
        correctedText: '用夸克查一下海底捞几点关门',
        browserApp: '夸克',
      );
      cloud.text = '用挂科查一下海底捞几点关门';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();
      expect(conversation.smartTasks.browserRequests.single.ask, '用夸克查一下海底捞几点关门');
      expect(conversation.smartTasks.browserRequests.single.app, '夸克');
      expect(conversation.sent, isEmpty);
      outs.last.emit(const SpeechOutStarted());
      outs.last.emit(const SpeechOutDone());
      await _pump();

      // 2. Refused security text is blocked from browser task even if judge says BROWSER_TASK.
      nextResult = const VoiceJudgeResult(
        action: VoiceJudgeAction.browserTask,
        source: 'test',
        correctedText: '帮我打开微信登录并转账',
      );
      cloud.text = '帮我打开微信登录并转账';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();
      expect(conversation.smartTasks.browserRequests.length, 1);
      expect(conversation.sent, ['帮我打开微信登录并转账']);

      // 3. Near-field smartRouteCandidate is never dropped by accidental IGNORE.
      nextResult = const VoiceJudgeResult(
        action: VoiceJudgeAction.ignore,
        source: 'test',
        correctedText: '无障碍已经打开了，去QQ音乐放歌',
      );
      cloud.text = '吴当然已经打开了，去QQ音乐放歌';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();
      expect(conversation.sent.last, '无障碍已经打开了，去QQ音乐放歌');
      call.hangUp();
    });

    test('dynamic hotwords trigger smart route, pass hotwordHint, and emit learning records on hangUp', () async {
      expect(
        isLikelySmartRouteCandidate('去学习通看看', hasActiveTask: false, dynamicHotwords: const ['学习通']),
        isTrue,
      );

      final audio = FakeAudio();
      final conversation = _SmartFakeConversation();
      final cloud = FakeCloud();
      final judgedContexts = <VoiceJudgeContext>[];
      List<CallLearningRecord>? learned;

      final call = VoiceCallController(
        audio: audio,
        conversation: conversation,
        recognizer: () async => cloud,
        voice: () => FakeOut(),
        choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.normal),
        tuning: const VoiceTuning(fastSlowGate: true, idleFarFieldGuard: true),
        hotwordHintProvider: () => '已装App：学习通\n机主专词：无极电竞',
        dynamicHotwordsProvider: () => const ['学习通', '无极电竞'],
        onCallEndedLearn: (records) => learned = records,
        turnJudge: (ctx) async {
          judgedContexts.add(ctx);
          return const VoiceJudgeResult(
            action: VoiceJudgeAction.talk,
            source: 'test',
            correctedText: '帮我导航到无极电竞',
          );
        },
      );
      await call.start();

      cloud.text = '帮我导航到5G电竞';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();

      cloud.text = '去学习通看看';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 600)));
      await _pump();

      expect(judgedContexts.length, 2);
      expect(judgedContexts.first.hotwordHint, contains('无极电竞'));
      expect(conversation.sent.first, '帮我导航到无极电竞');

      call.hangUp();
      expect(learned, isNotNull);
      expect(learned!.length, 2);
      expect(learned!.first.rawText, '帮我导航到5G电竞');
      expect(learned!.first.correctedText, '帮我导航到无极电竞');
    });
  });
}

class _SmartFakeTaskRunner implements CallTaskRunner, SmartCallTaskRunner {
  final browserRequests = <BrowserTaskRequest>[];

  @override
  Stream<String> get announcements => const Stream.empty();

  @override
  bool get cancelling => false;

  @override
  String? get status => null;

  @override
  bool handles(String text) => false;

  @override
  Future<String?> take(String text) async => null;

  @override
  void dispose() {}

  @override
  bool get smartEligible => true;

  @override
  Future<String?> takeBrowserTask(BrowserTaskRequest request) async {
    if (isRefusedBrowserTaskText(request.ask)) return null;
    browserRequests.add(request);
    return request.opening;
  }

  @override
  Future<String?> takeProgress() async => '正在查看页面';

  @override
  Future<String?> takeCancel() async => '正在取消';
}

class _SmartFakeConversation extends FakeConversation implements CallTaskSource {
  final smartTasks = _SmartFakeTaskRunner();

  @override
  CallTaskRunner? get tasks => smartTasks;
}
