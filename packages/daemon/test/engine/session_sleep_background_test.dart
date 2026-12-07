@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:speeddial_daemon/src/client.dart';
import 'package:speeddial_daemon/src/daemon_config.dart';
import 'package:speeddial_daemon/src/engine/session_engine.dart';
import 'package:speeddial_daemon/src/providers/provider_registry.dart';
import 'package:speeddial_daemon/src/server/ws_server.dart';
import 'package:speeddial_daemon/src/store/daemon_store.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

String _resolveFixture() => <String>[
  p.join(Directory.current.path, 'test', 'fixtures', 'fake_acp_agent.dart'),
  p.join(
    Directory.current.path,
    'packages',
    'daemon',
    'test',
    'fixtures',
    'fake_acp_agent.dart',
  ),
].firstWhere((String path) => File(path).existsSync());

ProviderRegistry _fakeProviders() => ProviderRegistry(
  configOverrides: <String, Object?>{
    'providers': <String, Object?>{
      'fake': <String, Object?>{
        'name': 'Fake Agent',
        'command': <String>[Platform.resolvedExecutable, _resolveFixture()],
      },
    },
  },
);

Future<void> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final DateTime deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition did not become true within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  late Directory tempDir;
  late DaemonStore store;
  late SessionEngine engine;
  late Project project;
  late List<Session> updates;
  late StreamSubscription<Session> updatesSub;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('sd_sleep_bg_');
    File(p.join(tempDir.path, 'example.txt')).writeAsStringSync('hello');
    store = DaemonStore(':memory:');
    engine = SessionEngine(
      store: store,
      providers: _fakeProviders(),
      autoSleepAfter: const Duration(minutes: 30),
      backgroundTurnSettleDuration: const Duration(milliseconds: 200),
    );
    project = Project(
      id: 'p1',
      name: 'Proj',
      path: tempDir.path,
      addedAt: DateTime.now().toUtc(),
      lastActiveAt: DateTime.now().toUtc(),
    );
    store.insertProject(project);
    updates = <Session>[];
    updatesSub = engine.sessionChanges.listen(updates.add);
  });

  tearDown(() async {
    await updatesSub.cancel();
    await engine.dispose();
    store.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('sleepSession stops live agent and wakeSession resumes it', () async {
    final Session created = await engine.createSession(
      projectId: project.id,
      providerId: 'fake',
    );
    expect(created.asleep, isFalse);
    expect(created.canSleep, isTrue);
    expect(created.waking, isFalse);

    final Session slept = await engine.sleepSession(created.id);
    expect(slept.asleep, isTrue);
    expect(slept.canSleep, isFalse);
    expect(slept.waking, isFalse);

    // Sleeping an already asleep session is idempotent.
    final Session sleptAgain = await engine.sleepSession(created.id);
    expect(sleptAgain.asleep, isTrue);

    // Listing commands on a sleeping session does not wake it.
    expect(await engine.availableCommands(created.id), isEmpty);
    expect(engine.decorateSession(store.getSession(created.id)!).asleep, isTrue);

    updates.clear();
    final Session woke = await engine.wakeSession(created.id);
    expect(woke.asleep, isFalse);
    expect(woke.waking, isFalse);
    expect(woke.canSleep, isTrue);
    expect(updates.any((Session s) => s.waking), isTrue);

    // Waking an already awake session is idempotent.
    final Session wokeAgain = await engine.wakeSession(created.id);
    expect(wokeAgain.asleep, isFalse);
  });

  test('non-resumable agents cannot sleep manually or automatically', () async {
    File(p.join(tempDir.path, 'agent.no_load_session')).writeAsStringSync('1');
    final Session created = await engine.createSession(
      projectId: project.id,
      providerId: 'fake',
    );
    expect(created.canSleep, isFalse);
    expect(created.asleep, isFalse);

    await expectLater(
      engine.sleepSession(created.id),
      throwsA(
        isA<DaemonError>().having(
          (DaemonError e) => e.code,
          'code',
          kErrConflict,
        ),
      ),
    );
    expect(
      await engine.sleepInactiveSessions(
        now: DateTime.now().toUtc().add(const Duration(hours: 2)),
      ),
      0,
    );
    expect(
      engine.decorateSession(store.getSession(created.id)!).asleep,
      isFalse,
    );
  });

  test('sleepInactiveSessions sleeps idle pinned sessions and respects 0', () async {
    final Session created = await engine.createSession(
      projectId: project.id,
      providerId: 'fake',
    );
    await engine.pin(created.id, true);

    // Not idle long enough yet.
    expect(await engine.sleepInactiveSessions(now: DateTime.now().toUtc()), 0);

    // Disabled when autoSleepMinutes == 0.
    engine.setAutoSleepMinutes(0);
    expect(
      await engine.sleepInactiveSessions(
        now: DateTime.now().toUtc().add(const Duration(hours: 2)),
      ),
      0,
    );

    // Re-enabled: puts even pinned idle sessions to sleep.
    engine.setAutoSleepMinutes(15);
    expect(
      await engine.sleepInactiveSessions(
        now: DateTime.now().toUtc().add(const Duration(minutes: 20)),
      ),
      1,
    );
    final Session decorated = engine.decorateSession(
      store.getSession(created.id)!,
    );
    expect(decorated.asleep, isTrue);
    expect(decorated.pinned, isTrue);
  });

  test('archiving stops idle live agent and restoring keeps it asleep', () async {
    final Session created = await engine.createSession(
      projectId: project.id,
      providerId: 'fake',
    );
    expect(created.asleep, isFalse);

    final Session archived = await engine.archive(created.id, true);
    expect(archived.archived, isTrue);
    expect(archived.asleep, isTrue);
    expect(archived.canSleep, isFalse);

    final Session restored = await engine.archive(created.id, false);
    expect(restored.archived, isFalse);
    expect(restored.asleep, isTrue);
    expect(restored.canSleep, isFalse);
  });

  test(
    'background tool task sets backgroundTasks, blocks auto-sleep, and clears on completion',
    () async {
      final Session created = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.sendMessage(created.id, 'bg-task');
      await _waitFor(() {
        final Session s = engine.decorateSession(store.getSession(created.id)!);
        return s.status == SessionStatus.idle && s.isInBackground;
      });
      final Session inBg = engine.decorateSession(store.getSession(created.id)!);
      expect(inBg.isInBackground, isTrue);
      expect(inBg.backgroundTasks, <String>['Watch test suite']);
      expect(engine.hasActiveSessions, isTrue);

      // Auto-sleep must NOT kill running background work.
      expect(
        await engine.sleepInactiveSessions(
          now: DateTime.now().toUtc().add(const Duration(hours: 2)),
        ),
        0,
      );

      // Complete the background task and verify it clears.
      File(p.join(tempDir.path, 'agent.bg.done')).writeAsStringSync('1');
      await _waitFor(() {
        final Session s = engine.decorateSession(store.getSession(created.id)!);
        return !s.isInBackground;
      });
      final Session settled = engine.decorateSession(
        store.getSession(created.id)!,
      );
      expect(settled.backgroundTasks, isEmpty);
      expect(engine.hasActiveSessions, isFalse);
    },
  );

  test('between-turn background output marks session in background then settles', () async {
    final Session created = await engine.createSession(
      projectId: project.id,
      providerId: 'fake',
    );
    await engine.sendMessage(created.id, 'wake-late');
    await _waitFor(() {
      final Session s = engine.decorateSession(store.getSession(created.id)!);
      return s.isInBackground;
    });
    expect(
      engine.decorateSession(store.getSession(created.id)!).backgroundTasks,
      isNotEmpty,
    );
    await _waitFor(() {
      final Session s = engine.decorateSession(store.getSession(created.id)!);
      return !s.isInBackground;
    });
  });

  test('DaemonConfig validates autoSleepMinutes', () {
    expect(DaemonConfig.fromJson(const <String, Object?>{}).autoSleepMinutes, 30);
    expect(
      DaemonConfig.fromJson(const <String, Object?>{'autoSleepMinutes': 0})
          .autoSleepMinutes,
      0,
    );
    expect(
      DaemonConfig.fromJson(const <String, Object?>{'autoSleepMinutes': 60})
          .autoSleepAfter,
      const Duration(hours: 1),
    );
    expect(
      () => DaemonConfig.fromJson(
        const <String, Object?>{'autoSleepMinutes': -1},
      ),
      throwsFormatException,
    );
  });

  test('ws_server exposes daemon.settings, daemon.updateSettings, sleep, and wake', () async {
    final SpeedDialServer server = await SpeedDialServer.bind(
      host: '127.0.0.1',
      port: 0,
      engine: engine,
      store: store,
      providers: _fakeProviders(),
    );
    addTearDown(server.close);
    final DaemonClient client = await DaemonClient.connect(
      'ws://127.0.0.1:${server.port}$kWsPath',
    );
    addTearDown(client.close);

    final DaemonSettings initial = await client.daemonSettings();
    expect(initial.autoSleepMinutes, 30);

    final List<RpcNotification> notifications = <RpcNotification>[];
    final StreamSubscription<RpcNotification> notifSub =
        client.notifications.listen(notifications.add);
    addTearDown(notifSub.cancel);

    final DaemonSettings updated = await client.updateDaemonSettings(
      autoSleepMinutes: 45,
    );
    expect(updated.autoSleepMinutes, 45);
    expect(store.getAutoSleepMinutes(), 45);
    expect(engine.autoSleepMinutes, 45);
    await _waitFor(
      () => notifications.any((RpcNotification n) => n.method == 'daemon.settingsUpdated'),
    );

    final Session session = await client.createSession(
      projectId: project.id,
      providerId: 'fake',
    );
    await _waitFor(() => !store.getSession(session.id)!.preparing);

    final Session slept = await client.sleepSession(session.id);
    expect(slept.asleep, isTrue);

    final List<Session> listed = await client.listSessions(
      projectId: project.id,
    );
    expect(listed.single.asleep, isTrue);

    final Session woke = await client.wakeSession(session.id);
    expect(woke.asleep, isFalse);
    expect(woke.canSleep, isTrue);
  });
}
