import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_app/speech/deepseek_speech.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_out.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';

import 'speech_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('speakable', () {
    test('drops code, tables, images and link addresses; keeps the words', () {
      const reply = '''
## 结果

先看**重点**：[文档](https://example.com/doc) 写得很清楚。

```dart
print('不读');
```

| 列 | 值 |
| --- | --- |
| a | 1 |

![图](x.png)
- 第一条
- 第二条 `inline` 也读
''';
      final text = speakable(reply);
      expect(text, contains('结果'));
      expect(text, contains('先看重点：文档 写得很清楚。'));
      expect(text, contains('第一条'));
      expect(text, contains('第二条 inline 也读'));
      expect(text, isNot(contains('print')));
      expect(text, isNot(contains('|')));
      expect(text, isNot(contains('example.com')));
      expect(text, isNot(contains('**')));
      expect(text, isNot(contains('#')));
    });

    test('nothing readable is empty', () => expect(speakable('```\ncode\n```'), isEmpty));
  });

  group('SpeechChunker', () {
    test('the first piece is short; later ones are grouped', () {
      final chunker = SpeechChunker(first: 3, target: 20, max: 60);
      chunker.add('好的。我来看看今天的天气情况。北京晴，');
      final now = chunker.take();
      expect(now, ['好的。']);
      chunker.add('最高二十度。上海有雨，记得带伞。');
      final rest = [...now.skip(1), ...chunker.take(final_: true)];
      expect(rest.join(), '我来看看今天的天气情况。北京晴，最高二十度。上海有雨，记得带伞。');
      for (final piece in rest.take(rest.length - 1)) {
        expect(piece.length, greaterThanOrEqualTo(12));
      }
    });

    test('waits for a sentence end while text is still coming', () {
      final chunker = SpeechChunker(first: 4);
      chunker.add('今天天气');
      expect(chunker.take(), isEmpty);
      chunker.add('很好。');
      expect(chunker.take(), ['今天天气很好。']);
    });

    test('a very long sentence is cut at a pause before max', () {
      final chunker = SpeechChunker(first: 4, max: 20);
      chunker.add('这是一个非常非常长的句子，里面没有句号一直说下去一直说下去');
      final pieces = chunker.take();
      expect(pieces.first, endsWith('，'));
      expect(pieces.first.length, lessThanOrEqualTo(20));
    });

    test('the first piece goes at a comma once long enough; later ones wait for a sentence', () {
      final chunker = SpeechChunker(first: 8, target: 20, max: 60);
      chunker.add('好的，这周末北京以晴为主，周六最高二十度');
      // 「好的，」 is too short to go alone; the next comma is far enough.
      expect(chunker.take(), ['好的，这周末北京以晴为主，']);
      chunker.add('，周日有小雨。');
      // Later pieces stop at sentence ends only.
      expect(chunker.take(), isEmpty);
      expect(chunker.take(final_: true), ['周六最高二十度，周日有小雨。']);
    });

    test('a number or a time is not a pause', () {
      final chunker = SpeechChunker(first: 4);
      chunker.add('门票是1,000元，3:30开门');
      expect(chunker.take(), ['门票是1,000元，']);
    });

    test('pieces with no letters or digits are dropped', () {
      final chunker = SpeechChunker(first: 1);
      chunker.add('……\n好。');
      expect(chunker.take(final_: true), ['好。']);
    });
  });

  group('DeepSeekOut', () {
    test('pending diagnostic persistence never reorders synthesis requests', () async {
      const channel = MethodChannel('dsh/diagnostics');
      final writes = Completer<void>();
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async => writes.future);
      addTearDown(() {
        if (!writes.isCompleted) writes.complete();
        messenger.setMockMethodCallHandler(channel, null);
      });
      final audio = FakeAudio();
      final speech = FakeDeepSeek();
      final out = DeepSeekOut(() async => speech, audio, call: true);
      out.add('今天北京是晴天。最高气温二十度，适合出门散步。');
      out.finish();
      await pumpEventQueue();
      expect(speech.asked, ['今天北京是晴天。', '最高气温二十度，适合出门散步。']);
      expect(writes.isCompleted, false);
      expect(audio.calls, ['open:${out.id}:call=true', 'end:${out.id}']);
      out.stop();
    });
    test('streams every piece, in order, into one native stream, then ends it', () async {
      final audio = FakeAudio();
      final speech = FakeDeepSeek();
      final out = DeepSeekOut(() async => speech, audio, call: true);
      final events = <SpeechOutEvent>[];
      out.events.listen(events.add);
      out.add('今天北京是晴天。最高气温二十度，');
      out.add('适合出门散步。');
      out.finish();
      await pumpEventQueue();
      expect(speech.asked.first, '今天北京是晴天。');
      expect(speech.asked, ['今天北京是晴天。', '最高气温二十度，适合出门散步。']);
      final id = out.id;
      expect(audio.calls, ['open:$id:call=true', 'end:$id']);
      final played = String.fromCharCodes([
        for (var i = 0; i + 1 < audio.written[id]!.length; i += 2)
          audio.written[id]![i] | (audio.written[id]![i + 1] << 8),
      ]);
      expect(played, speech.asked.join());
      audio.emit(PlayEvent(id, PlayPhase.start));
      audio.emit(PlayEvent(id, PlayPhase.done));
      await pumpEventQueue();
      expect(events.first, isA<SpeechOutStarted>());
      expect(events.last, isA<SpeechOutDone>());
      expect(out.ended, isTrue);
    });

    test('what was heard follows playback: whole pieces, then the share of the one playing', () async {
      final audio = FakeAudio();
      final out = DeepSeekOut(() async => _Seconds(), audio, call: true, levels: true);
      out
        ..add('第一句话说完了。')
        ..add('第二句也很长很长。')
        ..finish();
      await pumpEventQueue();
      expect(out.heard, '');
      // Each piece is 80 ms of audio here; each level tick is 40 ms heard.
      audio.emit(PlayLevel(out.id, 0.5));
      expect(out.heard, '第一句话');
      audio.emit(PlayLevel(out.id, 0.5));
      expect(out.heard, '第一句话说完了。');
      audio.emit(PlayLevel(out.id, 0.5));
      expect(out.heard, '第一句话说完了。第二句也');
      audio.emit(PlayEvent(out.id, PlayPhase.done));
      expect(out.heard, '第一句话说完了。第二句也很长很长。');
    });

    // 三期: 已播毫秒按 span 边界测量（40 ms 的 PlayLevel 口径，不声称更高精度）。
    test('played ms: two fixed spans, each measured from its own start', () async {
      final audio = FakeAudio();
      // Each piece is 120 ms (three 40 ms ticks), so a span's end falls between
      // ticks and the count inside one span is observable.
      final out = DeepSeekOut(() async => _Seconds(120), audio, call: true, levels: true);
      out
        ..add('第一句话说完了。')
        ..add('第二句也很长很长。')
        ..finish();
      await pumpEventQueue();
      // Nothing played yet: no span is sounding.
      expect(out.playedMs, 0);

      const tick = 40;
      audio.emit(PlayLevel(out.id, 0.5));
      expect(out.playedMs, tick, reason: '第一块播了 40 ms');
      audio.emit(PlayLevel(out.id, 0.5));
      expect(out.playedMs, 2 * tick, reason: '第一块播了 80 ms');
      // 第一块 120 ms 播完并已关闭：跳过它，第二块从自己的 0 起算。
      audio.emit(PlayLevel(out.id, 0.5));
      expect(out.playedMs, 0, reason: '第二块的已播从零起算');
      audio.emit(PlayLevel(out.id, 0.5));
      expect(out.playedMs, tick, reason: '第二块播了 40 ms');
      audio.emit(PlayLevel(out.id, 0.5));
      expect(out.playedMs, 2 * tick);
      // 第二块也播完：没有正在出声的 span。
      audio.emit(PlayLevel(out.id, 0.5));
      expect(out.playedMs, 0, reason: '无活跃 span：0');

      out.stop();
    });

    test('played ms: held to what was actually written, never the unplayed queue', () async {
      final audio = FakeAudio();
      // One piece, 40 ms written, and the request stays open: the span is not
      // closed, so it stays the span sounding and its written bytes are its end.
      final out = DeepSeekOut(() async => _Held(), audio, call: true, levels: true);
      out
        ..add('第一句话说完了。')
        ..finish();
      await pumpEventQueue();
      final written = audio.written[out.id]!.length;
      expect(written, greaterThan(0));
      final writtenMs = written * 1000 ~/ (deepSeekTtsRate * 2);
      // Far more ticks than there are bytes: the count stops at the written range.
      for (var i = 0; i < 20; i++) {
        audio.emit(PlayLevel(out.id, 0.5));
      }
      expect(out.playedMs, writtenMs, reason: '已播字节被限制在实际写入范围');
      out.stop();
    });

    test('played ms: nobody counts the playback (levels off) answers null, not 0', () async {
      final audio = FakeAudio();
      final out = DeepSeekOut(() async => _Seconds(), audio, call: true);
      out
        ..add('第一句话说完了。')
        ..finish();
      await pumpEventQueue();
      audio.emit(PlayLevel(out.id, 0.5));
      expect(out.playedMs, isNull, reason: '没有计数后端：未测就是 null');
      out.stop();
    });

    test('played ms: a new output starts at zero (换播归零)', () async {
      final audio = FakeAudio();
      final first = DeepSeekOut(() async => _Seconds(), audio, call: true, levels: true);
      first
        ..add('第一句话说完了。')
        ..finish();
      await pumpEventQueue();
      audio.emit(PlayLevel(first.id, 0.5));
      expect(first.playedMs, 40);
      first.stop();

      final second = DeepSeekOut(() async => _Seconds(), audio, call: true, levels: true);
      second
        ..add('第二句话说完了。')
        ..finish();
      await pumpEventQueue();
      expect(second.playedMs, 0, reason: '新的输出不继承上一次的已播');
      audio.emit(PlayLevel(second.id, 0.5));
      expect(second.playedMs, 40);
      second.stop();
    });

    test('nobody to pay: fails before any sound', () async {
      final audio = FakeAudio();
      final out = DeepSeekOut(() async => null, audio);
      final events = <SpeechOutEvent>[];
      out.events.listen(events.add);
      out
        ..add('你好。')
        ..finish();
      await pumpEventQueue();
      expect(events.single, isA<SpeechOutFailed>());
      final error = (events.single as SpeechOutFailed).error;
      expect(error, isA<DeepSeekSpeechError>());
      expect((error as DeepSeekSpeechError).failure, DeepSeekSpeechFailure.noCredential);
      expect(audio.calls, isEmpty);
    });

    test('stop silences it and asks for nothing more', () async {
      final audio = FakeAudio();
      final speech = FakeDeepSeek();
      final out = DeepSeekOut(() async => speech, audio);
      final done = Completer<void>();
      out.events.listen((e) {
        if (e is SpeechOutDone) done.complete();
      });
      out.add('第一句已经够长了。');
      await pumpEventQueue();
      out.stop();
      out.add('第二句很长很长很长很长很长很长很长很长很长很长很长很长很长。');
      out.finish();
      await done.future;
      await pumpEventQueue();
      expect(audio.calls, contains('stop'));
      expect(speech.asked, ['第一句已经够长了。']);
    });
  });
}

/// 40 ms of 24 kHz PCM written, then the request stays open (the span is never
/// closed): what the test emits as levels is all the playback there is.
class _Held implements DeepSeekSpeech {
  @override
  DeepSeekSpeechRoute get route => DeepSeekSpeechRoute.apiKey;

  @override
  Stream<Uint8List> synthesize(String text, {String voice = 'stella'}) async* {
    yield Uint8List(deepSeekTtsRate * 2 * 40 ~/ 1000);
    await Completer<void>().future;
  }

  @override
  Future<String> transcribe(Uint8List wav) async => '';

  @override
  void close() {}
}

/// Every piece is [ms] of 24 kHz PCM (80 ms unless said otherwise).
class _Seconds implements DeepSeekSpeech {
  _Seconds([this.ms = 80]);

  final int ms;

  @override
  DeepSeekSpeechRoute get route => DeepSeekSpeechRoute.apiKey;

  @override
  Stream<Uint8List> synthesize(String text, {String voice = 'stella'}) async* {
    yield Uint8List(deepSeekTtsRate * 2 * ms ~/ 1000);
  }

  @override
  Future<String> transcribe(Uint8List wav) async => '';

  @override
  void close() {}
}
