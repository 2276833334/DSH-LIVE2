import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dsh_app/speech/call/voice_call.dart';
import 'package:dsh_app/speech/call/voice_tuning.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_settings.dart';
import 'package:dsh_app/speech/voice_cloud.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'speech_fakes.dart';

/// Synthesizes a valid 16 kHz mono PCM16 WAV buffer of [durationMs] ms.
Uint8List buildTestWav(int durationMs, {int amplitude = 0}) {
  const rate = 16000;
  final samples = rate * durationMs ~/ 1000;
  final dataBytes = samples * 2;
  final out = ByteData(44 + dataBytes);
  void ascii(int offset, String s) {
    for (var i = 0; i < s.length; i++) {
      out.setUint8(offset + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  out.setUint32(4, 36 + dataBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  out.setUint32(16, 16, Endian.little);
  out.setUint16(20, 1, Endian.little);
  out.setUint16(22, 1, Endian.little);
  out.setUint32(24, rate, Endian.little);
  out.setUint32(28, rate * 2, Endian.little);
  out.setUint16(32, 2, Endian.little);
  out.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  out.setUint32(40, dataBytes, Endian.little);
  if (amplitude > 0) {
    for (var i = 0; i < samples; i++) {
      final v = (amplitude * math.sin(2 * math.pi * 440 * i / rate)).round().clamp(-32767, 32767);
      out.setInt16(44 + i * 2, v, Endian.little);
    }
  }
  return out.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('OpenAiVoiceCloud omits empty language/prompt and sends configured values', () async {
    final capturedBodies = <String>[];
    http.Client mockClient() => MockClient((request) async {
      capturedBodies.add(utf8.decode(request.bodyBytes, allowMalformed: true));
      return http.Response.bytes(
        utf8.encode(jsonEncode({'text': '打开夸克查营业时间'})),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final bare = OpenAiVoiceCloud(
      const CloudAsrSettings(base: 'https://asr.example.com/v1', model: 'whisper-1'),
      mockClient,
    );
    expect(await bare.transcribe(buildTestWav(500)), '打开夸克查营业时间');
    expect(capturedBodies.single, isNot(contains('name="language"')));
    expect(capturedBodies.single, isNot(contains('name="prompt"')));

    capturedBodies.clear();
    final configured = OpenAiVoiceCloud(
      const CloudAsrSettings(
        base: 'https://asr.example.com/v1',
        model: 'FunAudioLLM/SenseVoiceSmall',
        language: 'zh',
        prompt: 'DSH Go、夸克、营业时间',
      ),
      mockClient,
    );
    expect(await configured.transcribe(buildTestWav(500)), '打开夸克查营业时间');
    expect(capturedBodies.single, contains('name="language"'));
    expect(capturedBodies.single, contains('zh'));
    expect(capturedBodies.single, contains('name="prompt"'));
    expect(capturedBodies.single, contains('DSH Go、夸克、营业时间'));
  });

  test('WAV replay pipeline filters coughs, routes speech, and records samples', () async {
    final audio = FakeAudio();
    final cloud = FakeCloud();
    final conversation = FakeConversation();
    final samples = <AcousticSample>[];
    final call = VoiceCallController(
      audio: audio,
      conversation: conversation,
      recognizer: () async => cloud,
      voice: FakeOut.new,
      choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.normal),
      tuning: const VoiceTuning(enabled: true),
      onAcousticSample: (s) async => samples.add(s),
    );
    await call.start();
    audio.emit(const CallInfo(echoCancelled: true, gate: 'neural'));

    // 1. Short cough WAV: 920 ms total with preroll+quiet, 40 ms speech -> skipped.
    final coughWav = buildTestWav(920, amplitude: 8000);
    expect(String.fromCharCodes(coughWav.sublist(0, 4)), 'RIFF');
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(coughWav, const Duration(milliseconds: 920), speechDuration: const Duration(milliseconds: 40)));
    await pumpEventQueue();
    expect(cloud.heard, isEmpty);
    expect(samples.last.action, 'cough_skip');

    // 2. Real speech WAV: 1200 ms total, 600 ms net speech -> transcribed & sent.
    cloud.text = '今天天气怎么样';
    final speechWav = buildTestWav(1200, amplitude: 12000);
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(speechWav, const Duration(milliseconds: 1200), speechDuration: const Duration(milliseconds: 600)));
    await pumpEventQueue();
    expect(cloud.heard, hasLength(1));
    expect(cloud.heard.single.length, 44 + 16000 * 2 * 1200 ~/ 1000);
    expect(conversation.sent.single, '今天天气怎么样');
    expect(samples.last.action, 'chat');
    call.hangUp();
  });
}
