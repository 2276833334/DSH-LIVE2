import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/companion/companion_voice_source.dart';
import 'package:dsh_app/speech/deepseek_speech.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_settings.dart';
import 'package:dsh_app/speech/call/browser_call_task.dart';
import 'package:dsh_app/speech/call/voice_call.dart';
import 'package:dsh_app/speech/voice_cloud.dart';
import 'package:dsh_app/state/app_notes.dart';
import 'package:dsh_app/state/voice_state.dart';
import 'package:dsh_app/ui/speech/call/call_backdrop.dart';
import 'package:dsh_app/ui/speech/call/call_parts.dart';
import 'package:dsh_app/ui/speech/call/voice_call_mini_bar.dart';
import 'package:dsh_app/ui/speech/call/voice_call_session.dart';
import 'package:dsh_app/ui/speech/voice_call_page.dart';
import 'package:dsh_app/state/android_features.dart' show operatingSystemProvider;
import 'package:dsh_app/ui/speech/call/call_visuals.dart';
import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/composer_fakes.dart';
import '../chat/support/harness.dart';
import 'speech_fakes.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  /// Taps the button that opens the call page and lets the call come up (the
  /// saved voice is read with real async work before it starts listening).
  Future<void> openCallPage(WidgetTester tester, {void Function()? opened}) async {
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    opened?.call();
    for (var i = 0; i < 25; i++) {
      await tester.pump(const Duration(milliseconds: 60));
      if (i % 5 == 0) await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    }
  }

  /// [still]: the system asks for less motion. [opened] runs on the page's first frame.
  Future<(FakeAudio, FakeConversation)> pumpCall(
    WidgetTester tester, {
    List<Override> extra = const [],
    bool still = false,
    void Function()? opened,
    String said = '这周末北京天气怎么样',
    CallConversation? withConversation,
  }) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final audio = FakeAudio();
    final fake = FakeConversation();
    final conversation = withConversation ?? fake;
    await tester.pumpWidget(
      testApp(
        Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (context) => MediaQuery(
                        data: MediaQuery.of(context).copyWith(disableAnimations: still),
                        child: VoiceCallPage(title: '周末去哪儿玩', conversation: conversation),
                      ),
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
        overrides: [
          speechAudioProvider.overrideWithValue(audio),
          callRecognizerProvider.overrideWithValue(() async => FakeCloud(said)),
          voiceBridgeProvider.overrideWithValue(FakeVoiceBridge()),
          deepSeekSpeechProvider.overrideWithValue(() async => FakeDeepSeek()),
          ...extra,
        ],
      ),
    );
    await openCallPage(tester, opened: opened);
    return (audio, fake);
  }

  testWidgets('a turn on the page: heard, sent, the reply arriving; hang up closes it', (tester) async {
    final (audio, conversation) = await pumpCall(tester);
    expect(find.text('周末去哪儿玩'), findsOneWidget);
    expect(find.byType(CallLight), findsOneWidget, reason: 'the glass orb by default');
    expect(audio.calls, contains('callStart:bargeIn=true'));
    expect(find.text('在听'), findsOneWidget);

    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(Uint8List(32044), const Duration(seconds: 2)));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.text('这周末北京天气怎么样'), findsOneWidget);
    expect(conversation.sent.single, endsWith('这周末北京天气怎么样'));
    // "This is a call" goes to the model as a note the chat does not show.
    expect(withoutAppNotes(conversation.sent.single), '这周末北京天气怎么样');

    conversation.reply('北京晴，最高二十度。');
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    // The caption follows her voice: nothing before it plays, all of it once played.
    expect(tester.widget<RevealText>(find.byType(RevealText)).text, isEmpty);
    final id = RegExp(r'^open:(\S+):call=true$').firstMatch(audio.calls.lastWhere((c) => c.startsWith('open:')))![1]!;
    audio
      ..emit(PlayEvent(id, PlayPhase.start))
      ..emit(PlayEvent(id, PlayPhase.done));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(tester.widget<RevealText>(find.byType(RevealText)).text, '北京晴，最高二十度。');

    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(audio.calls, contains('callStop'));
    expect(find.byType(VoiceCallPage), findsNothing);
  });

  testWidgets('a long question is shown whole, and 字幕 opens the call in full', (tester) async {
    const long = '我想问一下这个周末北京的天气怎么样，如果下雨的话有没有什么室内的地方可以带孩子去玩，最好离朝阳区近一点';
    final (audio, conversation) = await pumpCall(tester, said: long);
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(Uint8List(32044), const Duration(seconds: 5)));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    // Whole, over several lines, not cut to one.
    expect(find.text(long, findRichText: true), findsOneWidget);

    conversation.reply('北京晴，最高二十度。', done: true);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.tap(find.byKey(const ValueKey('call-captions')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    final list = find.byKey(const ValueKey('call-transcript-list'));
    expect(find.descendant(of: list, matching: find.text(long)), findsOneWidget);
    expect(find.descendant(of: list, matching: find.text('北京晴，最高二十度。')), findsOneWidget);
  });

  testWidgets('a call that fails with 字幕 open closes the call page, not just the sheet', (tester) async {
    final (audio, _) = await pumpCall(tester);
    await tester.tap(find.byKey(const ValueKey('call-transcript')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    audio.emit(const CallError('mic'));
    for (var i = 0; i < 70; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.byType(VoiceCallPage), findsNothing);
  });

  testWidgets('字幕 follows new words at the bottom; scrolled up, the reader stays put', (tester) async {
    final (audio, conversation) = await pumpCall(tester);
    const reply = '这周末北京以晴为主，周六最高二十度，周日傍晚可能有小雨。带孩子的话，朝阳区可以去科技馆新馆，室内展区很大。';
    Future<void> turn() async {
      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(Uint8List(32044), const Duration(seconds: 2)));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      conversation.reply(reply, done: true);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    for (var i = 0; i < 5; i++) {
      await turn();
    }
    await tester.tap(find.byKey(const ValueKey('call-transcript')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    final list = find.byKey(const ValueKey('call-transcript-list'));
    ScrollPosition position() =>
        tester.state<ScrollableState>(find.descendant(of: list, matching: find.byType(Scrollable))).position;
    expect(position().maxScrollExtent, greaterThan(0));
    expect(position().pixels, position().maxScrollExtent, reason: 'opens at the newest');

    // At the bottom: new words are followed.
    await turn();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(position().pixels, closeTo(position().maxScrollExtent, 1));

    // Scrolled up by the reader: more words do not pull them back.
    await tester.drag(list, const Offset(0, 300));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    final kept = position().pixels;
    expect(kept, lessThan(position().maxScrollExtent - 100));
    await turn();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(position().pixels, closeTo(kept, 1));

    // Back at the bottom; her words arrive (the follow is scheduled for the
    // frame's end) and the reader scrolls up before that frame: they stay up.
    await tester.drag(list, const Offset(0, -3000));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(position().pixels, closeTo(position().maxScrollExtent, 1));
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(Uint8List(32044), const Duration(seconds: 2)));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    conversation.reply(reply, done: true);
    await tester.drag(list, const Offset(0, 300));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(position().pixels, lessThan(position().maxScrollExtent - 100));
  });

  testWidgets('字幕 before anything is said: the page says so', (tester) async {
    await pumpCall(tester);
    await tester.tap(find.byKey(const ValueKey('call-transcript')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.text('还没开口。你们说的话会一句句记在这里。'), findsOneWidget);
  });

  for (final (os, frosted) in [('android', true), ('ohos', false)]) {
    testWidgets('on $os the keys over the moving field ${frosted ? 'are' : 'are not'} frosted', (tester) async {
      await pumpCall(tester, extra: [operatingSystemProvider.overrideWithValue(os)]);
      expect(find.byType(BackdropFilter), frosted ? findsWidgets : findsNothing);
      await tester.tap(find.byKey(const ValueKey('call-hang-up')));
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWidgets('mute and loudspeaker keys switch and say so', (tester) async {
    final (audio, _) = await pumpCall(tester);
    await tester.tap(find.byKey(const ValueKey('call-mute')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(audio.calls, contains('mute:true'));
    expect(find.text('取消静音'), findsOneWidget);
    expect(find.text('已静音'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('call-speaker')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(audio.calls, contains('speaker:false'));
    expect(find.text('听筒'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('背景: the water by default; a picture once picked; her only when she lives here', (tester) async {
    final (audio, _) = await pumpCall(tester, extra: [callBackdropPickerProvider.overrideWithValue(() async => null)]);
    await tester.tap(find.byKey(const ValueKey('call-backdrop')));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('通话设置'), findsOneWidget);
    // In a call the sheet also offers her voice and the recognition.
    expect(find.byKey(const ValueKey('call-voice')), findsOneWidget);
    expect(find.byKey(const ValueKey('call-recognition')), findsOneWidget);
    // 停顿多久算说完: 适中 by default; 耐心 is kept and reaches the call.
    await tester.ensureVisible(find.text('耐心'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('耐心'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(
      ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage))).read(callSettingsProvider).pause,
      CallPause.patient,
    );
    expect(audio.calls, contains('callPause:patient'));
    expect(find.text('深海'), findsOneWidget);
    expect(find.text('选一张图'), findsOneWidget);
    // No companion pack in tests: her card is there but can't be chosen.
    await tester.tap(find.byKey(const ValueKey('backdrop-companion')));
    await tester.pump(const Duration(milliseconds: 300));
    final container = ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage)));
    expect(container.read(callSettingsProvider).backdrop, CallBackdrop.sea);
    await tester.tapAt(const Offset(20, 20));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('the first call after launch keeps the saved earpiece and no barge-in', (tester) async {
    SharedPreferences.setMockInitialValues({'speech_call_v1': '{"speaker":false,"bargeIn":false}'});
    final (audio, _) = await pumpCall(tester);
    expect(audio.calls, contains('callStart:bargeIn=false'));
    expect(audio.calls, contains('speaker:false'));
    expect(audio.calls, isNot(contains('speaker:true')));
    expect(find.text('听筒'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('hung up while her voice is still being read: the closed page is asked nothing more', (tester) async {
    final gate = Completer<void>();
    await pumpCall(tester, extra: [speechVoiceSettingsProvider.overrideWith(() => _SlowVoice(gate.future))]);
    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.byType(VoiceCallPage), findsNothing);
    // DeepSeek's voice by default: it would look up who pays for it next.
    gate.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  /// The app going away and coming back, as the system reports it.
  void wentAway(WidgetTester tester) {
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  void cameBack(WidgetTester tester) {
    for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  testWidgets('on Android the call outlives hidden/paused: same controller, one microphone', (tester) async {
    final (audio, conversation) = await pumpCall(tester, extra: [operatingSystemProvider.overrideWithValue('android')]);
    final container = ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage)));
    final session = container.read(voiceCallSessionsProvider).of(conversation)!;
    final call = session.call;
    expect(audio.calls.where((c) => c.startsWith('callStart:bargeIn=')).length, 1);
    expect(find.text('在听'), findsOneWidget);

    wentAway(tester);
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    // Still the same call, still listening, nothing ended and nothing restarted.
    expect(identical(session.call, call), isTrue);
    expect(call.phase, CallPhase.listening);
    expect(call.ended, isNull);
    expect(audio.calls, isNot(contains('callStop')));
    expect(audio.calls.where((c) => c.startsWith('callStart:bargeIn=')).length, 1);
    expect(find.text('在听'), findsOneWidget);

    cameBack(tester);
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    // Back on the same page and the same instance: a turn still goes through.
    expect(identical(session.call, call), isTrue);
    expect(audio.calls.where((c) => c.startsWith('callStart:bargeIn=')).length, 1);
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(Uint8List(32044), const Duration(seconds: 2)));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(conversation.sent.single, endsWith('这周末北京天气怎么样'));

    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(audio.calls, contains('callStop'));
    expect(find.byType(VoiceCallPage), findsNothing);
  });

  testWidgets('on Android a second page for the same conversation joins the call, not a second one', (tester) async {
    final (audio, conversation) = await pumpCall(tester, extra: [operatingSystemProvider.overrideWithValue('android')]);
    final container = ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage)));
    final first = container.read(voiceCallSessionsProvider).of(conversation)!;
    // Another page asking for the same conversation gets the same call.
    expect(identical(container.read(voiceCallSessionsProvider).open(conversation), first), isTrue);
    expect(identical(first.call, container.read(voiceCallSessionsProvider).open(conversation).call), isTrue);
    expect(audio.calls.where((c) => c.startsWith('callStart:bargeIn=')).length, 1);
  });

  // 四期 P4-ROUTE：同一通话的两层页面（真实 push/pop，同一会话）。上层先走，
  // 底层仍拿着同一通通话、同一个任务状态；底层真的退出，才按原规则清理一次。
  testWidgets('P4 double route preserves shared call: the page underneath keeps the same call', (tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final audio = FakeAudio();
    final runner = _StateRunner();
    final conversation = _TaskConversation(runner);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      testApp(
        Navigator(
          key: navigator,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (context) => VoiceCallPage(title: '周末去哪儿玩', conversation: conversation),
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
        overrides: [
          speechAudioProvider.overrideWithValue(audio),
          callRecognizerProvider.overrideWithValue(() async => FakeCloud()),
          voiceBridgeProvider.overrideWithValue(FakeVoiceBridge()),
          deepSeekSpeechProvider.overrideWithValue(() async => FakeDeepSeek()),
        ],
      ),
    );
    // 第一页开起这一通（保存的声音要一点真实异步工作）。
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    for (var i = 0; i < 25; i++) {
      await tester.pump(const Duration(milliseconds: 60));
      if (i % 5 == 0) await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    }
    expect(audio.calls.where((c) => c.startsWith('callStart:bargeIn=')).length, 1, reason: '先开起这一通');
    final container = ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage)));
    final session = container.read(voiceCallSessionsProvider).of(conversation)!;
    final call = session.call;
    runner.where(const CallTaskState(stage: BrowserTaskStage.running));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('进行中'), findsOneWidget);

    // 同一个通话再开一层（真实 push，同一个会话）。
    unawaited(
      navigator.currentState!.push(
        MaterialPageRoute<void>(
          builder: (context) => VoiceCallPage(title: '周末去哪儿玩', conversation: conversation),
        ),
      ),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.byType(VoiceCallPage, skipOffstage: false), findsNWidgets(2), reason: '两页共存');
    expect(identical(container.read(voiceCallSessionsProvider).of(conversation), session), isTrue, reason: '同一通通话');
    expect(audio.calls.where((c) => c.startsWith('callStart:bargeIn=')).length, 1, reason: '第二页不重开这一通');

    // 上层 pop：底层继续用同一会话，不重开、不挂断。
    navigator.currentState!.pop();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.byType(VoiceCallPage), findsOneWidget);
    expect(identical(container.read(voiceCallSessionsProvider).of(conversation), session), isTrue, reason: '底层仍持有同一会话');
    expect(identical(call, session.call), isTrue, reason: '同一个控制器');
    expect(call.phase, CallPhase.listening, reason: '上层 pop 不结束通话');
    expect(call.ended, isNull);
    expect(audio.calls, isNot(contains('callStop')), reason: '上层 pop 不挂断');
    expect(find.byKey(const ValueKey('call-task-state')), findsOneWidget);
    expect(find.text('进行中'), findsOneWidget, reason: '当前任务仍在');
    expect(tester.takeException(), isNull);

    // 之后的改变，底层照样刷新。
    runner.where(const CallTaskState(stage: BrowserTaskStage.done));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('已完成'), findsOneWidget);

    // 底层也退出：这时才清理，且只清理一次。
    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(audio.calls.where((c) => c == 'callStop').length, 1, reason: '只挂断一次');
    expect(container.read(voiceCallSessionsProvider).of(conversation), isNull, reason: '最后一个页面走了才清理');
    expect(find.byType(VoiceCallPage, skipOffstage: false), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('elsewhere going away still ends the call, as before', (tester) async {
    final (audio, _) = await pumpCall(tester, extra: [operatingSystemProvider.overrideWithValue('ohos')]);
    wentAway(tester);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(audio.calls, contains('callStop'));
    expect(find.text('切到后台时通话会结束'), findsOneWidget);
    cameBack(tester);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('the phone hangs up (callHangUp): her voice stops, the call is cleaned up once', (tester) async {
    final (audio, conversation) = await pumpCall(tester, extra: [operatingSystemProvider.overrideWithValue('android')]);
    final container = ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage)));
    // A turn sent before the phone's own hang-up; then her reply being read.
    audio.emit(const SpeechStart(over: false));
    audio.emit(Utterance(Uint8List(32044), const Duration(seconds: 2)));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(conversation.sent.single, endsWith('这周末北京天气怎么样'));
    conversation.reply('北京晴，最高二十度。');
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    final id = RegExp(r'^open:(\S+):call=true$').firstMatch(audio.calls.lastWhere((c) => c.startsWith('open:')))![1]!;
    audio.emit(PlayEvent(id, PlayPhase.start));
    await tester.pump(const Duration(milliseconds: 120));

    final stopsBefore = audio.calls.where((c) => c == 'callStop').length;
    audio.emit(const CallHangUp());
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    // The ordinary hang-up, once: the call ends, the page leaves, nothing is kept.
    expect(audio.calls.where((c) => c == 'callStop').length, stopsBefore + 1);
    expect(find.byType(VoiceCallPage), findsNothing);
    expect(container.read(voiceCallSessionsProvider).of(conversation), isNull);

    // A late event after the call is gone changes nothing.
    audio.emit(const CallHangUp());
    await tester.pump(const Duration(milliseconds: 200));
    expect(audio.calls.where((c) => c == 'callStop').length, stopsBefore + 1);
  });

  group('正在取消', () {
    testWidgets('取消 asked for: the status says 正在取消 until the task\'s own end is in', (tester) async {
      final runner = _TaskRunner();
      final conversation = _TaskConversation(runner);
      final (audio, _) = await pumpCall(tester, said: '别做了', withConversation: conversation);
      expect(tester.widget<CallStatus>(find.byType(CallStatus)).text, '在听');

      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(Uint8List(32044), const Duration(seconds: 2)));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }

      // 别做了 is the task's word: the answer is 正在取消, and the line under the
      // light says so while the phone's own end is not in.
      expect(runner.cancelling, isTrue);
      expect(conversation.sent, isEmpty, reason: 'the task\'s word never goes to the chat');
      final status = tester.widget<CallStatus>(find.byType(CallStatus));
      expect(status.text, '正在取消');
      expect(status.dots, isTrue, reason: 'it waits on the phone, so it breathes');

      // The task's end is in: the line stops claiming 正在取消.
      runner.cancelling = false;
      runner.say('任务已取消，手机上没有留着在跑的操作。');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(const ValueKey('call-hang-up')));
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('an ended call keeps its own line, 正在取消 never hides it', (tester) async {
      final runner = _TaskRunner();
      final conversation = _TaskConversation(runner);
      final (audio, _) = await pumpCall(tester, said: '别做了', withConversation: conversation);

      audio.emit(const SpeechStart(over: false));
      audio.emit(Utterance(Uint8List(32044), const Duration(seconds: 2)));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(tester.widget<CallStatus>(find.byType(CallStatus)).text, '正在取消');

      // Hung up while the 取消 still waits: the end is what the line says.
      expect(runner.cancelling, isTrue);
      await tester.tap(find.byKey(const ValueKey('call-hang-up')));
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.widget<CallStatus>(find.byType(CallStatus)).text, '通话已结束');
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('四期 · 通话里的任务状态', () {
    testWidgets('没有任务：页面不多一行', (tester) async {
      final runner = _StateRunner();
      final (audio, _) = await pumpCall(tester, withConversation: _TaskConversation(runner));
      expect(find.byKey(const ValueKey('call-task-state')), findsNothing);
      expect(runner.observeCalls, 0, reason: '显示不等于打开三期观察');
      await tester.tap(find.byKey(const ValueKey('call-hang-up')));
      await tester.pump(const Duration(seconds: 1));
      expect(audio.calls, contains('callStop'));
    });

    testWidgets('运行中、取消中、真实终态：状态行跟着真实状态走，且不打开观察', (tester) async {
      final runner = _StateRunner();
      final (audio, _) = await pumpCall(tester, withConversation: _TaskConversation(runner));
      // 运行中。
      runner.where(const CallTaskState(stage: BrowserTaskStage.running));
      await tester.pump();
      expect(find.byKey(const ValueKey('call-task-state')), findsOneWidget);
      expect(find.text('进行中'), findsOneWidget);
      // 取消中：不是终态。
      runner.where(const CallTaskState(stage: BrowserTaskStage.cancelling));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('正在取消'), findsWidgets);
      // 断线未确认：既不显示完成，也不显示取消。
      runner.where(const CallTaskState(stage: BrowserTaskStage.running, unconfirmed: true));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('待确认'), findsOneWidget);
      expect(find.text('已完成'), findsNothing);
      expect(find.text('已取消'), findsNothing);
      // 真实终态。
      runner.where(const CallTaskState(stage: BrowserTaskStage.done));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('已完成'), findsOneWidget);
      expect(runner.observeCalls, 0, reason: '显示状态没有打开三期观察');
      await tester.tap(find.byKey(const ValueKey('call-hang-up')));
      await tester.pump(const Duration(seconds: 1));
      expect(audio.calls, contains('callStop'));
    });

    testWidgets('重挂载：新页面读同一任务的最新状态，之后仍刷新，离开与通话结束都不留陈旧状态', (tester) async {
      // The route stays; the page inside it is unmounted and mounted again —
      // what a rebuild of the route does on Android (voice_call_page.dart keeps
      // the call in the app scope for exactly this).
      final shown = ValueNotifier<bool>(true);
      addTearDown(shown.dispose);
      final runner = _StateRunner();
      final conversation = _TaskConversation(runner);
      final audio = FakeAudio();
      await tester.pumpWidget(
        testApp(
          Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (context) => Scaffold(
                body: ValueListenableBuilder<bool>(
                  valueListenable: shown,
                  builder: (context, on, _) => on
                      ? VoiceCallPage(title: '周末去哪儿玩', conversation: conversation)
                      : const SizedBox.shrink(),
                ),
              ),
            ),
          ),
          overrides: [
            speechAudioProvider.overrideWithValue(audio),
            callRecognizerProvider.overrideWithValue(() async => FakeCloud()),
            voiceBridgeProvider.overrideWithValue(FakeVoiceBridge()),
            deepSeekSpeechProvider.overrideWithValue(() async => FakeDeepSeek()),
          ],
        ),
      );

      // 页面已挂载：让这一通真的开起来（保存的声音要一点真实异步工作）。
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 60));
        if (i % 5 == 0) await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      }
      final startsBefore = audio.calls.where((c) => c.startsWith('callStart:bargeIn=')).length;
      expect(startsBefore, 1, reason: '先开起这一通');

      // 第一个页面在的时候，任务已经在跑。
      runner.where(const CallTaskState(stage: BrowserTaskStage.running));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('call-task-state')), findsOneWidget);
      expect(find.text('进行中'), findsOneWidget);
      final container = ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage)));
      final session = container.read(voiceCallSessionsProvider).of(conversation)!;

      // 页面走开（路由还在，通话不结束），回来时挂载的是新页面。
      shown.value = false;
      await tester.pump();
      expect(find.byType(VoiceCallPage), findsNothing);
      shown.value = true;
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }

      // 一挂上就是当前的运行中，不用等下一次变化；仍是同一通通话、同一个任务。
      expect(find.byType(VoiceCallPage), findsOneWidget);
      expect(find.text('进行中'), findsOneWidget, reason: '新页面读的是同一份状态');
      expect(identical(container.read(voiceCallSessionsProvider).of(conversation), session), isTrue, reason: '同一通通话');
      expect(runner.observeCalls, 0, reason: '显示没有打开三期观察');
      expect(audio.calls.where((c) => c.startsWith('callStart:bargeIn=')).length, startsBefore, reason: '没有重开这一通');

      // 之后的改变，新页面照样刷新。
      runner.where(const CallTaskState(stage: BrowserTaskStage.cancelling));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('正在取消'), findsOneWidget);
      runner.where(const CallTaskState(stage: BrowserTaskStage.done));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('已完成'), findsOneWidget);

      // 底层通话结束：状态行随通话一起消失，页面不留下刚才那个任务的状态。
      await tester.tap(find.byKey(const ValueKey('call-hang-up')));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(find.byKey(const ValueKey('call-task-state')), findsNothing);
      expect(find.text('已完成'), findsNothing, reason: '结束的通话不带旧任务的状态');
      expect(find.text('通话已结束'), findsOneWidget);
      expect(audio.calls, contains('callStop'));
      // 页面也不在了：没有任何地方还显示着刚才那个任务的旧状态。
      shown.value = false;
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(VoiceCallPage), findsNothing);
      expect(find.byKey(const ValueKey('call-task-state')), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('通话结束：状态行随通话一起消失', (tester) async {
      final runner = _StateRunner();
      final (audio, _) = await pumpCall(tester, withConversation: _TaskConversation(runner));
      runner.where(const CallTaskState(stage: BrowserTaskStage.running));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('call-task-state')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('call-hang-up')));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey('call-task-state')), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      expect(audio.calls, contains('callStop'));
    });
  });

  for (final still in [false, true]) {
    testWidgets(still ? 'less motion: the keys are there at once' : 'the keys rise in with the page', (tester) async {
      final hangUp = find.byKey(const ValueKey('call-hang-up'));
      double? first;
      await pumpCall(
        tester,
        still: still,
        opened: () => first = tester
            .widgetList<Opacity>(find.ancestor(of: hangUp, matching: find.byType(Opacity)))
            .fold<double>(1.0, (low, o) => o.opacity < low ? o.opacity : low),
      );
      expect(first, still ? 1.0 : lessThan(0.5));
      await tester.tap(hangUp);
      await tester.pump(const Duration(seconds: 1));
    });
  }

  test('less motion: the colours hold still; only a voice changes the size', () {
    final scene = CallScene();
    addTearDown(scene.dispose);
    for (var t = 0.0; t < 2; t += 0.05) {
      scene.tick(t, phase: CallPhase.listening, mic: 0, voice: 0, isMuted: false, still: true);
    }
    expect(scene.flow, 0);
    expect(scene.scale, 1);
    for (var t = 2.0; t < 3; t += 0.05) {
      scene.tick(t, phase: CallPhase.hearing, mic: 0.8, voice: 0, isMuted: false, still: true);
    }
    expect(scene.flow, 0);
    expect(scene.scale, greaterThan(1.05));

    final moving = CallScene();
    addTearDown(moving.dispose);
    for (var t = 0.0; t < 2; t += 0.05) {
      moving.tick(t, phase: CallPhase.listening, mic: 0, voice: 0, isMuted: false);
    }
    expect(moving.flow, greaterThan(0.4));
  });

  test('two changes made before the saved settings are read: both kept, and what was saved too', () async {
    SharedPreferences.setMockInitialValues({'speech_call_v1': '{"bargeIn":false}'});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final calls = container.read(callSettingsProvider.notifier);
    await Future.wait([
      calls.edit((saved) => saved.copyWith(pause: CallPause.patient)),
      calls.edit((saved) => saved.copyWith(speaker: false)),
    ]);
    final now = container.read(callSettingsProvider);
    expect((now.pause, now.speaker, now.bargeIn), (CallPause.patient, false, false));
    // And saved so: the last write carries both.
    final saved = jsonDecode((await SharedPreferences.getInstance()).getString('speech_call_v1')!) as Map;
    expect((saved['pause'], saved['speaker'], saved['bargeIn']), ('patient', false, false));
  });

  // 三期 P3-T4: 通话设置 里的开关。只在 Android 出现，标注写清「下一通通话生效」，
  // 点了就保存；当前这通继续按开始时的配置走。
  testWidgets('Android: 实时语音（三期） sits in 通话设置 and is saved for the next call', (tester) async {
    final (audio, conversation) = await pumpCall(
      tester,
      extra: [operatingSystemProvider.overrideWithValue('android')],
    );
    await tester.tap(find.byKey(const ValueKey('call-backdrop')));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('实时语音（三期）'), findsOneWidget);
    expect(find.text('下一通通话生效'), findsOneWidget);
    final container = ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage)));
    expect(container.read(callSettingsProvider).phase3Realtime, isFalse, reason: '默认关');
    expect(container.read(callSettingsProvider).idleFarFieldGuard, isTrue, reason: '待机远场防误触默认开');

    await tester.ensureVisible(find.byKey(const ValueKey('call-idle-far-field-guard')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('待机远场防误触'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('call-idle-far-field-guard')));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(container.read(callSettingsProvider).idleFarFieldGuard, isFalse);
    expect(container.read(callSettingsProvider).voiceprintGuard, isTrue, reason: '机主声纹防旁人默认开');
    expect(find.byKey(const ValueKey('call-voiceprint')), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('call-phase3')));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('call-phase3')));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(container.read(callSettingsProvider).phase3Realtime, isTrue);
    // 存进现有偏好存储，与其它设置并列。
    final stored = jsonDecode((await SharedPreferences.getInstance()).getString('speech_call_v1')!) as Map;
    expect(stored['phase3Realtime'], isTrue);

    // 这一通已经开始：它的判定配置还是开始时的（关），开关只作用于下一通。
    final session = container.read(voiceCallSessionsProvider).of(conversation)!;
    expect(session.call.tuning.enabled, isFalse);
    expect(audio.calls.where((c) => c.startsWith('callStart:bargeIn=')).length, 1, reason: '没有重开这一次通话');

    await tester.tapAt(const Offset(20, 20));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('Android: a call started with the switch on judges by 三期 from its first breath', (tester) async {
    SharedPreferences.setMockInitialValues({'speech_call_v1': '{"phase3Realtime":true}'});
    final (_, conversation) = await pumpCall(tester, extra: [operatingSystemProvider.overrideWithValue('android')]);
    final container = ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage)));
    final session = container.read(voiceCallSessionsProvider).of(conversation)!;
    expect(session.call.tuning.enabled, isTrue);
    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('Android: an unreadable saved switch leaves it off and the call still starts as phase 2', (tester) async {
    SharedPreferences.setMockInitialValues({'speech_call_v1': '{"phase3Realtime":'});
    final (audio, conversation) = await pumpCall(tester, extra: [operatingSystemProvider.overrideWithValue('android')]);
    expect(audio.calls, contains('callStart:bargeIn=true'), reason: '读不出来也照常开这一通');
    final container = ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage)));
    expect(container.read(callSettingsProvider).phase3Realtime, isFalse);
    expect(container.read(voiceCallSessionsProvider).of(conversation)!.call.tuning.enabled, isFalse);
    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('hung up while the call settings are still loading: the released call never starts', (tester) async {
    final gate = Completer<void>();
    final (audio, _) = await pumpCall(
      tester,
      extra: [
        operatingSystemProvider.overrideWithValue('android'),
        callSettingsProvider.overrideWith(() => _SlowCallSettings(gate.future)),
      ],
    );
    expect(audio.calls, isNot(contains('callStart:bargeIn=true')), reason: '配置还没读到：麦克风没开');

    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.byType(VoiceCallPage), findsNothing);

    // The saved settings finally arrive: nothing of the call that was hung up starts.
    gate.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(audio.calls, isNot(contains('callStart:bargeIn=true')), reason: '已释放的会话不启动');
    expect(tester.takeException(), isNull);
  });

  testWidgets('elsewhere the switch is not offered and a call stays phase 2', (tester) async {
    SharedPreferences.setMockInitialValues({'speech_call_v1': '{"phase3Realtime":true}'});
    final (_, conversation) = await pumpCall(tester, extra: [operatingSystemProvider.overrideWithValue('ohos')]);
    await tester.tap(find.byKey(const ValueKey('call-backdrop')));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(const ValueKey('call-phase3')), findsNothing);
    expect(find.text('实时语音（三期）'), findsNothing);
    final container = ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage)));
    final session = container.read(voiceCallSessionsProvider).of(conversation)!;
    expect(session.call.tuning.enabled, isFalse, reason: '只有 Android 开启三期');
    await tester.tapAt(const Offset(20, 20));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.byKey(const ValueKey('call-hang-up')));
    await tester.pump(const Duration(seconds: 1));
  });

  test('a backdrop choice is kept', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(callSettingsProvider);
    await Future<void>.delayed(Duration.zero);
    await container
        .read(callSettingsProvider.notifier)
        .update(const CallSettings(backdrop: CallBackdrop.image, image: '/x/backdrop-1.jpg'));
    final again = ProviderContainer();
    addTearDown(again.dispose);
    again.read(callSettingsProvider);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(again.read(callSettingsProvider).backdrop, CallBackdrop.image);
    expect(again.read(callSettingsProvider).image, '/x/backdrop-1.jpg');
  });

  testWidgets('minimize keeps call alive in VoiceCallMiniBar, tap restores, hang up ends once', (tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final audio = FakeAudio();
    final conversation = FakeConversation();
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      testApp(
        Navigator(
          key: navigator,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (context) => Scaffold(
              body: Stack(
                children: [
                  const VoiceCallMiniHost(),
                  Center(
                    child: TextButton(
                      onPressed: () => Navigator.of(context).push(
                        voiceCallRoute(context, title: '周末去哪儿玩', conversation: conversation),
                      ),
                      child: const Text('open'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        overrides: [
          speechAudioProvider.overrideWithValue(audio),
          callRecognizerProvider.overrideWithValue(() async => FakeCloud('测试')),
          voiceBridgeProvider.overrideWithValue(FakeVoiceBridge()),
          deepSeekSpeechProvider.overrideWithValue(() async => FakeDeepSeek()),
        ],
      ),
    );
    await openCallPage(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(VoiceCallPage)));
    final session = container.read(voiceCallSessionsProvider).of(conversation)!;
    final call = session.call;

    await tester.tap(find.byKey(const ValueKey('call-minimize')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.byType(VoiceCallPage), findsNothing);
    expect(audio.calls, isNot(contains('callStop')));
    expect(find.byKey(const ValueKey('mini-call-pill')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('mini-call-pill')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.byType(VoiceCallPage), findsOneWidget);
    expect(identical(container.read(voiceCallSessionsProvider).of(conversation)!.call, call), isTrue);

    await tester.tap(find.byKey(const ValueKey('call-minimize')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.byKey(const ValueKey('mini-call-pill')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('mini-call-hang-up')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(audio.calls.where((c) => c == 'callStop').length, 1);
    expect(find.byKey(const ValueKey('mini-call-pill')), findsNothing);
    expect(container.read(voiceCallSessionsProvider).of(conversation), isNull);
  });
}

/// The phone task the call follows, played by the test: 别做了 is its word, and
/// it is cancelled until the test says the task's own end is in.
class _TaskRunner implements CallTaskRunner {
  final _words = StreamController<String>.broadcast(sync: true);

  @override
  bool cancelling = false;

  @override
  bool handles(String text) => true;

  @override
  Future<String?> take(String text) async {
    cancelling = true;
    return '正在取消。';
  }

  @override
  Stream<String> get announcements => _words.stream;

  @override
  String? get status => cancelling ? '正在取消，等手机确认任务停下来。' : null;

  void say(String text) => _words.add(text);

  @override
  void dispose() => unawaited(_words.close());
}

/// A conversation that also has that task: what the person says is only sent
/// to the chat when it is not the task's word.
class _TaskConversation implements CallConversation, CallTaskSource {
  _TaskConversation(this.runner);

  final _TaskRunner runner;
  final sent = <String>[];

  @override
  CallTaskRunner? get tasks => runner;

  @override
  Future<bool> send(String text) async {
    sent.add(text);
    return true;
  }

  @override
  Stream<CallReply> get replies => const Stream<CallReply>.empty();

  @override
  Future<void> interrupt() async {}

  @override
  bool get waiting => false;

  @override
  void dispose() {}
}

/// 四期: the phone task the call follows, also handing over where it is as a
/// read-only value (the page shows it; it is not something said).
class _StateRunner extends _TaskRunner implements CallTaskProgress, CallTaskStateSource {
  final _states = ValueNotifier<CallTaskState?>(null);
  int observeCalls = 0;

  @override
  void observeProgress(bool on) => observeCalls++;

  @override
  Stream<String> get progress => const Stream<String>.empty();

  @override
  Stream<String> get link => const Stream<String>.empty();

  void where(CallTaskState? next) => _states.value = next;

  @override
  CallTaskState? get taskState => _states.value;

  @override
  ValueListenable<CallTaskState?> get taskStates => _states;

  @override
  void dispose() {
    _states.dispose();
    super.dispose();
  }
}

/// The call's saved settings, read only once [_gate] opens: a first call after
/// launch still loading them.
class _SlowCallSettings extends CallSettingsController {
  _SlowCallSettings(this._gate);

  final Future<void> _gate;

  @override
  Future<CallSettings> ready() async {
    await _gate;
    return super.ready();
  }
}

/// Her voice's settings, read only once [_gate] opens.
class _SlowVoice extends SpeechVoiceSettingsController {
  _SlowVoice(this._gate);

  final Future<void> _gate;

  @override
  Future<CompanionVoiceSettings> ready() async {
    await _gate;
    return super.ready();
  }
}
