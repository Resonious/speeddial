/// Freehand ACP transport wrapper that adds live model and reasoning-effort
/// selection on top of `freehand acp`.
///
/// Freehand's ACP server currently omits `configOptions` and
/// `session/set_config_option`, while persisting each session's model and
/// reasoning effort in `$FREEHAND_HOME/sessions/<sessionId>/config.json` and
/// reloading that configuration on `session/load`. This client synthesizes
/// standard ACP `model` and `thought_level` config options from the session
/// config, Freehand's model list, and its bundled/synced effort metadata, and
/// applies changes by atomically updating `config.json` and silently reloading
/// the session in place (suppressing `session/load` history replay).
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

/// Probes selectable Freehand model ids for the given command/environment.
/// Tests inject stubs so unit tests never spawn `freehand models` or touch the
/// network.
typedef FreehandModelsProbe =
    Future<List<String>> Function(
      List<String> command,
      Map<String, String> environment,
    );

/// Resolves Freehand's bundled `model-metadata.json` path for [executable], or
/// null when unavailable. Tests inject stubs to avoid scanning the host venv.
typedef FreehandMetadataPathResolver =
    String? Function(String executable, Map<String, String> environment);

class _CachedModelList {
  const _CachedModelList(this.fetchedAt, this.models);

  final DateTime fetchedAt;
  final List<String> models;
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
}

/// Client for Freehand over `freehand acp`, enriching ACP with live model and
/// reasoning-effort config options.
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
    FreehandMetadataPathResolver? metadataPathResolver,
  }) : _executable = command.isNotEmpty ? command.first : 'freehand',
       _environment = Map<String, String>.unmodifiable(<String, String>{
         ...Platform.environment,
         ...?environment,
       }),
       _modelsProbe = modelsProbe ?? _defaultModelsProbe,
       _metadataPathResolver =
           metadataPathResolver ?? _defaultMetadataPathResolver;

  static const Duration _modelCacheTtl = Duration(minutes: 5);
  static final Map<String, _CachedModelList> _modelCache =
      <String, _CachedModelList>{};
  static final Map<String, _ParsedMetadata> _metadataCache =
      <String, _ParsedMetadata>{};
  static int _atomicCounter = 0;

  /// Clears cached model lists (for example after daemon environment changes).
  static void clearCaches() {
    _modelCache.clear();
  }

  final AgentClient _acp;
  final String _executable;
  final Map<String, String> _environment;
  final FreehandModelsProbe _modelsProbe;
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
      if (configId == 'model') {
        _applyModelChange(freehandHome, config, value);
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

      _writeSessionConfigAtomically(freehandHome, sessionId, config);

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
    final Future<void> previous = _configQueues[sessionId] ?? Future<void>.value();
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
    state.nativeModelConfigId = _nativeOptionId(nativeOptions, 'model', 'model');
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

    final List<AcpConfigOption> merged = List<AcpConfigOption>.of(nativeOptions);

    if (state.nativeModelConfigId == null) {
      final String currentModel = (config['model'] as String?)?.trim() ?? '';
      final List<String> models = await _modelsForSession(
        freehandHome,
        config,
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
    Map<String, Object?> config,
    _SessionReloadState state,
  ) async {
    final List<String>? saved = _savedConnectionModels(freehandHome, config);
    if (saved != null && saved.isNotEmpty) {
      state.knownModels = saved;
      return saved;
    }

    final String cacheKey = _modelCacheKey(freehandHome, config);
    final _CachedModelList? cached = _modelCache[cacheKey];
    if (cached != null &&
        DateTime.now().difference(cached.fetchedAt) < _modelCacheTtl) {
      state.knownModels = cached.models;
      return cached.models;
    }

    final List<String> command = _modelsCommandFor(freehandHome, config);
    List<String> probed;
    try {
      probed = await _modelsProbe(command, _environment);
    } on Object {
      probed = const <String>[];
    }
    if (probed.isNotEmpty) {
      final List<String> normalized = _dedupeNonEmpty(probed);
      _modelCache[cacheKey] = _CachedModelList(DateTime.now(), normalized);
      state.knownModels = normalized;
      return normalized;
    }

    if (state.knownModels.isNotEmpty) return state.knownModels;

    // Offline fallback: cached models in $FREEHAND_HOME/models.json.
    final List<String> fallback = _cachedModelsFromDisk(freehandHome);
    if (fallback.isNotEmpty) {
      state.knownModels = fallback;
      return fallback;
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

  String _modelCacheKey(String freehandHome, Map<String, Object?> config) {
    return jsonEncode(<Object?>[
      _executable,
      freehandHome,
      config['provider'] ?? 'openai-responses',
      config['api_base'] ?? '',
      config['api_key_env'] ?? '',
      config['auth'] ?? 'auto',
      config['gateway'],
    ]);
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
    return _readJsonMap(p.join(freehandHome, 'sessions', sessionId, 'config.json'));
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
    final Object? rawModels = rawProfile['models'];
    if (rawModels is! List || rawModels.isEmpty) return null;
    final List<String> models = <String>[];
    for (final Object? entry in rawModels) {
      if (entry is! String || entry.isEmpty) return null;
      models.add(entry);
    }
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
    return _dedupeNonEmpty(models);
  }

  static String _connectionIdentity(Map<String, Object?> cfg) {
    final String provider =
        (cfg['provider'] as String?) ?? 'openai-responses';
    final String apiBase = ((cfg['api_base'] as String?) ?? '').replaceFirst(
      RegExp(r'/+$'),
      '',
    );
    final String apiKeyEnv = (cfg['api_key_env'] as String?) ?? '';
    final String auth = (cfg['auth'] as String?) ?? 'auto';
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

  /// Locates `freehand/model-metadata.json` beside the Python environment
  /// referenced by [executable]'s `#!` shebang, without executing Python.
  static String? _defaultMetadataPathResolver(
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
