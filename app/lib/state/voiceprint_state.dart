import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../speech/speech_settings.dart';
import '../voice/speaker_model_store.dart';
import '../voice/speaker_voiceprint.dart';

enum VoiceprintModelPhase { loading, notInstalled, downloading, verifying, ready, error }

enum VoiceprintVerifyMode { tooShort, wake, chat }

VoiceprintVerifyMode classifyVerifyWavDuration(Uint8List wav) {
  final active = wavToActiveFloat32Samples(wav, minSamples: 5600);
  if (active == null) return VoiceprintVerifyMode.tooShort;
  return active.length >= 12800 ? VoiceprintVerifyMode.chat : VoiceprintVerifyMode.wake;
}

@immutable
class VoiceprintState {
  const VoiceprintState({
    this.modelPhase = VoiceprintModelPhase.loading,
    this.doneBytes = 0,
    this.totalBytes = speakerModelDefaultBytes,
    this.profile,
    this.error,
  });

  final VoiceprintModelPhase modelPhase;
  final int doneBytes;
  final int totalBytes;
  final OwnerVoiceprintProfile? profile;
  final String? error;

  bool get modelReady => modelPhase == VoiceprintModelPhase.ready;
  /// 已录入：唤醒词样本或日常短话样本，有一组就算。
  ///
  /// 只录了唤醒词的人也是已录入——待机唤醒就靠那一组。
  bool get enrolled =>
      profile != null && (profile!.chatSamples.isNotEmpty || profile!.wakeSamples.isNotEmpty);
  bool get activeReady => modelReady && enrolled;

  VoiceprintState copyWith({
    VoiceprintModelPhase? modelPhase,
    int? doneBytes,
    int? totalBytes,
    OwnerVoiceprintProfile? profile,
    bool clearProfile = false,
    String? error,
    bool clearError = false,
  }) => VoiceprintState(
    modelPhase: modelPhase ?? this.modelPhase,
    doneBytes: doneBytes ?? this.doneBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    profile: clearProfile ? null : (profile ?? this.profile),
    error: clearError ? null : (error ?? this.error),
  );
}

final speakerModelStoreProvider = FutureProvider<SpeakerModelStore>((ref) async {
  final support = await getApplicationSupportDirectory();
  return SpeakerModelStore(Directory('${support.path}/voice/speaker_id'));
});

final ownerVoiceprintStoreProvider = FutureProvider<OwnerVoiceprintStore>((ref) async {
  final support = await getApplicationSupportDirectory();
  return OwnerVoiceprintStore(File('${support.path}/voice/speaker_id/owner_profile.json'));
});

final speakerEmbeddingWorkerProvider = Provider<SpeakerEmbeddingWorker>((ref) {
  final worker = SpeakerEmbeddingWorker();
  ref.onDispose(worker.dispose);
  return worker;
});

class VoiceprintController extends Notifier<VoiceprintState> {
  String? _modelPath;

  @override
  VoiceprintState build() {
    unawaited(refresh());
    return const VoiceprintState();
  }

  Future<void> refresh() async {
    try {
      final store = await ref.read(speakerModelStoreProvider.future);
      final profileStore = await ref.read(ownerVoiceprintStoreProvider.future);
      final path = await store.installed();
      final done = await store.downloadedBytes();
      final profile = await profileStore.load();
      if (!ref.mounted) return;
      _modelPath = path;
      state = state.copyWith(
        modelPhase: path != null ? VoiceprintModelPhase.ready : VoiceprintModelPhase.notInstalled,
        doneBytes: done,
        totalBytes: store.expectedBytes,
        profile: profile,
        clearProfile: profile == null,
        clearError: true,
      );
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(modelPhase: VoiceprintModelPhase.error, error: e.toString());
    }
  }

  Future<void> downloadModel() async {
    final store = await ref.read(speakerModelStoreProvider.future);
    state = state.copyWith(
      modelPhase: VoiceprintModelPhase.downloading,
      doneBytes: await store.downloadedBytes(),
      totalBytes: store.expectedBytes,
      clearError: true,
    );
    try {
      final path = await store.download(
        onProgress: (p) {
          if (!ref.mounted) return;
          state = state.copyWith(
            modelPhase: p.phase == SpeakerModelDownloadPhase.verifying
                ? VoiceprintModelPhase.verifying
                : VoiceprintModelPhase.downloading,
            doneBytes: p.doneBytes,
            totalBytes: p.totalBytes,
          );
        },
      );
      if (!ref.mounted) return;
      _modelPath = path;
      state = state.copyWith(
        modelPhase: VoiceprintModelPhase.ready,
        doneBytes: store.expectedBytes,
        clearError: true,
      );
    } on SpeakerModelDownloadCancelled {
      if (!ref.mounted) return;
      state = state.copyWith(modelPhase: VoiceprintModelPhase.notInstalled, clearError: true);
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(modelPhase: VoiceprintModelPhase.error, error: e.toString());
    }
  }

  Future<void> cancelDownload() async {
    final store = await ref.read(speakerModelStoreProvider.future);
    await store.cancel();
  }

  Future<void> deleteModel() async {
    final store = await ref.read(speakerModelStoreProvider.future);
    await store.delete();
    _modelPath = null;
    if (!ref.mounted) return;
    state = state.copyWith(modelPhase: VoiceprintModelPhase.notInstalled, doneBytes: 0, clearError: true);
  }

  /// 提一个样本的声纹向量；[short] 用于嗤醒词这种两三个字的短录音
  /// （最少 350 ms）。
  Future<Float32List?> extractSampleFromWav(Uint8List wav, {bool short = false}) async {
    final path = _modelPath ?? await (await ref.read(speakerModelStoreProvider.future)).installed();
    if (path == null) return null;
    _modelPath = path;
    final samples = wavToActiveFloat32Samples(wav, minSamples: short ? 5600 : 12800);
    if (samples == null) return null;
    final worker = ref.read(speakerEmbeddingWorkerProvider);
    final raw = await worker.extract(path, samples).timeout(const Duration(seconds: 4));
    return l2Normalize(raw);
  }

  /// 保存一份声纹。
  ///
  /// [wakeSamples] 是嗤醒词录的样本（很短，分数天生偏低）；[chatSamples] 是
  /// 日常短话的样本。两组分开存、分开比，因为它们在不同场景下被比较。
  Future<void> saveEnrollment(
    List<Float32List> chatSamples, {
    List<Float32List> wakeSamples = const [],
    VoiceprintSensitivity? sensitivity,
  }) async {
    if (chatSamples.isEmpty && wakeSamples.isEmpty) return;
    final all = chatSamples.isNotEmpty ? chatSamples : wakeSamples;
    final profile = OwnerVoiceprintProfile(
      dim: all.first.length,
      chatSamples: chatSamples,
      wakeSamples: wakeSamples,
      adaptiveSamples: state.profile?.adaptiveSamples ?? const [],
      updatedAt: DateTime.now(),
      sensitivity: sensitivity ?? state.profile?.sensitivity ?? VoiceprintSensitivity.balanced,
    );
    final profileStore = await ref.read(ownerVoiceprintStoreProvider.future);
    await profileStore.save(profile);
    if (!ref.mounted) return;
    state = state.copyWith(profile: profile, clearError: true);
  }

  /// 只改灵敏度档位，不动已录样本。
  Future<void> setSensitivity(VoiceprintSensitivity sensitivity) async {
    final profile = state.profile;
    if (profile == null) return;
    final next = OwnerVoiceprintProfile(
      dim: profile.dim,
      chatSamples: profile.chatSamples,
      wakeSamples: profile.wakeSamples,
      adaptiveSamples: profile.adaptiveSamples,
      updatedAt: profile.updatedAt,
      sensitivity: sensitivity,
    );
    final profileStore = await ref.read(ownerVoiceprintStoreProvider.future);
    await profileStore.save(next);
    if (!ref.mounted) return;
    state = state.copyWith(profile: next, clearError: true);
  }

  Future<void> clearEnrollment() async {
    final profileStore = await ref.read(ownerVoiceprintStoreProvider.future);
    await profileStore.clear();
    if (!ref.mounted) return;
    state = state.copyWith(clearProfile: true, clearError: true);
  }

  /// 待机唤醒词验真（Batch 2 §6.2）：最小时长放到 350 ms（minSamples 5600），
  /// 优先比 wakeSamples，没有就降级比日常样本。
  Future<SpeakerMatchResult> verifyWakeWordWav(
    Uint8List wav, {
    Duration? speechDuration,
    VoiceprintSensitivity? sensitivity,
  }) async {
    final profile = state.profile;
    if (profile == null || (profile.chatSamples.isEmpty && profile.wakeSamples.isEmpty)) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'not_enrolled');
    }
    final path = _modelPath;
    if (path == null || !state.modelReady) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'model_missing');
    }
    if (speechDuration != null && speechDuration < const Duration(milliseconds: 250)) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'too_short');
    }
    final samples = wavToActiveFloat32Samples(wav, minSamples: 4000); // >= 0.25s active speech
    if (samples == null) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'too_short');
    }
    try {
      final worker = ref.read(speakerEmbeddingWorkerProvider);
      final embedding = await worker.extract(path, samples).timeout(const Duration(milliseconds: 1500));
      return profile.verifyWake(embedding, sensitivity: sensitivity);
    } catch (_) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'extract_failed');
    }
  }

  /// 待机唤醒的本地验真：比的是 **唤醒词样本**（wakeSamples）。
  ///
  /// 为什么不用 verifyBargeInPcm：那一个比的是日常短话样本。「搭档」只有两个字，
  /// 它的声纹向量与整句话差很远；拿日常样本去比，机主自己也过不了。
  Future<SpeakerMatchResult> verifyWakeWordPcm(
    Float32List pcm16k, {
    VoiceprintSensitivity? sensitivity,
  }) async {
    final profile = state.profile;
    if (profile == null || (profile.chatSamples.isEmpty && profile.wakeSamples.isEmpty)) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'not_enrolled');
    }
    final path = _modelPath;
    if (path == null || !state.modelReady) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'model_missing');
    }
    final active = trimActiveFloat32Samples(pcm16k, minSamples: pcm16kMinSamples);
    if (active == null) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'too_short');
    }
    try {
      final worker = ref.read(speakerEmbeddingWorkerProvider);
      final embedding = await worker.extract(path, active).timeout(const Duration(milliseconds: 1500));
      return profile.verifyWake(embedding, sensitivity: sensitivity);
    } catch (_) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'extract_failed');
    }
  }

  /// 播报中急停的 50 ms 本地验真（Batch 2 §6.2，Batch 4 直接复用）。
  ///
  /// 入参是已经抖成 16 kHz、归一化好的 Float32 PCM：不再包 WAV、不再重复包装。
  Future<SpeakerMatchResult> verifyBargeInPcm(Float32List pcm16k, {VoiceprintSensitivity? sensitivity}) async {
    final profile = state.profile;
    if (profile == null || (profile.chatSamples.isEmpty && profile.wakeSamples.isEmpty)) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'not_enrolled');
    }
    final path = _modelPath;
    if (path == null || !state.modelReady) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'model_missing');
    }
    final active = trimActiveFloat32Samples(pcm16k, minSamples: pcm16kMinSamples);
    if (active == null) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'too_short');
    }
    try {
      final worker = ref.read(speakerEmbeddingWorkerProvider);
      final embedding = await worker.extract(path, active).timeout(const Duration(milliseconds: 1500));
      return profile.verifyBargeIn(embedding, sensitivity: sensitivity);
    } catch (_) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'extract_failed');
    }
  }

  /// 唤醒后的日常对话（原 verifyWav）：≥ 800 ms 的活语音，读 CallSettings.voiceprintSensitivity。
  Future<SpeakerMatchResult> verifyChatWav(
    Uint8List wav, {
    Duration? speechDuration,
    VoiceprintSensitivity? sensitivity,
  }) async {
    final profile = state.profile;
    if (profile == null || (profile.chatSamples.isEmpty && profile.wakeSamples.isEmpty)) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'not_enrolled');
    }
    final path = _modelPath;
    if (path == null || !state.modelReady) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'model_missing');
    }
    if (speechDuration != null && speechDuration < const Duration(milliseconds: 800)) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'too_short');
    }
    final samples = wavToActiveFloat32Samples(wav, minSamples: 12800); // >= 0.8s active speech
    if (samples == null) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'too_short');
    }
    try {
      final worker = ref.read(speakerEmbeddingWorkerProvider);
      final embedding = await worker.extract(path, samples).timeout(const Duration(milliseconds: 1500));
      // 通话刚改的档位立即生效：不能等下一通才算数。
      final result = profile.verifyChat(embedding, sensitivity: sensitivity);
      if (result.kind == SpeakerMatchKind.owner && (result.score ?? 0) >= 0.60 && samples.length >= 24000) {
        unawaited(_learnAdaptiveEmbedding(embedding));
      }
      return result;
    } catch (_) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'extract_failed');
    }
  }

  Future<void> _learnAdaptiveEmbedding(Float32List embedding) async {
    final current = state.profile;
    if (current == null) return;
    final next = current.withAdaptiveSample(embedding);
    if (next == null) return;
    final profileStore = await ref.read(ownerVoiceprintStoreProvider.future);
    await profileStore.save(next);
    if (!ref.mounted) return;
    state = state.copyWith(profile: next, clearError: true);
  }

  /// 追加一条多场景日常样本（不覆盖旧样本，最多 12 条）。
  Future<int?> appendChatSample(Float32List sample, {VoiceprintSensitivity? sensitivity}) async {
    final current = state.profile;
    final next = current == null
        ? OwnerVoiceprintProfile(
            dim: sample.length,
            chatSamples: [sample],
            updatedAt: DateTime.now(),
            sensitivity: sensitivity ?? VoiceprintSensitivity.balanced,
          )
        : current.withAppendedChatSample(sample, sensitivity: sensitivity);
    final profileStore = await ref.read(ownerVoiceprintStoreProvider.future);
    await profileStore.save(next);
    if (!ref.mounted) return null;
    state = state.copyWith(profile: next, clearError: true);
    return next.chatSamples.length;
  }

  /// 按有效人声时长自动分流：0.35s~0.8s 走唤醒词校验，>=0.8s 走日常短话校验。
  Future<({SpeakerMatchResult match, VoiceprintVerifyMode mode})> verifyAutoWav(
    Uint8List wav, {
    VoiceprintSensitivity? sensitivity,
  }) async {
    final mode = classifyVerifyWavDuration(wav);
    return switch (mode) {
      VoiceprintVerifyMode.tooShort => (
        match: const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'too_short'),
        mode: mode,
      ),
      VoiceprintVerifyMode.wake => (
        match: await verifyWakeWordWav(wav, sensitivity: sensitivity),
        mode: mode,
      ),
      VoiceprintVerifyMode.chat => (
        match: await verifyChatWav(wav, sensitivity: sensitivity),
        mode: mode,
      ),
    };
  }
}

/// 播报中急停验真的最短样本数：250 ms @ 16 kHz。
const int pcm16kMinSamples = 4000;

final voiceprintProvider = NotifierProvider<VoiceprintController, VoiceprintState>(VoiceprintController.new);

/// 通话里的声纹验真：读当前设置的灵敏度档位，比对日常对话样本。
final voiceSpeakerVerifierProvider = Provider<VoiceSpeakerVerifier>((ref) {
  return (wav, {speechDuration}) => ref
      .read(voiceprintProvider.notifier)
      .verifyChatWav(
        wav,
        speechDuration: speechDuration,
        sensitivity: ref.read(callSettingsProvider).voiceprintSensitivity,
      );
});
