// \u79bb\u7ebf KWS \u6a21\u578b\u7684\u4e0b\u8f7d\u4e0e\u6821\u9a8c\uff08Batch 4 \u00a78.1\uff09\u3002
//
// \u53ea\u4e0b\u8f7d 4 \u4e2a\u5c0f\u6587\u4ef6\uff08\u7ea6 5.2 MB\uff09\uff0c\u6bcf\u4e2a\u90fd\u5bf9\u4e0a\u5b89\u88c5\u5305\u91cc\u5199\u6b7b\u7684
// \u5b57\u8282\u6570\u4e0e SHA-256\u2014\u2014\u5b83\u4eec\u662f\u672c\u673a\u5b9e\u6d4b\u6821\u9a8c\u8fc7\u7684\u5e38\u91cf\uff0c\u4e0d\u662f\u4f30\u7b97\u3002
//
// \u4e0b\u8f7d\u5931\u8d25\u3001\u6821\u9a8c\u4e0d\u5bf9\u3001\u6587\u4ef6\u4e0d\u5728\uff1a\u90fd\u4e0d\u5f71\u54cd\u901a\u8bdd\u672c\u8eab\u3002
// \u6ca1\u6709 KWS \u65f6\u901a\u8bdd\u81ea\u52a8\u9000\u56de\u5c0f\u8033\u6735\u5feb\u901a\u9053\uff08\u89c1 streaming_kws.dart\uff09\u3002

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// \u4e00\u4e2a\u8981\u4e0b\u7684\u6587\u4ef6\uff1a\u540d\u5b57\u3001\u5b57\u8282\u6570\u3001SHA-256\u3002
@immutable
class KwsFile {
  const KwsFile(this.name, this.bytes, this.sha256);

  final String name;
  final int bytes;
  final String sha256;
}

/// \u4e0b\u8f7d\u6e90\uff1a\u4e3b\u7ad9\u4e0e\u955c\u50cf\uff0c\u6309\u987a\u5e8f\u8bd5\u3002
const kwsHosts = <String>['https://hf-mirror.com', 'https://huggingface.co'];

/// \u4ed3\u5e93\u5185\u7684\u8def\u5f84\u524d\u7f00\u3002
const kwsRepoPath =
    'mwalikokelvo/sherpa-onnx-kws-zipformer-zh-en-3M-2025-12-20/resolve/main/kevo-wake-model';

/// 4 \u4e2a\u6587\u4ef6\uff0c\u7ea6 5.2 MB\u3002\u5b57\u8282\u6570\u4e0e\u6458\u8981\u90fd\u662f\u5b9e\u6d4b\u503c\uff0c\u4e0d\u8981\u6539\u3002
const kwsFiles = <KwsFile>[
  KwsFile(
    'encoder-epoch-13-avg-2-chunk-16-left-64.int8.onnx',
    4599656,
    '408bbd740838c42d5bf6d1c5b80b3c88b616c7860b92d980328b5b068c76ae48',
  ),
  KwsFile(
    'decoder-epoch-13-avg-2-chunk-16-left-64.onnx',
    759829,
    '63a22dd60f40fff082ac3e09afa507f6787da36df76ded2fbe145fa233e22c21',
  ),
  KwsFile(
    'joiner-epoch-13-avg-2-chunk-16-left-64.int8.onnx',
    86629,
    '190d4067b4cc20b72a42a1916e69d92052000fb7051a427ebb1bc72a69207dc1',
  ),
  KwsFile('tokens.txt', 1928, '2d3f32311f9b692b964da3c90e830258d3e78e013cb0c992dbfb15cd5a1a71b0'),
];

/// \u5168\u90e8\u6587\u4ef6\u7684\u603b\u5b57\u8282\u6570\uff08\u754c\u9762\u4e0a\u5199\u300c\u7ea6 5.2 MB\u300d\u7528\u5b83\uff09\u3002
int get kwsTotalBytes => kwsFiles.fold(0, (sum, file) => sum + file.bytes);

/// \u4e0b\u8f7d\u4e0e\u5b58\u50a8\uff1a\u4e00\u4e2a\u76ee\u5f55\u3001\u56db\u4e2a\u6587\u4ef6\u3001\u4e00\u4efd\u5b8c\u6210\u6807\u8bb0\u3002
class KwsModelStore {
  KwsModelStore(this.dir, {this.hosts = kwsHosts});

  final Directory dir;
  final List<String> hosts;

  static const _marker = '.complete';

  /// \u56db\u4e2a\u6587\u4ef6\u90fd\u5728\u4e14\u957f\u5ea6\u5bf9\u5f97\u4e0a\uff0c\u5c31\u7b97\u5b89\u88c5\u597d\u4e86\u3002
 Future<bool> installed() async {
    if (!await File('${dir.path}/$_marker').exists()) return false;
    for (final file in kwsFiles) {
      final target = File('${dir.path}/${file.name}');
      if (!await target.exists()) return false;
      if (await target.length() != file.bytes) return false;
    }
    return true;
  }

  /// \u5df2\u5b89\u88c5\u65f6\u8fd4\u56de\u76ee\u5f55\uff08\u7ed9 sherpa \u7528\uff09\uff0c\u5426\u5219 null\u3002
  Future<String?> installedPath() async => await installed() ? dir.path : null;

  /// \u5df2\u4e0b\u7684\u5b57\u8282\u6570\uff08\u65ad\u70b9\u7eed\u4f20\u7684\u8d77\u70b9\uff09\u3002
  Future<int> downloadedBytes() async {
    var done = 0;
    for (final file in kwsFiles) {
      final target = File('${dir.path}/${file.name}');
      if (!await target.exists()) continue;
      final length = await target.length();
      done += length > file.bytes ? file.bytes : length;
    }
    return done;
  }

  /// \u4e0b\u8f7d\u5168\u90e8\u6587\u4ef6\uff1b\u6bcf\u4e00\u4e2a\u90fd\u8981\u5bf9\u5f97\u4e0a\u624d\u7b97\u6570\u3002\u4efb\u4e00\u5931\u8d25\u4e0d\u5199\u5b8c\u6210\u6807\u8bb0\u3002
  Future<void> download({void Function(int done, int total)? onProgress}) async {
    await dir.create(recursive: true);
    final marker = File('${dir.path}/$_marker');
    if (await marker.exists()) await marker.delete();
    final total = kwsTotalBytes;
    var done = 0;
    for (final file in kwsFiles) {
      final target = File('${dir.path}/${file.name}');
      if (await target.exists() && await target.length() == file.bytes) {
        // \u5df2\u7ecf\u5728\u4e86\uff1a\u6458\u8981\u4e0d\u5bf9\u5c31\u91cd\u4e0b\uff0c\u4e0d\u5f53\u5b83\u5b58\u5728\u3002
        if (await _verify(target, file)) {
          done += file.bytes;
          onProgress?.call(done, total);
          continue;
        }
        await target.delete();
      }
      await _fetch(file, target, onProgress: (got) => onProgress?.call(done + got, total));
      done += file.bytes;
      onProgress?.call(done, total);
    }
    await marker.writeAsString(DateTime.now().toIso8601String(), flush: true);
  }

  /// \u5220\u6389\u5168\u90e8\uff0c\u5305\u62ec\u6807\u8bb0\u3002
  Future<void> delete() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  /// \u4e00\u4e2a\u6587\u4ef6\uff1a\u6309\u955c\u50cf\u987a\u5e8f\u8bd5\uff0c\u6bcf\u6b21\u90fd\u5148\u6821\u9a8c\u3002
  Future<void> _fetch(
    KwsFile file,
    File target, {
    void Function(int got)? onProgress,
  }) async {
    final part = File('${target.path}.part');
    Object? last;
    for (final host in hosts) {
      final uri = Uri.parse('$host/$kwsRepoPath/${file.name}');
      try {
        // \u65ad\u70b9\u7eed\u4f20\uff1a\u5df2\u6709 .part \u5c31\u4ece\u5b83\u7684\u957f\u5ea6\u5f00\u59cb\u8981\u3002
        final have = await part.exists() ? await part.length() : 0;
        if (have > file.bytes) {
          await part.delete();
        }
        final start = await part.exists() ? await part.length() : 0;
        final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
        try {
          final request = await client.getUrl(uri);
          if (start > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-');
          final response = await request.close();
          if (response.statusCode != 200 && response.statusCode != 206) {
            throw HttpException('HTTP ${response.statusCode}', uri: uri);
          }
          final sink = part.openWrite(
            mode: response.statusCode == 206 ? FileMode.append : FileMode.write,
          );
          var got = start;
          try {
            await for (final chunk in response) {
              sink.add(chunk);
              got += chunk.length;
              onProgress?.call(got);
            }
          } finally {
            await sink.flush();
            await sink.close();
          }
          if (await part.length() != file.bytes) {
            throw HttpException('\u957f\u5ea6\u4e0d\u5bf9\uff1a${await part.length()} != ${file.bytes}', uri: uri);
          }
          if (!await _verify(part, file)) {
            throw HttpException('\u6458\u8981\u4e0d\u5bf9', uri: uri);
          }
          await part.rename(target.path);
          return;
        } finally {
          client.close(force: true);
        }
      } catch (error) {
        last = error;
        onProgress?.call(0);
        continue;
      }
    }
    throw KwsDownloadFailed('${file.name}\uff1a$last');
  }

  /// SHA-256 \u5728 Isolate \u91cc\u7b97\uff1a5 MB \u4e0d\u5927\uff0c\u4f46\u4e0d\u8be5\u5360\u7740 UI \u7ebf\u7a0b\u3002
  static Future<bool> _verify(File file, KwsFile expected) async {
    if (await file.length() != expected.bytes) return false;
    final bytes = await file.readAsBytes();
    final digest = await Isolate.run(() => sha256.convert(bytes).toString());
    return digest == expected.sha256;
  }
}

/// \u4e0b\u8f7d\u5931\u8d25\uff08\u5e26\u539f\u56e0\uff09\u3002
class KwsDownloadFailed implements Exception {
  const KwsDownloadFailed(this.message);

  final String message;

  @override
  String toString() => message;
}

/// \u5b89\u88c5\u5728\u54ea\uff1a\u5e94\u7528\u652f\u6301\u76ee\u5f55\u4e0b\u7684 kws \u5b50\u76ee\u5f55\u3002
Future<KwsModelStore> kwsModelStore() async {
  final support = await getApplicationSupportDirectory();
  return KwsModelStore(Directory('${support.path}/voice/kws'));
}
