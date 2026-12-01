import 'dart:async';

import 'package:dsh_app/phone/phone_channel.dart';
import 'package:dsh_app/speech/call/browser_call_task.dart';
import 'package:dsh_app/state/android_features.dart' show operatingSystemProvider;
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../phone/support.dart' as phone;

/// A client whose session creation, one prompt and cancel are recorded.
class _Recorder extends DshClient {
  _Recorder(this.session) : super(DshConnection(Uri.parse('http://127.0.0.1:9')));

  final String session;
  final prompts = <({String text, bool autoApprove})>[];
  final cancelled = <String>[];

  /// When true, `cancel` waits for a gate the test completes: a receipt that
  /// arrives later than the call that asked for it.
  bool delayCancel = false;
  final cancelGates = <Completer<void>>[];

  @override
  Future<String> prompt(String sessionId, String text, {List<PromptImage> images = const [], List<String> fileReceiptIds = const [], String? requestId, PromptMode mode = PromptMode.queue, String? timeZone}) async {
    prompts.add((text: text, autoApprove: false));
    return 'request-1';
  }

  @override
  Future<void> cancel(String sessionId) async {
    cancelled.add(sessionId);
    if (!delayCancel) return;
    final gate = Completer<void>();
    cancelGates.add(gate);
    await gate.future;
  }
}

/// Session creation without a host: the one session this call makes.
class _Created extends SessionsController {
  _Created(this.session);

  final String session;

  /// A session still being made: 取消 may arrive before it exists.
  Completer<void>? gate;

  /// How many sessions this call asked for.
  int created = 0;

  @override
  Future<List<SessionSummary>> build() async => const [];

  @override
  Future<String> createForConnection(HostConnection conn, {required bool Function() isCurrent, bool autoApprove = true}) async {
    created++;
    final wait = gate;
    if (wait != null) await wait.future;
    if (!isCurrent()) throw StateError('superseded');
    return session;
  }

  @override
  Future<String> create({bool autoApprove = true}) async => session;
}

class _Local extends LocalConnectionController {
  _Local(this.client);
  DshClient client;

  @override
  Future<HostConnection?> build() async => HostConnection(client: client, label: '本机', isLocal: true);

  /// The engine this app talks to replaced (a restart, a new token): the
  /// connection after the swap is a different client that never knew the old
  /// session.
  void replace(DshClient next) {
    client = next;
    state = AsyncData(HostConnection(client: next, label: '本机', isLocal: true));
  }

  /// 三期: the local engine went away (the app lost it), then came back on the
  /// same client — what the call reports without treating it as the task ending.
  void drop() => state = const AsyncData(null);

  void back() => state = AsyncData(HostConnection(client: client, label: '本机', isLocal: true));
}

class _LocalHosts extends HostsController {
  @override
  HostsState build() => const HostsState();
}

/// The task's own conversation as the call reads it: no engine, no stream.
class _TaskChat extends ChatController {
  _TaskChat(super.sessionId);

  @override
  ChatState build() => const ChatState(loading: false);
}

/// The same conversation, written by the test: what the task's session
/// publishes (a tool event, a draft, the settled text, the turn ending).
class _LiveChat extends ChatController {
  _LiveChat(super.sessionId);

  @override
  ChatState build() => const ChatState(loading: false);

  void emit(ChatState next) => state = next;
}

AssistantChatItem reply(String text, {required bool streaming, int seq = 1}) =>
    AssistantChatItem(id: 'a$seq', text: text, reasoning: '', seq: seq, streaming: streaming);

ToolChatItem tool(String name, ToolStatus status) =>
    ToolChatItem(callId: 't$name', name: name, arguments: '', status: status);

Future<void> settle() => pumpEventQueue();

/// One native status push: this call's session, [id], in the state given.
PhoneTaskStatus task(
  int id, {
  required String session,
  bool active = false,
  bool stopped = false,
  String completion = 'unknown',
  bool settling = false,
  bool retiring = false,
  bool draining = false,
  bool finishing = false,
  int pendingCalls = 0,
  PhoneAppWait? waitingForApp,
  String? waitingForScreen,
  bool paused = false,
  bool cleanupFailed = false,
  String? ownerSessionId,
}) => PhoneTaskStatus(
  id: id,
  sessionId: session,
  active: active,
  stopped: stopped,
  completion: completion,
  settling: settling,
  retiring: retiring,
  draining: draining,
  finishing: finishing,
  pendingCalls: pendingCalls,
  waitingForApp: waitingForApp,
  waitingForScreen: waitingForScreen,
  paused: paused,
  cleanupFailed: cleanupFailed,
  ownerSessionId: ownerSessionId,
);

void main() {
  group('the words', () {
    test('a named browser, a reading verb and a public page make the task', () {
      final asked = browserTaskRequest('打开夸克，查公开页面上的营业时间');
      expect(asked, isNotNull);
      expect(asked!.app, '夸克');
      expect(asked.opening, contains('夸克'));
      expect(asked.prompt, contains('公开页面上的营业时间'));
      // 能不能登录 / 付款 / 下载由「手机操控」的权限设置统一把关，
      // 语音这一层只把请求如实转达。
      expect(asked.prompt, contains('手机操控的权限设置'));
      expect(asked.prompt, isNot(contains('不要登录')));
      expect(asked.prompt, isNot(contains('不要下载')));
      // 浏览器 without a name, and Chrome said in English.
      expect(browserTaskRequest('用浏览器查一下官网的营业时间')?.app, isNull);
      expect(browserTaskRequest('open chrome and read the opening hours')?.app, 'Chrome');
    });

    test('没有围绕浏览器与公开页面的话不算浏览器任务', () {
      for (final said in [
        '今天天气怎么样',
        '帮我查一下明天开会要带什么',
        '别用浏览器查官网了，直接说',
        '不要用夸克查了',
        '',
      ]) {
        expect(browserTaskRequest(said), isNull, reason: said);
      }
    });

    test('登录 / 付款 / 下载这些不再在语音这一层被拦，交给手机操控权限体系把关', () {
      // 以前这些句子被 _refused 直接打回普通聊天；现在它们照样是一个浏览器任务，
      // 能不能做由「手机操控」的权限与确认规则当场判定。
      for (final said in [
        '打开夸克查一下官网的营业时间，顺便看看登录后的订单',
        '用夸克看一下官网营业时间，帮我下载下来',
        '打开夸克查官网价格，顺便把它填到表单里',
        '用浏览器查一下营业时间然后下单',
      ]) {
        expect(browserTaskRequest(said), isNotNull, reason: said);
        expect(isRefusedBrowserTaskText(said), isFalse, reason: said);
      }
    });

    test('明确否定词仍然拦截', () {
      for (final said in [
        '别打开夸克',
        '不要用夸克',
        '不用打开浏览器',
        '别用浏览器',
      ]) {
        expect(isRefusedBrowserTaskText(said), isTrue, reason: said);
      }
      // 没有否定词的普通请求不算拦截。
      for (final said in ['打开夸克查营业时间', '帮我登录后看订单']) {
        expect(isRefusedBrowserTaskText(said), isFalse, reason: said);
      }
      // 「登录后看订单」不算任务是因为它没有公开页面要素，
      // 不是因为登录被拦：两件事要分开看。
      expect(browserTaskRequest('帮我登录后看订单'), isNull);
      // 同一句里只要有真正的读取动词与公开页面，登录字眼本身不再拦它。
      expect(browserTaskRequest('打开夸克查官网营业时间，顺便看看登录后的订单'), isNotNull);
    });

    test('tolerates browser ASR homophones and natural public queries', () {
      expect(browserTaskRequest('打开跨克查一下营业时间')?.app, '夸克');
      expect(browserTaskRequest('用夸克搜一下今天迪士尼门票多少钱')?.app, '夸克');
    });
  });

  group('the tracker', () {
    late BrowserTaskTracker tracker;
    late List<String> said;

    setUp(() {
      said = [];
      tracker = BrowserTaskTracker()..say = said.add;
      tracker.beginSubmitting();
      tracker.bindSession('s1');
    });

    test('submitting and waiting: no step is said as no step', () {
      expect(tracker.stage, BrowserTaskStage.submitting);
      expect(tracker.progress, '任务还在提交，稍等一下。');
      tracker.onTasks([task(7, session: 's1')]);
      expect(tracker.stage, BrowserTaskStage.waiting);
      expect(tracker.nativeTaskId, 7);
      expect(tracker.progress, '已经交给手机了，还没开始动。');
      // A known wait is what the progress then says.
      tracker.onTasks([task(7, session: 's1', waitingForApp: PhoneAppWait.fromValue({'kind': 'unknown'}))]);
      expect(tracker.progress, contains('切到前台'));
      expect(said, isEmpty, reason: 'nothing happened that the person has to hear');
    });

    test('a running task with no tool event: progress says so instead of inventing', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      expect(tracker.stage, BrowserTaskStage.running);
      expect(tracker.progress, '任务还在跑，还没有具体步骤。');
    });

    test('an actual tool event is the progress', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.onStep('正在执行 phone_click');
      expect(tracker.progress, '到目前为止：正在执行 phone_click。');
    });

    test('a completion is spoken once; the same terminal again changes nothing', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.onResult('这家店营业到晚上十点。');
      tracker.onTasks([task(7, session: 's1', completion: 'completed')]);
      expect(tracker.stage, BrowserTaskStage.done);
      expect(said, ['任务做完了：这家店营业到晚上十点。']);
      // A repeated terminal (the status is re-sampled) is not a second ending.
      tracker.onTasks([task(7, session: 's1', completion: 'completed')]);
      tracker.onSession(running: false);
      expect(said, hasLength(1));
    });

    test('not settled yet: no terminal is spoken for', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      for (final half in [
        task(7, session: 's1', completion: 'completed', draining: true),
        task(7, session: 's1', completion: 'completed', finishing: true),
        task(7, session: 's1', completion: 'completed', settling: true),
        task(7, session: 's1', completion: 'completed', retiring: true),
        task(7, session: 's1', completion: 'completed', pendingCalls: 1),
      ]) {
        tracker.onTasks([half]);
        expect(tracker.stage, BrowserTaskStage.running, reason: half.toString());
      }
      expect(said, isEmpty);
    });

    test('a session going quiet is not an ending for a bound task', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.onSession(running: false);
      expect(tracker.stage, BrowserTaskStage.running);
      expect(said, isEmpty, reason: 'the phone may still be finishing');
    });

    test('another conversation\'s task is never this call\'s', () {
      tracker.onTasks([
        task(9, session: 'other', active: true),
        task(11, session: 'other', completion: 'completed'),
      ]);
      expect(tracker.nativeTaskId, isNull);
      expect(tracker.stage, BrowserTaskStage.submitting);
      expect(said, isEmpty);
    });

    test('after binding, a later task in the same session is not this one', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.onStep('正在执行 phone_open_app');
      // The task ends, and another begins in the same session.
      tracker.onTasks([task(8, session: 's1', active: true)]);
      expect(tracker.nativeTaskId, 7);
      expect(tracker.stage, BrowserTaskStage.running);
      expect(tracker.progress, contains('phone_open_app'));
    });

    test('取消 waits for the task\'s own stopped-and-cleaned end', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.beginCancel();
      expect(tracker.cancelling, isTrue);
      expect(tracker.progress, contains('正在取消'));
      // The stop's true is a receipt, not the ending.
      tracker.onStopReceipt(ok: true);
      expect(tracker.stage, BrowserTaskStage.cancelling);
      // Still active: nothing to announce yet.
      tracker.onTasks([task(7, session: 's1', active: true)]);
      expect(tracker.stage, BrowserTaskStage.cancelling);
      // Stopped but not cleaned up: still not the ending.
      tracker.onTasks([task(7, session: 's1', stopped: true, draining: true)]);
      expect(tracker.stage, BrowserTaskStage.cancelling);
      tracker.onTasks([task(7, session: 's1', stopped: true, cleanupFailed: true)]);
      expect(tracker.stage, BrowserTaskStage.cancelling);
      expect(said, isEmpty);
      tracker.onTasks([task(7, session: 's1', stopped: true)]);
      expect(tracker.stage, BrowserTaskStage.cancelled);
      expect(said.single, contains('已取消'));
    });

    test('取消 refused: said as it is, and the task goes on', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.beginCancel();
      tracker.onStopReceipt(ok: false);
      expect(tracker.stage, BrowserTaskStage.running);
      expect(tracker.cancelling, isFalse);
      expect(said.single, contains('还在跑'));
      // The task ends normally afterwards: its own ending still counts.
      tracker.onTasks([task(7, session: 's1', completion: 'completed')]);
      expect(tracker.stage, BrowserTaskStage.done);
    });

    test('a stop that was never confirmed stops claiming 正在取消', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.beginCancel();
      tracker.onCancelTimeout();
      expect(tracker.cancelling, isFalse);
      expect(said.single, contains('没等到'));
    });

    test('完成 and 取消 interleaved: one ending, and it is the real one', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.beginCancel();
      tracker.onStopReceipt(ok: true);
      // The task happened to finish just as the stop went in.
      tracker.onTasks([task(7, session: 's1', completion: 'completed')]);
      expect(tracker.stage, BrowserTaskStage.done);
      expect(said, hasLength(1));
      tracker.onTasks([task(7, session: 's1', stopped: true)]);
      expect(said, hasLength(1), reason: 'a stopped terminal after the end speaks no new ending');
    });

    test('a task stopped on the phone itself is an ending of its own', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.onTasks([task(7, session: 's1', stopped: true)]);
      expect(tracker.stage, BrowserTaskStage.cancelled);
      expect(said.single, contains('手机上被停掉'));
    });

    test('a failure is said with what the session last said', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.onResult('页面打不开。');
      tracker.onTasks([task(7, session: 's1', completion: 'other')]);
      expect(tracker.stage, BrowserTaskStage.failed);
      expect(said.single, '任务没有完成：页面打不开。');
    });

    test('nothing was sent: the call says why', () {
      tracker.submitFailed('本机引擎还没连上');
      expect(tracker.stage, BrowserTaskStage.failed);
      expect(said.single, contains('本机引擎还没连上'));
    });

    test('取消 before the one request went out withdraws it: nothing is sent', () {
      expect(tracker.canSend, isTrue);
      final cancel = tracker.beginCancel();
      tracker.onWithdrawn(cancel: cancel);
      expect(tracker.stage, BrowserTaskStage.cancelled);
      expect(said.single, contains('撤回'));
      expect(tracker.canSend, isFalse, reason: 'a withdrawn task is never sent later');
    });

    test('no task number: the session going quiet before the receipt is not lost', () async {
      // Acts, 取消 goes in, and the turn ends before the stop's answer.
      tracker.onSession(running: true);
      final cancel = tracker.beginCancel();
      tracker.onSession(running: false);
      expect(tracker.stage, BrowserTaskStage.cancelling, reason: 'the answer is not in yet');
      tracker.onSessionCancelReceipt(ok: true, cancel: cancel);
      expect(tracker.stage, BrowserTaskStage.cancelled);
      expect(said.single, contains('已取消'));
    });

    test('no task number: the receipt first, the quiet turn after it', () async {
      tracker.onSession(running: true);
      final cancel = tracker.beginCancel();
      tracker.onSessionCancelReceipt(ok: true, cancel: cancel);
      expect(tracker.stage, BrowserTaskStage.cancelling);
      tracker.onSession(running: false);
      expect(tracker.stage, BrowserTaskStage.cancelled);
      expect(said.single, contains('已取消'));
    });

    test('the idle state from before 取消 is never a terminal', () async {
      // Nothing ever ran: the idle it started in is not an end.
      tracker.onSession(running: false);
      final cancel = tracker.beginCancel();
      tracker.onSession(running: false);
      tracker.onSessionCancelReceipt(ok: true, cancel: cancel);
      expect(tracker.stage, BrowserTaskStage.cancelling);
      expect(said, isEmpty);
    });

    test('a cancel receipt refused while no number is known: the task goes on', () {
      tracker.onSession(running: true);
      final cancel = tracker.beginCancel();
      tracker.onSessionCancelReceipt(ok: false, cancel: cancel);
      expect(tracker.stage, BrowserTaskStage.running);
      expect(tracker.cancelling, isFalse);
      expect(said.single, contains('还在手机上跑'));
    });

    test('a stale receipt from an older cancel never touches the task now', () {
      tracker.markSent();
      tracker.onTasks([task(7, session: 's1', active: true)]);
      final first = tracker.beginCancel();
      tracker.onCancelTimeout(cancel: first);
      expect(tracker.stage, BrowserTaskStage.running);
      tracker.onTasks([task(7, session: 's1', completion: 'completed')]);
      expect(tracker.stage, BrowserTaskStage.done);
      final before = said.length;
      // Another task of this call.
      tracker.beginSubmitting();
      tracker.bindSession('s2');
      tracker.markSent();
      tracker.onTasks([task(8, session: 's2', active: true)]);
      final second = tracker.beginCancel();
      expect(second, greaterThan(first));
      // The old request's answers arrive late: neither is this task's.
      tracker.onStopReceipt(ok: true, cancel: first);
      tracker.onSessionCancelReceipt(ok: true, cancel: first);
      expect(tracker.cancelling, isTrue, reason: 'the new cancel is still waiting');
      expect(said, hasLength(before));
      tracker.onStopReceipt(ok: true, cancel: second);
      tracker.onTasks([task(8, session: 's2', stopped: true)]);
      expect(tracker.stage, BrowserTaskStage.cancelled);
    });

    test('a native completion waits for the session\'s own closing text', () {
      tracker.markSent();
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.onSession(running: true);
      // The phone stopped acting, but the turn is still writing: not the answer.
      tracker.onTasks([task(7, session: 's1', completion: 'completed')]);
      expect(tracker.stage, BrowserTaskStage.running);
      expect(tracker.progress, contains('等它把结果说完'));
      expect(said, isEmpty);
      tracker.onResult('这家店星期天也开门，上午十点到晚上八点。');
      tracker.onSession(running: false);
      expect(tracker.stage, BrowserTaskStage.done);
      expect(said.single, '任务做完了：这家店星期天也开门，上午十点到晚上八点。');
    });

    test('a failure waits for the closing text too, and says the real state without one', () {
      tracker.markSent();
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.onSession(running: true);
      tracker.onTasks([task(7, session: 's1', completion: 'other')]);
      expect(tracker.stage, BrowserTaskStage.running);
      tracker.onSession(running: false);
      expect(tracker.stage, BrowserTaskStage.failed);
      expect(said.single, '任务没有完成，也没有拿到结果。');
    });

    test('a settled message before the terminal is the result; nothing else is', () {
      tracker.markSent();
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.onSession(running: true);
      tracker.onResult('营业时间：每天十点到二十二点。');
      tracker.onTasks([task(7, session: 's1', completion: 'completed')]);
      tracker.onSession(running: false);
      expect(tracker.stage, BrowserTaskStage.done);
      expect(tracker.progress, '任务做完了：营业时间：每天十点到二十二点。');
    });

    test('acting and waiting for the foreground at once: the wait is said', () {
      tracker.markSent();
      tracker.onTasks([
        task(7, session: 's1', active: true, waitingForApp: PhoneAppWait.fromValue({'kind': 'known', 'packageName': '夸克'})),
      ]);
      expect(tracker.stage, BrowserTaskStage.running);
      expect(tracker.progress, contains('等你把 夸克 切到前台'));
      expect(tracker.progress, isNot(contains('还没有具体步骤')));
      // A later push of the same wait is still the latest news.
      tracker.onStep('正在执行 phone_click');
      tracker.onTasks([
        task(7, session: 's1', active: true, waitingForApp: PhoneAppWait.fromValue({'kind': 'known', 'packageName': '夸克'})),
      ]);
      expect(tracker.progress, contains('切到前台'));
    });

    // 四期 P4-A2: 页面显示的状态是同一个 tracker 的只读值；它不是终态判断的新来源，
    // 也不受三期观察开关控制。
    test('四期 · 状态值：没有任务为空，有任务按真实阶段走，未观察也有', () {
      final fresh = BrowserTaskTracker();
      expect(fresh.state, isNull, reason: '没有任务就没有状态');
      expect(tracker.observing, isFalse, reason: '没打开观察');
      expect(tracker.state, const CallTaskState(stage: BrowserTaskStage.submitting));
      tracker.onTasks([task(7, session: 's1')]);
      expect(tracker.state, const CallTaskState(stage: BrowserTaskStage.waiting));
      tracker.onTasks([task(7, session: 's1', active: true)]);
      expect(tracker.state!.stage, BrowserTaskStage.running);
      tracker.beginCancel();
      expect(tracker.state!.stage, BrowserTaskStage.cancelling);
      expect(tracker.state!.ended, isFalse, reason: '取消中不是终态');
      // 取消回执不是终态。
      tracker.onStopReceipt(ok: true);
      expect(tracker.state!.stage, BrowserTaskStage.cancelling);
      // 只有本任务自己的真实终态才算结束。
      tracker.onTasks([task(7, session: 's1', stopped: true)]);
      expect(tracker.state!.stage, BrowserTaskStage.cancelled);
      expect(tracker.state!.ended, isTrue);
      expect(said.single, contains('已取消'));
    });

    test('四期 · 别人的任务和别的号码的终态事件串不进这个任务的状态', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      final before = tracker.state;
      tracker.onTasks([
        task(9, session: 'other', active: true),
        task(9, session: 'other', completion: 'completed'),
        // 同一个会话里后出现的另一个任务号码：不是这个任务的终态。
        task(11, session: 's1', completion: 'completed'),
      ]);
      expect(tracker.state, before, reason: '别的任务的事件不串进来');
      expect(tracker.state!.ended, isFalse);
      expect(said, isEmpty);
    });

    test('四期 · 断线未确认：不是终态，找回后回到原样', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.setEngineUnconfirmed(true);
      expect(tracker.state!.unconfirmed, isTrue);
      expect(tracker.state!.ended, isFalse, reason: '未确认不是做完也不是取消');
      tracker.setEngineUnconfirmed(false);
      expect(tracker.state, const CallTaskState(stage: BrowserTaskStage.running));
      expect(tracker.state!.unconfirmed, isFalse);
    });

    test('四期 · 断链与取消回执交错：两者都不是取消，只有本任务的真实终态收口', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      final cancel = tracker.beginCancel();
      expect(tracker.state, const CallTaskState(stage: BrowserTaskStage.cancelling));

      // 断链：未确认，仍不是结束。
      tracker.setEngineUnconfirmed(true);
      expect(tracker.state, const CallTaskState(stage: BrowserTaskStage.cancelling, unconfirmed: true));
      expect(tracker.state!.ended, isFalse, reason: '断链不是取消');
      // 停下来的回执只是回执。
      tracker.onStopReceipt(ok: true, cancel: cancel);
      expect(tracker.state!.ended, isFalse);
      expect(tracker.state!.stage, BrowserTaskStage.cancelling);
      expect(tracker.state!.unconfirmed, isTrue, reason: '还不知道它停没停');
      // 会话侧的回执同样不算结束。
      tracker.onSessionCancelReceipt(ok: true, cancel: cancel);
      expect(tracker.state!.ended, isFalse);
      expect(tracker.state!.stage, BrowserTaskStage.cancelling);
      expect(said, isEmpty, reason: '不到真实终态，不说已取消');

      // 任务找回：仍是进行中的取消，不是终态。
      tracker.setEngineUnconfirmed(false);
      expect(tracker.state, const CallTaskState(stage: BrowserTaskStage.cancelling));
      expect(tracker.state!.ended, isFalse);

      // 本任务自己的停止才是收口。
      tracker.onTasks([task(7, session: 's1', stopped: true)]);
      expect(tracker.state!.stage, BrowserTaskStage.cancelled);
      expect(tracker.state!.ended, isTrue);
      expect(tracker.state!.unconfirmed, isFalse);
      expect(said.single, contains('已取消'));
    });

    test('四期 · 断链后别的号码、别的会话的终态都不冒充当前任务', () {
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.setEngineUnconfirmed(true);
      final pending = tracker.state;
      expect(pending!.unconfirmed, isTrue);
      // 同一个会话里更晚的号码、别人的任务：都不是这个任务的终态。
      tracker.onTasks([
        task(9, session: 'other', completion: 'completed'),
        task(9, session: 'other', stopped: true),
        task(8, session: 's1', stopped: true),
        task(8, session: 's1', completion: 'completed'),
      ]);
      expect(tracker.state, pending, reason: '旧任务与别的任务的终态不冒充当前任务');
      expect(tracker.state!.ended, isFalse);
      expect(tracker.state!.unconfirmed, isTrue);
      expect(said, isEmpty);
      // 这个任务真实的结束仍然收口，且不再是未确认。
      tracker.onTasks([task(7, session: 's1', completion: 'completed')]);
      expect(tracker.state!.stage, BrowserTaskStage.done);
      expect(tracker.state!.ended, isTrue);
      expect(tracker.state!.unconfirmed, isFalse);
    });

    test('a repeated terminal after the end speaks no second ending, and late text changes nothing', () {
      tracker.markSent();
      tracker.onTasks([task(7, session: 's1', active: true)]);
      tracker.onResult('营业到晚上十点。');
      tracker.onTasks([task(7, session: 's1', completion: 'completed')]);
      tracker.onTasks([task(7, session: 's1', completion: 'completed')]);
      tracker.onResult('迟到的另一句');
      tracker.onSession(running: false);
      expect(tracker.stage, BrowserTaskStage.done);
      expect(tracker.progress, '任务做完了：营业到晚上十点。');
      expect(said, hasLength(1));
    });
  });
  group('the runner', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    late phone.FakePhoneNative native;
    late _Recorder client;
    late _Local local;
    late _Created sessions;
    late ProviderContainer container;
    late _LiveChat chat;

    Future<void> make({String session = 'task-session', bool live = false}) async {
      native = phone.FakePhoneNative(status: phone.phoneStatus())..install();
      client = _Recorder(session);
      sessions = _Created(session);
      chat = _LiveChat(session);
      local = _Local(client);
      final conn = HostConnection(client: client, label: '本机', isLocal: true);
      container = ProviderContainer(
        overrides: [
          operatingSystemProvider.overrideWithValue('android'),
          localConnectionProvider.overrideWith(() => local),
          activeConnectionProvider.overrideWithValue(AsyncData(conn)),
          sessionsProvider.overrideWith(() => sessions),
          hostsProvider.overrideWith(_LocalHosts.new),
          chatProvider(session).overrideWith(() => live ? chat : _TaskChat(session)),
        ],
      );
      addTearDown(container.dispose);
      await container.read(localConnectionProvider.future);
      await settle();
    }

    test('a task of its own: a new session, one request, nothing auto-approved', () async {
      await make();
      final runner = BrowserCallTaskRunner(container);
      expect(runner.handles('打开夸克，查公开页面上的营业时间'), isTrue);
      expect(runner.handles('今天天气怎么样'), isFalse);
      final said = await runner.take('打开夸克，查公开页面上的营业时间');
      expect(said, contains('夸克'));
      await settle();
      expect(client.prompts, hasLength(1), reason: 'exactly one request in the task queue');
      expect(client.prompts.single.text, contains('公开页面上的营业时间'));
      expect(client.prompts.single.autoApprove, isFalse);
      expect(client.session, 'task-session');
      // An ordinary sentence of the call is never forwarded there.
      expect(runner.handles('今天天气怎么样'), isFalse);
      runner.dispose();
    });

    test('查询进度 reads the task\'s own words; the chat sees none of them', () async {
      await make();
      final runner = BrowserCallTaskRunner(container);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      // The phone has not started acting: the progress says exactly that.
      expect(runner.handles('查到哪了'), isTrue);
      expect(await runner.take('查到哪了'), '任务还在提交，稍等一下。');
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(await runner.take('查到哪了'), contains('还没有具体步骤'));
      expect(client.prompts, hasLength(1));
      runner.dispose();
    });

    test('取消 with a known task number stops only that task, and waits for its end', () async {
      await make();
      final runner = BrowserCallTaskRunner(container, cancelWait: const Duration(seconds: 30));
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
          {'id': 5, 'sessionId': 'someone-else', 'active': true},
        ],
      });
      await settle();
      expect(runner.cancelling, isFalse);
      final said = await runner.take('别做了');
      expect(said, '正在取消。');
      await settle();
      final stopped = native.callsOf('stopTask').map((c) => (c.arguments as Map)['taskId']).toList();
      expect(stopped, [4], reason: 'only this call\'s task');
      // The receipt is not the ending.
      expect(runner.cancelling, isTrue);
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'stopped': true, 'active': false},
          {'id': 5, 'sessionId': 'someone-else', 'active': true},
        ],
      });
      await settle();
      expect(runner.cancelling, isFalse);
      expect(runner.status, contains('取消'));
      runner.dispose();
    });

    test('a refused stop is said as it is, and the task is not claimed stopped', () async {
      await make();
      final runner = BrowserCallTaskRunner(container);
      final heard = <String>[];
      runner.announcements.listen(heard.add);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      // The native side refuses the stop (no module to take it).
      phone.removePhoneNative();
      await runner.take('别做了');
      await settle();
      expect(runner.cancelling, isFalse);
      expect(heard.join(), contains('还在跑'));
      runner.dispose();
    });

    test('a cancel before any task number stops the task\'s own session', () async {
      await make();
      final runner = BrowserCallTaskRunner(container);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      await runner.take('别做了');
      await settle();
      expect(native.callsOf('stopTask'), isEmpty, reason: 'no number to stop yet');
      expect(client.cancelled, ['task-session']);
      expect(runner.cancelling, isTrue, reason: 'a receipt, not the end');
      runner.dispose();
    });

    test('a second public-page request while one runs is answered here, not sent', () async {
      await make();
      final runner = BrowserCallTaskRunner(container);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      expect(client.prompts, hasLength(1));
      // The same kind of request again: the task's own entry answers it (the
      // task is busy) and nothing else is started.
      expect(runner.handles('打开夸克，查官网的营业时间'), isTrue);
      final said = await runner.take('打开夸克，查官网的营业时间');
      expect(said, contains('还没结束'));
      await settle();
      expect(client.prompts, hasLength(1), reason: 'no second operation');
      expect(sessions.created, 1);
      runner.dispose();
    });

    test('取消 while the session is still being made withdraws it: nothing is sent', () async {
      await make();
      sessions.gate = Completer<void>();
      final runner = BrowserCallTaskRunner(container);
      final heard = <String>[];
      runner.announcements.listen(heard.add);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      expect(client.prompts, isEmpty, reason: 'the session does not exist yet');
      expect(await runner.take('别做了'), '正在取消。');
      await settle();
      sessions.gate!.complete();
      await settle();
      expect(client.prompts, isEmpty, reason: 'the one request was withdrawn, never sent');
      expect(client.cancelled, isEmpty, reason: 'there was nothing running to stop');
      expect(runner.cancelling, isFalse);
      expect(heard.join(), contains('撤回'));
      runner.dispose();
    });

    test('a cancel asked twice is one request', () async {
      await make();
      final runner = BrowserCallTaskRunner(container);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(await runner.take('别做了'), '正在取消。');
      expect(await runner.take('取消任务'), '正在取消。');
      await settle();
      expect(native.callsOf('stopTask'), hasLength(1));
      expect(client.cancelled, isEmpty);
      runner.dispose();
    });

    test('a task number that shows up while 取消 is under way is stopped too', () async {
      await make();
      final runner = BrowserCallTaskRunner(container, cancelWait: const Duration(seconds: 30));
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      // Nothing has a number yet: the stop goes to the task's own session.
      expect(await runner.take('别做了'), '正在取消。');
      await settle();
      expect(client.cancelled, ['task-session']);
      expect(native.callsOf('stopTask'), isEmpty);
      // The phone hands the number over while the cancel waits.
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      final stopped = native.callsOf('stopTask').map((c) => (c.arguments as Map)['taskId']).toList();
      expect(stopped, [4], reason: 'the task is still acting; the session stop left it running');
      expect(runner.cancelling, isTrue, reason: 'a receipt is not the end');
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'stopped': true},
        ],
      });
      await settle();
      expect(runner.cancelling, isFalse);
      expect(runner.status, contains('取消'));
      runner.dispose();
    });

    test('the phone\'s completion is not the answer: the session\'s own text is', () async {
      await make(live: true);
      final runner = BrowserCallTaskRunner(container);
      final heard = <String>[];
      runner.announcements.listen(heard.add);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      chat.emit(ChatState(loading: false, running: true, items: [tool('phone_open_app', ToolStatus.running)]));
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(runner.status, contains('phone_open_app'));
      // The phone's action is over; the turn is still writing.
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'completion': 'completed'},
        ],
      });
      await settle();
      expect(heard, isEmpty);
      expect(runner.status, contains('等它把结果说完'));
      // What it is still writing is not the result.
      chat.emit(ChatState(loading: false, running: true, items: [
        tool('phone_open_app', ToolStatus.succeeded),
        reply('我给你打开夸克', streaming: true),
      ]));
      await settle();
      expect(heard, isEmpty);
      chat.emit(ChatState(loading: false, running: false, items: [
        tool('phone_open_app', ToolStatus.succeeded),
        reply('营业时间：每天上午十点到晚上十点。', streaming: false, seq: 2),
      ]));
      await settle();
      expect(heard.single, '任务做完了：营业时间：每天上午十点到晚上十点。');
      expect(runner.status, contains('每天上午十点到晚上十点'));
      runner.dispose();
    });

    test('a completion with no usable text says so, once', () async {
      await make(live: true);
      final runner = BrowserCallTaskRunner(container);
      final heard = <String>[];
      runner.announcements.listen(heard.add);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      chat.emit(ChatState(loading: false, running: true, items: [reply('我看一下', streaming: true)]));
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'completion': 'completed'},
        ],
      });
      await settle();
      chat.emit(ChatState(loading: false, running: false, items: [reply('我看一下', streaming: true)]));
      await settle();
      expect(heard.single, contains('没有拿到可用的结果'));
      // The same terminal again, and late text: nothing new is said.
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'completion': 'completed'},
        ],
      });
      chat.emit(ChatState(loading: false, running: false, items: [reply('迟到的答案', streaming: false)]));
      await settle();
      expect(heard, hasLength(1));
      expect(runner.status, contains('没有拿到可用的结果'));
      runner.dispose();
    });

    test('a cancel receipt arriving after that task ended never touches the next one', () async {
      await make();
      client.delayCancel = true;
      final runner = BrowserCallTaskRunner(container, cancelWait: const Duration(seconds: 30));
      final heard = <String>[];
      runner.announcements.listen(heard.add);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      // 取消 goes to the task's own session (no number known yet), and its
      // answer is still on the way.
      expect(await runner.take('别做了'), '正在取消。');
      await settle();
      expect(client.cancelled, ['task-session']);
      expect(client.cancelGates, hasLength(1));
      // The task happened to finish by itself while that answer was pending.
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'completion': 'completed'},
        ],
      });
      await settle();
      expect(runner.cancelling, isFalse);
      expect(runner.status, contains('做完'));
      // A new task of this call is under way.
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 6, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      final said = heard.length;
      // The old request's answer lands now: it belongs to the task before this
      // one, and the one running now is left alone.
      client.cancelGates.single.complete();
      await settle();
      expect(runner.cancelling, isFalse, reason: 'the new task was never cancelled');
      expect(runner.status, contains('还没有具体步骤'));
      expect(heard, hasLength(said));
      runner.dispose();
    });

    test('取消 after the connection was replaced goes to neither engine, and claims nothing', () async {
      await make();
      final runner = BrowserCallTaskRunner(container, cancelWait: const Duration(seconds: 30));
      final heard = <String>[];
      runner.announcements.listen(heard.add);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      expect(client.prompts, hasLength(1));
      // The engine this task was submitted to is replaced by another one (a
      // restart, a new token): the connection after the swap never knew this
      // session.
      final replacement = _Recorder('task-session');
      local.replace(replacement);
      await settle();

      expect(await runner.take('别做了'), '正在取消。');
      await settle();

      // The old engine is gone and the new one is not the owner: 取消 is not
      // sent to either, and no stop is claimed for either.
      expect(replacement.cancelled, isEmpty, reason: 'the new engine never knew this session');
      expect(client.cancelled, isEmpty, reason: 'the old connection is gone; nothing more goes to it');
      // Nothing proved the stop: said as it is, and no 已取消 is invented.
      expect(runner.cancelling, isFalse);
      expect(runner.status, isNot(contains('取消')));
      expect(heard.join(), contains('没能停止'));
      runner.dispose();
    });

    test('a replaced connection does not take the stop: the task\'s own number still does', () async {
      await make();
      final runner = BrowserCallTaskRunner(container, cancelWait: const Duration(seconds: 30));
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      final replacement = _Recorder('task-session');
      local.replace(replacement);
      await settle();

      expect(await runner.take('别做了'), '正在取消。');
      await settle();
      final stopped = native.callsOf('stopTask').map((c) => (c.arguments as Map)['taskId']).toList();
      expect(stopped, [4], reason: 'the phone stops its own task by number');
      expect(replacement.cancelled, isEmpty);
      expect(client.cancelled, isEmpty);
      runner.dispose();
    });

    test('another conversation\'s task is never reported, ended or cancelled here', () async {
      await make();
      final runner = BrowserCallTaskRunner(container);
      final heard = <String>[];
      runner.announcements.listen(heard.add);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 9, 'sessionId': 'someone-else', 'completion': 'completed'},
          {'id': 10, 'sessionId': 'someone-else', 'stopped': true},
        ],
      });
      await settle();
      expect(heard, isEmpty);
      expect(runner.status, '任务还在提交，稍等一下。', reason: 'nothing of that task is this call\'s');
      runner.dispose();
    });

    // 三期: 进度只在被要求时观察，且只来自这个通话绑定的会话与号码；引擎断开与
    // 恢复都按原样说，不把缺任务当成做完或取消。
    test('三期 · 开关关：状态变化不主动播，仍只在被问时说', () async {
      await make(live: true);
      final runner = BrowserCallTaskRunner(container);
      final watched = <String>[];
      runner.progress.listen(watched.add);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(watched, isEmpty, reason: '没打开观察就一声不出');
      expect(runner.status, contains('还没有具体步骤'), reason: '二期：被问才有状态');
      expect(client.prompts, hasLength(1));
      runner.dispose();
    });

    test('三期 · 开关开：进度只来自本会话与已绑定号码，同一状态不重复', () async {
      await make(live: true);
      final runner = BrowserCallTaskRunner(container);
      final watched = <String>[];
      runner.progress.listen(watched.add);
      runner.observeProgress(true);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      expect(client.prompts, hasLength(1));
      // 到这里为止说的都是这个任务自己的状态（提交中）。
      expect(watched, ['任务还在提交，稍等一下。']);
      // 别人的任务：不是这个通话的，不播。
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 9, 'sessionId': 'someone-else', 'active': true},
        ],
      });
      await settle();
      expect(watched, hasLength(1), reason: '别人的任务不进这个通话');
      // 自己的任务：号码绑定，状态播一次。
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(watched.last, '任务还在跑，还没有具体步骤。');
      final count = watched.length;
      // 同一状态被重采样：不播第二遍。
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(watched, hasLength(count));
      expect(client.prompts, hasLength(1));
      runner.dispose();
    });

    test('三期 · 断线不宣告终态；恢复后仍按原会话与号码，提交次数维持 1', () async {
      await make(live: true);
      final runner = BrowserCallTaskRunner(container);
      final watched = <String>[];
      final link = <String>[];
      runner.progress.listen(watched.add);
      runner.link.listen(link.add);
      runner.observeProgress(true);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(runner.status, '任务还在跑，还没有具体步骤。');
      // 本机引擎断开。
      local.drop();
      await settle();
      expect(link.single, contains('断开'));
      expect(runner.status, isNot(contains('做完')), reason: '断线不是结束');
      expect(runner.status, isNot(contains('取消')));
      expect(runner.cancelling, isFalse);
      expect(client.prompts, hasLength(1));
      // 同一个引擎回来了，任务还在原来那个会话与号码上。
      local.back();
      await settle();
      expect(link.last, contains('继续'));
      expect(client.prompts, hasLength(1), reason: '不重发 prompt');
      expect(sessions.created, 1, reason: '不新建会话');
      expect(runner.status, '任务还在跑，还没有具体步骤。');
      runner.dispose();
    });

    test('三期 · 恢复的是另一个引擎：明确未找回，不宣告成功或取消，不顶替', () async {
      await make(live: true);
      final runner = BrowserCallTaskRunner(container);
      final link = <String>[];
      runner.link.listen(link.add);
      runner.observeProgress(true);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      final replacement = _Recorder('task-session');
      local.replace(replacement);
      await settle();
      expect(link.single, contains('没找回'));
      expect(runner.status, '任务还在跑，还没有具体步骤。', reason: '原任务的状态原样，不被另一个引擎顶替');
      expect(replacement.prompts, isEmpty, reason: '不往新引擎再发一遍');
      expect(client.prompts, hasLength(1));
      expect(runner.cancelling, isFalse);
      runner.dispose();
    });

    test('三期 · 恢复后原任务没找回：明说未确认，不宣告做完或取消', () async {
      await make(live: true);
      final runner = BrowserCallTaskRunner(container);
      final link = <String>[];
      runner.link.listen(link.add);
      runner.observeProgress(true);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      // 手机上已经没有这个任务了。
      native.push({...phone.phoneStatus(), 'taskProtocol': 1, 'tasks': []});
      local.drop();
      await settle();
      local.back();
      await settle();
      expect(link.last, contains('没找回'));
      expect(runner.status, isNot(contains('做完')));
      expect(runner.status, isNot(contains('取消')));
      expect(runner.cancelling, isFalse);
      expect(client.prompts, hasLength(1));
      runner.dispose();
    });

    test('四期 · 取消途中断链：状态不提前变成取消，任务找回不重发，只有真实终态收口', () async {
      await make();
      client.delayCancel = true;
      final runner = BrowserCallTaskRunner(container, cancelWait: const Duration(seconds: 30));
      final heard = <String>[];
      runner.announcements.listen(heard.add);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(await runner.take('别做了'), '正在取消。');
      await settle();
      // 停下来的回执到了（只是回执）。
      expect(native.callsOf('stopTask'), hasLength(1));
      expect(runner.taskState!.stage, BrowserTaskStage.cancelling);
      expect(runner.taskState!.ended, isFalse, reason: '回执不是终态');

      // 本机引擎断开：未确认，仍然不是取消。
      local.drop();
      await settle();
      expect(runner.taskState!.stage, BrowserTaskStage.cancelling);
      expect(runner.taskState!.unconfirmed, isTrue);
      expect(runner.taskState!.ended, isFalse);
      expect(heard, isEmpty, reason: '断链与回执都不说已取消');

      // 同一个引擎回来，任务还在：回到取消中，不重发、不新建会话。
      local.back();
      await settle();
      expect(runner.taskState!.unconfirmed, isFalse);
      expect(runner.taskState!.stage, BrowserTaskStage.cancelling);
      expect(client.prompts, hasLength(1), reason: '断链与找回都不重发');
      expect(sessions.created, 1, reason: '不新建会话');

      // 只有本任务自己的停止是收口。
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'stopped': true},
        ],
      });
      await settle();
      expect(runner.taskState!.stage, BrowserTaskStage.cancelled);
      expect(runner.taskState!.ended, isTrue);
      expect(heard.single, contains('已取消'));
      expect(client.prompts, hasLength(1));
      runner.dispose();
    });

    // 四期 P4-A2: 页面用的状态是只读的同一份事实：不加副作用，也不打开三期观察。
    test('四期 · 只读状态：不打开观察、不重发、不刷新状态、不播报', () async {
      await make(live: true);
      final runner = BrowserCallTaskRunner(container);
      final watched = <String>[];
      final heard = <String>[];
      runner.progress.listen(watched.add);
      runner.announcements.listen(heard.add);
      // 没有任务：页面没有状态可显示。
      expect(runner.taskState, isNull);
      final states = <CallTaskState?>[];
      runner.taskStates.addListener(() => states.add(runner.taskStates.value));

      // 只说一句公开页面请求：一次 prompt、一个会话，和二期一样。
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      expect(client.prompts, hasLength(1));
      expect(sessions.created, 1);
      expect(runner.taskState!.stage, BrowserTaskStage.submitting);
      expect(watched, isEmpty, reason: '读状态不等于打开观察');
      expect(heard, isEmpty, reason: '读状态不说话');
      expect(states, isNotEmpty, reason: '状态变化能送到页面');

      // 手机自己的状态推送：同一个任务号码才认。
      final statusReads = native.callsOf('status').length;
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(runner.taskState!.stage, BrowserTaskStage.running);
      expect(
        native.callsOf('status').length,
        statusReads,
        reason: '页面读状态不再多问手机一次',
      );
      expect(client.prompts, hasLength(1), reason: '不重发');
      expect(sessions.created, 1, reason: '不新建会话');
      expect(watched, isEmpty, reason: '仍没打开观察');
      expect(heard, isEmpty);

      // 别人的任务（哪怕是完成、哪怕是同一个会话里更晚的号码）：状态不动。
      final running = runner.taskState;
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 9, 'sessionId': 'someone-else', 'completion': 'completed'},
          {'id': 12, 'sessionId': 'task-session', 'completion': 'completed'},
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(runner.taskState, running, reason: '别的任务不串进来');
      expect(runner.taskState!.ended, isFalse);
      expect(heard, isEmpty);

      // 本机引擎断开：页面显示未确认，而不是结束。
      local.drop();
      await settle();
      expect(runner.taskState!.unconfirmed, isTrue);
      expect(runner.taskState!.ended, isFalse);
      expect(runner.cancelling, isFalse);
      expect(client.prompts, hasLength(1));

      // 引擎回来，任务还在：回到原样。
      local.back();
      await settle();
      expect(runner.taskState!.unconfirmed, isFalse);
      expect(runner.taskState!.stage, BrowserTaskStage.running);
      expect(watched, isEmpty, reason: '三期观察始终没被打开');
      expect(client.prompts, hasLength(1));
      expect(sessions.created, 1);

      // 真实终态才结束：手机自己报的完成，等的仍是会话自己的收尾文字。
      chat.emit(ChatState(loading: false, running: false, items: [reply('营业到晚上十点。', streaming: false)]));
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'completion': 'completed'},
        ],
      });
      await settle();
      expect(runner.taskState!.stage, BrowserTaskStage.done);
      expect(runner.taskState!.ended, isTrue);
      expect(heard.single, contains('营业到晚上十点'));
      runner.dispose();
      expect(runner.taskState, isNull, reason: '通话结束就不再显示任务');
    });

    test('四期 · 旧任务的终态不冒充当前任务：断链找回后只认重新绑定的号码', () async {
      await make(live: true);
      final runner = BrowserCallTaskRunner(container);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      // 第一个任务结束，这一通又起了第二个。
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'completion': 'completed'},
        ],
      });
      await settle();
      expect(runner.taskState!.stage, BrowserTaskStage.done);
      chat.emit(ChatState(loading: false, running: false, items: [reply('上一次的结果。', streaming: false)]));
      await settle();
      await runner.take('打开夸克，查官网的营业时间');
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 6, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(runner.taskState!.stage, BrowserTaskStage.running);
      // 断链：未确认，但仍是进行中，没有把旧任务的完成搬过来。
      local.drop();
      await settle();
      expect(runner.taskState!.unconfirmed, isTrue);
      expect(runner.taskState!.ended, isFalse, reason: '旧任务的终态不冒充当前任务');
      expect(runner.taskState!.stage, BrowserTaskStage.running);
      // 旧号码的终态（迟到的推送）同样不冒充。
      local.back();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'stopped': true},
          {'id': 6, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      expect(runner.taskState!.stage, BrowserTaskStage.running);
      expect(runner.taskState!.ended, isFalse);
      expect(client.prompts, hasLength(2), reason: '两个任务各一次，断链不重发');
      runner.dispose();
    });

    test('v2: cancel kills both native task and running agent session, and suppresses progress spam', () async {
      await make(live: true);
      final runner = BrowserCallTaskRunner(container, cancelWait: const Duration(seconds: 30));
      final watched = <String>[];
      runner.progress.listen(watched.add);
      runner.observeProgress(true);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      chat.emit(ChatState(loading: false, running: true, items: [tool('mcp__phone__screen', ToolStatus.running)]));
      await settle();
      native.push({
        ...phone.phoneStatus(),
        'taskProtocol': 1,
        'tasks': [
          {'id': 4, 'sessionId': 'task-session', 'active': true},
        ],
      });
      await settle();
      // Routine mcp__phone__screen does not spam proactive progress, while status reads clean Chinese.
      expect(runner.status, contains('查看屏幕'));
      expect(runner.status, isNot(contains('mcp__')));
      final countBeforeCancel = watched.length;

      expect(await runner.take('你别查了，先。'), '正在取消。');
      await settle();
      expect(native.callsOf('stopTask'), hasLength(1));
      expect(client.cancelled, ['task-session'], reason: 'active LLM session must be cancelled too');
      // Even if a tool status arrives while cancelling, no progress is spoken.
      chat.emit(ChatState(loading: false, running: true, items: [tool('mcp__phone__click', ToolStatus.succeeded)]));
      await settle();
      expect(watched, hasLength(countBeforeCancel));
      runner.dispose();
    });

    test('v2: mcp tool names map to clean Chinese and only awaitingApproval triggers proactive progress', () async {
      await make(live: true);
      final runner = BrowserCallTaskRunner(container);
      final watched = <String>[];
      runner.progress.listen(watched.add);
      runner.observeProgress(true);
      await runner.take('打开夸克，查公开页面上的营业时间');
      await settle();
      watched.clear();

      chat.emit(ChatState(loading: false, running: true, items: [tool('mcp__phone__click', ToolStatus.running)]));
      await settle();
      expect(runner.status, contains('点击页面'));
      expect(watched, isEmpty);

      chat.emit(ChatState(loading: false, running: true, items: [tool('mcp__phone__input', ToolStatus.awaitingApproval)]));
      await settle();
      expect(watched.single, contains('等你确认输入内容'));
      runner.dispose();
    });
  });
}