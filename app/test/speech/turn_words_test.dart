import 'package:dsh_app/speech/call/turn_words.dart';
import 'package:dsh_app/speech/call/voice_tuning.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('agreement sounds, alone or in a run, let her go on', () {
    for (final said in ['嗯', '嗯嗯。', '对对对', '好的，好的', '是的', 'OK', 'ok ok', 'Got it.', '', '…']) {
      expect(overWords(said), OverWords.backchannel, reason: said);
    }
  });

  test('stop words stop her without sending anything', () {
    for (final said in ['停', '等一下！', '别说了', 'Stop.', 'hold on']) {
      expect(overWords(said), OverWords.stop, reason: said);
    }
  });

  test('别念了, 停止播报 stop the reading only, and stay out of the turn words', () {
    for (final said in ['别念了', '别念了！', '停止播报', '停止播报。', 'Stop reading.', 'stop narrating']) {
      expect(stopReading(said), isTrue, reason: said);
    }
    for (final said in ['停', '等一下', '嗯', '好的，别念了', '换个话题吧', '']) {
      expect(stopReading(said), isFalse, reason: said);
    }
    // Ending the turn is not what they ask: they were never stop words.
    expect(overWords('别念了'), OverWords.speech);
    expect(overWords('停止播报'), OverWords.speech);
  });

  test('anything else is the person taking the turn', () {
    for (final said in ['对，但是明天下雨怎么办', '好的那换成周六', '停车场在哪', '嗯我想改一下', 'wait for me']) {
      expect(overWords(said), OverWords.speech, reason: said);
    }
  });

  // 三期: the lists are the tuning's now. Judged by it when it is on, and still
  // phase 2's words when it is off — a custom list in an off tuning changes nothing.
  test('a tuning that is on has its own words, and drops out of phase 2\'s', () {
    const tuning = VoiceTuning(
      enabled: true,
      backchannel: ['收到'],
      stop: ['收工'],
      hush: ['别出声'],
      progress: ['到哪一步了'],
      cancelTask: ['算了不查了'],
    );
    expect(overWords('收到收到', tuning: tuning), OverWords.backchannel);
    expect(overWords('收工', tuning: tuning), OverWords.stop);
    expect(overWords('嗯', tuning: tuning), OverWords.speech);
    expect(overWords('停', tuning: tuning), OverWords.speech);
    expect(stopReading('别出声', tuning: tuning), isTrue);
    expect(stopReading('别念了', tuning: tuning), isFalse);
    expect(asksTaskProgress('到哪一步了', tuning: tuning), isTrue);
    expect(asksTaskProgress('查到哪了', tuning: tuning), isFalse);
    expect(cancelsTask('算了不查了', tuning: tuning), isTrue);
    expect(cancelsTask('别做了', tuning: tuning), isFalse);
  });

  test('a tuning that is off judges by phase 2\'s words, custom lists or not', () {
    const tuning = VoiceTuning(enabled: false, stop: ['收工'], backchannel: ['收到'], hush: ['别出声']);
    expect(overWords('收工', tuning: tuning), OverWords.speech);
    expect(overWords('收到', tuning: tuning), OverWords.speech);
    expect(stopReading('别出声', tuning: tuning), isFalse);
    // Phase 2's own words still answer exactly as they did.
    expect(overWords('好的，好的', tuning: tuning), OverWords.backchannel);
    expect(overWords('停', tuning: tuning), OverWords.stop);
    expect(stopReading('别念了', tuning: tuning), isTrue);
    expect(asksTaskProgress('查到哪了', tuning: tuning), isTrue);
    expect(cancelsTask('别做了', tuning: tuning), isTrue);
  });

  test('offline fuzzy command matching tolerates 1-char ASR slips on >=3 char commands without false triggers', () {
    expect(stopReading('别练了'), isTrue);
    expect(stopReading('分念了'), isTrue);
    expect(asksTaskProgress('查到那了'), isTrue);
    expect(cancelsTask('取消任物'), isTrue);
    expect(overWords('停一夏'), OverWords.stop);
    // Negative: ordinary speech and short words must not false-trigger.
    expect(overWords('今天停电了'), OverWords.speech);
    expect(overWords('我要继续'), OverWords.speech);
    expect(stopReading('别'), isFalse);
  });

  test('natural Chinese task cancel phrases match short filler sentences without matching long chat', () {
    for (final said in ['别查了', '不用查了', '别搜了', '你别查了，先。', '算了不用查了']) {
      expect(cancelsTask(said), isTrue, reason: said);
    }
    expect(cancelsTask('我今天想去迪士尼但是你先别查了等我吃完饭再说吧'), isFalse);
  });
}
