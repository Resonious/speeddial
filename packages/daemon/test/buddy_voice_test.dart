import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:speeddial_daemon/src/acp/acp_client.dart';
import 'package:speeddial_daemon/src/acp/acp_types.dart';
import 'package:speeddial_daemon/src/agents/agent_client.dart';
import 'package:speeddial_daemon/src/buddy/buddy_engine.dart';
import 'package:speeddial_daemon/src/buddy/buddy_store.dart';
import 'package:speeddial_daemon/src/buddy/buddy_voice.dart';
import 'package:speeddial_daemon/src/engine/session_engine.dart';
import 'package:speeddial_daemon/src/mcp/mcp_upstream.dart';
import 'package:speeddial_daemon/src/providers/provider_registry.dart';
import 'package:speeddial_daemon/src/server/ws_server.dart';
import 'package:speeddial_daemon/src/store/daemon_store.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:sqlite3/sqlite3.dart' hide Session;
import 'package:test/test.dart';

class _FakeVoiceMcpUpstream implements McpUpstreamConnection {
  _FakeVoiceMcpUpstream(this.serverName, this.calledTools);

  final String serverName;
  final List<({String name, Map<String, Object?> args})> calledTools;

  @override
  Future<List<Map<String, Object?>>> listTools() async => <Map<String, Object?>>[
    <String, Object?>{
      'name': 'list_issues',
      'description': 'List open issues',
      'inputSchema': <String, Object?>{
        'type': 'object',
        'additionalProperties': false,
        'properties': <String, Object?>{
          'team': <String, Object?>{'type': 'string'},
        },
      },
    },
  ];

  @override
  Future<Map<String, Object?>> callTool(
    String name,
    Map<String, Object?> arguments,
  ) async {
    calledTools.add((name: name, args: arguments));
    return <String, Object?>{
      'content': <Object?>[
        <String, Object?>{
          'type': 'text',
          'text': '{"server":"$serverName","tool":"$name","team":"${arguments['team']}"}',
        },
      ],
    };
  }

  @override
  Future<void> close() async {}
}

class _RecordingAgentClient implements AgentClient {
  _RecordingAgentClient(this.prompts);

  final List<String> prompts;
  final StreamController<AcpSessionUpdate> _updates =
      StreamController<AcpSessionUpdate>.broadcast();
  bool _closed = false;
  int _counter = 0;

  @override
  Future<InitializeResult> get initialized => Future<InitializeResult>.value(
    const InitializeResult(
      protocolVersion: 1,
      agentCapabilities: <String, Object?>{},
      authMethods: <String>[],
    ),
  );

  @override
  Stream<String> get stderrLines => const Stream<String>.empty();

  @override
  Future<void> authenticate(String methodId) async {}

  @override
  bool get isClosed => _closed;

  @override
  bool get supportsSteering => false;

  @override
  Future<void> steer(
    String sessionId,
    List<Map<String, Object?>> promptBlocks,
  ) async {
    throw UnsupportedError('no steering');
  }

  @override
  Future<({String sessionId, List<AcpConfigOption> configOptions})> newSession({
    required String cwd,
    List<Map<String, Object?>> mcpServers = const <Map<String, Object?>>[],
    String? model,
    String? provider,
    SessionSandboxMode? sandboxMode,
    bool yolo = false,
    bool shortPrompt = false,
  }) async => (
    sessionId: 'fake-sess-${++_counter}',
    configOptions: const <AcpConfigOption>[],
  );

  @override
  Future<List<AcpConfigOption>> loadSession({
    required String sessionId,
    required String cwd,
    SessionSandboxMode? sandboxMode,
    List<Map<String, Object?>> mcpServers = const <Map<String, Object?>>[],
    bool yolo = false,
    bool shortPrompt = false,
  }) async => const <AcpConfigOption>[];

  @override
  Future<PromptResult> prompt(
    String sessionId,
    List<Map<String, Object?>> content,
  ) async {
    final String text = content
        .where((Map<String, Object?> b) => b['type'] == 'text')
        .map((Map<String, Object?> b) => b['text'] as String? ?? '')
        .join('\n');
    prompts.add(text);
    _updates.add(
      const AcpAgentMessageChunk(
        text: 'Got it from the call!',
        messageId: 'msg-1',
      ),
    );
    return const PromptResult(stopReason: 'end_turn');
  }

  @override
  Future<void> cancel(String sessionId) async {}

  @override
  Future<List<AcpConfigOption>> setConfigOption(
    String sessionId,
    String configId,
    String value,
  ) async => const <AcpConfigOption>[];

  @override
  Stream<AcpSessionUpdate> sessionUpdates(String sessionId) => _updates.stream;

  @override
  Future<void> dispose() async {
    _closed = true;
    await _updates.close();
  }
}

void main() {
  group('Gemini voice schema & transcript helpers', () {
    test('sanitizeGeminiToolParameters strips unsupported JSON schema fields', () {
      final Map<String, Object?> sanitized = sanitizeGeminiToolParameters(
        <String, Object?>{
          r'$schema': 'https://json-schema.org/draft/2020-12/schema',
          'type': 'object',
          'additionalProperties': false,
          r'$defs': <String, Object?>{
            'Filter': <String, Object?>{
              'type': 'object',
              'properties': <String, Object?>{
                'state': <String, Object?>{
                  'type': <String>['string', 'null'],
                  'enum': <String>['open', 'closed'],
                },
              },
              'additionalProperties': false,
            },
          },
          'properties': <String, Object?>{
            'query': <String, Object?>{
              'anyOf': <Object?>[
                <String, Object?>{'type': 'string', 'description': 'Search term'},
                <String, Object?>{'type': 'null'},
              ],
            },
            'filter': <String, Object?>{r'$ref': r'#/$defs/Filter'},
            'tags': <String, Object?>{'type': 'array'},
          },
          'required': <String>['query', 'missing_prop'],
        },
      );

      expect(sanitized.containsKey(r'$schema'), isFalse);
      expect(sanitized.containsKey('additionalProperties'), isFalse);
      expect(sanitized.containsKey(r'$defs'), isFalse);
      expect(sanitized['required'], equals(<String>['query']));

      final Map<String, Object?> props =
          sanitized['properties']! as Map<String, Object?>;
      expect((props['query']! as Map)['type'], equals('string'));
      expect(
        (props['tags']! as Map)['items'],
        equals(<String, Object?>{'type': 'string'}),
      );
      final Map<String, Object?> filterProps =
          ((props['filter']! as Map)['properties']! as Map)
              .cast<String, Object?>();
      expect((filterProps['state']! as Map)['type'], equals('string'));
      expect(
        (filterProps['state']! as Map)['enum'],
        equals(<String>['open', 'closed']),
      );
    });

    test('buildGeminiVoiceToolDeclarations defers managed MCP tools past cap', () {
      final List<Map<String, Object?>> mcpTools = <Map<String, Object?>>[
        <String, Object?>{
          'name': 'start_session',
          'description': 'Start a session',
          'inputSchema': <String, Object?>{'type': 'object', 'properties': {}},
        },
        <String, Object?>{
          'name': 'discover_mcp_tools',
          'description': 'Discover tools',
          'inputSchema': <String, Object?>{'type': 'object', 'properties': {}},
        },
        for (int i = 0; i < 15; i++)
          <String, Object?>{
            'name': 'Linear__tool_$i',
            'description': 'Managed tool $i',
            'inputSchema': <String, Object?>{'type': 'object', 'properties': {}},
          },
      ];

      final underCap = buildGeminiVoiceToolDeclarations(
        localTools: kBuddyVoiceLocalTools,
        mcpTools: mcpTools,
        maxTools: 40,
      );
      expect(underCap.deferredNames, isEmpty);
      expect(underCap.declaredNames.contains('Linear__tool_0'), isTrue);
      expect(underCap.declaredNames.contains('start_session'), isTrue);
      expect(underCap.declaredNames.contains('end_call'), isTrue);

      final overCap = buildGeminiVoiceToolDeclarations(
        localTools: kBuddyVoiceLocalTools,
        mcpTools: mcpTools,
        maxTools: 12,
      );
      expect(overCap.deferredNames, hasLength(15));
      expect(overCap.declaredNames.contains('start_session'), isTrue);
      expect(overCap.declaredNames.contains('discover_mcp_tools'), isTrue);
      expect(overCap.declaredNames.contains('Linear__tool_0'), isFalse);
    });

    test('coalesceVoiceTranscript deduplicates by id and merges speaker bursts', () {
      final DateTime t = DateTime.utc(2026, 12, 24, 8, 0);
      final turns = coalesceVoiceTranscript(<BuddyVoiceTranscriptSegment>[
        BuddyVoiceTranscriptSegment(
          id: 'u1',
          speaker: 'user',
          text: 'Hey buddy',
          timestamp: t,
        ),
        BuddyVoiceTranscriptSegment(
          id: 'u1',
          speaker: 'user',
          text: 'Hey buddy,',
          timestamp: t.add(const Duration(milliseconds: 200)),
        ),
        BuddyVoiceTranscriptSegment(
          id: 'u2',
          speaker: 'user',
          text: 'check my linear tickets.',
          timestamp: t.add(const Duration(seconds: 1)),
        ),
        BuddyVoiceTranscriptSegment(
          id: 'b1',
          speaker: 'buddy',
          text: 'On it — looking now.',
          timestamp: t.add(const Duration(seconds: 2)),
        ),
      ]);

      expect(turns, hasLength(2));
      expect(turns[0].speaker, equals('user'));
      expect(turns[0].text, equals('Hey buddy, check my linear tickets.'));
      expect(turns[1].speaker, equals('buddy'));
      expect(turns[1].text, equals('On it — looking now.'));
    });
  });

  group('BuddyStore voice DB helpers & migration', () {
    late Directory tmpDir;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('speeddial_buddy_voice_db_');
    });

    tearDown(() {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    test('migrates pre-voice_call buddy.db and enforces read-only SQL queries', () {
      final String dbPath = p.join(tmpDir.path, 'legacy', 'buddy.db');
      Directory(p.dirname(dbPath)).createSync(recursive: true);
      final Database raw = sqlite3.open(dbPath);
      raw.execute('''
        CREATE TABLE messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          role TEXT NOT NULL CHECK (role IN ('user', 'buddy')),
          content TEXT NOT NULL,
          source TEXT NOT NULL DEFAULT 'buddy'
            CHECK (source IN ('user', 'heartbeat', 'watcher', 'sub_session', 'reflection', 'buddy')),
          watcher_id TEXT,
          turn_id TEXT NOT NULL DEFAULT '',
          attachments_json TEXT NOT NULL DEFAULT '[]',
          created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
        ) STRICT;
      ''');
      raw.execute('''
        CREATE TABLE turns (
          id TEXT PRIMARY KEY,
          provider_session_id TEXT,
          provider_id TEXT NOT NULL,
          model TEXT,
          source TEXT NOT NULL CHECK (source IN ('user', 'heartbeat', 'watcher', 'sub_session', 'reflection')),
          watcher_id TEXT,
          watcher_name TEXT,
          spoke INTEGER NOT NULL DEFAULT 0 CHECK (spoke IN (0, 1)),
          status TEXT NOT NULL,
          input_tokens INTEGER,
          output_tokens INTEGER,
          cache_read_tokens INTEGER,
          cost TEXT,
          started_at TEXT NOT NULL,
          finished_at TEXT
        ) STRICT;
      ''');
      raw.execute('CREATE TABLE custom_notes (k TEXT PRIMARY KEY, v TEXT) STRICT;');
      raw.execute("INSERT INTO custom_notes (k, v) VALUES ('proj', 'speeddial');");
      raw.close();

      final BuddyStore store = BuddyStore(dbPath);
      addTearDown(store.dispose);

      store.insertMessage(
        role: 'buddy',
        content: '[Voice call] Discussed deployment checklist',
        source: BuddyTurnSource.voiceCall.wire,
        turnId: 'call-1',
      );
      final List<BuddyMessageRecord> found = store.searchMessages('deployment');
      expect(found, hasLength(1));
      expect(found.single.source, equals('voice_call'));

      final List<Map<String, Object?>> tables = store.listTables();
      expect(
        tables.any((Map<String, Object?> t) => t['name'] == 'custom_notes'),
        isTrue,
      );

      final Map<String, Object?> queryRes = store.runReadOnlyQuery(
        'SELECT k, v FROM custom_notes',
      );
      expect(queryRes['rowCount'], equals(1));
      expect(
        (queryRes['rows']! as List).first,
        equals(<String, Object?>{'k': 'proj', 'v': 'speeddial'}),
      );

      expect(
        () => store.runReadOnlyQuery(
          "INSERT INTO custom_notes (k, v) VALUES ('bad', 'nope')",
        ),
        throwsA(isA<SqliteException>()),
      );
    });
  });

  group('BuddyEngine voice call lifecycle', () {
    late Directory tmpDir;
    late DaemonStore daemonStore;
    late DateTime fakeNow;
    late List<({Uri uri, Map<String, Object?> body})> httpRequests;
    late List<String> agentPrompts;
    late List<({String name, Map<String, Object?> args})> mcpCalls;
    late bool mcpClosed;
    late BuddyEngine engine;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('speeddial_buddy_voice_');
      daemonStore = DaemonStore(p.join(tmpDir.path, 'speeddial.db'));
      fakeNow = DateTime.utc(2026, 12, 24, 9, 0, 0);
      httpRequests = <({Uri uri, Map<String, Object?> body})>[];
      agentPrompts = <String>[];
      mcpCalls = <({String name, Map<String, Object?> args})>[];
      mcpClosed = false;

      int interactionCounter = 0;
      int tokenCounter = 0;
      final GeminiLiveInteractionsClient voiceClient =
          GeminiLiveInteractionsClient(
            baseUrl: 'https://fake.gemini.test/v1beta',
            httpPost: (
              Uri uri, {
              required Map<String, String> headers,
              required String body,
            }) async {
              expect(headers['x-goog-api-key'], equals('test-gemini-key'));
              final Map<String, Object?> decoded =
                  (jsonDecode(body) as Map).cast<String, Object?>();
              httpRequests.add((uri: uri, body: decoded));
              if (uri.path.endsWith('/interactions')) {
                interactionCounter += 1;
                return (
                  statusCode: 200,
                  body: jsonEncode(<String, Object?>{
                    'id': 'interactions/int_$interactionCounter',
                  }),
                );
              }
              if (uri.path.endsWith('/auth_tokens')) {
                tokenCounter += 1;
                return (
                  statusCode: 200,
                  body: jsonEncode(<String, Object?>{
                    'auth_token': 'auth_tokens/tok_$tokenCounter',
                  }),
                );
              }
              return (
                statusCode: 404,
                body: '{"error":{"message":"not found"}}',
              );
            },
          );

      final ProviderRegistry providers = ProviderRegistry(
        configOverrides: const <String, Object?>{
          'providers': <String, Object?>{
            'fake': <String, Object?>{
              'name': 'Fake',
              'command': <String>['fake'],
            },
          },
        },
        modelsProbe: (_) async => const <String>[],
        catalogProbe: (_) async => const <String>[],
      );

      engine = BuddyEngine(
        store: daemonStore,
        providers: providers,
        now: () => fakeNow,
        voiceClient: voiceClient,
        voiceProcessEnvironment: const <String, String>{},
        voiceOrphanTimeout: const Duration(minutes: 5),
        agentSpawner: ({
          required ProviderSpec spec,
          required String cwd,
          required Map<String, String>? environment,
          required String? systemPromptAppend,
          required AgentPermissionHandler requestPermission,
          required AgentQuestionHandler requestQuestions,
          required AcpReadTextFileHandler readTextFile,
          required AcpWriteTextFileHandler writeTextFile,
        }) => _RecordingAgentClient(agentPrompts),
        voiceMcpFactory: (Buddy buddy) => BuddyVoiceMcpHandle(
          listTools: ({bool waitFull = false}) async => <String, Object?>{
            'tools': <Map<String, Object?>>[
              <String, Object?>{
                'name': 'start_session',
                'description': 'Start a SpeedDial coding session',
                'inputSchema': <String, Object?>{
                  'type': 'object',
                  'properties': <String, Object?>{
                    'projectId': <String, Object?>{'type': 'string'},
                    'prompt': <String, Object?>{'type': 'string'},
                  },
                  'required': <String>['projectId', 'prompt'],
                },
              },
              <String, Object?>{
                'name': 'Linear__list_issues',
                'description': 'List Linear issues',
                'inputSchema': <String, Object?>{
                  'type': 'object',
                  'properties': <String, Object?>{
                    'team': <String, Object?>{'type': 'string'},
                  },
                },
              },
            ],
          },
          callTool: (String name, Map<String, Object?> arguments) async {
            mcpCalls.add((name: name, args: arguments));
            return <String, Object?>{
              'content': <Object?>[
                <String, Object?>{
                  'type': 'text',
                  'text': '{"ok":true,"tool":"$name"}',
                },
              ],
            };
          },
          close: () async {
            mcpClosed = true;
          },
        ),
      );
    });

    tearDown(() async {
      await engine.dispose();
      daemonStore.dispose();
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    test('fails with provider unavailable when no Gemini API key is configured', () async {
      expect(engine.isVoiceAvailable, isFalse);
      final Buddy buddy = await engine.createBuddy(
        name: 'Walk Buddy',
        providerId: 'fake',
      );
      await expectLater(
        engine.startVoiceCall(buddy.id),
        throwsA(
          isA<DaemonError>().having(
            (DaemonError e) => e.code,
            'code',
            kErrProviderUnavailable,
          ),
        ),
      );
    });

    test(
      'full voice call seeds history, exposes MCP + DB tools, persists transcript, and rotates harness',
      () async {
        daemonStore.updateDaemonEnvironment(
          set: const <String, String>{'GEMINI_API_KEY': 'test-gemini-key'},
        );
        expect(engine.isVoiceAvailable, isTrue);

        final Buddy buddy = await engine.createBuddy(
          name: 'Walk Buddy',
          providerId: 'fake',
          persona: 'Sharp walking companion',
          voiceModel: 'gemini-live-duplex-1',
          voiceName: 'Fola',
        );

        await engine.sendMessage(buddy.id, text: 'Remember we are shipping v2.');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(agentPrompts, hasLength(1));

        final BuddyVoiceCallSession call = await engine.startVoiceCall(buddy.id);
        expect(call.interactionId, equals('int_1'));
        expect(call.authToken, equals('auth_tokens/tok_1'));
        expect(
          call.webrtcUrl,
          equals('https://fake.gemini.test/v1beta/interactions/int_1:webrtc'),
        );
        expect(engine.isBusy, isTrue);
        expect(engine.getBuddy(buddy.id)!.status, equals(BuddyStatus.onCall));

        final Map<String, Object?> createBody = httpRequests.first.body;
        expect(createBody['model'], equals('gemini-live-duplex-1'));
        expect(createBody['store'], isFalse);
        expect(createBody.containsKey('input'), isFalse);
        expect(createBody.containsKey('input_mode'), isFalse);
        final String sysInstr = createBody['system_instruction']! as String;
        expect(sysInstr, contains('READ-ONLY BACKGROUND CONTEXT'));
        expect(sysInstr, contains('shipping v2'));
        expect(sysInstr, contains('stay completely silent'));
        expect(sysInstr, contains('NEVER deny, hide'));
        final List<String> declaredToolNames =
            (createBody['tools']! as List)
                .map((Object? t) => (t! as Map)['name'] as String)
                .toList();
        expect(declaredToolNames, contains('search_buddy_messages'));
        expect(declaredToolNames, contains('query_buddy_db'));
        expect(declaredToolNames, contains('start_session'));
        expect(declaredToolNames, contains('Linear__list_issues'));
        expect(declaredToolNames, contains('end_call'));

        await expectLater(
          engine.startVoiceCall(buddy.id),
          throwsA(
            isA<DaemonError>().having(
              (DaemonError e) => e.code,
              'code',
              kErrConflict,
            ),
          ),
        );
        await expectLater(
          engine.sendMessage(buddy.id, text: 'hello'),
          throwsA(
            isA<DaemonError>().having(
              (DaemonError e) => e.code,
              'code',
              kErrConflict,
            ),
          ),
        );

        final BuddyVoiceToolResult searchRes = await engine.executeVoiceToolCall(
          buddy.id,
          callId: call.callId,
          toolCallId: 'fc_1',
          name: 'search_buddy_messages',
          arguments: const <String, Object?>{'query': 'shipping'},
        );
        expect(searchRes.isError, isFalse);
        expect(searchRes.output, contains('shipping v2'));

        final BuddyVoiceToolResult memoRes = await engine.executeVoiceToolCall(
          buddy.id,
          callId: call.callId,
          toolCallId: 'fc_2',
          name: 'upsert_memo',
          arguments: const <String, Object?>{
            'key': 'walk-note',
            'content': 'Check CI latency tomorrow',
          },
        );
        expect(memoRes.isError, isFalse);
        expect(engine.listMemos(buddy.id), hasLength(1));

        final BuddyVoiceToolResult mcpRes = await engine.executeVoiceToolCall(
          buddy.id,
          callId: call.callId,
          toolCallId: 'fc_3',
          name: 'Linear__list_issues',
          arguments: const <String, Object?>{'team': 'ENG'},
        );
        expect(mcpRes.isError, isFalse);
        expect(mcpCalls.single.name, equals('Linear__list_issues'));

        final BuddyVoiceToolResult endToolRes = await engine.executeVoiceToolCall(
          buddy.id,
          callId: call.callId,
          toolCallId: 'fc_4',
          name: 'end_call',
          arguments: const <String, Object?>{'reason': 'user said bye'},
        );
        expect(endToolRes.endCall, isTrue);

        final int accepted = engine.appendVoiceTranscript(
          buddy.id,
          callId: call.callId,
          segments: <BuddyVoiceTranscriptSegment>[
            BuddyVoiceTranscriptSegment(
              id: 'tr_1',
              speaker: 'user',
              text: 'Let us prioritize the Android background audio fix.',
              timestamp: fakeNow.add(const Duration(seconds: 20)),
            ),
            BuddyVoiceTranscriptSegment(
              id: 'tr_2',
              speaker: 'buddy',
              text: 'Got it, I saved a memo and checked Linear.',
              timestamp: fakeNow.add(const Duration(seconds: 28)),
            ),
          ],
        );
        expect(accepted, equals(2));

        final BuddyVoiceTokenRefresh refreshed = await engine.refreshVoiceToken(
          buddy.id,
          callId: call.callId,
          newInteraction: true,
        );
        expect(refreshed.interactionId, equals('int_2'));
        expect(refreshed.authToken, equals('auth_tokens/tok_2'));
        final Map<String, Object?> replaceBody = httpRequests
            .where((r) => r.uri.path.endsWith('/interactions'))
            .last
            .body;
        expect(replaceBody.containsKey('input'), isFalse);
        expect(replaceBody.containsKey('input_mode'), isFalse);
        expect(
          replaceBody['system_instruction'] as String,
          contains('Android background audio fix'),
        );

        fakeNow = fakeNow.add(const Duration(minutes: 2));
        final BuddyTurn finishedTurn = await engine.endVoiceCall(
          buddy.id,
          callId: call.callId,
          reason: 'user said bye',
        );
        expect(finishedTurn.source, equals(BuddyTurnSource.voiceCall));
        expect(finishedTurn.status, equals('completed'));
        expect(finishedTurn.spoke, isTrue);
        expect(finishedTurn.cost, equals('0.1800'));
        expect(mcpClosed, isTrue);
        expect(engine.isBusy, isFalse);
        expect(engine.getBuddy(buddy.id)!.status, equals(BuddyStatus.idle));

        await engine.sendMessage(buddy.id, text: 'Follow up on our walk');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(agentPrompts, hasLength(2));
        expect(agentPrompts.last, contains('Android background audio fix'));
      },
    );

    test('orphan sweeper finalizes abandoned voice calls after timeout', () async {
      daemonStore.updateDaemonEnvironment(
        set: const <String, String>{'GEMINI_API_KEY': 'test-gemini-key'},
      );
      final Buddy buddy = await engine.createBuddy(
        name: 'Sweep Buddy',
        providerId: 'fake',
      );
      final BuddyVoiceCallSession call = await engine.startVoiceCall(buddy.id);
      engine.appendVoiceTranscript(
        buddy.id,
        callId: call.callId,
        segments: <BuddyVoiceTranscriptSegment>[
          BuddyVoiceTranscriptSegment(
            id: 's1',
            speaker: 'user',
            text: 'Testing drop recovery',
            timestamp: fakeNow,
          ),
        ],
      );

      fakeNow = fakeNow.add(const Duration(minutes: 6));
      await engine.sweepOrphanVoiceCallsOnce();

      expect(engine.isBusy, isFalse);
      expect(engine.getBuddy(buddy.id)!.status, equals(BuddyStatus.idle));
      expect(
        engine.listTurns(buddy.id).first.source,
        equals(BuddyTurnSource.voiceCall),
      );
    });
  });

  group('SpeedDialServer buddies.call.* RPC & in-process MCP wiring', () {
    late Directory tmpDir;
    late DaemonStore store;
    late SpeedDialServer server;
    late RpcPeer rpc;
    late WebSocket ws;
    late List<({String name, Map<String, Object?> args})> upstreamCalls;

    setUp(() async {
      tmpDir = Directory.systemTemp.createTempSync('speeddial_voice_rpc_');
      store = DaemonStore(p.join(tmpDir.path, 'speeddial.db'));
      store.updateDaemonEnvironment(
        set: const <String, String>{'GEMINI_API_KEY': 'rpc-test-key'},
      );
      upstreamCalls = <({String name, Map<String, Object?> args})>[];
      final ProviderRegistry providers = ProviderRegistry(
        configOverrides: const <String, Object?>{
          'providers': <String, Object?>{
            'fake': <String, Object?>{
              'name': 'Fake',
              'command': <String>['fake'],
            },
          },
        },
        modelsProbe: (_) async => const <String>[],
        catalogProbe: (_) async => const <String>[],
      );
      final SessionEngine sessionEngine = SessionEngine(
        store: store,
        providers: providers,
      );
      final GeminiLiveInteractionsClient voiceClient =
          GeminiLiveInteractionsClient(
            baseUrl: 'https://fake.gemini.test/v1beta',
            httpPost: (
              Uri uri, {
              required Map<String, String> headers,
              required String body,
            }) async {
              if (uri.path.endsWith('/interactions')) {
                return (
                  statusCode: 200,
                  body: '{"id":"int_rpc_1"}',
                );
              }
              return (
                statusCode: 200,
                body: '{"auth_token":"auth_tokens/rpc_tok_1"}',
              );
            },
          );
      final BuddyEngine buddies = BuddyEngine(
        store: store,
        providers: providers,
        voiceClient: voiceClient,
        voiceProcessEnvironment: const <String, String>{},
      );
      server = await SpeedDialServer.bind(
        host: '127.0.0.1',
        port: 0,
        engine: sessionEngine,
        store: store,
        providers: providers,
        buddies: buddies,
        mcpConnector: (StoredMcpServer srv, String cwd) async =>
            _FakeVoiceMcpUpstream(srv.profile.name, upstreamCalls),
      );
      ws = await WebSocket.connect('ws://127.0.0.1:${server.port}/ws');
      rpc = RpcPeer(
        incoming: ws.map((Object? frame) => jsonDecode(frame! as String)),
        send: (Object? frame) => ws.add(jsonEncode(frame)),
      );
    });

    tearDown(() async {
      await rpc.close();
      await ws.close();
      await server.close();
      store.dispose();
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    test('exposes voiceAvailable and proxies Buddy MCP tools through buddies.call.*', () async {
      final DaemonInfo info = DaemonInfo.fromJson(
        ((await rpc.call('daemon.info'))! as Map).cast<String, Object?>(),
      );
      expect(info.voiceAvailable, isTrue);

      final Map<String, Object?> created =
          ((await rpc.call('buddies.create', <String, Object?>{
                'name': 'Field Buddy',
                'providerId': 'fake',
                'voiceModel': 'gemini-live-duplex-1',
                'voiceName': 'Fola',
              }))!
              as Map).cast<String, Object?>();
      final Buddy buddy = Buddy.fromJson(
        (created['buddy']! as Map).cast<String, Object?>(),
      );
      expect(buddy.voiceModel, equals('gemini-live-duplex-1'));
      expect(buddy.voiceName, equals('Fola'));

      // Register a Buddy-scoped MCP server so the voice call automatically gets it.
      await rpc.call('mcp.create', <String, Object?>{
        'name': 'Linear',
        'buddyIds': <String>[buddy.id],
        'transport': 'stdio',
        'enabled': true,
        'command': 'fake-linear-mcp',
      });

      final Map<String, Object?> startRes =
          ((await rpc.call('buddies.call.start', <String, Object?>{
                'buddyId': buddy.id,
              }))!
              as Map).cast<String, Object?>();
      final BuddyVoiceCallSession call = BuddyVoiceCallSession.fromJson(
        (startRes['call']! as Map).cast<String, Object?>(),
      );
      expect(call.interactionId, equals('int_rpc_1'));
      expect(call.authToken, equals('auth_tokens/rpc_tok_1'));

      // Invoke the Buddy-scoped MCP server tool through buddies.call.toolCall!
      final Map<String, Object?> toolResRaw =
          ((await rpc.call('buddies.call.toolCall', <String, Object?>{
                'buddyId': buddy.id,
                'callId': call.callId,
                'toolCallId': 'fc_mcp_1',
                'name': 'Linear__list_issues',
                'arguments': <String, Object?>{'team': 'CORE'},
              }))!
              as Map).cast<String, Object?>();
      final BuddyVoiceToolResult toolRes = BuddyVoiceToolResult.fromJson(
        (toolResRaw['result']! as Map).cast<String, Object?>(),
      );
      expect(toolRes.isError, isFalse);
      expect(toolRes.output, contains('CORE'));
      expect(upstreamCalls.single.name, equals('list_issues'));

      // Also invoke built-in SpeedDial search_projects tool.
      final Map<String, Object?> projResRaw =
          ((await rpc.call('buddies.call.toolCall', <String, Object?>{
                'buddyId': buddy.id,
                'callId': call.callId,
                'toolCallId': 'fc_sd_1',
                'name': 'search_projects',
                'arguments': const <String, Object?>{},
              }))!
              as Map).cast<String, Object?>();
      final BuddyVoiceToolResult projRes = BuddyVoiceToolResult.fromJson(
        (projResRaw['result']! as Map).cast<String, Object?>(),
      );
      expect(projRes.isError, isFalse);

      // End call with final transcript segment.
      final Map<String, Object?> endResRaw =
          ((await rpc.call('buddies.call.end', <String, Object?>{
                'buddyId': buddy.id,
                'callId': call.callId,
                'segments': <Map<String, Object?>>[
                  BuddyVoiceTranscriptSegment(
                    id: 's1',
                    speaker: 'user',
                    text: 'Thanks buddy!',
                    timestamp: DateTime.now().toUtc(),
                  ).toJson(),
                ],
              }))!
              as Map).cast<String, Object?>();
      final BuddyTurn turn = BuddyTurn.fromJson(
        (endResRaw['turn']! as Map).cast<String, Object?>(),
      );
      expect(turn.source, equals(BuddyTurnSource.voiceCall));
      expect(turn.status, equals('completed'));

      // Start a second call and close it without supplying callId (remote/orphan recovery).
      await rpc.call('buddies.call.start', <String, Object?>{
        'buddyId': buddy.id,
      });
      final Map<String, Object?> recoveredRaw =
          ((await rpc.call('buddies.call.end', <String, Object?>{
                'buddyId': buddy.id,
                'reason': 'recovered after client restart',
              }))!
              as Map).cast<String, Object?>();
      final BuddyTurn recoveredTurn = BuddyTurn.fromJson(
        (recoveredRaw['turn']! as Map).cast<String, Object?>(),
      );
      expect(recoveredTurn.source, equals(BuddyTurnSource.voiceCall));
      expect(recoveredTurn.status, equals('completed'));
    });
  });
}
