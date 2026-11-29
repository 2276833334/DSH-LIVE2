import 'dart:io';

import 'package:dsh_app/voice/voice_hotwords.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('voice_hotwords', () {
    test('parseTokensFile extracts tokens and filterHotwordsForTokens drops unsupported or non-CJK', () {
      final tokens = parseTokensFile('''
<blk> 0
别 1
念 2
了 3
夸 4
克 5
''');
      expect(tokens, containsAll(['<blk>', '别', '念', '了', '夸', '克']));

      final filtered = filterHotwordsForTokens(
        const [
          (phrase: '别念了', score: 2.5),
          (phrase: '夸克', score: 2.0),
          (phrase: '夸克', score: 3.0), // duplicate
          (phrase: 'Chrome', score: 2.0), // ASCII filtered out for cjkchar
          (phrase: '未知词', score: 2.0), // missing from tokens
        ],
        tokens,
      );
      expect(filtered, [
        (phrase: '别念了', score: 2.5),
        (phrase: '夸克', score: 2.0),
      ]);
    });

    test('ensureHotwordsFile writes cjkchar hotwords_v1.txt and stays idempotent', () async {
      final dir = await Directory.systemTemp.createTemp('hotwords-test-');
      addTearDown(() => dir.delete(recursive: true));
      final tokensFile = File('${dir.path}/tokens.txt');
      await tokensFile.writeAsString('别 1\n念 2\n了 3\n夸 4\n克 5\n');

      final firstPath = await ensureHotwordsFile(modelDir: dir.path, tokensPath: tokensFile.path);
      expect(firstPath, isNotNull);
      final hotwordsFile = File(firstPath!);
      expect(await hotwordsFile.exists(), isTrue);
      final content = await hotwordsFile.readAsString();
      expect(content, contains('别念了 :2.5\n'));
      expect(content, contains('夸克 :2.0\n'));

      final modifiedBefore = await hotwordsFile.lastModified();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final secondPath = await ensureHotwordsFile(modelDir: dir.path, tokensPath: tokensFile.path);
      expect(secondPath, firstPath);
      expect(await hotwordsFile.lastModified(), modifiedBefore);
    });
  });
}
