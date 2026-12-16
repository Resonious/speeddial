import 'dart:async';
import 'dart:io';

import 'package:speeddial_daemon/src/acp/acp_client.dart';
import 'package:speeddial_daemon/src/acp/acp_types.dart';
import 'package:speeddial_daemon/src/agents/agent_client.dart';
import 'package:speeddial_daemon/src/buddy/buddy_engine.dart';
import 'package:speeddial_daemon/src/buddy/buddy_prompt.dart';
import 'package:speeddial_daemon/src/buddy/buddy_reflection.dart';
import 'package:speeddial_daemon/src/buddy/buddy_store.dart';
import 'package:speeddial_daemon/src/providers/provider_registry.dart';
import 'package:speeddial_daemon/src/store/daemon_store.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

class _ScriptedCall {
  _ScriptedCall({
    required this.reply,
    this.toolCommands = const <String>[],
  });

  final String reply;
  final List<String> toolCommands;
}

class _FakeAgentClient implements AgentClient {
  _FakeAgentClient({
    required this.scripted,
    required this.sessionIdPrefix,
    required this.promptsBySession,
  });

  final List<_ScriptedCall> scripted;
  final String sessionIdPrefix;
  final List<({String sessionId, String prompt})> promptsBySession;

  final Map<String, StreamController<AcpSessionUpdate>> _streams =
      <String, StreamController<AcpSessionUpdate>>{};
  int _sessionCounter = 0;
  int _toolCounter = 0;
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
    final String sid = '$sessionIdPrefix-${++_sessionCounter}';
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
  }) async {
    _streams.putIfAbsent(
      sessionId,
      () => StreamController<AcpSessionUpdate>.broadcast(),
    );
    return const <AcpConfigOption>[];
  }

  @override
  Future<List<AcpConfigOption>> setConfigOption(
    String sessionId,
    String configId,
    String value,
  ) async => const <AcpConfigOption>[];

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
  Stream<AcpSessionUpdate> sessionUpdates(String sessionId) =>
      _streams.putIfAbsent(
        sessionId,
        () => StreamController<AcpSessionUpdate>.broadcast(),
      ).stream;

  @override
  Future<PromptResult> prompt(
    String sessionId,
    List<Map<String, Object?>> blocks,
  ) async {
    final String text = blocks
        .where((Map<String, Object?> b) => b['type'] == 'text')
        .map((Map<String, Object?> b) => b['text'] as String? ?? '')
        .join('\n');
    promptsBySession.add((sessionId: sessionId, prompt: text));
    final _ScriptedCall next = scripted.isNotEmpty
        ? scripted.removeAt(0)
        : _ScriptedCall(reply: kBuddyNoReplySentinel);
    final StreamController<AcpSessionUpdate> controller = _streams[sessionId]!;
    for (final String cmd in next.toolCommands) {
      final String id = 'tc-${++_toolCounter}';
      controller.add(
        AcpToolCall(
          toolCall: AcpToolCallData(
            id: id,
            title: cmd,
            kind: 'execute',
            status: 'completed',
            content: const <AcpToolCallContent>[],
            locations: const <AcpToolCallLocation>[],
            rawInput: <String, Object?>{'command': cmd},
            rawOutput: const <String, Object?>{},
          ),
        ),
      );
    }
    if (next.reply.isNotEmpty) {
      controller.add(AcpAgentMessageChunk(text: next.reply));
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
    return const PromptResult(stopReason: 'end_turn');
  }

  @override
  Future<void> cancel(String sessionId) async {}

  @override
  Future<void> dispose() async {
    _closed = true;
    for (final StreamController<AcpSessionUpdate> c in _streams.values) {
      await c.close();
    }
  }
}

ProviderRegistry _testRegistry() => ProviderRegistry(
  modelsProbe: (_) async => const <String>[],
  catalogProbe: (_) async => const <String>[],
);

void main() {
  group('analyzeBuddyRedundancy', () {
    RecordedBuddyToolCall shellCall({
      required String session,
      required String turn,
      required String id,
      required String command,
      BuddyTurnSource source = BuddyTurnSource.heartbeat,
    }) => RecordedBuddyToolCall(
      providerSessionId: session,
      turnId: turn,
      source: source,
      toolCallId: id,
      title: command,
      kind: 'execute',
      rawInput: <String, Object?>{'command': command},
    );

    test('triggers on cross-session doc URL fetch repeat', () {
      final List<RecordedBuddyToolCall> calls = <RecordedBuddyToolCall>[
        shellCall(
          session: 'sess-1',
          turn: 't1',
          id: 'c1',
          command:
              'curl -fsSL https://developers.cloudflare.com/d1/wrangler-commands/ | head -80',
        ),
        shellCall(
          session: 'sess-2',
          turn: 't2',
          id: 'c2',
          command:
              'curl -fsSL --max-time 8 https://developers.cloudflare.com/d1/wrangler-commands/?foo=1',
        ),
      ];

      final BuddyRedundancyReport? report = analyzeBuddyRedundancy(
        recentToolCalls: calls,
        currentSessionId: 'sess-2',
        currentTurnId: 't2',
        triggerSource: BuddyTurnSource.heartbeat,
      );

      expect(report, isNotNull);
      expect(report!.isHeavyProactiveTurn, isFalse);
      expect(report.repeatedPatterns, hasLength(1));
      expect(report.repeatedPatterns.single.isDiscovery, isTrue);
      expect(report.repeatedPatterns.single.sessionCount, equals(2));
      expect(
        report.repeatedPatterns.single.key,
        equals('fetch:https://developers.cloudflare.com/d1/wrangler-commands/'),
      );
    });

    test('triggers on cross-session MCP schema and doc file reads', () {
      final List<RecordedBuddyToolCall> calls = <RecordedBuddyToolCall>[
        shellCall(
          session: 'sess-1',
          turn: 't1',
          id: 'c1',
          command:
              'freehand mcp tools speeddial Fastmail__search_email; cat ~/p/accounter/AGENTS.md | head -40',
        ),
        shellCall(
          session: 'sess-2',
          turn: 't2',
          id: 'c2',
          command:
              'freehand mcp tools speeddial Fastmail__search_email | head -c 2300',
        ),
        shellCall(
          session: 'sess-2',
          turn: 't2',
          id: 'c3',
          command: 'cd ~/p/accounter && cat AGENTS.md',
        ),
      ];

      final BuddyRedundancyReport? report = analyzeBuddyRedundancy(
        recentToolCalls: calls,
        currentSessionId: 'sess-2',
        currentTurnId: 't2',
        triggerSource: BuddyTurnSource.user,
      );

      expect(report, isNotNull);
      expect(
        report!.repeatedPatterns.map((RepeatedToolPattern p) => p.key),
        containsAll(<String>[
          'mcp_tools:speeddial:Fastmail__search_email',
          'doc_read:AGENTS.md',
        ]),
      );
    });

    test('ignores own buddy.db sqlite3 lookups, date, workspace scripts, and memoized assets', () {
      final DateTime now = DateTime.utc(2026, 12, 16, 2, 0);
      final List<BuddyMemo> memos = <BuddyMemo>[
        BuddyMemo(
          id: 1,
          key: 'heartbeat_slack_requests',
          content:
              'EVERY heartbeat: run `python3 slack_requests.py scan` and follow slack_requests.md',
          createdAt: now,
          updatedAt: now,
        ),
      ];
      final List<RecordedBuddyToolCall> calls = <RecordedBuddyToolCall>[
        for (int s = 1; s <= 3; s++) ...<RecordedBuddyToolCall>[
          shellCall(
            session: 'sess-$s',
            turn: 't$s',
            id: 'c$s-db',
            command:
                'sqlite3 -cmd ".timeout 5000" buddy.db "SELECT id FROM messages LIMIT $s"',
          ),
          shellCall(
            session: 'sess-$s',
            turn: 't$s',
            id: 'c$s-date',
            command: 'date -u +%s',
          ),
          shellCall(
            session: 'sess-$s',
            turn: 't$s',
            id: 'c$s-script',
            command:
                'cat slack_requests.md && python3 slack_requests.py scan && ./helper.sh',
          ),
          shellCall(
            session: 'sess-$s',
            turn: 't$s',
            id: 'c$s-finish',
            command: 'python3 slack_requests.py finish 179735752$s',
          ),
        ],
      ];

      final BuddyRedundancyReport? report = analyzeBuddyRedundancy(
        recentToolCalls: calls,
        currentSessionId: 'sess-3',
        currentTurnId: 't3',
        triggerSource: BuddyTurnSource.heartbeat,
        activeMemos: memos,
      );
      expect(report, isNull);

      // Genuine MCP schema discovery still triggers at 2 sessions even when
      // the tool name appears in active memos.
      final List<RecordedBuddyToolCall> discoveryCalls = <RecordedBuddyToolCall>[
        shellCall(
          session: 'sess-1',
          turn: 't1',
          id: 'd1',
          command: 'freehand mcp tools speeddial Fastmail__search_email',
        ),
        shellCall(
          session: 'sess-2',
          turn: 't2',
          id: 'd2',
          command: 'freehand mcp tools speeddial Fastmail__search_email',
        ),
      ];
      final BuddyRedundancyReport? discoveryReport = analyzeBuddyRedundancy(
        recentToolCalls: discoveryCalls,
        currentSessionId: 'sess-2',
        currentTurnId: 't2',
        triggerSource: BuddyTurnSource.heartbeat,
        activeMemos: <BuddyMemo>[
          BuddyMemo(
            id: 2,
            key: 'sources',
            content: 'Use Fastmail__search_email via speeddial MCP.',
            createdAt: now,
            updatedAt: now,
          ),
        ],
      );
      expect(discoveryReport, isNotNull);
      expect(
        discoveryReport!.repeatedPatterns.single.key,
        equals('mcp_tools:speeddial:Fastmail__search_email'),
      );
    });

    test('requires >= 2 non-discovery repeated commands across >= 3 sessions to trigger', () {
      final List<RecordedBuddyToolCall> twoSessions = <RecordedBuddyToolCall>[
        for (int s = 1; s <= 2; s++) ...<RecordedBuddyToolCall>[
          shellCall(
            session: 'sess-$s',
            turn: 't$s',
            id: 'c$s-a',
            command:
                'node_modules/.bin/wrangler d1 execute accounter --remote --json --command "SELECT $s"',
          ),
          shellCall(
            session: 'sess-$s',
            turn: 't$s',
            id: 'c$s-b',
            command:
                'freehand mcp call speeddial Fastmail__search_email \'{"query":"q$s"}\'',
          ),
        ],
      ];
      // Only 2 sessions of generic non-discovery commands should not trigger.
      expect(
        analyzeBuddyRedundancy(
          recentToolCalls: twoSessions,
          currentSessionId: 'sess-2',
          currentTurnId: 't2',
          triggerSource: BuddyTurnSource.heartbeat,
        ),
        isNull,
      );

      // Adding a 3rd session of only 1 command still does not trigger.
      final List<RecordedBuddyToolCall> oneRepeat3Sessions =
          <RecordedBuddyToolCall>[
            ...twoSessions,
            shellCall(
              session: 'sess-3',
              turn: 't3',
              id: 'c3-a',
              command:
                  'node_modules/.bin/wrangler d1 execute accounter --remote --json --command "SELECT 3"',
            ),
          ];
      expect(
        analyzeBuddyRedundancy(
          recentToolCalls: oneRepeat3Sessions,
          currentSessionId: 'sess-3',
          currentTurnId: 't3',
          triggerSource: BuddyTurnSource.heartbeat,
        ),
        isNull,
      );

      // 2 distinct generic commands across 3 sessions triggers reflection.
      final List<RecordedBuddyToolCall> twoRepeats3Sessions =
          <RecordedBuddyToolCall>[
            ...oneRepeat3Sessions,
            shellCall(
              session: 'sess-3',
              turn: 't3',
              id: 'c3-b',
              command:
                  'freehand mcp call speeddial Fastmail__search_email \'{"query":"q3"}\'',
            ),
          ];
      final BuddyRedundancyReport? report = analyzeBuddyRedundancy(
        recentToolCalls: twoRepeats3Sessions,
        currentSessionId: 'sess-3',
        currentTurnId: 't3',
        triggerSource: BuddyTurnSource.heartbeat,
      );
      expect(report, isNotNull);
      expect(report!.repeatedPatterns, hasLength(2));
    });

    test('triggers on heavy proactive turn but not heavy user turn', () {
      final List<RecordedBuddyToolCall> eightCalls = <RecordedBuddyToolCall>[
        for (int i = 0; i < 8; i++)
          shellCall(
            session: 'sess-1',
            turn: 't1',
            id: 'c$i',
            command: 'gh pr view $i --json statusCheckRollup',
          ),
      ];

      final BuddyRedundancyReport? hbReport = analyzeBuddyRedundancy(
        recentToolCalls: eightCalls,
        currentSessionId: 'sess-1',
        currentTurnId: 't1',
        triggerSource: BuddyTurnSource.heartbeat,
      );
      expect(hbReport, isNotNull);
      expect(hbReport!.isHeavyProactiveTurn, isTrue);
      expect(hbReport.turnToolCallCount, equals(8));

      final BuddyRedundancyReport? userReport = analyzeBuddyRedundancy(
        recentToolCalls: eightCalls,
        currentSessionId: 'sess-1',
        currentTurnId: 't1',
        triggerSource: BuddyTurnSource.user,
      );
      expect(userReport, isNull);
    });

    test('buildReflectionPrompt includes evidence and SQL hint', () {
      const BuddyRedundancyReport report = BuddyRedundancyReport(
        triggerSource: BuddyTurnSource.heartbeat,
        turnToolCallCount: 10,
        isHeavyProactiveTurn: true,
        repeatedPatterns: <RepeatedToolPattern>[
          RepeatedToolPattern(
            key: 'fetch:https://developers.cloudflare.com/d1/wrangler-commands/',
            sample:
                'curl https://developers.cloudflare.com/d1/wrangler-commands/',
            sessionCount: 2,
            totalCount: 2,
            isDiscovery: true,
          ),
        ],
      );
      final String prompt = buildReflectionPrompt(
        report: report,
        dbPath: '/tmp/buddy.db',
        now: DateTime.utc(2026, 12, 14, 9, 0),
      );
      expect(prompt, contains('[Efficiency Reflection'));
      expect(prompt, contains('ran 10 tool calls'));
      expect(prompt, contains('(2 sessions, 2x)'));
      expect(prompt, contains('/tmp/buddy.db'));
      expect(
        prompt,
        contains('memos(id, key, content, expires_at, created_at, updated_at)'),
      );
      expect(prompt, contains(kBuddyNoReplySentinel));
    });

    test(
      'buildBuddySystemPrompt omits memos schema and quota; renders active notes under Pinned',
      () {
        final DateTime now = DateTime.utc(2026, 12, 16, 7, 30);
        final Buddy buddy = Buddy(
          id: 'b1',
          name: 'Helper',
          providerId: 'claude',
          dbPath: '/tmp/buddy.db',
          createdAt: now,
          updatedAt: now,
        );

        final String emptyPrompt = buildBuddySystemPrompt(
          buddy: buddy,
          memos: const <BuddyMemo>[],
          now: now,
        );
        expect(emptyPrompt, isNot(contains('memos(')));
        expect(emptyPrompt, isNot(contains('Memos (')));
        expect(emptyPrompt, isNot(contains('Pinned:')));

        final String pinnedPrompt = buildBuddySystemPrompt(
          buddy: buddy,
          memos: <BuddyMemo>[
            BuddyMemo(
              id: 7,
              key: 'tz',
              content: 'User is in JST',
              createdAt: now,
              updatedAt: now,
            ),
            BuddyMemo(
              id: 8,
              content: 'Always use --remote with wrangler d1',
              createdAt: now,
              updatedAt: now,
            ),
          ],
          now: now,
        );
        expect(pinnedPrompt, isNot(contains('memos(')));
        expect(pinnedPrompt, isNot(contains('Memos (')));
        expect(pinnedPrompt, isNot(contains('#7')));
        expect(pinnedPrompt, isNot(contains('updated ')));
        expect(pinnedPrompt, contains('Pinned:\n'));
        expect(pinnedPrompt, contains('- [tz] User is in JST'));
        expect(
          pinnedPrompt,
          contains('- Always use --remote with wrangler d1'),
        );

        final String heartbeat = buildHeartbeatPrompt(now: now);
        expect(heartbeat, isNot(contains('memos')));
      },
    );
  });

  group('BuddyEngine warm-cache reflection', () {
    late Directory tempDir;
    late DaemonStore store;
    late DateTime clock;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('speeddial_reflect_');
      store = DaemonStore('${tempDir.path}/speeddial.db');
      clock = DateTime.utc(2026, 12, 14, 10, 0);
    });

    tearDown(() {
      store.dispose();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test(
      'runs silent warm-cache reflection on repeated cross-session lookup and enforces cooldown',
      () async {
        final List<({String sessionId, String prompt})> prompts =
            <({String sessionId, String prompt})>[];
        final List<_ScriptedCall> scripted = <_ScriptedCall>[
          // Session 1 heartbeat: looks up Cloudflare docs
          _ScriptedCall(
            reply: 'Found invoice mismatch.',
            toolCommands: const <String>[
              'curl -fsSL https://developers.cloudflare.com/d1/wrangler-commands/',
            ],
          ),
          // Session 2 heartbeat (after idle rotation): looks up same docs again
          _ScriptedCall(
            reply: 'Found missing payment.',
            toolCommands: const <String>[
              'curl -fsSL --max-time 8 https://developers.cloudflare.com/d1/wrangler-commands/',
            ],
          ),
          // Warm-cache reflection turn on Session 2 (even if model forgets
          // NO_REPLY, reflection must stay completely silent!)
          _ScriptedCall(reply: 'Saved wrangler flags to memos.'),
          // Session 3 heartbeat (within 24h cooldown): repeats docs again,
          // should NOT trigger a second reflection.
          _ScriptedCall(
            reply: 'Checked again.',
            toolCommands: const <String>[
              'curl -fsSL https://developers.cloudflare.com/d1/wrangler-commands/',
            ],
          ),
        ];
        int spawnCount = 0;
        final List<String> proactiveNotifications = <String>[];

        final BuddyEngine engine = BuddyEngine(
          store: store,
          providers: _testRegistry(),
          now: () => clock,
          reflectionCooldown: const Duration(hours: 24),
          agentSpawner: ({
            required ProviderSpec spec,
            required String cwd,
            required Map<String, String>? environment,
            required String? systemPromptAppend,
            required AgentPermissionHandler requestPermission,
            required AgentQuestionHandler requestQuestions,
            required AcpReadTextFileHandler readTextFile,
            required AcpWriteTextFileHandler writeTextFile,
          }) => _FakeAgentClient(
            scripted: scripted,
            sessionIdPrefix: 'spawn-${++spawnCount}',
            promptsBySession: prompts,
          ),
          onProactiveReply: (Buddy _, String text) =>
              proactiveNotifications.add(text),
        );
        addTearDown(engine.dispose);

        final Buddy created = await engine.createBuddy(
          name: 'Accountant',
          providerId: 'omp',
        );
        // Default heartbeat period is 12 hours (720 minutes).
        expect(created.heartbeatMinutes, equals(720));

        // 1. First heartbeat (fresh session spawn-1-1).
        await engine.nudge(created.id);
        await _waitForIdle(engine);
        expect(prompts, hasLength(1));

        // 2. Advance 45m (> 30m idle rotation) -> second heartbeat (spawn-2-1).
        clock = clock.add(const Duration(minutes: 45));
        await engine.nudge(created.id);
        await _waitForIdle(engine);

        // Prompt #2 is heartbeat on spawn-2-1; prompt #3 is reflection on the
        // EXACT SAME warm session spawn-2-1!
        expect(prompts, hasLength(3));
        expect(prompts[1].sessionId, equals('spawn-2-1'));
        expect(prompts[2].sessionId, equals('spawn-2-1'));
        expect(prompts[2].prompt, contains('[Efficiency Reflection'));
        expect(
          prompts[2].prompt,
          contains('https://developers.cloudflare.com/d1/wrangler-commands/'),
        );

        // Reflection is recorded in turns as source=reflection, spoke=false,
        // and never pushed or surfaced in visible history.
        final List<BuddyTurn> turns = engine.listTurns(created.id);
        final BuddyTurn reflectionTurn = turns.first;
        expect(reflectionTurn.source, equals(BuddyTurnSource.reflection));
        expect(reflectionTurn.spoke, isFalse);
        expect(proactiveNotifications, hasLength(2));
        expect(
          proactiveNotifications,
          isNot(contains('Saved wrangler flags to memos.')),
        );
        final BuddyHistoryPage visible = engine.history(
          created.id,
          includeSilent: false,
        );
        final String visibleText = visible.events
            .whereType<AgentMessageChunkEvent>()
            .map((AgentMessageChunkEvent e) => e.text)
            .join();
        expect(visibleText, isNot(contains('Saved wrangler flags to memos.')));

        // 3. Advance 1h (inside 4h no-op reflection cooldown) -> heartbeat on
        // spawn-3-1 repeats the same curl, must NOT trigger another reflection.
        clock = clock.add(const Duration(hours: 1));
        await engine.nudge(created.id);
        await _waitForIdle(engine);
        expect(prompts, hasLength(4));
        expect(
          engine
              .listTurns(created.id)
              .where((BuddyTurn t) => t.source == BuddyTurnSource.reflection),
          hasLength(1),
        );

        // 4. Advance another 3.5h (4.5h total > 4h no-op cooldown) -> previous
        // reflection ran 0 tools, so a new redundant turn CAN trigger reflection
        // again. Script this second reflection to run a tool (acted).
        scripted.addAll(<_ScriptedCall>[
          _ScriptedCall(
            reply: 'Checked a fourth time.',
            toolCommands: const <String>[
              'curl -fsSL https://developers.cloudflare.com/d1/wrangler-commands/',
            ],
          ),
          _ScriptedCall(
            reply: kBuddyNoReplySentinel,
            toolCommands: const <String>[
              'sqlite3 buddy.db "INSERT INTO memos(key,content) VALUES (\'wrangler\',\'flags\')"',
            ],
          ),
          _ScriptedCall(
            reply: 'Checked a fifth time.',
            toolCommands: const <String>[
              'curl -fsSL https://developers.cloudflare.com/d1/wrangler-commands/',
            ],
          ),
        ]);
        clock = clock.add(const Duration(hours: 3, minutes: 30));
        await engine.nudge(created.id);
        await _waitForIdle(engine);
        expect(
          engine
              .listTurns(created.id)
              .where((BuddyTurn t) => t.source == BuddyTurnSource.reflection),
          hasLength(2),
        );

        // 5. Advance 5h (> 4h no-op cooldown, < 24h acted cooldown) -> because
        // reflection #2 ran a tool call, the full 24h cooldown applies and
        // reflection must NOT fire yet.
        clock = clock.add(const Duration(hours: 5));
        await engine.nudge(created.id);
        await _waitForIdle(engine);
        expect(
          engine
              .listTurns(created.id)
              .where((BuddyTurn t) => t.source == BuddyTurnSource.reflection),
          hasLength(2),
        );
      },
    );

    test(
      'skips reflection rather than spawning a cold session when maxSessionTurns is reached',
      () async {
        final List<({String sessionId, String prompt})> prompts =
            <({String sessionId, String prompt})>[];
        final List<_ScriptedCall> scripted = <_ScriptedCall>[
          _ScriptedCall(
            reply: 'Done heavy check.',
            toolCommands: <String>[
              for (int i = 0; i < 4; i++) 'gh pr view $i --json state',
            ],
          ),
        ];
        int spawnCount = 0;

        final BuddyEngine engine = BuddyEngine(
          store: store,
          providers: _testRegistry(),
          now: () => clock,
          reflectionHeavyToolThreshold: 3,
          agentSpawner: ({
            required ProviderSpec spec,
            required String cwd,
            required Map<String, String>? environment,
            required String? systemPromptAppend,
            required AgentPermissionHandler requestPermission,
            required AgentQuestionHandler requestQuestions,
            required AcpReadTextFileHandler readTextFile,
            required AcpWriteTextFileHandler writeTextFile,
          }) => _FakeAgentClient(
            scripted: scripted,
            sessionIdPrefix: 'spawn-${++spawnCount}',
            promptsBySession: prompts,
          ),
        );
        addTearDown(engine.dispose);

        final Buddy created = await engine.createBuddy(
          name: 'Capped',
          providerId: 'omp',
          maxSessionTurns: 1,
        );
        await engine.nudge(created.id);
        await _waitForIdle(engine);

        // Only the 1 heartbeat ran; reflection was skipped because the session
        // hit maxSessionTurns = 1 and would have needed a cold rotation.
        expect(prompts, hasLength(1));
        expect(spawnCount, equals(1));
      },
    );

    test('migrates pre-reflection buddy.db source CHECK constraints', () {
      final String workspace = '${tempDir.path}/legacy_buddy';
      Directory(workspace).createSync(recursive: true);
      final String dbPath = '$workspace/buddy.db';
      final Database legacy = sqlite3.open(dbPath);
      legacy.execute('''
        CREATE TABLE messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          role TEXT NOT NULL CHECK (role IN ('user', 'buddy')),
          content TEXT NOT NULL,
          source TEXT NOT NULL DEFAULT 'buddy'
            CHECK (source IN ('user', 'heartbeat', 'watcher', 'sub_session', 'buddy')),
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
          source TEXT NOT NULL
            CHECK (source IN ('user', 'heartbeat', 'watcher', 'sub_session')),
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
      legacy.close();

      final BuddyStore migrated = BuddyStore(dbPath);
      addTearDown(migrated.dispose);
      migrated.insertTurn(
        BuddyTurn(
          id: 'reflect-1',
          providerSessionId: 'sess-1',
          providerId: 'fake',
          source: BuddyTurnSource.reflection,
          spoke: false,
          status: 'completed',
          startedAt: DateTime.utc(2026, 12, 14, 10, 0),
        ),
      );
      expect(
        migrated.listTurns().single.source,
        equals(BuddyTurnSource.reflection),
      );
    });
  });
}

Future<void> _waitForIdle(BuddyEngine engine) async {
  for (int i = 0; i < 200; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    if (!engine.isBusy) {
      // Allow any chained _drainQueue microtask (e.g., queued reflection) to
      // start before declaring idle.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (!engine.isBusy) return;
    }
  }
  fail('BuddyEngine did not become idle in time');
}
