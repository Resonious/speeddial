import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../state/sessions_store.dart';
import '../../theme.dart';
import '../buddy/buddy_color.dart';
import '../buddy/buddy_status_glyph.dart';
import '../flame.dart';
import '../left/session_list.dart';
import 'fresh_arrival.dart';

// The pieces of the home pane (`home_pane.dart`): its header, section
// headings and cards.

/// What the home header's flame says about the daemons.
enum HomeFlame {
  /// No daemons at all: grey and still.
  out,

  /// Every daemon out of reach: grey and still (motion rule 6).
  dormant,

  /// Lit and steady: reachable, nothing running.
  warm,

  /// Flickering: an agent somewhere is mid-turn.
  cooking,
}

/// Greeting and a one-line summary beside a flame: lit and steady while
/// daemons answer, flickering while an agent cooks, grey when none answer.
class HomeHeader extends StatelessWidget {
  const HomeHeader({
    super.key,
    required this.greeting,
    required this.summary,
    required this.flame,
    required this.compact,
    required this.onNewSession,
  });

  final String greeting;
  final String summary;
  final HomeFlame flame;
  final bool compact;
  final VoidCallback? onNewSession;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TextTheme textTheme = theme.textTheme;
    final ColorScheme scheme = theme.colorScheme;
    final Widget button = FilledButton.tonalIcon(
      key: const Key('home-new-session'),
      onPressed: onNewSession,
      icon: const Icon(Icons.add_comment_outlined, size: 18),
      label: const Text('New session'),
    );
    final Widget title = Row(
      children: <Widget>[
        SizedBox.square(
          dimension: 52,
          child: Center(
            child: Flame(
              key: const Key('home-flame'),
              size: 40,
              intensity: flame == HomeFlame.cooking
                  ? FlameIntensity.blaze
                  : FlameIntensity.ember,
              steady: flame != HomeFlame.cooking,
              dormant: flame == HomeFlame.out || flame == HomeFlame.dormant,
              glow: flame == HomeFlame.warm || flame == HomeFlame.cooking,
            ),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                greeting,
                style: textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                summary,
                key: const Key('home-summary'),
                style: textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        if (!compact) ...<Widget>[const SizedBox(width: 16), button],
      ],
    );
    if (!compact) return title;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[title, const SizedBox(height: 16), button],
    );
  }
}

/// A section title with its count and a hairline running to the edge.
class HomeSectionHeader extends StatelessWidget {
  const HomeSectionHeader({
    super.key,
    required this.title,
    required this.count,
  });

  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    final TextTheme textTheme = Theme.of(context).textTheme;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 32, bottom: 12),
      child: Row(
        children: <Widget>[
          Text(
            title,
            style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
          ),
          if (count > 0) ...<Widget>[
            const SizedBox(width: 8),
            DecoratedBox(
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest,
                borderRadius: const BorderRadius.all(Radius.circular(999)),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
                child: Text(
                  '$count',
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(width: 12),
          Expanded(child: Divider(color: context.speedDialColors.border)),
        ],
      ),
    );
  }
}

/// A rounded, bordered tile on the pane's surface; the home's one card style.
class HomeCard extends StatelessWidget {
  const HomeCard({
    super.key,
    required this.child,
    this.borderColor,
    this.onTap,
  });

  final Widget child;
  final Color? borderColor;
  final VoidCallback? onTap;

  static const BorderRadius radius = BorderRadius.all(Radius.circular(14));

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: BorderSide(color: borderColor ?? context.speedDialColors.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: onTap == null ? child : InkWell(onTap: onTap, child: child),
    );
  }
}

/// The connecting cards, easing open and shut as daemons come and go.
class HomeConnectingSection extends StatelessWidget {
  const HomeConnectingSection({
    super.key,
    required this.still,
    required this.children,
  });

  final bool still;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final Widget content = children.isEmpty
        ? const SizedBox(width: double.infinity)
        : Padding(
            padding: const EdgeInsets.only(top: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (int i = 0; i < children.length; i++) ...<Widget>[
                  if (i > 0) const SizedBox(height: 8),
                  children[i],
                ],
              ],
            ),
          );
    // AnimatedSize can't take a zero duration; leave it out when still.
    if (still) return content;
    return AnimatedSize(
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: content,
    );
  }
}

/// A daemon still connecting: a blue pilot light while an attempt is in
/// flight ("Preheating…"), grey and still while it waits to retry.
class HomeDaemonCard extends StatelessWidget {
  const HomeDaemonCard({
    super.key,
    required this.name,
    required this.url,
    required this.status,
    required this.onRetry,
    this.loadFailed = false,
  });

  final String name;
  final String url;
  final ConnectionStatus status;
  final VoidCallback onRetry;

  /// Connected, but its sessions or Buddies could not be listed.
  final bool loadFailed;

  @override
  Widget build(BuildContext context) {
    final TextTheme textTheme = Theme.of(context).textTheme;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final SpeedDialColors colors = context.speedDialColors;
    final bool attempting =
        !loadFailed && status == ConnectionStatus.connecting;
    final (String label, Color tone) = loadFailed
        ? ('Could not load sessions', colors.error)
        : switch (status) {
            ConnectionStatus.connecting => (
              'Preheating… connecting',
              colors.running,
            ),
            ConnectionStatus.reconnecting => (
              'Reheating… reconnecting shortly',
              colors.waitingPermission,
            ),
            _ => ('Can\'t reach it yet · will retry', colors.error),
          };
    return HomeCard(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
        child: Row(
          children: <Widget>[
            SizedBox.square(
              dimension: 30,
              child: Center(
                child: loadFailed
                    ? Icon(Icons.error_outline, size: 20, color: tone)
                    : Flame(
                        size: 26,
                        intensity: FlameIntensity.pilot,
                        dormant: !attempting,
                        phase: (name.hashCode % 997) / 997,
                      ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text.rich(
                    TextSpan(
                      children: <InlineSpan>[
                        TextSpan(
                          text: name,
                          style: textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        TextSpan(
                          text: '   $url',
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 1),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(color: tone),
                  ),
                ],
              ),
            ),
            if (!attempting)
              TextButton(
                onPressed: onRetry,
                child: Text(loadFailed ? 'Retry' : 'Retry now'),
              ),
          ],
        ),
      ),
    );
  }
}

/// One Buddy as its flame character, with its status, unread count and any
/// watcher approvals waiting (a steady amber border). Tapping opens it.
class HomeBuddyCard extends StatelessWidget {
  const HomeBuddyCard({
    super.key,
    required this.buddy,
    required this.daemonName,
    required this.dormant,
    required this.now,
    required this.onTap,
  });

  final Buddy buddy;
  final String? daemonName;
  final bool dormant;
  final DateTime now;
  final VoidCallback onTap;

  String get _status {
    if (dormant) return 'Out of reach';
    if (buddy.status == BuddyStatus.idle && buddy.unreadCount > 0) {
      final String label = buddy.unreadCount == 1
          ? '1 new message'
          : '${buddy.unreadCount} new messages';
      return switch (buddy.lastTurnAt) {
        final DateTime at => '$label · ${_ago(at, now)}',
        null => label,
      };
    }
    return switch (buddy.status) {
      BuddyStatus.onCall => 'On a call',
      BuddyStatus.running => 'Speaking…',
      BuddyStatus.checking =>
        buddy.activeTurnLabel != null && buddy.activeTurnLabel!.isNotEmpty
            ? buddy.activeTurnLabel!
            : 'Checking in…',
      BuddyStatus.waking => 'Waking…',
      BuddyStatus.paused => 'Paused',
      BuddyStatus.error => 'Needs attention',
      BuddyStatus.idle => switch (buddy.lastTurnAt) {
        final DateTime at => 'Checked in ${_ago(at, now)}',
        null => 'Idle',
      },
    };
  }

  @override
  Widget build(BuildContext context) {
    final TextTheme textTheme = Theme.of(context).textTheme;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final SpeedDialColors colors = context.speedDialColors;
    final int pending = buddy.pendingWatcherApprovals;
    final String status = daemonName == null
        ? _status
        : '$daemonName · $_status';
    final bool hasError = buddy.status == BuddyStatus.error && !dormant;
    return Tooltip(
      message: hasError
          ? (buddy.lastError?.trim().isNotEmpty == true
                ? buddy.lastError!.trim()
                : 'Last turn failed')
          : '',
      child: HomeCard(
        borderColor: pending > 0
            ? colors.waitingPermission.withValues(alpha: 0.7)
            : (hasError
                  ? colors.error.withValues(alpha: 0.55)
                  : (buddy.unreadCount > 0 && !dormant
                        ? scheme.primary.withValues(alpha: 0.45)
                        : null)),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: <Widget>[
              BuddyStatusGlyph(
                status: buddy.status,
                size: 32,
                dormant: dormant,
                color: parseBuddyColor(buddy.color),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      buddy.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      status,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color: buddy.status == BuddyStatus.error && !dormant
                            ? colors.error
                            : (buddy.status == BuddyStatus.idle &&
                                      buddy.unreadCount > 0 &&
                                      !dormant
                                  ? scheme.onSurface
                                  : scheme.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ),
              if (pending > 0)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Tooltip(
                    message: pending == 1
                        ? '1 watcher awaiting approval'
                        : '$pending watchers awaiting approval',
                    child: Icon(
                      Icons.shield_outlined,
                      size: 16,
                      color: colors.waitingPermission,
                    ),
                  ),
                ),
              if (buddy.unreadCount > 0)
                Container(
                  key: Key('home-buddy-unread-${buddy.id}'),
                  margin: const EdgeInsets.only(left: 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.primary,
                    borderRadius: const BorderRadius.all(Radius.circular(10)),
                  ),
                  child: Text(
                    '${buddy.unreadCount}',
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// An unread session: the rail's [SessionRow] in a card, rising in fresh
/// when it finished while the home was showing.
class HomeUnreadCard extends StatelessWidget {
  const HomeUnreadCard({
    super.key,
    required this.recent,
    required this.fresh,
    required this.daemonName,
    required this.projectName,
  });

  final RecentSession recent;
  final bool fresh;
  final String? daemonName;
  final String? projectName;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: FreshArrival(
        fresh: fresh,
        borderRadius: HomeCard.radius,
        child: HomeCard(
          child: SessionRow(
            session: recent.session,
            selected: false,
            daemonId: recent.daemonId,
            projectId: recent.session.projectId,
            projectName: projectName,
            daemonName: daemonName,
            contentPadding: const EdgeInsets.only(left: 12, right: 4),
          ),
        ),
      ),
    );
  }
}

/// Unread's empty state.
class HomeCaughtUp extends StatelessWidget {
  const HomeCaughtUp({super.key});

  @override
  Widget build(BuildContext context) {
    final TextTheme textTheme = Theme.of(context).textTheme;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return HomeCard(
      key: const Key('home-caught-up'),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: <Widget>[
            Icon(
              Icons.done_all,
              size: 20,
              color: context.speedDialColors.success,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                'Nothing unread. Finished sessions land here.',
                style: textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _ago(DateTime then, DateTime now) {
  final Duration age = now.difference(then);
  if (age.inMinutes < 1) return 'just now';
  if (age.inHours < 1) return '${age.inMinutes}m ago';
  if (age.inDays < 1) return '${age.inHours}h ago';
  return '${age.inDays}d ago';
}
