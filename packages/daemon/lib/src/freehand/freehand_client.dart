/// Freehand ACP transport wrapper that adds live multi-connection model and
/// reasoning-effort selection on top of `freehand acp`.
///
/// Freehand's ACP server currently omits `configOptions` and
/// `session/set_config_option`, while persisting each session's connection,
/// model, and reasoning effort in `$FREEHAND_HOME/sessions/<sessionId>/config.json`
/// and reloading that configuration on `session/load`. This client synthesizes
/// standard ACP `model` (connection-qualified as `<Connection>/<model>`) and
/// `thought_level` config options across all ready Freehand connections, and
/// applies switches by updating `config.json` (converting `transcript.json` via
/// Freehand when moving an active transcript across incompatible wire APIs) and
/// silently reloading the session in place (suppressing `session/load` history
/// replay).
///
/// If a future version of `freehand acp` advertises native `model` or
/// `thought_level` config options, those native options and RPCs take
/// precedence automatically.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../acp/acp_client.dart';
import '../acp/acp_types.dart';
import '../agents/agent_client.dart';
import '../paths.dart';

/// Ordered Freehand reasoning effort levels (`none` disables thinking where
/// supported by the model).
const List<String> kFreehandEffortLevels = <String>[
  'none',
  'low',
  'medium',
  'high',
  'xhigh',
  'max',
];

/// Fallback reasoning effort levels when a model has no published table entry,
/// matching `freehand/modelmetadata.py`'s `DEFAULT_EFFORTS`.
const List<String> kFreehandDefaultEfforts = <String>[
  'low',
  'medium',
  'high',
  'xhigh',
  'max',
];

const String _kDefaultReasoningEffort = 'high';

const Map<String, String> _kProviderDefaultModels = <String, String>{
  'openai-responses': 'gpt-6.1-sol',
  'anthropic': 'claude-opus-5-5',
  'copilot': 'auto',
};

const Map<String, String> _kProviderDefaultApiBases = <String, String>{
  'openai-responses': 'https://api.openai.com/v1',
  'anthropic': 'https://api.anthropic.com',
  'copilot': 'https://api.githubcopilot.com',
};

const Map<String, String> _kProviderDefaultKeyEnvs = <String, String>{
  'openai-responses': 'OPENAI_API_KEY',
  'anthropic': 'ANTHROPIC_API_KEY',
};

const List<String> _kProviderSettingsKeys = <String>[
  'model',
  'api_base',
  'auth',
  'api_key_env',
  'request_extra',
  'context_window',
  'max_output_tokens',
  'image_max_bytes',
  'model_options',
  'service_tier',
];

const List<String> _kConnectionSettingsKeys = <String>[
  'provider',
  'gateway',
  'reasoning_effort',
  ..._kProviderSettingsKeys,
];

const List<String> _kSessionRouteKeys = <String>[
  ..._kConnectionSettingsKeys,
  'accounts',
  'model_defaults',
  'connection_id',
];

/// Host-suffix to catalog-service mapping from `freehand/modelmetadata.py`.
const List<(String, String)> _kHostProviders = <(String, String)>[
  ('api.openai.com', 'openai'),
  ('chatgpt.com', 'openai'),
  ('api.anthropic.com', 'anthropic'),
  ('generativelanguage.googleapis.com', 'google'),
  ('api.x.ai', 'xai'),
  ('api.groq.com', 'groq'),
  ('api.mistral.ai', 'mistral'),
  ('amazonaws.com', 'amazon-bedrock'),
  ('openai.azure.com', 'azure'),
  ('services.ai.azure.com', 'azure-cognitive-services'),
  ('services.ai.azure.com', 'azure'),
  ('aiplatform.googleapis.com', 'google-vertex'),
  ('aiplatform.googleapis.com', 'google-vertex-anthropic'),
];

/// Host-suffix to human-readable Freehand service label for flat/unlabeled configs.
const List<(String, String)> _kHostServiceLabels = <(String, String)>[
  ('api.openai.com', 'OpenAI'),
  ('chatgpt.com', 'OpenAI'),
  ('api.anthropic.com', 'Anthropic'),
  ('openrouter.ai', 'OpenRouter'),
  ('api.aimlapi.com', 'AI/ML API'),
  ('generativelanguage.googleapis.com', 'Google Gemini'),
  ('api.x.ai', 'xAI'),
  ('api.deepseek.com', 'DeepSeek'),
  ('api.moonshot.ai', 'Moonshot Kimi'),
  ('api.moonshot.cn', 'Moonshot Kimi (CN)'),
  ('dashscope-intl.aliyuncs.com', 'Alibaba Qwen'),
  ('dashscope.aliyuncs.com', 'Alibaba Qwen (CN)'),
  ('api.z.ai', 'Z.ai GLM'),
  ('api.groq.com', 'Groq'),
  ('api.mistral.ai', 'Mistral'),
  ('aiplatform.googleapis.com', 'Google Vertex AI'),
];

final RegExp _kGatewayChatFamily = RegExp(
  r'(?:^|[-._])(?:deepseek|kimi|moonshot|qwen|qwq|glm|chatglm|minimax|grok|'
  r'gpt-oss|llama|gemma|phi|mistral|mixtral|codestral|devstral|ministral|'
  r'pixtral)(?=$|[-._:]|[0-9])',
  caseSensitive: false,
);

/// Inline Python probe executed with Freehand's own venv interpreter to list
/// models across all ready saved connections in parallel without touching any
/// credentials output or slow preset probes.
const String _kPythonConnectionsProbeScript = r'''
import concurrent.futures, json, os, sys
from pathlib import Path
from freehand import connections, session, ui
from freehand.runtime import providers

include_id = sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] else None
data = connections.materialize(session.read_settings())
active = data.get("active_connection")
profiles = data.get("connections") or {}

ordered = []
if active and active in profiles:
    ordered.append((active, profiles[active]))
for cid, prof in profiles.items():
    if cid != active:
        ordered.append((cid, prof))

cwd = Path.cwd()

def probe_one(entry):
    cid, prof = entry
    name = str(prof.get("name") or cid)
    cfg_raw = prof.get("config") or {}
    saved = prof.get("models")
    has_saved = isinstance(saved, list) and len(saved) > 0 and all(isinstance(m, str) and m.strip() for m in saved)
    ready = bool(connections.credential(cfg_raw).get("ready"))
    if not has_saved and not ready and cid != include_id:
        return None
    default_model = cfg_raw.get("model") or session.DEFAULT_MODELS.get(cfg_raw.get("provider") or providers.RESPONSES)
    if has_saved:
        models = [m.strip() for m in saved if m.strip()]
    else:
        try:
            cfg = connections.picker_config(cid, cwd)
            default_model = cfg.get("model") or default_model
            models = list(ui.list_models(cfg))
        except Exception:
            models = []
    out = []
    seen = set()
    if isinstance(default_model, str) and default_model.strip():
        dm = default_model.strip()
        seen.add(dm)
        out.append(dm)
    for m in models:
        if isinstance(m, str):
            ms = m.strip()
            if ms and ms not in seen:
                seen.add(ms)
                out.append(ms)
    if not out:
        return None
    return {"id": cid, "name": name, "defaultModel": default_model, "models": out}

with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
    raw_results = list(pool.map(probe_one, ordered))

print(json.dumps({"connections": [r for r in raw_results if r is not None]}, ensure_ascii=False))
''';

/// Inline Python helper used only when a session with an existing non-empty
/// transcript switches across incompatible wire APIs (e.g. `openai-responses`
/// <-> `anthropic` <-> `openai-chat`), so Freehand converts `transcript.json`
/// cleanly with its native converter.
const String _kPythonMoveSessionScript = r'''
import json, sys
from pathlib import Path
from freehand import connections
from freehand.runtime.agent import Agent

session_dir = Path(sys.argv[1])
cwd = Path(sys.argv[2])
cid = sys.argv[3]
model = sys.argv[4]
effort = sys.argv[5] if len(sys.argv) > 5 and sys.argv[5] else None

agent = Agent(session_dir)
changes, removed = connections.session_route(cid, model, cwd, effort or agent.cfg.get("reasoning_effort"))
connections.move_session(agent, changes, removed)
connections.write_session_route(session_dir / "config.json", changes, removed)
print(json.dumps({"ok": True}))
''';

/// One Freehand connection and its discovered selectable model slugs.
class FreehandConnectionCatalog {
  const FreehandConnectionCatalog({
    required this.id,
    required this.name,
    this.defaultModel,
    this.models = const <String>[],
  });

  final String id;
  final String name;
  final String? defaultModel;
  final List<String> models;
}

/// Probes selectable Freehand model ids for a single `freehand models` command.
/// Tests inject stubs so unit tests never spawn `freehand models` or touch the
/// network.
typedef FreehandModelsProbe =
    Future<List<String>> Function(
      List<String> command,
      Map<String, String> environment,
    );

/// Probes selectable models across all ready Freehand connections.
/// Returning null falls back to Dart-side config + [FreehandModelsProbe].
typedef FreehandConnectionsProbe =
    Future<List<FreehandConnectionCatalog>?> Function(
      String executable,
      Map<String, String> environment, {
      String? includeConnectionId,
    });

/// Moves a Freehand session with an existing transcript across wire APIs.
typedef FreehandSessionMover =
    Future<bool> Function({
      required String executable,
      required Map<String, String> environment,
      required String sessionDir,
      required String cwd,
      required String connectionId,
      required String model,
      String? reasoningEffort,
    });

/// Resolves Freehand's bundled `model-metadata.json` path for [executable], or
/// null when unavailable. Tests inject stubs to avoid scanning the host venv.
typedef FreehandMetadataPathResolver =
    String? Function(String executable, Map<String, String> environment);

class _FreehandConnection {
  const _FreehandConnection({
    required this.id,
    required this.name,
    required this.qualifier,
    required this.config,
    required this.savedModels,
    required this.isActive,
    required this.synthetic,
  });

  final String id;
  final String name;
  final String qualifier;
  final Map<String, Object?> config;
  final List<String>? savedModels;
  final bool isActive;
  final bool synthetic;

  String? get defaultModel {
    final Object? explicit = config['model'];
    if (explicit is String && explicit.trim().isNotEmpty) {
      return explicit.trim();
    }
    final String provider =
        (config['provider'] as String?) ?? 'openai-responses';
    return _kProviderDefaultModels[provider];
  }
}

class _FreehandAuthState {
  const _FreehandAuthState({
    required this.hasChatGptLogin,
    required this.savedKeyNames,
  });

  final bool hasChatGptLogin;
  final Set<String> savedKeyNames;
}

class _CachedCatalog {
  const _CachedCatalog(this.fetchedAt, this.modelsByConnection);

  final DateTime fetchedAt;

  /// Connection id -> ordered, deduplicated raw model slugs.
  final Map<String, List<String>> modelsByConnection;
}

class _ParsedMetadata {
  const _ParsedMetadata({
    required this.modifiedAt,
    required this.efforts,
    required this.contextWindows,
  });

  final DateTime modifiedAt;
  final Map<String, Map<String, String>> efforts;
  final Map<String, int> contextWindows;
}

class _SessionReloadState {
  _SessionReloadState({
    required this.cwd,
    required this.mcpServers,
    required this.sandboxMode,
    required this.yolo,
    required this.shortPrompt,
  });

  final String cwd;
  final List<Map<String, Object?>> mcpServers;
  final SessionSandboxMode? sandboxMode;
  final bool yolo;
  final bool shortPrompt;
  String? nativeModelConfigId;
  String? nativeThinkingConfigId;
  List<String> knownModels = const <String>[];
  Map<String, List<String>> knownConnectionModels =
      const <String, List<String>>{};
}

/// Client for Freehand over `freehand acp`, enriching ACP with live
/// multi-connection model and reasoning-effort config options.
class FreehandClient implements AgentClient {
  /// Spawns `freehand acp` (or an overridden command) and wraps it with
  /// Freehand model/effort discovery and live config reloading.
  factory FreehandClient.spawn(
    List<String> command, {
    required String cwd,
    Map<String, String>? environment,
    Duration initTimeout = const Duration(seconds: 30),
    AgentPermissionHandler? requestPermission,
    AgentQuestionHandler? requestQuestions,
    AcpReadTextFileHandler? readTextFile,
    AcpWriteTextFileHandler? writeTextFile,
    AcpBusyWaitHandler? busyWaitChanged,
    FreehandModelsProbe? modelsProbe,
    FreehandConnectionsProbe? connectionsProbe,
    FreehandSessionMover? sessionMover,
    FreehandMetadataPathResolver? metadataPathResolver,
  }) {
    final AcpClient acp = AcpClient.spawn(
      command,
      cwd: cwd,
      environment: environment,
      initTimeout: initTimeout,
      requestPermission: requestPermission,
      requestQuestions: requestQuestions,
      readTextFile: readTextFile,
      writeTextFile: writeTextFile,
      busyWaitChanged: busyWaitChanged,
    );
    return FreehandClient.wrap(
      acp,
      command: command,
      environment: environment,
      modelsProbe: modelsProbe,
      connectionsProbe: connectionsProbe,
      sessionMover: sessionMover,
      metadataPathResolver: metadataPathResolver,
    );
  }

  /// Wraps an existing [AgentClient] (typically [AcpClient], or a fake in unit
  /// tests) with Freehand model/effort synthesis and reload support.
  ///
  /// [environment], when provided, is overlaid onto [Platform.environment]
  /// (matching [AcpClient.spawn] and [Process.start]'s default parent
  /// inheritance) so daemon-managed variables extend rather than wipe out
  /// `PATH`, `HOME`, and ambient credentials.
  FreehandClient.wrap(
    this._acp, {
    required List<String> command,
    Map<String, String>? environment,
    FreehandModelsProbe? modelsProbe,
    FreehandConnectionsProbe? connectionsProbe,
    FreehandSessionMover? sessionMover,
    FreehandMetadataPathResolver? metadataPathResolver,
  }) : _executable = command.isNotEmpty ? command.first : 'freehand',
       _environment = Map<String, String>.unmodifiable(<String, String>{
         ...Platform.environment,
         ...?environment,
       }),
       _modelsProbe = modelsProbe ?? _defaultModelsProbe,
       // When a caller injects a custom single-connection `modelsProbe` without
       // an explicit `connectionsProbe` (unit tests), skip the host Python
       // interpreter probe so tests stay isolated from any installed Freehand.
       _connectionsProbe =
           connectionsProbe ??
           (modelsProbe != null
               ? _noConnectionsProbe
               : _defaultConnectionsProbe),
       _sessionMover = sessionMover ?? _defaultSessionMover,
       _metadataPathResolver =
           metadataPathResolver ?? _defaultMetadataPathResolver;

  static const Duration _modelCacheTtl = Duration(minutes: 5);
  static final Map<String, _CachedCatalog> _catalogCache =
      <String, _CachedCatalog>{};
  static final Map<String, _ParsedMetadata> _metadataCache =
      <String, _ParsedMetadata>{};
  static int _atomicCounter = 0;

  /// Clears cached model lists (for example after daemon environment changes
  /// or an explicit Buddy model probe).
  static void clearCaches() {
    _catalogCache.clear();
  }

  /// Fast, local-only catalog discovery (zero subprocesses, zero network)
  /// backed by `$FREEHAND_HOME/config.json` and `$FREEHAND_HOME/auth.json`.
  ///
  /// Returns connection-qualified `<Connection>/<model>` entries for every
  /// ready connection (active connection first, each connection's default model
  /// first followed by any saved model list on that connection).
  static List<String> localCatalogModels(Map<String, String> environment) {
    final String? freehandHome = resolveFreehandHome(environment);
    if (freehandHome == null) return const <String>[];
    final Map<String, Object?>? settings = _readJsonMap(
      p.join(freehandHome, 'config.json'),
    );
    if (settings == null || settings.isEmpty) return const <String>[];
    final List<_FreehandConnection> connections = _materializeConnections(
      settings,
    );
    if (connections.isEmpty) return const <String>[];
    final _FreehandAuthState authState = _readAuthState(freehandHome);
    final List<String> out = <String>[];
    final Set<String> seen = <String>{};
    for (final _FreehandConnection conn in connections) {
      final bool hasSaved =
          conn.savedModels != null && conn.savedModels!.isNotEmpty;
      final bool ready =
          hasSaved || _isConnectionReady(conn.config, environment, authState);
      if (!ready) continue;
      final List<String> rawModels = _dedupeNonEmpty(<String>[
        if (conn.defaultModel != null) conn.defaultModel!,
        ...?conn.savedModels,
      ]);
      for (final String model in rawModels) {
        final String qualified = '${conn.qualifier}/$model';
        if (seen.add(qualified)) out.add(qualified);
      }
    }
    return out;
  }

  /// Discovers connection-qualified models across all ready Freehand
  /// connections using Freehand's Python interpreter when available, falling
  /// back to [localCatalogModels].
  static Future<List<String>> discoverCatalogModels(
    List<String> command,
    Map<String, String> environment, {
    bool forceRefresh = false,
    FreehandConnectionsProbe? connectionsProbe,
  }) async {
    final Map<String, String> mergedEnv = <String, String>{
      ...Platform.environment,
      ...environment,
    };
    final String executable = command.isNotEmpty ? command.first : 'freehand';
    final String? freehandHome = resolveFreehandHome(mergedEnv);
    if (freehandHome == null) return const <String>[];
    if (forceRefresh) clearCaches();

    final FreehandConnectionsProbe probe =
        connectionsProbe ?? _defaultConnectionsProbe;
    final List<FreehandConnectionCatalog>? probed = await probe(
      executable,
      mergedEnv,
    );
    if (probed != null && probed.isNotEmpty) {
      final List<String> qualifiers = _assignQualifiers(<(String, String)>[
        for (final FreehandConnectionCatalog entry in probed)
          (entry.id, entry.name),
      ]);
      final List<String> out = <String>[];
      final Set<String> seen = <String>{};
      for (int i = 0; i < probed.length; i++) {
        final FreehandConnectionCatalog entry = probed[i];
        final String qualifier = qualifiers[i];
        final List<String> rawModels = _dedupeNonEmpty(<String>[
          if (entry.defaultModel != null) entry.defaultModel!,
          ...entry.models,
        ]);
        for (final String model in rawModels) {
          final String qualified = '$qualifier/$model';
          if (seen.add(qualified)) out.add(qualified);
        }
      }
      if (out.isNotEmpty) return out;
    }
    return localCatalogModels(mergedEnv);
  }

  final AgentClient _acp;
  final String _executable;
  final Map<String, String> _environment;
  final FreehandModelsProbe _modelsProbe;
  final FreehandConnectionsProbe _connectionsProbe;
  final FreehandSessionMover _sessionMover;
  final FreehandMetadataPathResolver _metadataPathResolver;

  final Map<String, _SessionReloadState> _sessions =
      <String, _SessionReloadState>{};
  final Map<String, StreamController<AcpSessionUpdate>> _updateStreams =
      <String, StreamController<AcpSessionUpdate>>{};
  final Map<String, StreamSubscription<AcpSessionUpdate>> _updateSubs =
      <String, StreamSubscription<AcpSessionUpdate>>{};
  final Set<String> _reloadingSessions = <String>{};
  final Map<String, Future<void>> _configQueues = <String, Future<void>>{};

  @override
  bool get isClosed => _acp.isClosed;

  @override
  Future<InitializeResult> get initialized => _acp.initialized;

  @override
  Stream<String> get stderrLines => _acp.stderrLines;

  @override
  bool get supportsSteering => _acp.supportsSteering;

  @override
  Future<void> authenticate(String methodId) => _acp.authenticate(methodId);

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
    final created = await _acp.newSession(
      cwd: cwd,
      mcpServers: mcpServers,
      model: model,
      provider: provider,
      sandboxMode: sandboxMode,
      yolo: yolo,
      shortPrompt: shortPrompt,
    );
    final _SessionReloadState state = _SessionReloadState(
      cwd: cwd,
      mcpServers: List<Map<String, Object?>>.unmodifiable(mcpServers),
      sandboxMode: sandboxMode,
      yolo: yolo,
      shortPrompt: shortPrompt,
    );
    _sessions[created.sessionId] = state;
    final List<AcpConfigOption> options = await _resolveConfigOptions(
      created.sessionId,
      state,
      created.configOptions,
    );
    return (sessionId: created.sessionId, configOptions: options);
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
    final List<AcpConfigOption> nativeOptions = await _acp.loadSession(
      sessionId: sessionId,
      cwd: cwd,
      sandboxMode: sandboxMode,
      mcpServers: mcpServers,
      yolo: yolo,
      shortPrompt: shortPrompt,
    );
    final _SessionReloadState state = _SessionReloadState(
      cwd: cwd,
      mcpServers: List<Map<String, Object?>>.unmodifiable(mcpServers),
      sandboxMode: sandboxMode,
      yolo: yolo,
      shortPrompt: shortPrompt,
    );
    _sessions[sessionId] = state;
    return _resolveConfigOptions(sessionId, state, nativeOptions);
  }

  @override
  Future<List<AcpConfigOption>> setConfigOption(
    String sessionId,
    String configId,
    String value,
  ) {
    return _serializeConfig(sessionId, () async {
      final _SessionReloadState? state = _sessions[sessionId];
      if (state == null) {
        return _acp.setConfigOption(sessionId, configId, value);
      }
      if (configId == state.nativeModelConfigId ||
          configId == state.nativeThinkingConfigId) {
        final List<AcpConfigOption> updated = await _acp.setConfigOption(
          sessionId,
          configId,
          value,
        );
        return _resolveConfigOptions(sessionId, state, updated);
      }
      final String? freehandHome = resolveFreehandHome(_environment);
      if (freehandHome == null) {
        throw StateError('Unable to locate Freehand home directory.');
      }
      final Map<String, Object?>? config = _readSessionConfig(
        freehandHome,
        sessionId,
      );
      if (config == null) {
        throw StateError('Freehand session config not found for "$sessionId".');
      }
      bool wroteConfig = false;
      if (configId == 'model') {
        wroteConfig = await _applyModelOrConnectionChange(
          freehandHome: freehandHome,
          sessionId: sessionId,
          cwd: state.cwd,
          config: config,
          requestedValue: value,
          state: state,
        );
      } else if (configId == 'thought_level') {
        final List<String> offered = _effortsForConfig(freehandHome, config);
        if (offered.isEmpty || !offered.contains(value)) {
          throw ArgumentError.value(
            value,
            'value',
            'Unsupported reasoning effort for ${config['model'] ?? 'model'}',
          );
        }
        config['reasoning_effort'] = value;
      } else {
        throw ArgumentError.value(
          configId,
          'configId',
          'Unsupported Freehand config option',
        );
      }

      if (!wroteConfig) {
        _writeSessionConfigAtomically(freehandHome, sessionId, config);
      }

      // Reload the session inside the live `freehand acp` process so its
      // Controller picks up the updated config.json. Suppress replay updates
      // emitted by `session/load` so history is never duplicated.
      _reloadingSessions.add(sessionId);
      List<AcpConfigOption> reloadedOptions;
      try {
        reloadedOptions = await _acp.loadSession(
          sessionId: sessionId,
          cwd: state.cwd,
          sandboxMode: state.sandboxMode,
          mcpServers: state.mcpServers,
          yolo: state.yolo,
          shortPrompt: state.shortPrompt,
        );
        // Yield once so any async broadcast microtasks queued for replay
        // notifications before the loadSession response settle while
        // suppression is still active.
        await Future<void>.microtask(() {});
      } finally {
        _reloadingSessions.remove(sessionId);
      }
      return _resolveConfigOptions(sessionId, state, reloadedOptions);
    });
  }

  @override
  Stream<AcpSessionUpdate> sessionUpdates(String sessionId) {
    final StreamController<AcpSessionUpdate> controller = _updateStreams
        .putIfAbsent(sessionId, () {
          final StreamController<AcpSessionUpdate> created =
              StreamController<AcpSessionUpdate>.broadcast();
          _updateSubs[sessionId] = _acp
              .sessionUpdates(sessionId)
              .listen(
                (AcpSessionUpdate update) {
                  if (_reloadingSessions.contains(sessionId)) return;
                  if (!created.isClosed) created.add(update);
                },
                onError: (Object error, StackTrace stackTrace) {
                  if (!created.isClosed) created.addError(error, stackTrace);
                },
                onDone: () {
                  if (!created.isClosed) created.close();
                },
              );
          return created;
        });
    return controller.stream;
  }

  @override
  Future<PromptResult> prompt(
    String sessionId,
    List<Map<String, Object?>> promptBlocks,
  ) => _acp.prompt(sessionId, promptBlocks);

  @override
  Future<void> cancel(String sessionId) => _acp.cancel(sessionId);

  @override
  Future<void> steer(
    String sessionId,
    List<Map<String, Object?>> promptBlocks,
  ) => _acp.steer(sessionId, promptBlocks);

  @override
  Future<void> dispose() async {
    for (final StreamSubscription<AcpSessionUpdate> sub in _updateSubs.values) {
      await sub.cancel();
    }
    _updateSubs.clear();
    for (final StreamController<AcpSessionUpdate> controller
        in _updateStreams.values) {
      if (!controller.isClosed) await controller.close();
    }
    _updateStreams.clear();
    _sessions.clear();
    _reloadingSessions.clear();
    _configQueues.clear();
    await _acp.dispose();
  }

  Future<T> _serializeConfig<T>(String sessionId, Future<T> Function() action) {
    final Future<void> previous =
        _configQueues[sessionId] ?? Future<void>.value();
    final Completer<void> done = Completer<void>();
    final Future<void> current = done.future;
    _configQueues[sessionId] = current;
    return previous
        .catchError((Object _) {})
        .then((_) => action())
        .whenComplete(() {
          done.complete();
          if (identical(_configQueues[sessionId], current)) {
            _configQueues.remove(sessionId);
          }
        });
  }

  Future<List<AcpConfigOption>> _resolveConfigOptions(
    String sessionId,
    _SessionReloadState state,
    List<AcpConfigOption> nativeOptions,
  ) async {
    state.nativeModelConfigId = _nativeOptionId(
      nativeOptions,
      'model',
      'model',
    );
    state.nativeThinkingConfigId = _nativeOptionId(
      nativeOptions,
      'thought_level',
      'thinking',
    );
    if (state.nativeModelConfigId != null &&
        state.nativeThinkingConfigId != null) {
      return nativeOptions;
    }

    final String? freehandHome = resolveFreehandHome(_environment);
    if (freehandHome == null) return nativeOptions;
    final Map<String, Object?>? config = _readSessionConfig(
      freehandHome,
      sessionId,
    );
    if (config == null) return nativeOptions;

    final List<AcpConfigOption> merged = List<AcpConfigOption>.of(
      nativeOptions,
    );

    if (state.nativeModelConfigId == null) {
      final List<_FreehandConnection> connections = _connectionsForSession(
        freehandHome,
        config,
      );
      final _FreehandConnection currentConn = _matchSessionConnection(
        config,
        connections,
      );
      final String rawCurrentModel = (config['model'] as String?)?.trim() ?? '';
      final String currentModel = rawCurrentModel.isNotEmpty
          ? '${currentConn.qualifier}/$rawCurrentModel'
          : '';
      final List<String> models = await _modelsForSession(
        freehandHome,
        config,
        connections,
        currentConn,
        state,
      );
      final List<String> combined = <String>[
        if (currentModel.isNotEmpty && !models.contains(currentModel))
          currentModel,
        ...models,
      ];
      if (combined.isNotEmpty) {
        merged.add(
          AcpConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            type: 'select',
            currentValue: currentModel.isNotEmpty
                ? currentModel
                : combined.first,
            options: <AcpConfigOptionValue>[
              for (final String id in combined)
                AcpConfigOptionValue(value: id, name: id),
            ],
          ),
        );
      }
    }

    if (state.nativeThinkingConfigId == null) {
      final List<String> efforts = _effortsForConfig(freehandHome, config);
      if (efforts.isNotEmpty) {
        final String rawEffort =
            (config['reasoning_effort'] as String?)?.trim() ?? '';
        final String currentEffort = efforts.contains(rawEffort)
            ? rawEffort
            : (fitEffort(rawEffort.isEmpty ? null : rawEffort, efforts) ??
                  efforts.first);
        merged.add(
          AcpConfigOption(
            id: 'thought_level',
            name: 'Reasoning effort',
            category: 'thought_level',
            type: 'select',
            currentValue: currentEffort,
            options: <AcpConfigOptionValue>[
              for (final String level in efforts)
                AcpConfigOptionValue(value: level, name: level),
            ],
          ),
        );
      }
    }

    return merged;
  }

  Future<List<String>> _modelsForSession(
    String freehandHome,
    Map<String, Object?> sessionConfig,
    List<_FreehandConnection> connections,
    _FreehandConnection currentConn,
    _SessionReloadState state,
  ) async {
    final String cacheKey = _catalogCacheKey(
      freehandHome,
      sessionConfig,
      currentConn,
    );
    final _CachedCatalog? cached = _catalogCache[cacheKey];
    Map<String, List<String>>? byConn;
    if (cached != null &&
        DateTime.now().difference(cached.fetchedAt) < _modelCacheTtl) {
      byConn = cached.modelsByConnection;
    }

    final Map<String, String> probedNames = <String, String>{};
    if (byConn == null) {
      final Map<String, List<String>> discovered = <String, List<String>>{};
      List<FreehandConnectionCatalog>? probed;
      try {
        probed = await _connectionsProbe(
          _executable,
          _environment,
          includeConnectionId: currentConn.synthetic ? null : currentConn.id,
        );
      } on Object {
        probed = null;
      }

      if (probed != null && probed.isNotEmpty) {
        for (final FreehandConnectionCatalog entry in probed) {
          probedNames[entry.id] = entry.name;
          final List<String> raw = _dedupeNonEmpty(<String>[
            if (entry.defaultModel != null) entry.defaultModel!,
            ...entry.models,
          ]);
          if (raw.isNotEmpty) {
            discovered[entry.id] = raw;
          }
        }
      } else {
        // Fallback path (non-Python Freehand binary or unit tests injecting
        // `modelsProbe`): discover the current connection's models via saved
        // list / `modelsProbe` / offline `models.json`, and include every other
        // ready connection's saved models or configured default model.
        final _FreehandAuthState authState = _readAuthState(freehandHome);
        final List<String> currentModels = await _singleConnectionModels(
          freehandHome,
          sessionConfig,
          currentConn,
        );
        if (currentModels.isNotEmpty) {
          discovered[currentConn.id] = currentModels;
        }
        for (final _FreehandConnection conn in connections) {
          if (conn.id == currentConn.id) continue;
          final bool hasSaved =
              conn.savedModels != null && conn.savedModels!.isNotEmpty;
          final bool ready =
              hasSaved ||
              _isConnectionReady(conn.config, _environment, authState);
          if (!ready) continue;
          final List<String> raw = _dedupeNonEmpty(<String>[
            if (conn.defaultModel != null) conn.defaultModel!,
            ...?conn.savedModels,
          ]);
          if (raw.isNotEmpty) {
            discovered[conn.id] = raw;
          }
        }
      }

      if (discovered.isNotEmpty) {
        byConn = discovered;
        _catalogCache[cacheKey] = _CachedCatalog(DateTime.now(), discovered);
      }
    }

    if (byConn == null || byConn.isEmpty) {
      if (state.knownModels.isNotEmpty) return state.knownModels;
      final List<String> fallback = _cachedModelsFromDisk(freehandHome);
      if (fallback.isNotEmpty) {
        final List<String> qualified = <String>[
          for (final String model in fallback)
            '${currentConn.qualifier}/$model',
        ];
        state.knownConnectionModels = <String, List<String>>{
          currentConn.id: fallback,
        };
        state.knownModels = qualified;
        return qualified;
      }
      return const <String>[];
    }

    state.knownConnectionModels = byConn;

    // Emit current session's connection first, then all remaining connections
    // in config order (active connection precedes non-active).
    final List<_FreehandConnection> ordered = <_FreehandConnection>[
      currentConn,
      for (final _FreehandConnection conn in connections)
        if (conn.id != currentConn.id) conn,
    ];
    final List<String> out = <String>[];
    final Set<String> seen = <String>{};
    final Set<String> emittedConnIds = <String>{};
    for (final _FreehandConnection conn in ordered) {
      emittedConnIds.add(conn.id);
      final List<String>? models = byConn[conn.id];
      if (models == null || models.isEmpty) continue;
      for (final String model in models) {
        final String qualified = '${conn.qualifier}/$model';
        if (seen.add(qualified)) out.add(qualified);
      }
    }
    // Include any extra connection returned by the probe that wasn't in our
    // local config snapshot (for example a connection materialized by Freehand).
    for (final MapEntry<String, List<String>> entry in byConn.entries) {
      if (emittedConnIds.contains(entry.key)) continue;
      final String qualifier = _sanitizeQualifier(
        probedNames[entry.key] ?? entry.key,
        entry.key,
      );
      for (final String model in entry.value) {
        final String qualified = '$qualifier/$model';
        if (seen.add(qualified)) out.add(qualified);
      }
    }

    state.knownModels = out;
    return out;
  }

  Future<List<String>> _singleConnectionModels(
    String freehandHome,
    Map<String, Object?> sessionConfig,
    _FreehandConnection currentConn,
  ) async {
    final List<String>? saved = _savedConnectionModels(
      freehandHome,
      sessionConfig,
    );
    if (saved != null && saved.isNotEmpty) {
      return saved;
    }
    final List<String> command = _modelsCommandFor(freehandHome, sessionConfig);
    List<String> probed;
    try {
      probed = await _modelsProbe(command, _environment);
    } on Object {
      probed = const <String>[];
    }
    if (probed.isNotEmpty) {
      return _dedupeNonEmpty(probed);
    }
    final List<String> fallback = _cachedModelsFromDisk(freehandHome);
    if (fallback.isNotEmpty) return fallback;
    if (currentConn.defaultModel != null) {
      return <String>[currentConn.defaultModel!];
    }
    return const <String>[];
  }

  List<String> _modelsCommandFor(
    String freehandHome,
    Map<String, Object?> config,
  ) {
    final Object? gateway = config['gateway'];
    final String? sessionProvider = config['provider'] as String?;
    final Map<String, Object?>? settings = _readJsonMap(
      p.join(freehandHome, 'config.json'),
    );
    final String? globalProvider = settings?['provider'] as String?;
    // `freehand models --provider ...` ignores the active gateway, so only pass
    // `--provider` when this session has no gateway and uses a non-default
    // provider.
    if (gateway == null &&
        sessionProvider != null &&
        sessionProvider.isNotEmpty &&
        sessionProvider != (globalProvider ?? 'openai-responses')) {
      return <String>[_executable, 'models', '--provider', sessionProvider];
    }
    return <String>[_executable, 'models'];
  }

  String _catalogCacheKey(
    String freehandHome,
    Map<String, Object?> config,
    _FreehandConnection currentConn,
  ) {
    int configMtimeMs = 0;
    try {
      final File configFile = File(p.join(freehandHome, 'config.json'));
      if (configFile.existsSync()) {
        configMtimeMs = configFile.lastModifiedSync().millisecondsSinceEpoch;
      }
    } on Object {
      // Ignore stat errors.
    }
    return jsonEncode(<Object?>[
      _executable,
      freehandHome,
      configMtimeMs,
      currentConn.id,
      config['provider'] ?? 'openai-responses',
      config['api_base'] ?? '',
      config['api_key_env'] ?? '',
      config['auth'] ?? 'auto',
      config['gateway'],
    ]);
  }

  /// Resolves [requestedValue] (either `<Connection>/<model>` or legacy
  /// unqualified `<model>`) and updates [config] (or invokes [_sessionMover]
  /// when switching across incompatible wire APIs on a non-empty transcript).
  ///
  /// Returns true when the session config file has already been written on
  /// disk by [_sessionMover], or false when the caller should write [config].
  Future<bool> _applyModelOrConnectionChange({
    required String freehandHome,
    required String sessionId,
    required String cwd,
    required Map<String, Object?> config,
    required String requestedValue,
    required _SessionReloadState state,
  }) async {
    final List<_FreehandConnection> connections = _connectionsForSession(
      freehandHome,
      config,
    );
    final _FreehandConnection currentConn = _matchSessionConnection(
      config,
      connections,
    );
    final ({_FreehandConnection target, String model}) resolved =
        _resolveTargetConnectionAndModel(
          requestedValue: requestedValue,
          connections: connections,
          currentConn: currentConn,
          knownConnectionModels: state.knownConnectionModels,
        );

    final bool switchingConnection =
        !resolved.target.synthetic &&
        (resolved.target.id != currentConn.id ||
            _connectionIdentity(resolved.target.config) !=
                _connectionIdentity(config));

    if (!switchingConnection) {
      final String oldProvider =
          (config['provider'] as String?) ?? 'openai-responses';
      final Object? rawGateway = config['gateway'];
      if (rawGateway is Map && rawGateway['api_base'] is String) {
        final Map<String, Object?> gw = Map<String, Object?>.from(rawGateway);
        final Map<String, Object?> route = _gatewayRoute(resolved.model, gw);
        final String newProvider = route['provider'] as String;
        if (newProvider != oldProvider &&
            _hasNonEmptyTranscript(freehandHome, sessionId)) {
          final bool moved = await _sessionMover(
            executable: _executable,
            environment: _environment,
            sessionDir: p.join(freehandHome, 'sessions', sessionId),
            cwd: cwd,
            connectionId: currentConn.id,
            model: resolved.model,
            reasoningEffort: config['reasoning_effort'] as String?,
          );
          if (moved) return true;
        }
        config.addAll(route);
      }
      _applyModelChange(freehandHome, config, resolved.model);
      return false;
    }

    final String oldProvider =
        (config['provider'] as String?) ?? 'openai-responses';
    final String newProvider = _effectiveTargetProvider(
      resolved.target.config,
      resolved.model,
    );
    if (newProvider != oldProvider &&
        _hasNonEmptyTranscript(freehandHome, sessionId)) {
      final bool moved = await _sessionMover(
        executable: _executable,
        environment: _environment,
        sessionDir: p.join(freehandHome, 'sessions', sessionId),
        cwd: cwd,
        connectionId: resolved.target.id,
        model: resolved.model,
        reasoningEffort: config['reasoning_effort'] as String?,
      );
      if (moved) return true;
      throw StateError(
        'Cannot switch an active Freehand transcript from "$oldProvider" '
        'to "$newProvider" without Freehand transcript conversion.',
      );
    }

    _applyConnectionChange(
      freehandHome: freehandHome,
      config: config,
      target: resolved.target,
      model: resolved.model,
    );
    return false;
  }

  ({
    _FreehandConnection target,
    String model,
  }) _resolveTargetConnectionAndModel({
    required String requestedValue,
    required List<_FreehandConnection> connections,
    required _FreehandConnection currentConn,
    required Map<String, List<String>> knownConnectionModels,
  }) {
    final String trimmed = requestedValue.trim();
    final int slash = trimmed.indexOf('/');
    if (slash > 0 && slash < trimmed.length - 1) {
      final String prefix = trimmed.substring(0, slash);
      final String remainder = trimmed.substring(slash + 1);
      for (final _FreehandConnection conn in connections) {
        if (conn.qualifier == prefix || conn.id == prefix) {
          return (target: conn, model: remainder);
        }
      }
    }

    // Legacy unqualified model (for example `openai/gpt-6.3-astra` saved on a
    // Buddy before connection qualification): keep on current connection if it
    // belongs there; otherwise match another saved connection whose default or
    // discovered model list contains it.
    final List<String> currentModels =
        knownConnectionModels[currentConn.id] ??
        currentConn.savedModels ??
        const <String>[];
    if (currentConn.defaultModel == trimmed ||
        currentModels.contains(trimmed)) {
      return (target: currentConn, model: trimmed);
    }
    for (final _FreehandConnection conn in connections) {
      if (conn.id == currentConn.id) continue;
      final List<String> models =
          knownConnectionModels[conn.id] ?? conn.savedModels ?? const <String>[];
      if (conn.defaultModel == trimmed || models.contains(trimmed)) {
        return (target: conn, model: trimmed);
      }
    }
    return (target: currentConn, model: trimmed);
  }

  void _applyConnectionChange({
    required String freehandHome,
    required Map<String, Object?> config,
    required _FreehandConnection target,
    required String model,
  }) {
    final String? previousEffort = config['reasoning_effort'] as String?;

    // Clear connection-scoped keys from the previous connection so nothing
    // leaks across endpoints (e.g. gateway, api_base, api_key_env, model_options).
    for (final String key in _kSessionRouteKeys) {
      config.remove(key);
    }

    final Map<String, Object?> targetCfg = target.config;
    final String provider =
        (targetCfg['provider'] as String?) ?? 'openai-responses';
    config['provider'] = provider;
    final String? defaultBase = _kProviderDefaultApiBases[provider];
    if (defaultBase != null) {
      config['api_base'] = defaultBase;
    }
    config['auth'] = 'auto';
    config['api_key_env'] = null;
    config['gateway'] = null;

    for (final MapEntry<String, Object?> entry in targetCfg.entries) {
      if (entry.value != null) {
        config[entry.key] = entry.value;
      }
    }

    config['api_key_env'] = _resolveKeyEnv(config);
    config['connection_id'] = target.id;
    config['model'] = model;

    final Object? rawGateway = config['gateway'];
    if (rawGateway is Map && rawGateway['api_base'] is String) {
      config.addAll(_gatewayRoute(model, Map<String, Object?>.from(rawGateway)));
    }

    config['model_defaults'] = <String, Object?>{
      'reasoning_effort': config['reasoning_effort'] ?? _kDefaultReasoningEffort,
      'context_window': config['context_window'],
      'max_output_tokens': config['max_output_tokens'],
      'image_max_bytes': config['image_max_bytes'],
      'request_extra': config['request_extra'],
      'service_tier': config['service_tier'],
    };

    if (previousEffort != null &&
        previousEffort.isNotEmpty &&
        config['model_options'] == null) {
      config['reasoning_effort'] = previousEffort;
    }

    _applyModelChange(freehandHome, config, model);
    config.removeWhere((String key, Object? value) =>
        _kSessionRouteKeys.contains(key) && value == null);
  }

  void _applyModelChange(
    String freehandHome,
    Map<String, Object?> config,
    String model,
  ) {
    config['model'] = model;
    final Object? rawOptions = config['model_options'];
    final Map<String, Object?>? defaults = config['model_defaults'] is Map
        ? Map<String, Object?>.from(config['model_defaults'] as Map)
        : null;
    if (rawOptions is Map && rawOptions.isNotEmpty) {
      for (final String key in const <String>[
        'context_window',
        'max_output_tokens',
        'request_extra',
        'service_tier',
      ]) {
        config[key] = defaults?[key];
      }
      config['reasoning_effort'] =
          defaults?['reasoning_effort'] ?? _kDefaultReasoningEffort;
      final Object? perModel = rawOptions[model];
      if (perModel is Map) {
        for (final MapEntry<Object?, Object?> entry in perModel.entries) {
          if (entry.key is String && entry.value != null) {
            config[entry.key as String] = entry.value;
          }
        }
      }
      if (config['context_window'] == null) {
        config['context_window'] = _contextWindowFor(freehandHome, model);
      }
    } else {
      final Object? defaultWindow = defaults?['context_window'];
      config['context_window'] =
          defaultWindow ?? _contextWindowFor(freehandHome, model);
    }

    final List<String> efforts = _effortsForConfig(freehandHome, config);
    final String? currentEffort = config['reasoning_effort'] as String?;
    final String? fitted = fitEffort(currentEffort, efforts);
    if (fitted != null && fitted != currentEffort) {
      config['reasoning_effort'] = fitted;
    }
  }

  List<String> _effortsForConfig(
    String freehandHome,
    Map<String, Object?> config,
  ) {
    final String? model = config['model'] as String?;
    if (model == null || model.isEmpty) return const <String>[];
    final String? apiBase = config['api_base'] as String?;
    final List<Map<String, Map<String, String>>> tables =
        <Map<String, Map<String, String>>>[];
    final _ParsedMetadata? userCache = _readMetadataFile(
      p.join(freehandHome, 'models.json'),
    );
    if (userCache != null && userCache.efforts.isNotEmpty) {
      tables.add(userCache.efforts);
    }
    final String? bundledPath = _metadataPathResolver(
      _executable,
      _environment,
    );
    if (bundledPath != null) {
      final _ParsedMetadata? bundled = _readMetadataFile(bundledPath);
      if (bundled != null && bundled.efforts.isNotEmpty) {
        tables.add(bundled.efforts);
      }
    }
    return lookupEfforts(tables, apiBase, model) ?? kFreehandDefaultEfforts;
  }

  int? _contextWindowFor(String freehandHome, String model) {
    final String bare = model.contains('/') ? model.split('/').last : model;
    final _ParsedMetadata? userCache = _readMetadataFile(
      p.join(freehandHome, 'models.json'),
    );
    if (userCache != null) {
      final int? hit =
          userCache.contextWindows[model] ?? userCache.contextWindows[bare];
      if (hit != null) return hit;
    }
    final String? bundledPath = _metadataPathResolver(
      _executable,
      _environment,
    );
    if (bundledPath != null) {
      final _ParsedMetadata? bundled = _readMetadataFile(bundledPath);
      if (bundled != null) {
        final int? hit =
            bundled.contextWindows[model] ?? bundled.contextWindows[bare];
        if (hit != null) return hit;
      }
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Pure helpers (visible for unit testing)
  // ---------------------------------------------------------------------------

  /// Resolves `$FREEHAND_HOME` or `~/.freehand` from [environment].
  static String? resolveFreehandHome(Map<String, String> environment) {
    final String? explicit = environment['FREEHAND_HOME'];
    if (explicit != null && explicit.isNotEmpty) return explicit;
    final String? home =
        environment['HOME'] ?? environment['USERPROFILE'] ?? homeDir();
    if (home == null || home.isEmpty) return null;
    return p.join(home, '.freehand');
  }

  /// Looks up published reasoning efforts for [model] at [apiBase] across
  /// [tables] (user synced cache first, bundled metadata second). Returns an
  /// empty list when the model explicitly supports no effort control, or null
  /// when the model is absent from all tables (callers fall back to
  /// [kFreehandDefaultEfforts]).
  static List<String>? lookupEfforts(
    List<Map<String, Map<String, String>>> tables,
    String? apiBase,
    String model,
  ) {
    if (apiBase == null || apiBase.isEmpty || model.isEmpty) return null;
    final Uri? parsed = Uri.tryParse(apiBase);
    final String host = (parsed?.host ?? '').toLowerCase();
    if (host.isEmpty) return null;
    final List<String> services = <String>[
      for (final (String suffix, String name) in _kHostProviders)
        if (host == suffix || host.endsWith('.$suffix')) name,
      host,
    ];
    final String plain = model.split('@').first;
    final String bare = plain.contains('/') ? plain.split('/').last : plain;
    final List<String> names = _dedupeNonEmpty(<String>[
      model,
      plain,
      bare,
      '$plain@default',
    ]);
    for (final Map<String, Map<String, String>> table in tables) {
      for (final String service in services) {
        final Map<String, String>? found = table[service];
        if (found == null) continue;
        for (final String name in names) {
          final String? raw = found[name];
          if (raw == null) continue;
          if (raw.trim().isEmpty) return const <String>[];
          return <String>[
            for (final String token in raw.split(RegExp(r'\s+')))
              if (kFreehandEffortLevels.contains(token)) token,
          ];
        }
      }
    }
    return null;
  }

  /// Nearest supported level to [effort] in [offered], breaking ties toward
  /// higher effort and never choosing `none` when thinking levels exist.
  static String? fitEffort(String? effort, List<String> offered) {
    if (offered.isEmpty || (effort != null && offered.contains(effort))) {
      return effort;
    }
    final int target = effort != null && kFreehandEffortLevels.contains(effort)
        ? kFreehandEffortLevels.indexOf(effort)
        : kFreehandEffortLevels.indexOf(_kDefaultReasoningEffort);
    final List<String> nonNone = <String>[
      for (final String level in offered)
        if (level != 'none') level,
    ];
    final List<String> choices = nonNone.isNotEmpty ? nonNone : offered;
    String best = choices.first;
    int bestIndex = kFreehandEffortLevels.indexOf(best);
    int bestDistance = (bestIndex - target).abs();
    for (final String candidate in choices.skip(1)) {
      final int idx = kFreehandEffortLevels.indexOf(candidate);
      final int distance = (idx - target).abs();
      if (distance < bestDistance ||
          (distance == bestDistance && idx > bestIndex)) {
        best = candidate;
        bestIndex = idx;
        bestDistance = distance;
      }
    }
    return best;
  }

  static List<_FreehandConnection> _connectionsForSession(
    String freehandHome,
    Map<String, Object?> sessionConfig,
  ) {
    final Map<String, Object?>? settings = _readJsonMap(
      p.join(freehandHome, 'config.json'),
    );
    if (settings != null && settings.isNotEmpty) {
      final List<_FreehandConnection> materialized = _materializeConnections(
        settings,
      );
      if (materialized.isNotEmpty) return materialized;
    }
    final String cid =
        (sessionConfig['connection_id'] as String?)?.trim().isNotEmpty == true
        ? (sessionConfig['connection_id'] as String).trim()
        : 'current';
    final String label = _inferConnectionLabel(sessionConfig);
    return <_FreehandConnection>[
      _FreehandConnection(
        id: cid,
        name: label,
        qualifier: _sanitizeQualifier(label, cid),
        config: Map<String, Object?>.from(sessionConfig),
        savedModels: null,
        isActive: true,
        synthetic: true,
      ),
    ];
  }

  static List<_FreehandConnection> _materializeConnections(
    Map<String, Object?> settings,
  ) {
    final Object? rawProfiles = settings['connections'];
    final String? activeId = settings['active_connection'] as String?;
    final Map<String, Object?> flatConn = <String, Object?>{
      for (final String key in _kConnectionSettingsKeys)
        if (settings.containsKey(key)) key: settings[key],
    };

    final List<
      ({
        String id,
        String name,
        Map<String, Object?> config,
        List<String>? savedModels,
        bool isActive,
        bool synthetic,
      })
    >
    entries =
        <
          ({
            String id,
            String name,
            Map<String, Object?> config,
            List<String>? savedModels,
            bool isActive,
            bool synthetic,
          })
        >[];

    if (rawProfiles is Map && rawProfiles.isNotEmpty) {
      final List<MapEntry<Object?, Object?>> ordered =
          <MapEntry<Object?, Object?>>[];
      if (activeId != null && rawProfiles.containsKey(activeId)) {
        ordered.add(
          MapEntry<Object?, Object?>(activeId, rawProfiles[activeId]),
        );
      }
      for (final MapEntry<Object?, Object?> entry in rawProfiles.entries) {
        if (entry.key == activeId) continue;
        ordered.add(entry);
      }
      for (final MapEntry<Object?, Object?> entry in ordered) {
        if (entry.key is! String || entry.value is! Map) continue;
        final String cid = entry.key as String;
        final Map<Object?, Object?> profile = entry.value as Map;
        final Map<String, Object?> cfg = profile['config'] is Map
            ? Map<String, Object?>.from(profile['config'] as Map)
            : <String, Object?>{};
        final bool isActive = cid == activeId;
        if (isActive && flatConn.isNotEmpty) {
          cfg.addAll(flatConn);
        }
        final String rawName = (profile['name'] as String?)?.trim() ?? '';
        final String name = rawName.isNotEmpty
            ? rawName
            : _inferConnectionLabel(cfg);
        final List<String>? savedModels = _parseStringList(profile['models']);
        entries.add((
          id: cid,
          name: name,
          config: cfg,
          savedModels: savedModels,
          isActive: isActive,
          synthetic: false,
        ));
      }
    } else if (flatConn.isNotEmpty) {
      final String label = _inferConnectionLabel(flatConn);
      entries.add((
        id: 'current',
        name: label,
        config: flatConn,
        savedModels: null,
        isActive: true,
        synthetic: true,
      ));
    }

    if (entries.isEmpty) return const <_FreehandConnection>[];
    final List<String> qualifiers = _assignQualifiers(<(String, String)>[
      for (final entry in entries) (entry.id, entry.name),
    ]);
    return <_FreehandConnection>[
      for (int i = 0; i < entries.length; i++)
        _FreehandConnection(
          id: entries[i].id,
          name: entries[i].name,
          qualifier: qualifiers[i],
          config: entries[i].config,
          savedModels: entries[i].savedModels,
          isActive: entries[i].isActive,
          synthetic: entries[i].synthetic,
        ),
    ];
  }

  static _FreehandConnection _matchSessionConnection(
    Map<String, Object?> sessionConfig,
    List<_FreehandConnection> connections,
  ) {
    final String? sessionConnId = sessionConfig['connection_id'] as String?;
    if (sessionConnId != null && sessionConnId.isNotEmpty) {
      for (final _FreehandConnection conn in connections) {
        if (conn.id == sessionConnId) {
          // Verify the session's endpoint still matches the saved profile
          // (otherwise treat it as a detached connection with its own label).
          if (jsonEncode(sessionConfig['gateway']) ==
                  jsonEncode(conn.config['gateway']) &&
              (sessionConfig['gateway'] != null ||
                  _connectionIdentity(sessionConfig) ==
                      _connectionIdentity(conn.config))) {
            return conn;
          }
        }
      }
    }
    final String sessionIdKey = _connectionIdentity(sessionConfig);
    for (final _FreehandConnection conn in connections) {
      if (jsonEncode(sessionConfig['gateway']) ==
              jsonEncode(conn.config['gateway']) &&
          (sessionConfig['gateway'] != null ||
              sessionIdKey == _connectionIdentity(conn.config))) {
        return conn;
      }
    }
    final String cid =
        (sessionConnId != null && sessionConnId.isNotEmpty)
        ? sessionConnId
        : 'current';
    final String label = _inferConnectionLabel(sessionConfig);
    return _FreehandConnection(
      id: cid,
      name: label,
      qualifier: _sanitizeQualifier(label, cid),
      config: Map<String, Object?>.from(sessionConfig),
      savedModels: null,
      isActive: false,
      synthetic: true,
    );
  }

  static String _inferConnectionLabel(Map<String, Object?> config) {
    final String provider =
        (config['provider'] as String?) ?? 'openai-responses';
    if (provider == 'copilot') return 'GitHub Copilot';
    if (config['gateway'] is Map &&
        (config['gateway'] as Map)['api_base'] is String) {
      return 'Gateway';
    }
    final String? rawBase =
        (config['api_base'] as String?) ?? _kProviderDefaultApiBases[provider];
    if (rawBase != null && rawBase.isNotEmpty) {
      final Uri? uri = Uri.tryParse(rawBase);
      final String host = (uri?.host ?? '').toLowerCase();
      if (host.isNotEmpty) {
        for (final (String suffix, String label) in _kHostServiceLabels) {
          if (host == suffix || host.endsWith('.$suffix')) return label;
        }
      }
    }
    return switch (provider) {
      'openai-responses' => 'OpenAI',
      'anthropic' => 'Anthropic',
      _ => 'Current connection',
    };
  }

  static String _sanitizeQualifier(String name, String fallbackId) {
    final String cleaned = name
        .replaceAll('/', '-')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isNotEmpty) return cleaned;
    return fallbackId.replaceAll('/', '-').trim();
  }

  static List<String> _assignQualifiers(List<(String id, String name)> items) {
    final List<String> base = <String>[
      for (final (String id, String name) in items)
        _sanitizeQualifier(name, id),
    ];
    final Map<String, int> counts = <String, int>{};
    for (final String q in base) {
      counts[q] = (counts[q] ?? 0) + 1;
    }
    final Set<String> used = <String>{};
    final List<String> out = <String>[];
    for (int i = 0; i < items.length; i++) {
      String candidate = base[i];
      if ((counts[candidate] ?? 0) > 1 || used.contains(candidate)) {
        candidate = '${base[i]} (${items[i].$1})';
      }
      used.add(candidate);
      out.add(candidate);
    }
    return out;
  }

  static _FreehandAuthState _readAuthState(String freehandHome) {
    final Map<String, Object?>? authJson = _readJsonMap(
      p.join(freehandHome, 'auth.json'),
    );
    if (authJson == null) {
      return const _FreehandAuthState(
        hasChatGptLogin: false,
        savedKeyNames: <String>{},
      );
    }
    final Object? rawAccounts = authJson['accounts'];
    final bool hasChatGpt =
        (rawAccounts is Map && rawAccounts.isNotEmpty) ||
        (authJson['active'] is String &&
            (authJson['active'] as String).isNotEmpty);
    final Set<String> savedKeys = <String>{};
    final Object? rawApiKeys = authJson['api_keys'];
    if (rawApiKeys is Map) {
      for (final MapEntry<Object?, Object?> entry in rawApiKeys.entries) {
        if (entry.key is String &&
            entry.value is String &&
            (entry.value as String).trim().isNotEmpty) {
          savedKeys.add(entry.key as String);
        }
      }
    }
    return _FreehandAuthState(
      hasChatGptLogin: hasChatGpt,
      savedKeyNames: savedKeys,
    );
  }

  static bool _isConnectionReady(
    Map<String, Object?> config,
    Map<String, String> environment,
    _FreehandAuthState authState,
  ) {
    final String provider =
        (config['provider'] as String?) ?? 'openai-responses';
    if (provider == 'copilot') {
      return (environment['COPILOT_GITHUB_TOKEN']?.trim().isNotEmpty ??
              false) ||
          (environment['GITHUB_TOKEN']?.trim().isNotEmpty ?? false);
    }
    final String mode = (config['auth'] as String?) ?? 'auto';
    if (mode == 'none') return true;
    if (mode == 'google') {
      if (environment['GOOGLE_APPLICATION_CREDENTIALS']?.trim().isNotEmpty ??
          false) {
        return true;
      }
      final String? home =
          environment['HOME'] ?? environment['USERPROFILE'] ?? homeDir();
      if (home != null && home.isNotEmpty) {
        final File adc = File(
          p.join(
            home,
            '.config',
            'gcloud',
            'application_default_credentials.json',
          ),
        );
        if (adc.existsSync()) return true;
      }
      return false;
    }
    final Object? rawGateway = config['gateway'];
    if (rawGateway is Map) {
      final String? gwEnv = rawGateway['api_key_env'] as String?;
      if (gwEnv == null || gwEnv.isEmpty) return true;
      return (environment[gwEnv]?.trim().isNotEmpty ?? false) ||
          authState.savedKeyNames.contains(gwEnv);
    }
    final String? apiBase =
        (config['api_base'] as String?) ?? _kProviderDefaultApiBases[provider];
    final bool officialOpenAi =
        provider == 'openai-responses' &&
        (apiBase ?? '').replaceFirst(RegExp(r'/+$'), '') ==
            _kProviderDefaultApiBases['openai-responses'];
    if (officialOpenAi && mode == 'chatgpt') {
      return authState.hasChatGptLogin;
    }
    if (officialOpenAi && mode == 'auto' && authState.hasChatGptLogin) {
      return true;
    }
    final String? keyEnv = _resolveKeyEnv(config);
    if (keyEnv == null || keyEnv.isEmpty) return false;
    return (environment[keyEnv]?.trim().isNotEmpty ?? false) ||
        authState.savedKeyNames.contains(keyEnv);
  }

  static String? _resolveKeyEnv(Map<String, Object?> config) {
    final Object? rawGateway = config['gateway'];
    if (rawGateway is Map) {
      final Object? gwEnv = rawGateway['api_key_env'];
      if (gwEnv is String && gwEnv.isNotEmpty) return gwEnv;
    }
    final Object? named = config['api_key_env'];
    if (named is String && named.isNotEmpty) return named;
    final String provider =
        (config['provider'] as String?) ?? 'openai-responses';
    final String? ownBase = _kProviderDefaultApiBases[provider];
    if (ownBase == null) return null;
    final String effectiveBase = ((config['api_base'] as String?) ?? ownBase)
        .replaceFirst(RegExp(r'/+$'), '');
    if (effectiveBase == ownBase) {
      return _kProviderDefaultKeyEnvs[provider];
    }
    return null;
  }

  static String _effectiveTargetProvider(
    Map<String, Object?> targetCfg,
    String model,
  ) {
    final Object? rawGateway = targetCfg['gateway'];
    if (rawGateway is Map && rawGateway['api_base'] is String) {
      return _gatewayProvider(model, Map<String, Object?>.from(rawGateway));
    }
    return (targetCfg['provider'] as String?) ?? 'openai-responses';
  }

  static String _gatewayProvider(String model, Map<String, Object?> gw) {
    final Object? rawRules = gw['model_providers'];
    if (rawRules is Map) {
      final Object? exact = rawRules[model];
      if (exact is String && exact.isNotEmpty) return exact;
      String? bestPrefix;
      String? bestProvider;
      for (final MapEntry<Object?, Object?> entry in rawRules.entries) {
        if (entry.key is! String || entry.value is! String) continue;
        final String pattern = entry.key as String;
        if (pattern.endsWith('*')) {
          final String prefix = pattern.substring(0, pattern.length - 1);
          if (model.startsWith(prefix) &&
              (bestPrefix == null || prefix.length > bestPrefix.length)) {
            bestPrefix = prefix;
            bestProvider = entry.value as String;
          }
        }
      }
      if (bestProvider != null) return bestProvider;
    }
    final String lower = model.toLowerCase();
    if (lower.contains('claude-')) return 'anthropic';
    final String plain = model.split('@').first;
    final String slug = plain.contains('/') ? plain.split('/').last : plain;
    if (lower.contains('gemini-') || _kGatewayChatFamily.hasMatch(slug)) {
      return 'openai-chat';
    }
    return 'openai-responses';
  }

  static Map<String, Object?> _gatewayRoute(
    String model,
    Map<String, Object?> gw,
  ) {
    final String provider = _gatewayProvider(model, gw);
    String base = (gw['api_base'] as String).replaceFirst(RegExp(r'/+$'), '');
    if (provider == 'anthropic') {
      final Object? anthropicBase = gw['anthropic_api_base'];
      if (anthropicBase is String && anthropicBase.isNotEmpty) {
        base = anthropicBase;
      } else if (base.endsWith('/v1')) {
        base = base.substring(0, base.length - 3);
      }
    }
    return <String, Object?>{
      'provider': provider,
      'api_base': base,
      'api_key_env': gw['api_key_env'],
      'auth': 'api_key',
      'accounts': gw['accounts'],
    };
  }

  static bool _hasNonEmptyTranscript(String freehandHome, String sessionId) {
    final File transcript = File(
      p.join(freehandHome, 'sessions', sessionId, 'transcript.json'),
    );
    if (!transcript.existsSync()) return false;
    try {
      final Object? decoded = jsonDecode(transcript.readAsStringSync());
      if (decoded is Map) {
        final Object? items = decoded['items'];
        return items is List && items.isNotEmpty;
      }
      if (decoded is List) return decoded.isNotEmpty;
    } on Object {
      return true;
    }
    return false;
  }

  static List<String>? _parseStringList(Object? value) {
    if (value is! List || value.isEmpty) return null;
    final List<String> out = <String>[];
    for (final Object? entry in value) {
      if (entry is! String || entry.trim().isEmpty) return null;
      out.add(entry.trim());
    }
    return _dedupeNonEmpty(out);
  }

  static String? _nativeOptionId(
    List<AcpConfigOption> options,
    String category,
    String fallbackId,
  ) {
    for (final AcpConfigOption option in options) {
      if (option.type == 'select' &&
          option.options.isNotEmpty &&
          option.category == category) {
        return option.id;
      }
    }
    for (final AcpConfigOption option in options) {
      if (option.type == 'select' &&
          option.options.isNotEmpty &&
          option.id == fallbackId) {
        return option.id;
      }
    }
    return null;
  }

  static Map<String, Object?>? _readSessionConfig(
    String freehandHome,
    String sessionId,
  ) {
    if (sessionId.isEmpty ||
        sessionId.contains('/') ||
        sessionId.contains('\\') ||
        sessionId == '.' ||
        sessionId == '..') {
      return null;
    }
    return _readJsonMap(
      p.join(freehandHome, 'sessions', sessionId, 'config.json'),
    );
  }

  static void _writeSessionConfigAtomically(
    String freehandHome,
    String sessionId,
    Map<String, Object?> config,
  ) {
    final String sessionDir = p.join(freehandHome, 'sessions', sessionId);
    final String targetPath = p.join(sessionDir, 'config.json');
    final int seq = ++_atomicCounter;
    final File tmpFile = File(
      p.join(sessionDir, '.config.json.$pid.$seq.tmp'),
    );
    const JsonEncoder encoder = JsonEncoder.withIndent(' ');
    tmpFile.writeAsStringSync('${encoder.convert(config)}\n');
    tmpFile.renameSync(targetPath);
  }

  static List<String>? _savedConnectionModels(
    String freehandHome,
    Map<String, Object?> sessionConfig,
  ) {
    final String? connectionId = sessionConfig['connection_id'] as String?;
    if (connectionId == null || connectionId.isEmpty) return null;
    final Map<String, Object?>? settings = _readJsonMap(
      p.join(freehandHome, 'config.json'),
    );
    final Object? rawConnections = settings?['connections'];
    if (rawConnections is! Map) return null;
    final Object? rawProfile = rawConnections[connectionId];
    if (rawProfile is! Map) return null;
    final List<String>? models = _parseStringList(rawProfile['models']);
    if (models == null || models.isEmpty) return null;
    final Object? rawProfileConfig = rawProfile['config'];
    if (rawProfileConfig is! Map) return null;
    final Map<String, Object?> profileConfig = Map<String, Object?>.from(
      rawProfileConfig,
    );
    if (jsonEncode(sessionConfig['gateway']) !=
        jsonEncode(profileConfig['gateway'])) {
      return null;
    }
    if (sessionConfig['gateway'] == null &&
        _connectionIdentity(sessionConfig) !=
            _connectionIdentity(profileConfig)) {
      return null;
    }
    return models;
  }

  static String _connectionIdentity(Map<String, Object?> cfg) {
    final String provider =
        (cfg['provider'] as String?) ?? 'openai-responses';
    final String defaultBase = _kProviderDefaultApiBases[provider] ?? '';
    final String apiBase = ((cfg['api_base'] as String?) ?? defaultBase)
        .replaceFirst(RegExp(r'/+$'), '');
    final String apiKeyEnv = _resolveKeyEnv(cfg) ?? '';
    String auth = (cfg['auth'] as String?) ?? 'auto';
    if (auth == 'auto' &&
        (provider != 'openai-responses' ||
            apiBase != _kProviderDefaultApiBases['openai-responses'])) {
      auth = 'api_key';
    }
    return '$provider|$apiBase|$apiKeyEnv|$auth';
  }

  static List<String> _cachedModelsFromDisk(String freehandHome) {
    final Map<String, Object?>? data = _readJsonMap(
      p.join(freehandHome, 'models.json'),
    );
    final Object? rawModels = data?['models'];
    if (rawModels is! Map) return const <String>[];
    return _dedupeNonEmpty(<String>[
      for (final Object? key in rawModels.keys)
        if (key is String) key,
    ]);
  }

  static _ParsedMetadata? _readMetadataFile(String path) {
    try {
      final File file = File(path);
      if (!file.existsSync()) return null;
      final DateTime modified = file.lastModifiedSync();
      final _ParsedMetadata? cached = _metadataCache[path];
      if (cached != null && cached.modifiedAt == modified) return cached;
      final Object? decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return null;
      final Map<String, Map<String, String>> efforts =
          <String, Map<String, String>>{};
      final Object? rawEfforts = decoded['efforts'];
      if (rawEfforts is Map) {
        for (final MapEntry<Object?, Object?> serviceEntry
            in rawEfforts.entries) {
          if (serviceEntry.key is! String || serviceEntry.value is! Map) {
            continue;
          }
          final Map<String, String> byModel = <String, String>{};
          for (final MapEntry<Object?, Object?> modelEntry
              in (serviceEntry.value as Map).entries) {
            if (modelEntry.key is String && modelEntry.value is String) {
              byModel[modelEntry.key as String] = modelEntry.value as String;
            }
          }
          if (byModel.isNotEmpty) {
            efforts[serviceEntry.key as String] = byModel;
          }
        }
      }
      final Map<String, int> contextWindows = <String, int>{};
      final Object? rawModels = decoded['models'];
      if (rawModels is Map) {
        for (final MapEntry<Object?, Object?> modelEntry in rawModels.entries) {
          if (modelEntry.key is! String || modelEntry.value is! Map) continue;
          final Object? window = (modelEntry.value as Map)['context_window'];
          if (window is int && window > 0) {
            contextWindows[modelEntry.key as String] = window;
          }
        }
      }
      final _ParsedMetadata parsed = _ParsedMetadata(
        modifiedAt: modified,
        efforts: efforts,
        contextWindows: contextWindows,
      );
      _metadataCache[path] = parsed;
      return parsed;
    } on Object {
      return null;
    }
  }

  static Map<String, Object?>? _readJsonMap(String path) {
    try {
      final File file = File(path);
      if (!file.existsSync()) return null;
      final Object? decoded = jsonDecode(file.readAsStringSync());
      return decoded is Map ? Map<String, Object?>.from(decoded) : null;
    } on Object {
      return null;
    }
  }

  static List<String> _dedupeNonEmpty(Iterable<String> items) {
    final Set<String> seen = <String>{};
    final List<String> out = <String>[];
    for (final String item in items) {
      final String trimmed = item.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) {
        out.add(trimmed);
      }
    }
    return out;
  }

  /// Parses `freehand models` stdout into deduplicated model slugs, stripping
  /// the optional `  (Display Name)` suffix printed when a model's display name
  /// differs from its slug.
  static List<String> parseModelsOutput(String stdout) {
    final List<String> parsed = <String>[];
    for (final String raw in stdout.split(RegExp(r'[\r\n]+'))) {
      final String line = raw.trim();
      if (line.isEmpty) continue;
      final int sep = line.indexOf('  (');
      final String slug = sep > 0 && line.endsWith(')')
          ? line.substring(0, sep).trim()
          : line;
      if (slug.isNotEmpty) parsed.add(slug);
    }
    return _dedupeNonEmpty(parsed);
  }

  /// Parses JSON emitted by [_kPythonConnectionsProbeScript].
  static List<FreehandConnectionCatalog>? parseConnectionsProbeOutput(
    String stdout,
  ) {
    try {
      final Object? decoded = jsonDecode(stdout);
      if (decoded is! Map) return null;
      final Object? rawConnections = decoded['connections'];
      if (rawConnections is! List) return null;
      final List<FreehandConnectionCatalog> out = <FreehandConnectionCatalog>[];
      for (final Object? entry in rawConnections) {
        if (entry is! Map) continue;
        final Object? id = entry['id'];
        final Object? name = entry['name'];
        final Object? rawModels = entry['models'];
        if (id is! String || id.isEmpty || rawModels is! List) continue;
        final List<String> models = _dedupeNonEmpty(<String>[
          for (final Object? m in rawModels)
            if (m is String) m,
        ]);
        if (models.isEmpty) continue;
        out.add(
          FreehandConnectionCatalog(
            id: id,
            name: name is String && name.trim().isNotEmpty ? name.trim() : id,
            defaultModel: entry['defaultModel'] is String
                ? (entry['defaultModel'] as String).trim()
                : null,
            models: models,
          ),
        );
      }
      return out;
    } on Object {
      return null;
    }
  }

  static Future<List<FreehandConnectionCatalog>?> _noConnectionsProbe(
    String executable,
    Map<String, String> environment, {
    String? includeConnectionId,
  }) async => null;

  static Future<List<FreehandConnectionCatalog>?> _defaultConnectionsProbe(
    String executable,
    Map<String, String> environment, {
    String? includeConnectionId,
  }) async {
    final String? interpreter = _resolveShebangInterpreter(
      executable,
      environment,
    );
    if (interpreter == null) return null;
    try {
      final ProcessResult result = await Process.run(
        interpreter,
        <String>['-c', _kPythonConnectionsProbeScript, ?includeConnectionId],
        environment: environment,
        includeParentEnvironment: false,
      ).timeout(const Duration(seconds: 15));
      if (result.exitCode != 0) return null;
      final String stdout = result.stdout is String
          ? result.stdout as String
          : '';
      return parseConnectionsProbeOutput(stdout);
    } on Object {
      return null;
    }
  }

  static Future<bool> _defaultSessionMover({
    required String executable,
    required Map<String, String> environment,
    required String sessionDir,
    required String cwd,
    required String connectionId,
    required String model,
    String? reasoningEffort,
  }) async {
    final String? interpreter = _resolveShebangInterpreter(
      executable,
      environment,
    );
    if (interpreter == null) return false;
    try {
      final ProcessResult result = await Process.run(
        interpreter,
        <String>[
          '-c',
          _kPythonMoveSessionScript,
          sessionDir,
          cwd,
          connectionId,
          model,
          reasoningEffort ?? '',
        ],
        environment: environment,
        includeParentEnvironment: false,
      ).timeout(const Duration(seconds: 15));
      return result.exitCode == 0;
    } on Object {
      return false;
    }
  }

  static Future<List<String>> _defaultModelsProbe(
    List<String> command,
    Map<String, String> environment,
  ) async {
    try {
      final ProcessResult result = await Process.run(
        command.first,
        command.sublist(1),
        environment: environment,
        includeParentEnvironment: false,
      ).timeout(const Duration(seconds: 15));
      if (result.exitCode != 0) return const <String>[];
      final String stdout = result.stdout is String
          ? result.stdout as String
          : '';
      return parseModelsOutput(stdout);
    } on Object {
      return const <String>[];
    }
  }

  static String? _resolveShebangInterpreter(
    String executable,
    Map<String, String> environment,
  ) {
    try {
      final String? resolvedScript = _resolveExecutableFile(
        executable,
        environment,
      );
      if (resolvedScript == null) return null;
      final File script = File(resolvedScript);
      final RandomAccessFile raf = script.openSync(mode: FileMode.read);
      final List<int> head;
      try {
        head = raf.readSync(512);
      } finally {
        raf.closeSync();
      }
      final String firstLine = utf8
          .decode(head, allowMalformed: true)
          .split(RegExp(r'[\r\n]'))
          .first
          .trim();
      if (!firstLine.startsWith('#!')) return null;
      final String interpreter = firstLine
          .substring(2)
          .trim()
          .split(RegExp(r'\s+'))
          .first;
      if (interpreter.isEmpty || !p.isAbsolute(interpreter)) return null;
      if (!p.basename(interpreter).toLowerCase().contains('python')) {
        return null;
      }
      return File(interpreter).existsSync() ? interpreter : null;
    } on Object {
      return null;
    }
  }

  /// Locates `freehand/model-metadata.json` beside the Python environment
  /// referenced by [executable]'s `#!` shebang, without executing Python.
  static String? _defaultMetadataPathResolver(
    String executable,
    Map<String, String> environment,
  ) {
    try {
      final String? interpreter = _resolveShebangInterpreter(
        executable,
        environment,
      );
      if (interpreter == null) return null;
      // Interpreter lives in <venv>/bin/python* or <venv>/Scripts/python*.
      final String venvRoot = p.dirname(p.dirname(interpreter));
      final Directory libDir = Directory(p.join(venvRoot, 'lib'));
      if (libDir.existsSync()) {
        for (final FileSystemEntity entry in libDir.listSync()) {
          if (entry is! Directory) continue;
          final String candidate = p.join(
            entry.path,
            'site-packages',
            'freehand',
            'model-metadata.json',
          );
          if (File(candidate).existsSync()) return candidate;
        }
      }
      final String windowsCandidate = p.join(
        venvRoot,
        'Lib',
        'site-packages',
        'freehand',
        'model-metadata.json',
      );
      if (File(windowsCandidate).existsSync()) return windowsCandidate;
    } on Object {
      // Non-Python wrapper, frozen binary, or unreadable script: fall back.
    }
    return null;
  }

  static String? _resolveExecutableFile(
    String executable,
    Map<String, String> environment,
  ) {
    if (p.isAbsolute(executable)) {
      return File(executable).existsSync() ? executable : null;
    }
    final String? pathEnv = environment['PATH'];
    if (pathEnv == null || pathEnv.isEmpty) return null;
    final String sep = Platform.isWindows ? ';' : ':';
    for (final String dir in pathEnv.split(sep)) {
      if (dir.isEmpty) continue;
      final String candidate = p.join(dir, executable);
      if (File(candidate).existsSync()) return candidate;
    }
    return null;
  }
}
