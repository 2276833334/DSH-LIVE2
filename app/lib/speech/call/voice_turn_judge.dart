import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../state/connection_state.dart';
import '../../state/settings_state.dart';
import '../deepseek_speech.dart';
import 'voice_acoustics.dart';

/// Slow-channel decision returned by DeepSeek for a transcribed utterance.
enum VoiceJudgeAction { ignore, talk, hush, stop, cancelTask }

@immutable
class VoiceJudgeTurn {
  const VoiceJudgeTurn({required this.you, required this.her});

  final String you;
  final String her;
}

@immutable
class VoiceJudgeContext {
  const VoiceJudgeContext({
    required this.utterance,
    required this.speaking,
    required this.currentReading,
    required this.recentTurns,
    required this.proximity,
    required this.rmsDbfs,
    required this.hasActiveTask,
    this.taskStatus,
    this.speakerHint,
  });

  final String utterance;
  final bool speaking;
  final String currentReading;
  final List<VoiceJudgeTurn> recentTurns;
  final VoiceProximity proximity;
  final double rmsDbfs;
  final bool hasActiveTask;
  final String? taskStatus;
  final String? speakerHint;
}

@immutable
class VoiceJudgeResult {
  const VoiceJudgeResult({
    required this.action,
    required this.source,
    this.raw = '',
    this.latencyMs = 0,
  });

  final VoiceJudgeAction action;
  final String source;
  final String raw;
  final int latencyMs;
}

typedef VoiceTurnJudge = Future<VoiceJudgeResult> Function(VoiceJudgeContext context);

const _judgeSystemPrompt = '''你是语音通话的意图裁判。你只输出一个英文标签，不要解释、不要标点、不要其他任何字：
- IGNORE：旁人闲聊、对别人说话、自言自语、电视背景音、无意义附和（如“帮我递一下纸巾”“晚上吃啥”“嗯嗯”）。
- TALK：明确冲着语音助手来的插话、纠正、提问或新指令（如“不对，我说的不是这个”“帮我查一下…”）。
- HUSH：让语音助手别念了、安静（含同音误识别，如“别晾了”“先消停会儿”）。
- STOP：让语音助手停下、等等、打住。
- CANCEL_TASK：仅当存在运行中的后台手机任务时，表达“算了不查了/别找了/停掉这个任务”。''';

String _clip(String text, int maxChars) {
  final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (flat.length <= maxChars) return flat;
  return '${flat.substring(0, maxChars)}…';
}

({String system, String user}) buildVoiceJudgePrompt(VoiceJudgeContext ctx) {
  final buf = StringBuffer()
    ..writeln('当前状态：${ctx.speaking ? 'AI正在播报回复' : 'AI待机聆听（该段为远场弱声）'}')
    ..writeln('收音距离：${ctx.proximity.name}（${ctx.rmsDbfs.toStringAsFixed(1)} dBFS）')
    ..writeln('后台手机任务：${ctx.hasActiveTask ? (ctx.taskStatus?.trim().isNotEmpty == true ? ctx.taskStatus!.trim() : '运行中') : '无'}');
  if (ctx.speakerHint?.trim().isNotEmpty == true) {
    buf.writeln('声纹识别：${ctx.speakerHint!.trim()}');
  }

  if (ctx.currentReading.trim().isNotEmpty) {
    buf.writeln('AI正在念的内容：${_clip(ctx.currentReading, 160)}');
  }
  if (ctx.recentTurns.isNotEmpty) {
    buf.writeln('最近对话：');
    final start = ctx.recentTurns.length > 3 ? ctx.recentTurns.length - 3 : 0;
    for (final t in ctx.recentTurns.sublist(start)) {
      if (t.you.trim().isNotEmpty) buf.writeln('用户：${_clip(t.you, 120)}');
      if (t.her.trim().isNotEmpty) buf.writeln('助手：${_clip(t.her, 120)}');
    }
  }
  buf.writeln('刚收到的话：${_clip(ctx.utterance, 200)}');
  return (system: _judgeSystemPrompt, user: buf.toString().trim());
}

VoiceJudgeAction parseVoiceJudgeAction(String raw, {required bool hasActiveTask}) {
  final upper = raw.toUpperCase().trim();
  if (upper.contains('CANCEL_TASK')) {
    return hasActiveTask ? VoiceJudgeAction.cancelTask : VoiceJudgeAction.talk;
  }
  if (upper.contains('IGNORE')) return VoiceJudgeAction.ignore;
  if (upper.contains('HUSH')) return VoiceJudgeAction.hush;
  if (upper.contains('STOP')) return VoiceJudgeAction.stop;
  if (upper.contains('TALK')) return VoiceJudgeAction.talk;
  return VoiceJudgeAction.talk;
}

/// Calls `deepseek-flash` via the engine's `appAuth/judgeVoiceTurn` bridge first
/// (supports signed-in DeepSeek account + host key), then falls back to direct
/// API key in settings. Always fails open to [VoiceJudgeAction.talk].
Future<VoiceJudgeResult> judgeVoiceTurnWithClientOrKey({
  required VoiceJudgeContext context,
  required Future<Object?> Function(String method, Map<String, Object?> params)? rpcCall,
  required String apiKey,
  required http.Client Function() httpClient,
}) async {
  final sw = Stopwatch()..start();
  final prompt = buildVoiceJudgePrompt(context);

  if (rpcCall != null) {
    try {
      final res = await rpcCall('appAuth/judgeVoiceTurn', {
        'payload': {
          'system': prompt.system,
          'user': prompt.user,
          'timeoutMs': 2200,
        },
      }).timeout(const Duration(milliseconds: 2600));
      if (res is Map && res['ok'] == true && res['text'] is String) {
        final raw = res['text'] as String;
        return VoiceJudgeResult(
          action: parseVoiceJudgeAction(raw, hasActiveTask: context.hasActiveTask),
          source: 'bridge:${res['route'] ?? 'unknown'}',
          raw: raw,
          latencyMs: sw.elapsedMilliseconds,
        );
      }
    } catch (_) {
      // Fall through to direct API key or fail-open.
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
              'max_tokens': 24,
              'temperature': 0,
              'thinking': {'type': 'disabled'},
              'system': prompt.system,
              'messages': [
                {'role': 'user', 'content': prompt.user},
              ],
            }),
          )
          .timeout(const Duration(milliseconds: 2200));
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
            return VoiceJudgeResult(
              action: parseVoiceJudgeAction(text, hasActiveTask: context.hasActiveTask),
              source: 'direct',
              raw: text,
              latencyMs: sw.elapsedMilliseconds,
            );
          }
        }
      }
    } catch (_) {
      // Fail open below.
    } finally {
      client.close();
    }
  }

  return VoiceJudgeResult(
    action: VoiceJudgeAction.talk,
    source: 'fail_open',
    latencyMs: sw.elapsedMilliseconds,
  );
}

final voiceTurnJudgeProvider = Provider<VoiceTurnJudge>((ref) {
  return (context) {
    final client = ref.read(activeConnectionProvider).value?.client;
    final apiKey = ref.read(settingsProvider).apiKey;
    final httpFactory = ref.read(deepSeekSpeechHttpProvider);
    return judgeVoiceTurnWithClientOrKey(
      context: context,
      rpcCall: client == null ? null : (method, params) => client.rpc.call(method, params),
      apiKey: apiKey,
      httpClient: httpFactory,
    );
  };
});
