// 语音通话: the call as the app scope holds it, not as the page holds it.
//
// Android keeps a call's microphone in the call service, so the system taking
// the page's view away for a moment (hidden/paused, a detach and reattach, a
// rebuild of the route) must not end the call or open a second one. So the
// controller, the settings it follows and the live captions live here, in the
// ProviderScope, one per call: a page shows them and passes its taps on, and
// asks for the same one again when it comes back.
//
// The call still ends where it always did: the person leaving the page (Back,
// 挂断 — voice_call_page.dart releases the session), a failure the native side
// reports, or Android ending it: the phone stops the recording and her native
// playback first, then sends `callHangUp`, and the ordinary hang-up finishes
// the rest here.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueChanged;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/widgets.dart' show AppLifecycleListener, AppLifecycleState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../../companion/companion_voice.dart';
import '../../../diagnostics/diagnostics_channel.dart';
import '../../../companion/companion_voice_source.dart';
import '../../../l10n/l10n.dart';
import '../../../state/android_features.dart' show operatingSystemProvider;
import '../../../state/app_notes.dart';
import '../../../state/hotword_db_state.dart';
import '../../../state/notify_state.dart';
import '../../../state/streaming_asr_model_state.dart';
import '../../../state/streaming_asr_state.dart';
import '../../../state/streaming_pcm_state.dart';
import '../../../usage/usage_stats.dart';
import '../../../state/voice_settings.dart';
import '../../../state/voice_state.dart';
import '../../../state/voiceprint_state.dart';
import '../../../speech/deepseek_speech.dart';
import '../../../speech/speech_audio.dart';
import '../../../speech/speech_out.dart';
import '../../../speech/speech_settings.dart';
import '../../../speech/voice_cloud.dart';
import '../../../state/kws_state.dart';
import '../../../voice/kws_keywords.dart';
import '../../../voice/live_words.dart';
import '../../../voice/streaming_kws.dart';
import '../../../voice/native_trial.dart';
import '../../../voice/streaming_asr_model.dart';
import '../../../voice/streaming_pcm.dart';
import '../../../speech/call/thinking_cue.dart';
import '../../../speech/call/voice_call.dart';
import '../../../speech/call/voice_tuning.dart';
import '../../../speech/call/voice_turn_judge.dart';
import '../../chat/voice/voice_bridge.dart';
import 'call_visuals.dart';

/// One call, and everything that keeps it going outside its page.
class VoiceCallSession {
  VoiceCallSession(this._container, this.conversation, {this.title = '', this.onEnded}) {
    _call = VoiceCallController(
      audio: _audio,
      conversation: conversation,
      recognizer: () async {
        // The phone's own voice warms up while the call starts, not when changed mid-reply.
        await _settleVoice(warm: _call.phase == CallPhase.starting);
        return _container.read(callRecognizerProvider)();
      },
      voice: () => speechOutFor(
        _voice,
        deepseek: _deepseek,
        audio: _audio,
        speaker: _speaker,
        call: true,
        levels: true,
        gap: _container.read(deepSeekSpeechGapProvider),
      ),
      // The saved ones, not the defaults shown while they load (a first call after launch).
      choices: () async {
        final saved = await _container.read(callSettingsProvider.notifier).ready();
        return (
          bargeIn: saved.bargeIn,
          speaker: saved.speaker,
          spokenHint: saved.spoken ? appNote(appL10n.speechCallHint) : null,
          pause: saved.pause,
        );
      },
      permission: () async => await _bridge.requestPermission() == VoicePermission.granted,
      cutNote: (heard) => appNote(heard.isEmpty ? appL10n.speechCallCutEarly : appL10n.speechCallCutNote(heard)),
      thinkingCue: () async {
        // Asked again after the settings: her voice may have begun meanwhile.
        if ((await _container.read(callSettingsProvider.notifier).ready()).cue && _call.cueStill) {
          await playThinkingCue(_audio);
        }
      },
      onAcousticSample: _saveAcousticSample,
      turnJudge: _container.read(voiceTurnJudgeProvider),
      speakerVerifier: _container.read(voiceSpeakerVerifierProvider),
      hotwordHintProvider: () => _container.read(hotwordDbProvider).database.slowGuardHint(),
      dynamicHotwordsProvider: () => _container.read(hotwordDbProvider).database.slowGuardTriggerTerms(),
      // 待机时的声纹门卫（Batch 3 §7.3）：最小 350 ms，先比唤醒词样本。
      wakeVerifier: (wav, {speechDuration}) => _container
          .read(voiceprintProvider.notifier)
          .verifyWakeWordWav(
            wav,
            speechDuration: speechDuration,
            sensitivity: _container.read(callSettingsProvider).voiceprintSensitivity,
          ),
      onStandbyChanged: _standbyChanged,
      // 播报中急停的 50 ms 本地声纹（Batch 4 §8.3）：阈值比唤醒时宽 0.06。
      bargeInVerifier: (pcm) => _container
          .read(voiceprintProvider.notifier)
          .verifyBargeInPcm(pcm, sensitivity: _container.read(callSettingsProvider).voiceprintSensitivity),
      // 待机唤醒的声纹：比的是唤醒词样本，不是日常短话样本（见 VoiceCallController.wakeWordVerifier）。
      wakeWordVerifier: (pcm) => _container
          .read(voiceprintProvider.notifier)
          .verifyWakeWordPcm(pcm, sensitivity: _container.read(callSettingsProvider).voiceprintSensitivity),
      onCallEndedLearn: (records) {
        if (!_disposed) unawaited(_container.read(hotwordDbProvider.notifier).learnFromRecords(records));
      },
    )..addListener(_changed);
    // Changed in 通话设置 (or anywhere) during the call: from the next sentence on.
    // The container, not a page: a page may be gone while these answer.
    _voiceSettings = _container.listen(speechVoiceSettingsProvider, (_, _) => unawaited(_settleVoice()));
    _recognizerSettings = _container.listen(voiceSettingsProvider, (_, _) => unawaited(_call.refreshRecognizer()));
    _cloudAsr = _container.listen(cloudAsrProvider, (_, _) => unawaited(_call.refreshRecognizer()));
    _pauseSetting = _container.listen(callSettingsProvider.select((s) => s.pause), (_, pause) => _call.setPause(pause));
    _lifecycle = AppLifecycleListener(onStateChange: _wentAway);
  }

  final ProviderContainer _container;

  /// Where this call's messages go and its replies come from.
  final CallConversation conversation;
  final void Function(VoiceCallSession)? onEnded;

  String title;
  bool _minimized = false;
  bool get minimized => _minimized;
  int get viewCount => _views.length;
  void setMinimized(bool value) => _minimized = value;

  late final VoiceCallController _call;

  /// The light in the middle: the page paints it, this keeps its clock.
  final _scene = CallScene();

  /// Live captions, once the call listens, when the streaming model is on the phone.
  LiveWords? _live;

  /// 离线 KWS（Batch 4）：下了模型、开得起才有它。
  StreamingKws? _kws;
  StreamSubscription<Uint8List>? _kwsFrames;

  /// Her voice for the next reply.
  late CompanionVoiceSettings _voice =
      _container.read(speechVoiceSettingsProvider) ?? _container.read(speechVoiceSettingsProvider.notifier).defaults;

  late final ProviderSubscription<CompanionVoiceSettings?> _voiceSettings;
  late final ProviderSubscription<VoiceMode> _recognizerSettings;
  late final ProviderSubscription<CloudAsrSettings> _cloudAsr;
  late final ProviderSubscription<CallPause> _pauseSetting;
  late final AppLifecycleListener _lifecycle;

  /// Where 三期 runs: the switch is offered there and nowhere else.
  late final bool _isAndroid = _container.read(operatingSystemProvider) == 'android';

  /// Every other host ends a call when the app leaves the screen, as before;
  /// Android's call service keeps the microphone, so it does not.
  late final bool _endsWhenAway = !_isAndroid;

  late final SpeechAudio _audio = _container.read(speechAudioProvider);
  late final DeepSeekSpeechResolver _deepseek = _container.read(deepSeekSpeechProvider);
  late final CompanionSpeaker _speaker = _container.read(speechSpeakerProvider);
  late final VoiceBridge _bridge = _container.read(voiceBridgeProvider);

  /// The pages showing this call right now, in the order they came.
  ///
  /// Two routes may show the same call at once (a page pushed over the call
  /// page). Each one is here while it is on screen, and the last one leaving is
  /// what lets the call end: a page closing over another page's call is not the
  /// person leaving the call.
  final _views = <Object>[];

  /// [view] is showing this call.
  void seenBy(Object view) {
    if (!_views.contains(view)) _views.add(view);
  }

  /// [view] is gone: it shows nothing of this call any more.
  void leftBy(Object view) => _views.remove(view);

  /// Whether any page still shows this call.
  bool get watched => _views.isNotEmpty;

  /// When the microphone came on: the page's clock counts from here.
  DateTime? _since;

  /// Phase changes, for what each page showing this call does about them (a
  /// touch, her mood): every page showing the call hears all of them, and a
  /// page that leaves hears none — one page closing never takes the arrivals of
  /// the page underneath with it.
  final _arrivals = <ValueChanged<CallPhase>>{};

  /// [page] hears this call's phase changes from now on.
  void listenArrivals(ValueChanged<CallPhase> page) => _arrivals.add(page);

  /// [page] is gone: it hears nothing more of this call.
  void forgetArrivals(ValueChanged<CallPhase> page) => _arrivals.remove(page);

  VoiceCallController get call => _call;
  CallScene get scene => _scene;
  DateTime? get since => _since;

  CallPhase _shown = CallPhase.starting;
  bool _started = false;
  bool _disposed = false;
  int _settling = 0;
  bool _acousticCapture = false;
  int _sampleSeq = 0;

  Future<void> _saveAcousticSample(AcousticSample sample) async {
    if (!_acousticCapture || _disposed) return;
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/voice_debug');
    await dir.create(recursive: true);
    final ts = DateTime.now().millisecondsSinceEpoch;
    final seq = ++_sampleSeq;
    final wavName = '${ts}_$seq.wav';
    await File('${dir.path}/$wavName').writeAsBytes(sample.wav, flush: true);
    final record = {
      'sample_id': '${ts}_$seq',
      'wav': wavName,
      'durationMs': sample.durationMs,
      'speechMs': sample.speechMs,
      'echoCancelled': sample.echoCancelled,
      'gate': sample.gateKind,
      'routeOut': sample.speaker ? 'speaker' : 'earpiece',
      'liveCaption': sample.liveCaption,
      'rawText': sample.rawText,
      'action': sample.action,
      if (sample.rmsDbfs != null) 'rmsDbfs': sample.rmsDbfs,
      if (sample.proximity != null) 'proximity': sample.proximity,
      if (sample.judgeAction != null) 'judgeAction': sample.judgeAction,
      if (sample.judgeLatencyMs != null) 'judgeLatencyMs': sample.judgeLatencyMs,
      if (sample.speakerMatch != null) 'speakerMatch': sample.speakerMatch,
      if (sample.speakerScore != null) 'speakerScore': sample.speakerScore,
      'ts': DateTime.now().toIso8601String(),
    };
    await File('${dir.path}/samples.jsonl').writeAsString('${jsonEncode(record)}\n', mode: FileMode.append);
  }

  /// The call as it starts: once, however many pages show it.
  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;
    // 三期's switch, read once as this call starts: the saved one, not the
    // defaults shown while they load. Flipped during the call, it reaches the
    // next call only — this one keeps what it set out with.
    final saved = await _container.read(callSettingsProvider.notifier).ready();
    // Hung up while they were loading: nothing of this call starts.
    if (_disposed) return;
    _acousticCapture = saved.acousticCapture;
    if (_isAndroid) {
      unawaited(_container.read(voiceprintProvider.notifier).refresh());
      unawaited(_container.read(hotwordDbProvider.notifier).refresh());
    }
    _call.tuning = VoiceTuning(
      enabled: _isAndroid && saved.phase3Realtime,
      fastSlowGate: _isAndroid,
      voiceprintGuard: _isAndroid && saved.voiceprintGuard,
      // 待机与唤醒（Batch 3 §7.1）：三项设置随通话开始注入。
      wakeWords: saved.wakeWords,
      wakeReplyText: saved.wakeReplyText,
      autoStandbySeconds: saved.autoStandbySeconds,
    );
    final pcm = _container.read(streamingPcmCaptureProvider);
    final asr = _container.read(streamingAsrProvider);
    // Asked for while the call starts; a probe that fails means no captions,
    // never a call that does not start (the handler is attached here, not at
    // the await below, so an early failure is not unhandled).
    final found = _liveModel().then<({StreamingAsrModel model, NativeTrial? trial})?>(
      (chosen) {
        if (!_disposed && chosen == null) _call.setLiveCaptionsAvailable(false);
        return chosen;
      },
      onError: (Object _) {
        if (!_disposed) _call.setLiveCaptionsAvailable(false);
        return null;
      },
    );
    await _call.start();
    try {
      final chosen = await found;
      if (chosen == null || _disposed || _call.phase == CallPhase.ended) {
        if (!_disposed && chosen == null) _call.setLiveCaptionsAvailable(false);
        return;
      }
      final live = _live = LiveWords(
        pcm,
        asr,
        chosen.model,
        StreamingPcmSource.call,
        _call.live,
        trial: chosen.trial,
        // Captions that stop mid-call leave the call itself going, and fall
        // back to safe ducking/timeout barge-in if realtime mode was on.
        onFailure: (_) {
          _live = null;
          _call.setLiveCaptionsAvailable(false);
        },
      );
      await live.start();
      // KWS 是跟着小耳朵一起起的：它们共享同一条帧流。
      unawaited(_startKws());
    } on Object {
      // Without live captions the call goes on with safe barge-in fallback.
      _live = null;
      _call.setLiveCaptionsAvailable(false);
    }
  }

  /// What live captions run on here: the same choice the page would make,
  /// read from the container so a closed page is no one's problem.
  Future<({StreamingAsrModel model, NativeTrial? trial})?> _liveModel() async {
    if (_container.read(operatingSystemProvider) == 'ohos') {
      // The probe is autoDispose: held while it runs, re-asked next time.
      final probe = _container.listen(ohosStreamingAsrReadyProvider, (_, _) {});
      try {
        final ready = await _container.read(ohosStreamingAsrReadyProvider.future);
        return ready == SystemAsrReadiness.ready ? (model: const StreamingAsrModel.system(), trial: null) : null;
      } finally {
        probe.close();
      }
    }
    final models = await _container.read(streamingAsrModelStoreProvider.future);
    final model = await models.installed();
    if (model == null) return null;
    final hotwordsPath = await _container.read(hotwordDbProvider.notifier).syncStreamingHotwordsFile(
          File(model.tokens).parent.path,
          model.tokens,
        );
    return (
      model: hotwordsPath == null ? model : model.copyWith(hotwordsFile: hotwordsPath),
      trial: models.trial,
    );
  }

  /// [_voice] from the settings: DeepSeek's with nobody to pay for it here
  /// becomes the phone's own; the phone's own warms up.
  Future<void> _settleVoice({bool warm = false}) async {
    final mine = ++_settling;
    var next = await _container.read(speechVoiceSettingsProvider.notifier).ready();
    if (_disposed) return;
    if (next.source == CompanionVoiceSource.deepseek) {
      final speech = await _deepseek();
      if (speech == null) {
        next = next.copyWith(source: CompanionVoiceSource.system);
      } else {
        speech.close();
      }
    }
    // A later choice has the last word, whichever answer comes back first.
    if (_disposed || mine != _settling) return;
    // Setting the speaker up would cut a reply it is reading: that only as the
    // call starts; a change later only starts the phone's engine, and takes
    // effect with the next reply.
    if (next.source != CompanionVoiceSource.deepseek) {
      unawaited(warm ? _speaker.ready(next) : _speaker.warmPhone());
    }
    _voice = next;
  }

  /// 待机状态变了：待机时小耳朵不再吞 CPU，唤醒瞬间马上回来。
  ///
  /// Batch 4 会在这里同时切换 KWS 词集（待机 → 唤醒词；唤醒 → 急停词）。
  void _standbyChanged(bool standby) {
    if (_disposed) return;
    // 待机：198MB 小耳朵不再吃帧，KWS 只听唤醒词；
    // 唤醒：小耳朵立即回来，KWS 改听急停词。
    _live?.setPaused(standby);
    unawaited(_kws?.setMode(standby ? KwsMode.standby : KwsMode.bargeIn) ?? Future<void>.value());
  }

  /// 起 KWS（Batch 4 §8.3 / §8.4）。
  ///
  /// 未下载、初始化失败：安静返回，通话照旧走小耳朵。
  /// 一句话：KWS 不在的时候，这条路就当不存在。
  Future<void> _startKws() async {
    if (_disposed || _kws != null) return;
    final state = _container.read(kwsProvider);
    if (!state.installed) {
      // 没安装就不去碰它：下一通通话再看一次。
      if (state.phase == KwsPhase.loading) unawaited(_container.read(kwsProvider.notifier).refresh());
      return;
    }
    final dir = await _container.read(kwsProvider.notifier).modelDir();
    if (dir == null || _disposed) return;
    // 把选中的词写成 keywords.txt：一直只听唤醒词，急停词是固定的 8 个。
    await _writeKeywords(dir);
    if (_disposed) return;
    final kws = StreamingKws(
      modelDir: dir,
      onHit: (hit) {
        if (_disposed || _call.phase == CallPhase.ended) return;
        if (hit.mode == KwsMode.standby) {
          unawaited(_call.kwsWakeWord(hit.pcm));
        } else if (hit.mode == KwsMode.bargeIn) {
          unawaited(_call.kwsBargeIn(keyword: hit.keyword, pcm: hit.pcm));
        }
      },
    );
    final ok = await kws.start();
    if (!ok || _disposed) {
      await kws.stop();
      return;
    }
    _kws = kws;
    // 两套词告知它：命中后要按当前模式核对归属。
    kws.setWordSets(
      wakeWords: _call.tuning.wakeWords,
      stopWords: stopKeywords.map((keyword) => keyword.text),
    );
    unawaited(kws.setMode(_call.standby ? KwsMode.standby : KwsMode.bargeIn));
    // 与 LiveWords 共享同一条帧流：绝不开第二个录音机。
    _kwsFrames = kws.attach(_container.read(streamingPcmCaptureProvider).frames);
    unawaited(const DiagnosticsChannel().recordVoiceStage('kws_ready'));
  }

  /// 把唤醒词写成 KWS 能读的 keywords.txt。
  ///
  /// 翻不出音素的词（日文假名等）不写：它们照样可用，只是走
  /// 「声纹 + 大耳朵复核」那条路。
  Future<void> _writeKeywords(String dir) async {
    final wakes = _call.tuning.wakeWords;
    final buffer = StringBuffer(compileKeywords(wakes, threshold: 0.20));
    buffer.write(compileKeywords(stopKeywords.map((k) => k.text)));
    final file = File('$dir/keywords.txt');
    await file.writeAsString(buffer.toString(), flush: true);
  }

  void _changed() {
    final phase = _call.phase;
    if (phase == _shown) return;
    _shown = phase;
    if (phase == CallPhase.listening && _since == null) {
      _since = DateTime.now();
      // Anonymous usage statistics: a call got through (the microphone is on).
      _container.read(usageStatsProvider.notifier).count(UsageCount.call);
    }
    for (final page in List.of(_arrivals)) {
      page(phase);
    }
    if (phase == CallPhase.ended) onEnded?.call(this);
  }

  void _wentAway(AppLifecycleState state) {
    if (!_endsWhenAway) return;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) _call.backgrounded();
  }

  /// The call is over for good: nothing of it waits for a page that comes back.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _lifecycle.dispose();
    _voiceSettings.close();
    _recognizerSettings.close();
    _cloudAsr.close();
    _pauseSetting.close();
    _arrivals.clear();
    final live = _live;
    _live = null;
    if (live != null) unawaited(live.stop());
    unawaited(_kwsFrames?.cancel() ?? Future<void>.value());
    _kwsFrames = null;
    final kws = _kws;
    _kws = null;
    if (kws != null) unawaited(kws.stop());
    _scene.dispose();
    _call
      ..removeListener(_changed)
      ..dispose();
  }
}

/// The call the app is in, if any: opened by the page that starts one, handed
/// back to a page that shows it again, and hung up when the person leaves.
///
/// One at a time: the microphone has a single owner, so a page for another
/// conversation closes the call before it opens its own rather than leaving two
/// fighting over the recording (the old page's taps then find nothing to drive).
class VoiceCallSessions extends ChangeNotifier {
  VoiceCallSessions(this._container);

  final ProviderContainer _container;
  VoiceCallSession? _live;
  bool _disposed = false;

  /// The active call session, if any.
  VoiceCallSession? get current => _live;

  /// The active call session when minimized into the floating bar.
  VoiceCallSession? get minimizedSession {
    final live = _live;
    if (live == null || !live.minimized || live.call.phase == CallPhase.ended) return null;
    return live;
  }

  /// The call with [conversation], started if this is the first page to ask.
  VoiceCallSession open(CallConversation conversation, {String? title}) {
    final live = _live;
    if (live != null && identical(live.conversation, conversation)) {
      if (title != null && title.isNotEmpty) live.title = title;
      if (live.minimized) {
        live.setMinimized(false);
        _notify();
      }
      return live;
    }
    // Nothing is taken over: the call that was up ends first.
    _live = null;
    live?.dispose();
    final created = _live = VoiceCallSession(_container, conversation, title: title ?? '', onEnded: _onSessionEnded);
    _notify();
    return created;
  }

  /// The call with [conversation] if that is the one up; null otherwise.
  VoiceCallSession? of(CallConversation conversation) {
    final live = _live;
    return live != null && identical(live.conversation, conversation) ? live : null;
  }

  /// Minimizes the call for [conversation] into the floating bar without hanging up.
  void minimize(CallConversation conversation) {
    final live = _live;
    if (live == null || !identical(live.conversation, conversation)) return;
    if (live.call.phase == CallPhase.ended || live.minimized) return;
    live.setMinimized(true);
    _notify();
  }

  /// Minimizes whichever call is currently active, if any.
  bool minimizeActive() {
    final live = _live;
    if (live == null || live.call.phase == CallPhase.ended) return false;
    if (!live.minimized) {
      live.setMinimized(true);
      _notify();
    }
    return true;
  }

  /// Ends and disposes the active call (used by the floating bar's hang-up button).
  void endActive() {
    final live = _live;
    if (live == null) return;
    _live = null;
    live.setMinimized(false);
    live.call.hangUp();
    live.dispose();
    _container.read(callChatProvider.notifier).set(null);
    _notify();
  }

  /// The page is leaving: its call is hung up (its own dispose hangs up).
  ///
  /// Nothing happens while another page still shows the same call, or while the
  /// call is minimized into the floating bar.
  void release(CallConversation conversation) {
    final live = _live;
    if (live == null || !identical(live.conversation, conversation)) return;
    if (live.watched || (live.minimized && live.call.phase != CallPhase.ended)) return;
    _live = null;
    live.dispose();
    _notify();
  }

  void _onSessionEnded(VoiceCallSession session) {
    if (_disposed || !identical(_live, session)) return;
    if (session.minimized) {
      session.setMinimized(false);
      _live = null;
      session.dispose();
      _container.read(callChatProvider.notifier).set(null);
    }
    _notify();
  }

  void _notify() {
    if (_disposed) return;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!_disposed) notifyListeners();
      });
    } else {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    final live = _live;
    _live = null;
    live?.dispose();
    super.dispose();
  }
}

final voiceCallSessionsProvider = Provider<VoiceCallSessions>((ref) {
  final sessions = VoiceCallSessions(ref.container);
  ref.onDispose(sessions.dispose);
  return sessions;
});
