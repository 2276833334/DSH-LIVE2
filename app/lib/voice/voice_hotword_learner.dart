import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

@immutable
class CallLearningRecord {
  const CallLearningRecord({
    required this.rawText,
    this.correctedText,
    required this.action,
  });

  final String rawText;
  final String? correctedText;
  final String action;
}

@immutable
class HotwordLearnResult {
  const HotwordLearnResult({
    this.control = const [],
    this.personal = const [],
    this.query = const [],
    this.source = 'none',
  });

  static const empty = HotwordLearnResult();

  final List<String> control;
  final List<String> personal;
  final List<String> query;
  final String source;

  bool get isEmpty => control.isEmpty && personal.isEmpty && query.isEmpty;
  int get totalCount => control.length + personal.length + query.length;
}

const _learnerSystemPrompt = '''你是语音通话热词提炼助手。根据机主本通通话记录，提炼值得加入热词库的短词。只输出一行紧凑 JSON，不要解释、不要 markdown 代码块：
{"control":[...],"personal":[...],"query":[...]}
规则：
- control：机主常用的打断、停顿、别念、继续、取消等控制口令习惯（2-6字短语，不要完整长句）。
- personal：机主频繁提到或语音转错后纠正的专属专有名词（如店名、地点、歌单名、歌名、人名、项目简称等，2-8字）。绝不输出"今天""可以""帮我""什么"等通用日常词。
- query：机主高频查询主题词或操作对象（2-6字）。
- 宁缺毋滥，没有值得新增的词就输出空数组 []。''';

({String system, String user}) buildHotwordLearnerPrompt({
  required List<CallLearningRecord> records,
  required List<String> installedApps,
  required List<String> existingPersonal,
}) {
  final buf = StringBuffer();
  if (installedApps.isNotEmpty) {
    buf.writeln('手机已装App（无需重复输出）：${installedApps.take(40).join('、')}');
  }
  if (existingPersonal.isNotEmpty) {
    buf.writeln('已有个人专词：${existingPersonal.take(40).join('、')}');
  }
  buf.writeln('通话记录：');
  final tail = records.length > 60 ? records.sublist(records.length - 60) : records;
  for (final r in tail) {
    final raw = r.rawText.trim();
    if (raw.isEmpty) continue;
    final corr = r.correctedText?.trim();
    if (corr != null && corr.isNotEmpty && corr != raw) {
      buf.writeln('- [${r.action}] 原识别="$raw" -> 纠正="$corr"');
    } else {
      buf.writeln('- [${r.action}] "$raw"');
    }
  }
  return (system: _learnerSystemPrompt, user: buf.toString().trim());
}

HotwordLearnResult parseHotwordLearnResponse(String raw, {String source = 'unknown'}) {
  final trimmed = raw.trim();
  final start = trimmed.indexOf('{');
  final end = trimmed.lastIndexOf('}');
  if (start < 0 || end <= start) return HotwordLearnResult.empty;
  try {
    final decoded = jsonDecode(trimmed.substring(start, end + 1));
    if (decoded is! Map) return HotwordLearnResult.empty;
    List<String> take(String key) {
      final v = decoded[key];
      if (v is! List) return const [];
      return [
        for (final item in v)
          if (item is String && item.trim().isNotEmpty) item.trim(),
      ];
    }

    return HotwordLearnResult(
      control: take('control'),
      personal: take('personal'),
      query: take('query'),
      source: source,
    );
  } catch (_) {
    return HotwordLearnResult.empty;
  }
}

Future<HotwordLearnResult> learnHotwordsWithClientOrKey({
  required List<CallLearningRecord> records,
  required List<String> installedApps,
  required List<String> existingPersonal,
  required Future<Object?> Function(String method, Map<String, Object?> params)? rpcCall,
  required String apiKey,
  required http.Client Function() httpClient,
}) async {
  if (records.length < 2) return HotwordLearnResult.empty;
  final prompt = buildHotwordLearnerPrompt(
    records: records,
    installedApps: installedApps,
    existingPersonal: existingPersonal,
  );

  if (rpcCall != null) {
    try {
      final res = await rpcCall('appAuth/judgeVoiceTurn', {
        'payload': {
          'system': prompt.system,
          'user': prompt.user,
          'timeoutMs': 4500,
          'maxTokens': 320,
        },
      }).timeout(const Duration(milliseconds: 5000));
      if (res is Map && res['ok'] == true && res['text'] is String) {
        return parseHotwordLearnResponse(
          res['text'] as String,
          source: 'bridge:${res['route'] ?? 'unknown'}',
        );
      }
    } catch (_) {
      // Fall through to direct API key or empty.
    }
  }

  final key = apiKey.trim();
  if (key.isNotEmpty) {
    final client = httpClient();
    try {
      final response = await client
          .post(
            Uri.parse('https://api.deepseek.com/anthropic/v1/messages'),
            headers: {
              'x-api-key': key,
              'anthropic-version': '2023-06-01',
              'content-type': 'application/json',
            },
            body: jsonEncode({
              'model': 'deepseek-flash',
              'max_tokens': 320,
              'temperature': 0,
              'thinking': {'type': 'disabled'},
              'system': prompt.system,
              'messages': [
                {'role': 'user', 'content': prompt.user},
              ],
            }),
          )
          .timeout(const Duration(milliseconds: 4500));
      if (response.statusCode == 200) {
        final decoded = jsonDecode(utf8.decode(response.bodyBytes));
        if (decoded is Map && decoded['content'] is List) {
          final text = (decoded['content'] as List)
              .whereType<Map<Object?, Object?>>()
              .where((b) => b['type'] == 'text' && b['text'] is String)
              .map((b) => b['text'] as String)
              .join(' ')
              .trim();
          if (text.isNotEmpty) {
            return parseHotwordLearnResponse(text, source: 'direct');
          }
        }
      }
    } catch (_) {
      // Silent fail-open.
    } finally {
      client.close();
    }
  }

  return HotwordLearnResult.empty;
}
