import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../state/notes_store.dart';
import '../../state/sessions_store.dart';
import '../../theme.dart';
import '../chat/typed_text.dart';
import '../pull_request_status.dart';
import '../session_restored_notice.dart';
import '../toast.dart';
import 'selected_item_scroll_view.dart';
import 'session_status_glyph.dart';

/// Palette color for a session lifecycle status.
Color sessionStatusColor(SpeedDialColors colors, SessionStatus status) {
  switch (status) {
    case SessionStatus.running:
      return colors.running;
    case SessionStatus.waitingPermission:
      return colors.waitingPermission;
    case SessionStatus.error:
      return colors.error;
    case SessionStatus.closed:
      return colors.closed;
    case SessionStatus.idle:
      return colors.idle;
  }
}

/// Small pill showing a session's lifecycle status, tinted with the status
/// color from the theme.
class SessionStatusChip extends StatelessWidget {
  const SessionStatusChip({
    super.key,
    required this.status,
    this.done = false,
    this.asleep = false,
    this.waking = false,
    this.backgroundTaskCount = 0,
    this.dormant = false,
  });

  final SessionStatus status;
  final bool done;
  final bool asleep;
  final bool waking;
  final int backgroundTaskCount;

  /// Only the last status heard (the daemon is out of reach): shown grey.
  final bool dormant;

  @override
  Widget build(BuildContext context) {
    final SpeedDialColors colors = context.speedDialColors;
    final bool inBackground =
        status == SessionStatus.idle && backgroundTaskCount > 0;
    final Color color = dormant
        ? colors.idle
        : waking || inBackground
        ? colors.running
        : done
        ? colors.success
        : (status == SessionStatus.idle && asleep)
        ? colors.idle
        : sessionStatusColor(colors, status);
    final String label = waking
        ? 'waking…'
        : inBackground
        ? (backgroundTaskCount == 1
              ? 'in background'
              : 'in background · $backgroundTaskCount')
        : done
        ? 'done'
        : (status == SessionStatus.idle && asleep)
        ? 'asleep'
        : switch (status) {
            SessionStatus.waitingPermission => 'waiting',
            _ => status.name,
          };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: color, fontSize: 10),
      ),
    );
  }
}

/// Small mono badge carrying a session's provider id.
class ProviderBadge extends StatelessWidget {
  const ProviderBadge({super.key, required this.providerId});

  final String providerId;

  @override
  Widget build(BuildContext context) {
    final SpeedDialColors colors = context.speedDialColors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        providerId,
        style: colors.mono.copyWith(fontSize: 10),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

/// Git-state badges for a session row: "changes" (uncommitted work in the
/// session's cwd), "↑N" (N commits not yet in the base branch), "↓N" (N
/// commits on the base branch the session lacks — its base moved on),
/// "merged" (all of the session branch's commits are in the base branch), and
/// the status of the branch's pull request ("#12 approved").
///
/// Subscribes to [GitStore] itself — summaries refresh on their own
/// schedule (project expansion, the Inbox loading, turn end, git mutations,
/// the daemon's `git.changed` notifications), so the strip rebuilds without
/// remounting the whole rail. Renders nothing until the first summary for the
/// session arrives, and nothing ever for a session whose git state is
/// all-unknown.
class SessionGitBadges extends StatelessWidget {
  const SessionGitBadges({
    super.key,
    required this.session,
    required this.daemonId,
  });

  final Session session;
  final String daemonId;

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    return ListenableBuilder(
      listenable: data.git,
      builder: (BuildContext context, Widget? _) {
        final SessionGitSummary? summary = data.git.sessionSummaryFor(
          session.id,
          daemonId: daemonId,
        );
        if (summary == null) return const SizedBox.shrink();
        final SpeedDialColors colors = context.speedDialColors;
        final ColorScheme scheme = Theme.of(context).colorScheme;
        final String base = session.baseBranch ?? 'base';
        final int ahead = summary.aheadOfBase ?? 0;
        final int behind = summary.behindBase ?? 0;
        final SessionPullRequest? pullRequest = summary.pullRequest;
        return Wrap(
          spacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            if (summary.dirty ?? false)
              _GitBadge(
                color: colors.waitingPermission,
                label: 'changes',
                tooltip: 'Uncommitted changes',
              ),
            if (ahead > 0)
              _GitBadge(
                color: colors.running,
                label: '↑$ahead',
                tooltip:
                    '$ahead ${ahead == 1 ? 'commit' : 'commits'} '
                    'ahead of $base',
              ),
            if (behind > 0)
              _GitBadge(
                color: colors.waitingPermission,
                label: '↓$behind',
                tooltip:
                    '$behind ${behind == 1 ? 'commit' : 'commits'} '
                    'behind $base (the base moved on)',
              ),
            // A merged pull request already says so.
            if ((summary.mergedIntoBase ?? false) &&
                pullRequest?.state != PullRequestState.merged)
              _GitBadge(
                color: scheme.tertiary,
                label: 'merged',
                tooltip: 'Merged into $base',
              ),
            if (pullRequest != null)
              _PullRequestBadge(status: PullRequestStatus.of(pullRequest)),
          ],
        );
      },
    );
  }
}

/// Tinted pill identifying a regular session kicked off by a Buddy.
class _BuddySessionBadge extends StatelessWidget {
  const _BuddySessionBadge({super.key, required this.buddyName});

  final String buddyName;

  @override
  Widget build(BuildContext context) {
    final Color color = Theme.of(context).colorScheme.tertiary;
    return Tooltip(
      message: 'Started by $buddyName',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withValues(alpha: 0.35), width: 0.8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.auto_awesome, size: 10, color: color),
            const SizedBox(width: 3),
            Text(
              buddyName,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: color,
                fontSize: 10,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One tinted pill in the [SessionGitBadges] strip, styled like
/// [SessionStatusChip].
class _GitBadge extends StatelessWidget {
  const _GitBadge({
    super.key,
    required this.color,
    required this.label,
    required this.tooltip,
  });

  final Color color;
  final String label;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall
              ?.copyWith(color: color, fontSize: 10),
        ),
      ),
    );
  }
}

/// The pull request pill of a [SessionGitBadges] strip. A new status fades
/// through the old one while the pill eases to its new width; reduced motion
/// swaps it at once.
class _PullRequestBadge extends StatelessWidget {
  const _PullRequestBadge({required this.status});

  static const Duration _duration = Duration(milliseconds: 240);

  final PullRequestStatus status;

  @override
  Widget build(BuildContext context) {
    final SpeedDialColors colors = context.speedDialColors;
    final Widget badge = _GitBadge(
      key: ValueKey<String>(status.label),
      color: switch (status.tone) {
        PullRequestTone.neutral => colors.idle,
        PullRequestTone.active => colors.running,
        PullRequestTone.attention => colors.waitingPermission,
        PullRequestTone.failure => colors.error,
        PullRequestTone.success => colors.success,
        PullRequestTone.merged => Theme.of(context).colorScheme.tertiary,
      },
      label: status.label,
      tooltip: status.tooltip,
    );
    if (MediaQuery.of(context).disableAnimations) return badge;
    return AnimatedSize(
      duration: _duration,
      curve: Curves.easeOut,
      alignment: Alignment.centerLeft,
      child: AnimatedSwitcher(
        duration: _duration,
        switchInCurve: const Interval(0.5, 1),
        switchOutCurve: const Interval(0.5, 1),
        child: badge,
      ),
    );
  }
}

/// A session's note progress, "1/5" for one of five notes checked off.
/// Ember while any note is open, grey once all are done; nothing without
/// notes. A new count fades through the old one; reduced motion swaps it.
class SessionNotesBadge extends StatelessWidget {
  const SessionNotesBadge({
    super.key,
    required this.session,
    required this.daemonId,
  });

  static const Duration _duration = Duration(milliseconds: 240);

  final Session session;
  final String daemonId;

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    data.notes.ensureLoaded(daemonId);
    return ListenableBuilder(
      listenable: data.notes,
      builder: (BuildContext context, Widget? _) {
        final NoteCounts counts = data.notes.countsFor(daemonId, session.id);
        if (counts.total == 0) return const SizedBox.shrink();
        final int open = counts.total - counts.done;
        final Color color = open > 0
            ? Theme.of(context).colorScheme.primary
            : context.speedDialColors.idle;
        final Widget badge = Tooltip(
          key: ValueKey<String>('${counts.done}/${counts.total}'),
          message: open > 0
              ? '${counts.done} of ${counts.total} notes done · '
                    'kept out of the archive'
              : 'All ${counts.total} notes done',
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(Icons.checklist_rounded, size: 11, color: color),
                const SizedBox(width: 3),
                Text(
                  '${counts.done}/${counts.total}',
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: color, fontSize: 10),
                ),
              ],
            ),
          ),
        );
        if (MediaQuery.of(context).disableAnimations) return badge;
        return AnimatedSize(
          duration: _duration,
          curve: Curves.easeOut,
          alignment: Alignment.centerLeft,
          child: AnimatedSwitcher(
            duration: _duration,
            switchInCurve: const Interval(0.5, 1),
            switchOutCurve: const Interval(0.5, 1),
            child: badge,
          ),
        );
      },
    );
  }
}

/// One session row inside an expanded project: status chip, provider badge,
/// title, and a rename/archive/delete menu. Tapping selects the session.
class SessionRow extends StatelessWidget {
  const SessionRow({
    super.key,
    required this.session,
    required this.selected,
    required this.daemonId,
    required this.projectId,
    this.projectName,
    this.daemonName,
    this.excerpt,
    this.highlight,
    this.contentPadding,
  });

  final Session session;
  final bool selected;

  /// Overrides the rail's nested indent, e.g. for a row inside a card.
  final EdgeInsets? contentPadding;
  final String daemonId;
  final String projectId;
  final String? projectName;
  final String? daemonName;

  /// Matched text from a search, shown under the badges when it isn't just
  /// the title. [highlight] is the query marked within it.
  final String? excerpt;
  final String? highlight;

  Future<void> _rename(BuildContext context, AppData data) async {
    final String? title = await showDialog<String>(
      context: context,
      builder: (BuildContext context) =>
          _RenameSessionDialog(initialTitle: session.title),
    );
    if (title == null || title.isEmpty) return;
    await data.sessions.rename(daemonId, session.id, title);
  }

  Future<void> _pin(BuildContext context, AppData data) async {
    try {
      await data.sessions.pin(daemonId, session.id, !session.pinned);
    } catch (error) {
      if (!context.mounted) return;
      showToast(context, 'Could not update pin: $error', tone: ToastTone.error);
    }
  }

  Future<void> _archive(BuildContext context, AppData data) async {
    final bool restoring = session.archived;
    await data.sessions.archive(daemonId, session.id, !restoring);
    if (restoring && context.mounted) showSessionRestoredNotice(context);
  }

  Future<void> _sleep(BuildContext context, AppData data) async {
    if (session.backgroundTasks.isNotEmpty) {
      final int count = session.backgroundTasks.length;
      final String taskLines = session.backgroundTasks
          .take(4)
          .map((String t) => '• $t')
          .join('\n');
      final String extra = count > 4 ? '\n… and ${count - 4} more' : '';
      final bool confirmed =
          await showDialog<bool>(
            context: context,
            builder: (BuildContext context) => AlertDialog(
              title: const Text('Sleep session?'),
              content: Text(
                '${count == 1 ? '1 background task is' : '$count background tasks are'} '
                'still running in "${session.title}" and will be stopped:\n\n'
                '$taskLines$extra',
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  key: const Key('session-sleep-confirm'),
                  onPressed: () => Navigator.of(context).pop(true),
                  child: const Text('Sleep'),
                ),
              ],
            ),
          ) ??
          false;
      if (!confirmed || !context.mounted) return;
    }
    try {
      await data.sessions.sleep(daemonId, session.id);
    } catch (error) {
      if (!context.mounted) return;
      showToast(context, 'Could not sleep session: $error', tone: ToastTone.error);
    }
  }

  Future<void> _wake(BuildContext context, AppData data) async {
    try {
      await data.sessions.wake(daemonId, session.id);
    } catch (error) {
      if (!context.mounted) return;
      showToast(context, 'Could not wake session: $error', tone: ToastTone.error);
    }
  }

  Future<void> _delete(BuildContext context, AppData data) async {
    final bool confirmed =
        await showDialog<bool>(
          context: context,
          builder: (BuildContext context) => AlertDialog(
            title: const Text('Delete session'),
            content: Text('Delete "${session.title}"? This cannot be undone.'),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                key: const Key('session-delete-confirm'),
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(context).colorScheme.error,
                ),
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Delete'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed) return;
    await data.sessions.delete(daemonId, session.id);
    if (data.selection.selectedDaemonId == daemonId &&
        data.selection.selectedSessionId == session.id) {
      // Unpin the chat pane from the dead session (same pattern as the
      // project-removal clearing in left_rail).
      data.selection.selectedSessionId = null;
    }
  }

  String _statusTooltip(
    BuildContext context,
    bool done,
    ConnectionStatus link,
  ) {
    final String label = session.waking
        ? 'Waking session…'
        : session.isInBackground
        ? 'Working in background'
        : done
        ? (session.asleep ? 'Done · Asleep' : 'Done')
        : (session.status == SessionStatus.idle && session.asleep)
        ? 'Asleep'
        : session.status.name;
    if (_inProgress && link.outOfReach) {
      return '$label (last known)\n'
          '${link == ConnectionStatus.failed ? 'Daemon unreachable' : 'Reconnecting to the daemon…'}';
    }
    if (session.waking) return label;
    if (session.isInBackground) {
      final int count = session.backgroundTasks.length;
      final String header = count == 1
          ? 'Working in background (1 task)'
          : 'Working in background ($count tasks)';
      final String items = session.backgroundTasks
          .take(4)
          .map((String task) => '• $task')
          .join('\n');
      final String more = count > 4 ? '\n… and ${count - 4} more' : '';
      return '$header\n$items$more';
    }
    if (session.status != SessionStatus.idle) return label;

    final DateTime lastActivity = session.lastActivityAt.toLocal();
    final MaterialLocalizations localizations = MaterialLocalizations.of(
      context,
    );
    final String date = localizations.formatFullDate(lastActivity);
    final String time = localizations.formatTimeOfDay(
      TimeOfDay.fromDateTime(lastActivity),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    if (session.asleep) {
      return '$label · Agent stopped to save memory\n'
          'Send a message or choose Wake to resume\n'
          'Last activity: $date at $time';
    }
    return '$label\nLast activity: $date at $time';
  }

  /// The agent is (or was last heard to be) mid-turn.
  bool get _inProgress => SessionsStore.isInProgress(session);

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    return ListenableBuilder(
      listenable: data.connections,
      builder: (BuildContext context, Widget? _) =>
          _tile(context, data, data.connections.statusOf(daemonId)),
    );
  }

  Widget _tile(BuildContext context, AppData data, ConnectionStatus link) {
    final TextTheme textTheme = Theme.of(context).textTheme;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool done = data.sessions.isDone(daemonId, session.id);
    // A turn last seen in progress on a daemon now out of reach may long
    // be over: show it as last known rather than live.
    final bool dormant = _inProgress && link.outOfReach;
    final bool asleepReceded =
        session.status == SessionStatus.idle &&
        session.asleep &&
        !session.waking &&
        !session.isInBackground &&
        !done &&
        !selected &&
        !session.archived;
    final bool canWake =
        session.asleep &&
        !session.archived &&
        !session.waking &&
        !session.preparing &&
        session.status != SessionStatus.closed;

    final bool isBuddy = session.isBuddySession;
    return Material(
      type: MaterialType.transparency,
      child: Container(
        decoration: isBuddy
            ? BoxDecoration(
                border: Border(
                  left: BorderSide(
                    color: scheme.tertiary.withValues(alpha: 0.8),
                    width: 2.5,
                  ),
                ),
              )
            : null,
        child: ListTile(
          dense: true,
          contentPadding:
              contentPadding ??
              EdgeInsets.only(left: isBuddy ? 21.5 : 24, right: 4),
        selected: selected,
        selectedTileColor: scheme.surfaceContainerHighest,
        leading: Tooltip(
          message: _statusTooltip(context, done, link),
          child: SizedBox(
            width: 22,
            child: Center(
              child: SessionStatusGlyph(
                status: session.status,
                lastActivityAt: session.lastActivityAt,
                done: done,
                asleep: session.asleep,
                waking: session.waking,
                inBackground: session.isInBackground,
                color: done
                    ? context.speedDialColors.success
                    : sessionStatusColor(
                        context.speedDialColors,
                        session.status,
                      ),
                phase: (session.id.hashCode % 997) / 997,
                dormant: link.outOfReach,
              ),
            ),
          ),
        ),
        // A new name backspaces the old one and types itself in, like a
        // tool call's line.
        title: TypedText(
          session.title,
          style: textTheme.bodySmall?.copyWith(
            color: selected
                ? scheme.primary
                : asleepReceded
                ? scheme.onSurfaceVariant
                : null,
          ),
          caretColor: Theme.of(context).brightness == Brightness.dark
              ? context.speedDialColors.flameTip
              : context.speedDialColors.flameRoot,
        ),
        subtitle: _subtitle(
          context,
          Wrap(
            spacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              if (daemonName != null)
                Text(
                  daemonName!,
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                    fontSize: 10,
                  ),
                ),
              if (projectName != null)
                Text(
                  projectName!,
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                    fontSize: 10,
                  ),
                ),
              if (session.pinned)
                const Tooltip(
                  message: 'Pinned',
                  child: Icon(Icons.push_pin, size: 12),
                ),
              if (session.archived)
                const Tooltip(
                  message: 'Archived',
                  child: Icon(Icons.inventory_2_outlined, size: 12),
                ),
              if (session.isBuddySession)
                _BuddySessionBadge(
                  key: Key('session-buddy-badge-${session.id}'),
                  buddyName: session.createdByBuddyName ?? 'Buddy',
                ),
              ProviderBadge(providerId: session.providerId),
              SessionStatusChip(
                status: session.status,
                done: done,
                asleep: session.asleep,
                waking: session.waking,
                backgroundTaskCount: session.backgroundTasks.length,
                dormant: dormant,
              ),
              SessionNotesBadge(session: session, daemonId: daemonId),
              SessionGitBadges(session: session, daemonId: daemonId),
            ],
          ),
        ),
        trailing: PopupMenuButton<_SessionAction>(
          tooltip: 'Session actions',
          icon: const Icon(Icons.more_vert, size: 18),
          onSelected: (_SessionAction action) {
            switch (action) {
              case _SessionAction.pin:
                _pin(context, data);
              case _SessionAction.rename:
                _rename(context, data);
              case _SessionAction.sleep:
                _sleep(context, data);
              case _SessionAction.wake:
                _wake(context, data);
              case _SessionAction.archive:
                _archive(context, data);
              case _SessionAction.delete:
                _delete(context, data);
            }
          },
          itemBuilder: (BuildContext context) =>
              <PopupMenuEntry<_SessionAction>>[
                PopupMenuItem<_SessionAction>(
                  value: _SessionAction.pin,
                  child: Text(session.pinned ? 'Unpin' : 'Pin'),
                ),
                PopupMenuItem<_SessionAction>(
                  value: _SessionAction.rename,
                  child: Text('Rename'),
                ),
                if (session.canSleep)
                  const PopupMenuItem<_SessionAction>(
                    key: Key('session-action-sleep'),
                    value: _SessionAction.sleep,
                    child: Text('Sleep'),
                  )
                else if (canWake)
                  const PopupMenuItem<_SessionAction>(
                    key: Key('session-action-wake'),
                    value: _SessionAction.wake,
                    child: Text('Wake'),
                  ),
                PopupMenuItem<_SessionAction>(
                  value: _SessionAction.archive,
                  child: Text(session.archived ? 'Unarchive' : 'Archive'),
                ),
                PopupMenuItem<_SessionAction>(
                  value: _SessionAction.delete,
                  child: Text('Delete'),
                ),
              ],
        ),
        onTap: () {
          data.selection.selectSession(
            daemonId: daemonId,
            projectId: projectId,
            sessionId: session.id,
          );
          // On narrow layouts the rail lives in a drawer; selecting a session
          // should dismiss it so the chat is immediately visible. The wide
          // layout has no open drawer, so this is a no-op there.
          final ScaffoldState? scaffold = Scaffold.maybeOf(context);
          if (scaffold != null && scaffold.isDrawerOpen) {
            Navigator.of(context).pop();
          }
        },
        ),
      ),
    );
  }

  Widget _subtitle(BuildContext context, Widget badges) {
    final String? text = excerpt;
    if (text == null || text.isEmpty || text == session.title) return badges;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        badges,
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: SearchExcerpt(text: text, highlight: highlight),
        ),
      ],
    );
  }
}

enum _SessionAction { pin, rename, sleep, wake, archive, delete }

/// A search hit's surrounding text, two lines at most, with each occurrence of
/// [highlight] marked in steady ember (no motion: a result, not a moment).
class SearchExcerpt extends StatelessWidget {
  const SearchExcerpt({super.key, required this.text, this.highlight});

  final String text;
  final String? highlight;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextStyle? style = Theme.of(context).textTheme.labelSmall
        ?.copyWith(color: scheme.onSurfaceVariant);
    final TextStyle mark = TextStyle(
      color: scheme.primary,
      fontWeight: FontWeight.w700,
    );
    final String needle = highlight?.toLowerCase() ?? '';
    final List<TextSpan> spans = <TextSpan>[];
    if (needle.isEmpty) {
      spans.add(TextSpan(text: text));
    } else {
      final String haystack = text.toLowerCase();
      int start = 0;
      // Lower-casing can change length for a few scripts; fall back to plain
      // text rather than mark the wrong characters.
      if (haystack.length == text.length) {
        int match = haystack.indexOf(needle);
        while (match >= 0) {
          if (match > start) {
            spans.add(TextSpan(text: text.substring(start, match)));
          }
          spans.add(
            TextSpan(
              text: text.substring(match, match + needle.length),
              style: mark,
            ),
          );
          start = match + needle.length;
          match = haystack.indexOf(needle, start);
        }
      }
      if (start < text.length) spans.add(TextSpan(text: text.substring(start)));
    }
    return Text.rich(
      TextSpan(children: spans),
      key: const Key('session-search-excerpt'),
      style: style,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }
}

/// Pre-filled single-field dialog renaming a session title. Pops with the
/// trimmed new title, or null when cancelled / left empty.
class _RenameSessionDialog extends StatefulWidget {
  const _RenameSessionDialog({required this.initialTitle});

  final String initialTitle;

  @override
  State<_RenameSessionDialog> createState() => _RenameSessionDialogState();
}

class _RenameSessionDialogState extends State<_RenameSessionDialog> {
  late final TextEditingController _title = TextEditingController(
    text: widget.initialTitle,
  );

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  void _submit() {
    final String title = _title.text.trim();
    if (title.isEmpty) return;
    Navigator.of(context).pop(title);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Rename session'),
      content: TextField(
        key: const Key('session-rename-field'),
        controller: _title,
        autofocus: true,
        onSubmitted: (String _) => _submit(),
        decoration: const InputDecoration(labelText: 'Title'),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('session-rename-submit'),
          onPressed: _submit,
          child: const Text('Rename'),
        ),
      ],
    );
  }
}

/// Session rows for one project or the rail's cross-project view. When
/// [projectId] is omitted, each row selects its session's own project and
/// [projectNames] can label the rows.
class SessionList extends StatelessWidget {
  const SessionList({
    super.key,
    required this.sessions,
    required this.daemonId,
    this.projectId,
    this.projectNames = const <String, String>{},
    this.now,
    this.trackSelection = false,
  });

  final bool trackSelection;
  final List<Session> sessions;
  final String daemonId;
  final String? projectId;
  final Map<String, String> projectNames;
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    if (sessions.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(24, 4, 8, 12),
        child: Text(
          'No sessions',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      );
    }
    final DateTime localNow = (now ?? DateTime.now()).toLocal();
    final DateTime startOfToday = DateTime(
      localNow.year,
      localNow.month,
      localNow.day,
    );
    final int firstPreviousDay = sessions.indexWhere(
      (Session session) =>
          !session.pinned &&
          !SessionsStore.isInProgress(session) &&
          session.lastActivityAt.toLocal().isBefore(startOfToday),
    );
    final bool showPreviousDaysDivider = firstPreviousDay > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int index = 0; index < sessions.length; index++) ...<Widget>[
          if (showPreviousDaysDivider && index == firstPreviousDay)
            const _SessionDateDivider(label: 'Previous days'),
          RailSelectionTarget(
            key: ValueKey<String>('session-${sessions[index].id}'),
            selected:
                trackSelection &&
                data.selection.selectedDaemonId == daemonId &&
                data.selection.selectedSessionId == sessions[index].id,
            child: SessionRow(
              key: ValueKey<String>('session-${sessions[index].id}'),
              session: sessions[index],
              selected:
                  data.selection.selectedDaemonId == daemonId &&
                  data.selection.selectedSessionId == sessions[index].id,
              daemonId: daemonId,
              projectId: projectId ?? sessions[index].projectId,
              projectName: projectNames[sessions[index].projectId],
            ),
          ),
        ],
      ],
    );
  }
}

/// Activity-sorted sessions from every daemon. Each row keeps its daemon
/// identity for actions and selection, since session and project ids are only
/// unique within a daemon.
class InboxSessionList extends StatelessWidget {
  const InboxSessionList({
    super.key,
    required this.sessions,
    required this.daemonNames,
    required this.projectNames,
    this.excerpts = const <String, String>{},
    this.highlight,
    this.now,
  });

  final List<RecentSession> sessions;
  final Map<String, String> daemonNames;
  final Map<String, Map<String, String>> projectNames;

  /// `daemonId/sessionId` → matched text from a search.
  final Map<String, String> excerpts;
  final String? highlight;
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    if (sessions.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(24, 4, 8, 12),
        child: Text(
          'No sessions',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      );
    }
    final DateTime localNow = (now ?? DateTime.now()).toLocal();
    final DateTime startOfToday = DateTime(
      localNow.year,
      localNow.month,
      localNow.day,
    );
    final int firstPreviousDay = sessions.indexWhere(
      (RecentSession recent) =>
          !recent.session.pinned &&
          !SessionsStore.isInProgress(recent.session) &&
          recent.session.lastActivityAt.toLocal().isBefore(startOfToday),
    );
    final bool showPreviousDaysDivider = firstPreviousDay > 0;
    final int selectedSessionIndex = sessions.indexWhere(
      (RecentSession recent) =>
          recent.daemonId == data.selection.selectedDaemonId &&
          recent.session.id == data.selection.selectedSessionId,
    );
    final int selectedIndex = selectedSessionIndex < 0
        ? -1
        : selectedSessionIndex +
              (showPreviousDaysDivider &&
                      selectedSessionIndex >= firstPreviousDay
                  ? 1
                  : 0);
    return SelectedItemScrollView(
      selectedIndex: selectedIndex,
      itemLabel: 'session',
      padding: const EdgeInsets.only(bottom: 8),
      itemCount: sessions.length + (showPreviousDaysDivider ? 1 : 0),
      itemBuilder: (BuildContext context, int index, bool selected) {
        if (showPreviousDaysDivider && index == firstPreviousDay) {
          return const _SessionDateDivider(label: 'Previous days');
        }
        final int sessionIndex =
            showPreviousDaysDivider && index > firstPreviousDay
            ? index - 1
            : index;
        return RailSelectionTarget(
          selected: selected,
          child: _row(data, sessions[sessionIndex]),
        );
      },
    );
  }

  SessionRow _row(AppData data, RecentSession recent) {
    final String daemonId = recent.daemonId;
    final Session session = recent.session;
    return SessionRow(
      key: ValueKey<String>('inbox-session-$daemonId-${session.id}'),
      session: session,
      selected:
          data.selection.selectedDaemonId == daemonId &&
          data.selection.selectedSessionId == session.id,
      daemonId: daemonId,
      projectId: session.projectId,
      projectName: projectNames[daemonId]?[session.projectId],
      daemonName: daemonNames[daemonId],
      excerpt: excerpts['$daemonId/${session.id}'],
      highlight: highlight,
    );
  }
}

class _SessionDateDivider extends StatelessWidget {
  const _SessionDateDivider({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 8, 8, 4),
      child: Row(
        children: <Widget>[
          Expanded(child: Divider(color: scheme.outlineVariant)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              label,
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          Expanded(child: Divider(color: scheme.outlineVariant)),
        ],
      ),
    );
  }
}
