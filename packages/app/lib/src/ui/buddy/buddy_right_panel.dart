import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../theme.dart';
import '../segmented_tab_bar.dart';
import '../toast.dart';

/// Right-hand inspector panel when a Buddy is selected.
///
/// Surfaces Buddy's live SQLite state across three tabs:
/// - **Memos**: working memory injected into fresh sessions, with budget bar
/// - **Watchers**: attention scripts with 1-click approval, pause, and run now
/// - **Activity**: recent turns (including silent heartbeats) and token usage
class BuddyRightPanel extends StatefulWidget {
  const BuddyRightPanel({
    super.key,
    required this.daemonId,
    required this.buddyId,
    this.initialTab = 0,
  });

  final String daemonId;
  final String buddyId;
  final int initialTab;

  @override
  State<BuddyRightPanel> createState() => _BuddyRightPanelState();
}

class _BuddyRightPanelState extends State<BuddyRightPanel>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(
    length: 3,
    initialIndex: widget.initialTab.clamp(0, 2),
    vsync: this,
  );

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return Material(
      color: scheme.surfaceContainer,
      child: ListenableBuilder(
        listenable: data.buddies,
        builder: (BuildContext context, Widget? _) {
          final List<BuddyMemo> memos = data.buddies.memosFor(
            widget.daemonId,
            widget.buddyId,
          );
          final List<BuddyWatcher> watchers = data.buddies.watchersFor(
            widget.daemonId,
            widget.buddyId,
          );
          final List<BuddyTurn> turns = data.buddies.turnsFor(
            widget.daemonId,
            widget.buddyId,
          );
          final int pendingApprovals = watchers
              .where((BuddyWatcher w) => w.pendingApproval)
              .length;

          return Column(
            children: <Widget>[
              SegmentedTabBar(
                controller: _tabs,
                tabs: <Widget>[
                  Tab(
                    key: const Key('buddy-tab-memos'),
                    height: kSegmentedTabHeight,
                    text: 'Memos (${memos.length})',
                  ),
                  Tab(
                    key: const Key('buddy-tab-watchers'),
                    height: kSegmentedTabHeight,
                    text: pendingApprovals > 0
                        ? 'Watchers ($pendingApprovals!)'
                        : 'Watchers (${watchers.length})',
                  ),
                  const Tab(
                    key: Key('buddy-tab-activity'),
                    height: kSegmentedTabHeight,
                    text: 'Activity',
                  ),
                ],
              ),
              Expanded(
                child: TabBarView(
                  controller: _tabs,
                  children: <Widget>[
                    _MemosTab(
                      daemonId: widget.daemonId,
                      buddyId: widget.buddyId,
                      memos: memos,
                    ),
                    _WatchersTab(
                      daemonId: widget.daemonId,
                      buddyId: widget.buddyId,
                      watchers: watchers,
                    ),
                    _ActivityTab(turns: turns),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _MemosTab extends StatelessWidget {
  const _MemosTab({
    required this.daemonId,
    required this.buddyId,
    required this.memos,
  });

  final String daemonId;
  final String buddyId;
  final List<BuddyMemo> memos;

  Future<void> _showMemoDialog(BuildContext context, [BuddyMemo? existing]) async {
    final AppData data = AppScope.of(context);
    final TextEditingController keyCtrl = TextEditingController(
      text: existing?.key ?? '',
    );
    final TextEditingController contentCtrl = TextEditingController(
      text: existing?.content ?? '',
    );
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: Text(existing == null ? 'Add memo' : 'Edit memo'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TextField(
                controller: keyCtrl,
                decoration: const InputDecoration(
                  labelText: 'Key (optional slug)',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: contentCtrl,
                minLines: 2,
                maxLines: 5,
                maxLength: kMaxBuddyMemoLength,
                decoration: const InputDecoration(
                  labelText: 'Memo content',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    final String keyText = keyCtrl.text.trim();
    final String contentText = contentCtrl.text.trim();
    keyCtrl.dispose();
    contentCtrl.dispose();
    if (ok != true || contentText.isEmpty || !context.mounted) return;
    try {
      await data.buddies.upsertMemo(
        daemonId,
        buddyId,
        id: existing?.id,
        key: keyText.isEmpty ? null : keyText,
        content: contentText,
      );
    } on Object catch (error) {
      if (!context.mounted) return;
      showToast(context, 'Could not save memo: $error', tone: ToastTone.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final int totalBytes = memos.fold<int>(
      0,
      (int sum, BuddyMemo m) => sum + utf8.encode(m.content).length,
    );
    final double ratio = (totalBytes / kMaxBuddyMemosBytes).clamp(0.0, 1.0);

    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 8),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '${memos.length}/$kMaxBuddyMemos · '
                      '${(totalBytes / 1024).toStringAsFixed(1)}/'
                      '${(kMaxBuddyMemosBytes / 1024).toStringAsFixed(1)} KB',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 4),
                    LinearProgressIndicator(value: ratio, minHeight: 3),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                key: const Key('buddy-add-memo'),
                tooltip: 'Add memo',
                icon: const Icon(Icons.add, size: 18),
                onPressed: () => _showMemoDialog(context),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: memos.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(
                      'No memos yet. Memos stay pinned in fresh sessions.',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(10),
                  itemCount: memos.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (BuildContext context, int index) {
                    final BuddyMemo memo = memos[index];
                    return Card(
                      margin: EdgeInsets.zero,
                      child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Row(
                              children: <Widget>[
                                if (memo.key != null && memo.key!.isNotEmpty)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: scheme.primaryContainer,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      memo.key!,
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelSmall
                                          ?.copyWith(
                                            color: scheme.onPrimaryContainer,
                                            fontFamily: 'monospace',
                                          ),
                                    ),
                                  ),
                                const Spacer(),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.edit_outlined, size: 15),
                                  tooltip: 'Edit memo',
                                  onPressed: () =>
                                      _showMemoDialog(context, memo),
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.delete_outline, size: 15),
                                  tooltip: 'Delete memo',
                                  onPressed: () async {
                                    try {
                                      await AppScope.of(context).buddies
                                          .deleteMemo(daemonId, buddyId, memo.id);
                                    } on Object catch (error) {
                                      if (!context.mounted) return;
                                      showToast(
                                        context,
                                        'Delete failed: $error',
                                        tone: ToastTone.error,
                                      );
                                    }
                                  },
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              memo.content,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _WatchersTab extends StatelessWidget {
  const _WatchersTab({
    required this.daemonId,
    required this.buddyId,
    required this.watchers,
  });

  final String daemonId;
  final String buddyId;
  final List<BuddyWatcher> watchers;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final SpeedDialColors colors = Theme.of(context).speedDialColors;
    if (watchers.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            'No watcher scripts yet. Buddy can insert scripts into its '
            '`watchers` table to wake up on triggers.',
            textAlign: TextAlign.center,
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
      );
    }

    // Show pending-approval watchers first so 1-click approval is immediate.
    final List<BuddyWatcher> sorted = List<BuddyWatcher>.of(watchers)
      ..sort((BuddyWatcher a, BuddyWatcher b) {
        if (a.pendingApproval != b.pendingApproval) {
          return a.pendingApproval ? -1 : 1;
        }
        return a.name.compareTo(b.name);
      });

    return ListView.separated(
      padding: const EdgeInsets.all(10),
      itemCount: sorted.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (BuildContext context, int index) {
        final BuddyWatcher w = sorted[index];
        return Card(
          key: Key('buddy-watcher-${w.id}'),
          margin: EdgeInsets.zero,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(
              color: w.pendingApproval ? colors.waitingPermission : colors.border,
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        w.name,
                        style: Theme.of(context).textTheme.titleSmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Switch(
                      value: w.enabled,
                      onChanged: (bool enabled) async {
                        try {
                          await AppScope.of(context).buddies.setWatcherEnabled(
                            daemonId,
                            buddyId,
                            w.id,
                            enabled,
                          );
                        } on Object catch (error) {
                          if (!context.mounted) return;
                          showToast(
                            context,
                            'Update failed: $error',
                            tone: ToastTone.error,
                          );
                        }
                      },
                    ),
                  ],
                ),
                Text(
                  'Every ${w.intervalSeconds}s · ${w.matchKind.wire}'
                  '${w.matchValue != null ? ' (${w.matchValue})' : ''}'
                  '${w.oneShot ? ' · one-shot' : ''}',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(
                      alpha: 0.55,
                    ),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: SelectableText(
                    w.script,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                      fontSize: 11,
                    ),
                  ),
                ),
                if (w.lastOutput != null && w.lastOutput!.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 6),
                  Text(
                    'Last (exit ${w.lastExitCode ?? '?'}): ${w.lastOutput!.trim()}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                Row(
                  children: <Widget>[
                    if (w.pendingApproval)
                      FilledButton.icon(
                        key: Key('buddy-watcher-approve-${w.id}'),
                        onPressed: () async {
                          try {
                            await AppScope.of(context).buddies.approveWatcher(
                              daemonId,
                              buddyId,
                              w.id,
                            );
                            if (!context.mounted) return;
                            showToast(
                              context,
                              'Approved "${w.name}"',
                              tone: ToastTone.success,
                            );
                          } on Object catch (error) {
                            if (!context.mounted) return;
                            showToast(
                              context,
                              'Approval failed: $error',
                              tone: ToastTone.error,
                            );
                          }
                        },
                        icon: const Icon(Icons.check, size: 15),
                        label: const Text('Approve'),
                      )
                    else
                      OutlinedButton.icon(
                        onPressed: () async {
                          try {
                            final ({BuddyWatcher watcher, bool matched}) res =
                                await AppScope.of(context).buddies
                                    .runWatcherNow(daemonId, buddyId, w.id);
                            if (!context.mounted) return;
                            showToast(
                              context,
                              res.matched
                                  ? '"${w.name}" matched and woke Buddy'
                                  : '"${w.name}" checked (no match)',
                              tone: ToastTone.info,
                            );
                          } on Object catch (error) {
                            if (!context.mounted) return;
                            showToast(
                              context,
                              'Run failed: $error',
                              tone: ToastTone.error,
                            );
                          }
                        },
                        icon: const Icon(Icons.play_arrow, size: 15),
                        label: const Text('Run now'),
                      ),
                    const Spacer(),
                    IconButton(
                      tooltip: 'Delete watcher',
                      icon: const Icon(Icons.delete_outline, size: 16),
                      onPressed: () async {
                        try {
                          await AppScope.of(context).buddies.deleteWatcher(
                            daemonId,
                            buddyId,
                            w.id,
                          );
                        } on Object catch (error) {
                          if (!context.mounted) return;
                          showToast(
                            context,
                            'Delete failed: $error',
                            tone: ToastTone.error,
                          );
                        }
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ActivityTab extends StatelessWidget {
  const _ActivityTab({required this.turns});

  final List<BuddyTurn> turns;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    if (turns.isEmpty) {
      return Center(
        child: Text(
          'No turns recorded yet.',
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.all(10),
      itemCount: turns.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (BuildContext context, int index) {
        final BuddyTurn t = turns[index];
        final String sourceLabel = switch (t.source) {
          BuddyTurnSource.user => 'User',
          BuddyTurnSource.heartbeat => 'Heartbeat',
          BuddyTurnSource.watcher =>
            'Watcher · ${t.watcherName ?? t.watcherId ?? ''}',
          BuddyTurnSource.subSession =>
            'Sub-session · ${t.watcherName ?? t.watcherId ?? ''}',
          BuddyTurnSource.reflection => 'Reflection',
        };
        final String outcome = t.status == 'error'
            ? 'Error'
            : (t.spoke ? 'Spoke' : 'Quiet');
        final List<String> stats = <String>[
          if (t.inputTokens != null || t.outputTokens != null)
            '${t.inputTokens ?? 0} in / ${t.outputTokens ?? 0} out',
          if (t.cacheReadTokens != null && t.cacheReadTokens! > 0)
            '${t.cacheReadTokens} cached',
          if (t.cost != null) '\$${t.cost}',
        ];
        return Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        sourceLabel,
                        style: Theme.of(context).textTheme.labelMedium,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      outcome,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: t.spoke ? scheme.primary : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                if (stats.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    stats.join(' · '),
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
