// 三期 P3-T4: the switch and its fallback, read through the real production
// pieces — CallSettings' own preference store, and a call's own controller.
//
// The switch is a bool among the call's saved settings: absent or unreadable
// reads off (phase 2's call), written by a call's 通话设置, and read once as a
// call starts, so a flip during a call belongs to the next one.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/speech/call/voice_call.dart';
import 'package:dsh_app/speech/call/voice_tuning.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_settings.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'speech_fakes.dart';

/// The saved settings arrive only once [gate] opens: a first call after launch,
/// still reading them.
class _SlowCallSettings extends CallSettingsController {
  _SlowCallSettings(this.gate);

  final Future<void> gate;

  @override
  Future<CallSettings> ready() async {
    await gate;
    return super.ready();
  }
}

/// A call whose saved choices are the phase-2 ones.
VoiceCallController _call({VoiceTuning? tuning}) {
  final audio = FakeAudio();
  final call = VoiceCallController(
    audio: audio,
    conversation: FakeConversation(),
    recognizer: () async => FakeCloud(),
    voice: FakeOut.new,
    choices: () async => (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.quick),
    tuning: tuning ?? const VoiceTuning(),
  );
  addTearDown(call.dispose);
  return call;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('the switch is off until something says otherwise, and copyWith keeps it off', () {
    expect(const CallSettings().phase3Realtime, isFalse);
    expect(const CallSettings().copyWith(pause: CallPause.patient).phase3Realtime, isFalse);
    expect(const CallSettings().copyWith(phase3Realtime: true).phase3Realtime, isTrue);
    // Phase 2's judgement is a tuning that is off.
    expect(const VoiceTuning().enabled, isFalse);
  });

  test('nothing saved: the switch reads off and the rest are the defaults', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final saved = await container.read(callSettingsProvider.notifier).ready();
    expect(saved.phase3Realtime, isFalse);
    expect((saved.bargeIn, saved.speaker, saved.pause), (true, true, CallPause.normal));
  });

  test('a saved phase-2 document without the switch reads off and keeps its other settings', () async {
    SharedPreferences.setMockInitialValues({
      'speech_call_v1': '{"bargeIn":false,"speaker":false,"pause":"patient","visual":"ring","cue":false}',
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final saved = await container.read(callSettingsProvider.notifier).ready();
    expect(saved.phase3Realtime, isFalse);
    expect((saved.bargeIn, saved.speaker, saved.pause, saved.visual, saved.cue), (
      false,
      false,
      CallPause.patient,
      CallVisual.ring,
      false,
    ));
  });

  test('turning it on is saved beside everything else and comes back on a new read', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(callSettingsProvider.notifier).ready();
    await container
        .read(callSettingsProvider.notifier)
        .edit((s) => s.copyWith(phase3Realtime: true, pause: CallPause.quick));

    final stored = jsonDecode((await SharedPreferences.getInstance()).getString('speech_call_v1')!) as Map;
    expect(stored['phase3Realtime'], isTrue);
    expect((stored['pause'], stored['bargeIn'], stored['speaker']), ('quick', true, true));

    // As a later launch reads it.
    final again = ProviderContainer();
    addTearDown(again.dispose);
    final saved = await again.read(callSettingsProvider.notifier).ready();
    expect(saved.phase3Realtime, isTrue);
    expect(saved.pause, CallPause.quick);
  });

  test('turning it off again is saved too', () async {
    SharedPreferences.setMockInitialValues({'speech_call_v1': '{"phase3Realtime":true}'});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect((await container.read(callSettingsProvider.notifier).ready()).phase3Realtime, isTrue);
    await container.read(callSettingsProvider.notifier).edit((s) => s.copyWith(phase3Realtime: false));
    final stored = jsonDecode((await SharedPreferences.getInstance()).getString('speech_call_v1')!) as Map;
    expect(stored['phase3Realtime'], isFalse);
    final again = ProviderContainer();
    addTearDown(again.dispose);
    expect((await again.read(callSettingsProvider.notifier).ready()).phase3Realtime, isFalse);
  });

  test('an unreadable saved document leaves the switch off instead of failing', () async {
    SharedPreferences.setMockInitialValues({'speech_call_v1': 'not json at all'});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final saved = await container.read(callSettingsProvider.notifier).ready();
    expect(saved.phase3Realtime, isFalse);
    expect(saved.pause, CallPause.normal);
  });

  test('a call given no tuning judges as phase 2 does; one given a tuning keeps it', () {
    final plain = _call();
    expect(plain.tuning.enabled, isFalse);
    expect(plain.tuning.active.confirmAfter, const Duration(milliseconds: 1600));

    final three = _call(tuning: const VoiceTuning(enabled: true));
    expect(three.tuning.enabled, isTrue);
    expect(three.tuning.active, same(three.tuning));
  });

  test('the saved switch is what a call is set up from: read after it loads, not from the defaults', () async {
    SharedPreferences.setMockInitialValues({'speech_call_v1': '{"phase3Realtime":true}'});
    final gate = Completer<void>();
    final container = ProviderContainer(
      overrides: [callSettingsProvider.overrideWith(() => _SlowCallSettings(gate.future))],
    );
    addTearDown(container.dispose);
    // Before the saved settings are in, the switch still reads off: the defaults.
    expect(container.read(callSettingsProvider).phase3Realtime, isFalse);
    gate.complete();
    final saved = await container.read(callSettingsProvider.notifier).ready();
    expect(saved.phase3Realtime, isTrue);
    // The tuning a call would be handed as it starts, from that saved value.
    expect(VoiceTuning(enabled: saved.phase3Realtime).enabled, isTrue);
  });
}
