// 三期（插话打断的第二版）的参数：一处可注入的对象。这里测它自己——默认值
// 就是二期的行为，开关关时自定义值不起作用，以及词表与停顿档位的基线值。

import 'package:dsh_app/speech/call/turn_words.dart';
import 'package:dsh_app/speech/call/voice_tuning.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the const default is phase 2: off, 1.6 s, four live code points', () {
    const tuning = VoiceTuning();
    expect(tuning.enabled, isFalse);
    expect(tuning.confirmAfter, const Duration(milliseconds: 1600));
    expect(tuning.liveRunes, 4);
    expect(tuning.duckedVolume, 0.25);
    expect(tuning.active.enabled, isFalse);
    expect(tuning.active.confirmAfter, const Duration(milliseconds: 1600));
    // Off, with custom values written in: what a call judges by is still the
    // defaults — the custom ones are not in [active].
    const off = VoiceTuning(enabled: false, confirmAfter: Duration(milliseconds: 200), liveRunes: 2);
    expect(off.active.confirmAfter, const Duration(milliseconds: 1600));
    expect(off.active.liveRunes, 4);
  });

  test('the five word lists are phase 2\'s own, in full', () {
    const tuning = VoiceTuning();
    expect(tuning.backchannel, containsAll(['嗯', '好的', 'ok', 'got it']));
    expect(tuning.stop, containsAll(['停', '等一下', 'stop', 'hold on']));
    expect(tuning.hush, containsAll(['别念了', '停止播报', 'stop reading']));
    expect(tuning.progress, containsAll(['查到哪了', 'how is it going']));
    expect(tuning.cancelTask, containsAll(['别做了', '取消任务', 'cancel the task']));
    // 别念了 stops the reading only: it is not one of the stop words.
    expect(tuning.stop, isNot(contains('别念了')));
    expect(tuning.hush, isNot(contains('停')));
  });

  test('a tuning judged by the turn words: plain calls still get phase 2', () {
    const tuning = VoiceTuning();
    expect(overWords('嗯', tuning: tuning), OverWords.backchannel);
    expect(overWords('停', tuning: tuning), OverWords.stop);
    expect(overWords('别念了', tuning: tuning), OverWords.speech);
    expect(stopReading('别念了', tuning: tuning), isTrue);
    expect(asksTaskProgress('查到哪了', tuning: tuning), isTrue);
    expect(cancelsTask('别做了', tuning: tuning), isTrue);
  });

  test('the pause tiers are the native side\'s numbers, as baseline metadata', () {
    const tuning = VoiceTuning();
    expect(tuning.pauses, hasLength(3));
    final [quick, normal, patient] = tuning.pauses;
    expect(quick.name, 'quick');
    expect(quick.done, const Duration(milliseconds: 200));
    expect(quick.force, const Duration(milliseconds: 3000));
    expect(quick.hangover, const Duration(milliseconds: 700));
    expect(normal.done, const Duration(milliseconds: 600));
    expect(normal.force, const Duration(milliseconds: 3500));
    expect(normal.hangover, const Duration(milliseconds: 1000));
    expect(patient.done, const Duration(milliseconds: 1200));
    expect(patient.force, const Duration(milliseconds: 5000));
    expect(patient.hangover, const Duration(milliseconds: 1600));
  });

  test('on: the call judges by this tuning, its deadline included', () {
    const tuning = VoiceTuning(
      enabled: true,
      confirmAfter: Duration(milliseconds: 900),
      liveRunes: 2,
      stop: ['收工'],
      backchannel: ['收到'],
    );
    expect(tuning.active, same(tuning));
    expect(tuning.active.confirmAfter, const Duration(milliseconds: 900));
    expect(tuning.active.liveRunes, 2);
    expect(overWords('收工', tuning: tuning), OverWords.stop);
    expect(overWords('收到收到', tuning: tuning), OverWords.backchannel);
    expect(overWords('停', tuning: tuning), OverWords.speech);
  });
}
