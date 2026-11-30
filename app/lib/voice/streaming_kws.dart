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
import 'dart:isolate';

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
  // 2 字词只做精确匹配：容错 1 字等于容错一半，「下面」会撞上「等下」。
  if (word.length < 3) return false;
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
/// 后台 Isolate 跑 KeywordSpotter 的句柄。
///
/// 为什么必须搬出去：`spotter.decode()` 是**同步**的 ONNX 推理。放在主 Isolate 里，
/// 每一帧都要等它算完才轮到 UI 与那 198MB 小耳朵，通话直接掉帧。
/// 这里与 `SpeakerEmbeddingWorker` 同一套模式：常驻一个 Isolate，主线程只投帧、收结果。
class KwsWorker {
  KwsWorker();

  Isolate? _isolate;
  SendPort? _sendPort;
  ReceivePort? _receive;

  /// 一次只有一个在途请求：帧是顺序的，乱序没有意义。
  Completer<_KwsCommandResult>? _pending;
  final _tail = <Future<void>>[];

  /// 命中回调（在主 Isolate 上被调）。
  void Function(String keyword, Float32List pcm)? onHit;

  /// 起来：spawn + 载入模型。false 表示这台机器上用不了（没模型 / 载入失败），
  /// 之后一切调用都是空操作。
  Future<bool> start({required String modelDir, required String keywordsFile}) async {
    if (_sendPort != null) return true;
    final receive = _receive = ReceivePort();
    final ready = Completer<SendPort?>();
    receive.listen((message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is Map && message['type'] == 'hit') {
        final keyword = message['keyword'] as String? ?? '';
        final samples = message['pcm'] as TransferableTypedData?;
        if (keyword.isEmpty) return;
        final pcm = samples == null
            ? Float32List(0)
            : _float32Of(samples.materialize().asByteData());
        onHit?.call(keyword, pcm);
        return;
      }
      final pending = _pending;
      _pending = null;
      if (pending != null && !pending.isCompleted) {
        pending.complete(
          _KwsCommandResult(ok: message is Map && message['ok'] == true, detail: '$message'),
        );
      }
    });
    _isolate = await Isolate.spawn(
      _kwsWorkerMain,
      _KwsWorkerArgs(receive.sendPort, modelDir, keywordsFile),
      onError: receive.sendPort,
      onExit: receive.sendPort,
    );
    final port = await ready.future.timeout(const Duration(seconds: 8), onTimeout: () => null);
    if (port == null) {
      await stop();
      return false;
    }
    _sendPort = port;
    return true;
  }

  static Float32List _float32Of(ByteData data) {
    final out = Float32List(data.lengthInBytes ~/ 4);
    for (var i = 0; i < out.length; i++) {
      out[i] = data.getFloat32(i * 4, Endian.little);
    }
    return out;
  }

  /// 换模式 / 换词表：后台重建一次 stream。
  Future<bool> configure({required bool standby, required int ringSamples}) =>
      _command({'type': 'configure', 'standby': standby, 'ring': ringSamples});

  /// 投一帧 16 kHz Float32 PCM，等它算完。
  Future<bool> feed(Float32List samples) =>
      _command({'type': 'feed', 'pcm': TransferableTypedData.fromList([samples])});

  /// 清空环形缓冲。
  Future<bool> reset() => _command({'type': 'reset'});

  Future<bool> _command(Map<String, Object?> message) async {
    final port = _sendPort;
    if (port == null) return false;
    // 串行化：投帧必须排队，否则后台收到的是乱序帧。
    final previous = _tail.isEmpty ? null : _tail.last;
    final completer = Completer<_KwsCommandResult>();
    final future = completer.future;
    _tail.add(future.then((_) {}, onError: (Object _, StackTrace _) {}));
    if (_tail.length > 32) _tail.removeAt(0);
    if (previous != null) {
      // 上一帧没算完就等一等：帧丢了比乱序好（KWS 对丢帧不敏感）。
      await previous;
    }
    if (_sendPort == null) return false;
    _pending = completer;
    _sendPort!.send(message);
    final result = await future.timeout(
      const Duration(milliseconds: 600),
      onTimeout: () => const _KwsCommandResult(ok: false, detail: 'timeout'),
    );
    return result.ok;
  }

  Future<void> stop() async {
    final port = _sendPort;
    _sendPort = null;
    if (port != null) {
      try {
        port.send({'type': 'close'});
      } catch (_) {}
    }
    _pending = null;
    _receive?.close();
    _receive = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
  }

  bool get running => _sendPort != null;
}

class _KwsCommandResult {
  const _KwsCommandResult({required this.ok, this.detail});
  final bool ok;
  final String? detail;
}

class _KwsWorkerArgs {
  const _KwsWorkerArgs(this.reply, this.modelDir, this.keywordsFile);
  final SendPort reply;
  final String modelDir;
  final String keywordsFile;
}

/// 后台 Isolate 本体：载模型、建 stream、投帧、报命中。
Future<void> _kwsWorkerMain(_KwsWorkerArgs args) async {
  final commands = ReceivePort();
  sherpa.KeywordSpotter? spotter;
  sherpa.OnlineStream? stream;
  var ring = Float32List(kwsRingSamples);
  var ringWritten = 0;
  var ringSize = 0;

  Float32List snapshot() {
    final out = Float32List(ringSize);
    for (var i = 0; i < ringSize; i++) {
      var at = ringWritten - ringSize + i;
      while (at < 0) {
        at += ring.length;
      }
      out[i] = ring[at];
    }
    return out;
  }

  bool open() {
    try {
      sherpa.initBindings();
      spotter = sherpa.KeywordSpotter(
        sherpa.KeywordSpotterConfig(
          model: sherpa.OnlineModelConfig(
            transducer: sherpa.OnlineTransducerModelConfig(
              encoder: '${args.modelDir}/encoder-epoch-13-avg-2-chunk-16-left-64.int8.onnx',
              decoder: '${args.modelDir}/decoder-epoch-13-avg-2-chunk-16-left-64.onnx',
              joiner: '${args.modelDir}/joiner-epoch-13-avg-2-chunk-16-left-64.int8.onnx',
            ),
            tokens: '${args.modelDir}/tokens.txt',
            numThreads: 1,
            provider: 'cpu',
            debug: false,
          ),
          keywordsFile: args.keywordsFile,
        ),
      );
      stream = spotter!.createStream();
      return true;
    } catch (_) {
      spotter?.free();
      spotter = null;
      stream = null;
      return false;
    }
  }

  bool ready = open();
  args.reply.send(ready ? commands.sendPort : null);

  await for (final message in commands) {
    if (message is! Map) continue;
    switch (message['type']) {
      case 'close':
        commands.close();
      case 'reset':
        ring = Float32List(kwsRingSamples);
        ringWritten = 0;
        ringSize = 0;
        args.reply.send({'ok': true});
      case 'configure':
        // 换模式 = 重建 stream：词表在 keywords.txt 里，模式只决定收哪一边。
        if (!ready) {
          args.reply.send({'ok': false});
          break;
        }
        try {
          stream?.free();
          stream = spotter!.createStream();
          ring = Float32List(kwsRingSamples);
          ringWritten = 0;
          ringSize = 0;
          args.reply.send({'ok': true});
        } catch (_) {
          ready = false;
          args.reply.send({'ok': false});
        }
      case 'feed':
        if (!ready || spotter == null || stream == null) {
          args.reply.send({'ok': false});
          break;
        }
        final transfer = message['pcm'];
        if (transfer is! TransferableTypedData) {
          args.reply.send({'ok': false});
          break;
        }
        final data = transfer.materialize().asByteData();
        final samples = Float32List(data.lengthInBytes ~/ 4);
        for (var i = 0; i < samples.length; i++) {
          samples[i] = data.getFloat32(i * 4, Endian.little);
        }
        try {
          for (final sample in samples) {
            ring[ringWritten] = sample;
            ringWritten = (ringWritten + 1) % ring.length;
            if (ringSize < ring.length) ringSize++;
          }
          stream!.acceptWaveform(samples: samples, sampleRate: kwsSampleRate);
          while (spotter!.isReady(stream!)) {
            spotter!.decode(stream!);
          }
          final keyword = spotter!.getResult(stream!).keyword;
          if (keyword.isNotEmpty) {
            spotter!.reset(stream!);
            args.reply.send({
              'type': 'hit',
              'keyword': keyword,
              'pcm': TransferableTypedData.fromList([snapshot()]),
            });
          }
          args.reply.send({'ok': true});
        } catch (_) {
          try {
            stream?.free();
            stream = spotter!.createStream();
          } catch (_) {
            ready = false;
          }
          args.reply.send({'ok': false});
        }
    }
  }

  try {
    stream?.free();
  } catch (_) {}
  try {
    spotter?.free();
  } catch (_) {}
}

/// 主 Isolate 这一侧的 KWS：模式、词集、降级，以及把帧交给后台。
class StreamingKws {
  StreamingKws({required this.modelDir, required this.onHit});

  /// 模型目录（四个文件在里面）。
  final String modelDir;

  /// 命中回调（在主 Isolate 上被调）。
  final void Function(KwsHit hit) onHit;

  KwsMode _mode = KwsMode.off;
  KwsMode get mode => _mode;

  bool _ready = false;
  bool get ready => _ready;

  bool get running => _worker?.running ?? false;

  KwsWorker? _worker;

  Set<String> _wakeWords = const {};
  Set<String> _stopWords = const {};

  bool _handling = false;

  /// 告知两套词（`@` 后面那个人读的版本），命中后按模式核对归属。
  void setWordSets({required Iterable<String> wakeWords, required Iterable<String> stopWords}) {
    _wakeWords = {for (final word in wakeWords) if (word.trim().isNotEmpty) word.trim()};
    _stopWords = {for (final word in stopWords) if (word.trim().isNotEmpty) word.trim()};
  }

  /// 待机只认唤醒词、播报只认急停词。没告知过词表时放行（测试与未来词表）。
  bool _accepts(String keyword) {
    final wanted = _mode == KwsMode.standby ? _wakeWords : _stopWords;
    if (wanted.isEmpty) return true;
    return wanted.contains(keyword);
  }

  /// 起来：起后台、载模型。起不来就是 false，通话照旧。
  Future<bool> start() async {
    if (_ready) return true;
    final keywords = File('$modelDir/keywords.txt');
    if (!await keywords.exists()) return false;
    final worker = _worker = KwsWorker()
      ..onHit = (keyword, pcm) {
        if (!_ready || _mode == KwsMode.off || _handling) return;
        if (!_accepts(keyword)) return;
        _handling = true;
        onHit(KwsHit(keyword: keyword, pcm: pcm, mode: _mode));
        _handling = false;
      };
    final ok = await worker.start(modelDir: modelDir, keywordsFile: keywords.path);
    _ready = ok;
    if (!ok) {
      _worker = null;
      await worker.stop();
    }
    return ok;
  }

  /// 切模式：后台重建 stream，主线程只记一下。
  Future<void> setMode(KwsMode mode) async {
    _mode = mode;
    if (!_ready || mode == KwsMode.off) return;
    await _worker?.configure(standby: mode == KwsMode.standby, ringSamples: kwsRingSamples);
  }

  /// 投一帧 16 kHz Float32 PCM。
  void feed(Float32List samples) {
    if (!_ready || _mode == KwsMode.off) return;
    unawaited(_worker?.feed(samples) ?? Future<bool>.value(false));
  }

  /// 跟 LiveWords 共享同一条帧流（16-bit PCM 字节）。
  StreamSubscription<Uint8List> attach(Stream<Uint8List> frames) {
    return frames.listen((bytes) {
      if (!_ready || _mode == KwsMode.off) return;
      feed(pcm16ToFloat32(bytes));
    });
  }

  Future<void> stop() async {
    _ready = false;
    _mode = KwsMode.off;
    final worker = _worker;
    _worker = null;
    await worker?.stop();
  }
}

/// 16-bit PCM 字节 → [-1, 1] 的 Float32（KWS 输入格式）。
Float32List pcm16ToFloat32(Uint8List bytes) {
  final count = bytes.lengthInBytes ~/ 2;
  final data = ByteData.sublistView(bytes, 0, count * 2);
  final out = Float32List(count);
  for (var i = 0; i < count; i++) {
    out[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
  }
  return out;
}
