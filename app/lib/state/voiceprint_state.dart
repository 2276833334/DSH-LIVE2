import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../voice/speaker_model_store.dart';
import '../voice/speaker_voiceprint.dart';

enum VoiceprintModelPhase { loading, notInstalled, downloading, verifying, ready, error }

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
  bool get enrolled => profile != null && profile!.samples.isNotEmpty;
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

  Future<Float32List?> extractSampleFromWav(Uint8List wav) async {
    final path = _modelPath ?? await (await ref.read(speakerModelStoreProvider.future)).installed();
    if (path == null) return null;
    _modelPath = path;
    final samples = wavToActiveFloat32Samples(wav, minSamples: 12800); // >= 0.8s active speech
    if (samples == null) return null;
    final worker = ref.read(speakerEmbeddingWorkerProvider);
    final raw = await worker.extract(path, samples).timeout(const Duration(seconds: 4));
    return l2Normalize(raw);
  }

  Future<void> saveEnrollment(List<Float32List> embeddings) async {
    if (embeddings.isEmpty) return;
    final profile = OwnerVoiceprintProfile(
      dim: embeddings.first.length,
      samples: embeddings,
      updatedAt: DateTime.now(),
    );
    final profileStore = await ref.read(ownerVoiceprintStoreProvider.future);
    await profileStore.save(profile);
    if (!ref.mounted) return;
    state = state.copyWith(profile: profile, clearError: true);
  }

  Future<void> clearEnrollment() async {
    final profileStore = await ref.read(ownerVoiceprintStoreProvider.future);
    await profileStore.clear();
    if (!ref.mounted) return;
    state = state.copyWith(clearProfile: true, clearError: true);
  }

  Future<SpeakerMatchResult> verifyWav(Uint8List wav, {Duration? speechDuration}) async {
    final profile = state.profile;
    final path = _modelPath;
    if (profile == null || profile.samples.isEmpty) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'not_enrolled');
    }
    if (path == null || !state.modelReady) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'model_missing');
    }
    if (speechDuration != null && speechDuration < const Duration(milliseconds: 900)) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'too_short');
    }
    final samples = wavToActiveFloat32Samples(wav, minSamples: 14400); // >= 0.9s active speech
    if (samples == null) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'too_short');
    }
    try {
      final worker = ref.read(speakerEmbeddingWorkerProvider);
      final embedding = await worker.extract(path, samples).timeout(const Duration(milliseconds: 1500));
      return profile.verify(embedding);
    } catch (_) {
      return const SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'extract_failed');
    }
  }
}

final voiceprintProvider = NotifierProvider<VoiceprintController, VoiceprintState>(VoiceprintController.new);

final voiceSpeakerVerifierProvider = Provider<VoiceSpeakerVerifier>((ref) {
  return (wav, {speechDuration}) => ref.read(voiceprintProvider.notifier).verifyWav(wav, speechDuration: speechDuration);
});
