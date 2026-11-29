import 'dart:convert';
import 'dart:io';

enum HotwordLayer { control, app, personal, query }

enum HotwordSource { builtin, installedApp, manual, aiLearned }

class HotwordEntry {
  const HotwordEntry({
    required this.phrase,
    required this.layer,
    required this.source,
    this.hits = 1,
    required this.updatedAt,
  });

  final String phrase;
  final HotwordLayer layer;
  final HotwordSource source;
  final int hits;
  final DateTime updatedAt;

  HotwordEntry copyWith({
    String? phrase,
    HotwordLayer? layer,
    HotwordSource? source,
    int? hits,
    DateTime? updatedAt,
  }) => HotwordEntry(
    phrase: phrase ?? this.phrase,
    layer: layer ?? this.layer,
    source: source ?? this.source,
    hits: hits ?? this.hits,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, Object?> toJson() => {
    'phrase': phrase,
    'layer': layer.name,
    'source': source.name,
    'hits': hits,
    'updatedAt': updatedAt.toIso8601String(),
  };

  static HotwordEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final phrase = raw['phrase'] is String ? (raw['phrase'] as String).trim() : '';
    final layer = HotwordLayer.values.asNameMap()[raw['layer']];
    final source = HotwordSource.values.asNameMap()[raw['source']];
    if (phrase.isEmpty || layer == null || source == null) return null;
    final hits = raw['hits'] is num ? (raw['hits'] as num).toInt().clamp(1, 999999) : 1;
    final updatedAt = raw['updatedAt'] is String ? DateTime.tryParse(raw['updatedAt'] as String) : null;
    return HotwordEntry(
      phrase: phrase,
      layer: layer,
      source: source,
      hits: hits,
      updatedAt: updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}

class HotwordDatabase {
  const HotwordDatabase({
    required this.entries,
    this.dismissed = const {},
    this.autoLearn = true,
    this.lastLearnedAt,
  });

  final List<HotwordEntry> entries;
  final Set<String> dismissed;
  final bool autoLearn;
  final DateTime? lastLearnedAt;

  static const _builtinControls = [
    '别念了', '停止播报', '停一下', '等一下', '别说了', '先停一下', '打住',
    '继续念', '接着念', '查到哪了', '别查了', '别做了', '取消任务', '别搜了', '哈喽', '听得到吗',
  ];

  static const _builtinFallbackApps = [
    '夸克', '浏览器', '微信', '淘宝', '支付宝', '百度地图', '高德地图',
    '美团', '抖音', '小红书', '学习通', '日历', 'QQ音乐', 'Chrome',
  ];

  static const _builtinQueries = [
    '无障碍', '导航', '营业时间', '门票', '金价', '官网', '天气', '地址', '攻略', '价格',
  ];

  static const _stopWords = {
    '今天', '明天', '昨天', '可以', '好的', '一下', '这个', '那个', '什么', '怎么',
    '帮我', '你好', '谢谢', '知道', '没有', '已经', '现在', '然后', '就是', '因为',
    '所以', '但是', '如果', '不是', '还是', '这样', '那样', '为什么', '时候', '东西',
    '出来', '进去', '开始', '结束', '一点', '一些', '非常', '真的', '其实', '不过',
  };

  static final _cjkOnly = RegExp(r'^[\u4e00-\u9fff]{2,8}$');
  static final _trimNoise = RegExp(r'^[\s，,。\.！!？?、；;：:"“”‘’()（）\[\]【】]+|[\s，,。\.！!？?、；;：:"“”‘’()（）\[\]【】]+$');
  static final _pureDigitsOrPunct = RegExp(r'^[\d\s\p{P}\p{S}]+$', unicode: true);

  factory HotwordDatabase.defaults({DateTime? now}) {
    final ts = now ?? DateTime.fromMillisecondsSinceEpoch(0);
    return HotwordDatabase(
      entries: [
        for (final p in _builtinControls)
          HotwordEntry(phrase: p, layer: HotwordLayer.control, source: HotwordSource.builtin, updatedAt: ts),
        for (final p in _builtinFallbackApps)
          HotwordEntry(phrase: p, layer: HotwordLayer.app, source: HotwordSource.builtin, updatedAt: ts),
        for (final p in _builtinQueries)
          HotwordEntry(phrase: p, layer: HotwordLayer.query, source: HotwordSource.builtin, updatedAt: ts),
      ],
    );
  }

  static String? _cleanPhrase(String raw, {int maxLen = 12}) {
    final cleaned = raw.trim().replaceAll(_trimNoise, '').trim();
    if (cleaned.length < 2 || cleaned.length > maxLen) return null;
    if (_pureDigitsOrPunct.hasMatch(cleaned)) return null;
    return cleaned;
  }

  HotwordDatabase syncInstalledApps(List<String> labels, {DateTime? now}) {
    final ts = now ?? DateTime.now();
    final kept = entries.where((e) => e.source != HotwordSource.installedApp).toList();
    final existingLower = {for (final e in kept) e.phrase.toLowerCase()};
    final seen = <String>{};
    for (final raw in labels) {
      final label = _cleanPhrase(raw, maxLen: 16);
      if (label == null || dismissed.contains(label)) continue;
      final lower = label.toLowerCase();
      if (!seen.add(lower) || existingLower.contains(lower)) continue;
      kept.add(HotwordEntry(phrase: label, layer: HotwordLayer.app, source: HotwordSource.installedApp, updatedAt: ts));
    }
    return HotwordDatabase(entries: kept, dismissed: dismissed, autoLearn: autoLearn, lastLearnedAt: lastLearnedAt);
  }

  HotwordDatabase addManual(List<String> phrases, {HotwordLayer layer = HotwordLayer.personal, DateTime? now}) {
    final ts = now ?? DateTime.now();
    final next = List<HotwordEntry>.from(entries);
    final nextDismissed = Set<String>.from(dismissed);
    for (final raw in phrases) {
      final phrase = _cleanPhrase(raw, maxLen: 12);
      if (phrase == null) continue;
      nextDismissed.remove(phrase);
      final idx = next.indexWhere((e) => e.phrase == phrase);
      if (idx >= 0) {
        final old = next[idx];
        next[idx] = old.copyWith(
          layer: old.source == HotwordSource.builtin ? old.layer : layer,
          source: old.source == HotwordSource.builtin ? old.source : HotwordSource.manual,
          hits: old.hits + 1,
          updatedAt: ts,
        );
      } else {
        next.add(HotwordEntry(phrase: phrase, layer: layer, source: HotwordSource.manual, updatedAt: ts));
      }
    }
    return HotwordDatabase(entries: next, dismissed: nextDismissed, autoLearn: autoLearn, lastLearnedAt: lastLearnedAt);
  }

  HotwordDatabase removePhrase(String phrase) {
    final target = phrase.trim();
    if (target.isEmpty) return this;
    final next = entries.where((e) => !(e.phrase == target && e.source != HotwordSource.builtin)).toList();
    final nextDismissed = Set<String>.from(dismissed)..add(target);
    return HotwordDatabase(entries: next, dismissed: nextDismissed, autoLearn: autoLearn, lastLearnedAt: lastLearnedAt);
  }

  HotwordDatabase copyWith({bool? autoLearn}) => HotwordDatabase(
    entries: entries,
    dismissed: dismissed,
    autoLearn: autoLearn ?? this.autoLearn,
    lastLearnedAt: lastLearnedAt,
  );

  HotwordDatabase mergeAiLearned({
    List<String> control = const [],
    List<String> personal = const [],
    List<String> query = const [],
    DateTime? now,
  }) {
    final ts = now ?? DateTime.now();
    final next = List<HotwordEntry>.from(entries);

    void apply(List<String> list, HotwordLayer layer) {
      for (final raw in list) {
        final phrase = _cleanPhrase(raw, maxLen: 8);
        if (phrase == null || _stopWords.contains(phrase) || dismissed.contains(phrase)) continue;
        final idx = next.indexWhere((e) => e.phrase == phrase);
        if (idx >= 0) {
          final old = next[idx];
          next[idx] = old.copyWith(hits: old.hits + 1, updatedAt: ts);
        } else {
          next.add(HotwordEntry(phrase: phrase, layer: layer, source: HotwordSource.aiLearned, updatedAt: ts));
        }
      }
    }

    apply(control, HotwordLayer.control);
    apply(personal, HotwordLayer.personal);
    apply(query, HotwordLayer.query);

    final trimmed = _pruneAiLearned(next, HotwordLayer.control, 30);
    final trimmed2 = _pruneAiLearned(trimmed, HotwordLayer.personal, 60);
    final trimmed3 = _pruneAiLearned(trimmed2, HotwordLayer.query, 40);

    return HotwordDatabase(
      entries: trimmed3,
      dismissed: dismissed,
      autoLearn: autoLearn,
      lastLearnedAt: ts,
    );
  }

  static List<HotwordEntry> _pruneAiLearned(List<HotwordEntry> list, HotwordLayer layer, int cap) {
    final ai = list.where((e) => e.layer == layer && e.source == HotwordSource.aiLearned).toList();
    if (ai.length <= cap) return list;
    ai.sort((a, b) {
      final h = b.hits.compareTo(a.hits);
      return h != 0 ? h : b.updatedAt.compareTo(a.updatedAt);
    });
    final keepSet = ai.take(cap).map((e) => e.phrase).toSet();
    return list
        .where((e) => !(e.layer == layer && e.source == HotwordSource.aiLearned && !keepSet.contains(e.phrase)))
        .toList();
  }

  bool get hasInstalledApps => entries.any((e) => e.source == HotwordSource.installedApp);

  List<({String phrase, double score})> fastChannelHotwords(Set<String> tokens, {int maxCount = 120}) {
    final ordered = <({String phrase, double score, int prio, int hits})>[];
    final useInstalled = hasInstalledApps;

    for (final e in entries) {
      if (e.layer == HotwordLayer.app && useInstalled && e.source == HotwordSource.builtin) {
        // Keep builtin fallback apps only if not duplicated; installed apps get higher priority.
      }
      if (!_cjkOnly.hasMatch(e.phrase)) continue;
      var allPresent = true;
      for (final rune in e.phrase.runes) {
        if (!tokens.contains(String.fromCharCode(rune))) {
          allPresent = false;
          break;
        }
      }
      if (!allPresent) continue;

      final (prio, score) = switch (e.layer) {
        HotwordLayer.control => (0, 3.0),
        HotwordLayer.personal => (e.source == HotwordSource.manual ? 1 : 2, 2.3),
        HotwordLayer.app => (e.source == HotwordSource.installedApp ? 3 : 4, 2.2),
        HotwordLayer.query => (5, 1.8),
      };
      ordered.add((phrase: e.phrase, score: score, prio: prio, hits: e.hits));
    }

    ordered.sort((a, b) {
      final p = a.prio.compareTo(b.prio);
      if (p != 0) return p;
      return b.hits.compareTo(a.hits);
    });

    final seen = <String>{};
    final out = <({String phrase, double score})>[];
    for (final item in ordered) {
      if (!seen.add(item.phrase)) continue;
      out.add((phrase: item.phrase, score: item.score));
      if (out.length >= maxCount) break;
    }
    return out;
  }

  String slowGuardHint({int maxApps = 60, int maxPersonal = 50, int maxControls = 25, int maxQueries = 30}) {
    final useInstalled = hasInstalledApps;
    List<String> takeLayer(HotwordLayer layer, int limit, {bool preferInstalled = false}) {
      final list = entries.where((e) {
        if (e.layer != layer) return false;
        if (preferInstalled && useInstalled && e.source == HotwordSource.builtin) return false;
        return true;
      }).toList()
        ..sort((a, b) => b.hits.compareTo(a.hits));
      final seen = <String>{};
      final out = <String>[];
      for (final e in list) {
        if (seen.add(e.phrase)) out.add(e.phrase);
        if (out.length >= limit) break;
      }
      return out;
    }

    final lines = <String>[];
    final apps = takeLayer(HotwordLayer.app, maxApps, preferInstalled: true);
    if (apps.isNotEmpty) lines.add('已装App：${apps.join('、')}');
    final personal = takeLayer(HotwordLayer.personal, maxPersonal);
    if (personal.isNotEmpty) lines.add('机主专词：${personal.join('、')}');
    final controls = takeLayer(HotwordLayer.control, maxControls);
    if (controls.isNotEmpty) lines.add('常用口令：${controls.join('、')}');
    final queries = takeLayer(HotwordLayer.query, maxQueries);
    if (queries.isNotEmpty) lines.add('高频查询：${queries.join('、')}');
    return lines.join('\n');
  }

  Set<String> slowGuardTriggerTerms() {
    final out = <String>{};
    for (final e in entries) {
      if (e.phrase.length < 2) continue;
      if (e.layer == HotwordLayer.app ||
          e.layer == HotwordLayer.personal ||
          e.source == HotwordSource.aiLearned) {
        out.add(e.phrase);
      }
    }
    return out;
  }

  Map<String, Object?> toJson() => {
    'v': 1,
    'autoLearn': autoLearn,
    if (lastLearnedAt != null) 'lastLearnedAt': lastLearnedAt!.toIso8601String(),
    'dismissed': dismissed.toList()..sort(),
    'entries': [for (final e in entries) e.toJson()],
  };

  static HotwordDatabase fromJson(Object? raw) {
    if (raw is! Map) return HotwordDatabase.defaults();
    final rawEntries = raw['entries'];
    if (rawEntries is! List) return HotwordDatabase.defaults();
    final parsed = <HotwordEntry>[];
    for (final item in rawEntries) {
      final e = HotwordEntry.fromJson(item);
      if (e != null) parsed.add(e);
    }
    if (parsed.isEmpty) return HotwordDatabase.defaults();
    final dismissed = <String>{
      if (raw['dismissed'] is List)
        for (final d in raw['dismissed'] as List)
          if (d is String && d.trim().isNotEmpty) d.trim(),
    };
    final autoLearn = raw['autoLearn'] != false;
    final lastLearnedAt = raw['lastLearnedAt'] is String ? DateTime.tryParse(raw['lastLearnedAt'] as String) : null;
    return HotwordDatabase(
      entries: parsed,
      dismissed: dismissed,
      autoLearn: autoLearn,
      lastLearnedAt: lastLearnedAt,
    );
  }
}

class HotwordDbStore {
  HotwordDbStore(this.file);
  final File file;

  Future<HotwordDatabase> load() async {
    try {
      if (!await file.exists()) return HotwordDatabase.defaults();
      final raw = jsonDecode(await file.readAsString());
      return HotwordDatabase.fromJson(raw);
    } catch (_) {
      return HotwordDatabase.defaults();
    }
  }

  Future<void> save(HotwordDatabase db) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(db.toJson()), flush: true);
    await tmp.rename(file.path);
  }
}
