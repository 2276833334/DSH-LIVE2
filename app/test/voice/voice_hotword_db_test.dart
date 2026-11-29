import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/voice/voice_hotword_db.dart';
import 'package:dsh_app/voice/voice_hotword_learner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('HotwordDatabase', () {
    test('syncInstalledApps updates layer 2 and preserves manual/AI entries', () {
      var db = HotwordDatabase.defaults();
      db = db.addManual(['无极电竞', '温柔翻唱']);
      db = db.syncInstalledApps(['京东', '网易云音乐', '京东']);

      expect(db.entries.any((e) => e.phrase == '京东' && e.source == HotwordSource.installedApp), isTrue);
      expect(db.entries.any((e) => e.phrase == '网易云音乐' && e.source == HotwordSource.installedApp), isTrue);
      expect(db.entries.any((e) => e.phrase == '无极电竞' && e.source == HotwordSource.manual), isTrue);

      // Uninstall 京东, install 哔哩哔哩
      db = db.syncInstalledApps(['网易云音乐', '哔哩哔哩']);
      expect(db.entries.any((e) => e.phrase == '京东'), isFalse);
      expect(db.entries.any((e) => e.phrase == '哔哩哔哩' && e.source == HotwordSource.installedApp), isTrue);
    });

    test('removePhrase blacklists dismissed word so AI cannot re-add it', () {
      var db = HotwordDatabase.defaults();
      db = db.mergeAiLearned(personal: ['无极电竞', '浅粉红']);
      expect(db.entries.any((e) => e.phrase == '浅粉红'), isTrue);

      db = db.removePhrase('浅粉红');
      expect(db.entries.any((e) => e.phrase == '浅粉红'), isFalse);
      expect(db.dismissed, contains('浅粉红'));

      db = db.mergeAiLearned(personal: ['浅粉红', '今天', '可以']);
      expect(db.entries.any((e) => e.phrase == '浅粉红'), isFalse);
      expect(db.entries.any((e) => e.phrase == '今天'), isFalse); // stop word filtered
    });

    test('fastChannelHotwords prioritizes control > personal > app > query and filters by tokens', () {
      var db = HotwordDatabase.defaults();
      db = db.addManual(['无极电竞']);
      db = db.syncInstalledApps(['学习通', 'QQ音乐']);

      final tokens = '别念了无极电竞学习通导航'.runes.map(String.fromCharCode).toSet();
      final fast = db.fastChannelHotwords(tokens, maxCount: 10);

      expect(fast.first.phrase, '别念了');
      expect(fast.first.score, 3.0);
      expect(fast.any((e) => e.phrase == '无极电竞' && e.score == 2.3), isTrue);
      expect(fast.any((e) => e.phrase == '学习通' && e.score == 2.2), isTrue);
      expect(fast.any((e) => e.phrase == 'QQ音乐'), isFalse); // ASCII filtered out for cjkchar
      expect(fast.any((e) => e.phrase == '导航' && e.score == 1.8), isTrue);

      final hint = db.slowGuardHint();
      expect(hint, contains('QQ音乐'));
      expect(hint, contains('无极电竞'));
    });

    test('HotwordDbStore persists and reloads database', () async {
      final dir = await Directory.systemTemp.createTemp('hotword-db-test-');
      addTearDown(() => dir.delete(recursive: true));
      final store = HotwordDbStore(File('${dir.path}/hotword_db_v1.json'));

      var db = HotwordDatabase.defaults();
      db = db.addManual(['无极电竞']);
      db = db.syncInstalledApps(['网易云音乐']);
      await store.save(db);

      final loaded = await store.load();
      expect(loaded.entries.any((e) => e.phrase == '无极电竞' && e.source == HotwordSource.manual), isTrue);
      expect(loaded.entries.any((e) => e.phrase == '网易云音乐' && e.source == HotwordSource.installedApp), isTrue);
    });
  });

  group('voice_hotword_learner', () {
    test('parseHotwordLearnResponse and learnHotwordsWithClientOrKey work via bridge and direct key', () async {
      final parsed = parseHotwordLearnResponse(
        '{"control":["先停一下"],"personal":["无极电竞","温柔翻唱"],"query":["门票"]}',
        source: 'test',
      );
      expect(parsed.control, ['先停一下']);
      expect(parsed.personal, ['无极电竞', '温柔翻唱']);
      expect(parsed.query, ['门票']);

      final client = MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        expect(body['max_tokens'], 320);
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'content': [
                {'type': 'text', 'text': '{"control":[],"personal":["浅粉红"],"query":[]}'},
              ],
            }),
          ),
          200,
        );
      });

      final res = await learnHotwordsWithClientOrKey(
        records: const [
          CallLearningRecord(rawText: '放一首陈粉红', correctedText: '放一首浅粉红', action: 'talk'),
          CallLearningRecord(rawText: '帮我打开QQ音乐', action: 'chat'),
        ],
        installedApps: const ['QQ音乐'],
        existingPersonal: const [],
        rpcCall: null,
        apiKey: 'sk-test',
        httpClient: () => client,
      );
      expect(res.personal, ['浅粉红']);
      expect(res.source, 'direct');
    });
  });
}
