// 通话里的手机任务: one public-page browser task, run by the phone while the
// call goes on. 手机操控 stays where it already is — the same tools, the same
// confirmations — and this file only adds the seam the call needs:
//
//  * [browserTaskRequest] decides, from the words alone, whether the person
//    asked for a public-page browser task (打开夸克，查公开页面上的营业时间) and
//    turns it into one request. Anything else stays ordinary call chat.
//  * [BrowserTaskTracker] follows that one task from the real state: the
//    independent session it runs in, the native task number bound to that
//    session, the tool events the session actually published, and the terminal
//    the native side reports. It says nothing it has not seen.
//  * [BrowserCallTaskRunner] is the conversation's side of it: a new session per
//    task (createForConnection, nothing auto-approved), exactly one prompt in
//    it, stop-by-task-number through the existing 手机操控 stop, and 取消 that
//    settles only on the task's own stopped-and-cleaned state.
//
// Ownership is the whole point: a task belongs to this call only when its
// sessionId is the one created here; after that only its own task number
// counts, so another conversation's task (or a later one) can never be
// reported, completed or cancelled by this call. Each 取消 carries its own
// number too: a receipt answering an older request (its task already over) is
// never applied to the one running now.
//
// A phone action being over is not the query's answer: the native terminal
// only says the phone stopped acting. What the person hears as the result is
// the independent session's own settled closing text, so a native completion
// that arrives while that turn is still writing waits for it.
//
// 三期 (P3-T3) adds observation only: [CallTaskProgress] lets the call hear the
// state [CallTaskRunner.status] already answers, one line at a time, filtered
// to this task's own session and number, and the runner also says when the
// local engine went away and came back. Nothing here acts differently because
// of it: no prompt is sent again, no session is made, and a task that cannot be
// found is said to be unconfirmed rather than finished or cancelled.
//
// 四期 (P4-A2) adds the page's own read-only view: [CallTaskState] says where
// the task really is — running, its engine gone (unconfirmed), 取消 asked for,
// or the end the phone itself reported — and [CallTaskStateSource] hands that
// value over on a seam of its own ([CallTaskRunner.status] and [CallTaskProgress]
// stay what they were). Showing it acts on nothing: no prompt, no stop, no
// refresh of the phone's status, no spoken line, and it is not the tuning-gated
// [CallTaskProgress]: a call that never watches the progress still shows where
// the task is.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/android_features.dart' show androidSystemFeaturesOn, operatingSystemProvider;
import '../../state/chat_state.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../../state/phone_state.dart';
import '../../state/sessions_state.dart';
import 'turn_words.dart';
import 'voice_tuning.dart';

/// A conversation that also follows one phone task. Kept apart from
/// [CallConversation] as an optional capability: a conversation without it (a
/// remote host, a platform without 手机操控) simply does not answer for a task.
abstract interface class CallTaskSource {
  /// The phone task this call may follow; created on first read.
  CallTaskRunner? get tasks;
}

/// What a conversation offers a call besides talking: one phone task, and
/// answers about it while it runs.
abstract class CallTaskRunner {
  /// Whether this utterance is for the task (a request, its progress, or its
  /// cancel) rather than for the conversation.
  bool handles(String text);

  /// Handles [text]: what to say at once, or null when there is nothing worth
  /// a sentence.
  Future<String?> take(String text);

  /// What happens without a word from the person (the task ended, the cancel
  /// was confirmed, the stop was refused): said in the call, never mixed into
  /// an ordinary reply.
  Stream<String> get announcements;

  /// 取消 asked for, the task's own end not in yet.
  bool get cancelling;

  /// The task's state as one spoken line (null when there is no task): the
  /// call page's seam for 正在取消 and the rest.
  String? get status;

  void dispose();
}

/// 三期: what the call may observe of a task besides the words it says itself.
///
/// Observation only. Every line comes from state the runner already answers —
/// [CallTaskRunner.status] and the reason the call is still able to run — matched
/// to this task's own session and number; nothing here acts, sends, or ends
/// anything on its own. A runner that keeps no such state simply does not
/// implement it, and the call then says exactly what phase 2 said.
abstract interface class CallTaskProgress {
  /// Turn observation on or off (the call's tuning decides). Off: no line is
  /// made at all, and the call hears only what phase 2 heard.
  void observeProgress(bool on);

  /// The task's state as one line, each time it changes: repeats of the state
  /// just given are not sent, and nothing comes once the task is over (its end
  /// is said once, as the task's own word).
  Stream<String> get progress;

  /// The local engine this task was submitted to went away, or came back, and
  /// whether the task was found again: said as it is, so a task that cannot be
  /// found is unconfirmed — never finished, never cancelled.
  Stream<String> get link;
}

/// 四期: where the one phone task really is, as the call page shows it.
///
/// A value taken from state the tracker and the runner already hold: the stage
/// the task is in, and whether the engine that was running it is still there.
/// It is not an action and not a sentence: reading it sends, stops, asks and
/// says nothing, and it is kept apart from [CallTaskProgress], which the call's
/// tuning turns on and off.
@immutable
class CallTaskState {
  const CallTaskState({required this.stage, this.unconfirmed = false});

  /// Where the task is: what [BrowserTaskTracker] reports of its own session
  /// and number, never another conversation's task and never a later one.
  final BrowserTaskStage stage;

  /// The engine this task was submitted to went away (or came back as another
  /// one, or the task was not found again): what it ends as is unconfirmed —
  /// which is not an end, and is never shown as finished or cancelled.
  final bool unconfirmed;

  /// The task is over, because the phone itself reported the end.
  bool get ended =>
      stage == BrowserTaskStage.done ||
      stage == BrowserTaskStage.failed ||
      stage == BrowserTaskStage.cancelled;

  @override
  bool operator ==(Object other) =>
      other is CallTaskState && other.stage == stage && other.unconfirmed == unconfirmed;

  @override
  int get hashCode => Object.hash(stage, unconfirmed);

  @override
  String toString() => 'CallTaskState($stage, unconfirmed: $unconfirmed)';
}

/// 四期: the task's state as the call page shows it, on a seam of its own.
///
/// Kept apart from [CallTaskProgress] on purpose: the page's state is not a
/// spoken line and is not gated by the call's tuning, and reading it never
/// becomes [CallTaskProgress.observeProgress]. A runner that keeps no such
/// value simply does not implement this, and the page shows nothing.
abstract interface class CallTaskStateSource {
  /// Where the task is now; null when this call has no task at all.
  CallTaskState? get taskState;

  /// The same value, changing with the task — read-only for its listeners.
  ValueListenable<CallTaskState?> get taskStates;
}

/// Optional tuning seam so custom [VoiceTuning] word lists reach task intent matching.
abstract interface class CallTaskTuning {
  set tuning(VoiceTuning value);
}

/// Smart-channel task runner seam for LLM-routed browser tasks, progress, and cancel.
abstract interface class SmartCallTaskRunner {
  bool get smartEligible;
  Future<String?> takeBrowserTask(BrowserTaskRequest request);
  Future<String?> takeProgress();
  Future<String?> takeCancel();
}

/// The spoken halves of a sentence about a public page (查、搜索、看一下) and the
/// browser to do it in.
const _browsers = <String, String>{
  '夸克': '夸克',
  'chrome': 'Chrome',
  'chrome浏览器': 'Chrome',
  'edge': 'Edge',
  'firefox': 'Firefox',
  'uc浏览器': 'UC 浏览器',
  '浏览器': '浏览器',
  'browser': '浏览器',
};

/// A public page it is fine to look at: 营业时间, 官网, 公开页面, plus common public query nouns.
const _publics = [
  '公开页面', '公开网页', '公开的内容', '公开内容', '官网', '营业时间', '开放时间', '营业', '价格页', '公开资料', //
  '门票', '价格', '电话', '地址', '路线', '参数', '时刻表', '航班', '汇率', '金价', '百科', '文档', '网页', '页面', '资料', '介绍', '攻略', '天气', //
  'openinghours', 'businesshours', 'publicpage', 'official site', 'officialsite',
];

const _negations = ['别用', '不要用', '不用打开', '别打开', '不要打开'];

/// Reading, not doing: 查、搜索、看一眼.
const _reads = [
  '查', '搜', '看看', '看一下', '看一眼', '读一下', '浏览', '打开网页', '打开页面', //
  'read', 'lookup', 'look up', 'search', 'check', 'find',
];

/// Anything with a lock, a form, a payment or a shell behind it is not this
/// task: it stays ordinary call chat.
const _refused = [
  '登录', '登陆', '登入', 'signin', 'login',
  '提交', '填写', '填表', '表单', '注册', '验证码', '密码', '账号', '帐号',
  '下单', '购买', '支付', '付款', '转账', '充值', '退款',
  '下载', '安装', '卸载', '上传', '导入', '导出',
  '发送', '发消息', '评论', '点赞', '关注', '转发', '删除', '清空', '修改设置',
  'shell', '命令行', '终端', 'adb', 'root', '权限', '绕过', '破解',
];

final _noise = RegExp(r'[^\p{L}\p{N} ]', unicode: true);

String _plain(String text) => text.toLowerCase().replaceAll(_noise, '').trim();

/// One public-page browser task, as the person asked for it.
final class BrowserTaskRequest {
  const BrowserTaskRequest({required this.ask, this.app});

  /// What they asked, as heard.
  final String ask;

  /// The browser named (夸克, Chrome…), null when they just said 浏览器.
  final String? app;

  /// Said at once, before anything happens on the phone.
  String get opening {
    final which = app == null ? '打开浏览器' : '打开$app';
    return '好，我在手机上$which查一下，只看公开页面。';
  }

  /// The one prompt this task's own session gets.
  String get prompt => [
    '（手机任务）用手机操控完成这句话里的公开页面查询：$ask',
    '范围只有公开内容：查看、搜索、滚动和读取。',
    '不要登录、不要提交表单、不要下载、不要用 shell，也不要绕过任何权限。',
    '要打开应用或操作页面时，照常等我在手机上确认。',
  ].join('\n');
}

/// Returns true when [text] contains any refused security/form/payment/shell
/// or explicit browser negation keyword.
bool isRefusedBrowserTaskText(String text) {
  final plain = _plain(text);
  if (plain.isEmpty) return false;
  final tight = plain.replaceAll(' ', '');
  for (final neg in _negations) {
    if (tight.contains(neg)) return true;
  }
  for (final word in _refused) {
    if (tight.contains(word) || plain.contains(word)) return true;
  }
  return false;
}

/// 明确的查询/任务动词与公开页面信息本身：沾到这些词，普通聊天也要送到
/// 慢通道确认（同音纠错 + 意图分流）。
final _smartQueryHint = RegExp(
  r'查一下|帮我查|搜一下|帮我搜|查下|搜下|看看|找一下|打开|浏览器|夸克|跨克|夸客|挂科|快克|营业|开门|关门|门票|金价|价格|多少钱|几点|官网|天气|攻略|地址|导航|播放|放歌|放一首',
);

/// 纠错信号：这些说法几乎总是同音误识别（别谅了 → 别念了、继续练 → 继续念），
/// 值得让慢通道顺手改字。
final _smartCorrectionHint = RegExp(r'别谅|别读|别练|继续练|停停|先停|别念');

/// 语音指挥挂断（Batch 1 §5.3）：明确要求结束通话的话，一定要过慢通道确认，
/// 免得本地词表把「先挂了」当成普通聊天或漏掉。
final _hangUpHint = RegExp(
  r'挂断|挂电话|结束通话|先挂了|挂了|挂吧|收线',
);

final _activeTaskHint = RegExp(r'[查搜哪进结做停取消算别不关]');

/// Zero-latency local pre-filter deciding whether an idle utterance should go
/// through the DeepSeek smart router + homophone corrector.
///
/// 精准瘦身（Batch 1 §5.3.2）：只沾了热词、没有任何明确的查询 /
/// 任务 / 挂断 / 纠错信号的普通聊天，不再无脑送去 Flash，省掉唤醒后
/// 直通的 0.5~0.9 秒。热词只作辅证，不单独触发。
bool isLikelySmartRouteCandidate(
  String text, {
  required bool hasActiveTask,
  Iterable<String> dynamicHotwords = const [],
}) {
  final plain = _plain(text);
  if (plain.isEmpty) return false;
  final tight = plain.replaceAll(' ', '');
  if (_hangUpHint.hasMatch(tight)) return true;
  if (hasActiveTask && _activeTaskHint.hasMatch(tight)) return true;
  if (isRefusedBrowserTaskText(text)) return false;
  if (_smartCorrectionHint.hasMatch(tight)) return true;
  return _smartQueryHint.hasMatch(tight);
}

/// [text] as a public-page browser task, or null when it is something else.
///
/// Strict on purpose: a browser named out loud, a reading verb, and a public
/// page (or 营业时间), and nothing that would need a login, a form, a payment,
/// a download or a shell.
BrowserTaskRequest? browserTaskRequest(String text) {
  final plain = _plain(text);
  if (plain.isEmpty) return null;
  final tight = plain.replaceAll(' ', '').replaceAll('跨克', '夸克').replaceAll('夸客', '夸克');
  for (final neg in _negations) {
    if (tight.contains(neg)) return null;
  }
  for (final word in _refused) {
    if (tight.contains(word) || plain.contains(word)) return null;
  }
  String? app;
  for (final entry in _browsers.entries) {
    if (tight.contains(entry.key)) {
      app = entry.value;
      break;
    }
  }
  if (app == null) return null;
  var reads = false;
  for (final word in _reads) {
    if (tight.contains(word)) reads = true;
  }
  if (!reads) return null;
  var public = false;
  for (final word in _publics) {
    if (tight.contains(word)) public = true;
  }
  if (!public) return null;
  return BrowserTaskRequest(ask: text.trim(), app: app == '浏览器' ? null : app);
}

/// Where this call's task stands.
enum BrowserTaskStage {
  /// This call never asked for one.
  none,

  /// The session is being made and the one request sent.
  submitting,

  /// Handed over; the phone has not started acting (a confirmation, the
  /// foreground, the person's own screen).
  waiting,

  /// The phone is working.
  running,

  /// 取消 asked for; the task's own end is not in yet.
  cancelling,

  done,
  failed,
  cancelled,
}

/// One phone task of one call, followed from what the phone and its session
/// actually report. Plain Dart, so the rules can be tested without a device.
class BrowserTaskTracker {
  /// Said out loud for what happens without a word from the person.
  void Function(String text)? say;

  /// 三期: a state that changed, said without being asked (null: unwatched).
  void Function(String text)? sayProgress;

  /// 三期: whether [sayProgress] is used at all — the call's tuning decides,
  /// and off is phase 2's silence.
  bool _observing = false;

  /// The state line already handed out, so the same one is not said twice.
  String? _lastProgress;

  String? _session;
  int? _native;
  BrowserTaskStage _stage = BrowserTaskStage.none;

  /// The last real tool event of the task's session (null: none seen).
  String? _step;

  /// The last wait the phone reported (前台, 画面, 暂停), and whether it is the
  /// latest news — a tool event after it is news of its own.
  String? _wait;
  bool _waitingNow = false;

  /// What the task's session last said as a settled message (its answer).
  String? _result;

  /// The task is acting (native active, or its session mid-turn).
  bool _running = false;

  /// Its session was seen mid-turn, and is mid-turn now.
  bool _sawTurn = false;
  bool _turnRunning = false;

  /// The one request of this task went out to the engine.
  bool _sent = false;

  bool _cancelAsked = false;
  bool _cancelReceipt = false;

  /// Its session went quiet after 取消 was asked: an observation of its own,
  /// never the idle state from before.
  bool _idleAfterCancel = false;

  /// 取消 requests are numbered: a receipt answers the one it was issued for.
  int _cancelSeq = 0;

  /// A native terminal seen while the session was still writing: it waits for
  /// that turn's closing text, and is settled with it.
  BrowserTaskStage? _heldTerminal;

  /// 四期: the state as the page shows it. Kept as a value of its own, so a page
  /// that comes back reads the latest one, and changed on every real change —
  /// never because someone is listening to [progress].
  final _states = ValueNotifier<CallTaskState?>(null);

  /// 四期: the engine this task was submitted to is gone (or came back as
  /// another one, or the task was not found again): its end is unconfirmed.
  bool _engineUnconfirmed = false;

  BrowserTaskStage get stage => _stage;

  /// 四期: where the task is, as a value (null: this call has no task). Read,
  /// it changes nothing — no submission, no stop, no refresh, no line said.
  CallTaskState? get state => tracked
      ? CallTaskState(stage: _stage, unconfirmed: _engineUnconfirmed && !_terminal)
      : null;

  /// 四期: [state] as it changes (the page shows it).
  ValueListenable<CallTaskState?> get states => _states;

  /// 四期: the engine the task ran on is gone, or came back as another one, or
  /// the task was not found again after it returned. Only the page's state
  /// changes: nothing is sent again, and no end is claimed.
  void setEngineUnconfirmed(bool on) {
    _engineUnconfirmed = on;
    _publishState();
  }

  void _publishState() => _states.value = state;

  /// 四期: nothing shows this task any more.
  ///
  /// The notifier itself is not disposed: a page that is finalizing after the
  /// runner went away still removes its own listener from it, and a disposed
  /// ChangeNotifier would make that a failure.
  void releaseStates() => _states.value = null;

  /// The independent session this task runs in, once it exists.
  String? get sessionId => _session;

  /// The native task number bound to that session; null until it is known.
  int? get nativeTaskId => _native;

  /// A task was asked for in this call (it may already be over).
  bool get tracked => _stage != BrowserTaskStage.none;

  bool get cancelling => _stage == BrowserTaskStage.cancelling;

  /// The number of the 取消 under way (0 before any): what a receipt answers.
  int get cancelToken => _cancelSeq;

  /// Asked for, not over: the call tracks one task at a time.
  bool get busy => tracked && !_terminal;

  /// The one request of this task has been handed to the engine.
  bool get sent => _sent;

  /// Nothing went out and no 取消 stands in its way: it may be sent.
  bool get canSend => tracked && !_terminal && !_cancelAsked;

  bool get _terminal =>
      _stage == BrowserTaskStage.done ||
      _stage == BrowserTaskStage.failed ||
      _stage == BrowserTaskStage.cancelled;

  /// 查到哪了, from the real state: no step seen is said as no step seen, and a
  /// wait the phone reported comes before any guess about progress.
  String? get progress {
    switch (_stage) {
      case BrowserTaskStage.none:
        return null;
      case BrowserTaskStage.submitting:
        return '任务还在提交，稍等一下。';
      case BrowserTaskStage.waiting:
        final wait = _wait;
        return wait == null ? '已经交给手机了，还没开始动。' : '已经交给手机了，现在$wait。';
      case BrowserTaskStage.running:
        if (_heldTerminal != null) return '手机上的操作已经结束，等它把结果说完。';
        final wait = _wait;
        if (_waitingNow && wait != null) return '现在$wait。';
        final step = _step;
        if (step != null) return '到目前为止：$step。';
        return '任务还在跑，还没有具体步骤。';
      case BrowserTaskStage.cancelling:
        return '正在取消，等手机确认任务停下来。';
      case BrowserTaskStage.done:
        final result = _result;
        return result == null ? '任务做完了，但没有拿到可用的结果。' : '任务做完了：$result';
      case BrowserTaskStage.failed:
        final result = _result;
        return result == null ? '任务没有完成，也没有拿到结果。' : '任务没有完成：$result';
      case BrowserTaskStage.cancelled:
        return '任务已经取消。';
    }
  }

  bool _stepUrgent = false;

  void beginSubmitting() {
    if (busy) return;
    _session = null;
    _native = null;
    _step = null;
    _stepUrgent = false;
    _wait = null;
    _waitingNow = false;
    _result = null;
    _running = false;
    _sawTurn = false;
    _turnRunning = false;
    _sent = false;
    _cancelAsked = false;
    _cancelReceipt = false;
    _idleAfterCancel = false;
    _heldTerminal = null;
    // 三期: the state line belongs to the task it described; a new task starts
    // with nothing said of it yet.
    _lastProgress = null;
    // 四期: a new task is not unconfirmed yet, and the page is told.
    _engineUnconfirmed = false;
    _stage = BrowserTaskStage.submitting;
    _publishState();
  }

  /// The session made for this task: from here on, only tasks born of it count.
  void bindSession(String id) {
    if (!tracked || _terminal) return;
    _session = id;
  }

  /// The one request went out: from here the phone may act on it.
  void markSent() {
    if (!tracked || _terminal) return;
    _sent = true;
  }

  /// Nothing was sent: the call says why, and can be asked again.
  void submitFailed(String reason) {
    if (!tracked || _terminal) return;
    _stage = BrowserTaskStage.failed;
    _result = null;
    _publishState();
    say?.call('任务没能交给手机：$reason');
  }

  /// 三期: whether the task this call bound — its own session, by its own
  /// number — is in [tasks]. Asked as a question and changing nothing: a task
  /// that is not found is not therefore over.
  bool matches(List<PhoneTaskStatus> tasks) => _native != null && _mentions(tasks);

  /// 三期: whether a change of state is said at all.
  bool get observing => _observing;

  /// 三期: watch the state, or stop watching it. Off (the call's tuning
  /// decides) is phase 2: nothing is said without being asked, and the state
  /// already handed out is forgotten so a later watch starts clean.
  void observeProgress(bool on) {
    if (on == _observing) return;
    _observing = on;
    _lastProgress = null;
  }

  /// 三期: what is true now, said once — the call just started watching.
  void refreshProgress() {
    _lastProgress = null;
    _publish();
  }

  /// One status push of the native side (phoneProvider's tasks list).
  ///
  /// Binding: the task whose sessionId is this call's, by its number. After
  /// that, only that number — another conversation's task, or a later one in
  /// the same session, is not this call's to report.
  void onTasks(List<PhoneTaskStatus> tasks) {
    // Only a push that carried this task says anything about it: a list of
    // other conversations' tasks is no news of this one.
    if (!_mentions(tasks)) return;
    _applyTasks(tasks);
    _publish();
  }

  /// Whether [tasks] carries this call's task: its own session before the
  /// number is known, and only that number after — the same match [onTasks]
  /// reports by, asked as a question.
  bool _mentions(List<PhoneTaskStatus> tasks) {
    final session = _session;
    if (session == null || !tracked || _terminal) return false;
    final native = _native;
    for (final task in tasks) {
      final id = task.id;
      if (task.sessionId != session || id == null || id <= 0) continue;
      if (native == null || id == native) return true;
    }
    return false;
  }

  void _applyTasks(List<PhoneTaskStatus> tasks) {
    final session = _session;
    if (session == null || !tracked || _terminal) return;
    final mine = <PhoneTaskStatus>[];
    for (final task in tasks) {
      final id = task.id;
      if (task.sessionId == session && id != null && id > 0) mine.add(task);
    }
    if (mine.isEmpty) return;
    if (_native == null) {
      var latest = mine.first;
      for (final task in mine) {
        if (task.id! > latest.id!) latest = task;
      }
      _native = latest.id;
    }
    PhoneTaskStatus? ours;
    for (final task in mine) {
      if (task.id == _native) ours = task;
    }
    if (ours == null) return;
    // A wait the phone reports is state of its own: acting and waiting for the
    // foreground happen at once, and the wait is what is said then.
    final wait = _waitingOf(ours);
    if (wait != null) {
      _wait = wait;
      _waitingNow = true;
    }
    if (ours.active) {
      _running = true;
      if (_stage == BrowserTaskStage.submitting || _stage == BrowserTaskStage.waiting) {
        _stage = BrowserTaskStage.running;
      }
      return;
    }
    // Not acting now. Only a task the native side reports settled — nothing
    // still draining, finishing or cleaning up — is a terminal to speak for.
    final settled =
        !ours.settling && !ours.retiring && !ours.draining && !ours.finishing && ours.pendingCalls == 0;
    if (!settled) return;
    if (ours.stopped) {
      // 取消 is confirmed only by this task's own stopped-and-cleaned end.
      if (_cancelAsked) {
        if (ours.cleanupFailed) return;
        _settle(BrowserTaskStage.cancelled, '任务已取消，手机上没有留着在跑的操作。');
        return;
      }
      // Stopped on the phone itself (its own 停止, the screen, an interruption).
      _settle(BrowserTaskStage.cancelled, '任务在手机上被停掉了。');
      return;
    }
    switch (ours.completion) {
      case 'completed':
        // The phone stopped acting; the answer is the session's own settled
        // closing words, which may still be on their way.
        _nativeTerminal(BrowserTaskStage.done);
      case 'other':
        _nativeTerminal(BrowserTaskStage.failed);
      default:
        // Numbered, clean, and not started acting: it waits on the phone.
        if (_stage == BrowserTaskStage.submitting || _stage == BrowserTaskStage.waiting) {
          _stage = BrowserTaskStage.waiting;
        }
    }
  }

  static String? _waitingOf(PhoneTaskStatus task) {
    if (task.paused) return '停在手机上等你';
    final app = task.waitingForApp;
    if (app != null) {
      final name = app.packageName;
      return name == null ? '等你把手机上的页面切到前台' : '等你把 $name 切到前台';
    }
    if (task.waitingForScreen != null) return '等手机上的画面';
    return null;
  }

  /// Whether the task's own session is mid-turn.
  void onSession({required bool running}) {
    if (!tracked || _terminal) return;
    _applySession(running: running);
    _publish();
  }

  void _applySession({required bool running}) {
    if (running) {
      _running = true;
      _sawTurn = true;
      _turnRunning = true;
      _waitingNow = false;
      if (_stage == BrowserTaskStage.submitting || _stage == BrowserTaskStage.waiting) {
        _stage = BrowserTaskStage.running;
      }
      return;
    }
    _turnRunning = false;
    if (_cancelAsked) {
      // The turn went quiet after 取消: an observation of its own, kept even
      // when the stop's answer is not in yet.
      _idleAfterCancel = true;
      // A bound task ends on its own native terminal, never on this.
      if (_native != null) return;
      // A turn that never ran has nothing to end here; the idle state from
      // before 取消 is never a terminal.
      if (!_cancelReceipt || !(_running || _sawTurn)) return;
      _settle(BrowserTaskStage.cancelled, '任务已取消。');
      return;
    }
    if (_heldTerminal case final held?) {
      // The native terminal was already in: this turn's closing words are the
      // result, and the task ends now.
      _settleTerminal(held);
      return;
    }
    if (!_sawTurn) return;
    // A bound task ends on its own native terminal, never on the session going
    // quiet: the phone may still be finishing what was already asked of it.
    if (_native != null) return;
    _settleTerminal(BrowserTaskStage.done);
  }

  /// One step the task's session actually published (a tool call, its state).
  void onStep(String step, {bool urgent = false}) {
    if (!tracked || _terminal) return;
    _applyStep(step, urgent: urgent);
    if (urgent) {
      _publish();
    } else {
      _publishState();
    }
  }

  void _applyStep(String step, {bool urgent = false}) {
    final text = step.trim();
    if (text.isEmpty) return;
    _step = text;
    _stepUrgent = urgent;
    _waitingNow = false;
    if (_stage == BrowserTaskStage.waiting) _stage = BrowserTaskStage.running;
  }

  /// What the task's own session said last as a settled message (the agent's
  /// closing words; a streaming draft is not one).
  void onResult(String text) {
    if (_terminal) return;
    _applyResult(text);
    _publish();
  }

  void _applyResult(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final flat = trimmed.replaceAll('\n', ' ');
    _result = flat.length > 240 ? '${flat.substring(0, 240)}…' : flat;
  }

  /// Starts one 取消 request; its number is what receipts must answer.
  int beginCancel() {
    if (!busy) return _cancelSeq;
    _cancelAsked = true;
    _cancelReceipt = false;
    _idleAfterCancel = false;
    _stage = BrowserTaskStage.cancelling;
    _publishState();
    return ++_cancelSeq;
  }

  /// 取消 came before the one request went out: nothing was sent, and nothing
  /// will be — the phone runs none of it.
  void onWithdrawn({int? cancel}) {
    if (!_accepts(cancel)) return;
    _settle(BrowserTaskStage.cancelled, '任务没有发出去，已经撤回，手机上不会执行。');
  }

  /// The native stop's answer: true is a receipt for the request, not proof
  /// that the task stopped. False means it was refused and the task goes on.
  void onStopReceipt({required bool ok, String? reason, int? cancel}) {
    if (!_accepts(cancel)) return;
    if (ok) {
      _cancelReceipt = true;
      return;
    }
    _cancelAsked = false;
    _cancelReceipt = false;
    _idleAfterCancel = false;
    _stage = _running || _native != null ? BrowserTaskStage.running : BrowserTaskStage.waiting;
    _publishState();
    final why = reason == null ? '' : '：$reason';
    say?.call('手机没有接受这次取消$why，任务还在跑。');
  }

  /// Stopping the task's own session (asked before a task number exists).
  void onSessionCancelReceipt({required bool ok, int? cancel}) {
    if (!_accepts(cancel)) return;
    if (ok) {
      _cancelReceipt = true;
      // A bound task ends on its own native terminal, not on this receipt.
      if (_native != null) return;
      // The session was seen acting and has gone quiet since 取消 went in: that
      // is the confirmed stop. A turn that never ran is not one.
      if (_idleAfterCancel && (_running || _sawTurn)) _settle(BrowserTaskStage.cancelled, '任务已取消。');
      return;
    }
    _cancelAsked = false;
    _cancelReceipt = false;
    _idleAfterCancel = false;
    _stage = _running ? BrowserTaskStage.running : BrowserTaskStage.waiting;
    _publishState();
    say?.call('没能停止这个任务，它可能还在手机上跑。');
  }

  /// Nothing confirmed the stop in time: said as it is, and the state stops
  /// claiming 正在取消.
  void onCancelTimeout({int? cancel}) {
    if (!_accepts(cancel)) return;
    _cancelAsked = false;
    _cancelReceipt = false;
    _idleAfterCancel = false;
    _stage = _running || _native != null ? BrowserTaskStage.running : BrowserTaskStage.waiting;
    _publishState();
    say?.call('取消请求已经发出，但没等到任务停下来的确认；它可能还在手机上跑。');
  }

  bool _accepts(int? cancel) => _cancelAsked && !_terminal && (cancel == null || cancel == _cancelSeq);

  /// 三期: the state as one line, when it changed and the call is watching. The
  /// same line twice is not said twice, and once the task is over nothing comes
  /// from here: its end is the task's own word ([say]), said once.
  void _publish() {
    // 四期: the page's state follows every change, watched or not.
    _publishState();
    if (!_observing || _terminal || !tracked || _cancelAsked) return;
    if (_stage == BrowserTaskStage.running && _heldTerminal == null && !_waitingNow && _step != null && !_stepUrgent) {
      return;
    }
    final line = progress;
    if (line == null || line == _lastProgress) return;
    _lastProgress = line;
    sayProgress?.call(line);
  }

  /// A native terminal: it is the phone's end, but the result is the session's
  /// own closing words. While that turn is still writing, it waits for them.
  void _nativeTerminal(BrowserTaskStage stage) {
    if (_turnRunning) {
      _heldTerminal = stage;
      return;
    }
    _settleTerminal(stage);
  }

  void _settleTerminal(BrowserTaskStage stage) {
    final result = _result;
    _heldTerminal = null;
    if (stage == BrowserTaskStage.done) {
      _settle(stage, result == null ? '任务做完了，但没有拿到可用的结果。' : '任务做完了：$result');
    } else {
      _settle(stage, result == null ? '任务没有完成，也没有拿到结果。' : '任务没有完成：$result');
    }
  }

  void _settle(BrowserTaskStage stage, String text) {
    if (_terminal) return;
    _stage = stage;
    _heldTerminal = null;
    _cancelAsked = false;
    _cancelReceipt = false;
    _idleAfterCancel = false;
    // 四期: the end the phone itself reported is the page's end too.
    _engineUnconfirmed = false;
    _publishState();
    say?.call(text);
  }
}

/// The call's own side of one phone task: a session per task, one request in
/// it, 手机操控's stop by number, and answers taken from the real state.
class BrowserCallTaskRunner
    implements CallTaskRunner, CallTaskProgress, CallTaskStateSource, CallTaskTuning, SmartCallTaskRunner {
  BrowserCallTaskRunner(this._container, {this.cancelWait = const Duration(seconds: 15)}) {
    _tracker.say = _announce;
    _tracker.sayProgress = _announceProgress;
  }

  final ProviderContainer _container;
  VoiceTuning _tuning = const VoiceTuning();

  @override
  set tuning(VoiceTuning value) => _tuning = value;

  /// How long 取消 may claim 正在取消 before it says nothing confirmed it.
  final Duration cancelWait;

  final _tracker = BrowserTaskTracker();
  final _announcements = StreamController<String>.broadcast(sync: true);

  /// 三期: the state as it changes, and the local engine going away or coming
  /// back. Kept apart from [announcements], which is what the task ends up
  /// saying; both are queued by the call itself, in one place.
  final _progress = StreamController<String>.broadcast(sync: true);
  final _link = StreamController<String>.broadcast(sync: true);
  ProviderSubscription<PhoneState>? _phone;
  ProviderSubscription<AsyncValue<HostConnection?>>? _connection;
  ProviderSubscription<ChatState>? _chat;

  /// The local engine seen last: a change of it is what [_link] reports.
  DshClient? _engine;
  DshClient? _client;
  String? _session;
  Timer? _cancelTimer;
  int _attempt = 0;

  /// The task number this 取消 already asked the phone to stop.
  int? _stoppedTask;
  bool _disposed = false;

  @override
  Stream<String> get announcements => _announcements.stream;

  @override
  Stream<String> get progress => _progress.stream;

  @override
  Stream<String> get link => _link.stream;

  /// 三期: watch the state that [status] already answers. The tracker decides
  /// what is a change; this only turns it on (the call's tuning does) and says
  /// what is true at that moment.
  @override
  void observeProgress(bool on) {
    if (_disposed) return;
    _tracker.observeProgress(on);
    if (on) _tracker.refreshProgress();
  }

  @override
  bool get cancelling => _tracker.cancelling;

  @override
  String? get status => _tracker.progress;

  /// 四期: where the task is, for the page — a read of state already held here.
  /// It never turns on [observeProgress], never asks the phone again and never
  /// says anything.
  @override
  CallTaskState? get taskState => _disposed ? null : _tracker.state;

  @override
  ValueListenable<CallTaskState?> get taskStates => _tracker.states;

  /// Android's own engine only: the phone is driven from here, not through a
  /// remote host or a platform without 手机操控.
  bool get eligible {
    if (_disposed) return false;
    if (!androidSystemFeaturesOn(_container.read(operatingSystemProvider))) return false;
    if (!_container.read(activeHostProvider).isLocal) return false;
    return _container.read(localConnectionProvider).value?.client != null;
  }

  @override
  bool handles(String text) {
    if (!eligible) return false;
    // A public-page request is this task's whenever it is said: while one is
    // still running it is answered here (the task is busy), never sent on as
    // an ordinary message that could start a second operation.
    if (browserTaskRequest(text) != null) return true;
    if (asksTaskProgress(text, tuning: _tuning) || cancelsTask(text, tuning: _tuning)) return _tracker.busy;
    return false;
  }

  @override
  bool get smartEligible => eligible;

  @override
  Future<String?> takeBrowserTask(BrowserTaskRequest request) async {
    if (!eligible || isRefusedBrowserTaskText(request.ask)) return null;
    if (_tracker.busy) return '手上这个手机任务还没结束，说「别做了」可以先停掉它。';
    _attempt++;
    _stoppedTask = null;
    _tracker.beginSubmitting();
    unawaited(_submit(request));
    return request.opening;
  }

  @override
  Future<String?> takeProgress() async {
    if (!eligible || !_tracker.busy) return null;
    return _tracker.progress;
  }

  @override
  Future<String?> takeCancel() async {
    if (!eligible || !_tracker.busy) return null;
    if (_tracker.cancelling) return '正在取消。';
    final cancel = _tracker.beginCancel();
    _cancelTimer?.cancel();
    _cancelTimer = Timer(cancelWait, () {
      if (!_disposed) _tracker.onCancelTimeout(cancel: cancel);
    });
    unawaited(_stop());
    return '正在取消。';
  }

  @override
  Future<String?> take(String text) async {
    final request = browserTaskRequest(text);
    if (request != null) {
      if (_tracker.busy) return '手上这个手机任务还没结束，说「别做了」可以先停掉它。';
      _attempt++;
      _stoppedTask = null;
      _tracker.beginSubmitting();
      unawaited(_submit(request));
      return request.opening;
    }
    if (cancelsTask(text, tuning: _tuning)) {
      if (!_tracker.busy) return null;
      // Asked again while it is being stopped: the same request, no second one.
      if (_tracker.cancelling) return '正在取消。';
      final cancel = _tracker.beginCancel();
      _cancelTimer?.cancel();
      _cancelTimer = Timer(cancelWait, () {
        if (!_disposed) _tracker.onCancelTimeout(cancel: cancel);
      });
      unawaited(_stop());
      return '正在取消。';
    }
    return _tracker.progress;
  }

  /// A new session per task, exactly one request in it: nothing else the person
  /// says in the call is forwarded there.
  Future<void> _submit(BrowserTaskRequest request) async {
    final attempt = ++_attempt;
    bool current() => !_disposed && attempt == _attempt;
    try {
      final conn = _container.read(localConnectionProvider).value;
      if (conn == null || !conn.isLocal) {
        _tracker.submitFailed('本机引擎还没连上');
        return;
      }
      _client = conn.client;
      _arm();
      final id = await _container.read(sessionsProvider.notifier).createForConnection(
        conn,
        autoApprove: false,
        isCurrent: current,
      );
      if (!current()) return;
      _session = id;
      _tracker.bindSession(id);
      _watch(id);
      if (!_tracker.canSend) {
        // 取消 came while the session was still being made: the one request is
        // withdrawn here, and never sent.
        _tracker.onWithdrawn();
        return;
      }
      _tracker.markSent();
      await conn.client.prompt(id, request.prompt);
    } catch (_) {
      if (!current()) return;
      _tracker.submitFailed('请求没有送到本机引擎');
    }
  }

  void _arm() {
    _phone ??= _container.listen<PhoneState>(phoneProvider, (_, next) {
      _tracker.onTasks(next.status.tasks);
      // A number that shows up while 取消 is under way is stopped too: the
      // task's own end is what the call waits for, and a stop by session may
      // have left the phone acting.
      final id = _tracker.nativeTaskId;
      if (_tracker.cancelling && id != null && id != _stoppedTask) unawaited(_stop());
    });
    // 三期: the local engine this task was submitted to. Its going away and
    // coming back is said as it is; the task's own state is asked again after
    // it (refreshStatus), and nothing of it is sent anywhere a second time.
    _engine = _container.read(localConnectionProvider).value?.client;
    _connection ??= _container.listen<AsyncValue<HostConnection?>>(localConnectionProvider, (_, next) {
      final engine = next.value?.client;
      if (identical(engine, _engine)) return;
      _engine = engine;
      if (_disposed || !_tracker.tracked || !_tracker.busy) return;
      // 四期: what the page shows is kept either way — a call whose tuning is off
      // still shows that the task's end is unconfirmed. Said out loud, and asked
      // of the phone again, only while 三期's watch is on: showing never turns
      // into a refresh, a stop or a new submission.
      if (engine == null) {
        _tracker.setEngineUnconfirmed(true);
        if (!_tracker.observing) return;
        _sayLink('本机引擎断开了，手机上这个任务现在的进度暂时查不到；它没有被当成做完或者取消。');
        return;
      }
      if (!_tracker.observing) {
        // Read-only: the task is looked for among the state already held, and
        // nothing is asked of the engine.
        _tracker.setEngineUnconfirmed(!_stillOurs(engine));
        return;
      }
      unawaited(_resume(engine));
    });
  }

  /// 四期: whether the engine that came back is the one this task runs on, and
  /// the task is still there — asked of state already held, never of the engine.
  bool _stillOurs(DshClient engine) {
    if (_client != null && !identical(_client, engine)) return false;
    return _tracker.matches(_container.read(phoneProvider).status.tasks);
  }

  /// 三期: the engine is back. Only its read-only state is asked again (the
  /// status the phone reports), and then the task is looked for by the very
  /// (sessionId, nativeTaskId) it was bound to. Nothing is re-sent, no session
  /// is made, and a task that is not found is said to be unconfirmed.
  Future<void> _resume(DshClient engine) async {
    try {
      await _container.read(phoneProvider.notifier).refreshStatus();
    } catch (_) {
      // Nothing was read: what is known is unchanged, and the task stays as it was.
    }
    if (_disposed || !_tracker.observing) return;
    // The connection that came back is not the one this task was submitted to.
    final same = _client == null || identical(_client, engine);
    if (!same) {
      // 四期: still unconfirmed — not ended, not cancelled.
      _tracker.setEngineUnconfirmed(true);
      _sayLink('本机引擎重新连上了，但它不是这个任务原来的那个；这个任务还没找回，不能算做完，也不能算取消。');
      return;
    }
    if (!_tracker.busy) return;
    final tasks = _container.read(phoneProvider).status.tasks;
    if (_tracker.matches(tasks)) {
      _tracker.setEngineUnconfirmed(false);
      _sayLink('本机引擎重新连上了，还是原来那个手机任务，继续看它的进度。');
      return;
    }
    _tracker.setEngineUnconfirmed(true);
    _sayLink('本机引擎重新连上了，但没找回原来那个手机任务；它是否结束还没确认，不能算做完，也不能算取消。');
  }

  void _sayLink(String text) {
    if (_disposed || _link.isClosed || text.isEmpty) return;
    _link.add(text);
  }

  void _announceProgress(String text) {
    if (_disposed || _progress.isClosed || text.isEmpty) return;
    _progress.add(text);
  }

  void _watch(String id) {
    _chat?.close();
    _tracker.onSession(running: _container.read(chatProvider(id)).running);
    _chat = _container.listen<ChatState>(chatProvider(id), (_, next) => _onChat(next));
  }

  void _onChat(ChatState state) {
    for (final item in state.items) {
      if (item is! ToolChatItem || item.name.isEmpty) continue;
      final step = _stepOf(item);
      if (step != null) _tracker.onStep(step, urgent: item.status == ToolStatus.awaitingApproval);
    }
    // What the agent is still writing is not its answer: only a settled
    // message is taken as one.
    for (final item in state.items) {
      if (item is AssistantChatItem && !item.streaming && item.text.trim().isNotEmpty) {
        _tracker.onResult(item.text);
      }
    }
    _tracker.onSession(running: state.running);
  }

  static String _toolLabel(String rawName) {
    if (!rawName.startsWith('mcp__')) return rawName;
    final lower = rawName.toLowerCase();
    if (lower.contains('screen') || lower.contains('snapshot') || lower.contains('capture') || lower.contains('view')) {
      return '查看屏幕';
    }
    if (lower.contains('click') || lower.contains('tap') || lower.contains('press')) {
      return '点击页面';
    }
    if (lower.contains('swipe') || lower.contains('scroll') || lower.contains('drag')) {
      return '滑动页面';
    }
    if (lower.contains('input') || lower.contains('type') || lower.contains('text')) {
      return '输入内容';
    }
    if (lower.contains('open') || lower.contains('launch') || lower.contains('start')) {
      return '打开应用';
    }
    if (lower.contains('back') || lower.contains('home')) {
      return '切换页面';
    }
    if (lower.contains('wait') || lower.contains('sleep')) {
      return '等待页面加载';
    }
    return '操作手机';
  }

  static String? _stepOf(ToolChatItem item) {
    final label = _toolLabel(item.name);
    switch (item.status) {
      case ToolStatus.running:
        return '正在执行$label';
      case ToolStatus.streaming:
        return null;
      case ToolStatus.awaitingApproval:
        return '在手机上等你确认$label';
      case ToolStatus.succeeded:
        return '$label已完成';
      case ToolStatus.failed:
        return '$label没有成功';
      case ToolStatus.denied:
        return '$label被拒绝了';
      case ToolStatus.cancelled:
        return '$label被中断了';
    }
  }

  /// Stops this task only: by its number when the phone has given one, else by
  /// the independent session it runs in — or, before anything went out, by
  /// withdrawing the one request.
  ///
  /// The session belongs to the engine its request was sent to ([_client],
  /// taken when the task was submitted). A connection replaced since then is
  /// another engine that never knew this session: 取消 is not sent to it, and
  /// no stop is claimed for it.
  Future<void> _stop() async {
    final cancel = _tracker.cancelToken;
    final id = _tracker.nativeTaskId;
    try {
      if (id != null) {
        _stoppedTask = id;
        final ok = await _container.read(phoneProvider.notifier).stopTask(taskId: id);
        if (_disposed) return;
        _tracker.onStopReceipt(ok: ok, cancel: cancel);
        final session = _session;
        final owner = _client;
        if (session != null &&
            owner != null &&
            _sameClient(owner) &&
            _container.read(chatProvider(session)).running) {
          unawaited(owner.cancel(session).catchError((Object _) {}));
        }
        return;
      }
      final session = _session;
      if (session == null) {
        // Still being made: _submit withdraws the request the moment it can.
        return;
      }
      if (!_tracker.sent) {
        _tracker.onWithdrawn(cancel: cancel);
        return;
      }
      // The engine that owns the session, never whatever took its place.
      final owner = _client;
      if (owner == null || !_sameClient(owner)) {
        _tracker.onSessionCancelReceipt(ok: false, cancel: cancel);
        return;
      }
      await owner.cancel(session);
      if (_disposed || !_sameClient(owner)) return;
      _tracker.onSessionCancelReceipt(ok: true, cancel: cancel);
    } catch (_) {
      if (_disposed) return;
      if (id != null) {
        _tracker.onStopReceipt(ok: false, cancel: cancel);
      } else {
        _tracker.onSessionCancelReceipt(ok: false, cancel: cancel);
      }
    }
  }

  /// The engine this 取消 was issued against is still the one connected.
  bool _sameClient(DshClient client) {
    final live = _container.read(localConnectionProvider).value?.client;
    return live == null || identical(client, live);
  }

  void _announce(String text) {
    if (_disposed || _announcements.isClosed || text.isEmpty) return;
    _announcements.add(text);
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelTimer?.cancel();
    _chat?.close();
    _chat = null;
    _phone?.close();
    _phone = null;
    _connection?.close();
    _connection = null;
    unawaited(_progress.close());
    unawaited(_link.close());
    unawaited(_announcements.close());
    _tracker.releaseStates();
  }
}