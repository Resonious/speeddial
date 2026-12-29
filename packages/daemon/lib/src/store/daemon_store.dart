/// SQLite persistence for the daemon: projects, sessions, and per-session
/// event logs.
///
/// The database is opened in WAL mode with foreign keys enforced. Timestamps
/// are stored as unix-microsecond INTEGERs (deterministically sortable); the
/// wire-facing models still carry ISO-8601 UTC [DateTime]s.
///
/// Map:
///   * `projects`       id TEXT PK, name, path TEXT UNIQUE, added_at,
///                      last_active_at
///   * `sessions`       id PK, project_id FK→projects, provider_id, title,
///                      status, mode, model NULL, models TEXT JSON-array
///                      (default '[]'), cwd, base_branch NULL,
///                      acp_session_id NULL (legacy column for provider-side resume id),
///                      ante_provider NULL (pinned upstream),
///                      ante_provider_session_id NULL (legacy fork provider lookup),
///                      fork_context_seq NULL (copied history to inject into
///                      the fork's first provider turn), thinking_level NULL,
///                      thinking_levels TEXT JSON-array (default '[]'),
///                      sandbox_mode TEXT NULL, yolo INT (auto-approve
///                      permissions), short_prompt INT (Ante compact prompt
///                      set), completion_revision INT, done INT,
///                      archived INT, created_at,
///                      last_activity_at, updated_at
///   * `session_events` session_id FK→sessions ON DELETE CASCADE, seq,
///                      timestamp, json, PK (session_id, seq)
///   * `attachments`    id PK, session_id FK→sessions ON DELETE CASCADE,
///                      name, mime_type, size, data, path NULL (file-backed
///                      attachments keep an empty `data` and their bytes in
///                      [DaemonStore.filesPath])
///   * `daemon_environment` name TEXT PK, value TEXT; values are write-only
///                          over the public daemon API
///   * `session_pull_requests` session_id FK→sessions ON DELETE CASCADE, url,
///                          claimed_at; PK (session_id, url). Pull requests a
///                          session opened itself (see [createdPullRequestUrl])
///   * `session_notes`  id PK, session_id FK→sessions ON DELETE CASCADE, text,
///                      done INT, created_at, updated_at, done_at NULL. A
///                      session's to-do list; open notes block auto-archival
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' hide Session;
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../git/pull_request_receipt.dart';
import 'daemon_database_lock.dart';
import 'session_search_index.dart';

typedef StoredMcpServer = ({
  McpServerProfile profile,
  Map<String, String> secrets,
});

/// Daemon-internal push device record carrying the write-only transport token.
class StoredPushDevice {
  const StoredPushDevice({required this.device, required this.token});

  final PushDevice device;
  final String token;
}

/// Daemon-trusted configuration for one Buddy persisted in `speeddial.db`.
///
/// Guardrails (`heartbeatMinutes`, `autoApproveWatchers`, `paused`, etc.) and
/// watcher-script approval hashes live here rather than inside `buddy.db` so
/// an agent with direct SQLite access to `buddy.db` cannot self-approve
/// scripts or disable safety limits.
class StoredBuddyConfig {
  const StoredBuddyConfig({
    required this.id,
    required this.name,
    required this.persona,
    this.color,
    required this.providerId,
    required this.model,
    required this.models,
    required this.thinkingLevel,
    required this.thinkingLevels,
    this.subSessionProviderId,
    this.subSessionModel,
    this.subSessionThinkingLevel,
    this.voiceModel,
    this.voiceName,
    required this.heartbeatMinutes,
    required this.sessionIdleMinutes,
    required this.maxContextTokens,
    required this.maxSessionTurns,
    required this.quietHoursStart,
    required this.quietHoursEnd,
    required this.autoApproveWatchers,
    required this.paused,
    required this.unreadCount,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String name;
  final String persona;
  final String? color;
  final String providerId;
  final String? model;
  final List<String> models;
  final String? thinkingLevel;
  final List<String> thinkingLevels;
  final String? subSessionProviderId;
  final String? subSessionModel;
  final String? subSessionThinkingLevel;
  final String? voiceModel;
  final String? voiceName;
  final int heartbeatMinutes;
  final int sessionIdleMinutes;
  final int maxContextTokens;
  final int maxSessionTurns;
  final String? quietHoursStart;
  final String? quietHoursEnd;
  final bool autoApproveWatchers;
  final bool paused;
  final int unreadCount;
  final DateTime createdAt;
  final DateTime updatedAt;
}

/// Daemon-only OAuth state. Token and client-secret values never cross the
/// public wire API.
class StoredMcpOAuth {
  const StoredMcpOAuth({
    required this.status,
    required this.scopes,
    required this.clientSecretConfigured,
    this.clientId,
    this.clientSecret,
    this.tokenEndpointAuthMethod,
    this.authorizationServer,
    this.authorizationEndpoint,
    this.tokenEndpoint,
    this.registrationEndpoint,
    this.resource,
    this.redirectUri,
    this.accessToken,
    this.refreshToken,
    this.expiresAt,
    this.error,
  });

  final McpOAuthStatus status;
  final String? clientId;
  final String? clientSecret;
  final bool clientSecretConfigured;
  final String? tokenEndpointAuthMethod;
  final String? authorizationServer;
  final String? authorizationEndpoint;
  final String? tokenEndpoint;
  final String? resource;
  final String? registrationEndpoint;
  final String? redirectUri;
  final String? accessToken;
  final String? refreshToken;
  final DateTime? expiresAt;
  final List<String> scopes;
  final String? error;
}

/// SQLite extended result code for a UNIQUE/PK constraint violation.
const int _sqliteConstraintUnique = 2067;

/// SQLite-backed store for the daemon's bookkeeping.
///
/// All methods are synchronous (the engine drives them from the event loop,
/// never concurrently). Access from multiple isolates is not supported.
class DaemonStore {
  /// Claims daemon ownership before opening or migrating the session database.
  /// The claim lasts until [dispose], and is released automatically on a crash.
  /// Use this for server startup, before restoring any interrupted sessions.
  factory DaemonStore.forDaemon(String path) {
    final ownership = DaemonDatabaseLock.acquire(path);
    try {
      return DaemonStore(path).._ownership = ownership;
    } on Object {
      ownership.dispose();
      rethrow;
    }
  }

  DaemonDatabaseLock? _ownership;

  /// Opens the database at [path]. Large attachment payloads and staged
  /// uploads live in a `files` directory beside it; an in-memory database
  /// gets a private temporary directory that [dispose] removes.
  DaemonStore(String path)
    : _db = sqlite3.open(path),
      _ownsFiles = path == ':memory:' || path.isEmpty,
      filesPath = path == ':memory:' || path.isEmpty
          ? Directory.systemTemp.createTempSync('speeddial_files_').path
          : p.join(p.dirname(path), 'files') {
    buddiesPath = _ownsFiles
        ? p.join(filesPath, 'buddies')
        : p.join(p.dirname(path), 'buddies');
    _init();
    _restrictDatabasePermissions(path);
    _restrictFilesPermissions();
    _search = SessionSearchIndex(_db);
  }

  final Database _db;
  final bool _ownsFiles;

  /// Directory for file-backed attachments (`attachments/`) and staged
  /// chunked uploads (`uploads/`).
  final String filesPath;

  /// Root directory holding per-Buddy workspaces (`<buddiesPath>/<id>/buddy.db`).
  late final String buddiesPath;
  late final SessionSearchIndex _search;

  void _init() {
    _db.execute('PRAGMA journal_mode = WAL;');
    _db.execute('PRAGMA foreign_keys = ON;');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS projects (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        path TEXT NOT NULL UNIQUE,
        added_at INTEGER NOT NULL,
        last_active_at INTEGER NOT NULL
      );
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS sessions (
        id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL REFERENCES projects(id),
        provider_id TEXT NOT NULL,
        title TEXT NOT NULL,
        status TEXT NOT NULL,
        mode TEXT NOT NULL, -- legacy column; new writes always use build
        model TEXT,
        models TEXT NOT NULL DEFAULT '[]',
        cwd TEXT NOT NULL,
        base_branch TEXT,
        sandbox_mode TEXT,
        fork_context_seq INTEGER,
        completion_revision INTEGER NOT NULL DEFAULT 0,
        done INTEGER NOT NULL DEFAULT 0,
        archived INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        last_activity_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
    ''');
    // Older databases may lack columns introduced after their initial
    // release. Add each one in place without rewriting existing rows.
    final sessionColumns = _db
        .select('PRAGMA table_info(sessions)')
        .map((row) => row['name'] as String)
        .toSet();
    if (!sessionColumns.contains('base_branch')) {
      _db.execute('ALTER TABLE sessions ADD COLUMN base_branch TEXT');
    }
    if (!sessionColumns.contains('acp_session_id')) {
      _db.execute('ALTER TABLE sessions ADD COLUMN acp_session_id TEXT');
    }
    for (final String column in <String>[
      'ante_provider',
      'ante_provider_session_id',
    ]) {
      if (!sessionColumns.contains(column)) {
        _db.execute('ALTER TABLE sessions ADD COLUMN $column TEXT');
      }
    }
    _db.execute('''CREATE TABLE IF NOT EXISTS ante_turns (
      session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      seq INTEGER NOT NULL,
      turn_id TEXT NOT NULL,
      PRIMARY KEY (session_id, seq)
    )''');
    if (!sessionColumns.contains('thinking_level')) {
      _db.execute('ALTER TABLE sessions ADD COLUMN thinking_level TEXT');
    }
    if (!sessionColumns.contains('thinking_levels')) {
      _db.execute(
        "ALTER TABLE sessions ADD COLUMN thinking_levels TEXT NOT NULL "
        "DEFAULT '[]'",
      );
    }
    if (!sessionColumns.contains('models')) {
      _db.execute(
        "ALTER TABLE sessions ADD COLUMN models TEXT NOT NULL DEFAULT '[]'",
      );
    }
    if (!sessionColumns.contains('yolo')) {
      _db.execute(
        'ALTER TABLE sessions ADD COLUMN yolo INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!sessionColumns.contains('preparation_step')) {
      _db.execute('ALTER TABLE sessions ADD COLUMN preparation_step TEXT');
    }
    if (!sessionColumns.contains('preparing')) {
      _db.execute(
        'ALTER TABLE sessions ADD COLUMN preparing INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!sessionColumns.contains('short_prompt')) {
      _db.execute(
        'ALTER TABLE sessions ADD COLUMN short_prompt INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!sessionColumns.contains('sandbox_mode')) {
      _db.execute('ALTER TABLE sessions ADD COLUMN sandbox_mode TEXT');
    }
    if (!sessionColumns.contains('fork_context_seq')) {
      _db.execute('ALTER TABLE sessions ADD COLUMN fork_context_seq INTEGER');
    }
    if (!sessionColumns.contains('completion_revision')) {
      _db.execute(
        'ALTER TABLE sessions ADD COLUMN completion_revision INTEGER NOT NULL '
        'DEFAULT 0',
      );
    }
    if (!sessionColumns.contains('pinned')) {
      _db.execute(
        'ALTER TABLE sessions ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!sessionColumns.contains('created_by_buddy_id')) {
      _db.execute('ALTER TABLE sessions ADD COLUMN created_by_buddy_id TEXT');
    }
    if (!sessionColumns.contains('created_by_buddy_name')) {
      _db.execute('ALTER TABLE sessions ADD COLUMN created_by_buddy_name TEXT');
    }
    if (!sessionColumns.contains('done')) {
      _db.execute(
        'ALTER TABLE sessions ADD COLUMN done INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!sessionColumns.contains('last_activity_at')) {
      _db.execute(
        'ALTER TABLE sessions ADD COLUMN last_activity_at INTEGER NOT NULL '
        'DEFAULT 0',
      );
      _db.execute(
        'UPDATE sessions SET last_activity_at = updated_at '
        'WHERE last_activity_at = 0',
      );
    }
    // Replace the older daemon-wide archival indices with project-scoped ones.
    _db.execute('DROP INDEX IF EXISTS sessions_auto_archive');
    _db.execute('DROP INDEX IF EXISTS sessions_unarchived_unpinned');
    _db.execute('''
      CREATE INDEX IF NOT EXISTS sessions_auto_archive_by_project
      ON sessions(project_id, last_activity_at, id)
      WHERE archived = 0 AND pinned = 0 AND preparing = 0
        AND status NOT IN ('running', 'waitingPermission');
    ''');
    _db.execute('''
      CREATE INDEX IF NOT EXISTS sessions_unarchived_unpinned_by_project
      ON sessions(project_id) WHERE archived = 0 AND pinned = 0;
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS session_events (
        session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
        seq INTEGER NOT NULL,
        timestamp INTEGER NOT NULL,
        json TEXT NOT NULL,
        PRIMARY KEY (session_id, seq)
      );
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS attachments (
        id TEXT PRIMARY KEY,
        session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
        name TEXT NOT NULL,
        mime_type TEXT NOT NULL,
        size INTEGER NOT NULL,
        data BLOB NOT NULL,
        path TEXT
      );
    ''');
    final Set<String> attachmentColumns = _db
        .select('PRAGMA table_info(attachments)')
        .map((Row row) => row['name'] as String)
        .toSet();
    if (!attachmentColumns.contains('path')) {
      _db.execute('ALTER TABLE attachments ADD COLUMN path TEXT');
    }
    _db.execute('''
      CREATE TABLE IF NOT EXISTS session_notes (
        id TEXT PRIMARY KEY,
        session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
        text TEXT NOT NULL,
        done INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        done_at INTEGER
      );
    ''');
    _db.execute(
      'CREATE INDEX IF NOT EXISTS session_notes_by_session '
      'ON session_notes(session_id, created_at)',
    );
    _db.execute(
      'CREATE INDEX IF NOT EXISTS session_notes_open '
      'ON session_notes(session_id) WHERE done = 0',
    );
    _db.execute('''
      CREATE TABLE IF NOT EXISTS mcp_servers (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL COLLATE NOCASE UNIQUE,
        project_id TEXT REFERENCES projects(id),
        transport TEXT NOT NULL,
        enabled INTEGER NOT NULL,
        command TEXT,
        args TEXT NOT NULL DEFAULT '[]',
        url TEXT,
        auth_type TEXT NOT NULL DEFAULT 'none',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
    ''');
    final Set<String> mcpServerColumns = _db
        .select('PRAGMA table_info(mcp_servers)')
        .map((Row row) => row['name'] as String)
        .toSet();
    if (!mcpServerColumns.contains('auth_type')) {
      _db.execute(
        "ALTER TABLE mcp_servers ADD COLUMN auth_type TEXT NOT NULL "
        "DEFAULT 'none'",
      );
    }
    if (!mcpServerColumns.contains('project_id')) {
      _db.execute(
        'ALTER TABLE mcp_servers ADD COLUMN project_id TEXT '
        'REFERENCES projects(id)',
      );
    }
    if (!mcpServerColumns.contains('project_ids')) {
      _db.execute('BEGIN');
      try {
        _db.execute(
          "ALTER TABLE mcp_servers ADD COLUMN project_ids TEXT NOT NULL DEFAULT '[]'",
        );
        _db.execute(
          'UPDATE mcp_servers SET project_ids = json_array(project_id) WHERE project_id IS NOT NULL',
        );
        _db.execute('COMMIT');
      } on Object {
        _db.execute('ROLLBACK');
        rethrow;
      }
    }
    if (!mcpServerColumns.contains('buddy_ids')) {
      _db.execute(
        "ALTER TABLE mcp_servers ADD COLUMN buddy_ids TEXT NOT NULL DEFAULT '[]'",
      );
    }
    _db.execute('''
      CREATE TABLE IF NOT EXISTS mcp_secrets (
        server_id TEXT NOT NULL REFERENCES mcp_servers(id) ON DELETE CASCADE,
        name TEXT NOT NULL,
        value TEXT NOT NULL,
        PRIMARY KEY (server_id, name)
      );
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS mcp_oauth (
        server_id TEXT PRIMARY KEY
          REFERENCES mcp_servers(id) ON DELETE CASCADE,
        status TEXT NOT NULL DEFAULT 'not_connected',
        client_id TEXT,
        client_secret TEXT,
        token_endpoint_auth_method TEXT,
        authorization_server TEXT,
        authorization_endpoint TEXT,
        token_endpoint TEXT,
        registration_endpoint TEXT,
        resource TEXT,
        redirect_uri TEXT,
        access_token TEXT,
        refresh_token TEXT,
        expires_at INTEGER,
        scopes TEXT NOT NULL DEFAULT '[]',
        error TEXT,
        updated_at INTEGER NOT NULL
      );
    ''');
    final Set<String> mcpOAuthColumns = _db
        .select('PRAGMA table_info(mcp_oauth)')
        .map((Row row) => row['name'] as String)
        .toSet();
    if (!mcpOAuthColumns.contains('resource')) {
      _db.execute('ALTER TABLE mcp_oauth ADD COLUMN resource TEXT');
    }
    _db.execute('''
      CREATE TABLE IF NOT EXISTS daemon_environment (
        name TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS daemon_settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS push_devices (
        id TEXT PRIMARY KEY,
        platform TEXT NOT NULL,
        token TEXT NOT NULL,
        name TEXT,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS buddies (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        persona TEXT NOT NULL DEFAULT '',
        color TEXT,
        provider_id TEXT NOT NULL,
        model TEXT,
        models TEXT NOT NULL DEFAULT '[]',
        thinking_level TEXT,
        thinking_levels TEXT NOT NULL DEFAULT '[]',
        sub_session_provider_id TEXT,
        sub_session_model TEXT,
        sub_session_thinking_level TEXT,
        voice_model TEXT,
        voice_name TEXT,
        heartbeat_minutes INTEGER NOT NULL DEFAULT 720,
        session_idle_minutes INTEGER NOT NULL DEFAULT 30,
        max_context_tokens INTEGER NOT NULL DEFAULT 100000,
        max_session_turns INTEGER NOT NULL DEFAULT 20,
        quiet_hours_start TEXT,
        quiet_hours_end TEXT,
        auto_approve_watchers INTEGER NOT NULL DEFAULT 0,
        paused INTEGER NOT NULL DEFAULT 0,
        unread_count INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
    ''');
    final Set<String> buddyColumns = _db
        .select('PRAGMA table_info(buddies)')
        .map((Row row) => row['name'] as String)
        .toSet();
    for (final String col in const <String>[
      'color',
      'sub_session_provider_id',
      'sub_session_model',
      'sub_session_thinking_level',
      'voice_model',
      'voice_name',
    ]) {
      if (!buddyColumns.contains(col)) {
        _db.execute('ALTER TABLE buddies ADD COLUMN $col TEXT');
      }
    }
    _db.execute('''
      CREATE TABLE IF NOT EXISTS buddy_watcher_approvals (
        buddy_id TEXT NOT NULL REFERENCES buddies(id) ON DELETE CASCADE,
        watcher_id TEXT NOT NULL,
        script_sha256 TEXT NOT NULL,
        approved_at INTEGER NOT NULL,
        PRIMARY KEY (buddy_id, watcher_id)
      );
    ''');
    final bool hasPullRequestClaims = _db.select(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' "
      "AND name = 'session_pull_requests'",
    ).isNotEmpty;
    if (!hasPullRequestClaims) {
      _db.execute('BEGIN');
      try {
        _db.execute('''
          CREATE TABLE session_pull_requests (
            session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            url TEXT NOT NULL,
            claimed_at INTEGER NOT NULL,
            PRIMARY KEY (session_id, url)
          );
        ''');
        _backfillPullRequestClaims();
        _db.execute('COMMIT');
      } on Object {
        _db.execute('ROLLBACK');
        rethrow;
      }
    }
    _db.execute(
      "UPDATE mcp_oauth SET status = 'not_connected', "
      "error = 'Authorization was interrupted by a daemon restart' "
      "WHERE status = 'authorizing'",
    );
  }

  /// Claims the pull requests that sessions opened before claims were
  /// recorded, from their `gh pr create` receipts.
  ///
  /// A fork's history holds copies of its source's tool calls under the same
  /// ids, so a receipt belongs to the earliest-created session holding it:
  /// a fork never claims what its source opened.
  void _backfillPullRequestClaims() {
    final ResultSet rows = _db.select(
      'SELECT e.session_id, e.timestamp, e.json, s.created_at '
      'FROM session_events e JOIN sessions s ON s.id = e.session_id '
      "WHERE e.json LIKE '%\"toolCall\"%' AND e.json LIKE '%gh%pr%create%' "
      "AND e.json LIKE '%/pull/%'",
    );
    final Map<String, ({String sessionId, int createdAt, String url, int at})>
    receipts = <String, ({String sessionId, int createdAt, String url, int at})>{};
    for (final Row row in rows) {
      final SessionEvent event;
      try {
        event = SessionEvent.fromJson(
          jsonDecode(row['json'] as String) as Map<String, Object?>,
        );
      } on Object {
        continue; // An event from an older format; nothing to claim.
      }
      if (event is! ToolCallEvent) continue;
      final String? url = createdPullRequestUrl(event.toolCall);
      if (url == null) continue;
      final int createdAt = row['created_at'] as int;
      final existing = receipts[event.toolCall.id];
      if (existing != null && existing.createdAt <= createdAt) continue;
      receipts[event.toolCall.id] = (
        sessionId: row['session_id'] as String,
        createdAt: createdAt,
        url: url,
        at: row['timestamp'] as int,
      );
    }
    for (final receipt in receipts.values) {
      _db.execute(
        'INSERT INTO session_pull_requests (session_id, url, claimed_at) '
        'VALUES (?, ?, ?) ON CONFLICT (session_id, url) DO UPDATE SET '
        'claimed_at = MAX(claimed_at, excluded.claimed_at)',
        <Object?>[receipt.sessionId, receipt.url, receipt.at],
      );
    }
  }

  /// Records that [sessionId] opened the pull request at [url]. Claiming one
  /// again makes it the session's latest.
  void claimPullRequest(String sessionId, String url, DateTime at) {
    _db.execute(
      'INSERT INTO session_pull_requests (session_id, url, claimed_at) '
      'SELECT id, ?, ? FROM sessions WHERE id = ? '
      'ON CONFLICT (session_id, url) DO UPDATE SET '
      'claimed_at = excluded.claimed_at',
      <Object?>[url, at.toUtc().microsecondsSinceEpoch, sessionId],
    );
  }

  /// Session id → URLs of the pull requests it opened, oldest claim first,
  /// for every session of [projectId] including archived ones (an archived
  /// session still owns its pull requests).
  Map<String, List<String>> pullRequestClaims(String projectId) {
    final ResultSet rows = _db.select(
      'SELECT c.session_id, c.url FROM session_pull_requests c '
      'JOIN sessions s ON s.id = c.session_id WHERE s.project_id = ? '
      'ORDER BY c.claimed_at ASC, c.url ASC',
      <Object?>[projectId],
    );
    final Map<String, List<String>> claims = <String, List<String>>{};
    for (final Row row in rows) {
      claims
          .putIfAbsent(row['session_id'] as String, () => <String>[])
          .add(row['url'] as String);
    }
    return claims;
  }

  void _restrictDatabasePermissions(String path) {
    if ((!Platform.isLinux && !Platform.isMacOS) || path == ':memory:') return;
    for (final String candidate in <String>[path, '$path-wal', '$path-shm']) {
      if (!File(candidate).existsSync()) continue;
      try {
        Process.runSync('chmod', <String>['0600', candidate]);
      } on ProcessException {
        // Best-effort. SQLite remains usable on hosts without chmod.
      }
    }
  }

  void _restrictFilesPermissions() {
    Directory(filesPath).createSync(recursive: true);
    if (!Platform.isLinux && !Platform.isMacOS) return;
    try {
      Process.runSync('chmod', <String>['0700', filesPath]);
    } on ProcessException {
      // Best-effort, like the database files.
    }
  }

  // -------------------------------------------------------------------------
  // Daemon-managed harness environment
  // -------------------------------------------------------------------------

  /// Sorted configured variable names. Values never cross the public API.
  List<String> daemonEnvironmentNames() => _db
      .select('SELECT name FROM daemon_environment ORDER BY name')
      .map((Row row) => row['name'] as String)
      .toList(growable: false);

  /// The environment overlay used only inside the daemon when spawning.
  Map<String, String> daemonEnvironment() => <String, String>{
    for (final Row row in _db.select(
      'SELECT name, value FROM daemon_environment ORDER BY name',
    ))
      row['name'] as String: row['value'] as String,
  };

  /// Atomically removes names, then sets/replaces values. Set wins on overlap.
  void updateDaemonEnvironment({
    Map<String, String> set = const <String, String>{},
    List<String> remove = const <String>[],
  }) {
    _db.execute('BEGIN');
    try {
      for (final String name in remove) {
        _db.execute('DELETE FROM daemon_environment WHERE name = ?', <Object?>[
          name,
        ]);
      }
      for (final MapEntry<String, String> variable in set.entries) {
        _db.execute(
          'INSERT INTO daemon_environment (name, value) VALUES (?, ?) '
          'ON CONFLICT(name) DO UPDATE SET value = excluded.value',
          <Object?>[variable.key, variable.value],
        );
      }
      _db.execute('COMMIT');
    } on Object {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  // -------------------------------------------------------------------------
  // Daemon runtime settings
  // -------------------------------------------------------------------------

  static const String _kAutoSleepMinutesKey = 'auto_sleep_minutes';
  static const String _kMobilePushEnabledKey = 'mobile_push_enabled';
  static const String _kRelayPrivateKeyKey = 'relay_static_private_key';

  /// Returns the daemon's persisted X25519 static keypair for the anonymous
  /// Noise relay, generating and storing a fresh one if absent or when
  /// [rotate] is true.
  NoiseKeyPair getOrCreateRelayKeyPair({bool rotate = false}) {
    if (!rotate) {
      final ResultSet rows = _db.select(
        'SELECT value FROM daemon_settings WHERE key = ?',
        <Object?>[_kRelayPrivateKeyKey],
      );
      if (rows.isNotEmpty) {
        final Uint8List? raw = decodeRelayKeyBase64(
          rows.first['value'] as String,
        );
        if (raw != null) {
          return NoiseKeyPair.fromPrivateKey(raw);
        }
      }
    }
    final NoiseKeyPair fresh = NoiseKeyPair.generate();
    _db.execute(
      'INSERT INTO daemon_settings (key, value) VALUES (?, ?) '
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
      <Object?>[_kRelayPrivateKeyKey, encodeRelayKeyBase64(fresh.privateKey)],
    );
    return fresh;
  }

  /// Stored `autoSleepMinutes` override, or null when the daemon should use
  /// `config.json` / the default.
  int? getAutoSleepMinutes() {
    final ResultSet rows = _db.select(
      'SELECT value FROM daemon_settings WHERE key = ?',
      <Object?>[_kAutoSleepMinutesKey],
    );
    if (rows.isEmpty) return null;
    final int? parsed = int.tryParse(rows.first['value'] as String);
    return parsed != null && parsed >= 0 ? parsed : null;
  }

  /// Persists the runtime `autoSleepMinutes` setting across daemon restarts.
  void setAutoSleepMinutes(int minutes) {
    if (minutes < 0) {
      throw ArgumentError.value(minutes, 'minutes', 'must be non-negative');
    }
    _db.execute(
      'INSERT INTO daemon_settings (key, value) VALUES (?, ?) '
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
      <Object?>[_kAutoSleepMinutesKey, '$minutes'],
    );
  }

  /// Whether mobile push notifications are enabled on this daemon (defaults to
  /// true when not explicitly set).
  bool getMobilePushEnabled() {
    final ResultSet rows = _db.select(
      'SELECT value FROM daemon_settings WHERE key = ?',
      <Object?>[_kMobilePushEnabledKey],
    );
    if (rows.isEmpty) return kDefaultMobilePushEnabled;
    final String raw = rows.first['value'] as String;
    if (raw == '0' || raw == 'false') return false;
    if (raw == '1' || raw == 'true') return true;
    return kDefaultMobilePushEnabled;
  }

  /// Persists the runtime `mobilePushEnabled` setting across daemon restarts.
  void setMobilePushEnabled(bool enabled) {
    _db.execute(
      'INSERT INTO daemon_settings (key, value) VALUES (?, ?) '
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
      <Object?>[_kMobilePushEnabledKey, enabled ? '1' : '0'],
    );
  }

  // -------------------------------------------------------------------------
  // Mobile push devices
  // -------------------------------------------------------------------------

  PushDevice upsertPushDevice({
    required String id,
    required PushPlatform platform,
    required String token,
    String? name,
    DateTime? now,
  }) {
    final DateTime stamp = (now ?? DateTime.now()).toUtc();
    final int ms = stamp.millisecondsSinceEpoch;
    final String? cleanName = name == null || name.trim().isEmpty
        ? null
        : name.trim();
    _db.execute(
      'INSERT INTO push_devices (id, platform, token, name, created_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET '
      'platform = excluded.platform, '
      'token = excluded.token, '
      'name = excluded.name, '
      'updated_at = excluded.updated_at',
      <Object?>[id, platform.wire, token, cleanName, ms, ms],
    );
    return PushDevice(
      id: id,
      platform: platform,
      name: cleanName,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true),
    );
  }

  /// Removes the push device with [id]; returns true when a row was deleted.
  bool removePushDevice(String id) {
    _db.execute('DELETE FROM push_devices WHERE id = ?', <Object?>[id]);
    return _db.updatedRows > 0;
  }

  /// Public device list (tokens are omitted).
  List<PushDevice> listPushDevices() {
    final ResultSet rows = _db.select(
      'SELECT id, platform, name, updated_at FROM push_devices '
      'ORDER BY updated_at DESC, id ASC',
    );
    return rows.map(_pushDeviceFromRow).toList(growable: false);
  }

  /// Daemon-internal device list including FCM tokens for push delivery.
  List<StoredPushDevice> listStoredPushDevices({String? deviceId}) {
    final ResultSet rows = deviceId == null
        ? _db.select(
            'SELECT id, platform, token, name, updated_at FROM push_devices '
            'ORDER BY updated_at DESC, id ASC',
          )
        : _db.select(
            'SELECT id, platform, token, name, updated_at FROM push_devices '
            'WHERE id = ?',
            <Object?>[deviceId],
          );
    return rows
        .map(
          (Row row) => StoredPushDevice(
            device: _pushDeviceFromRow(row),
            token: row['token'] as String,
          ),
        )
        .toList(growable: false);
  }

  PushDevice _pushDeviceFromRow(Row row) => PushDevice(
    id: row['id'] as String,
    platform: PushPlatform.parse(row['platform'] as String),
    name: row['name'] as String?,
    updatedAt: DateTime.fromMillisecondsSinceEpoch(
      row['updated_at'] as int,
      isUtc: true,
    ),
  );

  // -------------------------------------------------------------------------
  // MCP servers
  // -------------------------------------------------------------------------

  List<McpServerProfile> listMcpServers() {
    final rows = _db.select(
      'SELECT id, project_id, project_ids, buddy_ids, name, transport, enabled, command, args, url, '
      'auth_type, created_at, updated_at FROM mcp_servers '
      'ORDER BY created_at DESC, rowid DESC',
    );
    return rows
        .map((Row row) => _mcpProfileFromRow(row))
        .toList(growable: false);
  }

  List<StoredMcpServer> listEnabledMcpServersFor(String projectId) {
    final rows = _db.select(
      'SELECT id, project_id, project_ids, buddy_ids, name, transport, enabled, command, args, url, '
      'auth_type, created_at, updated_at FROM mcp_servers '
      'WHERE enabled = 1 AND ('
      '(json_array_length(project_ids) = 0 AND json_array_length(buddy_ids) = 0) '
      'OR EXISTS (SELECT 1 FROM json_each(project_ids) WHERE value = ?)'
      ') '
      'ORDER BY name COLLATE NOCASE, id',
      <Object?>[projectId],
    );
    return _hydrateStoredMcpServers(rows);
  }

  /// Returns all enabled MCP servers available to [buddyId]: daemon-wide
  /// servers (no explicit project or Buddy scope) plus any servers whose
  /// `buddy_ids` includes [buddyId].
  List<StoredMcpServer> listEnabledMcpServersForBuddy(String buddyId) {
    final rows = _db.select(
      'SELECT id, project_id, project_ids, buddy_ids, name, transport, enabled, command, args, url, '
      'auth_type, created_at, updated_at FROM mcp_servers '
      'WHERE enabled = 1 AND ('
      '(json_array_length(project_ids) = 0 AND json_array_length(buddy_ids) = 0) '
      'OR EXISTS (SELECT 1 FROM json_each(buddy_ids) WHERE value = ?)'
      ') '
      'ORDER BY name COLLATE NOCASE, id',
      <Object?>[buddyId],
    );
    return _hydrateStoredMcpServers(rows);
  }

  List<StoredMcpServer> _hydrateStoredMcpServers(ResultSet rows) {
    final List<StoredMcpServer> servers = <StoredMcpServer>[];
    for (final Row row in rows) {
      final McpServerProfile profile = _mcpProfileFromRow(row);
      final Map<String, String> secrets = _mcpSecrets(profile.id);
      if (profile.authType.isOAuth) {
        final StoredMcpOAuth? oauth = getMcpOAuth(profile.id);
        if (profile.oauthStatus != McpOAuthStatus.authorized ||
            oauth?.accessToken == null) {
          continue;
        }
        secrets['Authorization'] = 'Bearer ${oauth!.accessToken}';
      }
      servers.add((profile: profile, secrets: secrets));
    }
    return servers;
  }

  McpServerProfile? getMcpServer(String id) {
    final rows = _db.select(
      'SELECT id, project_id, project_ids, buddy_ids, name, transport, enabled, command, args, url, '
      'auth_type, created_at, updated_at FROM mcp_servers WHERE id = ?',
      <Object?>[id],
    );
    return rows.isEmpty ? null : _mcpProfileFromRow(rows.first);
  }

  void insertMcpServer(McpServerProfile profile, Map<String, String> secrets) {
    _db.execute('BEGIN');
    try {
      _db.execute(
        'INSERT INTO mcp_servers '
        '(id, project_id, project_ids, buddy_ids, name, transport, enabled, command, args, url, '
        'auth_type, created_at, updated_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        <Object?>[
          profile.id,
          profile.projectId,
          jsonEncode(profile.projectIds),
          jsonEncode(profile.buddyIds),
          profile.name,
          profile.transport.wire,
          profile.enabled ? 1 : 0,
          profile.command,
          jsonEncode(profile.args),
          profile.url,
          profile.authType.wire,
          _ts(profile.createdAt),
          _ts(profile.updatedAt),
        ],
      );
      _setMcpSecrets(profile.id, secrets);
      _db.execute('COMMIT');
    } on SqliteException catch (error) {
      _db.execute('ROLLBACK');
      if (error.extendedResultCode == _sqliteConstraintUnique) {
        throw DaemonError(
          kErrConflict,
          'An MCP server named "${profile.name}" already exists',
        );
      }
      rethrow;
    } on Object {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void updateMcpServer(
    McpServerProfile profile, {
    Map<String, String> setSecrets = const <String, String>{},
    List<String> removeSecretNames = const <String>[],
  }) {
    _db.execute('BEGIN');
    try {
      _db.execute(
        'UPDATE mcp_servers SET project_id = ?, project_ids = ?, buddy_ids = ?, name = ?, transport = ?, enabled = ?, '
        'command = ?, args = ?, url = ?, auth_type = ?, updated_at = ? '
        'WHERE id = ?',
        <Object?>[
          profile.projectId,
          jsonEncode(profile.projectIds),
          jsonEncode(profile.buddyIds),
          profile.name,
          profile.transport.wire,
          profile.enabled ? 1 : 0,
          profile.command,
          jsonEncode(profile.args),
          profile.url,
          profile.authType.wire,
          _ts(profile.updatedAt),
          profile.id,
        ],
      );
      for (final String name in removeSecretNames) {
        _db.execute(
          'DELETE FROM mcp_secrets WHERE server_id = ? AND name = ?',
          <Object?>[profile.id, name],
        );
      }
      _setMcpSecrets(profile.id, setSecrets);
      _db.execute('COMMIT');
    } on SqliteException catch (error) {
      _db.execute('ROLLBACK');
      if (error.extendedResultCode == _sqliteConstraintUnique) {
        throw DaemonError(
          kErrConflict,
          'An MCP server named "${profile.name}" already exists',
        );
      }
      rethrow;
    } on Object {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  bool deleteMcpServer(String id) {
    _db.execute('DELETE FROM mcp_servers WHERE id = ?', <Object?>[id]);
    return _db.updatedRows != 0;
  }

  McpServerProfile _mcpProfileFromRow(Row row) {
    final String id = row['id'] as String;
    final List<String> secretNames = _mcpSecrets(id).keys.toList()..sort();
    final McpAuthType authType = McpAuthType.parse(row['auth_type'] as String);
    final StoredMcpOAuth? oauth = authType.isOAuth ? getMcpOAuth(id) : null;
    McpOAuthStatus status = oauth?.status ?? McpOAuthStatus.notConnected;
    final DateTime? expiresAt = oauth?.expiresAt;
    if (status == McpOAuthStatus.authorized &&
        expiresAt != null &&
        !expiresAt.isAfter(DateTime.now().toUtc())) {
      status = McpOAuthStatus.expired;
    }
    return McpServerProfile(
      id: id,
      projectIds: _models(row['project_ids'] as String?),
      buddyIds: _models(row['buddy_ids'] as String?),
      name: row['name'] as String,
      transport: McpTransport.parse(row['transport'] as String),
      enabled: (row['enabled'] as int) != 0,
      command: row['command'] as String?,
      args: _models(row['args'] as String?),
      url: row['url'] as String?,
      secretNames: secretNames,
      authType: authType,
      oauthStatus: status,
      oauthClientId: oauth?.clientId,
      oauthClientSecretConfigured: oauth?.clientSecretConfigured ?? false,
      oauthScopes: oauth?.scopes ?? const <String>[],
      oauthExpiresAt: expiresAt,
      oauthError: oauth?.error,
      createdAt: _fromTs(row['created_at'] as int),
      updatedAt: _fromTs(row['updated_at'] as int),
    );
  }

  Map<String, String> _mcpSecrets(String serverId) {
    final rows = _db.select(
      'SELECT name, value FROM mcp_secrets WHERE server_id = ? ORDER BY name',
      <Object?>[serverId],
    );
    return <String, String>{
      for (final Row row in rows) row['name'] as String: row['value'] as String,
    };
  }

  void _setMcpSecrets(String serverId, Map<String, String> secrets) {
    for (final MapEntry<String, String> secret in secrets.entries) {
      _db.execute(
        'INSERT INTO mcp_secrets (server_id, name, value) VALUES (?, ?, ?) '
        'ON CONFLICT(server_id, name) DO UPDATE SET value = excluded.value',
        <Object?>[serverId, secret.key, secret.value],
      );
    }
  }

  StoredMcpOAuth? getMcpOAuth(String serverId) {
    final ResultSet rows = _db.select(
      'SELECT status, client_id, client_secret, token_endpoint_auth_method, '
      'authorization_server, authorization_endpoint, token_endpoint, '
      'registration_endpoint, resource, redirect_uri, access_token, '
      'refresh_token, expires_at, scopes, error FROM mcp_oauth '
      'WHERE server_id = ?',
      <Object?>[serverId],
    );
    if (rows.isEmpty) return null;
    final Row row = rows.first;
    final String? clientSecret = row['client_secret'] as String?;
    return StoredMcpOAuth(
      status: McpOAuthStatus.parse(row['status'] as String),
      clientId: row['client_id'] as String?,
      clientSecret: clientSecret,
      clientSecretConfigured: clientSecret != null,
      tokenEndpointAuthMethod: row['token_endpoint_auth_method'] as String?,
      authorizationServer: row['authorization_server'] as String?,
      authorizationEndpoint: row['authorization_endpoint'] as String?,
      tokenEndpoint: row['token_endpoint'] as String?,
      registrationEndpoint: row['registration_endpoint'] as String?,
      resource: row['resource'] as String?,
      redirectUri: row['redirect_uri'] as String?,
      accessToken: row['access_token'] as String?,
      refreshToken: row['refresh_token'] as String?,
      expiresAt: switch (row['expires_at']) {
        final int value => _fromTs(value),
        _ => null,
      },
      scopes: _models(row['scopes'] as String?),
      error: row['error'] as String?,
    );
  }

  void setMcpOAuthClient(
    String serverId, {
    required String clientId,
    String? clientSecret,
    String? tokenEndpointAuthMethod,
    String? redirectUri,
  }) {
    _ensureMcpOAuth(serverId);
    _db.execute(
      'UPDATE mcp_oauth SET client_id = ?, client_secret = ?, '
      'token_endpoint_auth_method = ?, redirect_uri = ?, updated_at = ? '
      'WHERE server_id = ?',
      <Object?>[
        clientId,
        clientSecret,
        tokenEndpointAuthMethod,
        redirectUri,
        _ts(DateTime.now()),
        serverId,
      ],
    );
  }

  void setMcpOAuthDiscovery(
    String serverId, {
    required String authorizationServer,
    required String authorizationEndpoint,
    required String tokenEndpoint,
    required String resource,
    String? registrationEndpoint,
  }) {
    _ensureMcpOAuth(serverId);
    _db.execute(
      'UPDATE mcp_oauth SET authorization_server = ?, '
      'authorization_endpoint = ?, token_endpoint = ?, '
      'registration_endpoint = ?, resource = ?, updated_at = ? '
      'WHERE server_id = ?',
      <Object?>[
        authorizationServer,
        authorizationEndpoint,
        tokenEndpoint,
        registrationEndpoint,
        resource,
        _ts(DateTime.now()),
        serverId,
      ],
    );
  }

  void setMcpOAuthStatus(
    String serverId,
    McpOAuthStatus status, {
    String? error,
  }) {
    _ensureMcpOAuth(serverId);
    _db.execute(
      'UPDATE mcp_oauth SET status = ?, error = ?, updated_at = ? '
      'WHERE server_id = ?',
      <Object?>[status.wire, error, _ts(DateTime.now()), serverId],
    );
  }

  void setMcpOAuthTokens(
    String serverId, {
    required String accessToken,
    String? refreshToken,
    DateTime? expiresAt,
    required List<String> scopes,
  }) {
    _ensureMcpOAuth(serverId);
    _db.execute(
      'UPDATE mcp_oauth SET status = ?, access_token = ?, '
      'refresh_token = COALESCE(?, refresh_token), expires_at = ?, '
      'scopes = ?, error = NULL, updated_at = ? WHERE server_id = ?',
      <Object?>[
        McpOAuthStatus.authorized.wire,
        accessToken,
        refreshToken,
        expiresAt == null ? null : _ts(expiresAt),
        jsonEncode(scopes),
        _ts(DateTime.now()),
        serverId,
      ],
    );
  }

  void clearMcpOAuthTokens(String serverId) {
    _ensureMcpOAuth(serverId);
    _db.execute(
      'UPDATE mcp_oauth SET status = ?, access_token = NULL, '
      'refresh_token = NULL, expires_at = NULL, scopes = ?, error = NULL, '
      'updated_at = ? WHERE server_id = ?',
      <Object?>[
        McpOAuthStatus.notConnected.wire,
        '[]',
        _ts(DateTime.now()),
        serverId,
      ],
    );
  }

  void resetMcpOAuth(String serverId) {
    _db.execute('DELETE FROM mcp_oauth WHERE server_id = ?', <Object?>[
      serverId,
    ]);
  }

  void _ensureMcpOAuth(String serverId) {
    _db.execute(
      'INSERT INTO mcp_oauth (server_id, updated_at) VALUES (?, ?) '
      'ON CONFLICT(server_id) DO NOTHING',
      <Object?>[serverId, _ts(DateTime.now())],
    );
  }

  // -------------------------------------------------------------------------
  // Projects
  // -------------------------------------------------------------------------

  /// Inserts [project]; throws `DaemonError(kErrConflict)` when another
  /// project already uses the same path.
  void insertProject(Project project) {
    try {
      _db.execute(
        'INSERT INTO projects (id, name, path, added_at, last_active_at) '
        'VALUES (?, ?, ?, ?, ?)',
        [
          project.id,
          project.name,
          project.path,
          _ts(project.addedAt),
          _ts(project.lastActiveAt),
        ],
      );
    } on SqliteException catch (e) {
      if (e.extendedResultCode == _sqliteConstraintUnique) {
        throw DaemonError(
          kErrConflict,
          'Project path already exists: ${project.path}',
        );
      }
      rethrow;
    }
  }

  /// All projects ordered by when they were added (oldest first).
  List<Project> listProjects() {
    final rows = _db.select(
      'SELECT id, name, path, added_at, last_active_at '
      'FROM projects ORDER BY added_at ASC, id ASC',
    );
    return rows.map(_projectFromRow).toList(growable: false);
  }

  /// The project with [id], or null when unknown.
  Project? getProject(String id) {
    final rows = _db.select(
      'SELECT id, name, path, added_at, last_active_at '
      'FROM projects WHERE id = ?',
      [id],
    );
    if (rows.isEmpty) return null;
    return _projectFromRow(rows.first);
  }

  /// Bumps a project's `last_active_at` to now.
  void touchProject(String id) {
    _db.execute('UPDATE projects SET last_active_at = ? WHERE id = ?', [
      _ts(DateTime.now()),
      id,
    ]);
  }

  /// Removes [id] and archives all of its sessions (the filesystem is never
  /// touched here). Runs in one transaction.
  ///
  /// The sessions reference the project via an enforcing FK, so the project
  /// row cannot be deleted while they exist. Enforcement is briefly suspended
  /// for the deletion transaction: the aim is to *detach* the project while
  /// keeping its archived sessions around, which is exactly what the FK would
  /// forbid. Inserts keep full enforcement (unknown project ids fail).
  void removeProject(String id) {
    for (final McpServerProfile profile in listMcpServers()) {
      if (!profile.projectIds.contains(id)) continue;
      final List<String> remaining = profile.projectIds
          .where((value) => value != id)
          .toList();
      if (remaining.isEmpty && profile.buddyIds.isEmpty) {
        deleteMcpServer(profile.id);
      } else {
        _db.execute(
          'UPDATE mcp_servers SET project_id = ?, project_ids = ? WHERE id = ?',
          [remaining.firstOrNull, jsonEncode(remaining), profile.id],
        );
      }
    }
    _db.execute('PRAGMA foreign_keys = OFF;');
    try {
      _db.execute('BEGIN;');
      _db.execute(
        'UPDATE sessions SET archived = 1, done = 0 WHERE project_id = ?',
        [id],
      );
      _db.execute('DELETE FROM projects WHERE id = ?', [id]);
      _db.execute('COMMIT;');
    } on Object {
      _db.execute('ROLLBACK;');
      rethrow;
    } finally {
      _db.execute('PRAGMA foreign_keys = ON;');
    }
  }

  /// Renames the project with [id]; throws `DaemonError(kErrNotFound)` for an
  /// unknown id. The project path (and therefore the filesystem mapping) is
  /// untouched.
  Project renameProject(String id, String name) {
    _db.execute('UPDATE projects SET name = ? WHERE id = ?', [name, id]);
    if (_db.updatedRows == 0) {
      throw DaemonError(kErrNotFound, 'Project not found: $id');
    }
    return getProject(id)!;
  }

  // -------------------------------------------------------------------------
  // Sessions
  // -------------------------------------------------------------------------

  void insertSession(Session session) {
    _db.execute(
      'INSERT INTO sessions (id, project_id, provider_id, title, status, '
      'mode, model, models, cwd, base_branch, thinking_level, '
      'thinking_levels, sandbox_mode, yolo, preparing, preparation_step, short_prompt, '
      'completion_revision, done, '
      'archived, pinned, created_by_buddy_id, created_by_buddy_name, created_at, '
      'last_activity_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        session.id,
        session.projectId,
        session.providerId,
        session.title,
        session.status.wire,
        'build',
        session.model,
        jsonEncode(session.models),
        session.cwd,
        session.baseBranch,
        session.thinkingLevel,
        jsonEncode(session.thinkingLevels),
        session.sandboxMode?.wire,
        session.yolo ? 1 : 0,
        session.preparing ? 1 : 0,
        session.preparationStep,
        session.shortPrompt ? 1 : 0,
        session.completionRevision,
        session.done ? 1 : 0,
        session.archived ? 1 : 0,
        session.pinned ? 1 : 0,
        session.createdByBuddyId,
        session.createdByBuddyName,
        _ts(session.createdAt),
        _ts(session.lastActivityAt),
        _ts(session.updatedAt),
      ],
    );
    _search.schedule();
  }

  static const String _sessionColumns =
      'id, project_id, provider_id, title, status, mode, model, '
      'models, cwd, base_branch, thinking_level, thinking_levels, sandbox_mode, '
      'yolo, preparing, preparation_step, short_prompt, completion_revision, '
      'done, archived, pinned, created_by_buddy_id, created_by_buddy_name, '
      'created_at, last_activity_at, updated_at';

  /// Sessions, optionally filtered by [projectId] and/or hiding archived
  /// rows, ordered by creation time (oldest first).
  List<Session> listSessions({
    String? projectId,
    bool includeArchived = false,
  }) {
    final rows = _db.select(
      'SELECT $_sessionColumns FROM sessions '
      'WHERE (? IS NULL OR project_id = ?) AND (? = 1 OR archived = 0) '
      'ORDER BY created_at ASC, id ASC',
      [projectId, projectId, includeArchived ? 1 : 0],
    );
    return rows.map(_sessionFromRow).toList(growable: false);
  }

  /// Oldest eligible sessions, limited to the excess above [keep] unarchived,
  /// non-pinned sessions in each project. Active sessions and sessions with
  /// open (unchecked) notes count toward their project's minimum but cannot be
  /// archival candidates.
  List<Session> autoArchiveCandidates(DateTime cutoff, {required int keep}) {
    final ResultSet projects = _db.select(
      'SELECT project_id, COUNT(*) AS session_count FROM sessions '
      'WHERE archived = 0 AND pinned = 0 GROUP BY project_id '
      'HAVING COUNT(*) > ?',
      <Object?>[keep],
    );
    final List<Session> candidates = <Session>[];
    for (final Row project in projects) {
      final ResultSet rows = _db.select(
        'SELECT * FROM sessions '
        'WHERE project_id = ? AND archived = 0 AND pinned = 0 AND preparing = 0 '
        "AND status NOT IN ('running', 'waitingPermission') "
        'AND last_activity_at <= ? '
        'AND NOT EXISTS (SELECT 1 FROM session_notes '
        'WHERE session_id = sessions.id AND done = 0) '
        'AND COALESCE((SELECT timestamp FROM session_events '
        'WHERE session_id = sessions.id ORDER BY seq DESC LIMIT 1), '
        'last_activity_at) <= ? ORDER BY last_activity_at, id LIMIT ?',
        <Object?>[
          project['project_id'],
          _ts(cutoff),
          _ts(cutoff),
          (project['session_count'] as int) - keep,
        ],
      );
      candidates.addAll(rows.map(_sessionFromRow));
    }
    return candidates;
  }

  // -------------------------------------------------------------------------
  // Session notes
  // -------------------------------------------------------------------------

  static const String _noteColumns =
      'n.id, n.session_id, s.project_id, n.text, n.done, n.created_at, '
      'n.updated_at, n.done_at';

  /// Notes oldest first, optionally limited to one session and/or to open
  /// (unchecked) notes.
  List<SessionNote> listNotes({String? sessionId, bool openOnly = false}) {
    final ResultSet rows = _db.select(
      'SELECT $_noteColumns FROM session_notes n '
      'JOIN sessions s ON s.id = n.session_id '
      'WHERE (? IS NULL OR n.session_id = ?) AND (? = 0 OR n.done = 0) '
      'ORDER BY n.created_at ASC, n.id ASC',
      <Object?>[sessionId, sessionId, openOnly ? 1 : 0],
    );
    return rows.map(_noteFromRow).toList(growable: false);
  }

  /// The note with [id], or null when unknown.
  SessionNote? getNote(String id) {
    final ResultSet rows = _db.select(
      'SELECT $_noteColumns FROM session_notes n '
      'JOIN sessions s ON s.id = n.session_id WHERE n.id = ?',
      <Object?>[id],
    );
    return rows.isEmpty ? null : _noteFromRow(rows.first);
  }

  void insertNote(SessionNote note) {
    _db.execute(
      'INSERT INTO session_notes (id, session_id, text, done, created_at, '
      'updated_at, done_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        note.id,
        note.sessionId,
        note.text,
        note.done ? 1 : 0,
        _ts(note.createdAt),
        _ts(note.updatedAt),
        note.doneAt == null ? null : _ts(note.doneAt!),
      ],
    );
  }

  /// Replaces the text and checked state of an existing note.
  void updateNote(SessionNote note) {
    _db.execute(
      'UPDATE session_notes SET text = ?, done = ?, updated_at = ?, '
      'done_at = ? WHERE id = ?',
      <Object?>[
        note.text,
        note.done ? 1 : 0,
        _ts(note.updatedAt),
        note.doneAt == null ? null : _ts(note.doneAt!),
        note.id,
      ],
    );
    if (_db.updatedRows == 0) {
      throw DaemonError(kErrNotFound, 'Note not found: ${note.id}');
    }
  }

  /// Removes [id]; false when it did not exist.
  bool deleteNote(String id) {
    _db.execute('DELETE FROM session_notes WHERE id = ?', <Object?>[id]);
    return _db.updatedRows > 0;
  }

  SessionNote _noteFromRow(Row row) => SessionNote(
    id: row['id'] as String,
    sessionId: row['session_id'] as String,
    projectId: row['project_id'] as String,
    text: row['text'] as String,
    done: (row['done'] as int) != 0,
    createdAt: _fromTs(row['created_at'] as int),
    updatedAt: _fromTs(row['updated_at'] as int),
    doneAt: row['done_at'] == null ? null : _fromTs(row['done_at']! as int),
  );

  /// The session with [id], or null when unknown.
  Session? getSession(String id) {
    final rows = _db.select(
      'SELECT $_sessionColumns FROM sessions WHERE id = ?',
      [id],
    );
    if (rows.isEmpty) return null;
    return _sessionFromRow(rows.first);
  }

  /// Replaces the row for [session] (must already exist).
  void updateSession(Session session) {
    _db.execute(
      'UPDATE sessions SET project_id = ?, provider_id = ?, title = ?, '
      'status = ?, mode = ?, model = ?, models = ?, cwd = ?, base_branch = ?, '
      'thinking_level = ?, thinking_levels = ?, sandbox_mode = ?, '
      'yolo = ?, preparing = ?, preparation_step = ?, short_prompt = ?, completion_revision = ?, done = ?, archived = ?, pinned = ?, '
      'created_by_buddy_id = ?, created_by_buddy_name = ?, '
      'created_at = ?, last_activity_at = ?, updated_at = ? WHERE id = ?',
      [
        session.projectId,
        session.providerId,
        session.title,
        session.status.wire,
        'build',
        session.model,
        jsonEncode(session.models),
        session.cwd,
        session.baseBranch,
        session.thinkingLevel,
        jsonEncode(session.thinkingLevels),
        session.sandboxMode?.wire,
        session.yolo ? 1 : 0,
        session.preparing ? 1 : 0,
        session.preparationStep,
        session.shortPrompt ? 1 : 0,
        session.completionRevision,
        session.done ? 1 : 0,
        session.archived ? 1 : 0,
        session.pinned ? 1 : 0,
        session.createdByBuddyId,
        session.createdByBuddyName,
        _ts(session.createdAt),
        _ts(session.lastActivityAt),
        _ts(session.updatedAt),
        session.id,
      ],
    );
    if (_db.updatedRows == 0) {
      throw DaemonError(kErrNotFound, 'Session not found: ${session.id}');
    }
    _search.schedule();
  }

  /// UTF-8 event payload bytes and attachment payload bytes, without reading
  /// whole transcripts into Dart. SQLite pages may be reused after deletion.
  ({int transcriptBytes, int attachmentBytes}) sessionStorageBytes(String id) {
    final int transcripts =
        _db.select(
              'SELECT COALESCE(SUM(length(CAST(json AS BLOB))), 0) AS bytes '
              'FROM session_events WHERE session_id = ?',
              <Object?>[id],
            ).single['bytes']
            as int;
    final int attachments =
        _db.select(
              'SELECT COALESCE(SUM(size), 0) AS bytes '
              'FROM attachments WHERE session_id = ?',
              <Object?>[id],
            ).single['bytes']
            as int;
    return (transcriptBytes: transcripts, attachmentBytes: attachments);
  }

  /// Permanently removes a session and (via cascade) its events and attachments.
  void deleteSession(String id) {
    _db.execute('DELETE FROM sessions WHERE id = ?', [id]);
    final Directory files = Directory(_sessionFilesPath(id));
    if (files.existsSync()) files.deleteSync(recursive: true);
  }

  /// Persists the provider-side session id for [sessionId] so the provider
  /// can resume it after a daemon restart. The legacy SQLite column remains
  /// `acp_session_id` to preserve existing databases.
  /// Throws `DaemonError(kErrNotFound)` for an unknown id.
  void setProviderSessionId(String sessionId, String providerSessionId) {
    _db.execute('UPDATE sessions SET acp_session_id = ? WHERE id = ?', [
      providerSessionId,
      sessionId,
    ]);
    if (_db.updatedRows == 0) {
      throw DaemonError(kErrNotFound, 'Session not found: $sessionId');
    }
  }

  /// Ante's upstream identity, kept separate from the public harness/model.
  /// Legacy forks retain a native session id to resolve the provider lazily.
  ({String? provider, String? sourceSessionId}) anteProviderOf(
    String sessionId,
  ) {
    final rows = _db.select(
      'SELECT ante_provider, ante_provider_session_id FROM sessions WHERE id = ?',
      [sessionId],
    );
    if (rows.isEmpty) return (provider: null, sourceSessionId: null);
    return (
      provider: rows.first['ante_provider'] as String?,
      sourceSessionId: rows.first['ante_provider_session_id'] as String?,
    );
  }

  void setAnteProvider(
    String sessionId,
    String? provider, {
    String? sourceSessionId,
  }) {
    _db.execute(
      'UPDATE sessions SET ante_provider = ?, ante_provider_session_id = ? WHERE id = ?',
      [provider, sourceSessionId, sessionId],
    );
    if (_db.updatedRows == 0) {
      throw DaemonError(kErrNotFound, 'Session not found: $sessionId');
    }
  }

  /// Persists a fork and its copied history atomically, with one disk commit.
  /// [copyHistory] must be synchronous and must not start another transaction.
  void insertFork(
    Session session,
    int throughSeq,
    void Function() copyHistory, {
    String? providerSessionId,
  }) {
    _db.execute('BEGIN');
    try {
      insertSession(session);
      copyHistory();
      setForkContextSeq(
        session.id,
        providerSessionId == null ? throughSeq : null,
      );
      if (providerSessionId != null) {
        setProviderSessionId(session.id, providerSessionId);
      }
      _db.execute('COMMIT');
    } on Object {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// The stored provider-side session id for [sessionId]; null for unknown
  /// sessions, forks awaiting their first send, and sessions persisted before
  /// resume support existed.
  String? providerSessionIdOf(String sessionId) {
    final rows = _db.select(
      'SELECT acp_session_id FROM sessions WHERE id = ?',
      [sessionId],
    );
    if (rows.isEmpty) return null;
    return rows.first['acp_session_id'] as String?;
  }

  /// The copied-history boundary that must be supplied as inherited context
  /// with this session's first new provider turn. Null for ordinary sessions
  /// and forks whose handoff has completed.
  int? forkContextSeqOf(String sessionId) {
    final rows = _db.select(
      'SELECT fork_context_seq FROM sessions WHERE id = ?',
      [sessionId],
    );
    if (rows.isEmpty) return null;
    return rows.first['fork_context_seq'] as int?;
  }

  /// Sets or clears the pending fork-context boundary for [sessionId].
  void setForkContextSeq(String sessionId, int? seq) {
    _db.execute('UPDATE sessions SET fork_context_seq = ? WHERE id = ?', [
      seq,
      sessionId,
    ]);
    if (_db.updatedRows == 0) {
      throw DaemonError(kErrNotFound, 'Session not found: $sessionId');
    }
  }

  /// Indexed literal text search used by the public client. Queries return
  /// bounded excerpts and keyset pages; no history is loaded by the client.
  Future<SessionSearchPage> searchSessionText({
    required String query,
    String? projectId,
    bool includeArchived = false,
    int limit = 50,
    SessionSearchCursor? cursor,
  }) async {
    final String text = query.trim();
    if (text.runes.length < sessionSearchMinLength ||
        text.length > sessionSearchMaxLength ||
        text.contains('\u0000')) {
      throw DaemonError(
        -32602,
        'query must contain 3–256 characters without NUL',
      );
    }
    if (limit < 1 || limit > 100) {
      throw DaemonError(-32602, 'limit must be between 1 and 100');
    }
    final SearchRows matches = await _search.search(
      query: text,
      projectId: projectId,
      includeArchived: includeArchived,
      limit: limit,
      cursor: cursor,
    );
    final List<SessionSearchResult> results = matches.rows
        .take(limit)
        .map(
          (Map<String, Object?> row) => SessionSearchResult(
            session: _sessionFromRow(row),
            projectName: row['project_name'] as String?,
            excerpt: sessionSearchExcerpt(row['search_text'] as String, text),
          ),
        )
        .toList(growable: false);
    final Session? last = results.lastOrNull?.session;
    return SessionSearchPage(
      results: results,
      indexing: matches.indexing,
      nextCursor: matches.rows.length > limit && last != null
          ? SessionSearchCursor(
              lastActivityAt: last.lastActivityAt,
              id: last.id,
            )
          : null,
    );
  }

  /// Searches sessions by title and persisted event JSON. Archived sessions
  /// are omitted unless [includeArchived] is true. Results exclude the
  /// caller's own session and include a short matching conversation excerpt
  /// so an MCP caller can decide what to inspect.
  List<Map<String, Object?>> searchSessions({
    required String query,
    required String excludeSessionId,
    String? projectId,
    bool includeArchived = false,
    int limit = 20,
  }) {
    final String needle = query.toLowerCase();
    final rows = _db.select(
      'SELECT s.id, s.project_id, p.name AS project_name, s.provider_id, '
      's.title, s.status, s.mode, s.archived, s.updated_at '
      'FROM sessions s JOIN projects p ON p.id = s.project_id '
      'WHERE s.id != ? AND (? = 1 OR s.archived = 0) '
      'AND (? IS NULL OR s.project_id = ?) '
      "AND (? = '' OR instr(lower(s.title), ?) > 0 OR EXISTS ("
      'SELECT 1 FROM session_events e WHERE e.session_id = s.id '
      'AND instr(lower(e.json), ?) > 0)) '
      'ORDER BY s.updated_at DESC LIMIT ?',
      <Object?>[
        excludeSessionId,
        includeArchived ? 1 : 0,
        projectId,
        projectId,
        needle,
        needle,
        needle,
        limit,
      ],
    );
    return rows
        .map((row) {
          final String id = row['id'] as String;
          return <String, Object?>{
            'id': id,
            'projectId': row['project_id'] as String,
            'projectName': row['project_name'] as String,
            'providerId': row['provider_id'] as String,
            'title': row['title'] as String,
            'status': row['status'] as String,
            'archived': (row['archived'] as int) != 0,
            'updatedAt': _fromTs(row['updated_at'] as int).toIso8601String(),
            'excerpt': _sessionSearchExcerpt(id, needle),
          };
        })
        .toList(growable: false);
  }

  String _sessionSearchExcerpt(String sessionId, String needle) {
    final rows = _db.select(
      'SELECT json FROM session_events WHERE session_id = ? '
      "AND (? = '' OR instr(lower(json), ?) > 0) "
      'ORDER BY seq DESC LIMIT 20',
      <Object?>[sessionId, needle, needle],
    );
    for (final row in rows) {
      final json = jsonDecode(row['json'] as String) as Map<String, Object?>;
      final Object? rawText = switch (json['type']) {
        'userMessage' ||
        'agentMessageChunk' ||
        'agentThoughtChunk' => json['text'],
        'sessionError' => json['message'],
        _ => null,
      };
      if (rawText is! String || rawText.isEmpty) continue;
      final String text = rawText.replaceAll(RegExp(r'\s+'), ' ').trim();
      return text.length <= 240 ? text : '${text.substring(0, 237)}...';
    }
    return '';
  }

  // -------------------------------------------------------------------------
  // Session events
  // -------------------------------------------------------------------------

  /// Whether [sessionId] has accepted a user message — the marker that the
  /// provider's thread has seen a turn and therefore has a rollout worth
  /// resuming. Provider noise (usage, activity snapshots) must not count:
  /// Codex drops the rollout when its app-server exits before the first
  /// turn even when such events were already persisted.
  bool hasUserMessage(String sessionId) => _db.select(
    "SELECT 1 FROM session_events WHERE session_id = ? "
    "AND json_extract(json, '\$.type') = 'userMessage' LIMIT 1",
    <Object?>[sessionId],
  ).isNotEmpty;

  void recordAnteTurn(String sessionId, String turnId) {
    final rows = _db.select(
      "SELECT MAX(seq) AS seq FROM session_events WHERE session_id = ? "
      "AND json_extract(json, '\$.type') = 'userMessage'",
      [sessionId],
    );
    final int? seq = rows.first['seq'] as int?;
    if (seq != null) {
      _db.execute('INSERT OR REPLACE INTO ante_turns VALUES (?, ?, ?)', [
        sessionId,
        seq,
        turnId,
      ]);
    }
  }

  ({int seq, String turnId})? anteTurn(String sessionId, int? seq) {
    final rows = _db.select(
      'SELECT seq, turn_id FROM ante_turns WHERE session_id = ? '
      '${seq == null ? '' : 'AND seq = ? '}ORDER BY seq DESC LIMIT 1',
      <Object?>[sessionId, ?seq],
    );
    if (rows.isEmpty) return null;
    return (
      seq: rows.first['seq'] as int,
      turnId: rows.first['turn_id'] as String,
    );
  }

  ({int seq, String turnId})? nextAnteTurn(String sessionId, int afterSeq) {
    final rows = _db.select(
      'SELECT seq, turn_id FROM ante_turns WHERE session_id = ? AND seq > ? ORDER BY seq LIMIT 1',
      [sessionId, afterSeq],
    );
    if (rows.isEmpty) return null;
    return (
      seq: rows.first['seq'] as int,
      turnId: rows.first['turn_id'] as String,
    );
  }

  void copyAnteTurns(String sourceId, String targetId, int throughSeq) {
    _db.execute(
      'INSERT INTO ante_turns (session_id, seq, turn_id) '
      'SELECT ?, seq, turn_id FROM ante_turns WHERE session_id = ? AND seq <= ?',
      [targetId, sourceId, throughSeq],
    );
  }

  void clearAnteTurns(String sessionId) {
    _db.execute('DELETE FROM ante_turns WHERE session_id = ?', [sessionId]);
  }

  SessionEvent rewindHistory(String sessionId, int beforeSeq) {
    final int markerSeq = nextSeq(sessionId);
    _db.execute('BEGIN');
    try {
      _db.execute(
        'DELETE FROM session_events WHERE session_id = ? AND seq >= ?',
        [sessionId, beforeSeq],
      );
      _db.execute('DELETE FROM ante_turns WHERE session_id = ? AND seq >= ?', [
        sessionId,
        beforeSeq,
      ]);
      final event = appendEvent(
        sessionId,
        markerSeq,
        HistoryRewoundEvent(beforeSeq: beforeSeq),
      );
      _db.execute('COMMIT');
      return event;
    } on Object {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// The next sequence number for [sessionId] (`max(seq) + 1`, starting at 1).
  int nextSeq(String sessionId) {
    final rows = _db.select(
      'SELECT COALESCE(MAX(seq), 0) + 1 AS next FROM session_events '
      'WHERE session_id = ?',
      [sessionId],
    );
    return rows.first['next'] as int;
  }

  /// Persists [event] with the given [seq] and a "now" timestamp, returning
  /// the fully-populated event (seq + timestamp set) for broadcasting.
  SessionEvent appendEvent(String sessionId, int seq, SessionEvent event) {
    final timestamp = DateTime.now().toUtc();
    final json = event.toJson()
      ..['seq'] = seq
      ..['timestamp'] = timestamp.toIso8601String();
    _db.execute(
      'INSERT INTO session_events (session_id, seq, timestamp, json) '
      'VALUES (?, ?, ?, ?)',
      [sessionId, seq, _ts(timestamp), jsonEncode(json)],
    );
    _search.schedule();
    return SessionEvent.fromJson(json);
  }

  /// The event at exactly [seq], or null when that sequence is absent.
  SessionEvent? eventAt(String sessionId, int seq) {
    final rows = _db.select(
      'SELECT json FROM session_events WHERE session_id = ? AND seq = ?',
      [sessionId, seq],
    );
    if (rows.isEmpty) return null;
    return SessionEvent.fromJson(
      jsonDecode(rows.first['json'] as String) as Map<String, Object?>,
    );
  }

  /// Every event from the start of [sessionId] through [throughSeq],
  /// inclusive and ordered ascending. Used only when materializing a fork.
  List<SessionEvent> eventsThrough(String sessionId, int throughSeq) {
    final rows = _db.select(
      'SELECT json FROM session_events '
      'WHERE session_id = ? AND seq <= ? ORDER BY seq ASC',
      [sessionId, throughSeq],
    );
    return rows
        .map(
          (row) => SessionEvent.fromJson(
            jsonDecode(row['json'] as String) as Map<String, Object?>,
          ),
        )
        .toList(growable: false);
  }

  /// Events of [sessionId] in ascending `seq` order.
  ///
  /// Without [beforeSeq] this returns the newest page; with it, the page of
  /// events strictly below that sequence. `hasMore` reports whether an older
  /// page exists. The default [limit] is 200; there is no hard cap here (the
  /// callers enforce protocol limits).
  static const int _maxHistoryEventBytes = 512 * 1024;

  // Older daemons accidentally embedded AttachmentData payloads in user
  // events. Strip those redundant bytes inside SQLite before applying the
  // history cap, so existing messages remain readable without loading blobs
  // into Dart. The authoritative payload stays in the attachments table.
  // Re-tag the scalar subquery with json() so json_set inserts an array,
  // even when SQLite does not preserve the subquery's JSON subtype.
  ResultSet _historyRows(
    String sessionId, {
    required int limit,
    int? beforeSeq,
    int? afterSeq,
    bool transcriptOnly = false,
  }) {
    final String filter = transcriptOnly
        ? r"AND json_extract(json, '$.type') IN "
              "('userMessage', 'agentMessageChunk', 'sessionError') "
        : '';
    return _db.select(
      r'''WITH history AS (
      SELECT seq, timestamp,
        CASE WHEN json_extract(json, '$.type') = 'userMessage'
          AND json_type(json, '$.attachments') = 'array'
        THEN json_set(json, '$.attachments', json((
          SELECT json_group_array(json_remove(value, '$.data'))
          FROM json_each(session_events.json, '$.attachments')
        ))) ELSE json END AS json
      FROM session_events
      WHERE session_id = ?
        AND (? IS NULL OR seq < ?)
        AND (? IS NULL OR seq > ?)
    '''
      '$filter'
      'ORDER BY seq DESC LIMIT ?) '
      'SELECT seq, timestamp, '
      'CASE WHEN length(CAST(json AS BLOB)) > ? '
      'THEN NULL ELSE json END AS json, '
      'length(CAST(json AS BLOB)) AS json_bytes, '
      'substr(json, 1, 64) AS json_prefix FROM history ORDER BY seq DESC',
      [
        sessionId,
        beforeSeq,
        beforeSeq,
        afterSeq,
        afterSeq,
        limit + 1,
        _maxHistoryEventBytes,
      ],
    );
  }

  ({List<SessionEvent> events, bool hasMore}) listEvents(
    String sessionId, {
    int limit = 200,
    int? beforeSeq,
    int? afterSeq,
  }) {
    final rows = _historyRows(
      sessionId,
      limit: limit,
      beforeSeq: beforeSeq,
      afterSeq: afterSeq,
    );
    final hasMore = rows.length > limit;
    final kept = hasMore ? rows.sublist(0, limit) : rows;
    final events = kept.reversed
        .map((row) {
          final String? encoded = row['json'] as String?;
          if (encoded != null) {
            return SessionEvent.fromJson(
              jsonDecode(encoded) as Map<String, Object?>,
            );
          }
          final int bytes = row['json_bytes'] as int;
          final String prefix = row['json_prefix'] as String;
          if (prefix.contains('"type":"toolCall"')) {
            return AgentActivityEvent(
              activity: AgentActivity(
                id: 'speeddial-oversized-tool-history',
                kind: 'history',
                title: 'Large tool output omitted from history',
                status: AgentActivityStatus.completed,
                details: <String>[
                  'Original snapshot: ${_formatByteCount(bytes)}',
                ],
              ),
              seq: row['seq'] as int,
              timestamp: _fromTs(row['timestamp'] as int),
            );
          }
          return SessionErrorEvent(
            message:
                'Oversized history event omitted (${_formatByteCount(bytes)}).',
            seq: row['seq'] as int,
            timestamp: _fromTs(row['timestamp'] as int),
          );
        })
        .toList(growable: false);
    return (events: events, hasMore: hasMore);
  }

  /// Message-oriented events of [sessionId] in ascending `seq` order.
  ///
  /// Uses the same newest-page / [beforeSeq] cursor semantics as [listEvents],
  /// but omits thoughts, tool calls, plans, usage, and lifecycle events. This
  /// keeps MCP transcript browsing bounded without exposing hidden reasoning
  /// or verbose tool payloads.
  ({List<SessionEvent> events, bool hasMore}) listTranscriptEvents(
    String sessionId, {
    int limit = 50,
    int? beforeSeq,
  }) {
    final rows = _historyRows(
      sessionId,
      limit: limit,
      beforeSeq: beforeSeq,
      transcriptOnly: true,
    );
    final bool hasMore = rows.length > limit;
    final kept = hasMore ? rows.sublist(0, limit) : rows;
    final List<SessionEvent> events = kept.reversed
        .map((row) {
          final String? encoded = row['json'] as String?;
          if (encoded != null) {
            return SessionEvent.fromJson(
              jsonDecode(encoded) as Map<String, Object?>,
            );
          }
          final int bytes = row['json_bytes'] as int;
          return SessionErrorEvent(
            message:
                'Oversized transcript event omitted (${_formatByteCount(bytes)}).',
            seq: row['seq'] as int,
            timestamp: _fromTs(row['timestamp'] as int),
          );
        })
        .toList(growable: false);
    return (events: events, hasMore: hasMore);
  }

  void dispose() {
    try {
      _search.dispose();
      _db.close();
      if (_ownsFiles) {
        final Directory files = Directory(filesPath);
        if (files.existsSync()) files.deleteSync(recursive: true);
      }
    } finally {
      _ownership?.dispose();
    }
  }

  // -------------------------------------------------------------------------
  // Attachments
  // -------------------------------------------------------------------------

  /// Persists [attachment] for [sessionId], storing its base64 payload as a
  /// BLOB. The caller (the engine) has already validated the base64 and the
  /// size caps; a malformed payload here would surface as a
  /// [FormatException] from `base64Decode`.
  void insertAttachment(String sessionId, AttachmentData attachment) {
    _db.execute(
      'INSERT INTO attachments (id, session_id, name, mime_type, size, data) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      [
        attachment.id,
        sessionId,
        attachment.name,
        attachment.mimeType,
        attachment.size,
        base64Decode(attachment.data),
      ],
    );
  }

  /// Persists [attachment] for [sessionId] as a file-backed attachment by
  /// moving (or, with [copy], copying) [source] into the session's files
  /// directory. The stored file is read-only; [attachmentFile] returns it.
  String insertFileAttachment(
    String sessionId,
    Attachment attachment,
    String source, {
    bool copy = false,
  }) {
    final String target = _attachmentFilePath(sessionId, attachment);
    final Directory directory = File(target).parent
      ..createSync(recursive: true);
    if (copy) {
      File(source).copySync(target);
    } else {
      File(source).renameSync(target);
    }
    _makeReadOnly(target);
    try {
      _db.execute(
        'INSERT INTO attachments '
        '(id, session_id, name, mime_type, size, data, path) '
        "VALUES (?, ?, ?, ?, ?, X'', ?)",
        [
          attachment.id,
          sessionId,
          attachment.name,
          attachment.mimeType,
          attachment.size,
          target,
        ],
      );
    } on Object {
      directory.deleteSync(recursive: true);
      rethrow;
    }
    return target;
  }

  /// Writes a read-only on-disk copy of the inline [attachment] for agents
  /// that can only reach it by path, and returns that path. The database row
  /// stays the source of truth, so `attachments.read` and forks are unaffected;
  /// the copy lives in the session's files directory and is deleted with it.
  String writeAttachmentCopy(String sessionId, AttachmentData attachment) {
    final String target = _attachmentFilePath(sessionId, attachment);
    final File file = File(target);
    if (file.existsSync()) return target;
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(base64Decode(attachment.data), flush: true);
    _makeReadOnly(target);
    return target;
  }

  /// The on-disk path of a file-backed attachment, or null when the
  /// attachment is unknown or stored inline.
  String? attachmentFile(String sessionId, String attachmentId) {
    final rows = _db.select(
      'SELECT path FROM attachments WHERE session_id = ? AND id = ?',
      [sessionId, attachmentId],
    );
    if (rows.isEmpty) return null;
    return rows.first['path'] as String?;
  }

  String _sessionFilesPath(String sessionId) =>
      p.join(filesPath, 'attachments', sessionId);

  String _attachmentFilePath(String sessionId, Attachment attachment) {
    final String safeName = attachment.name.replaceAll(
      RegExp(r'[/\\\x00]'),
      '_',
    );
    return p.join(
      _sessionFilesPath(sessionId),
      attachment.id,
      safeName.isEmpty || safeName == '.' || safeName == '..'
          ? 'attachment'
          : safeName,
    );
  }

  void _makeReadOnly(String path) {
    if (!Platform.isLinux && !Platform.isMacOS) return;
    try {
      Process.runSync('chmod', <String>['0400', path]);
    } on ProcessException {
      // Best-effort; the directory is already private.
    }
  }

  /// The stored attachment of [sessionId] with [attachmentId], or null when
  /// unknown (payload re-encoded to base64). A file-backed attachment (see
  /// [attachmentFile]) has an empty [AttachmentData.data].
  AttachmentData? getAttachment(String sessionId, String attachmentId) {
    final rows = _db.select(
      'SELECT id, name, mime_type, size, data FROM attachments '
      'WHERE session_id = ? AND id = ?',
      [sessionId, attachmentId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return AttachmentData(
      id: row['id'] as String,
      name: row['name'] as String,
      mimeType: row['mime_type'] as String,
      size: row['size'] as int,
      data: base64Encode(row['data'] as List<int>),
    );
  }

  // -------------------------------------------------------------------------
  // Row mapping
  // -------------------------------------------------------------------------

  Project _projectFromRow(Row row) => Project(
    id: row['id'] as String,
    name: row['name'] as String,
    path: row['path'] as String,
    addedAt: _fromTs(row['added_at'] as int),
    lastActiveAt: _fromTs(row['last_active_at'] as int),
  );

  Session _sessionFromRow(Map<String, Object?> row) => Session(
    id: row['id'] as String,
    projectId: row['project_id'] as String,
    providerId: row['provider_id'] as String,
    title: row['title'] as String,
    status: SessionStatus.parse(row['status'] as String),
    model: row['model'] as String?,
    models: _models(row['models'] as String?),
    cwd: row['cwd'] as String,
    baseBranch: row['base_branch'] as String?,
    thinkingLevel: row['thinking_level'] as String?,
    thinkingLevels: _thinkingLevels(row['thinking_levels'] as String?),
    sandboxMode: row['sandbox_mode'] == null
        ? null
        : SessionSandboxMode.parse(row['sandbox_mode']! as String),
    yolo: (row['yolo'] as int? ?? 0) != 0,
    shortPrompt: (row['short_prompt'] as int? ?? 0) != 0,
    preparing: (row['preparing'] as int? ?? 0) != 0,
    preparationStep: row['preparation_step'] as String?,
    completionRevision: row['completion_revision'] as int? ?? 0,
    done: (row['done'] as int? ?? 0) != 0,
    createdByBuddyId: row['created_by_buddy_id'] as String?,
    createdByBuddyName: row['created_by_buddy_name'] as String?,
    pinned: (row['pinned'] as int) != 0,
    archived: (row['archived'] as int) != 0,
    createdAt: _fromTs(row['created_at'] as int),
    lastActivityAt: _fromTs(
      (row['last_activity_at'] as int?) ?? row['updated_at'] as int,
    ),
    updatedAt: _fromTs(row['updated_at'] as int),
  );

  /// Decodes a stored `models` JSON-array string; anything malformed
  /// degrades to an empty list.
  static List<String> _models(String? raw) {
    if (raw == null) return const <String>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.whereType<String>().toList(growable: false);
      }
    } on FormatException {
      // Malformed row; fall through to the empty list.
    }
    return const <String>[];
  }

  /// Decodes a stored `thinking_levels` JSON-array string; anything
  /// malformed degrades to an empty list.
  static List<String> _thinkingLevels(String? raw) {
    if (raw == null) return const <String>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.whereType<String>().toList(growable: false);
      }
    } on FormatException {
      // Malformed row; fall through to the empty list.
    }
    return const <String>[];
  }

  static String _formatByteCount(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
  }

  // -------------------------------------------------------------------------
  // Buddies (trusted daemon-side config & watcher approval hashes)
  // -------------------------------------------------------------------------

  List<StoredBuddyConfig> listBuddyConfigs() {
    final ResultSet rows = _db.select(
      'SELECT * FROM buddies ORDER BY created_at ASC, id ASC',
    );
    return <StoredBuddyConfig>[
      for (final Row row in rows) _buddyConfigFromRow(row),
    ];
  }

  StoredBuddyConfig? getBuddyConfig(String id) {
    final ResultSet rows = _db.select(
      'SELECT * FROM buddies WHERE id = ?',
      <Object?>[id],
    );
    if (rows.isEmpty) return null;
    return _buddyConfigFromRow(rows.first);
  }

  void insertBuddyConfig(StoredBuddyConfig config) {
    _db.execute(
      '''
      INSERT INTO buddies (
        id, name, persona, color, provider_id, model, models, thinking_level,
        thinking_levels, sub_session_provider_id, sub_session_model,
        sub_session_thinking_level, voice_model, voice_name, heartbeat_minutes,
        session_idle_minutes, max_context_tokens, max_session_turns,
        quiet_hours_start, quiet_hours_end, auto_approve_watchers, paused,
        unread_count, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''',
      <Object?>[
        config.id,
        config.name,
        config.persona,
        config.color,
        config.providerId,
        config.model,
        jsonEncode(config.models),
        config.thinkingLevel,
        jsonEncode(config.thinkingLevels),
        config.subSessionProviderId,
        config.subSessionModel,
        config.subSessionThinkingLevel,
        config.voiceModel,
        config.voiceName,
        config.heartbeatMinutes,
        config.sessionIdleMinutes,
        config.maxContextTokens,
        config.maxSessionTurns,
        config.quietHoursStart,
        config.quietHoursEnd,
        config.autoApproveWatchers ? 1 : 0,
        config.paused ? 1 : 0,
        config.unreadCount,
        _ts(config.createdAt),
        _ts(config.updatedAt),
      ],
    );
  }

  void updateBuddyConfig(StoredBuddyConfig config) {
    _db.execute(
      '''
      UPDATE buddies SET
        name = ?, persona = ?, color = ?, provider_id = ?, model = ?, models = ?,
        thinking_level = ?, thinking_levels = ?,
        sub_session_provider_id = ?, sub_session_model = ?,
        sub_session_thinking_level = ?, voice_model = ?, voice_name = ?,
        heartbeat_minutes = ?,
        session_idle_minutes = ?, max_context_tokens = ?, max_session_turns = ?,
        quiet_hours_start = ?, quiet_hours_end = ?, auto_approve_watchers = ?,
        paused = ?, unread_count = ?, updated_at = ?
      WHERE id = ?
      ''',
      <Object?>[
        config.name,
        config.persona,
        config.color,
        config.providerId,
        config.model,
        jsonEncode(config.models),
        config.thinkingLevel,
        jsonEncode(config.thinkingLevels),
        config.subSessionProviderId,
        config.subSessionModel,
        config.subSessionThinkingLevel,
        config.voiceModel,
        config.voiceName,
        config.heartbeatMinutes,
        config.sessionIdleMinutes,
        config.maxContextTokens,
        config.maxSessionTurns,
        config.quietHoursStart,
        config.quietHoursEnd,
        config.autoApproveWatchers ? 1 : 0,
        config.paused ? 1 : 0,
        config.unreadCount,
        _ts(config.updatedAt),
        config.id,
      ],
    );
  }

  void incrementBuddyUnread(String id, {int delta = 1}) {
    _db.execute(
      'UPDATE buddies SET unread_count = unread_count + ?, updated_at = ? WHERE id = ?',
      <Object?>[delta, _ts(DateTime.now().toUtc()), id],
    );
  }

  void clearBuddyUnread(String id) {
    _db.execute(
      'UPDATE buddies SET unread_count = 0, updated_at = ? WHERE id = ?',
      <Object?>[_ts(DateTime.now().toUtc()), id],
    );
  }

  bool deleteBuddyConfig(String id) {
    for (final McpServerProfile profile in listMcpServers()) {
      if (!profile.buddyIds.contains(id)) continue;
      final List<String> remaining = profile.buddyIds
          .where((String value) => value != id)
          .toList();
      if (remaining.isEmpty && profile.projectIds.isEmpty) {
        deleteMcpServer(profile.id);
      } else {
        _db.execute(
          'UPDATE mcp_servers SET buddy_ids = ? WHERE id = ?',
          <Object?>[jsonEncode(remaining), profile.id],
        );
      }
    }
    _db.execute('DELETE FROM buddies WHERE id = ?', <Object?>[id]);
    return _db.updatedRows > 0;
  }

  Map<String, String> listBuddyWatcherApprovals(String buddyId) {
    final ResultSet rows = _db.select(
      'SELECT watcher_id, script_sha256 FROM buddy_watcher_approvals WHERE buddy_id = ?',
      <Object?>[buddyId],
    );
    return <String, String>{
      for (final Row row in rows)
        row['watcher_id']! as String: row['script_sha256']! as String,
    };
  }

  String? getBuddyWatcherApprovalHash(String buddyId, String watcherId) {
    final ResultSet rows = _db.select(
      'SELECT script_sha256 FROM buddy_watcher_approvals WHERE buddy_id = ? AND watcher_id = ?',
      <Object?>[buddyId, watcherId],
    );
    if (rows.isEmpty) return null;
    return rows.first['script_sha256'] as String?;
  }

  void setBuddyWatcherApprovalHash(
    String buddyId,
    String watcherId,
    String scriptSha256,
  ) {
    _db.execute(
      '''
      INSERT INTO buddy_watcher_approvals (buddy_id, watcher_id, script_sha256, approved_at)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(buddy_id, watcher_id) DO UPDATE SET
        script_sha256 = excluded.script_sha256,
        approved_at = excluded.approved_at
      ''',
      <Object?>[buddyId, watcherId, scriptSha256, _ts(DateTime.now().toUtc())],
    );
  }

  void deleteBuddyWatcherApproval(String buddyId, String watcherId) {
    _db.execute(
      'DELETE FROM buddy_watcher_approvals WHERE buddy_id = ? AND watcher_id = ?',
      <Object?>[buddyId, watcherId],
    );
  }

  static StoredBuddyConfig _buddyConfigFromRow(Row row) => StoredBuddyConfig(
    id: row['id']! as String,
    name: row['name']! as String,
    persona: row['persona'] as String? ?? '',
    color: normalizeBuddyColor(row['color'] as String?),
    providerId: row['provider_id']! as String,
    model: row['model'] as String?,
    models: _models(row['models'] as String?),
    thinkingLevel: row['thinking_level'] as String?,
    thinkingLevels: _thinkingLevels(row['thinking_levels'] as String?),
    subSessionProviderId: row['sub_session_provider_id'] as String?,
    subSessionModel: row['sub_session_model'] as String?,
    subSessionThinkingLevel: row['sub_session_thinking_level'] as String?,
    voiceModel: row['voice_model'] as String?,
    voiceName: row['voice_name'] as String?,
    heartbeatMinutes:
        row['heartbeat_minutes'] as int? ?? kDefaultBuddyHeartbeatMinutes,
    sessionIdleMinutes:
        row['session_idle_minutes'] as int? ?? kDefaultBuddySessionIdleMinutes,
    maxContextTokens:
        row['max_context_tokens'] as int? ?? kDefaultBuddyMaxContextTokens,
    maxSessionTurns:
        row['max_session_turns'] as int? ?? kDefaultBuddyMaxSessionTurns,
    quietHoursStart: row['quiet_hours_start'] as String?,
    quietHoursEnd: row['quiet_hours_end'] as String?,
    autoApproveWatchers: (row['auto_approve_watchers'] as int? ?? 0) != 0,
    paused: (row['paused'] as int? ?? 0) != 0,
    unreadCount: row['unread_count'] as int? ?? 0,
    createdAt: _fromTs(row['created_at']! as int),
    updatedAt: _fromTs(row['updated_at']! as int),
  );

  static int _ts(DateTime value) => value.toUtc().microsecondsSinceEpoch;

  static DateTime _fromTs(int value) =>
      DateTime.fromMicrosecondsSinceEpoch(value).toUtc();
}
