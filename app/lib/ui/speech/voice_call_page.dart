// 语音通话: one page over the conversation, lit like Siri but quieter: a
// sphere of clear glass with soft colour drifting inside, the same colour
// running faintly round the screen's edge, all of it made from the theme's
// colour and following its light or dark (call/call_visuals.dart). Behind it a dark field, the person's own picture,
// or 伙伴小屋's character mouthing the reply (call/call_backdrop.dart). What was
// heard and what she says arrive underneath; mute, hang up and loudspeaker sit
// at the bottom; an approval or question the conversation waits on comes up
// above them and is answered right here.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../performance/performance_state.dart';
import '../../state/android_features.dart' show operatingSystemProvider;
import '../../speech/call/browser_call_task.dart' show BrowserTaskStage, CallTaskState;
import '../../speech/call/chat_call.dart';
import '../../speech/call/voice_call.dart';
import '../../speech/read_aloud.dart';
import '../../speech/speech_out.dart' show speakable;
import '../../speech/speech_settings.dart';
import '../../state/account_state.dart';
import '../../state/notify_state.dart';
import '../companion/companion_ask.dart';
import '../companion/companion_stage.dart';
import '../fx/voice_ring/voice_ring.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'call/call_backdrop.dart';
import 'call/call_parts.dart';
import 'call/call_transcript.dart';
import 'call/call_visuals.dart';
import 'call/voice_call_session.dart';
import 'speech_ui.dart';

/// Route transition used when opening or restoring a [VoiceCallPage].
Route<void> voiceCallRoute(BuildContext context, {required String title, required CallConversation conversation}) {
  return PageRouteBuilder<void>(
    opaque: true,
    fullscreenDialog: true,
    transitionDuration: AppMotion.of(context, const Duration(milliseconds: 520)),
    reverseTransitionDuration: AppMotion.of(context, AppMotion.collapse),
    pageBuilder: (_, _, _) => VoiceCallPage(title: title, conversation: conversation),
    transitionsBuilder: (_, animation, _, child) {
      final curve = CurvedAnimation(parent: animation, curve: AppMotion.enter, reverseCurve: AppMotion.exit);
      // Opening: the page rises out of the dark.
      return FadeTransition(
        opacity: curve,
        child: ScaleTransition(scale: Tween(begin: 1.06, end: 1.0).animate(curve), child: child),
      );
    },
  );
}

/// Restores a minimized [VoiceCallSession] back to full screen.
Future<void> reopenVoiceCall(NavigatorState navigator, VoiceCallSession session) async {
  if (session.call.phase == CallPhase.ended) return;
  final container = ProviderScope.containerOf(navigator.context, listen: false);
  await navigator.push(
    voiceCallRoute(
      navigator.context,
      title: session.title.isEmpty ? appL10n.commonNewChat : session.title,
      conversation: session.conversation,
    ),
  );
  if (container.read(voiceCallSessionsProvider).minimizedSession == null) {
    container.read(callChatProvider.notifier).set(null);
  }
}

/// Opens a call with [conversation]; [backdrop], when given, is the picture
/// behind it whatever the call settings say (her room's call shows her).
Future<void> openVoiceCall(
  BuildContext context, {
  required String title,
  required CallConversation conversation,
  CallBackdrop? backdrop,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  container.read(readAloudProvider.notifier).stop();
  await Navigator.of(context).push(
    voiceCallRoute(context, title: title, conversation: conversation),
  );
}

/// Opens a call with the main chat's conversation. [session] gives its id,
/// creating it for a new chat; [title] heads the page.
Future<void> openChatCall(
  BuildContext context, {
  required String title,
  required Future<String?> Function() session,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  container.read(readAloudProvider.notifier).stop();
  final existing = container.read(voiceCallSessionsProvider).minimizedSession;
  if (existing != null) {
    await reopenVoiceCall(Navigator.of(context), existing);
    return;
  }
  await Navigator.of(context).push(
    voiceCallRoute(context, title: title, conversation: ChatCallConversation(container, session)),
  );
  // Off the call: its conversation is no longer the one being heard (ChatCallConversation set it).
  if (container.read(voiceCallSessionsProvider).minimizedSession == null) {
    container.read(callChatProvider.notifier).set(null);
  }
}

class VoiceCallPage extends ConsumerStatefulWidget {
  const VoiceCallPage({super.key, required this.title, required this.conversation});

  final String title;
  final CallConversation conversation;

  @override
  ConsumerState<VoiceCallPage> createState() => _VoiceCallPageState();
}

class _VoiceCallPageState extends ConsumerState<VoiceCallPage> with TickerProviderStateMixin {
  /// The call, owned by the app scope for this conversation: a view the system
  /// detaches for a moment (hidden/paused, a rebuild) comes back to the same
  /// one, and no page ever opens a second microphone.
  late final VoiceCallSessions _sessions;

  /// The conversation this page's call was opened for. Kept here because the
  /// route builds a new `VoiceCallPage` on every rebuild: the widget's own
  /// field is not the object this state is showing.
  late final CallConversation _conversation;
  late final VoiceCallSession _session;
  late final VoiceCallController _call = _session.call;
  CallScene get _scene => _session.scene;
  late final AnimationController _enter = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );
  Timer? _leave;
  DateTime? _since;

  /// The route this page is on, kept from didChangeDependencies: dispose asks
  /// whether it is still there, and looking it up there would take a
  /// dependency while the element is going away.
  ModalRoute<Object?>? _route;

  // Her, when she is the backdrop.
  final _stage = CompanionStageController();
  bool _stageReady = false;
  bool _stageFailed = false;
  double _mouthAt = 0;
  bool _mouthOpen = false;

  /// A finger on the light: it gives a little.
  bool _pressed = false;

  /// The system asks for less motion (read each build): the light holds still
  /// and the page comes in without its staggered rise.
  bool _still = false;

  /// 四期: the public-page task's own state, as this page shows it (null when
  /// the conversation has no such task, or keeps no such value).
  ///
  /// It is a value of the task, not a spoken line: listening to it subscribes to
  /// nothing on the phone and says nothing — the call's tuning is not involved,
  /// so a call that never watches the progress still shows the same state.
  ValueListenable<CallTaskState?>? _taskStates;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  @override
  void initState() {
    super.initState();
    // Read here, not in dispose: the app scope outlives every page.
    _sessions = ref.read(voiceCallSessionsProvider);
    _conversation = widget.conversation;
    _session = _sessions.open(_conversation, title: widget.title);
    // This page is one of the pages showing the call: the call is not released
    // while another route still shows it (a page pushed over the call page).
    _session.seenBy(this);
    _session.listenArrivals(_arrived);
    _since = _session.since;
    _call.addListener(_changed);
    // 四期: the task's state, on its own seam (no observeProgress, no line said).
    _taskStates = _call.taskStates?..addListener(_taskChanged);
    HapticFeedback.mediumImpact();
    _enter.forward();
    // Back to a call that ended while this page was away (the phone hung up):
    // it leaves the way a finished call always does.
    if (_call.phase == CallPhase.ended) _scheduleLeave();
    unawaited(_session.start());
  }

  /// 四期: the task's state changed (a new task, 取消, the real end): the page
  /// shows the latest one, the way it shows a phase change.
  void _taskChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _changed() {
    if (!mounted) return;
    // The phase's own touches come from the session (it saw them first).
    if (_call.phase == CallPhase.ended) _scheduleLeave();
    setState(() {});
  }

  /// The call is over: the light sinks away first; ended for a reason, the
  /// reason stays a moment and then the page leaves by itself.
  void _scheduleLeave() {
    if (_leave != null) return;
    _leave = Timer(
      _call.ended == CallEnd.hungUp ? const Duration(milliseconds: 380) : const Duration(milliseconds: 2600),
      () {
        if (!mounted) return;
        // The call page itself, not a sheet open over it (字幕, 背景).
        final route = ModalRoute.of(context);
        // Already left (Back just before this): nothing of anyone else's is closed.
        if (route == null || !route.isActive) return;
        final navigator = Navigator.of(context);
        if (!route.isCurrent) navigator.popUntil((r) => r == route);
        unawaited(navigator.maybePop());
      },
    );
  }

  /// A new phase: a touch under the finger, and her mood when she is there.
  /// The session reports them (a page that was away still gets the mood right).
  void _arrived(CallPhase phase) {
    if (!mounted) return;
    _since = _session.since;
    switch (phase) {
      case CallPhase.listening:
        HapticFeedback.lightImpact();
      case CallPhase.hearing:
        HapticFeedback.selectionClick();
      case CallPhase.speaking:
        HapticFeedback.lightImpact();
      case CallPhase.ended:
        HapticFeedback.mediumImpact();
      default:
        break;
    }
    if (_stageReady) {
      _stage.command('mood', {
        'mood': switch (phase) {
          CallPhase.thinking || CallPhase.starting => 'thinking',
          CallPhase.speaking => 'speaking',
          CallPhase.ended => 'idle',
          _ => 'listening',
        },
      });
      if (phase != CallPhase.speaking) _stage.command('quiet');
    }
  }

  void _tick(double seconds) {
    _scene.tick(
      seconds,
      phase: _call.phase,
      mic: _call.micLevel,
      voice: _call.voiceLevel,
      isMuted: _call.muted,
      still: _still,
    );
    // Her mouth follows the voice, twenty times a second at most.
    if (_stageReady && seconds - _mouthAt > 0.05) {
      final speaking = _call.phase == CallPhase.speaking;
      final open = speaking ? (_scene.level * 1.3).clamp(0.0, 1.0) : 0.0;
      if (speaking || _mouthOpen) {
        _stage.command('mouth', {'value': open});
        _mouthOpen = open > 0;
        _mouthAt = seconds;
      }
    }
  }

  @override
  void dispose() {
    _leave?.cancel();
    _enter.dispose();
    _call.removeListener(_changed);
    _taskStates?.removeListener(_taskChanged);
    // A page that is rebuilding has already put its own there: only ours goes.
    _session.forgetArrivals(_arrived);
    // The page is gone for good (Back, 挂断, the close after an ending): hang the
    // call up with it. A view the system took away and put back (a detach and
    // rebuild, hidden/paused) keeps its route, and keeps the call with it.
    //
    // A route of this page that is still there is a page the system detached
    // for a moment, not someone leaving the call. And a page that leaves while
    // another page still shows the same call leaves the call to that page: it is
    // released only when the last page showing it goes.
    _session.leftBy(this);
    if (!(_route?.isActive ?? false)) _sessions.release(_conversation);
    super.dispose();
  }

  void _hangUp() {
    HapticFeedback.heavyImpact();
    _call.hangUp();
  }

  void _minimize() {
    if (_call.phase == CallPhase.ended) return;
    HapticFeedback.selectionClick();
    _sessions.minimize(_conversation);
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    final navigator = Navigator.of(context);
    if (!route.isCurrent) navigator.popUntil((r) => r == route);
    unawaited(navigator.maybePop());
  }

  (String, bool) _status(L10n l10n) {
    if (_call.phase == CallPhase.ended) {
      return (
        switch (_call.ended) {
          CallEnd.permission => l10n.speechCallEndPermission,
          CallEnd.microphone => l10n.speechCallEndMicrophone,
          CallEnd.noRecognizer =>
            wordsForIos
                ? (ref.read(accountProvider).signedIn
                      ? l10n.iosSpeechCallEndNoRecognizerSignedIn
                      : l10n.iosSpeechCallEndNoRecognizer)
                : (ref.read(accountProvider).signedIn
                      ? l10n.speechCallEndNoRecognizerSignedIn
                      : l10n.speechCallEndNoRecognizer),
          CallEnd.background => l10n.speechCallEndBackground,
          CallEnd.failed => l10n.speechCallEndFailed,
          CallEnd.hungUp || null => l10n.speechCallEnded,
        },
        false,
      );
    }
    // 取消 asked for, the task's own end not in yet (browser_call_task.dart):
    // said while it waits for the phone's answer. An ended call keeps its own
    // line above, so the end is never hidden behind 正在取消.
    // 待机（Batch 3 §7.2）：状态栏就该直接告诉人怎么叫醒。
    if (_call.standby) {
      final wake = ref.read(callSettingsProvider).wakeWords;
      final first = wake.isEmpty ? '' : wake.first;
      return (first.isEmpty ? '待机中' : '待机中 · 喊“$first”唤醒', true);
    }
    if (_call.cancelling) return ('正在取消…', true);
    if (_call.muted && _call.phase != CallPhase.speaking && _call.phase != CallPhase.thinking) {
      return (l10n.speechCallMuted, false);
    }
    return switch (_call.phase) {
      CallPhase.starting => (l10n.speechCallStarting, true),
      CallPhase.listening => (l10n.speechCallListening, true),
      CallPhase.hearing => (l10n.speechCallHearing, false),
      CallPhase.thinking => (l10n.speechCallThinking, true),
      CallPhase.speaking => (l10n.speechCallSpeaking, false),
      CallPhase.ended => (l10n.speechCallEnded, false),
    };
  }

  /// The light in the middle: Libraries.dev's voice ring (its ribbon or its single line),
  /// listening to the person, speaking with her voice, turning while it thinks; or the glass orb.
  Widget _light(CallVisual visual, CallPalette palette, bool dark, double size) {
    if (visual == CallVisual.glass) {
      return CallLight(key: const ValueKey('glass'), scene: _scene, palette: palette, size: size);
    }
    final phase = _call.phase;
    return VoiceRing(
      key: ValueKey(visual),
      type: visual == CallVisual.mono ? VoiceRingType.mono : VoiceRingType.ring,
      state: switch (phase) {
        CallPhase.starting || CallPhase.thinking => VoiceRingState.processing,
        CallPhase.listening || CallPhase.hearing => VoiceRingState.listening,
        CallPhase.speaking => VoiceRingState.speaking,
        CallPhase.ended => VoiceRingState.idle,
      },
      size: size * 0.82,
      theme: dark ? VoiceRingTheme.dark : VoiceRingTheme.light,
      paused: phase == CallPhase.ended,
      level: () => switch (_call.phase) {
        CallPhase.hearing when !_call.muted => VoiceRingLevel.mic(_call.micLevel),
        CallPhase.speaking => VoiceRingLevel.playback(_call.voiceLevel),
        _ => 0,
      },
    );
  }

  /// [child] coming in with the page: a fade and a short rise, starting at [from] (0–1).
  Widget _rise(double from, Widget child, {double distance = 18}) {
    if (_still) return child;
    final curve = CurvedAnimation(
      parent: _enter,
      curve: Interval(from, math.min(1, from + 0.5), curve: Curves.easeOutCubic),
    );
    return AnimatedBuilder(
      animation: curve,
      builder: (context, child) => Opacity(
        opacity: curve.value,
        child: Transform.translate(offset: Offset(0, (1 - curve.value) * distance), child: child),
      ),
      child: child,
    );
  }

  /// The light, which gives a little under the finger; tapped while she speaks, she skips ahead.
  Widget _lightKey(L10n l10n, String status, CallVisual visual, CallPalette palette, bool dark, double size) {
    return Semantics(
      button: _call.phase == CallPhase.speaking,
      label: status,
      hint: _call.phase == CallPhase.speaking ? l10n.speechCallSkipHint : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: _call.phase == CallPhase.speaking
            ? () {
                HapticFeedback.lightImpact();
                _call.skip();
              }
            : null,
        child: AnimatedScale(
          scale: _pressed ? 0.93 : 1,
          duration: AppMotion.of(context, _pressed ? AppMotion.press : const Duration(milliseconds: 420)),
          curve: _pressed ? Curves.easeOut : Curves.elasticOut,
          child: AnimatedSwitcher(
            duration: AppMotion.of(context, AppMotion.slow),
            child: _light(visual, palette, dark, size),
          ),
        ),
      ),
    );
  }

  /// [child] growing and shrinking smoothly as its words come and go (at once with less motion).
  Widget _grow(Widget child) => _still
      ? child
      : AnimatedSize(
          duration: AppMotion.of(context, AppMotion.emphasized),
          curve: AppMotion.std,
          alignment: Alignment.bottomCenter,
          child: child,
        );

  void _openTranscript() {
    HapticFeedback.selectionClick();
    unawaited(showCallTranscript(context, _call));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    _still = AppMotion.reduced(context);
    final settings = ref.watch(callSettingsProvider);
    final performance = ref.watch(performanceDefaultsProvider);
    final blur = performance.blur;
    // The keys sit over a field that moves every frame, so their frosting is redone every
    // frame too: more than HarmonyOS's renderer, or the light mode, can spare.
    final keyBlur = blur && !performance.lightweight && ref.watch(operatingSystemProvider) != 'ohos';
    final ended = _call.phase == CallPhase.ended;
    final image =
        settings.backdrop == CallBackdrop.image && settings.image.isNotEmpty && File(settings.image).existsSync()
        ? settings.image
        : null;
    final her = settings.backdrop == CallBackdrop.companion && !_stageFailed;
    final (status, dots) = _status(l10n);
    final error = _call.error;
    final sessionId = switch (_conversation) {
      final ChatCallConversation chat => chat.sessionId,
      _ => null,
    };
    final width = MediaQuery.sizeOf(context).width;
    final lightSize = math.min(340.0, width * 0.86);
    final hearing = _call.phase == CallPhase.hearing;
    final heard = ended ? '' : _call.heard;
    // While the person speaks, her last words step aside for theirs.
    final reply = hearing ? '' : speakable(_call.caption).replaceAll('\n', ' ');
    final failing = ended ? null : error;
    // Light or dark as the theme is; a picture or her behind always reads as dark.
    final dark = theme.brightness == Brightness.dark || image != null || her;
    final palette = CallPalette.of(theme.colorScheme, light: !dark);
    final ink = CallInk(dark: dark, child: const SizedBox());

    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop && _call.phase != CallPhase.ended && _session.viewCount <= 1) {
          _sessions.minimize(_conversation);
        }
      },
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: CallInk(
        dark: dark,
        child: Scaffold(
          backgroundColor: palette.field,
          body: CallClock(
            onTick: _tick,
            child: Stack(
              fit: StackFit.expand,
              children: [
                CallField(scene: _scene, palette: palette, center: her ? 0.66 : 0.4),
                // A new backdrop fades in over the old one.
                AnimatedSwitcher(
                  duration: AppMotion.of(context, AppMotion.slow),
                  switchInCurve: AppMotion.enter,
                  switchOutCurve: AppMotion.exit,
                  child: switch ((image, her)) {
                    (final path?, _) => ImageBackdrop(key: ValueKey(path), path: path, blur: blur),
                    (_, true) => CompanionBackdrop(
                      key: const ValueKey('her'),
                      controller: _stage,
                      onReady: () {
                        if (!mounted) return;
                        setState(() => _stageReady = true);
                        _arrived(_call.phase);
                      },
                      onFailed: () {
                        if (mounted) {
                          setState(() {
                            _stageFailed = true;
                            _stageReady = false;
                          });
                        }
                      },
                    ),
                    _ => const SizedBox.expand(key: ValueKey('sea')),
                  },
                ),
                // The screen's edge glows only with the glass orb; the ring is light enough on its own.
                if (settings.visual == CallVisual.glass) CallEdgeGlow(scene: _scene, palette: palette),
                if (her)
                  // Her feet fade into the water so the words below stay readable.
                  const IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Color(0x00030712), Color(0x00030712), Color(0xD9030712), Color(0xF2030712)],
                          stops: [0, 0.46, 0.7, 1],
                        ),
                      ),
                    ),
                  ),
                SafeArea(
                  child: Column(
                    children: [
                      _rise(
                        0.05,
                        _TopBar(
                          title: widget.title,
                          since: _since,
                          live: !ended && _since != null,
                          blur: keyBlur,
                          onMinimize: ended ? null : _minimize,
                          onTranscript: _openTranscript,
                          onBackdrop: ended
                              ? null
                              // Trying voices out plays on her speaker: she stops this reply first.
                              : () => unawaited(showCallBackdropSheet(context, inCall: true, beforeVoice: _call.skip)),
                        ),
                        distance: -14,
                      ),
                      Expanded(
                        child: her
                            ? const SizedBox.expand()
                            : LayoutBuilder(
                                // The words below take the room they need; the light gives way (to 56 % at least).
                                builder: (context, box) => Center(
                                  child: Transform.scale(
                                    scale: (box.maxHeight / (lightSize * 1.04)).clamp(0.56, 1.0),
                                    child: OverflowBox(
                                      maxWidth: lightSize,
                                      maxHeight: lightSize,
                                      child: _lightKey(l10n, status, settings.visual, palette, dark, lightSize),
                                    ),
                                  ),
                                ),
                              ),
                      ),
                      _rise(
                        0.3,
                        CallStatus(
                          text: status,
                          dots: dots,
                          color: ended && _call.ended != CallEnd.hungUp ? ink.warn : null,
                        ),
                      ),
                      // 四期: where the public-page task is — read-only, and only
                      // while there is a task and the call is still up.
                      if (!ended)
                        if ((_taskStates?.value ?? _call.taskState) case final state?)
                          if (state.stage != BrowserTaskStage.none)
                            Padding(
                              padding: const EdgeInsets.only(top: 10),
                              child: _rise(0.34, _TaskState(state: state)),
                            ),
                      const SizedBox(height: 14),
                      // What is being said, as much of it as fits; a tap opens all of it.
                      Semantics(
                        button: _call.turns.isNotEmpty,
                        hint: _call.turns.isNotEmpty ? l10n.speechCallTranscriptHint : null,
                        child: GestureDetector(
                          key: const ValueKey('call-captions'),
                          behavior: HitTestBehavior.opaque,
                          onTap: _call.turns.isEmpty ? null : _openTranscript,
                          child: _grow(
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 28),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 560),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    HeardLine(text: heard, speaking: hearing),
                                    if (heard.isNotEmpty && (reply.isNotEmpty || failing != null))
                                      const SizedBox(height: 12),
                                    if (failing != null)
                                      Text(
                                        speechErrorText(l10n, failing, listening: true),
                                        key: const ValueKey('call-error'),
                                        textAlign: TextAlign.center,
                                        style: theme.textTheme.bodyMedium?.copyWith(color: ink.warn),
                                      )
                                    else
                                      RevealText(
                                        key: const ValueKey('call-reply'),
                                        text: reply,
                                        done: _call.phase != CallPhase.speaking,
                                        style: theme.textTheme.bodyLarge?.copyWith(
                                          color: ink.fg.withValues(alpha: 0.94),
                                          height: 1.6,
                                          fontSize: 18,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (sessionId != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                          child: CompanionAsk(sessionId: sessionId),
                        ),
                      const SizedBox(height: 26),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          _rise(
                            0.4,
                            CallKey(
                              key: const ValueKey('call-mute'),
                              icon: _call.muted ? AppIcons.micMuted : AppIcons.voice,
                              label: _call.muted ? l10n.speechCallUnmute : l10n.speechCallMute,
                              on: _call.muted,
                              blur: keyBlur,
                              onTap: ended ? null : () => _call.setMuted(!_call.muted),
                            ),
                            distance: 28,
                          ),
                          _rise(
                            0.48,
                            HangUpKey(
                              key: const ValueKey('call-hang-up'),
                              icon: AppIcons.hangUp,
                              label: l10n.speechCallHangUp,
                              onTap: ended ? null : _hangUp,
                            ),
                            distance: 34,
                          ),
                          _rise(
                            0.52,
                            CallKey(
                              key: const ValueKey('call-standby'),
                              icon: Icons.bedtime_outlined,
                              label: _call.standby ? '唤醒' : '待机',
                              on: _call.standby,
                              blur: keyBlur,
                              onTap: ended
                                  ? null
                                  : () {
                                      if (_call.standby) {
                                        _call.wakeUp(announce: true);
                                      } else {
                                        _call.enterStandby(announce: true);
                                      }
                                    },
                            ),
                            distance: 24,
                          ),
                          _rise(
                            0.56,
                            CallKey(
                              key: const ValueKey('call-speaker'),
                              icon: _call.speaker ? AppIcons.readAloud : AppIcons.earpiece,
                              label: _call.speaker ? l10n.speechCallSpeakerOn : l10n.speechCallEarpiece,
                              on: _call.speaker,
                              blur: keyBlur,
                              onTap: ended ? null : () => unawaited(_call.setSpeaker(!_call.speaker)),
                            ),
                            distance: 28,
                          ),
                        ],
                      ),
                      const SizedBox(height: 28),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      ),
    );
  }
}

/// 四期: where the call's public-page task is, in one quiet line under the
/// status — the state the task itself reports, never a guess about it.
///
/// [CallTaskState.unconfirmed] is said as unconfirmed (the engine that ran the
/// task is gone, or it was not found again): it is not an end, and it is never
/// shown as 已完成 or 已取消. The words are the app's existing ones (进行中,
/// 正在取消, 待确认, 已完成, 失败, 已取消), so nothing new has to be translated.
class _TaskState extends StatelessWidget {
  const _TaskState({required this.state});

  final CallTaskState state;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final ink = CallInk.of(context);
    final text = switch (state) {
      // The end is not confirmed: shown as unconfirmed, never as an end.
      CallTaskState(unconfirmed: true) => l10n.stateCordisPending,
      CallTaskState(stage: BrowserTaskStage.cancelling) => '正在取消…',
      CallTaskState(stage: BrowserTaskStage.done) => l10n.commonCompleted,
      CallTaskState(stage: BrowserTaskStage.failed) => l10n.commonFailed,
      CallTaskState(stage: BrowserTaskStage.cancelled) => l10n.commonCancelled,
      // Submitting, waiting on the phone, or working: all of it is under way.
      _ => l10n.commonInProgress,
    };
    final color = switch (state) {
      CallTaskState(unconfirmed: true) => ink.warn,
      CallTaskState(stage: BrowserTaskStage.done) => const Color(0xFF3FCB8E),
      CallTaskState(stage: BrowserTaskStage.failed) => ink.warn,
      _ => ink.dim,
    };
    return Semantics(
      liveRegion: true,
      child: Row(
        key: const ValueKey('call-task-state'),
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 5,
            height: 5,
            decoration: BoxDecoration(shape: BoxShape.circle, color: color),
          ),
          const SizedBox(width: 6),
          Text(
            text,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(color: color, letterSpacing: 0.6),
          ),
        ],
      ),
    );
  }
}

/// The top bar: the clock and the conversation's name in one frosted capsule,
/// between two frosted round keys, 字幕 and 背景, all three the same height.
class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.title,
    required this.since,
    required this.live,
    required this.blur,
    required this.onMinimize,
    required this.onTranscript,
    required this.onBackdrop,
  });

  final String title;
  final DateTime? since;
  final bool live;
  final bool blur;
  final VoidCallback? onMinimize;
  final VoidCallback onTranscript;
  final VoidCallback? onBackdrop;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    final ink = CallInk.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
      child: Row(
        children: [
          _RoundKey(
            key: const ValueKey('call-minimize'),
            icon: Icons.keyboard_arrow_down_rounded,
            label: '收起通话',
            blur: blur,
            onTap: onMinimize,
          ),
          const SizedBox(width: 8),
          _RoundKey(
            key: const ValueKey('call-transcript'),
            icon: AppIcons.callTranscript,
            label: l10n.speechCallTranscriptHint,
            blur: blur,
            onTap: onTranscript,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Center(
              child: _Frosted(
                blur: blur,
                shape: const StadiumBorder(),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CallTimer(since: since, live: live),
                      Container(
                        width: 1,
                        height: 14,
                        margin: const EdgeInsets.symmetric(horizontal: 10),
                        color: ink.glassBorder,
                      ),
                      Flexible(
                        child: Text(
                          title,
                          key: const ValueKey('call-title'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            color: ink.fg,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.2,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          _RoundKey(
            key: const ValueKey('call-backdrop'),
            icon: AppIcons.settings,
            label: l10n.speechCallSettings,
            blur: blur,
            onTap: onBackdrop,
          ),
        ],
      ),
    );
  }
}

/// Frosted glass 40 high in [shape]: the call's glass tint and hairline over a
/// blur of what is behind ([blur], as the performance setting allows).
class _Frosted extends StatelessWidget {
  const _Frosted({required this.shape, required this.blur, required this.child, this.width});

  final OutlinedBorder shape;
  final bool blur;
  final double? width;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ink = CallInk.of(context);
    final glass = Container(
      width: width,
      height: 40,
      decoration: ShapeDecoration(
        color: ink.glass,
        shape: shape.copyWith(side: BorderSide(color: ink.glassBorder)),
      ),
      child: child,
    );
    if (!blur) return glass;
    return ClipPath(
      clipper: ShapeBorderClipper(shape: shape),
      child: BackdropFilter(filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18), child: glass),
    );
  }
}

/// A small round glass key in the top bar; gives a little under the finger.
class _RoundKey extends StatefulWidget {
  const _RoundKey({super.key, required this.icon, required this.label, required this.blur, required this.onTap});

  final IconData icon;
  final String label;
  final bool blur;
  final VoidCallback? onTap;

  @override
  State<_RoundKey> createState() => _RoundKeyState();
}

class _RoundKeyState extends State<_RoundKey> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final ink = CallInk.of(context);
    final onTap = widget.onTap;
    return Semantics(
      button: true,
      enabled: onTap != null,
      label: widget.label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: onTap == null ? null : (_) => setState(() => _down = true),
        onTapCancel: () => setState(() => _down = false),
        onTapUp: (_) => setState(() => _down = false),
        onTap: onTap == null
            ? null
            : () {
                HapticFeedback.selectionClick();
                onTap();
              },
        child: AnimatedScale(
          scale: _down ? 0.9 : 1,
          duration: AppMotion.of(context, _down ? AppMotion.press : AppMotion.standard),
          curve: _down ? Curves.easeOut : Curves.easeOutBack,
          child: _Frosted(
            width: 40,
            shape: const CircleBorder(),
            blur: widget.blur,
            child: Icon(widget.icon, size: 18, color: ink.fg.withValues(alpha: onTap == null ? 0.35 : 0.8)),
          ),
        ),
      ),
    );
  }
}
