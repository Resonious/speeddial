import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:speeddial_daemon/src/engine/session_engine.dart';
import 'package:speeddial_daemon/src/notifications/push_notifier.dart';
import 'package:speeddial_daemon/src/providers/provider_registry.dart';
import 'package:speeddial_daemon/src/server/ws_server.dart';
import 'package:speeddial_daemon/src/store/daemon_store.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

Session _session({String title = 'Fix login'}) {
  final DateTime now = DateTime.utc(2026, 12, 14);
  return Session(
    id: 'sess-1',
    projectId: 'proj-1',
    providerId: 'fake',
    title: title,
    status: SessionStatus.idle,
    model: null,
    cwd: '/tmp/project',
    baseBranch: null,
    yolo: false,
    archived: false,
    createdAt: now,
    updatedAt: now,
  );
}

Buddy _buddy({String name = 'Chef', String? color}) {
  final DateTime now = DateTime.utc(2026, 12, 14);
  return Buddy(
    id: 'buddy-1',
    name: name,
    persona: '',
    color: color,
    providerId: 'fake',
    heartbeatMinutes: 60,
    sessionIdleMinutes: 30,
    maxContextTokens: 100000,
    maxSessionTurns: 20,
    autoApproveWatchers: false,
    paused: false,
    status: BuddyStatus.idle,
    dbPath: '/tmp/buddy.db',
    unreadCount: 1,
    pendingWatcherApprovals: 0,
    activeWatcherCount: 0,
    memoCount: 0,
    createdAt: now,
    updatedAt: now,
  );
}

void main() {
  group('PushNotifier', () {
    late HttpServer relay;
    late List<Map<String, Object?>> received;
    late Map<String, ({int status, Map<String, Object?> body})> responsesByToken;
    late DaemonStore store;
    late PushNotifier notifier;

    setUp(() async {
      received = <Map<String, Object?>>[];
      responsesByToken = <String, ({int status, Map<String, Object?> body})>{};
      relay = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      relay.listen((HttpRequest req) async {
        final String text = await utf8.decoder.bind(req).join();
        final Map<String, Object?> json =
            (jsonDecode(text) as Map).cast<String, Object?>();
        received.add(json);
        final String token = json['token']! as String;
        final ({int status, Map<String, Object?> body}) reply =
            responsesByToken[token] ??
            (status: 200, body: <String, Object?>{'ok': true, 'messageId': 'm1'});
        req.response.statusCode = reply.status;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(reply.body));
        await req.response.close();
      });

      store = DaemonStore(':memory:');
      notifier = PushNotifier(
        store: store,
        relayUrl: Uri.parse('http://127.0.0.1:${relay.port}/api/push/send'),
        log: (_) {},
      );
    });

    tearDown(() async {
      await notifier.drain();
      store.dispose();
      await relay.close(force: true);
    });

    test('delivers turn_complete, permission_request, session_error, and buddy_reply', () async {
      store.upsertPushDevice(
        id: 'pixel-9',
        platform: PushPlatform.fcm,
        token: 'fcm_token_valid_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        name: 'Google Pixel 9',
      );

      await notifier.publishTurnComplete(_session(), 'All green!');
      await notifier.publishPermissionRequest(
        _session(),
        const PermissionRequest(
          requestId: 'r1',
          toolCallId: 't1',
          title: 'Run tests',
          options: <PermissionOption>[
            PermissionOption(
              optionId: 'opt-allow',
              name: 'Allow once',
              kind: PermissionKind.allowOnce,
            ),
            PermissionOption(
              optionId: 'opt-reject',
              name: 'Reject once',
              kind: PermissionKind.rejectOnce,
            ),
          ],
        ),
      );
      await notifier.publishPermissionRequest(
        _session(),
        const PermissionRequest(
          requestId: 'r2',
          toolCallId: null,
          title: 'Clarify',
          options: <PermissionOption>[],
          questions: <UserQuestion>[
            UserQuestion(
              header: 'Deploy',
              question: 'Deploy to staging?',
              options: <UserQuestionOption>[],
            ),
          ],
        ),
      );
      await notifier.publishTurnError(_session(), 'Process exited with code 1');
      await notifier.publishBuddyReply(
        _buddy(color: '#3B82F6'),
        'CI just went red.',
      );
      await notifier.publishBuddyError(
        _buddy(color: '#3B82F6'),
        'Buddy agent crashed',
      );
      await notifier.publishBuddyReply(_buddy(), 'Default ember reply.');

      expect(received, hasLength(7));
      expect(received[0]['event'], 'turn_complete');
      expect(received[0]['sessionId'], 'sess-1');
      expect(received[0]['projectId'], 'proj-1');
      expect(received[0]['body'], 'All green!');

      expect(received[1]['event'], 'permission_request');
      expect(received[1]['body'], 'Approval needed: Run tests');
      expect(received[1]['requestId'], 'r1');
      expect(received[1]['allowOptionId'], 'opt-allow');
      expect(received[1]['rejectOptionId'], 'opt-reject');

      expect(received[2]['event'], 'permission_request');
      expect(received[2]['body'], 'Question: Deploy to staging?');

      expect(received[3]['event'], 'session_error');
      expect(received[3]['body'], 'Process exited with code 1');

      expect(received[4]['event'], 'buddy_reply');
      expect(received[4]['buddyId'], 'buddy-1');
      expect(received[4]['buddyColor'], '#3B82F6');
      expect(received[4]['title'], 'Chef');

      expect(received[5]['event'], 'session_error');
      expect(received[5]['buddyId'], 'buddy-1');
      expect(received[5]['buddyColor'], '#3B82F6');
      expect(received[5]['title'], 'Chef');
      expect(received[5]['body'], 'Buddy agent crashed');

      expect(received[6]['event'], 'buddy_reply');
      expect(received[6]['buddyId'], 'buddy-1');
      expect(received[6].containsKey('buddyColor'), isFalse);
    });

    test('respects mobilePushEnabled setting but still allows sendTest', () async {
      store.upsertPushDevice(
        id: 'pixel-9',
        platform: PushPlatform.fcm,
        token: 'fcm_token_valid_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      );
      store.setMobilePushEnabled(false);

      await notifier.publishTurnComplete(_session(), 'Should be suppressed');
      expect(received, isEmpty);

      final PushTestResult testResult = await notifier.sendTest();
      expect(testResult.sent, 1);
      expect(testResult.failed, 0);
      expect(testResult.removed, 0);
      expect(received, hasLength(1));
      expect(received.single['event'], 'test');
    });

    test('automatically prunes stale devices on HTTP 410 UNREGISTERED', () async {
      store.upsertPushDevice(
        id: 'alive',
        platform: PushPlatform.fcm,
        token: 'fcm_token_alive_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      );
      store.upsertPushDevice(
        id: 'stale',
        platform: PushPlatform.fcm,
        token: 'fcm_token_stale_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      );
      responsesByToken['fcm_token_stale_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'] = (
        status: 410,
        body: <String, Object?>{'ok': false, 'error': 'UNREGISTERED'},
      );

      final List<List<PushDevice>> updates = <List<PushDevice>>[];
      notifier.onDevicesChanged = updates.add;

      final PushTestResult result = await notifier.sendTest();
      expect(result.sent, 1);
      expect(result.failed, 1);
      expect(result.removed, 1);
      expect(store.listPushDevices().map((d) => d.id), <String>['alive']);
      expect(updates, hasLength(1));
      expect(updates.single.map((d) => d.id), <String>['alive']);
    });
  });

  group('SpeedDialServer push RPCs & settings', () {
    late HttpServer relay;
    late DaemonStore store;
    late SessionEngine engine;
    late SpeedDialServer server;
    late WebSocket socket;
    late RpcPeer peer;

    late StreamController<Object?> incoming;
    late StreamSubscription<Object?> socketSub;
    late List<RpcNotification> notifications;
    late StreamSubscription<RpcNotification> notificationsSub;

    setUp(() async {
      relay = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      relay.listen((HttpRequest req) async {
        await utf8.decoder.bind(req).join();
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(<String, Object?>{'ok': true}));
        await req.response.close();
      });
      store = DaemonStore(':memory:');
      final ProviderRegistry providers = ProviderRegistry(
        configOverrides: const <String, Object?>{},
        modelsProbe: (_) async => const <String>[],
      );
      final PushNotifier pushNotifier = PushNotifier(
        store: store,
        relayUrl: Uri.parse('http://127.0.0.1:${relay.port}/api/push/send'),
        log: (_) {},
      );
      engine = SessionEngine(store: store, providers: providers);
      server = await SpeedDialServer.bind(
        host: '127.0.0.1',
        port: 0,
        engine: engine,
        store: store,
        providers: providers,
        pushNotifier: pushNotifier,
      );
      socket = await WebSocket.connect('ws://127.0.0.1:${server.port}/ws');
      incoming = StreamController<Object?>(sync: true);
      peer = RpcPeer(
        send: (Object? msg) => socket.add(jsonEncode(msg)),
        incoming: incoming.stream,
      );
      notifications = <RpcNotification>[];
      notificationsSub = peer.notifications.listen(notifications.add);
      socketSub = socket.listen((Object? frame) {
        if (frame is String) incoming.add(jsonDecode(frame));
      });
    });

    tearDown(() async {
      await notificationsSub.cancel();
      await socketSub.cancel();
      await incoming.close();
      peer.close();
      await socket.close();
      await server.close();
      await engine.dispose();
      store.dispose();
      await relay.close(force: true);
    });

    test('registers, lists without token, tests, toggles setting, and unregisters', () async {
      final Map<String, Object?> initialSettings =
          (await peer.call('daemon.settings'))! as Map<String, Object?>;
      expect(
        DaemonSettings.fromJson(
          initialSettings['settings']! as Map<String, Object?>,
        ).mobilePushEnabled,
        isTrue,
      );

      final Map<String, Object?> updatedSettings =
          (await peer.call(
                'daemon.updateSettings',
                <String, Object?>{'mobilePushEnabled': false},
              ))!
              as Map<String, Object?>;
      expect(
        DaemonSettings.fromJson(
          updatedSettings['settings']! as Map<String, Object?>,
        ).mobilePushEnabled,
        isFalse,
      );

      final Map<String, Object?> reg =
          (await peer.call('push.register', <String, Object?>{
                'deviceId': 'dev-android-1',
                'platform': 'fcm',
                'token': 'secret_fcm_token_0123456789abcdefghijklmnopqrstuvwxyz',
                'name': 'Pixel 9',
              }))!
              as Map<String, Object?>;
      final Map<String, Object?> deviceJson =
          reg['device']! as Map<String, Object?>;
      expect(deviceJson['id'], 'dev-android-1');
      expect(deviceJson['name'], 'Pixel 9');
      expect(deviceJson.containsKey('token'), isFalse);

      final Map<String, Object?> listed =
          (await peer.call('push.list'))! as Map<String, Object?>;
      final List<Object?> devices = listed['devices']! as List<Object?>;
      expect(devices, hasLength(1));
      expect((devices.single! as Map)['token'], isNull);

      final Map<String, Object?> testRes =
          (await peer.call('push.test'))! as Map<String, Object?>;
      expect(PushTestResult.fromJson(testRes).sent, 1);

      await peer.call('push.unregister', <String, Object?>{
        'deviceId': 'dev-android-1',
      });
      final Map<String, Object?> afterRemove =
          (await peer.call('push.list'))! as Map<String, Object?>;
      expect(afterRemove['devices'], isEmpty);

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        notifications.where((n) => n.method == 'daemon.settingsUpdated'),
        isNotEmpty,
      );
      expect(
        notifications.where((n) => n.method == 'push.devicesUpdated').length,
        greaterThanOrEqualTo(2),
      );
    });
  });

  group('SessionEngine permission and error notification hooks', () {
    late Directory tempDir;
    late DaemonStore store;
    late SessionEngine engine;
    late List<PermissionRequest> permissionNotices;
    late List<String> errorNotices;

    String resolveFixture() => File(
      <String>[
        'test/fixtures/fake_acp_agent.dart',
        'packages/daemon/test/fixtures/fake_acp_agent.dart',
      ].firstWhere((String path) => File(path).existsSync()),
    ).absolute.path;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('speeddial-push-eng-');
      store = DaemonStore(':memory:');
      permissionNotices = <PermissionRequest>[];
      errorNotices = <String>[];
      final ProviderRegistry providers = ProviderRegistry(
        configOverrides: <String, Object?>{
          'providers': <String, Object?>{
            'fake': <String, Object?>{
              'name': 'Fake Agent',
              'command': <String>[Platform.resolvedExecutable, resolveFixture()],
            },
          },
        },
        modelsProbe: (_) async => const <String>[],
      );
      engine = SessionEngine(
        store: store,
        providers: providers,
        onPermissionRequest: (Session session, PermissionRequest request) async {
          permissionNotices.add(request);
        },
        onTurnError: (Session session, String message) async {
          errorNotices.add(message);
        },
      );
    });

    tearDown(() async {
      await engine.dispose();
      store.dispose();
      await tempDir.delete(recursive: true);
    });

    test('notifies on parked permission requests and turn errors', () async {
      File('${tempDir.path}/example.txt').writeAsStringSync('hello');
      final DateTime now = DateTime.now().toUtc();
      final Project project = Project(
        id: 'proj-demo',
        name: 'Demo',
        path: tempDir.path,
        addedAt: now,
        lastActiveAt: now,
      );
      store.insertProject(project);
      final Session session = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
      );
      await engine.sendMessage(session.id, 'hello');
      final DateTime deadline = DateTime.now().add(const Duration(seconds: 10));
      while (permissionNotices.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(permissionNotices, hasLength(1));
      await engine.respondPermission(
        session.id,
        permissionNotices.single.requestId,
        permissionNotices.single.options.first.optionId,
      );
      while (engine.hasActiveSessions && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      // Yolo sessions auto-approve permissions and must not fire permission notifications.
      final Session yoloSession = await engine.createSession(
        projectId: project.id,
        providerId: 'fake',
        yolo: true,
      );
      await engine.sendMessage(yoloSession.id, 'hello');
      while (engine.hasActiveSessions && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(permissionNotices, hasLength(1));

      await engine.sendMessage(session.id, 'rpc-error');
      while (errorNotices.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(errorNotices, hasLength(1));
    });
  });
}
