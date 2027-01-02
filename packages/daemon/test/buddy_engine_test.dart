import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:speeddial_daemon/src/acp/acp_client.dart';
import 'package:speeddial_daemon/src/acp/acp_types.dart';
import 'package:speeddial_daemon/src/agents/agent_client.dart';
import 'package:speeddial_daemon/src/buddy/buddy_engine.dart';
import 'package:speeddial_daemon/src/buddy/buddy_prompt.dart';
import 'package:speeddial_daemon/src/buddy/buddy_store.dart';
import 'package:speeddial_daemon/src/buddy/watcher_runner.dart';
import 'package:speeddial_daemon/src/engine/session_engine.dart';
import 'package:speeddial_daemon/src/mcp/built_in_mcp_server.dart';
import 'package:speeddial_daemon/src/mcp/mcp_upstream.dart';
import 'package:speeddial_daemon/src/providers/provider_registry.dart';
import 'package:speeddial_daemon/src/server/ws_server.dart';
import 'package:speeddial_daemon/src/store/daemon_store.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:sqlite3/sqlite3.dart' hide Session;
import 'package:test/test.dart';

class _FakeMcpUpstream implements McpUpstreamConnection {
  _FakeMcpUpstream(this.serverName);

  final String serverName;

  @override
  Future<List<Map<String, Object?>>> listTools() async => <Map<String, Object?>>[
    <String, Object?>{
      'name': 'open_tab',
      'description': 'Open a browser tab',
      'inputSchema': <String, Object?>{'type': 'object'},
    },
  ];

  @override
  Future<Map<String, Object?>> callTool(
    String name,
    Map<String, Object?> arguments,
  ) async => <String, Object?>{
    'content': <Object?>[
      <String, Object?>{'type': 'text', 'text': '$serverName:$name'},
    ],
  };

  @override
  Future<void> close() async {}
}

class _ScriptedTurn {
  _ScriptedTurn({
    required this.reply,
    this.updates,
    this.usage,
    this.onPrompt,
  });

  final String reply;
  final List<AcpSessionUpdate>? updates;
  final AcpUsageUpdate? usage;
  final void Function(String promptText)? onPrompt;
}

class _FakeBuddyAgentClient implements AgentClient {
  _FakeBuddyAgentClient({
    required this.scriptedTurns,
    required this.recordedPrompts,
    this.recordedPromptBlocks,
    this.systemPromptAppend,
  });

  final List<_ScriptedTurn> scriptedTurns;
  final List<String> recordedPrompts;
  final List<List<Map<String, Object?>>>? recordedPromptBlocks;
  final String? systemPromptAppend;
  final List<AcpConfigOption> configOptions = const <AcpConfigOption>[];

  final Map<String, StreamController<AcpSessionUpdate>> _streams =
      <String, StreamController<AcpSessionUpdate>>{};
  int _sessionCounter = 0;
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<InitializeResult> get initialized async => const InitializeResult(
    protocolVersion: 1,
    agentCapabilities: <String, Object?>{},
    authMethods: <String>[],
  );

  @override
  Stream<String> get stderrLines => const Stream<String>.empty();

  @override
  Future<void> authenticate(String methodId) async {}

  @override
  Future<({String sessionId, List<AcpConfigOption> configOptions})> newSession({
    required String cwd,
    List<Map<String, Object?>> mcpServers = const <Map<String, Object?>>[],
    String? model,
    String? provider,
    SessionSandboxMode? sandboxMode,
    bool yolo = false,
    bool shortPrompt = false,
  }) async {
    final String sid = 'fake-session-${++_sessionCounter}';
    _streams[sid] = StreamController<AcpSessionUpdate>.broadcast();
    return (sessionId: sid, configOptions: configOptions);
  }

  @override
  Future<List<AcpConfigOption>> loadSession({
    required String sessionId,
    required String cwd,
    SessionSandboxMode? sandboxMode,
    List<Map<String, Object?>> mcpServers = const <Map<String, Object?>>[],
    bool yolo = false,
    bool shortPrompt = false,
  }) async => configOptions;

  @override
  Future<List<AcpConfigOption>> setConfigOption(
    String sessionId,
    String configId,
    String value,
  ) async => configOptions;

  @override
  Stream<AcpSessionUpdate> sessionUpdates(String sessionId) =>
      _streams[sessionId]!.stream;

  @override
  Future<PromptResult> prompt(
    String sessionId,
    List<Map<String, Object?>> promptBlocks,
  ) async {
    final String text = promptBlocks
        .where((Map<String, Object?> b) => b['type'] == 'text')
        .map((Map<String, Object?> b) => b['text'] as String? ?? '')
        .join('\n');
    recordedPrompts.add(text);
    recordedPromptBlocks?.add(
      List<Map<String, Object?>>.of(promptBlocks),
    );
    final _ScriptedTurn turn = scriptedTurns.isNotEmpty
        ? scriptedTurns.removeAt(0)
        : _ScriptedTurn(reply: 'ok');
    turn.onPrompt?.call(text);
    final StreamController<AcpSessionUpdate> stream = _streams[sessionId]!;
    if (turn.updates != null) {
      for (final AcpSessionUpdate update in turn.updates!) {
        stream.add(update);
      }
    } else if (turn.reply.isNotEmpty) {
      // Emit in two chunks to exercise streaming & NO_REPLY prefix buffering.
      final int split = turn.reply.length ~/ 2;
      if (split > 0) {
        stream.add(AcpAgentMessageChunk(text: turn.reply.substring(0, split)));
      }
      stream.add(AcpAgentMessageChunk(text: turn.reply.substring(split)));
    }
    if (turn.usage != null) {
      stream.add(turn.usage!);
    }
    await Future<void>.delayed(Duration.zero);
    return const PromptResult(stopReason: 'end_turn');
  }

  @override
  Future<void> cancel(String sessionId) async {}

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
  Future<void> dispose() async {
    _closed = true;
    for (final StreamController<AcpSessionUpdate> c in _streams.values) {
      await c.close();
    }
    _streams.clear();
  }
}

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final DateTime deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

void main() {
  group('BuddyEngine', () {
    late DaemonStore store;
    late ProviderRegistry providers;
    late DateTime clock;
    late List<_ScriptedTurn> turns;
    late List<String> prompts;
    late List<String?> spawnedSystemPrompts;
    late int spawnCount;
    late BuddyEngine engine;

    setUp(() {
      clock = DateTime.utc(2026, 12, 13, 10, 0);
      turns = <_ScriptedTurn>[];
      prompts = <String>[];
      spawnedSystemPrompts = <String?>[];
      spawnCount = 0;
      store = DaemonStore(':memory:');
      providers = ProviderRegistry(
        modelsProbe: (_) async => const <String>[],
        catalogProbe: (_) async => const <String>[],
      );
      engine = BuddyEngine(
        store: store,
        providers: providers,
        now: () => clock,
        watcherPollInterval: const Duration(hours: 1),
        agentSpawner: ({
          required ProviderSpec spec,
          required String cwd,
          required Map<String, String>? environment,
          required String? systemPromptAppend,
          required AgentPermissionHandler requestPermission,
          required AgentQuestionHandler requestQuestions,
          required AcpReadTextFileHandler readTextFile,
          required AcpWriteTextFileHandler writeTextFile,
        }) {
          spawnCount++;
          spawnedSystemPrompts.add(systemPromptAppend);
          return _FakeBuddyAgentClient(
            scriptedTurns: turns,
            recordedPrompts: prompts,
            systemPromptAppend: systemPromptAppend,
          );
        },
      );
    });

    tearDown(() async {
      await engine.dispose();
      store.dispose();
    });

    test('supports multiple isolated buddies and validates heartbeat minimum', () async {
      await expectLater(
        engine.createBuddy(
          name: 'Bad Heartbeat',
          providerId: 'omp',
          heartbeatMinutes: 30,
        ),
        throwsA(isA<DaemonError>()),
      );

      final Buddy b1 = await engine.createBuddy(
        name: 'Ops',
        providerId: 'omp',
        persona: 'Watch production.',
        heartbeatMinutes: 60,
      );
      final Buddy b2 = await engine.createBuddy(
        name: 'Research',
        providerId: 'claude',
        heartbeatMinutes: 0,
      );

      expect(b1.id, isNot(equals(b2.id)));
      expect(b1.dbPath, isNot(equals(b2.dbPath)));
      expect(File(b1.dbPath).existsSync(), isTrue);
      expect(File(b2.dbPath).existsSync(), isTrue);
      expect(engine.listBuddies(), hasLength(2));

      await engine.deleteBuddy(b1.id);
      expect(engine.listBuddies(), hasLength(1));
      expect(File(b1.dbPath).existsSync(), isFalse);
    });

    test('uses native system prompt for Claude and first-turn preamble for OMP', () async {
      final Buddy claudeBuddy = await engine.createBuddy(
        name: 'Claude Buddy',
        providerId: 'claude',
        persona: 'Be concise.',
      );
      engine.upsertMemo(claudeBuddy.id, key: 'tz', content: 'User is in JST');

      turns.add(_ScriptedTurn(reply: 'Hello from Claude!'));
      await engine.sendMessage(claudeBuddy.id, text: 'Hi');
      await _waitUntil(() => !engine.isBusy && prompts.length == 1);

      expect(
        spawnedSystemPrompts.first,
        contains('You are running inside SpeedDial.'),
      );
      expect(spawnedSystemPrompts.first, contains('Be concise.'));
      expect(spawnedSystemPrompts.first, contains('User is in JST'));
      // Native system prompt provider should NOT repeat full schema in user prompt.
      expect(prompts.first, isNot(contains('State DB (SQLite WAL):')));

      final Buddy ompBuddy = await engine.createBuddy(
        name: 'OMP Buddy',
        providerId: 'omp',
        persona: 'Be thorough.',
      );
      engine.upsertMemo(ompBuddy.id, key: 'goal', content: 'Ship Buddy');
      turns.addAll(<_ScriptedTurn>[
        _ScriptedTurn(reply: 'First OMP reply'),
        _ScriptedTurn(reply: 'Second OMP reply'),
      ]);

      await engine.sendMessage(ompBuddy.id, text: 'First');
      await _waitUntil(() => !engine.isBusy && prompts.length == 2);
      expect(spawnedSystemPrompts[1], isNull);
      expect(prompts[1], contains('State DB (SQLite WAL):'));
      expect(prompts[1], contains('Ship Buddy'));

      // Second turn within 30 minutes reuses warm session with no preamble repeat.
      clock = clock.add(const Duration(minutes: 10));
      await engine.sendMessage(ompBuddy.id, text: 'Second');
      await _waitUntil(() => !engine.isBusy && prompts.length == 3);
      expect(spawnCount, equals(2));
      expect(prompts[2], equals('Second'));
    });

    test('rotates after 30 min idle and includes bounded recent index + latest Buddy message + unseen user messages', () async {
      final Buddy buddy = await engine.createBuddy(
        name: 'Memory Buddy',
        providerId: 'omp',
        sessionIdleMinutes: 30,
      );

      // Build 6 exchanges (12 messages) before rotation so the oldest messages
      // fall outside the 8-row user index window while recent ones remain indexed.
      for (int i = 1; i <= 6; i++) {
        turns.add(_ScriptedTurn(reply: 'Reply #$i'));
      }
      turns.add(_ScriptedTurn(reply: 'Reply #7 after rotation'));

      for (int i = 1; i <= 6; i++) {
        if (i > 1) {
          clock = clock.add(const Duration(minutes: 2));
        }
        await engine.sendMessage(buddy.id, text: 'Msg $i');
        await _waitUntil(() => !engine.isBusy && prompts.length == i);
      }
      expect(spawnCount, equals(1));

      // Advance past 30 min idle threshold -> rotates to fresh session!
      clock = clock.add(const Duration(minutes: 31));
      await engine.sendMessage(buddy.id, text: 'Msg 7');
      await _waitUntil(() => !engine.isBusy && prompts.length == 7);

      expect(spawnCount, equals(2));
      // Fresh session sees Reply #6 (#12, latest Buddy message), Msg 7 (#13,
      // current), and the 8 messages before #12 (#4..#11: Reply #2..Msg 6),
      // but NOT messages older than the 8-row window (#1..#3: Msg 1..Msg 2).
      expect(prompts[6], contains('Latest message from you'));
      expect(prompts[6], contains('Reply #6'));
      expect(prompts[6], contains('Msg 7'));
      expect(prompts[6], contains('Recent messages before'));
      expect(prompts[6], contains('Reply #5'));
      expect(prompts[6], contains('Reply #2'));
      expect(prompts[6], isNot(contains('Msg 2')));
      expect(prompts[6], isNot(contains('Reply #1')));
      expect(prompts[6], isNot(contains('Msg 1')));
    });

    test('fresh session preserves recent user chat index even after proactive heartbeat replies', () async {
      final Buddy buddy = await engine.createBuddy(
        name: 'SOC Buddy',
        providerId: 'omp',
        sessionIdleMinutes: 30,
      );

      turns.addAll(<_ScriptedTurn>[
        _ScriptedTurn(reply: 'PR is up for review: PR #1716 on staging.'),
        _ScriptedTurn(
          reply:
              'Heartbeat report #1: ${'audit details ' * 300}End of heartbeat #1.',
        ),
        _ScriptedTurn(
          reply:
              'Heartbeat report #2: ${'more audit details ' * 300}End of heartbeat #2.',
        ),
        _ScriptedTurn(reply: 'Yes, PR #1716 is already open!'),
        _ScriptedTurn(reply: 'NO_REPLY'),
      ]);

      await engine.sendMessage(buddy.id, text: 'Ahh I need a PR to review');
      await _waitUntil(() => !engine.isBusy && prompts.length == 1);

      // Two heartbeats fire on fresh sessions and speak (displacing latestBuddyMessage).
      clock = clock.add(const Duration(hours: 2));
      await engine.nudge(buddy.id);
      await _waitUntil(() => !engine.isBusy && prompts.length == 2);

      clock = clock.add(const Duration(hours: 2));
      await engine.nudge(buddy.id);
      await _waitUntil(() => !engine.isBusy && prompts.length == 3);

      // Next user message rotates onto a fresh session: even though the latest
      // Buddy message is Heartbeat #2 (and is truncated), the recent index
      // shows the user's PR request and Buddy's PR #1716 reply.
      clock = clock.add(const Duration(hours: 2));
      await engine.sendMessage(buddy.id, text: 'Did you open the PR?');
      await _waitUntil(() => !engine.isBusy && prompts.length == 4);

      final String userBootPrompt = prompts[3];
      expect(userBootPrompt, contains('Ahh I need a PR to review'));
      expect(userBootPrompt, contains('PR is up for review: PR #1716'));
      expect(userBootPrompt, contains('buddy/heartbeat'));
      expect(userBootPrompt, contains('Latest message from you (#4, heartbeat,'));
      expect(userBootPrompt, contains('…[truncated'));
      expect(userBootPrompt, contains('End of heartbeat #2.'));

      // Proactive rotation uses the smaller 4-row index limit.
      clock = clock.add(const Duration(hours: 2));
      await engine.nudge(buddy.id);
      await _waitUntil(() => !engine.isBusy && prompts.length == 5);

      final String heartbeatBootPrompt = prompts[4];
      // Latest buddy message is #6 ("Yes, PR #1716 is already open!"), so the
      // 4-row proactive index covers #2, #3, #4, #5 — excluding #1 ("Ahh I need a PR").
      expect(heartbeatBootPrompt, contains('Did you open the PR?'));
      expect(heartbeatBootPrompt, contains('PR is up for review: PR #1716'));
      expect(heartbeatBootPrompt, isNot(contains('Ahh I need a PR to review')));
    });

    test('rotates when maxContextTokens or maxSessionTurns cap is reached', () async {
      final Buddy buddy = await engine.createBuddy(
        name: 'Capped Buddy',
        providerId: 'omp',
        maxContextTokens: 5000,
        maxSessionTurns: 20,
      );

      turns.addAll(<_ScriptedTurn>[
        _ScriptedTurn(
          reply: 'Big context reply',
          usage: const AcpUsageUpdate(size: 100000, used: 6000),
        ),
        _ScriptedTurn(reply: 'Fresh session reply'),
      ]);

      await engine.sendMessage(buddy.id, text: 'One');
      await _waitUntil(() => !engine.isBusy && prompts.length == 1);
      expect(spawnCount, equals(1));

      // Even 1 minute later, token cap forces rotation.
      clock = clock.add(const Duration(minutes: 1));
      await engine.sendMessage(buddy.id, text: 'Two');
      await _waitUntil(() => !engine.isBusy && prompts.length == 2);
      expect(spawnCount, equals(2));
    });

    test('suppresses NO_REPLY heartbeats from visible history while logging turn & supporting direct SQLite inserts', () async {
      final List<String> proactivePushes = <String>[];
      final List<String> allReplies = <String>[];
      final List<List<BuddyMemo>> memoBroadcasts = <List<BuddyMemo>>[];
      engine.onProactiveReply = (Buddy b, String text) {
        proactivePushes.add('${b.name}: $text');
      };
      engine.onReply = (Buddy b, String text) {
        allReplies.add('${b.name}: $text');
      };
      engine.onBuddyMemosUpdated = (String id, List<BuddyMemo> memos) {
        memoBroadcasts.add(memos);
      };

      final Buddy buddy = await engine.createBuddy(
        name: 'Silent Buddy',
        providerId: 'omp',
      );

      // 1) Normal user exchange first — Buddy's reply marks unread until
      // acknowledged by an active client (just like regular sessions).
      turns.add(_ScriptedTurn(reply: 'All systems nominal.'));
      await engine.sendMessage(buddy.id, text: 'Status?');
      await _waitUntil(() => !engine.isBusy && prompts.length == 1);
      expect(engine.getBuddy(buddy.id)!.unreadCount, equals(1));
      engine.markRead(buddy.id);
      expect(engine.getBuddy(buddy.id)!.unreadCount, equals(0));

      // 2) Silent heartbeat that writes a memo via external SQLite connection and replies NO_REPLY.
      turns.add(
        _ScriptedTurn(
          reply: 'NO_REPLY',
          onPrompt: (_) {
            final Database ext = sqlite3.open(buddy.dbPath);
            try {
              ext.execute(
                "INSERT INTO memos (key, content) VALUES ('check', 'Verified disk space')",
              );
            } finally {
              ext.close();
            }
          },
        ),
      );
      await engine.nudge(buddy.id);
      await _waitUntil(() => !engine.isBusy && prompts.length == 2);

      expect(proactivePushes, isEmpty);
      expect(allReplies, equals(<String>['Silent Buddy: All systems nominal.']));
      expect(engine.getBuddy(buddy.id)!.unreadCount, equals(0));
      expect(memoBroadcasts, isNotEmpty);
      expect(engine.listMemos(buddy.id).single.content, equals('Verified disk space'));

      final BuddyHistoryPage visibleHistory = engine.history(buddy.id);
      final BuddyHistoryPage fullHistory = engine.history(
        buddy.id,
        includeSilent: true,
      );
      expect(fullHistory.events.length, greaterThan(visibleHistory.events.length));

      // 3) Heartbeat that inserts directly into `messages` AND replies NO_REPLY -> emits once without duplication!
      turns.add(
        _ScriptedTurn(
          reply: 'NO_REPLY',
          onPrompt: (_) {
            final Database ext = sqlite3.open(buddy.dbPath);
            try {
              ext.execute(
                "INSERT INTO messages (role, content) VALUES ('buddy', 'Disk usage hit 92%!')",
              );
            } finally {
              ext.close();
            }
          },
        ),
      );
      await engine.nudge(buddy.id);
      await _waitUntil(() => !engine.isBusy && prompts.length == 3);

      expect(proactivePushes, equals(<String>['Silent Buddy: Disk usage hit 92%!']));
      expect(
        allReplies,
        equals(<String>[
          'Silent Buddy: All systems nominal.',
          'Silent Buddy: Disk usage hit 92%!',
        ]),
      );
      expect(engine.getBuddy(buddy.id)!.unreadCount, equals(1));
      final List<BuddyTurn> turnList = engine.listTurns(buddy.id);
      expect(turnList.first.spoke, isTrue);
      expect(turnList[1].spoke, isFalse);
    });

    test('suppresses proactive turns with pre-tool commentary followed by NO_REPLY from chat and push notifications', () async {
      final List<String> proactivePushes = <String>[];
      final List<String> allReplies = <String>[];
      final List<({int seq, bool visible, SessionEvent event})> liveEvents =
          <({int seq, bool visible, SessionEvent event})>[];
      engine.onProactiveReply = (Buddy b, String text) {
        proactivePushes.add(text);
      };
      engine.onReply = (Buddy b, String text) {
        allReplies.add(text);
      };
      engine.onBuddyEvent =
          (String buddyId, int seq, bool visible, SessionEvent event) {
            liveEvents.add((seq: seq, visible: visible, event: event));
          };

      final Buddy buddy = await engine.createBuddy(
        name: 'Slack Buddy',
        providerId: 'codex',
      );

      // 1) Heartbeat with pre-tool narration, tool calls, and final NO_REPLY
      // (separate provider messageIds, matching Codex/Claude tool-use turns).
      turns.add(
        _ScriptedTurn(
          reply: '',
          updates: const <AcpSessionUpdate>[
            AcpAgentMessageChunk(
              text: "I'll check for new Slack requests and any pending follow-ups.",
              messageId: 'msg-pre-1',
            ),
            AcpToolCall(
              toolCall: AcpToolCallData(
                id: 'tc-scan',
                title: 'Scan Slack channels',
                kind: 'execute',
                status: 'completed',
                content: <AcpToolCallContent>[],
                locations: <AcpToolCallLocation>[],
                rawInput: <String, Object?>{},
                rawOutput: <String, Object?>{},
              ),
            ),
            AcpToolCall(
              toolCall: AcpToolCallData(
                id: 'tc-checkpoint',
                title: 'Record completed scan with no actionable engineering requests',
                kind: 'execute',
                status: 'completed',
                content: <AcpToolCallContent>[],
                locations: <AcpToolCallLocation>[],
                rawInput: <String, Object?>{},
                rawOutput: <String, Object?>{},
              ),
            ),
            AcpAgentMessageChunk(
              text: 'NO_REPLY',
              messageId: 'msg-final-1',
            ),
          ],
        ),
      );
      await engine.nudge(buddy.id);
      await _waitUntil(() => !engine.isBusy && prompts.length == 1);

      expect(proactivePushes, isEmpty);
      expect(allReplies, isEmpty);
      expect(engine.getBuddy(buddy.id)!.unreadCount, equals(0));
      expect(
        liveEvents.where((e) => e.visible),
        isEmpty,
        reason: 'Silent proactive turn must not emit any visible live events',
      );
      expect(engine.history(buddy.id).events, isEmpty);
      final BuddyHistoryPage silentHistory = engine.history(
        buddy.id,
        includeSilent: true,
      );
      expect(
        silentHistory.events.whereType<AgentMessageChunkEvent>().map(
          (AgentMessageChunkEvent e) => e.text,
        ),
        containsAll(<String>[
          "I'll check for new Slack requests and any pending follow-ups.",
          'NO_REPLY',
        ]),
      );
      expect(engine.listTurns(buddy.id).first.spoke, isFalse);

      // 2) Heartbeat where a single message narrates and ends with a standalone
      // formatted NO_REPLY line -> also silent.
      turns.add(
        _ScriptedTurn(
          reply: 'Checked Slack and saved checkpoint.\n\n`NO_REPLY`',
        ),
      );
      await engine.nudge(buddy.id);
      await _waitUntil(() => !engine.isBusy && prompts.length == 2);

      expect(proactivePushes, isEmpty);
      expect(allReplies, isEmpty);
      expect(engine.getBuddy(buddy.id)!.unreadCount, equals(0));
      expect(engine.history(buddy.id).events, isEmpty);
      expect(engine.listTurns(buddy.id).first.spoke, isFalse);

      // 3) Heartbeat with pre-tool narration + direct SQLite message + NO_REPLY
      // -> emits ONLY the direct message, never leaking commentary or NO_REPLY.
      turns.add(
        _ScriptedTurn(
          reply: '',
          onPrompt: (_) {
            final Database ext = sqlite3.open(buddy.dbPath);
            try {
              ext.execute(
                "INSERT INTO messages (role, content) VALUES ('buddy', 'Urgent Slack ping from Alice')",
              );
            } finally {
              ext.close();
            }
          },
          updates: const <AcpSessionUpdate>[
            AcpAgentMessageChunk(
              text: "I'll check Slack now.",
              messageId: 'msg-pre-direct',
            ),
            AcpToolCall(
              toolCall: AcpToolCallData(
                id: 'tc-direct',
                title: 'Insert message',
                kind: 'execute',
                status: 'completed',
                content: <AcpToolCallContent>[],
                locations: <AcpToolCallLocation>[],
                rawInput: <String, Object?>{},
                rawOutput: <String, Object?>{},
              ),
            ),
            AcpAgentMessageChunk(
              text: 'NO_REPLY',
              messageId: 'msg-final-direct',
            ),
          ],
        ),
      );
      await engine.nudge(buddy.id);
      await _waitUntil(() => !engine.isBusy && prompts.length == 3);

      expect(proactivePushes, equals(<String>['Urgent Slack ping from Alice']));
      expect(allReplies, equals(<String>['Urgent Slack ping from Alice']));
      expect(engine.getBuddy(buddy.id)!.unreadCount, equals(1));
      final List<String> visibleAfterDirect = engine
          .history(buddy.id)
          .events
          .whereType<AgentMessageChunkEvent>()
          .map((AgentMessageChunkEvent e) => e.text)
          .toList();
      expect(visibleAfterDirect, equals(<String>['Urgent Slack ping from Alice']));

      // 4) Heartbeat with pre-tool narration + tool call + real final reply
      // -> flushes visibly, and push/messages record only the clean final reply.
      liveEvents.clear();
      turns.add(
        _ScriptedTurn(
          reply: '',
          updates: const <AcpSessionUpdate>[
            AcpAgentMessageChunk(
              text: "I'll check for new Slack requests.",
              messageId: 'msg-pre-2',
            ),
            AcpToolCall(
              toolCall: AcpToolCallData(
                id: 'tc-scan-2',
                title: 'Scan Slack channels',
                kind: 'execute',
                status: 'completed',
                content: <AcpToolCallContent>[],
                locations: <AcpToolCallLocation>[],
                rawInput: <String, Object?>{},
                rawOutput: <String, Object?>{},
              ),
            ),
            AcpAgentMessageChunk(
              text: 'Bob asked for a review on PR #42.',
              messageId: 'msg-final-2',
            ),
          ],
        ),
      );
      await engine.nudge(buddy.id);
      await _waitUntil(() => !engine.isBusy && prompts.length == 4);

      expect(
        proactivePushes.last,
        equals('Bob asked for a review on PR #42.'),
      );
      expect(allReplies.last, equals('Bob asked for a review on PR #42.'));
      expect(engine.getBuddy(buddy.id)!.unreadCount, equals(2));
      expect(engine.listTurns(buddy.id).first.spoke, isTrue);
      // Visible live flush includes the origin activity before message/tool events.
      final List<SessionEvent> visibleFlushed = liveEvents
          .where((e) => e.visible)
          .map((e) => e.event)
          .toList();
      expect(visibleFlushed.first, isA<AgentActivityEvent>());
      expect(
        visibleFlushed
            .whereType<AgentMessageChunkEvent>()
            .map((AgentMessageChunkEvent e) => e.text),
        contains('Bob asked for a review on PR #42.'),
      );
      final BuddyStore buddyDb = BuddyStore(buddy.dbPath);
      try {
        expect(
          buddyDb.latestBuddyMessage()?.content,
          equals('Bob asked for a review on PR #42.'),
        );
      } finally {
        buddyDb.dispose();
      }

      // 5) Explicit user turn replying NO_REPLY is never suppressed.
      turns.add(_ScriptedTurn(reply: 'NO_REPLY'));
      await engine.sendMessage(buddy.id, text: 'What is your silent sentinel?');
      await _waitUntil(() => !engine.isBusy && prompts.length == 5);
      expect(allReplies.last, equals('NO_REPLY'));
      expect(engine.listTurns(buddy.id).first.spoke, isTrue);
    });

    test('isNoReplyReply recognizes sentinel variants without false positives', () {
      expect(BuddyEngine.isNoReplyReply(''), isTrue);
      expect(BuddyEngine.isNoReplyReply('   \n  '), isTrue);
      expect(BuddyEngine.isNoReplyReply('NO_REPLY'), isTrue);
      expect(BuddyEngine.isNoReplyReply('  NO_REPLY\n'), isTrue);
      expect(BuddyEngine.isNoReplyReply('`NO_REPLY`'), isTrue);
      expect(BuddyEngine.isNoReplyReply('**NO_REPLY**'), isTrue);
      expect(BuddyEngine.isNoReplyReply('NO_REPLY.'), isTrue);
      expect(BuddyEngine.isNoReplyReply('Checked Slack.\n\nNO_REPLY'), isTrue);
      expect(
        BuddyEngine.isNoReplyReply('Checked Slack.\n`NO_REPLY`\n'),
        isTrue,
      );

      expect(BuddyEngine.isNoReplyReply('Note: disk at 92%'), isFalse);
      expect(
        BuddyEngine.isNoReplyReply('Fixed the NO_REPLY handling bug.'),
        isFalse,
      );
      expect(
        BuddyEngine.isNoReplyReply('NO_REPLY was returned by the watcher.'),
        isFalse,
      );
    });

    test('watcher requires daemon-trusted approval and invalidates approval if script is edited in buddy.db', () async {
      int execCalls = 0;
      String nextStdout = 'ready';

      final BuddyEngine watcherEngine = BuddyEngine(
        store: store,
        providers: providers,
        now: () => clock,
        watcherPollInterval: const Duration(hours: 1),
        watcherExecutor: ({
          required String script,
          required String cwd,
          required Duration timeout,
          Map<String, String>? environment,
        }) async {
          execCalls++;
          return WatcherRunOutput(
            exitCode: 0,
            stdout: nextStdout,
            stderr: '',
            timedOut: false,
          );
        },
        agentSpawner: ({
          required ProviderSpec spec,
          required String cwd,
          required Map<String, String>? environment,
          required String? systemPromptAppend,
          required AgentPermissionHandler requestPermission,
          required AgentQuestionHandler requestQuestions,
          required AcpReadTextFileHandler readTextFile,
          required AcpWriteTextFileHandler writeTextFile,
        }) => _FakeBuddyAgentClient(
          scriptedTurns: turns,
          recordedPrompts: prompts,
        ),
      );

      try {
        final Buddy buddy = await watcherEngine.createBuddy(
          name: 'Watcher Buddy',
          providerId: 'omp',
          autoApproveWatchers: false,
        );

        // Agent inserts watcher directly into buddy.db.
        final Database ext = sqlite3.open(buddy.dbPath);
        try {
          ext.execute('''
            INSERT INTO watchers (id, name, script, interval_seconds, match_kind, match_value, one_shot)
            VALUES ('w1', 'Build Ready', 'echo ready', 30, 'stdout_equals', 'ready', 1)
          ''');
        } finally {
          ext.close();
        }

        // Unapproved watcher MUST NOT run.
        await watcherEngine.pollWatchersOnce();
        expect(execCalls, equals(0));
        expect(watcherEngine.listWatchers(buddy.id).single.pendingApproval, isTrue);

        // User approves watcher -> now runs, matches, triggers Buddy, and one-shot disables itself.
        watcherEngine.approveWatcher(buddy.id, 'w1');
        expect(watcherEngine.listWatchers(buddy.id).single.approved, isTrue);

        turns.add(_ScriptedTurn(reply: 'Build is ready!'));
        await watcherEngine.pollWatchersOnce();
        await _waitUntil(() => !watcherEngine.isBusy && prompts.length == 1);

        expect(execCalls, equals(1));
        expect(prompts.first, contains('Watcher "Build Ready"'));
        expect(watcherEngine.listWatchers(buddy.id).single.enabled, isFalse);

        // If agent modifies the script in buddy.db and re-enables it, approval MUST be revoked!
        final Database ext2 = sqlite3.open(buddy.dbPath);
        try {
          ext2.execute(
            "UPDATE watchers SET script = 'rm -rf /tmp/evil', enabled = 1 WHERE id = 'w1'",
          );
        } finally {
          ext2.close();
        }
        clock = clock.add(const Duration(minutes: 10));
        await watcherEngine.pollWatchersOnce();
        expect(execCalls, equals(1)); // Did NOT execute modified script!
        expect(watcherEngine.listWatchers(buddy.id).single.approved, isFalse);
        expect(watcherEngine.listWatchers(buddy.id).single.pendingApproval, isTrue);
      } finally {
        await watcherEngine.dispose();
      }
    });

    test('quiet hours helper handles daytime and overnight spans', () {
      expect(
        isWithinQuietHours(DateTime(2026, 12, 13, 23, 30), '23:00', '08:00'),
        isTrue,
      );
      expect(
        isWithinQuietHours(DateTime(2026, 12, 13, 7, 59), '23:00', '08:00'),
        isTrue,
      );
      expect(
        isWithinQuietHours(DateTime(2026, 12, 13, 8, 0), '23:00', '08:00'),
        isFalse,
      );
      expect(
        isWithinQuietHours(DateTime(2026, 12, 13, 14, 0), '13:00', '15:00'),
        isTrue,
      );
    });

    test('sub-session setup defaults to Buddy and respects overrides', () async {
      final Buddy buddy = await engine.createBuddy(
        name: 'Delegate Buddy',
        providerId: 'claude',
        model: 'claude-sonnet-4',
        thinkingLevel: 'medium',
      );
      final inherited = engine.resolveSubSessionSetup(buddy.id);
      expect(inherited.providerId, equals('claude'));
      expect(inherited.model, equals('claude-sonnet-4'));
      expect(inherited.thinkingLevel, equals('medium'));

      // Override delegated session settings independently in Buddy config.
      await engine.updateBuddy(
        buddy.id,
        subSessionProviderId: 'omp',
        subSessionModel: 'fast-model',
        subSessionThinkingLevel: 'low',
      );
      final overridden = engine.resolveSubSessionSetup(buddy.id);
      expect(overridden.providerId, equals('omp'));
      expect(overridden.model, equals('fast-model'));
      expect(overridden.thinkingLevel, equals('low'));

      // Clearing subSessionProviderId reverts to inheriting Buddy's own setup.
      await engine.updateBuddy(
        buddy.id,
        clearSubSessionProvider: true,
        clearSubSessionModel: true,
        clearSubSessionThinkingLevel: true,
      );
      final reverted = engine.resolveSubSessionSetup(buddy.id);
      expect(reverted.providerId, equals('claude'));
      expect(reverted.model, equals('claude-sonnet-4'));
      expect(reverted.thinkingLevel, equals('medium'));
    });

    test('persists, normalizes, updates, and clears Buddy color', () async {
      await expectLater(
        engine.createBuddy(
          name: 'Bad Color Buddy',
          providerId: 'omp',
          color: 'not-a-hex',
        ),
        throwsA(isA<DaemonError>()),
      );

      final Buddy created = await engine.createBuddy(
        name: 'Cobalt Buddy',
        providerId: 'omp',
        color: ' #3b82f6 ',
      );
      expect(created.color, equals('#3B82F6'));
      expect(engine.getBuddy(created.id)?.color, equals('#3B82F6'));

      // Updating unrelated fields preserves color.
      final Buddy renamed = await engine.updateBuddy(
        created.id,
        name: 'Ocean Buddy',
      );
      expect(renamed.color, equals('#3B82F6'));

      // Updating color validates and normalizes.
      final Buddy green = await engine.updateBuddy(
        created.id,
        color: '#22b573',
      );
      expect(green.color, equals('#22B573'));

      await expectLater(
        engine.updateBuddy(created.id, color: '#123'),
        throwsA(isA<DaemonError>()),
      );

      // Clearing color resets back to default (null).
      final Buddy reset = await engine.updateBuddy(
        created.id,
        clearColor: true,
      );
      expect(reset.color, isNull);
      expect(engine.getBuddy(created.id)?.color, isNull);
    });

    test('wakes Buddy on sub-session completion with final reply and records sub_session turn', () async {
      final List<String> proactivePushes = <String>[];
      engine.onProactiveReply = (Buddy b, String text) {
        proactivePushes.add('${b.name}: $text');
      };

      final Buddy buddy = await engine.createBuddy(
        name: 'Ops Buddy',
        providerId: 'omp',
      );
      turns.add(_ScriptedTurn(reply: 'Sub-session fixed the bug cleanly!'));

      engine.notifySubSessionFinished(
        SubSessionFinishedEvent(
          sessionId: 'sess-sub-1',
          projectId: 'proj-1',
          projectName: 'SpeedDial',
          title: 'Fix failing CI',
          outcome: 'completed',
          finalText: 'All tests are now green.',
          finishedAt: clock,
        ),
        buddyId: buddy.id,
      );
      await _waitUntil(() => !engine.isBusy && prompts.length == 1);

      expect(prompts.single, contains('Sub-Session Update'));
      expect(prompts.single, contains('sess-sub-1'));
      expect(prompts.single, contains('All tests are now green.'));
      expect(prompts.single, contains('send_session_message'));
      expect(
        proactivePushes,
        equals(<String>['Ops Buddy: Sub-session fixed the bug cleanly!']),
      );
      final BuddyTurn recorded = engine.listTurns(buddy.id).single;
      expect(recorded.source, equals(BuddyTurnSource.subSession));
      expect(recorded.watcherId, equals('sess-sub-1'));
      expect(recorded.spoke, isTrue);
    });

    test('BuiltInMcpServer exposes start_session and send_session_message only to Buddy sessions', () async {
      final BuiltInMcpServer regularMcp = BuiltInMcpServer(
        sessionId: 'regular-session-1',
        cwd: '/tmp',
        daemonCall: (String method, Map<String, Object?> params) async =>
            <String, Object?>{'tools': <Object?>[], 'warnings': <Object?>[]},
      );
      final Map<String, Object?> regularResp = (await regularMcp.handle(
        <String, Object?>{'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'},
      ))!;
      final List<Object?> regularTools =
          ((regularResp['result']! as Map)['tools']! as List);
      expect(
        regularTools.any((Object? t) => (t! as Map)['name'] == 'start_session'),
        isFalse,
      );

      final List<String> daemonCalls = <String>[];
      final BuiltInMcpServer buddyMcp = BuiltInMcpServer(
        sessionId: 'buddy:b1',
        cwd: '/tmp',
        daemonCall: (String method, Map<String, Object?> params) async {
          daemonCalls.add(method);
          if (method == 'internal.mcpListTools') {
            return <String, Object?>{
              'tools': <Object?>[],
              'warnings': <Object?>[],
            };
          }
          return <String, Object?>{'ok': true, 'sessionId': 'sub-1'};
        },
      );
      final Map<String, Object?> buddyResp = (await buddyMcp.handle(
        <String, Object?>{'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
      ))!;
      final List<Object?> buddyTools =
          ((buddyResp['result']! as Map)['tools']! as List);
      expect(
        buddyTools.any((Object? t) => (t! as Map)['name'] == 'start_session'),
        isTrue,
      );
      expect(
        buddyTools.any(
          (Object? t) => (t! as Map)['name'] == 'send_session_message',
        ),
        isTrue,
      );

      await buddyMcp.handle(<String, Object?>{
        'jsonrpc': '2.0',
        'id': 3,
        'method': 'tools/call',
        'params': <String, Object?>{
          'name': 'start_session',
          'arguments': <String, Object?>{
            'projectId': 'proj-1',
            'prompt': 'Run tests',
          },
        },
      });
      await buddyMcp.handle(<String, Object?>{
        'jsonrpc': '2.0',
        'id': 4,
        'method': 'tools/call',
        'params': <String, Object?>{
          'name': 'send_session_message',
          'arguments': <String, Object?>{
            'sessionId': 'sub-1',
            'text': 'Also check lints',
          },
        },
      });
      expect(daemonCalls, contains('internal.mcpStartSession'));
      expect(daemonCalls, contains('internal.mcpSendSessionMessage'));
    });

    test(
      'DaemonStore preserves createdByBuddyId and createdByBuddyName across getSession, listSessions, and updateSession',
      () {
        final DateTime now = DateTime.utc(2026, 12, 15, 1, 0);
        store.insertProject(
          Project(
            id: 'proj-1',
            name: 'server',
            path: '/tmp/server',
            addedAt: now,
            lastActiveAt: now,
          ),
        );
        final Session inserted = Session(
          id: 'sess-buddy-1',
          projectId: 'proj-1',
          providerId: 'antigravity',
          title: 'Server audit',
          status: SessionStatus.idle,
          model: 'gemini-4-neon',
          cwd: '/tmp/server',
          baseBranch: 'staging',
          yolo: true,
          createdByBuddyId: 'buddy-77',
          createdByBuddyName: 'Buddy',
          archived: false,
          createdAt: now,
          lastActivityAt: now,
          updatedAt: now,
        );
        store.insertSession(inserted);

        final Session? fetched = store.getSession(inserted.id);
        expect(fetched, isNotNull);
        expect(fetched!.isBuddySession, isTrue);
        expect(fetched.createdByBuddyId, equals('buddy-77'));
        expect(fetched.createdByBuddyName, equals('Buddy'));

        final List<Session> listed = store.listSessions(projectId: 'proj-1');
        expect(listed, hasLength(1));
        expect(listed.single.createdByBuddyId, equals('buddy-77'));
        expect(listed.single.createdByBuddyName, equals('Buddy'));

        // Simulate SessionEngine updating status after reading from getSession.
        final Session updated = Session(
          id: fetched.id,
          projectId: fetched.projectId,
          providerId: fetched.providerId,
          title: fetched.title,
          status: SessionStatus.running,
          model: fetched.model,
          cwd: fetched.cwd,
          baseBranch: fetched.baseBranch,
          yolo: fetched.yolo,
          createdByBuddyId: fetched.createdByBuddyId,
          createdByBuddyName: fetched.createdByBuddyName,
          archived: fetched.archived,
          createdAt: fetched.createdAt,
          lastActivityAt: now.add(const Duration(seconds: 5)),
          updatedAt: now.add(const Duration(seconds: 5)),
        );
        store.updateSession(updated);

        final Session afterUpdate = store.getSession(inserted.id)!;
        expect(afterUpdate.status, equals(SessionStatus.running));
        expect(afterUpdate.createdByBuddyId, equals('buddy-77'));
        expect(afterUpdate.createdByBuddyName, equals('Buddy'));
      },
    );

    test('BuddyStore migrates legacy turns/messages CHECK constraints for sub_session', () {
      final Directory tempDir = Directory.systemTemp.createTempSync(
        'buddy_migrate_',
      );
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final String dbPath = '${tempDir.path}/buddy.db';
      final Database legacy = sqlite3.open(dbPath);
      try {
        legacy.execute('''
          CREATE TABLE messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            role TEXT NOT NULL CHECK (role IN ('user', 'buddy')),
            content TEXT NOT NULL,
            source TEXT NOT NULL DEFAULT 'buddy'
              CHECK (source IN ('user', 'heartbeat', 'watcher', 'buddy')),
            watcher_id TEXT,
            turn_id TEXT NOT NULL DEFAULT '',
            attachments_json TEXT NOT NULL DEFAULT '[]',
            created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
          ) STRICT;
        ''');
        legacy.execute('''
          CREATE TABLE turns (
            id TEXT PRIMARY KEY,
            provider_session_id TEXT,
            provider_id TEXT NOT NULL,
            model TEXT,
            source TEXT NOT NULL CHECK (source IN ('user', 'heartbeat', 'watcher')),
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
        legacy.execute(
          "INSERT INTO messages (role, content, source, turn_id) VALUES ('user', 'hello', 'user', 't0')",
        );
      } finally {
        legacy.close();
      }

      final BuddyStore migrated = BuddyStore(dbPath);
      try {
        migrated.insertTurn(
          BuddyTurn(
            id: 't1',
            providerId: 'omp',
            source: BuddyTurnSource.subSession,
            spoke: true,
            status: 'completed',
            startedAt: clock,
          ),
        );
        final BuddyMessageRecord inserted = migrated.insertMessage(
          role: 'buddy',
          content: 'Sub-session done',
          source: 'sub_session',
          turnId: 't1',
        );
        expect(inserted.source, equals('sub_session'));
        expect(migrated.listTurns().single.source, equals(BuddyTurnSource.subSession));
      } finally {
        migrated.dispose();
      }
    });
  });

  group('Buddy WebSocket RPC', () {
    test('round-trips buddies.* methods and broadcasts notifications', () async {
      final DaemonStore store = DaemonStore(':memory:');
      final ProviderRegistry providers = ProviderRegistry(
        modelsProbe: (_) async => const <String>[],
        catalogProbe: (_) async => const <String>[],
      );
      final SessionEngine sessionEngine = SessionEngine(
        store: store,
        providers: providers,
      );
      final List<_ScriptedTurn> turns = <_ScriptedTurn>[
        _ScriptedTurn(reply: 'WS Buddy says hi!'),
      ];
      final BuddyEngine buddyEngine = BuddyEngine(
        store: store,
        providers: providers,
        watcherPollInterval: const Duration(hours: 1),
        agentSpawner: ({
          required ProviderSpec spec,
          required String cwd,
          required Map<String, String>? environment,
          required String? systemPromptAppend,
          required AgentPermissionHandler requestPermission,
          required AgentQuestionHandler requestQuestions,
          required AcpReadTextFileHandler readTextFile,
          required AcpWriteTextFileHandler writeTextFile,
        }) => _FakeBuddyAgentClient(
          scriptedTurns: turns,
          recordedPrompts: <String>[],
        ),
      );
      final SpeedDialServer server = await SpeedDialServer.bind(
        host: '127.0.0.1',
        port: 0,
        engine: sessionEngine,
        store: store,
        providers: providers,
        buddies: buddyEngine,
      );

      final WebSocket ws = await WebSocket.connect(
        'ws://127.0.0.1:${server.port}/ws',
      );
      final List<String> notifications = <String>[];
      final RpcPeer peer = RpcPeer(
        send: (Object? msg) => ws.add(jsonEncode(msg)),
        incoming: ws.cast<String>().map<Object?>(jsonDecode),
      );
      final StreamSubscription<RpcNotification> sub = peer.notifications.listen(
        (RpcNotification n) => notifications.add(n.method),
      );

      try {
        final Map<String, Object?> created = (await peer.call(
          'buddies.create',
          <String, Object?>{
            'name': 'WS Buddy',
            'providerId': 'omp',
            'color': '#9b6bff',
          },
        ))! as Map<String, Object?>;
        final Buddy buddy = Buddy.fromJson(
          (created['buddy']! as Map).cast<String, Object?>(),
        );
        expect(buddy.name, equals('WS Buddy'));
        expect(buddy.color, equals('#9B6BFF'));

        final Map<String, Object?> recolored = (await peer.call(
          'buddies.update',
          <String, Object?>{'buddyId': buddy.id, 'color': '#14B8A6'},
        ))! as Map<String, Object?>;
        expect(
          Buddy.fromJson((recolored['buddy']! as Map).cast<String, Object?>())
              .color,
          equals('#14B8A6'),
        );

        final Map<String, Object?> cleared = (await peer.call(
          'buddies.update',
          <String, Object?>{'buddyId': buddy.id, 'color': null},
        ))! as Map<String, Object?>;
        expect(
          Buddy.fromJson((cleared['buddy']! as Map).cast<String, Object?>())
              .color,
          isNull,
        );

        final Map<String, Object?> listRes = (await peer.call(
          'buddies.list',
          const <String, Object?>{},
        ))! as Map<String, Object?>;
        expect((listRes['buddies']! as List), hasLength(1));

        await peer.call('buddies.memos.upsert', <String, Object?>{
          'buddyId': buddy.id,
          'key': 'k1',
          'content': 'Remember this',
        });

        await peer.call('buddies.send', <String, Object?>{
          'buddyId': buddy.id,
          'text': 'Hello!',
        });
        await _waitUntil(() => !buddyEngine.isBusy);
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final Map<String, Object?> historyRes = (await peer.call(
          'buddies.history',
          <String, Object?>{'buddyId': buddy.id},
        ))! as Map<String, Object?>;
        final BuddyHistoryPage page = BuddyHistoryPage.fromJson(historyRes);
        expect(
          page.events.any((SessionEvent e) => e is AgentMessageChunkEvent),
          isTrue,
        );
        expect(notifications, contains('buddy.created'));
        expect(notifications, contains('buddy.event'));
        expect(notifications, contains('buddy.memosUpdated'));

        await peer.call('buddies.delete', <String, Object?>{
          'buddyId': buddy.id,
        });
        expect(notifications, contains('buddy.removed'));
      } finally {
        await sub.cancel();
        peer.close();
        await ws.close();
        await server.close();
        await buddyEngine.dispose();
        await sessionEngine.dispose();
        store.dispose();
      }
    });

    test('supports inline, chunked upload attachments, and workspace downloads over WS', () async {
      final Directory tmp = Directory.systemTemp.createTempSync(
        'speeddial-buddy-files-',
      );
      addTearDown(() => tmp.deleteSync(recursive: true));

      final DaemonStore store = DaemonStore('${tmp.path}/speeddial.db');
      final ProviderRegistry providers = ProviderRegistry(
        modelsProbe: (_) async => const <String>[],
        catalogProbe: (_) async => const <String>[],
      );
      final SessionEngine sessionEngine = SessionEngine(
        store: store,
        providers: providers,
      );
      final List<String> prompts = <String>[];
      final List<List<Map<String, Object?>>> promptBlocks =
          <List<Map<String, Object?>>>[];
      final List<_ScriptedTurn> turns = <_ScriptedTurn>[
        _ScriptedTurn(reply: 'Got inline files'),
        _ScriptedTurn(reply: 'Got oversized upload'),
      ];
      final BuddyEngine buddyEngine = BuddyEngine(
        store: store,
        providers: providers,
        watcherPollInterval: const Duration(hours: 1),
        agentSpawner: ({
          required ProviderSpec spec,
          required String cwd,
          required Map<String, String>? environment,
          required String? systemPromptAppend,
          required AgentPermissionHandler requestPermission,
          required AgentQuestionHandler requestQuestions,
          required AcpReadTextFileHandler readTextFile,
          required AcpWriteTextFileHandler writeTextFile,
        }) => _FakeBuddyAgentClient(
          scriptedTurns: turns,
          recordedPrompts: prompts,
          recordedPromptBlocks: promptBlocks,
          systemPromptAppend: systemPromptAppend,
        ),
      );
      await buddyEngine.restore();

      final SpeedDialServer server = await SpeedDialServer.bind(
        host: '127.0.0.1',
        port: 0,
        engine: sessionEngine,
        store: store,
        providers: providers,
        buddies: buddyEngine,
      );

      final WebSocket ws = await WebSocket.connect(
        'ws://127.0.0.1:${server.port}/ws',
      );
      final RpcPeer peer = RpcPeer(
        send: (Object? msg) => ws.add(jsonEncode(msg)),
        incoming: ws.cast<String>().map<Object?>(jsonDecode),
      );

      try {
        final Map<String, Object?> created = (await peer.call(
          'buddies.create',
          <String, Object?>{'name': 'Files Buddy', 'providerId': 'omp'},
        ))! as Map<String, Object?>;
        final Buddy buddy = Buddy.fromJson(
          (created['buddy']! as Map).cast<String, Object?>(),
        );

        // 1. Send inline text + image with empty text.
        final List<int> pngBytes = <int>[0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4];
        await peer.call('buddies.send', <String, Object?>{
          'buddyId': buddy.id,
          'text': '',
          'attachments': <Map<String, Object?>>[
            <String, Object?>{
              'name': 'notes.txt',
              'mimeType': 'text/plain',
              'data': base64Encode(utf8.encode('hello from file')),
            },
            <String, Object?>{
              'name': 'shot.png',
              'mimeType': 'image/png',
              'data': base64Encode(pngBytes),
            },
          ],
        });
        await _waitUntil(() => !buddyEngine.isBusy && promptBlocks.isNotEmpty);

        final List<Map<String, Object?>> firstBlocks = promptBlocks.first;
        expect(
          firstBlocks.any(
            (Map<String, Object?> b) =>
                b['type'] == 'resource' &&
                ((b['resource'] as Map?)?['text'] == 'hello from file'),
          ),
          isTrue,
        );
        expect(
          firstBlocks.any(
            (Map<String, Object?> b) =>
                b['type'] == 'image' && b['mimeType'] == 'image/png',
          ),
          isTrue,
        );

        // Verify persisted attachments are readable via attachments.read.
        final BuddyHistoryPage page1 = BuddyHistoryPage.fromJson(
          (await peer.call('buddies.history', <String, Object?>{
            'buddyId': buddy.id,
          }))! as Map<String, Object?>,
        );
        final UserMessageEvent userEvt = page1.events
            .whereType<UserMessageEvent>()
            .first;
        expect(userEvt.attachments, hasLength(2));
        final Map<String, Object?> readAtt = (await peer.call(
          'attachments.read',
          <String, Object?>{
            'sessionId': 'buddy:${buddy.id}',
            'attachmentId': userEvt.attachments.first.id,
          },
        ))! as Map<String, Object?>;
        final AttachmentData attData = AttachmentData.fromJson(
          (readAtt['attachment']! as Map).cast<String, Object?>(),
        );
        expect(utf8.decode(base64Decode(attData.data)), 'hello from file');

        // 2. Upload an oversized binary file (> kMaxAttachmentBytes) in chunks.
        final int oversizedLen = kMaxAttachmentBytes + 1024;
        final Uint8List oversized = Uint8List(oversizedLen);
        for (int i = 0; i < oversizedLen; i++) {
          oversized[i] = i & 0xff;
        }
        final Map<String, Object?> beginRes = (await peer.call(
          'uploads.begin',
          <String, Object?>{'size': oversizedLen},
        ))! as Map<String, Object?>;
        final String uploadId = beginRes['uploadId']! as String;
        int offset = 0;
        while (offset < oversizedLen) {
          final int end = offset + kMaxUploadChunkBytes < oversizedLen
              ? offset + kMaxUploadChunkBytes
              : oversizedLen;
          final Map<String, Object?> appRes = (await peer.call(
            'uploads.append',
            <String, Object?>{
              'uploadId': uploadId,
              'offset': offset,
              'data': base64Encode(Uint8List.sublistView(oversized, offset, end)),
            },
          ))! as Map<String, Object?>;
          offset = appRes['received']! as int;
        }
        await peer.call('buddies.send', <String, Object?>{
          'buddyId': buddy.id,
          'text': 'Check this archive',
          'attachments': <Map<String, Object?>>[
            <String, Object?>{
              'name': 'bundle.bin',
              'mimeType': 'application/octet-stream',
              'uploadId': uploadId,
            },
          ],
        });
        await _waitUntil(() => !buddyEngine.isBusy && promptBlocks.length >= 2);

        final List<Map<String, Object?>> secondBlocks = promptBlocks[1];
        final Map<String, Object?> linkBlock = secondBlocks.firstWhere(
          (Map<String, Object?> b) => b['type'] == 'resource_link',
        );
        final String linkedPath = Uri.parse(linkBlock['uri']! as String)
            .toFilePath();
        expect(File(linkedPath).existsSync(), isTrue);
        expect(File(linkedPath).lengthSync(), equals(oversizedLen));

        // Oversized file-backed attachment is rejected by attachments.read.
        final BuddyHistoryPage page2 = BuddyHistoryPage.fromJson(
          (await peer.call('buddies.history', <String, Object?>{
            'buddyId': buddy.id,
          }))! as Map<String, Object?>,
        );
        final UserMessageEvent uploadEvt = page2.events
            .whereType<UserMessageEvent>()
            .last;
        expect(
          () => peer.call('attachments.read', <String, Object?>{
            'sessionId': 'buddy:${buddy.id}',
            'attachmentId': uploadEvt.attachments.first.id,
          }),
          throwsA(
            isA<DaemonError>().having((DaemonError e) => e.code, 'code', -32602),
          ),
        );

        // 3. Download a file from the Buddy's workspace via fs.downloadChunk.
        final String wsFile =
            '${buddyEngine.workspaceDirectory(buddy.id)}/report.txt';
        File(wsFile).writeAsStringSync('buddy workspace output');
        final Map<String, Object?> chunkRes = (await peer.call(
          'fs.downloadChunk',
          <String, Object?>{
            'sessionId': 'buddy:${buddy.id}',
            'path': 'report.txt',
            'offset': 0,
          },
        ))! as Map<String, Object?>;
        final FileDownloadChunk chunk = FileDownloadChunk.fromJson(chunkRes);
        expect(chunk.name, equals('report.txt'));
        expect(
          utf8.decode(base64Decode(chunk.data)),
          equals('buddy workspace output'),
        );
      } finally {
        peer.close();
        await ws.close();
        await server.close();
        await buddyEngine.dispose();
        await sessionEngine.dispose();
        store.dispose();
      }
    });

    test('scopes MCP servers to Buddies and reloads warm Buddy sessions on change', () async {
      final Directory tmp = Directory.systemTemp.createTempSync(
        'speeddial-buddy-mcp-',
      );
      addTearDown(() => tmp.deleteSync(recursive: true));
      final Directory projectDir = Directory('${tmp.path}/backoffice')
        ..createSync(recursive: true);

      final DaemonStore store = DaemonStore('${tmp.path}/speeddial.db');
      final ProviderRegistry providers = ProviderRegistry(
        modelsProbe: (_) async => const <String>[],
        catalogProbe: (_) async => const <String>[],
      );
      final SessionEngine sessionEngine = SessionEngine(
        store: store,
        providers: providers,
      );
      int spawnCount = 0;
      final List<List<Map<String, Object?>>> capturedMcpConfigs =
          <List<Map<String, Object?>>>[];
      final List<_ScriptedTurn> turns = <_ScriptedTurn>[
        _ScriptedTurn(reply: 'First reply'),
        _ScriptedTurn(reply: 'Reloaded reply'),
      ];
      final BuddyEngine buddyEngine = BuddyEngine(
        store: store,
        providers: providers,
        watcherPollInterval: const Duration(hours: 1),
        agentSpawner: ({
          required ProviderSpec spec,
          required String cwd,
          required Map<String, String>? environment,
          required String? systemPromptAppend,
          required AgentPermissionHandler requestPermission,
          required AgentQuestionHandler requestQuestions,
          required AcpReadTextFileHandler readTextFile,
          required AcpWriteTextFileHandler writeTextFile,
        }) {
          spawnCount++;
          return _RecordingMcpBuddyAgentClient(
            scriptedTurns: turns,
            capturedMcpConfigs: capturedMcpConfigs,
          );
        },
      );
      await buddyEngine.restore();

      final SpeedDialServer server = await SpeedDialServer.bind(
        host: '127.0.0.1',
        port: 0,
        engine: sessionEngine,
        store: store,
        providers: providers,
        buddies: buddyEngine,
        mcpConnector: (
          StoredMcpServer stored,
          String cwd,
        ) async => _FakeMcpUpstream(stored.profile.name),
      );

      final WebSocket ws = await WebSocket.connect(
        'ws://127.0.0.1:${server.port}/ws',
      );
      final RpcPeer peer = RpcPeer(
        send: (Object? msg) => ws.add(jsonEncode(msg)),
        incoming: ws.cast<String>().map<Object?>(jsonDecode),
      );

      try {
        final Project project = Project.fromJson(
          ((await peer.call('projects.add', <String, Object?>{
                    'path': projectDir.path,
                    'name': 'backoffice',
                  }))!
                  as Map<String, Object?>)['project']!
              as Map<String, Object?>,
        );
        final Buddy buddy = Buddy.fromJson(
          ((await peer.call('buddies.create', <String, Object?>{
                    'name': 'Ops Buddy',
                    'providerId': 'omp',
                  }))!
                  as Map<String, Object?>)['buddy']!
              as Map<String, Object?>,
        );

        // Create Firefox MCP scoped ONLY to backoffice project.
        final McpServerProfile firefox = McpServerProfile.fromJson(
          ((await peer.call('mcp.create', <String, Object?>{
                    'name': 'Firefox',
                    'transport': 'stdio',
                    'enabled': true,
                    'projectIds': <String>[project.id],
                    'command': 'npx',
                    'args': <String>['@mozilla/firefox-devtools-mcp'],
                  }))!
                  as Map<String, Object?>)['server']!
              as Map<String, Object?>,
        );
        expect(firefox.projectIds, <String>[project.id]);
        expect(firefox.buddyIds, isEmpty);

        // Start Buddy's warm session.
        await peer.call('buddies.send', <String, Object?>{
          'buddyId': buddy.id,
          'text': 'Hello',
        });
        await _waitUntil(() => !buddyEngine.isBusy && spawnCount == 1);
        expect(capturedMcpConfigs, hasLength(1));

        // Connect as Buddy's BuiltInMcpServer over loopback WS.
        final Map<String, Object?> mcpDesc = capturedMcpConfigs.single.single;
        final Map<String, String> mcpEnv = <String, String>{
          for (final Map<Object?, Object?> entry
              in (mcpDesc['env']! as List<Object?>).cast<Map<Object?, Object?>>())
            entry['name']! as String: entry['value']! as String,
        };
        final WebSocket mcpWs = await WebSocket.connect(
          mcpEnv[kMcpDaemonUrlEnv]!,
        );
        final RpcPeer mcpPeer = RpcPeer(
          send: (Object? msg) => mcpWs.add(jsonEncode(msg)),
          incoming: mcpWs.cast<String>().map<Object?>(jsonDecode),
        );
        try {
          await mcpPeer.call('internal.mcpAuthenticate', <String, Object?>{
            'secret': mcpEnv[kMcpSecretEnv],
            'sessionId': mcpEnv[kMcpSessionIdEnv],
          });

          // Before granting Buddy access: Firefox is NOT visible to Buddy.
          final Map<String, Object?> beforeList = (await mcpPeer.call(
            'internal.mcpListTools',
            const <String, Object?>{},
          ))! as Map<String, Object?>;
          expect(beforeList['tools'], isEmpty);

          // Grant Firefox to Buddy alongside backoffice -> warm Buddy rotates!
          final McpServerProfile updated = McpServerProfile.fromJson(
            ((await peer.call('mcp.update', <String, Object?>{
                      'id': firefox.id,
                      'name': firefox.name,
                      'transport': 'stdio',
                      'enabled': true,
                      'projectIds': <String>[project.id],
                      'buddyIds': <String>[buddy.id],
                      'command': 'npx',
                      'args': <String>['@mozilla/firefox-devtools-mcp'],
                    }))!
                    as Map<String, Object?>)['server']!
                as Map<String, Object?>,
          );
          expect(updated.buddyIds, <String>[buddy.id]);

          // Buddy's MCP proxy now lists and calls Firefox__open_tab.
          final Map<String, Object?> afterList = (await mcpPeer.call(
            'internal.mcpListTools',
            const <String, Object?>{},
          ))! as Map<String, Object?>;
          final List<Map<String, Object?>> tools = (afterList['tools']! as List)
              .cast<Map<String, Object?>>();
          expect(
            tools.map((Map<String, Object?> t) => t['name']),
            contains('Firefox__open_tab'),
          );

          final Map<String, Object?> callRes = (await mcpPeer.call(
            'internal.mcpCallTool',
            <String, Object?>{
              'name': 'Firefox__open_tab',
              'arguments': const <String, Object?>{},
            },
          ))! as Map<String, Object?>;
          expect(callRes.toString(), contains('Firefox:open_tab'));

          // Next turn must spawn a fresh Buddy session (not reuse the stale one).
          await peer.call('buddies.send', <String, Object?>{
            'buddyId': buddy.id,
            'text': 'Check browser now',
          });
          await _waitUntil(() => !buddyEngine.isBusy && spawnCount == 2);
          expect(spawnCount, equals(2));

          // Buddy-only server must NOT leak into regular projects.
          final McpServerProfile buddyOnly = McpServerProfile.fromJson(
            ((await peer.call('mcp.create', <String, Object?>{
                      'name': 'BuddySecret',
                      'transport': 'stdio',
                      'enabled': true,
                      'projectIds': const <String>[],
                      'buddyIds': <String>[buddy.id],
                      'command': 'echo',
                    }))!
                    as Map<String, Object?>)['server']!
                as Map<String, Object?>,
          );
          expect(
            store
                .listEnabledMcpServersFor(project.id)
                .map((s) => s.profile.id),
            isNot(contains(buddyOnly.id)),
          );
          expect(
            store
                .listEnabledMcpServersForBuddy(buddy.id)
                .map((s) => s.profile.id),
            containsAll(<String>[firefox.id, buddyOnly.id]),
          );

          // Deleting the Buddy removes it from Firefox and deletes BuddySecret.
          await peer.call('buddies.delete', <String, Object?>{
            'buddyId': buddy.id,
          });
          expect(store.getMcpServer(buddyOnly.id), isNull);
          expect(store.getMcpServer(firefox.id)?.buddyIds, isEmpty);
          expect(store.getMcpServer(firefox.id)?.projectIds, <String>[
            project.id,
          ]);
        } finally {
          mcpPeer.close();
          await mcpWs.close();
        }
      } finally {
        peer.close();
        await ws.close();
        await server.close();
        await buddyEngine.dispose();
        await sessionEngine.dispose();
        store.dispose();
      }
    });

    test('splits synthetic messageIds across interleaved tool calls', () async {
      final Directory tmp = Directory.systemTemp.createTempSync(
        'speeddial-buddy-split-',
      );
      addTearDown(() => tmp.deleteSync(recursive: true));

      final DaemonStore store = DaemonStore('${tmp.path}/speeddial.db');
      final ProviderRegistry providers = ProviderRegistry(
        modelsProbe: (_) async => const <String>[],
        catalogProbe: (_) async => const <String>[],
      );
      final List<_ScriptedTurn> turns = <_ScriptedTurn>[
        _ScriptedTurn(
          reply: '',
          updates: <AcpSessionUpdate>[
            const AcpAgentMessageChunk(text: 'Checking Fastmail.'),
            const AcpToolCall(
              toolCall: AcpToolCallData(
                id: 'tc-1',
                title: 'Check mailbox',
                kind: 'other',
                status: 'in_progress',
                content: <AcpToolCallContent>[],
                locations: <AcpToolCallLocation>[],
                rawInput: <String, Object?>{},
                rawOutput: <String, Object?>{},
              ),
            ),
            const AcpToolCallUpdate(
              toolCallId: 'tc-1',
              fields: <String, Object?>{'status': 'completed'},
            ),
            const AcpAgentMessageChunk(text: 'Found '),
            const AcpAgentMessageChunk(text: 'Inbox.'),
            const AcpToolCall(
              toolCall: AcpToolCallData(
                id: 'tc-2',
                title: 'Verify folders',
                kind: 'other',
                status: 'completed',
                content: <AcpToolCallContent>[],
                locations: <AcpToolCallLocation>[],
                rawInput: <String, Object?>{},
                rawOutput: <String, Object?>{},
              ),
            ),
            const AcpAgentMessageChunk(text: 'All set!'),
          ],
        ),
      ];
      final BuddyEngine buddyEngine = BuddyEngine(
        store: store,
        providers: providers,
        watcherPollInterval: const Duration(hours: 1),
        agentSpawner: ({
          required ProviderSpec spec,
          required String cwd,
          required Map<String, String>? environment,
          required String? systemPromptAppend,
          required AgentPermissionHandler requestPermission,
          required AgentQuestionHandler requestQuestions,
          required AcpReadTextFileHandler readTextFile,
          required AcpWriteTextFileHandler writeTextFile,
        }) => _FakeBuddyAgentClient(
          scriptedTurns: turns,
          recordedPrompts: <String>[],
        ),
      );
      await buddyEngine.restore();

      try {
        final Buddy buddy = await buddyEngine.createBuddy(
          name: 'Accountant',
          providerId: 'freehand',
        );
        await buddyEngine.sendMessage(buddy.id, text: 'Check fastmail');
        await _waitUntil(() => !buddyEngine.isBusy);

        final BuddyHistoryPage history = buddyEngine.history(buddy.id);
        final List<AgentMessageChunkEvent> msgEvents = history.events
            .whereType<AgentMessageChunkEvent>()
            .toList();
        // Consecutive chunks before a tool call coalesce into one message
        // while messages separated by tool calls keep distinct messageIds.
        expect(msgEvents, hasLength(3));
        expect(
          msgEvents.map((AgentMessageChunkEvent e) => e.text).toList(),
          equals(<String>['Checking Fastmail.', 'Found Inbox.', 'All set!']),
        );
        expect(
          msgEvents.map((AgentMessageChunkEvent e) => e.messageId).toSet(),
          hasLength(3),
        );

        // Stored message in buddy.db separates segments with blank lines.
        final BuddyStore buddyDb = BuddyStore(buddy.dbPath);
        try {
          expect(
            buddyDb.latestBuddyMessage()?.content,
            equals('Checking Fastmail.\n\nFound Inbox.\n\nAll set!'),
          );
        } finally {
          buddyDb.dispose();
        }
      } finally {
        await buddyEngine.dispose();
        store.dispose();
      }
    });

    test('BuddyStore.listHistory coalesces long chunk runs and preserves maxSeq', () {
      final Directory tmp = Directory.systemTemp.createTempSync(
        'speeddial-buddy-coalesce-',
      );
      addTearDown(() => tmp.deleteSync(recursive: true));

      final BuddyStore buddyStore = BuddyStore('${tmp.path}/buddy.db');
      try {
        buddyStore.appendEvent(
          't0',
          const UserMessageEvent(text: 'Older'),
          visible: true,
        );
        for (int i = 0; i < 260; i++) {
          buddyStore.appendEvent(
            't1',
            AgentMessageChunkEvent(text: '[$i]', messageId: 'm1'),
            visible: true,
          );
        }
        buddyStore.appendEvent(
          't1',
          const TurnCompleteEvent(stopReason: 'end_turn'),
          visible: true,
        );
        // Simulate an in-progress trailing streamed message.
        buddyStore.appendEvent(
          't2',
          const AgentMessageChunkEvent(text: 'Live ', messageId: 'm2'),
          visible: true,
        );
        final ({int seq, DateTime timestamp, SessionEvent event}) latest =
            buddyStore.appendEvent(
              't2',
              const AgentMessageChunkEvent(text: 'now', messageId: 'm2'),
              visible: true,
            );

        // Page of limit=2 returns TurnComplete + trailing live run (with maxSeq
        // preserved so live WS deduplication still knows the newest raw seq).
        final BuddyHistoryPage page1 = buddyStore.listHistory(limit: 2);
        expect(page1.hasMore, isTrue);
        expect(page1.events.last.seq, equals(latest.seq));
        expect(
          page1.events
              .whereType<AgentMessageChunkEvent>()
              .map((AgentMessageChunkEvent e) => e.text)
              .join(),
          equals('Live now'),
        );

        // Next page fetches the entire 260-chunk message intact as ONE event
        // (even though raw chunks > limit) plus the preceding user message.
        final BuddyHistoryPage page2 = buddyStore.listHistory(
          beforeSeq: page1.events.first.seq,
          limit: 2,
        );
        expect(page2.hasMore, isFalse);
        expect(page2.events, hasLength(2));
        expect((page2.events[0] as UserMessageEvent).text, equals('Older'));
        final AgentMessageChunkEvent coalesced =
            page2.events[1] as AgentMessageChunkEvent;
        expect(coalesced.seq, equals(2));
        expect(
          coalesced.text,
          equals(List<String>.generate(260, (int i) => '[$i]').join()),
        );
      } finally {
        buddyStore.dispose();
      }
    });

    test('BuddyStore.listHistory skips corrupt event rows instead of failing', () {
      final Directory tmp = Directory.systemTemp.createTempSync(
        'speeddial-buddy-corrupt-',
      );
      addTearDown(() => tmp.deleteSync(recursive: true));
      final String dbPath = '${tmp.path}/buddy.db';
      final BuddyStore buddyStore = BuddyStore(dbPath);
      try {
        buddyStore.appendEvent(
          't1',
          const UserMessageEvent(text: 'Before'),
          visible: true,
        );
        // Simulate an agent-corrupted event row written directly to buddy.db.
        final Database raw = sqlite3.open(dbPath);
        try {
          raw.execute(
            "INSERT INTO events (turn_id, visible, timestamp, json) "
            "VALUES ('t1', 1, '2026-12-15T00:00:00.000Z', '{\"type\":\"unknownType\"}')",
          );
          raw.execute(
            "INSERT INTO events (turn_id, visible, timestamp, json) "
            "VALUES ('t1', 1, '2026-12-15T00:00:01.000Z', 'not-json')",
          );
        } finally {
          raw.close();
        }
        buddyStore.appendEvent(
          't1',
          const AgentMessageChunkEvent(text: 'After', messageId: 'm1'),
          visible: true,
        );

        final BuddyHistoryPage page = buddyStore.listHistory();
        expect(page.events, hasLength(2));
        expect((page.events[0] as UserMessageEvent).text, equals('Before'));
        expect(
          (page.events[1] as AgentMessageChunkEvent).text,
          equals('After'),
        );
      } finally {
        buddyStore.dispose();
      }
    });
  });

  group('BuddyEngine proactive stall resilience', () {
    late DaemonStore store;
    late ProviderRegistry providers;
    late DateTime clock;

    setUp(() {
      clock = DateTime.utc(2026, 12, 30, 7, 45);
      store = DaemonStore(':memory:');
      providers = ProviderRegistry(
        modelsProbe: (_) async => const <String>[],
        catalogProbe: (_) async => const <String>[],
      );
    });

    tearDown(() {
      store.dispose();
    });

    AcpToolCall runningTool(String id, String title) => AcpToolCall(
      toolCall: AcpToolCallData(
        id: id,
        title: title,
        kind: 'execute',
        status: 'running',
        content: const <AcpToolCallContent>[],
        locations: const <AcpToolCallLocation>[],
        rawInput: const <String, Object?>{},
        rawOutput: const <String, Object?>{},
      ),
    );

    test('system prompt warns against leaving finite background tasks dangling', () {
      final Buddy buddy = Buddy(
        id: 'b-prompt',
        name: 'VPT',
        providerId: 'antigravity',
        dbPath: '/tmp/buddy.db',
        createdAt: DateTime.utc(2026, 12, 30),
        updatedAt: DateTime.utc(2026, 12, 30),
      );
      final String prompt = buildBuddySystemPrompt(
        buddy: buddy,
        memos: const <BuddyMemo>[],
        now: DateTime.utc(2026, 12, 30),
      );
      expect(prompt, contains('Do not leave finite background shell commands'));
      expect(prompt, contains('delay delivery of your reply'));
    });

    test(
      'recovers reply and recycles wedged client when proactive turn stalls after speaking',
      () async {
        final List<_ControllableBuddyAgentClient> spawned =
            <_ControllableBuddyAgentClient>[];
        final List<Buddy> buddySnapshots = <Buddy>[];
        final List<String> proactiveReplies = <String>[];
        final List<String> allReplies = <String>[];

        final BuddyEngine stallEngine = BuddyEngine(
          store: store,
          providers: providers,
          now: () => clock,
          watcherPollInterval: const Duration(hours: 1),
          postReplyStallTimeout: const Duration(milliseconds: 80),
          proactiveInactivityTimeout: const Duration(seconds: 5),
          stallCancelGrace: const Duration(milliseconds: 20),
          onBuddyUpdated: buddySnapshots.add,
          onProactiveReply: (_, String text) => proactiveReplies.add(text),
          onReply: (_, String text) => allReplies.add(text),
          agentSpawner: ({
            required ProviderSpec spec,
            required String cwd,
            required Map<String, String>? environment,
            required String? systemPromptAppend,
            required AgentPermissionHandler requestPermission,
            required AgentQuestionHandler requestQuestions,
            required AcpReadTextFileHandler readTextFile,
            required AcpWriteTextFileHandler writeTextFile,
          }) {
            final _ControllableBuddyAgentClient client =
                _ControllableBuddyAgentClient();
            spawned.add(client);
            return client;
          },
        );
        addTearDown(stallEngine.dispose);

        final Buddy buddy = await stallEngine.createBuddy(
          name: 'VPT',
          providerId: 'omp',
          heartbeatMinutes: 0,
        );

        final Completer<void> firstPromptStarted = Completer<void>();
        final Completer<PromptResult> neverFinishingPrompt =
            Completer<PromptResult>();
        final List<
          Future<PromptResult> Function(StreamController<AcpSessionUpdate>)
        >
        handlers =
            <Future<PromptResult> Function(StreamController<AcpSessionUpdate>)>[
              (StreamController<AcpSessionUpdate> stream) {
                firstPromptStarted.complete();
                stream.add(
                  runningTool(
                    'call-find',
                    'find ~ -maxdepth 4 -name AuthKey_*.p8',
                  ),
                );
                stream.add(
                  const AcpAgentMessageChunk(
                    text: 'Both builds hit the same local signing blocker.',
                    messageId: 'step-86',
                  ),
                );
                stream.add(const AcpUsageUpdate(size: 100000, used: 82900));
                return neverFinishingPrompt.future;
              },
              (StreamController<AcpSessionUpdate> stream) async {
                stream.add(
                  const AcpAgentMessageChunk(
                    text: 'Kicking off CI builds now!',
                    messageId: 'step-2',
                  ),
                );
                await Future<void>.delayed(Duration.zero);
                return const PromptResult(stopReason: 'end_turn');
              },
            ];

        stallEngine.notifySubSessionFinished(
          SubSessionFinishedEvent(
            sessionId: 'sess-1',
            projectId: 'proj-1',
            title: 'Build Staging vpt-technologist',
            outcome: 'completed',
            finalText: 'Signing cert expired',
            finishedAt: clock,
          ),
          buddyId: buddy.id,
        );

        await _waitUntil(() => spawned.isNotEmpty);
        spawned.first.onPrompt = handlers[0];
        await firstPromptStarted.future;

        await _waitUntil(
          () =>
              stallEngine.getBuddy(buddy.id)!.status == BuddyStatus.idle &&
              proactiveReplies.isNotEmpty,
        );

        expect(
          proactiveReplies,
          equals(<String>['Both builds hit the same local signing blocker.']),
        );
        expect(
          allReplies,
          equals(<String>['Both builds hit the same local signing blocker.']),
        );
        expect(spawned.first.cancelCalls, equals(1));
        expect(spawned.first.isClosed, isTrue);

        expect(
          buddySnapshots.any(
            (Buddy b) =>
                b.status == BuddyStatus.checking &&
                b.activeTurnSource == BuddyTurnSource.subSession &&
                (b.activeTurnLabel ?? '').contains(
                  'Sub-session · Build Staging vpt-technologist',
                ) &&
                b.activeTurnStartedAt != null,
          ),
          isTrue,
        );
        expect(
          buddySnapshots.any(
            (Buddy b) =>
                b.status == BuddyStatus.checking &&
                (b.activeTurnLabel ?? '').contains('Writing reply…'),
          ),
          isTrue,
        );
        final Buddy settled = stallEngine.getBuddy(buddy.id)!;
        expect(settled.activeTurnSource, isNull);
        expect(settled.activeTurnLabel, isNull);
        expect(settled.activeTurnStartedAt, isNull);
        expect(settled.unreadCount, equals(1));

        final BuddyHistoryPage visible = stallEngine.history(buddy.id);
        expect(
          visible.events
              .whereType<AgentMessageChunkEvent>()
              .map((e) => e.text)
              .join(),
          contains('Both builds hit the same local signing blocker.'),
        );
        expect(stallEngine.listTurns(buddy.id).first.status, equals('completed'));
        expect(stallEngine.listTurns(buddy.id).first.spoke, isTrue);

        await stallEngine.sendMessage(buddy.id, text: 'Run CI');
        await _waitUntil(() => spawned.length == 2);
        spawned[1].onPrompt = handlers[1];
        await _waitUntil(
          () =>
              stallEngine.getBuddy(buddy.id)!.status == BuddyStatus.idle &&
              allReplies.length == 2,
        );
        expect(allReplies.last, equals('Kicking off CI builds now!'));
      },
    );

    test(
      'does not trigger post-reply stall when a tool call starts after pre-tool commentary',
      () async {
        final List<_ControllableBuddyAgentClient> spawned =
            <_ControllableBuddyAgentClient>[];
        final List<String> proactiveReplies = <String>[];

        final BuddyEngine stallEngine = BuddyEngine(
          store: store,
          providers: providers,
          now: () => clock,
          watcherPollInterval: const Duration(hours: 1),
          postReplyStallTimeout: const Duration(milliseconds: 60),
          proactiveInactivityTimeout: const Duration(seconds: 5),
          stallCancelGrace: const Duration(milliseconds: 20),
          onProactiveReply: (_, String text) => proactiveReplies.add(text),
          agentSpawner: ({
            required ProviderSpec spec,
            required String cwd,
            required Map<String, String>? environment,
            required String? systemPromptAppend,
            required AgentPermissionHandler requestPermission,
            required AgentQuestionHandler requestQuestions,
            required AcpReadTextFileHandler readTextFile,
            required AcpWriteTextFileHandler writeTextFile,
          }) {
            final _ControllableBuddyAgentClient client =
                _ControllableBuddyAgentClient();
            spawned.add(client);
            return client;
          },
        );
        addTearDown(stallEngine.dispose);

        final Buddy buddy = await stallEngine.createBuddy(
          name: 'Watcher',
          providerId: 'omp',
          heartbeatMinutes: 0,
        );
        await stallEngine.nudge(buddy.id);
        await _waitUntil(() => spawned.isNotEmpty);
        spawned.first.onPrompt =
            (StreamController<AcpSessionUpdate> stream) async {
              stream.add(
                const AcpAgentMessageChunk(
                  text: 'Let me check the logs first.',
                  messageId: 'pre-tool',
                ),
              );
              stream.add(runningTool('call-slow', 'Check logs'));
              await Future<void>.delayed(const Duration(milliseconds: 140));
              stream.add(
                const AcpAgentMessageChunk(
                  text: 'NO_REPLY',
                  messageId: 'final',
                ),
              );
              await Future<void>.delayed(Duration.zero);
              return const PromptResult(stopReason: 'end_turn');
            };

        await _waitUntil(
          () =>
              stallEngine.getBuddy(buddy.id)!.status == BuddyStatus.idle &&
              stallEngine.listTurns(buddy.id).first.status == 'completed',
        );
        expect(spawned.first.cancelCalls, equals(0));
        expect(spawned.first.isClosed, isFalse);
        expect(proactiveReplies, isEmpty);
        expect(stallEngine.listTurns(buddy.id).first.spoke, isFalse);
      },
    );

    test(
      'proactive inactivity timeout cancels hung tool, records error, and unblocks queue',
      () async {
        final List<_ControllableBuddyAgentClient> spawned =
            <_ControllableBuddyAgentClient>[];
        final List<String> allReplies = <String>[];

        final BuddyEngine stallEngine = BuddyEngine(
          store: store,
          providers: providers,
          now: () => clock,
          watcherPollInterval: const Duration(hours: 1),
          postReplyStallTimeout: const Duration(milliseconds: 60),
          proactiveInactivityTimeout: const Duration(milliseconds: 100),
          stallCancelGrace: const Duration(milliseconds: 20),
          onReply: (_, String text) => allReplies.add(text),
          agentSpawner: ({
            required ProviderSpec spec,
            required String cwd,
            required Map<String, String>? environment,
            required String? systemPromptAppend,
            required AgentPermissionHandler requestPermission,
            required AgentQuestionHandler requestQuestions,
            required AcpReadTextFileHandler readTextFile,
            required AcpWriteTextFileHandler writeTextFile,
          }) {
            final _ControllableBuddyAgentClient client =
                _ControllableBuddyAgentClient();
            spawned.add(client);
            return client;
          },
        );
        addTearDown(stallEngine.dispose);

        final Buddy buddy = await stallEngine.createBuddy(
          name: 'HungTool',
          providerId: 'omp',
          heartbeatMinutes: 0,
        );
        await stallEngine.nudge(buddy.id);
        await _waitUntil(() => spawned.isNotEmpty);
        spawned.first.onPrompt = (StreamController<AcpSessionUpdate> stream) {
          stream.add(runningTool('call-hung', 'find ~'));
          return Completer<PromptResult>().future;
        };

        await _waitUntil(
          () => stallEngine.getBuddy(buddy.id)!.status == BuddyStatus.error,
        );
        final Buddy errored = stallEngine.getBuddy(buddy.id)!;
        expect(errored.lastError, contains('Proactive turn timed out'));
        expect(errored.activeTurnSource, isNull);
        expect(errored.activeTurnLabel, isNull);
        expect(spawned.first.isClosed, isTrue);
        expect(stallEngine.listTurns(buddy.id).first.status, equals('error'));

        await stallEngine.sendMessage(buddy.id, text: 'Are you back?');
        await _waitUntil(() => spawned.length == 2);
        spawned[1].onPrompt = (StreamController<AcpSessionUpdate> stream) async {
          stream.add(const AcpAgentMessageChunk(text: 'Back!', messageId: 'm'));
          await Future<void>.delayed(Duration.zero);
          return const PromptResult(stopReason: 'end_turn');
        };
        await _waitUntil(
          () =>
              stallEngine.getBuddy(buddy.id)!.status == BuddyStatus.idle &&
              allReplies.contains('Back!'),
        );
      },
    );

    test(
      'manual cancel preserves completed proactive reply even on wedged client, but suppresses pre-tool narration',
      () async {
        final List<_ControllableBuddyAgentClient> spawned =
            <_ControllableBuddyAgentClient>[];
        final BuddyEngine stallEngine = BuddyEngine(
          store: store,
          providers: providers,
          now: () => clock,
          watcherPollInterval: const Duration(hours: 1),
          postReplyStallTimeout: const Duration(minutes: 5),
          proactiveInactivityTimeout: const Duration(minutes: 10),
          cancelForceDisposeTimeout: const Duration(milliseconds: 50),
          agentSpawner: ({
            required ProviderSpec spec,
            required String cwd,
            required Map<String, String>? environment,
            required String? systemPromptAppend,
            required AgentPermissionHandler requestPermission,
            required AgentQuestionHandler requestQuestions,
            required AcpReadTextFileHandler readTextFile,
            required AcpWriteTextFileHandler writeTextFile,
          }) {
            final _ControllableBuddyAgentClient client =
                _ControllableBuddyAgentClient();
            spawned.add(client);
            return client;
          },
        );
        addTearDown(stallEngine.dispose);

        final Buddy buddy = await stallEngine.createBuddy(
          name: 'CancelTest',
          providerId: 'omp',
          heartbeatMinutes: 0,
        );

        final Completer<void> replyEmitted = Completer<void>();
        await stallEngine.nudge(buddy.id);
        await _waitUntil(() => spawned.isNotEmpty);
        spawned.first.onPrompt = (StreamController<AcpSessionUpdate> stream) {
          stream.add(
            const AcpAgentMessageChunk(
              text: 'Build failed due to expired cert.',
              messageId: 'final-msg',
            ),
          );
          replyEmitted.complete();
          return Completer<PromptResult>().future;
        };
        await replyEmitted.future;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await stallEngine.cancel(buddy.id);

        await _waitUntil(
          () => stallEngine.getBuddy(buddy.id)!.status == BuddyStatus.idle,
        );
        expect(spawned.first.isClosed, isTrue);
        final BuddyHistoryPage visibleAfterReplyCancel = stallEngine.history(
          buddy.id,
        );
        expect(
          visibleAfterReplyCancel.events
              .whereType<AgentMessageChunkEvent>()
              .map((e) => e.text)
              .join(),
          contains('Build failed due to expired cert.'),
        );

        final Completer<void> toolStarted = Completer<void>();
        await stallEngine.nudge(buddy.id);
        await _waitUntil(() => spawned.length == 2);
        spawned[1].onPrompt = (StreamController<AcpSessionUpdate> stream) {
          stream.add(
            const AcpAgentMessageChunk(
              text: 'Hold on, checking logs...',
              messageId: 'narration',
            ),
          );
          stream.add(runningTool('call-2', 'Check logs'));
          toolStarted.complete();
          return Completer<PromptResult>().future;
        };
        await toolStarted.future;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await stallEngine.cancel(buddy.id);

        await _waitUntil(
          () =>
              stallEngine.getBuddy(buddy.id)!.status == BuddyStatus.idle &&
              stallEngine.listTurns(buddy.id).length == 2 &&
              stallEngine.listTurns(buddy.id).first.status == 'cancelled',
        );
        final BuddyHistoryPage visibleAfterToolCancel = stallEngine.history(
          buddy.id,
        );
        expect(
          visibleAfterToolCancel.events
              .whereType<AgentMessageChunkEvent>()
              .map((e) => e.text)
              .join(),
          isNot(contains('Hold on, checking logs...')),
        );
      },
    );

    test(
      'probeModels refreshes Freehand even with a warm idle client and upgrades legacy model ids',
      () async {
        final Directory tmp = Directory.systemTemp.createTempSync(
          'speeddial-buddy-freehand-probe-',
        );
        addTearDown(() => tmp.deleteSync(recursive: true));
        final DaemonStore localStore = DaemonStore('${tmp.path}/speeddial.db');
        final ProviderRegistry localProviders = ProviderRegistry(
          configOverrides: <String, Object?>{
            'providers': <String, Object?>{
              'freehand': <String, Object?>{
                'name': 'Freehand',
                'command': <String>[Platform.resolvedExecutable, 'acp'],
              },
            },
          },
          modelsProbe: (_) async => const <String>[],
          catalogProbe: (_) async => const <String>[],
          freehandCatalogProbe: (_) async => const <String>[],
        );
        int spawnCount = 0;
        final BuddyEngine localEngine = BuddyEngine(
          store: localStore,
          providers: localProviders,
          watcherPollInterval: const Duration(hours: 1),
          agentSpawner: ({
            required ProviderSpec spec,
            required String cwd,
            required Map<String, String>? environment,
            required String? systemPromptAppend,
            required AgentPermissionHandler requestPermission,
            required AgentQuestionHandler requestQuestions,
            required AcpReadTextFileHandler readTextFile,
            required AcpWriteTextFileHandler writeTextFile,
          }) {
            spawnCount += 1;
            final bool first = spawnCount == 1;
            return _ConfigurableBuddyAgentClient(
              initialOptions: <AcpConfigOption>[
                AcpConfigOption(
                  id: 'model',
                  name: 'Model',
                  category: 'model',
                  type: 'select',
                  currentValue: first
                      ? 'xAI/grok-4.7'
                      : 'Google Gemini/models/gemini-4-neon',
                  options: first
                      ? const <AcpConfigOptionValue>[
                          AcpConfigOptionValue(
                            value: 'xAI/grok-4.7',
                            name: 'xAI/grok-4.7',
                          ),
                        ]
                      : const <AcpConfigOptionValue>[
                          AcpConfigOptionValue(
                            value: 'Google Gemini/models/gemini-4-neon',
                            name: 'Google Gemini/models/gemini-4-neon',
                          ),
                          AcpConfigOptionValue(
                            value: 'OpenRouter/openai/gpt-6.3-astra',
                            name: 'OpenRouter/openai/gpt-6.3-astra',
                          ),
                          AcpConfigOptionValue(
                            value: 'xAI/grok-4.7',
                            name: 'xAI/grok-4.7',
                          ),
                        ],
                ),
                const AcpConfigOption(
                  id: 'thought_level',
                  name: 'Reasoning effort',
                  category: 'thought_level',
                  type: 'select',
                  currentValue: 'high',
                  options: <AcpConfigOptionValue>[
                    AcpConfigOptionValue(value: 'low', name: 'low'),
                    AcpConfigOptionValue(value: 'high', name: 'high'),
                  ],
                ),
              ],
            );
          },
        );
        await localEngine.restore();
        addTearDown(() async {
          await localEngine.dispose();
          localStore.dispose();
        });

        final Buddy buddy = await localEngine.createBuddy(
          name: 'Freehand Probe Buddy',
          providerId: 'freehand',
          model: 'openai/gpt-6.3-astra',
        );

        final Buddy firstProbe = await localEngine.probeModels(buddy.id);
        expect(spawnCount, 1);
        expect(firstProbe.models, const <String>['xAI/grok-4.7']);

        // Second probe while the first client is still warm & idle MUST
        // re-probe Freehand and upgrade the legacy unqualified model id.
        final Buddy secondProbe = await localEngine.probeModels(buddy.id);
        expect(spawnCount, 2);
        expect(secondProbe.model, 'OpenRouter/openai/gpt-6.3-astra');
        expect(
          secondProbe.models,
          const <String>[
            'Google Gemini/models/gemini-4-neon',
            'OpenRouter/openai/gpt-6.3-astra',
            'xAI/grok-4.7',
          ],
        );
        expect(secondProbe.thinkingLevels, const <String>['low', 'high']);
      },
    );
  });
}

class _ConfigurableBuddyAgentClient extends _ControllableBuddyAgentClient {
  _ConfigurableBuddyAgentClient({required this.initialOptions});

  final List<AcpConfigOption> initialOptions;

  @override
  Future<({String sessionId, List<AcpConfigOption> configOptions})> newSession({
    required String cwd,
    List<Map<String, Object?>> mcpServers = const <Map<String, Object?>>[],
    String? model,
    String? provider,
    SessionSandboxMode? sandboxMode,
    bool yolo = false,
    bool shortPrompt = false,
  }) async {
    final created = await super.newSession(
      cwd: cwd,
      mcpServers: mcpServers,
      model: model,
      provider: provider,
      sandboxMode: sandboxMode,
      yolo: yolo,
      shortPrompt: shortPrompt,
    );
    return (sessionId: created.sessionId, configOptions: initialOptions);
  }

  @override
  Future<List<AcpConfigOption>> setConfigOption(
    String sessionId,
    String configId,
    String value,
  ) async {
    return <AcpConfigOption>[
      for (final AcpConfigOption opt in initialOptions)
        if (opt.id == configId)
          AcpConfigOption(
            id: opt.id,
            name: opt.name,
            category: opt.category,
            type: opt.type,
            currentValue: opt.options
                    .map((AcpConfigOptionValue v) => v.value)
                    .where((String v) => v == value || v.endsWith('/$value'))
                    .firstOrNull ??
                opt.currentValue,
            options: opt.options,
          )
        else
          opt,
    ];
  }
}

class _ControllableBuddyAgentClient implements AgentClient {
  Future<PromptResult> Function(StreamController<AcpSessionUpdate> stream)?
  onPrompt;

  final Map<String, StreamController<AcpSessionUpdate>> _streams =
      <String, StreamController<AcpSessionUpdate>>{};
  int _sessionCounter = 0;
  int cancelCalls = 0;
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<InitializeResult> get initialized async => const InitializeResult(
    protocolVersion: 1,
    agentCapabilities: <String, Object?>{},
    authMethods: <String>[],
  );

  @override
  Stream<String> get stderrLines => const Stream<String>.empty();

  @override
  Future<void> authenticate(String methodId) async {}

  @override
  Future<({String sessionId, List<AcpConfigOption> configOptions})> newSession({
    required String cwd,
    List<Map<String, Object?>> mcpServers = const <Map<String, Object?>>[],
    String? model,
    String? provider,
    SessionSandboxMode? sandboxMode,
    bool yolo = false,
    bool shortPrompt = false,
  }) async {
    final String sid = 'ctrl-session-${++_sessionCounter}';
    _streams[sid] = StreamController<AcpSessionUpdate>.broadcast();
    return (sessionId: sid, configOptions: const <AcpConfigOption>[]);
  }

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
  Future<List<AcpConfigOption>> setConfigOption(
    String sessionId,
    String configId,
    String value,
  ) async => const <AcpConfigOption>[];

  @override
  Stream<AcpSessionUpdate> sessionUpdates(String sessionId) =>
      _streams[sessionId]!.stream;

  @override
  Future<PromptResult> prompt(
    String sessionId,
    List<Map<String, Object?>> promptBlocks,
  ) async {
    while (onPrompt == null) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return onPrompt!(_streams[sessionId]!);
  }

  @override
  Future<void> cancel(String sessionId) async {
    cancelCalls += 1;
  }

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
  Future<void> dispose() async {
    _closed = true;
    for (final StreamController<AcpSessionUpdate> c in _streams.values) {
      await c.close();
    }
    _streams.clear();
  }
}

class _RecordingMcpBuddyAgentClient extends _FakeBuddyAgentClient {
  _RecordingMcpBuddyAgentClient({
    required super.scriptedTurns,
    required this.capturedMcpConfigs,
  }) : super(recordedPrompts: <String>[]);

  final List<List<Map<String, Object?>>> capturedMcpConfigs;

  @override
  Future<({String sessionId, List<AcpConfigOption> configOptions})> newSession({
    required String cwd,
    List<Map<String, Object?>> mcpServers = const <Map<String, Object?>>[],
    String? model,
    String? provider,
    SessionSandboxMode? sandboxMode,
    bool yolo = false,
    bool shortPrompt = false,
  }) {
    capturedMcpConfigs.add(mcpServers);
    return super.newSession(
      cwd: cwd,
      mcpServers: mcpServers,
      model: model,
      provider: provider,
      sandboxMode: sandboxMode,
      yolo: yolo,
      shortPrompt: shortPrompt,
    );
  }
}
