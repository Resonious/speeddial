@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:speeddial_daemon/src/acp/acp_types.dart';
import 'package:speeddial_daemon/src/agents/agent_client.dart';
import 'package:speeddial_daemon/src/freehand/freehand_client.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

class _FakeAcp implements AgentClient {
  _FakeAcp({
    required this.freehandHome,
    this.initialConfig,
    this.nativeOptions = const <AcpConfigOption>[],
    this.replayUpdates = const <AcpSessionUpdate>[],
  });

  final String freehandHome;
  final Map<String, Object?>? initialConfig;
  final List<AcpConfigOption> nativeOptions;
  final List<AcpSessionUpdate> replayUpdates;

  final Map<String, StreamController<AcpSessionUpdate>> _streams =
      <String, StreamController<AcpSessionUpdate>>{};
  final List<
    ({String sessionId, String cwd, List<Map<String, Object?>> mcpServers})
  >
  loadCalls =
      <
        ({String sessionId, String cwd, List<Map<String, Object?>> mcpServers})
      >[];
  final List<({String sessionId, String configId, String value})>
  nativeSetCalls = <({String sessionId, String configId, String value})>[];

  int _counter = 0;
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<InitializeResult> get initialized async => const InitializeResult(
    protocolVersion: 1,
    agentCapabilities: <String, Object?>{'loadSession': true},
    authMethods: <String>[],
  );

  @override
  Stream<String> get stderrLines => const Stream<String>.empty();

  @override
  bool get supportsSteering => false;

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
    final String sid = '20261208-00000${++_counter}-abc123';
    if (initialConfig != null) {
      final Directory dir = Directory(p.join(freehandHome, 'sessions', sid));
      dir.createSync(recursive: true);
      File(p.join(dir.path, 'config.json')).writeAsStringSync(
        jsonEncode(<String, Object?>{...initialConfig!, 'workdir': cwd}),
      );
    }
    return (sessionId: sid, configOptions: nativeOptions);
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
    loadCalls.add((sessionId: sessionId, cwd: cwd, mcpServers: mcpServers));
    final StreamController<AcpSessionUpdate>? controller = _streams[sessionId];
    if (controller != null && !controller.isClosed) {
      for (final AcpSessionUpdate update in replayUpdates) {
        controller.add(update);
      }
    }
    return nativeOptions;
  }

  @override
  Future<List<AcpConfigOption>> setConfigOption(
    String sessionId,
    String configId,
    String value,
  ) async {
    nativeSetCalls.add((
      sessionId: sessionId,
      configId: configId,
      value: value,
    ));
    return <AcpConfigOption>[
      for (final AcpConfigOption option in nativeOptions)
        if (option.id == configId)
          AcpConfigOption(
            id: option.id,
            name: option.name,
            category: option.category,
            type: option.type,
            currentValue: value,
            options: option.options,
          )
        else
          option,
    ];
  }

  @override
  Stream<AcpSessionUpdate> sessionUpdates(String sessionId) {
    return _streams
        .putIfAbsent(
          sessionId,
          StreamController<AcpSessionUpdate>.broadcast,
        )
        .stream;
  }

  void emitLive(String sessionId, AcpSessionUpdate update) {
    _streams[sessionId]?.add(update);
  }

  @override
  Future<PromptResult> prompt(
    String sessionId,
    List<Map<String, Object?>> promptBlocks,
  ) async => const PromptResult(stopReason: 'end_turn');

  @override
  Future<void> cancel(String sessionId) async {}

  @override
  Future<void> steer(
    String sessionId,
    List<Map<String, Object?>> promptBlocks,
  ) async {
    throw UnsupportedError('no steer');
  }

  @override
  Future<void> dispose() async {
    _closed = true;
    for (final StreamController<AcpSessionUpdate> c in _streams.values) {
      if (!c.isClosed) await c.close();
    }
    _streams.clear();
  }
}

void main() {
  late Directory tempDir;
  late String freehandHome;
  late String metadataPath;

  setUp(() {
    FreehandClient.clearCaches();
    tempDir = Directory.systemTemp.createTempSync('speeddial-freehand-test-');
    freehandHome = p.join(tempDir.path, 'freehand-home');
    Directory(freehandHome).createSync(recursive: true);
    metadataPath = p.join(tempDir.path, 'model-metadata.json');
    File(metadataPath).writeAsStringSync(
      jsonEncode(<String, Object?>{
        'models': <String, Object?>{
          'gemini-4-neon': <String, Object?>{'context_window': 1048576},
          'gemini-4-argon': <String, Object?>{'context_window': 524288},
          'gemini-2.5-flash': <String, Object?>{'context_window': 1048576},
          'deep-research-preview': <String, Object?>{'context_window': 200000},
        },
        'efforts': <String, Object?>{
          'google': <String, Object?>{
            'gemini-4-neon': 'low medium high xhigh',
            'gemini-4-argon': 'low medium',
            'gemini-2.5-flash': 'none high',
            'deep-research-preview': '',
          },
        },
      }),
    );
  });

  tearDown(() {
    FreehandClient.clearCaches();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test(
    'synthesizes model and effort options and applies switches via silent reload',
    () async {
      final _FakeAcp fakeAcp = _FakeAcp(
        freehandHome: freehandHome,
        initialConfig: <String, Object?>{
          'provider': 'openai-chat',
          'api_base': 'https://generativelanguage.googleapis.com/v1beta/openai',
          'api_key_env': 'GEMINI_API_KEY',
          'model': 'gemini-4-neon',
          'reasoning_effort': 'xhigh',
          'context_window': 1048576,
        },
        replayUpdates: const <AcpSessionUpdate>[
          AcpUserMessageChunk(text: 'replayed user message'),
          AcpAgentMessageChunk(text: 'replayed assistant message'),
        ],
      );
      final List<List<String>> probeCommands = <List<String>>[];
      final FreehandClient client = FreehandClient.wrap(
        fakeAcp,
        command: const <String>['freehand', 'acp'],
        environment: <String, String>{'FREEHAND_HOME': freehandHome},
        modelsProbe: (List<String> command, Map<String, String> env) async {
          probeCommands.add(command);
          return const <String>[
            'models/gemini-4-neon',
            'models/gemini-4-argon',
            'models/gemini-2.5-flash',
            'models/deep-research-preview',
          ];
        },
        metadataPathResolver: (_, _) => metadataPath,
      );
      addTearDown(client.dispose);

      final List<Map<String, Object?>> mcp = <Map<String, Object?>>[
        <String, Object?>{
          'name': 'speeddial',
          'command': '/usr/bin/true',
          'args': const <String>[],
          'env': const <Object?>[],
        },
      ];
      final created = await client.newSession(
        cwd: tempDir.path,
        mcpServers: mcp,
      );

      final AcpConfigOption modelOpt = created.configOptions.firstWhere(
        (AcpConfigOption o) => o.category == 'model',
      );
      final AcpConfigOption effortOpt = created.configOptions.firstWhere(
        (AcpConfigOption o) => o.category == 'thought_level',
      );
      expect(modelOpt.currentValue, 'Google Gemini/gemini-4-neon');
      expect(modelOpt.options.map((AcpConfigOptionValue v) => v.value), <String>[
        'Google Gemini/gemini-4-neon',
        'Google Gemini/models/gemini-4-neon',
        'Google Gemini/models/gemini-4-argon',
        'Google Gemini/models/gemini-2.5-flash',
        'Google Gemini/models/deep-research-preview',
      ]);
      expect(effortOpt.currentValue, 'xhigh');
      expect(
        effortOpt.options.map((AcpConfigOptionValue v) => v.value),
        <String>['low', 'medium', 'high', 'xhigh'],
      );
      expect(probeCommands, hasLength(1));

      // Subscribe before switching: replay updates during reload must not leak,
      // while subsequent live updates continue arriving.
      final List<AcpSessionUpdate> received = <AcpSessionUpdate>[];
      final StreamSubscription<AcpSessionUpdate> sub = client
          .sessionUpdates(created.sessionId)
          .listen(received.add);
      addTearDown(sub.cancel);

      // Switch model to gemini-4-argon (supports only low/medium): xhigh fits
      // to medium, context_window updates to 524288, and session reloads with
      // the same MCP servers.
      final List<AcpConfigOption> afterModel = await client.setConfigOption(
        created.sessionId,
        'model',
        'Google Gemini/models/gemini-4-argon',
      );
      expect(fakeAcp.loadCalls, hasLength(1));
      expect(fakeAcp.loadCalls.single.mcpServers, mcp);
      expect(received, isEmpty, reason: 'replay during reload is suppressed');

      final AcpConfigOption updatedModel = afterModel.firstWhere(
        (AcpConfigOption o) => o.category == 'model',
      );
      final AcpConfigOption updatedEffort = afterModel.firstWhere(
        (AcpConfigOption o) => o.category == 'thought_level',
      );
      expect(updatedModel.currentValue, 'Google Gemini/models/gemini-4-argon');
      expect(updatedEffort.currentValue, 'medium');
      expect(
        updatedEffort.options.map((AcpConfigOptionValue v) => v.value),
        <String>['low', 'medium'],
      );

      final Map<String, Object?> persisted = Map<String, Object?>.from(
        jsonDecode(
          File(
            p.join(freehandHome, 'sessions', created.sessionId, 'config.json'),
          ).readAsStringSync(),
        ) as Map,
      );
      expect(persisted['model'], 'models/gemini-4-argon');
      expect(persisted['reasoning_effort'], 'medium');
      expect(persisted['context_window'], 524288);

      // Switch effort to low.
      final List<AcpConfigOption> afterEffort = await client.setConfigOption(
        created.sessionId,
        'thought_level',
        'low',
      );
      expect(
        afterEffort
            .firstWhere((AcpConfigOption o) => o.category == 'thought_level')
            .currentValue,
        'low',
      );
      // Reject unsupported effort for the current model.
      await expectLater(
        client.setConfigOption(created.sessionId, 'thought_level', 'xhigh'),
        throwsArgumentError,
      );

      // Switch to a model whose published efforts are empty: thought_level
      // option disappears cleanly.
      final List<AcpConfigOption> afterNoEffort = await client.setConfigOption(
        created.sessionId,
        'model',
        'models/deep-research-preview',
      );
      expect(
        afterNoEffort.where(
          (AcpConfigOption o) => o.category == 'thought_level',
        ),
        isEmpty,
      );

      // Live updates after reload still flow normally.
      fakeAcp.emitLive(
        created.sessionId,
        const AcpAgentMessageChunk(text: 'live reply'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(received, hasLength(1));
      expect((received.single as AcpAgentMessageChunk).text, 'live reply');
    },
  );

  test(
    'prefers saved connection models and falls back to models.json offline',
    () async {
      File(p.join(freehandHome, 'config.json')).writeAsStringSync(
        jsonEncode(<String, Object?>{
          'connections': <String, Object?>{
            'conn-1': <String, Object?>{
              'name': 'Custom',
              'config': <String, Object?>{
                'provider': 'openai-chat',
                'api_base': 'https://example.invalid/v1',
                'api_key_env': 'CUSTOM_KEY',
                'auth': 'auto',
              },
              'models': <String>['custom-a', 'custom-b'],
            },
          },
        }),
      );
      final _FakeAcp fakeAcp = _FakeAcp(
        freehandHome: freehandHome,
        initialConfig: <String, Object?>{
          'connection_id': 'conn-1',
          'provider': 'openai-chat',
          'api_base': 'https://example.invalid/v1',
          'api_key_env': 'CUSTOM_KEY',
          'auth': 'auto',
          'model': 'custom-a',
          'reasoning_effort': 'high',
        },
      );
      int probes = 0;
      final FreehandClient client = FreehandClient.wrap(
        fakeAcp,
        command: const <String>['freehand', 'acp'],
        environment: <String, String>{'FREEHAND_HOME': freehandHome},
        modelsProbe: (_, _) async {
          probes++;
          return const <String>['should-not-run'];
        },
        metadataPathResolver: (_, _) => null,
      );
      addTearDown(client.dispose);

      final created = await client.newSession(cwd: tempDir.path);
      expect(probes, 0);
      final AcpConfigOption modelOpt = created.configOptions.firstWhere(
        (AcpConfigOption o) => o.category == 'model',
      );
      expect(modelOpt.options.map((AcpConfigOptionValue v) => v.value), <String>[
        'Custom/custom-a',
        'Custom/custom-b',
      ]);
      // Unknown host falls back to Freehand's default 5 effort levels.
      final AcpConfigOption effortOpt = created.configOptions.firstWhere(
        (AcpConfigOption o) => o.category == 'thought_level',
      );
      expect(
        effortOpt.options.map((AcpConfigOptionValue v) => v.value),
        kFreehandDefaultEfforts,
      );
    },
  );

  test(
    'preserves native ACP configOptions and delegates setConfigOption natively',
    () async {
      final List<AcpConfigOption> native = <AcpConfigOption>[
        const AcpConfigOption(
          id: 'model',
          name: 'Model',
          category: 'model',
          type: 'select',
          currentValue: 'native-a',
          options: <AcpConfigOptionValue>[
            AcpConfigOptionValue(value: 'native-a', name: 'native-a'),
            AcpConfigOptionValue(value: 'native-b', name: 'native-b'),
          ],
        ),
        const AcpConfigOption(
          id: 'thought_level',
          name: 'Effort',
          category: 'thought_level',
          type: 'select',
          currentValue: 'high',
          options: <AcpConfigOptionValue>[
            AcpConfigOptionValue(value: 'low', name: 'low'),
            AcpConfigOptionValue(value: 'high', name: 'high'),
          ],
        ),
      ];
      final _FakeAcp fakeAcp = _FakeAcp(
        freehandHome: freehandHome,
        nativeOptions: native,
      );
      final FreehandClient client = FreehandClient.wrap(
        fakeAcp,
        command: const <String>['freehand', 'acp'],
        environment: <String, String>{'FREEHAND_HOME': freehandHome},
        modelsProbe: (_, _) async => const <String>[],
        metadataPathResolver: (_, _) => null,
      );
      addTearDown(client.dispose);

      final created = await client.newSession(cwd: tempDir.path);
      expect(created.configOptions, hasLength(2));

      final List<AcpConfigOption> updated = await client.setConfigOption(
        created.sessionId,
        'model',
        'native-b',
      );
      expect(fakeAcp.nativeSetCalls, hasLength(1));
      expect(fakeAcp.loadCalls, isEmpty);
      expect(updated.first.currentValue, 'native-b');
    },
  );

  test('fitEffort breaks ties higher and avoids none when thinking exists', () {
    expect(
      FreehandClient.fitEffort('medium', const <String>['low', 'high']),
      'high',
    );
    expect(
      FreehandClient.fitEffort('low', const <String>['none', 'high']),
      'high',
    );
    expect(FreehandClient.fitEffort('low', const <String>['none']), 'none');
    expect(
      FreehandClient.fitEffort('high', const <String>['low', 'high']),
      'high',
    );
  });

  test(
    'overlays daemon environment onto Platform.environment for probes and metadata',
    () async {
      final _FakeAcp fakeAcp = _FakeAcp(
        freehandHome: freehandHome,
        initialConfig: <String, Object?>{
          'provider': 'openai-chat',
          'api_base': 'https://openrouter.ai/api/v1',
          'api_key_env': 'OPENROUTER_API_KEY',
          'model': 'openai/gpt-6.3-astra',
          'reasoning_effort': 'high',
        },
      );
      Map<String, String>? probeEnv;
      Map<String, String>? metadataEnv;
      final FreehandClient client = FreehandClient.wrap(
        fakeAcp,
        command: const <String>['freehand', 'acp'],
        environment: <String, String>{
          'FREEHAND_HOME': freehandHome,
          'SPEEDDIAL_TEST_OVERLAY': 'from-daemon',
        },
        modelsProbe: (List<String> command, Map<String, String> env) async {
          probeEnv = env;
          return const <String>['openai/gpt-6.3-astra', 'google/gemini-4-neon'];
        },
        metadataPathResolver: (String executable, Map<String, String> env) {
          metadataEnv = env;
          return metadataPath;
        },
      );
      addTearDown(client.dispose);

      final created = await client.newSession(cwd: tempDir.path);
      final AcpConfigOption modelOpt = created.configOptions.firstWhere(
        (AcpConfigOption o) => o.category == 'model',
      );
      expect(modelOpt.options.map((AcpConfigOptionValue v) => v.value), <String>[
        'OpenRouter/openai/gpt-6.3-astra',
        'OpenRouter/google/gemini-4-neon',
      ]);
      expect(probeEnv, isNotNull);
      expect(metadataEnv, isNotNull);
      expect(probeEnv!['FREEHAND_HOME'], freehandHome);
      expect(probeEnv!['SPEEDDIAL_TEST_OVERLAY'], 'from-daemon');
      if (Platform.environment.containsKey('PATH')) {
        expect(probeEnv!['PATH'], Platform.environment['PATH']);
        expect(metadataEnv!['PATH'], Platform.environment['PATH']);
      }
      if (Platform.environment.containsKey('HOME')) {
        expect(probeEnv!['HOME'], Platform.environment['HOME']);
      }
    },
  );

  test(
    'parseModelsOutput extracts slugs from plain and display-named lines',
    () {
      expect(
        FreehandClient.parseModelsOutput(
          'openai/gpt-6.3-astra\n'
          'claude-sonnet-4-6  (Claude Sonnet 4.6)\r\n'
          '  gpt-5.4  (GPT-5.4 (Preview))  \n'
          '\n'
          'openai/gpt-6.3-astra\n',
        ),
        const <String>[
          'openai/gpt-6.3-astra',
          'claude-sonnet-4-6',
          'gpt-5.4',
        ],
      );
    },
  );

  test(
    'default models probe runs with overlaid environment and parses display names',
    () async {
      final Directory binDir = Directory(p.join(tempDir.path, 'bin'))
        ..createSync();
      final File fakeCli = File(p.join(binDir.path, 'fake-freehand'));
      fakeCli.writeAsStringSync(
        '#!/bin/sh\n'
        'if [ "\$1" = "models" ] && [ "\$SPEEDDIAL_TEST_KEY" = "ok" ]; then\n'
        '  printf "openai/gpt-6.3-astra\\n"\n'
        '  printf "claude-sonnet-4-6  (Claude Sonnet 4.6)\\n"\n'
        '  exit 0\n'
        'fi\n'
        'exit 1\n',
      );
      Process.runSync('chmod', <String>['+x', fakeCli.path]);

      final _FakeAcp fakeAcp = _FakeAcp(
        freehandHome: freehandHome,
        initialConfig: <String, Object?>{
          'provider': 'openai-chat',
          'api_base': 'https://openrouter.ai/api/v1',
          'api_key_env': 'OPENROUTER_API_KEY',
          'model': 'openai/gpt-6.3-astra',
          'reasoning_effort': 'high',
        },
      );
      final String mergedPath =
          '${binDir.path}:${Platform.environment['PATH'] ?? ''}';
      final FreehandClient client = FreehandClient.wrap(
        fakeAcp,
        command: const <String>['fake-freehand', 'acp'],
        environment: <String, String>{
          'FREEHAND_HOME': freehandHome,
          'PATH': mergedPath,
          'SPEEDDIAL_TEST_KEY': 'ok',
        },
        metadataPathResolver: (_, _) => null,
      );
      addTearDown(client.dispose);

      final created = await client.newSession(cwd: tempDir.path);
      final AcpConfigOption modelOpt = created.configOptions.firstWhere(
        (AcpConfigOption o) => o.category == 'model',
      );
      expect(
        modelOpt.options.map((AcpConfigOptionValue v) => v.value),
        const <String>[
          'OpenRouter/openai/gpt-6.3-astra',
          'OpenRouter/claude-sonnet-4-6',
        ],
      );
    },
    testOn: 'posix',
  );

  test(
    'discovers all ready connections, switches connection config, and resolves legacy unqualified models',
    () async {
      File(p.join(freehandHome, 'config.json')).writeAsStringSync(
        jsonEncode(<String, Object?>{
          'active_connection': 'gem',
          'provider': 'openai-chat',
          'model': 'models/gemini-4-neon',
          'api_base': 'https://generativelanguage.googleapis.com/v1beta/openai',
          'api_key_env': 'GEMINI_API_KEY',
          'connections': <String, Object?>{
            'current': <String, Object?>{
              'name': 'OpenAI',
              'config': <String, Object?>{},
            },
            'gem': <String, Object?>{
              'name': 'Google Gemini',
              'config': <String, Object?>{
                'provider': 'openai-chat',
                'model': 'models/gemini-4-neon',
                'api_base':
                    'https://generativelanguage.googleapis.com/v1beta/openai',
                'api_key_env': 'GEMINI_API_KEY',
              },
            },
            'or': <String, Object?>{
              'name': 'OpenRouter',
              'config': <String, Object?>{
                'provider': 'openai-chat',
                'model': 'openai/gpt-6.3-astra',
                'api_base': 'https://openrouter.ai/api/v1',
                'api_key_env': 'OPENROUTER_API_KEY',
              },
            },
            'xai': <String, Object?>{
              'name': 'xAI',
              'config': <String, Object?>{
                'provider': 'openai-chat',
                'model': 'grok-4.7',
                'api_base': 'https://api.x.ai/v1',
                'api_key_env': 'XAI_API_KEY',
              },
            },
          },
        }),
      );
      File(p.join(freehandHome, 'auth.json')).writeAsStringSync(
        jsonEncode(<String, Object?>{
          'active': null,
          'accounts': <String, Object?>{},
          'api_keys': <String, Object?>{
            'OPENROUTER_API_KEY': 'sk-or-test',
            'XAI_API_KEY': 'xai-test',
          },
        }),
      );

      final Map<String, String> env = <String, String>{
        'FREEHAND_HOME': freehandHome,
        'GEMINI_API_KEY': 'gem-test',
      };
      // Zero-network local catalog lists only ready connections, active first.
      expect(
        FreehandClient.localCatalogModels(env),
        const <String>[
          'Google Gemini/models/gemini-4-neon',
          'OpenRouter/openai/gpt-6.3-astra',
          'xAI/grok-4.7',
        ],
      );

      final _FakeAcp fakeAcp = _FakeAcp(
        freehandHome: freehandHome,
        initialConfig: <String, Object?>{
          'connection_id': 'gem',
          'provider': 'openai-chat',
          'api_base': 'https://generativelanguage.googleapis.com/v1beta/openai',
          'api_key_env': 'GEMINI_API_KEY',
          'model': 'models/gemini-4-neon',
          'reasoning_effort': 'high',
        },
      );
      final FreehandClient client = FreehandClient.wrap(
        fakeAcp,
        command: const <String>['freehand', 'acp'],
        environment: env,
        connectionsProbe: (
          String executable,
          Map<String, String> probeEnv, {
          String? includeConnectionId,
        }) async => const <FreehandConnectionCatalog>[
          FreehandConnectionCatalog(
            id: 'gem',
            name: 'Google Gemini',
            defaultModel: 'models/gemini-4-neon',
            models: <String>['models/gemini-4-neon', 'models/gemini-4-argon'],
          ),
          FreehandConnectionCatalog(
            id: 'or',
            name: 'OpenRouter',
            defaultModel: 'openai/gpt-6.3-astra',
            models: <String>[
              'openai/gpt-6.3-astra',
              'anthropic/claude-opus-4-6',
            ],
          ),
          FreehandConnectionCatalog(
            id: 'xai',
            name: 'xAI',
            defaultModel: 'grok-4.7',
            models: <String>['grok-4.7', 'grok-4.6'],
          ),
        ],
        metadataPathResolver: (_, _) => metadataPath,
      );
      addTearDown(client.dispose);

      final created = await client.newSession(cwd: tempDir.path);
      final AcpConfigOption modelOpt = created.configOptions.firstWhere(
        (AcpConfigOption o) => o.category == 'model',
      );
      expect(modelOpt.currentValue, 'Google Gemini/models/gemini-4-neon');
      expect(
        modelOpt.options.map((AcpConfigOptionValue v) => v.value),
        const <String>[
          'Google Gemini/models/gemini-4-neon',
          'Google Gemini/models/gemini-4-argon',
          'OpenRouter/openai/gpt-6.3-astra',
          'OpenRouter/anthropic/claude-opus-4-6',
          'xAI/grok-4.7',
          'xAI/grok-4.6',
        ],
      );

      // Switch to OpenRouter via connection-qualified id.
      final List<AcpConfigOption> afterOr = await client.setConfigOption(
        created.sessionId,
        'model',
        'OpenRouter/anthropic/claude-opus-4-6',
      );
      expect(
        afterOr
            .firstWhere((AcpConfigOption o) => o.category == 'model')
            .currentValue,
        'OpenRouter/anthropic/claude-opus-4-6',
      );
      final Map<String, Object?> orConfig = Map<String, Object?>.from(
        jsonDecode(
          File(
            p.join(freehandHome, 'sessions', created.sessionId, 'config.json'),
          ).readAsStringSync(),
        ) as Map,
      );
      expect(orConfig['connection_id'], 'or');
      expect(orConfig['api_base'], 'https://openrouter.ai/api/v1');
      expect(orConfig['api_key_env'], 'OPENROUTER_API_KEY');
      expect(orConfig['model'], 'anthropic/claude-opus-4-6');

      // Legacy unqualified model (`grok-4.7`) resolves to xAI instead of
      // sending `grok-4.7` to OpenRouter.
      final List<AcpConfigOption> afterLegacy = await client.setConfigOption(
        created.sessionId,
        'model',
        'grok-4.7',
      );
      expect(
        afterLegacy
            .firstWhere((AcpConfigOption o) => o.category == 'model')
            .currentValue,
        'xAI/grok-4.7',
      );
      final Map<String, Object?> xaiConfig = Map<String, Object?>.from(
        jsonDecode(
          File(
            p.join(freehandHome, 'sessions', created.sessionId, 'config.json'),
          ).readAsStringSync(),
        ) as Map,
      );
      expect(xaiConfig['connection_id'], 'xai');
      expect(xaiConfig['api_base'], 'https://api.x.ai/v1');
      expect(xaiConfig['api_key_env'], 'XAI_API_KEY');
      expect(xaiConfig['model'], 'grok-4.7');
    },
  );

  test(
    'delegates cross-API connection switches with a non-empty transcript to sessionMover',
    () async {
      File(p.join(freehandHome, 'config.json')).writeAsStringSync(
        jsonEncode(<String, Object?>{
          'active_connection': 'xai',
          'connections': <String, Object?>{
            'xai': <String, Object?>{
              'name': 'xAI',
              'config': <String, Object?>{
                'provider': 'openai-chat',
                'model': 'grok-4.7',
                'api_base': 'https://api.x.ai/v1',
                'api_key_env': 'XAI_API_KEY',
              },
              'models': <String>['grok-4.7'],
            },
            'anth': <String, Object?>{
              'name': 'Anthropic',
              'config': <String, Object?>{
                'provider': 'anthropic',
                'model': 'claude-opus-5-5',
                'api_key_env': 'ANTHROPIC_API_KEY',
              },
              'models': <String>['claude-opus-5-5'],
            },
          },
        }),
      );
      final _FakeAcp fakeAcp = _FakeAcp(
        freehandHome: freehandHome,
        initialConfig: <String, Object?>{
          'connection_id': 'xai',
          'provider': 'openai-chat',
          'api_base': 'https://api.x.ai/v1',
          'api_key_env': 'XAI_API_KEY',
          'model': 'grok-4.7',
          'reasoning_effort': 'high',
        },
      );
      String? movedToConn;
      String? movedToModel;
      final FreehandClient client = FreehandClient.wrap(
        fakeAcp,
        command: const <String>['freehand', 'acp'],
        environment: <String, String>{
          'FREEHAND_HOME': freehandHome,
          'XAI_API_KEY': 'x',
          'ANTHROPIC_API_KEY': 'a',
        },
        modelsProbe: (_, _) async => const <String>[],
        sessionMover: ({
          required String executable,
          required Map<String, String> environment,
          required String sessionDir,
          required String cwd,
          required String connectionId,
          required String model,
          String? reasoningEffort,
        }) async {
          movedToConn = connectionId;
          movedToModel = model;
          File(p.join(sessionDir, 'config.json')).writeAsStringSync(
            jsonEncode(<String, Object?>{
              'connection_id': connectionId,
              'provider': 'anthropic',
              'api_base': 'https://api.anthropic.com',
              'api_key_env': 'ANTHROPIC_API_KEY',
              'model': model,
              'reasoning_effort': reasoningEffort ?? 'high',
              'workdir': cwd,
            }),
          );
          return true;
        },
        metadataPathResolver: (_, _) => null,
      );
      addTearDown(client.dispose);

      final created = await client.newSession(cwd: tempDir.path);
      // Simulate a session that already has a transcript in openai-chat format.
      File(
        p.join(freehandHome, 'sessions', created.sessionId, 'transcript.json'),
      ).writeAsStringSync(
        jsonEncode(<String, Object?>{
          'items': <Object?>[
            <String, Object?>{'role': 'user', 'content': 'hello'},
          ],
        }),
      );

      final List<AcpConfigOption> updated = await client.setConfigOption(
        created.sessionId,
        'model',
        'Anthropic/claude-opus-5-5',
      );
      expect(movedToConn, 'anth');
      expect(movedToModel, 'claude-opus-5-5');
      expect(
        updated
            .firstWhere((AcpConfigOption o) => o.category == 'model')
            .currentValue,
        'Anthropic/claude-opus-5-5',
      );
    },
  );
}
