// 语音通话: talking with a conversation, hands free. The microphone is cut into
// utterances on the phone (speech/call capture: echo cancellation, a speech
// gate, 300 ms kept before each start); each utterance is recognized whole
// (DeepSeek's recognizer by default) and sent as an ordinary message; the reply
// is read aloud while it is still being written.
//
// Speaking over the reply (插话打断, on by default) goes in two steps, as voice
// agents do it: she steps back at once, and what was said decides — agreement
// (嗯、对、好的) and noise let her carry on, 停 / 等一下 stop her, and anything else,
// or talking on past the deadline (1.6 s), is the person taking the turn: she
// stops, the turn behind her too, and the next message
// tells the model where she was cut off. 别念了 / 停止播报 stand apart: only the
// reading stops — the turn behind it goes on, nothing is interrupted, nothing
// is sent, and the next sentence is heard as usual.
//
// The reading always stops at once (the system voice cannot be turned down,
// and talking on past the deadline is not to be waited out), but ending the
// turn behind it waits for the recognized words: only they can say it was not
// 别念了 / 停止播报, and [_cutIn] is the one place that interrupts the turn.
//
// 四期, the realtime mode (a streaming recognizer that keeps saying what it
// hears), takes none of that from the sound alone. A sound over her — a cough,
// a door, one 嗯, her own voice coming back through the loudspeaker — is no
// evidence of anything: she is not turned down for it, she is not stopped for
// it, and no deadline stops her either (a sentence missing from the captions is
// still judged when it is recognized). She stops when the words say so: a
// caption or a recognized sentence that is an exact 别念了 / 停止播报 stops the
// reading only, an exact stop word or words plainly the person's own stop her
// at once — and a sentence that carries a piece of her reading inside it is an
// echo, not a request, unless it also asks for something of its own.
//
// A phone task the call follows (browser_call_task.dart: 打开夸克，查公开页面上的
// 营业时间) is not part of the conversation. Clear words for it — the request,
// 查到哪了, 别做了 — go to [CallConversation.tasks], never to the chat, and what
// the task reports by itself (it ended, the stop was refused) is said in the
// call as its own reply. A late reply of a task never lands in an ordinary one:
// the task's own stream and the conversation's are kept apart here.
//
// 三期 (P3-T3) also lets that task speak its state without being asked, when the
// call's [VoiceTuning] is on: the state the runner already answers, one line at
// a time, through the same queue as the task's own words (so it never talks
// over her reply and never starts a second announcer). The state is watched
// only while the tuning is on; off, nothing is subscribed and the call is
// phase 2's. A lost engine is said as it is — never as the task having ended —
// and the task is looked for again by the same session and number, never by
// sending it anything a second time.
//
// The controller knows nothing of widgets or of where messages go: a
// [CallConversation] sends and reports the reply, a [VoiceCloud] recognizes,
// [voice] makes a fresh [SpeechOut] for each reply.
//
// What it judges by — the deadline, how many live words already count, the
// word lists — comes from one [VoiceTuning]. phase 3 makes that injectable:
// off (the default) the call behaves exactly as phase 2 did, and an explicit
// [confirmAfter] can still be given (the tests do), which wins over the tuning.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../diagnostics/diagnostics_channel.dart';
import '../../voice/speaker_voiceprint.dart';
import '../../voice/streaming_kws.dart' show readingCarriesKeyword;
import '../../voice/voice_hotword_learner.dart';
import '../speech_audio.dart';
import '../speech_out.dart';
import '../voice_cloud.dart';
import 'browser_call_task.dart'
    show
        BrowserTaskRequest,
        BrowserTaskStage,
        CallTaskProgress,
        CallTaskRunner,
        CallTaskSource,
        CallTaskState,
        CallTaskStateSource,
        CallTaskTuning,
        SmartCallTaskRunner,
        isLikelySmartRouteCandidate,
        isRefusedBrowserTaskText;
import 'turn_words.dart';
import 'voice_acoustics.dart';
import 'voice_tuning.dart';
import 'voice_turn_judge.dart';

enum CallPhase {
  /// Getting the microphone.
  starting,

  /// Waiting for the person to speak.
  listening,

  /// The person is speaking.
  hearing,

  /// Recognizing what was said, then waiting for the reply's first words.
  thinking,

  /// The reply is being read aloud.
  speaking,

  ended,
}

enum CallEnd { hungUp, permission, microphone, noRecognizer, background, failed }

/// The reply to what was last sent, so far.
class CallReply {
  const CallReply(this.text, {required this.done});

  /// Everything said so far (it only grows while [done] is false).
  final String text;

  /// The turn ended.
  final bool done;
}

/// Where a call's messages go and its replies come from.
abstract class CallConversation {
  /// Sends what the person said; false when it could not go.
  Future<bool> send(String text);

  /// The reply to the last [send], as it grows.
  Stream<CallReply> get replies;

  /// Stops the turn under way (the person spoke over it).
  Future<void> interrupt();

  /// Waiting on the person (an approval, a question): the call page shows it.
  bool get waiting;

  void dispose();
}

/// The person's choices for a call: speaking over her stops her; the
/// loudspeaker or the earpiece; [spokenHint] goes before the first message.
typedef CallChoices = ({bool bargeIn, bool speaker, String? spokenHint, CallPause pause});

/// One exchange of the call as it reads: what the person said, and her reply
/// as far as it is known (all of it, or, [cut], as far as she got).
@immutable
class CallTurn {
  const CallTurn(this.you, {this.her = '', this.cut = false});

  final String you;
  final String her;
  final bool cut;
}

/// Snapshot of one captured utterance and its recognition/routing outcome,
/// emitted when opt-in acoustic debugging is enabled.
@immutable
class AcousticSample {
  const AcousticSample({
    required this.wav,
    required this.durationMs,
    required this.speechMs,
    required this.echoCancelled,
    required this.gateKind,
    required this.speaker,
    required this.liveCaption,
    required this.rawText,
    required this.action,
    this.rmsDbfs,
    this.proximity,
    this.judgeAction,
    this.judgeLatencyMs,
    this.speakerMatch,
    this.speakerScore,
  });

  final Uint8List wav;
  final int durationMs;
  final int? speechMs;
  final bool? echoCancelled;
  final String? gateKind;
  final bool speaker;
  final String liveCaption;
  final String rawText;
  final String action;
  final double? rmsDbfs;
  final String? proximity;
  final String? judgeAction;
  final int? judgeLatencyMs;
  final String? speakerMatch;
  final double? speakerScore;
}

class VoiceCallController extends ChangeNotifier {
  VoiceCallController({
    required this.audio,
    required this.conversation,
    required this.recognizer,
    required this.voice,
    required this.choices,
    this.permission,
    this.cutNote,
    this.thinkingCue,
    this.confirmAfter,
    this.cueAfter = const Duration(milliseconds: 1200),
    this.tuning = const VoiceTuning(),
    this.onAcousticSample,
    this.turnJudge,
    this.speakerVerifier,
    this.hotwordHintProvider,
    this.dynamicHotwordsProvider,
    this.onCallEndedLearn,
    this.hangupGoodbye = '好的，先挂啦',
    this.hangupGoodbyeTimeout = const Duration(milliseconds: 2500),
    this.onStandbyChanged,
    this.wakeVerifier,
    this.standbyAnnounce = '好的，有事叫我',
    this.bargeInVerifier,
    this.wakeWordVerifier,
  });

  /// 播报中急停的 50 ms 声纹验真（Batch 4 §8.3 第二关）。
  /// 入参是 KWS 吐出的那一段 16 kHz Float32 PCM。
  final Future<SpeakerMatchResult> Function(Float32List pcm)? bargeInVerifier;

  /// 待机 KWS 唤醒的声纹验真：比的是 **唤醒词样本**，不是日常短话样本。
  ///
  /// 为什么要分开：录入时「搭档」只录了两三个字，它的声纹向量与整句话差得远；
  /// 拿日常样本去比它，分数天生偏低，机主自己也过不了。
  final Future<SpeakerMatchResult> Function(Float32List pcm)? wakeWordVerifier;

  /// 待机状态变了（Batch 3 §7.2）：Batch 4 用它暂停/恢复 198MB 小耳朵、
  /// 切换 KWS 词集。默认 null = 没人关心。
  final void Function(bool standby)? onStandbyChanged;

  /// 待机态的声纹门卫（Batch 3 §7.3 第一步）：未通过就静默丢弃，
  /// 不调 `cloud.transcribe`。不传时靠 [speakerVerifier]。
  final Future<SpeakerMatchResult> Function(Uint8List wav, {Duration? speechDuration})? wakeVerifier;

  /// 进待机时说的那句（可选播报）。
  final String standbyAnnounce;

  /// 听到挂断口令后先说的那句告别（语音指挥挂断，Batch 1 §5.3）。
  final String hangupGoodbye;

  /// 告别最多占用的时间：到点无论如何挂断，免得一句播音没完就永远挂着。
  final Duration hangupGoodbyeTimeout;

  /// Talking on over her this long is taking the turn, whatever the words:
  /// given explicitly it is what the call uses, and null (the app) leaves the
  /// decision to [tuning] — phase 2's 1.6 s, or its own deadline when it is on.
  final Duration? confirmAfter;

  /// What the call judges by: the word lists and the deadline. Off by default,
  /// so the call hears phase 2's words and waits phase 2's 1.6 s. A caller may
  /// give one explicitly (the tests do) and, as the app does, set it once from
  /// 三期's switch before [start] — a change made meanwhile reaches the next
  /// call, never this one.
  VoiceTuning tuning;

  /// The deadline this call uses: an explicit [confirmAfter] first, then the
  /// tuning's own (1.6 s while it is off).
  Duration get _confirmAfter => confirmAfter ?? tuning.active.confirmAfter;

  bool _liveCaptionsAvailable = true;

  /// Whether live streaming captions are actually available in this call.
  bool get liveCaptionsAvailable => _liveCaptionsAvailable;

  /// Updates live caption availability; when false, realtime mode falls back to
  /// safe ducking/timeout barge-in instead of waiting silently for captions.
  void setLiveCaptionsAvailable(bool on) {
    if (_liveCaptionsAvailable == on) return;
    _liveCaptionsAvailable = on;
    notifyListeners();
  }

  bool get _wordGatedRealtime => (tuning.enabled || tuning.fastSlowGate) && _liveCaptionsAvailable;

  /// Optional slow-channel DeepSeek judge for fast/slow dual-channel gating.
  final VoiceTurnJudge? turnJudge;

  /// Optional on-device owner voiceprint verifier.
  final VoiceSpeakerVerifier? speakerVerifier;

  /// Optional dynamic hotword hint for the slow-channel judge.
  final String? Function()? hotwordHintProvider;

  /// Optional dynamic hotword terms for smart-route pre-filtering.
  final Iterable<String> Function()? dynamicHotwordsProvider;

  /// Optional callback invoked when the call ends with recognized utterances for hotword learning.
  final void Function(List<CallLearningRecord> records)? onCallEndedLearn;

  final _learningRecords = <CallLearningRecord>[];

  /// True when the fast channel stopped playback on an explicit emergency stop word.
  bool _heldByFastStop = false;

  bool get _hasActiveTask {
    final state = taskState;
    if (state != null) return state.stage != BrowserTaskStage.none && !state.ended;
    return tasks?.cancelling ?? false;
  }

  /// No reply yet this long after the person finished: the thinking cue, once a turn.
  final Duration cueAfter;

  /// The line telling the model where the person cut its reply off ([heard]:
  /// the end of what they heard, '' when they cut in before a word).
  final String Function(String heard)? cutNote;

  /// Plays the soft "still thinking" sound.
  final Future<void> Function()? thinkingCue;

  /// Optional opt-in callback receiving captured WAV + metadata for offline analysis.
  final Future<void> Function(AcousticSample sample)? onAcousticSample;

  final SpeechAudio audio;
  final CallConversation conversation;

  /// The recognizer for this call; null when none can be had (the call ends).
  final Future<VoiceCloud?> Function() recognizer;

  /// A voice for one reply.
  final SpeechOut Function() voice;

  /// The saved choices, read as the call starts (they may still be loading
  /// when the page opens).
  final Future<CallChoices> Function() choices;
  bool _bargeIn = true;
  CallPause _pause = CallPause.normal;

  /// Put before the call's first message: asks for short spoken answers.
  String? _spokenHint;

  /// Asks for the microphone (the system dialog); false when refused.
  final Future<bool> Function()? permission;

  /// The microphone is being asked for: the dialog may pause the app.
  bool get asking => _asking;
  bool _asking = false;

  bool? _echoCancelled;
  String? _gateKind;

  /// Platform AEC status reported by native capture, null until reported.
  bool? get echoCancelled => _echoCancelled;

  /// Active native VAD/turn gate kind ("neural" or "energy"), null until reported.
  String? get gateKind => _gateKind;

  CallPhase _phase = CallPhase.starting;
  CallEnd? _ended;
  bool _muted = false;
  bool _speaker = true;
  bool? _speakerPreference;
  int _speakerRequest = 0;
  Object? _speakerError;
  Completer<void>? _initialSpeaker;
  double _micLevel = 0;
  double _voiceLevel = 0;
  String _heard = '';
  String _reply = '';
  Object? _error;
  bool _hinted = false;

  /// The person began speaking over her: she is quieter until it is known what they said.
  bool _over = false;
  Timer? _overTimer;

  /// 四期: her voice was turned down by this call for the words over her, so it
  /// is this call that turns it back up. The realtime mode never turns it down
  /// (a sound over her is no evidence of anything), and then [SpeechOut.duck] is
  /// not asked for at all — the native side is told so at the start of the call.
  bool _ducked = false;

  /// The reading was stopped for what was said over her, and the words are not
  /// in yet: set with [_heldAt] by [_stopForWords] (no ducking, or talking on
  /// past the deadline), cleared by [_cutIn] (the words take the turn),
  /// [_carryOn] (agreement or noise) and [_hushReading] (别念了). While it is
  /// set nothing of this reply is read aloud, and no turn is ended.
  bool _held = false;

  /// What she had said of the reply when it was stopped for the words ([_held]).
  String? _heldAt;

  /// 四期: where in [_reply] the voice counted by [_heldAt] began. A voice's own
  /// [SpeechOut.heard] counts from its own first word, so a reading picked up
  /// midway counts from its own base: the two are kept together, and a position
  /// read out of a resumed voice still maps back into the reply. Null when no
  /// voice was playing when the reading was held (nothing to pick up from).
  int? _heldFrom;

  /// 四期: where in [_reply] the voice reading now began (0 for a reply read
  /// from its beginning). Set where the voice is made, never guessed later.
  int _outFrom = 0;

  /// 四期: the furthest position in [_reply] a voice has already confirmed the
  /// person heard — a voice's own count placed at its base, or a voice that read
  /// a segment out. Kept apart from any one voice on purpose: a resumed voice, a
  /// voice that reports nothing usable and the voice after both leave this as the
  /// last position somebody was actually heard to. A cut-in that cannot be
  /// placed keeps it (a message says where the person was cut off, never where a
  /// voice merely was), and nothing of a reply is claimed after it. Cleared when
  /// a reply that is being read restarts at a new base; kept when a reply is read
  /// on, because that is the same reading.
  int? _heardAt;

  /// 四期: this reply is not read aloud any more. Set when a hold is let go
  /// without a resume — the words over her could not be made out, so nothing
  /// says the rest of the reply is wanted — and cleared when the next reply is
  /// read. Its text still arrives and the call still shows it; only the voice
  /// is not made for it, so a line nobody asked for is never said over the
  /// person who is speaking.
  bool _unread = false;

  /// 三期: how many ms of the voice had played when it was stopped for the
  /// words ([_heldMs], kept beside [_heldAt]) and at the last confirmed cut-in
  /// ([_cutMs]). Null when the voice keeps no playback count, so nothing here
  /// claims a position it did not measure. Read by the page as [cutOffMs].
  int? _heldMs;
  int? _cutMs;

  /// Since the person began talking over her (for [_overTimer]'s deadline).
  final _overFor = Stopwatch();

  /// What the person had heard of a reply they cut off, for their next message.
  String? _cutAt;

  /// The person's words as the phone hears them while they speak (live captions,
  /// when the streaming recognizer is there); the message still goes from [recognizer].
  String _live = '';
  String _lastLiveCaption = '';

  static final _wordChar = RegExp(r'[\p{L}\p{N}]', unicode: true);
  static bool _hasMeaningfulWords(String text) => _wordChar.hasMatch(text);

  /// What she has said of the reply so far, while her voice carries it.
  String _said = '';
  bool _voiced = false;
  Timer? _cueTimer;
  bool _cued = false;

  /// 语音指挥挂断：告别正在说（或等着说完），[_hangupTimer] 是它的兜底时限。
  bool _hangingUp = false;
  Timer? _hangupTimer;

  VoiceCloud? _cloud;
  StreamSubscription<SpeechAudioEvent>? _audioSub;
  StreamSubscription<CallReply>? _replySub;
  SpeechOut? _out;
  StreamSubscription<SpeechOutEvent>? _outSub;
  int _spoken = 0;
  bool _replyDone = true;
  int _turn = 0;
  int _recognizing = 0;

  /// The recognition under way when she was skipped before speaking.
  int _hushed = 0;
  bool _disposed = false;

  /// 拼句缓冲（Batch 1 §5.4）：一句还在识别/裁判，人又开口了 —— 前一句的
  /// 识别结果不丢，先存在这里，下一句转写完再用 「，」拼成一句统一路由。
  /// 窗口 [_mergeWindow] 内有效，过期的那半句接不上了就作废。
  final _pendingMergeParts = <String>[];
  DateTime? _pendingMergeAt;

  /// 待机（Batch 3 §7.2）。
  ///
  /// 为什么不动 [CallPhase]：它的枚举值被数十个既有测试穷举，多一个值就要动
  /// 所有 switch。待机是「听着但不接活」，是 listening 上的一个开关，不是另一个阶段。
  bool _standby = false;
  bool get standby => _standby;

  Timer? _standbyTimer;

  /// 思考期补话合流（Batch 1 §5.4）：上一句刚发出去、她还没张嘴，补的这句
  /// 并进去重发；窗口 [_thinkingMergeWindow]，最多合流 [_thinkingMergeMax] 次。
  String? _lastSentRaw;
  DateTime? _lastSentAt;
  int _thinkingMerges = 0;

  /// 这一句是不是在 thinking 期间开的口（[SpeechStart] 那一刻记下）。
  bool _beganWhileThinking = false;
  static const _mergeWindow = Duration(seconds: 3);
  static const _thinkingMergeWindow = Duration(seconds: 4);
  static const _thinkingMergeMax = 3;

  /// The turn in [_turns] a chat reply belongs to; -1 when none is open. A task
  /// line spoken meanwhile gets a turn of its own and is never overwritten by a
  /// reply that arrives late.
  int _chatTurn = -1;

  /// The phone task this call follows, when its conversation has one.
  CallTaskRunner? _tasks;
  StreamSubscription<String>? _taskSub;

  /// 三期: the same task's state as it changes, and the local engine going away
  /// or coming back — both watched only while the tuning is on.
  StreamSubscription<String>? _taskProgressSub;
  StreamSubscription<String>? _taskLinkSub;

  /// The runner being watched (null: none), so stopping the watch never casts
  /// a runner that does not offer it.
  CallTaskProgress? _watched;

  /// The line waiting behind the one being read, when the tuning is on: the
  /// latest state only (an older one that was never read is stale), so a task
  /// that reports quickly does not talk over itself.
  String? _pendingProgress;

  /// Whether the state is being watched now (so the tuning can turn it off).
  bool _watchingProgress = false;

  /// What the task said while the conversation was still reading: said after.
  final _taskQueue = <String>[];

  final _turns = <CallTurn>[];

  /// The call so far, oldest first.
  List<CallTurn> get turns => List.unmodifiable(_turns);

  CallPhase get phase => _phase;
  CallEnd? get ended => _ended;
  bool get muted => _muted;
  bool get speaker => _speaker;
  double get micLevel => _micLevel;
  double get voiceLevel => _voiceLevel;

  /// What the person said, as the caption shows it: the recognized words of the
  /// last utterance, never the live draft. 风格 A: while they speak the screen
  /// shows the wave and the status line only — a draft from the small ear jumps
  /// and misspells, and a caption that rewrites itself reads worse than none.
  /// The clean line goes up as soon as the recognizer answers (about half a
  /// second after they stop), and the slow channel's correction replaces it in
  /// place when there is one.
  String get heard => _heard;

  /// Words heard live by the phone's own recognizer. Over her voice, a few real
  /// words (not agreement) are enough: the person is taking the turn.
  ///
  /// 四期: the deadline belongs to a call that cannot hear the words yet (a voice
  /// spoken over is made out only when the utterance ends). A caption can stop
  /// her earlier, never later: a few real words stop her at once, and the
  /// deadline set when the person began keeps its own instant whatever the
  /// caption says. Agreement in the caption is no reason to drop it — a caption
  /// that stops coming, or one carrying fewer than [VoiceTuning.liveRunes]
  /// runes, is still caught by it, and what was said over her is judged when the
  /// recognized words come in (agreement means the rest is read on from where
  /// the reading stopped). Off, nothing here changes and the deadline stands
  /// exactly as it did.
  void live(String text) {
    if (_phase == CallPhase.ended) return;
    _live = text.trim();
    if (_live.isNotEmpty) _lastLiveCaption = _live;
    // 别念了 / 停止播报 wait for the recognized words: cutting in on them would
    // end a turn they are meant to leave running.
    if (!_over) {
      notifyListeners();
      return;
    }
    // 四期: the realtime mode reads the caption for what it says, never for the
    // sound behind it (§_judgeCaption).
    if (_wordGatedRealtime) {
      _judgeCaption();
      notifyListeners();
      return;
    }
    if (stopReading(_live, tuning: tuning)) {
      notifyListeners();
      return;
    }
    final taken = overWords(_live, tuning: tuning);
    if (taken == OverWords.speech && _live.runes.length >= tuning.active.liveRunes) {
      _stopForWords();
    }
    // 四期: agreement in the caption leaves the deadline alone — it is kept at the
    // instant it was set for, never cancelled and never moved: a caption that
    // carries words stops her earlier, and nothing in a caption stops her later.
    notifyListeners();
  }

  /// 四期: what a live caption said over her means in the realtime mode. The
  /// caption is a reading of what is being said, so only its own words stop her:
  ///
  /// * 别念了 / 停止播报 — the reading stops here, and the turn behind it waits for
  ///   the recognized words, which are the only thing that can say the caption was
  ///   right (§_hushReading).
  /// * an exact stop word (停、等一下) — the reading stops at once too; the words
  ///   decide the turn, exactly as they do for any cut-in.
  /// * a caption that repeats her own reading — her voice coming back through the
  ///   loudspeaker, a quote of her sentence — is not the person speaking, and
  ///   nothing is stopped for it (§echoesReading).
  /// * anything else carrying words of its own ([VoiceTuning.liveRunes] runes) is
  ///   someone taking the turn: the reading stops before the deadline would.
  ///
  /// Agreement (嗯、对) and noise are no evidence either way: nothing is stopped
  /// for them, and no deadline runs in this mode — a sentence the caption never
  /// showed is judged when it is recognized.
  void _judgeCaption() {
    if (_held) return;
    final said = _live;
    if (said.isEmpty) return;
    final reading = readingText(_reply, _said);
    final spokenReading = speakable(reading);
    final targetReading = spokenReading.isEmpty ? reading : spokenReading;
    if (targetReading.isNotEmpty && echoesReading(said, targetReading)) return;

    if (tuning.fastSlowGate) {
      if (fastEmergencyStopCaption(said, tuning: tuning, hasActiveTask: _hasActiveTask)) {
        _heldByFastStop = true;
        _stopForWords();
      }
      return;
    }

    if (stopReading(said, tuning: tuning)) {
      _stopForWords();
      return;
    }
    final taken = overWords(said, tuning: tuning);
    if (taken == OverWords.stop) {
      _stopForWords();
      return;
    }
    if (taken == OverWords.speech && said.runes.length >= tuning.active.liveRunes) _stopForWords();
  }

  /// The reply being read (so far).
  String get reply => _reply;

  /// The reply as far as she has said it (nothing yet while her voice gets
  /// ready); all of it when there is no voice.
  String get caption => _voiced || _out != null ? _said : _reply;

  /// The thinking cue may still play: nothing of the reply has a voice yet.
  bool get cueStill => _phase == CallPhase.thinking && _out == null;

  /// The last thing that went wrong without ending the call (recognition,
  /// sending, the voice); cleared when the next turn starts.
  Object? get error => _error;

  /// 三期: how many ms of her voice the person had heard when they cut in —
  /// the reading's own count, taken where [_stopForWords] stopped it and used
  /// again by [_cutIn], so both steps read one position (a cut-in that skipped
  /// that step reads the voice still playing). Null before any cut-in in this
  /// call, and when the voice kept no count: unmeasured is null, never 0.
  /// Agreement, 停 and 别念了 are not cut-ins and leave it alone; a new reply, a
  /// hang-up and a reused controller clear it. Off, phase 3 counts nothing: the
  /// call behaves as phase 2 did and this answers null (phase 2 reads [turns]).
  int? get cutOffMs => tuning.enabled ? _cutMs : null;

  /// The phone task this call follows; null when the conversation has none.
  CallTaskRunner? get tasks =>
      _tasks ??= (conversation is CallTaskSource ? (conversation as CallTaskSource).tasks : null);

  /// 取消 asked for and the task's own end not in yet — the call page's seam
  /// for 正在取消.
  bool get cancelling => tasks?.cancelling ?? false;

  /// 三期: whether the task's state is being watched (the tuning is on and the
  /// task offers it). Off is phase 2: nothing is said without being asked.
  bool get taskProgressWatched => _watchingProgress;

  /// The task's state as one line (null with no task): what 查到哪了 answers
  /// and what a 正在取消 line can show.
  String? get taskStatus => tasks?.status;

  /// 四期: where the followed task is, for the page to show (null with no task,
  /// or when the conversation keeps no such value).
  ///
  /// Read only, and independent of [taskProgressWatched]: it asks for nothing on
  /// the phone, says nothing, sends nothing, and never turns
  /// [CallTaskProgress.observeProgress] on. A call whose tuning is off shows the
  /// same state it would with the tuning on.
  CallTaskState? get taskState {
    final task = tasks;
    return task is CallTaskStateSource ? (task as CallTaskStateSource).taskState : null;
  }

  /// 四期: the same value as it changes (null when nothing offers it) — the
  /// page listens to this one, so a state that changes reaches it without a
  /// spoken line and without the tuning.
  ValueListenable<CallTaskState?>? get taskStates {
    final task = tasks;
    return task is CallTaskStateSource ? (task as CallTaskStateSource).taskStates : null;
  }

  /// The recognition setting changed: what is said next goes to what it names
  /// now (if that can listen; else to the one already in use).
  Future<void> refreshRecognizer() async {
    if (_phase == CallPhase.ended) return;
    final mine = ++_refreshing;
    // Still starting: start() looks again with the new setting.
    if (_cloud == null) return;
    final next = await recognizer();
    // A later change has the last word, whichever answer comes back first.
    if (next != null && mine == _refreshing && _phase != CallPhase.ended) _cloud = next;
  }

  int _refreshing = 0;

  Future<void> start() async {
    // A controller started again reads this call's positions only.
    _heldMs = null;
    _cutMs = null;
    _echoCancelled = null;
    _gateKind = null;
    unawaited(const DiagnosticsChannel().recordVoiceStage('call_started'));
    _replySub = conversation.replies.listen(_onReply);
    if (tasks case final task?) _taskSub = task.announcements.listen(_onTaskWord);
    // 三期: the state the task already answers, watched only while the tuning is
    // on. Off, nothing is subscribed and nothing of it is said.
    if (tasks is CallTaskTuning) (tasks as CallTaskTuning).tuning = tuning;
    _watchTaskProgress();
    _audioSub = audio.events.listen(_onAudio);
    final chosen = await choices();
    if (_disposed || _phase == CallPhase.ended) return;
    _bargeIn = chosen.bargeIn;
    _pause = chosen.pause;
    if (!audio.requiresSpeakerAck) _speaker = chosen.speaker;
    _spokenHint = chosen.spokenHint;
    notifyListeners();
    VoiceCloud? cloud;
    int mine;
    do {
      // Changed while this looked (refreshRecognizer during start): look again.
      mine = ++_refreshing;
      cloud = await recognizer();
      if (_disposed || _phase == CallPhase.ended) return;
    } while (mine != _refreshing);
    if (cloud == null) {
      _end(CallEnd.noRecognizer);
      return;
    }
    _cloud = cloud;
    final ask = permission;
    if (ask != null) {
      _asking = true;
      final granted = await ask().catchError((Object _) => false);
      _asking = false;
      if (_disposed || _phase == CallPhase.ended) return;
      if (!granted) {
        _end(CallEnd.permission);
        return;
      }
    }
    unawaited(const DiagnosticsChannel().recordVoiceStage('preparing'));
    // 四期: in the realtime mode nothing is turned down for a sound over her, so
    // the phone is told not to do it on its own. Carried by this call's own
    // start, not by a message before it: the phone resets its call state inside
    // that start (SpeechPlugin.startCall → resetCall), and a value that arrived
    // first was wiped by the reset — the setting was never in effect. It is set
    // immediately before the start and consumed by it, so each call carries its
    // own answer; the phone applies it after the reset and before any capture,
    // and puts it back to what it always was when the call ends or fails. A call
    // whose tuning is off sets nothing, and the payload stays what it was.
    audio.duckOnOverForStart(!_wordGatedRealtime);
    final started = audio.requiresSpeakerAck        ? await audio.startCallMuted(bargeIn: _bargeIn, pause: _pause, muted: _muted)
        : await audio.startCall(bargeIn: _bargeIn, pause: _pause);
    if (_disposed || _phase == CallPhase.ended) {
      // OH already retired this native generation in _end. Its old success
      // acknowledgement must not issue a global stop after a newer call starts.
      if (started == CallStart.ok && !audio.requiresSpeakerAck) unawaited(audio.stopCall());
      return;
    }
    switch (started) {
      case CallStart.ok:
        unawaited(const DiagnosticsChannel().recordVoiceStage('capture_started'));
        if (audio.requiresSpeakerAck) {
          // A newer control can supersede this request while the call starts.
          // start() still waits for the current acknowledgement or call end.
          final ready = _initialSpeaker = Completer<void>();
          unawaited(_setSpeakerChecked(_speakerPreference ?? chosen.speaker));
          await ready.future;
          return;
        } else {
          _speaker = await audio.speaker(_speaker);
        }
        // 刚接通默认已唤醒（Batch 3 §7.2）：安静到时间才自动进待机。
        _set(CallPhase.listening);
      case CallStart.permission:
        _end(CallEnd.permission);
      case CallStart.microphone || CallStart.unavailable:
        _end(CallEnd.microphone);
    }
  }

  void _onAudio(SpeechAudioEvent event) {
    if (_phase == CallPhase.ended) return;
    switch (event) {
      case MicLevel(:final value):
        _micLevel = value;
        notifyListeners();
      case SpeechStart(:final over):
        // 一开口就停表：待机倒计时只数安静。
        _cancelStandbyTimer();
        // 连说的后半句来了：不抢应「在呢」，等这句转写完直接发出去。
        _cancelPendingWakeReply();
        // 这一句是不是在她还没张嘴的 thinking 期间开口的（补话合流用）。
        _beganWhileThinking = !over && _phase == CallPhase.thinking;
        _live = '';
        _lastLiveCaption = '';
        final out = _out;
        if ((over || _phase == CallPhase.speaking) && out != null) {
          _over = true;
          // 四期: the realtime mode takes a sound over her as no evidence of
          // anything — a cough, a door, her own voice back through the
          // loudspeaker: her voice is not turned down for it, no deadline runs,
          // and a voice that cannot be ducked is not stopped for it either. What
          // stops her is what the words say: the caption ([_judgeCaption]) or the
          // recognized sentence ([_recognize]).
          if (_wordGatedRealtime) return;
          // The system voice cannot be turned down: she stops at once (the
          // turn behind it waits for the words, like the deadline below).
          if (!out.canDuck) {
            _stopForWords();
            return;
          }
          // Over her voice: quieter (the native side already turned her down)
          // until what was said is known, or the person keeps talking.
          out.duck(true);
          _ducked = true;
          _overTimer?.cancel();
          // The chosen pause's extra quiet doesn't count as talking on: a short
          // 嗯嗯 still arrives as an utterance before this confirms.
          _overFor
            ..reset()
            ..start();
          _overTimer = Timer(_confirmAfter + _pause.longer, _stopForWords);
          return;
        }
        _set(CallPhase.hearing);
      case Utterance(:final wav, :final duration, :final speechDuration):
        unawaited(const DiagnosticsChannel().recordVoiceStage('utterance_ready'));
        // Finished before the deadline: the words decide.
        _overTimer?.cancel();
        // The live words are kept only as a rescue for a recognition that comes
        // back empty (§_recognize): 风格 A never puts a draft on the screen.
        final liveCaption = _live.isNotEmpty ? _live : _lastLiveCaption;
        _live = '';
        _lastLiveCaption = '';
        unawaited(_recognize(wav, duration, speechDuration: speechDuration, liveCaption: liveCaption));
      case CallInfo(:final echoCancelled, :final gate):
        _echoCancelled = echoCancelled;
        _gateKind = gate;
        notifyListeners();
      case CallError():
        _end(CallEnd.failed);
      case CallHangUp():
        // The phone ended it (Android's notification hang-up, or the call
        // service stopping outside the app): its recording and native playback
        // are already stopped there. This is the end the hang-up key gives.
        hangUp();
      case PlayEvent() || PlayLevel():
        break;
    }
  }

  void _emitSample(
    Uint8List wav,
    Duration duration,
    Duration? speechDuration,
    String liveCaption,
    String rawText,
    String action, {
    VoiceAcousticProfile? acoustics,
    String? judgeAction,
    int? judgeLatencyMs,
    SpeakerMatchResult? speakerMatch,
  }) {
    final hook = onAcousticSample;
    if (hook == null) return;
    unawaited(
      hook(
        AcousticSample(
          wav: wav,
          durationMs: duration.inMilliseconds,
          speechMs: speechDuration?.inMilliseconds,
          echoCancelled: _echoCancelled,
          gateKind: _gateKind,
          speaker: _speaker,
          liveCaption: liveCaption,
          rawText: rawText,
          action: action,
          rmsDbfs: acoustics?.rmsDbfs,
          proximity: acoustics?.label,
          judgeAction: judgeAction,
          judgeLatencyMs: judgeLatencyMs,
          speakerMatch: speakerMatch?.kind.name,
          speakerScore: speakerMatch?.score,
        ),
      ).catchError((Object _) {}),
    );
  }

  Future<void> _recognize(
    Uint8List wav,
    Duration duration, {
    Duration? speechDuration,
    String liveCaption = '',
    String? knownText,
  }) async {
    final cloud = _cloud;
    if (cloud == null || _muted) return;
    // Said over her (she may already have stopped, if they talked on).
    final over = _over || _cutAt != null;
    // Too short to be words (a cough, a knock), measured on net speech duration when available.
    // Never cough-skip when live captions already heard words.
    final minDuration = speechDuration != null ? const Duration(milliseconds: 150) : const Duration(milliseconds: 350);
    final activeDuration = speechDuration ?? duration;
    if (liveCaption.trim().isEmpty && activeDuration < minDuration) {
      _emitSample(wav, duration, speechDuration, liveCaption, '', 'cough_skip');
      if (_over) {
        // Too short to be words: noise, so the reading goes on (§_carryOn).
        _carryOn(resume: true);
      } else if (_phase == CallPhase.hearing) {
        _set(CallPhase.listening);
      }
      return;
    }
    // 待机（Batch 3 §7.3）：这一句只能是唤醒词，走待机自己的流水线。
    if (_standby) return _recognizeInStandby(wav, duration, speechDuration: speechDuration, liveCaption: liveCaption);
    final mine = ++_recognizing;
    _error = null;
    // 这一句开始时是不是还在 thinking（在 SpeechStart 那一刻记下的）：从 thinking 起步的
    // 才是「补话」，从 listening / hearing 起步的是新一轮。
    final wasThinking = _beganWhileThinking;
    _beganWhileThinking = false;
    if (!_over) _set(CallPhase.thinking);
    final Future<SpeakerMatchResult>? speakerFuture = tuning.voiceprintGuard && speakerVerifier != null
        ? speakerVerifier!(wav, speechDuration: speechDuration).catchError((Object _) => SpeakerMatchResult.skipped)
        : null;
    String text;
    try {
      unawaited(const DiagnosticsChannel().recordVoiceStage('recognizing', backend: 'cloud'));
      // 待机唤醒时已经认过了（只剥了一个前缀）：不再重认识一次。
      text = knownText ?? await cloud.transcribe(wav);
      unawaited(const DiagnosticsChannel().recordVoiceStage('recognized', backend: 'cloud'));
    } catch (error) {
      unawaited(const DiagnosticsChannel().recordVoiceStage('failed', backend: 'cloud'));
      _emitSample(wav, duration, speechDuration, liveCaption, '', 'asr_error');
      if (_phase == CallPhase.ended || mine != _recognizing) return;
      if (_over) {
        // Could not make it out: she carries on.
        _carryOn();
        return;
      }
      _error = error;
      _set(CallPhase.listening);
      return;
    }
    if (_phase == CallPhase.ended) return;
    if (!_hasMeaningfulWords(text) && _hasMeaningfulWords(liveCaption)) {
      if (!_over || _takingTurn(liveCaption)) {
        text = liveCaption.trim();
      }
    }
    // 拼句缓冲（Batch 1 §5.4）：这句还在认出来的时候，人又开口了（或又有一句已在
    // 识别）——不能把它丢掉：先存进缓冲，等下一句转写完再拼成一句统一路由。
    if (_mergeShouldHold(mine, text)) {
      _emitSample(wav, duration, speechDuration, liveCaption, text, 'merged_wait');
      // The earlier half is kept with its words; when it comes back after the
      // later one, they are joined in the order they were said.
      _pendingMergeParts.insert(0, text.trim());
      _pendingMergeAt = DateTime.now();
      return;
    }
    // A later recognition has the last word: this one is stale.
    if (mine != _recognizing) return;
    text = _takeMergeParts(text);
    // 方案 A（Batch 2 §6.3）：声纹先于词库与任务。
    //
    // 为什么要提到这里：原来声纹是在「别念了 / 停 / 别做了」都执行完之后才验的，
    // 于是旁人或电视一句话就能把 AI 叫停，甚至直接启动手机任务。现在先验声纹：
    // 明确不是机主时，这些直接动作全部交给慢通道复核。
    final acoustics = analyzeWavAcoustics(wav, duration: duration, speechDuration: speechDuration);
    final speakerResult = speakerFuture == null ? SpeakerMatchResult.skipped : await speakerFuture;
    if (_phase == CallPhase.ended || mine != _recognizing || _muted) return;
    final stranger = tuning.voiceprintGuard && !_heldByFastStop && speakerResult.kind == SpeakerMatchKind.stranger;
    // 风格 A（Batch 1 §5.2）：大耳朵一回来就上屏，不等 Flash。
    //
    // 为什么放在这里：识别结束到 Flash 返回之间还有一段空窗口，屏幕上一直空着
    // 看起来就像卡死了。干净字幕先上，Flash 有 correctedText 时再原地覆盖。
    // 声纹明确是旁人时不上：那句话不是说给屏幕看的。
    if (!stranger && _hasMeaningfulWords(text)) {
      _heard = text.trim();
      notifyListeners();
    }
    // 待机口令（Batch 3 §7.2）：「先休息吧 / 退下 / 没事了」——让她闭嘴听着，
    // 但不结束通话。旁人说的不算（和急停同一道门）。
    if (!stranger && !_over && asksStandby(text)) {
      _emitSample(wav, duration, speechDuration, liveCaption, text, 'standby_asked', speakerMatch: speakerResult);
      enterStandby(announce: true);
      return;
    }
    // 别念了 / 停止播报 while a reply is being read (or still on its way): only the
    // reading stops. Judged before [_cutIn], which would end the turn and send
    // the words on as a message — and kept even when the reading happened to
    // finish while they were being made out.
    if (!stranger && stopReading(text, tuning: tuning) && (over || _out != null || !_replyDone)) {
      _emitSample(wav, duration, speechDuration, liveCaption, text, 'hush', speakerMatch: speakerResult);
      _hushReading();
      return;
    }
    // 四期: 继续 asks for the rest of the reply that was stopped for these very
    // words — not for a turn of its own. Nothing is sent, nothing is
    // interrupted, and the rest is read from where the reading stopped, so
    // neither what was queued behind it nor what arrived meanwhile is skipped.
    if (!stranger && _over && asksResume(text)) {
      _emitSample(wav, duration, speechDuration, liveCaption, text, 'resume', speakerMatch: speakerResult);
      _carryOn(resume: true);
      return;
    }
    // 旁人说的「停 / 别念了 / 别做了」不算局部命令：它们不过本地词库，一并送去复核。
    final taken = (!stranger && over) ? overWords(text, tuning: tuning) : OverWords.speech;
    if (taken == OverWords.backchannel && _over) {
      _emitSample(wav, duration, speechDuration, liveCaption, text, 'backchannel', speakerMatch: speakerResult);
      _carryOn(resume: true);
      return;
    }
    // 四期: a recognized sentence that repeats what she is reading — a quote of
    // her own words, an instruction carrying them — is neither a stop nor a
    // request, whatever words it happens to contain (停、等等 inside a quote are
    // the quote's, not the person's). The reading goes on from where it was
    // stopped, and nothing is sent: the person's own request is the only thing
    // that reaches the model. Judged only while she is being talked over, so a
    // reply that has already been read and a call without the realtime mode are
    // untouched.
    if (taken == OverWords.speech && _over && _hasMeaningfulWords(text) && !_takingTurn(text)) {
      _emitSample(wav, duration, speechDuration, liveCaption, text, 'echo', speakerMatch: speakerResult);
      _carryOn(resume: true);
      return;
    }
    // The phone task the call follows: its request, 查到哪了 and 别做了 are the
    // task's, never the chat's. Judged before [_cutIn], which would end the
    // conversation's turn — the task is not that turn, and it keeps running.
    if (!stranger && taken == OverWords.speech && _hasMeaningfulWords(text) && (tasks?.handles(text) ?? false)) {
      _emitSample(wav, duration, speechDuration, liveCaption, text, 'task', speakerMatch: speakerResult);
      await _takeTask(text);
      return;
    }
    final judge = turnJudge;
    final judgeOver = _over && tuning.fastSlowGate && !_heldByFastStop;
    final judgeIdleUncertain = !_over && tuning.voiceprintGuard && speakerResult.kind == SpeakerMatchKind.uncertain;
    // 唤醒后声纹低与明确旁人都不再硬杀（Batch 2 §6.3.1 / §6.3.3）：
    // 只把声纹作为 speakerHint 附给 Flash，由它判这句话是不是对 AI 说的。
    final judgeStranger = tuning.voiceprintGuard && !_heldByFastStop && speakerResult.kind == SpeakerMatchKind.stranger;
    final smartRouteCandidate = !_over &&
        tuning.fastSlowGate &&
        isLikelySmartRouteCandidate(
          text,
          hasActiveTask: _hasActiveTask,
          dynamicHotwords: dynamicHotwordsProvider?.call() ?? const [],
        );
    String? judgeAction;
    int? judgeLatencyMs;
    final originalText = text.trim();
    if (judge != null &&
        taken == OverWords.speech &&
        _hasMeaningfulWords(text) &&
        (judgeOver || judgeIdleUncertain || judgeStranger || smartRouteCandidate)) {
      VoiceJudgeResult verdict;
      try {
        verdict = await judge(
          VoiceJudgeContext(
            utterance: text.trim(),
            speaking: _over,
            currentReading: _over ? readingText(_reply, _said) : '',
            recentTurns: [
              for (final t in _turns) VoiceJudgeTurn(you: t.you, her: t.her),
            ],
            proximity: acoustics.proximity,
            rmsDbfs: acoustics.rmsDbfs,
            hasActiveTask: _hasActiveTask,
            taskStatus: taskStatus,
            speakerHint: speakerResult.judgeHint,
            routeCandidate: smartRouteCandidate,
            hotwordHint: hotwordHintProvider?.call(),
          ),
        );
      } catch (_) {
        verdict = const VoiceJudgeResult(action: VoiceJudgeAction.talk, source: 'fail_open');
      }
      if (_phase == CallPhase.ended || mine != _recognizing || _muted) return;
      var effectiveAction = verdict.action;
      // 只对「近场、声纹不是旁人」的路由候选兜回 TALK：明确是旁人时，
      // Flash 说 IGNORE 就照办，不硬把它拉回来。
      if (effectiveAction == VoiceJudgeAction.ignore &&
          smartRouteCandidate &&
          !judgeOver &&
          !judgeIdleUncertain &&
          !judgeStranger) {
        effectiveAction = VoiceJudgeAction.talk;
      }
      judgeAction = effectiveAction.name;
      judgeLatencyMs = verdict.latencyMs;
      switch (effectiveAction) {
        case VoiceJudgeAction.ignore:
          _emitSample(
            wav,
            duration,
            speechDuration,
            liveCaption,
            text,
            judgeOver ? 'slow_ignore_over' : 'slow_ignore_idle_uncertain',
            acoustics: acoustics,
            judgeAction: judgeAction,
            judgeLatencyMs: judgeLatencyMs,
            speakerMatch: speakerResult,
          );
          if (_over) {
            _carryOn(resume: true);
          } else if (_phase == CallPhase.thinking || _phase == CallPhase.hearing) {
            _set(_out == null ? CallPhase.listening : CallPhase.speaking);
          }
          return;
        case VoiceJudgeAction.hush:
          _emitSample(
            wav,
            duration,
            speechDuration,
            liveCaption,
            text,
            'slow_hush',
            acoustics: acoustics,
            judgeAction: judgeAction,
            judgeLatencyMs: judgeLatencyMs,
            speakerMatch: speakerResult,
          );
          if (_over || _out != null || !_replyDone) {
            _hushReading();
          } else {
            _set(CallPhase.listening);
          }
          return;
        case VoiceJudgeAction.stop:
          _emitSample(
            wav,
            duration,
            speechDuration,
            liveCaption,
            text,
            'slow_stop',
            acoustics: acoustics,
            judgeAction: judgeAction,
            judgeLatencyMs: judgeLatencyMs,
            speakerMatch: speakerResult,
          );
          if (_over) _cutIn();
          _set(_out == null ? CallPhase.listening : CallPhase.speaking);
          return;
        case VoiceJudgeAction.hangup:
          _emitSample(
            wav,
            duration,
            speechDuration,
            liveCaption,
            text,
            'slow_hangup',
            acoustics: acoustics,
            judgeAction: judgeAction,
            judgeLatencyMs: judgeLatencyMs,
            speakerMatch: speakerResult,
          );
          _hangUpByVoice(text);
          return;
        case VoiceJudgeAction.cancelTask:
          if (_hasActiveTask && tasks != null) {
            _emitSample(
              wav,
              duration,
              speechDuration,
              liveCaption,
              text,
              'slow_cancel_task',
              acoustics: acoustics,
              judgeAction: judgeAction,
              judgeLatencyMs: judgeLatencyMs,
              speakerMatch: speakerResult,
            );
            final smart = tasks is SmartCallTaskRunner ? tasks as SmartCallTaskRunner : null;
            if (smart != null) {
              await _takeSmartTask(text, smart.takeCancel);
            } else {
              await _takeTask('别查了');
            }
            return;
          }
        case VoiceJudgeAction.taskProgress:
          if (_hasActiveTask && tasks != null) {
            _emitSample(
              wav,
              duration,
              speechDuration,
              liveCaption,
              text,
              'slow_task_progress',
              acoustics: acoustics,
              judgeAction: judgeAction,
              judgeLatencyMs: judgeLatencyMs,
              speakerMatch: speakerResult,
            );
            final smart = tasks is SmartCallTaskRunner ? tasks as SmartCallTaskRunner : null;
            if (smart != null) {
              await _takeSmartTask(text, smart.takeProgress);
            } else {
              await _takeTask('查到哪了');
            }
            return;
          }
        case VoiceJudgeAction.browserTask:
          final cleanAsk = (verdict.correctedText != null && _hasMeaningfulWords(verdict.correctedText!))
              ? verdict.correctedText!.trim()
              : text.trim();
          // 任务要求也是人说的那句话：纠错后的版本立即上屏。
          _heard = cleanAsk;
          notifyListeners();
          final smart = tasks is SmartCallTaskRunner ? tasks as SmartCallTaskRunner : null;
          if (smart != null && smart.smartEligible && !isRefusedBrowserTaskText(cleanAsk)) {
            _emitSample(
              wav,
              duration,
              speechDuration,
              liveCaption,
              cleanAsk,
              'slow_browser_task',
              acoustics: acoustics,
              judgeAction: judgeAction,
              judgeLatencyMs: judgeLatencyMs,
              speakerMatch: speakerResult,
            );
            await _takeSmartTask(
              cleanAsk,
              () => smart.takeBrowserTask(BrowserTaskRequest(ask: cleanAsk, app: verdict.browserApp)),
            );
            return;
          }
          text = cleanAsk;
        case VoiceJudgeAction.talk:
          if (verdict.correctedText != null && _hasMeaningfulWords(verdict.correctedText!)) {
            text = verdict.correctedText!.trim();
          }
          // Flash 的纠错就地覆盖已上屏的那句：不插入新行、不闪一下。
          if (_hasMeaningfulWords(text)) {
            _heard = text.trim();
            notifyListeners();
          }
          break;
      }
    }
    if (_over) {
      if (_out == null && !_held && _replyDone) {
        _over = false;
        _heldByFastStop = false;
      } else {
        _cutIn();
      }
    }
    if (taken != OverWords.speech || !_hasMeaningfulWords(text)) {
      _emitSample(
        wav,
        duration,
        speechDuration,
        liveCaption,
        text,
        taken == OverWords.stop ? 'stop' : 'empty',
        acoustics: acoustics,
        judgeAction: judgeAction,
        judgeLatencyMs: judgeLatencyMs,
        speakerMatch: speakerResult,
      );
      // 停, agreement after she stopped, or nothing at all: nothing to send (where
      // she was cut off still goes with the next message).
      _set(_out == null ? CallPhase.listening : CallPhase.speaking);
      return;
    }
    _emitSample(
      wav,
      duration,
      speechDuration,
      liveCaption,
      text,
      'chat',
      acoustics: acoustics,
      judgeAction: judgeAction,
      judgeLatencyMs: judgeLatencyMs,
      speakerMatch: speakerResult,
    );
    _heard = text.trim();
    // 思考期补话无缝合流（Batch 1 §5.4）：上一句刚发出去、她还没张嘴，这句就不是新
    // 一轮：把旧轮取消掉，两句拼成一句重发，历史里也只留一条完整的。
    if (wasThinking && _thinkingMerge(text)) return;
    if (_learningRecords.length < 60) {
      _learningRecords.add(
        CallLearningRecord(
          rawText: originalText,
          correctedText: _heard != originalText ? _heard : null,
          action: judgeAction ?? 'chat',
        ),
      );
    }
    _turns.add(CallTurn(_heard));
    _chatTurn = _turns.length - 1;
    // A hold belongs to the reply it stopped; this one is a new turn.
    _held = false;
    _heldAt = null;
    _heldMs = null;
    _heldFrom = null;
    _reply = '';
    _said = '';
    _voiced = false;
    _spoken = 0;
    _unread = false;
    // 四期: a new reply has heard nothing of itself yet.
    _heardAt = null;
    _turn++;
    // Skipped while this was being made out: it still goes, its reply is not read.
    final hushed = mine == _hushed;
    _replyDone = hushed;
    final hint = _spokenHint;
    final cut = _cutAt;
    _cutAt = null;
    final note = cut == null ? null : cutNote?.call(cut.length > 30 ? '…${cut.substring(cut.length - 30)}' : cut);
    final message = [if (!_hinted && hint != null) hint, ?note, _heard].join('\n');
    _hinted = true;
    _cued = false;
    _cueTimer?.cancel();
    // 思考期合流的基准：这一句的原文与发出的时刻。
    // 合流次数不在这里清零：它算的是「一次 thinking 期里补了几回」。
    _lastSentRaw = _heard;
    _lastSentAt = DateTime.now();
    if (hushed) {
      if (!_disposed) notifyListeners();
    } else {
      _cueTimer = Timer(cueAfter, _cue);
      _set(CallPhase.thinking);
    }
    final sent = await conversation.send(message);
    if (_phase == CallPhase.ended) return;
    if (!sent) {
      _replyDone = true;
      _error = const CallSendFailed();
      _set(CallPhase.listening);
    }
  }

  /// 识别/裁判期拼句（Batch 1 §5.4）：[mine] 这句在认的时候，是不是已经有更新的一句
  /// 在采集/识别了（或者人又开口了）。播报中的插话不走这条路：那是 [_cutIn] 的事。
  bool _mergeShouldHold(int mine, String text) {
    if (!_hasMeaningfulWords(text)) return false;
    if (_over || _held || _hangingUp) return false;
    if (_out != null) return false;
    if (_phase == CallPhase.ended) return false;
    // 后面又有一句在认：这句先存着，别抢在前面发出去。
    if (mine != _recognizing) return true;
    // 这句还未回之前人又开了口（处于 hearing）：两句拼一句。
    return _phase == CallPhase.hearing;
  }

  /// 把拼句缓冲里的那几半句与 [text] 拼成一句；超过窗口的当作作废。
  String _takeMergeParts(String text) {
    final at = _pendingMergeAt;
    final fresh = at != null && DateTime.now().difference(at) <= _mergeWindow;
    final parts = fresh ? List<String>.of(_pendingMergeParts) : <String>[];
    _pendingMergeParts.clear();
    _pendingMergeAt = null;
    final own = text.trim();
    if (parts.isEmpty) return own;
    if (own.isNotEmpty) parts.add(own);
    return parts.join('，');
  }

  /// 思考期补话（Batch 1 §5.4）：上一句已发出、仍在 thinking 且她还没开口
  /// （[_out] == null），且距上次发送 ≤ [_thinkingMergeWindow]、合流次数 < [_thinkingMergeMax]。
  bool _canMergeIntoThinking() {
    if (_hangingUp || _over || _held) return false;
    if (_phase != CallPhase.thinking || _out != null) return false;
    // 她已经张过嘴（这一轮读到过声音）：那就不是「补话」，是新的一轮，不合流。
    if (_voiced) return false;
    final raw = _lastSentRaw;
    final at = _lastSentAt;
    if (raw == null || at == null) return false;
    if (_thinkingMerges >= _thinkingMergeMax) return false;
    return DateTime.now().difference(at) <= _thinkingMergeWindow;
  }

  /// 把这句并进刚发的那句重发；合并了就返回 true（不再走下面的
  /// 新一轮流程）。旧轮先取消，历史里那条改成合并后的完整一句。
  bool _thinkingMerge(String text) {
    if (!_canMergeIntoThinking()) return false;
    final previous = _lastSentRaw!;
    final merged = previous.trim().isEmpty ? text.trim() : '${previous.trim()}，${text.trim()}';
    _thinkingMerges++;
    _lastSentRaw = merged;
    _lastSentAt = DateTime.now();
    _heard = merged;
    if (_chatTurn >= 0 && _chatTurn < _turns.length) {
      _turns[_chatTurn] = CallTurn(merged);
    }
    _cueTimer?.cancel();
    _cued = false;
    _replyDone = false;
    _reply = '';
    _said = '';
    _voiced = false;
    _spoken = 0;
    _unread = false;
    _heardAt = null;
    _turn++;
    _cueTimer = Timer(cueAfter, _cue);
    notifyListeners();
    final hint = _spokenHint;
    final message = [if (!_hinted && hint != null) hint, merged].join('\n');
    _hinted = true;
    unawaited(_resendMerged(message));
    return true;
  }

  /// 先取消旧轮、再发新句，两步严格串行。
  ///
  /// 为什么要等：interrupt() 和 send() 并崩开发时，旧轮的收尾可能跨到新句上去，
  /// 把刚发出的合并句当成旧轮的一部分消掉。
  Future<void> _resendMerged(String message) async {
    try {
      await conversation.interrupt();
    } catch (_) {
      // 取消失败不阻断重发：宁可带着旧轮重发，也不能不发。
    }
    if (_phase == CallPhase.ended) return;
    final sent = await conversation.send(message);
    if (_phase == CallPhase.ended) return;
    if (!sent) {
      _replyDone = true;
      _error = const CallSendFailed();
      _set(CallPhase.listening);
    }
  }

  /// 待机态收到一句（Batch 3 §7.3）。
  ///
  /// 铁桶防守，四步，一步不对就停下，不费流量：
  /// 1. 本地声纹门卫（零网络）：未通过机主门槛 → 静默丢弃，**不调 transcribe / turnJudge**；
  /// 2. 唤醒词核对：超长音频（>5 s）不识别；未命中任何唤醒词 → 保持待机；
  /// 3. 只喊了唤醒词 → 唤醒并说一句「在呢」；
  /// 4. 唤醒词 + 正文 → 唤醒后直接把正文走正常聊天流程，不用复述。
  Future<void> _recognizeInStandby(
    Uint8List wav,
    Duration duration, {
    Duration? speechDuration,
    String liveCaption = '',
  }) async {
    final cloud = _cloud;
    if (cloud == null || _muted || _phase == CallPhase.ended) return;
    final activeDuration = speechDuration ?? duration;

    // 第一步：本地声纹门卫。
    SpeakerMatchResult? standbySpeakerMatch;
    final verify = wakeVerifier ?? speakerVerifier;
    if (tuning.voiceprintGuard && verify != null) {
      final match = await verify(wav, speechDuration: speechDuration).catchError(
        (Object _) => SpeakerMatchResult.skipped,
      );
      standbySpeakerMatch = match;
      if (_phase == CallPhase.ended) return;
      // 明确不是机主：不识别、不判、不唤醒。
      if (match.kind == SpeakerMatchKind.stranger) {
        _emitSample(wav, duration, speechDuration, liveCaption, '', 'standby_voiceprint_reject', speakerMatch: match);
        if (_phase == CallPhase.hearing) _set(CallPhase.listening);
        return;
      }
    }

    // 第二步：超长的背景音不识别（录音是环录的，不能当成一句话）。
    if (activeDuration > const Duration(seconds: 5)) {
      _emitSample(wav, duration, speechDuration, liveCaption, '', 'standby_too_long', speakerMatch: standbySpeakerMatch);
      if (_phase == CallPhase.hearing) _set(CallPhase.listening);
      return;
    }

    // 第三步：认出它是什么。大耳朵没回来就靠小耳朵的实时字。
    String text;
    try {
      text = await cloud.transcribe(wav);
    } catch (_) {
      _emitSample(wav, duration, speechDuration, liveCaption, '', 'standby_asr_error', speakerMatch: standbySpeakerMatch);
      if (_phase == CallPhase.hearing) _set(CallPhase.listening);
      return;
    }
    if (_phase == CallPhase.ended || _muted) return;
    if (!_hasMeaningfulWords(text) && _hasMeaningfulWords(liveCaption)) text = liveCaption.trim();
    if (!_hasMeaningfulWords(text)) {
      _emitSample(wav, duration, speechDuration, liveCaption, text, 'standby_no_wake_word', speakerMatch: standbySpeakerMatch);
      if (_phase == CallPhase.hearing) _set(CallPhase.listening);
      return;
    }

    final hit = matchWakeWord(text, tuning.wakeWords);
    if (hit == null) {
      // 没叫她：机主在待机时跟旁人聊天不该把她叫醒。
      _emitSample(wav, duration, speechDuration, liveCaption, text, 'standby_no_wake_word', speakerMatch: standbySpeakerMatch);
      if (_phase == CallPhase.hearing) _set(CallPhase.listening);
      return;
    }

    // 第四步：命中了。只喊了词：应一声就完事；带着正文：直接往下走。
    final remainder = hit.remainder.trim();
    if (remainder.isEmpty) {
      _emitSample(wav, duration, speechDuration, liveCaption, text, 'standby_woke', speakerMatch: standbySpeakerMatch);
      wakeUp(announce: true);
      return;
    }
    _emitSample(wav, duration, speechDuration, liveCaption, text, 'standby_woke_with_text', speakerMatch: standbySpeakerMatch);
    _cancelPendingWakeReply();
    wakeUp();
    // 剩下的那句当成正常听到的一句走下去（不用用户复述）：
    // 已经识别过了，不再让它重识别一次。
    await _recognize(
      wav,
      duration,
      speechDuration: speechDuration,
      liveCaption: remainder,
      knownText: remainder,
    );
  }

  // ── KWS 快通道（Batch 4 §8.3）────────────────────────────
  //
  // 两条入口，一条是待机唤醒，一条是播报中急停。两条都要先过台词冲突盾
  // 与 50 ms 声纹两道关，过了才真动手。

  /// 待机时 KWS 命中唤醒词（Batch 4 §8.3.2）。
  ///
  /// [pcm] 是命中时的 1 秒环形缓冲：先拿它跑 ~50 ms 的本地验真。
  /// 通过就立即唤醒（只喊了词的情形先应一声）；没通过就当没听见。
  Future<void> kwsWakeWord(Float32List pcm) async {
    if (_phase == CallPhase.ended || !_standby) return;
    final verify = wakeWordVerifier;
    if (tuning.voiceprintGuard && verify != null) {
      final match = await verify(pcm).catchError((Object _) => SpeakerMatchResult.skipped);
      if (_phase == CallPhase.ended || !_standby) return;
      // 唤醒是一个比较重的动作：要么明确是机主，要么不唤醒。
      // 「不确定」在这里不给通行（播报中急停才宽一点）。
      if (match.kind != SpeakerMatchKind.owner) {
        unawaited(const DiagnosticsChannel().recordVoiceStage('kws_wake_rejected'));
        return;
      }
    }
    if (!_standby) return;
    unawaited(const DiagnosticsChannel().recordVoiceStage('kws_wake'));
    // 连说「搭档，帮我查天气」时不抢生「在呢」：待一会儿看看后面有没有正文，
    // 没有才应一声；有就让它直接发出去（见 [kwsWakeFollowUp] / 待机流水线）。
    _pendingWakeReply?.cancel();
    _pendingWakeReply = Timer(_wakeReplyDelay, () {
      if (_disposed || !_standby) return;
      wakeUp(announce: true);
    });
  }

  /// 待机 KWS 命中后，下一句是什么就可以定它了（带正文：直接唤醒并发出去）。
  void _cancelPendingWakeReply() {
    _pendingWakeReply?.cancel();
    _pendingWakeReply = null;
  }

  Timer? _pendingWakeReply;

  /// 只喊了唤醒词、后面还没有正文时，等多久就应一声。
  static const _wakeReplyDelay = Duration(milliseconds: 900);

  /// 播报中 KWS 命中急停词（Batch 4 §8.3.3）。
  ///
  /// 第一关：台词冲突盾——AI 正在念的那段里就有这个词，就不硬停，
  /// 交回小耳朵与慢通道。第二关：50 ms 本地声纹，明显不是机主就不停。
  Future<void> kwsBargeIn({required String keyword, required Float32List pcm}) async {
    if (_phase == CallPhase.ended) return;
    if (_out == null && !_over) return;

    // 第一关：台词冲突盾。
    final reading = readingText(_reply, _said);
    if (readingCarriesKeyword(reading, keyword)) {
      unawaited(const DiagnosticsChannel().recordVoiceStage('kws_bargein_echo'));
      return;
    }

    // 第二关：本地声纹。
    final verify = bargeInVerifier;
    if (tuning.voiceprintGuard && verify != null) {
      final match = await verify(pcm).catchError((Object _) => SpeakerMatchResult.skipped);
      if (_phase == CallPhase.ended) return;
      if (match.kind == SpeakerMatchKind.stranger) {
        unawaited(const DiagnosticsChannel().recordVoiceStage('kws_bargein_rejected'));
        return;
      }
    }
    if (_phase == CallPhase.ended) return;
    unawaited(const DiagnosticsChannel().recordVoiceStage('kws_bargein'));
    if (stopReading(keyword, tuning: tuning)) {
      _hushReading();
      return;
    }
    // _stopForWords() 第一句就是 `if (!_over) return;`：KWS 命中时往往没有一次
    // SpeechStart（那句话短、门控没来得及开一轮），_over 仍是 false，
    // 于是急停什么也没停。这里先把它置上，让它真的动手。
    _over = true;
    _heldByFastStop = true;
    _stopForWords();
  }

  /// 四期: whether [text] is the person taking the turn, or a sentence that only
  /// echoes what she is reading (a quoted request, an instruction to repeat her
  /// own words). Such a sentence carries her reply inside it — at least
  /// [takingTurnOverlap] runes of what is being read, in one piece — so it is not
  /// a request of its own, and it is not 停 either: the words are left alone and
  /// the reading is not dropped. Only in the realtime mode, and only while a
  /// reply is being read; with nothing of hers to repeat this answers true, so
  /// nothing about phase 2 or about a reply that has not begun changes.
  bool _takingTurn(String text) {
    if (!tuning.enabled && !tuning.fastSlowGate) return true;
    final reading = readingText(_reply, _said);
    final spokenReading = speakable(reading);
    final targetReading = spokenReading.isEmpty ? reading : spokenReading;
    // Nothing of hers to repeat, or too little of it to tell a quote from an
    // ordinary word: the sentence is whatever it is.
    if (targetReading.isEmpty) return true;
    return !echoesReading(text, targetReading);
  }

  /// What was said to the phone task: answered here, in the call, and sent
  /// nowhere else.
  Future<void> _takeTask(String text) async {
    final task = tasks;
    if (task == null) return;
    await _takeSmartTask(text, () => task.take(text));
  }

  Future<void> _takeSmartTask(String displayText, Future<String?> Function() action) async {
    final task = tasks;
    if (task == null) return;
    // 风格 A：对手机说的那句就是屏幕上的那句（纠错后的版本）。
    if (_hasMeaningfulWords(displayText)) {
      _heard = displayText.trim();
      notifyListeners();
    }
    // Whatever she was reading belongs to the conversation: the reading stops
    // here and its turn is left running there (the task is not that turn). None
    // of what it still writes is read over the task's answer.
    _overTimer?.cancel();
    _over = false;
    _heldByFastStop = false;
    _chatTurn = -1;
    _stopVoice();
    _voiced = false;
    _turns.add(CallTurn(_hasMeaningfulWords(displayText) ? displayText.trim() : _heard));
    _held = false;
    _heldAt = null;
    _heldMs = null;
    _heldFrom = null;
    _reply = '';
    _said = '';
    _voiced = false;
    _spoken = 0;
    _unread = false;
    _turn++;
    _replyDone = false;
    _cutAt = null;
    final hushed = _hushed == _recognizing;
    _cued = false;
    _cueTimer?.cancel();
    String? answer;
    try {
      answer = await action();
    } catch (_) {
      answer = null;
    }
    if (_phase == CallPhase.ended || !identical(_tasks, task)) return;
    if (answer == null || answer.trim().isEmpty) {
      _replyDone = true;
      _set(_out == null ? CallPhase.listening : CallPhase.speaking);
      return;
    }
    _sayTask(answer, hushed: hushed, attach: true);
    _drainTasks();
  }

  /// A sentence about the phone task, read like her own reply: nothing of it
  /// goes to the conversation. [attach] keeps it with the words just heard (the
  /// answer to them); otherwise it is a turn of its own, said by the task.
  void _sayTask(String text, {bool hushed = false, bool attach = false}) {
    if (_phase == CallPhase.ended) return;
    _reply = text;
    _said = '';
    _voiced = false;
    if (attach && _turns.isNotEmpty) {
      _turns.last = CallTurn(_turns.last.you, her: text);
    } else if (_turns.isEmpty) {
      _turns.add(CallTurn('', her: text));
    } else {
      // It speaks under the exchange it belongs to, as one more thing said.
      final her = _turns.last.her;
      _turns.last = CallTurn(_turns.last.you, her: her.isEmpty ? text : '$her\n$text');
    }
    _turn++;
    _replyDone = true;
    if (hushed) return;
    final out = _out ??= _newVoice();
    _spoken = text.length;
    out.add(text);
    out.finish();
    if (_phase == CallPhase.listening || _phase == CallPhase.thinking) _set(CallPhase.speaking);
    notifyListeners();
  }

  /// 三期: the task's state, watched while the tuning is on. It is said through
  /// the same queue as the task's own words: the reply being read is never
  /// spoken over, and there is no second announcer.
  ///
  /// Only the latest unwatched state is kept: a task that reports twice before
  /// the first line is read has one line to say, the newer one, and the older
  /// one is stale by the time it could be said.
  void _watchTaskProgress() {
    final task = tasks;
    final watched = task is CallTaskProgress ? task as CallTaskProgress : null;
    final wanted = tuning.active.enabled ? watched : null;
    if (!identical(wanted, _watched)) {
      _stopWatchingProgress();
      _watched = wanted;
      _watchingProgress = wanted != null;
      if (wanted != null) {
        _taskProgressSub = wanted.progress.listen(_onTaskProgress);
        _taskLinkSub = wanted.link.listen(_onTaskWord);
        wanted.observeProgress(true);
      }
    }
  }

  /// The state is let go (a new call, the end of this one, the tuning off):
  /// nothing of the task is said without being asked any more.
  void _stopWatchingProgress() {
    final watched = _watched;
    unawaited(_taskProgressSub?.cancel());
    _taskProgressSub = null;
    unawaited(_taskLinkSub?.cancel());
    _taskLinkSub = null;
    watched?.observeProgress(false);
    _watched = null;
    _watchingProgress = false;
    _pendingProgress = null;
  }

  void _onTaskProgress(String text) {
    if (_phase == CallPhase.ended || text.trim().isEmpty) return;
    // 任务在跑就不进待机；一停下来马上重新数。
    _cancelStandbyTimer();
    if (!_replyDone || _out != null || _over || _phase == CallPhase.hearing) {
      // The state behind the one being read: the newer one replaces it.
      _pendingProgress = text;
      return;
    }
    _sayTask(text);
  }

  /// What the task says by itself (it ended, the stop was refused, the engine
  /// went away or came back). While the conversation is still reading, it waits
  /// its turn: it is never read over her reply, and it is never mixed into one.
  void _onTaskWord(String text) {
    if (_phase == CallPhase.ended || text.trim().isEmpty) return;
    // The same sentence the task already handed the call for this turn (the
    // request's own answer) is not said twice.
    if (!_taskQueue.contains(text) && text == _reply) return;
    // The task's own word is later news than the state line waiting to be read:
    // that one is stale now, and is not said.
    _pendingProgress = null;
    if (!_replyDone || _out != null || _over) {
      _taskQueue.add(text);
      return;
    }
    _sayTask(text);
  }

  void _drainTasks() {
    if (_phase == CallPhase.ended) return;
    // The person is talking, or her reply is still going: it keeps waiting.
    if (!_replyDone || _out != null || _over || _phase == CallPhase.hearing) return;
    if (_taskQueue.isNotEmpty) {
      _pendingProgress = null;
      _sayTask(_taskQueue.removeAt(0));
      return;
    }
    final progress = _pendingProgress;
    if (progress != null) {
      _pendingProgress = null;
      _sayTask(progress);
    }
  }

  void _onReply(CallReply reply) {
    if (_phase == CallPhase.ended || _replyDone) return;
    final text = reply.text;
    if (text.length > _spoken) {
      _reply = text;
      if (_chatTurn >= 0 && _chatTurn < _turns.length) {
        _turns[_chatTurn] = CallTurn(_turns[_chatTurn].you, her: text);
      }
      // Stopped for what was said over her: what still comes of this reply is
      // not read aloud, and [_held] is where it would be picked up from.
      // 四期: a reply whose reading was let go without a resume is not read any
      // more: its text still comes (and the call shows it), its voice does not.
      if (!_held && !_unread) {
        if (_spoken == 0) {
          // 她开始说了：这一次的合流窗口关上，下回从头算。
          _thinkingMerges = 0;
          unawaited(const DiagnosticsChannel().recordVoiceStage('reply_received'));
        }
        var out = _out;
        if (out == null) {
          // 四期: a voice made for what arrived late does not begin at the reply's
          // first word — it begins where the text just handed over begins, and
          // its own [SpeechOut.heard] counts from there. Set here, never guessed
          // later: a second stop is read against it.
          out = _newVoice();
          _outFrom = _spoken;
          _out = out;
        }
        out.add(text.substring(_spoken));
        _spoken = text.length;
      }
      notifyListeners();
    }
    if (reply.done) {
      _replyDone = true;
      final out = _out;
      if (out == null) {
        // Nothing to say (the turn only ran tools, or was stopped).
        if (_phase == CallPhase.thinking) _set(CallPhase.listening);
        _drainTasks();
      } else {
        out.finish();
      }
    }
  }

  /// The person is over her and the words are not in yet: the reading stops
  /// here at once — the system voice cannot be turned down, or they talked on
  /// past the deadline — but the turn behind it is left running until the
  /// recognized words are known. Only [_cutIn] ends that turn, and only after
  /// [stopReading] has had its say, so 别念了 / 停止播报 never take it down.
  void _stopForWords() {
    _overTimer?.cancel();
    if (!_over || _held) return;
    _held = true;
    // The voice is stopped here, so nothing is left turned down: whoever reads
    // this reply on makes a fresh voice at its own volume.
    _ducked = false;
    final out = _out;
    if (out != null) {
      // 四期: a voice's count is its own text's, so the place it began is kept
      // with it — a reading already picked up midway counts from its base.
      _heldAt = out.heard;
      _heldFrom = _outFrom;
      _heldMs = _playedOf(out);
      _stopVoice();
    } else {
      // Nothing was being read: there is no place in this reply to come back to.
      _heldAt = null;
      _heldFrom = null;
      _heldMs = null;
    }
    _set(CallPhase.hearing);
  }

  static bool _isSpace(int codeUnit) =>
      codeUnit == 0x20 || codeUnit == 0x0A || codeUnit == 0x0D || codeUnit == 0x09 || codeUnit == 0x3000;

  /// Matches [heard] as a prefix of [reply] starting at [from], tolerating
  /// whitespace/newline differences introduced by [SpeechChunker] and [_joined].
  static int? _matchPrefixEnd(String reply, String heard, int from) {
    if (from < 0 || from > reply.length) return null;
    if (heard.isEmpty) return from;
    if (reply.startsWith(heard, from)) return from + heard.length;
    var i = from;
    var j = 0;
    var matched = 0;
    while (j < heard.length) {
      if (_isSpace(heard.codeUnitAt(j))) {
        j++;
        continue;
      }
      while (i < reply.length && _isSpace(reply.codeUnitAt(i))) {
        i++;
      }
      if (i >= reply.length || reply.codeUnitAt(i) != heard.codeUnitAt(j)) return null;
      i++;
      j++;
      matched++;
    }
    return matched > 0 ? i : null;
  }

  /// 四期: what she has said of [_reply], as the reply's own prefix. A voice made
  /// for part of the reply counts from its own first word, so its count is put
  /// back at the base it began at; a count that does not sit there never pushes
  /// the caption past what some voice already confirmed, and never puts another
  /// reply's words into this one.
  String _saidInReply(SpeechOut out) => _heardWhere(out.heard, _outFrom) ?? out.heard;

  /// 四期: what the person has heard of [_reply] — the voice's own count placed
  /// at its base when that can be checked against the reply, else the furthest
  /// prefix some voice already confirmed. Null when neither exists: an
  /// unmeasurable reading is null, never a guess.
  ///
  /// A report that cannot be placed (empty, not a prefix at the base, or a base
  /// that has left the reply) says nothing about this reply, and it is not
  /// allowed to wipe out what an earlier voice did confirm: the cut-in keeps the
  /// confirmed prefix, so the message that follows still tells the model where
  /// the person was cut off. Never a report from another reply either — what is
  /// read here is this reply's own [_heardAt].
  String? _heardWhere(String? heard, int? from) {
    final matchedEnd = heard == null
        ? null
        : (from == null || from < 0 || from > _reply.length
              ? heard.length
              : _matchPrefixEnd(_reply, heard, from));
    final found = heard != null && matchedEnd != null
        ? (from == null || from < 0 || from > _reply.length ? heard : _reply.substring(0, matchedEnd))
        : null;
    if (found != null) {
      final at = found.length;
      final known = _heardAt;
      if (known == null || at > known) _heardAt = at;
      return known == null || at >= known ? found : _reply.substring(0, known);
    }
    final known = _heardAt;
    if (known == null || known > _reply.length) return null;
    return _reply.substring(0, known);
  }

  /// 四期: where in [_reply] the reading was stopped, as a position in the reply
  /// — null when the voice kept no count, or when what it heard is not what
  /// stands at its base: nothing is claimed then, exactly as before.
  int? _heldResume() {
    final from = _heldFrom;
    if (from == null || _reply.isEmpty) return null;
    // The base is where this voice began; a reply that does not hold what it
    // heard there says nothing about what the person has heard.
    return _matchPrefixEnd(_reply, _heldAt ?? '', from);
  }

  /// The person takes the turn over her: she stops where they cut in, and so
  /// does the turn behind her.
  void _cutIn() {
    _overTimer?.cancel();
    if (!_over) return;
    unawaited(const DiagnosticsChannel().recordVoiceStage('interrupted'));
    _over = false;
    _heldByFastStop = false;
    // 四期: what the person has heard of the reply — a voice's own [heard] counts
    // from its own first word, so a reading picked up midway is measured back
    // into the reply through the base it began at.
    final heard = _held ? _heldAt : _out?.heard;
    final at = _heardWhere(heard, _held ? _heldFrom : _outFrom);
    // The same position [_stopForWords] took, when it stopped the reading;
    // a cut-in without that step reads the voice still playing.
    final ms = _held ? _heldMs : _playedOf(_out);
    _held = false;
    _heldAt = null;
    _heldMs = null;
    _heldFrom = null;
    _ducked = false;
    _cutMs = ms;
    if (at != null) {
      _cutAt = at;
      if (_turns.isNotEmpty && _turns.last.her.isNotEmpty) {
        _turns.last = CallTurn(_turns.last.you, her: at, cut: true);
      }
    }
    _stopVoice();
    if (!_replyDone) unawaited(conversation.interrupt());
    _replyDone = true;
    _chatTurn = -1;
    _set(CallPhase.hearing);
  }

  /// 别念了 / 停止播报: the reading stops here, the turn behind it goes on. The
  /// rest of the reply is there to read in the conversation, nothing is
  /// interrupted, and the call listens for the next sentence.
  void _hushReading() {
    _overTimer?.cancel();
    _over = false;
    _heldByFastStop = false;
    // Stopped for the words: what came meanwhile was never handed to her voice.
    if (_held) _spoken = _reply.length;
    _held = false;
    _ducked = false;
    _heldAt = null;
    _heldMs = null;
    _heldFrom = null;
    _cueTimer?.cancel();
    _stopVoice();
    _voiced = false;
    _unread = false;
    // What is still being written of this reply is not read either.
    _replyDone = true;
    _set(CallPhase.listening);
    _drainTasks();
  }

  /// It was agreement or noise: she comes back up and carries on.
  ///
  /// 四期 [resume]: what the person said was judged to be agreement (嗯、对) or
  /// 继续, so the rest of the reply was still wanted — where the reading stopped
  /// is a position to pick up from, never one to write off. Words that could not
  /// be made out do not come here with it: nothing says the rest was wanted
  /// then, and carrying on means going back to listening, as it did before.
  void _carryOn({bool resume = false}) {
    _overTimer?.cancel();
    _over = false;
    _heldByFastStop = false;
    // 四期: the position is read before the hold is let go — a reading already
    // picked up midway counts from its own base, and only [_heldResume] knows
    // which part of the reply that count stands for. A count that cannot be
    // placed in this reply is no evidence of anything heard: the reading starts
    // again where that voice started, never after what was only handed to it.
    final at = resume && _held ? _heldResume() ?? _heldFrom : null;
    // 四期: not read on — what came while the reading was stopped was never handed
    // to a voice, and a resume is the only way it is read. Left where it is, it
    // would be said later by a voice made for the newest end of this reply
    // (what nobody asked for). The reply goes on in the conversation instead.
    if (!resume && _held) {
      _spoken = _reply.length;
      _unread = true;
    }
    _held = false;
    _heldAt = null;
    _heldMs = null;
    _heldFrom = null;
    final out = _out;
    if (out == null) {
      // The reading had stopped: agreement, 继续 and noise are not a reason to
      // lose the rest of it.
      if (resume && _resumeFrom(at)) return;
      if (_phase != CallPhase.thinking) _set(CallPhase.listening);
      // Nothing left to read (or nothing to pick up): what waited behind the
      // reading is said now — a line left in the queue is not left hanging
      // because the reading had already been stopped.
      _drainTasks();
      return;
    }
    if (_ducked) {
      _ducked = false;
      out.duck(false);
    }
    _set(CallPhase.speaking);
  }

  /// 四期: the rest of this reply read again from [at] — what the person had
  /// heard when the reading was stopped for their words — in one piece, so
  /// nothing of it is skipped and nothing already heard is said twice.
  ///
  /// [from] is where the stopped reading got to, as a position in the reply
  /// (null when the voice kept no count, and then the reading picks up after
  /// everything already handed to it, as phase 2 did). Text that arrived while
  /// it was stopped is read too: it is the newest end of the same reply, never a
  /// reply of its own.
  ///
  /// 四期: the position is the voice's, not the reply's — what it heard began at
  /// [_heldFrom], and a reading picked up midway counts from its own base. So the
  /// start is measured in the reply exactly once here, and what the new voice
  /// says is read against the same base.
  bool _resumeFrom(int? from) {
    final text = _reply;
    if (text.isEmpty) return false;
    var at = _spoken <= text.length ? _spoken : text.length;
    if (from != null && from >= 0 && from < at) at = from;
    final rest = text.substring(at);
    if (rest.isEmpty) return false;
    // The same reply, read on: the position a cut-in was recorded at belongs to
    // it and is not cleared by picking the reading up again.
    final cut = _cutMs;
    final out = _out = _newVoice();
    _outFrom = at;
    // 四期: the base of [at] is where the earlier reading stopped — the person
    // was heard up to there, so the new voice starts from a confirmed position.
    final known = _heardAt;
    _heardAt = known == null || at > known ? at : known;
    if (cut != null) _cutMs = cut;
    _spoken = text.length;
    _cueTimer?.cancel();
    out.add(rest);
    if (_replyDone) out.finish();
    if (_phase != CallPhase.speaking) _set(CallPhase.speaking);
    notifyListeners();
    return true;
  }

  void _cue() {
    // Only before any reply text: the cue's stream would take the place of her voice's.
    if (_cued || !cueStill) return;
    _cued = true;
    unawaited(thinkingCue?.call());
  }

  SpeechOut _newVoice() {
    // A new reply is read from its beginning: the position the last one was cut
    // at belongs to that reply, and is not carried into this one.
    _cutMs = null;
    // 四期: a voice made here starts at the beginning of the reply; a reading
    // picked up midway is the one place that sets another base, right after.
    _outFrom = 0;
    // 四期: a reply read from its beginning has confirmed nothing of itself yet.
    _heardAt = null;
    final out = voice();
    final turn = _turn;
    _outSub = out.events.listen((event) {
      if (!identical(_out, out) || _phase == CallPhase.ended) return;
      switch (event) {
        case SpeechOutStarted():
          _voiced = true;
          _cueTimer?.cancel();
          if (_phase == CallPhase.thinking || _phase == CallPhase.listening) _set(CallPhase.speaking);
        case SpeechOutLevel(:final value):
          _voiceLevel = value;
          _said = _saidInReply(out);
          notifyListeners();
        case SpeechOutDone():
          _said = _saidInReply(out);
          _clearVoice(out);
          // 挂断的告别播完了：通话到此为止，不再回到聆听。
          if (_hangingUp) {
            _hangupNow();
            return;
          }
          if (_phase == CallPhase.speaking || (_phase == CallPhase.thinking && turn == _turn && _replyDone)) {
            _set(CallPhase.listening);
          }
          // What the task said meanwhile waits for the reading to be over.
          _drainTasks();
        case SpeechOutFailed(:final error):
          _clearVoice(out);
          _voiced = false;
          _error = error;
          // 告别没能播出来也不拖着：照样挂断。
          if (_hangingUp) {
            _hangupNow();
            return;
          }
          if (_phase == CallPhase.speaking || _phase == CallPhase.thinking) _set(CallPhase.listening);
          _drainTasks();
      }
    });
    return out;
  }

  void _clearVoice(SpeechOut out) {
    if (!identical(_out, out)) return;
    _out = null;
    unawaited(_outSub?.cancel());
    _outSub = null;
    _voiceLevel = 0;
  }

  /// 三期: how far [out] has played, when it keeps a count — a voice without
  /// one (the phone's own, a preset service) answers null, never 0.
  static int? _playedOf(Object? out) => switch (out) {
    final SpeechPlayedProgress progress => progress.playedMs,
    _ => null,
  };

  void _stopVoice() {
    final out = _out;
    if (out == null) return;
    _clearVoice(out);
    out.stop();
  }

  /// The microphone hears nothing (and nothing is recorded) while muted.
  void setMuted(bool on) {
    if (_phase == CallPhase.ended) return;
    _muted = on;
    _micLevel = 0;
    unawaited(audio.mute(on));
    if (on && _phase == CallPhase.hearing) _set(CallPhase.listening);
    notifyListeners();
  }

  /// Changed in 通话设置: the next pause is judged by it (the one under way too).
  void setPause(CallPause pause) {
    if (_phase == CallPhase.ended || pause == _pause) return;
    _pause = pause;
    // Talking over her right now: the deadline moves with the pause, from when they began.
    if (_overTimer?.isActive ?? false) {
      _overTimer!.cancel();
      final left = _confirmAfter + pause.longer - _overFor.elapsed;
      _overTimer = Timer(left.isNegative ? Duration.zero : left, _stopForWords);
    }
    // Before the microphone is open this changes nothing there; startCall takes [_pause].
    unawaited(audio.callPause(pause));
  }

  Future<void> setSpeaker(bool on) async {
    if (_phase == CallPhase.ended) return;
    if (audio.requiresSpeakerAck) {
      _speakerPreference = on;
      return _setSpeakerChecked(on);
    }
    _speaker = await audio.speaker(on);
    notifyListeners();
  }

  Future<void> _setSpeakerChecked(bool on) async {
    final request = ++_speakerRequest;
    try {
      final accepted = await audio.speaker(on);
      if (_disposed || _phase == CallPhase.ended || request != _speakerRequest) return;
      _speaker = accepted;
      if (identical(_error, _speakerError)) _error = null;
      _speakerError = null;
      final ready = _initialSpeaker;
      if (ready != null) {
        _initialSpeaker = null;
        _set(CallPhase.listening);
        ready.complete();
        return;
      }
    } catch (error) {
      if (_disposed || _phase == CallPhase.ended || request != _speakerRequest) return;
      // The existing call error state is safe for the UI's unawaited control.
      // Keep the previous preference; the requested value was not accepted.
      _error = _speakerError = error;
      if (_initialSpeaker != null) {
        // There is no acknowledged preference for this new call yet.
        _end(CallEnd.failed);
        return;
      }
    }
    notifyListeners();
  }

  /// Tapped while she speaks: she stops, the reply goes on in the conversation.
  /// Before she has begun (her voice about to be tried out on the same
  /// speaker), she won't read this reply at all.
  void skip() {
    if (_phase != CallPhase.speaking && _phase != CallPhase.thinking) return;
    // Thinking may still be making out what was said: that reply stays quiet too.
    if (_phase == CallPhase.thinking) _hushed = _recognizing;
    _cueTimer?.cancel();
    _stopVoice();
    // The rest is there to read.
    _voiced = false;
    _replyDone = true;
    _set(CallPhase.listening);
    _drainTasks();
  }

  // ── 待机（Batch 3 §7.2）───────────────────────────────

  /// 进入待机：听着，但不接活。
  ///
  /// 谁调它：语音口令「先休息吧」、自动倒计时、界面上的手动按钮。
  /// [announce] 为真时先说一句「好的，有事叫我」。
  void enterStandby({bool announce = false}) {
    if (_phase == CallPhase.ended || _standby) return;
    _standby = true;
    _cancelStandbyTimer();
    unawaited(const DiagnosticsChannel().recordVoiceStage('standby_entered'));
    if (announce) {
      final line = standbyAnnounce.trim();
      if (line.isNotEmpty && _out == null) {
        _sayStandbyLine(line);
      }
    }
    onStandbyChanged?.call(true);
    notifyListeners();
  }

  /// 离开待机。[announce] 为真时说一句应答（默认「在呢」）。
  void wakeUp({bool announce = false}) {
    if (_phase == CallPhase.ended || !_standby) return;
    _standby = false;
    unawaited(const DiagnosticsChannel().recordVoiceStage('standby_left'));
    if (announce) {
      final line = tuning.wakeReplyText.trim();
      if (line.isNotEmpty && _out == null) _sayStandbyLine(line);
    }
    onStandbyChanged?.call(false);
    notifyListeners();
  }

  /// 待机里的一句短话：走和回复一样的朗读路径，但不进历史、不算一轮。
  void _sayStandbyLine(String line) {
    _stopVoice();
    _voiced = false;
    _unread = false;
    _spoken = line.length;
    _replyDone = true;
    _reply = '';
    _said = '';
    final out = _out = _newVoice();
    out.add(line);
    out.finish();
    _set(CallPhase.speaking);
  }

  /// 待机倒计时重置：一开口、一开始播报、一有任务就重新数。
  void _restartStandbyCountdown() {
    _cancelStandbyTimer();
    // 读 tuning 本身，不读 active：待机不属于三期开关，
    // 开关关着的时候待机也要照常生效。
    final seconds = tuning.autoStandbySeconds;
    if (seconds <= 0 || _standby || _phase == CallPhase.ended) return;
    if (_phase != CallPhase.listening || _out != null || !_replyDone || _hasActiveTask) return;
    _standbyTimer = Timer(Duration(seconds: seconds), () {
      if (_disposed || _phase == CallPhase.ended) return;
      if (_phase != CallPhase.listening || _out != null || !_replyDone || _hasActiveTask) return;
      enterStandby();
    });
  }

  void _cancelStandbyTimer() {
    _standbyTimer?.cancel();
    _standbyTimer = null;
  }

  void hangUp() => _end(CallEnd.hungUp);

  /// 听到「挂断电话 / 帮我挂了 / 结束通话」: stop whatever is being read, say a short
  /// goodbye, and hang up once it has been read — or after [hangupGoodbyeTimeout]
  /// at the latest, so a voice that never finishes cannot keep the call open.
  ///
  /// The turn behind the reading is interrupted outside [hangUp]'s own cleanup:
  /// [_end] is called when the goodbye is over, and until then the call still
  /// has its microphone and its conversation.
  void _hangUpByVoice(String said) {
    if (_phase == CallPhase.ended || _hangingUp) return;
    _hangingUp = true;
    unawaited(const DiagnosticsChannel().recordVoiceStage('hangup_by_voice'));
    _overTimer?.cancel();
    _cueTimer?.cancel();
    _over = false;
    _heldByFastStop = false;
    _held = false;
    _heldAt = null;
    _heldMs = null;
    _heldFrom = null;
    _ducked = false;
    _taskQueue.clear();
    _pendingProgress = null;
    _stopVoice();
    _voiced = false;
    _unread = false;
    _chatTurn = -1;
    // The turn behind the goodbye is not wanted: it is interrupted before the
    // goodbye is spoken, so nothing of it can land on top of the farewell.
    final wasOpen = !_replyDone;
    _replyDone = true;
    if (wasOpen) unawaited(conversation.interrupt());
    final goodbye = hangupGoodbye.trim();
    _reply = goodbye;
    _said = '';
    _spoken = 0;
    _turn++;
    // 这一句就是要挂电话的那句：它没有发给对话，但已经说过了。
    final you = said.trim().isEmpty ? _heard : said.trim();
    _heard = you;
    if (_turns.isEmpty) {
      _turns.add(CallTurn(you, her: goodbye));
    } else {
      _turns.last = CallTurn(_turns.last.you.isEmpty ? you : _turns.last.you, her: goodbye);
    }
    _hangupTimer?.cancel();
    _hangupTimer = Timer(hangupGoodbyeTimeout, () {
      if (!_disposed) _end(CallEnd.hungUp);
    });
    if (goodbye.isEmpty) {
      _hangupNow();
      return;
    }
    final out = _out = _newVoice();
    _spoken = goodbye.length;
    out.add(goodbye);
    out.finish();
    _set(CallPhase.speaking);
    notifyListeners();
  }

  /// The goodbye is done (or never could be said): the call ends here.
  void _hangupNow() {
    _hangupTimer?.cancel();
    _hangupTimer = null;
    _hangingUp = false;
    _end(CallEnd.hungUp);
  }

  /// The app went to the background on a host that gives a backgrounded app no
  /// microphone (iOS, HarmonyOS): the call ends rather than listen to silence.
  /// Android's call holds the microphone in its call service, so it does not
  /// come here (voice_call_session.dart).
  void backgrounded() {
    if (!_asking) _end(CallEnd.background);
  }

  void _end(CallEnd why) {
    if (_phase == CallPhase.ended) return;
    if (_learningRecords.length >= 2) {
      onCallEndedLearn?.call(List.unmodifiable(_learningRecords));
    }
    _learningRecords.clear();
    if (audio.requiresSpeakerAck) _speakerRequest++;
    unawaited(const DiagnosticsChannel().recordVoiceStage('call_ended', code: why.index));
    _ended = why;
    _overTimer?.cancel();
    _cueTimer?.cancel();
    _cancelStandbyTimer();
    _cancelPendingWakeReply();
    _standby = false;
    _hangupTimer?.cancel();
    _hangupTimer = null;
    _hangingUp = false;
    _heldByFastStop = false;
    _heldMs = null;
    _cutMs = null;
    _echoCancelled = null;
    _gateKind = null;
    _taskQueue.clear();
    _pendingProgress = null;
    _stopVoice();
    unawaited(audio.stopCall());
    unawaited(_taskSub?.cancel());
    _taskSub = null;
    // 三期: the state is let go with the call, and the runner stopped watching.
    _stopWatchingProgress();
    unawaited(_replySub?.cancel());
    unawaited(_audioSub?.cancel());
    _set(CallPhase.ended);
    final ready = _initialSpeaker;
    _initialSpeaker = null;
    ready?.complete();
  }

  void _set(CallPhase phase) {
    if (_phase != phase && phase == CallPhase.listening) {
      unawaited(const DiagnosticsChannel().recordVoiceStage('listening'));
    }
    _phase = phase;
    // 待机倒计时只在「安静听着」时走：一开口、一进 thinking 或 speaking
    // 就停下来，回到 listening 重新数。
    if (phase == CallPhase.listening) {
      _restartStandbyCountdown();
    } else {
      _cancelStandbyTimer();
    }
    if (!_disposed) notifyListeners();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    // Quiet first: the page is going away and listens no more.
    _disposed = true;
    _end(CallEnd.hungUp);
    conversation.dispose();
    super.dispose();
  }
}

/// What was said could not be sent (no engine, the conversation is busy elsewhere).
class CallSendFailed implements Exception {
  const CallSendFailed();
}