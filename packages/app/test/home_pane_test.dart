import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'package:speeddial_app/main.dart';
import 'package:speeddial_app/src/api/daemon_frame_channel.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/ui/flame.dart';
import 'package:speeddial_app/src/ui/home/home_pane.dart';

/// A fake daemon whose session and Buddy lists are set by the test.
class _HomeFake extends FakeDaemonClient {
  _HomeFake({
    this.sessions = const <Session>[],
    this.buddies = const <Buddy>[],
  });

  /// Listed only; the fake can't open these. Tests that open a session use
  /// a seeded one marked done with [_markDone].
  final List<Session> sessions;
  final List<Buddy> buddies;
  Future<List<Buddy>> Function()? onListBuddies;

  @override
  Future<List<Session>> listSessions({
    String? projectId,
    bool includeArchived = false,
  }) async => <Session>[
    ...await super.listSessions(
      projectId: projectId,
      includeArchived: includeArchived,
    ),
    ...sessions,
  ];

  @override
  Future<List<Buddy>> listBuddies() async {
    final Future<List<Buddy>> Function()? override = onListBuddies;
    if (override != null) return override();
    return buddies;
  }
}

/// In-memory wire channel whose handshake completes on [readyGate].
class _DelayedHomeChannel implements DaemonFrameChannel {
  _DelayedHomeChannel({
    required this.readyGate,
    this.sessions = const <Session>[],
    this.buddies = const <Buddy>[],
  });

  final Completer<void> readyGate;
  final List<Session> sessions;
  final List<Buddy> buddies;
  final StreamController<Object?> _incoming = StreamController<Object?>();
  bool _closed = false;

  @override
  Future<void> get ready => readyGate.future;

  @override
  Stream<Object?> get stream => _incoming.stream;

  @override
  void add(Object? data) {
    final Map<String, Object?> request = (jsonDecode(data! as String) as Map)
        .cast<String, Object?>();
    final Object result = switch (request['method']) {
      'auth.authenticate' => <String, Object?>{'ok': true},
      'projects.list' => <String, Object?>{
        'projects': <Map<String, Object?>>[
          Project(
            id: 'proj-demo',
            name: 'Demo',
            path: '/demo',
            addedAt: DateTime.utc(2026, 12, 14),
            lastActiveAt: DateTime.utc(2026, 12, 14),
          ).toJson(),
        ],
      },
      'sessions.list' => <String, Object?>{
        'sessions': <Map<String, Object?>>[
          for (final Session s in sessions) s.toJson(),
        ],
      },
      'buddies.list' => <String, Object?>{
        'buddies': <Map<String, Object?>>[
          for (final Buddy b in buddies) b.toJson(),
        ],
      },
      'notes.list' => <String, Object?>{'notes': <Object?>[]},
      _ => throw StateError('Unexpected method: ${request['method']}'),
    };
    _incoming.add(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'id': request['id'],
        'result': result,
      }),
    );
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _incoming.close();
  }
}

Session _session(
  String id,
  String title, {
  bool done = false,
  SessionStatus status = SessionStatus.idle,
  String? buddyName,
}) {
  final DateTime at = DateTime.utc(2026, 12, 14, 1);
  return Session(
    id: id,
    projectId: 'proj-demo',
    providerId: 'claude',
    title: title,
    status: status,
    model: null,
    cwd: '/demo',
    baseBranch: null,
    yolo: false,
    archived: false,
    done: done,
    completionRevision: done ? 1 : 0,
    createdByBuddyId: buddyName == null ? null : 'buddy-x',
    createdByBuddyName: buddyName,
    createdAt: at,
    updatedAt: at,
  );
}

/// [session], finished and not yet read.
Session _markDone(Session session) => Session(
  id: session.id,
  projectId: session.projectId,
  providerId: session.providerId,
  title: session.title,
  status: SessionStatus.idle,
  model: session.model,
  cwd: session.cwd,
  baseBranch: session.baseBranch,
  yolo: session.yolo,
  archived: false,
  done: true,
  completionRevision: session.completionRevision + 1,
  createdAt: session.createdAt,
  lastActivityAt: session.lastActivityAt,
  updatedAt: session.updatedAt.add(const Duration(seconds: 1)),
);

Buddy _buddy(
  String id,
  String name, {
  BuddyStatus status = BuddyStatus.idle,
  int unread = 0,
  int pending = 0,
}) {
  final DateTime at = DateTime.utc(2026, 12, 14, 1);
  return Buddy(
    id: id,
    name: name,
    persona: '',
    providerId: 'claude',
    model: null,
    models: const <String>[],
    thinkingLevel: null,
    thinkingLevels: const <String>[],
    heartbeatMinutes: 60,
    sessionIdleMinutes: 30,
    maxContextTokens: 100000,
    maxSessionTurns: 20,
    quietHoursStart: null,
    quietHoursEnd: null,
    autoApproveWatchers: false,
    paused: status == BuddyStatus.paused,
    status: status,
    dbPath: '/demo/buddy.db',
    unreadCount: unread,
    pendingWatcherApprovals: pending,
    activeWatcherCount: 0,
    memoCount: 0,
    createdAt: at,
    updatedAt: at,
  );
}

void main() {
  tearDown(() {
    TestWidgetsFlutterBinding.instance.platformDispatcher
        .clearAccessibilityFeaturesTestValue();
  });

  /// Pumps the real app with [daemons] (id → client) and nothing selected.
  Future<AppData> pumpHome(
    WidgetTester tester, {
    Map<String, FakeDaemonClient> daemons = const <String, FakeDaemonClient>{},
    Map<String, ConnectionStatus> statuses = const <String, ConnectionStatus>{},
    Size size = const Size(1440, 900),
  }) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final AppData data = AppData();
    for (final MapEntry<String, FakeDaemonClient> entry in daemons.entries) {
      data.registerClient(entry.key, entry.value);
      await data.connections.addEndpoint(
        id: entry.key,
        name: 'Daemon ${entry.key}',
        url: 'fake://${entry.key}',
        token: '',
      );
    }
    statuses.forEach(data.connections.setStatus);
    addTearDown(data.dispose);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(SpeedDialApp(data: data));
    // A post-frame callback starts the loads; let them land.
    await tester.pump();
    await tester.pump();
    await tester.pump();
    return data;
  }

  Finder inHome(Finder finder) =>
      find.descendant(of: find.byType(HomePane), matching: finder);

  testWidgets('with no daemons it invites adding one', (
    WidgetTester tester,
  ) async {
    await pumpHome(tester);

    expect(find.byType(HomePane), findsOneWidget);
    expect(find.text('Add a daemon from the Sessions tab to begin.'), findsOneWidget);
    final FilledButton newSession = tester.widget<FilledButton>(
      find.byKey(const Key('home-new-session')),
    );
    expect(newSession.onPressed, isNull);
    expect(inHome(find.text('Unread')), findsNothing);
  });

  testWidgets('shows Buddies, unread sessions and connecting daemons', (
    WidgetTester tester,
  ) async {
    await pumpHome(
      tester,
      daemons: <String, FakeDaemonClient>{
        'a': _HomeFake(
          sessions: <Session>[
            _session('s-done', 'Fix the flaky test', done: true),
            _session(
              's-wait',
              'Migrate settings',
              status: SessionStatus.waitingPermission,
            ),
            _session('s-idle', 'Quiet idle session'),
          ],
          buddies: <Buddy>[
            _buddy('b-ops', 'Ops Buddy', pending: 1),
            _buddy('b-rel', 'Release Buddy', unread: 2),
          ],
        ),
        'b': FakeDaemonClient(),
        'c': FakeDaemonClient(),
      },
      statuses: <String, ConnectionStatus>{
        'b': ConnectionStatus.connecting,
        'c': ConnectionStatus.failed,
      },
    );

    expect(inHome(find.text('Ops Buddy')), findsOneWidget);
    expect(inHome(find.text('Release Buddy')), findsOneWidget);
    expect(find.byKey(const Key('home-buddy-unread-b-rel')), findsOneWidget);
    expect(inHome(find.textContaining('2 new messages')), findsOneWidget);
    expect(inHome(find.text('Fix the flaky test')), findsOneWidget);
    expect(inHome(find.text('Migrate settings')), findsOneWidget);
    expect(inHome(find.text('Quiet idle session')), findsNothing);
    // The connecting daemon burns a live pilot light; the failed one waits
    // grey and still with a Retry.
    expect(inHome(find.text('Preheating… connecting')), findsOneWidget);
    expect(
      inHome(find.text("Can't reach it yet · will retry")),
      findsOneWidget,
    );
    expect(inHome(find.text('Retry now')), findsOneWidget);
    final Iterable<Flame> pilots = tester
        .widgetList<Flame>(inHome(find.byType(Flame)))
        .where((Flame f) => f.intensity == FlameIntensity.pilot);
    expect(pilots.map((Flame f) => f.dormant), <bool>[false, true]);
    expect(
      tester.widget<Text>(find.byKey(const Key('home-summary'))).data,
      '1 waiting on you · 1 finished · 2 Buddy messages',
    );
  });

  testWidgets('tapping a Buddy or an unread session opens it', (
    WidgetTester tester,
  ) async {
    final _HomeFake fake = _HomeFake(
      buddies: <Buddy>[_buddy('b-ops', 'Ops Buddy')],
    );
    final AppData data = await pumpHome(
      tester,
      daemons: <String, FakeDaemonClient>{'a': fake},
    );
    final Session seeded = (await fake.listSessions()).first;
    data.sessions.rememberSearchResult('a', _markDone(seeded));
    await tester.pump();

    await tester.tap(inHome(find.text('Ops Buddy')));
    await tester.pump();
    expect(data.selection.selectedDaemonId, 'a');
    expect(data.selection.selectedBuddyId, 'b-ops');

    data.selection.selectDaemon(null);
    await tester.pump();
    await tester.pump();
    await tester.tap(inHome(find.text(seeded.title)));
    await tester.pump();
    expect(data.selection.selectedDaemonId, 'a');
    expect(data.selection.selectedSessionId, seeded.id);
    expect(find.byType(HomePane), findsNothing);
  });

  testWidgets('a daemon that connects leaves Connecting and loads', (
    WidgetTester tester,
  ) async {
    final AppData data = await pumpHome(
      tester,
      daemons: <String, FakeDaemonClient>{
        'b': _HomeFake(buddies: <Buddy>[_buddy('b-late', 'Late Buddy')]),
      },
      statuses: <String, ConnectionStatus>{'b': ConnectionStatus.connecting},
    );
    expect(inHome(find.text('Preheating… connecting')), findsOneWidget);
    expect(inHome(find.text('Late Buddy')), findsNothing);
    expect(
      tester.widget<Text>(find.byKey(const Key('home-summary'))).data,
      'Connecting to your daemon…',
    );

    data.connections.setStatus('b', ConnectionStatus.connected);
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(inHome(find.text('Preheating… connecting')), findsNothing);
    expect(inHome(find.text('Late Buddy')), findsOneWidget);
    expect(find.byKey(const Key('home-caught-up')), findsOneWidget);
  });

  testWidgets('a session that finishes while home shows rises in once', (
    WidgetTester tester,
  ) async {
    final AppData data = await pumpHome(
      tester,
      daemons: <String, FakeDaemonClient>{
        'a': _HomeFake(
          sessions: <Session>[_session('s-old', 'Already unread', done: true)],
        ),
      },
    );
    // What was unread on arrival shows plainly: nothing is animating.
    expect(inHome(find.text('Already unread')), findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);

    data.sessions.rememberSearchResult(
      'a',
      _session('s-new', 'Just finished', done: true),
    );
    await tester.pump();
    expect(inHome(find.text('Just finished')), findsOneWidget);
    expect(tester.hasRunningAnimations, isTrue);
    final double start = tester
        .getSize(find.byKey(const ValueKey<String>('home-unread-a-s-new')))
        .height;

    await tester.pump(const Duration(milliseconds: 600));
    final double landed = tester
        .getSize(find.byKey(const ValueKey<String>('home-unread-a-s-new')))
        .height;
    expect(landed, greaterThan(start));

    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.hasRunningAnimations, isFalse);

    // Rebuilds never replay it, nor does a session that is not unread.
    data.sessions.rememberSearchResult('a', _session('s-quiet', 'Quiet'));
    await tester.pump();
    expect(inHome(find.text('Quiet')), findsNothing);
    expect(inHome(find.text('Just finished')), findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('reduced motion: a finished session appears at once', (
    WidgetTester tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    final AppData data = await pumpHome(
      tester,
      daemons: <String, FakeDaemonClient>{'a': _HomeFake()},
    );

    data.sessions.rememberSearchResult(
      'a',
      _session('s-new', 'Just finished', done: true),
    );
    await tester.pump();
    expect(inHome(find.text('Just finished')), findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('Buddy sessions follow the hide-Buddy-sessions setting', (
    WidgetTester tester,
  ) async {
    final AppData data = await pumpHome(
      tester,
      daemons: <String, FakeDaemonClient>{
        'a': _HomeFake(
          sessions: <Session>[
            _session(
              's-buddy',
              'Nightly audit',
              done: true,
              buddyName: 'Ops Buddy',
            ),
          ],
        ),
      },
    );
    expect(inHome(find.text('Nightly audit')), findsOneWidget);

    await data.settings.setHideBuddySessions(true);
    await tester.pump();
    expect(inHome(find.text('Nightly audit')), findsNothing);
    expect(find.byKey(const Key('home-caught-up')), findsOneWidget);
  });

  testWidgets('phone layout stacks the New session button under the greeting', (
    WidgetTester tester,
  ) async {
    await pumpHome(
      tester,
      daemons: <String, FakeDaemonClient>{'a': _HomeFake()},
      size: const Size(390, 844),
    );
    final Rect summary = tester.getRect(find.byKey(const Key('home-summary')));
    final Rect button = tester.getRect(
      find.byKey(const Key('home-new-session')),
    );
    expect(button.top, greaterThan(summary.bottom));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'cold boot with a connecting websocket daemon waits and loads without Retry',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final Completer<void> readyGate = Completer<void>();
      final ConnectionsStore connections = ConnectionsStore();
      await connections.addEndpoint(
        id: 'fw',
        name: 'fw',
        url: 'ws://fw.local:7331/ws',
        token: 'secret',
      );
      final AppData data = AppData(
        connections: connections,
        daemonChannelFactory: (_) => _DelayedHomeChannel(
          readyGate: readyGate,
          sessions: <Session>[
            _session('s-done', 'Finished task', done: true),
          ],
          buddies: <Buddy>[_buddy('b-acc', 'Accountant')],
        ),
      );
      addTearDown(data.dispose);
      unawaited(data.connectAll());

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(SpeedDialApp(data: data));
      await tester.pump();
      await tester.pump();

      // While the handshake is still in flight, Home shows the connecting card
      // and never fires a doomed RPC that latches into "Could not load sessions".
      expect(inHome(find.text('Preheating… connecting')), findsOneWidget);
      expect(inHome(find.text('Could not load sessions')), findsNothing);
      expect(inHome(find.text('Retry')), findsNothing);
      expect(find.byKey(const Key('home-caught-up')), findsNothing);

      await tester.runAsync(() async {
        readyGate.complete();
        final DateTime deadline = DateTime.now().add(
          const Duration(seconds: 5),
        );
        while (data.connections.statusOf('fw') != ConnectionStatus.connected) {
          if (DateTime.now().isAfter(deadline)) {
            fail('daemon did not connect in time');
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      expect(inHome(find.text('Preheating… connecting')), findsNothing);
      expect(inHome(find.text('Could not load sessions')), findsNothing);
      expect(inHome(find.text('Retry')), findsNothing);
      expect(inHome(find.text('Accountant')), findsOneWidget);
      expect(inHome(find.text('Finished task')), findsOneWidget);
    },
  );

  testWidgets('recovers automatically when a daemon drops mid-load and '
      'reconnects', (WidgetTester tester) async {
    final Completer<List<Buddy>> firstLoad = Completer<List<Buddy>>();
    int calls = 0;
    final _HomeFake fake = _HomeFake(
      buddies: <Buddy>[_buddy('b-ops', 'Ops Buddy')],
    );
    fake.onListBuddies = () {
      calls++;
      if (calls == 1) return firstLoad.future;
      return Future<List<Buddy>>.value(fake.buddies);
    };
    final AppData data = await pumpHome(
      tester,
      daemons: <String, FakeDaemonClient>{'a': fake},
      statuses: <String, ConnectionStatus>{'a': ConnectionStatus.connected},
    );
    expect(calls, 1);

    // Socket drops while the initial load is still in flight, then the
    // in-flight RPC fails with a connection error.
    data.connections.setStatus('a', ConnectionStatus.reconnecting);
    firstLoad.completeError(const DaemonConnectionError('peer closed'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      inHome(find.text('Reheating… reconnecting shortly')),
      findsOneWidget,
    );
    expect(inHome(find.text('Could not load sessions')), findsNothing);

    // Reconnecting automatically retries and loads without manual Retry.
    data.connections.setStatus('a', ConnectionStatus.connected);
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(inHome(find.text('Could not load sessions')), findsNothing);
    expect(inHome(find.text('Ops Buddy')), findsOneWidget);
  });

  testWidgets('shows Retry on a connected load failure and recovers on tap', (
    WidgetTester tester,
  ) async {
    int calls = 0;
    final _HomeFake fake = _HomeFake(
      buddies: <Buddy>[_buddy('b-ops', 'Ops Buddy')],
    );
    fake.onListBuddies = () async {
      calls++;
      if (calls == 1) throw StateError('temporary failure');
      return fake.buddies;
    };
    await pumpHome(
      tester,
      daemons: <String, FakeDaemonClient>{'a': fake},
      statuses: <String, ConnectionStatus>{'a': ConnectionStatus.connected},
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(inHome(find.text('Could not load sessions')), findsOneWidget);
    expect(inHome(find.text('Retry')), findsOneWidget);
    expect(find.byKey(const Key('home-caught-up')), findsNothing);

    await tester.tap(inHome(find.text('Retry')));
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(inHome(find.text('Could not load sessions')), findsNothing);
    expect(inHome(find.text('Ops Buddy')), findsOneWidget);
    expect(find.byKey(const Key('home-caught-up')), findsOneWidget);
  });
}
