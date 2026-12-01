import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/notify_state.dart' show launchNoticeShownProvider;
import '../../state/update_state.dart';
import 'update_sheet.dart';

/// Mounted once in the home shell; draws nothing.
///
/// A few seconds after launch (the engine starts first) it runs the daily
/// automatic check and offers the sheet when there's a version the person
/// hasn't skipped. It also tells the controller when the app comes back to
/// the front, which continues an install waiting on the "install unknown
/// apps" permission.
///
/// DSH-LIVE 定制版不跑这一步：它检查的是原作者仓库里的原版 DSH Go，装上就会和
/// 这个版本变成两台同包名的应用。手动检查（设置 → 关于）照旧可用。
class UpdateLaunchCheck extends ConsumerStatefulWidget {
  const UpdateLaunchCheck({super.key, this.delay = const Duration(seconds: 6)});

  final Duration delay;

  @override
  ConsumerState<UpdateLaunchCheck> createState() => _UpdateLaunchCheckState();
}

class _UpdateLaunchCheckState extends ConsumerState<UpdateLaunchCheck> {
  Timer? _timer;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.delay, () => unawaited(_run()));
    _lifecycle = AppLifecycleListener(onResume: () => unawaited(ref.read(appUpdateProvider.notifier).onAppResumed()));
  }

  @override
  void dispose() {
    _timer?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  /// 启动时自动检查的开关。
  ///
  /// DSH-LIVE 是自建定制版：自动检查会去原作者仓库比对原版 DSH Go，一装就是
  /// 同包名双胞胎，登录态与本地模型都可能被顶掉。所以这里默认关闭，只保留
  /// 设置 → 关于 里的手动检查。要恢复，把 [launchAutoCheckEnabled] 设为 true。
  static const launchAutoCheckEnabled = false;

  Future<void> _run() async {
    if (!mounted) return;
    if (!launchAutoCheckEnabled) return;
    final offer = await ref.read(appUpdateProvider.notifier).autoCheckIfDue();
    if (!offer || !mounted) return;
    // Don't cover a page or sheet the person is in, or interrupt typing (raw
    // view insets: a Scaffold on the way may have consumed the keyboard's).
    // The mark in 设置 → 关于 stays either way.
    if (ModalRoute.of(context)?.isCurrent == false || View.of(context).viewInsets.bottom > 0) return;
    ref.read(launchNoticeShownProvider.notifier).set(true);
    await showUpdateSheet(context);
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
