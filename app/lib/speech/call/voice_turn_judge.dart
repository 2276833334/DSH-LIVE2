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
///
/// [hangup] is the one action that ends the call: the person asked for the call
/// to be hung up (挂断电话 / 帮我挂了 / 结束通话 / 先挂了拜拜), which is not the idle
/// rest of [ignore]'s cousin 待机休眠 (先休息吧 / 没事了) and not an ordinary
/// goodbye (明天见 — [talk]).
enum VoiceJudgeAction { ignore, talk, hush, stop, cancelTask, taskProgress, browserTask, hangup }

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
    this.routeCandidate = false,
    this.hotwordHint,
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
  final bool routeCandidate;
  final String? hotwordHint;
}

@immutable
class VoiceJudgeResult {
  const VoiceJudgeResult({
    required this.action,
    required this.source,
    this.raw = '',
    this.latencyMs = 0,
    this.correctedText,
    this.browserApp,
  });

  final VoiceJudgeAction action;
  final String source;
  final String raw;
  final int latencyMs;
  final String? correctedText;
  final String? browserApp;
}

typedef VoiceTurnJudge = Future<VoiceJudgeResult> Function(VoiceJudgeContext context);

const _judgeSystemPrompt = '''你是语音通话的意图裁判与文字纠错员。只输出一行紧凑 JSON，不要解释、不要 markdown 代码块：
{"action":"<标签>","text":"<纠错后的原话>","app":"<可选浏览器名>"}
标签说明：
- TALK：面向助手的正常聊天、打招呼与唤醒（如“哈喽”“hello”“你好”“在吗”“听得到吗”“喂”）、追问纠正，以及非浏览器类的手机App操控指令（如QQ音乐放歌、百度/高德地图导航、微信、淘宝、日历等）。如果语音转写有明显同音错别字（如“吴当然→无障碍”“温柔文章→温柔翻唱”“5G电竞/无G电竞→无极电竞”），请在 text 中结合上下文顺手修正；无明显错字则保留原话。
- BROWSER_TASK：当用户希望通过手机浏览器或手机任务查询/操作页面时选此项（如查营业时间/门票/价格/金价/官网/天气/百科/攻略，或打开某个页面做查询、登录、下单、发消息等操作；即使把“夸克”误转成“跨克/挂科/快克”或未提浏览器名也算）。具体敏感权限由手机操控设置统一把关，不在此判定。提到浏览器名时填 app（如“夸克”“Chrome”），否则省略 app。
- TASK_PROGRESS：仅当存在运行中的后台手机任务时，询问任务进度。
- CANCEL_TASK：仅当存在运行中的后台手机任务时，要求“算了不查了/别找了/停掉这个任务”。
- HUSH：让助手别念了、安静（含同音误识别，如“别谅了”“别读了”“别练了”）。
- STOP：让助手停下、等等、打住（含连读如“停停停”“先停一下”），也包含长句与指代说法（“你现在先别做了”“你先把播放停一下”“刚刚那个计划先停下”“这个方案我不认可你先停”）。
- HANGUP：仅当用户明确要求挂断或结束本次通话（如“挂断电话”“帮我挂了”“结束通话”“先挂了拜拜”“挂了吧”）。注意区分：待机休眠（“先休息吧”“没事了”“先待机”“退下”）不是 HANGUP；普通闲聊告别（“明天见”“回头聊”“晚安”）也不是 HANGUP，按 TALK 处理。
- IGNORE：仅用于明显对旁人说的闲聊、电视背景音、无意义附和（如“帮我递一下纸巾”“晚上吃啥”“嗯嗯”）。凡是打招呼或包含明确操控/播放/导航/查询指令的话，即使有错别字也绝不能判为 IGNORE。
- 声纹参考（如果有）只作辅助：只要这句话包含明确指令、提问、打招呼，或承接最近几轮话题，就必须放行（TALK 或对应的 HUSH/STOP/CANCEL_TASK/TASK_PROGRESS/BROWSER_TASK）；只有当声纹偏低且内容明显是旁人生活闲聊、电视旁白时，才能判 IGNORE。''';

String _clip(String text, int maxChars) {
  final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (flat.length <= maxChars) return flat;
  return '${flat.substring(0, maxChars)}…';
}

({String system, String user}) buildVoiceJudgePrompt(VoiceJudgeContext ctx) {
  final stateLine = ctx.speaking
      ? 'AI正在播报回复（用户插话）'
      : ctx.proximity == VoiceProximity.far
          ? 'AI待机聆听（远场弱声）'
          : 'AI待机聆听（近中场人声）';
  final buf = StringBuffer()
    ..writeln('当前状态：$stateLine')
    ..writeln('收音距离：${ctx.proximity.name}（${ctx.rmsDbfs.toStringAsFixed(1)} dBFS）')
    ..writeln('后台手机任务：${ctx.hasActiveTask ? (ctx.taskStatus?.trim().isNotEmpty == true ? ctx.taskStatus!.trim() : '运行中') : '无'}');
  if (ctx.speakerHint?.trim().isNotEmpty == true) {
    buf.writeln('声纹识别：${ctx.speakerHint!.trim()}');
  }
  if (ctx.hotwordHint?.trim().isNotEmpty == true) {
    buf.writeln('机主热词与已装App参考（纠错与分流优先对照）：');
    buf.writeln(ctx.hotwordHint!.trim());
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
  // HANGUP first: the label carries no other label's name, and it is the one
  // action a stray IGNORE-like word must never swallow — 挂了吧 ends the call.
  if (upper.contains('HANGUP') || upper.contains('HANG_UP')) return VoiceJudgeAction.hangup;
  if (upper.contains('CANCEL_TASK')) {
    return hasActiveTask ? VoiceJudgeAction.cancelTask : VoiceJudgeAction.talk;
  }
  if (upper.contains('TASK_PROGRESS')) {
    return hasActiveTask ? VoiceJudgeAction.taskProgress : VoiceJudgeAction.talk;
  }
  if (upper.contains('BROWSER_TASK')) return VoiceJudgeAction.browserTask;
  if (upper.contains('IGNORE')) return VoiceJudgeAction.ignore;
  if (upper.contains('HUSH')) return VoiceJudgeAction.hush;
  if (upper.contains('STOP')) return VoiceJudgeAction.stop;
  if (upper.contains('TALK')) return VoiceJudgeAction.talk;
  return VoiceJudgeAction.talk;
}

String? _normalizeBrowserApp(String? rawApp) {
  final trimmed = rawApp?.trim() ?? '';
  if (trimmed.isEmpty || trimmed == '浏览器' || trimmed.toLowerCase() == 'browser') return null;
  const quarkAliases = {'跨克', '夸客', '挂科', '快克'};
  if (quarkAliases.contains(trimmed)) return '夸克';
  return trimmed;
}

VoiceJudgeResult parseVoiceJudgeResponse(
  String raw, {
  required bool hasActiveTask,
  required String source,
  required int latencyMs,
}) {
  final trimmed = raw.trim();
  final start = trimmed.indexOf('{');
  final end = trimmed.lastIndexOf('}');
  if (start >= 0 && end > start) {
    try {
      final decoded = jsonDecode(trimmed.substring(start, end + 1));
      if (decoded is Map) {
        final actionRaw = decoded['action']?.toString() ?? '';
        final action = parseVoiceJudgeAction(actionRaw, hasActiveTask: hasActiveTask);
        final textRaw = decoded['text'] is String ? (decoded['text'] as String).trim() : null;
        final corrected = (textRaw != null && textRaw.isNotEmpty && textRaw.length <= 240) ? textRaw : null;
        final app = _normalizeBrowserApp(decoded['app'] is String ? decoded['app'] as String : null);
        return VoiceJudgeResult(
          action: action,
          source: source,
          raw: raw,
          latencyMs: latencyMs,
          correctedText: corrected,
          browserApp: app,
        );
      }
    } catch (_) {
      // Fall back to plain label parsing.
    }
  }
  return VoiceJudgeResult(
    action: parseVoiceJudgeAction(raw, hasActiveTask: hasActiveTask),
    source: source,
    raw: raw,
    latencyMs: latencyMs,
  );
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
          'maxTokens': 120,
        },
      }).timeout(const Duration(milliseconds: 2600));
      if (res is Map && res['ok'] == true && res['text'] is String) {
        final raw = res['text'] as String;
        return parseVoiceJudgeResponse(
          raw,
          hasActiveTask: context.hasActiveTask,
          source: 'bridge:${res['route'] ?? 'unknown'}',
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
              'max_tokens': 120,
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
            return parseVoiceJudgeResponse(
              text,
              hasActiveTask: context.hasActiveTask,
              source: 'direct',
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
