@TestOn('vm')
library;

import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:speeddial_daemon/src/engine/session_engine.dart';
import 'package:speeddial_daemon/src/git/git_service.dart';
import 'package:speeddial_daemon/src/mcp/built_in_mcp_server.dart';
import 'package:speeddial_daemon/src/providers/provider_registry.dart';
import 'package:speeddial_daemon/src/store/daemon_store.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

/// Resolves the fake ACP agent fixture whether the runner's cwd is the
/// package dir (`dart test` in packages/daemon) or the repo root
/// (`dart test packages/daemon`).
String resolveFixture() => <String>[
  p.join(Directory.current.path, 'test', 'fixtures', 'fake_acp_agent.dart'),
  p.join(
    Directory.current.path,
    'packages',
    'daemon',
    'test',
    'fixtures',
    'fake_acp_agent.dart',
  ),
].firstWhere((path) => File(path).existsSync());

String resolveAnteFixture() => <String>[
  p.join(Directory.current.path, 'test', 'fixtures', 'fake_ante_agent.dart'),
  p.join(
    Directory.current.path,
    'packages',
    'daemon',
    'test',
    'fixtures',
    'fake_ante_agent.dart',
  ),
].firstWhere((String path) => File(path).existsSync());

String resolveCodexFixture() => <String>[
  p.join(
    Directory.current.path,
    'test',
    'fixtures',
    'fake_codex_app_server.dart',
  ),
  p.join(
    Directory.current.path,
    'packages',
    'daemon',
    'test',
    'fixtures',
    'fake_codex_app_server.dart',
  ),
].firstWhere((String path) => File(path).existsSync());

/// A registry whose only provider is the fake ACP fixture, spawned through
/// the current Dart VM.
ProviderRegistry fakeProviders() => ProviderRegistry(
  configOverrides: <String, Object?>{
    'providers': <String, Object?>{
      'fake': <String, Object?>{
        'name': 'Fake Agent',
        'command': <String>[Platform.resolvedExecutable, resolveFixture()],
      },
    },
  },
);

ProviderRegistry fakeAnteProviders() {
  final String fixture = resolveAnteFixture();
  return ProviderRegistry(
    configOverrides: <String, Object?>{
      'providers': <String, Object?>{
        'fakeAnte': <String, Object?>{
          'name': 'Fake Ante',
          'command': <String>[Platform.resolvedExecutable, fixture, 'serve'],
          'protocol': 'ante',
          'catalogCommand': <String>[
            Platform.resolvedExecutable,
            fixture,
            'catalog',
          ],
        },
      },
    },
  );
}

ProviderRegistry fakeCodexProviders() => ProviderRegistry(
  configOverrides: <String, Object?>{
    'providers': <String, Object?>{
      'fakeCodex': <String, Object?>{
        'name': 'Fake Codex',
        'command': <String>[Platform.resolvedExecutable, resolveCodexFixture()],
        'protocol': 'codex',
      },
    },
  },
);

void configureTestMcp(SessionEngine engine, {String? httpUrl}) {
  engine.configureBuiltInMcp(
    daemonUrl: 'ws://127.0.0.1:7331/ws',
    httpUrl: httpUrl,
    secretForSession: (Session session) => 'test-secret-${session.id}',
    command: '/bin/speeddial',
    args: const <String>['_internal-mcp'],
  );
}

class _GatedWorktreeGit extends GitService {
  final Completer<String> base = Completer<String>();
  final Completer<void> started = Completer<void>();
  int worktrees = 0;

  @override
  Future<String> worktreeBaseRef(
    String repoPath,
    String branch, {
    void Function(String step)? onProgress,
  }) {
    onProgress?.call('Fetching origin/$branch');
    started.complete();
    return base.future;
  }

  @override
  Future<void> addWorktree(
    String repoPath, {
    required String path,
    required String branch,
    required String baseRef,
  }) async {
    worktrees++;
    await Directory(path).create(recursive: true);
    await File(p.join(path, '.git')).writeAsString('test worktree');
    await File(p.join(path, 'example.txt')).writeAsString('hello');
  }
}

void main() {
  late Directory tempDir;
  late DaemonStore store;
  late SessionEngine engine;
  late Project project;
  late StreamSubscription<({String sessionId, int seq, SessionEvent event})>
  eventsSub;
  late StreamSubscription<Session> changesSub;
  late StreamSubscription<String> removalsSub;
  final events = <({String sessionId, int seq, SessionEvent event})>[];
  final changes = <Session>[];
  final removals = <String>[];

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('session_engine_test');
    // The fixture's fs/read_text_file target defaults to `<cwd>/example.txt`.
    File(p.join(tempDir.path, 'example.txt'))
        .writeAsStringSync('hello from file\n');
    store = DaemonStore(p.join(tempDir.path, 'speeddial.db'));
    project = Project(
      id: 'p1',
      name: 'Demo Project',
      path: tempDir.path,
      addedAt: DateTime.now().toUtc(),
      lastActiveAt: DateTime.now().toUtc(),
    );
    store.insertProject(project);
    engine = SessionEngine(store: store, providers: fakeProviders());
    await engine.restore();
    events.clear();
    changes.clear();
    removals.clear();
    eventsSub = engine.events.listen(events.add);
    changesSub = engine.sessionChanges.listen(changes.add);
    removalsSub = engine.sessionRemovals.listen(removals.add);
  });

  tearDown(() async {
    await eventsSub.cancel();
    await changesSub.cancel();
    await removalsSub.cancel();
    await engine.dispose();
    store.dispose();
    try {
      await tempDir.delete(recursive: true);
    } on Object {
      // Cleanup failure is not a test failure.
    }
  });

  /// Completes when [target] emits a PermissionRequestEvent.
  Future<PermissionRequestEvent> waitForPermissionRequestOn(
    SessionEngine target,
  ) async {
    final seen = Completer<PermissionRequestEvent>();
    final sub = target.events.listen((tuple) {
      final event = tuple.event;
      if (event is PermissionRequestEvent && !seen.isCompleted) {
        seen.complete(event);
      }
    });
    final request = await seen.future;
    await sub.cancel();
    return request;
  }

  /// Completes when the engine emits a PermissionRequestEvent.
  Future<PermissionRequestEvent> waitForPermissionRequest() =>
      waitForPermissionRequestOn(engine);

  /// Polls until [condition] holds, failing the test after [timeout].
  Future<void> waitFor(
    bool Function() condition, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final DateTime deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('condition did not become true within $timeout');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  group('turn completion notifications', () {
    final List<({Session session, String text})> notifications = [];
    Future<void> Function(Session, String)? delivery;

    setUp(() async {
      await eventsSub.cancel();
      await changesSub.cancel();
      await removalsSub.cancel();
      await engine.dispose();
      notifications.clear();
      delivery = null;
      engine = SessionEngine(
        store: store,
        providers: fakeProviders(),
        onTurnComplete: (Session session, String text) async {
          notifications.add((session: session, text: text));
          await delivery?.call(session, text);
        },
      );
      eventsSub = engine.events.listen(events.add);
      changesSub = engine.sessionChanges.listen(changes.add);
      removalsSub = engine.sessionRemovals.listen(removals.add);
    });

    test(
      'sends the current title and only the completed final reply once',
      () async {
        final Session session = await engine.createSession(
          projectId: project.id,
          providerId: 'fake',
          title: 'Original',
        );
        await engine.rename(session.id, 'Renamed 🔥');
        await engine.sendMessage(session.id, 'notification-reply');
        await waitFor(() => notifications.isNotEmpty);
        expect(notifications, hasLength(1));
        expect(notifications.single.session.id, session.id);
        expect(notifications.single.session.title, 'Renamed 🔥');
        expect(notifications.single.session.status, SessionStatus.idle);
        expect(notifications.single.session.completionRevision, 1);
        expect(notifications.single.text, '**Done** — fixed it 🔥.');
        expect(store.getSession(session.id)!.status, SessionStatus.idle);
      },
    );

    test(
      'does not reuse the previous reply for silent, cancelled or failed turns',
      () async {
        final Session session = await engine.createSession(
          projectId: project.id,
          providerId: 'fake',
        );
        await engine.sendMessage(session.id, 'notification-reply');
        await waitFor(() => !engine.hasActiveSessions);
        expect(notifications, hasLength(1));
        await engine.sendMessage(session.id, 'weird');
        await waitFor(() => !engine.hasActiveSessions);
        expect(notifications, hasLength(1));
        await engine.sendMessage(session.id, 'cancel');
        await engine.cancel(session.id);
        await waitFor(() => !engine.hasActiveSessions);
        expect(notifications, hasLength(1));
        await engine.sendMessage(session.id, 'rpc-error');
        await waitFor(() => !engine.hasActiveSessions);
        expect(store.getSession(session.id)!.status, SessionStatus.error);
        expect(notifications, hasLength(1));
      },
    );

    test(
      'slow delivery allows another turn and is drained during shutdown',
      () async {
        final Completer<void> gate = Completer<void>();
        delivery = (_, _) => gate.future;
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        final Session session = await engine.createSession(
          projectId: project.id,
          providerId: 'fake',
        );
        await engine.sendMessage(session.id, 'notification-reply');
        await waitFor(() => !engine.hasActiveSessions);
        await engine.sendMessage(session.id, 'notification-reply');
        await waitFor(() => !engine.hasActiveSessions);
        expect(notifications, hasLength(2));
        bool disposed = false;
        final Future<void> shutdown = engine.dispose().then((_) {
          disposed = true;
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(disposed, isFalse);
        gate.complete();
        await shutdown;
        expect(disposed, isTrue);
      },
    );

    test('delivery failure does not fail the turn or the next turn', () async {
      delivery = (_, _) async {
        throw const SocketException('ntfy offline');
      };
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'notification-reply');
      await waitFor(() => !engine.hasActiveSessions);
      expect(store.getSession(session.id)!.status, SessionStatus.idle);
      expect(
        events.where((event) => event.event is SessionErrorEvent),
        isEmpty,
      );
      delivery = null;
      await engine.sendMessage(session.id, 'notification-reply');
      await waitFor(() => !engine.hasActiveSessions);
      expect(notifications, hasLength(2));
      expect(store.getSession(session.id)!.completionRevision, 2);
    });
  });

  group('background preparation', () {
    test('worktree fetch does not block creation or send', () async {
      await engine.dispose();
      final git = _GatedWorktreeGit();
      engine = SessionEngine(
        store: store,
        providers: fakeProviders(),
        git: git,
      );
      final session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
        baseBranch: 'main',
        yolo: true,
        prepareInBackground: true,
      );
      addTearDown(() async {
        if (!git.base.isCompleted) git.base.complete('main');
        if (Directory(session.cwd).existsSync()) {
          await Directory(session.cwd).delete(recursive: true);
        }
      });
      expect(Directory(session.cwd).existsSync(), isFalse);
      await git.started.future;
      await engine.sendMessage(session.id, 'run after fetch');
      expect(git.worktrees, 0);
      expect(
        store.getSession(session.id)!.preparationStep,
        'Fetching origin/main',
      );
      expect(store.hasUserMessage(session.id), isTrue);
      git.base.complete('main');
      await waitFor(
        () => store.getSession(session.id)!.completionRevision == 1,
      );
      expect(git.worktrees, 1);
      expect(store.getSession(session.id)!.preparationStep, isNull);
      expect(store.getSession(session.id)!.preparing, isFalse);
    });

    test(
      'delete drains an in-flight fetch without creating the worktree',
      () async {
        await engine.dispose();
        final git = _GatedWorktreeGit();
        engine = SessionEngine(
          store: store,
          providers: fakeProviders(),
          git: git,
        );
        final session = await engine.createSession(
          projectId: project.id,
          providerId: 'fake',
          baseBranch: 'main',
          prepareInBackground: true,
        );
        await git.started.future;
        final deleting = engine.delete(session.id);
        git.base.complete('main');
        await deleting;
        expect(git.worktrees, 0);
        expect(store.getSession(session.id), isNull);
      },
    );

    test('opens immediately, persists a queued message and attachments, sends once', () async {
      final gate = Completer<void>();
      engine.configureMcpAuth(prepare: () => gate.future);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
        yolo: true,
        prepareInBackground: true,
      );
      expect(session.preparing, isTrue);
      expect(engine.hasActiveSessions, isTrue);
      await engine.sendMessage(
        session.id,
        'queued hello',
        attachments: [
          OutgoingAttachment(
            name: 'note.txt',
            mimeType: 'text/plain',
            data: base64Encode(utf8.encode('note')),
          ),
        ],
      );
      expect(store.getSession(session.id)!.status, SessionStatus.running);
      expect(store.getSession(session.id)!.title, 'queued hello');
      final messages = events
          .map((e) => e.event)
          .whereType<UserMessageEvent>()
          .toList();
      expect(messages, hasLength(1));
      expect(
        store
            .getAttachment(session.id, messages.single.attachments.single.id)!
            .data,
        base64Encode(utf8.encode('note')),
      );
      await expectLater(
        engine.sendMessage(session.id, 'duplicate'),
        throwsA(isA<DaemonError>()),
      );
      await waitFor(
        () =>
            store.getSession(session.id)!.preparationStep ==
            'Preparing integration credentials',
      );
      await engine.rename(session.id, 'Keep this title');
      expect(
        store.getSession(session.id)!.preparationStep,
        'Preparing integration credentials',
      );
      gate.complete();
      await waitFor(() => events.any((e) => e.event is TurnCompleteEvent));
      expect(store.getSession(session.id)!.preparing, isFalse);
      expect(store.getSession(session.id)!.title, 'Keep this title');
      expect(events.where((e) => e.event is UserMessageEvent), hasLength(1));
      expect(events.where((e) => e.event is TurnCompleteEvent), hasLength(1));
    });

    test(
      'cancel removes the queued turn without cancelling preparation',
      () async {
        final gate = Completer<void>();
        engine.configureMcpAuth(prepare: () => gate.future);
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        final session = await engine.createSession(
          projectId: project.id,
          providerId: 'fake',
          prepareInBackground: true,
        );
        await engine.sendMessage(session.id, 'do not send');
        await engine.cancel(session.id);
        expect(store.getSession(session.id)!.status, SessionStatus.idle);
        gate.complete();
        await waitFor(() => !store.getSession(session.id)!.preparing);
        expect(events.where((e) => e.event is AgentMessageChunkEvent), isEmpty);
        expect(
          events
              .map((e) => e.event)
              .whereType<TurnCompleteEvent>()
              .single
              .stopReason,
          'cancelled',
        );
      },
    );

    test(
      'startup failure is visible and retry does not replay the failed queue',
      () async {
        engine.configureMcpAuth(
          prepare: () async {
            throw StateError('startup unavailable');
          },
        );
        final session = await engine.createSession(
          projectId: project.id,
          providerId: 'fake',
          yolo: true,
          prepareInBackground: true,
        );
        await engine.sendMessage(session.id, 'old message');
        await waitFor(
          () => store.getSession(session.id)!.status == SessionStatus.error,
        );
        expect(
          events
              .map((e) => e.event)
              .whereType<SessionErrorEvent>()
              .single
              .message,
          contains('startup unavailable'),
        );
        expect(store.getSession(session.id)!.preparing, isTrue);
        engine.configureMcpAuth(prepare: () async {});
        await engine.sendMessage(session.id, 'retry message');
        await waitFor(() => events.any((e) => e.event is TurnCompleteEvent));
        expect(events.where((e) => e.event is UserMessageEvent), hasLength(2));
        expect(events.where((e) => e.event is TurnCompleteEvent), hasLength(1));
        expect(store.getSession(session.id)!.preparing, isFalse);
      },
    );

    test('Try again explicitly resends the failed preparation queue', () async {
      engine.configureMcpAuth(
        prepare: () async {
          throw StateError('startup unavailable');
        },
      );
      final session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
        prepareInBackground: true,
      );
      await engine.sendMessage(session.id, 'weird');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.error,
      );
      final error = store
          .listEvents(session.id)
          .events
          .whereType<SessionErrorEvent>()
          .single;
      expect(error.retryMessageSeq, isNotNull);
      await engine.dispose();
      engine = SessionEngine(store: store, providers: fakeProviders());
      await engine.restore();
      expect(
        store
            .listEvents(session.id)
            .events
            .whereType<SessionErrorEvent>()
            .last
            .retryMessageSeq,
        error.retryMessageSeq,
      );
      engine.configureMcpAuth(prepare: () async {});
      await engine.retryMessage(session.id, error.retryMessageSeq!);
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      expect(
        store
            .listEvents(session.id)
            .events
            .whereType<UserMessageEvent>()
            .map((e) => e.text),
        ['weird', 'weird'],
      );
    });

    test('a failed Ante start can pick another model and retry', () async {
      await eventsSub.cancel();
      await engine.dispose();
      engine = SessionEngine(store: store, providers: fakeAnteProviders());
      eventsSub = engine.events.listen(events.add);
      final session = await engine.createSession(
        projectId: project.id,
        providerId: 'fakeAnte',
        model: 'gone/fake-model',
        yolo: true,
        prepareInBackground: true,
      );
      await engine.sendMessage(session.id, 'first');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.error,
      );
      await waitFor(() => store.getSession(session.id)!.models.isNotEmpty);
      final failed = store.getSession(session.id)!;
      expect(failed.preparing, isTrue);
      expect(failed.models, contains('fake-provider/fake-model'));
      expect(
        events
            .map((e) => e.event)
            .whereType<SessionErrorEvent>()
            .single
            .message,
        contains('"gone" is not in its catalog'),
      );
      await expectLater(
        engine.setModel(session.id, 'nope/nope'),
        throwsA(isA<DaemonError>()),
      );

      await engine.setModel(session.id, 'fake-provider/fake-model');
      await engine.sendMessage(session.id, 'retry');
      await waitFor(() => !store.getSession(session.id)!.preparing);
      expect(store.getSession(session.id)!.model, 'fake-provider/fake-model');
    });

    test('delete before startup cannot recreate a session', () async {
      final session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
        prepareInBackground: true,
      );
      await engine.delete(session.id);
      expect(store.getSession(session.id), isNull);
      expect(engine.hasActiveSessions, isFalse);
      expect(changes.where((s) => s.id == session.id), isEmpty);
    });

    test(
      'restart marks preparation interrupted and preserves the queued message',
      () async {
        final session = await engine.createSession(
          projectId: project.id,
          providerId: 'fake',
          prepareInBackground: true,
        );
        await engine.sendMessage(session.id, 'saved before shutdown');
        await engine.dispose();
        await engine.restore();
        expect(store.getSession(session.id)!.status, SessionStatus.error);
        expect(store.getSession(session.id)!.preparing, isTrue);
        expect(store.hasUserMessage(session.id), isTrue);
      },
    );
  });

  test(
    'restart waits for session startup and permission-blocked turns',
    () async {
      expect(engine.hasActiveSessions, isFalse);
      final creating = engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      expect(engine.hasActiveSessions, isTrue);
      expect(engine.prepareForRestart(), isFalse);
      final session = await creating;
      expect(engine.hasActiveSessions, isFalse);
      final permission = waitForPermissionRequest();
      await engine.sendMessage(session.id, 'hello');
      await permission;
      expect(engine.hasActiveSessions, isTrue);
      expect(engine.prepareForRestart(), isFalse);
      await engine.cancel(session.id);
      await waitFor(() => !engine.hasActiveSessions);
      expect(engine.prepareForRestart(), isTrue);
      await expectLater(
        engine.sendMessage(session.id, 'too late'),
        throwsA(isA<DaemonError>()),
      );
      await expectLater(
        engine.createSession(projectId: project.id, providerId: 'fake'),
        throwsA(isA<DaemonError>()),
      );
    },
  );

  test(
    'terminal login advertisement does not block creation or resume',
    () async {
      File(p.join(tempDir.path, 'agent.terminal_auth'))
          .writeAsStringSync('true');
      final session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
        yolo: true,
      );
      expect(session.status, SessionStatus.idle);
      await engine.dispose();
      engine = SessionEngine(store: store, providers: fakeProviders());
      await engine.restore();
      await engine.sendMessage(session.id, 'busy-once');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      expect(
        File(p.join(tempDir.path, 'agent.authenticate_called')).existsSync(),
        isFalse,
      );
      final history = store.listEvents(session.id).events;
      expect(history.whereType<TurnCompleteEvent>(), hasLength(1));
      expect(history.whereType<SessionErrorEvent>(), isEmpty);
    },
  );

  test('busy ACP rejection recovers within one visible turn', () async {
    final session = await engine.createSession(
      projectId: project.id,
      providerId: 'fake',
    );
    await engine.sendMessage(session.id, 'busy-once');
    expect(store.getSession(session.id)!.status, SessionStatus.running);
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.idle,
    );
    final history = store.listEvents(session.id).events;
    expect(history.whereType<UserMessageEvent>(), hasLength(1));
    expect(history.whereType<TurnCompleteEvent>(), hasLength(1));
    expect(history.whereType<SessionErrorEvent>(), isEmpty);
  });

  test(
    'an agent-busy send waits as a visible activity instead of erroring',
    () async {
      final session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'busy-once');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      final history = store.listEvents(session.id).events;
      expect(history.whereType<SessionErrorEvent>(), isEmpty);
      expect(
        history.whereType<TurnCompleteEvent>().single.stopReason,
        'end_turn',
      );
      final activities = history
          .whereType<AgentActivityEvent>()
          .map((event) => event.activity)
          .where((activity) => activity.id == 'agent-busy-wait')
          .toList();
      expect(
        activities.map((activity) => activity.status),
        <AgentActivityStatus>[
          AgentActivityStatus.running,
          AgentActivityStatus.completed,
        ],
      );
    },
  );

  test('updates arriving after a turn ends are persisted', () async {
    final session = await engine.createSession(
      projectId: project.id,
      providerId: 'fake',
    );
    await engine.sendMessage(session.id, 'wake-late');
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.idle,
    );
    await waitFor(
      () => store
          .listEvents(session.id)
          .events
          .whereType<AgentMessageChunkEvent>()
          .any((event) => event.text == 'Subagent result arrived.'),
    );
    final history = store.listEvents(session.id).events;
    final chunkIndex = history.indexWhere(
      (event) =>
          event is AgentMessageChunkEvent &&
          event.text == 'Subagent result arrived.',
    );
    final turnEndIndex = history.indexWhere(
      (event) => event is TurnCompleteEvent,
    );
    expect(turnEndIndex, isNonNegative);
    expect(chunkIndex, greaterThan(turnEndIndex));
    expect(store.getSession(session.id)!.status, SessionStatus.idle);
    expect(history.whereType<SessionErrorEvent>(), isEmpty);
  });

  for (final String providerId in <String>['claude', 'fake']) {
    test(
      '$providerId system prompt guidance survives provider resume',
      () async {
        final ProviderRegistry providers = ProviderRegistry(
          configOverrides: <String, Object?>{
            'providers': <String, Object?>{
              for (final String id in <String>['claude', 'fake'])
                id: <String, Object?>{
                  'name': 'Fake $id',
                  'command': <String>[
                    Platform.resolvedExecutable,
                    resolveFixture(),
                  ],
                },
            },
          },
        );
        await engine.dispose();
        engine = SessionEngine(store: store, providers: providers);
        await engine.restore();
        File(p.join(tempDir.path, 'agent.capture_session'))
            .writeAsStringSync('');

        final Session session = await engine.createSession(
          projectId: project.id,
          providerId: providerId,
        );
        final Map<String, Object?> created = jsonDecode(
          File(p.join(tempDir.path, 'agent.session_new.json'))
              .readAsStringSync(),
        ) as Map<String, Object?>;
        if (providerId == 'claude') {
          final Map<String, Object?> metadata =
              created['_meta']! as Map<String, Object?>;
          final Map<String, Object?> prompt =
              metadata['systemPrompt']! as Map<String, Object?>;
          expect(prompt['type'], 'preset');
          expect(prompt['preset'], 'claude_code');
          final String instructions = prompt['append']! as String;
          expect(instructions, contains('TaskOutput with block: true'));
          expect(instructions, contains('finish the dependent work'));
          expect(instructions, contains('persistent service'));
          expect(instructions, contains('stop or pause'));
        } else {
          expect(created, isNot(contains('_meta')));
        }
        expect(store.listEvents(session.id).events, isEmpty);

        // Only a session with a sent turn has anything to resume.
        await engine.sendMessage(session.id, 'weird');
        await waitFor(
          () => store.getSession(session.id)!.status == SessionStatus.idle,
        );
        await engine.dispose();
        engine = SessionEngine(store: store, providers: providers);
        await engine.restore();
        await engine.sendMessage(session.id, 'weird');
        await waitFor(
          () => store.getSession(session.id)!.status == SessionStatus.idle,
        );
        final Map<String, Object?> loaded = jsonDecode(
          File(p.join(tempDir.path, 'agent.session_load.json'))
              .readAsStringSync(),
        ) as Map<String, Object?>;
        expect(loaded['sessionId'], store.providerSessionIdOf(session.id));
        expect(loaded['_meta'], created['_meta']);
        final List<SessionEvent> history = store.listEvents(session.id).events;
        expect(history.whereType<UserMessageEvent>(), hasLength(2));
        expect(history.whereType<TurnCompleteEvent>(), hasLength(2));
        expect(history.whereType<SessionErrorEvent>(), isEmpty);
      },
    );
  }

  test(
    'authentication rejection retries saved text and attachments after reload',
    () async {
      final session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      final failure = File(p.join(tempDir.path, 'agent.reject_auth'))
        ..writeAsStringSync('');
      final upload = engine.uploads.begin(kMaxAttachmentBytes + 1);
      for (int offset = 0; offset < kMaxAttachmentBytes + 1;) {
        final length = (kMaxAttachmentBytes + 1 - offset).clamp(
          0,
          kMaxUploadChunkBytes,
        );
        await engine.uploads.append(
          upload,
          offset,
          List<int>.filled(length, 7),
        );
        offset += length;
      }
      await engine.sendMessage(
        session.id,
        'weird',
        attachments: <OutgoingAttachment>[
          OutgoingAttachment(
            name: 'notes.txt',
            mimeType: 'text/plain',
            data: base64Encode(utf8.encode('Original attachment')),
          ),
          OutgoingAttachment(
            name: 'archive.bin',
            mimeType: 'application/octet-stream',
            uploadId: upload,
          ),
        ],
      );
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.error,
      );
      final history = store.listEvents(session.id).events;
      final original = history.whereType<UserMessageEvent>().single;
      final error = history.whereType<SessionErrorEvent>().single;
      expect(history.whereType<AgentMessageChunkEvent>(), isNotEmpty);
      expect(error.retryMessageSeq, original.seq);
      final storedFile = store.attachmentFile(
        session.id,
        original.attachments.last.id,
      )!;
      expect(File(storedFile).lengthSync(), kMaxAttachmentBytes + 1);
      final prompt = File(p.join(tempDir.path, 'agent.last_prompt.json'))
          .readAsStringSync();
      await engine.dispose();
      engine = SessionEngine(store: store, providers: fakeProviders());
      await engine.restore();
      failure.deleteSync();
      await engine.retryMessage(session.id, original.seq!);
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      final retried = store
          .listEvents(session.id)
          .events
          .whereType<UserMessageEvent>()
          .last;
      expect(retried.text, original.text);
      expect(
        retried.attachments.map((a) => a.id),
        original.attachments.map((a) => a.id),
      );
      expect(
        File(p.join(tempDir.path, 'agent.last_prompt.json')).readAsStringSync(),
        prompt,
      );
      await expectLater(
        engine.retryMessage(session.id, original.seq!),
        throwsA(isA<DaemonError>()),
      );
    },
  );

  test(
    'authentication failure after agent work retains Continue semantics',
    () async {
      final session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      File(p.join(tempDir.path, 'agent.reject_auth'))
          .writeAsStringSync('worked');
      await engine.sendMessage(session.id, 'weird');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.error,
      );
      expect(
        store
            .listEvents(session.id)
            .events
            .whereType<SessionErrorEvent>()
            .single
            .retryMessageSeq,
        isNull,
      );
    },
  );

  test('ACP request errors do not claim the process exited', () async {
    final session = await engine.createSession(
      projectId: project.id,
      providerId: 'fake',
    );
    await engine.sendMessage(session.id, 'rpc-error');
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.error,
    );
    expect(
      store
          .listEvents(session.id)
          .events
          .whereType<SessionErrorEvent>()
          .single
          .message,
      'Agent request failed: Unrelated conflict',
    );
    expect(
      store
          .listEvents(session.id)
          .events
          .whereType<SessionErrorEvent>()
          .single
          .retryMessageSeq,
      store
          .listEvents(session.id)
          .events
          .whereType<UserMessageEvent>()
          .single
          .seq,
    );
    await engine.sendMessage(session.id, 'busy-once');
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.idle,
    );
  });

  test('rejects sandbox modes for providers without that capability', () async {
    await expectLater(
      engine.createSession(
        projectId: project.id,
        providerId: 'fake',
        sandboxMode: SessionSandboxMode.unrestricted,
      ),
      throwsA(
        isA<DaemonError>()
            .having((DaemonError error) => error.code, 'code', -32602)
            .having(
              (DaemonError error) => error.message,
              'message',
              contains('does not support sandboxMode'),
            ),
      ),
    );
  });

  test(
    'daemon-managed environment is passed to new harness processes',
    () async {
      final String reportPath = p.join(tempDir.path, 'agent.environment');
      store.updateDaemonEnvironment(
        set: <String, String>{
          'FAKE_ACP_ENV_REPORT': reportPath,
          'SPEEDIAL_TEST_ENV': 'managed-value',
        },
      );

      await engine.createSession(projectId: project.id, providerId: 'fake');

      expect(File(reportPath).readAsStringSync(), 'managed-value');
    },
  );

  test('environment changes reach a live session on its next turn', () async {
    final String reportPath = p.join(tempDir.path, 'agent.environment');
    store.updateDaemonEnvironment(
      set: <String, String>{'FAKE_ACP_ENV_REPORT': reportPath},
    );
    final Session session = await engine.createSession(
      projectId: project.id,
      providerId: 'fake',
    );
    expect(File(reportPath).readAsStringSync(), '<missing>');

    store.updateDaemonEnvironment(
      set: <String, String>{'SPEEDIAL_TEST_ENV': 'added-later'},
    );
    await engine.reloadEnvironment();
    final Completer<void> completed = Completer<void>();
    final StreamSubscription<({String sessionId, int seq, SessionEvent event})>
    completionSub = engine.events.listen((update) {
      if (update.sessionId == session.id &&
          update.event is TurnCompleteEvent &&
          !completed.isCompleted) {
        completed.complete();
      }
    });
    await engine.sendMessage(session.id, 'weird');
    await completed.future;
    await completionSub.cancel();

    expect(File(reportPath).readAsStringSync(), 'added-later');
  });

  for (final String scenario in <String>['empty', 'fork', 'legacy fork']) {
    test('Codex $scenario starts a replacement after restart', () async {
      await eventsSub.cancel();
      await changesSub.cancel();
      await removalsSub.cancel();
      await engine.dispose();
      final File startReport = File(p.join(tempDir.path, 'codex-start.json'));
      final File resumeReport = File(p.join(tempDir.path, 'codex-resume.json'));
      store.updateDaemonEnvironment(
        set: <String, String>{
          'FAKE_CODEX_START_REPORT': startReport.path,
          'FAKE_CODEX_RESUME_REPORT': resumeReport.path,
        },
      );
      engine = SessionEngine(store: store, providers: fakeCodexProviders());
      configureTestMcp(engine);
      await engine.restore();
      eventsSub = engine.events.listen(events.add);
      changesSub = engine.sessionChanges.listen(changes.add);
      removalsSub = engine.sessionRemovals.listen(removals.add);

      Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fakeCodex',
        yolo: true,
      );
      expect(startReport.existsSync(), isTrue);
      startReport.deleteSync();
      if (scenario != 'empty') {
        // The engine listens from session creation, so the app server's MCP
        // startup activity may already occupy early seqs; the inherited
        // message must follow whatever has already landed.
        await waitFor(() => store.listEvents(session.id).events.isNotEmpty);
        final int inheritedSeq = store.nextSeq(session.id);
        store.appendEvent(
          session.id,
          inheritedSeq,
          const UserMessageEvent(text: 'Inherited'),
        );
        session = await engine.forkSession(
          sourceSessionId: session.id,
          throughSeq: inheritedSeq,
        );
        expect(
          startReport.existsSync(),
          isFalse,
          reason: 'fork must not spawn a provider',
        );
        expect(store.providerSessionIdOf(session.id), isNull);
        if (scenario == 'legacy fork') {
          // Earlier versions started an empty thread before copying history.
          store.setProviderSessionId(session.id, 'vanished-empty-thread');
        }
      }

      await eventsSub.cancel();
      await changesSub.cancel();
      await removalsSub.cancel();
      await engine.dispose();
      engine = SessionEngine(store: store, providers: fakeCodexProviders());
      configureTestMcp(engine);
      await engine.restore();
      eventsSub = engine.events.listen(events.add);
      changesSub = engine.sessionChanges.listen(changes.add);
      removalsSub = engine.sessionRemovals.listen(removals.add);

      await engine.sendMessage(session.id, 'First turn after restart');
      await waitFor(
        () => events.any(
          (tuple) =>
              tuple.sessionId == session.id && tuple.event is TurnCompleteEvent,
        ),
      );
      expect(startReport.existsSync(), isTrue);
      expect(store.forkContextSeqOf(session.id), isNull);
      expect(
        resumeReport.existsSync(),
        isFalse,
        reason:
            'an empty Codex rollout cannot be resumed after app-server exits',
      );
      startReport.deleteSync();
      await eventsSub.cancel();
      await changesSub.cancel();
      await removalsSub.cancel();
      await engine.dispose();
      events.clear();
      engine = SessionEngine(store: store, providers: fakeCodexProviders());
      configureTestMcp(engine);
      await engine.restore();
      eventsSub = engine.events.listen(events.add);
      changesSub = engine.sessionChanges.listen(changes.add);
      removalsSub = engine.sessionRemovals.listen(removals.add);
      await engine.sendMessage(session.id, 'Continue persisted conversation');
      await waitFor(
        () => events.any(
          (tuple) =>
              tuple.sessionId == session.id && tuple.event is TurnCompleteEvent,
        ),
      );
      expect(resumeReport.existsSync(), isTrue);
      expect(
        startReport.existsSync(),
        isFalse,
        reason: 'completed forks must retain their provider conversation',
      );
    });
  }

  test('Codex sessions stream native rich events and attachments', () async {
    await eventsSub.cancel();
    await changesSub.cancel();
    await removalsSub.cancel();
    await engine.dispose();
    engine = SessionEngine(store: store, providers: fakeCodexProviders());
    configureTestMcp(engine);
    await engine.restore();
    eventsSub = engine.events.listen(events.add);
    changesSub = engine.sessionChanges.listen(changes.add);
    removalsSub = engine.sessionRemovals.listen(removals.add);

    final Session session = await engine.createSession(
      projectId: project.id,
      providerId: 'fakeCodex',
      sandboxMode: SessionSandboxMode.workspaceWrite,
    );
    expect(session.model, 'gpt-test');
    expect(session.models, <String>['gpt-test', 'gpt-fast']);
    expect(session.thinkingLevel, 'medium');
    expect(session.thinkingLevels, <String>['low', 'medium', 'high']);
    expect(session.sandboxMode, SessionSandboxMode.unrestricted);
    expect(
      store.getSession(session.id)!.sandboxMode,
      SessionSandboxMode.unrestricted,
      reason: 'Codex must remain unrestricted regardless of legacy input',
    );

    final Future<PermissionRequestEvent> permissionFuture =
        waitForPermissionRequest();
    await engine.sendMessage(session.id, 'Exercise native events');
    final PermissionRequestEvent permission = await permissionFuture.timeout(
      const Duration(seconds: 5),
    );
    expect(permission.request.toolCallId, 'command-1');
    expect(
      permission.request.options.map(
        (PermissionOption option) => option.optionId,
      ),
      contains('acceptWithExecpolicyAmendment'),
    );
    await engine.respondPermission(
      session.id,
      permission.request.requestId,
      'acceptWithExecpolicyAmendment',
    );
    await waitFor(
      () => events.any(
        (tuple) =>
            tuple.sessionId == session.id && tuple.event is TurnCompleteEvent,
      ),
    );

    final List<SessionEvent> turnEvents = events
        .where((tuple) => tuple.sessionId == session.id)
        .map((tuple) => tuple.event)
        .toList(growable: false);
    expect(
      turnEvents
          .whereType<AgentMessageChunkEvent>()
          .map((AgentMessageChunkEvent event) => event.text)
          .join(),
      'Hello Codex',
    );
    expect(
      turnEvents
          .whereType<AgentMessageChunkEvent>()
          .map((AgentMessageChunkEvent event) => event.messageId)
          .toSet(),
      <String?>{'message-1'},
    );
    expect(
      turnEvents
          .whereType<AgentThoughtChunkEvent>()
          .map((AgentThoughtChunkEvent event) => event.text)
          .join(),
      'Thinking',
    );
    expect(
      turnEvents
          .whereType<AgentThoughtChunkEvent>()
          .map((AgentThoughtChunkEvent event) => event.messageId)
          .toSet(),
      <String?>{'reason-1'},
    );
    expect(turnEvents.whereType<PlanEvent>().single.entries, hasLength(2));
    final ToolCall patch = turnEvents
        .whereType<ToolCallEvent>()
        .map((ToolCallEvent event) => event.toolCall)
        .lastWhere((ToolCall call) => call.id == 'patch-1');
    expect(patch.status, ToolCallStatus.completed);
    expect(patch.content.single, isA<ToolCallPatch>());
    expect((patch.content.single as ToolCallPatch).diff, contains('+new'));
    final UsageInfo usage = turnEvents.whereType<UsageEvent>().single.usage;
    expect(usage.inputTokens, 500);
    expect(usage.outputTokens, 100);
    expect(usage.totalTokens, 600);
    expect(usage.contextUsedTokens, 150);
    expect(usage.contextLimitTokens, 200000);
    expect(
      turnEvents.whereType<AgentActivityEvent>().map(
        (AgentActivityEvent event) => event.activity.kind,
      ),
      containsAll(<String>['mcp', 'compaction', 'model']),
    );
    expect(store.getSession(session.id)!.status, SessionStatus.idle);

    final Future<PermissionRequestEvent> audioPermissionFuture =
        waitForPermissionRequest();
    await engine.sendMessage(
      session.id,
      'Listen to this.',
      attachments: const <OutgoingAttachment>[
        OutgoingAttachment(
          name: 'voice.wav',
          mimeType: 'audio/wav',
          data: 'UklGRg==',
        ),
      ],
    );
    final PermissionRequestEvent audioPermission = await audioPermissionFuture
        .timeout(const Duration(seconds: 5));
    await engine.respondPermission(
      session.id,
      audioPermission.request.requestId,
      'accept',
    );
    await waitFor(
      () =>
          turnEvents.whereType<TurnCompleteEvent>().length <
          events
              .where((tuple) => tuple.sessionId == session.id)
              .map((tuple) => tuple.event)
              .whereType<TurnCompleteEvent>()
              .length,
    );
    final UserMessageEvent audioMessage = events
        .where((tuple) => tuple.sessionId == session.id)
        .map((tuple) => tuple.event)
        .whereType<UserMessageEvent>()
        .last;
    expect(audioMessage.attachments.single.mimeType, 'audio/wav');

    final Future<PermissionRequestEvent> videoPermissionFuture =
        waitForPermissionRequest();
    await engine.sendMessage(
      session.id,
      '',
      attachments: const <OutgoingAttachment>[
        OutgoingAttachment(
          name: 'clip.mp4',
          mimeType: 'video/mp4',
          data: 'aQ==',
        ),
      ],
    );
    final PermissionRequestEvent videoPermission = await videoPermissionFuture
        .timeout(const Duration(seconds: 5));
    await engine.respondPermission(
      session.id,
      videoPermission.request.requestId,
      'accept',
    );
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.idle,
    );
    final UserMessageEvent videoMessage = events
        .where((tuple) => tuple.sessionId == session.id)
        .map((tuple) => tuple.event)
        .whereType<UserMessageEvent>()
        .last;
    expect(videoMessage.attachments.single.mimeType, 'video/mp4');
    expect(
      store.getAttachment(session.id, videoMessage.attachments.single.id)?.data,
      'aQ==',
    );

    final int errorsBefore = events
        .where((tuple) => tuple.sessionId == session.id)
        .map((tuple) => tuple.event)
        .whereType<SessionErrorEvent>()
        .length;
    await engine.sendMessage(session.id, 'fail turn');
    await waitFor(
      () =>
          events
              .where((tuple) => tuple.sessionId == session.id)
              .map((tuple) => tuple.event)
              .whereType<SessionErrorEvent>()
              .length >
          errorsBefore,
    );
    final SessionErrorEvent failure = events
        .where((tuple) => tuple.sessionId == session.id)
        .map((tuple) => tuple.event)
        .whereType<SessionErrorEvent>()
        .last;
    expect(
      failure.message,
      'Codex turn failed: Provider failed: bad credentials',
    );
    expect(store.getSession(session.id)!.status, SessionStatus.error);
  });

  test(
    'Codex process death resumes its saved thread on the next send',
    () async {
      await eventsSub.cancel();
      await changesSub.cancel();
      await removalsSub.cancel();
      await engine.dispose();
      final File report = File(p.join(tempDir.path, 'codex-resume.json'));
      store.updateDaemonEnvironment(
        set: <String, String>{'FAKE_CODEX_RESUME_REPORT': report.path},
      );
      engine = SessionEngine(store: store, providers: fakeCodexProviders());
      await engine.restore();
      eventsSub = engine.events.listen(events.add);
      changesSub = engine.sessionChanges.listen(changes.add);
      removalsSub = engine.sessionRemovals.listen(removals.add);

      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fakeCodex',
      );
      final String? providerSessionId = store.providerSessionIdOf(session.id);
      await engine.sendMessage(session.id, 'die');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.error,
      );
      final Future<PermissionRequestEvent> permission =
          waitForPermissionRequest();
      await engine.sendMessage(session.id, 'continue');
      final PermissionRequestEvent request = await permission;
      await engine.respondPermission(
        session.id,
        request.request.requestId,
        'accept',
      );
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      final Map<String, Object?> resumed = Map<String, Object?>.from(
        jsonDecode(await report.readAsString()) as Map,
      );
      expect(resumed['threadId'], providerSessionId);
      expect(store.providerSessionIdOf(session.id), providerSessionId);
      final history = store.listEvents(session.id).events;
      expect(history.whereType<UserMessageEvent>(), hasLength(2));
      expect(history.whereType<SessionErrorEvent>(), hasLength(1));
      expect(history.whereType<TurnCompleteEvent>(), hasLength(1));
    },
  );

  for (final String scenario in <String>[
    'saved',
    'legacy',
    'live legacy',
    'orphan',
    'default',
    'missing',
  ]) {
    test('Ante fork preserves upstream provider: $scenario', () async {
      Future<void> restart() async {
        await eventsSub.cancel();
        await changesSub.cancel();
        await removalsSub.cancel();
        await engine.dispose();
        store.dispose();
        store = DaemonStore(p.join(tempDir.path, 'speeddial.db'));
        engine = SessionEngine(store: store, providers: fakeAnteProviders());
        await engine.restore();
        eventsSub = engine.events.listen(events.add);
        changesSub = engine.sessionChanges.listen(changes.add);
        removalsSub = engine.sessionRemovals.listen(removals.add);
      }

      final File report = File(p.join(tempDir.path, 'ante-config.json'));
      final String stateDir = p.join(tempDir.path, 'ante-state');
      store.updateDaemonEnvironment(
        set: <String, String>{
          'FAKE_ANTE_STATE_DIR': stateDir,
          'FAKE_ANTE_SESSION_CONFIG_REPORT': report.path,
        },
      );
      await restart();
      final Session source = await engine.createSession(
        projectId: project.id,
        providerId: 'fakeAnte',
        model: scenario == 'default' ? null : 'other-provider/fake-model',
      );
      final String expectedProvider = scenario == 'default'
          ? 'fake-provider'
          : 'other-provider';
      expect(store.anteProviderOf(source.id).provider, expectedProvider);
      final String nativeId = store.providerSessionIdOf(source.id)!;
      // An interrupted source remains forkable without restarting its agent.
      await engine.sendMessage(source.id, 'die');
      await waitFor(
        () => store.getSession(source.id)!.status == SessionStatus.error,
      );
      if (scenario == 'legacy' ||
          scenario == 'missing' ||
          scenario == 'live legacy') {
        store.setAnteProvider(source.id, null);
      }
      final int boundary = store
          .listEvents(source.id)
          .events
          .whereType<UserMessageEvent>()
          .single
          .seq!;
      if (scenario != 'live legacy') await restart();
      final Session fork = await engine.forkSession(
        sourceSessionId: source.id,
        throughSeq: boundary,
      );
      // Pending forks can themselves be forked, including after deleting the
      // original SpeedDial row; native session files remain owned by Ante.
      final Session nested = await engine.forkSession(
        sourceSessionId: fork.id,
        throughSeq: boundary,
      );
      await engine.delete(source.id);
      await engine.delete(fork.id);
      await report.delete();
      if (scenario == 'orphan') store.setAnteProvider(nested.id, null);
      await restart();
      expect(report.existsSync(), isFalse, reason: 'fork creation stays lazy');
      if (scenario == 'missing' || scenario == 'orphan') {
        if (scenario == 'missing') {
          await File(p.join(stateDir, '$nativeId.json')).delete();
        }
        await expectLater(
          engine.sendMessage(nested.id, 'continue'),
          throwsA(
            isA<DaemonError>().having(
              (error) => error.code,
              'code',
              scenario == 'missing' ? kErrAgentProcess : kErrConflict,
            ),
          ),
        );
        expect(
          report.existsSync(),
          isFalse,
          reason: 'must not start a new session with a guessed provider',
        );
        expect(
          store.listEvents(nested.id).events.whereType<UserMessageEvent>(),
          hasLength(1),
        );
        return;
      }
      final permission = waitForPermissionRequest();
      await engine.sendMessage(nested.id, 'continue');
      final request = await permission;
      await engine.respondPermission(
        nested.id,
        request.request.requestId,
        'Accept',
      );
      await waitFor(
        () => store.getSession(nested.id)!.status == SessionStatus.idle,
      );
      final Map<String, Object?> config = Map<String, Object?>.from(
        jsonDecode(await report.readAsString()) as Map,
      );
      expect(config['provider'], expectedProvider);
      expect(config['model'], 'fake-model');
      expect(
        store.getSession(nested.id)!.model,
        '$expectedProvider/fake-model',
      );
      expect(store.providerSessionIdOf(nested.id), isNot(nativeId));
      expect(store.anteProviderOf(nested.id).provider, expectedProvider);
      expect(store.anteProviderOf(nested.id).sourceSessionId, isNull);
      expect(store.forkContextSeqOf(nested.id), isNull);
    });
  }

  for (final scenario in [
    'answer',
    'dismiss',
    'resume',
    'end',
    'cancel',
    'die',
  ]) {
    test(
      'Ante questions: $scenario, including yolo and stale replies',
      () async {
        await engine.dispose();
        engine = SessionEngine(store: store, providers: fakeAnteProviders());
        await engine.restore();
        final session = await engine.createSession(
          projectId: project.id,
          providerId: 'fakeAnte',
          yolo: true,
        );
        await engine.sendMessage(
          session.id,
          ['resume', 'end', 'die'].contains(scenario) ? 'ask $scenario' : 'ask',
        );
        await waitFor(
          () => store
              .listEvents(session.id)
              .events
              .whereType<PermissionRequestEvent>()
              .isNotEmpty,
        );
        final request = store
            .listEvents(session.id)
            .events
            .whereType<PermissionRequestEvent>()
            .single
            .request;
        expect(request.questions.length, 2);
        expect(request.questions.last.multiSelect, isTrue);
        expect(
          store.getSession(session.id)!.status,
          SessionStatus.waitingPermission,
        );
        if (scenario == 'answer') {
          await expectLater(
            engine.respondPermission(
              session.id,
              request.requestId,
              'answer',
              answers: const [
                UserQuestionAnswer(selected: ['invalid']),
                UserQuestionAnswer(selected: []),
              ],
            ),
            throwsA(isA<DaemonError>().having((e) => e.code, 'code', -32602)),
          );
          expect(
            store.getSession(session.id)!.status,
            SessionStatus.waitingPermission,
          );
          await engine.respondPermission(
            session.id,
            request.requestId,
            'answer',
            answers: const [
              UserQuestionAnswer(selected: [], note: 'Custom setup'),
              UserQuestionAnswer(
                selected: ['Logs', 'Metrics'],
                note: 'Both please',
              ),
            ],
          );
        } else if (scenario == 'dismiss') {
          await engine.respondPermission(
            session.id,
            request.requestId,
            'dismiss',
          );
        } else if (scenario == 'cancel') {
          await engine.cancel(session.id);
        }
        await waitFor(
          () =>
              store.getSession(session.id)!.status ==
              (scenario == 'die' ? SessionStatus.error : SessionStatus.idle),
        );
        await expectLater(
          engine.respondPermission(session.id, request.requestId, 'dismiss'),
          throwsA(
            isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound),
          ),
        );
        final history = store.listEvents(session.id).events;
        expect(
          history.last,
          scenario == 'die'
              ? isA<SessionErrorEvent>()
              : isA<TurnCompleteEvent>(),
        );
        if (scenario == 'answer' || scenario == 'dismiss') {
          final output = history
              .whereType<AgentMessageChunkEvent>()
              .map((e) => e.text)
              .join();
          expect(
            jsonDecode(output),
            scenario == 'dismiss'
                ? 'Dismissed'
                : {
                    'Answered': [
                      {'selected': [], 'note': 'Custom setup'},
                      {
                        'selected': ['Logs', 'Metrics'],
                        'note': 'Both please',
                      },
                    ],
                  },
          );
        }
        if (scenario == 'resume' || scenario == 'end' || scenario == 'die') {
          expect(
            history.whereType<PermissionResolvedEvent>().single.optionId,
            'expired',
          );
        }
      },
    );
  }

  test(
    'Ante controls persist provider, rewind history and resume native forks',
    () async {
      await eventsSub.cancel();
      await changesSub.cancel();
      await removalsSub.cancel();
      await engine.dispose();
      store.updateDaemonEnvironment(
        set: <String, String>{
          'FAKE_ANTE_STATE_DIR': p.join(tempDir.path, 'native-state'),
        },
      );
      engine = SessionEngine(store: store, providers: fakeAnteProviders());
      await engine.restore();
      eventsSub = engine.events.listen(events.add);
      changesSub = engine.sessionChanges.listen(changes.add);
      removalsSub = engine.sessionRemovals.listen(removals.add);
      final session = await engine.createSession(
        projectId: project.id,
        providerId: 'fakeAnte',
        yolo: true,
      );
      await engine.sendMessage(session.id, 'normal');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      final boundary = store.anteTurn(session.id, null)!;
      final originalId = store.providerSessionIdOf(session.id);
      await engine.runCommand(session.id, 'fork');
      final child = store.listSessions().singleWhere((s) => s.id != session.id);
      expect(store.providerSessionIdOf(child.id), isNot(originalId));
      expect(store.forkContextSeqOf(child.id), isNull);
      expect(
        store.listEvents(child.id).events.whereType<AgentMessageChunkEvent>(),
        isNotEmpty,
      );
      await engine.runCommand(session.id, 'fork', arguments: '${boundary.seq}');
      final prefix = store.listSessions().singleWhere(
        (s) => s.id != session.id && s.id != child.id,
      );
      expect(
        store
            .listEvents(prefix.id)
            .events
            .whereType<UserMessageEvent>()
            .map((e) => e.text),
        ['normal'],
      );
      expect(store.forkContextSeqOf(prefix.id), boundary.seq);
      // The message button and slash alias use identical boundary semantics.
      final buttonFork = await engine.forkSession(
        sourceSessionId: session.id,
        throughSeq: boundary.seq,
      );
      expect(
        store
            .listEvents(buttonFork.id)
            .events
            .map((e) => e.toJson()..remove('timestamp')),
        store
            .listEvents(prefix.id)
            .events
            .map((e) => e.toJson()..remove('timestamp')),
      );
      await expectLater(
        engine.runCommand(session.id, 'fork', arguments: '999999'),
        throwsA(isA<DaemonError>()),
      );
      await engine.runCommand(child.id, 'rewind', arguments: '${boundary.seq}');
      expect(
        store.listEvents(child.id).events.whereType<AgentMessageChunkEvent>(),
        isEmpty,
      );
      expect(
        store.listEvents(session.id).events.whereType<AgentMessageChunkEvent>(),
        isNotEmpty,
      );
      store.updateDaemonEnvironment(
        set: <String, String>{'FAKE_ANTE_REJECT_REWIND': '1'},
      );
      await engine.reloadEnvironment();
      final beforeRefusal = store
          .listEvents(session.id)
          .events
          .map((e) => e.toJson())
          .toList();
      await expectLater(
        engine.runCommand(session.id, 'rewind'),
        throwsA(isA<DaemonError>()),
      );
      expect(
        store
            .listEvents(session.id)
            .events
            .take(beforeRefusal.length)
            .map((e) => e.toJson()),
        beforeRefusal,
      );
      expect(
        store.listEvents(session.id).events.whereType<HistoryRewoundEvent>(),
        isEmpty,
      );
      expect(
        store.listEvents(session.id).events.whereType<AgentMessageChunkEvent>(),
        isNotEmpty,
      );
      store.updateDaemonEnvironment(
        set: <String, String>{'FAKE_ANTE_REJECT_REWIND': '0'},
      );
      final int nextSeq = store.nextSeq(session.id);
      // Restart the engine: the native turn boundary must survive.
      await eventsSub.cancel();
      await changesSub.cancel();
      await removalsSub.cancel();
      await engine.dispose();
      engine = SessionEngine(store: store, providers: fakeAnteProviders());
      await engine.restore();
      eventsSub = engine.events.listen(events.add);
      changesSub = engine.sessionChanges.listen(changes.add);
      removalsSub = engine.sessionRemovals.listen(removals.add);
      await engine.runCommand(
        session.id,
        'rewind',
        arguments: '${boundary.seq}',
      );
      final history = store.listEvents(session.id).events;
      expect(history.whereType<AgentMessageChunkEvent>(), isEmpty);
      final marker = history.whereType<HistoryRewoundEvent>().single;
      expect(marker.beforeSeq, boundary.seq);
      expect(marker.seq, greaterThanOrEqualTo(nextSeq));
      final beforeFailure = store.nextSeq(session.id);
      await expectLater(
        engine.runCommand(session.id, 'rewind'),
        throwsA(isA<DaemonError>()),
      );
      expect(store.nextSeq(session.id), beforeFailure);
      expect(
        store.getSession(session.id)!.models,
        containsAll([
          'fake-provider/fake-model',
          'other-provider/fake-model',
          'other-provider/fake-large',
        ]),
      );
      await expectLater(
        engine.setModel(session.id, 'missing/model'),
        throwsA(isA<DaemonError>()),
      );
      expect(store.anteProviderOf(session.id).provider, 'fake-provider');
      await engine.setModel(session.id, 'other-provider/fake-large');
      expect(store.anteProviderOf(session.id).provider, 'other-provider');
      expect(store.getSession(session.id)!.model, 'other-provider/fake-large');
      await engine.runCommand(
        session.id,
        'provider',
        arguments: 'fake-provider fake-model',
      );
      await engine.setThinkingLevel(session.id, 'high');
      expect(store.getSession(session.id)!.thinkingLevel, 'high');
      await engine.sendMessage(child.id, 'normal');
      await waitFor(
        () => store.getSession(child.id)!.status == SessionStatus.idle,
      );
      expect(store.providerSessionIdOf(child.id), isNot(originalId));
      expect(
        File(p.join(tempDir.path, 'example.txt')).readAsStringSync(),
        'hello from file\n',
      );
      await engine.sendMessage(session.id, 'normal');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      final firstTurn = store.anteTurn(session.id, null)!;
      final firstAnswer = store
          .listEvents(session.id)
          .events
          .whereType<AgentMessageChunkEvent>()
          .last
          .seq!;
      await engine.sendMessage(session.id, 'normal');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      final nativePrefix = await engine.forkSession(
        sourceSessionId: session.id,
        throughSeq: firstAnswer,
      );
      expect(store.forkContextSeqOf(nativePrefix.id), isNull);
      expect(store.anteTurn(nativePrefix.id, null)!.seq, firstTurn.seq);
      await engine.runCommand(
        nativePrefix.id,
        'rewind',
        arguments: '${firstTurn.seq}',
      );
      expect(
        store
            .listEvents(nativePrefix.id)
            .events
            .whereType<AgentMessageChunkEvent>(),
        isEmpty,
      );
      await engine.sendMessage(session.id, 'cancel');
      await expectLater(
        engine.runCommand(session.id, 'provider', arguments: 'other-provider'),
        throwsA(isA<DaemonError>()),
      );
      await expectLater(
        engine.runCommand(session.id, 'rewind'),
        throwsA(isA<DaemonError>()),
      );
      await expectLater(
        engine.runCommand(session.id, 'fork'),
        throwsA(isA<DaemonError>()),
      );
      await engine.cancel(session.id);
    },
  );

  test('Ante sessions pin the provider of a qualified model id', () async {
    await eventsSub.cancel();
    await changesSub.cancel();
    await removalsSub.cancel();
    await engine.dispose();
    engine = SessionEngine(store: store, providers: fakeAnteProviders());
    await engine.restore();
    eventsSub = engine.events.listen(events.add);
    changesSub = engine.sessionChanges.listen(changes.add);
    removalsSub = engine.sessionRemovals.listen(removals.add);

    final Session session = await engine.createSession(
      projectId: project.id,
      providerId: 'fakeAnte',
      model: 'fake-provider/fake-large',
    );
    // The qualified prefix pins the upstream provider and remains in the
    // public model ids so the picker can distinguish upstreams.
    expect(session.model, 'fake-provider/fake-large');
    expect(session.models, <String>[
      'fake-provider/fake-model',
      'fake-provider/fake-large',
    ]);
  });

  test('empty Ante session recovers without a saved native session', () async {
    await eventsSub.cancel();
    await changesSub.cancel();
    await removalsSub.cancel();
    await engine.dispose();
    final String stateDir = p.join(tempDir.path, 'ante-state');
    store.updateDaemonEnvironment(
      set: <String, String>{'FAKE_ANTE_STATE_DIR': stateDir},
    );
    engine = SessionEngine(store: store, providers: fakeAnteProviders());
    await engine.restore();
    eventsSub = engine.events.listen(events.add);
    changesSub = engine.sessionChanges.listen(changes.add);
    removalsSub = engine.sessionRemovals.listen(removals.add);

    final Session session = await engine.createSession(
      projectId: project.id,
      providerId: 'fakeAnte',
      model: 'other-provider/fake-model',
      yolo: true,
      shortPrompt: true,
    );
    await engine.setThinkingLevel(session.id, 'high');
    final String oldId = store.providerSessionIdOf(session.id)!;
    // A settings reload can stop a new agent before the first user message.
    await engine.reloadEnvironment();
    await File(p.join(stateDir, '$oldId.json')).delete();

    await engine.sendMessage(session.id, 'First message');
    await waitFor(
      () => events.any(
        (tuple) =>
            tuple.sessionId == session.id && tuple.event is TurnCompleteEvent,
      ),
    );
    expect(store.providerSessionIdOf(session.id), isNot(oldId));
    final Session recovered = store.getSession(session.id)!;
    expect(recovered.status, SessionStatus.idle);
    expect(recovered.model, 'other-provider/fake-model');
    expect(recovered.thinkingLevel, 'high');
    expect(recovered.yolo, isTrue);
    expect(recovered.shortPrompt, isTrue);
    final List<SessionEvent> history = store.listEvents(session.id).events;
    expect(history.whereType<UserMessageEvent>().single.text, 'First message');
    expect(history.whereType<SessionErrorEvent>(), isEmpty);
  });

  test(
    'Ante process death resumes the saved session on the next send',
    () async {
      await eventsSub.cancel();
      await changesSub.cancel();
      await removalsSub.cancel();
      await engine.dispose();
      final File report = File(p.join(tempDir.path, 'ante-session.json'));
      final File failResume = File(p.join(tempDir.path, 'ante-resume.fail'));
      store.updateDaemonEnvironment(
        set: <String, String>{
          'FAKE_ANTE_SESSION_CONFIG_REPORT': report.path,
          'FAKE_ANTE_RESUME_FAILURE_FILE': failResume.path,
        },
      );
      engine = SessionEngine(store: store, providers: fakeAnteProviders());
      await engine.restore();
      eventsSub = engine.events.listen(events.add);
      changesSub = engine.sessionChanges.listen(changes.add);
      removalsSub = engine.sessionRemovals.listen(removals.add);

      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fakeAnte',
        shortPrompt: true,
      );
      final String? providerSessionId = store.providerSessionIdOf(session.id);
      await engine.sendMessage(session.id, 'die');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.error,
      );
      final List<SessionEvent> failedHistory = store
          .listEvents(session.id)
          .events;
      expect(
        failedHistory.whereType<SessionErrorEvent>().single.message,
        contains('Ante process exited'),
      );
      expect(failedHistory.whereType<TurnCompleteEvent>(), isEmpty);

      // Effort remains editable while the transport is dead and is reapplied.
      await engine.setThinkingLevel(session.id, 'high');

      // A failed restart must reject before accepting the user's message and
      // leave the saved session available for another recovery attempt.
      await failResume.writeAsString('fail');
      await expectLater(
        engine.sendMessage(session.id, 'not accepted'),
        throwsA(
          isA<DaemonError>().having(
            (DaemonError error) => error.code,
            'code',
            kErrAgentProcess,
          ),
        ),
      );
      expect(
        store.listEvents(session.id).events.whereType<UserMessageEvent>(),
        hasLength(1),
      );
      await failResume.delete();
      // Model selection resumes the transport to validate the provider/model.
      await engine.setModel(session.id, 'fake-large');

      final Future<PermissionRequestEvent> permission =
          waitForPermissionRequest();
      final List<Object?> sends = await Future.wait(<Future<Object?>>[
        for (final String text in <String>['continue', 'concurrent'])
          engine
              .sendMessage(session.id, text)
              .then<Object?>((_) => null, onError: (Object error) => error),
      ]);
      expect(sends.where((Object? result) => result == null), hasLength(1));
      expect(sends.whereType<DaemonError>().single.code, kErrConflict);
      final PermissionRequestEvent request = await permission.timeout(
        const Duration(seconds: 5),
      );
      await engine.respondPermission(
        session.id,
        request.request.requestId,
        'Accept',
      );
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      final Map<String, Object?> resumed = Map<String, Object?>.from(
        jsonDecode(await report.readAsString()) as Map,
      );
      expect(resumed['session_id'], providerSessionId);
      expect(resumed['short_prompt'], isTrue);
      expect(store.providerSessionIdOf(session.id), providerSessionId);
      expect(store.getSession(session.id)!.model, 'fake-provider/fake-large');
      final List<SessionEvent> history = store.listEvents(session.id).events;
      expect(
        history.take(failedHistory.length).map((event) => event.toJson()),
        failedHistory.map((event) => event.toJson()),
      );
      expect(history.whereType<UserMessageEvent>(), hasLength(2));
      expect(history.whereType<SessionErrorEvent>(), hasLength(1));
      expect(history.whereType<TurnCompleteEvent>(), hasLength(1));
      expect(
        history
            .whereType<AgentMessageChunkEvent>()
            .map((event) => event.text)
            .join(),
        'Hello world',
      );
    },
  );

  test('Ante sessions stream rich events and attachments', () async {
    await eventsSub.cancel();
    await changesSub.cancel();
    await removalsSub.cancel();
    await engine.dispose();
    engine = SessionEngine(store: store, providers: fakeAnteProviders());
    await engine.restore();
    eventsSub = engine.events.listen(events.add);
    changesSub = engine.sessionChanges.listen(changes.add);
    removalsSub = engine.sessionRemovals.listen(removals.add);

    final Session session = await engine.createSession(
      projectId: project.id,
      providerId: 'fakeAnte',
    );
    expect(session.model, 'fake-provider/fake-model');
    expect(session.models, <String>[
      'fake-provider/fake-model',
      'fake-provider/fake-large',
    ]);
    expect(session.thinkingLevel, 'medium');
    expect(session.thinkingLevels, <String>[
      'default',
      'min',
      'low',
      'medium',
      'high',
    ]);

    final Future<PermissionRequestEvent> permissionFuture =
        waitForPermissionRequest();
    await engine.sendMessage(session.id, 'normal');
    final PermissionRequestEvent permission = await permissionFuture.timeout(
      const Duration(seconds: 5),
    );
    expect(
      permission.request.options.map(
        (PermissionOption option) => option.optionId,
      ),
      contains('AcceptForSession'),
    );
    await engine.respondPermission(
      session.id,
      permission.request.requestId,
      'AcceptForSession',
    );
    await waitFor(
      () => events.any(
        (tuple) =>
            tuple.sessionId == session.id && tuple.event is TurnCompleteEvent,
      ),
    );

    final List<SessionEvent> turnEvents = events
        .where((tuple) => tuple.sessionId == session.id)
        .map((tuple) => tuple.event)
        .toList(growable: false);
    expect(
      turnEvents.whereType<AgentActivityEvent>().map(
        (AgentActivityEvent event) => event.activity.kind,
      ),
      containsAll(<String>['session', 'extensions', 'info']),
    );
    final List<AgentMessageChunkEvent> messageChunks = turnEvents
        .whereType<AgentMessageChunkEvent>()
        .toList();
    expect(
      messageChunks.map((AgentMessageChunkEvent event) => event.text).join(),
      'Hello world',
    );
    expect(
      messageChunks.every(
        (AgentMessageChunkEvent event) =>
            event.messageId != null && event.messageId!.isNotEmpty,
      ),
      isTrue,
    );
    expect(
      messageChunks
          .map((AgentMessageChunkEvent event) => event.messageId)
          .toSet(),
      hasLength(2),
      reason: 'A real tool/permission boundary starts a new synthetic message',
    );
    final UsageInfo usage = turnEvents.whereType<UsageEvent>().single.usage;
    expect(usage.inputTokens, 120);
    expect(usage.outputTokens, 30);
    expect(usage.contextUsedTokens, 4096);
    expect(usage.contextLimitTokens, 200000);
    expect(store.getSession(session.id)!.status, SessionStatus.idle);

    final Future<PermissionRequestEvent> attachmentPermissionFuture =
        waitForPermissionRequest();
    await engine.sendMessage(
      session.id,
      'attachment',
      attachments: const <OutgoingAttachment>[
        OutgoingAttachment(
          name: 'note.txt',
          mimeType: 'text/plain',
          data: 'aGk=',
        ),
      ],
    );
    final PermissionRequestEvent attachmentPermission =
        await attachmentPermissionFuture.timeout(const Duration(seconds: 5));
    await engine.respondPermission(
      session.id,
      attachmentPermission.request.requestId,
      'AcceptForSession',
    );
    await waitFor(
      () =>
          events
              .where(
                (tuple) =>
                    tuple.sessionId == session.id &&
                    tuple.event is TurnCompleteEvent,
              )
              .length ==
          2,
    );
    final UserMessageEvent attachedMessage = events
        .where((tuple) => tuple.sessionId == session.id)
        .map((tuple) => tuple.event)
        .whereType<UserMessageEvent>()
        .last;
    expect(attachedMessage.text, 'attachment');
    final Attachment metadata = attachedMessage.attachments.single;
    expect(metadata.name, 'note.txt');
    expect(metadata.mimeType, 'text/plain');
    expect(metadata.size, 2);
    expect(store.getAttachment(session.id, metadata.id)?.data, 'aGk=');

    final Future<PermissionRequestEvent> imagePermissionFuture =
        waitForPermissionRequest();
    await engine.sendMessage(
      session.id,
      'image attachment',
      attachments: const <OutgoingAttachment>[
        OutgoingAttachment(
          name: 'shot.png',
          mimeType: 'image/png',
          data: 'aQ==',
        ),
      ],
    );
    final PermissionRequestEvent imagePermission = await imagePermissionFuture
        .timeout(const Duration(seconds: 5));
    await engine.respondPermission(
      session.id,
      imagePermission.request.requestId,
      'AcceptForSession',
    );
    await waitFor(
      () =>
          events
              .where(
                (tuple) =>
                    tuple.sessionId == session.id &&
                    tuple.event is TurnCompleteEvent,
              )
              .length ==
          3,
    );
    final UserMessageEvent imageMessage = events
        .where((tuple) => tuple.sessionId == session.id)
        .map((tuple) => tuple.event)
        .whereType<UserMessageEvent>()
        .last;
    expect(imageMessage.text, 'image attachment');
    final Attachment imageMetadata = imageMessage.attachments.single;
    expect(imageMetadata.name, 'shot.png');
    expect(imageMetadata.mimeType, 'image/png');
    expect(imageMetadata.size, 1);
    expect(store.getAttachment(session.id, imageMetadata.id)?.data, 'aQ==');

    final Future<PermissionRequestEvent> binaryPermissionFuture =
        waitForPermissionRequest();
    await engine.sendMessage(
      session.id,
      'binary attachment',
      attachments: const <OutgoingAttachment>[
        OutgoingAttachment(
          name: 'archive.zip',
          mimeType: 'application/zip',
          data: 'aQ==',
        ),
      ],
    );
    final PermissionRequestEvent binaryPermission = await binaryPermissionFuture
        .timeout(const Duration(seconds: 5));
    await engine.respondPermission(
      session.id,
      binaryPermission.request.requestId,
      'AcceptForSession',
    );
    await waitFor(
      () =>
          events
              .where(
                (tuple) =>
                    tuple.sessionId == session.id &&
                    tuple.event is TurnCompleteEvent,
              )
              .length ==
          4,
    );
    final UserMessageEvent binaryMessage = events
        .where((tuple) => tuple.sessionId == session.id)
        .map((tuple) => tuple.event)
        .whereType<UserMessageEvent>()
        .last;
    expect(binaryMessage.text, 'binary attachment');
    final Attachment binaryMetadata = binaryMessage.attachments.single;
    expect(binaryMetadata.name, 'archive.zip');
    expect(binaryMetadata.mimeType, 'application/zip');
    expect(binaryMetadata.size, 1);
    expect(store.getAttachment(session.id, binaryMetadata.id)?.data, 'aQ==');

    await engine.sendMessage(session.id, 'error');
    await waitFor(
      () => events.any(
        (tuple) =>
            tuple.sessionId == session.id &&
            tuple.event is SessionErrorEvent &&
            (tuple.event as SessionErrorEvent).message ==
                'Ante turn failed: Provider failed: bad credentials',
      ),
    );
    expect(store.getSession(session.id)!.status, SessionStatus.error);
  });

  test(
    'tool_call_update snapshots drop raw fields until the call settles',
    () async {
      final session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'stream raw output');
      await waitFor(() => events.any((t) => t.event is TurnCompleteEvent));

      final List<ToolCallEvent> toolEvents = events
          .map((t) => t.event)
          .whereType<ToolCallEvent>()
          .toList(growable: false);
      // Created + two running updates + terminal.
      expect(toolEvents, hasLength(4));

      // The create event keeps its rawInput.
      expect((toolEvents[0].toolCall.rawInput! as Map)['cmd'], 'job');

      // Running snapshots retain lifecycle metadata only: agents re-send the
      // whole accumulated payload per progress tick, and persisting content
      // or raw data on each one causes quadratic event-log growth.
      for (var i = 1; i <= 2; i++) {
        expect(toolEvents[i].toolCall.status, ToolCallStatus.running);
        expect(toolEvents[i].toolCall.content, isEmpty);
        expect(toolEvents[i].toolCall.rawInput, isNull);
        expect(toolEvents[i].toolCall.rawOutput, isNull);
      }

      // The terminal snapshot carries a bounded merged preview plus the last
      // small rawOutput, carried forward even though this update changed none.
      final ToolCall terminal = toolEvents.last.toolCall;
      expect(terminal.status, ToolCallStatus.completed);
      expect((terminal.rawInput! as Map)['cmd'], 'job');
      expect((terminal.rawOutput! as Map)['progress'], 2);
      final ToolCallTerminal terminalOutput =
          terminal.content.single as ToolCallTerminal;
      expect(terminalOutput.output, contains('characters omitted'));
      expect(terminalOutput.output.length, lessThanOrEqualTo(12000));

      // The store persisted exactly what was broadcast.
      final List<ToolCallEvent> persisted = store
          .listEvents(session.id)
          .events
          .whereType<ToolCallEvent>()
          .toList();
      expect(persisted, hasLength(4));
      expect(persisted[1].toolCall.rawOutput, isNull);
      expect((persisted.last.toolCall.rawOutput! as Map)['progress'], 2);
      for (final ToolCallEvent event in persisted) {
        expect(
          utf8.encode(jsonEncode(event.toJson())).length,
          lessThan(512 * 1024),
        );
      }
    },
  );

  test('ACP form elicitations become questions, even in yolo', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      yolo: true,
    );
    await engine.sendMessage(session.id, 'ask');
    await waitFor(
      () => store
          .listEvents(session.id)
          .events
          .whereType<PermissionRequestEvent>()
          .isNotEmpty,
    );
    final request = store
        .listEvents(session.id)
        .events
        .whereType<PermissionRequestEvent>()
        .single
        .request;
    expect(request.toolCallId, 'ask1');
    expect(request.questions.map((q) => q.question), [
      'Which color?',
      'Which pets?',
    ]);
    expect(
      store.getSession(session.id)!.status,
      SessionStatus.waitingPermission,
    );
    await engine.respondPermission(
      session.id,
      request.requestId,
      'answer',
      answers: const [
        UserQuestionAnswer(selected: [], note: 'Green'),
        UserQuestionAnswer(selected: ['Dogs']),
      ],
    );
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.idle,
    );
    expect(
      store
          .listEvents(session.id)
          .events
          .whereType<PermissionResolvedEvent>()
          .single
          .optionId,
      'answer',
    );
    expect(
      jsonDecode(
        File(p.join(tempDir.path, 'agent.elicitation.json')).readAsStringSync(),
      ),
      {
        'action': 'accept',
        'content': {
          'q1_other': 'Green',
          'q2': ['2'],
        },
      },
    );
  });

  test('createSession spawns an idle session and persists it', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    expect(session.title, 'New session');
    expect(session.status, SessionStatus.idle);
    // The model is agent-reported: no explicit model was passed, so the
    // fake's current model is adopted.
    expect(session.model, 'fake-fast');
    expect(session.cwd, tempDir.path);
    expect(session.projectId, 'p1');
    expect(session.archived, isFalse);

    // Persisted and published.
    final stored = store.getSession(session.id)!;
    expect(stored.id, session.id);
    expect(stored.status, SessionStatus.idle);
    expect(changes.last.id, session.id);
    expect(changes.last.status, SessionStatus.idle);
  });

  test('automatic archival keeps live agent metadata in sync', () async {
    final Session session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      yolo: true,
    );
    for (int index = 0; index < 5; index++) {
      store.insertSession(
        Session.fromJson(<String, Object?>{
          ...session.toJson(),
          'id': 'retained-$index',
          'lastActivityAt': session.lastActivityAt
              .add(const Duration(hours: 2))
              .toIso8601String(),
        }),
      );
    }
    engine.archiveInactiveSessions(
      now: session.lastActivityAt.add(const Duration(hours: 73)),
    );
    expect(store.getSession(session.id)!.archived, isTrue);
    await engine.sendMessage(session.id, 'please edit the file');
    await waitFor(
      () => events.any((tuple) => tuple.event is TurnCompleteEvent),
    );
    expect(store.getSession(session.id)!.archived, isTrue);
  });

  test(
    'clear archive stops a live idle agent and removes its session',
    () async {
      final Session session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );
      await engine.archive(session.id, true);
      final ClearArchiveResult result = await engine.clearArchive(<String>[
        session.id,
      ]);
      expect(result.deletedSessionIds, <String>[session.id]);
      expect(result.failures, isEmpty);
      expect(store.getSession(session.id), isNull);
      await expectLater(
        engine.sendMessage(session.id, 'should fail'),
        throwsA(isA<DaemonError>()),
      );
    },
  );

  test(
    'pin persists across metadata and turns; unpin refreshes activity',
    () async {
      final Session created = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );
      final Session pinned = await engine.pin(created.id, true);
      expect(pinned.pinned, isTrue);
      expect(
        pinned.lastActivityAt.millisecondsSinceEpoch,
        created.lastActivityAt.millisecondsSinceEpoch,
      );
      expect(store.getSession(created.id)!.pinned, isTrue);
      await engine.rename(created.id, 'Pinned session');
      await engine.sendMessage(created.id, 'weird');
      await waitFor(() => store.getSession(created.id)!.done);
      final Session completed = store.getSession(created.id)!;
      expect(completed.pinned, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 2));
      final Session unpinned = await engine.pin(created.id, false);
      expect(unpinned.pinned, isFalse);
      expect(unpinned.lastActivityAt.isAfter(completed.lastActivityAt), isTrue);
      expect(unpinned.done, isTrue);
      expect(unpinned.completionRevision, completed.completionRevision);
      expect(store.getSession(created.id)!.pinned, isFalse);
      final Session repeated = await engine.pin(created.id, false);
      expect(
        repeated.lastActivityAt.millisecondsSinceEpoch,
        unpinned.lastActivityAt.millisecondsSinceEpoch,
      );
      await Future<void>.delayed(Duration.zero);
      expect(changes.last.pinned, isFalse);
      await expectLater(
        engine.pin('missing', true),
        throwsA(isA<DaemonError>()),
      );
    },
  );

  test('turn start and completion advance last activity', () async {
    final Session created = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    expect(created.lastActivityAt, created.createdAt);

    await Future<void>.delayed(const Duration(milliseconds: 2));
    await engine.sendMessage(created.id, 'weird');
    final Session running = store.getSession(created.id)!;
    expect(running.status, SessionStatus.running);
    expect(running.lastActivityAt.isAfter(created.lastActivityAt), isTrue);

    await waitFor(() => events.any((t) => t.event is TurnCompleteEvent));
    final Session completed = store.getSession(created.id)!;
    expect(completed.status, SessionStatus.idle);
    expect(completed.completionRevision, 1);
    expect(completed.done, isTrue);
    expect(completed.lastActivityAt.isAfter(running.lastActivityAt), isTrue);
  });

  test('completion acknowledgements are persisted and revision-safe', () async {
    final Session created = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    await engine.sendMessage(created.id, 'weird');
    await waitFor(() => store.getSession(created.id)!.done);
    final Session firstCompletion = store.getSession(created.id)!;
    expect(firstCompletion.completionRevision, 1);

    final Session stale = await engine.acknowledgeCompletion(created.id, 0);
    expect(stale.done, isTrue);
    expect(stale.completionRevision, 1);

    final Session acknowledged = await engine.acknowledgeCompletion(
      created.id,
      1,
    );
    expect(acknowledged.done, isFalse);

    await engine.sendMessage(created.id, 'weird');
    final Session running = store.getSession(created.id)!;
    expect(running.status, SessionStatus.running);
    expect(running.done, isFalse);
    await waitFor(
      () =>
          store.getSession(created.id)!.completionRevision == 2 &&
          store.getSession(created.id)!.done,
    );

    final Session oldAcknowledgement = await engine.acknowledgeCompletion(
      created.id,
      1,
    );
    expect(oldAcknowledgement.completionRevision, 2);
    expect(oldAcknowledgement.done, isTrue);
    final Session latestAcknowledgement = await engine.acknowledgeCompletion(
      created.id,
      2,
    );
    expect(latestAcknowledgement.done, isFalse);
  });

  test('createSession injects the configured built-in MCP server', () async {
    File(p.join(tempDir.path, 'agent.capture_mcp')).writeAsStringSync('');
    configureTestMcp(engine);

    final Session session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    final List<Object?> servers = jsonDecode(
      File(p.join(tempDir.path, 'agent.mcp_servers')).readAsStringSync(),
    ) as List<Object?>;
    final Map<String, Object?> config = (servers.single! as Map)
        .cast<String, Object?>();
    expect(config['name'], 'speeddial');
    expect(config['command'], '/bin/speeddial');
    expect(config['args'], <String>['_internal-mcp']);
    final Map<String, String> environment = <String, String>{};
    for (final Object? raw in config['env']! as List<Object?>) {
      final Map<String, Object?> entry = (raw! as Map).cast<String, Object?>();
      environment[entry['name']! as String] = entry['value']! as String;
    }
    expect(environment['SPEEDDIAL_MCP_DAEMON_URL'], 'ws://127.0.0.1:7331/ws');
    expect(environment['SPEEDDIAL_MCP_SECRET'], 'test-secret-${session.id}');
    expect(environment['SPEEDDIAL_MCP_SESSION_ID'], session.id);
    expect(environment['SPEEDDIAL_MCP_SESSION_CWD'], tempDir.path);
  });

  test(
    'createSession injects loopback HTTP MCP server when agent supports http',
    () async {
      File(p.join(tempDir.path, 'agent.capture_mcp')).writeAsStringSync('');
      File(p.join(tempDir.path, 'agent.http_mcp')).writeAsStringSync('');
      configureTestMcp(engine, httpUrl: 'http://127.0.0.1:7331/mcp');

      final Session session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );
      final List<Object?> servers = jsonDecode(
        File(p.join(tempDir.path, 'agent.mcp_servers')).readAsStringSync(),
      ) as List<Object?>;
      final Map<String, Object?> config = (servers.single! as Map)
          .cast<String, Object?>();
      expect(config['type'], 'http');
      expect(config['name'], 'speeddial');
      expect(config['url'], 'http://127.0.0.1:7331/mcp');
      expect(config.containsKey('command'), isFalse);
      final Map<String, String> headers = <String, String>{};
      for (final Object? raw in config['headers']! as List<Object?>) {
        final Map<String, Object?> entry = (raw! as Map)
            .cast<String, Object?>();
        headers[entry['name']! as String] = entry['value']! as String;
      }
      expect(headers['Authorization'], 'Bearer test-secret-${session.id}');
      expect(headers[kMcpSessionIdHeader], session.id);
    },
  );
  test('MCP changes reload an idle session before its next turn', () async {
    File(p.join(tempDir.path, 'agent.capture_mcp')).writeAsStringSync('');
    configureTestMcp(engine);
    final Session session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    final DateTime now = DateTime.utc(2026, 8, 20);
    store.insertMcpServer(
      McpServerProfile(
        id: 'mcp-1',
        name: 'workspace',
        transport: McpTransport.stdio,
        enabled: true,
        command: '/bin/workspace-mcp',
        args: const <String>['--stdio'],
        secretNames: const <String>[],
        createdAt: now,
        updatedAt: now,
      ),
      const <String, String>{'TOKEN': 'daemon-secret'},
    );

    final Completer<void> completed = Completer<void>();
    final StreamSubscription<({String sessionId, int seq, SessionEvent event})>
    completionSub = engine.events.listen((update) {
      if (update.sessionId == session.id &&
          update.event is TurnCompleteEvent &&
          !completed.isCompleted) {
        completed.complete();
      }
    });
    await engine.reloadMcpServers();
    await engine.sendMessage(session.id, 'weird');
    await completed.future;
    await completionSub.cancel();

    final List<Object?> servers = jsonDecode(
      File(p.join(tempDir.path, 'agent.mcp_servers')).readAsStringSync(),
    ) as List<Object?>;
    final Map<String, Object?> config = (servers.single! as Map)
        .cast<String, Object?>();
    expect(config['name'], 'speeddial');
    expect(config['command'], '/bin/speeddial');
    final String encoded = jsonEncode(config);
    expect(encoded, isNot(contains('/bin/workspace-mcp')));
    expect(encoded, isNot(contains('daemon-secret')));
  });

  test('project MCP changes park only matching idle sessions', () async {
    final Directory secondDir = Directory(p.join(tempDir.path, 'second'))
      ..createSync();
    final Project secondProject = Project(
      id: 'p2',
      name: 'Second Project',
      path: secondDir.path,
      addedAt: DateTime.now().toUtc(),
      lastActiveAt: DateTime.now().toUtc(),
    );
    store.insertProject(secondProject);
    final Session first = await engine.createSession(
      projectId: project.id,
      providerId: 'fake',
    );
    final Session second = await engine.createSession(
      projectId: secondProject.id,
      providerId: 'fake',
    );
    // Only a session with a sent turn goes through session/load.
    await engine.sendMessage(first.id, 'weird');
    await waitFor(
      () => store.getSession(first.id)!.status == SessionStatus.idle,
    );
    File(p.join(tempDir.path, 'agent.load_fails')).createSync();
    File(p.join(secondDir.path, 'agent.load_fails')).createSync();

    await engine.reloadMcpServers(projectId: project.id);

    await engine.sendMessage(second.id, 'hi');
    await expectLater(
      engine.sendMessage(first.id, 'hi'),
      throwsA(
        isA<DaemonError>().having(
          (DaemonError error) => error.code,
          'code',
          kErrAgentProcess,
        ),
      ),
    );
  });

  test('managed MCP profiles stay behind the built-in bridge', () async {
    File(p.join(tempDir.path, 'agent.capture_mcp')).writeAsStringSync('');
    configureTestMcp(engine);
    final DateTime now = DateTime.utc(2026, 8, 20);
    store.insertMcpServer(
      McpServerProfile(
        id: 'mcp-http',
        name: 'remote',
        transport: McpTransport.http,
        enabled: true,
        url: 'https://example.test/mcp',
        secretNames: const <String>[],
        createdAt: now,
        updatedAt: now,
      ),
      const <String, String>{'Authorization': 'Bearer daemon-secret'},
    );

    for (final bool supportsHttp in <bool>[false, true]) {
      if (supportsHttp) {
        File(p.join(tempDir.path, 'agent.http_mcp')).writeAsStringSync('');
      }
      await engine.createSession(projectId: 'p1', providerId: 'fake');
      final List<Object?> servers = jsonDecode(
        File(p.join(tempDir.path, 'agent.mcp_servers')).readAsStringSync(),
      ) as List<Object?>;
      final Map<String, Object?> config = (servers.single! as Map)
          .cast<String, Object?>();
      expect(config['name'], 'speeddial');
      final String encoded = jsonEncode(config);
      expect(encoded, isNot(contains('https://example.test/mcp')));
      expect(encoded, isNot(contains('daemon-secret')));
    }
  });

  test('displayImage persists payload and emits an image event', () async {
    final Session session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    const String data =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';

    await engine.displayImage(
      session.id,
      name: 'result.png',
      mimeType: 'image/png',
      data: data,
    );

    final ImageEvent image = events.last.event as ImageEvent;
    expect(events.last.sessionId, session.id);
    expect(image.attachment.name, 'result.png');
    expect(image.attachment.mimeType, 'image/png');
    final AttachmentData stored = store.getAttachment(
      session.id,
      image.attachment.id,
    )!;
    expect(stored.data, data);
    expect(store.getSession(session.id)!.status, SessionStatus.idle);
  });

  test(
    'image-view tool calls persist and reference their image output',
    () async {
      final Session session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );

      await engine.sendMessage(session.id, 'view image');
      await waitFor(() => events.any((t) => t.event is TurnCompleteEvent));

      final List<ToolCall> snapshots = events
          .map((t) => t.event)
          .whereType<ToolCallEvent>()
          .map((ToolCallEvent event) => event.toolCall)
          .where((ToolCall call) => call.id == 'image-1')
          .toList(growable: false);
      expect(snapshots, hasLength(2));
      final ToolCallImage started = snapshots.first.content
          .whereType<ToolCallImage>()
          .single;
      final ToolCallImage completed = snapshots.last.content
          .whereType<ToolCallImage>()
          .single;
      expect(completed.attachment.id, started.attachment.id);
      expect(completed.attachment.name, 'sheet.png');
      expect(completed.attachment.mimeType, 'image/png');
      expect(
        snapshots.last.content.whereType<ToolCallText>().single.text,
        'Read image file [image/png]',
      );

      final AttachmentData stored = store.getAttachment(
        session.id,
        completed.attachment.id,
      )!;
      expect(stored.size, completed.attachment.size);
      expect(base64Decode(stored.data), isNotEmpty);
    },
  );

  test(
    'fork with a missing attachment rolls back without announcing a session',
    () async {
      final Session source = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );
      store.appendEvent(
        source.id,
        1,
        const UserMessageEvent(text: 'Copied first'),
      );
      store.appendEvent(
        source.id,
        2,
        const UserMessageEvent(
          text: 'Missing payload',
          attachments: <Attachment>[
            Attachment(
              id: 'missing',
              name: 'notes.txt',
              mimeType: 'text/plain',
              size: 1,
            ),
          ],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final int changeCount = changes.length;
      final int sessionCount = store.listSessions().length;
      await expectLater(
        engine.forkSession(sourceSessionId: source.id, throughSeq: 2),
        throwsStateError,
      );
      await Future<void>.delayed(Duration.zero);
      expect(changes, hasLength(changeCount));
      expect(store.listSessions(), hasLength(sessionCount));
    },
  );

  test('forkSession copies history and attachments through a message boundary '
      'and hands context to the first new turn', () async {
    final source = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      title: 'Original',
      yolo: true,
    );
    const attachment = AttachmentData(
      id: 'source-attachment',
      name: 'notes.txt',
      mimeType: 'text/plain',
      size: 5,
      data: 'aGVsbG8=',
    );
    const toolImage = AttachmentData(
      id: 'source-tool-image',
      name: 'sheet.png',
      mimeType: 'image/png',
      size: 1,
      data: 'AA==',
    );
    store.insertAttachment(source.id, attachment);
    store.insertAttachment(source.id, toolImage);
    store.appendEvent(
      source.id,
      1,
      const UserMessageEvent(
        text: 'Original question',
        attachments: <Attachment>[attachment],
      ),
    );
    store.appendEvent(
      source.id,
      2,
      const AgentMessageChunkEvent(text: 'Original '),
    );
    store.appendEvent(
      source.id,
      3,
      const ToolCallEvent(
        toolCall: ToolCall(
          id: 'view-1',
          title: 'View sheet',
          kind: 'read',
          status: ToolCallStatus.completed,
          content: <ToolCallContent>[ToolCallImage(attachment: toolImage)],
          locations: <String>['sheet.png'],
        ),
      ),
    );
    store.appendEvent(
      source.id,
      4,
      const AgentMessageChunkEvent(text: 'answer'),
    );
    store.appendEvent(
      source.id,
      5,
      const TurnCompleteEvent(stopReason: 'end_turn'),
    );
    store.appendEvent(
      source.id,
      6,
      const UserMessageEvent(text: 'Excluded later message'),
    );

    final Session fork = await engine.forkSession(
      sourceSessionId: source.id,
      throughSeq: 4,
    );

    expect(fork.id, isNot(source.id));
    expect(fork.title, 'Fork of Original');
    expect(fork.projectId, source.projectId);
    expect(fork.providerId, source.providerId);
    expect(fork.cwd, source.cwd);
    expect(fork.model, source.model);
    expect(fork.yolo, isTrue);
    expect(store.providerSessionIdOf(fork.id), isNull);
    expect(fork.models, source.models);
    expect(fork.thinkingLevel, source.thinkingLevel);
    final List<SessionEvent> copied = store.listEvents(fork.id).events;
    expect(copied.map((SessionEvent e) => e.seq), <int>[1, 2, 3, 4]);
    final UserMessageEvent copiedUser = copied.first as UserMessageEvent;
    expect(copiedUser.text, 'Original question');
    expect(copiedUser.attachments, hasLength(1));
    expect(copiedUser.attachments.single.id, isNot(attachment.id));
    expect(
      store.getAttachment(fork.id, copiedUser.attachments.single.id)?.data,
      attachment.data,
    );
    final ToolCallImage copiedImage = copied
        .whereType<ToolCallEvent>()
        .single
        .toolCall
        .content
        .whereType<ToolCallImage>()
        .single;
    expect(copiedImage.attachment.id, isNot(toolImage.id));
    expect(
      store.getAttachment(fork.id, copiedImage.attachment.id)?.data,
      toolImage.data,
    );
    expect(store.forkContextSeqOf(fork.id), 4);

    await expectLater(
      engine.forkSession(sourceSessionId: source.id, throughSeq: 5),
      throwsA(
        isA<DaemonError>().having(
          (DaemonError error) => error.code,
          'code',
          -32602,
        ),
      ),
    );

    File(p.join(tempDir.path, 'agent.capture_prompt')).writeAsStringSync('');
    await engine.sendMessage(fork.id, 'Continue from there');
    await waitFor(
      () => events.any(
        (tuple) =>
            tuple.sessionId == fork.id && tuple.event is TurnCompleteEvent,
      ),
    );
    expect(store.forkContextSeqOf(fork.id), isNull);

    final Object? rawPrompt = jsonDecode(
      File(p.join(tempDir.path, 'agent.prompt')).readAsStringSync(),
    );
    final List<Object?> prompt = rawPrompt! as List<Object?>;
    final List<String> promptTexts = prompt
        .whereType<Map<String, Object?>>()
        .where((Map<String, Object?> block) => block['type'] == 'text')
        .map((Map<String, Object?> block) => block['text']! as String)
        .toList(growable: false);
    expect(promptTexts.first, contains('Original question'));
    expect(promptTexts.first, contains('Original answer'));
    expect(promptTexts.first, isNot(contains('Excluded later message')));
    expect(promptTexts.last, 'Continue from there');
  });

  test('sendMessage streams ordered events with merged tool calls and '
      'permission handshake', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    final permissionFuture = waitForPermissionRequest();
    final send = engine.sendMessage(session.id, 'please edit the file');
    final request = await permissionFuture;

    // The agent asked for permission; the turn must not finish until we
    // respond.
    expect(request.request.toolCallId, 'tc1');
    // sessions.send resolves at turn start (PROTOCOL.md), so the send
    // future is already done here — but the turn itself is parked at the
    // permission request and must not finish until we respond.
    await send;
    expect(
      events.any((t) => t.event is TurnCompleteEvent),
      isFalse,
      reason: 'the turn is parked until respondPermission',
    );

    await engine.respondPermission(
      session.id,
      request.request.requestId,
      'allow',
    );
    await waitFor(() => events.any((t) => t.event is TurnCompleteEvent));

    // Session status walked through the full turn lifecycle.
    expect(changes.map((s) => s.status).toList(), <SessionStatus>[
      SessionStatus.idle, // created
      SessionStatus.idle, // auto-titled while still idle
      SessionStatus.running,
      SessionStatus.waitingPermission,
      SessionStatus.running,
      SessionStatus.idle,
    ]);

    // Events arrive in the order the agent produced them.
    expect(events.map((t) => t.event.runtimeType).toList(), <Type>[
      UserMessageEvent,
      AgentMessageChunkEvent,
      AgentMessageChunkEvent,
      ToolCallEvent, // created
      ToolCallEvent, // completed (merged)
      PlanEvent,
      PermissionRequestEvent,
      PermissionResolvedEvent,
      UsageEvent,
      TurnCompleteEvent,
    ]);

    // seq runs 1..N and matches the persisted event metadata.
    for (var i = 0; i < events.length; i++) {
      expect(events[i].seq, i + 1);
      expect(events[i].event.seq, i + 1);
      expect(events[i].sessionId, session.id);
    }

    final user = events[0].event as UserMessageEvent;
    expect(user.text, 'please edit the file');
    expect(
      (events[1].event as AgentMessageChunkEvent).text,
      'I will inspect the target file.',
    );
    expect(
      (events[2].event as AgentMessageChunkEvent).text,
      'Reading its contents first.',
    );
    expect(
      <String?>{
        (events[1].event as AgentMessageChunkEvent).messageId,
        (events[2].event as AgentMessageChunkEvent).messageId,
      },
      <String?>{'m1'},
    );

    final created = events[3].event as ToolCallEvent;
    expect(created.toolCall.id, 'tc1');
    expect(created.toolCall.status, ToolCallStatus.running);
    expect(created.toolCall.kind, 'read');
    expect(created.toolCall.title, 'Read example.txt');
    expect(created.toolCall.locations, <String>['example.txt']);

    // The update merged onto the created call: state carried over.
    final updated = events[4].event as ToolCallEvent;
    expect(updated.toolCall.id, 'tc1');
    expect(updated.toolCall.status, ToolCallStatus.completed);
    expect(updated.toolCall.title, 'Read example.txt');
    expect(updated.toolCall.kind, 'read');
    expect(updated.toolCall.locations, <String>['example.txt']);
    expect(
      (updated.toolCall.rawOutput! as Map)['content'],
      'hello from file\n',
    );

    final plan = events[5].event as PlanEvent;
    expect(plan.entries, hasLength(2));
    expect(plan.entries.first.content, 'Read the target file');
    expect(plan.entries.first.priority, PlanPriority.high);
    expect(plan.entries.first.status, PlanEntryStatus.inProgress);
    expect(plan.entries.last.priority, PlanPriority.medium);
    expect(plan.entries.last.status, PlanEntryStatus.pending);

    final permission = events[6].event as PermissionRequestEvent;
    final resolved = events[7].event as PermissionResolvedEvent;
    expect(resolved.requestId, permission.request.requestId);
    expect(resolved.optionId, 'allow');

    final usage = events[8].event as UsageEvent;
    expect(usage.usage.totalTokens, 250);
    expect(usage.usage.outputTokens, 250);
    expect(usage.usage.cost, '0.012');

    expect((events[9].event as TurnCompleteEvent).stopReason, 'end_turn');
  });

  test('yolo sessions auto-approve permission requests', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      yolo: true,
    );
    expect(session.yolo, isTrue);
    expect(
      store.getSession(session.id)!.yolo,
      isTrue,
      reason: 'the flag must persist for restarts/resume',
    );

    // The turn completes without respondPermission: the engine resolves the
    // agent's request itself with the allow_always option. sessions.send
    // resolves at turn start, so wait for the turn to finish before asserting
    // the post-turn state.
    unawaited(engine.sendMessage(session.id, 'please edit the file'));
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.idle,
    );
    expect(store.getSession(session.id)!.status, SessionStatus.idle);
    expect(
      changes.map((s) => s.status),
      isNot(contains(SessionStatus.waitingPermission)),
      reason: 'yolo resolution never parks the session',
    );

    final request =
        events.firstWhere((e) => e.event is PermissionRequestEvent).event
            as PermissionRequestEvent;
    final resolved =
        events.firstWhere((e) => e.event is PermissionResolvedEvent).event
            as PermissionResolvedEvent;
    expect(resolved.requestId, request.request.requestId);
    expect(resolved.optionId, 'allow', reason: 'the allow_always option wins');

    // The auto-resolved request was never parked: a late respondPermission
    // is not-found, not a conflict or a no-op success.
    await expectLater(
      engine.respondPermission(session.id, request.request.requestId, 'reject'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound)),
    );
  });

  test('events are persisted and replayable from the store', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    final permissionFuture = waitForPermissionRequest();
    unawaited(engine.sendMessage(session.id, 'please edit the file'));
    final request = await permissionFuture;
    await engine.respondPermission(
      session.id,
      request.request.requestId,
      'allow',
    );
    await waitFor(() => events.any((t) => t.event is TurnCompleteEvent));

    final history = store.listEvents(session.id);
    expect(history.hasMore, isFalse);
    expect(history.events, hasLength(events.length));
    for (var i = 0; i < events.length; i++) {
      expect(history.events[i].seq, events[i].seq);
      expect(history.events[i].runtimeType, events[i].event.runtimeType);
    }
    // Events survive a fresh engine over the same database.
    final fresh = SessionEngine(store: store, providers: fakeProviders());
    await fresh.restore();
    final replayed = store.listEvents(session.id).events;
    expect(replayed, hasLength(events.length));
    expect((replayed.first as UserMessageEvent).text, isNotEmpty);
    await fresh.dispose();
  });

  test(
    'restore keeps idle sessions idle and sendMessage resumes them',
    () async {
      final session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );
      expect(store.getSession(session.id)!.status, SessionStatus.idle);

      // Daemon restart: the agent process is gone, the row persists.
      await engine.dispose();
      final restarted = SessionEngine(store: store, providers: fakeProviders());
      await restarted.restore();
      final restored = store.getSession(session.id)!;
      expect(restored.status, SessionStatus.idle);

      // The next send respawns the agent and resumes the ACP session.
      final permissionFuture = waitForPermissionRequestOn(restarted);
      unawaited(restarted.sendMessage(session.id, 'please edit the file'));
      final request = await permissionFuture;
      await restarted.respondPermission(
        session.id,
        request.request.requestId,
        'allow',
      );
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      expect(store.getSession(session.id)!.status, SessionStatus.idle);
      final replayed = store.listEvents(session.id).events;
      expect(replayed.first, isA<UserMessageEvent>());
      expect(replayed.last, isA<TurnCompleteEvent>());
      await restarted.dispose();
    },
  );

  test('restore flags a turn interrupted by the restart; send resumes the '
      'session anyway', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    final hung = engine.sendMessage(session.id, 'hang');
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.running,
    );

    await engine.dispose();
    // sendMessage now resolves at turn start, so `hung` is already done;
    // the killed agent's _driveTurn unwinds independently (suppressed via
    // live.closed, set in dispose before the agent is torn down).
    await hung;
    final restarted = SessionEngine(store: store, providers: fakeProviders());
    await restarted.restore();

    // Interrupted: error status plus a persisted explanation in history.
    expect(store.getSession(session.id)!.status, SessionStatus.error);
    final note = store.listEvents(session.id).events.last;
    expect(note, isA<SessionErrorEvent>());
    expect((note as SessionErrorEvent).message, contains('restarted'));

    // …but usable: the next send resumes the agent and runs a normal turn.
    final permissionFuture = waitForPermissionRequestOn(restarted);
    unawaited(restarted.sendMessage(session.id, 'please edit the file'));
    final request = await permissionFuture;
    await restarted.respondPermission(
      session.id,
      request.request.requestId,
      'allow',
    );
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.idle,
    );
    expect(store.getSession(session.id)!.status, SessionStatus.idle);
    await restarted.dispose();
  });

  test('sendMessage after a restart reports unresumable sessions', () async {
    final now = DateTime.now().toUtc();

    // A session row persisted before resume support has no ACP session id.
    store.insertSession(
      Session(
        id: 'legacy',
        projectId: 'p1',
        providerId: 'fake',
        title: 'Legacy',
        status: SessionStatus.idle,
        model: null,
        cwd: tempDir.path,
        baseBranch: null,
        yolo: false,
        archived: false,
        createdAt: now,
        updatedAt: now,
      ),
    );
    // A closed session is never resumed.
    final closed = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    store.updateSession(
      Session(
        id: closed.id,
        projectId: closed.projectId,
        providerId: closed.providerId,
        title: closed.title,
        status: SessionStatus.closed,
        model: closed.model,
        cwd: closed.cwd,
        baseBranch: closed.baseBranch,
        yolo: closed.yolo,
        archived: closed.archived,
        createdAt: closed.createdAt,
        updatedAt: DateTime.now().toUtc(),
      ),
    );
    await engine.dispose();

    final restarted = SessionEngine(store: store, providers: fakeProviders());
    await restarted.restore();
    await expectLater(
      restarted.sendMessage('legacy', 'hi'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrConflict)),
    );
    await expectLater(
      restarted.sendMessage(closed.id, 'hi'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrConflict)),
    );
    await expectLater(
      restarted.sendMessage('no-such-session', 'hi'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound)),
    );
    await restarted.dispose();
  });

  test(
    'resume fails cleanly when the provider lacks session/load support',
    () async {
      final session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'weird');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      await engine.dispose();
      // The next agent the engine spawns advertises no loadSession capability.
      File(p.join(tempDir.path, 'agent.no_load_session')).createSync();

      final restarted = SessionEngine(store: store, providers: fakeProviders());
      await restarted.restore();
      await expectLater(
        restarted.sendMessage(session.id, 'hi'),
        throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrConflict)),
      );
      // The refusal says nothing about the agent's state: status untouched.
      expect(store.getSession(session.id)!.status, SessionStatus.idle);
      await restarted.dispose();
    },
  );

  test(
    'resume marks the session error when the agent lost its own state',
    () async {
      final session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'weird');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      await engine.dispose();
      // The next agent answers session/load with an error.
      File(p.join(tempDir.path, 'agent.load_fails')).createSync();

      final restarted = SessionEngine(store: store, providers: fakeProviders());
      await restarted.restore();
      await expectLater(
        restarted.sendMessage(session.id, 'hi'),
        throwsA(
          isA<DaemonError>().having((e) => e.code, 'code', kErrAgentProcess),
        ),
      );
      expect(store.getSession(session.id)!.status, SessionStatus.error);
      await restarted.dispose();
    },
  );

  group('a session with no sent turn starts fresh', () {
    // Claude only writes its transcript on the first prompt, so session/load
    // answers "Resource not found" for an agent that exited before then.
    setUp(() {
      File(p.join(tempDir.path, 'agent.capture_session')).createSync();
    });

    Future<void> expectFirstTurnSucceeds(
      SessionEngine current,
      Session session,
    ) async {
      await current.sendMessage(session.id, 'weird');
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      expect(
        File(p.join(tempDir.path, 'agent.session_load.json')).existsSync(),
        isFalse,
      );
      final List<SessionEvent> history = store.listEvents(session.id).events;
      expect(history.whereType<UserMessageEvent>().single.text, 'weird');
      expect(history.whereType<TurnCompleteEvent>(), hasLength(1));
      expect(history.whereType<SessionErrorEvent>(), isEmpty);
    }

    test('after a settings reload stops its agent', () async {
      File(p.join(tempDir.path, 'agent.load_fails')).createSync();
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.reloadEnvironment();
      await expectFirstTurnSucceeds(engine, session);
    });

    test('after a daemon restart, without session/load support', () async {
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.dispose();
      File(p.join(tempDir.path, 'agent.no_load_session')).createSync();
      final restarted = SessionEngine(store: store, providers: fakeProviders());
      await restarted.restore();
      await expectFirstTurnSucceeds(restarted, session);
      await restarted.dispose();
    });

    test('when an earlier failed resume left it in error', () async {
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.dispose();
      File(p.join(tempDir.path, 'agent.load_fails')).createSync();
      final Session stored = store.getSession(session.id)!;
      store.updateSession(
        Session(
          id: stored.id,
          projectId: stored.projectId,
          providerId: stored.providerId,
          title: stored.title,
          status: SessionStatus.error,
          model: stored.model,
          cwd: stored.cwd,
          baseBranch: stored.baseBranch,
          yolo: stored.yolo,
          archived: stored.archived,
          createdAt: stored.createdAt,
          updatedAt: DateTime.now().toUtc(),
        ),
      );
      final restarted = SessionEngine(store: store, providers: fakeProviders());
      await restarted.restore();
      await expectFirstTurnSucceeds(restarted, session);
      await restarted.dispose();
    });
  });

  test('concurrent sends after a restart share one resume; the second '
      'conflicts', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    await engine.dispose();
    final restarted = SessionEngine(store: store, providers: fakeProviders());
    await restarted.restore();

    final first = restarted.sendMessage(session.id, 'weird');
    await expectLater(
      restarted.sendMessage(session.id, 'weird'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrConflict)),
    );
    await first; // sessions.send resolves at turn start; the turn runs on
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.idle,
    );
    expect(store.getSession(session.id)!.status, SessionStatus.idle);
    await restarted.dispose();
  });

  test(
    'sendMessage conflicts while a turn is running, and cancel finishes it',
    () async {
      final session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );
      unawaited(engine.sendMessage(session.id, 'hang'));

      await expectLater(
        engine.sendMessage(session.id, 'second message'),
        throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrConflict)),
      );

      await engine.cancel(session.id);
      await waitFor(() => events.any((t) => t.event is TurnCompleteEvent));

      expect(events.map((t) => t.event.runtimeType).toList(), <Type>[
        UserMessageEvent,
        TurnCompleteEvent,
      ]);
      expect((events.last.event as TurnCompleteEvent).stopReason, 'cancelled');
      expect(changes.last.status, SessionStatus.idle);

      // The session is usable again afterwards.
      unawaited(engine.sendMessage(session.id, 'cancel'));
      await engine.cancel(session.id);
      await waitFor(() => changes.last.status == SessionStatus.idle);
    },
  );

  test('cancel is a no-op for a saved session with no agent process', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    await engine.dispose();
    final restarted = SessionEngine(store: store, providers: fakeProviders());
    await restarted.restore();

    await restarted.cancel(session.id);
    expect(store.getSession(session.id)!.status, SessionStatus.idle);
    await expectLater(
      restarted.cancel('missing'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound)),
    );
    await restarted.dispose();
  });

  test(
    'cancel resolves a pending turn with the cancelled stop reason',
    () async {
      final session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );
      unawaited(engine.sendMessage(session.id, 'cancel'));
      await engine.cancel(session.id);
      await waitFor(() => events.any((t) => t.event is TurnCompleteEvent));
      expect(events.map((t) => t.event.runtimeType).toList(), <Type>[
        UserMessageEvent,
        TurnCompleteEvent,
      ]);
      expect((events.last.event as TurnCompleteEvent).stopReason, 'cancelled');
      expect(changes.last.status, SessionStatus.idle);
    },
  );

  test('respondPermission rejects unknown or expired requests', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    await expectLater(
      engine.respondPermission(session.id, 'missing-request', 'allow'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound)),
    );
    await expectLater(
      engine.respondPermission(session.id, 'also-missing', 'reject'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound)),
    );
  });

  test('rename, archive, setModel persist and notify', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    final renamed = await engine.rename(session.id, 'My Session');
    expect(renamed.title, 'My Session');

    final archived = await engine.archive(session.id, true);
    expect(archived.archived, isTrue);

    // The fake advertises the model option; setModel validates against it.
    final withModel = await engine.setModel(session.id, 'fake-smart');
    expect(withModel.model, 'fake-smart');

    final reloaded = store.getSession(session.id)!;
    expect(reloaded.title, 'My Session');
    expect(reloaded.archived, isTrue);
    expect(reloaded.model, 'fake-smart');
    // The advertised models survive every copy helper (rename/archive/
    // setModel) — the constructor default would silently wipe them.
    expect(reloaded.models, <String>['fake-fast', 'fake-smart']);

    // Metadata changes surfaced on sessionChanges.
    expect(changes.where((s) => s.id == session.id).last.title, 'My Session');

    // The session list honours the archived flag.
    expect(store.listSessions().map((s) => s.id), isNot(contains(session.id)));
    expect(
      store.listSessions(includeArchived: true).map((s) => s.id),
      contains(session.id),
    );
  });

  test('the first user message auto-titles a default-titled session', () async {
    // Yolo auto-approves the scripted permission so the turn completes
    // without a client handshake.
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      yolo: true,
    );
    expect(session.title, kDefaultSessionTitle);

    await engine.sendMessage(session.id, 'Fix   the\nflaky test now');

    // First line only, whitespace-collapsed; broadcast on sessionChanges.
    expect(store.getSession(session.id)!.title, 'Fix the');
    expect(changes.where((s) => s.id == session.id).last.title, 'Fix the');

    // Long first lines truncate to 60 characters.
    final truncating = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      yolo: true,
    );
    await engine.sendMessage(truncating.id, 'a' * 61);
    expect(store.getSession(truncating.id)!.title, '${'a' * 60}…');

    // Credential-shaped first messages remain out of navigation chrome.
    final sensitive = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      yolo: true,
    );
    await engine.sendMessage(
      sensitive.id,
      'eyJhbGciOiJSUzI1NiJ9.eyJhdWQiOiJzcGVlZGRpYWwifQ.signature123',
    );
    expect(store.getSession(sensitive.id)!.title, kDefaultSessionTitle);

    // Explicit titles are never clobbered.
    final explicit = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      yolo: true,
      title: 'Keep me',
    );
    await engine.sendMessage(explicit.id, 'a brand new task');
    expect(store.getSession(explicit.id)!.title, 'Keep me');
  });

  test("createSession adopts the agent's advertised thinking level and "
      'options', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    expect(session.thinkingLevel, 'auto');
    expect(session.thinkingLevels, <String>[
      'off',
      'auto',
      'low',
      'high',
      'max',
    ]);

    // Persisted, and survived the copy helpers used by status changes and
    // metadata updates.
    final stored = store.getSession(session.id)!;
    expect(stored.thinkingLevel, 'auto');
    expect(stored.thinkingLevels, <String>[
      'off',
      'auto',
      'low',
      'high',
      'max',
    ]);
  });

  test('setThinkingLevel forwards the choice to the agent and persists the '
      'agent-reported state', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    final updated = await engine.setThinkingLevel(session.id, 'high');
    expect(updated.thinkingLevel, 'high');
    expect(updated.thinkingLevels, <String>[
      'off',
      'auto',
      'low',
      'high',
      'max',
    ]);

    final stored = store.getSession(session.id)!;
    expect(stored.thinkingLevel, 'high');
    expect(stored.thinkingLevels, <String>[
      'off',
      'auto',
      'low',
      'high',
      'max',
    ]);
    // The fake agent recorded the applied value.
    expect(
      File(p.join(tempDir.path, 'agent.thinking')).readAsStringSync(),
      'high',
    );
    // The change surfaced on sessionChanges.
    expect(changes.where((s) => s.id == session.id).last.thinkingLevel, 'high');
  });

  test('setThinkingLevel rejects invalid levels, unsupported providers, and '
      'unknown sessions', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    await expectLater(
      engine.setThinkingLevel(session.id, 'nope'),
      throwsA(
        isA<DaemonError>()
            .having((e) => e.code, 'code', -32602)
            .having((e) => e.message, 'message', contains('valid levels')),
      ),
    );

    // A provider without a thinking option accepts no level at all.
    File(p.join(tempDir.path, 'agent.no_thinking')).createSync();
    final plain = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    expect(plain.thinkingLevel, isNull);
    expect(plain.thinkingLevels, isEmpty);
    await expectLater(
      engine.setThinkingLevel(plain.id, 'auto'),
      throwsA(
        isA<DaemonError>()
            .having((e) => e.code, 'code', -32602)
            .having(
              (e) => e.message,
              'message',
              contains('does not expose a thinking level option'),
            ),
      ),
    );

    // Unknown session → kErrNotFound.
    await expectLater(
      engine.setThinkingLevel('nope', 'auto'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound)),
    );
  });

  test(
    'offline setThinkingLevel persists locally; the resume reapplies it',
    () async {
      final session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );

      // Daemon restart: the agent process is gone, the row persists.
      await engine.dispose();
      final restarted = SessionEngine(store: store, providers: fakeProviders());
      await restarted.restore();
      // No live agent: the choice is persisted locally.
      final offline = await restarted.setThinkingLevel(session.id, 'low');
      expect(offline.thinkingLevel, 'low');
      expect(store.getSession(session.id)!.thinkingLevel, 'low');

      // The next send respawns the agent and reapplies the persisted level.
      final permissionFuture = waitForPermissionRequestOn(restarted);
      unawaited(restarted.sendMessage(session.id, 'please edit the file'));
      final request = await permissionFuture;
      await restarted.respondPermission(
        session.id,
        request.request.requestId,
        'allow',
      );
      await waitFor(
        () => store.getSession(session.id)!.status == SessionStatus.idle,
      );
      expect(
        File(p.join(tempDir.path, 'agent.thinking')).readAsStringSync(),
        'low',
        reason: 'the resumed agent must have received the persisted level',
      );
      expect(store.getSession(session.id)!.thinkingLevel, 'low');
      await restarted.dispose();
    },
  );

  test('resume adopts the agent-reported level when the persisted choice is '
      'no longer offered', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    // A persisted choice the agent no longer advertises must not be
    // reapplied; the load-reported state wins instead.
    await engine.dispose();
    final stored = store.getSession(session.id)!;
    store.updateSession(
      Session(
        id: stored.id,
        projectId: stored.projectId,
        providerId: stored.providerId,
        title: stored.title,
        status: stored.status,
        model: stored.model,
        cwd: stored.cwd,
        baseBranch: stored.baseBranch,
        thinkingLevel: 'turbo',
        thinkingLevels: stored.thinkingLevels,
        yolo: stored.yolo,
        archived: stored.archived,
        createdAt: stored.createdAt,
        updatedAt: stored.updatedAt,
      ),
    );
    final restarted = SessionEngine(store: store, providers: fakeProviders());
    await restarted.restore();

    final permissionFuture = waitForPermissionRequestOn(restarted);
    unawaited(restarted.sendMessage(session.id, 'please edit the file'));
    final request = await permissionFuture;
    await restarted.respondPermission(
      session.id,
      request.request.requestId,
      'allow',
    );
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.idle,
    );

    expect(
      store.getSession(session.id)!.thinkingLevel,
      'auto',
      reason: 'the stale persisted level is replaced by the load state',
    );
    expect(
      File(p.join(tempDir.path, 'agent.thinking')).existsSync(),
      isFalse,
      reason: 'a level the agent does not offer is never sent',
    );
    await restarted.dispose();
  });

  test(
    "createSession adopts the agent's advertised model and models list",
    () async {
      final session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );

      expect(session.model, 'fake-fast');
      expect(session.models, <String>['fake-fast', 'fake-smart']);

      // Persisted, and survived the copy helpers used by status changes and
      // metadata updates.
      final stored = store.getSession(session.id)!;
      expect(stored.model, 'fake-fast');
      expect(stored.models, <String>['fake-fast', 'fake-smart']);
    },
  );

  test('createSession applies an explicitly requested listed model', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      model: 'fake-smart',
    );
    expect(session.model, 'fake-smart');
    expect(session.models, <String>['fake-fast', 'fake-smart']);
    expect(store.getSession(session.id)!.model, 'fake-smart');
  });

  test('setModel forwards the choice to the agent and persists the '
      'agent-reported state', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    final updated = await engine.setModel(session.id, 'fake-smart');
    expect(updated.model, 'fake-smart');
    expect(updated.models, <String>['fake-fast', 'fake-smart']);

    final stored = store.getSession(session.id)!;
    expect(stored.model, 'fake-smart');
    expect(stored.models, <String>['fake-fast', 'fake-smart']);
    // The fake agent recorded the applied value.
    expect(
      File(p.join(tempDir.path, 'agent.model')).readAsStringSync(),
      'fake-smart',
    );
    // The change surfaced on sessionChanges.
    expect(changes.where((s) => s.id == session.id).last.model, 'fake-smart');
  });

  test('setModel rejects unlisted models; behind agent.no_model any string '
      'is a local preference', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    await expectLater(
      engine.setModel(session.id, 'nope'),
      throwsA(
        isA<DaemonError>()
            .having((e) => e.code, 'code', -32602)
            .having(
              (e) => e.message,
              'message',
              contains('2 models advertised'),
            ),
      ),
    );

    // A provider without a model option accepts any string as a plain
    // local preference, with no validation and no forwarding.
    File(p.join(tempDir.path, 'agent.no_model')).createSync();
    final plain = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    expect(plain.model, isNull);
    expect(plain.models, isEmpty);
    final legacy = await engine.setModel(plain.id, 'claude-sonnet');
    expect(legacy.model, 'claude-sonnet');
    expect(legacy.models, isEmpty);
    expect(store.getSession(plain.id)!.model, 'claude-sonnet');
    // Never forwarded: the agent recorded no model.
    expect(File(p.join(tempDir.path, 'agent.model')).existsSync(), isFalse);

    // Unknown session → kErrNotFound.
    await expectLater(
      engine.setModel('nope', 'fake-fast'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound)),
    );
  });

  test('offline setModel persists locally; the resume reapplies it', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    // Daemon restart: the agent process is gone, the row persists.
    await engine.dispose();
    final restarted = SessionEngine(store: store, providers: fakeProviders());
    await restarted.restore();
    // No live agent: the choice is persisted locally. A fresh agent process
    // reports 'fake-fast' as current, so the persisted 'fake-smart' differs
    // and must be reapplied on resume.
    final offline = await restarted.setModel(session.id, 'fake-smart');
    expect(offline.model, 'fake-smart');
    expect(store.getSession(session.id)!.model, 'fake-smart');

    final permissionFuture = waitForPermissionRequestOn(restarted);
    unawaited(restarted.sendMessage(session.id, 'please edit the file'));
    final request = await permissionFuture;
    await restarted.respondPermission(
      session.id,
      request.request.requestId,
      'allow',
    );
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.idle,
    );
    expect(
      File(p.join(tempDir.path, 'agent.model')).readAsStringSync(),
      'fake-smart',
      reason: 'the resumed agent must have received the persisted model',
    );
    expect(store.getSession(session.id)!.model, 'fake-smart');
    expect(store.getSession(session.id)!.models, <String>[
      'fake-fast',
      'fake-smart',
    ]);
    await restarted.dispose();
  });

  test('setModel adoption is total: thinking fields keep the agent-reported '
      'state', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );
    await engine.setThinkingLevel(session.id, 'high');

    // The set_config_option response is authoritative for ALL config-backed
    // fields: a model switch re-adopts the thinking fields from the same
    // response — neither wiped nor left stale.
    final updated = await engine.setModel(session.id, 'fake-smart');
    expect(updated.model, 'fake-smart');
    expect(updated.thinkingLevel, 'high');
    expect(updated.thinkingLevels, <String>[
      'off',
      'auto',
      'low',
      'high',
      'max',
    ]);

    final stored = store.getSession(session.id)!;
    expect(stored.model, 'fake-smart');
    expect(stored.thinkingLevel, 'high');
    expect(stored.thinkingLevels, <String>[
      'off',
      'auto',
      'low',
      'high',
      'max',
    ]);
  });

  test(
    'delete removes the session, cascades events, and emits removal',
    () async {
      final session = await engine.createSession(
        projectId: 'p1',
        providerId: 'fake',
      );
      final send = engine.sendMessage(session.id, 'cancel');
      await engine.cancel(session.id);
      await send;
      final eventCount = store.listEvents(session.id).events.length;
      expect(eventCount, greaterThan(0));

      await engine.delete(session.id);

      expect(removals, <String>[session.id]);
      expect(store.getSession(session.id), isNull);
      expect(
        store.listEvents(session.id).events,
        isEmpty,
        reason: 'session events cascade away with the session',
      );

      // Idempotency guard: deleting again errors not-found.
      await expectLater(
        engine.delete(session.id),
        throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound)),
      );
    },
  );

  test('createSession validates project and provider availability', () async {
    await expectLater(
      engine.createSession(projectId: 'nope', providerId: 'fake'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound)),
    );
    await expectLater(
      engine.createSession(projectId: 'p1', providerId: 'nope'),
      throwsA(
        isA<DaemonError>().having(
          (e) => e.code,
          'code',
          kErrProviderUnavailable,
        ),
      ),
    );

    // Known provider whose command does not resolve.
    final offline = SessionEngine(
      store: store,
      providers: ProviderRegistry(
        configOverrides: <String, Object?>{
          'providers': <String, Object?>{
            'fake': <String, Object?>{
              'name': 'Fake Offline',
              'command': <String>['definitely-not-a-real-binary-xyz-111'],
            },
          },
        },
      ),
    );
    await expectLater(
      offline.createSession(projectId: 'p1', providerId: 'fake'),
      throwsA(
        isA<DaemonError>().having(
          (e) => e.code,
          'code',
          kErrProviderUnavailable,
        ),
      ),
    );
    await offline.dispose();
    expect(store.listSessions(), isEmpty);
  });

  test('createSession honours title, model, and cwd overrides', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      title: 'Plan the refactor',
      model: 'sonnet',
      cwd: project.path,
    );
    expect(session.title, 'Plan the refactor');
    expect(session.model, 'sonnet');
    expect(session.cwd, project.path);
  });

  test('agent death mid-permission expires the parked request', () async {
    final session = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
    );

    // The 'die' turn parks a permission request (the agent requests it and
    // then waits for `<cwd>/agent.turn.die` before exiting).
    final permissionFuture = waitForPermissionRequest();
    final send = engine.sendMessage(session.id, 'die');
    final request = await permissionFuture;
    expect(request.request.requestId, isNotEmpty);
    expect(
      store.getSession(session.id)!.status,
      SessionStatus.waitingPermission,
    );

    // sessions.send resolves at turn start (PROTOCOL.md): the send future
    // is already done here, but the turn is parked at the permission
    // request and must not finish until the agent dies.
    await send;
    expect(
      store.getSession(session.id)!.status,
      SessionStatus.waitingPermission,
      reason: 'the turn is parked until the agent dies',
    );

    // Kill the agent mid-request: the turn errors and the session ends in
    // error status.
    File(p.join(tempDir.path, 'agent.turn.die')).writeAsStringSync('die');
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.error,
    );

    // The parked request is gone: a stale respondPermission is not-found and
    // cannot flip the dead session back to running.
    await expectLater(
      engine.respondPermission(session.id, request.request.requestId, 'allow'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound)),
    );
    expect(
      store.getSession(session.id)!.status,
      SessionStatus.error,
      reason: 'a stale respondPermission must not revive the session',
    );

    // Recover on this same daemon, preserving the failed turn and session id.
    final String? providerSessionId = store.providerSessionIdOf(session.id);
    final permission = waitForPermissionRequest();
    await engine.sendMessage(session.id, 'continue after the crash');
    final recovered = await permission;
    await engine.respondPermission(
      session.id,
      recovered.request.requestId,
      'allow',
    );
    await waitFor(
      () => store.getSession(session.id)!.status == SessionStatus.idle,
    );
    expect(store.providerSessionIdOf(session.id), providerSessionId);
    final history = store.listEvents(session.id).events;
    expect(history.whereType<UserMessageEvent>(), hasLength(2));
    expect(history.whereType<SessionErrorEvent>(), hasLength(1));
    expect(history.whereType<TurnCompleteEvent>(), hasLength(1));
  });

  test('createSession rejects cwd outside the project sandbox', () async {
    Session ok;
    // The project root itself is allowed (equality).
    ok = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      cwd: tempDir.path,
    );
    expect(ok.cwd, tempDir.path);

    // A real subdirectory of the project is allowed.
    Directory(p.join(tempDir.path, 'sub')).createSync();
    ok = await engine.createSession(
      projectId: 'p1',
      providerId: 'fake',
      cwd: p.join(tempDir.path, 'sub'),
    );
    expect(ok.cwd, p.join(tempDir.path, 'sub'));

    // Absolute paths outside the project are invalid params.
    await expectLater(
      engine.createSession(projectId: 'p1', providerId: 'fake', cwd: '/'),
      throwsA(isA<DaemonError>().having((e) => e.code, 'code', -32602)),
      reason: 'a filesystem-root cwd voids the ACP fs sandbox',
    );
    if (Platform.isLinux || Platform.isMacOS) {
      final outside = await Directory.systemTemp.createTemp('sd_cwd_out_');
      addTearDown(() async {
        try {
          await outside.delete(recursive: true);
        } on Object {
          // Cleanup failure is not a test failure.
        }
      });
      await expectLater(
        engine.createSession(
          projectId: 'p1',
          providerId: 'fake',
          cwd: outside.path,
        ),
        throwsA(isA<DaemonError>().having((e) => e.code, 'code', -32602)),
      );
      // A symlink inside the project that points outside is an escape too.
      Link(p.join(tempDir.path, 'escape')).createSync(outside.path);
      await expectLater(
        engine.createSession(
          projectId: 'p1',
          providerId: 'fake',
          cwd: p.join(tempDir.path, 'escape'),
        ),
        throwsA(isA<DaemonError>().having((e) => e.code, 'code', -32602)),
      );
    }
  });

  group('worktree sessions', () {
    Future<String> runGit(String cwd, List<String> args) async {
      final result = await Process.run('git', args, workingDirectory: cwd);
      if (result.exitCode != 0) {
        throw StateError('git ${args.join(' ')} failed: ${result.stderr}');
      }
      return (result.stdout as String).trim();
    }

    /// Registers a git-backed project at `<tempDir>/repo`: a clone of a
    /// local bare "origin" (filesystem-only remote, no network) with one
    /// pushed commit. Returns the repo path and its origin/main tip hash.
    Future<({String repoPath, String originTip})> setupGitProject() async {
      final originDir = p.join(tempDir.path, 'origin.git');
      await runGit(tempDir.path, ['init', '--bare', '-b', 'main', originDir]);
      final repoPath = p.join(tempDir.path, 'repo');
      await runGit(tempDir.path, ['clone', originDir, repoPath]);
      await runGit(repoPath, ['config', 'user.email', 'test@example.com']);
      await runGit(repoPath, ['config', 'user.name', 'Test User']);
      File(p.join(repoPath, 'a.txt')).writeAsStringSync('v1\n');
      await runGit(repoPath, ['add', '-A']);
      await runGit(repoPath, ['commit', '-m', 'init']);
      await runGit(repoPath, ['push', '-u', 'origin', 'main']);
      final tip = await runGit(repoPath, ['rev-parse', 'origin/main']);
      store.insertProject(
        Project(
          id: 'gitp',
          name: 'Git Project',
          path: repoPath,
          addedAt: DateTime.now().toUtc(),
          lastActiveAt: DateTime.now().toUtc(),
        ),
      );
      return (repoPath: repoPath, originTip: tip);
    }

    test('native worktree preserves dirty files and session fields', () async {
      final repo = await setupGitProject();
      final SessionEngine gitEngine = SessionEngine(
        store: store, providers: fakeProviders(), git: GitService());
      addTearDown(gitEngine.dispose);
      final Session original = await gitEngine.createSession(
          projectId: 'gitp', providerId: 'fake', title: 'Keep my title');
      await gitEngine.pin(original.id, true);
      File(p.join(repo.repoPath, 'a.txt')).writeAsStringSync('dirty');
      final Session updated = await gitEngine.newWorktree(original.id, 'feature');
      expect(updated.cwd, isNot(original.cwd));
      expect(updated.baseBranch, 'main');
      expect(updated.title, 'Keep my title');
      expect(updated.pinned, isTrue);
      expect(store.getSession(original.id)!.cwd, updated.cwd);
      expect(File(p.join(repo.repoPath, 'a.txt')).readAsStringSync(), 'dirty');
      expect(File(p.join(updated.cwd, 'a.txt')).readAsStringSync(), 'v1\n');
      expect(await runGit(updated.cwd, ['rev-parse', 'HEAD']), repo.originTip);
      expect(await runGit(updated.cwd, ['branch', '--show-current']),
          startsWith('speeddial/feature-'));
      await expectLater(gitEngine.newWorktree(original.id, '../escape'),
          throwsA(isA<DaemonError>()));
      expect(store.getSession(original.id)!.cwd, updated.cwd);
    });

    test('completed EnterWorktree is adopted before turn completion', () async {
      final repo = await setupGitProject();
      final SessionEngine gitEngine = SessionEngine(
        store: store, providers: fakeProviders(), git: GitService());
      addTearDown(gitEngine.dispose);
      final Session session = await gitEngine.createSession(
          projectId: 'gitp', providerId: 'fake');
      final String target = p.join(repo.repoPath, '.claude', 'worktrees', 'one');
      await runGit(repo.repoPath, ['worktree', 'add', '-b', 'one', target]);
      final Future<Session> idle = gitEngine.sessionChanges.firstWhere(
          (Session value) => value.id == session.id &&
              value.completionRevision == 1);
      await gitEngine.sendMessage(session.id, 'enter-worktree:${jsonEncode({
        'output': 'Created worktree at “$target” on branch “one”',
        'readPath': p.join(target, 'a.txt'),
      })}');
      final Session updated = await idle.timeout(const Duration(seconds: 10));
      expect(updated.cwd, target);
      expect(updated.baseBranch, isNull);
      expect(store.getSession(session.id)!.cwd, target);
    });

    test('failed and foreign EnterWorktree receipts do not move the session', () async {
      final repo = await setupGitProject();
      final SessionEngine gitEngine = SessionEngine(
        store: store, providers: fakeProviders(), git: GitService());
      addTearDown(gitEngine.dispose);
      final Session session = await gitEngine.createSession(
          projectId: 'gitp', providerId: 'fake');
      final String foreign = p.join(tempDir.path, 'foreign');
      await runGit(tempDir.path, ['init', '-b', 'main', foreign]);
      final String target = p.join(tempDir.path, 'foreign-worktree');
      await runGit(foreign, ['fetch', repo.repoPath, 'main']);
      await runGit(foreign, ['worktree', 'add', '-b', 'other', target, 'FETCH_HEAD']);
      final List<SessionEvent> receipts = [];
      final sub = gitEngine.events.listen((event) => receipts.add(event.event));
      addTearDown(sub.cancel);
      int revision = 0;
      for (final String status in ['failed', 'completed']) {
        revision++;
        final int expected = revision;
        final Future<Session> idle = gitEngine.sessionChanges.firstWhere(
            (Session value) => value.completionRevision == expected);
        await gitEngine.sendMessage(session.id, 'enter-worktree:${jsonEncode({
          'status': status, 'output': {'worktreePath': target},
        })}');
        expect((await idle.timeout(const Duration(seconds: 10))).cwd, repo.repoPath);
        await waitFor(() => !gitEngine.hasActiveSessions);
      }
      expect(receipts.whereType<SessionErrorEvent>().single.message,
          contains('different repository'));
    });

    test('createSession with baseBranch runs the agent in a worktree off '
        'origin/<base>', () async {
      final git = await setupGitProject();
      final gitEngine = SessionEngine(
        store: store,
        providers: fakeProviders(),
        git: GitService(),
      );
      try {
        final session = await gitEngine.createSession(
          projectId: 'gitp',
          providerId: 'fake',
          title: 'Fix the login bug!',
          baseBranch: 'main',
        );

        final shortId = session.id.substring(0, 8);
        final worktreeDir = p.join(
          tempDir.path,
          '.speeddial-worktrees',
          'repo-$shortId',
        );
        expect(session.cwd, worktreeDir);
        expect(session.baseBranch, 'main');
        expect(Directory(worktreeDir).existsSync(), isTrue);
        // Branched off the remote tip, not the local checkout.
        expect(await runGit(worktreeDir, ['rev-parse', 'HEAD']), git.originTip);
        expect(
          await runGit(worktreeDir, ['branch', '--show-current']),
          'speeddial/fix-the-login-bug-$shortId',
        );
        // The persisted session carries the worktree cwd too.
        expect(store.getSession(session.id)!.cwd, worktreeDir);
        expect(store.getSession(session.id)!.baseBranch, 'main');
      } finally {
        await gitEngine.dispose();
      }
    });

    test('createSession bases the worktree on the local base branch when it '
        'is ahead of origin', () async {
      final git = await setupGitProject();
      // One unpushed local commit: local main is ahead of origin/main.
      File(p.join(git.repoPath, 'local.txt')).writeAsStringSync('local\n');
      await runGit(git.repoPath, ['add', '-A']);
      await runGit(git.repoPath, ['commit', '-m', 'local work']);
      final localTip = await runGit(git.repoPath, ['rev-parse', 'HEAD']);
      expect(localTip, isNot(git.originTip));

      final gitEngine = SessionEngine(
        store: store,
        providers: fakeProviders(),
        git: GitService(),
      );
      try {
        final session = await gitEngine.createSession(
          projectId: 'gitp',
          providerId: 'fake',
          baseBranch: 'main',
        );
        expect(await runGit(session.cwd, ['rev-parse', 'HEAD']), localTip);
        expect(
          File(p.join(session.cwd, 'local.txt')).existsSync(),
          isTrue,
          reason: 'the worktree must contain the unpushed local work',
        );
      } finally {
        await gitEngine.dispose();
      }
    });

    test('createSession rejects cwd combined with baseBranch', () async {
      final git = await setupGitProject();
      final gitEngine = SessionEngine(
        store: store,
        providers: fakeProviders(),
        git: GitService(),
      );
      try {
        await expectLater(
          gitEngine.createSession(
            projectId: 'gitp',
            providerId: 'fake',
            cwd: git.repoPath,
            baseBranch: 'main',
          ),
          throwsA(isA<DaemonError>().having((e) => e.code, 'code', -32602)),
        );
        expect(
          Directory(p.join(tempDir.path, '.speeddial-worktrees')).existsSync(),
          isFalse,
          reason: 'rejection must happen before any git work',
        );
      } finally {
        await gitEngine.dispose();
      }
    });

    test(
      'createSession removes the worktree when the agent fails to start',
      () async {
        await setupGitProject();
        final failing = ProviderRegistry(
          configOverrides: <String, Object?>{
            'providers': <String, Object?>{
              'bad': <String, Object?>{
                'name': 'Bad Agent',
                // Starts and exits immediately without answering initialize.
                'command': <String>[Platform.resolvedExecutable, '--version'],
              },
            },
          },
        );
        final gitEngine = SessionEngine(
          store: store,
          providers: failing,
          git: GitService(),
        );
        try {
          await expectLater(
            gitEngine.createSession(
              projectId: 'gitp',
              providerId: 'bad',
              baseBranch: 'main',
            ),
            throwsA(
              isA<DaemonError>().having(
                (e) => e.code,
                'code',
                kErrAgentProcess,
              ),
            ),
          );
          final listed = await runGit(p.join(tempDir.path, 'repo'), [
            'worktree',
            'list',
            '--porcelain',
          ]);
          expect(
            listed,
            isNot(contains('.speeddial-worktrees')),
            reason:
                'the worktree of a session that never started is rolled back',
          );
        } finally {
          await gitEngine.dispose();
        }
      },
    );

    test(
      'createSession with baseBranch requires a git-enabled engine',
      () async {
        await setupGitProject();
        await expectLater(
          engine.createSession(
            projectId: 'gitp',
            providerId: 'fake',
            baseBranch: 'main',
          ),
          throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrGit)),
        );
      },
    );
  });

  test('a gh pr create receipt claims its pull request for the session',
      () async {
    final Session session =
        await engine.createSession(projectId: 'p1', providerId: 'fake');
    for (final (int revision, Map<String, Object?> receipt) in [
      (1, <String, Object?>{
        'id': 'view',
        'rawInput': {'command': 'gh pr view 7'},
        'output': 'https://github.com/org/repo/pull/7',
      }),
      (2, <String, Object?>{
        'id': 'create',
        'rawInput': {'command': 'git push -u origin HEAD && gh pr create --fill'},
        'output': 'remote:   https://github.com/org/repo/pull/new/feature\n'
            'https://github.com/org/repo/pull/42\n',
      }),
    ]) {
      final Future<Session> idle = engine.sessionChanges.firstWhere(
          (Session value) =>
              value.id == session.id && value.completionRevision == revision);
      await engine.sendMessage(
          session.id, 'tool-receipt:${jsonEncode(receipt)}');
      await idle.timeout(const Duration(seconds: 10));
      await waitFor(() => !engine.hasActiveSessions);
    }
    expect(store.pullRequestClaims('p1'), <String, List<String>>{
      session.id: <String>['https://github.com/org/repo/pull/42'],
    });
  });

  group('message queue', () {
    late StreamSubscription<SessionQueue> queueSub;
    final List<SessionQueue> queues = <SessionQueue>[];

    setUp(() {
      queues.clear();
      queueSub = engine.queueChanges.listen(queues.add);
    });

    tearDown(() => queueSub.cancel());

    List<String> userTexts() => <String>[
      for (final tuple in events)
        if (tuple.event case final UserMessageEvent event) event.text,
    ];

    int turnCompletions() =>
        events.where((tuple) => tuple.event is TurnCompleteEvent).length;

    void release() =>
        File(p.join(tempDir.path, 'agent.release')).writeAsStringSync('go');

    test('a send without queue still conflicts with a running turn', () async {
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'hold');
      await expectLater(
        engine.sendMessage(session.id, 'later'),
        throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrConflict)),
      );
      expect(engine.queueOf(session.id).messages, isEmpty);
      release();
      await waitFor(() => !engine.hasActiveSessions);
    });

    test('queued messages run as their own turns, in order', () async {
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      expect(await engine.sendMessage(session.id, 'hold', queue: true), isNull);
      final QueuedMessage? first = await engine.sendMessage(
        session.id,
        'hold',
        queue: true,
      );
      final QueuedMessage? second = await engine.sendMessage(
        session.id,
        'weird',
        queue: true,
      );
      expect(first, isNotNull);
      expect(second, isNotNull);
      expect(engine.queueOf(session.id).messages.map((m) => m.id), <String>[
        first!.id,
        second!.id,
      ]);
      expect(queues.last.messages, hasLength(2));
      expect(userTexts(), <String>['hold']);

      release();
      await waitFor(() => userTexts().length == 2);
      // The first queued message is now the running turn.
      expect(engine.queueOf(session.id).messages.map((m) => m.id), <String>[
        second.id,
      ]);
      expect(store.getSession(session.id)!.status, SessionStatus.running);

      release();
      await waitFor(() => turnCompletions() == 3 && !engine.hasActiveSessions);
      expect(userTexts(), <String>['hold', 'hold', 'weird']);
      expect(engine.queueOf(session.id).messages, isEmpty);
      expect(queues.last.messages, isEmpty);
      expect(store.getSession(session.id)!.status, SessionStatus.idle);
    });

    test('cancel pauses the queue until a queued message is sent', () async {
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'cancel', queue: true);
      final QueuedMessage? a = await engine.sendMessage(
        session.id,
        'weird',
        queue: true,
      );
      final QueuedMessage? b = await engine.sendMessage(
        session.id,
        'weird',
        queue: true,
      );
      await engine.cancel(session.id);
      await waitFor(() => !engine.hasActiveSessions);
      final SessionQueue paused = engine.queueOf(session.id);
      expect(paused.paused, isTrue);
      expect(paused.messages.map((m) => m.id), <String>[a!.id, b!.id]);
      expect(userTexts(), <String>['cancel']);

      // Delivering one by hand resumes the rest.
      expect(await engine.sendQueued(session.id, b.id), isFalse);
      await waitFor(() => turnCompletions() == 3 && !engine.hasActiveSessions);
      expect(userTexts(), <String>['cancel', 'weird', 'weird']);
      expect(engine.queueOf(session.id).messages, isEmpty);
    });

    test('a send while the queue is paused starts right away', () async {
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'cancel');
      await engine.sendMessage(session.id, 'weird', queue: true);
      await engine.cancel(session.id);
      await waitFor(() => !engine.hasActiveSessions);
      expect(engine.queueOf(session.id).paused, isTrue);

      expect(await engine.sendMessage(session.id, 'hold', queue: true), isNull);
      expect(engine.queueOf(session.id).paused, isFalse);
      release();
      await waitFor(() => turnCompletions() == 3 && !engine.hasActiveSessions);
      expect(userTexts(), <String>['cancel', 'hold', 'weird']);
    });

    test('unqueue removes a message and returns it', () async {
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'hold');
      final QueuedMessage? queued = await engine.sendMessage(
        session.id,
        'never mind',
        queue: true,
        attachments: const <OutgoingAttachment>[
          OutgoingAttachment(name: 'a.txt', mimeType: 'text/plain', data: 'aGk='),
        ],
      );
      final QueuedMessage removed = engine.unqueue(session.id, queued!.id);
      expect(removed.text, 'never mind');
      expect(removed.attachments.single.name, 'a.txt');
      // The payload stays readable so a client can restore the draft.
      expect(
        store.getAttachment(session.id, removed.attachments.single.id)?.data,
        'aGk=',
      );
      expect(engine.queueOf(session.id).messages, isEmpty);
      expect(
        () => engine.unqueue(session.id, queued.id),
        throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrNotFound)),
      );
      release();
      await waitFor(() => turnCompletions() == 1 && !engine.hasActiveSessions);
      expect(userTexts(), <String>['hold']);
    });

    test('steers a queued message into the running turn', () async {
      File(p.join(tempDir.path, 'agent.steering')).writeAsStringSync('');
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'hold');
      final QueuedMessage? queued = await engine.sendMessage(
        session.id,
        'go left',
        queue: true,
      );
      expect(engine.queueOf(session.id).canSteer, isTrue);

      expect(await engine.sendQueued(session.id, queued!.id), isTrue);
      expect(engine.queueOf(session.id).messages, isEmpty);
      expect(userTexts(), <String>['hold', 'go left']);
      expect(
        File(p.join(tempDir.path, 'agent.steered')).readAsStringSync(),
        'go left\n',
      );
      // Still one turn, which ends normally.
      expect(store.getSession(session.id)!.status, SessionStatus.running);
      release();
      await waitFor(() => turnCompletions() == 1 && !engine.hasActiveSessions);
      expect(userTexts(), <String>['hold', 'go left']);
    });

    test('cannot steer when the agent does not support it', () async {
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'hold');
      final QueuedMessage? queued = await engine.sendMessage(
        session.id,
        'weird',
        queue: true,
      );
      expect(engine.queueOf(session.id).canSteer, isFalse);
      await expectLater(
        engine.sendQueued(session.id, queued!.id),
        throwsA(isA<DaemonError>().having((e) => e.code, 'code', kErrConflict)),
      );
      expect(engine.queueOf(session.id).messages, hasLength(1));
      release();
      await waitFor(() => turnCompletions() == 2 && !engine.hasActiveSessions);
      expect(userTexts(), <String>['hold', 'weird']);
    });
  });
}
