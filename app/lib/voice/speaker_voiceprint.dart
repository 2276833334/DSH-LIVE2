import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

enum SpeakerMatchKind { owner, uncertain, stranger, skipped }

@immutable
class SpeakerMatchResult {
  const SpeakerMatchResult({
    required this.kind,
    this.score,
    this.reason = 'skipped',
  });

  static const skipped = SpeakerMatchResult(kind: SpeakerMatchKind.skipped, reason: 'skipped');

  final SpeakerMatchKind kind;
  final double? score;
  final String reason;

  String? get judgeHint {
    final s = score;
    if (s == null) return null;
    final formatted = s.toStringAsFixed(2);
    return switch (kind) {
      SpeakerMatchKind.owner => '机主本人（声纹相似度$formatted）',
      SpeakerMatchKind.uncertain => '声纹不确定（相似度$formatted，可能离麦较远或旁人）',
      SpeakerMatchKind.stranger => '非机主旁人（声纹相似度$formatted）',
      SpeakerMatchKind.skipped => null,
    };
  }
}

typedef VoiceSpeakerVerifier = Future<SpeakerMatchResult> Function(Uint8List wav, {Duration? speechDuration});

Float32List l2Normalize(List<double> v) {
  var sumSq = 0.0;
  for (final x in v) {
    sumSq += x * x;
  }
  final out = Float32List(v.length);
  if (sumSq <= 1e-12) return out;
  final inv = 1.0 / math.sqrt(sumSq);
  for (var i = 0; i < v.length; i++) {
    out[i] = v[i] * inv;
  }
  return out;
}

double cosineSimilarity(List<double> a, List<double> b) {
  if (a.length != b.length || a.isEmpty) return 0.0;
  var dot = 0.0;
  var na = 0.0;
  var nb = 0.0;
  for (var i = 0; i < a.length; i++) {
    final va = a[i];
    final vb = b[i];
    dot += va * vb;
    na += va * va;
    nb += vb * vb;
  }
  final denom = math.sqrt(na * nb);
  if (denom <= 1e-12) return 0.0;
  return (dot / denom).clamp(-1.0, 1.0);
}

Float32List centroidEmbedding(List<List<double>> samples) {
  if (samples.isEmpty) return Float32List(0);
  final dim = samples.first.length;
  final sum = List<double>.filled(dim, 0.0);
  for (final s in samples) {
    if (s.length != dim) continue;
    for (var i = 0; i < dim; i++) {
      sum[i] += s[i];
    }
  }
  return l2Normalize(sum);
}

/// Parses 16 kHz mono PCM16 WAV, trims leading/trailing near-silence (< -48 dBFS),
/// and returns active speech samples if at least [minSamples] remain.
Float32List? wavToActiveFloat32Samples(Uint8List wav, {int minSamples = 9600}) {
  final range = _findPcmDataRange(wav);
  if (range == null) return null;
  final (start, end) = range;
  final byteLen = end - start;
  if (byteLen < minSamples * 2) return null;

  final data = ByteData.sublistView(wav, start, end);
  final totalSamples = byteLen ~/ 2;
  const frameSamples = 320; // 20 ms at 16 kHz
  final frameCount = totalSamples ~/ frameSamples;
  if (frameCount <= 0) return null;

  // -48 dBFS threshold in normalized amplitude squared: (10^(-48/20))^2 ~= 1.585e-5
  const activeThresholdSq = 1.584893e-5;
  var firstActive = -1;
  var lastActive = -1;

  for (var f = 0; f < frameCount; f++) {
    var sumSq = 0.0;
    final base = f * frameSamples;
    for (var i = 0; i < frameSamples; i++) {
      final norm = data.getInt16((base + i) * 2, Endian.little) / 32768.0;
      sumSq += norm * norm;
    }
    if (sumSq / frameSamples >= activeThresholdSq) {
      if (firstActive < 0) firstActive = f;
      lastActive = f;
    }
  }

  if (firstActive < 0 || lastActive < firstActive) return null;
  final paddedStart = math.max(0, firstActive - 2) * frameSamples;
  final paddedEnd = math.min(totalSamples, (lastActive + 3) * frameSamples);
  final activeLen = paddedEnd - paddedStart;
  if (activeLen < minSamples) return null;

  final out = Float32List(activeLen);
  for (var i = 0; i < activeLen; i++) {
    out[i] = data.getInt16((paddedStart + i) * 2, Endian.little) / 32768.0;
  }
  return out;
}

/// Trims leading/trailing near-silence (< -48 dBFS) from 16 kHz Float32 PCM,
/// returning active speech samples if at least [minSamples] remain.
Float32List? trimActiveFloat32Samples(Float32List pcm, {int minSamples = 4000}) {
  const frameSamples = 320; // 20 ms at 16 kHz
  final frameCount = pcm.length ~/ frameSamples;
  if (frameCount <= 0) return null;

  const activeThresholdSq = 1.584893e-5; // -48 dBFS
  var firstActive = -1;
  var lastActive = -1;

  for (var f = 0; f < frameCount; f++) {
    var sumSq = 0.0;
    final base = f * frameSamples;
    for (var i = 0; i < frameSamples; i++) {
      final s = pcm[base + i];
      sumSq += s * s;
    }
    if (sumSq / frameSamples >= activeThresholdSq) {
      if (firstActive < 0) firstActive = f;
      lastActive = f;
    }
  }

  if (firstActive < 0 || lastActive < firstActive) return null;
  final paddedStart = math.max(0, firstActive - 2) * frameSamples;
  final paddedEnd = math.min(pcm.length, (lastActive + 3) * frameSamples);
  final activeLen = paddedEnd - paddedStart;
  if (activeLen < minSamples) return null;

  return Float32List.sublistView(pcm, paddedStart, paddedEnd);
}

(int, int)? _findPcmDataRange(Uint8List wav) {
  if (wav.length < 44) return null;
  if (wav[0] != 0x52 || wav[1] != 0x49 || wav[2] != 0x46 || wav[3] != 0x46) return null;
  if (wav[8] != 0x57 || wav[9] != 0x41 || wav[10] != 0x56 || wav[11] != 0x45) return null;
  final data = ByteData.sublistView(wav);
  var offset = 12;
  while (offset + 8 <= wav.length) {
    final size = data.getUint32(offset + 4, Endian.little);
    final payloadStart = offset + 8;
    if (wav[offset] == 0x64 && wav[offset + 1] == 0x61 && wav[offset + 2] == 0x74 && wav[offset + 3] == 0x61) {
      final payloadEnd = math.min(wav.length, payloadStart + size);
      return payloadEnd > payloadStart ? (payloadStart, payloadEnd) : null;
    }
    final step = 8 + size + (size.isOdd ? 1 : 0);
    if (step <= 8) break;
    offset += step;
  }
  return null;
}

/// 声纹灵敏度（Batch 2 §6.2）：三档，默认适中。
///
/// 一个阈值吃不下所有人的麦克风与房间：开放环境、手机摆桌上、人离麦
/// 远一点，分数就会低。三档把「宁可少认」与「宁可多认」交给人选。
enum VoiceprintSensitivity { loose, balanced, strict }

extension VoiceprintSensitivityTiers on VoiceprintSensitivity {
  /// 待机唤醒词阈值（verifyWake）：短得只有一两个字，分数天生偏低。
  double get wakeThreshold => switch (this) {
    VoiceprintSensitivity.loose => 0.30,
    VoiceprintSensitivity.balanced => 0.38,
    VoiceprintSensitivity.strict => 0.46,
  };

  /// 播报中 KWS 急停阈值：在唤醒阈值上再放宽 0.06。
  /// 大声外放时回声会把分数拉低，这里要比待机时宽一点。
  double get bargeInThreshold => wakeThreshold - 0.06;

  /// 唤醒后对话直通与旁人的阈值（verifyChat）。
  double get chatOwnerThreshold => switch (this) {
    VoiceprintSensitivity.loose => 0.42,
    VoiceprintSensitivity.balanced => 0.50,
    VoiceprintSensitivity.strict => 0.58,
  };

  double get chatStrangerThreshold => switch (this) {
    VoiceprintSensitivity.loose => 0.25,
    VoiceprintSensitivity.balanced => 0.30,
    VoiceprintSensitivity.strict => 0.36,
  };
}

/// 录入时算出来的「自己的分数」基准带宽度：各样本两两的余弦相似度均值。
///
/// 为什么要它：有人的样本之间本就只有 0.45，拿 0.55 当硬门槛就永远认不出自己；
/// 反之有人的样本很稳定，0.55 对他又太宽。所以把用户选的阈值往自己的
/// 基准靠一点，但只准往下贴一小段（钳位 -0.06），防止把“谁都算机主”。
double clampByBaseline(double threshold, double? selfBaseline) {
  if (selfBaseline == null) return threshold;
  final floor = (selfBaseline - 0.06).clamp(0.20, 1.0);
  return math.min(threshold, math.max(floor, threshold - 0.06));
}

@immutable
class OwnerVoiceprintProfile {
  OwnerVoiceprintProfile({
    required this.dim,
    required List<Float32List> chatSamples,
    List<Float32List> wakeSamples = const [],
    List<Float32List> adaptiveSamples = const [],
    required this.updatedAt,
    this.sensitivity = VoiceprintSensitivity.balanced,
  })  : chatSamples = List.unmodifiable([for (final s in chatSamples) l2Normalize(s)]),
        wakeSamples = List.unmodifiable([for (final s in wakeSamples) l2Normalize(s)]),
        adaptiveSamples = List.unmodifiable([for (final s in adaptiveSamples) l2Normalize(s)]),
        chatCentroid = centroidEmbedding(chatSamples),
        wakeCentroid = centroidEmbedding(wakeSamples),
        selfBaseline = _baselineOf(chatSamples);

  final int dim;

  /// 录入时写下的版本：1 是只有一组样本的旧格式，2 是嗤醒词与日常分开的双样本集。
  static const int version = 2;

  /// 嗤醒词专属样本（「搭档」这种两三个字的短句）。
  final List<Float32List> wakeSamples;
  final Float32List wakeCentroid;

  /// 日常短话样本（录入时的整句话）。
  final List<Float32List> chatSamples;
  final Float32List chatCentroid;

  /// 通话中自动学到的多环境自适应样本（不覆盖手动录入的锚点样本）。
  final List<Float32List> adaptiveSamples;

  /// 录入时算出的自己的分数基准（样本两两相似度均值）。
  final double? selfBaseline;

  final DateTime updatedAt;

  /// 录入时用的灵敏度；调整后只影响本地比对，不改已录样本。
  final VoiceprintSensitivity sensitivity;

  /// 旧格式的叫法：日常短话样本。
  List<Float32List> get samples => chatSamples;
  Float32List get centroid => chatCentroid;

  VoiceprintSensitivity get tier => sensitivity;

  static double? _baselineOf(List<Float32List> samples) {
    if (samples.length < 2) return null;
    var sum = 0.0;
    var pairs = 0;
    for (var i = 0; i < samples.length; i++) {
      for (var j = i + 1; j < samples.length; j++) {
        sum += cosineSimilarity(samples[i], samples[j]);
        pairs++;
      }
    }
    return pairs == 0 ? null : sum / pairs;
  }

  /// 对一组样本比对：先看中心向量，再看最像的前 2 条样本均值（Top-2，去掉 0.95 折），
  /// 取两者中更高的那个——多场景样本时不会因为均值被拉平而掉分。
  double _scoreAgainst(Float32List norm, List<Float32List> against, Float32List centroidOfThem) {
    if (against.isEmpty) return -1.0;
    final centroidScore = cosineSimilarity(norm, centroidOfThem);
    var top1 = -1.0;
    var top2 = -1.0;
    for (final s in against) {
      final sc = cosineSimilarity(norm, s);
      if (sc > top1) {
        top2 = top1;
        top1 = sc;
      } else if (sc > top2) {
        top2 = sc;
      }
    }
    final topK = against.length >= 2 && top2 > -1.0 ? (top1 + top2) / 2.0 : top1;
    return math.max(centroidScore, topK);
  }

  /// 旧接口：按给定阈值比对日常样本（与旧版一样），只多了一层
  /// 「按自己的基准钳位」的保底。新代码用 [verifyWake] / [verifyBargeIn] / [verifyChat]。
  SpeakerMatchResult verify(
    Float32List candidate, {
    double ownerThreshold = 0.55,
    double strangerThreshold = 0.35,
  }) {
    if (candidate.length != dim || dim <= 0) return SpeakerMatchResult.skipped;
    final norm = l2Normalize(candidate);
    if (_isSilent(norm)) return SpeakerMatchResult.skipped;
    final source = chatSamples.isNotEmpty ? chatSamples : wakeSamples;
    final centroidOfSource = chatSamples.isNotEmpty ? chatCentroid : wakeCentroid;
    if (source.isEmpty && adaptiveSamples.isEmpty) return SpeakerMatchResult.skipped;
    final combined = adaptiveSamples.isEmpty ? source : [...source, ...adaptiveSamples];
    final effective = _scoreAgainst(norm, combined, centroidOfSource);
    return _classify(
      effective,
      owner: clampByBaseline(ownerThreshold, selfBaseline),
      stranger: strangerThreshold,
    );
  }

  /// 待机唤醒词，用这个轴心的阈值算法（Batch 2 §6.2）。
  ///
  /// [sensitivity] 显式传入时用它，否宝匹配录入时写下的档位。
  SpeakerMatchResult verifyWake(Float32List candidate, {VoiceprintSensitivity? sensitivity}) {
    final tier = sensitivity ?? this.sensitivity;
    if (candidate.length != dim || dim <= 0) return SpeakerMatchResult.skipped;
    final norm = l2Normalize(candidate);
    if (_isSilent(norm)) return SpeakerMatchResult.skipped;
    final source = wakeSamples.isNotEmpty ? wakeSamples : chatSamples;
    final centroidOfSource = wakeSamples.isNotEmpty ? wakeCentroid : chatCentroid;
    if (source.isEmpty && adaptiveSamples.isEmpty) return SpeakerMatchResult.skipped;
    final combined = adaptiveSamples.isEmpty ? source : [...source, ...adaptiveSamples];
    final effective = _scoreAgainst(norm, combined, centroidOfSource);
    final threshold = clampByBaseline(tier.wakeThreshold, selfBaseline);
    return _classify(effective, owner: threshold, stranger: threshold - 0.08);
  }

  /// 播报中急停：阈值比唤醒时再放宽 0.06。
  SpeakerMatchResult verifyBargeIn(Float32List candidate, {VoiceprintSensitivity? sensitivity}) {
    final tier = sensitivity ?? this.sensitivity;
    if (candidate.length != dim || dim <= 0) return SpeakerMatchResult.skipped;
    final norm = l2Normalize(candidate);
    if (_isSilent(norm)) return SpeakerMatchResult.skipped;
    final source = chatSamples.isNotEmpty ? chatSamples : wakeSamples;
    final centroidOfSource = chatSamples.isNotEmpty ? chatCentroid : wakeCentroid;
    if (source.isEmpty && adaptiveSamples.isEmpty) return SpeakerMatchResult.skipped;
    final combined = adaptiveSamples.isEmpty ? source : [...source, ...adaptiveSamples];
    final effective = _scoreAgainst(norm, combined, centroidOfSource);
    final threshold = clampByBaseline(tier.bargeInThreshold, selfBaseline);
    return _classify(effective, owner: threshold, stranger: threshold - 0.08);
  }

  /// 唤醒后的日常对话：短话句分数天生更低，阈值也更低。
  SpeakerMatchResult verifyChat(Float32List candidate, {VoiceprintSensitivity? sensitivity}) {
    final tier = sensitivity ?? this.sensitivity;
    if (candidate.length != dim || dim <= 0) return SpeakerMatchResult.skipped;
    final norm = l2Normalize(candidate);
    if (_isSilent(norm)) return SpeakerMatchResult.skipped;
    final source = chatSamples.isNotEmpty ? chatSamples : wakeSamples;
    final centroidOfSource = chatSamples.isNotEmpty ? chatCentroid : wakeCentroid;
    if (source.isEmpty && adaptiveSamples.isEmpty) return SpeakerMatchResult.skipped;
    final combined = adaptiveSamples.isEmpty ? source : [...source, ...adaptiveSamples];
    final effective = _scoreAgainst(norm, combined, centroidOfSource);
    return _classify(
      effective,
      owner: clampByBaseline(tier.chatOwnerThreshold, selfBaseline),
      stranger: tier.chatStrangerThreshold,
    );
  }

  static bool _isSilent(Float32List norm) {
    var normSq = 0.0;
    for (final x in norm) {
      normSq += x * x;
    }
    return normSq <= 1e-6;
  }

  static SpeakerMatchResult _classify(double effective, {required double owner, required double stranger}) {
    if (effective >= owner) {
      return SpeakerMatchResult(kind: SpeakerMatchKind.owner, score: effective, reason: 'owner');
    }
    if (effective < stranger) {
      return SpeakerMatchResult(kind: SpeakerMatchKind.stranger, score: effective, reason: 'stranger');
    }
    return SpeakerMatchResult(kind: SpeakerMatchKind.uncertain, score: effective, reason: 'uncertain');
  }

  Map<String, Object?> toJson() => {
    'v': version,
    'dim': dim,
    'chatSamples': [
      for (final s in chatSamples) [for (final x in s) x],
    ],
    if (wakeSamples.isNotEmpty)
      'wakeSamples': [
        for (final s in wakeSamples) [for (final x in s) x],
      ],
    if (adaptiveSamples.isNotEmpty)
      'adaptiveSamples': [
        for (final s in adaptiveSamples) [for (final x in s) x],
      ],
    if (selfBaseline != null) 'selfBaseline': selfBaseline,
    'sensitivity': sensitivity.name,
    'updatedAt': updatedAt.toIso8601String(),
  };

  /// 读一份已存在的声纹。
  ///
  /// v1（只有 `samples`）照样能读：那一组样本归入 chatSamples，
  /// 唤醒时因为没有专属样本而降级比它们——不需要重录。
  static OwnerVoiceprintProfile? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final dim = raw['dim'];
    if (dim is! int || dim <= 0) return null;
    List<Float32List>? read(Object? value) {
      if (value is! List) return null;
      final out = <Float32List>[];
      for (final item in value) {
        if (item is! List || item.length != dim) return null;
        final vec = Float32List(dim);
        for (var i = 0; i < dim; i++) {
          final v = item[i];
          if (v is! num) return null;
          vec[i] = v.toDouble();
        }
        out.add(vec);
      }
      return out;
    }

    final chat = read(raw['chatSamples']) ?? read(raw['samples']);
    if (chat == null || chat.isEmpty) return null;
    final wake = read(raw['wakeSamples']) ?? const <Float32List>[];
    final adaptive = read(raw['adaptiveSamples']) ?? const <Float32List>[];
    final updated = raw['updatedAt'] is String ? DateTime.tryParse(raw['updatedAt'] as String) : null;
    final tier = VoiceprintSensitivity.values.asNameMap()[raw['sensitivity']] ?? VoiceprintSensitivity.balanced;
    return OwnerVoiceprintProfile(
      dim: dim,
      chatSamples: chat,
      wakeSamples: wake,
      adaptiveSamples: adaptive,
      updatedAt: updated ?? DateTime.now(),
      sensitivity: tier,
    );
  }

  /// 追加一条多场景日常样本（不覆盖已有样本，超过 [maxChat] 时淘汰最早的）。
  OwnerVoiceprintProfile withAppendedChatSample(
    Float32List sample, {
    int maxChat = 12,
    VoiceprintSensitivity? sensitivity,
  }) {
    final norm = l2Normalize(sample);
    final nextChat = [...chatSamples, norm];
    if (nextChat.length > maxChat) {
      nextChat.removeRange(0, nextChat.length - maxChat);
    }
    return OwnerVoiceprintProfile(
      dim: dim,
      chatSamples: nextChat,
      wakeSamples: wakeSamples,
      adaptiveSamples: adaptiveSamples,
      updatedAt: DateTime.now(),
      sensitivity: sensitivity ?? this.sensitivity,
    );
  }

  /// 通话中自动学到一条高置信样本：若与已有样本过于接近（> [dedupThreshold]）则返回 null 跳过。
  OwnerVoiceprintProfile? withAdaptiveSample(
    Float32List sample, {
    int maxAdaptive = 10,
    double dedupThreshold = 0.96,
  }) {
    if (sample.length != dim) return null;
    final norm = l2Normalize(sample);
    if (_isSilent(norm)) return null;
    for (final existing in [...chatSamples, ...adaptiveSamples]) {
      if (cosineSimilarity(norm, existing) > dedupThreshold) return null;
    }
    final nextAdaptive = [...adaptiveSamples, norm];
    if (nextAdaptive.length > maxAdaptive) {
      nextAdaptive.removeRange(0, nextAdaptive.length - maxAdaptive);
    }
    return OwnerVoiceprintProfile(
      dim: dim,
      chatSamples: chatSamples,
      wakeSamples: wakeSamples,
      adaptiveSamples: nextAdaptive,
      updatedAt: DateTime.now(),
      sensitivity: sensitivity,
    );
  }
}

class OwnerVoiceprintStore {
  OwnerVoiceprintStore(this.file);

  final File file;

  Future<OwnerVoiceprintProfile?> load() async {
    try {
      if (!await file.exists()) return null;
      final raw = jsonDecode(await file.readAsString());
      return OwnerVoiceprintProfile.fromJson(raw);
    } catch (_) {
      return null;
    }
  }

  Future<void> save(OwnerVoiceprintProfile profile) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(profile.toJson()), flush: true);
    await tmp.rename(file.path);
  }

  Future<void> clear() async {
    if (await file.exists()) await file.delete();
  }
}

/// Persistent Isolate worker for Sherpa-ONNX speaker embedding extraction.
class SpeakerEmbeddingWorker {
  Isolate? _isolate;
  SendPort? _sendPort;
  ReceivePort? _receivePort;
  Future<void> _tail = Future.value();
  Completer<Object?>? _pending;
  bool _disposed = false;

  Future<Float32List> extract(String modelPath, Float32List samples) {
    if (_disposed) return Future.error(StateError('SpeakerEmbeddingWorker is disposed'));
    final next = _tail.then((_) async {
      if (_disposed) throw StateError('SpeakerEmbeddingWorker is disposed');
      await _ensureStarted();
      final completer = _pending = Completer<Object?>();
      final transfer = TransferableTypedData.fromList([samples]);
      _sendPort!.send((modelPath, transfer));
      final result = await completer.future;
      if (result is Float32List) return result;
      throw StateError(result?.toString() ?? 'Speaker embedding extraction failed');
    });
    _tail = next.then((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<void> _ensureStarted() async {
    if (_sendPort != null) return;
    final receive = _receivePort = ReceivePort();
    final ready = Completer<SendPort>();
    receive.listen((msg) {
      if (msg is SendPort) {
        if (!ready.isCompleted) ready.complete(msg);
        return;
      }
      final pending = _pending;
      _pending = null;
      if (pending != null && !pending.isCompleted) {
        if (msg is TransferableTypedData) {
          final bytes = msg.materialize().asByteData();
          final out = Float32List(bytes.lengthInBytes ~/ 4);
          for (var i = 0; i < out.length; i++) {
            out[i] = bytes.getFloat32(i * 4, Endian.little);
          }
          pending.complete(out);
        } else {
          pending.complete(msg);
        }
      }
    });
    _isolate = await Isolate.spawn(_workerMain, receive.sendPort);
    _sendPort = await ready.future;
  }

  void dispose() {
    _disposed = true;
    _pending?.completeError(StateError('SpeakerEmbeddingWorker disposed'));
    _pending = null;
    _receivePort?.close();
    _receivePort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _sendPort = null;
  }
}

Future<void> _workerMain(SendPort replyPort) async {
  final commands = ReceivePort();
  replyPort.send(commands.sendPort);
  sherpa.SpeakerEmbeddingExtractor? extractor;
  String? loadedPath;
  var initialized = false;

  await for (final msg in commands) {
    if (msg is! (String, TransferableTypedData)) continue;
    final (modelPath, transfer) = msg;
    try {
      if (!initialized) {
        sherpa.initBindings();
        initialized = true;
      }
      if (extractor == null || loadedPath != modelPath) {
        extractor?.free();
        extractor = sherpa.SpeakerEmbeddingExtractor(
          config: sherpa.SpeakerEmbeddingExtractorConfig(
            model: modelPath,
            numThreads: 2,
            debug: false,
            provider: 'cpu',
          ),
        );
        loadedPath = modelPath;
      }
      final bytes = transfer.materialize().asByteData();
      final samples = Float32List(bytes.lengthInBytes ~/ 4);
      for (var i = 0; i < samples.length; i++) {
        samples[i] = bytes.getFloat32(i * 4, Endian.little);
      }
      final stream = extractor.createStream();
      try {
        stream.acceptWaveform(samples: samples, sampleRate: 16000);
        stream.inputFinished();
        if (!extractor.isReady(stream)) {
          replyPort.send('Audio too short for speaker embedding');
        } else {
          final embedding = extractor.compute(stream);
          replyPort.send(TransferableTypedData.fromList([embedding]));
        }
      } finally {
        stream.free();
      }
    } catch (e) {
      replyPort.send(e.toString());
    }
  }
  extractor?.free();
}
