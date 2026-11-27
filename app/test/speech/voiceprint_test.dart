import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_app/speech/call/voice_call.dart';
import 'package:dsh_app/speech/call/voice_tuning.dart';
import 'package:dsh_app/speech/call/voice_turn_judge.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_out.dart';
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
        samples: [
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
        samples: [Float32List.fromList([1, 0, 0])],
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

    VoiceCallController makeController() {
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
        tuning: const VoiceTuning(fastSlowGate: true, idleFarFieldGuard: true, voiceprintGuard: true),
        speakerVerifier: (_, {speechDuration}) async => nextSpeakerResult,
        turnJudge: (ctx) async {
          judged.add(ctx);
          return VoiceJudgeResult(action: nextJudgeAction, source: 'fake', raw: nextJudgeAction.name);
        },
      );
    }

    test('stranger speech during playback and idle is silently dropped without calling slow judge', () async {
      final call = makeController();
      await call.start();

      // Owner starts a turn.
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

      // Bystander talks over playback -> hard rejected by voiceprint, slow judge NOT called.
      nextSpeakerResult = const SpeakerMatchResult(kind: SpeakerMatchKind.stranger, score: 0.18, reason: 'stranger');
      cloud.text = '你晚上吃什么呀';
      audio.emit(const SpeechStart(over: true));
      call.live('你晚上吃什么呀');
      await _pump();
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 1200)));
      await _pump();
      expect(judged, isEmpty);
      expect(outs.last.stopped, isFalse);
      expect(conversation.sent, ['讲个故事']);

      // Finish playback -> idle bystander -> hard rejected, slow judge NOT called.
      outs.last.emit(const SpeechOutDone());
      await _pump();
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(_toneWav(amplitude: 6000), const Duration(milliseconds: 1200)));
      await _pump();
      expect(judged, isEmpty);
      expect(conversation.sent, ['讲个故事']);
      expect(call.phase, CallPhase.listening);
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
  });
}
