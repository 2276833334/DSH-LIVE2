// What a few words said over the voice mean: the ones that only keep the
// conversation company (嗯、对、好的 — they should not stop her), the ones that
// stop her (停、等一下), the ones that stop only the reading (别念了、停止播报 —
// the turn goes on behind her), and anything else, which is the person taking
// the turn.
//
// Two more belong to a phone task the call is following (browser_call_task.dart):
// 查到哪了 asks it for progress, 别做了 asks it to stop. Both are about that
// task, not about the conversation's turn.
//
// The lists themselves live with the rest of the call's parameters in
// voice_tuning.dart: every function here takes an optional [VoiceTuning] and
// judges by it, and an off tuning answers the phase-2 defaults, so a plain
// overWords(text) is exactly what it always was. Only the normalisation below
// (lower case, punctuation and spaces dropped) is this file's own.
//
// Practice from voice agents (火山 RTC, Vapi's acknowledgement phrases, LiveKit's
// false-interruption handling); the word lists are this app's own.

import 'voice_tuning.dart';

/// How words spoken over the voice are taken.
enum OverWords {
  /// Agreement or a sound: she goes on.
  backchannel,

  /// "Stop": she stops, and nothing is sent.
  stop,

  /// The person takes the turn: she stops, and what they said is the next message.
  speech,
}

final _noise = RegExp(r'[^\p{L}\p{N} ]', unicode: true);

const _commandAliases = <String, String>{
  '别练了': '别念了',
  '别念啦': '别念了',
  '分念了': '别念了',
  '别晾了': '别念了',
  '别唸了': '别念了',
  '别粘了': '别念了',
  '停止播報': '停止播报',
  '不用念了': '别念了',
  '查到那了': '查到哪了',
  '查到哪啦': '查到哪了',
  '别做啦': '别做了',
  '别查啦': '别查了',
  '别搜啦': '别搜了',
  '取消任物': '取消任务',
  '停一夏': '停一下',
  '等一夏': '等一下',
};

/// Protocol-layer quick intent classification for a recognized utterance.
enum QuickCallIntent { none, hush, stop, resume, backchannel, taskProgress, cancelTask }

/// Fast, local protocol-layer intent classifier.
QuickCallIntent classifyQuickIntent(
  String text, {
  VoiceTuning tuning = const VoiceTuning(),
  bool hasActiveTask = false,
  bool speaking = false,
}) {
  if (text.trim().isEmpty) return QuickCallIntent.none;
  if (stopReading(text, tuning: tuning)) return QuickCallIntent.hush;
  if (hasActiveTask && cancelsTask(text, tuning: tuning)) return QuickCallIntent.cancelTask;
  if (hasActiveTask && asksTaskProgress(text, tuning: tuning)) return QuickCallIntent.taskProgress;
  if (speaking && asksResume(text)) return QuickCallIntent.resume;
  final over = overWords(text, tuning: tuning);
  if (over == OverWords.stop) return QuickCallIntent.stop;
  if (over == OverWords.backchannel) return QuickCallIntent.backchannel;
  return QuickCallIntent.none;
}

final _singleStopPrefix = RegExp(r'^停[\s，,。\.！!？?、；;]');

/// Fast-channel emergency stop check on live captions during AI playback.
///
/// Only triggers on explicit emergency stop, hush, or active-task cancel
/// commands (exact or one-breath prefix), never on arbitrary 4+ runes.
bool fastEmergencyStopCaption(
  String text, {
  VoiceTuning tuning = const VoiceTuning(),
  bool hasActiveTask = false,
}) {
  final raw = text.trim();
  if (raw.isEmpty) return false;
  if (stopReading(raw, tuning: tuning)) return true;
  if (overWords(raw, tuning: tuning) == OverWords.stop) return true;
  if (hasActiveTask && cancelsTask(raw, tuning: tuning)) return true;

  final active = tuning.active;
  final plain = raw.toLowerCase().replaceAll(_noise, '').trim();
  if (plain.isEmpty) return false;
  final tight = plain.replaceAll(' ', '');

  if (_singleStopPrefix.hasMatch(raw)) return true;

  final candidates = <String>[
    ...active.stop,
    ...active.hush,
    if (hasActiveTask) ...active.cancelTask,
  ];
  for (final candidate in candidates) {
    final w = candidate.toLowerCase().replaceAll(' ', '');
    if (w.length < 2) continue;
    final isAscii = RegExp(r'^[a-z0-9]+$').hasMatch(w);
    if (isAscii) {
      if (plain == w || plain.startsWith('$w ')) return true;
    } else if (tight.startsWith(w)) {
      return true;
    }
  }
  return false;
}

bool _matchesCommand(String tight, String plain, List<String> list, {int minFuzzyLen = 4}) {
  if (list.contains(tight) || list.contains(plain)) return true;
  final aliased = _commandAliases[tight];
  if (aliased != null && list.contains(aliased)) return true;
  if (tight.length < minFuzzyLen) return false;
  for (final candidate in list) {
    final w = candidate.replaceAll(' ', '');
    if (w.length < minFuzzyLen) continue;
    if ((tight.length - w.length).abs() > 1) continue;
    if (_boundedEditDistance(tight, w, 0, w.length, 1) <= 1) return true;
  }
  return false;
}

/// [text] (recognized) taken as said over the voice, by [tuning] — or, when it
/// is off, by phase 2's words.
OverWords overWords(String text, {VoiceTuning tuning = const VoiceTuning()}) {
  final active = tuning.active;
  final plain = text.toLowerCase().replaceAll(_noise, '').trim();
  if (plain.isEmpty) return OverWords.backchannel;
  final tight = plain.replaceAll(' ', '');
  if (!stopReading(text, tuning: tuning) &&
      !asksTaskProgress(text, tuning: tuning) &&
      !cancelsTask(text, tuning: tuning) &&
      _matchesCommand(tight, plain, active.stop, minFuzzyLen: 4)) {
    return OverWords.stop;
  }
  // Made only of agreement sounds, in any run: 嗯嗯、对对对、好的好的、ok ok.
  var rest = tight;
  while (rest.isNotEmpty) {
    final word = active.backchannel.map((w) => w.replaceAll(' ', '')).where(rest.startsWith).firstOrNull;
    if (word == null) return OverWords.speech;
    rest = rest.substring(word.length);
  }
  return OverWords.backchannel;
}

/// [text] (recognized) asks how the phone task is doing (查到哪了).
bool asksTaskProgress(String text, {VoiceTuning tuning = const VoiceTuning()}) {
  final active = tuning.active;
  final plain = text.toLowerCase().replaceAll(_noise, '').trim();
  if (plain.isEmpty) return false;
  final tight = plain.replaceAll(' ', '');
  return _matchesCommand(tight, plain, active.progress);
}

/// [text] (recognized) asks the phone task to stop (别做了、取消任务).
bool cancelsTask(String text, {VoiceTuning tuning = const VoiceTuning()}) {
  final active = tuning.active;
  final plain = text.toLowerCase().replaceAll(_noise, '').trim();
  if (plain.isEmpty) return false;
  final tight = plain.replaceAll(' ', '');
  if (_matchesCommand(tight, plain, active.cancelTask)) return true;
  if (tight.length <= 12) {
    for (final candidate in active.cancelTask) {
      final w = candidate.replaceAll(' ', '');
      if (w.length >= 3 && tight.contains(w)) return true;
    }
  }
  return false;
}

// 四期: 继续 asks her to take the reading up again where it stopped. Kept out
// of the agreement list on purpose: it is an instruction about this reading, and
// what follows it is the rest of the reply, never a message of its own.
const _resumeWords = ['继续', '接着念', '继续念', 'continue'];

/// [text] (recognized) asks her to take the reading up again from where it
/// stopped (继续). Not a turn of its own: nothing is interrupted and nothing is
/// sent — it only says that the rest of the reply is wanted.
bool asksResume(String text) {
  final plain = text.toLowerCase().replaceAll(_noise, '').trim();
  if (plain.isEmpty) return false;
  final tight = plain.replaceAll(' ', '');
  return _resumeWords.contains(tight) || _resumeWords.contains(plain);
}

// 四期: how much of a sentence has to be there before the words can be her own
// reading come back rather than the person's. Six runes, after the punctuation
// and spaces are dropped: long enough that an ordinary request is not mistaken
// for her sentence, short enough that a real echo of it is caught. Practice from
// voice agents' "is this the user talking, or the room?" heuristics; the number
// is this app's own.
const _echoRunes = 6;

/// The text her reading is about: the reply, or — before any of it has arrived —
/// what has been said of it so far. Empty when there is nothing of hers to
/// repeat, and then nothing can be an echo of it.
String readingText(String reply, String said) {
  final full = reply.trim();
  return full.isNotEmpty ? full : said.trim();
}

/// [text] (recognized) is [reading] coming back — her own voice through the
/// loudspeaker, or the person repeating a piece of her sentence and nothing else
/// — instead of something the person is asking for.
///
/// Judged on the letters and digits alone (punctuation and spacing dropped, both
/// sides lower-cased), and on the whole of what was said: the input has to sit
/// inside her reading, from its first rune to its last. A shared run of a few
/// runes proves nothing — 换个、等等、停 appear in ordinary requests and in her
/// sentences alike — while a sentence that carries a piece of her reading *and*
/// asks for something of its own is not an echo either: the person's own words
/// are outside her reading, so the whole of it is not inside. That sentence is
/// handled as what it is, a request (with a stop word in it or not).
///
/// Nothing of hers to repeat (an empty [reading]) answers false, and a repeat
/// shorter than [_echoRunes] counts only when it is her reading word for word.
bool echoesReading(String text, String reading) {
  final said = text.toLowerCase().replaceAll(_noise, '').replaceAll(' ', '');
  final her = reading.toLowerCase().replaceAll(_noise, '').replaceAll(' ', '');
  if (said.isEmpty || her.isEmpty) return false;
  if (said.length < _echoRunes || her.length < _echoRunes) {
    // Too short to be told apart from an ordinary word: only a repeat word for
    // word is hers.
    return said == her;
  }
  // The whole of it sits in her reading: every rune of it is hers, so nothing of
  // it is the person's.
  if (her.contains(said)) return true;
  if (said.length > her.length + 1) return false;
  final maxEdits = said.length >= 16 ? 2 : 1;
  return _containsFuzzy(her, said, maxEdits);
}

bool _containsFuzzy(String her, String said, int maxEdits) {
  final n = said.length;
  final minWin = (n - maxEdits).clamp(1, her.length);
  final maxWin = (n + maxEdits).clamp(minWin, her.length);
  for (var win = minWin; win <= maxWin; win++) {
    for (var start = 0; start + win <= her.length; start++) {
      if (_boundedEditDistance(said, her, start, win, maxEdits) <= maxEdits) {
        return true;
      }
    }
  }
  return false;
}

int _boundedEditDistance(String a, String b, int bStart, int bLen, int maxEdits) {
  final m = a.length;
  if ((m - bLen).abs() > maxEdits) return maxEdits + 1;
  var prev = List<int>.generate(bLen + 1, (j) => j);
  var curr = List<int>.filled(bLen + 1, 0);
  for (var i = 1; i <= m; i++) {
    curr[0] = i;
    var rowMin = curr[0];
    final ca = a.codeUnitAt(i - 1);
    for (var j = 1; j <= bLen; j++) {
      final cost = ca == b.codeUnitAt(bStart + j - 1) ? 0 : 1;
      final del = prev[j] + 1;
      final ins = curr[j - 1] + 1;
      final sub = prev[j - 1] + cost;
      final best = del < ins ? (del < sub ? del : sub) : (ins < sub ? ins : sub);
      curr[j] = best;
      if (best < rowMin) rowMin = best;
    }
    if (rowMin > maxEdits) return maxEdits + 1;
    final tmp = prev;
    prev = curr;
    curr = tmp;
  }
  return prev[bLen];
}

/// [text] (recognized) asks her to stop reading this reply aloud — 别念了、
/// 停止播报 — without taking the turn: she stops, the reply goes on in the
/// conversation, nothing is interrupted, and nothing is sent.
bool stopReading(String text, {VoiceTuning tuning = const VoiceTuning()}) {
  final active = tuning.active;
  final plain = text.toLowerCase().replaceAll(_noise, '').trim();
  if (plain.isEmpty) return false;
  final tight = plain.replaceAll(' ', '');
  return _matchesCommand(tight, plain, active.hush);
}
