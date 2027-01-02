import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:speeddial_app/src/api/local_history.dart';
import 'package:speeddial_app/src/api/ws_daemon_client.dart';
import 'package:speeddial_app/src/ui/chat/message_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speeddial_app/main.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/state/session_link_store.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

class _GatedDaemon extends FakeDaemonClient {
  Completer<void>? gate;
  Object? listError;
  @override
  Future<List<Session>> listSessions({
    String? projectId,
    bool includeArchived = false,
  }) async {
    await gate?.future;
    if (listError != null) throw listError!;
    return super.listSessions(
      projectId: projectId,
      includeArchived: includeArchived,
    );
  }
}

class _FailingChannel implements DaemonFrameChannel {
  _FailingChannel(Object error) : ready = Future<void>.error(error) {
    // Prevent unhandled-error noise when the consumer races/ignores `ready`.
    unawaited(ready.catchError((Object _) {}));
  }

  @override
  final Future<void> ready;

  final StreamController<Object?> _incoming = StreamController<Object?>();

  @override
  Stream<Object?> get stream => _incoming.stream;

  @override
  void add(Object? data) {}

  @override
  Future<void> close() async {
    if (!_incoming.isClosed) await _incoming.close();
  }
}

class _ScriptedRpcChannel implements DaemonFrameChannel {
  _ScriptedRpcChannel(this._onRequest);

  final Future<void> Function(
    Map<String, Object?> request,
    _ScriptedRpcChannel channel,
  )
  _onRequest;

  final StreamController<Object?> _incoming = StreamController<Object?>();

  @override
  Future<void> get ready => Future<void>.value();

  @override
  Stream<Object?> get stream => _incoming.stream;

  @override
  void add(Object? data) {
    if (data is! String) return;
    final Map<String, Object?> decoded = Map<String, Object?>.from(
      jsonDecode(data) as Map,
    );
    unawaited(_onRequest(decoded, this));
  }

  void sendResult(Object? id, Object? result) {
    if (_incoming.isClosed) return;
    _incoming.add(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'id': id,
        'result': result,
      }),
    );
  }

  void sendError(Object? id, int code, String message) {
    if (_incoming.isClosed) return;
    _incoming.add(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'id': id,
        'error': <String, Object?>{'code': code, 'message': message},
      }),
    );
  }

  void drop() {
    if (!_incoming.isClosed) unawaited(_incoming.close());
  }

  @override
  Future<void> close() async {
    if (!_incoming.isClosed) await _incoming.close();
  }
}

void main() {
  late AppData data;
  late _GatedDaemon first;
  late FakeDaemonClient second;
  late Session target;
  late SessionLinkStore links;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    first = _GatedDaemon();
    second = FakeDaemonClient();
    data = AppData()
      ..registerClient('first', first)
      ..registerClient('second', second);
    await data.connections.addEndpoint(
      id: 'first',
      name: 'First',
      url: 'fake://first',
      token: 'saved-secret',
    );
    await data.connections.addEndpoint(
      id: 'second',
      name: 'Second',
      url: 'fake://second',
      token: '',
    );
    target = await second.createSession(
      projectId: 'proj-demo',
      providerId: 'omp',
      title: 'Notification target',
    );
    links = SessionLinkStore(data);
  });
  tearDown(() {
    links.dispose();
    data.dispose();
  });

  SessionLink linkFor(Session session) =>
      SessionLink(sessionId: session.id, projectId: session.projectId);

  test(
    'finds a session on the right saved daemon with an initially empty cache',
    () async {
      expect(data.sessions.byId(target.id), isNull);
      expect(await links.open(linkFor(target)), isTrue);
      expect(data.selection.selectedDaemonId, 'second');
      expect(data.selection.selectedProjectId, target.projectId);
      expect(data.selection.selectedSessionId, target.id);
      expect(data.connections.endpoints, hasLength(2));
      expect(data.connections.endpoints.first.token, 'saved-secret');
    },
  );

  test('an unrelated unreachable daemon does not prevent navigation', () async {
    first.listError = StateError('offline');
    expect(await links.open(linkFor(target)), isTrue);
    expect(data.selection.selectedDaemonId, 'second');
    expect(links.lastError, isNull);
  });

  test(
    'ambiguous daemon-scoped session IDs are reported without selecting one',
    () async {
      final Session duplicate = await first.createSession(
        projectId: target.projectId,
        providerId: 'omp',
        title: 'Duplicate',
      );
      expect(duplicate.id, target.id);
      await expectLater(
        links.open(linkFor(target)),
        throwsA(
          isA<SessionLinkException>().having(
            (e) => e.message,
            'message',
            contains('multiple daemons'),
          ),
        ),
      );
      expect(links.lastError, isA<SessionLinkException>());
      expect(data.selection.selectedSessionId, isNull);
    },
  );

  test(
    'missing sessions report and retain errors without changing selection',
    () async {
      data.selection.selectDaemon('first');
      await expectLater(
        links.open(
          const SessionLink(sessionId: 'missing', projectId: 'proj-demo'),
        ),
        throwsA(isA<SessionLinkException>()),
      );
      expect(links.lastError, isA<SessionLinkException>());
      expect(data.selection.selectedDaemonId, 'first');
      expect(data.selection.selectedSessionId, isNull);
    },
  );

  test('the latest link wins when an earlier lookup finishes late', () async {
    final Completer<void> gate = Completer<void>();
    first.gate = gate;
    final Future<bool> old = links.open(linkFor(target));
    first.gate = null;
    final Session newer = await second.createSession(
      projectId: 'proj-demo',
      providerId: 'omp',
      title: 'Newer target',
    );
    expect(await links.open(linkFor(newer)), isTrue);
    gate.complete();
    expect(await old, isFalse);
    expect(data.selection.selectedSessionId, newer.id);
  });

  for (final bool archived in <bool>[false, true]) {
    testWidgets('chat link opens session (archived: $archived)', (
      tester,
    ) async {
      if (archived) await second.archiveSession(target.id, true);
      await tester.pumpWidget(SpeedDialApp(data: data));
      await tester.pumpAndSettle();
      final NavigatorState navigator = tester.state(
        find.byType(Navigator).first,
      );
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => Scaffold(
              body: AgentMessageView(
                text: '[Referenced conversation](${linkFor(target).toUri()})',
                launchExternal: (_) async =>
                    throw StateError('Must stay in app'),
                openLocalFile: (_) async => throw StateError('Not a file'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.text('Referenced conversation', findRichText: true),
      );
      await tester.pumpAndSettle();
      expect(data.selection.selectedDaemonId, 'second');
      expect(data.selection.selectedSessionId, target.id);
      expect(data.sessions.byId(target.id)?.archived, archived);
      expect(navigator.canPop(), isFalse);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('missing chat session shows error and preserves selection', (
    tester,
  ) async {
    data.selection.selectDaemon('first');
    await tester.pumpWidget(SpeedDialApp(data: data));
    await tester.pumpAndSettle();
    final NavigatorState navigator = tester.state(find.byType(Navigator).first);
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(
            body: AgentMessageView(
              text: '[Missing conversation](speeddial://session?sessionId=missing&projectId=proj-demo)',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Missing conversation', findRichText: true));
    await tester.pumpAndSettle();
    expect(data.selection.selectedDaemonId, 'first');
    expect(data.selection.selectedSessionId, isNull);
    expect(
      find.text('This session is not available on your configured daemons.'),
      findsOneWidget,
    );
    expect(navigator.canPop(), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'cold mobile launch opens the target chat in the existing shell',
    (tester) async {
      tester.binding.platformDispatcher.defaultRouteNameTestValue = linkFor(
        target,
      ).toUri().toString();
      addTearDown(
        tester.binding.platformDispatcher.clearDefaultRouteNameTestValue,
      );
      await tester.pumpWidget(SpeedDialApp(data: data));
      await tester.pumpAndSettle();
      expect(data.selection.selectedDaemonId, 'second');
      expect(data.selection.selectedSessionId, target.id);
      expect(find.text('Notification target'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a notification opens the session while the app is running', (
    tester,
  ) async {
    await tester.pumpWidget(SpeedDialApp(data: data));
    await tester.pumpAndSettle();
    await tester.binding.handlePushRoute(linkFor(target).toUri().toString());
    await tester.pumpAndSettle();
    expect(data.selection.selectedDaemonId, 'second');
    expect(data.selection.selectedSessionId, target.id);
    expect(tester.takeException(), isNull);
  });

  testWidgets('web-style route information opens the target session', (
    tester,
  ) async {
    await tester.pumpWidget(SpeedDialApp(data: data));
    await tester.pumpAndSettle();
    final Uri uri = linkFor(target)
        .toUri(appUrl: Uri.parse('https://app.example/'));
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/navigation',
      const JSONMethodCodec().encodeMethodCall(
        MethodCall('pushRouteInformation', {
          'location': uri.toString(),
          'state': null,
        }),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(data.selection.selectedSessionId, target.id);
    expect(tester.takeException(), isNull);
  });

  test(
    'cached session opens immediately without touching offline daemons',
    () async {
      final _GatedDaemon offlineSecond = _GatedDaemon()
        ..listError = const DaemonConnectionError('socket waking up');
      first.listError = const DaemonConnectionError('socket waking up');
      final AppData cachedData = AppData()
        ..registerClient('first', first)
        ..registerClient('second', offlineSecond);
      await cachedData.connections.addEndpoint(
        id: 'first',
        name: 'First',
        url: 'fake://first',
        token: '',
        persist: false,
      );
      await cachedData.connections.addEndpoint(
        id: 'second',
        name: 'Second',
        url: 'fake://second',
        token: '',
        persist: false,
      );
      cachedData.sessions.rememberSearchResult('second', target);
      final SessionLinkStore cachedLinks = SessionLinkStore(cachedData);
      addTearDown(() {
        cachedLinks.dispose();
        cachedData.dispose();
      });

      expect(await cachedLinks.open(linkFor(target)), isTrue);
      expect(cachedData.selection.selectedDaemonId, 'second');
      expect(cachedData.selection.selectedProjectId, target.projectId);
      expect(cachedData.selection.selectedSessionId, target.id);
      expect(cachedLinks.lastError, isNull);
    },
  );

  test(
    'already-selected session succeeds immediately even when uncached and offline',
    () async {
      final _GatedDaemon offlineSecond = _GatedDaemon()
        ..listError = const DaemonConnectionError('socket waking up');
      first.listError = const DaemonConnectionError('socket waking up');
      final AppData selectedData = AppData()
        ..registerClient('first', first)
        ..registerClient('second', offlineSecond);
      await selectedData.connections.addEndpoint(
        id: 'first',
        name: 'First',
        url: 'fake://first',
        token: '',
        persist: false,
      );
      await selectedData.connections.addEndpoint(
        id: 'second',
        name: 'Second',
        url: 'fake://second',
        token: '',
        persist: false,
      );
      selectedData.selection.selectSession(
        daemonId: 'second',
        projectId: target.projectId,
        sessionId: target.id,
      );
      final SessionLinkStore selectedLinks = SessionLinkStore(selectedData);
      addTearDown(() {
        selectedLinks.dispose();
        selectedData.dispose();
      });

      expect(await selectedLinks.open(linkFor(target)), isTrue);
      expect(selectedData.selection.selectedDaemonId, 'second');
      expect(selectedData.selection.selectedSessionId, target.id);
      expect(selectedLinks.lastError, isNull);
    },
  );

  test(
    'WsDaemonClient retries transient connect failures on wake-up and succeeds',
    () async {
      int attempts = 0;
      final WsDaemonClient wsClient = WsDaemonClient(
        url: 'ws://127.0.0.1:1/ws',
        reconnectBase: const Duration(hours: 1),
        channelFactory: (Uri _) {
          attempts++;
          if (attempts <= 2) {
            return _FailingChannel(
              const DaemonConnectionError('network waking up'),
            );
          }
          return _ScriptedRpcChannel((
            Map<String, Object?> req,
            _ScriptedRpcChannel ch,
          ) async {
            if (req['method'] == 'sessions.list') {
              ch.sendResult(req['id'], <String, Object?>{
                'sessions': <Object?>[target.toJson()],
              });
            }
          });
        },
      );
      final AppData wsData = AppData()..registerClient('ws', wsClient);
      await wsData.connections.addEndpoint(
        id: 'ws',
        name: 'WS',
        url: 'ws://127.0.0.1:1/ws',
        token: '',
        persist: false,
      );
      final SessionLinkStore wsLinks = SessionLinkStore(
        wsData,
        retryDelays: const <Duration>[
          Duration.zero,
          Duration(milliseconds: 5),
          Duration(milliseconds: 5),
        ],
      );
      addTearDown(() async {
        wsLinks.dispose();
        wsData.dispose();
        await wsClient.dispose();
      });

      expect(await wsLinks.open(linkFor(target)), isTrue);
      expect(attempts, 3);
      expect(wsData.selection.selectedDaemonId, 'ws');
      expect(wsData.selection.selectedProjectId, target.projectId);
      expect(wsData.selection.selectedSessionId, target.id);
      expect(wsLinks.lastError, isNull);
    },
  );

  test(
    'WsDaemonClient recovers when a half-dead socket drops during sessions.list',
    () async {
      int connections = 0;
      final WsDaemonClient wsClient = WsDaemonClient(
        url: 'ws://127.0.0.1:1/ws',
        reconnectBase: const Duration(hours: 1),
        channelFactory: (Uri _) {
          final int current = ++connections;
          return _ScriptedRpcChannel((
            Map<String, Object?> req,
            _ScriptedRpcChannel ch,
          ) async {
            if (req['method'] == 'sessions.list') {
              if (current == 1) {
                ch.drop();
                return;
              }
              ch.sendResult(req['id'], <String, Object?>{
                'sessions': <Object?>[target.toJson()],
              });
            }
          });
        },
      );
      await wsClient.connect();
      expect(wsClient.isConnected, isTrue);

      final AppData wsData = AppData()..registerClient('ws', wsClient);
      await wsData.connections.addEndpoint(
        id: 'ws',
        name: 'WS',
        url: 'ws://127.0.0.1:1/ws',
        token: '',
        persist: false,
      );
      final SessionLinkStore wsLinks = SessionLinkStore(
        wsData,
        retryDelays: const <Duration>[Duration.zero, Duration(milliseconds: 5)],
      );
      addTearDown(() async {
        wsLinks.dispose();
        wsData.dispose();
        await wsClient.dispose();
      });

      expect(await wsLinks.open(linkFor(target)), isTrue);
      expect(connections, 2);
      expect(wsData.selection.selectedDaemonId, 'ws');
      expect(wsData.selection.selectedSessionId, target.id);
      expect(wsLinks.lastError, isNull);
    },
  );

  test(
    'WsDaemonClient does not retry protocol errors such as invalid auth',
    () async {
      int attempts = 0;
      final WsDaemonClient wsClient = WsDaemonClient(
        url: 'ws://127.0.0.1:1/ws',
        token: 'wrong-token',
        reconnectBase: const Duration(hours: 1),
        channelFactory: (Uri _) {
          attempts++;
          return _ScriptedRpcChannel((
            Map<String, Object?> req,
            _ScriptedRpcChannel ch,
          ) async {
            if (req['method'] == 'auth.authenticate') {
              ch.sendError(req['id'], kErrUnauthenticated, 'invalid token');
            }
          });
        },
      );
      final AppData wsData = AppData()..registerClient('ws', wsClient);
      await wsData.connections.addEndpoint(
        id: 'ws',
        name: 'WS',
        url: 'ws://127.0.0.1:1/ws',
        token: 'wrong-token',
        persist: false,
      );
      final SessionLinkStore wsLinks = SessionLinkStore(
        wsData,
        retryDelays: const <Duration>[
          Duration.zero,
          Duration(milliseconds: 5),
          Duration(milliseconds: 5),
        ],
      );
      addTearDown(() async {
        wsLinks.dispose();
        wsData.dispose();
        await wsClient.dispose();
      });

      await expectLater(
        wsLinks.open(linkFor(target)),
        throwsA(
          isA<DaemonError>().having(
            (DaemonError e) => e.code,
            'code',
            kErrUnauthenticated,
          ),
        ),
      );
      expect(attempts, 1);
    },
  );

  test(
    'WsDaemonClient falls back to persisted LocalHistory when offline on cold start',
    () async {
      final LocalHistory history = LocalHistory('ws-offline');
      await history.writeIndex('sessions', <Map<String, Object?>>[
        target.toJson(),
      ], replace: true);
      final WsDaemonClient wsClient = WsDaemonClient(
        url: 'ws://127.0.0.1:1/ws',
        reconnectBase: const Duration(hours: 1),
        localHistory: history,
        channelFactory: (Uri _) =>
            _FailingChannel(const DaemonConnectionError('offline')),
      );
      final AppData wsData = AppData()..registerClient('ws-offline', wsClient);
      await wsData.connections.addEndpoint(
        id: 'ws-offline',
        name: 'Offline',
        url: 'ws://127.0.0.1:1/ws',
        token: '',
        persist: false,
      );
      final SessionLinkStore wsLinks = SessionLinkStore(
        wsData,
        retryDelays: const <Duration>[Duration.zero],
      );
      addTearDown(() async {
        wsLinks.dispose();
        wsData.dispose();
        await wsClient.dispose();
      });

      expect(await wsLinks.open(linkFor(target)), isTrue);
      expect(wsData.selection.selectedDaemonId, 'ws-offline');
      expect(wsData.selection.selectedProjectId, target.projectId);
      expect(wsData.selection.selectedSessionId, target.id);
      expect(wsData.sessions.byId(target.id)?.title, target.title);
      expect(wsLinks.lastError, isNull);
    },
  );

  test(
    'openBuddy retries transient WsDaemonClient connect failures',
    () async {
      final Buddy buddy = Buddy(
        id: 'buddy-1',
        name: 'Chef',
        providerId: 'fake',
        dbPath: '/tmp/buddy.db',
        createdAt: DateTime.utc(2027, 1, 1),
        updatedAt: DateTime.utc(2027, 1, 1),
      );
      int attempts = 0;
      final WsDaemonClient wsClient = WsDaemonClient(
        url: 'ws://127.0.0.1:1/ws',
        reconnectBase: const Duration(hours: 1),
        channelFactory: (Uri _) {
          attempts++;
          if (attempts == 1) {
            return _FailingChannel(
              const DaemonConnectionError('network waking up'),
            );
          }
          return _ScriptedRpcChannel((
            Map<String, Object?> req,
            _ScriptedRpcChannel ch,
          ) async {
            if (req['method'] == 'buddies.list') {
              ch.sendResult(req['id'], <String, Object?>{
                'buddies': <Object?>[buddy.toJson()],
              });
            } else if (req['method'] == 'buddies.get') {
              ch.sendResult(req['id'], <String, Object?>{
                'buddy': buddy.toJson(),
                'memos': const <Object?>[],
                'watchers': const <Object?>[],
              });
            }
          });
        },
      );
      final AppData wsData = AppData()..registerClient('ws', wsClient);
      await wsData.connections.addEndpoint(
        id: 'ws',
        name: 'WS',
        url: 'ws://127.0.0.1:1/ws',
        token: '',
        persist: false,
      );
      final SessionLinkStore wsLinks = SessionLinkStore(
        wsData,
        retryDelays: const <Duration>[Duration.zero, Duration(milliseconds: 5)],
      );
      addTearDown(() async {
        wsLinks.dispose();
        wsData.dispose();
        await wsClient.dispose();
      });

      expect(await wsLinks.openBuddy(BuddyLink(buddyId: buddy.id)), isTrue);
      expect(attempts, 2);
      expect(wsData.selection.selectedDaemonId, 'ws');
      expect(wsData.selection.selectedBuddyId, buddy.id);
      expect(wsLinks.lastError, isNull);
    },
  );
}
