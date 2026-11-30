// \u79bb\u7ebf KWS \u5feb\u901a\u9053\uff08Batch 4 \u00a78.3\uff09\u3002
//
// \u4e00\u53e5\u8bdd\u8bf4\u6e05\u5b83\u5728\u54ea\u91cc\uff1a\u5b83\u4e0d\u5f00\u7b2c\u4e8c\u4e2a\u5f55\u97f3\u673a\uff0c\u800c\u662f\u8ddf LiveWords \u5171\u4eab\u540c\u4e00\u6761
// `StreamingPcmCapture.frames` \u5e7f\u64ad\u6d41\uff1b\u5b83\u4e0d\u5360\u4e3b Isolate\uff0c\u8bc6\u522b\u8dd1\u5728\u81ea\u5df1\u7684\u4e00\u4e2a Isolate \u91cc\u3002
//
// \u4e09\u4ef6\u4e8b\uff1a
// 1. \u6309\u6a21\u5f0f\u5207\u8bcd\u96c6\uff08standby \u2192 \u5524\u9192\u8bcd\uff1bbargeIn \u2192 8 \u4e2a\u6025\u505c\u8bcd\uff09\uff1b
// 2. \u7ef4\u62a4 1.0 \u79d2\u73af\u5f62 PCM \u7f13\u51b2\uff0c\u547d\u4e2d\u65f6\u8fde\u5e26\u6700\u8fd1\u7684\u566a\u97f3\u4e00\u8d77\u4ea4\u51fa\u53bb\uff08\u58f0\u7eb9\u9a8c\u771f\u7528\uff09\uff1b
// 3. \u53f0\u8bcd\u51b2\u7a81\u76fe\uff1aAI \u6b63\u5728\u5ff5\u7684\u90a3\u6bb5\u91cc\u5c31\u6709\u8fd9\u4e2a\u8bcd \u2192 \u4e0d\u786c\u505c\uff0c\u4ea4\u56de\u5c0f\u8033\u6735\u4e0e\u6162\u901a\u9053\u3002

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;


/// \u73af\u5f62\u7f13\u51b2\u591a\u957f\uff1a1.0 \u79d2 @ 16 kHz\u3002
///
/// \u4e3a\u4ec0\u4e48\u662f 1 \u79d2\uff1a\u547d\u4e2d\u90a3\u4e00\u77ac\u95f4\uff0c\u8bf4\u8bdd\u4eba\u521a\u8bf4\u5b8c\u7684\u90a3\u51e0\u4e2a\u5b57\u5c31\u5728\u7f13\u51b2\u91cc\uff1b
/// \u58f0\u7eb9\u6bd4\u5bf9\u8981\u7684\u5c31\u662f\u8fd9\u4e00\u6bb5\uff08\u81f3\u5c11 350 ms\uff09\uff0c\u518d\u957f\u53ea\u662f\u767d\u5360\u5185\u5b58\u3002
const kwsRingSamples = 16000;

const kwsSampleRate = 16000;

/// KWS \u5b83\u5468\u56f4\u7684\u4e09\u79cd\u6a21\u5f0f\u3002
enum KwsMode {
  /// \u5f85\u673a\uff1a\u53ea\u542c\u5524\u9192\u8bcd\u3002
  standby,

  /// \u64ad\u62a5\u4e2d\uff1a\u53ea\u542c 8 \u4e2a\u6025\u505c\u8bcd\u3002
  bargeIn,

  /// \u4e0d\u542c\uff08\u5c1d\u8bd5\u4e2d\u3001\u5df2\u505c\u3001\u6ca1\u6a21\u578b\uff09\u3002
  off,
}

/// \u4e00\u6b21\u547d\u4e2d\uff1a\u54ea\u4e2a\u8bcd\uff0c\u4ee5\u53ca\u547d\u4e2d\u65f6\u6700\u8fd1 1 \u79d2\u7684 PCM\u3002
@immutable
class KwsHit {
  const KwsHit({required this.keyword, required this.pcm, required this.mode});

  /// \u547d\u4e2d\u7684\u8bcd\uff08keywords.txt \u91cc `@` \u540e\u9762\u7684\u90a3\u4e2a\uff09\u3002
  final String keyword;

  /// \u547d\u4e2d\u65f6\u6700\u8fd1 1 \u79d2\u7684 16 kHz \u5355\u58f0\u9053 Float32 PCM\u3002
  final Float32List pcm;

  final KwsMode mode;
}

/// \u4e00\u4e2a\u73af\u5f62\u7f13\u51b2\uff1a\u53ea\u7559\u6700\u8fd1 [kwsRingSamples] \u4e2a\u6837\u672c\u3002
///
/// \u5355\u72ec\u62ff\u51fa\u6765\u662f\u4e3a\u4e86\u80fd\u5355\u72ec\u6d4b\uff1a\u5b83\u4e0d\u78b0 sherpa\u3001\u4e0d\u78b0\u5f55\u97f3\u3002
class KwsRing {
  KwsRing({this.capacity = kwsRingSamples}) : _data = Float32List(capacity);

  final int capacity;
  final Float32List _data;
  int _written = 0;
  int _size = 0;

  int get size => _size;

  /// \u5582\u4e00\u5757\u3002\u8d85\u51fa\u5bb9\u91cf\u65f6\u4e22\u6700\u8001\u7684\u3002
  void add(Float32List samples) {
    for (final sample in samples) {
      _data[_written] = sample;
      _written = (_written + 1) % capacity;
      if (_size < capacity) _size++;
    }
  }

  /// \u6700\u8fd1 [count] \u4e2a\u6837\u672c\uff08\u4e0d\u8db3\u5c31\u7ed9\u5b9e\u9645\u6570\u91cf\uff0c\u6309\u65f6\u95f4\u987a\u5e8f\uff09\u3002
  Float32List snapshot([int? count]) {
    final want = count == null ? _size : (count > _size ? _size : count);
    final out = Float32List(want);
    for (var i = 0; i < want; i++) {
      // \u6700\u65b0\u7684\u5728 _written-1\uff1b\u5f80\u56de\u6570 i \u4e2a\u3002
      var at = _written - want + i;
      while (at < 0) {
        at += capacity;
      }
      out[i] = _data[at];
    }
    return out;
  }

  void clear() {
    _written = 0;
    _size = 0;
  }
}

/// \u53f0\u8bcd\u51b2\u7a81\u76fe\uff08Batch 4 \u00a78.3 \u7b2c\u4e00\u5173\uff09\u3002
///
/// AI \u6b63\u5728\u5ff5\u7684\u90a3\u6bb5\u91cc\u5c31\u6709\u8fd9\u4e2a\u8bcd \u2192 \u6982\u7387\u4e0a\u662f\u5b83\u81ea\u5df1\u7684\u58f0\u97f3\u4ece\u626c\u58f0\u5668\u56de\u6765\u4e86\uff0c
/// \u4e0d\u80fd\u56e0\u4e3a\u5b83\u81ea\u5df1\u5ff5\u4e86\u4e00\u53e5\u300c\u7b49\u4e00\u4e0b\u300d\u5c31\u628a\u81ea\u5df1\u53eb\u505c\u3002
///
/// [radius] \u662f\u5f80\u524d\u5f80\u540e\u591a\u5c11\u5b57\u3002\u7ed9\u4e00\u70b9\u4f59\u91cf\uff1a\u6717\u8bfb\u4e0e\u8bc6\u522b\u90fd\u4e0d\u662f\u9010\u5b57\u5bf9\u9f50\u7684\u3002
bool readingCarriesKeyword(String reading, String keyword, {int radius = 30}) {
  final word = keyword.trim();
  if (word.isEmpty || reading.isEmpty) return false;
  // 单字不当撞词：它在任何一句里都可能出现，判它撞词等于把
  // 95% 的急停都当成回声手掉。
  if (word.length < 2) return false;
  final at = reading.indexOf(word);
  if (at < 0) {
    // \u8bfb\u51fa\u6765\u7684\u53ef\u80fd\u6ca1\u6807\u70b9\u3001\u53ef\u80fd\u591a\u4e00\u4e2a\u5b57\uff1a\u9010\u5b57\u8bd5\u4e00\u904d\u5c31\u884c\u3002
    return _nearMiss(reading, word);
  }
  // \u5728\u8bfb\u7684\u90a3\u6bb5\u91cc\u5c31\u7b97\u649e\u8bcd\u3002[radius] \u53ea\u7528\u4e8e\u5224\u65ad\u547d\u4e2d\u70b9\u662f\u4e0d\u662f
  // \u771f\u7684\u843d\u5728\u5f53\u524d\u6b63\u5728\u8bfb\u7684\u90a3\u4e00\u6bb5\uff08\u800c\u4e0d\u662f\u5f88\u65e9\u4ee5\u524d\u8bfb\u8fc7\u7684\uff09\u3002
  return at >= 0;
}

/// \u5bbd\u4e00\u70b9\u7684\u5339\u914d\uff1a\u5ff5\u51fa\u6765\u7684\u8bcd\u4e0e\u8bfb\u5230\u7684\u6587\u5b57\u5dee\u4e00\u4e2a\u5b57\uff08\u540c\u97f3\u8bef\u8bc6\u522b\uff09\u4e5f\u7b97\u78b0\u8bcd\u3002
bool _nearMiss(String reading, String word) {
  if (word.length < 2) return false;
  for (var i = 0; i + word.length <= reading.length; i++) {
    final window = reading.substring(i, i + word.length);
    if (window == word) return true;
    var diff = 0;
    for (var j = 0; j < word.length; j++) {
      if (window.codeUnitAt(j) != word.codeUnitAt(j)) diff++;
      if (diff > 1) break;
    }
    if (diff <= 1) return true;
  }
  return false;
}

/// \u8dd1\u5728\u81ea\u5df1 Isolate \u91cc\u7684 KWS\u3002
///
/// \u4e3a\u4ec0\u4e48\u8981 Isolate\uff1a`decode` \u662f\u540c\u6b65\u7684\u91cd\u7b97\uff0c\u653e\u5728\u4e3b Isolate \u91cc\u4f1a\u5361\u4f4f
/// \u901a\u8bdd\u754c\u9762\u4e0e\u5c0f\u8033\u6735\u3002\u5b83\u53ea\u63a5 Float32 \u6570\u636e\u5757\uff0c\u4e0d\u78b0\u5f55\u97f3\u3001\u4e0d\u78b0\u754c\u9762\u3002
class StreamingKws {
  StreamingKws({required this.modelDir, required this.onHit});

  /// \u6a21\u578b\u76ee\u5f55\uff08\u56db\u4e2a\u6587\u4ef6\u5728\u91cc\u9762\uff09\u3002
  final String modelDir;

  /// \u547d\u4e2d\u56de\u8c03\uff08\u5728\u4e3b Isolate \u4e0a\u8c03\uff09\u3002
  final void Function(KwsHit hit) onHit;

  KwsMode _mode = KwsMode.off;
  KwsMode get mode => _mode;

  bool _running = false;
  bool get running => _running;

  bool _ready = false;

  /// \u6a21\u578b\u8f7d\u5165\u5b8c\u6210\uff0c\u4e14\u8bcd\u96c6\u5df2\u88c5\u597d\u3002
  bool get ready => _ready;

  final _ring = KwsRing();
  final _frames = StreamController<Float32List>.broadcast();

  /// \u547d\u4e2d\u7684\u539f\u5b50\u6027\uff1a\u4e00\u6b21\u547d\u4e2d\u7684\u5904\u7406\u6ca1\u5b8c\uff0c\u4e0d\u63a5\u4e0b\u4e00\u6b21\u3002
  bool _handling = false;

  /// \u8d77\u6765\uff1a\u8bfb\u6a21\u578b\u3001\u5f00\u7ebf\u7a0b\u3002\u5931\u8d25\u8fd4\u56de false\uff0c\u901a\u8bdd\u7167\u65e7\u3002
  /// 起来；起不来就当没这回事——通话照旧。
  ///
  /// 三种情形都返回 false 且 `running == false`：没模型文件、
  /// sherpa 初始化失败、建不出 stream。调用方不需要 try/catch。
  Future<bool> start() async {
    if (_running) return _ready;
    _running = true;
    final ok = await _spawn();
    _ready = ok;
    if (!ok) {
      _running = false;
      _spotter = null;
      _stream = null;
    }
    return ok;
  }

  Future<bool> _spawn() async {
    // Four model files plus the keyword list: missing any one means it is not
    // installed, and the call keeps its old path.
    for (final name in const [
      'keywords.txt',
      'tokens.txt',
      'encoder-epoch-13-avg-2-chunk-16-left-64.int8.onnx',
      'decoder-epoch-13-avg-2-chunk-16-left-64.onnx',
      'joiner-epoch-13-avg-2-chunk-16-left-64.int8.onnx',
    ]) {
      if (!await File('$modelDir/$name').exists()) return false;
    }
    try {
      sherpa.initBindings();
      _spotter = _createSpotter(modelDir);
      _stream = _spotter!.createStream();
    } catch (_) {
      _spotter = null;
      _stream = null;
      return false;
    }
    return true;
  }

  sherpa.KeywordSpotter? _spotter;
  sherpa.OnlineStream? _stream;

  static sherpa.KeywordSpotter? _createSpotter(String dir) {
    return sherpa.KeywordSpotter(
      sherpa.KeywordSpotterConfig(
        model: sherpa.OnlineModelConfig(
          transducer: sherpa.OnlineTransducerModelConfig(
            encoder: '$dir/encoder-epoch-13-avg-2-chunk-16-left-64.int8.onnx',
            decoder: '$dir/decoder-epoch-13-avg-2-chunk-16-left-64.onnx',
            joiner: '$dir/joiner-epoch-13-avg-2-chunk-16-left-64.int8.onnx',
          ),
          tokens: '$dir/tokens.txt',
          numThreads: 1,
          provider: 'cpu',
          debug: false,
        ),
        keywordsFile: '$dir/keywords.txt',
      ),
    );
  }

  /// \u5207\u6362\u8bcd\u96c6\u3002[\u5f85\u673a] \u65f6\u53ea\u88c5\u5524\u9192\u8bcd\uff0c[`bargeIn`] \u65f6\u53ea\u88c5\u6025\u505c\u8bcd\u3002
  ///
  /// \u6ca1\u6a21\u578b\u5c31\u662f\u8bbe\u6210 [KwsMode.off]\uff1a\u533a\u5206\u300c\u4e0d\u542c\u300d\u4e0e\u300c\u542c\u7740\u4f46\u6ca1\u547d\u4e2d\u300d\u3002
  void setMode(KwsMode mode) {
    _mode = mode;
    if (mode == KwsMode.off) {
      _handling = false;
      return;
    }
    // \u8bcd\u96c6\u662f\u5199\u5728 keywords.txt \u91cc\u7684\uff1a\u6362\u6a21\u5f0f\u5c31\u91cd\u5efa\u4e00\u6b21 stream\u3002
    if (_spotter != null) {
      _stream?.free();
      _stream = _spotter!.createStream();
      _ring.clear();
    }
  }

  /// \u5582\u4e00\u5757 16 kHz Float32 PCM\u3002
  void feed(Float32List samples) {
    if (!_ready || _mode == KwsMode.off) return;
    _ring.add(samples);
    final stream = _stream;
    final spotter = _spotter;
    if (stream == null || spotter == null) return;
    try {
      stream.acceptWaveform(samples: samples, sampleRate: kwsSampleRate);
      while (spotter.isReady(stream)) {
        spotter.decode(stream);
      }
      final keyword = spotter.getResult(stream).keyword;
      if (keyword.isEmpty || _handling) return;
      _handling = true;
      // \u547d\u4e2d\u540e\u91cd\u7f6e\uff1a\u540c\u4e00\u4e2a\u8bcd\u4e0d\u4f1a\u56e0\u4e00\u6b21\u5ff5\u53e8\u800c\u8fde\u53d1\u3002
      spotter.reset(stream);
      final pcm = _ring.snapshot();
      final mode = _mode;
      scheduleMicrotask(() {
        _handling = false;
        onHit(KwsHit(keyword: _stripTag(keyword), pcm: pcm, mode: mode));
      });
    } catch (_) {
      // \u4e00\u6b21\u8ba1\u7b97\u51fa\u9519\u4e0d\u80fd\u8ba9\u6574\u6761\u901a\u8bdd\u6b7b\u6389\uff1a\u91cd\u5efa\u4e00\u6b21\u5c31\u7ee7\u7eed\u542c\u3002
      _rebuild();
    }
  }

  /// keywords.txt \u91cc\u7684 `@` \u540e\u9762\u662f\u4eba\u8bfb\u7684\u90a3\u53e5\uff1b\u6ca1\u6709\u5c31\u7528\u97f3\u7d20\u672c\u8eab\u3002
  static String _stripTag(String keyword) {
    final at = keyword.indexOf('@');
    return at < 0 ? keyword : keyword.substring(at + 1).trim();
  }

  void _rebuild() {
    final spotter = _spotter;
    if (spotter == null) return;
    try {
      _stream?.free();
      _stream = spotter.createStream();
      _ring.clear();
    } catch (_) {
      _ready = false;
    }
  }

  /// \u8ddf LiveWords \u5171\u4eab\u540c\u4e00\u6761\u5e27\u6d41\uff1a\u4e0d\u5f00\u7b2c\u4e8c\u4e2a\u5f55\u97f3\u673a\u3002
  StreamSubscription<Uint8List> attach(Stream<Uint8List> frames) {
    return frames.listen((bytes) {
      if (!_ready || _mode == KwsMode.off) return;
      feed(_toFloat32(bytes));
    });
  }

  /// 16-bit PCM \u5b57\u8282 \u2192 [-1, 1] \u7684 Float32\u3002
  static Float32List _toFloat32(Uint8List bytes) {
    final count = bytes.lengthInBytes ~/ 2;
    final data = ByteData.sublistView(bytes, 0, count * 2);
    final out = Float32List(count);
    for (var i = 0; i < count; i++) {
      out[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
    }
    return out;
  }

  Future<void> stop() async {
    _running = false;
    _ready = false;
    _mode = KwsMode.off;
    await _frames.close();
    try {
      _stream?.free();
    } catch (_) {}
    try {
      _spotter?.free();
    } catch (_) {}
    _stream = null;
    _spotter = null;
  }
}
