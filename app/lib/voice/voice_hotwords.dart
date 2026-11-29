import 'dart:io';

import 'voice_hotword_db.dart';

/// High-frequency Chinese control words and app/query nouns for Sherpa-ONNX
/// `cjkchar` hotword biasing (keeps list compact to avoid diluting scores).
const List<({String phrase, double score})> defaultStreamingHotwords = [
  // Call control commands
  (phrase: '别念了', score: 2.5),
  (phrase: '停止播报', score: 2.5),
  (phrase: '停一下', score: 2.5),
  (phrase: '等一下', score: 2.5),
  (phrase: '别说了', score: 2.5),
  (phrase: '先停一下', score: 2.5),
  (phrase: '继续念', score: 2.5),
  (phrase: '接着念', score: 2.5),
  (phrase: '查到哪了', score: 2.5),
  (phrase: '别查了', score: 2.5),
  (phrase: '别做了', score: 2.5),
  (phrase: '取消任务', score: 2.5),
  (phrase: '别搜了', score: 2.5),
  (phrase: '哈喽', score: 2.5),
  (phrase: '听得到吗', score: 2.5),
  // Browsers, common apps, and public query nouns
  (phrase: '夸克', score: 2.0),
  (phrase: '浏览器', score: 2.0),
  (phrase: '微信', score: 2.0),
  (phrase: '淘宝', score: 2.0),
  (phrase: '支付宝', score: 2.0),
  (phrase: '百度地图', score: 2.0),
  (phrase: '高德地图', score: 2.0),
  (phrase: '美团', score: 2.0),
  (phrase: '抖音', score: 2.0),
  (phrase: '小红书', score: 2.0),
  (phrase: '学习通', score: 2.0),
  (phrase: '日历', score: 2.0),
  (phrase: '音乐', score: 2.0),
  (phrase: '无障碍', score: 2.0),
  (phrase: '导航', score: 2.0),
  (phrase: '营业时间', score: 2.0),
  (phrase: '门票', score: 2.0),
  (phrase: '金价', score: 2.0),
  (phrase: '官网', score: 2.0),
  (phrase: '天气', score: 2.0),
  (phrase: '地址', score: 2.0),
];

/// Default hotword prompt for OpenAI-compatible cloud ASR when user leaves prompt blank.
const defaultCloudAsrHotwordPrompt =
    '常用词：哈喽，夸克，浏览器，别念了，停止播报，停一下，等一下，继续念，查到哪了，别查了，取消任务，无障碍，QQ音乐，微信，淘宝，百度地图，高德地图，导航，营业时间，门票。';

final _cjkOnly = RegExp(r'^[\u4e00-\u9fff]{2,8}$');

/// Parses `tokens.txt` into a set of supported single-character/BPE tokens.
Set<String> parseTokensFile(String content) {
  final tokens = <String>{};
  for (final line in content.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    final idx = trimmed.indexOf(RegExp(r'\s'));
    final token = idx < 0 ? trimmed : trimmed.substring(0, idx);
    if (token.isNotEmpty) tokens.add(token);
  }
  return tokens;
}

/// Filters hotwords to pure CJK phrases (2-8 chars) whose every character
/// exists in [tokens].
List<({String phrase, double score})> filterHotwordsForTokens(
  List<({String phrase, double score})> items,
  Set<String> tokens,
) {
  final seen = <String>{};
  final out = <({String phrase, double score})>[];
  for (final item in items) {
    final phrase = item.phrase.trim();
    if (!_cjkOnly.hasMatch(phrase) || !seen.add(phrase)) continue;
    var allPresent = true;
    for (final rune in phrase.runes) {
      if (!tokens.contains(String.fromCharCode(rune))) {
        allPresent = false;
        break;
      }
    }
    if (allPresent) out.add((phrase: phrase, score: item.score));
    if (out.length >= 120) break;
  }
  return out;
}

/// Writes `hotwords_v1.txt` inside [modelDir] if needed and returns its path,
/// or `null` if tokens cannot be read or no valid hotwords remain.
Future<String?> ensureHotwordsFile({
  required String modelDir,
  required String tokensPath,
  List<String> extraPhrases = const [],
}) async {
  try {
    final tokensFile = File(tokensPath);
    if (!await tokensFile.exists()) return null;
    final tokens = parseTokensFile(await tokensFile.readAsString());
    if (tokens.isEmpty) return null;

    final merged = <({String phrase, double score})>[
      ...defaultStreamingHotwords,
      for (final extra in extraPhrases) (phrase: extra.trim(), score: 2.0),
    ];
    final filtered = filterHotwordsForTokens(merged, tokens);
    if (filtered.isEmpty) return null;

    final content = '${filtered.map((e) => '${e.phrase} :${e.score.toStringAsFixed(1)}').join('\n')}\n';
    final target = File('$modelDir/hotwords_v1.txt');
    if (await target.exists()) {
      final existing = await target.readAsString();
      if (existing == content) return target.path;
    }
    final tmp = File('$modelDir/hotwords_v1.txt.tmp');
    await tmp.writeAsString(content, flush: true);
    await tmp.rename(target.path);
    return target.path;
  } catch (_) {
    return null;
  }
}

/// Writes `hotwords_v1.txt` from [db]'s four-layer prioritized fast-channel list.
Future<String?> ensureHotwordsFileFromDatabase({
  required String modelDir,
  required String tokensPath,
  required HotwordDatabase db,
}) async {
  try {
    final tokensFile = File(tokensPath);
    if (!await tokensFile.exists()) return null;
    final tokens = parseTokensFile(await tokensFile.readAsString());
    if (tokens.isEmpty) return null;
    final filtered = db.fastChannelHotwords(tokens);
    if (filtered.isEmpty) return null;
    final content = '${filtered.map((e) => '${e.phrase} :${e.score.toStringAsFixed(1)}').join('\n')}\n';
    final target = File('$modelDir/hotwords_v1.txt');
    if (await target.exists() && await target.readAsString() == content) {
      return target.path;
    }
    final tmp = File('$modelDir/hotwords_v1.txt.tmp');
    await tmp.writeAsString(content, flush: true);
    await tmp.rename(target.path);
    return target.path;
  } catch (_) {
    return null;
  }
}
