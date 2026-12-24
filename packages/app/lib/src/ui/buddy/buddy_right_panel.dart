import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../theme.dart';
import '../chat/message_timestamp.dart';
import '../home/fresh_arrival.dart';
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
    this.now = DateTime.now,
  });

  final String daemonId;
  final String buddyId;
  final int initialTab;

  /// Clock for relative activity timestamps; tests pin it.
  final DateTime Function() now;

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
  AppData? _data;
  Listenable? _listenable;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final AppData data = AppScope.of(context);
    if (!identical(_data, data)) {
      _data = data;
      _listenable = Listenable.merge(<Listenable>[
        data.buddies,
        data.connections,
      ]);
    }
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = _data ?? AppScope.of(context);
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return Material(
      color: scheme.surfaceContainer,
      child: ListenableBuilder(
        listenable: _listenable ?? data.buddies,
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
          final bool loadingTurns = data.buddies.isLoadingHistoryFor(
            widget.daemonId,
            widget.buddyId,
          );
          final bool dormant = data.connections
              .statusOf(widget.daemonId)
              .outOfReach;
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
                    _ActivityTab(
                      daemonId: widget.daemonId,
                      buddyId: widget.buddyId,
                      turns: turns,
                      loading: loadingTurns,
                      dormant: dormant,
                      now: widget.now,
                    ),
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

const List<FontFeature> _activityTabularFigures = <FontFeature>[
  FontFeature.tabularFigures(),
];

const BorderRadius _activityCardRadius = BorderRadius.all(Radius.circular(10));

sealed class _ActivityRow {
  const _ActivityRow();
}

final class _DayHeaderRow extends _ActivityRow {
  const _DayHeaderRow({required this.label, required this.isFirst});

  final String label;
  final bool isFirst;
}

final class _TurnRow extends _ActivityRow {
  const _TurnRow({required this.turn, required this.fresh});

  final BuddyTurn turn;
  final bool fresh;
}

class _ActivityTab extends StatefulWidget {
  const _ActivityTab({
    required this.daemonId,
    required this.buddyId,
    required this.turns,
    required this.loading,
    required this.dormant,
    required this.now,
  });

  final String daemonId;
  final String buddyId;
  final List<BuddyTurn> turns;
  final bool loading;
  final bool dormant;
  final DateTime Function() now;

  @override
  State<_ActivityTab> createState() => _ActivityTabState();
}

class _ActivityTabState extends State<_ActivityTab>
    with WidgetsBindingObserver {
  final Set<String> _seenTurnIds = <String>{};
  final Set<String> _newlyArrived = <String>{};
  bool _seeded = false;
  bool _clearScheduled = false;
  Timer? _clockTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (!widget.loading || widget.turns.isNotEmpty) {
      for (final BuddyTurn t in widget.turns) {
        _seenTurnIds.add(t.id);
      }
      _seeded = true;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scheduleClockTick();
  }

  @override
  void didUpdateWidget(_ActivityTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.daemonId != oldWidget.daemonId ||
        widget.buddyId != oldWidget.buddyId) {
      _seenTurnIds.clear();
      _newlyArrived.clear();
      _seeded = false;
    }

    final bool finishedLoading = oldWidget.loading && !widget.loading;
    if (!_seeded) {
      if (!widget.loading || widget.turns.isNotEmpty) {
        for (final BuddyTurn t in widget.turns) {
          _seenTurnIds.add(t.id);
        }
        _seeded = true;
      }
    } else if (finishedLoading) {
      for (final BuddyTurn t in widget.turns) {
        _seenTurnIds.add(t.id);
      }
    } else {
      final bool bulkInitialPopulation =
          _seenTurnIds.isEmpty && widget.turns.length > 1;
      for (final BuddyTurn t in widget.turns) {
        if (_seenTurnIds.add(t.id) &&
            !bulkInitialPopulation &&
            !widget.dormant) {
          _newlyArrived.add(t.id);
        }
      }
      if (_newlyArrived.isNotEmpty && !_clearScheduled) {
        _clearScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _clearScheduled = false;
          _newlyArrived.clear();
        });
      }
    }

    _scheduleClockTick();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (mounted) {
        setState(_scheduleClockTick);
      }
    } else {
      _clockTimer?.cancel();
      _clockTimer = null;
    }
  }

  void _scheduleClockTick() {
    _clockTimer?.cancel();
    _clockTimer = null;
    if (widget.turns.isEmpty || !TickerMode.valuesOf(context).enabled) return;
    final DateTime now = widget.now();
    final bool hasRelative = widget.turns.any(
      (BuddyTurn t) => _formatRelativeAge(t.startedAt, now) != null,
    );
    if (!hasRelative) return;
    _clockTimer = Timer(const Duration(minutes: 1), () {
      if (!mounted) return;
      setState(_scheduleClockTick);
    });
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;
    if (widget.turns.isEmpty) {
      return Center(
        child: Text(
          'No turns recorded yet.',
          style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );
    }

    final List<BuddyTurn> ordered = _orderedNewestFirst(widget.turns);
    final DateTime now = widget.now();
    final DateTime nowLocal = now.toLocal();
    final List<_ActivityRow> rows = <_ActivityRow>[];
    DateTime? currentDay;
    for (final BuddyTurn turn in ordered) {
      final DateTime local = turn.startedAt.toLocal();
      final DateTime day = DateTime(local.year, local.month, local.day);
      if (day != currentDay) {
        rows.add(
          _DayHeaderRow(
            label: _formatDayHeader(context, day, nowLocal),
            isFirst: currentDay == null,
          ),
        );
        currentDay = day;
      }
      rows.add(
        _TurnRow(turn: turn, fresh: _newlyArrived.contains(turn.id)),
      );
    }

    final int count = ordered.length;
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Row(
            children: <Widget>[
              Text(
                count == 1 ? '1 turn' : '$count turns',
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontFeatures: _activityTabularFigures,
                ),
              ),
              const Spacer(),
              Text(
                'Newest first',
                key: const Key('buddy-activity-order'),
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
            itemCount: rows.length,
            itemBuilder: (BuildContext context, int index) {
              return switch (rows[index]) {
                _DayHeaderRow(:final String label, :final bool isFirst) =>
                  Padding(
                    key: ValueKey<String>('buddy-day-$label'),
                    padding: EdgeInsets.fromLTRB(2, isFirst ? 0 : 10, 2, 4),
                    child: Text(
                      label,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                _TurnRow(:final BuddyTurn turn, :final bool fresh) => Padding(
                  key: ValueKey<String>('buddy-turn-row-${turn.id}'),
                  padding: const EdgeInsets.only(bottom: 6),
                  child: FreshArrival(
                    key: ValueKey<String>('buddy-turn-${turn.id}'),
                    fresh: fresh,
                    borderRadius: _activityCardRadius,
                    child: _ActivityTurnCard(
                      turn: turn,
                      now: now,
                      dormant: widget.dormant,
                    ),
                  ),
                ),
              };
            },
          ),
        ),
      ],
    );
  }
}

class _ActivityTurnCard extends StatelessWidget {
  const _ActivityTurnCard({
    required this.turn,
    required this.now,
    required this.dormant,
  });

  final BuddyTurn turn;
  final DateTime now;
  final bool dormant;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final SpeedDialColors colors = Theme.of(context).speedDialColors;
    final TextTheme textTheme = Theme.of(context).textTheme;

    final String sourceLabel = switch (turn.source) {
      BuddyTurnSource.user => 'User',
      BuddyTurnSource.heartbeat => 'Heartbeat',
      BuddyTurnSource.watcher =>
        _labeledSource('Watcher', turn.watcherName ?? turn.watcherId),
      BuddyTurnSource.subSession =>
        _labeledSource('Sub-session', turn.watcherName ?? turn.watcherId),
      BuddyTurnSource.reflection => 'Reflection',
      BuddyTurnSource.voiceCall => 'Voice call',
    };
    final (String outcome, Color outcomeColor) = switch (turn.status) {
      'running' => (
        'Running',
        dormant ? scheme.onSurfaceVariant : colors.running,
      ),
      'error' => ('Error', colors.error),
      'cancelled' => ('Cancelled', scheme.onSurfaceVariant),
      _ =>
        turn.spoke
            ? ('Spoke', scheme.primary)
            : ('Quiet', scheme.onSurfaceVariant),
    };

    final String? relative = _formatRelativeAge(turn.startedAt, now);
    final String clockTime = formatMessageTime(context, turn.startedAt);
    final String timeLabel = relative == null
        ? clockTime
        : '$relative · $clockTime';
    final String fullTimestamp = formatFullMessageTimestamp(
      context,
      turn.startedAt,
    );
    final String? durationText = turn.finishedAt == null
        ? null
        : _formatDuration(turn.finishedAt!.difference(turn.startedAt));
    final String tooltipMessage = turn.status == 'running' && !dormant
        ? '$fullTimestamp\nIn progress'
        : durationText != null
        ? '$fullTimestamp\nDuration: $durationText'
        : fullTimestamp;

    final List<String> stats = <String>[
      if (turn.inputTokens != null || turn.outputTokens != null)
        '${turn.inputTokens ?? 0} in / ${turn.outputTokens ?? 0} out',
      if (turn.cacheReadTokens != null && turn.cacheReadTokens! > 0)
        '${turn.cacheReadTokens} cached',
      if (turn.cost != null) '\$${turn.cost}',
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
                    style: textTheme.labelMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  outcome,
                  style: textTheme.labelSmall?.copyWith(color: outcomeColor),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Tooltip(
              message: tooltipMessage,
              child: Text(
                timeLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontFeatures: _activityTabularFigures,
                ),
              ),
            ),
            if (stats.isNotEmpty) ...<Widget>[
              const SizedBox(height: 2),
              Text(
                stats.join(' · '),
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontFeatures: _activityTabularFigures,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

List<BuddyTurn> _orderedNewestFirst(List<BuddyTurn> turns) {
  if (turns.length < 2) return turns;
  bool sorted = true;
  for (int i = 1; i < turns.length; i++) {
    if (turns[i].startedAt.isAfter(turns[i - 1].startedAt)) {
      sorted = false;
      break;
    }
  }
  if (sorted) return turns;
  final List<({int index, BuddyTurn turn})> indexed =
      <({int index, BuddyTurn turn})>[
        for (int i = 0; i < turns.length; i++) (index: i, turn: turns[i]),
      ]..sort((
        ({int index, BuddyTurn turn}) a,
        ({int index, BuddyTurn turn}) b,
      ) {
        final int cmp = b.turn.startedAt.compareTo(a.turn.startedAt);
        return cmp != 0 ? cmp : a.index.compareTo(b.index);
      });
  return <BuddyTurn>[
    for (final ({int index, BuddyTurn turn}) entry in indexed) entry.turn,
  ];
}

String _labeledSource(String prefix, String? detail) {
  if (detail == null || detail.isEmpty) return prefix;
  return '$prefix · $detail';
}

String? _formatRelativeAge(DateTime then, DateTime now) {
  final Duration age = now.difference(then);
  if (age.isNegative || age.inMinutes < 1) return 'just now';
  if (age.inHours < 1) return '${age.inMinutes}m ago';
  if (age.inDays < 1) return '${age.inHours}h ago';
  if (age.inDays < 30) return '${age.inDays}d ago';
  return null;
}

String? _formatDuration(Duration duration) {
  if (duration.isNegative || duration.inSeconds < 1) return null;
  if (duration.inMinutes < 1) return '${duration.inSeconds}s';
  final int minutes = duration.inMinutes;
  final int seconds = duration.inSeconds % 60;
  if (duration.inHours < 1) {
    return seconds == 0 ? '${minutes}m' : '${minutes}m ${seconds}s';
  }
  final int hours = duration.inHours;
  final int remMinutes = minutes % 60;
  return remMinutes == 0 ? '${hours}h' : '${hours}h ${remMinutes}m';
}

String _formatDayHeader(
  BuildContext context,
  DateTime localDay,
  DateTime nowLocal,
) {
  final DateTime today = DateTime(nowLocal.year, nowLocal.month, nowLocal.day);
  if (localDay == today) return 'Today';
  final DateTime yesterday = DateTime(today.year, today.month, today.day - 1);
  if (localDay == yesterday) return 'Yesterday';
  final String date = MaterialLocalizations.of(
    context,
  ).formatMediumDate(localDay);
  if (localDay.year == today.year) return date;
  return '$date, ${localDay.year}';
}
