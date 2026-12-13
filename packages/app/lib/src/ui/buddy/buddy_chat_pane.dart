import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../theme.dart';
import '../chat/oven.dart';
import '../chat/timeline.dart';
import '../toast.dart';
import 'buddy_config_page.dart';
import 'buddy_status_glyph.dart';

/// Center conversation pane for the selected Buddy.
///
/// Reuses SpeedDial's [Timeline] and oven effects so streaming text, tool
/// runs, explainers, and images match regular sessions while layering Buddy's
/// proactive controls (pause/resume, check now, quiet-checks toggle, config).
class BuddyChatPane extends StatefulWidget {
  const BuddyChatPane({
    super.key,
    required this.daemonId,
    required this.buddyId,
    this.onOpenWatchers,
  });

  final String daemonId;
  final String buddyId;
  final VoidCallback? onOpenWatchers;

  @override
  State<BuddyChatPane> createState() => _BuddyChatPaneState();
}

class _BuddyChatPaneState extends State<BuddyChatPane> {
  final TextEditingController _composerController = TextEditingController();
  final FocusNode _composerFocus = FocusNode();
  int _followLatestRequest = 0;
  bool _sending = false;
  String? _loadedKey;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ensureLoaded();
  }

  @override
  void didUpdateWidget(BuddyChatPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.daemonId != widget.daemonId ||
        oldWidget.buddyId != widget.buddyId) {
      _ensureLoaded();
    }
  }

  void _ensureLoaded() {
    final String key = '${widget.daemonId}:${widget.buddyId}';
    if (_loadedKey == key) return;
    _loadedKey = key;
    final AppData data = AppScope.of(context);
    final String daemonId = widget.daemonId;
    final String buddyId = widget.buddyId;
    Future<void>.microtask(() {
      if (!mounted) return;
      unawaited(
        data.buddies
            .loadBuddyDetails(daemonId, buddyId)
            .catchError((Object _) {}),
      );
    });
  }

  @override
  void dispose() {
    _composerController.dispose();
    _composerFocus.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final String text = _composerController.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await AppScope.of(
        context,
      ).buddies.sendMessage(widget.daemonId, widget.buddyId, text);
      if (!mounted) return;
      _composerController.clear();
      setState(() => _followLatestRequest++);
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Send failed: $error', tone: ToastTone.error);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _cancel() async {
    try {
      await AppScope.of(
        context,
      ).buddies.cancel(widget.daemonId, widget.buddyId);
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Cancel failed: $error', tone: ToastTone.error);
    }
  }

  Future<void> _nudge() async {
    try {
      await AppScope.of(context).buddies.nudge(widget.daemonId, widget.buddyId);
      if (!mounted) return;
      showToast(context, 'Triggered heartbeat check', tone: ToastTone.info);
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Check failed: $error', tone: ToastTone.error);
    }
  }

  Future<void> _togglePause(Buddy buddy) async {
    try {
      await AppScope.of(context).buddies.updateBuddy(
        widget.daemonId,
        buddy.id,
        paused: !buddy.paused,
      );
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Could not update Buddy: $error', tone: ToastTone.error);
    }
  }

  Future<void> _openConfig(Buddy buddy) async {
    final AppData data = AppScope.of(context);
    await Navigator.of(context).push<Buddy>(
      MaterialPageRoute<Buddy>(
        builder: (BuildContext _) => AppScope(
          data: data,
          child: BuddyConfigPage(daemonId: widget.daemonId, existing: buddy),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final SpeedDialColors colors = Theme.of(context).speedDialColors;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.buddies,
        data.connections,
      ]),
      builder: (BuildContext context, Widget? _) {
        final Buddy? buddy = data.buddies.buddyById(
          widget.daemonId,
          widget.buddyId,
        );
        if (buddy == null) {
          return const Center(child: Text('Select a Buddy to start chatting.'));
        }
        final ConnectionStatus conn = data.connections.statusOf(widget.daemonId);
        final bool dormant = conn.outOfReach;
        final List<SessionEvent> events = data.buddies.eventsFor(
          widget.daemonId,
          widget.buddyId,
        );
        final bool active =
            !dormant &&
            (buddy.status == BuddyStatus.running ||
                buddy.status == BuddyStatus.checking ||
                buddy.status == BuddyStatus.waking);
        final List<TimelineItem> items = deriveTimelineItems(
          events,
          running: active,
        );
        final TurnHeat heat = dormant
            ? TurnHeat.off
            : switch (buddy.status) {
                BuddyStatus.running => TurnHeat.cooking,
                BuddyStatus.checking => TurnHeat.keepingWarm,
                BuddyStatus.waking => TurnHeat.waking,
                _ => TurnHeat.off,
              };
        final bool showQuiet = data.buddies.showQuietChecksFor(
          widget.daemonId,
          widget.buddyId,
        );

        return Column(
          children: <Widget>[
            // Compact Buddy header bar
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Row(
                children: <Widget>[
                  BuddyStatusGlyph(
                    status: buddy.status,
                    size: 18,
                    dormant: dormant,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          buddy.name,
                          style: Theme.of(context).textTheme.titleSmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          _subtitleFor(buddy, dormant: dormant),
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  FilterChip(
                    key: const Key('buddy-toggle-quiet-checks'),
                    label: const Text('Quiet checks'),
                    selected: showQuiet,
                    visualDensity: VisualDensity.compact,
                    onSelected: dormant
                        ? null
                        : (_) => data.buddies.toggleShowQuietChecks(
                            widget.daemonId,
                            widget.buddyId,
                          ),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    key: const Key('buddy-nudge-button'),
                    tooltip: 'Check in now (heartbeat)',
                    icon: const Icon(Icons.bolt_outlined, size: 18),
                    onPressed: dormant || buddy.paused ? null : _nudge,
                  ),
                  IconButton(
                    key: const Key('buddy-pause-button'),
                    tooltip: buddy.paused ? 'Resume Buddy' : 'Pause Buddy',
                    icon: Icon(
                      buddy.paused
                          ? Icons.play_arrow_outlined
                          : Icons.pause_outlined,
                      size: 18,
                    ),
                    onPressed: dormant ? null : () => _togglePause(buddy),
                  ),
                  IconButton(
                    key: const Key('buddy-config-button'),
                    tooltip: 'Configure Buddy',
                    icon: const Icon(Icons.tune, size: 18),
                    onPressed: () => _openConfig(buddy),
                  ),
                ],
              ),
            ),

            // Pending watcher approval callout (steady ember/amber border)
            if (buddy.pendingWatcherApprovals > 0)
              Container(
                key: const Key('buddy-pending-approvals-banner'),
                margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: colors.waitingPermission.withValues(alpha: 0.12),
                  border: Border.all(
                    color: colors.waitingPermission.withValues(alpha: 0.55),
                  ),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.shield_outlined,
                      size: 16,
                      color: colors.waitingPermission,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${buddy.pendingWatcherApprovals} watcher '
                        '${buddy.pendingWatcherApprovals == 1 ? 'script awaits' : 'scripts await'} '
                        'approval in the Watchers tab.',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    if (widget.onOpenWatchers != null)
                      TextButton(
                        onPressed: widget.onOpenWatchers,
                        child: const Text('Review'),
                      ),
                  ],
                ),
              ),

            // Timeline
            Expanded(
              child: items.isEmpty && !active
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            BuddyStatusGlyph(
                              status: buddy.status,
                              size: 28,
                              dormant: dormant,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              'Say hi to ${buddy.name}',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              buddy.persona.isNotEmpty
                                  ? buddy.persona
                                  : 'One continuous stream backed by SQLite memory, memos, and watchers.',
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                    )
                  : Timeline(
                      items: items,
                      heat: heat,
                      turnSeed: latestTurnSeed(items),
                      activity: events.length,
                      followLatestRequest: _followLatestRequest,
                      hasOlder: data.buddies.hasMoreHistoryFor(
                        widget.daemonId,
                        widget.buddyId,
                      ),
                      loadingOlder: data.buddies.isLoadingHistoryFor(
                        widget.daemonId,
                        widget.buddyId,
                      ),
                      onLoadOlder: () => data.buddies.loadMoreHistory(
                        widget.daemonId,
                        widget.buddyId,
                      ),
                      unreachable: dormant ? 'Daemon unreachable' : null,
                      attachmentLoader: (String attachmentId) => data
                          .clientFor(widget.daemonId)
                          .readAttachment(
                            'buddy:${widget.buddyId}',
                            attachmentId,
                          ),
                    ),
            ),

            // Composer
            SafeArea(
              top: false,
              child: Container(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                decoration: BoxDecoration(
                  border: Border(top: BorderSide(color: colors.border)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: <Widget>[
                    Expanded(
                      child: Focus(
                        onKeyEvent: (FocusNode _, KeyEvent event) {
                          if (event is KeyDownEvent &&
                              event.logicalKey == LogicalKeyboardKey.enter &&
                              !HardwareKeyboard.instance.isShiftPressed) {
                            unawaited(_send());
                            return KeyEventResult.handled;
                          }
                          return KeyEventResult.ignored;
                        },
                        child: TextField(
                          key: const Key('buddy-composer-input'),
                          controller: _composerController,
                          focusNode: _composerFocus,
                          enabled: !dormant,
                          minLines: 1,
                          maxLines: 5,
                          decoration: InputDecoration(
                            hintText: dormant
                                ? 'Daemon unreachable…'
                                : 'Message ${buddy.name}…',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (active)
                      IconButton.filledTonal(
                        key: const Key('buddy-cancel-button'),
                        tooltip: 'Cancel turn',
                        onPressed: _cancel,
                        icon: const Icon(Icons.stop, size: 18),
                      )
                    else
                      IconButton.filled(
                        key: const Key('buddy-send-button'),
                        tooltip: 'Send message',
                        onPressed: dormant || _sending ? null : _send,
                        icon: const Icon(Icons.arrow_upward, size: 18),
                      ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  static String _subtitleFor(Buddy buddy, {required bool dormant}) {
    if (dormant) return 'Daemon unreachable';
    final List<String> parts = <String>[
      buddy.providerId,
      if (buddy.model != null && buddy.model!.isNotEmpty) buddy.model!,
      if (buddy.paused)
        'Paused'
      else if (buddy.heartbeatMinutes > 0)
        'Heartbeat ${buddy.heartbeatMinutes}m'
      else
        'Heartbeat off',
    ];
    return parts.join(' · ');
  }
}
