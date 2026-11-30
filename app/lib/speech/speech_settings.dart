// 设置 › 语音: whose voice reads replies aloud (the same choices as her voice
// in 伙伴小屋, DeepSeek's first), the cloud recognizer for 语音输入 when it
// isn't DeepSeek's, and how a 语音通话 behaves.

import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../companion/companion_voice_source.dart';
import '../secrets/secure_storage.dart';
import '../state/android_features.dart';
import '../voice/speaker_voiceprint.dart' show VoiceprintSensitivity;
import 'speech_audio.dart';

const speechVoiceKeys = VoiceSettingsKeys(
  on: 'speech_voice_enabled',
  plain: 'speech_voice_v1',
  openaiKey: 'speech_voice_openai_key',
  headers: 'speech_voice_custom_headers',
  presetKeys: 'speech_voice_preset_keys',
);

/// The 朗读 voice: DeepSeek's until the person picks another. Its `on` is
/// unused (reading aloud is a button, not a switch).
class SpeechVoiceSettingsController extends VoiceOutputSettingsController {
  @override
  VoiceSettingsKeys get keys => speechVoiceKeys;

  @override
  CompanionVoiceSettings get defaults => const CompanionVoiceSettings(source: CompanionVoiceSource.deepseek);
}

final speechVoiceSettingsProvider = NotifierProvider<SpeechVoiceSettingsController, CompanionVoiceSettings?>(
  SpeechVoiceSettingsController.new,
);

/// Her voice as it is used: her own settings, or 朗读's when she follows them
/// (still only when she is switched on, and never cloned). On HarmonyOS the
/// room's speaker plays only the phone's own voice: an external one would be
/// fetched (and paid for) and then have no player.
final companionEffectiveVoiceProvider = Provider<CompanionVoiceSettings?>((ref) {
  final own = ref.watch(companionVoiceSettingsProvider);
  if (own != null && ref.watch(operatingSystemProvider) == 'ohos') {
    return own.copyWith(source: CompanionVoiceSource.system, follow: false, cloneOn: false);
  }
  if (own == null || !own.follow) return own;
  final shared = ref.watch(speechVoiceSettingsProvider);
  if (shared == null) return null;
  return shared.copyWith(on: own.on, follow: true, cloneOn: false);
});

// ── Cloud recognizer ───────────────────────────────────────────────────────

/// An OpenAI-compatible `/audio/transcriptions` service (OpenAI's Whisper,
/// SiliconFlow's SenseVoice, Groq, most self-hosted Whisper servers).
class CloudAsrSettings {
  const CloudAsrSettings({this.base = '', this.key = '', this.model = '', this.language = '', this.prompt = ''});

  final String base;
  final String key;
  final String model;
  final String language;
  final String prompt;

  bool get configured => base.trim().isNotEmpty && model.trim().isNotEmpty;

  CloudAsrSettings copyWith({String? base, String? key, String? model, String? language, String? prompt}) =>
      CloudAsrSettings(
        base: base ?? this.base,
        key: key ?? this.key,
        model: model ?? this.model,
        language: language ?? this.language,
        prompt: prompt ?? this.prompt,
      );
}

class CloudAsrController extends Notifier<CloudAsrSettings> {
  static const _plainKey = 'speech_asr_cloud_v1';
  static const _secretKey = 'speech_asr_cloud_key';
  static const _secure = AppSecureStorage();
  late Future<void> _loaded;

  @override
  CloudAsrSettings build() {
    _loaded = _load();
    return const CloudAsrSettings();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_plainKey);
      final json = raw == null ? null : jsonDecode(raw);
      var next = CloudAsrSettings(
        base: json is Map && json['base'] is String ? json['base'] as String : '',
        model: json is Map && json['model'] is String ? json['model'] as String : '',
        language: json is Map && json['language'] is String ? json['language'] as String : '',
        prompt: json is Map && json['prompt'] is String ? json['prompt'] as String : '',
      );
      try {
        next = next.copyWith(key: await _secure.read(key: _secretKey) ?? '');
      } on Object {
        // No keystore here: no key, nothing else lost.
      }
      if (ref.mounted) state = next;
    } on Object {
      // Unreadable: empty for this run.
    }
  }

  Future<CloudAsrSettings> ready() async {
    await _loaded;
    return state;
  }

  Future<void> update(CloudAsrSettings next) async {
    await _loaded;
    if (!ref.mounted) return;
    final before = state;
    state = next;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _plainKey,
      jsonEncode({
        'base': next.base.trim(),
        'model': next.model.trim(),
        if (next.language.trim().isNotEmpty) 'language': next.language.trim(),
        if (next.prompt.trim().isNotEmpty) 'prompt': next.prompt.trim(),
      }),
    );
    if (before.key != next.key) {
      try {
        await _secure.write(key: _secretKey, value: next.key.trim());
      } on Object {
        // Kept for this run only.
      }
    }
  }
}

final cloudAsrProvider = NotifierProvider<CloudAsrController, CloudAsrSettings>(CloudAsrController.new);

// ── Calls ──────────────────────────────────────────────────────────────────

/// What a call shows behind its light: deep water, the person's own picture,
/// or her (伙伴小屋's character, speaking with the call's voice).
enum CallBackdrop { sea, image, companion }

/// The light in the middle of a call: the glass orb (the default), or
/// Libraries.dev's voice ring (a glassy ribbon in the theme's colours) or its single grey line.
enum CallVisual { ring, mono, glass }

class CallSettings {
  const CallSettings({
    this.bargeIn = true,
    this.spoken = true,
    this.speaker = true,
    this.backdrop = CallBackdrop.sea,
    this.image = '',
    this.cue = true,
    this.visual = CallVisual.glass,
    this.pause = CallPause.normal,
    this.phase3Realtime = false,
    this.voiceprintGuard = true,
    this.voiceprintSensitivity = VoiceprintSensitivity.balanced,
    this.acousticCapture = false,
    this.wakeWords = defaultWakeWords,
    this.wakeReplyText = defaultWakeReply,
    this.autoStandbySeconds = 30,
  });

  /// 默认唤醒词（Batch 3 §7.1）：中文与日文各一个。
  static const defaultWakeWords = <String>['搭档', 'ライバル'];

  /// 被唤醒时的回应。
  static const defaultWakeReply = '在呢';

  /// 自动待机的候选时长（秒）；0 表示关闭自动待机。
  static const autoStandbyChoices = <int>[0, 15, 30, 60];

  /// 唤醒词最多几个。
  static const maxWakeWords = 8;

  /// Speaking over her stops her (else what is said while she talks is ignored).
  final bool bargeIn;

  /// Each message of a call asks for a short, spoken answer without formatting.
  final bool spoken;

  /// Starts on the loudspeaker (a headset always wins).
  final bool speaker;
  final CallBackdrop backdrop;

  /// The picture for [CallBackdrop.image]: a copy this app keeps ('' for none).
  final String image;

  /// A soft chime when an answer is slow to start.
  final bool cue;

  /// The light in the middle.
  final CallVisual visual;

  /// How long a pause ends what the person says.
  final CallPause pause;

  /// 三期: the call judges by 三期's tuning (its cut-in deadline and its own
  /// words) instead of phase 2's. The switch lives in a call's 通话设置 and is
  /// only offered where 三期 runs (Android). Off is phase 2's call, exactly.
  /// Read as a call starts: a change reaches the next call, not the one under
  /// way.
  final bool phase3Realtime;

  /// On-device owner voiceprint verification to filter bystander speech.
  final bool voiceprintGuard;

  /// 声纹灵敏度（Batch 2 §6.2）：宽松 / 适中 / 严格。默认适中。
  /// 只影响本地比对的阈值，不改已录样本；换档对下一句立即生效。
  final VoiceprintSensitivity voiceprintSensitivity;

  /// Opt-in debug hook: save captured WAV utterances and JSONL metadata locally.
  final bool acousticCapture;

  /// 唤醒词（Batch 3 §7.1）：待机时只有念它们才会唤醒，中英日都行。
  /// 已去重、已去空、最多 [maxWakeWords] 个。
  final List<String> wakeWords;

  /// 被唤醒时说的一句（默认「在呢」）。
  final String wakeReplyText;

  /// 安静多久自动进待机；0 表示不自动待机。
  final int autoStandbySeconds;

  CallSettings copyWith({
    bool? bargeIn,
    bool? spoken,
    bool? speaker,
    CallBackdrop? backdrop,
    String? image,
    bool? cue,
    CallVisual? visual,
    CallPause? pause,
    bool? phase3Realtime,
    bool? voiceprintGuard,
    VoiceprintSensitivity? voiceprintSensitivity,
    bool? acousticCapture,
    List<String>? wakeWords,
    String? wakeReplyText,
    int? autoStandbySeconds,
  }) => CallSettings(
    bargeIn: bargeIn ?? this.bargeIn,
    spoken: spoken ?? this.spoken,
    speaker: speaker ?? this.speaker,
    backdrop: backdrop ?? this.backdrop,
    image: image ?? this.image,
    cue: cue ?? this.cue,
    visual: visual ?? this.visual,
    pause: pause ?? this.pause,
    phase3Realtime: phase3Realtime ?? this.phase3Realtime,
    voiceprintGuard: voiceprintGuard ?? this.voiceprintGuard,
    voiceprintSensitivity: voiceprintSensitivity ?? this.voiceprintSensitivity,
    acousticCapture: acousticCapture ?? this.acousticCapture,
    wakeWords: wakeWords ?? this.wakeWords,
    wakeReplyText: wakeReplyText ?? this.wakeReplyText,
    autoStandbySeconds: autoStandbySeconds ?? this.autoStandbySeconds,
  );
}

class CallSettingsController extends Notifier<CallSettings> {
  static const _key = 'speech_call_v1';
  late Future<void> _loaded;

  @override
  CallSettings build() {
    _loaded = _load();
    return const CallSettings();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      final json = raw == null ? null : jsonDecode(raw);
      if (json is! Map || !ref.mounted) return;
      state = CallSettings(
        bargeIn: json['bargeIn'] != false,
        spoken: json['spoken'] != false,
        speaker: json['speaker'] != false,
        backdrop: CallBackdrop.values.asNameMap()[json['backdrop']] ?? CallBackdrop.sea,
        image: json['image'] is String ? json['image'] as String : '',
        cue: json['cue'] != false,
        visual: CallVisual.values.asNameMap()[json['visual']] ?? CallVisual.glass,
        pause: CallPause.values.asNameMap()[json['pause']] ?? CallPause.normal,
        // Only true when the saved settings say so: absent or unreadable is off,
        // which is phase 2's call.
        phase3Realtime: json['phase3Realtime'] == true,
        // An old file's idleFarFieldGuard is read and ignored: the switch is gone.
        voiceprintGuard: json['voiceprintGuard'] != false,
        voiceprintSensitivity:
            VoiceprintSensitivity.values.asNameMap()[json['voiceprintSensitivity']] ??
            VoiceprintSensitivity.balanced,
        acousticCapture: json['acousticCapture'] == true,
        wakeWords: _readWakeWords(json['wakeWords']),
        wakeReplyText: switch (json['wakeReplyText']) {
          final String text when text.trim().isNotEmpty => text.trim(),
          _ => CallSettings.defaultWakeReply,
        },
        autoStandbySeconds: switch (json['autoStandbySeconds']) {
          final int seconds when CallSettings.autoStandbyChoices.contains(seconds) => seconds,
          _ => 30,
        },
      );
    } on Object {
      // Defaults for this run: 三期 off among them.
    }
  }

  /// The settings once the saved ones have been read.
  Future<CallSettings> ready() async {
    await _loaded;
    return state;
  }

  /// [change] applied to the saved settings once they are in (not to the
  /// defaults shown before then).
  Future<void> edit(CallSettings Function(CallSettings saved) change) async {
    await _loaded;
    // Applied and taken in at once: another edit waiting too sees this one.
    if (ref.mounted) await _keep(change(state));
  }

  Future<void> update(CallSettings next) async {
    // After the saved settings are in: they never overwrite a change made meanwhile.
    await _loaded;
    if (ref.mounted) await _keep(next);
  }

  Future<void> _keep(CallSettings next) async {
    state = next;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode({
        'bargeIn': next.bargeIn,
        'spoken': next.spoken,
        'speaker': next.speaker,
        'backdrop': next.backdrop.name,
        'image': next.image,
        'cue': next.cue,
        'visual': next.visual.name,
        'pause': next.pause.name,
        'phase3Realtime': next.phase3Realtime,
        'voiceprintGuard': next.voiceprintGuard,
        'voiceprintSensitivity': next.voiceprintSensitivity.name,
        'acousticCapture': next.acousticCapture,
        'wakeWords': next.wakeWords,
        'wakeReplyText': next.wakeReplyText,
        'autoStandbySeconds': next.autoStandbySeconds,
      }),
    );
  }
}

/// 清洗一组唤醒词：去空白、去重（不分大小写）、最多 [CallSettings.maxWakeWords] 个。
///
/// 为什么要在这里清：这组词会被拿去做正文前缀匹配与（Batch 4）
/// 关键词编译，一个空串或一个重复项都会变成一条永远命中或永远命中两次的规则。
List<String> normalizeWakeWords(Iterable<String> words) {
  final seen = <String>{};
  final out = <String>[];
  for (final word in words) {
    final trimmed = word.trim();
    if (trimmed.isEmpty) continue;
    final key = trimmed.toLowerCase();
    if (!seen.add(key)) continue;
    out.add(trimmed);
    if (out.length >= CallSettings.maxWakeWords) break;
  }
  return List.unmodifiable(out);
}

/// 从存盘的 JSON 读唤醒词；没有或清洗后为空时用默认的两个。
List<String> _readWakeWords(Object? raw) {
  if (raw is! List) return CallSettings.defaultWakeWords;
  final words = normalizeWakeWords([for (final item in raw) if (item is String) item]);
  return words.isEmpty ? CallSettings.defaultWakeWords : words;
}

final callSettingsProvider = NotifierProvider<CallSettingsController, CallSettings>(CallSettingsController.new);
