import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// Rough acoustic proximity of a captured utterance based on active-speech RMS/peak.
enum VoiceProximity { near, medium, far, unknown }

/// Acoustic summary of one captured utterance WAV.
@immutable
class VoiceAcousticProfile {
  const VoiceAcousticProfile({
    required this.rmsDbfs,
    required this.peakDbfs,
    required this.speechRatio,
    required this.proximity,
  });

  static const unknown = VoiceAcousticProfile(
    rmsDbfs: -90.0,
    peakDbfs: -90.0,
    speechRatio: 0.0,
    proximity: VoiceProximity.unknown,
  );

  final double rmsDbfs;
  final double peakDbfs;
  final double speechRatio;
  final VoiceProximity proximity;

  bool get isFarField => proximity == VoiceProximity.far;
  String get label => proximity.name;
}

/// Analyzes 16 kHz mono PCM16 WAV bytes to classify near/medium/far-field speech.
///
/// Uses the top 30% loudest 20 ms frames so leading/trailing silence does not
/// artificially pull a near-field speaker down into far-field.
VoiceAcousticProfile analyzeWavAcoustics(
  Uint8List wav, {
  Duration? duration,
  Duration? speechDuration,
}) {
  final dataRange = _findPcmDataRange(wav);
  if (dataRange == null) return VoiceAcousticProfile.unknown;
  final (start, end) = dataRange;
  final byteLen = end - start;
  if (byteLen < 640) return VoiceAcousticProfile.unknown;

  final bytes = ByteData.sublistView(wav, start, end);
  final sampleCount = byteLen ~/ 2;
  const frameSamples = 320; // 20 ms at 16 kHz
  final frameCount = sampleCount ~/ frameSamples;
  if (frameCount <= 0) return VoiceAcousticProfile.unknown;

  final frameMeanSquares = List<double>.filled(frameCount, 0.0);
  var peakAbs = 0;
  var activeFrames = 0;
  // -45 dBFS threshold in normalized amplitude squared: (10^(-45/20))^2 ~= 3.16e-5
  const activeThresholdNormSq = 3.16227766e-5;

  for (var f = 0; f < frameCount; f++) {
    var sumSq = 0.0;
    final base = f * frameSamples;
    for (var i = 0; i < frameSamples; i++) {
      final sample = bytes.getInt16((base + i) * 2, Endian.little);
      final abs = sample < 0 ? -sample : sample;
      if (abs > peakAbs) peakAbs = abs;
      final norm = sample / 32768.0;
      sumSq += norm * norm;
    }
    final meanSq = sumSq / frameSamples;
    frameMeanSquares[f] = meanSq;
    if (meanSq >= activeThresholdNormSq) activeFrames++;
  }

  frameMeanSquares.sort((a, b) => b.compareTo(a));
  final topCount = math.max(1, (frameCount * 0.30).ceil());
  var topSum = 0.0;
  for (var i = 0; i < topCount; i++) {
    topSum += frameMeanSquares[i];
  }
  final activeMeanSq = topSum / topCount;
  final rms = math.sqrt(activeMeanSq);
  final rmsDbfs = _toDbfs(rms);
  final peakDbfs = _toDbfs(peakAbs / 32768.0);

  final VoiceProximity proximity;
  if (rmsDbfs >= -24.0 || peakDbfs >= -12.0) {
    proximity = VoiceProximity.near;
  } else if (rmsDbfs <= -34.0 && peakDbfs <= -20.0) {
    proximity = VoiceProximity.far;
  } else {
    proximity = VoiceProximity.medium;
  }

  final double speechRatio;
  if (duration != null && speechDuration != null && duration.inMilliseconds > 0) {
    speechRatio = (speechDuration.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
  } else {
    speechRatio = (activeFrames / frameCount).clamp(0.0, 1.0);
  }

  return VoiceAcousticProfile(
    rmsDbfs: rmsDbfs,
    peakDbfs: peakDbfs,
    speechRatio: speechRatio,
    proximity: proximity,
  );
}

double _toDbfs(double linear) {
  if (linear <= 1e-9) return -90.0;
  final db = 20.0 * math.log(linear) / math.ln10;
  return db.clamp(-90.0, 0.0);
}

(int, int)? _findPcmDataRange(Uint8List wav) {
  if (wav.length < 44) return null;
  // Check RIFF....WAVE
  if (wav[0] != 0x52 || wav[1] != 0x49 || wav[2] != 0x46 || wav[3] != 0x46) return null;
  if (wav[8] != 0x57 || wav[9] != 0x41 || wav[10] != 0x56 || wav[11] != 0x45) return null;

  final data = ByteData.sublistView(wav);
  var offset = 12;
  while (offset + 8 <= wav.length) {
    final c0 = wav[offset];
    final c1 = wav[offset + 1];
    final c2 = wav[offset + 2];
    final c3 = wav[offset + 3];
    final size = data.getUint32(offset + 4, Endian.little);
    final payloadStart = offset + 8;
    if (c0 == 0x64 && c1 == 0x61 && c2 == 0x74 && c3 == 0x61) {
      final payloadEnd = math.min(wav.length, payloadStart + size);
      return payloadEnd > payloadStart ? (payloadStart, payloadEnd) : null;
    }
    final step = 8 + size + (size.isOdd ? 1 : 0);
    if (step <= 8) break;
    offset += step;
  }
  return null;
}
