import 'dart:typed_data';

import 'package:dsh_app/speech/call/turn_words.dart';
import 'package:dsh_app/speech/call/voice_call.dart';
import 'package:dsh_app/speech/call/voice_tuning.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_out.dart';
import 'package:dsh_app/speech/speech_settings.dart';
import 'package:dsh_app/voice/speaker_voiceprint.dart';
import 'package:flutter_test/flutter_test.dart';

import 'speech_fakes.dart';

/// Batch 3 §7.4：待机 ↔ 唤醒。一台能待机的通话。
class _StandbyRig {
  _StandbyRig({
    int autoStandbySeconds = 30,
    List<String> wakeWords = const ['搭档', 'ライバル'],
    bool voiceprintGuard = false,
    SpeakerMatchResult? speaker,
    List<String>? transcripts,
  }) {
    this.speaker = speaker ?? SpeakerMatchResult.skipped;
    this.transcripts = transcripts ?? const [];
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
      tuning: VoiceTuning(
        fastSlowGate: true,
        voiceprintGuard: voiceprintGuard,
        wakeWords: wakeWords,
        wakeReplyText: '在呢',
        autoStandbySeconds: autoStandbySeconds,
      ),
      speakerVerifier: (_, {speechDuration}) async => this.speaker,
      wakeVerifier: (_, {speechDuration}) async => this.speaker,
      wakeWordVerifier: (_) async => kwsWake,
      bargeInVerifier: (_) async => kwsBargeIn,
      onStandbyChanged: (value) => standbyChanges.add(value),
    );
  }

  final audio = FakeAudio();
  final cloud = FakeCloud();
  final conversation = FakeConversation();
  final outs = <FakeOut>[];
  final standbyChanges = <bool>[];
  late final VoiceCallController call;
  late SpeakerMatchResult speaker;

  /// 待机 KWS 命中时的声纹结果（默认机主）。
  SpeakerMatchResult kwsWake = const SpeakerMatchResult(
    kind: SpeakerMatchKind.owner,
    score: 0.7,
    reason: 'owner',
  );

  /// 播报中 KWS 急停时的声纹结果（默认机主）。
  SpeakerMatchResult kwsBargeIn = const SpeakerMatchResult(
    kind: SpeakerMatchKind.owner,
    score: 0.7,
    reason: 'owner',
  );

  late List<String> transcripts;

  static final wav = Uint8List(44 + 32000);

  /// 说一句（[seconds] 决定时长，用来验证 >5 s 不识别）。
  Future<void> say(String text, {Duration duration = const Duration(seconds: 1)}) async {
    cloud.text = text;
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(wav, duration));
    await pumpEventQueue();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Batch 3 待机词表（turn_words）', () {
    test('asksStandby 只认整句，长句里带着不算', () {
      for (final word in ['先休息吧', '休息吧', '退下', '进入待机', '待机吧', '先待机', '没事了']) {
        expect(asksStandby(word), isTrue, reason: word);
        expect(asksStandby('$word。'), isTrue, reason: '$word。');
      }
      // 长句里含「休息」不是待机。
      expect(asksStandby('休息一下再继续'), isFalse);
      expect(asksStandby('我不想休息'), isFalse);
      expect(asksStandby(''), isFalse);
      // 和挂断是两件事。
      expect(asksStandby('挂了吧'), isFalse);
    });

    test('matchWakeWord：句首或标点后命中，剥离前缀与紧邻标点', () {
      final hit = matchWakeWord('搭档，帮我查一下明天天气', const ['搭档']);
      expect(hit, isNotNull);
      expect(hit!.word, '搭档');
      expect(hit.remainder, '帮我查一下明天天气');

      // 只喊一声：剩余为空。
      expect(matchWakeWord('搭档', const ['搭档'])!.remainder, isEmpty);
      expect(matchWakeWord('搭档！', const ['搭档'])!.remainder, isEmpty);

      // 句中出现不算：那不是在叫她。
      expect(matchWakeWord('我不喜欢搭档这个说法', const ['搭档']), isNull);

      // 日文唤醒词。
      final ja = matchWakeWord('ライバル、今日はどう？', const ['搭档', 'ライバル']);
      expect(ja, isNotNull);
      expect(ja!.word, 'ライバル');
      expect(ja.remainder, '今日はどう？');

      // 英文转写。
      expect(matchWakeWord('rival, what time is it', const ['搭档', 'rival'])!.remainder, 'what time is it');

      // 大小写不敏感。
      expect(matchWakeWord('Rival 你听得到吗', const ['rival'])!.remainder, '你听得到吗');

      expect(matchWakeWord('你好', const ['搭档']), isNull);
      expect(matchWakeWord('', const ['搭档']), isNull);
    });
  });

  group('Batch 3 待机设置（speech_settings）', () {
    test('默认值：两个唤醒词、应答「在呢」、30 秒自动待机', () {
      const settings = CallSettings();
      expect(settings.wakeWords, ['搭档', 'ライバル']);
      expect(settings.wakeReplyText, '在呢');
      expect(settings.autoStandbySeconds, 30);
      expect(CallSettings.autoStandbyChoices, [0, 15, 30, 60]);
      expect(CallSettings.maxWakeWords, 8);
    });

    test('normalizeWakeWords：去空白、去重（不分大小写）、限量 8 个', () {
      expect(normalizeWakeWords(['  搭档  ', '搭档', '', '  ', 'Rival', 'rival']), ['搭档', 'Rival']);
      final many = normalizeWakeWords([for (var i = 0; i < 20; i++) '词$i']);
      expect(many, hasLength(8));
      expect(normalizeWakeWords(const []), isEmpty);
    });

    test('copyWith 与持久化字段都能带上这三项', () {
      const settings = CallSettings();
      final next = settings.copyWith(
        wakeWords: const ['嘿'],
        wakeReplyText: '来了',
        autoStandbySeconds: 15,
      );
      expect(next.wakeWords, ['嘿']);
      expect(next.wakeReplyText, '来了');
      expect(next.autoStandbySeconds, 15);
    });
  });

  group('Batch 3 待机状态机（voice_call）', () {
    test('接通默认已唤醒；enterStandby / wakeUp 来回切并回调', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      expect(rig.call.standby, isFalse, reason: '刚接通默认已唤醒');

      rig.call.enterStandby();
      expect(rig.call.standby, isTrue);
      expect(rig.standbyChanges, [true]);

      rig.call.wakeUp();
      expect(rig.call.standby, isFalse);
      expect(rig.standbyChanges, [true, false]);
      rig.call.hangUp();
    });

    test('enterStandby 带 announce 会说一句确认', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      rig.call.enterStandby(announce: true);
      expect(rig.outs, hasLength(1));
      expect(rig.outs.single.added, ['好的，有事叫我']);
      rig.call.hangUp();
    });

    test('安静到时间自动待机', () async {
      final rig = _StandbyRig(autoStandbySeconds: 1);
      await rig.call.start();
      expect(rig.call.standby, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(rig.call.standby, isTrue);
      rig.call.hangUp();
    });

    test('倒计时为 0 就永不自动待机', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(rig.call.standby, isFalse);
      rig.call.hangUp();
    });

    test('说话/播报会重置倒计时', () async {
      final rig = _StandbyRig(autoStandbySeconds: 1);
      await rig.call.start();
      // 半途说一句：计时器重排。
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await rig.say('你好');
      expect(rig.call.standby, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(rig.call.standby, isFalse, reason: '刚说过话，不该已经待机');
      rig.call.hangUp();
    });

    test('语音口令「先休息吧」进待机并说一句', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      await rig.say('先休息吧');
      expect(rig.call.standby, isTrue);
      expect(rig.outs.last.added, ['好的，有事叫我']);
      // 这句话没有被当成聊天发出去。
      expect(rig.conversation.sent, isEmpty);
      rig.call.hangUp();
    });

    test('旁人说「先休息吧」不算：声纹挡住后交慢通道', () async {
      final rig = _StandbyRig(
        autoStandbySeconds: 0,
        voiceprintGuard: true,
        speaker: const SpeakerMatchResult(kind: SpeakerMatchKind.stranger, score: 0.1, reason: 'stranger'),
      );
      await rig.call.start();
      await rig.say('先休息吧');
      expect(rig.call.standby, isFalse, reason: '旁人不能让她待机');
      rig.call.hangUp();
    });
  });

  group('Batch 3 待机收音（§7.3）', () {
    test('待机时陌生人的音频被声纹直接刷掉，0 次调用 transcribe', () async {
      final rig = _StandbyRig(
        autoStandbySeconds: 0,
        voiceprintGuard: true,
        speaker: const SpeakerMatchResult(kind: SpeakerMatchKind.stranger, score: 0.12, reason: 'stranger'),
      );
      await rig.call.start();
      rig.call.enterStandby();
      final before = rig.cloud.heard.length;

      await rig.say('搭档');
      expect(rig.cloud.heard.length, before, reason: '声纹没过就不该识别');
      expect(rig.call.standby, isTrue, reason: '仍然是待机');
      expect(rig.conversation.sent, isEmpty);
      rig.call.hangUp();
    });

    test('机主待机说非唤醒词：不唤醒', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      rig.call.enterStandby();
      await rig.say('今天吃什么');
      expect(rig.call.standby, isTrue);
      expect(rig.conversation.sent, isEmpty);
      rig.call.hangUp();
    });

    test('机主只喊「搭档」：唤醒并应答「在呢」', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      rig.call.enterStandby();
      await rig.say('搭档');
      expect(rig.call.standby, isFalse);
      expect(rig.outs.last.added, ['在呢']);
      expect(rig.conversation.sent, isEmpty, reason: '只喊了一声，没有正文要发');
      rig.call.hangUp();
    });

    test('机主喊「ライバル」同样能唤醒', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      rig.call.enterStandby();
      await rig.say('ライバル');
      expect(rig.call.standby, isFalse);
      expect(rig.outs.last.added, ['在呢']);
      rig.call.hangUp();
    });

    test('机主连说「搭档，查一下明天天气」：直接唤醒并下发正文', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      rig.call.enterStandby();
      await rig.say('搭档，查一下明天天气');
      expect(rig.call.standby, isFalse);
      expect(rig.conversation.sent, ['查一下明天天气'], reason: '唤醒词要剥掉，正文直接下发');
      expect(rig.call.heard, '查一下明天天气');
      rig.call.hangUp();
    });

    test('KWS 急停：正在播报但没走过 SpeechStart 也能真停（n号 2）', () async {
      // 这是修的那条硬伤：_stopForWords 第一句是 `if (!_over) return;`，
      // KWS 命中时往往没有一次 SpeechStart，_over 还是 false，急停什么也没停。
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      await rig.say('讲个故事');
      rig.conversation.reply('从前有座山，山里有座庙。', done: false);
      await pumpEventQueue();
      rig.outs.last.emit(const SpeechOutStarted());
      await pumpEventQueue();
      expect(rig.call.phase, CallPhase.speaking);
      expect(rig.outs.last.stopped, isFalse);

      // 直接投一次 KWS 急停（模拟它自己开了一轮，_over 从未被置上）。
      await rig.call.kwsBargeIn(keyword: '停一下', pcm: Float32List(16000));
      expect(rig.outs.last.stopped, isTrue, reason: 'KWS 急停必须真的停掉播报');
      expect(rig.call.phase, CallPhase.hearing);
      rig.call.hangUp();
    });

    test('KWS 急停：正在念的内容里就有这个词时不硬停（台词冲突盾）', () async {
      // 她自己念了一句「等一下」：命中概率上是外放回来的回声，不能因此把自己叫停。
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      await rig.say('讲个故事');
      rig.conversation.reply('你先等一下，我马上就说完。', done: false);
      await pumpEventQueue();
      rig.outs.last.emit(const SpeechOutStarted());
      await pumpEventQueue();

      await rig.call.kwsBargeIn(keyword: '等一下', pcm: Float32List(16000));
      expect(rig.outs.last.stopped, isFalse, reason: '读到自己的话不算回声');
      expect(rig.call.phase, CallPhase.speaking);
      rig.call.hangUp();
    });

    test('KWS 急停：念的内容不含这个词就真停（对照）', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      await rig.say('讲个故事');
      rig.conversation.reply('从前有座山，山里有座庙。', done: false);
      await pumpEventQueue();
      rig.outs.last.emit(const SpeechOutStarted());
      await pumpEventQueue();

      await rig.call.kwsBargeIn(keyword: '等一下', pcm: Float32List(16000));
      expect(rig.outs.last.stopped, isTrue);
      rig.call.hangUp();
    });

    test('KWS 急停：旁人的急停被 50ms 声纹拦下（n号 4）', () async {
      // 声纹锁开着才会验；不开就是谁喊都算。
      final rig = _StandbyRig(autoStandbySeconds: 0, voiceprintGuard: true);
      rig.kwsBargeIn = const SpeakerMatchResult(
        kind: SpeakerMatchKind.stranger,
        score: 0.12,
        reason: 'stranger',
      );
      await rig.call.start();
      await rig.say('讲个故事');
      rig.conversation.reply('从前有座山。', done: false);
      await pumpEventQueue();
      rig.outs.last.emit(const SpeechOutStarted());
      await pumpEventQueue();

      await rig.call.kwsBargeIn(keyword: '停一下', pcm: Float32List(16000));
      expect(rig.outs.last.stopped, isFalse, reason: '旁人喊停不算');
      expect(rig.call.phase, CallPhase.speaking);
      rig.call.hangUp();
    });

    test('KWS 唤醒：声纹必须是 owner，uncertain 也不唤醒（n号 4）', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0, voiceprintGuard: true);
      rig.kwsWake = const SpeakerMatchResult(
        kind: SpeakerMatchKind.uncertain,
        score: 0.42,
        reason: 'uncertain',
      );
      await rig.call.start();
      rig.call.enterStandby();

      await rig.call.kwsWakeWord(Float32List(16000));
      expect(rig.call.standby, isTrue, reason: '不确定就不唤醒');
      rig.call.hangUp();
    });

    test('KWS 唤醒：owner 通过并应答（n号 4）', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      rig.call.enterStandby();

      await rig.call.kwsWakeWord(Float32List(16000));
      // 应答延迟一小会儿，给连说留出取消的窗口。
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      expect(rig.call.standby, isFalse);
      expect(rig.outs.last.added, ['在呢']);
      rig.call.hangUp();
    });

    test('KWS 唤醒后立刻连说：不抢播「在呢」，正文直接下发（n号 4）', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      rig.call.enterStandby();

      await rig.call.kwsWakeWord(Float32List(16000));
      // 应答还没到时间，正文就来了。
      rig.audio.emit(const SpeechStart(over: false));
      await rig.say('搭档，帮我查一下明天天气');

      expect(rig.call.standby, isFalse);
      expect(rig.conversation.sent, ['帮我查一下明天天气'], reason: '正文要直接下发');
      // 等到应答窗口过去，也不该再冒出一句「在呢」。
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      final said = rig.outs.expand((out) => out.added).toList();
      expect(said, isNot(contains('在呢')), reason: '说了正文就不抢应答');
      rig.call.hangUp();
    });

    test('待机时超过 5 秒的音频不识别', () async {
      final rig = _StandbyRig(autoStandbySeconds: 0);
      await rig.call.start();
      rig.call.enterStandby();
      final before = rig.cloud.heard.length;
      await rig.say('搭档', duration: const Duration(seconds: 6));
      expect(rig.cloud.heard.length, before);
      expect(rig.call.standby, isTrue);
      rig.call.hangUp();
    });
  });
}
