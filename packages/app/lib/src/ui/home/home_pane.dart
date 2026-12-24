import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../state/sessions_store.dart';
import '../left/inbox_new_session.dart';
import 'home_cards.dart';

/// Widest the home column grows; wider panes centre it.
const double _maxContentWidth = 760;

/// Below this content width the New session button drops under the greeting.
const double _compactHeaderWidth = 520;

/// The center pane when nothing is selected: a short greeting, then the
/// daemons still connecting, every Buddy, and the sessions waiting to be read
/// (finished but not yet opened, or waiting on the user), across every active
/// daemon.
///
/// Loads projects, sessions and Buddies for each daemon once it is reachable;
/// the stores keep them live from then on. A session that finishes while the
/// home is showing rises into Unread with a warm halo that cools
/// ([FreshArrival]); what was already there on arrival shows plainly.
class HomePane extends StatefulWidget {
  const HomePane({super.key, this.onSessionCreated, this.now});

  /// Called after New session creates and selects a session.
  final VoidCallback? onSessionCreated;

  /// Clock for the greeting and relative times; tests pin it.
  final DateTime Function()? now;

  @override
  State<HomePane> createState() => _HomePaneState();
}

class _HomePaneState extends State<HomePane> {
  AppData? _data;

  /// Daemons whose first load has been started / has succeeded.
  final Set<String> _requested = <String>{};
  final Set<String> _loaded = <String>{};
  final Set<String> _inFlight = <String>{};
  final Map<String, int> _loadGen = <String, int>{};
  final Map<String, Object> _errors = <String, Object>{};

  /// Unread rows already shown (or present before their daemon loaded); only
  /// rows outside this set arrive fresh.
  final Set<String> _seenUnread = <String>{};
  bool _refreshScheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final AppData data = AppScope.of(context);
    if (!identical(_data, data)) {
      _data?.connections.removeListener(_onConnectionsChanged);
      _data = data;
      data.connections.addListener(_onConnectionsChanged);
      _requested.clear();
      _loaded.clear();
      _inFlight.clear();
      _loadGen.clear();
      _errors.clear();
      _seenUnread.clear();
    }
    _scheduleRefresh();
  }

  @override
  void dispose() {
    _data?.connections.removeListener(_onConnectionsChanged);
    super.dispose();
  }

  void _onConnectionsChanged() {
    final AppData? data = _data;
    if (data != null) {
      for (final DaemonEndpoint endpoint in data.connections.activeEndpoints) {
        final String id = endpoint.id;
        if (data.connections.statusOf(id).outOfReach) {
          _invalidatePendingLoad(id);
        }
      }
    }
    _scheduleRefresh();
  }

  /// Clears a failed or still-pending initial load when a daemon goes out of
  /// reach so the pane retries automatically once the connection returns.
  void _invalidatePendingLoad(String daemonId) {
    if (!_loaded.contains(daemonId) ||
        _errors.containsKey(daemonId) ||
        _inFlight.contains(daemonId)) {
      _requested.remove(daemonId);
      _errors.remove(daemonId);
      _inFlight.remove(daemonId);
      _loadGen[daemonId] = (_loadGen[daemonId] ?? 0) + 1;
    }
  }

  void _scheduleRefresh() {
    if (_refreshScheduled) return;
    _refreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshScheduled = false;
      if (mounted) _refreshReachable();
    });
  }

  /// Starts the first load of every active daemon that can answer. Real
  /// WebSocket clients reject requests until connected; registered fakes rest
  /// at `disconnected` and answer at once.
  void _refreshReachable() {
    final AppData? data = _data;
    if (data == null) return;
    final Set<String> active = <String>{
      for (final DaemonEndpoint endpoint in data.connections.activeEndpoints)
        endpoint.id,
    };
    _requested.removeWhere((String id) => !active.contains(id));
    _loaded.removeWhere((String id) => !active.contains(id));
    _inFlight.removeWhere((String id) => !active.contains(id));
    _loadGen.removeWhere((String id, int _) => !active.contains(id));
    _errors.removeWhere((String id, Object _) => !active.contains(id));
    for (final String daemonId in active) {
      data.clientFor(daemonId);
      final ConnectionStatus status = data.connections.statusOf(daemonId);
      if (status.outOfReach) {
        _invalidatePendingLoad(daemonId);
        continue;
      }
      if (!_requested.add(daemonId)) continue;
      unawaited(_load(data, daemonId));
    }
  }

  Future<void> _load(AppData data, String daemonId) async {
    final int gen = (_loadGen[daemonId] ?? 0) + 1;
    _loadGen[daemonId] = gen;
    _inFlight.add(daemonId);
    try {
      await Future.wait<void>(<Future<void>>[
        data.projects.refresh(daemonId),
        data.sessions.refresh(daemonId),
        data.buddies.refresh(daemonId),
      ]);
      if (!mounted || !identical(_data, data) || _loadGen[daemonId] != gen) {
        return;
      }
      _errors.remove(daemonId);
      // What the load brought was waiting already; it is not a new moment.
      for (final RecentSession recent in _unread(data, <String>{daemonId})) {
        _seenUnread.add(_unreadKey(recent));
      }
      _loaded.add(daemonId);
    } on Object catch (error) {
      if (!mounted || !identical(_data, data) || _loadGen[daemonId] != gen) {
        return;
      }
      if (data.connections.statusOf(daemonId).outOfReach) {
        _requested.remove(daemonId);
        _errors.remove(daemonId);
      } else {
        // The stores record the failure too; this keeps a Retry on screen.
        _errors[daemonId] = error;
      }
    } finally {
      if (identical(_data, data) && _loadGen[daemonId] == gen) {
        _inFlight.remove(daemonId);
        if (mounted) setState(() {});
      }
    }
  }

  void _retry(String daemonId) {
    _requested.remove(daemonId);
    _errors.remove(daemonId);
    _inFlight.remove(daemonId);
    _loadGen[daemonId] = (_loadGen[daemonId] ?? 0) + 1;
    final AppData? data = _data;
    if (data != null) data.reconnect(daemonId);
    _refreshReachable();
    setState(() {});
  }

  /// Sessions waiting to be read: finished since last opened, or waiting on
  /// the user. Ordered like the Inbox (pinned, then in progress, then newest).
  static List<RecentSession> _unread(AppData data, Set<String> daemonIds) {
    final bool hideBuddy = data.settings.hideBuddySessions;
    return data.sessions.recentSessions(
      daemonIds: daemonIds,
      where: (String daemonId, Session session) =>
          (!hideBuddy || !session.isBuddySession) &&
          (session.status == SessionStatus.waitingPermission ||
              data.sessions.isDone(daemonId, session.id)),
    );
  }

  /// A new completion (or a new wait) is a new arrival, even for a session
  /// that was unread before.
  static String _unreadKey(RecentSession recent) {
    final Session session = recent.session;
    final String reason = session.status == SessionStatus.waitingPermission
        ? 'waiting'
        : 'done${session.completionRevision}';
    return '${recent.daemonId}/${session.id}/$reason';
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.connections,
        data.sessions,
        data.buddies,
        data.projects,
        data.settings,
      ]),
      builder: (BuildContext context, Widget? _) => _buildHome(context, data),
    );
  }

  Widget _buildHome(BuildContext context, AppData data) {
    final DateTime now = (widget.now ?? DateTime.now)();
    final List<DaemonEndpoint> endpoints = data.connections.activeEndpoints;
    final Set<String> daemonIds = <String>{
      for (final DaemonEndpoint endpoint in endpoints) endpoint.id,
    };
    final Map<String, String> daemonNames = <String, String>{
      for (final DaemonEndpoint endpoint in endpoints)
        endpoint.id: endpoint.name,
    };
    final List<DaemonEndpoint> connecting = <DaemonEndpoint>[
      for (final DaemonEndpoint endpoint in endpoints)
        if (data.connections.statusOf(endpoint.id).outOfReach) endpoint,
    ];
    final List<DaemonEndpoint> failedLoads = <DaemonEndpoint>[
      for (final DaemonEndpoint endpoint in endpoints)
        if (_errors.containsKey(endpoint.id) &&
            !data.connections.statusOf(endpoint.id).outOfReach)
          endpoint,
    ];
    final List<_HomeBuddy> buddies = _buddies(data, endpoints);
    final List<RecentSession> unread = _unread(data, daemonIds);
    final int running = data.sessions
        .recentSessions(
          daemonIds: daemonIds,
          where: (String daemonId, Session session) =>
              session.status == SessionStatus.running &&
              !data.connections.statusOf(daemonId).outOfReach,
        )
        .length;
    final bool allOutOfReach =
        endpoints.isEmpty || connecting.length == endpoints.length;
    final bool anyLoaded = _loaded.isNotEmpty;

    // Mark what this frame shows; anything new since its daemon loaded is
    // a session that just finished (or started waiting) and rises in.
    final List<bool> fresh = <bool>[
      for (final RecentSession recent in unread)
        _seenUnread.add(_unreadKey(recent)) &&
            _loaded.contains(recent.daemonId),
    ];

    final bool still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final EdgeInsets safe = MediaQuery.paddingOf(context);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double gutter = math.max(
          20,
          (constraints.maxWidth - _maxContentWidth) / 2,
        );
        final double contentWidth = constraints.maxWidth - gutter * 2;
        EdgeInsets inset(double top, [double bottom = 0]) =>
            EdgeInsets.fromLTRB(gutter, top, gutter, bottom);
        return CustomScrollView(
          key: const Key('home-pane'),
          slivers: <Widget>[
            SliverPadding(
              padding: inset(32),
              sliver: SliverToBoxAdapter(
                child: HomeHeader(
                  greeting: _greeting(now),
                  summary: _summary(
                    endpoints: endpoints,
                    allOutOfReach: allOutOfReach,
                    unread: unread,
                    running: running,
                    buddyMessages: buddies.fold<int>(
                      0,
                      (int sum, _HomeBuddy b) => sum + b.buddy.unreadCount,
                    ),
                  ),
                  flame: endpoints.isEmpty
                      ? HomeFlame.out
                      : allOutOfReach
                      ? HomeFlame.dormant
                      : running > 0
                      ? HomeFlame.cooking
                      : HomeFlame.warm,
                  compact: contentWidth < _compactHeaderWidth,
                  onNewSession: endpoints.isEmpty
                      ? null
                      : () => showInboxNewSession(
                          context,
                          onSessionCreated: widget.onSessionCreated,
                        ),
                ),
              ),
            ),
            // Always present so the last connecting card can ease away.
            SliverPadding(
              padding: inset(0),
              sliver: SliverToBoxAdapter(
                child: HomeConnectingSection(
                  key: const Key('home-connecting'),
                  still: still,
                  children: <Widget>[
                    for (final DaemonEndpoint endpoint in connecting)
                      HomeDaemonCard(
                        key: ValueKey<String>('home-connecting-${endpoint.id}'),
                        name: endpoint.name,
                        url: endpoint.displayAddress,
                        status: data.connections.statusOf(endpoint.id),
                        onRetry: () => data.reconnect(endpoint.id),
                      ),
                    for (final DaemonEndpoint endpoint in failedLoads)
                      HomeDaemonCard(
                        key: ValueKey<String>('home-load-error-${endpoint.id}'),
                        name: endpoint.name,
                        url: endpoint.displayAddress,
                        status: ConnectionStatus.connected,
                        loadFailed: true,
                        onRetry: () => _retry(endpoint.id),
                      ),
                  ],
                ),
              ),
            ),
            if (buddies.isNotEmpty) ...<Widget>[
              SliverPadding(
                padding: inset(0),
                sliver: SliverToBoxAdapter(
                  child: HomeSectionHeader(
                    title: 'Buddies',
                    count: buddies.length,
                  ),
                ),
              ),
              SliverPadding(
                padding: inset(0),
                sliver: SliverGrid.builder(
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 380,
                    mainAxisExtent: 64,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                  ),
                  itemCount: buddies.length,
                  itemBuilder: (BuildContext context, int index) {
                    final _HomeBuddy entry = buddies[index];
                    return HomeBuddyCard(
                      key: ValueKey<String>(
                        'home-buddy-${entry.daemonId}-${entry.buddy.id}',
                      ),
                      buddy: entry.buddy,
                      daemonName: endpoints.length > 1
                          ? daemonNames[entry.daemonId]
                          : null,
                      dormant: data.connections
                          .statusOf(entry.daemonId)
                          .outOfReach,
                      now: now,
                      onTap: () => data.selection.selectBuddy(
                        daemonId: entry.daemonId,
                        buddyId: entry.buddy.id,
                      ),
                    );
                  },
                ),
              ),
            ],
            if (unread.isNotEmpty || anyLoaded) ...<Widget>[
              SliverPadding(
                padding: inset(0),
                sliver: SliverToBoxAdapter(
                  child: HomeSectionHeader(
                    title: 'Unread',
                    count: unread.length,
                  ),
                ),
              ),
              if (unread.isEmpty)
                SliverPadding(
                  padding: inset(0),
                  sliver: const SliverToBoxAdapter(child: HomeCaughtUp()),
                )
              else
                SliverPadding(
                  padding: inset(0),
                  sliver: SliverList.builder(
                    itemCount: unread.length,
                    itemBuilder: (BuildContext context, int index) {
                      final RecentSession recent = unread[index];
                      return HomeUnreadCard(
                        key: ValueKey<String>(
                          'home-unread-${recent.daemonId}-${recent.session.id}',
                        ),
                        recent: recent,
                        fresh: fresh[index],
                        daemonName: endpoints.length > 1
                            ? daemonNames[recent.daemonId]
                            : null,
                        projectName: _projectName(data, recent),
                      );
                    },
                  ),
                ),
            ],
            SliverPadding(padding: inset(0, 32 + safe.bottom)),
          ],
        );
      },
    );
  }

  static String? _projectName(AppData data, RecentSession recent) {
    for (final Project project in data.projects.projectsFor(recent.daemonId)) {
      if (project.id == recent.session.projectId) return project.name;
    }
    return null;
  }

  /// Every Buddy on every active daemon: unread first, then those waiting on
  /// approval, then those at work, then by name.
  static List<_HomeBuddy> _buddies(
    AppData data,
    List<DaemonEndpoint> endpoints,
  ) {
    final List<_HomeBuddy> all = <_HomeBuddy>[
      for (final DaemonEndpoint endpoint in endpoints)
        for (final Buddy buddy in data.buddies.buddiesFor(endpoint.id))
          _HomeBuddy(endpoint.id, buddy),
    ];
    int rank(Buddy buddy) {
      if (buddy.unreadCount > 0) return 0;
      if (buddy.pendingWatcherApprovals > 0) return 1;
      return switch (buddy.status) {
        BuddyStatus.onCall ||
        BuddyStatus.running ||
        BuddyStatus.checking ||
        BuddyStatus.waking => 2,
        BuddyStatus.error => 3,
        BuddyStatus.idle => 4,
        BuddyStatus.paused => 5,
      };
    }

    all.sort((_HomeBuddy a, _HomeBuddy b) {
      final int byRank = rank(a.buddy).compareTo(rank(b.buddy));
      if (byRank != 0) return byRank;
      final int byName = a.buddy.name.toLowerCase().compareTo(
        b.buddy.name.toLowerCase(),
      );
      return byName != 0 ? byName : a.daemonId.compareTo(b.daemonId);
    });
    return all;
  }

  static String _greeting(DateTime now) {
    final int hour = now.hour;
    if (hour >= 5 && hour < 12) return 'Good morning';
    if (hour >= 12 && hour < 17) return 'Good afternoon';
    if (hour >= 17 && hour < 22) return 'Good evening';
    return 'Burning the midnight oil';
  }

  static String _summary({
    required List<DaemonEndpoint> endpoints,
    required bool allOutOfReach,
    required List<RecentSession> unread,
    required int running,
    required int buddyMessages,
  }) {
    if (endpoints.isEmpty) return 'Add a daemon from the Sessions tab to begin.';
    final int waiting = unread
        .where(
          (RecentSession r) =>
              r.session.status == SessionStatus.waitingPermission,
        )
        .length;
    final int finished = unread.length - waiting;
    final List<String> parts = <String>[
      if (waiting > 0) '$waiting waiting on you',
      if (finished > 0) '$finished finished',
      if (buddyMessages > 0)
        '$buddyMessages Buddy ${buddyMessages == 1 ? 'message' : 'messages'}',
      if (running > 0) '$running cooking',
    ];
    if (parts.isNotEmpty) return parts.join(' · ');
    if (allOutOfReach) {
      return endpoints.length == 1
          ? 'Connecting to your daemon…'
          : 'Connecting to your daemons…';
    }
    return 'All caught up. Pick a session or start a new one.';
  }
}

/// Total unread items surfaced on Home across all active daemons: finished or
/// permission-waiting sessions (honouring `hideBuddySessions`) plus unread
/// Buddy messages.
int homeUnreadCount(AppData data) {
  final List<DaemonEndpoint> endpoints = data.connections.activeEndpoints;
  if (endpoints.isEmpty) return 0;
  final Set<String> daemonIds = <String>{
    for (final DaemonEndpoint endpoint in endpoints) endpoint.id,
  };
  final int unreadSessions = _HomePaneState._unread(data, daemonIds).length;
  int buddyMessages = 0;
  for (final DaemonEndpoint endpoint in endpoints) {
    for (final Buddy buddy in data.buddies.buddiesFor(endpoint.id)) {
      buddyMessages += buddy.unreadCount;
    }
  }
  return unreadSessions + buddyMessages;
}

/// True when no active daemon can currently be reached.
bool homeAllOutOfReach(AppData data) {
  final List<DaemonEndpoint> endpoints = data.connections.activeEndpoints;
  return endpoints.isEmpty ||
      endpoints.every(
        (DaemonEndpoint endpoint) =>
            data.connections.statusOf(endpoint.id).outOfReach,
      );
}

@immutable
class _HomeBuddy {
  const _HomeBuddy(this.daemonId, this.buddy);

  final String daemonId;
  final Buddy buddy;
}
