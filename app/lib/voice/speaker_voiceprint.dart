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

@immutable
class OwnerVoiceprintProfile {
  OwnerVoiceprintProfile({
    required this.dim,
    required List<Float32List> samples,
    required this.updatedAt,
  })  : samples = List.unmodifiable([for (final s in samples) l2Normalize(s)]),
        centroid = centroidEmbedding(samples);

  final int dim;
  final List<Float32List> samples;
  final Float32List centroid;
  final DateTime updatedAt;

  SpeakerMatchResult verify(
    Float32List candidate, {
    double ownerThreshold = 0.55,
    double strangerThreshold = 0.35,
  }) {
    if (candidate.length != dim || dim <= 0 || samples.isEmpty) {
      return SpeakerMatchResult.skipped;
    }
    final norm = l2Normalize(candidate);
    var normSq = 0.0;
    for (final x in norm) {
      normSq += x * x;
    }
    if (normSq <= 1e-6) return SpeakerMatchResult.skipped;

    final centroidScore = cosineSimilarity(norm, centroid);
    var bestSample = -1.0;
    for (final s in samples) {
      final sc = cosineSimilarity(norm, s);
      if (sc > bestSample) bestSample = sc;
    }
    final effective = math.max(centroidScore, bestSample * 0.95);
    if (effective >= ownerThreshold) {
      return SpeakerMatchResult(kind: SpeakerMatchKind.owner, score: effective, reason: 'owner');
    }
    if (effective < strangerThreshold) {
      return SpeakerMatchResult(kind: SpeakerMatchKind.stranger, score: effective, reason: 'stranger');
    }
    return SpeakerMatchResult(kind: SpeakerMatchKind.uncertain, score: effective, reason: 'uncertain');
  }

  Map<String, Object?> toJson() => {
    'v': 1,
    'dim': dim,
    'samples': [
      for (final s in samples) [for (final x in s) x],
    ],
    'updatedAt': updatedAt.toIso8601String(),
  };

  static OwnerVoiceprintProfile? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final dim = raw['dim'];
    final rawSamples = raw['samples'];
    if (dim is! int || dim <= 0 || rawSamples is! List || rawSamples.isEmpty) return null;
    final samples = <Float32List>[];
    for (final item in rawSamples) {
      if (item is! List || item.length != dim) return null;
      final vec = Float32List(dim);
      for (var i = 0; i < dim; i++) {
        final v = item[i];
        if (v is! num) return null;
        vec[i] = v.toDouble();
      }
      samples.add(vec);
    }
    final updated = raw['updatedAt'] is String ? DateTime.tryParse(raw['updatedAt'] as String) : null;
    return OwnerVoiceprintProfile(
      dim: dim,
      samples: samples,
      updatedAt: updated ?? DateTime.now(),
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
