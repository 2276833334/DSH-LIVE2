import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

enum SpeakerModelDownloadPhase { downloading, verifying }

class SpeakerModelDownloadProgress {
  const SpeakerModelDownloadProgress(this.phase, this.doneBytes, this.totalBytes);

  final SpeakerModelDownloadPhase phase;
  final int doneBytes;
  final int totalBytes;
}

class SpeakerModelDownloadCancelled implements Exception {}

const speakerModelDefaultFileName = '3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx';
const speakerModelDefaultBytes = 28281139;
const speakerModelDefaultSha256 = 'e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25';
const speakerModelDefaultRepo = 'csukuangfj/speaker-embedding-models';

/// Resumable, SHA-256 verified store for the local 3D-Speaker ONNX model (~27 MB).
class SpeakerModelStore {
  SpeakerModelStore(
    this.directory, {
    this.hosts = const ['https://hf-mirror.com', 'https://huggingface.co'],
    this.repository = speakerModelDefaultRepo,
    this.fileName = speakerModelDefaultFileName,
    this.expectedBytes = speakerModelDefaultBytes,
    this.expectedSha256 = speakerModelDefaultSha256,
  });

  final Directory directory;
  final List<String> hosts;
  final String repository;
  final String fileName;
  final int expectedBytes;
  final String expectedSha256;

  Future<String>? _running;
  Future<void>? _deleting;
  HttpClient? _client;
  bool _cancelled = false;

  File get _file => File('${directory.path}/$fileName');
  File get _part => File('${directory.path}/$fileName.part');

  Uri url(String host) => Uri.parse('$host/$repository/resolve/main/$fileName');

  Future<String?> installed() async {
    final local = _file;
    if (!await local.exists()) return null;
    if (await local.length() != expectedBytes) return null;
    return local.path;
  }

  Future<int> downloadedBytes() async {
    if (await _file.exists()) return await _file.length();
    if (await _part.exists()) return await _part.length();
    return 0;
  }

  Future<String> download({void Function(SpeakerModelDownloadProgress)? onProgress}) {
    final deleting = _deleting;
    if (deleting != null) return deleting.then((_) => download(onProgress: onProgress));
    final running = _running;
    if (running != null) return running;
    _cancelled = false;
    late final Future<String> run;
    run = _download(onProgress).whenComplete(() {
      if (identical(_running, run)) _running = null;
    });
    _running = run;
    return run;
  }

  Future<void> cancel() async {
    _cancelled = true;
    _client?.close(force: true);
    try {
      await _running;
    } catch (_) {}
  }

  Future<void> delete() {
    final deleting = _deleting;
    if (deleting != null) return deleting;
    late final Future<void> run;
    run =
        (() async {
          await cancel();
          if (await _file.exists()) await _file.delete();
          if (await _part.exists()) await _part.delete();
        })().whenComplete(() {
          if (identical(_deleting, run)) _deleting = null;
        });
    _deleting = run;
    return run;
  }

  void _checkCancelled() {
    if (_cancelled) throw SpeakerModelDownloadCancelled();
  }

  Future<String> _download(void Function(SpeakerModelDownloadProgress)? progress) async {
    try {
      await directory.create(recursive: true);
      final local = _file;
      if (!await local.exists() || await local.length() != expectedBytes) {
        await _fetchFromHosts(progress);
        _checkCancelled();
        progress?.call(
          SpeakerModelDownloadProgress(SpeakerModelDownloadPhase.verifying, expectedBytes, expectedBytes),
        );
        final partPath = _part.path;
        final digest = await Isolate.run(() async => (await sha256.bind(File(partPath).openRead()).first).toString());
        _checkCancelled();
        if (digest != expectedSha256) {
          await _part.delete();
          throw FormatException('Speaker model checksum mismatch: $fileName');
        }
        await _part.rename(local.path);
      }
      return local.path;
    } catch (_) {
      if (_cancelled) throw SpeakerModelDownloadCancelled();
      rethrow;
    }
  }

  Future<void> _fetchFromHosts(void Function(SpeakerModelDownloadProgress)? progress) async {
    Object? failure;
    for (final host in hosts) {
      try {
        await _fetch(url(host), progress);
        return;
      } catch (error) {
        if (_cancelled) rethrow;
        failure = error;
      }
    }
    throw failure!;
  }

  Future<void> _fetch(Uri uri, void Function(SpeakerModelDownloadProgress)? progress) async {
    final part = _part;
    var offset = await part.exists() ? await part.length() : 0;
    if (offset > expectedBytes) offset = 0;
    if (offset == expectedBytes) return;
    final client = _client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    try {
      final request = await client.getUrl(uri);
      if (offset > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
      final response = await request.close().timeout(const Duration(seconds: 30));
      _checkCancelled();
      if (response.statusCode == HttpStatus.ok) {
        offset = 0;
      } else if (response.statusCode != HttpStatus.partialContent) {
        throw HttpException('HTTP ${response.statusCode}', uri: uri);
      }
      final output = await part.open(mode: offset == 0 ? FileMode.write : FileMode.append);
      var done = offset;
      var tooLong = false;
      var reportedAt = -250;
      final clock = Stopwatch()..start();
      try {
        await for (final bytes in response.timeout(const Duration(seconds: 30))) {
          _checkCancelled();
          if (done + bytes.length > expectedBytes) {
            tooLong = true;
            break;
          }
          await output.writeFrom(bytes);
          done += bytes.length;
          if (clock.elapsedMilliseconds - reportedAt >= 250) {
            reportedAt = clock.elapsedMilliseconds;
            progress?.call(SpeakerModelDownloadProgress(SpeakerModelDownloadPhase.downloading, done, expectedBytes));
          }
        }
      } finally {
        await output.close();
      }
      if (tooLong) {
        await part.delete();
        throw HttpException('Larger than expected: $fileName', uri: uri);
      }
      if (done != expectedBytes) throw HttpException('Incomplete $fileName', uri: uri);
    } finally {
      client.close(force: true);
      if (identical(_client, client)) _client = null;
    }
  }
}
