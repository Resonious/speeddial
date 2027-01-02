/// Provider registry: built-in agent CLIs plus user-configured additions.
///
/// Built-in providers:
///   * `omp`    → `omp acp` (ACP)
///   * `claude` → `npx -y @agentclientprotocol/claude-agent-acp` (ACP)
///   * `codex`  → `codex app-server --stdio` (Codex app-server)
///   * `ante`   → `ante serve --stdio` (Ante)
///   * `goose`  → `goose acp` (ACP)
///   * `antigravity` → `agy acp` (ACP)
///   * `freehand` → `freehand acp` (ACP)
///
/// `~/.speeddial/config.json` may add or override providers under the
/// `providers` key:
///
/// ```json
/// {"providers": {"<id>": {"name": "...", "command": ["...", ...],
///   "protocol": "acp"|"codex"|"ante", "models": ["model-id", ...],
///   "modelsCommand": ["...", ...], "catalogCommand": ["...", ...]}}}
/// ```
///
/// Selectable models surface on `ProviderInfo.models`:
///   * `models` — static ids; when non-empty they are used as-is and no
///     probe runs. Omitted on an override inherits the previous entry's list.
///   * `modelsCommand` — argv whose stdout is the `omp models --json` shape
///     (`{"models": [{"selector"|"id": ...}]}`); probed lazily on the first
///     `list()` and cached for the daemon's lifetime. Omitted on an override
///     inherits the previous entry's command; an explicit `[]` disables
///     probing. The built-in `omp` provider probes `omp models --json`.
///
/// A provider is `available` when its executable is an absolute path that
/// exists, or resolves via `PATH` or `~/.local/bin`. Unavailable providers are
/// never probed.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../executable_lookup.dart';
import '../freehand/freehand_client.dart';
import '../paths.dart';
import 'claude_instructions.dart';

/// Runs a provider's model-listing command and returns the parsed ids.
///
/// Implementations receive the full `modelsCommand` argv. The default runs
/// the process with a timeout and parses the `omp models --json` output;
/// tests inject stubs. A throwing probe degrades to an empty list.
typedef ModelsProbe = Future<List<String>> Function(List<String> command);

/// Runs an Ante-style `catalog` command and returns `provider/model` ids
/// qualified by their upstream provider. Tests inject stubs; a throwing
/// probe degrades to an empty list.
typedef CatalogProbe = Future<List<String>> Function(List<String> command);
typedef ProviderEnvironmentProvider = Map<String, String> Function();

/// Wire protocol spoken by a provider process.
enum ProviderProtocol { acp, codex, ante }

/// Auth material discovered in the Ante home for catalog filtering, plus
/// the per-provider default models chosen in Ante settings (used to order
/// each provider's models: clients present the provider choice and take
/// its first entry).
typedef _AnteAuthState = ({
  Set<String> settingsProviders,
  Set<String> storedKeys,
  Set<String> storedSecrets,
  Set<String> oauthPresets,
  Map<String, String> providerModels,
});

/// How to spawn one provider's agent, and how to list its models.
class ProviderSpec {
  const ProviderSpec({
    required this.id,
    required this.name,
    required this.command,
    this.yoloCommand,
    this.systemPromptAppend,
    this.protocol = ProviderProtocol.acp,
    this.models = const <String>[],
    this.modelsCommand,
    this.catalogCommand,
  });

  /// Provider id ("omp", "claude", "codex", "ante", "goose", "antigravity", "freehand", or a custom id).
  final String id;

  /// Display name.
  final String name;

  /// Executable plus arguments for the provider subprocess.
  final List<String> command;

  /// Native no-prompt launch command, when this built-in harness exposes one.
  ///
  /// Custom providers deliberately leave this null: ACP has no standard way
  /// to select a permission policy, so the engine's request handler remains
  /// their provider-neutral yolo fallback.
  final List<String>? yoloCommand;

  /// Guidance appended to the native Claude Code prompt through ACP metadata.
  /// Null for providers without support for that adapter extension.
  final String? systemPromptAppend;

  /// The subprocess command for a session with the requested permission mode.
  List<String> commandFor({required bool yolo}) =>
      yolo ? yoloCommand ?? command : command;

  /// Session protocol spoken over the provider process's stdio.
  final ProviderProtocol protocol;

  /// Static selectable model ids. When non-empty, no probe runs.
  final List<String> models;

  /// Argv of a command printing `{"models": [{"selector"|"id": ...}]}` on
  /// stdout, or null when the provider has no machine-readable model list.
  final List<String>? modelsCommand;

  /// Ante's provider catalog command. Null for non-Ante providers.
  final List<String>? catalogCommand;
}

/// Registry of providers known to the daemon.
///
/// The registry is immutable after construction: [configOverrides] (or the
/// on-disk config file when null) is merged over the built-ins once, and the
/// built-ins can be overridden by a user entry with the same id. Model probe
/// results are cached until the managed environment changes; failed probes
/// are retried on the next [list] call.
class ProviderRegistry {
  ProviderRegistry({
    Map<String, Object?>? configOverrides,
    ModelsProbe? modelsProbe,
    CatalogProbe? catalogProbe,
    CatalogProbe? freehandCatalogProbe,
    Map<String, String>? environment,
    ProviderEnvironmentProvider? environmentProvider,
  }) : _environmentOverride = environment,
       _environmentProvider = environmentProvider,
       _modelsProbe =
           modelsProbe ??
           ((List<String> command) => _runModelsCommand(
             command,
             _effectiveEnvironment(environment, environmentProvider),
           )),
       // `environment` overrides the process environment for catalog auth
       // filtering (tests); null means the daemon's own environment.
       _catalogProbe =
           catalogProbe ??
           ((List<String> command) => _runCatalogCommand(
             command,
             _effectiveEnvironment(environment, environmentProvider),
           )),
       _freehandCatalogProbe =
           freehandCatalogProbe ??
           ((List<String> _) async => FreehandClient.localCatalogModels(
             _effectiveEnvironment(environment, environmentProvider),
           )) {
    _providers = <String, ProviderSpec>{
      'omp': const ProviderSpec(
        id: 'omp',
        name: 'OMP',
        command: <String>['omp', 'acp'],
        yoloCommand: <String>['omp', '--approval-mode=yolo', 'acp'],
        modelsCommand: <String>['omp', 'models', '--json'],
      ),
      'claude': const ProviderSpec(
        id: 'claude',
        name: 'Claude Code',
        command: <String>['npx', '-y', '@agentclientprotocol/claude-agent-acp'],
        systemPromptAppend: claudeSystemPromptAppend,
      ),
      'codex': const ProviderSpec(
        id: 'codex',
        name: 'Codex',
        command: <String>['codex', 'app-server', '--stdio'],
        protocol: ProviderProtocol.codex,
      ),
      'ante': const ProviderSpec(
        id: 'ante',
        name: 'Ante',
        command: <String>['ante', 'serve', '--stdio'],
        protocol: ProviderProtocol.ante,
        catalogCommand: <String>['ante', 'catalog'],
      ),
      // Goose has no machine-readable model list or launch-time permission
      // flag; yolo sessions rely on the engine's auto-approving handler.
      'goose': const ProviderSpec(
        id: 'goose',
        name: 'Goose',
        command: <String>['goose', 'acp'],
      ),
      'antigravity': const ProviderSpec(
        id: 'antigravity',
        name: 'Google Antigravity',
        command: <String>['agy', 'acp'],
      ),
      'freehand': const ProviderSpec(
        id: 'freehand',
        name: 'Freehand',
        command: <String>['freehand', 'acp'],
      ),
    };
    _applyConfig(configOverrides ?? _readConfigFile());
  }

  late final Map<String, ProviderSpec> _providers;
  final Map<String, String>? _environmentOverride;
  final ProviderEnvironmentProvider? _environmentProvider;
  final ModelsProbe _modelsProbe;
  final CatalogProbe _catalogProbe;
  final CatalogProbe _freehandCatalogProbe;

  /// Successful probe results by provider id.
  final Map<String, List<String>> _probedModels = <String, List<String>>{};

  /// In-flight probes by provider id, so concurrent [list] calls share one.
  final Map<String, Future<List<String>>> _probesInFlight =
      <String, Future<List<String>>>{};
  int _environmentRevision = 0;

  /// Clears environment-sensitive model/catalog results after a settings edit.
  void environmentChanged() {
    _environmentRevision++;
    _probedModels.clear();
    _probesInFlight.clear();
    FreehandClient.clearCaches();
  }

  /// Path of the user config file (`~/.speeddial/config.json`).
  static String configFilePath() {
    final home = homeDir();
    if (home == null) return '.speeddial/config.json';
    return p.join(home, '.speeddial', 'config.json');
  }

  /// All providers (built-ins plus user additions), with live availability
  /// and selectable models (static or probed).
  ///
  /// Probes run concurrently: they spawn agent CLIs, so a serial loop would
  /// make one slow probe hold up every later provider in the list.
  Future<List<ProviderInfo>> list() async {
    final List<ProviderSpec> specs = _providers.values.toList(growable: false);
    final List<List<String>> models = await Future.wait(<Future<List<String>>>[
      for (final ProviderSpec spec in specs) _modelsFor(spec),
    ]);
    return <ProviderInfo>[
      for (int i = 0; i < specs.length; i++)
        ProviderInfo(
          id: specs[i].id,
          name: specs[i].name,
          available: isAvailable(specs[i].id),
          command: specs[i].command.join(' '),
          models: models[i],
          protocol: specs[i].protocol.name,
          sandboxModes: specs[i].protocol == ProviderProtocol.codex
              ? const <SessionSandboxMode>[
                  SessionSandboxMode.workspaceWrite,
                  SessionSandboxMode.unrestricted,
                ]
              : const <SessionSandboxMode>[],
        ),
    ];
  }

  /// The provider spec, or null for an unknown id.
  ProviderSpec? byId(String id) => _providers[id];

  /// Whether the provider's executable can be launched on this host:
  /// an absolute command that exists, or an executable found on `PATH` or in
  /// `~/.local/bin`.
  bool isAvailable(String id) {
    final spec = _providers[id];
    return spec != null &&
        isExecutableResolvable(spec.command.first, _environment());
  }

  /// Resolves the executable of [command] against the daemon's effective
  /// environment (`PATH` plus `~/.local/bin`), returning a command whose first
  /// element is the resolved path when found.
  List<String> resolveCommand(List<String> command) {
    if (command.isEmpty) return command;
    final String? resolved = resolveExecutable(command.first, _environment());
    if (resolved == null || resolved == command.first) return command;
    return <String>[resolved, ...command.skip(1)];
  }

  Map<String, String> _environment() =>
      _effectiveEnvironment(_environmentOverride, _environmentProvider);

  /// The selectable models for [spec]: the static list when configured,
  /// otherwise a cached or fresh probe of [ProviderSpec.modelsCommand] (or,
  /// for Ante, [ProviderSpec.catalogCommand]). Unavailable providers and
  /// probe failures yield an empty list.
  Future<List<String>> _modelsFor(ProviderSpec spec) {
    if (spec.models.isNotEmpty) return Future<List<String>>.value(spec.models);
    final cached = _probedModels[spec.id];
    if (cached != null) return Future<List<String>>.value(cached);
    final bool hasModelsCommand =
        spec.modelsCommand != null && spec.modelsCommand!.isNotEmpty;
    final bool hasCatalogCommand =
        spec.catalogCommand != null && spec.catalogCommand!.isNotEmpty;
    if (!hasModelsCommand && !hasCatalogCommand) {
      if (spec.id == 'freehand' && isAvailable(spec.id)) {
        // Freehand's local catalog reads `$FREEHAND_HOME/config.json` and
        // `auth.json` directly (zero network/subprocesses), so it always
        // reflects newly configured Freehand connections without caching.
        return () async {
          try {
            return await _freehandCatalogProbe(spec.command);
          } on Object {
            return const <String>[];
          }
        }();
      }
      return Future<List<String>>.value(const <String>[]);
    }
    if (!isAvailable(spec.id)) {
      return Future<List<String>>.value(const <String>[]);
    }
    final List<String> command = hasModelsCommand
        ? spec.modelsCommand!
        : spec.catalogCommand!;
    final inFlight = _probesInFlight[spec.id];
    if (inFlight != null) return inFlight;
    final int environmentRevision = _environmentRevision;
    final future = () async {
      List<String> models;
      try {
        models = hasModelsCommand
            ? await _modelsProbe(command)
            : await _catalogProbe(command);
      } on Object {
        models = const <String>[];
      }
      // Only successes are cached: a transient failure (e.g. the tool was
      // briefly missing) recovers on the next list() call.
      if (models.isNotEmpty && environmentRevision == _environmentRevision) {
        _probedModels[spec.id] = models;
      }
      return models;
    }();
    _probesInFlight[spec.id] = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_probesInFlight[spec.id], future)) {
          _probesInFlight.remove(spec.id);
        }
      }),
    );
    return future;
  }

  /// Default [ModelsProbe]: runs the command and parses the
  /// `omp models --json` output shape. Never throws: any failure (spawn,
  /// timeout, non-zero exit, malformed JSON) yields an empty list.
  static Future<List<String>> _runModelsCommand(
    List<String> command,
    Map<String, String> environment,
  ) async {
    try {
      final String executable =
          resolveExecutable(command.first, environment) ?? command.first;
      final result = await Process.run(
        executable,
        command.sublist(1),
        environment: environment,
        includeParentEnvironment: false,
      ).timeout(const Duration(seconds: 5));
      if (result.exitCode != 0) return const <String>[];
      final decoded = jsonDecode(result.stdout as String);
      if (decoded is! Map) return const <String>[];
      final rawModels = decoded['models'];
      if (rawModels is! List) return const <String>[];
      final seen = <String>{};
      final models = <String>[];
      for (final entry in rawModels) {
        if (entry is! Map) continue;
        final id = entry['selector'] ?? entry['id'];
        if (id is String && id.isNotEmpty && seen.add(id)) models.add(id);
      }
      return models;
    } on Object {
      return const <String>[];
    }
  }

  /// Default [CatalogProbe]: runs the command, parses the `ante catalog`
  /// shape into provider-qualified model ids (ambiguous bare ids collide
  /// across upstream providers), and drops providers the user cannot
  /// actually run — see [_usableAnteProviderIds]. Never throws.
  static Future<List<String>> _runCatalogCommand(
    List<String> command,
    Map<String, String> environment,
  ) async {
    try {
      final String executable =
          resolveExecutable(command.first, environment) ?? command.first;
      final result = await Process.run(
        executable,
        command.sublist(1),
        environment: environment,
        includeParentEnvironment: false,
      ).timeout(const Duration(seconds: 5));
      if (result.exitCode != 0) return const <String>[];
      final decoded = jsonDecode(result.stdout as String);
      if (decoded is! Map) return const <String>[];
      final rawProviders = decoded['providers'];
      if (rawProviders is! List) return const <String>[];
      final Map<String, String> env = environment;
      final _AnteAuthState authState = _readAnteAuthState(env);
      final seen = <String>{};
      final models = <String>[];
      for (final rawProvider in rawProviders) {
        if (rawProvider is! Map) continue;
        final providerId = rawProvider['id'];
        if (providerId is! String || providerId.isEmpty) continue;
        if (!_anteProviderUsable(rawProvider, providerId, env, authState)) {
          continue;
        }
        final rawModels = rawProvider['preferred_models'];
        if (rawModels is! List) continue;
        // The settings-chosen model for this provider sorts first: clients
        // present the provider choice and take each provider's first entry
        // as its default.
        final String? defaultModel = authState.providerModels[providerId];
        final List<String> ids = <String>[
          for (final rawModel in rawModels)
            if (rawModel is Map &&
                rawModel['id'] is String &&
                (rawModel['id'] as String).isNotEmpty)
              rawModel['id'] as String,
        ];
        if (defaultModel != null && ids.remove(defaultModel)) {
          ids.insert(0, defaultModel);
        }
        for (final String modelId in ids) {
          if (seen.add('$providerId/$modelId')) {
            models.add('$providerId/$modelId');
          }
        }
      }
      return models;
    } on Object {
      return const <String>[];
    }
  }

  static Map<String, String> _effectiveEnvironment(
    Map<String, String>? override,
    ProviderEnvironmentProvider? provider,
  ) {
    if (override != null) return override;
    return <String, String>{...Platform.environment, ...?provider?.call()};
  }

  /// Auth material found in the Ante home (`ANTE_HOME` or `~/.ante`):
  /// providers named by settings (`provider` plus the `provider_model`
  /// keys — providers the user has actually chosen), and stored credentials.
  /// Ante 0.3 keeps those in `auth/credentials/`: `secret/<name>.json`,
  /// `oauth/<profile>.json` and `oauth/<profile>/<label>.json`. Older homes,
  /// and 0.3 homes before their first credential lookup migrates them, keep
  /// `auth/api_keys.json` and `auth/<preset>.json`, so both layouts count.
  /// Reading the home is best-effort: any failure just yields fewer usable
  /// providers, never a probe crash.
  static _AnteAuthState _readAnteAuthState(Map<String, String> env) {
    final Set<String> settingsProviders = <String>{};
    final Set<String> storedKeys = <String>{};
    final Set<String> storedSecrets = <String>{};
    final Set<String> oauthPresets = <String>{};
    final Map<String, String> providerModels = <String, String>{};
    final String? home = switch (env['ANTE_HOME']) {
      final String v when v.isNotEmpty => v,
      _ => switch (env['HOME'] ?? env['USERPROFILE']) {
        final String v when v.isNotEmpty => p.join(v, '.ante'),
        _ => null,
      },
    };
    if (home == null) {
      return (
        settingsProviders: settingsProviders,
        storedKeys: storedKeys,
        storedSecrets: storedSecrets,
        oauthPresets: oauthPresets,
        providerModels: providerModels,
      );
    }
    try {
      final File settingsFile = File(p.join(home, 'settings.json'));
      if (settingsFile.existsSync()) {
        final Object? decoded = jsonDecode(settingsFile.readAsStringSync());
        if (decoded is Map) {
          final Object? provider = decoded['provider'];
          if (provider is String && provider.isNotEmpty) {
            settingsProviders.add(provider);
          }
          final Object? providerModel = decoded['provider_model'];
          if (providerModel is Map) {
            for (final MapEntry<Object?, Object?> entry
                in providerModel.entries) {
              if (entry.key is String &&
                  (entry.key as String).isNotEmpty &&
                  entry.value is String &&
                  (entry.value as String).isNotEmpty) {
                settingsProviders.add(entry.key as String);
                providerModels[entry.key as String] = entry.value as String;
              }
            }
          }
          // The global settings default is that provider's default model.
          final Object? settingsModel = decoded['model'];
          if (provider is String &&
              provider.isNotEmpty &&
              settingsModel is String &&
              settingsModel.isNotEmpty) {
            providerModels.putIfAbsent(provider, () => settingsModel);
          }
        }
      }
    } on Object {
      // Malformed settings: filter by auth state alone.
    }
    try {
      final File keysFile = File(p.join(home, 'auth', 'api_keys.json'));
      if (keysFile.existsSync()) {
        final Object? decoded = jsonDecode(keysFile.readAsStringSync());
        if (decoded is Map) {
          storedKeys.addAll(decoded.keys.whereType<String>());
        }
      }
    } on Object {
      // Malformed api_keys.json: env vars still count.
    }
    try {
      final Directory authDir = Directory(p.join(home, 'auth'));
      if (authDir.existsSync()) {
        for (final FileSystemEntity entry in authDir.listSync()) {
          final String name = p.basename(entry.path);
          if (name.endsWith('.json') && name != 'api_keys.json') {
            oauthPresets.add(name.substring(0, name.length - 5));
          }
        }
      }
    } on Object {
      // Unreadable auth dir: OAuth presets are simply not usable.
    }
    final String credentialsPath = p.join(home, 'auth', 'credentials');
    try {
      final Directory secretDir = Directory(p.join(credentialsPath, 'secret'));
      if (secretDir.existsSync()) {
        storedSecrets.addAll(_jsonFileNames(secretDir));
      }
    } on Object {
      // Unreadable secret store: env vars still count.
    }
    try {
      final Directory oauthDir = Directory(p.join(credentialsPath, 'oauth'));
      if (oauthDir.existsSync()) {
        oauthPresets.addAll(_jsonFileNames(oauthDir));
        for (final Directory profile
            in oauthDir.listSync().whereType<Directory>()) {
          final String name = p.basename(profile.path);
          final List<String> labels = _jsonFileNames(profile);
          // A bare `oauth:<profile>` reference covers its labelled accounts.
          if (labels.isNotEmpty) oauthPresets.add(name);
          oauthPresets.addAll(labels.map((String label) => '$name/$label'));
        }
      }
    } on Object {
      // Unreadable OAuth store: its sign-ins are simply not usable.
    }
    return (
      settingsProviders: settingsProviders,
      storedKeys: storedKeys,
      storedSecrets: storedSecrets,
      oauthPresets: oauthPresets,
      providerModels: providerModels,
    );
  }

  static List<String> _jsonFileNames(Directory directory) => <String>[
    for (final File file in directory.listSync().whereType<File>())
      if (p.extension(file.path) == '.json')
        p.basenameWithoutExtension(file.path),
  ];

  /// Whether a catalog provider entry can actually run: providers with no
  /// credential or auth descriptor are always usable; Ante 0.3 `credential`
  /// references resolve as in [_anteCredentialUsable]; older `env_key` auth
  /// needs the variable in the process environment or stored in
  /// `auth/api_keys.json`; `oauth_preset` auth needs a token file under
  /// `auth/`; settings-listed providers are always kept.
  /// Shared availability policy for creation and active-session model pickers.
  static List<Map<String, Object?>> usableAnteCatalogProviders(
    List<Object?> providers,
    Map<String, String> environment,
  ) {
    final auth = _readAnteAuthState(environment);
    return [
      for (final entry in providers)
        if (entry is Map &&
            entry['id'] is String &&
            (entry['id'] as String).isNotEmpty &&
            _anteProviderUsable(
              entry,
              entry['id'] as String,
              environment,
              auth,
            ))
          Map<String, Object?>.from(entry),
    ];
  }

  static bool _anteProviderUsable(
    Map<Object?, Object?> rawProvider,
    String providerId,
    Map<String, String> env,
    _AnteAuthState authState,
  ) {
    if (authState.settingsProviders.contains(providerId)) return true;
    final Object? credential = rawProvider['credential'];
    if (credential is String) {
      return _anteCredentialUsable(credential, env, authState);
    }
    if (credential is List) {
      return credential.whereType<String>().any(
        (String reference) => _anteCredentialUsable(reference, env, authState),
      );
    }
    final Object? auth = rawProvider['auth'];
    if (auth is! Map) return true;
    for (final Object? shape in auth.values) {
      if (shape is! Map) continue;
      final Object? envKey = shape['env_key'];
      if (envKey is String &&
          envKey.isNotEmpty &&
          (env.containsKey(envKey) || authState.storedKeys.contains(envKey))) {
        return true;
      }
      final Object? preset = shape['oauth_preset'];
      if (preset is String &&
          preset.isNotEmpty &&
          authState.oauthPresets.contains(preset)) {
        return true;
      }
    }
    return false;
  }

  /// Whether one `scheme:name` reference resolves. `env:` also accepts keys
  /// still in the pre-0.3 `auth/api_keys.json`. A `helper:` runs a command the
  /// user configured, which cannot be checked without running it, so it counts.
  static bool _anteCredentialUsable(
    String reference,
    Map<String, String> env,
    _AnteAuthState authState,
  ) {
    final int separator = reference.indexOf(':');
    if (separator < 0) return false;
    final String name = reference.substring(separator + 1);
    return switch (reference.substring(0, separator)) {
      'env' => env.containsKey(name) || authState.storedKeys.contains(name),
      'secret' => authState.storedSecrets.contains(name),
      'oauth' => authState.oauthPresets.contains(name),
      'helper' => true,
      _ => false,
    };
  }

  /// Loads `~/.speeddial/config.json`; a missing or malformed file yields
  /// null (user config must never crash the daemon).
  Map<String, Object?>? _readConfigFile() {
    final file = File(configFilePath());
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is Map) return Map<String, Object?>.from(decoded);
    } on Object {
      // Malformed config: ignore.
    }
    return null;
  }

  /// Merges the `providers` map of [config] over the built-ins.
  /// Entries with a missing name/command or non-string command items are
  /// skipped defensively; malformed `models`/`modelsCommand` fields are
  /// ignored without dropping the provider.
  void _applyConfig(Map<String, Object?>? config) {
    if (config == null) return;
    final rawProviders = config['providers'];
    if (rawProviders is! Map) return;
    for (final entry in rawProviders.entries) {
      final id = entry.key;
      if (id is! String || entry.value is! Map) continue;
      final specMap = Map<String, Object?>.from(entry.value as Map);
      final name = specMap['name'];
      final rawCommand = specMap['command'];
      if (name is! String ||
          rawCommand is! List ||
          rawCommand.isEmpty ||
          rawCommand.any((c) => c is! String)) {
        continue;
      }
      final previous = _providers[id];
      _providers[id] = ProviderSpec(
        id: id,
        name: name,
        command: rawCommand.cast<String>(),
        systemPromptAppend: previous?.systemPromptAppend,
        protocol: switch (specMap['protocol']) {
          'ante' => ProviderProtocol.ante,
          'codex' => ProviderProtocol.codex,
          'acp' => ProviderProtocol.acp,
          _ => ProviderProtocol.acp,
        },
        models:
            _stringList(specMap['models']) ??
            previous?.models ??
            const <String>[],
        modelsCommand: specMap.containsKey('modelsCommand')
            ? _stringList(specMap['modelsCommand'])
            : previous?.modelsCommand,
        catalogCommand: specMap.containsKey('catalogCommand')
            ? _stringList(specMap['catalogCommand'])
            : previous?.catalogCommand,
      );
    }
  }

  /// [value] as a list of strings, or null when absent or malformed. An
  /// empty list is preserved: for `modelsCommand` it disables probing.
  static List<String>? _stringList(Object? value) {
    if (value == null) return null;
    if (value is! List || value.any((e) => e is! String)) return null;
    return value.cast<String>();
  }
}
