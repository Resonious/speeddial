/// Isolated per-Buddy SQLite database (`<buddiesPath>/<id>/buddy.db`).
///
/// Designed explicitly for direct agent access via `sqlite3` (or Python/CLI):
/// - WAL mode + `PRAGMA busy_timeout = 5000` so concurrent daemon & agent
///   connections coexist safely.
/// - `STRICT` tables and ISO-8601 UTC text timestamps so ad-hoc SQL queries are
///   readable and easy to write.
/// - `messages_fts` (FTS5) automatically maintained via SQLite triggers so
///   full-text memory search works with zero extra daemon tools.
/// - `PRAGMA data_version` tracks writes performed by external connections
///   (such as the agent inserting memos, watchers, or direct messages).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:sqlite3/sqlite3.dart';

/// A clean user-facing message row stored in `buddy.db`'s `messages` table.
class BuddyMessageRecord {
  const BuddyMessageRecord({
    required this.id,
    required this.role,
    required this.content,
    required this.source,
    required this.turnId,
    required this.createdAt,
    this.watcherId,
    this.attachments = const <Attachment>[],
  });

  final int id;
  final String role; // 'user' | 'buddy'
  final String content;
  final String source; // 'user' | 'heartbeat' | 'watcher' | 'buddy'
  final String? watcherId;
  final String turnId;
  final List<Attachment> attachments;
  final DateTime createdAt;
}

/// Deduplicated tool-call record reconstructed from `events` + `turns` for
/// cross-session redundancy analysis.
class RecordedBuddyToolCall {
  const RecordedBuddyToolCall({
    required this.providerSessionId,
    required this.turnId,
    required this.source,
    required this.toolCallId,
    required this.title,
    this.kind,
    this.rawInput,
  });

  final String providerSessionId;
  final String turnId;
  final BuddyTurnSource source;
  final String toolCallId;
  final String title;
  final String? kind;
  final Map<String, Object?>? rawInput;
}

/// Raw watcher row from `buddy.db` before overlaying daemon-trusted approval.
class RawBuddyWatcher {
  const RawBuddyWatcher({
    required this.id,
    required this.name,
    required this.script,
    required this.intervalSeconds,
    required this.timeoutSeconds,
    required this.matchKind,
    required this.oneShot,
    required this.edgeTriggered,
    required this.cooldownSeconds,
    required this.enabled,
    required this.lastMatched,
    required this.consecutiveErrors,
    required this.createdAt,
    required this.updatedAt,
    this.cwd,
    this.matchValue,
    this.lastCheckedAt,
    this.lastTriggeredAt,
    this.lastExitCode,
    this.lastOutput,
  });

  final String id;
  final String name;
  final String script;
  final String? cwd;
  final int intervalSeconds;
  final int timeoutSeconds;
  final BuddyWatcherMatchKind matchKind;
  final String? matchValue;
  final bool oneShot;
  final bool edgeTriggered;
  final int cooldownSeconds;
  final bool enabled;
  final bool lastMatched;
  final DateTime? lastCheckedAt;
  final DateTime? lastTriggeredAt;
  final int? lastExitCode;
  final String? lastOutput;
  final int consecutiveErrors;
  final DateTime createdAt;
  final DateTime updatedAt;

  BuddyWatcher withApproval({required bool approved}) => BuddyWatcher(
    id: id,
    name: name,
    script: script,
    cwd: cwd,
    intervalSeconds: intervalSeconds,
    timeoutSeconds: timeoutSeconds,
    matchKind: matchKind,
    matchValue: matchValue,
    oneShot: oneShot,
    edgeTriggered: edgeTriggered,
    cooldownSeconds: cooldownSeconds,
    enabled: enabled,
    approved: approved,
    lastMatched: lastMatched,
    lastCheckedAt: lastCheckedAt,
    lastTriggeredAt: lastTriggeredAt,
    lastExitCode: lastExitCode,
    lastOutput: lastOutput,
    consecutiveErrors: consecutiveErrors,
    createdAt: createdAt,
    updatedAt: updatedAt,
  );
}

/// Attachment blob stored in `buddy.db` (or on disk under `<workspace>/attachments/`
/// when [path] is non-null).
class BuddyAttachmentBlob {
  const BuddyAttachmentBlob({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.size,
    required this.data,
    this.path,
  });

  final String id;
  final String name;
  final String mimeType;
  final int size;
  final Uint8List data;
  final String? path;
}

/// Manages one Buddy's isolated `buddy.db`.
class BuddyStore {
  BuddyStore(this.dbPath)
    : workspaceDir = p.dirname(dbPath),
      _db = _openDatabase(dbPath) {
    _init();
    _restrictPermissions();
  }

  final String dbPath;
  final String workspaceDir;
  final Database _db;
  bool _disposed = false;

  static Database _openDatabase(String dbPath) {
    Directory(p.dirname(dbPath)).createSync(recursive: true);
    return sqlite3.open(dbPath);
  }

  void _init() {
    _db.execute('PRAGMA journal_mode = WAL;');
    _db.execute('PRAGMA foreign_keys = ON;');
    _db.execute('PRAGMA busy_timeout = 5000;');

    _db.execute('''
      CREATE TABLE IF NOT EXISTS messages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        role TEXT NOT NULL CHECK (role IN ('user', 'buddy')),
        content TEXT NOT NULL,
        source TEXT NOT NULL DEFAULT 'buddy'
          CHECK (source IN ('user', 'heartbeat', 'watcher', 'sub_session', 'reflection', 'voice_call', 'buddy')),
        watcher_id TEXT,
        turn_id TEXT NOT NULL DEFAULT '',
        attachments_json TEXT NOT NULL DEFAULT '[]',
        created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
      ) STRICT;
    ''');

    _db.execute('''
      CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
        content,
        content='messages',
        content_rowid='id'
      );
    ''');

    _db.execute('''
      CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
        INSERT INTO messages_fts(rowid, content) VALUES (new.id, new.content);
      END;
    ''');
    _db.execute('''
      CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
        INSERT INTO messages_fts(messages_fts, rowid, content)
        VALUES ('delete', old.id, old.content);
      END;
    ''');
    _db.execute('''
      CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE ON messages BEGIN
        INSERT INTO messages_fts(messages_fts, rowid, content)
        VALUES ('delete', old.id, old.content);
        INSERT INTO messages_fts(rowid, content) VALUES (new.id, new.content);
      END;
    ''');

    _db.execute('''
      CREATE TABLE IF NOT EXISTS memos (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        key TEXT UNIQUE,
        content TEXT NOT NULL CHECK (length(content) <= $kMaxBuddyMemoLength),
        expires_at TEXT,
        created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
        updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
      ) STRICT;
    ''');

    _db.execute('''
      CREATE TABLE IF NOT EXISTS watchers (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        script TEXT NOT NULL,
        cwd TEXT,
        interval_seconds INTEGER NOT NULL DEFAULT 300
          CHECK (interval_seconds >= $kMinBuddyWatcherIntervalSeconds),
        timeout_seconds INTEGER NOT NULL DEFAULT 10
          CHECK (timeout_seconds BETWEEN 1 AND $kMaxBuddyWatcherTimeoutSeconds),
        match_kind TEXT NOT NULL DEFAULT 'non_empty'
          CHECK (match_kind IN (
            'exit_zero', 'exit_code', 'non_empty',
            'stdout_equals', 'stdout_contains', 'stdout_regex', 'on_change'
          )),
        match_value TEXT,
        one_shot INTEGER NOT NULL DEFAULT 1 CHECK (one_shot IN (0, 1)),
        edge_triggered INTEGER NOT NULL DEFAULT 1 CHECK (edge_triggered IN (0, 1)),
        cooldown_seconds INTEGER NOT NULL DEFAULT 300 CHECK (cooldown_seconds >= 0),
        enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
        last_matched INTEGER NOT NULL DEFAULT 0 CHECK (last_matched IN (0, 1)),
        last_checked_at TEXT,
        last_triggered_at TEXT,
        last_exit_code INTEGER,
        last_output TEXT,
        consecutive_errors INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
        updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
      ) STRICT;
    ''');

    _db.execute('''
      CREATE TABLE IF NOT EXISTS turns (
        id TEXT PRIMARY KEY,
        provider_session_id TEXT,
        provider_id TEXT NOT NULL,
        model TEXT,
        source TEXT NOT NULL CHECK (source IN ('user', 'heartbeat', 'watcher', 'sub_session', 'reflection', 'voice_call')),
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

    _db.execute('''
      CREATE TABLE IF NOT EXISTS events (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        turn_id TEXT NOT NULL,
        visible INTEGER NOT NULL DEFAULT 1 CHECK (visible IN (0, 1)),
        timestamp TEXT NOT NULL,
        json TEXT NOT NULL
      ) STRICT;
    ''');

    _db.execute('''
      CREATE TABLE IF NOT EXISTS attachments (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        mime_type TEXT NOT NULL,
        size INTEGER NOT NULL,
        data BLOB NOT NULL,
        path TEXT
      ) STRICT;
    ''');

    _db.execute('''
      CREATE TABLE IF NOT EXISTS config_snapshot (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        name TEXT NOT NULL,
        persona TEXT NOT NULL,
        provider_id TEXT NOT NULL,
        model TEXT,
        heartbeat_minutes INTEGER NOT NULL,
        session_idle_minutes INTEGER NOT NULL,
        max_context_tokens INTEGER NOT NULL,
        max_session_turns INTEGER NOT NULL,
        quiet_hours_start TEXT,
        quiet_hours_end TEXT,
        paused INTEGER NOT NULL,
        updated_at TEXT NOT NULL
      ) STRICT;
    ''');
    _migrateSourceConstraints();
    _migrateAttachmentsTable();
  }

  void _migrateAttachmentsTable() {
    final ResultSet cols = _db.select('PRAGMA table_info(attachments)');
    final Set<String> names = <String>{
      for (final Row row in cols) row['name']! as String,
    };
    if (!names.contains('path')) {
      _db.execute('ALTER TABLE attachments ADD COLUMN path TEXT');
    }
  }

  /// Migrates pre-existing `buddy.db` files whose `turns`/`messages` CHECK
  /// constraints did not yet include `'sub_session'`, `'reflection'`, or
  /// `'voice_call'`.
  void _migrateSourceConstraints() {
    final ResultSet turnSchema = _db.select(
      "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'turns'",
    );
    if (turnSchema.isNotEmpty) {
      final String sql = turnSchema.first['sql'] as String? ?? '';
      if (!sql.contains('sub_session') ||
          !sql.contains('reflection') ||
          !sql.contains('voice_call')) {
        _db.execute('BEGIN');
        try {
          _db.execute('''
            CREATE TABLE turns_v2 (
              id TEXT PRIMARY KEY,
              provider_session_id TEXT,
              provider_id TEXT NOT NULL,
              model TEXT,
              source TEXT NOT NULL
                CHECK (source IN ('user', 'heartbeat', 'watcher', 'sub_session', 'reflection', 'voice_call')),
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
          _db.execute('INSERT INTO turns_v2 SELECT * FROM turns;');
          _db.execute('DROP TABLE turns;');
          _db.execute('ALTER TABLE turns_v2 RENAME TO turns;');
          _db.execute('COMMIT');
        } on Object {
          _db.execute('ROLLBACK');
          rethrow;
        }
      }
    }
    final ResultSet msgSchema = _db.select(
      "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'messages'",
    );
    if (msgSchema.isNotEmpty) {
      final String sql = msgSchema.first['sql'] as String? ?? '';
      if (!sql.contains('sub_session') ||
          !sql.contains('reflection') ||
          !sql.contains('voice_call')) {
        _db.execute('BEGIN');
        try {
          _db.execute('DROP TRIGGER IF EXISTS messages_ai;');
          _db.execute('DROP TRIGGER IF EXISTS messages_ad;');
          _db.execute('DROP TRIGGER IF EXISTS messages_au;');
          _db.execute('''
            CREATE TABLE messages_v2 (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              role TEXT NOT NULL CHECK (role IN ('user', 'buddy')),
              content TEXT NOT NULL,
              source TEXT NOT NULL DEFAULT 'buddy'
                CHECK (source IN ('user', 'heartbeat', 'watcher', 'sub_session', 'reflection', 'voice_call', 'buddy')),
              watcher_id TEXT,
              turn_id TEXT NOT NULL DEFAULT '',
              attachments_json TEXT NOT NULL DEFAULT '[]',
              created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
            ) STRICT;
          ''');
          _db.execute('INSERT INTO messages_v2 SELECT * FROM messages;');
          _db.execute('DROP TABLE messages;');
          _db.execute('ALTER TABLE messages_v2 RENAME TO messages;');
          _db.execute('''
            CREATE TRIGGER messages_ai AFTER INSERT ON messages BEGIN
              INSERT INTO messages_fts(rowid, content) VALUES (new.id, new.content);
            END;
          ''');
          _db.execute('''
            CREATE TRIGGER messages_ad AFTER DELETE ON messages BEGIN
              INSERT INTO messages_fts(messages_fts, rowid, content)
              VALUES ('delete', old.id, old.content);
            END;
          ''');
          _db.execute('''
            CREATE TRIGGER messages_au AFTER UPDATE ON messages BEGIN
              INSERT INTO messages_fts(messages_fts, rowid, content)
              VALUES ('delete', old.id, old.content);
              INSERT INTO messages_fts(rowid, content) VALUES (new.id, new.content);
            END;
          ''');
          _db.execute(
            "INSERT INTO messages_fts(messages_fts) VALUES('rebuild');",
          );
          _db.execute('COMMIT');
        } on Object {
          _db.execute('ROLLBACK');
          rethrow;
        }
      }
    }
  }

  void _restrictPermissions() {
    if (Platform.isWindows) return;
    try {
      Process.runSync('chmod', <String>['700', workspaceDir]);
      for (final String suffix in const <String>['', '-wal', '-shm']) {
        final File file = File('$dbPath$suffix');
        if (file.existsSync()) {
          Process.runSync('chmod', <String>['600', file.path]);
        }
      }
    } on Object {
      // Best effort on hosts without chmod.
    }
  }

  /// SQLite increments `data_version` whenever a *different* connection writes
  /// to the database file (for example, the Buddy agent editing via `sqlite3`).
  int dataVersion() {
    final ResultSet rows = _db.select('PRAGMA data_version');
    if (rows.isEmpty) return 0;
    return rows.first.values.first as int? ?? 0;
  }

  void syncConfigSnapshot({
    required String name,
    required String persona,
    required String providerId,
    required String? model,
    required int heartbeatMinutes,
    required int sessionIdleMinutes,
    required int maxContextTokens,
    required int maxSessionTurns,
    required String? quietHoursStart,
    required String? quietHoursEnd,
    required bool paused,
    required DateTime updatedAt,
  }) {
    _db.execute(
      '''
      INSERT INTO config_snapshot (
        id, name, persona, provider_id, model, heartbeat_minutes,
        session_idle_minutes, max_context_tokens, max_session_turns,
        quiet_hours_start, quiet_hours_end, paused, updated_at
      ) VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        name = excluded.name,
        persona = excluded.persona,
        provider_id = excluded.provider_id,
        model = excluded.model,
        heartbeat_minutes = excluded.heartbeat_minutes,
        session_idle_minutes = excluded.session_idle_minutes,
        max_context_tokens = excluded.max_context_tokens,
        max_session_turns = excluded.max_session_turns,
        quiet_hours_start = excluded.quiet_hours_start,
        quiet_hours_end = excluded.quiet_hours_end,
        paused = excluded.paused,
        updated_at = excluded.updated_at
      ''',
      <Object?>[
        name,
        persona,
        providerId,
        model,
        heartbeatMinutes,
        sessionIdleMinutes,
        maxContextTokens,
        maxSessionTurns,
        quietHoursStart,
        quietHoursEnd,
        paused ? 1 : 0,
        _iso(updatedAt),
      ],
    );
  }

  // -------------------------------------------------------------------------
  // Messages
  // -------------------------------------------------------------------------

  int maxMessageId() {
    final ResultSet rows = _db.select(
      'SELECT COALESCE(MAX(id), 0) AS max_id FROM messages',
    );
    return rows.first['max_id'] as int? ?? 0;
  }

  BuddyMessageRecord insertMessage({
    required String role,
    required String content,
    required String source,
    required String turnId,
    String? watcherId,
    List<Attachment> attachments = const <Attachment>[],
    DateTime? createdAt,
  }) {
    final DateTime ts = (createdAt ?? DateTime.now()).toUtc();
    _db.execute(
      '''
      INSERT INTO messages (
        role, content, source, watcher_id, turn_id, attachments_json, created_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?)
      ''',
      <Object?>[
        role,
        content,
        source,
        watcherId,
        turnId,
        jsonEncode(<Map<String, Object?>>[
          for (final Attachment a in attachments) a.toJson(),
        ]),
        _iso(ts),
      ],
    );
    final int id = _db.lastInsertRowId;
    return BuddyMessageRecord(
      id: id,
      role: role,
      content: content,
      source: source,
      watcherId: watcherId,
      turnId: turnId,
      attachments: attachments,
      createdAt: ts,
    );
  }

  BuddyMessageRecord? latestBuddyMessage() {
    final ResultSet rows = _db.select(
      "SELECT * FROM messages WHERE role = 'buddy' ORDER BY id DESC LIMIT 1",
    );
    if (rows.isEmpty) return null;
    return _messageFromRow(rows.first);
  }

  BuddyMessageRecord? latestVisibleMessage() {
    final ResultSet rows = _db.select(
      'SELECT * FROM messages ORDER BY id DESC LIMIT 1',
    );
    if (rows.isEmpty) return null;
    return _messageFromRow(rows.first);
  }

  /// Returns up to [limit] messages with `id < beforeId`, ordered oldest-first.
  /// Used to build a compact chronological index on fresh-session rotation.
  List<BuddyMessageRecord> recentMessagesBefore(
    int beforeId, {
    required int limit,
  }) {
    if (limit <= 0) return const <BuddyMessageRecord>[];
    final ResultSet rows = _db.select(
      '''
      SELECT * FROM (
        SELECT * FROM messages
        WHERE id < ?
        ORDER BY id DESC
        LIMIT ?
      )
      ORDER BY id ASC
      ''',
      <Object?>[beforeId, limit],
    );
    return <BuddyMessageRecord>[
      for (final Row row in rows) _messageFromRow(row),
    ];
  }

  /// Returns up to [limit] newest messages ordered oldest-first (optionally
  /// paging older than [beforeId]).
  List<BuddyMessageRecord> recentMessages({int limit = 25, int? beforeId}) {
    final int clamped = limit.clamp(1, 100);
    final ResultSet rows = beforeId == null
        ? _db.select(
            '''
            SELECT * FROM (
              SELECT * FROM messages
              ORDER BY id DESC
              LIMIT ?
            )
            ORDER BY id ASC
            ''',
            <Object?>[clamped],
          )
        : _db.select(
            '''
            SELECT * FROM (
              SELECT * FROM messages
              WHERE id < ?
              ORDER BY id DESC
              LIMIT ?
            )
            ORDER BY id ASC
            ''',
            <Object?>[beforeId, clamped],
          );
    return <BuddyMessageRecord>[
      for (final Row row in rows) _messageFromRow(row),
    ];
  }

  /// Searches chat history via FTS5 (`messages_fts`), falling back to a plain
  /// case-insensitive substring query when FTS5 syntax rejects punctuation.
  List<BuddyMessageRecord> searchMessages(String query, {int limit = 15}) {
    final String trimmed = query.trim();
    if (trimmed.isEmpty) return const <BuddyMessageRecord>[];
    final int clamped = limit.clamp(1, 50);
    try {
      final ResultSet rows = _db.select(
        '''
        SELECT m.*
        FROM messages m
        JOIN messages_fts f ON f.rowid = m.id
        WHERE messages_fts MATCH ?
        ORDER BY m.id DESC
        LIMIT ?
        ''',
        <Object?>[trimmed, clamped],
      );
      return <BuddyMessageRecord>[
        for (final Row row in rows) _messageFromRow(row),
      ];
    } on SqliteException {
      final String escaped = trimmed
          .replaceAll(r'\', r'\\')
          .replaceAll('%', r'\%')
          .replaceAll('_', r'\_');
      final ResultSet rows = _db.select(
        r'''
        SELECT * FROM messages
        WHERE content LIKE ? ESCAPE '\'
        ORDER BY id DESC
        LIMIT ?
        ''',
        <Object?>['%$escaped%', clamped],
      );
      return <BuddyMessageRecord>[
        for (final Row row in rows) _messageFromRow(row),
      ];
    }
  }

  /// Lists tables in `buddy.db` (including agent-created custom tables) with
  /// their DDL and approximate row counts.
  List<Map<String, Object?>> listTables() {
    final ResultSet rows = _db.select('''
      SELECT name, sql FROM sqlite_master
      WHERE type = 'table'
        AND name NOT LIKE 'sqlite_%'
        AND name NOT LIKE 'messages_fts_%'
      ORDER BY name ASC
    ''');
    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final Row row in rows) {
      final String name = row['name']! as String;
      final String sql = row['sql'] as String? ?? '';
      int? count;
      if (name != 'messages_fts') {
        try {
          final String quoted = '"${name.replaceAll('"', '""')}"';
          final ResultSet c = _db.select('SELECT COUNT(*) AS n FROM $quoted');
          count = c.first['n'] as int?;
        } on Object {
          count = null;
        }
      }
      out.add(<String, Object?>{
        'name': name,
        'rowCount': count,
        'sql': sql,
      });
    }
    return out;
  }

  /// Executes a read-only SQL query against `buddy.db` on an isolated
  /// `OpenMode.readOnly` connection with `PRAGMA query_only = ON`.
  Map<String, Object?> runReadOnlyQuery(
    String sql, {
    int maxRows = 50,
  }) {
    final String trimmed = sql.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('SQL query cannot be empty');
    }
    final int clamped = maxRows.clamp(1, 200);
    final Database ro = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    try {
      ro.execute('PRAGMA busy_timeout = 5000;');
      ro.execute('PRAGMA query_only = ON;');
      final ResultSet result = ro.select(trimmed);
      final List<String> columns = result.columnNames;
      final List<Map<String, Object?>> items = <Map<String, Object?>>[];
      bool truncated = false;
      for (final Row row in result) {
        if (items.length >= clamped) {
          truncated = true;
          break;
        }
        final Map<String, Object?> entry = <String, Object?>{};
        for (int i = 0; i < columns.length; i++) {
          final Object? value = row.columnAt(i);
          if (value is Uint8List) {
            entry[columns[i]] = '<blob ${value.length} bytes>';
          } else {
            entry[columns[i]] = value;
          }
        }
        items.add(entry);
      }
      return <String, Object?>{
        'columns': columns,
        'rows': items,
        'rowCount': items.length,
        'truncated': truncated,
      };
    } finally {
      ro.close();
    }
  }

  /// Returns user messages added after [afterBuddyMessageId] (or all user
  /// messages if null), ordered oldest-first. Used on fresh sessions to ensure
  /// Buddy sees every unseen user message since its last reply.
  List<BuddyMessageRecord> unseenUserMessagesSince(
    int? afterBuddyMessageId, {
    int? excludeMessageId,
  }) {
    final ResultSet rows = _db.select(
      '''
      SELECT * FROM messages
      WHERE role = 'user'
        AND id > ?
        AND (? IS NULL OR id != ?)
      ORDER BY id ASC
      ''',
      <Object?>[afterBuddyMessageId ?? 0, excludeMessageId, excludeMessageId],
    );
    return <BuddyMessageRecord>[
      for (final Row row in rows) _messageFromRow(row),
    ];
  }

  /// Returns `role = 'buddy'` rows inserted directly by the agent into
  /// `messages` during a turn (i.e. `id > afterId` and not tagged with the
  /// daemon's [daemonTurnId]).
  List<BuddyMessageRecord> directBuddyMessagesAfter(
    int afterId, {
    required String daemonTurnId,
  }) {
    final ResultSet rows = _db.select(
      '''
      SELECT * FROM messages
      WHERE id > ?
        AND role = 'buddy'
        AND turn_id != ?
      ORDER BY id ASC
      ''',
      <Object?>[afterId, daemonTurnId],
    );
    return <BuddyMessageRecord>[
      for (final Row row in rows) _messageFromRow(row),
    ];
  }

  /// Tags a directly-inserted message row with [turnId] once processed so it
  /// is never re-emitted on later checks.
  void claimDirectMessage(int messageId, String turnId) {
    _db.execute(
      'UPDATE messages SET turn_id = ? WHERE id = ?',
      <Object?>[turnId, messageId],
    );
  }

  // -------------------------------------------------------------------------
  // Memos
  // -------------------------------------------------------------------------

  /// Removes expired memos and returns all active memos oldest-first.
  List<BuddyMemo> listActiveMemos({DateTime? now}) {
    final DateTime ts = (now ?? DateTime.now()).toUtc();
    final String nowIso = _iso(ts);
    _db.execute(
      'DELETE FROM memos WHERE expires_at IS NOT NULL AND expires_at <= ?',
      <Object?>[nowIso],
    );
    final ResultSet rows = _db.select(
      'SELECT * FROM memos ORDER BY updated_at DESC, id DESC',
    );
    return <BuddyMemo>[for (final Row row in rows) _memoFromRow(row)];
  }

  int countActiveMemos({DateTime? now}) {
    final String nowIso = _iso((now ?? DateTime.now()).toUtc());
    final ResultSet rows = _db.select(
      'SELECT COUNT(*) AS c FROM memos WHERE expires_at IS NULL OR expires_at > ?',
      <Object?>[nowIso],
    );
    return rows.first['c'] as int? ?? 0;
  }

  BuddyMemo upsertMemo({
    int? id,
    String? key,
    required String content,
    DateTime? expiresAt,
    DateTime? now,
  }) {
    final DateTime ts = (now ?? DateTime.now()).toUtc();
    final String tsIso = _iso(ts);
    final String? expIso = expiresAt == null ? null : _iso(expiresAt.toUtc());
    final String? normalizedKey = (key == null || key.trim().isEmpty)
        ? null
        : key.trim();
    if (id != null) {
      _db.execute(
        '''
        UPDATE memos SET key = ?, content = ?, expires_at = ?, updated_at = ?
        WHERE id = ?
        ''',
        <Object?>[normalizedKey, content, expIso, tsIso, id],
      );
      if (_db.updatedRows == 0) {
        throw DaemonError(kErrNotFound, 'Unknown memo: $id');
      }
      return _memoById(id)!;
    }
    if (normalizedKey != null) {
      _db.execute(
        '''
        INSERT INTO memos (key, content, expires_at, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(key) DO UPDATE SET
          content = excluded.content,
          expires_at = excluded.expires_at,
          updated_at = excluded.updated_at
        ''',
        <Object?>[normalizedKey, content, expIso, tsIso, tsIso],
      );
      final ResultSet rows = _db.select(
        'SELECT * FROM memos WHERE key = ?',
        <Object?>[normalizedKey],
      );
      return _memoFromRow(rows.first);
    }
    _db.execute(
      '''
      INSERT INTO memos (key, content, expires_at, created_at, updated_at)
      VALUES (NULL, ?, ?, ?, ?)
      ''',
      <Object?>[content, expIso, tsIso, tsIso],
    );
    return _memoById(_db.lastInsertRowId)!;
  }

  bool deleteMemo(int id) {
    _db.execute('DELETE FROM memos WHERE id = ?', <Object?>[id]);
    return _db.updatedRows > 0;
  }

  BuddyMemo? _memoById(int id) {
    final ResultSet rows = _db.select(
      'SELECT * FROM memos WHERE id = ?',
      <Object?>[id],
    );
    if (rows.isEmpty) return null;
    return _memoFromRow(rows.first);
  }

  // -------------------------------------------------------------------------
  // Watchers
  // -------------------------------------------------------------------------

  List<RawBuddyWatcher> listWatchers() {
    final ResultSet rows = _db.select(
      'SELECT * FROM watchers ORDER BY created_at ASC, id ASC',
    );
    final List<RawBuddyWatcher> out = <RawBuddyWatcher>[];
    for (final Row row in rows) {
      final RawBuddyWatcher? parsed = _tryWatcherFromRow(row);
      if (parsed != null) out.add(parsed);
    }
    return out;
  }

  RawBuddyWatcher? getWatcher(String id) {
    final ResultSet rows = _db.select(
      'SELECT * FROM watchers WHERE id = ?',
      <Object?>[id],
    );
    if (rows.isEmpty) return null;
    return _tryWatcherFromRow(rows.first);
  }

  void updateWatcherRunResult({
    required String id,
    required DateTime checkedAt,
    required int exitCode,
    required String output,
    required bool matched,
    required bool triggered,
    required bool disableAfterOneShot,
    required int consecutiveErrors,
    bool autoDisableOnErrors = false,
  }) {
    final String checkedIso = _iso(checkedAt.toUtc());
    _db.execute(
      '''
      UPDATE watchers SET
        last_checked_at = ?,
        last_exit_code = ?,
        last_output = ?,
        last_matched = ?,
        last_triggered_at = CASE WHEN ? = 1 THEN ? ELSE last_triggered_at END,
        enabled = CASE WHEN ? = 1 OR ? = 1 THEN 0 ELSE enabled END,
        consecutive_errors = ?,
        updated_at = ?
      WHERE id = ?
      ''',
      <Object?>[
        checkedIso,
        exitCode,
        output,
        matched ? 1 : 0,
        triggered ? 1 : 0,
        checkedIso,
        disableAfterOneShot ? 1 : 0,
        autoDisableOnErrors ? 1 : 0,
        consecutiveErrors,
        checkedIso,
        id,
      ],
    );
  }

  bool setWatcherEnabled(String id, bool enabled) {
    _db.execute(
      '''
      UPDATE watchers SET
        enabled = ?,
        consecutive_errors = CASE WHEN ? = 1 THEN 0 ELSE consecutive_errors END,
        updated_at = ?
      WHERE id = ?
      ''',
      <Object?>[
        enabled ? 1 : 0,
        enabled ? 1 : 0,
        _iso(DateTime.now().toUtc()),
        id,
      ],
    );
    return _db.updatedRows > 0;
  }

  bool deleteWatcher(String id) {
    _db.execute('DELETE FROM watchers WHERE id = ?', <Object?>[id]);
    return _db.updatedRows > 0;
  }

  // -------------------------------------------------------------------------
  // Turns
  // -------------------------------------------------------------------------

  void insertTurn(BuddyTurn turn) {
    _db.execute(
      '''
      INSERT INTO turns (
        id, provider_session_id, provider_id, model, source, watcher_id,
        watcher_name, spoke, status, input_tokens, output_tokens,
        cache_read_tokens, cost, started_at, finished_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''',
      <Object?>[
        turn.id,
        turn.providerSessionId,
        turn.providerId,
        turn.model,
        turn.source.wire,
        turn.watcherId,
        turn.watcherName,
        turn.spoke ? 1 : 0,
        turn.status,
        turn.inputTokens,
        turn.outputTokens,
        turn.cacheReadTokens,
        turn.cost,
        _iso(turn.startedAt),
        turn.finishedAt == null ? null : _iso(turn.finishedAt!),
      ],
    );
  }

  void finishTurn({
    required String id,
    String? providerSessionId,
    String? model,
    required bool spoke,
    required String status,
    int? inputTokens,
    int? outputTokens,
    int? cacheReadTokens,
    String? cost,
    DateTime? finishedAt,
  }) {
    _db.execute(
      '''
      UPDATE turns SET
        provider_session_id = COALESCE(?, provider_session_id),
        model = COALESCE(?, model),
        spoke = ?,
        status = ?,
        input_tokens = COALESCE(?, input_tokens),
        output_tokens = COALESCE(?, output_tokens),
        cache_read_tokens = COALESCE(?, cache_read_tokens),
        cost = COALESCE(?, cost),
        finished_at = ?
      WHERE id = ?
      ''',
      <Object?>[
        providerSessionId,
        model,
        spoke ? 1 : 0,
        status,
        inputTokens,
        outputTokens,
        cacheReadTokens,
        cost,
        _iso((finishedAt ?? DateTime.now()).toUtc()),
        id,
      ],
    );
  }

  List<BuddyTurn> listTurns({int limit = 50}) {
    final int clamped = limit.clamp(1, 200);
    final ResultSet rows = _db.select(
      'SELECT * FROM turns ORDER BY started_at DESC, rowid DESC LIMIT ?',
      <Object?>[clamped],
    );
    final List<BuddyTurn> out = <BuddyTurn>[];
    for (final Row row in rows) {
      final BuddyTurn? parsed = _tryTurnFromRow(row);
      if (parsed != null) out.add(parsed);
    }
    return out;
  }

  DateTime? lastTurnStartedAt() {
    final ResultSet rows = _db.select(
      'SELECT started_at FROM turns ORDER BY started_at DESC, rowid DESC LIMIT 1',
    );
    if (rows.isEmpty) return null;
    return _tryParseDate(rows.first['started_at'] as String?);
  }

  DateTime? lastTurnStartedAtForSource(BuddyTurnSource source) {
    final ResultSet rows = _db.select(
      '''
      SELECT started_at FROM turns
      WHERE source = ?
      ORDER BY started_at DESC, rowid DESC
      LIMIT 1
      ''',
      <Object?>[source.wire],
    );
    if (rows.isEmpty) return null;
    return _tryParseDate(rows.first['started_at'] as String?);
  }

  /// Returns the most recent `reflection` turn's start timestamp and whether it
  /// executed at least one tool call (used to distinguish acted reflections
  /// from no-op `NO_REPLY` reflections for tiered cooldowns).
  ({DateTime startedAt, bool ranTools})? lastReflectionTurn() {
    final ResultSet rows = _db.select('''
      SELECT t.started_at,
             EXISTS(
               SELECT 1 FROM events e
               WHERE e.turn_id = t.id AND e.json LIKE '%"toolCall"%'
             ) AS ran_tools
      FROM turns t
      WHERE t.source = 'reflection'
      ORDER BY t.started_at DESC, t.rowid DESC
      LIMIT 1
    ''');
    if (rows.isEmpty) return null;
    final DateTime? startedAt = _tryParseDate(
      rows.first['started_at'] as String?,
    );
    if (startedAt == null) return null;
    final int ranTools = rows.first['ran_tools'] as int? ?? 0;
    return (startedAt: startedAt, ranTools: ranTools != 0);
  }

  /// Returns deduplicated tool calls recorded across the most recent distinct
  /// non-reflection provider sessions, ordered chronologically.
  List<RecordedBuddyToolCall> listRecentToolCalls({
    int maxSessions = 10,
    DateTime? since,
  }) {
    final String? sinceIso = since == null ? null : _iso(since);
    final ResultSet sessionRows = _db.select(
      '''
      SELECT provider_session_id, MAX(started_at) AS latest
      FROM turns
      WHERE provider_session_id IS NOT NULL
        AND provider_session_id != ''
        AND source != 'reflection'
        AND (? IS NULL OR started_at >= ?)
      GROUP BY provider_session_id
      ORDER BY latest DESC
      LIMIT ?
      ''',
      <Object?>[sinceIso, sinceIso, maxSessions.clamp(1, 50)],
    );
    if (sessionRows.isEmpty) return const <RecordedBuddyToolCall>[];
    final List<String> sessionIds = <String>[
      for (final Row row in sessionRows) row['provider_session_id']! as String,
    ];
    final String placeholders = List<String>.filled(
      sessionIds.length,
      '?',
    ).join(', ');
    final ResultSet rows = _db.select(
      '''
      SELECT t.provider_session_id, t.id AS turn_id, t.source, e.json
      FROM events e
      JOIN turns t ON t.id = e.turn_id
      WHERE t.provider_session_id IN ($placeholders)
        AND t.source != 'reflection'
        AND e.json LIKE '%"toolCall"%'
      ORDER BY e.seq ASC
      ''',
      sessionIds,
    );

    final Map<String, RecordedBuddyToolCall> deduped =
        <String, RecordedBuddyToolCall>{};
    final List<String> order = <String>[];
    for (final Row row in rows) {
      final Object? decoded;
      try {
        decoded = jsonDecode(row['json']! as String);
      } on FormatException {
        continue;
      }
      if (decoded is! Map) continue;
      final Map<String, Object?> map = decoded.cast<String, Object?>();
      if (map['type'] != 'toolCall') continue;
      final Object? rawCall = map['toolCall'];
      if (rawCall is! Map) continue;
      final Map<String, Object?> call = rawCall.cast<String, Object?>();
      final String callId = call['id'] as String? ?? '';
      if (callId.isEmpty) continue;
      final String turnId = row['turn_id']! as String;
      final String key = '$turnId:$callId';
      final String title = (call['title'] as String? ?? '').trim();
      final String? kind = call['kind'] as String?;
      final Object? rawInputObj = call['rawInput'];
      final Map<String, Object?>? rawInput = rawInputObj is Map
          ? rawInputObj.cast<String, Object?>()
          : null;
      final RecordedBuddyToolCall? existing = deduped[key];
      if (existing == null) {
        order.add(key);
        deduped[key] = RecordedBuddyToolCall(
          providerSessionId: row['provider_session_id']! as String,
          turnId: turnId,
          source: BuddyTurnSource.parse(row['source']! as String),
          toolCallId: callId,
          title: title,
          kind: kind,
          rawInput: rawInput,
        );
      } else if ((existing.rawInput == null || existing.rawInput!.isEmpty) &&
          rawInput != null &&
          rawInput.isNotEmpty) {
        deduped[key] = RecordedBuddyToolCall(
          providerSessionId: existing.providerSessionId,
          turnId: existing.turnId,
          source: existing.source,
          toolCallId: existing.toolCallId,
          title: title.isNotEmpty ? title : existing.title,
          kind: kind ?? existing.kind,
          rawInput: rawInput,
        );
      }
    }
    return <RecordedBuddyToolCall>[for (final String k in order) deduped[k]!];
  }

  // -------------------------------------------------------------------------
  // Events
  // -------------------------------------------------------------------------

  ({int seq, DateTime timestamp, SessionEvent event}) appendEvent(
    String turnId,
    SessionEvent event, {
    required bool visible,
    DateTime? timestamp,
  }) {
    final DateTime ts = (timestamp ?? DateTime.now()).toUtc();
    final String tsIso = _iso(ts);
    final Map<String, Object?> raw = event.toJson();
    raw['timestamp'] = tsIso;
    _db.execute(
      'INSERT INTO events (turn_id, visible, timestamp, json) VALUES (?, ?, ?, ?)',
      <Object?>[turnId, visible ? 1 : 0, tsIso, jsonEncode(raw)],
    );
    final int seq = _db.lastInsertRowId;
    raw['seq'] = seq;
    // Update stored json with assigned seq so history reads return identical payloads.
    _db.execute(
      'UPDATE events SET json = ? WHERE seq = ?',
      <Object?>[jsonEncode(raw), seq],
    );
    return (seq: seq, timestamp: ts, event: SessionEvent.fromJson(raw));
  }

  void markTurnEventsVisible(String turnId, bool visible) {
    _db.execute(
      'UPDATE events SET visible = ? WHERE turn_id = ?',
      <Object?>[visible ? 1 : 0, turnId],
    );
  }

  BuddyHistoryPage listHistory({
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  }) {
    final int clamped = limit.clamp(1, 500);
    // Coalesce consecutive AgentMessageChunkEvent / AgentThoughtChunkEvent runs
    // that share a non-null messageId so long streamed messages are never torn
    // across pagination boundaries and `beforeSeq` always steps strictly past
    // the full run.
    final List<_CoalescedHistoryEntry> newestFirst = <_CoalescedHistoryEntry>[];
    int? cursor = beforeSeq;
    bool hasMore = false;
    final int batchSize = clamped < 250 ? 1000 : clamped * 4;

    outer:
    while (true) {
      final ResultSet rows = _db.select(
        '''
        SELECT seq, json FROM events
        WHERE (? = 1 OR visible = 1)
          AND (? IS NULL OR seq < ?)
        ORDER BY seq DESC
        LIMIT ?
        ''',
        <Object?>[includeSilent ? 1 : 0, cursor, cursor, batchSize],
      );
      if (rows.isEmpty) break;
      for (final Row row in rows) {
        final int seq = row['seq']! as int;
        cursor = seq;
        final SessionEvent event;
        try {
          event = SessionEvent.fromJson(
            (jsonDecode(row['json']! as String) as Map).cast<String, Object?>(),
          );
        } on Object {
          // buddy.db is agent-writable; skip corrupt rows rather than breaking
          // the entire Buddy timeline.
          continue;
        }
        if (newestFirst.isNotEmpty && newestFirst.last.tryPrepend(event, seq)) {
          continue;
        }
        if (newestFirst.length >= clamped) {
          hasMore = true;
          break outer;
        }
        newestFirst.add(_CoalescedHistoryEntry(event, seq));
      }
      if (rows.length < batchSize) break;
    }

    final List<SessionEvent> events = <SessionEvent>[];
    for (int i = newestFirst.length - 1; i >= 0; i--) {
      final bool isNewestOverall = i == 0 && beforeSeq == null;
      events.addAll(
        newestFirst[i].materialize(preserveMaxSeq: isNewestOverall),
      );
    }
    return BuddyHistoryPage(events: events, hasMore: hasMore);
  }

  // -------------------------------------------------------------------------
  // Attachments
  // -------------------------------------------------------------------------

  Attachment saveAttachment({
    required String id,
    required String name,
    required String mimeType,
    required Uint8List bytes,
  }) {
    _db.execute(
      '''
      INSERT OR REPLACE INTO attachments (id, name, mime_type, size, data, path)
      VALUES (?, ?, ?, ?, ?, NULL)
      ''',
      <Object?>[id, name, mimeType, bytes.length, bytes],
    );
    return Attachment(
      id: id,
      name: name,
      mimeType: mimeType,
      size: bytes.length,
    );
  }

  /// Persists an oversized attachment by moving [stagedPath] into a read-only
  /// file under `<workspaceDir>/attachments/<id>/<safeName>` and recording its
  /// metadata row in `attachments`.
  ({Attachment attachment, String path}) saveFileAttachment({
    required String id,
    required String name,
    required String mimeType,
    required int size,
    required String stagedPath,
  }) {
    final String target = _attachmentFilePath(id, name);
    final Directory dir = File(target).parent..createSync(recursive: true);
    try {
      File(stagedPath).renameSync(target);
    } on FileSystemException {
      // Cross-device move fallback.
      File(stagedPath).copySync(target);
      File(stagedPath).deleteSync();
    }
    _makeReadOnly(target);
    try {
      _db.execute(
        '''
        INSERT OR REPLACE INTO attachments (id, name, mime_type, size, data, path)
        VALUES (?, ?, ?, ?, X'', ?)
        ''',
        <Object?>[id, name, mimeType, size, target],
      );
    } on Object {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      rethrow;
    }
    return (
      attachment: Attachment(
        id: id,
        name: name,
        mimeType: mimeType,
        size: size,
      ),
      path: target,
    );
  }

  /// Writes a read-only on-disk copy of an inline [blob] for agents that
  /// consume binary files via `resource_link` paths.
  String writeAttachmentCopy(BuddyAttachmentBlob blob) {
    final String target = _attachmentFilePath(blob.id, blob.name);
    final File file = File(target);
    if (file.existsSync()) return target;
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(blob.data, flush: true);
    _makeReadOnly(target);
    return target;
  }

  String _attachmentFilePath(String id, String name) {
    final String safeName = name.replaceAll(RegExp(r'[/\\\x00]'), '_');
    return p.join(
      workspaceDir,
      'attachments',
      id,
      safeName.isEmpty || safeName == '.' || safeName == '..'
          ? 'attachment'
          : safeName,
    );
  }

  static void _makeReadOnly(String path) {
    if (!Platform.isLinux && !Platform.isMacOS) return;
    try {
      Process.runSync('chmod', <String>['0400', path]);
    } on ProcessException {
      // Best-effort; the workspace directory is already private.
    }
  }

  BuddyAttachmentBlob? getAttachment(String id) {
    final ResultSet rows = _db.select(
      'SELECT id, name, mime_type, size, data, path FROM attachments WHERE id = ?',
      <Object?>[id],
    );
    if (rows.isEmpty) return null;
    final Row row = rows.first;
    final Object? rawData = row['data'];
    final Uint8List bytes = rawData is Uint8List
        ? rawData
        : Uint8List.fromList((rawData! as List<int>));
    return BuddyAttachmentBlob(
      id: row['id']! as String,
      name: row['name']! as String,
      mimeType: row['mime_type']! as String,
      size: row['size']! as int,
      data: bytes,
      path: row['path'] as String?,
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _db.close();
  }

  // -------------------------------------------------------------------------
  // Row decoding
  // -------------------------------------------------------------------------

  static BuddyMessageRecord _messageFromRow(Row row) {
    List<Attachment> attachments = const <Attachment>[];
    final String? rawAtt = row['attachments_json'] as String?;
    if (rawAtt != null && rawAtt.isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(rawAtt);
        if (decoded is List) {
          attachments = <Attachment>[
            for (final Object? item in decoded)
              if (item is Map)
                Attachment.fromJson(item.cast<String, Object?>()),
          ];
        }
      } on Object {
        attachments = const <Attachment>[];
      }
    }
    return BuddyMessageRecord(
      id: row['id']! as int,
      role: row['role']! as String,
      content: row['content']! as String,
      source: row['source'] as String? ?? 'buddy',
      watcherId: row['watcher_id'] as String?,
      turnId: row['turn_id'] as String? ?? '',
      attachments: attachments,
      createdAt:
          _tryParseDate(row['created_at'] as String?) ?? DateTime.now().toUtc(),
    );
  }

  static BuddyMemo _memoFromRow(Row row) => BuddyMemo(
    id: row['id']! as int,
    key: row['key'] as String?,
    content: row['content']! as String,
    expiresAt: _tryParseDate(row['expires_at'] as String?),
    createdAt:
        _tryParseDate(row['created_at'] as String?) ?? DateTime.now().toUtc(),
    updatedAt:
        _tryParseDate(row['updated_at'] as String?) ?? DateTime.now().toUtc(),
  );

  static RawBuddyWatcher? _tryWatcherFromRow(Row row) {
    try {
      return RawBuddyWatcher(
        id: row['id']! as String,
        name: row['name']! as String,
        script: row['script']! as String,
        cwd: row['cwd'] as String?,
        intervalSeconds: row['interval_seconds'] as int? ?? 300,
        timeoutSeconds: row['timeout_seconds'] as int? ?? 10,
        matchKind: BuddyWatcherMatchKind.parse(
          row['match_kind'] as String? ?? 'non_empty',
        ),
        matchValue: row['match_value'] as String?,
        oneShot: (row['one_shot'] as int? ?? 1) != 0,
        edgeTriggered: (row['edge_triggered'] as int? ?? 1) != 0,
        cooldownSeconds: row['cooldown_seconds'] as int? ?? 300,
        enabled: (row['enabled'] as int? ?? 1) != 0,
        lastMatched: (row['last_matched'] as int? ?? 0) != 0,
        lastCheckedAt: _tryParseDate(row['last_checked_at'] as String?),
        lastTriggeredAt: _tryParseDate(row['last_triggered_at'] as String?),
        lastExitCode: row['last_exit_code'] as int?,
        lastOutput: row['last_output'] as String?,
        consecutiveErrors: row['consecutive_errors'] as int? ?? 0,
        createdAt:
            _tryParseDate(row['created_at'] as String?) ??
            DateTime.now().toUtc(),
        updatedAt:
            _tryParseDate(row['updated_at'] as String?) ??
            DateTime.now().toUtc(),
      );
    } on Object {
      return null;
    }
  }

  static BuddyTurn? _tryTurnFromRow(Row row) {
    try {
      return BuddyTurn(
        id: row['id']! as String,
        providerSessionId: row['provider_session_id'] as String?,
        providerId: row['provider_id']! as String,
        model: row['model'] as String?,
        source: BuddyTurnSource.parse(row['source']! as String),
        watcherId: row['watcher_id'] as String?,
        watcherName: row['watcher_name'] as String?,
        spoke: (row['spoke'] as int? ?? 0) != 0,
        status: row['status']! as String,
        inputTokens: row['input_tokens'] as int?,
        outputTokens: row['output_tokens'] as int?,
        cacheReadTokens: row['cache_read_tokens'] as int?,
        cost: row['cost'] as String?,
        startedAt:
            _tryParseDate(row['started_at'] as String?) ??
            DateTime.now().toUtc(),
        finishedAt: _tryParseDate(row['finished_at'] as String?),
      );
    } on Object {
      return null;
    }
  }

  static String _iso(DateTime dt) => dt.toUtc().toIso8601String();

  static DateTime? _tryParseDate(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      return DateTime.parse(raw).toUtc();
    } on FormatException {
      return null;
    }
  }
}

/// Accumulates one logical history entry while scanning `events` backward
/// (`ORDER BY seq DESC`), coalescing consecutive message/thought chunks that
/// share a non-null `messageId`.
class _CoalescedHistoryEntry {
  _CoalescedHistoryEntry(this._newestEvent, int seq)
    : _minSeq = seq,
      _maxSeq = seq,
      _oldestTimestamp = _newestEvent.timestamp {
    switch (_newestEvent) {
      case AgentMessageChunkEvent(:final text, :final messageId):
        _isThought = false;
        _messageId = messageId;
        _chunksNewestFirst.add(text);
      case AgentThoughtChunkEvent(:final text, :final messageId):
        _isThought = true;
        _messageId = messageId;
        _chunksNewestFirst.add(text);
      default:
        break;
    }
  }

  final SessionEvent _newestEvent;
  final List<String> _chunksNewestFirst = <String>[];
  String? _messageId;
  bool? _isThought;
  int _minSeq;
  final int _maxSeq;
  DateTime? _oldestTimestamp;

  bool tryPrepend(SessionEvent older, int seq) {
    final String? id = _messageId;
    if (id == null) return false;
    if (_isThought == false &&
        older is AgentMessageChunkEvent &&
        older.messageId == id) {
      _chunksNewestFirst.add(older.text);
      _minSeq = seq;
      _oldestTimestamp = older.timestamp ?? _oldestTimestamp;
      return true;
    }
    if (_isThought == true &&
        older is AgentThoughtChunkEvent &&
        older.messageId == id) {
      _chunksNewestFirst.add(older.text);
      _minSeq = seq;
      _oldestTimestamp = older.timestamp ?? _oldestTimestamp;
      return true;
    }
    return false;
  }

  /// Materializes the coalesced run in ascending order. When [preserveMaxSeq]
  /// is true (trailing mid-stream run at the tip of history), keeps the final
  /// chunk separate so `page.events.last.seq` still equals the highest raw
  /// `seq` in the database for live WebSocket deduplication.
  List<SessionEvent> materialize({required bool preserveMaxSeq}) {
    if (_chunksNewestFirst.length <= 1) {
      return <SessionEvent>[_newestEvent];
    }
    if (preserveMaxSeq) {
      final String trailingText = _chunksNewestFirst.first;
      final String leadingText = _chunksNewestFirst
          .sublist(1)
          .reversed
          .join();
      final SessionEvent leading = _isThought == true
          ? AgentThoughtChunkEvent(
              text: leadingText,
              messageId: _messageId,
              seq: _minSeq,
              timestamp: _oldestTimestamp,
            )
          : AgentMessageChunkEvent(
              text: leadingText,
              messageId: _messageId,
              seq: _minSeq,
              timestamp: _oldestTimestamp,
            );
      final SessionEvent trailing = _isThought == true
          ? AgentThoughtChunkEvent(
              text: trailingText,
              messageId: _messageId,
              seq: _maxSeq,
              timestamp: _newestEvent.timestamp,
            )
          : AgentMessageChunkEvent(
              text: trailingText,
              messageId: _messageId,
              seq: _maxSeq,
              timestamp: _newestEvent.timestamp,
            );
      return <SessionEvent>[leading, trailing];
    }
    final String combined = _chunksNewestFirst.reversed.join();
    final SessionEvent merged = _isThought == true
        ? AgentThoughtChunkEvent(
            text: combined,
            messageId: _messageId,
            seq: _minSeq,
            timestamp: _oldestTimestamp,
          )
        : AgentMessageChunkEvent(
            text: combined,
            messageId: _messageId,
            seq: _minSeq,
            timestamp: _oldestTimestamp,
          );
    return <SessionEvent>[merged];
  }
}
