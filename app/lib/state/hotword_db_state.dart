import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../speech/deepseek_speech.dart';
import '../speech/speech_audio.dart';
import '../voice/voice_hotword_db.dart';
import '../voice/voice_hotword_learner.dart';
import '../voice/voice_hotwords.dart';
import 'android_features.dart';
import 'connection_state.dart';
import 'settings_state.dart';
import 'streaming_asr_model_state.dart';

@immutable
class HotwordDbState {
  HotwordDbState({
    HotwordDatabase? database,
    this.loaded = false,
    this.learning = false,
    this.lastLearnSummary,
    this.installedAppsSynced = false,
  }) : database = database ?? HotwordDatabase.defaults();

  final HotwordDatabase database;
  final bool loaded;
  final bool learning;
  final String? lastLearnSummary;
  final bool installedAppsSynced;

  HotwordDbState copyWith({
    HotwordDatabase? database,
    bool? loaded,
    bool? learning,
    String? lastLearnSummary,
    bool clearSummary = false,
    bool? installedAppsSynced,
  }) => HotwordDbState(
    database: database ?? this.database,
    loaded: loaded ?? this.loaded,
    learning: learning ?? this.learning,
    lastLearnSummary: clearSummary ? null : (lastLearnSummary ?? this.lastLearnSummary),
    installedAppsSynced: installedAppsSynced ?? this.installedAppsSynced,
  );
}

final hotwordDbStoreProvider = FutureProvider<HotwordDbStore>((ref) async {
  final support = await getApplicationSupportDirectory();
  return HotwordDbStore(File('${support.path}/voice/hotword_db_v1.json'));
});

class HotwordDbController extends Notifier<HotwordDbState> {
  Future<void>? _refreshing;

  @override
  HotwordDbState build() {
    unawaited(refresh());
    return HotwordDbState();
  }

  Future<void> refresh() {
    final inflight = _refreshing;
    if (inflight != null) return inflight;
    final run = _refreshImpl().whenComplete(() => _refreshing = null);
    return _refreshing = run;
  }

  Future<void> _refreshImpl() async {
    try {
      final store = await ref.read(hotwordDbStoreProvider.future);
      var db = await store.load();
      var synced = state.installedAppsSynced;
      if (ref.read(operatingSystemProvider) == 'android') {
        final labels = await ref.read(speechAudioProvider).installedAppLabels();
        if (labels.isNotEmpty) {
          db = db.syncInstalledApps(labels);
          synced = true;
          await store.save(db);
        }
      }
      if (!ref.mounted) return;
      state = state.copyWith(database: db, loaded: true, installedAppsSynced: synced);
      await _syncStreamingFileIfInstalled(db);
    } catch (_) {
      if (ref.mounted) state = state.copyWith(loaded: true);
    }
  }

  Future<void> addManual(String rawInput, {HotwordLayer layer = HotwordLayer.personal}) async {
    final parts = rawInput.split(RegExp(r'[,，、;\n]+'));
    final next = state.database.addManual(parts, layer: layer);
    await _commit(next);
  }

  Future<void> removePhrase(String phrase) async {
    final next = state.database.removePhrase(phrase);
    await _commit(next);
  }

  Future<void> setAutoLearn(bool on) async {
    final next = state.database.copyWith(autoLearn: on);
    await _commit(next);
  }

  Future<String?> syncStreamingHotwordsFile(String modelDir, String tokensPath) async {
    if (!state.loaded) await refresh();
    return ensureHotwordsFileFromDatabase(
      modelDir: modelDir,
      tokensPath: tokensPath,
      db: state.database,
    );
  }

  Future<void> learnFromRecords(List<CallLearningRecord> records) async {
    if (!state.database.autoLearn || records.length < 2 || state.learning) return;
    await _runLearn(records);
  }

  Future<String> learnFromDebugSamples() async {
    if (state.learning) return '正在学习中，请稍候…';
    try {
      final support = await getApplicationSupportDirectory();
      final file = File('${support.path}/voice_debug/samples.jsonl');
      if (!await file.exists()) return '还没有历史通话日志，先打一通电话试试吧。';
      final lines = await file.readAsLines();
      final records = <CallLearningRecord>[];
      for (final line in lines.reversed) {
        if (records.length >= 80) break;
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          final obj = jsonDecode(trimmed);
          if (obj is! Map) continue;
          final rawText = obj['rawText'] is String ? (obj['rawText'] as String).trim() : '';
          final action = obj['action'] is String ? (obj['action'] as String).trim() : 'chat';
          if (rawText.length < 2) continue;
          records.add(CallLearningRecord(rawText: rawText, action: action));
        } catch (_) {
          // Skip malformed line.
        }
      }
      if (records.length < 2) return '历史日志里有效对话太少，暂不够提炼热词。';
      final learned = await _runLearn(records.reversed.toList());
      return learned > 0 ? '已从历史通话中新增或强化 $learned 个热词' : '本次未发现需要新增的专属热词';
    } catch (_) {
      return '读取历史通话日志失败';
    }
  }

  Future<int> _runLearn(List<CallLearningRecord> records) async {
    state = state.copyWith(learning: true, clearSummary: true);
    try {
      final client = ref.read(activeConnectionProvider).value?.client;
      final apiKey = ref.read(settingsProvider).apiKey;
      final httpFactory = ref.read(deepSeekSpeechHttpProvider);
      final db = state.database;
      final installedApps = [
        for (final e in db.entries)
          if (e.layer == HotwordLayer.app) e.phrase,
      ];
      final existingPersonal = [
        for (final e in db.entries)
          if (e.layer == HotwordLayer.personal) e.phrase,
      ];
      final res = await learnHotwordsWithClientOrKey(
        records: records,
        installedApps: installedApps,
        existingPersonal: existingPersonal,
        rpcCall: client == null ? null : (method, params) => client.rpc.call(method, params),
        apiKey: apiKey,
        httpClient: httpFactory,
      );
      if (res.isEmpty || !ref.mounted) {
        if (ref.mounted) state = state.copyWith(learning: false, lastLearnSummary: '未发现新热词');
        return 0;
      }
      final next = db.mergeAiLearned(control: res.control, personal: res.personal, query: res.query);
      await _commit(next);
      if (ref.mounted) {
        state = state.copyWith(learning: false, lastLearnSummary: '本次学习 ${res.totalCount} 词');
      }
      return res.totalCount;
    } catch (_) {
      if (ref.mounted) state = state.copyWith(learning: false);
      return 0;
    }
  }

  Future<void> _commit(HotwordDatabase next) async {
    if (ref.mounted) state = state.copyWith(database: next, loaded: true);
    final store = await ref.read(hotwordDbStoreProvider.future);
    await store.save(next);
    await _syncStreamingFileIfInstalled(next);
  }

  Future<void> _syncStreamingFileIfInstalled(HotwordDatabase db) async {
    try {
      final store = await ref.read(streamingAsrModelStoreProvider.future);
      final model = await store.installed();
      if (model == null) return;
      await ensureHotwordsFileFromDatabase(
        modelDir: File(model.tokens).parent.path,
        tokensPath: model.tokens,
        db: db,
      );
    } catch (_) {
      // Ignore if streaming model is not installed.
    }
  }
}

final hotwordDbProvider = NotifierProvider<HotwordDbController, HotwordDbState>(HotwordDbController.new);
