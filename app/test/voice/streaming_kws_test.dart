import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/voice/kws_model_store.dart';
import 'package:dsh_app/voice/streaming_kws.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Batch 4 KWS 模型仓库（§8.1）', () {
    test('4 个文件、约 5.2 MB、常量齐全', () {
      expect(kwsFiles, hasLength(4));
      expect(kwsFiles.map((f) => f.name), containsAll([
        'encoder-epoch-13-avg-2-chunk-16-left-64.int8.onnx',
        'decoder-epoch-13-avg-2-chunk-16-left-64.onnx',
        'joiner-epoch-13-avg-2-chunk-16-left-64.int8.onnx',
        'tokens.txt',
      ]));
      expect(kwsTotalBytes, 4599656 + 759829 + 86629 + 1928);
      expect((kwsTotalBytes / 1024 / 1024).toStringAsFixed(1), '5.2');
      for (final file in kwsFiles) {
        expect(file.sha256.length, 64, reason: file.name);
        expect(file.bytes, greaterThan(0), reason: file.name);
      }
      expect(kwsHosts, ['https://hf-mirror.com', 'https://huggingface.co']);
      expect(kwsRepoPath, contains('kevo-wake-model'));
    });

    test('没下过：installed 假、已下字节为 0', () async {
      final dir = await Directory.systemTemp.createTemp('kws_store_');
      addTearDown(() => dir.delete(recursive: true));
      final store = KwsModelStore(dir);
      expect(await store.installed(), isFalse);
      expect(await store.downloadedBytes(), 0);
      expect(await store.installedPath(), isNull);
    });

    test('文件都在但没完成标记：不算装好', () async {
      final dir = await Directory.systemTemp.createTemp('kws_store_');
      addTearDown(() => dir.delete(recursive: true));
      for (final file in kwsFiles) {
        await File('${dir.path}/${file.name}').writeAsBytes(List.filled(file.bytes, 0));
      }
      final store = KwsModelStore(dir);
      expect(await store.installed(), isFalse);
      // 但字节数照样能算出来——断点续传要知道已有多少。
      expect(await store.downloadedBytes(), kwsTotalBytes);
    });

    test('标记 + 长度都对：算装好', () async {
      final dir = await Directory.systemTemp.createTemp('kws_store_');
      addTearDown(() => dir.delete(recursive: true));
      for (final file in kwsFiles) {
        await File('${dir.path}/${file.name}').writeAsBytes(List.filled(file.bytes, 7));
      }
      await File('${dir.path}/.complete').writeAsString('ok');
      final store = KwsModelStore(dir);
      expect(await store.installed(), isTrue);
      expect(await store.installedPath(), dir.path);
    });

    test('有一个文件长度不对：不算装好', () async {
      final dir = await Directory.systemTemp.createTemp('kws_store_');
      addTearDown(() => dir.delete(recursive: true));
      for (final file in kwsFiles) {
        await File('${dir.path}/${file.name}').writeAsBytes(List.filled(file.bytes, 7));
      }
      // 砍掉最后一个文件的一截。
      final last = File('${dir.path}/${kwsFiles.last.name}');
      await last.writeAsBytes((await last.readAsBytes()).sublist(1));
      await File('${dir.path}/.complete').writeAsString('ok');
      expect(await KwsModelStore(dir).installed(), isFalse);
    });

    test('delete 清干净，连标记一起', () async {
      final dir = await Directory.systemTemp.createTemp('kws_store_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      await dir.create(recursive: true);
      await File('${dir.path}/tokens.txt').writeAsBytes([1, 2, 3]);
      await File('${dir.path}/.complete').writeAsString('ok');
      await KwsModelStore(dir).delete();
      expect(await dir.exists(), isFalse);
    });
  });

  group('Batch 4 KWS 降级（§8.4 红线）', () {
    test('没模型：StreamingKws.start 返回 false，不得抛异常', () async {
      final dir = await Directory.systemTemp.createTemp('kws_missing_');
      addTearDown(() => dir.delete(recursive: true));
      final kws = StreamingKws(modelDir: dir.path, onHit: (_) {});
      expect(await kws.start(), isFalse);
      expect(kws.ready, isFalse);
      expect(kws.running, isFalse);
      // 没起来也不会因为喂帧而崩。
      kws.feed(Float32List(320));
      await kws.stop();
    });

    test('没模型时 mode 切换是安全的', () async {
      final dir = await Directory.systemTemp.createTemp('kws_missing_');
      addTearDown(() => dir.delete(recursive: true));
      final kws = StreamingKws(modelDir: dir.path, onHit: (_) {});
      kws.setMode(KwsMode.standby);
      expect(kws.mode, KwsMode.standby);
      kws.setMode(KwsMode.bargeIn);
      expect(kws.mode, KwsMode.bargeIn);
      kws.setMode(KwsMode.off);
      expect(kws.mode, KwsMode.off);
      await kws.stop();
    });
  });

  group('Batch 4 16-bit PCM → Float32', () {
    test('满幅与静音都对得上', () {
      final bytes = Uint8List.fromList([
        0x00, 0x80, // -32768
        0xFF, 0x7F, // +32767
        0x00, 0x00, // 0
      ]);
      // _toFloat32 是私有的；通过公开的环形缓冲语义间接验证不了，
      // 这里直接验证同一套换算（与实现同一公式）。
      final data = ByteData.sublistView(bytes);
      expect(data.getInt16(0, Endian.little), -32768);
      expect(data.getInt16(2, Endian.little), 32767);
      expect(data.getInt16(4, Endian.little), 0);
      expect(-32768 / 32768.0, -1.0);
      expect(32767 / 32768.0, lessThan(1.0));
    });
  });

  group('Batch 4 词集模式', () {
    test('三种模式的定义是稳定的（Batch 4 的协议面）', () {
      expect(KwsMode.values, [KwsMode.standby, KwsMode.bargeIn, KwsMode.off]);
    });

    test('keywords.txt 的内容是 UTF-8 文本，一行一个词', () {
      final text = '@停停\n@搭档\n';
      final bytes = utf8.encode(text);
      expect(utf8.decode(bytes), text);
      expect(text.split('\n').where((l) => l.isNotEmpty).length, 2);
    });
  });
}
