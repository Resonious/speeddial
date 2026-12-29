import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'package:speeddial_app/src/api/daemon_client.dart';
import 'package:speeddial_app/src/api/ws_daemon_client.dart';
import 'package:speeddial_app/src/api/ws_frame_channel.dart';
import 'package:speeddial_app/src/state/chat_store.dart';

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

/// An in-process daemon speaking the protocol through [RpcPeer] over a real
/// `dart:io` WebSocket: registers `auth.authenticate`, `daemon.info`,
/// `projects.list`, `sessions.send` and `sessions.history`, and pushes
/// `session.event` notifications on a timer for each accepted connection.
class TestDaemonServer {
  TestDaemonServer._(this.server);

  final HttpServer server;
  final List<WebSocket> sockets = <WebSocket>[];
  final List<RpcPeer> peers = <RpcPeer>[];
  final List<Timer> timers = <Timer>[];
  final Map<String, List<Map<String, Object?>>> history =
      <String, List<Map<String, Object?>>>{};

  /// Every `sessions.send` params object received, in call order.
  final List<Map<String, Object?>> sends = <Map<String, Object?>>[];

  /// Every `sessions.history` params object received, in call order.
  final List<Map<String, Object?>> historyRequests = <Map<String, Object?>>[];

  /// Every `sessions.create` params object received, in call order.
  final List<Map<String, Object?>> creates = <Map<String, Object?>>[];
  final List<Map<String, Object?>> archiveClears = <Map<String, Object?>>[];

  /// Every `mcp.oauth.begin` params object received, in call order.
  final List<Map<String, Object?>> oauthBegins = <Map<String, Object?>>[];

  /// Every `mcp.oauth.complete` params object received, in call order.
  final List<Map<String, Object?>> oauthCompletes = <Map<String, Object?>>[];

  /// Every `mcp.create` params object received, in call order.
  final List<Map<String, Object?>> mcpCreates = <Map<String, Object?>>[];

  /// Every `mcp.update` params object received, in call order.
  final List<Map<String, Object?>> mcpUpdates = <Map<String, Object?>>[];

  /// Every `fs.download` params object received, in call order.
  final List<Map<String, Object?>> downloads = <Map<String, Object?>>[];

  /// Attachment payloads keyed by session id then attachment id, served by
  /// the `attachments.read` handler.
  final Map<String, Map<String, Map<String, Object?>>> attachments =
      <String, Map<String, Map<String, Object?>>>{};

  final List<Map<String, Object?>> retries = <Map<String, Object?>>[];

  int connectionCount = 0;
  int seq = 0;

  /// When non-zero, every `daemon.info` handler waits this long before
  /// answering — used to simulate a half-dead socket that accepts frames
  /// but never gets a response.
  Duration daemonInfoDelay = Duration.zero;

  /// When non-zero, `auth.authenticate` waits this long before answering —
  /// used to simulate a socket that hangs right after the WebSocket upgrade.
  Duration authDelay = Duration.zero;
  int authRequests = 0;

  /// Stops the periodic `session.event` pushes, so a stalled `daemon.info`
  /// looks like a truly half-dead socket (no inbound frames at all).
  bool silent = false;

  static Future<TestDaemonServer> start({
    String token = 'secret',
    int port = 0,
  }) async {
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      port,
    );
    final TestDaemonServer daemon = TestDaemonServer._(server);
    server.listen((HttpRequest request) => daemon._handle(request, token));
    return daemon;
  }

  String get url => 'ws://127.0.0.1:${server.port}/ws';

  Future<void> _handle(HttpRequest request, String token) async {
    final WebSocket socket = await WebSocketTransformer.upgrade(request);
    sockets.add(socket);
    connectionCount++;
    final RpcPeer peer = RpcPeer(
      incoming: socket.map((Object? message) => jsonDecode(message as String)),
      send: (Object? message) {
        try {
          socket.add(jsonEncode(message));
        } on Object {
          // Socket is gone; the peer is being torn down.
        }
      },
    );
    peers.add(peer);

    peer.registerHandler('auth.authenticate', (
      Map<String, Object?> params,
    ) async {
      authRequests++;
      final Duration delay = authDelay;
      if (delay > Duration.zero) {
        await Future<void>.delayed(delay);
      }
      if (params['token'] != token) {
        throw DaemonError(kErrUnauthenticated, 'bad token');
      }
      return <String, Object?>{'ok': true, 'daemon': daemonInfoJson()};
    });
    peer.registerHandler('daemon.info', (Map<String, Object?> _) async {
      if (daemonInfoDelay > Duration.zero) {
        await Future<void>.delayed(daemonInfoDelay);
      }
      return daemonInfoJson();
    });
    peer.registerHandler('projects.list', (Map<String, Object?> _) {
      return <String, Object?>{
        'projects': <Object?>[projectJson()],
      };
    });
    peer.registerHandler(
      'sessions.archivePreview',
      (Map<String, Object?> _) => <String, Object?>{
        'archive': const ArchivePreview(
          sessionIds: <String>['archived'],
          worktreeCount: 1,
          worktreeBytes: 4096,
          transcriptBytes: 100,
          attachmentBytes: 20,
          retainedWorktreeCount: 0,
        ).toJson(),
      },
    );
    peer.registerHandler('sessions.clearArchive', (
      Map<String, Object?> params,
    ) {
      archiveClears.add(params);
      return const ClearArchiveResult(
        deletedSessionIds: <String>['archived'],
        removedWorktreeCount: 1,
      ).toJson();
    });
    peer.registerHandler('mcp.create', (Map<String, Object?> params) {
      mcpCreates.add(params);
      return <String, Object?>{
        'server': <String, Object?>{
          'id': 'mcp-1',
          'projectId': params['projectId'],
          if (params.containsKey('projectIds'))
            'projectIds': params['projectIds'],
          'name': params['name'],
          'transport': params['transport'],
          'enabled': params['enabled'],
          'command': params['command'],
          'args': params['args'],
          'secretNames': const <String>[],
          'authType': params['authType'],
          'oauthStatus': 'not_connected',
          'oauthClientSecretConfigured': false,
          'oauthScopes': const <String>[],
          'createdAt': '2026-01-01T00:00:00.000Z',
          'updatedAt': '2026-01-01T00:00:00.000Z',
        },
      };
    });
    peer.registerHandler('mcp.update', (Map<String, Object?> params) {
      mcpUpdates.add(params);
      return <String, Object?>{
        'server': <String, Object?>{
          'id': params['id'],
          'projectId': params['projectId'],
          if (params.containsKey('projectIds'))
            'projectIds': params['projectIds'],
          'name': params['name'],
          'transport': params['transport'],
          'enabled': params['enabled'],
          'command': params['command'],
          'args': params['args'],
          'url': params['url'],
          'secretNames': const <String>[],
          'authType': params['authType'],
          'oauthStatus': 'not_connected',
          'oauthClientSecretConfigured': false,
          'oauthScopes': const <String>[],
          'createdAt': '2026-01-01T00:00:00.000Z',
          'updatedAt': '2026-01-01T00:00:00.000Z',
        },
      };
    });
    peer.registerHandler('mcp.oauth.begin', (Map<String, Object?> params) {
      oauthBegins.add(params);
      return <String, Object?>{
        'flow': <String, Object?>{
          'flowId': 'flow-1',
          'authorizationUrl': 'https://auth.example/authorize',
        },
      };
    });
    peer.registerHandler('mcp.oauth.complete', (Map<String, Object?> params) {
      oauthCompletes.add(params);
      return <String, Object?>{
        'server': <String, Object?>{
          'id': params['id'],
          'name': 'OAuth tools',
          'transport': 'http',
          'enabled': true,
          'args': const <String>[],
          'url': 'https://mcp.example/tools',
          'secretNames': const <String>[],
          'authType': 'oauth_localhost',
          'oauthStatus': 'authorized',
          'oauthClientSecretConfigured': false,
          'oauthScopes': const <String>['mcp'],
          'createdAt': '2026-01-01T00:00:00.000Z',
          'updatedAt': '2026-01-01T00:00:00.000Z',
        },
      };
    });
    peer.registerHandler('sessions.create', (Map<String, Object?> params) {
      creates.add(params);
      return <String, Object?>{
        'session': <String, Object?>{
          ...sessionJson(),
          'providerId': params['providerId'],
          'sandboxMode': params['sandboxMode'],
        },
      };
    });
    peer.registerHandler('sessions.retry', (Map<String, Object?> params) {
      retries.add(params);
      return <String, Object?>{};
    });
    peer.registerHandler('sessions.send', (Map<String, Object?> params) {
      sends.add(params);
      if (params['text'] == 'boom') {
        throw DaemonError(kErrConflict, 'turn already running');
      }
      return <String, Object?>{};
    });
    peer.registerHandler('attachments.read', (Map<String, Object?> params) {
      final String sessionId = params['sessionId']! as String;
      final String attachmentId = params['attachmentId']! as String;
      final Map<String, Object?>? stored =
          attachments[sessionId]?[attachmentId];
      if (stored == null) {
        throw DaemonError(kErrNotFound, 'unknown attachment: $attachmentId');
      }
      return <String, Object?>{'attachment': stored};
    });
    peer.registerHandler('fs.downloadChunk', (Map<String, Object?> params) {
      downloads.add(params);
      return <String, Object?>{
        'name': 'result.bin',
        'size': 9,
        'offset': params['offset'],
        'revision': 'version',
        'data': 'AAf/',
      };
    });
    peer.registerHandler('fs.download', (Map<String, Object?> params) {
      downloads.add(params);
      return <String, Object?>{'name': 'result.bin', 'size': 3, 'data': 'AAf/'};
    });
    peer.registerHandler('sessions.history', (Map<String, Object?> params) {
      historyRequests.add(params);
      final String sessionId = params['sessionId']! as String;
      final int limit = (params['limit'] as int?) ?? 200;
      final int? beforeSeq = params['beforeSeq'] as int?;
      final int? afterSeq = params['afterSeq'] as int?;
      final List<Map<String, Object?>> all =
          history[sessionId] ?? const <Map<String, Object?>>[];
      // Strictly below beforeSeq and above afterSeq, ascending by seq.
      final List<Map<String, Object?>> filtered = <Map<String, Object?>>[
        for (final Map<String, Object?> event in all)
          if ((beforeSeq == null || (event['seq']! as int) < beforeSeq) &&
              (afterSeq == null || (event['seq']! as int) > afterSeq))
            event,
      ];
      final bool hasMore = filtered.length > limit;
      return <String, Object?>{
        'events': hasMore
            ? <Object?>[...filtered.sublist(filtered.length - limit)]
            : <Object?>[...filtered],
        'hasMore': hasMore,
      };
    });

    // Liveliness: push `session.event` notifications while this socket lives.
    final Stopwatch firstPush = Stopwatch()..start();
    final Timer timer = Timer.periodic(const Duration(milliseconds: 20), (
      Timer _,
    ) {
      if (firstPush.elapsed < const Duration(milliseconds: 30)) return;
      if (silent) return;
      pushEvent('sess-1');
    });
    timers.add(timer);
    socket.done.whenComplete(() {
      unawaited(peer.close());
      timer.cancel();
    });
  }

  Map<String, Object?> daemonInfoJson() => <String, Object?>{
    'version': '1.2.3',
    'protocolVersion': 1,
    'authRequired': true,
    'providers': <Object?>[
      <String, Object?>{
        'id': 'omp',
        'name': 'OMP Agent',
        'available': true,
        'command': 'omp',
        'models': <Object?>['omp-default'],
      },
    ],
  };

  Map<String, Object?> projectJson() => <String, Object?>{
    'id': 'proj-1',
    'name': 'Demo',
    'path': '/demo',
    'addedAt': '2026-01-01T00:00:00.000Z',
    'lastActiveAt': '2026-01-01T00:00:00.000Z',
  };

  Map<String, Object?> sessionJson({String status = 'idle'}) =>
      <String, Object?>{
        'id': 'sess-1',
        'projectId': 'proj-1',
        'providerId': 'omp',
        'title': 'Build the feature',
        'status': status,
        'mode': 'build',
        'model': 'omp-default',
        'cwd': '/demo',
        'archived': false,
        'createdAt': '2026-01-01T00:00:00.000Z',
        'updatedAt': '2026-01-01T00:00:00.000Z',
      };

  /// Pushes a `session.event` notification on the most recent connection.
  void pushEvent(String sessionId, {String? text}) {
    if (peers.isEmpty) return;
    final int nextSeq = ++seq;
    final Map<String, Object?> event = <String, Object?>{
      'type': 'userMessage',
      'text': text ?? 'msg $nextSeq',
      'seq': nextSeq,
    };
    history.putIfAbsent(sessionId, () => <Map<String, Object?>>[]).add(event);
    peers.last.notify('session.event', <String, Object?>{
      'sessionId': sessionId,
      'seq': nextSeq,
      'event': event,
    });
  }

  void pushSessionUpdated({String status = 'running'}) {
    if (peers.isEmpty) return;
    peers.last.notify('session.updated', <String, Object?>{
      'session': sessionJson(status: status),
    });
  }

  void pushSessionRemoved(String sessionId) {
    if (peers.isEmpty) return;
    peers.last.notify('session.removed', <String, Object?>{
      'sessionId': sessionId,
    });
  }

  void pushProjectsChanged() {
    if (peers.isEmpty) return;
    peers.last.notify('projects.changed', <String, Object?>{});
  }

  /// Server-side socket drop: closes the most recent accepted connection.
  Future<void> kick() async {
    if (timers.isNotEmpty) timers.removeLast().cancel();
    final WebSocket socket = sockets.removeLast();
    await socket.close();
  }

  Future<void> close() async {
    for (final Timer timer in timers) {
      timer.cancel();
    }
    timers.clear();
    for (final WebSocket socket in sockets) {
      await socket.close();
    }
    sockets.clear();
    for (final RpcPeer peer in peers) {
      unawaited(peer.close());
    }
    peers.clear();
    await server.close(force: true);
  }
}

void main() {
  test(
    'archive preview and explicit cleanup snapshot cross the websocket',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);
      final WsDaemonClient client = WsDaemonClient(
        url: server.url,
        token: 'secret',
      );
      addTearDown(client.dispose);
      await client.connect();
      final ArchivePreview preview = await client.previewArchive();
      expect(preview.sessionIds, <String>['archived']);
      expect(preview.totalBytes, 4216);
      final ClearArchiveResult result = await client.clearArchive(
        preview.sessionIds,
      );
      expect(server.archiveClears.single, <String, Object?>{
        'sessionIds': <String>['archived'],
      });
      expect(result.deletedSessionIds, <String>['archived']);
      expect(result.removedWorktreeCount, 1);
    },
  );

  test('structured question answers cross the websocket without losing labels or notes', () async {
    final server = await TestDaemonServer.start();
    addTearDown(server.close);
    final client = WsDaemonClient(url: server.url, token: 'secret');
    addTearDown(client.dispose);
    await client.connect();
    Map<String, Object?>? received;
    server.peers.single.registerHandler('sessions.respondPermission', (params) {
      received = params;
      return <String, Object?>{};
    });
    await client.respondPermission(
      'session',
      'ask',
      'answer',
      answers: const [
        UserQuestionAnswer(selected: ['Local'], note: 'Keep data here'),
      ],
    );
    expect(received, {
      'sessionId': 'session',
      'requestId': 'ask',
      'optionId': 'answer',
      'answers': [
        {
          'selected': ['Local'],
          'note': 'Keep data here',
        },
      ],
    });
    await client.respondPermission('session', 'ask', 'dismiss');
    expect(received!.containsKey('answers'), isFalse);
  });

  test(
    'session search roundtrips filters, cursor, excerpts and indexing state',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);
      final WsDaemonClient client = WsDaemonClient(
        url: server.url,
        token: 'secret',
      );
      addTearDown(client.dispose);
      await client.connect();
      Map<String, Object?>? received;
      final SessionSearchCursor cursor = SessionSearchCursor(
        lastActivityAt: DateTime.utc(2026),
        id: 's2',
      );
      server.peers.single.registerHandler('sessions.search', (
        Map<String, Object?> params,
      ) {
        received = params;
        return <String, Object?>{
          'results': <Object?>[
            <String, Object?>{
              'session': server.sessionJson(),
              'projectName': 'Project',
              'excerpt': 'release blocker',
            },
          ],
          'nextCursor': cursor.toJson(),
          'indexing': true,
        };
      });
      final SessionSearchPage page = await client.searchSessions(
        query: 'release',
        projectId: 'p1',
        includeArchived: true,
        limit: 12,
        cursor: cursor,
      );
      expect(received, <String, Object?>{
        'query': 'release',
        'projectId': 'p1',
        'includeArchived': true,
        'limit': 12,
        'cursor': cursor.toJson(),
      });
      expect(page.results.single.session.id, 'sess-1');
      expect(page.results.single.excerpt, 'release blocker');
      expect(page.results.single.projectName, 'Project');
      expect(page.nextCursor?.toJson(), cursor.toJson());
      expect(page.indexing, isTrue);
    },
  );

  test('connect authenticates and typed calls roundtrip', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      token: 'secret',
      reconnectBase: const Duration(milliseconds: 20),
    );
    addTearDown(client.dispose);

    expect(client.connState.value, DaemonConnectionState.connecting);
    expect(client.isConnected, isFalse);

    await client.connect();
    expect(client.connState.value, DaemonConnectionState.connected);
    expect(client.isConnected, isTrue);
    expect(server.connectionCount, 1);

    // Typed call roundtrip (daemon.info).
    final DaemonInfo info = await client.info();
    expect(info.version, '1.2.3');
    expect(info.providers.single.id, 'omp');

    // projects.list decoding.
    final List<Project> projects = await client.listProjects();
    expect(projects.single.name, 'Demo');
    final McpServerProfile mcp = await client.createMcpServer(
      name: 'Project tools',
      projectId: 'proj-1',
      transport: McpTransport.stdio,
      enabled: true,
      command: '/bin/project-mcp',
    );
    expect(mcp.projectId, 'proj-1');
    expect(server.mcpCreates.single['projectId'], 'proj-1');
    final McpServerProfile updatedMcp = await client.updateMcpServer(
      id: mcp.id,
      name: mcp.name,
      projectId: null,
      transport: mcp.transport,
      enabled: mcp.enabled,
      command: mcp.command,
      args: mcp.args,
      authType: mcp.authType,
    );
    expect(updatedMcp.projectId, isNull);
    expect(server.mcpUpdates.single, containsPair('projectId', null));
    final McpServerProfile sharedMcp = await client.updateMcpServer(
      id: mcp.id,
      name: mcp.name,
      projectId: null,
      projectIds: ['proj-1', 'proj-2'],
      transport: mcp.transport,
      enabled: true,
      command: mcp.command,
    );
    expect(sharedMcp.projectIds, ['proj-1', 'proj-2']);
    expect(server.mcpUpdates.last['projectIds'], ['proj-1', 'proj-2']);
    expect(server.mcpUpdates.last['projectId'], 'proj-1');

    final Session created = await client.createSession(
      projectId: 'proj-1',
      providerId: 'codex',
      sandboxMode: SessionSandboxMode.unrestricted,
    );
    expect(created.sandboxMode, SessionSandboxMode.unrestricted);
    expect(server.creates.single['sandboxMode'], 'unrestricted');

    // DaemonError codes pass through untouched (sessions.send).
    await expectLater(
      client.sendMessage('sess-1', 'boom'),
      throwsA(
        isA<DaemonError>().having(
          (DaemonError e) => e.code,
          'code',
          kErrConflict,
        ),
      ),
    );

    // Void calls resolve without error.
    await client.sendMessage('sess-1', 'hello');
  });

  test(
    'beginMcpOAuth canonicalizes plain HTTP callbacks to loopback',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);
      final WsDaemonClient client = WsDaemonClient(
        url: server.url.replaceFirst('127.0.0.1', 'localhost'),
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
      );
      addTearDown(client.dispose);
      await client.connect();

      final McpOAuthFlow flow = await client.beginMcpOAuth('mcp-1');

      expect(flow.flowId, 'flow-1');
      expect(flow.authorizationUrl, 'https://auth.example/authorize');
      expect(server.oauthBegins, <Map<String, Object?>>[
        <String, Object?>{
          'id': 'mcp-1',
          'redirectUri':
              'http://127.0.0.1:${server.server.port}/oauth/callback',
        },
      ]);
    },
  );

  test('beginMcpOAuth rejects a remote plaintext daemon', () async {
    final WsDaemonClient client = WsDaemonClient(
      url: 'ws://192.0.2.1:7331/ws',
      token: 'secret',
    );
    addTearDown(client.dispose);

    await expectLater(
      client.beginMcpOAuth('mcp-1'),
      throwsA(
        isA<DaemonError>()
            .having(
              (DaemonError error) => error.code,
              'code',
              kErrProviderUnavailable,
            )
            .having(
              (DaemonError error) => error.message,
              'message',
              contains('requires a wss:// endpoint'),
            ),
      ),
    );
  });

  test('forwards an explicit localhost OAuth callback to the daemon', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      token: 'secret',
      reconnectBase: const Duration(milliseconds: 20),
    );
    addTearDown(client.dispose);
    await client.connect();
    final Uri redirectUri = Uri.parse('http://localhost:49152/oauth/callback');

    final McpOAuthFlow flow = await client.beginMcpOAuth(
      'mcp-1',
      redirectUri: redirectUri,
    );
    final Uri callbackUri = redirectUri.replace(
      queryParameters: <String, String>{
        'code': 'authorization-code',
        'state': flow.flowId,
      },
    );
    final McpServerProfile profile = await client.completeMcpOAuth(
      'mcp-1',
      flow.flowId,
      callbackUri,
    );

    expect(server.oauthBegins.single['redirectUri'], redirectUri.toString());
    expect(server.oauthCompletes, <Map<String, Object?>>[
      <String, Object?>{
        'id': 'mcp-1',
        'flowId': 'flow-1',
        'callbackUri': callbackUri.toString(),
      },
    ]);
    expect(profile.authType, McpAuthType.oauthLocalhost);
    expect(profile.oauthStatus, McpOAuthStatus.authorized);
  });

  test('retryMessage sends the persisted input sequence', () async {
    final server = await TestDaemonServer.start();
    addTearDown(server.close);
    final client = WsDaemonClient(url: server.url, token: 'secret');
    addTearDown(client.dispose);
    await client.connect();
    await client.retryMessage('sess-1', 42);
    expect(server.retries, [
      {'sessionId': 'sess-1', 'seq': 42},
    ]);
    expect(server.sends, isEmpty);
  });

  test(
    'sendMessage omits attachments when empty and serializes them otherwise',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);
      final WsDaemonClient client = WsDaemonClient(
        url: server.url,
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
      );
      addTearDown(client.dispose);
      await client.connect();

      // PROTOCOL.md: the `attachments` param is absent entirely when empty.
      await client.sendMessage('sess-1', 'hello');
      await client.sendMessage(
        'sess-1',
        '',
        attachments: <OutgoingAttachment>[
          const OutgoingAttachment(
            name: 'shot.png',
            mimeType: 'image/png',
            data: 'aGVsbG8=',
          ),
        ],
      );

      expect(server.sends, hasLength(2));
      expect(server.sends[0].containsKey('attachments'), isFalse);
      expect(server.sends[0]['text'], 'hello');
      final Object? wire = server.sends[1]['attachments'];
      expect(wire, isA<List<Object?>>());
      final List<Object?> list = wire! as List<Object?>;
      expect(list, hasLength(1));
      expect(list.single, <String, Object?>{
        'name': 'shot.png',
        'mimeType': 'image/png',
        'data': 'aGVsbG8=',
      });
    },
  );

  test(
    'readAttachment decodes the attachment result and errors on unknowns',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);
      server.attachments['sess-1'] = <String, Map<String, Object?>>{
        'att-1': <String, Object?>{
          'id': 'att-1',
          'name': 'shot.png',
          'mimeType': 'image/png',
          'size': 5,
          'data': 'aGVsbG8=',
        },
      };
      final WsDaemonClient client = WsDaemonClient(
        url: server.url,
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
      );
      addTearDown(client.dispose);
      await client.connect();

      final AttachmentData data = await client.readAttachment(
        'sess-1',
        'att-1',
      );
      expect(data.id, 'att-1');
      expect(data.name, 'shot.png');
      expect(data.mimeType, 'image/png');
      expect(data.size, 5);
      expect(data.data, 'aGVsbG8=');

      // Server-side unknown attachment surfaces as a not-found DaemonError.
      await expectLater(
        client.readAttachment('sess-1', 'att-99'),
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

  test('downloadFileChunk sends offsets and revisions', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      token: 'secret',
    );
    addTearDown(client.dispose);
    await client.connect();
    final chunk = await client.downloadFileChunk(
      'sess-1',
      '/demo/result.bin',
      offset: 6,
      revision: 'version',
    );
    expect(server.downloads.single, <String, Object?>{
      'sessionId': 'sess-1',
      'path': '/demo/result.bin',
      'offset': 6,
      'revision': 'version',
    });
    expect(chunk.toJson(), <String, Object?>{
      'name': 'result.bin',
      'size': 9,
      'offset': 6,
      'revision': 'version',
      'data': 'AAf/',
    });
  });

  test('downloadFile sends the session path and decodes binary data', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      token: 'secret',
      reconnectBase: const Duration(milliseconds: 20),
    );
    addTearDown(client.dispose);
    await client.connect();

    final FileDownload download = await client.downloadFile(
      'sess-1',
      '/demo/result.bin',
    );

    expect(server.downloads.single, <String, Object?>{
      'sessionId': 'sess-1',
      'path': '/demo/result.bin',
    });
    expect(download.name, 'result.bin');
    expect(download.size, 3);
    expect(download.data, 'AAf/');
  });

  test('auth failure propagates and leaves the client failed', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      token: 'wrong',
      reconnectBase: const Duration(milliseconds: 20),
    );
    addTearDown(client.dispose);

    await expectLater(
      client.connect(),
      throwsA(
        isA<DaemonError>().having(
          (DaemonError e) => e.code,
          'code',
          kErrUnauthenticated,
        ),
      ),
    );
    expect(client.connState.value, DaemonConnectionState.failed);
    expect(client.isConnected, isFalse);
  });

  test('connects without auth when no token is configured', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      reconnectBase: const Duration(milliseconds: 20),
    );
    addTearDown(client.dispose);

    await client.connect();
    expect(client.isConnected, isTrue);
    expect(client.connState.value, DaemonConnectionState.connected);
  });

  test('connect to an unreachable socket fails instead of hanging', () async {
    // A port that is guaranteed closed: bind, observe the port, release it.
    final HttpServer sink = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final int port = sink.port;
    await sink.close(force: true);

    final WsDaemonClient client = WsDaemonClient(
      url: 'ws://127.0.0.1:$port/ws',
      token: 'secret',
      reconnectBase: const Duration(milliseconds: 20),
    );
    addTearDown(client.dispose);

    // The handshake is refused; connect must fail fast and land `failed`
    // (never hang on closing a channel that never established).
    await expectLater(client.connect(), throwsA(anything));
    expect(client.connState.value, DaemonConnectionState.failed);
    expect(client.isConnected, isFalse);
  });

  test(
    'a failed initial connect self-heals once the daemon comes up',
    () async {
      // A port that is guaranteed closed: bind, observe the port, release it.
      final HttpServer sink = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final int port = sink.port;
      await sink.close(force: true);

      final WsDaemonClient client = WsDaemonClient(
        url: 'ws://127.0.0.1:$port/ws',
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
      );
      addTearDown(client.dispose);

      await expectLater(client.connect(), throwsA(anything));
      expect(client.connState.value, DaemonConnectionState.failed);

      int resyncCount = 0;
      final StreamSubscription<void> resyncSub = client.resynced.listen(
        (void _) => resyncCount++,
      );
      addTearDown(resyncSub.cancel);

      // The daemon comes up later; the armed backoff retry must connect on its
      // own (no restart of the app, no manual retry).
      final TestDaemonServer server = await TestDaemonServer.start(port: port);
      addTearDown(server.close);
      await waitFor(
        () => client.connState.value == DaemonConnectionState.connected,
      );
      expect(client.isConnected, isTrue);
      expect(
        resyncCount,
        1,
        reason:
            'stores must backfill what they missed while the daemon '
            'was unreachable',
      );
    },
  );

  test(
    'retryNow reconnects immediately instead of waiting out the backoff',
    () async {
      // A port that is guaranteed closed: bind, observe the port, release it.
      final HttpServer sink = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final int port = sink.port;
      await sink.close(force: true);

      // A backoff so slow the armed timer cannot fire within the test.
      final WsDaemonClient client = WsDaemonClient(
        url: 'ws://127.0.0.1:$port/ws',
        token: 'secret',
        reconnectBase: const Duration(seconds: 30),
      );
      addTearDown(client.dispose);

      await expectLater(client.connect(), throwsA(anything));
      expect(client.connState.value, DaemonConnectionState.failed);

      int resyncCount = 0;
      final StreamSubscription<void> resyncSub = client.resynced.listen(
        (void _) => resyncCount++,
      );
      addTearDown(resyncSub.cancel);

      final TestDaemonServer server = await TestDaemonServer.start(port: port);
      addTearDown(server.close);
      client.retryNow();
      await waitFor(
        () => client.connState.value == DaemonConnectionState.connected,
      );
      expect(resyncCount, 1);
    },
  );

  test('the first clean connect never emits resynced', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      token: 'secret',
      reconnectBase: const Duration(milliseconds: 20),
    );
    addTearDown(client.dispose);

    int resyncCount = 0;
    final StreamSubscription<void> resyncSub = client.resynced.listen(
      (void _) => resyncCount++,
    );
    addTearDown(resyncSub.cancel);

    await client.connect();
    expect(client.isConnected, isTrue);
    // Nothing was missed on a clean first connect; emitting anyway would
    // make every store refetch for no reason.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(resyncCount, 0);
  });

  test('verifyLiveness tears down a half-dead socket and resyncs', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      token: 'secret',
      reconnectBase: const Duration(milliseconds: 20),
      livenessProbeTimeout: const Duration(milliseconds: 100),
    );
    addTearDown(client.dispose);
    await client.connect();
    expect(client.isConnected, isTrue);

    int resyncCount = 0;
    final StreamSubscription<void> resyncSub = client.resynced.listen(
      (void _) => resyncCount++,
    );
    addTearDown(resyncSub.cancel);

    // The daemon stops answering while the socket stays open (device
    // suspend): the probe must not trust the `connected` state.
    server.daemonInfoDelay = const Duration(seconds: 5);
    server.silent = true;
    await client.verifyLiveness();
    expect(client.connState.value, DaemonConnectionState.reconnecting);

    // The daemon answers again; the probe-triggered reconnect must land and
    // emit resynced so stores backfill what the dead socket swallowed.
    server.daemonInfoDelay = Duration.zero;
    server.silent = false;
    await waitFor(
      () =>
          client.connState.value == DaemonConnectionState.connected &&
          resyncCount == 1,
    );
  });

  test(
    'verifyLiveness trusts other inbound traffic over a slow probe',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);
      final WsDaemonClient client = WsDaemonClient(
        url: server.url,
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
        livenessProbeTimeout: const Duration(milliseconds: 300),
      );
      addTearDown(client.dispose);
      await client.connect();

      // The probe's answer is stuck behind large responses (download chunks),
      // but frames keep arriving: the socket is alive and must be kept.
      server.daemonInfoDelay = const Duration(seconds: 5);
      server.silent = true;
      final Future<void> probe = client.verifyLiveness();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      server.pushEvent('sess-1');
      await probe;
      expect(client.connState.value, DaemonConnectionState.connected);
      expect(server.connectionCount, 1);
    },
  );

  test('verifyLiveness keeps a healthy socket untouched', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      token: 'secret',
      reconnectBase: const Duration(milliseconds: 20),
      livenessProbeTimeout: const Duration(seconds: 5),
    );
    addTearDown(client.dispose);
    await client.connect();

    int resyncCount = 0;
    final StreamSubscription<void> resyncSub = client.resynced.listen(
      (void _) => resyncCount++,
    );
    addTearDown(resyncSub.cancel);

    await client.verifyLiveness();
    expect(client.connState.value, DaemonConnectionState.connected);
    expect(server.connectionCount, 1);
    // A healthy probe must not make every store refetch for no reason.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(resyncCount, 0);
  });

  test(
    'routes session.event / updated / removed notifications to streams',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);
      final WsDaemonClient client = WsDaemonClient(
        url: server.url,
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
      );
      addTearDown(client.dispose);
      await client.connect();

      final List<SessionEvent> events = <SessionEvent>[];
      final List<Session> updates = <Session>[];
      final List<String> removals = <String>[];
      int projectsChanged = 0;
      final StreamSubscription<SessionEvent> eventSub = client
          .sessionEvents('sess-1')
          .listen(events.add);
      final StreamSubscription<Session> updateSub = client.sessionUpdates
          .listen(updates.add);
      final StreamSubscription<String> removalSub = client.sessionRemovals
          .listen(removals.add);
      final StreamSubscription<void> projectSub = client.projectsChanged.listen(
        (void _) => projectsChanged++,
      );
      addTearDown(eventSub.cancel);
      addTearDown(updateSub.cancel);
      addTearDown(removalSub.cancel);
      addTearDown(projectSub.cancel);

      server.pushEvent('sess-1');
      server.pushEvent('sess-1');
      server.pushSessionUpdated();
      server.pushSessionRemoved('sess-1');
      server.pushProjectsChanged();
      await waitFor(
        () =>
            events.length >= 2 &&
            updates.length == 1 &&
            removals.length == 1 &&
            projectsChanged == 1,
      );

      expect(events, everyElement(isA<UserMessageEvent>()));
      expect(events[0].seq, lessThan(events[1].seq!));
      expect(updates.single.status, SessionStatus.running);
      expect(removals.single, 'sess-1');
      expect(projectsChanged, 1);

      // Per-session filters: events for sess-1 never leak onto sess-2.
      final List<SessionEvent> other = <SessionEvent>[];
      final StreamSubscription<SessionEvent> otherSub = client
          .sessionEvents('sess-2')
          .listen(other.add);
      addTearDown(otherSub.cancel);
      server.pushEvent('sess-1');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(other, isEmpty);
    },
  );

  test('reconnects after the server closes the socket', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      token: 'secret',
      reconnectBase: const Duration(milliseconds: 20),
    );
    addTearDown(client.dispose);
    await client.connect();
    expect(server.connectionCount, 1);

    final List<DaemonConnectionState> states = <DaemonConnectionState>[];
    client.connState.addListener(() {
      states.add(client.connState.value);
    });
    int resyncCount = 0;
    final StreamSubscription<void> resyncSub = client.resynced.listen(
      (void _) => resyncCount++,
    );
    addTearDown(resyncSub.cancel);

    await server.kick(); // server-side drop

    await waitFor(
      () =>
          client.connState.value == DaemonConnectionState.connected &&
          resyncCount == 1,
    );
    // The drop surfaced as reconnecting, then re-auth succeeded.
    expect(states, contains(DaemonConnectionState.reconnecting));
    expect(states.last, DaemonConnectionState.connected);
    expect(server.connectionCount, greaterThanOrEqualTo(2));

    // Live notifications flow again on the fresh socket.
    final List<SessionEvent> events = <SessionEvent>[];
    final StreamSubscription<SessionEvent> eventSub = client
        .sessionEvents('sess-1')
        .listen(events.add);
    addTearDown(eventSub.cancel);
    await waitFor(() => events.isNotEmpty);
  });

  test('ChatStore backfills missed history after a reconnect', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      token: 'secret',
      reconnectBase: const Duration(milliseconds: 20),
    );
    addTearDown(client.dispose);
    await client.connect();

    final ChatStore chat = ChatStore(clientFor: (String daemonId) => client);
    addTearDown(chat.dispose);
    chat.watchSession('d', 'sess-1');

    // Let several events flow and the initial history load settle.
    await waitFor(() => server.seq >= 5);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(chat.eventsFor('sess-1'), isNotEmpty);

    // Drop the socket. While the client is offline, the daemon keeps
    // producing events that reach _history only_ (recorded server-side, no
    // live socket to notify).
    final List<DaemonConnectionState> observed = <DaemonConnectionState>[];
    client.connState.addListener(() => observed.add(client.connState.value));
    await server.kick();
    await waitFor(() => observed.contains(DaemonConnectionState.reconnecting));
    server.pushEvent('sess-1');
    server.pushEvent('sess-1');
    final int offlineSeq = server.seq;

    await waitFor(
      () => client.connState.value == DaemonConnectionState.connected,
    );
    // The buffer must contain the offline events: only the resynced-triggered
    // history refetch can supply them (a live-only client would skip them).
    await waitFor(() {
      return chat
          .eventsFor('sess-1')
          .any((SessionEvent event) => event.seq == offlineSeq);
    });

    // No duplicates: the refetch dedupes against the already-buffered seqs.
    final List<int> seqs = <int>[
      for (final SessionEvent event in chat.eventsFor('sess-1')) event.seq!,
    ];
    expect(seqs, orderedEquals(seqs.toSet().toList()..sort()));
  });

  test('history pages backwards with beforeSeq and hasMore', () async {
    final TestDaemonServer server = await TestDaemonServer.start();
    addTearDown(server.close);
    final WsDaemonClient client = WsDaemonClient(
      url: server.url,
      token: 'secret',
      reconnectBase: const Duration(milliseconds: 20),
      historyDetail: SessionHistoryDetail.summary,
    );
    addTearDown(client.dispose);
    await client.connect();

    // Seed a quiet session's persisted history directly (the liveliness
    // timer only pushes events for 'sess-1').
    server.history['sess-paging'] = <Map<String, Object?>>[
      for (var i = 1; i <= 5; i++)
        <String, Object?>{'type': 'userMessage', 'text': 'm$i', 'seq': i},
    ];

    final ({List<SessionEvent> events, bool hasMore}) all = await client
        .history('sess-paging');
    expect(all.hasMore, isFalse);
    expect(all.events.map((SessionEvent e) => e.seq).toList(), <int>[
      1,
      2,
      3,
      4,
      5,
    ]);

    final ({List<SessionEvent> events, bool hasMore}) page1 = await client
        .history('sess-paging', limit: 2);
    expect(page1.hasMore, isTrue);
    expect(page1.events.map((SessionEvent e) => e.seq).toList(), <int>[4, 5]);

    final ({List<SessionEvent> events, bool hasMore}) page2 = await client
        .history('sess-paging', limit: 2, beforeSeq: 4);
    expect(page2.hasMore, isTrue);
    expect(page2.events.map((SessionEvent e) => e.seq).toList(), <int>[2, 3]);

    final ({List<SessionEvent> events, bool hasMore}) page3 = await client
        .history('sess-paging', limit: 2, beforeSeq: 2);
    expect(page3.hasMore, isFalse);
    expect(page3.events.map((SessionEvent e) => e.seq).toList(), <int>[1]);

    final ({List<SessionEvent> events, bool hasMore}) delta = await client
        .history('sess-paging', limit: 10, afterSeq: 3);
    expect(delta.hasMore, isFalse);
    expect(delta.events.map((SessionEvent e) => e.seq).toList(), <int>[4, 5]);
    expect(
      server.historyRequests,
      everyElement(
        allOf(containsPair('detail', 'summary'), containsPair('compact', true)),
      ),
    );
    expect(server.historyRequests.last, containsPair('afterSeq', 3));
  });

  test(
    'retryNow aborts a hung background handshake and connects immediately',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);

      final Completer<void> stalledReady = Completer<void>();
      bool stalledClosed = false;
      int attempts = 0;
      final WsDaemonClient client = WsDaemonClient(
        url: server.url,
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
        connectTimeout: const Duration(seconds: 30),
        channelFactory: (Uri uri) {
          attempts++;
          if (attempts == 2) {
            return _StalledFrameChannel(
              ready: stalledReady.future,
              onClose: () {
                stalledClosed = true;
              },
            );
          }
          return connectWebSocketFrameChannel(
            uri,
            connectTimeout: const Duration(seconds: 5),
          );
        },
      );
      addTearDown(client.dispose);

      await client.connect();
      expect(client.isConnected, isTrue);

      int resyncCount = 0;
      final StreamSubscription<void> resyncSub = client.resynced.listen(
        (void _) => resyncCount++,
      );
      addTearDown(resyncSub.cancel);

      // Drop the connection; the automatic reconnect starts on attempt 2 and
      // wedges in `channel.ready` (simulating a silent background packet drop).
      await server.kick();
      await waitFor(() => attempts == 2);
      expect(client.connState.value, DaemonConnectionState.reconnecting);

      // App resume / manual retry must supersede the wedged handshake rather
      // than joining it and staying yellow forever.
      client.retryNow();
      await waitFor(
        () =>
            client.connState.value == DaemonConnectionState.connected &&
            resyncCount == 1,
      );
      expect(stalledClosed, isTrue);
      expect(attempts, 3);

      // Even if the abandoned channel finishes `ready` late, it must not
      // disturb the live connection.
      stalledReady.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(client.isConnected, isTrue);
      final DaemonInfo info = await client.info();
      expect(info.version, '1.2.3');
    },
  );

  test(
    'retryNow aborts a hung auth.authenticate call and connects immediately',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);

      final WsDaemonClient client = WsDaemonClient(
        url: server.url,
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
        connectTimeout: const Duration(seconds: 30),
      );
      addTearDown(client.dispose);

      await client.connect();
      int resyncCount = 0;
      final StreamSubscription<void> resyncSub = client.resynced.listen(
        (void _) => resyncCount++,
      );
      addTearDown(resyncSub.cancel);

      // Stall authentication on the automatic reconnect after a drop.
      server.authDelay = const Duration(seconds: 30);
      await server.kick();
      await waitFor(() => server.authRequests == 2);
      expect(client.connState.value, DaemonConnectionState.reconnecting);

      // Restore normal auth and resume; retryNow must replace the stuck call.
      server.authDelay = Duration.zero;
      client.retryNow();
      await waitFor(
        () =>
            client.connState.value == DaemonConnectionState.connected &&
            resyncCount == 1,
      );
      expect(server.authRequests, greaterThanOrEqualTo(3));
    },
  );

  test(
    'connectTimeout bounds a blackholed HTTP upgrade handshake and retries',
    () async {
      // Accept TCP connections but never answer the HTTP Upgrade request.
      final ServerSocket blackhole = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final List<Socket> accepted = <Socket>[];
      final StreamSubscription<Socket> acceptSub = blackhole.listen(
        accepted.add,
      );
      addTearDown(() async {
        await acceptSub.cancel();
        for (final Socket s in accepted) {
          s.destroy();
        }
        await blackhole.close();
      });

      final WsDaemonClient client = WsDaemonClient(
        url: 'ws://127.0.0.1:${blackhole.port}/ws',
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
        connectTimeout: const Duration(milliseconds: 120),
      );
      addTearDown(client.dispose);

      await expectLater(client.connect(), throwsA(anything));
      expect(client.connState.value, DaemonConnectionState.failed);
      expect(accepted, isNotEmpty);
    },
  );

  test(
    'connectTimeout recovers automatically from a hung auth.authenticate',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);

      final WsDaemonClient client = WsDaemonClient(
        url: server.url,
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
        connectTimeout: const Duration(milliseconds: 120),
      );
      addTearDown(client.dispose);

      await client.connect();
      int resyncCount = 0;
      final StreamSubscription<void> resyncSub = client.resynced.listen(
        (void _) => resyncCount++,
      );
      addTearDown(resyncSub.cancel);

      server.authDelay = const Duration(seconds: 5);
      await server.kick();
      await waitFor(() => server.authRequests == 2);

      // Once the network recovers, the timed-out attempt tears down and the
      // next backoff retry lands automatically without manual intervention.
      server.authDelay = Duration.zero;
      await waitFor(
        () =>
            client.connState.value == DaemonConnectionState.connected &&
            resyncCount == 1,
      );
    },
  );

  test(
    'verifyLiveness does not hang when closing a dead channel never completes',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);

      int attempts = 0;
      final WsDaemonClient client = WsDaemonClient(
        url: server.url,
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
        livenessProbeTimeout: const Duration(milliseconds: 100),
        channelFactory: (Uri uri) {
          attempts++;
          final DaemonFrameChannel real = connectWebSocketFrameChannel(
            uri,
            connectTimeout: const Duration(seconds: 5),
          );
          if (attempts == 1) {
            return _UnclosableFrameChannel(real);
          }
          return real;
        },
      );
      addTearDown(client.dispose);

      await client.connect();
      int resyncCount = 0;
      final StreamSubscription<void> resyncSub = client.resynced.listen(
        (void _) => resyncCount++,
      );
      addTearDown(resyncSub.cancel);

      server.daemonInfoDelay = const Duration(seconds: 5);
      server.silent = true;
      await client.verifyLiveness();
      expect(client.connState.value, DaemonConnectionState.reconnecting);

      server.daemonInfoDelay = Duration.zero;
      server.silent = false;
      await waitFor(
        () =>
            client.connState.value == DaemonConnectionState.connected &&
            resyncCount == 1,
      );
    },
  );

  test(
    'in-flight connect caller follows a retryNow replacement attempt',
    () async {
      final TestDaemonServer server = await TestDaemonServer.start();
      addTearDown(server.close);

      final Completer<void> stalledReady = Completer<void>();
      int attempts = 0;
      final WsDaemonClient client = WsDaemonClient(
        url: server.url,
        token: 'secret',
        reconnectBase: const Duration(milliseconds: 20),
        connectTimeout: const Duration(seconds: 30),
        channelFactory: (Uri uri) {
          attempts++;
          if (attempts == 1) {
            return _StalledFrameChannel(ready: stalledReady.future);
          }
          return connectWebSocketFrameChannel(
            uri,
            connectTimeout: const Duration(seconds: 5),
          );
        },
      );
      addTearDown(client.dispose);

      final Future<void> initialConnect = client.connect();
      await waitFor(() => attempts == 1);

      client.retryNow();
      await initialConnect;
      expect(client.isConnected, isTrue);
      expect(attempts, 2);
    },
  );

  test(
    'Buddy list decoders skip entries with unrecognized future enum or event tags',
    () async {
      final HttpServer http = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => http.close(force: true));

      final List<WebSocket> sockets = <WebSocket>[];
      final List<RpcPeer> peers = <RpcPeer>[];
      addTearDown(() async {
        for (final RpcPeer p in peers) {
          await p.close();
        }
        for (final WebSocket s in sockets) {
          await s.close();
        }
      });

      http.listen((HttpRequest request) async {
        final WebSocket socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        final RpcPeer peer = RpcPeer(
          incoming: socket.map((Object? m) => jsonDecode(m as String)),
          send: (Object? m) => socket.add(jsonEncode(m)),
        );
        peers.add(peer);
        peer.registerHandler('buddies.turns', (Map<String, Object?> _) {
          return <String, Object?>{
            'turns': <Map<String, Object?>>[
              <String, Object?>{
                'id': 't-future',
                'providerId': 'claude',
                'source': 'future_source_v99',
                'spoke': false,
                'status': 'completed',
                'startedAt': '2026-12-15T00:00:00.000Z',
              },
              <String, Object?>{
                'id': 't-known',
                'providerId': 'claude',
                'source': 'heartbeat',
                'spoke': true,
                'status': 'completed',
                'startedAt': '2026-12-15T00:01:00.000Z',
              },
            ],
          };
        });
        peer.registerHandler('buddies.watchers.list', (
          Map<String, Object?> _,
        ) {
          return <String, Object?>{
            'watchers': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'w-future',
                'name': 'Future',
                'script': 'echo hi',
                'matchKind': 'future_matcher_v99',
                'createdAt': '2026-12-15T00:00:00.000Z',
                'updatedAt': '2026-12-15T00:00:00.000Z',
              },
              <String, Object?>{
                'id': 'w-known',
                'name': 'Known',
                'script': 'echo ok',
                'matchKind': 'non_empty',
                'createdAt': '2026-12-15T00:00:00.000Z',
                'updatedAt': '2026-12-15T00:00:00.000Z',
              },
            ],
          };
        });
        peer.registerHandler('buddies.history', (Map<String, Object?> _) {
          return <String, Object?>{
            'events': <Map<String, Object?>>[
              <String, Object?>{
                'type': 'futureEventV99',
                'seq': 1,
                'timestamp': '2026-12-15T00:00:00.000Z',
              },
              <String, Object?>{
                'type': 'agentMessageChunk',
                'text': 'Visible reply',
                'messageId': 'm1',
                'seq': 2,
                'timestamp': '2026-12-15T00:01:00.000Z',
              },
            ],
            'hasMore': false,
          };
        });
      });

      final WsDaemonClient client = WsDaemonClient(
        url: 'ws://127.0.0.1:${http.port}/ws',
      );
      addTearDown(client.dispose);
      await client.connect();

      final List<BuddyTurn> turns = await client.listBuddyTurns('b1');
      expect(turns.map((BuddyTurn t) => t.id), equals(<String>['t-known']));

      final List<BuddyWatcher> watchers = await client.listBuddyWatchers('b1');
      expect(
        watchers.map((BuddyWatcher w) => w.id),
        equals(<String>['w-known']),
      );

      final BuddyHistoryPage page = await client.buddyHistory('b1');
      expect(page.events, hasLength(1));
      expect(
        (page.events.single as AgentMessageChunkEvent).text,
        equals('Visible reply'),
      );
    },
  );
}

class _StalledFrameChannel implements DaemonFrameChannel {
  _StalledFrameChannel({required this.ready, this.onClose});

  @override
  final Future<void> ready;
  final void Function()? onClose;
  final StreamController<Object?> _stream = StreamController<Object?>();

  @override
  Stream<Object?> get stream => _stream.stream;

  @override
  void add(Object? data) {}

  @override
  Future<void> close() async {
    onClose?.call();
    if (!_stream.isClosed) unawaited(_stream.close());
  }
}

class _UnclosableFrameChannel implements DaemonFrameChannel {
  _UnclosableFrameChannel(this._inner);

  final DaemonFrameChannel _inner;

  @override
  Future<void> get ready => _inner.ready;

  @override
  Stream<Object?> get stream => _inner.stream;

  @override
  void add(Object? data) => _inner.add(data);

  @override
  Future<void> close() {
    // Simulate a half-dead socket whose close handshake never completes.
    unawaited(_inner.close());
    return Completer<void>().future;
  }
}
