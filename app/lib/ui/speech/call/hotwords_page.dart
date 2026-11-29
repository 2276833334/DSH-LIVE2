import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../state/hotword_db_state.dart';
import '../../../voice/voice_hotword_db.dart';
import '../../settings/settings_widgets.dart';
import '../../shell/page_frame.dart';

class HotwordsPage extends ConsumerStatefulWidget {
  const HotwordsPage({super.key});

  @override
  ConsumerState<HotwordsPage> createState() => _HotwordsPageState();
}

class _HotwordsPageState extends ConsumerState<HotwordsPage> {
  final _input = TextEditingController();
  HotwordLayer _layer = HotwordLayer.personal;
  String? _notice;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final text = _input.text.trim();
    if (text.isEmpty) return;
    await ref.read(hotwordDbProvider.notifier).addManual(text, layer: _layer);
    if (!mounted) return;
    _input.clear();
    setState(() => _notice = '已添加到热词库');
  }

  Future<void> _learnNow() async {
    final summary = await ref.read(hotwordDbProvider.notifier).learnFromDebugSamples();
    if (!mounted) return;
    setState(() => _notice = summary);
  }

  Future<void> _rescanApps() async {
    await ref.read(hotwordDbProvider.notifier).refresh();
    if (!mounted) return;
    setState(() => _notice = '已重新扫描手机已装应用');
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(hotwordDbProvider);
    final db = state.database;
    final controls = db.entries.where((e) => e.layer == HotwordLayer.control).toList();
    final personal = db.entries.where((e) => e.layer == HotwordLayer.personal).toList();
    final queries = db.entries.where((e) => e.layer == HotwordLayer.query).toList();
    final apps = db.entries.where((e) => e.layer == HotwordLayer.app).toList();

    Widget buildChips(List<HotwordEntry> items) {
      if (items.isEmpty) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: SettingsMetrics.inset, vertical: 10),
          child: Text('暂无词条', style: Theme.of(context).textTheme.bodySmall),
        );
      }
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: SettingsMetrics.inset, vertical: 8),
        child: Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final e in items)
              InputChip(
                label: Text(
                  e.source == HotwordSource.aiLearned
                      ? '${e.phrase} · AI'
                      : e.source == HotwordSource.manual
                          ? '${e.phrase} · 手动'
                          : e.phrase,
                ),
                onDeleted: e.source == HotwordSource.builtin
                    ? null
                    : () => unawaited(ref.read(hotwordDbProvider.notifier).removePhrase(e.phrase)),
              ),
          ],
        ),
      );
    }

    return AppPage.list(
      title: '活水热词库',
      children: [
        SettingsSection(
          title: 'AI 自我迭代',
          children: [
            SettingsSwitchTile(
              title: '通话后 AI 自动总结更新热词',
              subtitle: '自动沉淀你的专属专词、控制习惯与高频查询词',
              value: db.autoLearn,
              onChanged: (on) => unawaited(ref.read(hotwordDbProvider.notifier).setAutoLearn(on)),
            ),
            SettingsTile(
              title: state.learning ? '正在从历史通话日志学习…' : '从历史通话日志立即学习',
              subtitle: _notice ?? state.lastLearnSummary ?? '复用现有 DeepSeek 快速提炼专属热词',
              onTap: state.learning ? null : _learnNow,
            ),
            SettingsTile(
              title: '重新扫描手机已装应用',
              subtitle: '当前已收录 ${apps.length} 个应用名称',
              onTap: _rescanApps,
            ),
          ],
        ),
        SettingsSection(
          title: '手动添加热词',
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(SettingsMetrics.inset, 8, SettingsMetrics.inset, 4),
              child: SegmentedButton<HotwordLayer>(
                segments: const [
                  ButtonSegment(value: HotwordLayer.personal, label: Text('个人专词')),
                  ButtonSegment(value: HotwordLayer.control, label: Text('控制习惯')),
                  ButtonSegment(value: HotwordLayer.query, label: Text('查询词')),
                ],
                selected: {_layer},
                onSelectionChanged: (s) => setState(() => _layer = s.first),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(SettingsMetrics.inset, 6, SettingsMetrics.inset, 12),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      decoration: const InputDecoration(
                        hintText: '用逗号或换行分隔，如：无极电竞、温柔翻唱',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(onPressed: _add, child: const Text('添加')),
                ],
              ),
            ),
          ],
        ),
        SettingsSection(
          title: '第 1 层 · 控制口令（${controls.length}）',
          children: [buildChips(controls)],
        ),
        SettingsSection(
          title: '第 3 层 · 专属个人词（${personal.length}）',
          children: [buildChips(personal)],
        ),
        SettingsSection(
          title: '第 4 层 · 高频查询词（${queries.length}）',
          children: [buildChips(queries)],
        ),
        SettingsSection(
          title: '第 2 层 · 手机已装应用（${apps.length}）',
          children: [buildChips(apps)],
        ),
      ],
    );
  }
}
