// KWS \u6a21\u578b\u7684\u72b6\u6001\uff08Batch 4 \u00a78.4\uff09\uff1a\u6ca1\u4e0b\u3001\u4e0b\u4e86\u3001\u5728\u7528\u3001\u4e0d\u53ef\u7528\u3002
//
// \u4e3a\u4ec0\u4e48\u8981\u5355\u72ec\u4e00\u4e2a\u72b6\u6001\uff1a\u754c\u9762\u8981\u544a\u8bc9\u4eba\u300c\u672c\u5730\u6781\u901f\u5524\u9192\u6a21\u578b\u4e0b\u4e0d\u4e0b\u300d\uff0c
// \u800c\u901a\u8bdd\u8981\u544a\u8bc9\u81ea\u5df1\u300c\u73b0\u5728\u8d70 KWS \u8fd8\u662f\u8d70\u5c0f\u8033\u6735\u300d\u3002\u4e24\u4ef6\u4e8b\u90fd\u9760\u5b83\u3002

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../voice/kws_model_store.dart';

/// KWS \u6a21\u578b\u7684\u56db\u4e2a\u9636\u6bb5\u3002
enum KwsPhase {
  /// \u8fd8\u5728\u770b\u78c1\u76d8\u3002
  loading,

  /// \u6ca1\u4e0b\u8fc7\uff08\u6216\u5df2\u5220\uff09\u3002
  notInstalled,

  /// \u6b63\u5728\u4e0b\u8f7d\u3002
  downloading,

  /// \u4e0b\u597d\u4e86\uff0c\u53ef\u4ee5\u7528\u3002
  ready,

  /// \u4e0b\u8f7d\u6216\u6821\u9a8c\u51fa\u9519\u3002
  failed,
}

/// \u5f53\u524d\u72b6\u6001\uff1a\u9636\u6bb5 + \u8fdb\u5ea6 + \u9519\u8bef\u3002
@immutable
class KwsState {
  const KwsState({
    this.phase = KwsPhase.loading,
    this.doneBytes = 0,
    this.totalBytes = 0,
    this.error,
  });

  final KwsPhase phase;
  final int doneBytes;
  final int totalBytes;
  final String? error;

  bool get installed => phase == KwsPhase.ready;

  KwsState copyWith({
    KwsPhase? phase,
    int? doneBytes,
    int? totalBytes,
    String? error,
    bool clearError = false,
  }) => KwsState(
    phase: phase ?? this.phase,
    doneBytes: doneBytes ?? this.doneBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    error: clearError ? null : (error ?? this.error),
  );
}

class KwsController extends Notifier<KwsState> {
  KwsModelStore? _store;
  bool _cancel = false;

  @override
  KwsState build() {
    unawaited(refresh());
    return const KwsState();
  }

  Future<KwsModelStore> _ready() async => _store ??= await kwsModelStore();

  /// \u91cd\u8bfb\u78c1\u76d8\u3002
  Future<void> refresh() async {
    try {
      final store = await _ready();
      final installed = await store.installed();
      final done = installed ? kwsTotalBytes : await store.downloadedBytes();
      if (!ref.mounted) return;
      state = state.copyWith(
        phase: installed ? KwsPhase.ready : KwsPhase.notInstalled,
        doneBytes: done,
        totalBytes: kwsTotalBytes,
        clearError: true,
      );
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(phase: KwsPhase.failed, error: e.toString());
    }
  }

  /// \u4e0b\u8f7d\uff08\u65ad\u70b9\u7eed\u4f20\uff09\u3002
  Future<void> download() async {
    final store = await _ready();
    _cancel = false;
    if (!ref.mounted) return;
    state = state.copyWith(
      phase: KwsPhase.downloading,
      doneBytes: await store.downloadedBytes(),
      totalBytes: kwsTotalBytes,
      clearError: true,
    );
    try {
      await store.download(
        onProgress: (done, total) {
          if (!ref.mounted || _cancel) return;
          state = state.copyWith(doneBytes: done, totalBytes: total);
        },
      );
      if (!ref.mounted) return;
      if (_cancel) {
        state = state.copyWith(phase: KwsPhase.notInstalled, doneBytes: 0);
        return;
      }
      state = state.copyWith(phase: KwsPhase.ready, doneBytes: kwsTotalBytes, clearError: true);
    } on KwsDownloadFailed catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(phase: KwsPhase.failed, error: e.message);
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(phase: KwsPhase.failed, error: e.toString());
    }
  }

  /// \u53d6\u6d88\uff1a\u4e0b\u4e00\u5757\u5c31\u505c\uff0c\u5df2\u4e0b\u7684\u90e8\u5206\u7559\u7740\u3002
  void cancel() {
    _cancel = true;
    if (!ref.mounted) return;
    state = state.copyWith(phase: KwsPhase.notInstalled, doneBytes: 0, clearError: true);
  }

  /// \u5220\u6389\u5df2\u4e0b\u7684\u6a21\u578b\u3002
  Future<void> remove() async {
    final store = await _ready();
    await store.delete();
    if (!ref.mounted) return;
    state = const KwsState(phase: KwsPhase.notInstalled);
  }

  /// \u6a21\u578b\u76ee\u5f55\uff08\u5df2\u5b89\u88c5\u65f6\uff09\u3002
  Future<String?> modelDir() async => (await _ready()).installedPath();
}

final kwsProvider = NotifierProvider<KwsController, KwsState>(KwsController.new);
