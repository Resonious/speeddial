/// Proactive persistent Buddy models (see PROTOCOL.md "Buddies").
library;

import 'events.dart';

/// Minimum nonzero heartbeat interval, in minutes.
const int kMinBuddyHeartbeatMinutes = 60;

/// Default heartbeat interval, in minutes (12 hours).
const int kDefaultBuddyHeartbeatMinutes = 720;

/// Default idle window before rotating to a fresh underlying agent session.
const int kDefaultBuddySessionIdleMinutes = 30;

/// Default maximum context tokens before rotating an active Buddy session.
const int kDefaultBuddyMaxContextTokens = 100000;

/// Default maximum turns per underlying Buddy session before rotating.
const int kDefaultBuddyMaxSessionTurns = 20;

/// Maximum length of a Buddy's display name (UTF-16 code units).
const int kMaxBuddyNameLength = 80;

/// Maximum length of a Buddy's persona/instructions text (UTF-16 code units).
const int kMaxBuddyPersonaLength = 4000;

/// Maximum length of a single memo (UTF-16 code units).
const int kMaxBuddyMemoLength = 1000;

/// Maximum number of active memos rendered into fresh-session context.
const int kMaxBuddyMemos = 30;

/// Maximum UTF-8 bytes of rendered memos in fresh-session context.
const int kMaxBuddyMemosBytes = 8192;

/// Minimum allowed poll interval for a watcher script, in seconds.
const int kMinBuddyWatcherIntervalSeconds = 30;

/// Maximum allowed execution timeout for a watcher script, in seconds.
const int kMaxBuddyWatcherTimeoutSeconds = 60;

/// Sentinel reply a Buddy emits on proactive turns when nothing needs the
/// user's attention.
const String kBuddyNoReplySentinel = 'NO_REPLY';

/// Default Gemini Live voice model for Buddy calls.
const String kDefaultBuddyVoiceModel = 'gemini-live-duplex-1';

/// Built-in Gemini Live voice models supported by Buddy calls.
const List<String> kBuddyVoiceModels = <String>[
  'gemini-live-duplex-1',
  'gemini-live-1',
];

/// Default preset voice name for Buddy calls.
const String kDefaultBuddyVoiceName = 'Fola';

/// Maximum length of a Buddy's configured voice name.
const int kMaxBuddyVoiceNameLength = 64;

final RegExp _kQuietTimePattern = RegExp(r'^([01]\d|2[0-3]):[0-5]\d$');
final RegExp _kBuddyColorPattern = RegExp(r'^#[0-9A-Fa-f]{6}$');

/// Returns true when [value] is a valid 24-hour `HH:MM` local clock string.
bool isValidBuddyQuietTime(String value) => _kQuietTimePattern.hasMatch(value);

/// Returns true when [value] is a valid `#RRGGBB` hex color string.
bool isValidBuddyColor(String value) => _kBuddyColorPattern.hasMatch(value);

/// Trims and uppercases a valid `#RRGGBB` color string; returns `null` when
/// [value] is `null`, blank, or invalid.
String? normalizeBuddyColor(String? value) {
  if (value == null) return null;
  final String trimmed = value.trim();
  if (trimmed.isEmpty || !_kBuddyColorPattern.hasMatch(trimmed)) return null;
  return trimmed.toUpperCase();
}

/// Runtime status of a Buddy on its owning daemon.
enum BuddyStatus {
  idle('idle'),
  running('running'),
  checking('checking'),
  waking('waking'),
  onCall('on_call'),
  paused('paused'),
  error('error');

  const BuddyStatus(this.wire);

  final String wire;

  static BuddyStatus parse(String value) => switch (value) {
    'idle' => idle,
    'running' => running,
    'checking' => checking,
    'waking' => waking,
    'on_call' => onCall,
    'paused' => paused,
    'error' => error,
    _ => throw FormatException('Unknown BuddyStatus: $value'),
  };
}

/// What triggered a Buddy turn.
enum BuddyTurnSource {
  user('user'),
  heartbeat('heartbeat'),
  watcher('watcher'),
  subSession('sub_session'),
  reflection('reflection'),
  voiceCall('voice_call');

  const BuddyTurnSource(this.wire);

  final String wire;

  static BuddyTurnSource parse(String value) => switch (value) {
    'user' => user,
    'heartbeat' => heartbeat,
    'watcher' => watcher,
    'sub_session' => subSession,
    'reflection' => reflection,
    'voice_call' => voiceCall,
    _ => throw FormatException('Unknown BuddyTurnSource: $value'),
  };
}

/// How a watcher script's output or exit status triggers Buddy.
enum BuddyWatcherMatchKind {
  exitZero('exit_zero'),
  exitCode('exit_code'),
  nonEmpty('non_empty'),
  stdoutEquals('stdout_equals'),
  stdoutContains('stdout_contains'),
  stdoutRegex('stdout_regex'),
  onChange('on_change');

  const BuddyWatcherMatchKind(this.wire);

  final String wire;

  static BuddyWatcherMatchKind parse(String value) => switch (value) {
    'exit_zero' => exitZero,
    'exit_code' => exitCode,
    'non_empty' => nonEmpty,
    'stdout_equals' => stdoutEquals,
    'stdout_contains' => stdoutContains,
    'stdout_regex' => stdoutRegex,
    'on_change' => onChange,
    _ => throw FormatException('Unknown BuddyWatcherMatchKind: $value'),
  };
}

DateTime? _parseOptionalTimestamp(Object? value) {
  if (value == null) return null;
  return DateTime.parse(value as String).toUtc();
}

BuddyTurnSource? _parseOptionalTurnSource(Object? value) {
  if (value is! String || value.isEmpty) return null;
  for (final BuddyTurnSource source in BuddyTurnSource.values) {
    if (source.wire == value) return source;
  }
  return null;
}

List<String> _parseStringList(Object? value) {
  if (value is! List) return const <String>[];
  return List<String>.unmodifiable(value.cast<String>());
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (int i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// A persistent, proactive single-stream companion managed by a SpeedDial daemon.
class Buddy {
  const Buddy({
    required this.id,
    required this.name,
    required this.providerId,
    required this.dbPath,
    required this.createdAt,
    required this.updatedAt,
    this.persona = '',
    this.color,
    this.model,
    this.models = const <String>[],
    this.thinkingLevel,
    this.thinkingLevels = const <String>[],
    this.subSessionProviderId,
    this.subSessionModel,
    this.subSessionThinkingLevel,
    this.voiceModel,
    this.voiceName,
    this.heartbeatMinutes = kDefaultBuddyHeartbeatMinutes,
    this.sessionIdleMinutes = kDefaultBuddySessionIdleMinutes,
    this.maxContextTokens = kDefaultBuddyMaxContextTokens,
    this.maxSessionTurns = kDefaultBuddyMaxSessionTurns,
    this.quietHoursStart,
    this.quietHoursEnd,
    this.autoApproveWatchers = false,
    this.paused = false,
    this.status = BuddyStatus.idle,
    this.unreadCount = 0,
    this.pendingWatcherApprovals = 0,
    this.activeWatcherCount = 0,
    this.memoCount = 0,
    this.activeSessionStartedAt,
    this.activeTurnSource,
    this.activeTurnLabel,
    this.activeTurnStartedAt,
    this.lastTurnAt,
    this.nextHeartbeatAt,
    this.lastError,
  });

  final String id;
  final String name;
  final String persona;

  /// Optional `#RRGGBB` hex color used for this Buddy's sprite and push
  /// notifications. `null` uses SpeedDial's default theme ember.
  final String? color;
  final String providerId;
  final String? model;
  final List<String> models;
  final String? thinkingLevel;
  final List<String> thinkingLevels;

  /// Optional override for regular SpeedDial sessions kicked off by this Buddy.
  /// Null inherits the Buddy's own `providerId`, `model`, and `thinkingLevel`.
  final String? subSessionProviderId;
  final String? subSessionModel;
  final String? subSessionThinkingLevel;

  /// Optional Gemini Live model override for Buddy voice calls. Null uses
  /// [kDefaultBuddyVoiceModel].
  final String? voiceModel;

  /// Optional Gemini Live preset voice name for Buddy voice calls. Null uses
  /// [kDefaultBuddyVoiceName].
  final String? voiceName;
  final int heartbeatMinutes;
  final int sessionIdleMinutes;
  final int maxContextTokens;
  final int maxSessionTurns;
  final String? quietHoursStart;
  final String? quietHoursEnd;
  final bool autoApproveWatchers;
  final bool paused;
  final BuddyStatus status;
  final String dbPath;
  final int unreadCount;
  final int pendingWatcherApprovals;
  final int activeWatcherCount;
  final int memoCount;
  final DateTime? activeSessionStartedAt;

  /// Non-null while a turn is actively running on the daemon.
  final BuddyTurnSource? activeTurnSource;

  /// Concise description of the active proactive check (e.g. origin + step).
  final String? activeTurnLabel;

  /// UTC timestamp when the active turn started, or null while idle.
  final DateTime? activeTurnStartedAt;
  final DateTime? lastTurnAt;
  final DateTime? nextHeartbeatAt;
  final String? lastError;
  final DateTime createdAt;
  final DateTime updatedAt;

  Buddy copyWith({
    String? name,
    String? persona,
    String? Function()? color,
    String? providerId,
    String? Function()? model,
    List<String>? models,
    String? Function()? thinkingLevel,
    List<String>? thinkingLevels,
    String? Function()? subSessionProviderId,
    String? Function()? subSessionModel,
    String? Function()? subSessionThinkingLevel,
    String? Function()? voiceModel,
    String? Function()? voiceName,
    int? heartbeatMinutes,
    int? sessionIdleMinutes,
    int? maxContextTokens,
    int? maxSessionTurns,
    String? Function()? quietHoursStart,
    String? Function()? quietHoursEnd,
    bool? autoApproveWatchers,
    bool? paused,
    BuddyStatus? status,
    String? dbPath,
    int? unreadCount,
    int? pendingWatcherApprovals,
    int? activeWatcherCount,
    int? memoCount,
    DateTime? Function()? activeSessionStartedAt,
    BuddyTurnSource? Function()? activeTurnSource,
    String? Function()? activeTurnLabel,
    DateTime? Function()? activeTurnStartedAt,
    DateTime? Function()? lastTurnAt,
    DateTime? Function()? nextHeartbeatAt,
    String? Function()? lastError,
    DateTime? updatedAt,
  }) => Buddy(
    id: id,
    name: name ?? this.name,
    persona: persona ?? this.persona,
    color: color == null ? this.color : color(),
    providerId: providerId ?? this.providerId,
    model: model == null ? this.model : model(),
    models: models ?? this.models,
    thinkingLevel: thinkingLevel == null ? this.thinkingLevel : thinkingLevel(),
    thinkingLevels: thinkingLevels ?? this.thinkingLevels,
    subSessionProviderId: subSessionProviderId == null
        ? this.subSessionProviderId
        : subSessionProviderId(),
    subSessionModel: subSessionModel == null
        ? this.subSessionModel
        : subSessionModel(),
    subSessionThinkingLevel: subSessionThinkingLevel == null
        ? this.subSessionThinkingLevel
        : subSessionThinkingLevel(),
    voiceModel: voiceModel == null ? this.voiceModel : voiceModel(),
    voiceName: voiceName == null ? this.voiceName : voiceName(),
    heartbeatMinutes: heartbeatMinutes ?? this.heartbeatMinutes,
    sessionIdleMinutes: sessionIdleMinutes ?? this.sessionIdleMinutes,
    maxContextTokens: maxContextTokens ?? this.maxContextTokens,
    maxSessionTurns: maxSessionTurns ?? this.maxSessionTurns,
    quietHoursStart: quietHoursStart == null
        ? this.quietHoursStart
        : quietHoursStart(),
    quietHoursEnd: quietHoursEnd == null ? this.quietHoursEnd : quietHoursEnd(),
    autoApproveWatchers: autoApproveWatchers ?? this.autoApproveWatchers,
    paused: paused ?? this.paused,
    status: status ?? this.status,
    dbPath: dbPath ?? this.dbPath,
    unreadCount: unreadCount ?? this.unreadCount,
    pendingWatcherApprovals:
        pendingWatcherApprovals ?? this.pendingWatcherApprovals,
    activeWatcherCount: activeWatcherCount ?? this.activeWatcherCount,
    memoCount: memoCount ?? this.memoCount,
    activeSessionStartedAt: activeSessionStartedAt == null
        ? this.activeSessionStartedAt
        : activeSessionStartedAt(),
    activeTurnSource: activeTurnSource == null
        ? this.activeTurnSource
        : activeTurnSource(),
    activeTurnLabel: activeTurnLabel == null
        ? this.activeTurnLabel
        : activeTurnLabel(),
    activeTurnStartedAt: activeTurnStartedAt == null
        ? this.activeTurnStartedAt
        : activeTurnStartedAt(),
    lastTurnAt: lastTurnAt == null ? this.lastTurnAt : lastTurnAt(),
    nextHeartbeatAt: nextHeartbeatAt == null
        ? this.nextHeartbeatAt
        : nextHeartbeatAt(),
    lastError: lastError == null ? this.lastError : lastError(),
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  factory Buddy.fromJson(Map<String, Object?> json) => Buddy(
    id: json['id']! as String,
    name: json['name']! as String,
    persona: json['persona'] as String? ?? '',
    color: normalizeBuddyColor(json['color'] as String?),
    providerId: json['providerId']! as String,
    model: json['model'] as String?,
    models: _parseStringList(json['models']),
    thinkingLevel: json['thinkingLevel'] as String?,
    thinkingLevels: _parseStringList(json['thinkingLevels']),
    subSessionProviderId: json['subSessionProviderId'] as String?,
    subSessionModel: json['subSessionModel'] as String?,
    subSessionThinkingLevel: json['subSessionThinkingLevel'] as String?,
    voiceModel: json['voiceModel'] as String?,
    voiceName: json['voiceName'] as String?,
    heartbeatMinutes:
        json['heartbeatMinutes'] as int? ?? kDefaultBuddyHeartbeatMinutes,
    sessionIdleMinutes:
        json['sessionIdleMinutes'] as int? ?? kDefaultBuddySessionIdleMinutes,
    maxContextTokens:
        json['maxContextTokens'] as int? ?? kDefaultBuddyMaxContextTokens,
    maxSessionTurns:
        json['maxSessionTurns'] as int? ?? kDefaultBuddyMaxSessionTurns,
    quietHoursStart: json['quietHoursStart'] as String?,
    quietHoursEnd: json['quietHoursEnd'] as String?,
    autoApproveWatchers: json['autoApproveWatchers'] as bool? ?? false,
    paused: json['paused'] as bool? ?? false,
    status: json['status'] == null
        ? BuddyStatus.idle
        : BuddyStatus.parse(json['status']! as String),
    dbPath: json['dbPath'] as String? ?? '',
    unreadCount: json['unreadCount'] as int? ?? 0,
    pendingWatcherApprovals: json['pendingWatcherApprovals'] as int? ?? 0,
    activeWatcherCount: json['activeWatcherCount'] as int? ?? 0,
    memoCount: json['memoCount'] as int? ?? 0,
    activeSessionStartedAt: _parseOptionalTimestamp(
      json['activeSessionStartedAt'],
    ),
    activeTurnSource: _parseOptionalTurnSource(json['activeTurnSource']),
    activeTurnLabel: json['activeTurnLabel'] as String?,
    activeTurnStartedAt: _parseOptionalTimestamp(json['activeTurnStartedAt']),
    lastTurnAt: _parseOptionalTimestamp(json['lastTurnAt']),
    nextHeartbeatAt: _parseOptionalTimestamp(json['nextHeartbeatAt']),
    lastError: json['lastError'] as String?,
    createdAt: DateTime.parse(json['createdAt']! as String).toUtc(),
    updatedAt: DateTime.parse(json['updatedAt']! as String).toUtc(),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'persona': persona,
    'color': color,
    'providerId': providerId,
    'model': model,
    'models': models,
    'thinkingLevel': thinkingLevel,
    'thinkingLevels': thinkingLevels,
    'subSessionProviderId': subSessionProviderId,
    'subSessionModel': subSessionModel,
    'subSessionThinkingLevel': subSessionThinkingLevel,
    'voiceModel': voiceModel,
    'voiceName': voiceName,
    'heartbeatMinutes': heartbeatMinutes,
    'sessionIdleMinutes': sessionIdleMinutes,
    'maxContextTokens': maxContextTokens,
    'maxSessionTurns': maxSessionTurns,
    'quietHoursStart': quietHoursStart,
    'quietHoursEnd': quietHoursEnd,
    'autoApproveWatchers': autoApproveWatchers,
    'paused': paused,
    'status': status.wire,
    'dbPath': dbPath,
    'unreadCount': unreadCount,
    'pendingWatcherApprovals': pendingWatcherApprovals,
    'activeWatcherCount': activeWatcherCount,
    'memoCount': memoCount,
    'activeSessionStartedAt': activeSessionStartedAt?.toUtc().toIso8601String(),
    'activeTurnSource': activeTurnSource?.wire,
    'activeTurnLabel': activeTurnLabel,
    'activeTurnStartedAt': activeTurnStartedAt?.toUtc().toIso8601String(),
    'lastTurnAt': lastTurnAt?.toUtc().toIso8601String(),
    'nextHeartbeatAt': nextHeartbeatAt?.toUtc().toIso8601String(),
    'lastError': lastError,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  @override
  bool operator ==(Object other) =>
      other is Buddy &&
      other.id == id &&
      other.name == name &&
      other.persona == persona &&
      other.color == color &&
      other.providerId == providerId &&
      other.model == model &&
      _listEquals(other.models, models) &&
      other.thinkingLevel == thinkingLevel &&
      _listEquals(other.thinkingLevels, thinkingLevels) &&
      other.subSessionProviderId == subSessionProviderId &&
      other.subSessionModel == subSessionModel &&
      other.subSessionThinkingLevel == subSessionThinkingLevel &&
      other.voiceModel == voiceModel &&
      other.voiceName == voiceName &&
      other.heartbeatMinutes == heartbeatMinutes &&
      other.sessionIdleMinutes == sessionIdleMinutes &&
      other.maxContextTokens == maxContextTokens &&
      other.maxSessionTurns == maxSessionTurns &&
      other.quietHoursStart == quietHoursStart &&
      other.quietHoursEnd == quietHoursEnd &&
      other.autoApproveWatchers == autoApproveWatchers &&
      other.paused == paused &&
      other.status == status &&
      other.dbPath == dbPath &&
      other.unreadCount == unreadCount &&
      other.pendingWatcherApprovals == pendingWatcherApprovals &&
      other.activeWatcherCount == activeWatcherCount &&
      other.memoCount == memoCount &&
      other.activeSessionStartedAt == activeSessionStartedAt &&
      other.activeTurnSource == activeTurnSource &&
      other.activeTurnLabel == activeTurnLabel &&
      other.activeTurnStartedAt == activeTurnStartedAt &&
      other.lastTurnAt == lastTurnAt &&
      other.nextHeartbeatAt == nextHeartbeatAt &&
      other.lastError == lastError &&
      other.createdAt == createdAt &&
      other.updatedAt == updatedAt;

  @override
  int get hashCode => Object.hashAll(<Object?>[
    id,
    name,
    persona,
    color,
    providerId,
    model,
    Object.hashAll(models),
    thinkingLevel,
    Object.hashAll(thinkingLevels),
    subSessionProviderId,
    subSessionModel,
    subSessionThinkingLevel,
    voiceModel,
    voiceName,
    heartbeatMinutes,
    sessionIdleMinutes,
    maxContextTokens,
    maxSessionTurns,
    quietHoursStart,
    quietHoursEnd,
    autoApproveWatchers,
    paused,
    status,
    dbPath,
    unreadCount,
    pendingWatcherApprovals,
    activeWatcherCount,
    memoCount,
    activeSessionStartedAt,
    activeTurnSource,
    activeTurnLabel,
    activeTurnStartedAt,
    lastTurnAt,
    nextHeartbeatAt,
    lastError,
    createdAt,
    updatedAt,
  ]);
}

/// One working-memory entry in a Buddy's memo pad (`memos` table).
class BuddyMemo {
  const BuddyMemo({
    required this.id,
    required this.content,
    required this.createdAt,
    required this.updatedAt,
    this.key,
    this.expiresAt,
  });

  final int id;
  final String? key;
  final String content;
  final DateTime? expiresAt;
  final DateTime createdAt;
  final DateTime updatedAt;

  factory BuddyMemo.fromJson(Map<String, Object?> json) => BuddyMemo(
    id: json['id']! as int,
    key: json['key'] as String?,
    content: json['content']! as String,
    expiresAt: _parseOptionalTimestamp(json['expiresAt']),
    createdAt: DateTime.parse(json['createdAt']! as String).toUtc(),
    updatedAt: DateTime.parse(json['updatedAt']! as String).toUtc(),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'key': key,
    'content': content,
    'expiresAt': expiresAt?.toUtc().toIso8601String(),
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  @override
  bool operator ==(Object other) =>
      other is BuddyMemo &&
      other.id == id &&
      other.key == key &&
      other.content == content &&
      other.expiresAt == expiresAt &&
      other.createdAt == createdAt &&
      other.updatedAt == updatedAt;

  @override
  int get hashCode =>
      Object.hash(id, key, content, expiresAt, createdAt, updatedAt);
}

/// A watcher script stored in a Buddy's SQLite database (`watchers` table).
class BuddyWatcher {
  const BuddyWatcher({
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
    required this.approved,
    required this.createdAt,
    required this.updatedAt,
    this.cwd,
    this.matchValue,
    this.lastMatched = false,
    this.lastCheckedAt,
    this.lastTriggeredAt,
    this.lastExitCode,
    this.lastOutput,
    this.consecutiveErrors = 0,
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

  /// True when either the Buddy allows auto-approved watchers or the daemon's
  /// trusted approval table holds a matching SHA-256 hash for `(script, cwd)`.
  final bool approved;
  final bool lastMatched;
  final DateTime? lastCheckedAt;
  final DateTime? lastTriggeredAt;
  final int? lastExitCode;
  final String? lastOutput;
  final int consecutiveErrors;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get pendingApproval => enabled && !approved;

  factory BuddyWatcher.fromJson(Map<String, Object?> json) => BuddyWatcher(
    id: json['id']! as String,
    name: json['name']! as String,
    script: json['script']! as String,
    cwd: json['cwd'] as String?,
    intervalSeconds: json['intervalSeconds'] as int? ?? 300,
    timeoutSeconds: json['timeoutSeconds'] as int? ?? 10,
    matchKind: BuddyWatcherMatchKind.parse(
      json['matchKind'] as String? ?? 'non_empty',
    ),
    matchValue: json['matchValue'] as String?,
    oneShot: json['oneShot'] as bool? ?? true,
    edgeTriggered: json['edgeTriggered'] as bool? ?? true,
    cooldownSeconds: json['cooldownSeconds'] as int? ?? 300,
    enabled: json['enabled'] as bool? ?? true,
    approved: json['approved'] as bool? ?? false,
    lastMatched: json['lastMatched'] as bool? ?? false,
    lastCheckedAt: _parseOptionalTimestamp(json['lastCheckedAt']),
    lastTriggeredAt: _parseOptionalTimestamp(json['lastTriggeredAt']),
    lastExitCode: json['lastExitCode'] as int?,
    lastOutput: json['lastOutput'] as String?,
    consecutiveErrors: json['consecutiveErrors'] as int? ?? 0,
    createdAt: DateTime.parse(json['createdAt']! as String).toUtc(),
    updatedAt: DateTime.parse(json['updatedAt']! as String).toUtc(),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'script': script,
    'cwd': cwd,
    'intervalSeconds': intervalSeconds,
    'timeoutSeconds': timeoutSeconds,
    'matchKind': matchKind.wire,
    'matchValue': matchValue,
    'oneShot': oneShot,
    'edgeTriggered': edgeTriggered,
    'cooldownSeconds': cooldownSeconds,
    'enabled': enabled,
    'approved': approved,
    'lastMatched': lastMatched,
    'lastCheckedAt': lastCheckedAt?.toUtc().toIso8601String(),
    'lastTriggeredAt': lastTriggeredAt?.toUtc().toIso8601String(),
    'lastExitCode': lastExitCode,
    'lastOutput': lastOutput,
    'consecutiveErrors': consecutiveErrors,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  @override
  bool operator ==(Object other) =>
      other is BuddyWatcher &&
      other.id == id &&
      other.name == name &&
      other.script == script &&
      other.cwd == cwd &&
      other.intervalSeconds == intervalSeconds &&
      other.timeoutSeconds == timeoutSeconds &&
      other.matchKind == matchKind &&
      other.matchValue == matchValue &&
      other.oneShot == oneShot &&
      other.edgeTriggered == edgeTriggered &&
      other.cooldownSeconds == cooldownSeconds &&
      other.enabled == enabled &&
      other.approved == approved &&
      other.lastMatched == lastMatched &&
      other.lastCheckedAt == lastCheckedAt &&
      other.lastTriggeredAt == lastTriggeredAt &&
      other.lastExitCode == lastExitCode &&
      other.lastOutput == lastOutput &&
      other.consecutiveErrors == consecutiveErrors &&
      other.createdAt == createdAt &&
      other.updatedAt == updatedAt;

  @override
  int get hashCode => Object.hashAll(<Object?>[
    id,
    name,
    script,
    cwd,
    intervalSeconds,
    timeoutSeconds,
    matchKind,
    matchValue,
    oneShot,
    edgeTriggered,
    cooldownSeconds,
    enabled,
    approved,
    lastMatched,
    lastCheckedAt,
    lastTriggeredAt,
    lastExitCode,
    lastOutput,
    consecutiveErrors,
    createdAt,
    updatedAt,
  ]);
}

/// Audit record of one Buddy turn (including silent heartbeats).
class BuddyTurn {
  const BuddyTurn({
    required this.id,
    required this.providerId,
    required this.source,
    required this.spoke,
    required this.status,
    required this.startedAt,
    this.providerSessionId,
    this.model,
    this.watcherId,
    this.watcherName,
    this.inputTokens,
    this.outputTokens,
    this.cacheReadTokens,
    this.cost,
    this.finishedAt,
  });

  final String id;
  final String? providerSessionId;
  final String providerId;
  final String? model;
  final BuddyTurnSource source;
  final String? watcherId;
  final String? watcherName;
  final bool spoke;
  final String status;
  final int? inputTokens;
  final int? outputTokens;
  final int? cacheReadTokens;
  final String? cost;
  final DateTime startedAt;
  final DateTime? finishedAt;

  factory BuddyTurn.fromJson(Map<String, Object?> json) => BuddyTurn(
    id: json['id']! as String,
    providerSessionId: json['providerSessionId'] as String?,
    providerId: json['providerId']! as String,
    model: json['model'] as String?,
    source: BuddyTurnSource.parse(json['source']! as String),
    watcherId: json['watcherId'] as String?,
    watcherName: json['watcherName'] as String?,
    spoke: json['spoke'] as bool? ?? false,
    status: json['status']! as String,
    inputTokens: json['inputTokens'] as int?,
    outputTokens: json['outputTokens'] as int?,
    cacheReadTokens: json['cacheReadTokens'] as int?,
    cost: json['cost'] as String?,
    startedAt: DateTime.parse(json['startedAt']! as String).toUtc(),
    finishedAt: _parseOptionalTimestamp(json['finishedAt']),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'providerSessionId': providerSessionId,
    'providerId': providerId,
    'model': model,
    'source': source.wire,
    'watcherId': watcherId,
    'watcherName': watcherName,
    'spoke': spoke,
    'status': status,
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'cacheReadTokens': cacheReadTokens,
    'cost': cost,
    'startedAt': startedAt.toUtc().toIso8601String(),
    'finishedAt': finishedAt?.toUtc().toIso8601String(),
  };

  @override
  bool operator ==(Object other) =>
      other is BuddyTurn &&
      other.id == id &&
      other.providerSessionId == providerSessionId &&
      other.providerId == providerId &&
      other.model == model &&
      other.source == source &&
      other.watcherId == watcherId &&
      other.watcherName == watcherName &&
      other.spoke == spoke &&
      other.status == status &&
      other.inputTokens == inputTokens &&
      other.outputTokens == outputTokens &&
      other.cacheReadTokens == cacheReadTokens &&
      other.cost == cost &&
      other.startedAt == startedAt &&
      other.finishedAt == finishedAt;

  @override
  int get hashCode => Object.hash(
    id,
    providerSessionId,
    providerId,
    model,
    source,
    watcherId,
    watcherName,
    spoke,
    status,
    inputTokens,
    outputTokens,
    cacheReadTokens,
    cost,
    startedAt,
    finishedAt,
  );
}

/// Paginated `buddies.history` response.
class BuddyHistoryPage {
  const BuddyHistoryPage({required this.events, required this.hasMore});

  final List<SessionEvent> events;
  final bool hasMore;

  factory BuddyHistoryPage.fromJson(Map<String, Object?> json) =>
      BuddyHistoryPage(
        events: List<SessionEvent>.unmodifiable(
          (json['events'] as List? ?? const <Object?>[]).map(
            (Object? e) => SessionEvent.fromJson((e! as Map).cast()),
          ),
        ),
        hasMore: json['hasMore'] as bool? ?? false,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'events': <Map<String, Object?>>[
      for (final SessionEvent event in events) event.toJson(),
    ],
    'hasMore': hasMore,
  };
}

/// Active Gemini Live Interactions voice call session returned by
/// `buddies.call.start`.
class BuddyVoiceCallSession {
  const BuddyVoiceCallSession({
    required this.callId,
    required this.buddyId,
    required this.interactionId,
    required this.authToken,
    required this.webrtcUrl,
    required this.model,
    required this.voice,
    required this.startedAt,
  });

  final String callId;
  final String buddyId;
  final String interactionId;
  final String authToken;
  final String webrtcUrl;
  final String model;
  final String voice;
  final DateTime startedAt;

  factory BuddyVoiceCallSession.fromJson(Map<String, Object?> json) =>
      BuddyVoiceCallSession(
        callId: json['callId']! as String,
        buddyId: json['buddyId']! as String,
        interactionId: json['interactionId']! as String,
        authToken: json['authToken']! as String,
        webrtcUrl: json['webrtcUrl']! as String,
        model: json['model']! as String,
        voice: json['voice']! as String,
        startedAt: DateTime.parse(json['startedAt']! as String).toUtc(),
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'callId': callId,
    'buddyId': buddyId,
    'interactionId': interactionId,
    'authToken': authToken,
    'webrtcUrl': webrtcUrl,
    'model': model,
    'voice': voice,
    'startedAt': startedAt.toUtc().toIso8601String(),
  };

  @override
  bool operator ==(Object other) =>
      other is BuddyVoiceCallSession &&
      other.callId == callId &&
      other.buddyId == buddyId &&
      other.interactionId == interactionId &&
      other.authToken == authToken &&
      other.webrtcUrl == webrtcUrl &&
      other.model == model &&
      other.voice == voice &&
      other.startedAt == startedAt;

  @override
  int get hashCode => Object.hash(
    callId,
    buddyId,
    interactionId,
    authToken,
    webrtcUrl,
    model,
    voice,
    startedAt,
  );
}

/// One finalized spoken transcript segment captured during a Buddy voice call.
class BuddyVoiceTranscriptSegment {
  const BuddyVoiceTranscriptSegment({
    required this.id,
    required this.speaker,
    required this.text,
    required this.timestamp,
  });

  final String id;

  /// `'user'` or `'buddy'`.
  final String speaker;
  final String text;
  final DateTime timestamp;

  factory BuddyVoiceTranscriptSegment.fromJson(Map<String, Object?> json) {
    final String rawSpeaker = (json['speaker'] as String? ?? 'buddy').trim();
    final String speaker = rawSpeaker == 'user' ? 'user' : 'buddy';
    return BuddyVoiceTranscriptSegment(
      id: json['id']! as String,
      speaker: speaker,
      text: json['text']! as String,
      timestamp: DateTime.parse(json['timestamp']! as String).toUtc(),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'speaker': speaker,
    'text': text,
    'timestamp': timestamp.toUtc().toIso8601String(),
  };

  @override
  bool operator ==(Object other) =>
      other is BuddyVoiceTranscriptSegment &&
      other.id == id &&
      other.speaker == speaker &&
      other.text == text &&
      other.timestamp == timestamp;

  @override
  int get hashCode => Object.hash(id, speaker, text, timestamp);
}

/// Result returned by `buddies.call.toolCall` to forward onto the Gemini
/// WebRTC `"events"` DataChannel as a `function_result`.
class BuddyVoiceToolResult {
  const BuddyVoiceToolResult({
    required this.callId,
    required this.name,
    required this.output,
    this.isError = false,
    this.endCall = false,
  });

  final String callId;
  final String name;
  final String output;
  final bool isError;
  final bool endCall;

  factory BuddyVoiceToolResult.fromJson(Map<String, Object?> json) =>
      BuddyVoiceToolResult(
        callId: json['callId']! as String,
        name: json['name']! as String,
        output: json['output']! as String,
        isError: json['isError'] as bool? ?? false,
        endCall: json['endCall'] as bool? ?? false,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'callId': callId,
    'name': name,
    'output': output,
    'isError': isError,
    'endCall': endCall,
  };

  @override
  bool operator ==(Object other) =>
      other is BuddyVoiceToolResult &&
      other.callId == callId &&
      other.name == name &&
      other.output == output &&
      other.isError == isError &&
      other.endCall == endCall;

  @override
  int get hashCode => Object.hash(callId, name, output, isError, endCall);
}

/// Refreshed ephemeral token returned by `buddies.call.refreshToken`.
class BuddyVoiceTokenRefresh {
  const BuddyVoiceTokenRefresh({
    required this.interactionId,
    required this.authToken,
    required this.webrtcUrl,
  });

  final String interactionId;
  final String authToken;
  final String webrtcUrl;

  factory BuddyVoiceTokenRefresh.fromJson(Map<String, Object?> json) =>
      BuddyVoiceTokenRefresh(
        interactionId: json['interactionId']! as String,
        authToken: json['authToken']! as String,
        webrtcUrl: json['webrtcUrl']! as String,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'interactionId': interactionId,
    'authToken': authToken,
    'webrtcUrl': webrtcUrl,
  };

  @override
  bool operator ==(Object other) =>
      other is BuddyVoiceTokenRefresh &&
      other.interactionId == interactionId &&
      other.authToken == authToken &&
      other.webrtcUrl == webrtcUrl;

  @override
  int get hashCode => Object.hash(interactionId, authToken, webrtcUrl);
}
