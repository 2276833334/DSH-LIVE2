import 'dart:typed_data';

import 'package:dsh_app/voice/kws_keywords.dart';
import 'package:dsh_app/voice/streaming_kws.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Batch 4 KWS 关键词编译（§8.2）', () {
    test('8 个内置急停词都在，且没有一个单字「停」', () {
      expect(stopKeywords, hasLength(8));
      final texts = stopKeywords.map((k) => k.text).toList();
      expect(texts, containsAll(['停停', '停一下', '等下', '等一下', '暂停', '打住', '别念了', '停止播报']));
      // 单字「停」不能出现在任何音素行里：它太短，平时说话就会撞上。
      for (final keyword in stopKeywords) {
        expect(keyword.text.length, greaterThan(1), reason: keyword.text);
      }
      expect(texts, isNot(contains('停')));
    });

    test('每个急停词的音素都是真音素，不是汉字本身', () {
      for (final keyword in stopKeywords) {
        expect(keyword.phonemes.trim(), isNotEmpty, reason: keyword.text);
        // 音素里不该再有汉字。
        expect(RegExp(r'[\u4e00-\u9fff]').hasMatch(keyword.phonemes), isFalse, reason: keyword.text);
      }
      // 抽查两个，确认带声调与空格分隔的写法。
      expect(stopKeywords.firstWhere((k) => k.text == '停停').phonemes, 't íng t íng');
      expect(
        stopKeywords.firstWhere((k) => k.text == '停止播报').phonemes,
        't íng zh ǐ b ō b ào',
      );
    });

    test('一行 keywords.txt：音素 + 分数 + 阈值 + @原词', () {
      final line = stopKeywords.first.line();
      expect(line, startsWith('t íng t íng :2.0 #0.25 @停停'));
      // 分数/阈值可调。
      expect(stopKeywords.first.line(score: 1.5, threshold: 0.3), contains(':1.5 #0.3'));
    });

    test('自定义中文词能编译成合法音素行', () {
      expect(compileWord('搭档'), 'd ā d àng');
      expect(compileWord('在呢'), 'z ài n e');
      final keywords = compileKeywords(['搭档']);
      expect(keywords, contains('d ā d àng'));
      expect(keywords, contains('@搭档'));
      expect(keywords.endsWith('\n'), isTrue);
    });

    test('英语唤醒词走 ARPAbet', () {
      expect(compileWord('rival'), 'R AY1 V AH0 L');
      expect(compileWord('ライバル'), 'R AY1 V AH0 L');
      expect(compileKeywords(['rival']), contains('R AY1 V AH0 L'));
    });

    test('日语假名与表外字安静跳过，不报错、不写半行', () {
      expect(compileWord('おやすみ'), isNull);
      expect(compileWord('龘'), isNull);
      final keywords = compileKeywords(['おやすみ', '搭档']);
      expect(keywords, isNot(contains('おやすみ')));
      expect(keywords, contains('搭档'));
      // 全部翻不出来：空字符串，而不是一堆废行。
      expect(compileKeywords(['おやすみ']), isEmpty);
      expect(compileKeywords(const []), isEmpty);
    });

    test('splitCompilable 说清哪些能进 KWS、哪些只能靠声纹', () {
      final split = splitCompilable(['搭档', 'おやすみ', 'rival']);
      expect(split.compiled, ['搭档', 'rival']);
      expect(split.skipped, ['おやすみ']);
    });

    test('keywordsBytes 就是那段文本的 UTF-8', () {
      final bytes = keywordsBytes('@搭档\n');
      expect(bytes, isNotEmpty);
      expect(bytes.length, greaterThan('@搭档'.length));
    });

    test('重复的音素不重复写两行', () {
      final once = compileKeywords(['搭档']);
      final twice = compileKeywords(['搭档', '搭档']);
      expect(twice, once);
    });
  });

  group('Batch 4 环形缓冲（§8.3）', () {
    test('不足容量时按时间顺序给出，且只给已有的', () {
      final ring = KwsRing(capacity: 8);
      ring.add(Float32List.fromList([1, 2, 3]));
      expect(ring.size, 3);
      expect(ring.snapshot(), [1, 2, 3]);
      expect(ring.snapshot(5), [1, 2, 3], reason: '不够就给实际的');
    });

    test('超出容量时只留最近的一段', () {
      final ring = KwsRing(capacity: 4);
      ring.add(Float32List.fromList([1, 2, 3, 4, 5, 6]));
      expect(ring.size, 4);
      expect(ring.snapshot(), [3, 4, 5, 6]);
      expect(ring.snapshot(2), [5, 6]);
    });

    test('clear 之后从头再来', () {
      final ring = KwsRing(capacity: 4)..add(Float32List.fromList([1, 2]));
      ring.clear();
      expect(ring.size, 0);
      expect(ring.snapshot(), isEmpty);
      ring.add(Float32List.fromList([9]));
      expect(ring.snapshot(), [9]);
    });

    test('一秒的容量就是 16000 个样本', () {
      expect(kwsRingSamples, 16000);
      expect(kwsSampleRate, 16000);
    });
  });

  group('Batch 4 台词冲突盾（§8.3 第一关）', () {
    test('正在念的那段里有这个词：判定撞词', () {
      expect(readingCarriesKeyword('你先等一下，我马上说完', '等一下'), isTrue);
      expect(readingCarriesKeyword('好的，先挂啦', '停一下'), isFalse);
    });

    test('差一个字（同音误识别）也算撞词', () {
      expect(readingCarriesKeyword('请稍等一下下', '等一下'), isTrue);
      expect(readingCarriesKeyword('我们继续往下讲', '暂停'), isFalse);
    });

    test('空输入永远不撞词', () {
      expect(readingCarriesKeyword('', '等一下'), isFalse);
      expect(readingCarriesKeyword('随便念念', ''), isFalse);
      expect(readingCarriesKeyword('随便念念', '   '), isFalse);
    });

    test('单字目标不当撞词：太容易命中', () {
      expect(readingCarriesKeyword('停一下', '停'), isFalse);
    });
  });
}
