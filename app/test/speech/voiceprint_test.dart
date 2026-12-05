import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_app/speech/call/voice_call.dart';
import 'package:dsh_app/speech/call/voice_tuning.dart';
import 'package:dsh_app/speech/call/voice_turn_judge.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_out.dart';
import 'package:dsh_app/state/voiceprint_state.dart';
import 'package:dsh_app/voice/speaker_model_store.dart';
import 'package:dsh_app/voice/speaker_voiceprint.dart';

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

Uint8List _toneWav({required int amplitude, int frames = 50, int leadingSilent = 0, int trailingSilent = 0}) {
  final total = (leadingSilent + frames + trailingSilent) * 320;
  final samples = List<int>.filled(total, 0);
  final start = leadingSilent * 320;
  for (var i = 0; i < frames * 320; i++) {
    samples[start + i] = i.isEven ? amplitude : -amplitude;
  }
  return _pcmWav(samples);
}

Future<void> _pump() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('speaker_voiceprint math & profile', () {
    test('wavToActiveFloat32Samples strips silence and rejects too short', () {
      final wav = _toneWav(amplitude: 5000, frames: 50, leadingSilent: 20, trailingSilent: 20);
      final active = wavToActiveFloat32Samples(wav, minSamples: 14400);
      expect(active, isNotNull);
      expect(active!.length, lessThan(90 * 320));
      expect(active.length, greaterThanOrEqualTo(50 * 320));

      final tooShort = _toneWav(amplitude: 5000, frames: 10);
      expect(wavToActiveFloat32Samples(tooShort, minSamples: 14400), isNull);
      expect(wavToActiveFloat32Samples(Uint8List.fromList([1, 2, 3]), minSamples: 100), isNull);
    });

    test('OwnerVoiceprintProfile.verify distinguishes owner, uncertain, stranger, and dim mismatch', () {
      final profile = OwnerVoiceprintProfile(
        dim: 4,
        chatSamples: [
          Float32List.fromList([1, 0, 0, 0]),
          Float32List.fromList([0.98, 0.1, 0, 0]),
          Float32List.fromList([0.99, -0.1, 0, 0]),
        ],
        updatedAt: DateTime(2026, 11, 27),
      );

      final owner = profile.verify(Float32List.fromList([0.95, 0.1, 0, 0]));
      expect(owner.kind, SpeakerMatchKind.owner);
      expect(owner.score, greaterThanOrEqualTo(0.55));

      final uncertain = profile.verify(Float32List.fromList([0.45, 0.89, 0, 0]));
      expect(uncertain.kind, SpeakerMatchKind.uncertain);

      final stranger = profile.verify(Float32List.fromList([0, 1, 0, 0]));
      expect(stranger.kind, SpeakerMatchKind.stranger);
      expect(stranger.score, lessThan(0.35));

      final mismatch = profile.verify(Float32List.fromList([1, 0]));
      expect(mismatch.kind, SpeakerMatchKind.skipped);
    });

    test('OwnerVoiceprintStore saves, loads, and clears JSON profile', () async {
      final dir = await Directory.systemTemp.createTemp('vp_store_');
      addTearDown(() => dir.delete(recursive: true));
      final store = OwnerVoiceprintStore(File('${dir.path}/owner_profile.json'));
      expect(await store.load(), isNull);

      final profile = OwnerVoiceprintProfile(
        dim: 3,
        chatSamples: [Float32List.fromList([1, 0, 0])],
        updatedAt: DateTime.utc(2026, 11, 27),
      );
      await store.save(profile);
      final loaded = await store.load();
      expect(loaded, isNotNull);
      expect(loaded!.dim, 3);
      expect(loaded.samples.length, 1);

      await store.clear();
      expect(await store.load(), isNull);
    });
  });

  // ── Batch 2 §6.5：v1 兼容、v2 双样本集、350ms 短词、三档阈值 ──────────

  group('声纹配置文件 v2（Batch 2 §6.2）', () {
    final a = Float32List.fromList([1, 0, 0, 0]);
    final b = Float32List.fromList([0.98, 0.15, 0, 0]);
    final c = Float32List.fromList([0.99, -0.12, 0, 0]);

    test('v1 旧 JSON 照旧能读：samples 归入 chatSamples，唤醒时降级比它', () {
      final v1 = {
        'v': 1,
        'dim': 4,
        'samples': [
          [1, 0, 0, 0],
          [0.98, 0.15, 0, 0],
        ],
        'updatedAt': '2026-11-20T10:00:00.000Z',
      };
      final profile = OwnerVoiceprintProfile.fromJson(v1);
      expect(profile, isNotNull);
      expect(profile!.dim, 4);
      expect(profile.chatSamples, hasLength(2), reason: 'v1 的那一组样本归入日常样本');
      expect(profile.wakeSamples, isEmpty, reason: 'v1 没有唤醒词专属样本');
      expect(profile.updatedAt, DateTime.utc(2026, 11, 20, 10));
      // 唤醒评分没有专属样本时降级比日常样本，仍然比得出来。
      final score = profile.verifyWake(a);
      expect(score.kind, SpeakerMatchKind.owner);
    });

    test('v2 双样本集序列化后原样读回，wake 与 chat 各自独立', () {
      final profile = OwnerVoiceprintProfile(
        dim: 4,
        chatSamples: [a, b],
        wakeSamples: [a, c],
        updatedAt: DateTime.utc(2026, 11, 29, 8),
      );
      final restored = OwnerVoiceprintProfile.fromJson(profile.toJson());
      expect(restored, isNotNull);
      expect(restored!.chatSamples, hasLength(2));
      expect(restored.wakeSamples, hasLength(2));
      expect(restored.sensitivity, VoiceprintSensitivity.balanced);
      expect(restored.updatedAt, DateTime.utc(2026, 11, 29, 8));
      // 两组分别比对：一个只像唤醒词样本、不像日常样本的声音，
      // verifyWake 认成机主，而 verifyChat 的分数会低得多。
      final wakeOnly = Float32List.fromList([0.97, -0.2, 0, 0]);
      expect(profile.verifyWake(wakeOnly).kind, SpeakerMatchKind.owner);
      expect(
        profile.verifyChat(wakeOnly).score!,
        lessThan(profile.verifyWake(wakeOnly).score!),
        reason: '唤醒词样本与日常样本是分开比的两组',
      );
    });

    test('v2 的空 wakeSamples 仍能读：只录了日常短话也算已录入', () {
      final json = OwnerVoiceprintProfile(
        dim: 4,
        chatSamples: [a],
        updatedAt: DateTime.utc(2026, 11, 29),
      ).toJson();
      expect(json.containsKey('wakeSamples'), isFalse, reason: '没有唤醒词样本时不写这一项');
      final restored = OwnerVoiceprintProfile.fromJson(json);
      expect(restored, isNotNull);
      expect(restored!.wakeSamples, isEmpty);
      expect(restored.verifyChat(a).kind, SpeakerMatchKind.owner);
    });

    test('350 ms 的短唤醒词不再被 too_short 挡掉', () {
      // 5600 samples @16k = 350 ms，正是新设的下限。
      final wav = _toneWav(amplitude: 5000, frames: 18); // 18 × 320 = 5760 samples
      final active = wavToActiveFloat32Samples(wav, minSamples: 5600);
      expect(active, isNotNull, reason: '350 ms 的样本要能提出来');
      expect(active!.length, greaterThanOrEqualTo(5600));
      // 旧的 ≥ 0.8 s 门槛则还是会把它挡在外面。
      expect(wavToActiveFloat32Samples(wav, minSamples: 12800), isNull);
    });

    test('三档灵敏度：宽松 < 适中 < 严格；播报急停比唤醒各宽 0.06', () {
      expect(VoiceprintSensitivity.loose.wakeThreshold, 0.30);
      expect(VoiceprintSensitivity.balanced.wakeThreshold, 0.38);
      expect(VoiceprintSensitivity.strict.wakeThreshold, 0.46);
      for (final tier in VoiceprintSensitivity.values) {
        expect(tier.bargeInThreshold, closeTo(tier.wakeThreshold - 0.06, 1e-9));
      }
      expect(VoiceprintSensitivity.loose.chatOwnerThreshold, 0.42);
      expect(VoiceprintSensitivity.balanced.chatOwnerThreshold, 0.50);
      expect(VoiceprintSensitivity.strict.chatOwnerThreshold, 0.58);
      expect(VoiceprintSensitivity.loose.chatStrangerThreshold, 0.25);
      expect(VoiceprintSensitivity.balanced.chatStrangerThreshold, 0.30);
      expect(VoiceprintSensitivity.strict.chatStrangerThreshold, 0.36);
    });

    test('selfBaseline 温和钳位：样本之间本来就低时，阈值跟着往下贴一点', () {
      // 样本两两只在 0.55 上下：基准就是 0.55 左右。
      final tight = OwnerVoiceprintProfile(
        dim: 3,
        chatSamples: [Float32List.fromList([1, 0, 0]), Float32List.fromList([0.55, 0.84, 0])],
        updatedAt: DateTime.utc(2026, 11, 29),
      );
      expect(tight.selfBaseline, isNotNull);
      expect(tight.selfBaseline!, lessThan(0.9));
      // 适中档 0.50 没被抬高：钳位只往下贴，不往上顶。
      expect(clampByBaseline(0.50, tight.selfBaseline), lessThanOrEqualTo(0.50));
      // 严格档 0.58 会被贴到基准附近，但不会掉到 0.20 以下。
      final clamped = clampByBaseline(0.58, tight.selfBaseline);
      expect(clamped, lessThanOrEqualTo(0.58));
      expect(clamped, greaterThanOrEqualTo(0.20));
      // 没有基准时原样返回。
      expect(clampByBaseline(0.58, null), 0.58);
    });

    test('档位存盘与读回：宽松录的，读回来还是宽松', () {
      final profile = OwnerVoiceprintProfile(
        dim: 4,
        chatSamples: [a, b],
        wakeSamples: [a],
        updatedAt: DateTime.utc(2026, 11, 29),
        sensitivity: VoiceprintSensitivity.loose,
      );
      final restored = OwnerVoiceprintProfile.fromJson(profile.toJson());
      expect(restored!.sensitivity, VoiceprintSensitivity.loose);
      // 宽松档对同一段声音更愿意认成机主。
      final edge = Float32List.fromList([0.6, 0.8, 0, 0]);
      expect(
        profile.verifyWake(edge).kind,
        anyOf(SpeakerMatchKind.owner, SpeakerMatchKind.uncertain),
      );
      final strict = OwnerVoiceprintProfile(
        dim: 4,
        chatSamples: [a, b],
        wakeSamples: [a],
        updatedAt: DateTime.utc(2026, 11, 29),
        sensitivity: VoiceprintSensitivity.strict,
      );
      expect(strict.verifyWake(edge).score, profile.verifyWake(edge).score);
    });
  });

  group('SpeakerModelStore', () {
    test('downloads, verifies SHA-256, and reports installed', () async {
      final savedOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = savedOverrides);
      final payload = Uint8List.fromList(List<int>.generate(4096, (i) => i & 0xFF));
      final digest = sha256.convert(payload).toString();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.add(payload);
        await req.response.close();
      });

      final dir = await Directory.systemTemp.createTemp('vp_model_');
      addTearDown(() => dir.delete(recursive: true));
      final store = SpeakerModelStore(
        dir,
        hosts: ['http://127.0.0.1:${server.port}'],
        fileName: 'test_speaker.onnx',
        expectedBytes: payload.length,
        expectedSha256: digest,
      );

      expect(await store.installed(), isNull);
      final path = await store.download();
      expect(await File(path).exists(), isTrue);
      expect(await store.installed(), path);

      await store.delete();
      expect(await store.installed(), isNull);
    });
  });

  group('VoiceCallController voiceprint integration', () {
    late FakeAudio audio;
    late FakeConversation conversation;
    late FakeCloud cloud;
    late List<FakeOut> outs;
    late List<VoiceJudgeContext> judged;
    late VoiceJudgeAction nextJudgeAction;
    late SpeakerMatchResult nextSpeakerResult;

    VoiceCallController makeController({Future<void> Function(AcousticSample)? onAcousticSample}) {
      audio = FakeAudio();
      conversation = FakeConversation();
      cloud = FakeCloud();
      outs = [];
      judged = [];
      nextJudgeAction = VoiceJudgeAction.talk;
      nextSpeakerResult = SpeakerMatchResult.skipped;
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
        tuning: const VoiceTuning(fastSlowGate: true, voiceprintGuard: true),
        speakerVerifier: (_, {speechDuration}) async => nextSpeakerResult,
        onAcousticSample: onAcousticSample,
        turnJudge: (ctx) async {
          judged.add(ctx);
          return VoiceJudgeResult(action: nextJudgeAction, source: 'fake', raw: nextJudgeAction.name);
        },
      );
    }

    test('旁人插话不再硬杀：交给慢通道复核，IGNORE 才不接', () async {
      // Batch 2 §6.3.1：唤醒后声纹 stranger 不再直接丢弃，也不再直接停
      // 播报；只把声纹作为 judgeHint 附给 Flash。
      final call = makeController();
      await call.start();

      nextSpeakerResult = const SpeakerMatchResult(kind: SpeakerMatchKind.owner, score: 0.78, reason: 'owner');
      cloud.text = '讲个故事';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 1200)));
      await _pump();
      expect(conversation.sent, ['讲个故事']);

      conversation.reply('从前有座山，山里有座庙。', done: false);
      await _pump();
      outs.last.emit(const SpeechOutStarted());
      await _pump();

      // 旁人插话：进 slow judge，由它判是不是在对 AI 说话。
      nextSpeakerResult = const SpeakerMatchResult(kind: SpeakerMatchKind.stranger, score: 0.18, reason: 'stranger');
      nextJudgeAction = VoiceJudgeAction.ignore;
      cloud.text = '你晚上吃什么呀';
      audio.emit(const SpeechStart(over: true));
      await _pump();
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 1200)));
      await _pump();
      expect(judged.length, 1, reason: '声纹不硬杀：交给慢通道');
      expect(judged.single.speakerHint, contains('非机主旁人'));
      expect(outs.last.stopped, isFalse, reason: 'IGNORE 不停播报');
      expect(conversation.sent, ['讲个故事']);

      // 待机时旁人说话：同样先过慢通道，IGNORE 就不回。
      outs.last.emit(const SpeechOutDone());
      await _pump();
      cloud.text = '你晚上吃什么呀';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 1200)));
      await _pump();
      expect(judged.length, 2);
      expect(conversation.sent, ['讲个故事']);
      expect(call.phase, CallPhase.listening);
      call.hangUp();
    });

    test('机主在播报中插话：声纹 owner 照常进慢通道，TALK 就接', () async {
      final call = makeController();
      await call.start();

      nextSpeakerResult = const SpeakerMatchResult(kind: SpeakerMatchKind.owner, score: 0.80, reason: 'owner');
      cloud.text = '讲个故事';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 1200)));
      await _pump();
      conversation.reply('从前有座山。', done: false);
      await _pump();
      outs.last.emit(const SpeechOutStarted());
      await _pump();

      nextJudgeAction = VoiceJudgeAction.talk;
      cloud.text = '不对，我说的不是这个';
      audio.emit(const SpeechStart(over: true));
      await _pump();
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 1200)));
      await _pump();

      expect(judged.length, 1);
      expect(conversation.sent.last, '不对，我说的不是这个');
      call.hangUp();
    });

    test('idle far-field owner bypasses slow judge; uncertain invokes slow judge with speakerHint', () async {
      final call = makeController();
      await call.start();

      // Far-field + owner confirmed -> 0ms direct pass-through.
      nextSpeakerResult = const SpeakerMatchResult(kind: SpeakerMatchKind.owner, score: 0.72, reason: 'owner');
      cloud.text = '我在远一点问你个问题';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 300), const Duration(milliseconds: 1200)));
      await _pump();
      expect(judged, isEmpty);
      expect(conversation.sent, ['我在远一点问你个问题']);

      // Uncertain -> invokes slow judge with speakerHint.
      nextSpeakerResult = const SpeakerMatchResult(kind: SpeakerMatchKind.uncertain, score: 0.44, reason: 'uncertain');
      nextJudgeAction = VoiceJudgeAction.ignore;
      cloud.text = '好像在自言自语';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 1200)));
      await _pump();
      expect(judged.length, 1);
      expect(judged.single.speakerHint, contains('声纹不确定'));
      expect(conversation.sent, ['我在远一点问你个问题']);
      call.hangUp();
    });

    test('classifyVerifyWavDuration routes <0.35s to tooShort, 0.35-0.8s to wake, >=0.8s to chat', () {
      expect(classifyVerifyWavDuration(_toneWav(amplitude: 5000, frames: 10)), VoiceprintVerifyMode.tooShort);
      expect(classifyVerifyWavDuration(_toneWav(amplitude: 5000, frames: 20)), VoiceprintVerifyMode.wake);
      expect(classifyVerifyWavDuration(_toneWav(amplitude: 5000, frames: 45)), VoiceprintVerifyMode.chat);
    });

    test('chat and stop samples include speakerMatch and speakerScore', () async {
      final samples = <AcousticSample>[];
      final call = makeController(onAcousticSample: (s) async => samples.add(s));
      await call.start();

      nextSpeakerResult = const SpeakerMatchResult(kind: SpeakerMatchKind.owner, score: 0.72, reason: 'owner');
      cloud.text = '今天天气怎么样';
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 1200)));
      await _pump();

      final chatSample = samples.where((s) => s.action == 'chat').single;
      expect(chatSample.speakerMatch, 'owner');
      expect(chatSample.speakerScore, 0.72);

      call.hangUp();
    });

    test('trimActiveFloat32Samples strips silence and accepts 250ms (4000 samples)', () {
      final padded = Float32List(16000);
      for (var i = 6400; i < 6400 + 4000; i++) {
        padded[i] = i.isEven ? 0.2 : -0.2;
      }
      final trimmed = trimActiveFloat32Samples(padded, minSamples: 4000);
      expect(trimmed, isNotNull);
      expect(trimmed!.length, greaterThanOrEqualTo(4000));
      expect(trimmed.length, lessThan(10000));

      final tooShort = Float32List(16000);
      for (var i = 0; i < 2000; i++) {
        tooShort[i] = 0.2;
      }
      expect(trimActiveFloat32Samples(tooShort, minSamples: 4000), isNull);
    });

    test('OwnerVoiceprintProfile adaptiveSamples serialize, deduplicate, cap, and boost Top-2', () {
      final a = Float32List.fromList([1, 0, 0, 0]);
      final b = Float32List.fromList([0.2, 0.98, 0, 0]);
      final profile = OwnerVoiceprintProfile(
        dim: 4,
        chatSamples: [a],
        wakeSamples: [a],
        updatedAt: DateTime.utc(2026, 12, 1),
      );
      // Duplicate (> 0.96) is skipped.
      expect(profile.withAdaptiveSample(Float32List.fromList([0.99, 0.05, 0, 0])), isNull);

      // Distinct environment sample is added and serialized.
      final updated = profile.withAdaptiveSample(b, maxAdaptive: 2);
      expect(updated, isNotNull);
      expect(updated!.adaptiveSamples, hasLength(1));
      final restored = OwnerVoiceprintProfile.fromJson(updated.toJson());
      expect(restored!.adaptiveSamples, hasLength(1));
      expect(restored.verifyChat(b).kind, SpeakerMatchKind.owner);

      // Appending chat sample preserves wakeSamples & adaptiveSamples and caps at maxChat.
      final appended = restored.withAppendedChatSample(b, maxChat: 1);
      expect(appended.chatSamples, hasLength(1));
      expect(appended.wakeSamples, hasLength(1));
      expect(appended.adaptiveSamples, hasLength(1));
    });
  });
}
