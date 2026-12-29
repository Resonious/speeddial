import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/state/chat_store.dart';

/// Polls until [condition] holds, failing the test after [timeout].
Future<void> _waitUntil(
  FutureOr<bool> Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final DateTime deadline = DateTime.now().add(timeout);
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _flushMicrotasks() => Future<void>.delayed(Duration.zero);

/// Fake whose listing/history calls are counted and whose history fetch can
/// be failed on demand.
class _InstrumentedFake extends FakeDaemonClient {
  _InstrumentedFake() : super(eventDelay: const Duration(milliseconds: 1));

  int listSessionsCalls = 0;
  int listProjectsCalls = 0;
  int historyCalls = 0;
  bool failHistory = false;

  @override
  Future<List<Session>> listSessions({
    String? projectId,
    bool includeArchived = false,
  }) {
    listSessionsCalls++;
    return super.listSessions(
      projectId: projectId,
      includeArchived: includeArchived,
    );
  }

  @override
  Future<List<Project>> listProjects() {
    listProjectsCalls++;
    return super.listProjects();
  }

  @override
  Future<({List<SessionEvent> events, bool hasMore})> history(
    String sessionId, {
    int limit = 200,
    int? beforeSeq,
    int? afterSeq,
  }) {
    historyCalls++;
    if (failHistory) {
      return Future<({List<SessionEvent> events, bool hasMore})>.error(
        StateError('daemon unreachable'),
      );
    }
    return super.history(
      sessionId,
      limit: limit,
      beforeSeq: beforeSeq,
      afterSeq: afterSeq,
    );
  }
}

class _RecordingHistoryFake extends FakeDaemonClient {
  _RecordingHistoryFake(this.calls)
    : super(eventDelay: const Duration(milliseconds: 1));

  final List<({int? beforeSeq, int? afterSeq})> calls;

  @override
  Future<({List<SessionEvent> events, bool hasMore})> history(
    String sessionId, {
    int limit = 200,
    int? beforeSeq,
    int? afterSeq,
  }) {
    calls.add((beforeSeq: beforeSeq, afterSeq: afterSeq));
    return super.history(
      sessionId,
      limit: limit,
      beforeSeq: beforeSeq,
      afterSeq: afterSeq,
    );
  }
}

class _StalePageFake extends FakeDaemonClient {
  final Completer<void> release = Completer<void>();
  final Completer<void> captured = Completer<void>();
  @override
  Future<({List<SessionEvent> events, bool hasMore})> history(
    String sessionId, {
    int limit = 200,
    int? beforeSeq,
    int? afterSeq,
  }) async {
    final snapshot = await super.history(
      sessionId,
      limit: limit,
      beforeSeq: beforeSeq,
      afterSeq: afterSeq,
    );
    if (beforeSeq != null) {
      captured.complete();
      await release.future;
    }
    return snapshot;
  }
}

/// Delivers the ready notification while the original create reply is in flight.
class _PreparingCreateFake extends FakeDaemonClient {
  _PreparingCreateFake({required this.readyDelay});

  final Duration readyDelay;
  final StreamController<Session> updates =
      StreamController<Session>.broadcast();
  final Completer<Session> ready = Completer<Session>();
  final Completer<void> release = Completer<void>();

  @override
  Stream<Session> get sessionUpdates => updates.stream;

  @override
  Future<Session> createSession({
    required String projectId,
    required String providerId,
    String? model,
    String? title,
    String? baseBranch,
    SessionSandboxMode? sandboxMode,
    bool yolo = false,
    bool shortPrompt = false,
  }) async {
    final Session created = await super.createSession(
      projectId: projectId,
      providerId: providerId,
      model: model,
      title: title,
      baseBranch: baseBranch,
      sandboxMode: sandboxMode,
      yolo: yolo,
      shortPrompt: shortPrompt,
    );
    final Session prepared = Session.fromJson(<String, Object?>{
      ...created.toJson(),
      'preparing': false,
      'status': 'running',
      'title': 'Ready session',
      'updatedAt': created.updatedAt.add(readyDelay).toIso8601String(),
    });
    updates.add(prepared);
    ready.complete(prepared);
    await release.future;
    return Session.fromJson(<String, Object?>{
      ...created.toJson(),
      'preparing': true,
    });
  }

  @override
  Future<void> dispose() async {
    await updates.close();
    await super.dispose();
  }
}

class _GatedSessionListFake extends FakeDaemonClient {
  _GatedSessionListFake()
    : super(eventDelay: const Duration(milliseconds: 100));

  Completer<void>? _captured;
  Completer<void>? _release;

  Future<void> get listCaptured => _captured?.future ?? Future<void>.value();

  void gateNextList() {
    _captured = Completer<void>();
    _release = Completer<void>();
  }

  void releaseList() {
    final Completer<void>? release = _release;
    if (release != null && !release.isCompleted) release.complete();
  }

  @override
  Future<List<Session>> listSessions({
    String? projectId,
    bool includeArchived = false,
  }) async {
    final List<Session> snapshot = await super.listSessions(
      projectId: projectId,
      includeArchived: includeArchived,
    );
    final Completer<void>? captured = _captured;
    final Completer<void>? release = _release;
    if (captured != null && release != null) {
      captured.complete();
      await release.future;
      _captured = null;
      _release = null;
    }
    return snapshot;
  }
}

/// Fails `git.sessionSummaries` until [failing] is cleared, like a daemon
/// that dropped off mid-request.
class _FlakySummariesFake extends FakeDaemonClient {
  bool failing = true;

  @override
  Future<List<SessionGitSummary>> gitSessionSummaries(String projectId) {
    if (failing) throw StateError('connection lost');
    return super.gitSessionSummaries(projectId);
  }
}

/// Fake whose `history()` can be blocked on demand, so tests can hold a
/// resync's refetch open and observe the store's catch-up state.
class _GatedResyncFake extends FakeDaemonClient {
  _GatedResyncFake() : super(eventDelay: const Duration(milliseconds: 1));

  bool blockHistory = false;
  int historyCalls = 0;
  final List<Completer<void>> _gates = <Completer<void>>[];

  void releaseHistory() {
    for (final Completer<void> gate in _gates) {
      if (!gate.isCompleted) gate.complete();
    }
    _gates.clear();
  }

  @override
  Future<({List<SessionEvent> events, bool hasMore})> history(
    String sessionId, {
    int limit = 200,
    int? beforeSeq,
    int? afterSeq,
  }) {
    historyCalls++;
    if (!blockHistory) {
      return super.history(
        sessionId,
        limit: limit,
        beforeSeq: beforeSeq,
        afterSeq: afterSeq,
      );
    }
    final Completer<void> gate = Completer<void>();
    _gates.add(gate);
    return gate.future.then(
      (_) => super.history(
        sessionId,
        limit: limit,
        beforeSeq: beforeSeq,
        afterSeq: afterSeq,
      ),
    );
  }
}

/// History-gated fake whose session list can report a turn still running,
/// as when a client opens a session mid-turn.
class _RunningSnapshotFake extends _GatedResyncFake {
  bool reportRunning = false;

  @override
  Future<List<Session>> listSessions({
    String? projectId,
    bool includeArchived = false,
  }) async {
    final List<Session> sessions = await super.listSessions(
      projectId: projectId,
      includeArchived: includeArchived,
    );
    if (!reportRunning) return sessions;
    return <Session>[
      for (final Session session in sessions)
        Session.fromJson(<String, Object?>{
          ...session.toJson(),
          'status': SessionStatus.running.name,
        }),
    ];
  }
}

/// Fake whose `history()` serves the newest page normally and can hold
/// older pages behind a gate or fail them, so tests can observe the
/// store's incremental page application and mid-backfill retries.
class _GatedPageFake extends FakeDaemonClient {
  _GatedPageFake() : super(eventDelay: const Duration(milliseconds: 1));

  Completer<void>? _gate;
  bool _open = false;
  bool failOlderPages = false;

  /// Lets the held page (and all future pages) through.
  void releaseNextPage() {
    _open = true;
    final Completer<void>? gate = _gate;
    _gate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  @override
  Future<({List<SessionEvent> events, bool hasMore})> history(
    String sessionId, {
    int limit = 200,
    int? beforeSeq,
    int? afterSeq,
  }) {
    if (beforeSeq != null) {
      if (failOlderPages) {
        return Future<({List<SessionEvent> events, bool hasMore})>.error(
          StateError('daemon unreachable mid-backfill'),
        );
      }
      if (!_open) {
        _gate ??= Completer<void>();
        final Completer<void> gate = _gate!;
        return gate.future.then(
          (_) => super.history(
            sessionId,
            limit: limit,
            beforeSeq: beforeSeq,
            afterSeq: afterSeq,
          ),
        );
      }
    }
    return super.history(
      sessionId,
      limit: limit,
      beforeSeq: beforeSeq,
      afterSeq: afterSeq,
    );
  }
}

/// Fake whose `sendMessage` waits for [release] (or fails on [reject]), so
/// tests can observe a send while it is in flight.
class _HeldSendFake extends FakeDaemonClient {
  _HeldSendFake() : super(eventDelay: const Duration(milliseconds: 1));

  final Completer<void> _gate = Completer<void>();

  void release() => _gate.complete();

  void reject(Object error) => _gate.completeError(error);

  @override
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
  }) async {
    await _gate.future;
    await super.sendMessage(sessionId, text, attachments: attachments);
  }
}

/// Fake whose daemon persists a reworded user message, so the echo never
/// matches what the client sent.
class _RewordingFake extends FakeDaemonClient {
  _RewordingFake() : super(eventDelay: const Duration(milliseconds: 1));

  @override
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
  }) => super.sendMessage(sessionId, '$text (reworded)');
}

void main() {
  late FakeDaemonClient fake;
  late AppData app;

  setUp(() {
    fake = FakeDaemonClient(eventDelay: const Duration(milliseconds: 1));
    app = AppData()..registerClient('fake', fake);
  });

  tearDown(() {
    app.dispose();
  });

  test(
    'clientFor resolves registered clients and rejects unknown ids',
    () async {
      expect(app.clientFor('fake'), same(fake));
      expect(() => app.clientFor('nope'), throwsA(isA<StateError>()));
    },
  );

  group('projects', () {
    test(
      'refresh/add/remove update the cache and lastError stays null',
      () async {
        expect(app.projects.projectsFor('fake'), isEmpty);

        await app.projects.refresh('fake');
        expect(app.projects.isLoading('fake'), isFalse);
        final List<Project> seeded = app.projects.projectsFor('fake');
        expect(seeded, hasLength(1));
        expect(seeded.single.name, 'Demo Project');
        expect(seeded.single.path, '/demo');

        final Project added = await app.projects.add(
          'fake',
          '/work/other',
          name: 'Other',
        );
        expect(added.name, 'Other');
        expect(app.projects.projectsFor('fake'), hasLength(2));
        expect(
          app.projects.projectsFor('fake').map((Project p) => p.name),
          containsAll(<String>['Demo Project', 'Other']),
        );

        await app.projects.remove('fake', added.id);
        expect(app.projects.projectsFor('fake'), hasLength(1));
        expect(app.projects.projectsFor('fake').single.id, 'proj-demo');
        expect(app.projects.lastError, isNull);
      },
    );

    test('isLoading is true while a refresh is in flight', () async {
      final Future<void> refreshing = app.projects.refresh('fake');
      expect(app.projects.isLoading('fake'), isTrue);
      await refreshing;
      expect(app.projects.isLoading('fake'), isFalse);
    });

    test('refreshes when the daemon announces projects.changed', () async {
      await app.projects.refresh('fake');
      expect(app.projects.projectsFor('fake'), hasLength(1));

      // Daemon-side add: the subscription triggers a refetch on its own.
      await fake.addProject('/work/other', name: 'Other');
      await _waitUntil(() => app.projects.projectsFor('fake').length == 2);
      expect(
        app.projects.projectsFor('fake').map((Project p) => p.name),
        contains('Other'),
      );

      // Daemon-side remove: the refetch drops it (and its sessions).
      await fake.removeProject('proj-demo');
      await _waitUntil(() => app.projects.projectsFor('fake').length == 1);
      expect(app.projects.projectsFor('fake').single.name, 'Other');
      expect(app.projects.lastError, isNull);
    });
  });

  group('sessions', () {
    for (final Duration readyDelay in <Duration>[
      Duration.zero,
      const Duration(seconds: 1),
    ]) {
      test(
        'late create reply preserves ready metadata with timestamp offset $readyDelay',
        () async {
          final _PreparingCreateFake client = _PreparingCreateFake(
            readyDelay: readyDelay,
          );
          app.registerClient('preparing', client);
          final Future<Session> creating = app.sessions.create(
            'preparing',
            projectId: 'proj-demo',
            providerId: 'omp',
          );
          final Session prepared = await client.ready.future;
          await _flushMicrotasks();
          expect(app.sessions.byId(prepared.id)!.preparing, isFalse);
          client.release.complete();
          final Session result = await creating;
          expect(result.preparing, isFalse);
          expect(result.title, 'Ready session');
          expect(app.sessions.byId(prepared.id)!.preparing, isFalse);
          expect(app.sessions.byId(prepared.id)!.title, 'Ready session');
          expect(app.sessions.byId(prepared.id)!.status, SessionStatus.running);
          expect(
            app.sessions
                .sessionsFor('proj-demo', daemonId: 'preparing')
                .single
                .preparing,
            isFalse,
          );
        },
      );
    }

    test(
      'create/refresh/rename/archive/delete keep the cache consistent',
      () async {
        final String projectId = (await fake.listProjects()).single.id;

        await app.sessions.refresh('fake', projectId: projectId);
        expect(app.sessions.sessionsFor(projectId), hasLength(2));
        expect(app.sessions.byId('sess-1')?.title, 'Build the feature');

        final Session created = await app.sessions.create(
          'fake',
          projectId: projectId,
          providerId: 'omp',
          title: 'Fresh',
        );
        expect(app.sessions.byId(created.id), isNotNull);
        expect(app.sessions.sessionsFor(projectId), hasLength(3));

        await app.sessions.rename('fake', created.id, 'Renamed');
        expect(app.sessions.byId(created.id)!.title, 'Renamed');

        await app.sessions.archive('fake', created.id, true);
        expect(app.sessions.byId(created.id)!.archived, isTrue);

        await app.sessions.delete('fake', created.id);
        expect(app.sessions.byId(created.id), isNull);
        expect(app.sessions.sessionsFor(projectId), hasLength(2));

        // A full refresh (all projects) keeps everything sane.
        await app.sessions.refresh('fake');
        expect(app.sessions.sessionsFor(projectId), hasLength(2));
      },
    );

    test(
      'pins sort first and unpin returns an old session to recent activity',
      () async {
        final String projectId = (await fake.listProjects()).single.id;
        await app.sessions.refresh('fake', projectId: projectId);
        final Session old = app.sessions.sessionsFor(projectId).last;
        await app.sessions.pin('fake', old.id, true);
        final Session newest = await app.sessions.create(
          'fake',
          projectId: projectId,
          providerId: 'omp',
          title: 'Newest',
        );
        expect(app.sessions.sessionsFor(projectId).first.id, old.id);
        expect(app.sessions.recentSessions().first.session.id, old.id);
        await app.sessions.rename('fake', old.id, 'Still pinned');
        await app.sessions.refresh('fake');
        expect(app.sessions.sessionsFor(projectId).first.pinned, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 2));
        await app.sessions.pin('fake', old.id, false);
        final Session unpinned = app.sessions.sessionsFor(projectId).first;
        expect(unpinned.id, old.id);
        expect(unpinned.pinned, isFalse);
        expect(unpinned.lastActivityAt.isAfter(newest.lastActivityAt), isTrue);
      },
    );

    test('orders newly created sessions before older sessions', () async {
      final String projectId = (await fake.listProjects()).single.id;
      await app.sessions.refresh('fake', projectId: projectId);

      await Future<void>.delayed(const Duration(milliseconds: 2));
      final Session firstCreated = await app.sessions.create(
        'fake',
        projectId: projectId,
        providerId: 'omp',
        title: 'First created',
      );
      await Future<void>.delayed(const Duration(milliseconds: 2));
      final Session newest = await fake.createSession(
        projectId: projectId,
        providerId: 'omp',
        title: 'Newest',
      );
      await _flushMicrotasks();

      expect(
        app.sessions.sessionsFor(projectId).take(2).map((Session s) => s.id),
        <String>[newest.id, firstCreated.id],
      );

      await app.sessions.refresh('fake', projectId: projectId);
      expect(
        app.sessions.sessionsFor(projectId).take(2).map((Session s) => s.id),
        <String>[newest.id, firstCreated.id],
      );
    });

    test(
      'projects recent active sessions with daemon and done state',
      () async {
        final String projectId = (await fake.listProjects()).single.id;
        await app.sessions.refresh('fake', projectId: projectId);
        await Future<void>.delayed(const Duration(milliseconds: 2));
        final Session newest = await app.sessions.create(
          'fake',
          projectId: projectId,
          providerId: 'omp',
          title: 'Newest',
        );

        final recent = app.sessions.recentSessions(limit: 2);
        expect(recent, hasLength(2));
        expect(recent.first.daemonId, 'fake');
        expect(recent.first.session.id, newest.id);
        expect(recent.first.done, isFalse);

        await app.sessions.archive('fake', newest.id, true);
        expect(
          app.sessions.recentSessions().map((item) => item.session.id),
          isNot(contains(newest.id)),
        );
      },
    );

    test('in-progress sessions sort above idle ones below pins', () async {
      final String projectId = (await fake.listProjects()).single.id;
      await app.sessions.refresh('fake', projectId: projectId);
      final DateTime base = DateTime.utc(2026, 1, 1);
      Session seed(
        String id,
        DateTime activity,
        SessionStatus status, {
        bool pinned = false,
      }) {
        final Session template = app.sessions.sessionsFor(projectId).first;
        return Session.fromJson(<String, Object?>{
          ...template.toJson(),
          'id': id,
          'status': status.wire,
          'pinned': pinned,
          'lastActivityAt': activity.toIso8601String(),
        });
      }

      List<String> order() => app.sessions
          .sessionsFor(projectId)
          .map((Session s) => s.id)
          .where((String id) => id.startsWith('order-'))
          .toList();

      for (final Session session in <Session>[
        seed('order-pin', base, SessionStatus.idle, pinned: true),
        seed('order-run-old', base, SessionStatus.running),
        seed(
          'order-run-new',
          base.add(const Duration(minutes: 2)),
          SessionStatus.running,
        ),
        seed(
          'order-idle-new',
          base.add(const Duration(minutes: 3)),
          SessionStatus.idle,
        ),
        seed(
          'order-wait',
          base.add(const Duration(minutes: 1)),
          SessionStatus.waitingPermission,
        ),
      ]) {
        app.sessions.rememberSearchResult('fake', session);
      }
      expect(order(), <String>[
        'order-pin',
        'order-run-new',
        'order-wait',
        'order-run-old',
        'order-idle-new',
      ]);
      expect(
        app.sessions
            .recentSessions()
            .map((item) => item.session.id)
            .where((String id) => id.startsWith('order-'))
            .toList(),
        order(),
      );

      // The top in-progress session finishing drops below the others still
      // in progress, even though its activity is now the newest.
      app.sessions.rememberSearchResult(
        'fake',
        seed(
          'order-run-new',
          base.add(const Duration(minutes: 4)),
          SessionStatus.idle,
        ),
      );
      expect(order(), <String>[
        'order-pin',
        'order-wait',
        'order-run-old',
        'order-run-new',
        'order-idle-new',
      ]);
    });

    test('activity moves a session to the top through completion', () async {
      final String projectId = (await fake.listProjects()).single.id;
      await app.sessions.refresh('fake', projectId: projectId);
      app.selection
        ..selectedDaemonId = 'fake'
        ..selectedProjectId = projectId
        ..selectedSessionId = 'sess-1';
      expect(app.sessions.sessionsFor(projectId).first.id, 'sess-1');

      final DateTime before = app.sessions.byId('sess-2')!.lastActivityAt;
      await Future<void>.delayed(const Duration(milliseconds: 2));
      await fake.sendMessage('sess-2', 'finish in the background');
      await _waitUntil(
        () => app.sessions.byId('sess-2')?.status == SessionStatus.running,
      );
      final Session running = app.sessions.byId('sess-2')!;
      expect(running.lastActivityAt.isAfter(before), isTrue);
      expect(app.sessions.sessionsFor(projectId).first.id, 'sess-2');

      await _waitUntil(() => app.sessions.isDone('fake', 'sess-2'));
      final Session completed = app.sessions.byId('sess-2')!;
      expect(completed.lastActivityAt.isAfter(running.lastActivityAt), isTrue);
      expect(app.sessions.sessionsFor(projectId).first.id, 'sess-2');

      final DateTime inactiveActivity = app.sessions
          .byId('sess-1')!
          .lastActivityAt;
      await fake.renameSession('sess-1', 'Metadata only');
      await _flushMicrotasks();
      expect(app.sessions.byId('sess-1')!.lastActivityAt, inactiveActivity);
      expect(app.sessions.sessionsFor(projectId).first.id, 'sess-2');
    });

    test(
      'shows daemon-owned completion until selected and acknowledged',
      () async {
        final String projectId = (await fake.listProjects()).single.id;
        await app.sessions.refresh('fake', projectId: projectId);
        app.selection
          ..selectedDaemonId = 'fake'
          ..selectedProjectId = projectId
          ..selectedSessionId = 'sess-2';

        await fake.sendMessage('sess-1', 'finish in the background');
        await _waitUntil(() => app.sessions.isDone('fake', 'sess-1'));
        expect(app.sessions.byId('sess-1')?.status, SessionStatus.idle);
        expect(app.sessions.isDone('fake', 'sess-1'), isTrue);
        expect(
          app.sessions
              .recentSessions()
              .singleWhere((item) => item.session.id == 'sess-1')
              .done,
          isTrue,
        );

        app.selection.selectedSessionId = 'sess-1';
        expect(app.sessions.isDone('fake', 'sess-1'), isFalse);
        await _waitUntil(
          () async =>
              !(await fake.listSessions(includeArchived: true))
                  .singleWhere((Session session) => session.id == 'sess-1')
                  .done,
        );
        expect(app.sessions.byId('sess-1')!.completionRevision, 1);
        expect(app.sessions.lastError, isNull);
      },
    );

    test('does not mark a selected completed turn done', () async {
      final String projectId = (await fake.listProjects()).single.id;
      await app.sessions.refresh('fake', projectId: projectId);
      app.selection
        ..selectedDaemonId = 'fake'
        ..selectedProjectId = projectId
        ..selectedSessionId = 'sess-1';

      await fake.sendMessage('sess-1', 'finish while visible');
      await _waitUntil(
        () => app.sessions.byId('sess-1')?.status == SessionStatus.running,
      );
      await _waitUntil(
        () => app.sessions.byId('sess-1')?.status == SessionStatus.idle,
      );
      expect(app.sessions.isDone('fake', 'sess-1'), isFalse);
      await _waitUntil(
        () async =>
            !(await fake.listSessions(includeArchived: true))
                .singleWhere((Session session) => session.id == 'sess-1')
                .done,
      );
      expect(app.sessions.byId('sess-1')!.completionRevision, 1);
    });

    test(
      'reacts to daemon sessionUpdates / sessionRemovals without a refresh',
      () async {
        final String projectId = (await fake.listProjects()).single.id;
        await app.sessions.refresh('fake', projectId: projectId);
        expect(app.sessions.byId('sess-1')!.title, 'Build the feature');

        // A daemon-side rename (no store call): the subscription upserts.
        await fake.renameSession('sess-1', 'Renamed externally');
        await _flushMicrotasks();
        expect(app.sessions.byId('sess-1')!.title, 'Renamed externally');
        expect(
          app.sessions
              .sessionsFor(projectId)
              .singleWhere((Session s) => s.id == 'sess-1')
              .title,
          'Renamed externally',
        );

        // A daemon-side create lands in the bucket too.
        final Session created = await fake.createSession(
          projectId: projectId,
          providerId: 'omp',
        );
        await _flushMicrotasks();
        expect(app.sessions.byId(created.id), isNotNull);
        expect(app.sessions.sessionsFor(projectId), hasLength(3));

        // A daemon-side delete removes it.
        await fake.deleteSession(created.id);
        await _flushMicrotasks();
        expect(app.sessions.byId(created.id), isNull);
        expect(app.sessions.sessionsFor(projectId), hasLength(2));
      },
    );

    test('refresh does not overwrite a newer live session update', () async {
      final _GatedSessionListFake gated = _GatedSessionListFake();
      app.registerClient('gated', gated);
      await app.sessions.refresh('gated');

      gated.gateNextList();
      final Future<void> refreshing = app.sessions.refresh('gated');
      await gated.listCaptured;

      await gated.sendMessage('sess-1', 'keep running');
      await _waitUntil(
        () => app.sessions.byId('sess-1')?.status == SessionStatus.running,
      );

      gated.releaseList();
      await refreshing;

      expect(app.sessions.byId('sess-1')?.status, SessionStatus.running);
    });

    test(
      'byId prefers the most recently used daemon for a shared id',
      () async {
        final FakeDaemonClient fake2 = FakeDaemonClient();
        app.registerClient('fake2', fake2);
        await app.sessions.refresh('fake');
        await app.sessions.refresh('fake2'); // last used for both daemons

        await app.sessions.rename('fake2', 'sess-1', 'From fake2');
        expect(app.sessions.byId('sess-1')!.title, 'From fake2');

        await app.sessions.rename('fake', 'sess-1', 'From fake');
        expect(app.sessions.byId('sess-1')!.title, 'From fake');

        // fake's entry is untouched internally; refreshing fake2 makes fake2's
        // copy authoritative again for the shared id.
        await app.sessions.refresh('fake2');
        expect(app.sessions.byId('sess-1')!.title, 'From fake2');
      },
    );

    test('project session lists stay scoped to their daemon', () async {
      final FakeDaemonClient other = FakeDaemonClient();
      app.registerClient('other', other);
      await other.renameSession('sess-1', 'Other daemon session');
      await app.sessions.refresh('fake');
      await app.sessions.refresh('other');

      expect(
        app.sessions
            .sessionsFor('proj-demo', daemonId: 'fake')
            .firstWhere((Session session) => session.id == 'sess-1')
            .title,
        'Build the feature',
      );
      expect(
        app.sessions
            .sessionsFor('proj-demo', daemonId: 'other')
            .firstWhere((Session session) => session.id == 'sess-1')
            .title,
        'Other daemon session',
      );
    });
  });

  group('chat', () {
    test('rewind filters an older history page already in flight', () async {
      final stale = _StalePageFake();
      app.registerClient('stale', stale);
      stale.seedHistory('sess-1', <SessionEvent>[
        for (int i = 0; i < 600; i++) UserMessageEvent(text: 'message $i'),
      ]);
      app.chat.watchSession('stale', 'sess-1');
      await _waitUntil(
        () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
      );
      final pending = app.chat.loadOlderHistory('stale', 'sess-1');
      await stale.captured.future;
      stale.emitBackgroundEvent(
        'sess-1',
        const HistoryRewoundEvent(beforeSeq: 50),
      );
      await _waitUntil(
        () => app.chat
            .eventsFor('sess-1')
            .whereType<HistoryRewoundEvent>()
            .isNotEmpty,
      );
      stale.release.complete();
      await pending;
      final events = app.chat.eventsFor('sess-1');
      expect(events.whereType<UserMessageEvent>(), hasLength(49));
      expect(
        events.whereType<UserMessageEvent>().every((e) => e.seq! < 50),
        isTrue,
      );
    });

    for (final bool offline in <bool>[false, true]) {
      test('rewind removes cached conversation (offline: $offline)', () async {
        fake.seedHistory('sess-1', const <SessionEvent>[
          UserMessageEvent(text: 'keep'),
          AgentMessageChunkEvent(text: 'kept answer'),
          UserMessageEvent(text: 'undo'),
          AgentMessageChunkEvent(text: 'reverted answer'),
        ]);
        app.chat.watchSession('fake', 'sess-1');
        await _waitUntil(
          () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
        );
        final boundary = app.chat
            .eventsFor('sess-1')
            .whereType<UserMessageEvent>()
            .last
            .seq!;
        if (offline) {
          fake.seedHistory('sess-1', <SessionEvent>[
            HistoryRewoundEvent(beforeSeq: boundary),
          ]);
          fake.triggerResync();
        } else {
          fake.emitBackgroundEvent(
            'sess-1',
            HistoryRewoundEvent(beforeSeq: boundary),
          );
        }
        await _waitUntil(
          () => app.chat
              .eventsFor('sess-1')
              .whereType<HistoryRewoundEvent>()
              .isNotEmpty,
        );
        expect(
          app.chat
              .eventsFor('sess-1')
              .whereType<UserMessageEvent>()
              .map((e) => e.text),
          ['keep'],
        );
        expect(
          app.chat
              .eventsFor('sess-1')
              .whereType<AgentMessageChunkEvent>()
              .single
              .text,
          'kept answer',
        );

        expect(
          app.chat
              .eventsFor('sess-1')
              .whereType<UserMessageEvent>()
              .map((e) => e.text),
          ['keep'],
        );
        fake.emitBackgroundEvent(
          'sess-1',
          const UserMessageEvent(text: 'new branch'),
        );
        await _waitUntil(
          () =>
              app.chat
                  .eventsFor('sess-1')
                  .whereType<UserMessageEvent>()
                  .length ==
              2,
        );
      });
    }

    test('does not merge adjacent chunks with different message ids', () async {
      fake.seedHistory('sess-1', const <SessionEvent>[
        AgentMessageChunkEvent(text: 'First', messageId: 'message-1'),
        AgentMessageChunkEvent(text: 'Second', messageId: 'message-2'),
      ]);

      app.chat.watchSession('fake', 'sess-1');
      await _waitUntil(
        () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
      );

      final List<AgentMessageChunkEvent> chunks = app.chat
          .eventsFor('sess-1')
          .whereType<AgentMessageChunkEvent>()
          .toList();
      expect(chunks, hasLength(2));
      expect(chunks.map((AgentMessageChunkEvent event) => event.text), <String>[
        'First',
        'Second',
      ]);
    });

    test(
      'watch buffers events, merges chunks, derives status and usage',
      () async {
        final String sessionId = (await fake.listSessions()).first.id;
        app.chat.watchSession('fake', sessionId);

        await app.chat.send('fake', sessionId, 'hello');
        await _waitUntil(
          () => app.chat
              .eventsFor(sessionId)
              .any((SessionEvent e) => e is TurnCompleteEvent),
        );

        final List<SessionEvent> events = app.chat.eventsFor(sessionId);
        // The three chunk deltas merged into a single concatenated event.
        final List<AgentMessageChunkEvent> chunks = events
            .whereType<AgentMessageChunkEvent>()
            .toList();
        expect(chunks, hasLength(1));
        expect(chunks.single.messageId, startsWith('fake-message-'));
        expect(
          chunks.single.text,
          'Working on it…\n\n```dart\nvoid main() {}\n```\n\nDone.',
        );

        // Tool call appears once per status transition, plan and usage once.
        expect(events.whereType<ToolCallEvent>(), hasLength(2));
        expect(events.whereType<PlanEvent>().single.entries, hasLength(2));
        expect(app.chat.usageOf(sessionId)?.totalTokens, 1500);
        expect(events.last, isA<TurnCompleteEvent>());

        // Status: idle once the turn completed.
        expect(app.chat.statusOf(sessionId), SessionStatus.idle);
      },
    );

    test('a send stays outgoing until its echo marks it delivered', () async {
      final _HeldSendFake held = _HeldSendFake();
      app.registerClient('held', held);
      app.chat.watchSession('held', 'sess-1');
      await _waitUntil(
        () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
      );
      int notifications = 0;
      app.chat.addListener(() => notifications++);

      final Future<void> sent = app.chat.send('held', 'sess-1', 'bake this');
      expect(
        app.chat.outgoingFor('sess-1').map((OutgoingMessage m) => m.text),
        <String>['bake this'],
      );
      await _flushMicrotasks();
      expect(notifications, greaterThan(0));
      expect(app.chat.deliveredSeqsFor('sess-1'), isEmpty);

      held.release();
      await sent;
      await _waitUntil(() => app.chat.outgoingFor('sess-1').isEmpty);
      final UserMessageEvent echo = app.chat
          .eventsFor('sess-1')
          .whereType<UserMessageEvent>()
          .single;
      expect(echo.text, 'bake this');
      expect(app.chat.deliveredSeqsFor('sess-1'), <int>{echo.seq!});
    });

    test('a rejected send drops its outgoing message and rethrows', () async {
      final _HeldSendFake held = _HeldSendFake();
      app.registerClient('held', held);
      app.chat.watchSession('held', 'sess-1');
      await _waitUntil(
        () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
      );

      final Future<void> sent = app.chat.send('held', 'sess-1', 'too soon');
      expect(app.chat.outgoingFor('sess-1'), hasLength(1));
      held.reject(const DaemonError(kErrConflict, 'a turn is already running'));

      await expectLater(sent, throwsA(isA<DaemonError>()));
      expect(app.chat.outgoingFor('sess-1'), isEmpty);
      expect(app.chat.deliveredSeqsFor('sess-1'), isEmpty);
    });

    test('a native command is delivered by its persisted /name text', () async {
      final Session session = await fake.createSession(
        projectId: (await fake.listProjects()).first.id,
        providerId: 'codex',
      );
      app.chat.watchSession('fake', session.id);
      await _waitUntil(
        () => app.chat.historyStatusFor(session.id) == HistoryStatus.ready,
      );

      final Future<void> ran = app.chat.runCommand(
        'fake',
        session.id,
        'review',
        arguments: 'auth changes',
      );
      expect(
        app.chat.outgoingFor(session.id).single.text,
        '/review auth changes',
      );
      await ran;
      await _waitUntil(() => app.chat.outgoingFor(session.id).isEmpty);
      expect(app.chat.deliveredSeqsFor(session.id), hasLength(1));
    });

    test('an unmatched acknowledged send clears when the turn ends', () async {
      final _RewordingFake rewording = _RewordingFake();
      app.registerClient('reword', rewording);
      app.chat.watchSession('reword', 'sess-1');
      await _waitUntil(
        () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
      );

      await app.chat.send('reword', 'sess-1', 'hello');
      await _waitUntil(
        () => app.chat
            .eventsFor('sess-1')
            .any((SessionEvent e) => e is TurnCompleteEvent),
      );

      expect(app.chat.outgoingFor('sess-1'), isEmpty);
      expect(app.chat.deliveredSeqsFor('sess-1'), isEmpty);
    });

    test('sends to an unwatched session are not tracked', () async {
      final String sessionId = (await fake.listSessions()).first.id;
      final Future<void> sent = app.chat.send('fake', sessionId, 'hello');
      expect(app.chat.outgoingFor(sessionId), isEmpty);
      await sent;
    });

    test(
      'session seed does not overwrite a newer live running update',
      () async {
        final _GatedSessionListFake gated = _GatedSessionListFake();
        app.registerClient('gated', gated);
        gated.gateNextList();

        app.chat.watchSession('gated', 'sess-1');
        await gated.listCaptured;

        await app.chat.send('gated', 'sess-1', 'keep running');
        await _waitUntil(
          () => app.chat.statusOf('sess-1') == SessionStatus.running,
        );

        gated.releaseList();
        await _flushMicrotasks();

        expect(app.chat.statusOf('sess-1'), SessionStatus.running);
      },
    );

    test('replayed history does not mark a running session idle', () async {
      final _RunningSnapshotFake snap = _RunningSnapshotFake();
      app.registerClient('snap', snap);
      // Give sess-1 a finished turn, so its history ends in turnComplete.
      await snap.sendMessage('sess-1', 'earlier turn');
      await _waitUntil(
        () async =>
            (await snap.history('sess-1')).events
                .any((SessionEvent e) => e is TurnCompleteEvent),
      );

      // Open it while the daemon reports a new turn running; the session
      // snapshot lands before the history page that replays the old turn.
      snap
        ..reportRunning = true
        ..blockHistory = true;
      app.chat.watchSession('snap', 'sess-1');
      await _waitUntil(
        () => app.chat.statusOf('sess-1') == SessionStatus.running,
      );
      snap.releaseHistory();
      await _waitUntil(
        () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
      );
      await _flushMicrotasks();

      expect(
        app.chat.eventsFor('sess-1').whereType<TurnCompleteEvent>(),
        isNotEmpty,
      );
      expect(app.chat.statusOf('sess-1'), SessionStatus.running);
    });

    test(
      'live event view reuses storage and permission paging stays resolved',
      () async {
        const PermissionRequest old = PermissionRequest(
          requestId: 'old',
          toolCallId: null,
          title: 'Old request',
          options: <PermissionOption>[],
        );
        const PermissionRequest pending = PermissionRequest(
          requestId: 'pending',
          toolCallId: null,
          title: 'Pending request',
          options: <PermissionOption>[],
        );
        fake.seedHistory('sess-1', <SessionEvent>[
          const PermissionRequestEvent(request: old),
          for (int i = 0; i < 501; i++) UserMessageEvent(text: 'message $i'),
          const PermissionResolvedEvent(requestId: 'old', optionId: 'allow'),
          const PermissionRequestEvent(request: pending),
        ]);
        app.chat.watchSession('fake', 'sess-1');
        await _waitUntil(
          () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
        );
        final List<SessionEvent> view = app.chat.eventViewFor('sess-1');
        final List<SessionEvent> snapshot = app.chat.eventsFor('sess-1');
        expect(identical(view, app.chat.eventViewFor('sess-1')), isTrue);
        expect(() => view.clear(), throwsUnsupportedError);
        expect(app.chat.pendingPermissionFor('sess-1')?.requestId, 'pending');
        await app.chat.loadOlderHistory('fake', 'sess-1');
        expect(view.length, 504);
        expect(snapshot.length, 500);
        expect(app.chat.pendingPermissionFor('sess-1')?.requestId, 'pending');
      },
    );

    test(
      'auto-approved permission outside a turn leaves the session idle',
      () async {
        final String sessionId = (await fake.listSessions()).first.id;
        app.chat.watchSession('fake', sessionId);
        await _flushMicrotasks();
        expect(app.chat.statusOf(sessionId), SessionStatus.idle);

        fake.emitBackgroundEvent(
          sessionId,
          const PermissionRequestEvent(
            request: PermissionRequest(
              requestId: 'background',
              toolCallId: 'tool-1',
              title: 'Run command',
              options: <PermissionOption>[
                PermissionOption(
                  optionId: 'allow',
                  name: 'Allow',
                  kind: PermissionKind.allowOnce,
                ),
              ],
            ),
          ),
        );
        fake.emitBackgroundEvent(
          sessionId,
          const PermissionResolvedEvent(
            requestId: 'background',
            optionId: 'allow',
          ),
        );
        await _waitUntil(
          () => app.chat
              .eventsFor(sessionId)
              .any((SessionEvent e) => e is PermissionResolvedEvent),
        );

        expect(app.chat.statusOf(sessionId), SessionStatus.idle);
      },
    );

    test('permission flow via the store parks then resolves', () async {
      final String sessionId = (await fake.listSessions()).first.id;
      app.chat.watchSession('fake', sessionId);

      await app.chat.send('fake', sessionId, 'please grant permission');
      await _waitUntil(
        () => app.chat
            .eventsFor(sessionId)
            .any((SessionEvent e) => e is PermissionRequestEvent),
      );

      expect(app.chat.statusOf(sessionId), SessionStatus.waitingPermission);
      expect(app.chat.pendingPermissionFor(sessionId), isNotNull);
      expect(
        app.chat
            .eventsFor(sessionId)
            .any((SessionEvent e) => e is TurnCompleteEvent),
        isFalse,
      );

      final PermissionRequestEvent request =
          app.chat
                  .eventsFor(sessionId)
                  .singleWhere((SessionEvent e) => e is PermissionRequestEvent)
              as PermissionRequestEvent;
      await app.chat.respondPermission(
        'fake',
        sessionId,
        request.request.requestId,
        request.request.options.first.optionId,
      );

      await _waitUntil(
        () => app.chat
            .eventsFor(sessionId)
            .any((SessionEvent e) => e is TurnCompleteEvent),
      );
      expect(app.chat.statusOf(sessionId), SessionStatus.idle);
      expect(app.chat.pendingPermissionFor(sessionId), isNull);
      expect(
        app.chat
            .eventsFor(sessionId)
            .whereType<PermissionResolvedEvent>()
            .single
            .requestId,
        request.request.requestId,
      );
    });

    test('history backfill notifies once for the whole batch', () async {
      // Run a full turn first so history() has events to replay.
      final String sessionId = (await fake.listSessions()).first.id;
      await fake.sendMessage(sessionId, 'hello');
      await _waitUntil(
        () async =>
            (await fake.history(sessionId)).events
                .any((SessionEvent e) => e is TurnCompleteEvent),
      );

      int notifications = 0;
      app.chat.addListener(() => notifications++);

      app.chat.watchSession('fake', sessionId);
      await _flushMicrotasks();

      // 12 history events (userMessage + turn) arrive in one batch;
      // notifications are coalesced; the two chunk runs merge → 9.
      expect(app.chat.eventsFor(sessionId).length, 9);
      expect(notifications, 1);

      // A second watch for the same session is a no-op.
      app.chat.watchSession('fake', sessionId);
      await _flushMicrotasks();
      expect(notifications, 1);
    });

    test(
      'unwatch stops buffering and releases per-daemon subscriptions',
      () async {
        final String sessionId = (await fake.listSessions()).first.id;
        app.chat.watchSession('fake', sessionId);
        await app.chat.send('fake', sessionId, 'hello');
        await _waitUntil(
          () => app.chat
              .eventsFor(sessionId)
              .any((SessionEvent e) => e is TurnCompleteEvent),
        );

        app.chat.unwatch(sessionId);
        expect(app.chat.eventsFor(sessionId), isEmpty);
        expect(app.chat.statusOf(sessionId), SessionStatus.idle);

        // Watching again reloads history (duplicates dropped by seq).
        app.chat.watchSession('fake', sessionId);
        await _flushMicrotasks();
        final List<SessionEvent> events = app.chat.eventsFor(sessionId);
        expect(
          events.whereType<AgentMessageChunkEvent>().single.text,
          'Working on it…\n\n```dart\nvoid main() {}\n```\n\nDone.',
        );
        expect(events.whereType<TurnCompleteEvent>(), hasLength(1));
      },
    );

    test('watch loads one page and older history is explicit', () async {
      fake.seedHistory('sess-1', <SessionEvent>[
        for (var i = 1; i <= 1001; i++) UserMessageEvent(text: 'm$i'),
      ]);

      app.chat.watchSession('fake', 'sess-1');
      await _waitUntil(
        () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
      );

      expect(app.chat.eventsFor('sess-1'), hasLength(500));
      expect(app.chat.hasOlderHistory('sess-1'), isTrue);
      expect(
        (app.chat.eventsFor('sess-1').first as UserMessageEvent).text,
        'm502',
      );

      await app.chat.loadOlderHistory('fake', 'sess-1');
      expect(app.chat.eventsFor('sess-1'), hasLength(1000));
      expect(app.chat.hasOlderHistory('sess-1'), isTrue);

      await app.chat.loadOlderHistory('fake', 'sess-1');
      final List<SessionEvent> events = app.chat.eventsFor('sess-1');
      expect(events, hasLength(1001));
      expect(app.chat.hasOlderHistory('sess-1'), isFalse);
      expect(
        events.map((SessionEvent e) => e.seq).toList(),
        List<int?>.generate(1001, (int i) => i + 1),
      );
    });

    test('history page size is configurable for compact clients', () async {
      final AppData compact = AppData(chatHistoryPageSize: 25)
        ..registerClient('fake', fake);
      addTearDown(compact.dispose);
      fake.seedHistory('sess-1', <SessionEvent>[
        for (var i = 1; i <= 61; i++) UserMessageEvent(text: 'm$i'),
      ]);

      compact.chat.watchSession('fake', 'sess-1');
      await _waitUntil(
        () => compact.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
      );

      expect(compact.chat.eventsFor('sess-1'), hasLength(25));
      expect(compact.chat.hasOlderHistory('sess-1'), isTrue);
      expect(
        (compact.chat.eventsFor('sess-1').first as UserMessageEvent).text,
        'm37',
      );
    });

    test(
      'retained history renders immediately then reconciles on rewatch',
      () async {
        final _GatedResyncFake gated = _GatedResyncFake();
        final AppData compact = AppData(
          chatHistoryPageSize: 20,
          chatRetainedSessionLimit: 2,
        )..registerClient('gated', gated);
        addTearDown(compact.dispose);
        addTearDown(gated.dispose);
        gated.seedHistory('sess-1', <SessionEvent>[
          const UserMessageEvent(text: 'cached'),
        ]);

        compact.chat.watchSession('gated', 'sess-1');
        await _waitUntil(
          () => compact.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
        );
        compact.chat.unwatch('sess-1');
        gated.seedHistory('sess-1', <SessionEvent>[
          const UserMessageEvent(text: 'missed while closed'),
        ]);
        gated.blockHistory = true;

        compact.chat.watchSession('gated', 'sess-1');
        await _waitUntil(() => compact.chat.isCatchingUp('sess-1'));
        expect(
          compact.chat
              .eventsFor('sess-1')
              .whereType<UserMessageEvent>()
              .single
              .text,
          'cached',
        );
        expect(gated.historyCalls, 2);

        gated.releaseHistory();
        await _waitUntil(() => !compact.chat.isCatchingUp('sess-1'));
        expect(
          compact.chat
              .eventsFor('sess-1')
              .whereType<UserMessageEvent>()
              .map((UserMessageEvent event) => event.text),
          <String>['cached', 'missed while closed'],
        );
      },
    );

    test('retained history evicts the least recently closed session', () async {
      final AppData compact = AppData(chatRetainedSessionLimit: 2)
        ..registerClient('fake', fake);
      addTearDown(compact.dispose);
      final Session second = await fake.createSession(
        projectId: 'proj-demo',
        providerId: 'fake',
        title: 'Second',
      );
      final Session third = await fake.createSession(
        projectId: 'proj-demo',
        providerId: 'fake',
        title: 'Third',
      );
      for (final (String id, String text) in <(String, String)>[
        ('sess-1', 'first'),
        (second.id, 'second'),
        (third.id, 'third'),
      ]) {
        fake.seedHistory(id, <SessionEvent>[UserMessageEvent(text: text)]);
        compact.chat.watchSession('fake', id);
        await _waitUntil(
          () => compact.chat.historyStatusFor(id) == HistoryStatus.ready,
        );
        compact.chat.unwatch(id);
      }

      expect(compact.chat.eventsFor('sess-1'), isEmpty);
      expect(compact.chat.eventsFor(second.id), isNotEmpty);
      expect(compact.chat.eventsFor(third.id), isNotEmpty);
    });

    test(
      'older history load exposes progress and suppresses duplicates',
      () async {
        final _GatedPageFake gated = _GatedPageFake();
        app.registerClient('gated', gated);
        gated.seedHistory('sess-1', <SessionEvent>[
          for (var i = 1; i <= 550; i++) UserMessageEvent(text: 'm$i'),
        ]);

        app.chat.watchSession('gated', 'sess-1');
        await _waitUntil(
          () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
        );
        expect(app.chat.eventsFor('sess-1'), hasLength(500));

        final Future<void> first = app.chat.loadOlderHistory('gated', 'sess-1');
        await _waitUntil(() => app.chat.isLoadingOlderHistory('sess-1'));
        final Future<void> duplicate = app.chat.loadOlderHistory(
          'gated',
          'sess-1',
        );
        await duplicate;
        expect(app.chat.eventsFor('sess-1'), hasLength(500));

        gated.releaseNextPage();
        await first;
        expect(app.chat.eventsFor('sess-1'), hasLength(550));
        expect(app.chat.hasOlderHistory('sess-1'), isFalse);
      },
    );

    test(
      'failed older history can be retried without clearing recent events',
      () async {
        final _GatedPageFake gated = _GatedPageFake()..failOlderPages = true;
        app.registerClient('gated', gated);
        gated.seedHistory('sess-1', <SessionEvent>[
          for (var i = 1; i <= 550; i++) UserMessageEvent(text: 'm$i'),
        ]);

        app.chat.watchSession('gated', 'sess-1');
        await _waitUntil(
          () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
        );
        await app.chat.loadOlderHistory('gated', 'sess-1');
        expect(app.chat.eventsFor('sess-1'), hasLength(500));
        expect(app.chat.olderHistoryErrorFor('sess-1'), isA<StateError>());

        gated.failOlderPages = false;
        gated.releaseNextPage();
        await app.chat.loadOlderHistory('gated', 'sess-1');
        expect(app.chat.eventsFor('sess-1'), hasLength(550));
        expect(app.chat.olderHistoryErrorFor('sess-1'), isNull);
      },
    );

    test('revisionFor increments on every buffer mutation', () async {
      final String sessionId = (await fake.listSessions()).first.id;
      expect(app.chat.revisionFor(sessionId), 0); // never watched

      app.chat.watchSession('fake', sessionId);
      await _flushMicrotasks();
      expect(app.chat.revisionFor(sessionId), 0); // empty history: no-op watch

      await app.chat.send('fake', sessionId, 'hello');
      await _waitUntil(
        () => app.chat
            .eventsFor(sessionId)
            .any((SessionEvent e) => e is TurnCompleteEvent),
      );
      // 12 events (userMessage, 2 thought deltas, 3 chunk deltas, 2 tool
      // calls, plan, activity, usage, turnComplete); the merged chunk deltas
      // still count as mutations.
      expect(app.chat.revisionFor(sessionId), 12);

      // Reading the buffer never bumps the revision.
      final int settled = app.chat.revisionFor(sessionId);
      app.chat.eventsFor(sessionId);
      expect(app.chat.revisionFor(sessionId), settled);

      // Unwatching forgets the counters for that session.
      app.chat.unwatch(sessionId);
      expect(app.chat.revisionFor(sessionId), 0);
    });

    test(
      'attachmentData fetches payloads and memoizes per attachment',
      () async {
        final String sessionId = (await fake.listSessions()).first.id;
        await fake.sendMessage(
          sessionId,
          '',
          attachments: <OutgoingAttachment>[
            const OutgoingAttachment(
              name: 'shot.png',
              mimeType: 'image/png',
              data: 'aGVsbG8=',
            ),
          ],
        );

        final Future<AttachmentData> first = app.chat.attachmentData(
          'fake',
          sessionId,
          'att-1',
        );
        final AttachmentData data = await first;
        expect(data.id, 'att-1');
        expect(data.name, 'shot.png');
        expect(data.mimeType, 'image/png');
        expect(data.data, 'aGVsbG8=');

        // Attachments are immutable, so repeat reads share one future.
        expect(
          app.chat.attachmentData('fake', sessionId, 'att-1'),
          same(first),
        );

        // Unknown attachments surface the daemon's not-found code.
        await expectLater(
          app.chat.attachmentData('fake', sessionId, 'att-99'),
          throwsA(
            isA<DaemonError>().having(
              (DaemonError e) => e.code,
              'code',
              kErrNotFound,
            ),
          ),
        );
      },
    );

    test(
      'same session id on two daemons stays separate, last watch wins',
      () async {
        final FakeDaemonClient fake2 = FakeDaemonClient(
          eventDelay: const Duration(milliseconds: 1),
        );
        app.registerClient('fake2', fake2);
        final String sessionId = (await fake.listSessions()).first.id;

        app.chat.watchSession('fake', sessionId);
        await app.chat.send('fake', sessionId, 'hello');
        await _waitUntil(
          () => app.chat
              .eventsFor(sessionId)
              .any((SessionEvent e) => e is TurnCompleteEvent),
        );
        expect(app.chat.eventsFor(sessionId), isNotEmpty);
        final int fakeRevisions = app.chat.revisionFor(sessionId);

        // Now watch the same id on fake2: the public getters shift to fake2's
        // fresh buffer — its own history is empty, unlike fake's full turn.
        app.chat.watchSession('fake2', sessionId);
        await _flushMicrotasks();
        expect(app.chat.eventsFor(sessionId), isEmpty);
        expect(app.chat.revisionFor(sessionId), 0);

        // A turn on fake2 fills only fake2's buffer; seqs start at 1 again.
        await app.chat.send('fake2', sessionId, 'hi there');
        await _waitUntil(
          () => app.chat
              .eventsFor(sessionId)
              .any((SessionEvent e) => e is TurnCompleteEvent),
        );
        final List<SessionEvent> fake2Events = app.chat.eventsFor(sessionId);
        expect(fake2Events.first, isA<UserMessageEvent>());
        expect(fake2Events.first.seq, 1);
        // 12 raw events; the 2 thought deltas and 3 chunk deltas each merge
        // into one buffered event whose seq is the last delta's, so the buffer
        // holds 9 events with seqs [1, 3, 6, 7, 8, 9, 10, 11, 12].
        expect(fake2Events.map((SessionEvent e) => e.seq).toList(), <int>[
          1,
          3,
          6,
          7,
          8,
          9,
          10,
          11,
          12,
        ]);
        expect(app.chat.revisionFor(sessionId), 12);

        // Unwatching releases the preferred (fake2) buffer; resolution shifts
        // back to fake's still-watched buffer with its turn intact.
        app.chat.unwatch(sessionId);
        await _flushMicrotasks();
        expect(app.chat.eventsFor(sessionId).first, isA<UserMessageEvent>());
        expect(app.chat.revisionFor(sessionId), fakeRevisions);
      },
    );

    test(
      'resync and retained re-watch fetch incremental afterSeq deltas',
      () async {
        final List<({int? beforeSeq, int? afterSeq})> calls =
            <({int? beforeSeq, int? afterSeq})>[];
        final _RecordingHistoryFake rec = _RecordingHistoryFake(calls);
        final ChatStore retainedChat = ChatStore(
          clientFor: (_) => rec,
          historyPageSize: 3,
          retainedSessionLimit: 4,
        );
        addTearDown(retainedChat.dispose);

        rec.seedHistory('sess-1', <SessionEvent>[
          const UserMessageEvent(text: 'one'),
          const AgentMessageChunkEvent(text: 'reply 1', messageId: 'm1'),
          const TurnCompleteEvent(stopReason: 'end_turn'),
        ]);

        retainedChat.watchSession('rec', 'sess-1');
        await _waitUntil(
          () => retainedChat.historyStatusFor('sess-1') == HistoryStatus.ready,
        );
        expect(calls, hasLength(1));
        expect(calls.single.afterSeq, isNull);
        expect(retainedChat.eventsFor('sess-1'), hasLength(3));

        // Reconnect with no missed events sends afterSeq == 3 and receives an
        // empty delta.
        rec.triggerResync();
        await _flushMicrotasks();
        expect(calls, hasLength(2));
        expect(calls.last.afterSeq, 3);
        expect(retainedChat.eventsFor('sess-1'), hasLength(3));

        // Switch away (buffer stays retained) while 5 new events arrive (> 1
        // page of size 3), then re-watch: resync pages backwards within
        // (afterSeq: 3, beforeSeq: ...) and appends every new event once.
        retainedChat.unwatch('sess-1');
        rec.seedHistory('sess-1', <SessionEvent>[
          const UserMessageEvent(text: 'two'),
          const AgentMessageChunkEvent(text: 'a', messageId: 'm2'),
          const TurnCompleteEvent(stopReason: 'end_turn'),
          const UserMessageEvent(text: 'three'),
          const TurnCompleteEvent(stopReason: 'end_turn'),
        ]);
        retainedChat.watchSession('rec', 'sess-1');
        await _waitUntil(
          () =>
              !retainedChat.isCatchingUp('sess-1') &&
              retainedChat.eventsFor('sess-1').length == 8,
        );
        expect(calls.sublist(2), <({int? beforeSeq, int? afterSeq})>[
          (beforeSeq: null, afterSeq: 3),
          (beforeSeq: 6, afterSeq: 3),
        ]);
        expect(
          retainedChat.eventsFor('sess-1').map((SessionEvent e) => e.seq),
          <int>[1, 2, 3, 4, 5, 6, 7, 8],
        );
      },
    );
  });

  group('connection recovery', () {
    test('failed history load reports failed; retryHistory recovers', () async {
      final _InstrumentedFake instrumented = _InstrumentedFake();
      app.registerClient('inst', instrumented);
      instrumented.seedHistory('sess-1', <SessionEvent>[
        UserMessageEvent(text: 'earlier'),
      ]);

      // Daemon unreachable at watch time: the session must not read as
      // empty; it reports a failed load instead.
      instrumented.failHistory = true;
      app.chat.watchSession('inst', 'sess-1');
      await _waitUntil(
        () => app.chat.historyStatusFor('sess-1') == HistoryStatus.failed,
      );
      expect(app.chat.eventsFor('sess-1'), isEmpty);
      expect(app.chat.historyErrorFor('sess-1'), isNotNull);

      // Back up: the manual retry loads the persisted events.
      instrumented.failHistory = false;
      app.chat.retryHistory('inst', 'sess-1');
      await _waitUntil(
        () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
      );
      expect(app.chat.eventsFor('sess-1'), hasLength(1));
      expect(app.chat.historyErrorFor('sess-1'), isNull);
    });

    test(
      'a live sequence gap backfills missed events before applying the tail',
      () async {
        final FakeDaemonClient waking = FakeDaemonClient(
          eventDelay: const Duration(milliseconds: 1),
        );
        app.registerClient('waking', waking);
        waking.seedHistory('sess-1', <SessionEvent>[
          UserMessageEvent(text: 'before sleep 1'),
          AgentMessageChunkEvent(text: 'before sleep 2'),
        ]);
        app.chat.watchSession('waking', 'sess-1');
        await _waitUntil(
          () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
        );
        expect(
          app.chat.eventsFor('sess-1').map((SessionEvent e) => e.seq),
          <int>[1, 2],
        );

        waking.seedHistory('sess-1', <SessionEvent>[
          UserMessageEvent(text: 'missed 3'),
          AgentMessageChunkEvent(text: 'missed 4'),
        ]);
        await waking.sendMessage('sess-1', 'live after wake');

        await _waitUntil(
          () => app.chat
              .eventsFor('sess-1')
              .any(
                (SessionEvent event) =>
                    event is UserMessageEvent && event.text == 'missed 3',
              ),
        );
        final List<int> seqs = <int>[
          for (final SessionEvent event in app.chat.eventsFor('sess-1'))
            event.seq!,
        ];
        expect(seqs, orderedEquals(seqs.toSet().toList()..sort()));
        expect(seqs, containsAllInOrder(<int>[1, 2, 3, 4, 5]));
      },
    );

    test('a resync refetches sessions, projects and watched history', () async {
      final _InstrumentedFake instrumented = _InstrumentedFake();
      app.registerClient('inst', instrumented);

      await app.projects.refresh('inst');
      await app.sessions.refresh('inst');
      app.chat.watchSession('inst', 'sess-1');
      await _waitUntil(
        () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
      );

      final int sessionsBefore = instrumented.listSessionsCalls;
      final int projectsBefore = instrumented.listProjectsCalls;
      final int historyBefore = instrumented.historyCalls;

      // Simulates the client reconnecting after the daemon restarted: each
      // store must refetch what it could have missed while offline.
      instrumented.triggerResync();

      await _waitUntil(
        () =>
            instrumented.listSessionsCalls > sessionsBefore &&
            instrumented.listProjectsCalls > projectsBefore &&
            instrumented.historyCalls > historyBefore,
      );
    });

    test(
      'isCatchingUp is true while the resync history refetch is in flight',
      () async {
        final _GatedResyncFake gated = _GatedResyncFake();
        app.registerClient('gated', gated);
        gated.seedHistory('sess-1', <SessionEvent>[
          UserMessageEvent(text: 'before the drop'),
        ]);
        app.chat.watchSession('gated', 'sess-1');
        await _waitUntil(
          () => app.chat.historyStatusFor('sess-1') == HistoryStatus.ready,
        );
        expect(app.chat.isCatchingUp('sess-1'), isFalse);

        // Hold the resync refetch open: while it runs the session must
        // report that it is catching up on missed events.
        gated.blockHistory = true;
        gated.triggerResync();
        await _flushMicrotasks();
        expect(app.chat.isCatchingUp('sess-1'), isTrue);
        // The existing content stays visible meanwhile; the load state is
        // still ready (this is a backfill, not a first load).
        expect(app.chat.eventsFor('sess-1'), isNotEmpty);
        expect(app.chat.historyStatusFor('sess-1'), HistoryStatus.ready);

        gated.blockHistory = false;
        gated.releaseHistory();
        await _waitUntil(() => !app.chat.isCatchingUp('sess-1'));
        expect(app.chat.historyStatusFor('sess-1'), HistoryStatus.ready);
      },
    );
  });

  group('git', () {
    test('refresh populates status/branches with a busy flag', () async {
      final String projectId = (await fake.listProjects()).single.id;
      expect(app.git.statusFor(projectId), isNull);
      expect(app.git.branchesFor(projectId), isNull);
      expect(app.git.isBusy(projectId), isFalse);

      final Future<void> refreshing = app.git.refresh('fake', projectId);
      expect(app.git.isBusy(projectId), isTrue);
      await refreshing;

      expect(app.git.isBusy(projectId), isFalse);
      expect(app.git.errorFor(projectId), isNull);
      final GitStatus? status = app.git.statusFor(projectId);
      expect(status, isNotNull);
      expect(status!.branch, 'main');
      expect(status.files.single.path, 'lib/main.dart');
      expect(status.files.single.worktreeStatus, 'M');
      expect(
        app.git.branchesFor(projectId)!.map((Branch b) => b.name),
        <String>['main', 'feature/x'],
      );
    });

    test(
      'commit records a git error and rethrows when the message is empty',
      () async {
        final String projectId = (await fake.listProjects()).single.id;
        await app.git.refresh('fake', projectId);

        final Future<String> bad = app.git.commit('fake', projectId, '');
        expect(app.git.isBusy(projectId), isTrue);
        await expectLater(
          bad,
          throwsA(
            isA<DaemonError>().having(
              (DaemonError e) => e.code,
              'code',
              kErrGit,
            ),
          ),
        );
        expect(app.git.isBusy(projectId), isFalse);
        expect(app.git.errorFor(projectId), isA<DaemonError>());

        // A subsequent success clears the error.
        final String hash = await app.git.commit(
          'fake',
          projectId,
          'fix stuff',
        );
        expect(hash, 'deadbeef');
        expect(app.git.errorFor(projectId), isNull);
      },
    );

    test(
      'diff returns canned diffs and checkout switches the status branch',
      () async {
        final String projectId = (await fake.listProjects()).single.id;
        await app.git.refresh('fake', projectId);

        final List<GitDiff> diffs = await app.git.diff('fake', projectId);
        expect(diffs.single.path, 'lib/main.dart');
        expect(diffs.single.patch, startsWith('--- a/lib/main.dart'));

        await app.git.checkout('fake', projectId, 'feature/x');
        await app.git.refresh('fake', projectId);
        expect(app.git.statusFor(projectId)!.branch, 'feature/x');
        expect(
          app.git
              .branchesFor(projectId)!
              .singleWhere((Branch b) => b.isCurrent)
              .name,
          'feature/x',
        );
      },
    );

    test(
      'session scope keys status/branches/errors per worktree session',
      () async {
        final String projectId = (await fake.listProjects()).single.id;
        final Session session = await app.sessions.create(
          'fake',
          projectId: projectId,
          providerId: 'omp',
          title: 'Worktree session',
          baseBranch: 'main',
        );
        expect(session.cwd, contains('.speeddial-worktrees'));

        // The session scope is a cache entry of its own: refreshing it shows
        // the worktree branch and leaves the project entry untouched.
        expect(app.git.statusFor(projectId, sessionId: session.id), isNull);
        await app.git.refresh('fake', projectId, sessionId: session.id);
        final GitStatus sessionStatus = app.git.statusFor(
          projectId,
          sessionId: session.id,
        )!;
        expect(sessionStatus.branch, 'speeddial/${session.id}');
        expect(sessionStatus.files, isEmpty);
        expect(
          app.git.branchesFor(projectId, sessionId: session.id)!.single.name,
          'speeddial/${session.id}',
        );
        expect(
          app.git.statusFor(projectId),
          isNull,
          reason: 'project scope stays empty until refreshed itself',
        );

        await app.git.refresh('fake', projectId);
        expect(app.git.statusFor(projectId)!.branch, 'main');
        expect(
          app.git.statusFor(projectId)!.files,
          isNotEmpty,
          reason: 'the project checkout still has its own change',
        );

        // Errors are scoped too: a failing commit under the session does not
        // mark the project entry.
        await expectLater(
          app.git.commit('fake', projectId, '', sessionId: session.id),
          throwsA(isA<DaemonError>()),
        );
        expect(
          app.git.errorFor(projectId, sessionId: session.id),
          isA<DaemonError>(),
        );
        expect(app.git.errorFor(projectId), isNull);

        // A session of another project is rejected (refresh records it).
        final Project other = await fake.addProject('/other');
        final Session otherSession = await app.sessions.create(
          'fake',
          projectId: other.id,
          providerId: 'omp',
        );
        await app.git.refresh('fake', projectId, sessionId: otherSession.id);
        expect(
          app.git.errorFor(projectId, sessionId: otherSession.id),
          isA<DaemonError>(),
        );
        expect(
          app.git.statusFor(projectId, sessionId: otherSession.id),
          isNull,
        );
      },
    );

    test(
      'refreshSessionSummaries populates badges and replaces stale entries',
      () async {
        final String projectId = (await fake.listProjects()).single.id;
        expect(app.git.sessionSummaryFor('sess-1'), isNull);

        await app.git.refreshSessionSummaries('fake', projectId);
        final SessionGitSummary first = app.git.sessionSummaryFor('sess-1')!;
        expect(first.dirty, isTrue);
        expect(first.aheadOfBase, 2);
        expect(first.mergedIntoBase, isFalse);
        expect(app.git.sessionSummaryFor('sess-2')!.dirty, isTrue);
        expect(app.git.sessionSummaryFor('sess-2')!.aheadOfBase, isNull);
        expect(app.git.sessionSummaryErrorFor('fake', projectId), isNull);

        // The daemon drops archived sessions from the batch; the store must
        // drop their cached summaries rather than keep stale badges.
        await fake.archiveSession('sess-2', true);
        // The archive notification itself triggers a refresh (idle session);
        // wait for the replacement to settle, then assert.
        await _waitUntil(() => app.git.sessionSummaryFor('sess-2') == null);
        expect(app.git.sessionSummaryFor('sess-1'), isNotNull);

        // Scripted change lands on the next refresh.
        fake.sessionGitSummaries['sess-1'] = const SessionGitSummary(
          sessionId: 'sess-1',
          dirty: false,
          aheadOfBase: 0,
          behindBase: 0,
          mergedIntoBase: true,
        );
        await app.git.refreshSessionSummaries('fake', projectId);
        final SessionGitSummary merged = app.git.sessionSummaryFor('sess-1')!;
        expect(merged.dirty, isFalse);
        expect(merged.mergedIntoBase, isTrue);
      },
    );

    test('git summary badges stay scoped to their daemon', () async {
      final FakeDaemonClient other = FakeDaemonClient();
      app.registerClient('other', other);
      await other.listProjects();
      other.sessionGitSummaries['sess-1'] = const SessionGitSummary(
        sessionId: 'sess-1',
        dirty: false,
        aheadOfBase: 0,
        behindBase: 3,
        mergedIntoBase: false,
      );
      final String projectId = (await fake.listProjects()).single.id;
      await app.git.refreshSessionSummaries('fake', projectId);
      await app.git.refreshSessionSummaries('other', projectId);

      expect(
        app.git.sessionSummaryFor('sess-1', daemonId: 'fake')!.aheadOfBase,
        2,
      );
      expect(
        app.git.sessionSummaryFor('sess-1', daemonId: 'other')!.behindBase,
        3,
      );
      await other.archiveSession('sess-1', true);
      await app.git.refreshSessionSummaries('other', projectId);
      expect(app.git.sessionSummaryFor('sess-1', daemonId: 'other'), isNull);
      expect(app.git.sessionSummaryFor('sess-1', daemonId: 'fake'), isNotNull);
    });

    test('a resync retries summaries whose first fetch failed', () async {
      final _FlakySummariesFake flaky = _FlakySummariesFake();
      app.registerClient('flaky', flaky);
      final String projectId = (await flaky.listProjects()).single.id;

      await app.git.refreshSessionSummaries('flaky', projectId);
      expect(app.git.sessionSummaryErrorFor('flaky', projectId), isNotNull);
      expect(app.git.sessionSummaryFor('sess-1', daemonId: 'flaky'), isNull);

      flaky.failing = false;
      flaky.triggerResync();
      await _waitUntil(
        () => app.git.sessionSummaryFor('sess-1', daemonId: 'flaky') != null,
      );
      expect(app.git.sessionSummaryErrorFor('flaky', projectId), isNull);
    });

    test('refreshSessionSummaries records failures without throwing', () async {
      await app.git.refreshSessionSummaries('fake', 'nope');
      expect(
        app.git.sessionSummaryErrorFor('fake', 'nope'),
        isA<DaemonError>(),
      );
    });

    test(
      'an idle session update refetches summaries for a known project',
      () async {
        final String projectId = (await fake.listProjects()).single.id;
        await app.git.refreshSessionSummaries('fake', projectId);
        expect(app.git.sessionSummaryFor('sess-1')!.mergedIntoBase, isFalse);

        // The turn ended daemon-side (agents commit mid-turn): the next idle
        // session update must pull the fresh summaries on its own.
        fake.sessionGitSummaries['sess-1'] = const SessionGitSummary(
          sessionId: 'sess-1',
          dirty: false,
          aheadOfBase: 0,
          behindBase: 0,
          mergedIntoBase: true,
        );
        await fake.renameSession('sess-1', 'Renamed (idle update)');
        await _waitUntil(
          () => app.git.sessionSummaryFor('sess-1')?.mergedIntoBase == true,
        );
      },
    );

    test(
      'a git.changed notification refetches summaries for a known project',
      () async {
        final String projectId = (await fake.listProjects()).single.id;
        await app.git.refreshSessionSummaries('fake', projectId);
        expect(app.git.sessionSummaryFor('sess-1')!.behindBase, 0);

        // The daemon's watcher noticed the base move on the remote: the
        // notification alone must pull the fresh summaries, with no turn
        // having ended and no manual refresh.
        fake.sessionGitSummaries['sess-1'] = const SessionGitSummary(
          sessionId: 'sess-1',
          dirty: false,
          aheadOfBase: 1,
          behindBase: 3,
          mergedIntoBase: false,
        );
        fake.gitChangedController.add(projectId);
        await _waitUntil(
          () => app.git.sessionSummaryFor('sess-1')?.behindBase == 3,
        );
      },
    );
  });
}
