import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/voice/kws_keywords.dart';
import 'package:dsh_app/voice/streaming_kws.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('收尾修复 3：2 字急停词不做模糊匹配（n号 1）', () {
    test('AI 念「下面我来介绍」时喊「等下」不算撞词', () {
      // 这是修复的那条真实 bug：2 字词容错 1 字 = 容错一半，
      // 「下面」会撞上「等下」，AI 一开口就把自己叫停。
      expect(readingCarriesKeyword('下面我来介绍一下这个功能', '等下'), isFalse);
    });

    test('2 字词只做精确子串匹配', () {
      expect(readingCarriesKeyword('请你等一下再说', '等下'), isFalse);
      expect(readingCarriesKeyword('好的，等下我看看', '等下'), isTrue);
      expect(readingCarriesKeyword('先暂停一下', '暂停'), isTrue);
      expect(readingCarriesKeyword('暂时停一下', '暂停'), isFalse);
    });

    test('3 字以上仍允许差一个字（同音误识别还是要能认出来）', () {
      // 「等一下」与「等一下」差一字的窗口：一句里只差一个字。
      expect(readingCarriesKeyword('请稍等一下下', '等一下'), isTrue);
      expect(readingCarriesKeyword('先停一下吧', '停一下'), isTrue);
      // 「停止播报」念成「停止播报」的同音近似形式：差一字仍然认。
      expect(readingCarriesKeyword('先停止播放吧', '停止播报'), isTrue);
      expect(readingCarriesKeyword('我们继续往下讲', '等一下'), isFalse);
    });

    test('单字目标依然一律不算撞词', () {
      expect(readingCarriesKeyword('停一下', '停'), isFalse);
      expect(readingCarriesKeyword('停', '停'), isFalse);
    });

    test('8 个急停词里两个 2 字词都不会被常用句误伤', () {
      const sentences = [
        '下面我来介绍一下这个功能',
        '等一下我看看',
        '暂时停在这里',
        '这次打住不谈了',
        '下面我们继续',
      ];
      for (final sentence in sentences) {
        // 「等下」与「暂停」是那两个字词：绝不能因为差一个字就撞上。
        expect(readingCarriesKeyword(sentence, '等下'), sentence.contains('等下'));
        expect(readingCarriesKeyword(sentence, '暂停'), sentence.contains('暂停'));
      }
    });
  });

  group('收尾修复 1：KWS 模式隔离（n号 2）', () {
    test('StreamingKws 暴露两套词，并按模式核对', () async {
      final dir = await Directory.systemTemp.createTemp('kws_mode_');
      addTearDown(() => dir.delete(recursive: true));
      final kws = StreamingKws(modelDir: dir.path, onHit: (_) {});
      // 没模型：setWordSets 与 setMode 都必须是安全空操作。
      kws.setWordSets(
        wakeWords: const ['搭档', 'ライバル'],
        stopWords: stopKeywords.map((k) => k.text),
      );
      await kws.setMode(KwsMode.standby);
      expect(kws.mode, KwsMode.standby);
      await kws.setMode(KwsMode.bargeIn);
      expect(kws.mode, KwsMode.bargeIn);
      expect(kws.ready, isFalse, reason: '没模型就是没就绪');
      await kws.stop();
    });

    test('两个词集的交集为空：待机与播报不会互相串门', () {
      final wake = {'搭档', 'ライバル'};
      final stop = stopKeywords.map((k) => k.text).toSet();
      expect(wake.intersection(stop), isEmpty);
      // 「停一下」在急停词里，不在唤醒词里。
      expect(stop.contains('停一下'), isTrue);
      expect(wake.contains('停一下'), isFalse);
      // 「搭档」在唤醒词里，不在急停词里。
      expect(wake.contains('搭档'), isTrue);
      expect(stop.contains('搭档'), isFalse);
    });

    test('急停词表里没有唤醒词，唤醒词表里没有急停词', () {
      final stopTexts = stopKeywords.map((k) => k.text).toList();
      for (final word in ['搭档', 'ライバル', 'rival']) {
        expect(stopTexts, isNot(contains(word)));
      }
    });
  });

  group('收尾修复 5：后台 Isolate 的对外契约（n号 5）', () {
    test('没模型时 KwsWorker.start 返回 false，不抛异常', () async {
      final dir = await Directory.systemTemp.createTemp('kws_worker_');
      addTearDown(() => dir.delete(recursive: true));
      final worker = KwsWorker();
      // 目录里没有 keywords.txt：后台会立刻判 false。
      final ok = await worker.start(
        modelDir: dir.path,
        keywordsFile: '${dir.path}/keywords.txt',
      );
      expect(ok, isFalse);
      expect(worker.running, isFalse);
      await worker.stop();
    });

    test('worker 没起来时，各条命令返回 false 而不是抛', () async {
      final worker = KwsWorker();
      expect(await worker.feed(Float32List(320)), isFalse);
      expect(await worker.configure(standby: true, ringSamples: 16000), isFalse);
      expect(await worker.reset(), isFalse);
      await worker.stop();
    });

    test('16-bit PCM 到 Float32 的换算（后台与主线程同一公式）', () {
      final bytes = Uint8List.fromList([
        0x00, 0x80, // -32768
        0xFF, 0x7F, // +32767
        0x00, 0x00, // 0
      ]);
      final out = pcm16ToFloat32(bytes);
      expect(out.length, 3);
      expect(out[0], -1.0);
      expect(out[1], closeTo(1.0, 0.001));
      expect(out[2], 0.0);
      // 奇数长度：末尾那个字节被忽略。
      expect(pcm16ToFloat32(Uint8List.fromList([0, 1, 2])).length, 1);
    });
  });
}
