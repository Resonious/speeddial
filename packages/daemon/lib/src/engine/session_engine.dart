/// [SessionEngine]: owns live provider processes per session and maps their
/// updates onto protocol [SessionEvent]s, persisting every event with a
/// per-session sequence number and broadcasting it.
///
/// Lifecycle:
///   * `createSession` spawns the selected provider transport in the session
///     cwd, creates a provider session, and persists an idle protocol session.
///   * `sendMessage` runs a turn: user message event (with attachment metadata
///     when supported files were attached), status `running`, mapped provider
///     updates (chunks, tools, activities, plan, usage) streamed and persisted,
///     permission requests parked until `respondPermission`, then
///     `turnComplete` and status `idle`.
///   * `cancel` cancels the running turn via the agent.
///   * `delete` kills the agent and removes the session (and its events).
///
/// Daemon restarts: the provider-side session id is persisted at creation, so
/// `sendMessage` can lazily respawn the transport and resume that session
/// ([SessionEngine.restore] only flags sessions interrupted mid-turn).
///
/// fs/read+write requests from agents are served with paths confined to the
/// session cwd; anything escaping it is rejected with a JSON-RPC error.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:uuid/uuid.dart';

import '../acp/acp_client.dart';
import '../acp/acp_types.dart';
import '../agents/agent_client.dart';
import '../agents/native_commands.dart';
import '../ante/ante_client.dart';
import '../codex/codex_client.dart';
import '../freehand/freehand_client.dart';
import '../git/git_service.dart';
import '../git/pull_request_receipt.dart';
import '../mcp/built_in_mcp_server.dart';
import '../notifications/final_reply.dart';
import '../providers/provider_registry.dart';
import '../store/daemon_store.dart';
import '../store/upload_store.dart';
import 'event_mapper.dart';
import 'archive_service.dart';
import 'worktree_result.dart';

/// JSON-RPC code: invalid params (PROTOCOL.md `-32602`), used for
/// `sessions.create` cwd confinement rejects.
const int _kErrInvalidParams = -32602;

/// The four protocol session fields backed by ACP config options, as
/// reported by one configOptions snapshot: the current model + advertised
/// models, and the current thinking level + advertised levels. Providers
/// exposing neither option report null/empty.
typedef _ConfigSnapshot = ({
  String? model,
  List<String> models,
  String? thinkingLevel,
  List<String> thinkingLevels,
});

/// One live engine session: its agent client plus in-memory turn state.
class _LiveSession {
  _LiveSession({
    required this.session,
    required this.client,
    required this.providerSessionId,
    required this.canLoadSession,
    this.modelConfigId,
    this.thinkingConfigId,
    DateTime? lastIdleAt,
  }) : lastIdleAt = lastIdleAt ?? DateTime.now().toUtc();

  Session session;
  final AgentClient client;
  final String providerSessionId;

  /// Whether the provider advertised `loadSession` support on initialization.
  /// Only load-capable sessions can sleep without losing conversation state.
  final bool canLoadSession;

  /// When this live agent last became idle (created, resumed, finished a turn,
  /// or finished background activity). Drives automatic idle sleep.
  DateTime lastIdleAt;

  /// Running background provider activities (`subagent`, `task`, `background`),
  /// keyed by activity id → display title.
  final Map<String, String> backgroundActivities = <String, String>{};

  /// Running background tool tasks (background Bash commands, async subagents,
  /// Claude `_meta.claudeCode.task`), keyed by task/tool id → display title.
  final Map<String, String> backgroundToolTasks = <String, String>{};

  /// True while the agent is streaming updates outside a client turn (for
  /// example, OMP waking up to process a finished subagent).
  bool backgroundTurnActive = false;
  String? backgroundTurnTitle;
  Timer? backgroundTurnTimer;

  bool get hasBackgroundWork =>
      backgroundActivities.isNotEmpty ||
      backgroundToolTasks.isNotEmpty ||
      backgroundTurnActive;

  List<String> activeBackgroundTaskTitles() {
    final List<String> titles = <String>[];
    final Set<String> seen = <String>{};
    void addTitle(String raw) {
      final String title = raw.trim();
      if (title.isEmpty) return;
      if (seen.add(title)) titles.add(title);
    }

    for (final String title in backgroundActivities.values) {
      addTitle(title);
    }
    for (final String title in backgroundToolTasks.values) {
      addTitle(title);
    }
    if (backgroundTurnActive && titles.isEmpty) {
      addTitle(backgroundTurnTitle ?? 'Working in background');
    }
    return List<String>.unmodifiable(titles);
  }

  void clearBackgroundState() {
    backgroundTurnTimer?.cancel();
    backgroundTurnTimer = null;
    backgroundTurnActive = false;
    backgroundTurnTitle = null;
    backgroundActivities.clear();
    backgroundToolTasks.clear();
  }

  /// The config option id of the provider's model, null when the provider
  /// exposes none.
  String? modelConfigId;

  /// The config option id of the provider's thinking/effort level, null when
  /// the provider exposes none.
  String? thinkingConfigId;

  /// The in-flight turn future, or null when idle.
  Future<void>? turn;
  bool maintaining = false;
  Future<void> worktreeUpdates = Future<void>.value();
  final Set<String> adoptedWorktreeCalls = <String>{};
  int? userMessageSeq;
  bool agentResponded = false;
  bool agentWorked = false;

  /// Present only for an active turn when completion notifications are on.
  FinalReply? finalReply;

  /// Lifetime subscription to the provider's session updates, attached when
  /// the live session is created and cancelled at teardown. Agents like OMP
  /// keep working after yielding a turn (a finished subagent wakes the main
  /// agent) and emit updates with no client turn in flight; listening only
  /// while a turn runs would drop them.
  StreamSubscription<AcpSessionUpdate>? updatesSubscription;

  /// Whether the busy-wait activity is currently shown: the in-flight
  /// prompt was rejected as busy and is being retried until the agent's own
  /// background turn releases it.
  bool busyWaitActive = false;

  /// Parked permission requests: requestId → completer of the chosen option.
  final Map<String, Completer<String>> pendingPermissions = {};
  final Map<String, List<UserQuestion>> pendingQuestions = {};

  /// Fallback logical-content identities for providers (currently Ante, and
  /// legacy ACP agents) that do not identify message/thought chunks.
  String? syntheticMessageId;
  String? syntheticThoughtId;

  /// Provider activity ids already inserted in this session's timeline.
  /// Later snapshots update those rows in place and are not content
  /// boundaries; the first snapshot is.
  final Set<String> activityIds = <String>{};

  /// Set before the client is torn down so a dying turn suppresses its
  /// error events.
  bool closed = false;

  String get sessionId => session.id;
  String get cwd => session.cwd;
}

/// A validated, persisted attachment ready for the turn: its metadata plus
/// decoded text when the payload is text-like, or the stored file of a
/// file-backed attachment (whose [data] payload is empty).
class _PreparedAttachment {
  _PreparedAttachment({required this.data, required this.text, this.path});

  final AttachmentData data;
  final String? text;
  final String? path;
}

/// Provider prompt context prepared from the copied history of a fork.
typedef _ForkContext = ({
  String transcript,
  List<_PreparedAttachment> attachments,
});
typedef _BuiltInMcpConfig = ({
  String daemonUrl,
  String? httpUrl,
  String Function(Session session) secretForSession,
  String command,
  List<String> args,
});

/// Owns one background startup and its optional accepted first turn.
class _SessionPreparation {
  late Future<void> task;
  AgentClient? client;
  bool cancelled = false;
  ({String text, List<_PreparedAttachment> attachments})? queued;
}

/// One message waiting in a session's queue, with its attachments already
/// persisted so later delivery needs no client payloads.
class _QueuedEntry {
  _QueuedEntry(this.message, this.attachments);

  final QueuedMessage message;
  final List<_PreparedAttachment> attachments;
}

/// Messages sent while a turn was running, delivered one turn at a time in
/// order. Held in memory: a daemon restart discards them.
class _SessionQueueState {
  final List<_QueuedEntry> entries = <_QueuedEntry>[];

  /// The last turn was cancelled or failed, so delivery waits for the user.
  bool paused = false;
}

/// Orchestrates agent transports and the project session lifecycle.
class SessionEngine {
  SessionEngine({
    required DaemonStore store,
    required ProviderRegistry providers,
    GitService? git,
    Future<void> Function(Session session, String finalText)? onTurnComplete,
    Future<void> Function(Session session, PermissionRequest request)?
    onPermissionRequest,
    Future<void> Function(Session session, String message)? onTurnError,
    Duration autoArchiveAfter = const Duration(hours: 72),
    int autoArchiveKeep = 5,
    Duration autoArchiveCheckInterval = const Duration(minutes: 1),
    Duration autoSleepAfter = const Duration(minutes: kDefaultAutoSleepMinutes),
    Duration backgroundTurnSettleDuration = const Duration(seconds: 10),
  }) : _store = store, // ignore: prefer_initializing_formals
       _providers = providers, // ignore: prefer_initializing_formals
       _git = git, // ignore: prefer_initializing_formals
       _onTurnComplete = onTurnComplete, // ignore: prefer_initializing_formals
       _onPermissionRequested = onPermissionRequest,
       _onTurnError = onTurnError, // ignore: prefer_initializing_formals
       _autoArchiveAfter = autoArchiveAfter,
       _autoArchiveKeep = autoArchiveKeep,
       _autoArchiveCheckInterval = autoArchiveCheckInterval,
       _autoSleepAfter = autoSleepAfter,
       _backgroundTurnSettleDuration = backgroundTurnSettleDuration {
    if (autoArchiveAfter.isNegative) {
      throw ArgumentError.value(autoArchiveAfter, 'autoArchiveAfter');
    }
    if (autoArchiveKeep < 0) {
      throw ArgumentError.value(autoArchiveKeep, 'autoArchiveKeep');
    }
    if (autoArchiveCheckInterval <= Duration.zero) {
      throw ArgumentError.value(
        autoArchiveCheckInterval,
        'autoArchiveCheckInterval',
      );
    }
    if (autoSleepAfter.isNegative) {
      throw ArgumentError.value(autoSleepAfter, 'autoSleepAfter');
    }
    if (backgroundTurnSettleDuration <= Duration.zero) {
      throw ArgumentError.value(
        backgroundTurnSettleDuration,
        'backgroundTurnSettleDuration',
      );
    }
  }

  final Duration _autoArchiveAfter;
  final int _autoArchiveKeep;
  final Duration _autoArchiveCheckInterval;
  Duration _autoSleepAfter;
  final Duration _backgroundTurnSettleDuration;
  Timer? _housekeepingTimer;

  /// Monotonic timestamps for runtime-only state changes (sleep, wake,
  /// background tasks) so clients never overwrite newer runtime state with
  /// an older persisted `updatedAt`.
  final Map<String, DateTime> _runtimeUpdatedAt = <String, DateTime>{};

  /// Current idle-sleep timeout in whole minutes (0 disables automatic sleep).
  int get autoSleepMinutes => _autoSleepAfter.inMinutes;

  /// Updates the idle-sleep timeout at runtime and adjusts housekeeping.
  void setAutoSleepMinutes(int minutes) {
    if (minutes < 0 || Duration(minutes: minutes).inMinutes != minutes) {
      throw ArgumentError.value(minutes, 'minutes');
    }
    _autoSleepAfter = Duration(minutes: minutes);
    if (!_restarting) {
      _syncHousekeepingTimer();
      if (_autoSleepAfter > Duration.zero) {
        unawaited(sleepInactiveSessions());
      }
    }
  }

  final DaemonStore _store;

  /// Chunked attachment uploads awaiting `sessions.send`.
  UploadStore get uploads => _uploads ??= UploadStore(_store.filesPath);
  UploadStore? _uploads;
  final ProviderRegistry _providers;
  final Future<void> Function(Session session, String finalText)?
  _onTurnComplete;
  final Future<void> Function(Session session, PermissionRequest request)?
  _onPermissionRequested;
  final Future<void> Function(Session session, String message)? _onTurnError;

  /// Optional listener notified whenever a Buddy-owned session finishes a turn
  /// (`completed`, `cancelled`, or `error`).
  void Function(
    Session session, {
    required String outcome,
    String? finalText,
    String? errorMessage,
  })?
  onSessionTurnFinished;
  final Set<Future<void>> _turnNotifications = <Future<void>>{};

  /// Git operations for per-session worktrees (`baseBranch` on
  /// [createSession]); null only in tests that never pass a base branch.
  final GitService? _git;
  final Uuid _uuid = const Uuid();

  final Map<String, _LiveSession> _live = {};
  final Map<String, _SessionPreparation> _preparations = {};
  final Map<String, _SessionQueueState> _queues = {};
  int _pendingOperations = 0;
  bool _restarting = false;
  bool _clearingArchive = false;
  Future<ClearArchiveResult>? _archiveClearTask;

  bool get hasActiveSessions =>
      _pendingOperations > 0 ||
      _preparations.isNotEmpty ||
      _resuming.isNotEmpty ||
      _queues.keys.any(_hasPendingQueue) ||
      _live.values.any(
        (live) =>
            live.turn != null ||
            live.hasBackgroundWork ||
            live.session.status == SessionStatus.running ||
            live.session.status == SessionStatus.waitingPermission,
      );

  Future<T> _withSessionOperation<T>(Future<T> Function() operation) async {
    if (_restarting) throw DaemonError(kErrConflict, 'Daemon restarting');
    if (_clearingArchive) {
      throw DaemonError(kErrConflict, 'Archive cleanup in progress');
    }
    _pendingOperations++;
    try {
      return await operation();
    } finally {
      _pendingOperations--;
    }
  }

  bool prepareForRestart() {
    if (hasActiveSessions) return false;
    _restarting = true;
    return true;
  }

  _BuiltInMcpConfig? _builtInMcp;
  Future<void> Function()? _prepareMcpServers;

  /// Configures the daemon-owned MCP server that is included in every
  /// subsequent provider session creation or resume. Agents advertising
  /// `mcpCapabilities.http: true` connect directly to [httpUrl]; stdio-only
  /// agents spawn [command] with [args].
  void configureBuiltInMcp({
    required String daemonUrl,
    String? httpUrl,
    required String Function(Session session) secretForSession,
    required String command,
    required List<String> args,
  }) {
    _builtInMcp = (
      daemonUrl: daemonUrl,
      httpUrl: httpUrl,
      secretForSession: secretForSession,
      command: command,
      args: List<String>.unmodifiable(args),
    );
  }

  /// Configures daemon-owned authentication preparation for remote MCP
  /// servers. Called immediately before every provider session start/resume.
  void configureMcpAuth({required Future<void> Function() prepare}) {
    _prepareMcpServers = prepare;
  }

  static bool _supportsHttpMcp(InitializeResult info) {
    final Object? raw =
        info.agentCapabilities['mcpCapabilities'] ??
        info.agentCapabilities['mcp_capabilities'];
    return raw is Map && raw['http'] == true;
  }

  List<Map<String, Object?>> _mcpServersFor(
    Session session,
    InitializeResult info,
  ) {
    if (info.agentCapabilities['mcpServers'] == false) {
      return const <Map<String, Object?>>[];
    }
    final _BuiltInMcpConfig? builtIn = _builtInMcp;
    if (builtIn == null) return const <Map<String, Object?>>[];
    final String secret = builtIn.secretForSession(session);
    final String? httpUrl = builtIn.httpUrl;
    if (httpUrl != null && _supportsHttpMcp(info)) {
      return <Map<String, Object?>>[
        <String, Object?>{
          'type': 'http',
          'name': kMcpServerName,
          'url': httpUrl,
          'headers': <Object?>[
            <String, Object?>{
              'name': 'Authorization',
              'value': 'Bearer $secret',
            },
            <String, Object?>{
              'name': kMcpSessionIdHeader,
              'value': session.id,
            },
          ],
        },
      ];
    }
    return <Map<String, Object?>>[
      <String, Object?>{
        'name': kMcpServerName,
        'command': builtIn.command,
        'args': builtIn.args,
        'env': <Object?>[
          <String, Object?>{
            'name': kMcpDaemonUrlEnv,
            'value': builtIn.daemonUrl,
          },
          <String, Object?>{'name': kMcpSecretEnv, 'value': secret},
          <String, Object?>{'name': kMcpSessionIdEnv, 'value': session.id},
          <String, Object?>{'name': kMcpSessionCwdEnv, 'value': session.cwd},
        ],
      },
    ];
  }

  final Set<String> _mcpReloadPending = <String>{};
  final Set<String> _environmentReloadPending = <String>{};

  /// Disconnects idle, reload-capable agents so their next turn resumes with
  /// the current daemon-managed MCP list. Running turns are marked and parked
  /// before their next prompt. Agents without `session/load` keep their current
  /// connections; saved changes still apply to all newly created sessions.
  Future<void> reloadMcpServers({String? projectId}) async {
    for (final _LiveSession live in _live.values.toList(growable: false)) {
      if (projectId != null && live.session.projectId != projectId) continue;
      if (live.turn != null) {
        _mcpReloadPending.add(live.session.id);
        continue;
      }
      await _parkForReload(live, environment: false);
    }
  }

  /// Disconnects idle, resume-capable agents so their next turn respawns the
  /// harness with the current daemon-managed environment. Running turns are
  /// marked and parked before their next prompt. Agents without
  /// `session/load` keep their process (and its environment) until they end.
  Future<void> reloadEnvironment() async {
    FreehandClient.clearCaches();
    for (final _LiveSession live in _live.values.toList(growable: false)) {
      if (live.turn != null) {
        _environmentReloadPending.add(live.session.id);
        continue;
      }
      await _parkForReload(live, environment: true);
    }
  }

  /// Parks [live] so the next turn resumes it in a fresh process. An MCP-only
  /// reload is pointless for agents that take no MCP servers; an environment
  /// reload applies to any agent that can resume.
  Future<bool> _parkForReload(
    _LiveSession live, {
    required bool environment,
  }) async {
    final InitializeResult info = await live.client.initialized;
    if (!environment && info.agentCapabilities['mcpServers'] == false) {
      return false;
    }
    if (info.agentCapabilities['loadSession'] != true) return false;
    final String sessionId = live.session.id;
    if (!identical(_live[sessionId], live)) return false;
    _live.remove(sessionId);
    _mcpReloadPending.remove(sessionId);
    _environmentReloadPending.remove(sessionId);
    live.closed = true;
    live.clearBackgroundState();
    await live.updatesSubscription?.cancel();
    await live.client.dispose();
    _broadcastRuntimeState(sessionId);
    return true;
  }

  /// Per-session in-flight tool call state (toolCallId → protocol ToolCall),
  /// cleared at the start of every turn.
  final Map<String, Map<String, ToolCall>> _toolCalls = {};

  /// Attachment metadata for image bytes already persisted during the
  /// current turn, keyed by session then MIME+digest. Providers commonly
  /// repeat the complete tool content on terminal updates; this prevents
  /// those snapshots from storing the same image more than once.
  final Map<String, Map<String, Attachment>> _toolCallImages = {};

  // Synchronous broadcast controllers: subscription listeners that are
  // attached *before* an engine call (createSession/delete/sendMessage/...)
  // must observe the emissions as soon as that awaited call returns. With the
  // default async delivery the event is only dispatched a full event-loop turn
  // after the emitting method (which does real I/O: spawning an agent, awaiting
  // the turn, disposing the process) completes, so listeners see it too late.
  final StreamController<({String sessionId, int seq, SessionEvent event})>
  _eventsController = StreamController.broadcast(sync: true);
  final StreamController<Session> _sessionChangesController =
      StreamController.broadcast(sync: true);
  final StreamController<String> _sessionRemovalsController =
      StreamController.broadcast(sync: true);
  final StreamController<SessionQueue> _queueChangesController =
      StreamController.broadcast(sync: true);

  /// Persisted/broadcast events with their per-session sequence numbers.
  Stream<({String sessionId, int seq, SessionEvent event})> get events =>
      _eventsController.stream;

  /// Session created or any metadata/status change.
  Stream<Session> get sessionChanges => _sessionChangesController.stream;

  /// Session ids deleted (agent killed, rows removed).
  Stream<String> get sessionRemovals => _sessionRemovalsController.stream;

  /// A session's message queue changed (PROTOCOL.md `session.queue`).
  Stream<SessionQueue> get queueChanges => _queueChangesController.stream;

  /// Reconciles persisted sessions with a fresh process table after a daemon
  /// restart. Agent processes are gone, but sessions persist them lazily:
  /// [sendMessage] respawns the agent and resumes it via ACP `session/load`
  /// (see [_resume]), so idle sessions keep their status. Only sessions
  /// interrupted mid-turn ([SessionStatus.running]/[SessionStatus.waitingPermission]
  /// at shutdown) are marked `error`, with a persisted note in their history
  /// explaining the interruption. Call once at startup.
  Future<void> restore() async {
    for (final session in _store.listSessions(includeArchived: true)) {
      if (session.status != SessionStatus.running &&
          session.status != SessionStatus.waitingPermission &&
          !session.preparing) {
        continue;
      }
      final updated = _withStatus(session, SessionStatus.error, activity: true);
      _store.updateSession(updated);
      final int seq = _store.nextSeq(session.id);
      final SessionEvent event = _store.appendEvent(
        session.id,
        seq,
        SessionErrorEvent(
          retryMessageSeq: session.preparing
              ? _pendingUserMessage(session.id)?.seq
              : null,
          message: session.preparing
              ? 'Daemon restarted during preparation. Send a message to retry; queued messages were not sent.'
              : 'Daemon restarted before the turn completed',
        ),
      );
      if (!_eventsController.isClosed) {
        _eventsController.add((sessionId: session.id, seq: seq, event: event));
      }
      if (!_sessionChangesController.isClosed) {
        _sessionChangesController.add(decorateSession(updated));
      }
    }
    _syncHousekeepingTimer();
    if (_autoArchiveAfter > Duration.zero && !_restarting) {
      _checkAutoArchive();
    }
  }

  void _syncHousekeepingTimer() {
    _housekeepingTimer?.cancel();
    _housekeepingTimer = null;
    if (_restarting) return;
    if (_autoArchiveAfter > Duration.zero || _autoSleepAfter > Duration.zero) {
      _housekeepingTimer = Timer.periodic(_autoArchiveCheckInterval, (_) {
        if (_autoArchiveAfter > Duration.zero) _checkAutoArchive();
        if (_autoSleepAfter > Duration.zero) _checkAutoSleep();
      });
    }
  }

  void _checkAutoArchive() {
    try {
      archiveInactiveSessions();
    } on Object catch (error, stack) {
      stderr.writeln('speeddial: automatic archival failed: $error\n$stack');
    }
  }

  void _checkAutoSleep() {
    unawaited(
      sleepInactiveSessions().catchError((Object error, StackTrace stack) {
        stderr.writeln('speeddial: automatic sleep failed: $error\n$stack');
        return 0;
      }),
    );
  }

  /// Puts eligible idle, resumable sessions to sleep to free agent memory.
  /// Runs once a minute even without connected clients.
  Future<int> sleepInactiveSessions({DateTime? now}) async {
    if (_restarting || _clearingArchive || _autoSleepAfter == Duration.zero) {
      return 0;
    }
    final DateTime cutoff = (now ?? DateTime.now().toUtc()).subtract(
      _autoSleepAfter,
    );
    final List<_LiveSession> candidates = <_LiveSession>[];
    for (final _LiveSession live in _live.values.toList(growable: false)) {
      if (_canAutoSleep(live, cutoff)) {
        candidates.add(live);
      }
    }
    int slept = 0;
    for (final _LiveSession live in candidates) {
      if (!identical(_live[live.sessionId], live) ||
          !_canAutoSleep(live, cutoff)) {
        continue;
      }
      await _disposeLiveAsleep(live);
      slept++;
    }
    return slept;
  }

  bool _canAutoSleep(_LiveSession live, DateTime cutoff) {
    final String sessionId = live.sessionId;
    if (live.closed || live.client.isClosed) return false;
    if (!live.canLoadSession) return false;
    if (live.turn != null || live.maintaining) return false;
    if (live.pendingPermissions.isNotEmpty) return false;
    if (live.hasBackgroundWork) return false;
    if (_preparations.containsKey(sessionId) ||
        _resuming.containsKey(sessionId)) {
      return false;
    }
    if (_hasPendingQueue(sessionId)) return false;
    final Session? stored = _store.getSession(sessionId);
    if (stored == null ||
        stored.preparing ||
        stored.status == SessionStatus.running ||
        stored.status == SessionStatus.waitingPermission ||
        stored.status == SessionStatus.closed) {
      return false;
    }
    return !live.lastIdleAt.isAfter(cutoff);
  }

  Future<void> _disposeLiveAsleep(_LiveSession live) async {
    final String sessionId = live.sessionId;
    if (!identical(_live[sessionId], live)) return;
    _live.remove(sessionId);
    _mcpReloadPending.remove(sessionId);
    _environmentReloadPending.remove(sessionId);
    live.closed = true;
    live.clearBackgroundState();
    _toolCalls.remove(sessionId);
    _toolCallImages.remove(sessionId);
    await live.updatesSubscription?.cancel();
    await live.client.dispose();
    await live.worktreeUpdates;
    _broadcastRuntimeState(sessionId);
  }

  /// Archives eligible sessions using daemon-owned conversation activity.
  /// Runs at startup and once a minute even without connected clients.
  /// Selection and updates are synchronous so a turn or pin cannot interleave.
  void archiveInactiveSessions({DateTime? now}) {
    if (_restarting || _clearingArchive || _autoArchiveAfter == Duration.zero) {
      return;
    }
    final DateTime cutoff = (now ?? DateTime.now().toUtc()).subtract(
      _autoArchiveAfter,
    );
    for (final Session session in _store.autoArchiveCandidates(
      cutoff,
      keep: _autoArchiveKeep,
    )) {
      final _LiveSession? live = _live[session.id];
      if (_preparations.containsKey(session.id) ||
          _resuming.containsKey(session.id) ||
          live?.turn != null ||
          live?.hasBackgroundWork == true ||
          live?.pendingPermissions.isNotEmpty == true) {
        continue;
      }
      _persistSession(_withArchived(session, true));
      if (live != null && !live.closed) {
        unawaited(_disposeLiveAsleep(live));
      }
    }
  }

  /// Creates a new protocol session and spawns its provider transport.
  ///
  /// When [baseBranch] is given, the session runs in a fresh git worktree:
  /// the daemon fetches `origin/<baseBranch>` in the project repo and adds a
  /// worktree at `<project-parent>/.speeddial-worktrees/<name>-<id8>` on a
  /// new `speeddial/<slug>-<id8>` branch based on whichever of the local
  /// branch and the remote-tracking ref is ahead (local wins ties and
  /// divergence — see [GitService.worktreeBaseRef]). The worktree becomes
  /// the session cwd; [cwd] and [baseBranch] are mutually exclusive. The
  /// worktree is rolled back if the agent fails to start.
  ///
  /// With [yolo], supported built-in harnesses receive their native no-prompt
  /// mode. The engine also resolves any permission request that still arrives
  /// (see [_onPermissionRequest]) instead of parking it for a client.
  ///
  /// With [shortPrompt], Ante runs its compact prompt set; other providers
  /// ignore the flag.
  /// [prepareInBackground] returns a persisted placeholder before Git/provider
  /// I/O. The wire server uses this; internal callers may await readiness.
  Future<Session> createSession({
    required String projectId,
    required String providerId,
    String? model,
    String? title,
    String? cwd,
    String? baseBranch,
    SessionSandboxMode? sandboxMode,
    bool yolo = false,
    bool shortPrompt = false,
    bool prepareInBackground = false,
    String? createdByBuddyId,
    String? createdByBuddyName,
  }) => _withSessionOperation(() async {
    final spec = _providers.byId(providerId);
    if (spec == null) {
      throw DaemonError(
        kErrProviderUnavailable,
        'Unknown provider: $providerId',
      );
    }
    if (!_providers.isAvailable(providerId)) {
      throw DaemonError(
        kErrProviderUnavailable,
        'Provider "$providerId" is not available on this host',
      );
    }
    final SessionSandboxMode? effectiveSandboxMode = switch (spec.protocol) {
      ProviderProtocol.codex => SessionSandboxMode.unrestricted,
      _ when sandboxMode == null => null,
      _ => throw DaemonError(
        _kErrInvalidParams,
        'Provider "$providerId" does not support sandboxMode',
      ),
    };
    final project = _store.getProject(projectId);
    if (project == null) {
      throw DaemonError(kErrNotFound, 'Unknown project: $projectId');
    }
    if (cwd != null && baseBranch != null) {
      throw DaemonError(
        _kErrInvalidParams,
        'cwd and baseBranch are mutually exclusive',
      );
    }
    if (cwd != null) {
      // The session cwd becomes the agent's working directory and the fs
      // sandbox root; allowing an arbitrary cwd would void project
      // confinement (the agent's read/write handlers confine to the cwd).
      // Compare symlink-resolved real paths so a cwd that is a symlink
      // escape is rejected; equality is allowed.
      final realProject = _realPathOfDeepestExisting(project.path);
      final realCwd = _realPathOfDeepestExisting(cwd);
      final prefix = realProject.endsWith(p.separator)
          ? realProject
          : '$realProject${p.separator}';
      if (realCwd != realProject && !realCwd.startsWith(prefix)) {
        throw DaemonError(
          _kErrInvalidParams,
          'cwd must be inside the project directory',
        );
      }
    }
    final sessionId = _uuid.v4();
    final shortId = sessionId.substring(0, 8);

    // A daemon-computed worktree path needs no confinement check: it is
    // derived from the project path, never from client input.
    String? worktreePath;
    final String workingDir;
    if (baseBranch != null) {
      final git = _git;
      if (git == null) {
        throw DaemonError(kErrGit, 'worktree sessions are not supported');
      }
      worktreePath = p.join(
        p.dirname(project.path),
        '.speeddial-worktrees',
        '${p.basename(project.path)}-$shortId',
      );
      if (!prepareInBackground) {
        final String baseRef = await git.worktreeBaseRef(
          project.path,
          baseBranch,
        );
        await git.addWorktree(
          project.path,
          path: worktreePath,
          branch: 'speeddial/${_branchSlug(title) ?? 'session'}-$shortId',
          baseRef: baseRef,
        );
      }
      workingDir = worktreePath;
    } else {
      workingDir = cwd ?? project.path;
    }
    final now = DateTime.now().toUtc();
    final baseSession = Session(
      id: sessionId,
      projectId: projectId,
      providerId: providerId,
      title: title ?? kDefaultSessionTitle,
      status: SessionStatus.idle,
      model: model,
      cwd: workingDir,
      baseBranch: baseBranch,
      sandboxMode: effectiveSandboxMode,
      yolo: yolo,
      shortPrompt: shortPrompt,
      preparing: prepareInBackground,
      createdByBuddyId: createdByBuddyId,
      createdByBuddyName: createdByBuddyName,
      archived: false,
      createdAt: now,
      lastActivityAt: now,
      updatedAt: now,
    );
    if (prepareInBackground) {
      _store.insertSession(baseSession);
      _startPreparation(baseSession);
      return baseSession;
    }
    return _createPreparedSession(
      baseSession,
      requestedModel: model,
      rollbackProjectPath: project.path,
      rollbackWorktreePath: worktreePath,
    );
  });

  void _reportPreparation(String sessionId, String step) {
    final current = _store.getSession(sessionId);
    if (current == null ||
        !current.preparing ||
        _preparations[sessionId]?.cancelled == true) {
      return;
    }
    final updated = Session.fromJson({
      ...current.toJson(),
      'preparationStep': step,
      'updatedAt': DateTime.now().toUtc().toIso8601String(),
    });
    _store.updateSession(updated);
    if (!_sessionChangesController.isClosed) {
      _sessionChangesController.add(decorateSession(updated));
    }
  }

  // Defer the work until after sessions.create has published session.created.
  // Every accepted message is already in SQLite before its RPC is acknowledged.
  _SessionPreparation _startPreparation(Session session) {
    return _preparations.putIfAbsent(session.id, () {
      final preparation = _SessionPreparation();
      preparation.task = Future<void>(() async {
        try {
          if (preparation.cancelled) return;
          if (session.baseBranch != null &&
              !File(p.join(session.cwd, '.git')).existsSync()) {
            final project = _store.getProject(session.projectId);
            if (project == null) throw StateError('Project was removed');
            final String baseRef = await _git!.worktreeBaseRef(
              project.path,
              session.baseBranch!,
              onProgress: (step) => _reportPreparation(session.id, step),
            );
            if (preparation.cancelled) return;
            _reportPreparation(session.id, 'Creating worktree');
            await _git.addWorktree(
              project.path,
              path: session.cwd,
              branch:
                  'speeddial/${session.title == kDefaultSessionTitle ? 'session' : _branchSlug(session.title) ?? 'session'}-${session.id.substring(0, 8)}',
              baseRef: baseRef,
            );
          }
          if (preparation.cancelled) return;
          await _createPreparedSession(
            _store.getSession(session.id)!,
            requestedModel: session.model,
            preparation: preparation,
          );
          if (preparation.cancelled) return;
          final queued = preparation.queued;
          final live = _live[session.id]!;
          if (queued != null) {
            _beginTurn(
              live,
              queued.text,
              queued.attachments,
              alreadyPersisted: true,
            );
            _runTurn(
              live,
              () => live.client.prompt(
                live.providerSessionId,
                _promptBlocks(live, queued.text, queued.attachments),
              ),
            );
          }
        } on Object catch (error) {
          if (!preparation.cancelled && _store.getSession(session.id) != null) {
            _emitForSession(
              session.id,
              SessionErrorEvent(
                message:
                    'Session preparation failed: $error. Send a message to retry; queued messages were not sent.',
                retryMessageSeq: preparation.queued == null
                    ? null
                    : _pendingUserMessage(session.id)?.seq,
              ),
            );
            final List<String> models = await _modelsAfterFailedStart(session);
            await _updateSession(
              session.id,
              (current) => _withConfigOptions(current, (
                model: current.model,
                models: models,
                thinkingLevel: current.thinkingLevel,
                thinkingLevels: current.thinkingLevels,
              ), status: SessionStatus.error),
            );
          }
        } finally {
          _preparations.remove(session.id);
        }
      });
      return preparation;
    });
  }

  /// The picker's choices for a session whose agent never started. An Ante
  /// start can fail on the model alone, so choosing another must stay possible;
  /// only a live agent would otherwise have reported these.
  Future<List<String>> _modelsAfterFailedStart(Session session) async {
    if (_providers.byId(session.providerId)?.protocol !=
        ProviderProtocol.ante) {
      return session.models;
    }
    try {
      final List<ProviderInfo> providers = await _providers.list();
      return providers
          .firstWhere((ProviderInfo info) => info.id == session.providerId)
          .models;
    } on Object {
      // The start failure is already reported; this only offers a shortcut.
      return session.models;
    }
  }

  /// Creates a fresh provider session whose visible history is copied from
  /// [sourceSessionId] through the user/agent message event [throughSeq].
  ///
  /// Completed Ante turn boundaries preserve native state. Other cuts retain
  /// copied context for the first new turn. Commands and UI share this policy.
  Future<Session> forkSession({
    required String sourceSessionId,
    int? throughSeq,
  }) => _withSessionOperation(() async {
    final source = _store.getSession(sourceSessionId);
    if (source == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sourceSessionId');
    }
    final events = _store.eventsThrough(
      sourceSessionId,
      _store.nextSeq(sourceSessionId) - 1,
    );
    final messages = events
        .where((e) => e is UserMessageEvent || e is AgentMessageChunkEvent)
        .toList();
    final int boundary =
        throughSeq ?? (messages.isEmpty ? 0 : messages.last.seq!);
    if (throughSeq != null && !messages.any((e) => e.seq == throughSeq)) {
      throw DaemonError(
        _kErrInvalidParams,
        'seq must identify a user or agent message event',
      );
    }
    final bool ante =
        _providers.byId(source.providerId)?.protocol == ProviderProtocol.ante;
    if (ante && (source.preparing || _live[sourceSessionId]?.turn != null)) {
      throw DaemonError(
        kErrConflict,
        'Wait for the current turn before forking',
      );
    }
    final nextTurn = throughSeq == null
        ? null
        : _store.nextAnteTurn(sourceSessionId, throughSeq);
    final tail = events.where(
      (e) => e.seq! > boundary && (nextTurn == null || e.seq! < nextTurn.seq),
    );
    final precedingPrompt = messages
        .whereType<UserMessageEvent>()
        .where((e) => e.seq! <= boundary)
        .lastOrNull;
    final bool complete =
        throughSeq == null ||
        (precedingPrompt != null &&
            _store.anteTurn(sourceSessionId, precedingPrompt.seq) != null &&
            _store.eventAt(sourceSessionId, boundary)
                is AgentMessageChunkEvent &&
            tail.any((e) => e is TurnCompleteEvent) &&
            !tail.any(
              (e) =>
                  e is AgentMessageChunkEvent ||
                  e is AgentThoughtChunkEvent ||
                  e is ToolCallEvent ||
                  (e is UserMessageEvent &&
                      _store.anteTurn(sourceSessionId, e.seq) != null),
            ));
    if (!ante ||
        !complete ||
        _store.forkContextSeqOf(sourceSessionId) != null) {
      return _forkSession(
        sourceSessionId: sourceSessionId,
        throughSeq: boundary,
      );
    }
    final live = await _commandSession(sourceSessionId);
    if (live.turn != null) {
      throw DaemonError(
        kErrConflict,
        'Wait for the current turn before forking',
      );
    }
    final lock = Completer<void>();
    live.turn = lock.future;
    live.maintaining = true;
    try {
      final nativeId = await (live.client as AnteClient).fork(
        live.providerSessionId,
        at: nextTurn?.turnId,
      );
      return await _forkSession(
        sourceSessionId: sourceSessionId,
        throughSeq: throughSeq ?? _store.nextSeq(sourceSessionId) - 1,
        nativeSessionId: nativeId,
      );
    } on AnteTurnException catch (error) {
      throw DaemonError(kErrAgentProcess, error.message);
    } finally {
      live.turn = null;
      live.maintaining = false;
      lock.complete();
    }
  });

  Future<Session> _forkSession({
    String? nativeSessionId,
    required String sourceSessionId,
    required int throughSeq,
  }) => _withSessionOperation(() async {
    final Session? source = _store.getSession(sourceSessionId);
    if (source == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sourceSessionId');
    }
    if (nativeSessionId == null && _live[source.id]?.maintaining == true) {
      throw DaemonError(
        kErrConflict,
        'A conversation operation is in progress',
      );
    }
    if (source.preparing) {
      throw DaemonError(
        kErrConflict,
        'Wait for preparation before forking this session',
      );
    }
    final SessionEvent? boundary = _store.eventAt(sourceSessionId, throughSeq);
    if (nativeSessionId == null &&
        boundary is! UserMessageEvent &&
        boundary is! AgentMessageChunkEvent) {
      throw DaemonError(
        _kErrInvalidParams,
        'seq must identify a user or agent message event',
      );
    }
    final ProviderSpec? spec = _providers.byId(source.providerId);
    if (spec == null || !_providers.isAvailable(source.providerId)) {
      throw DaemonError(
        kErrProviderUnavailable,
        'Provider "${source.providerId}" is not available on this host',
      );
    }
    if (_store.getProject(source.projectId) == null) {
      throw DaemonError(kErrNotFound, 'Unknown project: ${source.projectId}');
    }

    final now = DateTime.now().toUtc();
    final baseSession = Session(
      id: _uuid.v4(),
      projectId: source.projectId,
      providerId: source.providerId,
      title: 'Fork of ${source.title}',
      status: SessionStatus.idle,
      model: source.model,
      models: source.models,
      thinkingLevel: source.thinkingLevel,
      thinkingLevels: source.thinkingLevels,
      cwd: source.cwd,
      baseBranch: source.baseBranch,
      sandboxMode: source.sandboxMode,
      yolo: source.yolo,
      shortPrompt: source.shortPrompt,
      archived: false,
      createdAt: now,
      lastActivityAt: now,
      updatedAt: now,
    );
    // Copy locally before announcing the fork. Starting an agent here adds
    // harness/MCP startup latency even when the user never continues it.
    _store.insertFork(baseSession, throughSeq, () {
      _copyForkHistory(source.id, baseSession.id, throughSeq);
      if (nativeSessionId != null) {
        _store.copyAnteTurns(source.id, baseSession.id, throughSeq);
      }
      if (spec.protocol == ProviderProtocol.ante) {
        final inherited = _store.anteProviderOf(source.id);
        final AgentClient? sourceClient = _live[source.id]?.client;
        final String? provider =
            inherited.provider ??
            (sourceClient is AnteClient ? sourceClient.upstreamProvider : null);
        _store.setAnteProvider(
          baseSession.id,
          provider,
          sourceSessionId: provider == null
              ? inherited.sourceSessionId ??
                    _store.providerSessionIdOf(source.id)
              : null,
        );
      }
    }, providerSessionId: nativeSessionId);
    final Session decorated = decorateSession(baseSession);
    if (!_sessionChangesController.isClosed) {
      _sessionChangesController.add(decorated);
    }
    return decorated;
  });

  /// Starts the ACP side of an already validated protocol session, adopts its
  /// config options, persists both ids, and publishes the created session.
  Future<Session> _createPreparedSession(
    Session baseSession, {
    String? requestedModel,
    String? rollbackProjectPath,
    String? rollbackWorktreePath,
    _SessionPreparation? preparation,
  }) async {
    // Ante model ids are provider-qualified (`cerebras/gemma-4-31b`) when
    // they come from the catalog picker: model ids collide across upstream
    // providers, and serve mode needs the provider pinned explicitly.
    String? requestedProvider;
    if (requestedModel != null &&
        requestedModel.isNotEmpty &&
        _providers.byId(baseSession.providerId)?.protocol ==
            ProviderProtocol.ante) {
      final int slash = requestedModel.indexOf('/');
      if (slash > 0 && slash < requestedModel.length - 1) {
        requestedProvider = requestedModel.substring(0, slash);
        requestedModel = requestedModel.substring(slash + 1);
      }
    }
    void report(String step) {
      if (preparation != null) _reportPreparation(baseSession.id, step);
    }

    report('Starting ${baseSession.providerId} agent');
    final client = _spawnAgent(baseSession);
    if (preparation != null) preparation.client = client;
    final String providerSessionId;
    final bool canLoadSession;
    final Session session;
    ({String configId, String? current, List<String> levels})? modelOption;
    ({String configId, String? current, List<String> levels})? thinking;
    try {
      final info = await client.initialized;
      canLoadSession = info.agentCapabilities['loadSession'] == true;
      // Advertised login methods do not mean authentication is required.
      // Use the agent's existing credentials; terminal login methods (Claude)
      // cannot be invoked through the ACP authenticate RPC.

      if (info.agentCapabilities['mcpServers'] != false) {
        report('Preparing integration credentials');
        await _prepareMcpServers?.call();
      }
      report('Opening ${baseSession.providerId} session');
      final created = await client.newSession(
        cwd: baseSession.cwd,
        mcpServers: _mcpServersFor(baseSession, info),
        model: requestedModel,
        provider: requestedProvider,
        sandboxMode: baseSession.sandboxMode,
        yolo: baseSession.yolo,
        shortPrompt: baseSession.shortPrompt,
      );
      providerSessionId = created.sessionId;
      modelOption = _modelOptionOf(created.configOptions);
      thinking = _thinkingOptionOf(created.configOptions);
      var adoptedOptions = created.configOptions;
      if (modelOption != null &&
          requestedModel != null &&
          modelOption.current != requestedModel &&
          !(client is AnteClient &&
              modelOption.current ==
                  '${client.upstreamProvider}/$requestedModel')) {
        try {
          report('Selecting model');
          adoptedOptions = await client.setConfigOption(
            providerSessionId,
            modelOption.configId,
            requestedModel,
          );
          modelOption = _modelOptionOf(adoptedOptions);
          thinking = _thinkingOptionOf(adoptedOptions);
        } on Object {
          // Fall through to the pre-call reported state.
        }
      }
      var snapshot = _configSnapshotOf(adoptedOptions);
      if (modelOption == null) {
        snapshot = (
          model: requestedModel,
          models: const <String>[],
          thinkingLevel: snapshot.thinkingLevel,
          thinkingLevels: snapshot.thinkingLevels,
        );
      }
      session = _withConfigOptions(baseSession, snapshot);
    } on Object catch (error) {
      await client.dispose();
      if (rollbackWorktreePath != null && rollbackProjectPath != null) {
        try {
          await _git!.removeWorktree(rollbackProjectPath, rollbackWorktreePath);
        } on Object {
          // Rollback is best-effort; the spawn error is the real failure.
        }
      }
      throw DaemonError(
        kErrAgentProcess,
        'Failed to start provider "${baseSession.providerId}": $error',
      );
    }
    if (preparation != null) {
      if (preparation.cancelled) {
        await client.dispose();
        return session;
      }
      final current = _store.getSession(session.id)!;
      final updated = _withConfigOptions(
        current,
        (
          model: session.model,
          models: session.models,
          thinkingLevel: session.thinkingLevel,
          thinkingLevels: session.thinkingLevels,
        ),
        preparing: false,
        status: preparation.queued == null
            ? SessionStatus.idle
            : SessionStatus.running,
      );
      _store.updateSession(updated);
    } else {
      _store.insertSession(session);
    }
    _store.setProviderSessionId(session.id, providerSessionId);
    if (client is AnteClient) {
      _store.setAnteProvider(session.id, client.upstreamProvider);
    }
    final _LiveSession live = _LiveSession(
      session: _store.getSession(session.id)!,
      client: client,
      providerSessionId: providerSessionId,
      canLoadSession: canLoadSession,
      modelConfigId: modelOption?.configId,
      thinkingConfigId: thinking?.configId,
    );
    _live[session.id] = live;
    _subscribeToUpdates(live);
    final Session decorated = decorateSession(live.session);
    if (!_sessionChangesController.isClosed) {
      _sessionChangesController.add(decorated);
    }
    return decorated;
  }

  /// Copies visible history and attachment payloads into a fork. Event
  /// sequence numbers remain identical through the boundary, so the copied
  /// transcript is immediately page-compatible with the source.
  void _copyForkHistory(
    String sourceSessionId,
    String targetSessionId,
    int throughSeq,
  ) {
    final Map<String, Attachment> copiedAttachmentIds = <String, Attachment>{};

    Attachment copyAttachment(Attachment attachment) {
      final Attachment? existing = copiedAttachmentIds[attachment.id];
      if (existing != null) return existing;
      final AttachmentData? data = _store.getAttachment(
        sourceSessionId,
        attachment.id,
      );
      if (data == null) {
        throw StateError('Missing attachment payload for ${attachment.id}');
      }
      final AttachmentData copied = AttachmentData(
        id: _uuid.v4(),
        name: data.name,
        mimeType: data.mimeType,
        size: data.size,
        data: data.data,
      );
      final String? file = _store.attachmentFile(
        sourceSessionId,
        attachment.id,
      );
      if (file != null) {
        _store.insertFileAttachment(targetSessionId, copied, file, copy: true);
      } else {
        _store.insertAttachment(targetSessionId, copied);
      }
      final Attachment metadata = Attachment(
        id: copied.id,
        name: copied.name,
        mimeType: copied.mimeType,
        size: copied.size,
      );
      copiedAttachmentIds[attachment.id] = metadata;
      return metadata;
    }

    for (final SessionEvent event in _store.eventsThrough(
      sourceSessionId,
      throughSeq,
    )) {
      final SessionEvent copy;
      if (event case UserMessageEvent(:final text, :final attachments)) {
        copy = UserMessageEvent(
          text: text,
          attachments: attachments.map(copyAttachment).toList(growable: false),
        );
      } else if (event case ImageEvent(:final attachment)) {
        copy = ImageEvent(attachment: copyAttachment(attachment));
      } else if (event case ToolCallEvent(:final toolCall)) {
        copy = ToolCallEvent(
          toolCall: _withToolCallContent(toolCall, <ToolCallContent>[
            for (final ToolCallContent content in toolCall.content)
              if (content case ToolCallImage(:final attachment))
                ToolCallImage(attachment: copyAttachment(attachment))
              else
                content,
          ]),
        );
      } else {
        final json = Map<String, Object?>.from(event.toJson())
          ..remove('seq')
          ..remove('timestamp');
        copy = SessionEvent.fromJson(json);
      }
      _store.appendEvent(targetSessionId, event.seq!, copy);
    }
  }

  /// Spawns the configured agent transport in [session.cwd], wired to the
  /// engine's permission and filesystem handlers where supported.
  AgentClient _spawnAgent(Session session) {
    final ProviderSpec spec = _providers.byId(session.providerId)!;
    final Map<String, String> managedEnvironment = _store.daemonEnvironment();
    final Map<String, String>? environment = managedEnvironment.isEmpty
        ? null
        : managedEnvironment;
    Future<String> permissionHandler(
      String providerSessionId,
      String? toolCallId,
      String requestTitle,
      List<PermissionOptionData> options,
    ) => _onPermissionRequest(session.id, toolCallId, requestTitle, options);
    Future<String> questionHandler(
      String? toolCallId,
      List<UserQuestion> questions,
      Future<void> expired,
    ) => _onPermissionRequest(
      session.id,
      toolCallId,
      'Answer the agent',
      const <PermissionOptionData>[
        PermissionOptionData(
          optionId: 'dismiss',
          name: 'Skip questions',
          kind: 'reject_once',
        ),
      ],
      questions: questions,
      expired: expired,
    );
    final List<String> command = _providers.resolveCommand(
      spec.commandFor(yolo: session.yolo),
    );
    return switch (spec.protocol) {
      ProviderProtocol.acp when spec.id == 'freehand' => FreehandClient.spawn(
        command,
        cwd: session.cwd,
        environment: environment,
        requestPermission: permissionHandler,
        requestQuestions: questionHandler,
        readTextFile: (providerSessionId, path) =>
            _readTextFile(session.id, path),
        writeTextFile: (providerSessionId, path, content) =>
            _writeTextFile(session.id, path, content),
        busyWaitChanged: (providerSessionId, waiting) =>
            _onBusyWaitChanged(session.id, waiting),
      ),
      ProviderProtocol.acp => AcpClient.spawn(
        command,
        cwd: session.cwd,
        environment: environment,
        systemPromptAppend: spec.systemPromptAppend,
        requestPermission: permissionHandler,
        requestQuestions: questionHandler,
        readTextFile: (providerSessionId, path) =>
            _readTextFile(session.id, path),
        writeTextFile: (providerSessionId, path, content) =>
            _writeTextFile(session.id, path, content),
        busyWaitChanged: (providerSessionId, waiting) =>
            _onBusyWaitChanged(session.id, waiting),
      ),
      ProviderProtocol.codex => CodexClient.spawn(
        command,
        cwd: session.cwd,
        environment: environment,
        requestPermission: permissionHandler,
      ),
      ProviderProtocol.ante => AnteClient.spawn(
        command,
        cwd: session.cwd,
        catalogCommand: spec.catalogCommand == null
            ? null
            : _providers.resolveCommand(spec.catalogCommand!),
        environment: environment,
        requestPermission: permissionHandler,
        onTurnStarted: (turnId) => _store.recordAnteTurn(session.id, turnId),
        requestQuestions: questionHandler,
      ),
    };
  }

  /// Persists an agent-requested image and emits it into the session timeline.
  /// This does not start/resume the provider process or change turn state.
  /// Emits a validated explainer as a timeline event.
  Future<void> showExplainer(String sessionId, ExplainerSpec explainer) async {
    if (_store.getSession(sessionId) == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    final _LiveSession? live = _live[sessionId];
    if (live != null) _breakSyntheticContent(live);
    _emitForSession(sessionId, ExplainerEvent(explainer: explainer));
  }

  /// Emits a shared-browser human-attention card into the session timeline.
  Future<void> emitBrowserAttention(
    String sessionId,
    BrowserAttention attention, {
    bool resolved = false,
    String? outcome,
  }) async {
    if (_store.getSession(sessionId) == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    final _LiveSession? live = _live[sessionId];
    if (live != null) _breakSyntheticContent(live);
    _emitForSession(
      sessionId,
      BrowserAttentionEvent(
        attention: attention,
        resolved: resolved,
        outcome: outcome,
      ),
    );
  }

  Future<void> displayImage(
    String sessionId, {
    required String name,
    required String mimeType,
    required String data,
  }) async {
    if (_store.getSession(sessionId) == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      throw DaemonError(_kErrInvalidParams, 'Invalid base64 image data');
    }
    if (!isImageMimeType(mimeType) || bytes.length > kMaxAttachmentBytes) {
      throw DaemonError(_kErrInvalidParams, 'Invalid image attachment');
    }
    final AttachmentData attachment = AttachmentData(
      id: _uuid.v4(),
      name: name,
      mimeType: mimeType,
      size: bytes.length,
      data: data,
    );
    _store.insertAttachment(sessionId, attachment);
    final _LiveSession? live = _live[sessionId];
    if (live != null) _breakSyntheticContent(live);
    _emitForSession(
      sessionId,
      ImageEvent(
        attachment: Attachment(
          id: attachment.id,
          name: attachment.name,
          mimeType: attachment.mimeType,
          size: attachment.size,
        ),
      ),
    );
  }

  UserMessageEvent? _pendingUserMessage(String sessionId) {
    int? beforeSeq;
    while (true) {
      final page = _store.listEvents(sessionId, beforeSeq: beforeSeq);
      for (final event in page.events.reversed) {
        if (event is UserMessageEvent) return event;
        if (event is SessionErrorEvent && event.retryMessageSeq != null) {
          final original = _store
              .listEvents(
                sessionId,
                limit: 1,
                beforeSeq: event.retryMessageSeq! + 1,
              )
              .events;
          return original.singleOrNull is UserMessageEvent &&
                  original.single.seq == event.retryMessageSeq
              ? original.single as UserMessageEvent
              : null;
        }
        if (event is TurnCompleteEvent || event is SessionErrorEvent) {
          return null;
        }
      }
      if (!page.hasMore) return null;
      beforeSeq = page.events.first.seq;
    }
  }

  /// Retries only the input identified by the latest persisted failure.
  Future<void> retryMessage(String sessionId, int seq) async {
    final latest = _store.listEvents(sessionId, limit: 1).events;
    if (latest.isEmpty ||
        latest.single is! SessionErrorEvent ||
        (latest.single as SessionErrorEvent).retryMessageSeq != seq) {
      throw DaemonError(kErrConflict, 'This message is no longer retryable');
    }
    final events = _store
        .listEvents(sessionId, limit: 1, beforeSeq: seq + 1)
        .events;
    if (events.isEmpty ||
        events.single is! UserMessageEvent ||
        events.single.seq != seq) {
      throw DaemonError(kErrNotFound, 'Original message not found');
    }
    final message = events.single as UserMessageEvent;
    final prepared = <_PreparedAttachment>[];
    for (final attachment in message.attachments) {
      final data = _store.getAttachment(sessionId, attachment.id);
      if (data == null) {
        throw DaemonError(kErrNotFound, 'Original attachment not found');
      }
      final file = _store.attachmentFile(sessionId, attachment.id);
      prepared.add(
        _PreparedAttachment(
          data: data,
          path: file,
          text: file == null && isTextMimeType(data.mimeType)
              ? utf8.decode(base64Decode(data.data))
              : null,
        ),
      );
    }
    await _sendMessage(
      sessionId,
      message.text,
      preparedAttachments: prepared,
      retrySeq: seq,
    );
  }

  /// Starts a turn for [text] with the attached files. When the session's
  /// agent process is gone (exited or daemon restarted), it is first
  /// respawned and resumed through its provider — see [_resume]. Errors
  /// `kErrConflict` when a turn is already running or the session cannot be
  /// resumed (closed, predates resume support, or the provider lacks
  /// `session/load`).
  ///
  /// The returned future resolves as soon as the user message is persisted
  /// and the turn is started (status `running`) — not when the agent
  /// finishes. Turn output arrives as live `session.event` notifications,
  /// so the request itself must not stay in flight for the whole turn: a
  /// client that backgrounds the app mid-turn would otherwise see the socket
  /// drop error its still-pending `sessions.send` and restore the draft over
  /// a message the daemon already received (PROTOCOL.md: turn-start ack).
  ///
  /// With [queue], a send that would conflict with a running turn is held in
  /// the session's queue instead and returned; it starts its own turn once
  /// the queue reaches it (PROTOCOL.md `sessions.send`). Returns null when
  /// the message started (or was accepted as) a turn.
  Future<QueuedMessage?> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
    bool queue = false,
  }) => _sendMessage(sessionId, text, attachments: attachments, queue: queue);

  Future<QueuedMessage?> _sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
    List<_PreparedAttachment>? preparedAttachments,
    int? retrySeq,
    bool queue = false,
    _QueuedEntry? fromQueue,
  }) => _withSessionOperation(() async {
    // Later messages wait behind earlier queued ones.
    if (queue && fromQueue == null && _hasPendingQueue(sessionId)) {
      return _enqueue(sessionId, text, attachments, preparedAttachments);
    }
    final stored = _store.getSession(sessionId);
    if (stored?.preparing == true) {
      final preparation = _startPreparation(stored!);
      if (preparation.cancelled) {
        throw DaemonError(
          kErrConflict,
          'Session is being deleted or shut down',
        );
      }
      if (preparation.queued != null) {
        if (queue && fromQueue == null) {
          return _enqueue(sessionId, text, attachments, preparedAttachments);
        }
        throw DaemonError(
          kErrConflict,
          'A message is already queued for this session',
        );
      }
      final prepared =
          preparedAttachments ?? _prepareAttachments(sessionId, attachments);
      _takeFromQueue(sessionId, fromQueue);
      preparation.queued = (text: text, attachments: prepared);
      _emitForSession(
        sessionId,
        UserMessageEvent(
          text: text,
          attachments: [for (final item in prepared) item.data],
        ),
      );
      await _updateSession(sessionId, (current) {
        final title = _titleFromMessage(text);
        if (current.title == kDefaultSessionTitle && title.isNotEmpty) {
          current = _withTitle(current, title);
        }
        return _withStatus(current, SessionStatus.running, activity: true);
      });
      return null;
    }
    // Concurrent sends to the same not-live session share one resume.
    _LiveSession? live = _live[sessionId];
    if (live != null && live.client.isClosed && live.turn == null) {
      // Keep cleanup inside the shared resume future so concurrent sends
      // cannot start a replacement while the old transport is being disposed.
      live = null;
    }
    final bool environmentReload = _environmentReloadPending.contains(
      sessionId,
    );
    if (live != null &&
        (environmentReload || _mcpReloadPending.contains(sessionId))) {
      if (live.turn != null) {
        if (queue && fromQueue == null && !live.maintaining) {
          return _enqueue(sessionId, text, attachments, preparedAttachments);
        }
        throw DaemonError(
          kErrConflict,
          'A turn is already running for session "$sessionId"',
        );
      }
      final bool parked = await _parkForReload(
        live,
        environment: environmentReload,
      );
      _mcpReloadPending.remove(sessionId);
      _environmentReloadPending.remove(sessionId);
      if (parked) live = null;
    }
    live ??= await _resumeSession(sessionId);
    if (live.turn != null) {
      if (queue && fromQueue == null && !live.maintaining) {
        return _enqueue(sessionId, text, attachments, preparedAttachments);
      }
      throw DaemonError(
        kErrConflict,
        'A turn is already running for session "$sessionId"',
      );
    }
    if (retrySeq != null) {
      final latest = _store.listEvents(sessionId, limit: 1).events;
      if (latest.isEmpty ||
          latest.single is! SessionErrorEvent ||
          (latest.single as SessionErrorEvent).retryMessageSeq != retrySeq) {
        throw DaemonError(kErrConflict, 'This message is no longer retryable');
      }
    }
    final _ForkContext? forkContext = _prepareForkContext(sessionId);
    // Decode and persist each attachment before the turn starts so the
    // metadata rides on the user message event and the payload is fetchable
    // via `attachments.read`. The wire handler has already validated the
    // base64 and the size caps; the defensive decoding here turns a malformed
    // payload into a clean -32602 instead of an internal error.
    final prepared =
        preparedAttachments ?? _prepareAttachments(sessionId, attachments);
    _takeFromQueue(sessionId, fromQueue);
    // Persist the user message, name the session if needed, and flip to
    // running synchronously — every failure mode below happens before any
    // agent I/O, so the caller learns it from this future rather than after
    // a socket drop mid-turn.
    _beginTurn(live, text, prepared);
    // The agent prompt runs detached; its completion clears the turn slot.
    // Errors are emitted as session events (not rethrown to the caller): a
    // turn that dies after it started is the session's problem, not the
    // sender's, and the client already cleared its draft on ack.
    final active = live;
    _runTurn(
      active,
      () => active.client.prompt(
        active.providerSessionId,
        _promptBlocks(active, text, prepared, forkContext: forkContext),
      ),
      forkContext: forkContext,
    );
    return null;
  });

  // -------------------------------------------------------------------------
  // Message queue
  // -------------------------------------------------------------------------

  /// Whether [sessionId] has queued messages that will be delivered without
  /// further user action.
  bool _hasPendingQueue(String sessionId) {
    final _SessionQueueState? state = _queues[sessionId];
    return state != null && state.entries.isNotEmpty && !state.paused;
  }

  /// The queue snapshot for [sessionId]; errors `kErrNotFound` for an
  /// unknown session.
  SessionQueue queueOf(String sessionId) {
    if (_store.getSession(sessionId) == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    return _queueSnapshot(sessionId);
  }

  SessionQueue _queueSnapshot(String sessionId) {
    final _SessionQueueState? state = _queues[sessionId];
    final _LiveSession? live = _live[sessionId];
    return SessionQueue(
      sessionId: sessionId,
      messages: <QueuedMessage>[
        for (final _QueuedEntry entry
            in state?.entries ?? const <_QueuedEntry>[])
          entry.message,
      ],
      canSteer:
          live != null &&
          !live.closed &&
          !live.client.isClosed &&
          live.client.supportsSteering,
      paused: state != null && state.entries.isNotEmpty && state.paused,
    );
  }

  void _publishQueue(String sessionId) {
    final _SessionQueueState? state = _queues[sessionId];
    if (state != null && state.entries.isEmpty) {
      _queues.remove(sessionId);
    }
    if (!_queueChangesController.isClosed) {
      _queueChangesController.add(_queueSnapshot(sessionId));
    }
  }

  /// Persists the attachments and appends a message to the queue. Attachment
  /// validation errors reach the sender, exactly as for an immediate send.
  QueuedMessage _enqueue(
    String sessionId,
    String text,
    List<OutgoingAttachment> attachments,
    List<_PreparedAttachment>? preparedAttachments,
  ) {
    final List<_PreparedAttachment> prepared =
        preparedAttachments ?? _prepareAttachments(sessionId, attachments);
    final QueuedMessage message = QueuedMessage(
      id: _uuid.v4(),
      text: text,
      attachments: <Attachment>[
        for (final _PreparedAttachment item in prepared)
          Attachment(
            id: item.data.id,
            name: item.data.name,
            mimeType: item.data.mimeType,
            size: item.data.size,
          ),
      ],
      createdAt: DateTime.now().toUtc(),
    );
    _queues
        .putIfAbsent(sessionId, _SessionQueueState.new)
        .entries
        .add(_QueuedEntry(message, prepared));
    _publishQueue(sessionId);
    return message;
  }

  /// Removes [entry] as its turn begins. Synchronous with the turn's
  /// `userMessage` so no client sees the message both queued and sent.
  void _takeFromQueue(String sessionId, _QueuedEntry? entry) {
    if (entry == null) return;
    final _SessionQueueState? state = _queues[sessionId];
    if (state == null || !state.entries.remove(entry)) return;
    state.paused = false;
    _publishQueue(sessionId);
  }

  _QueuedEntry _queuedEntry(String sessionId, String messageId) {
    if (_store.getSession(sessionId) == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    for (final _QueuedEntry entry
        in _queues[sessionId]?.entries ?? const <_QueuedEntry>[]) {
      if (entry.message.id == messageId) return entry;
    }
    throw DaemonError(kErrNotFound, 'Queued message not found: $messageId');
  }

  /// Removes a queued message without sending it. Its persisted attachments
  /// stay fetchable so a client can restore the draft.
  QueuedMessage unqueue(String sessionId, String messageId) {
    final _QueuedEntry entry = _queuedEntry(sessionId, messageId);
    _queues[sessionId]!.entries.remove(entry);
    _publishQueue(sessionId);
    return entry.message;
  }

  /// Delivers a queued message now. During a running turn the harness
  /// steers it into that turn (`kErrConflict` when it cannot); otherwise it
  /// starts a turn, resuming a paused queue. Returns whether it steered.
  Future<bool> sendQueued(String sessionId, String messageId) =>
      _withSessionOperation(() async {
        final _QueuedEntry entry = _queuedEntry(sessionId, messageId);
        final _LiveSession? live = _live[sessionId];
        if (live != null && live.turn != null && !live.closed) {
          if (live.maintaining || !live.client.supportsSteering) {
            throw DaemonError(
              kErrConflict,
              'This agent cannot take messages during a turn',
            );
          }
          final _SessionQueueState state = _queues[sessionId]!;
          final int index = state.entries.indexOf(entry);
          state.entries.removeAt(index);
          _publishQueue(sessionId);
          try {
            await live.client.steer(
              live.providerSessionId,
              _promptBlocks(live, entry.message.text, entry.attachments),
            );
          } on Object catch (error) {
            final _SessionQueueState restored = _queues.putIfAbsent(
              sessionId,
              _SessionQueueState.new,
            );
            restored.entries.insert(
              index.clamp(0, restored.entries.length),
              entry,
            );
            _publishQueue(sessionId);
            if (error is StateError && live.turn == null && !live.closed) {
              // The turn finished first: send it as the next turn instead.
              restored.paused = false;
              _drainQueue(sessionId);
              return false;
            }
            if (error is StateError) {
              throw DaemonError(kErrConflict, 'The turn already finished');
            }
            throw DaemonError(kErrAgentProcess, 'Steering failed: $error');
          }
          if (!live.closed) {
            _emit(
              live,
              UserMessageEvent(
                text: entry.message.text,
                attachments: <Attachment>[
                  for (final _PreparedAttachment item in entry.attachments)
                    item.data,
                ],
              ),
            );
          }
          return true;
        }
        await _sendMessage(
          sessionId,
          entry.message.text,
          preparedAttachments: entry.attachments,
          fromQueue: entry,
        );
        return false;
      });

  /// Starts the next queued message as its own turn, if the queue is live.
  /// A busy session keeps the message for that turn's own completion; any
  /// other failure pauses the queue and is reported in the timeline.
  void _drainQueue(String sessionId) {
    if (!_hasPendingQueue(sessionId)) return;
    final _QueuedEntry next = _queues[sessionId]!.entries.first;
    unawaited(
      _sendMessage(
        sessionId,
        next.message.text,
        preparedAttachments: next.attachments,
        fromQueue: next,
      ).then<void>(
        (_) {},
        onError: (Object error) {
          if (_store.getSession(sessionId) == null) return;
          final _LiveSession? live = _live[sessionId];
          if (live != null && live.turn != null) return;
          if (error is DaemonError &&
              error.code == kErrConflict &&
              _restarting) {
            return;
          }
          final _SessionQueueState? state = _queues[sessionId];
          if (state == null || !state.entries.contains(next)) return;
          state.paused = true;
          _emitForSession(
            sessionId,
            SessionErrorEvent(
              message:
                  'Queued message was not sent: ${error is DaemonError ? error.message : error}',
            ),
          );
          _publishQueue(sessionId);
        },
      ),
    );
  }

  /// Runs [run] as the session's turn and, once its slot is free, delivers
  /// the next queued message — or pauses the queue after a cancelled or
  /// failed turn so the user decides what happens next.
  void _runTurn(
    _LiveSession live,
    Future<PromptResult> Function() run, {
    _ForkContext? forkContext,
  }) {
    final _SessionQueueState? state = _queues[live.sessionId];
    if (state != null && state.paused) {
      state.paused = false;
      _publishQueue(live.sessionId);
    }
    bool completed = false;
    live.turn = _driveTurn(live, run, forkContext: forkContext)
        .then<void>((bool ok) => completed = ok)
        .whenComplete(() {
          live.turn = null;
          if (live.closed) return;
          if (completed) {
            _drainQueue(live.sessionId);
          } else {
            final _SessionQueueState? queue = _queues[live.sessionId];
            if (queue != null && queue.entries.isNotEmpty && !queue.paused) {
              queue.paused = true;
              _publishQueue(live.sessionId);
            }
          }
        });
  }

  List<_PreparedAttachment> _prepareAttachments(
    String sessionId,
    List<OutgoingAttachment> attachments,
  ) {
    final prepared = <_PreparedAttachment>[];
    for (final attachment in attachments) {
      final String? uploadId = attachment.uploadId;
      final List<int> bytes;
      final String encoded;
      if (uploadId != null) {
        final upload = uploads.take(uploadId);
        if (upload.size > kMaxAttachmentBytes) {
          // Too large for a prompt: the agent gets the stored file's path.
          final data = AttachmentData(
            id: _uuid.v4(),
            name: attachment.name,
            mimeType: attachment.mimeType,
            size: upload.size,
            data: '',
          );
          final String path;
          try {
            path = _store.insertFileAttachment(sessionId, data, upload.path);
          } on Object {
            final File staged = File(upload.path);
            if (staged.existsSync()) staged.deleteSync();
            rethrow;
          }
          prepared.add(_PreparedAttachment(data: data, text: null, path: path));
          continue;
        }
        final File staged = File(upload.path);
        try {
          bytes = staged.readAsBytesSync();
        } finally {
          staged.deleteSync();
        }
        encoded = base64Encode(bytes);
      } else {
        encoded = attachment.data ?? '';
        try {
          bytes = base64Decode(encoded);
        } on FormatException {
          throw DaemonError(
            _kErrInvalidParams,
            'Attachment "${attachment.name}" carries malformed base64 data',
          );
        }
      }
      String? attachmentText;
      if (isTextMimeType(attachment.mimeType)) {
        try {
          attachmentText = utf8.decode(bytes);
        } on FormatException {
          throw DaemonError(
            _kErrInvalidParams,
            'Attachment "${attachment.name}" is not valid UTF-8 text',
          );
        }
      }
      final data = AttachmentData(
        id: _uuid.v4(),
        name: attachment.name,
        mimeType: attachment.mimeType,
        size: bytes.length,
        data: encoded,
      );
      _store.insertAttachment(sessionId, data);
      prepared.add(_PreparedAttachment(data: data, text: attachmentText));
    }
    return prepared;
  }

  Future<_LiveSession> _commandSession(String sessionId) async {
    if (_store.getSession(sessionId)?.preparing == true) {
      throw DaemonError(kErrConflict, 'Session is still preparing');
    }
    final _LiveSession? current = _live[sessionId];
    if (current != null && !current.client.isClosed) return current;
    return _resumeSession(sessionId);
  }

  /// Shared resume entry point used by [sendMessage], [_commandSession], and
  /// [wakeSession]. Deduplicates concurrent resumes and broadcasts `waking`
  /// state transitions to all clients.
  Future<_LiveSession> _resumeSession(String sessionId) {
    final Future<_LiveSession>? existing = _resuming[sessionId];
    if (existing != null) return existing;
    late final Future<_LiveSession> future;
    future = _resume(sessionId).whenComplete(() {
      if (identical(_resuming[sessionId], future)) {
        _resuming.remove(sessionId);
      }
      _broadcastRuntimeState(sessionId);
    });
    _resuming[sessionId] = future;
    _broadcastRuntimeState(sessionId);
    return future;
  }

  /// Discovers operations offered by the active native transport. Ante adds
  /// its current session skills; Codex exposes app-server operations. Does not
  /// wake a sleeping session.
  Future<List<NativeCommand>> availableCommands(String sessionId) async {
    final Session? stored = _store.getSession(sessionId);
    if (stored == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    if (stored.preparing) return const <NativeCommand>[];
    final _LiveSession? live = _live[sessionId];
    if (live == null || live.closed || live.client.isClosed) {
      return const <NativeCommand>[];
    }
    final AgentClient client = live.client;
    if (client is! NativeCommandClient) return const <NativeCommand>[];
    return (client as NativeCommandClient).availableCommands(
      live.providerSessionId,
    );
  }

  /// Starts a native operation with the same persisted turn lifecycle as a
  /// user prompt. The transport determines whether the operation is a full
  /// agent turn (review/skill) or an agent-side maintenance action (compact).
  Future<void> runCommand(
    String sessionId,
    String name, {
    String arguments = '',
  }) => _withSessionOperation(() async {
    final _LiveSession live = await _commandSession(sessionId);
    if (live.turn != null) {
      throw DaemonError(
        kErrConflict,
        'A turn is already running for session "$sessionId"',
      );
    }
    if (name != 'fork' && _store.forkContextSeqOf(sessionId) != null) {
      throw DaemonError(
        kErrConflict,
        'Send a message to this fork before running a native command',
      );
    }
    final AgentClient client = live.client;
    if (client is AnteClient && name == 'fork') {
      final raw = arguments.trim();
      final int? seq = raw.isEmpty ? null : int.tryParse(raw);
      if (raw.isNotEmpty && (seq == null || seq < 1)) {
        throw DaemonError(_kErrInvalidParams, 'Use /fork [message sequence]');
      }
      final fork = await forkSession(
        sourceSessionId: sessionId,
        throughSeq: seq,
      );
      _emit(live, UserMessageEvent(text: '/fork${raw.isEmpty ? '' : ' $raw'}'));
      _emit(
        live,
        AgentActivityEvent(
          activity: AgentActivity(
            id: _uuid.v4(),
            kind: 'session',
            title: 'Conversation forked',
            status: AgentActivityStatus.completed,
            details: [
              'Open "${fork.title}" in the session list to continue.',
              'Session: ${fork.id}',
            ],
          ),
        ),
      );
      _emit(live, const TurnCompleteEvent(stopReason: 'command'));
      return;
    }
    if (client is AnteClient && <String>{'provider', 'rewind'}.contains(name)) {
      final Completer<void> lock = Completer<void>();
      live.turn = lock.future;
      live.maintaining = true;
      try {
        await _runAnteControl(
          live,
          client,
          name,
          arguments.trim(),
          '/$name${arguments.isEmpty ? '' : ' $arguments'}',
        );
        _emit(live, const TurnCompleteEvent(stopReason: 'command'));
      } on AnteTurnException catch (error) {
        throw DaemonError(kErrAgentProcess, error.message);
      } finally {
        live.turn = null;
        live.maintaining = false;
        lock.complete();
      }
      return;
    }
    if (client is! NativeCommandClient) {
      throw DaemonError(
        _kErrInvalidParams,
        'Provider does not expose native commands',
      );
    }
    final NativeCommandClient nativeClient = client as NativeCommandClient;
    final List<NativeCommand> commands = await nativeClient.availableCommands(
      live.providerSessionId,
    );
    NativeCommand? selected;
    for (final NativeCommand command in commands) {
      if (command.name == name) {
        selected = command;
        break;
      }
    }
    if (selected == null) {
      throw DaemonError(_kErrInvalidParams, 'Unknown native command: /$name');
    }
    if (selected.kind == 'builtin' &&
        selected.argumentHint == null &&
        arguments.isNotEmpty) {
      throw DaemonError(_kErrInvalidParams, '/$name does not take arguments');
    }
    final String text = '/$name${arguments.isEmpty ? '' : ' $arguments'}';
    _beginTurn(live, text, const <_PreparedAttachment>[]);
    final NativeCommand command = selected;
    _runTurn(
      live,
      () => nativeClient.runNativeCommand(
        live.providerSessionId,
        command,
        arguments,
      ),
    );
  });

  Future<void> _runAnteControl(
    _LiveSession live,
    AnteClient client,
    String name,
    String arguments,
    String commandText,
  ) async {
    final String sessionId = live.sessionId;
    void echo() => _emit(live, UserMessageEvent(text: commandText));
    switch (name) {
      case 'provider':
        if (arguments.isEmpty) {
          echo();
          final providers = await _providers.list();
          final choices = providers
              .where((p) => p.id == live.session.providerId)
              .expand((p) => p.models)
              .map((m) => m.split('/').first)
              .toSet();
          _emit(
            live,
            AgentActivityEvent(
              activity: AgentActivity(
                id: _uuid.v4(),
                kind: 'session',
                title: 'Ante provider: ${client.upstreamProvider}',
                status: AgentActivityStatus.completed,
                details: <String>[
                  'Use /provider <provider> [model] to switch.',
                  ...choices,
                ],
              ),
            ),
          );
          return;
        }
        final parts = arguments.split(RegExp(r'\s+'));
        if (parts.length > 2) {
          throw DaemonError(
            _kErrInvalidParams,
            'Use /provider <provider> [model]',
          );
        }
        final oldProvider = client.upstreamProvider;
        final options = await client.switchProvider(
          live.providerSessionId,
          parts.first,
          model: parts.length == 2 ? parts.last : null,
        );
        echo();
        await _adoptAnteOptions(live, client, oldProvider, options);
      case 'rewind':
        final int? seq = arguments.isEmpty ? null : int.tryParse(arguments);
        if (arguments.isNotEmpty && (seq == null || seq < 1)) {
          throw DaemonError(
            _kErrInvalidParams,
            'Use /rewind [user message sequence]',
          );
        }
        final boundary = _store.anteTurn(sessionId, seq);
        if (boundary == null) {
          throw DaemonError(
            kErrConflict,
            'No recorded Ante turn at this boundary; send a new message first',
          );
        }
        await client.rewind(live.providerSessionId, boundary.turnId);
        final marker = _store.rewindHistory(sessionId, boundary.seq);
        _toolCalls.remove(sessionId);
        _toolCallImages.remove(sessionId);
        _breakSyntheticContent(live);
        _eventsController.add((
          sessionId: sessionId,
          seq: marker.seq!,
          event: marker,
        ));
        echo();
        _emit(
          live,
          AgentActivityEvent(
            activity: AgentActivity(
              id: _uuid.v4(),
              kind: 'session',
              title: 'Conversation rewound',
              status: AgentActivityStatus.completed,
              details: <String>[
                'Removed message ${boundary.seq} and subsequent conversation. Files are unchanged.',
              ],
            ),
          ),
        );
        await _updateSession(sessionId, (current) => _withDone(current, false));
    }
  }

  Future<Session> _adoptAnteOptions(
    _LiveSession live,
    AnteClient client,
    String? oldProvider,
    List<AcpConfigOption> options,
  ) {
    live.modelConfigId = _modelOptionOf(options)?.configId;
    live.thinkingConfigId = _thinkingOptionOf(options)?.configId;
    _store.setAnteProvider(live.sessionId, client.upstreamProvider);
    if (oldProvider != client.upstreamProvider) {
      _store.clearAnteTurns(live.sessionId);
    }
    return _updateSession(
      live.sessionId,
      (current) => _withConfigOptions(current, _configSnapshotOf(options)),
    );
  }

  Future<Session> _setAnteModel(String sessionId, String model) =>
      _withSessionOperation(() async {
        final live = await _commandSession(sessionId);
        if (live.turn != null) {
          throw DaemonError(
            kErrConflict,
            'Wait for the current turn before switching models',
          );
        }
        final client = live.client as AnteClient;
        final choices = _store.getSession(sessionId)!.models;
        final selected = choices.contains(model)
            ? model
            : '${client.upstreamProvider}/$model';
        if (!choices.contains(selected)) {
          throw DaemonError(_kErrInvalidParams, 'Unknown Ante model: $model');
        }
        final lock = Completer<void>();
        live.turn = lock.future;
        live.maintaining = true;
        try {
          final oldProvider = client.upstreamProvider;
          final options = await client.setConfigOption(
            live.providerSessionId,
            'model',
            selected,
          );
          return await _adoptAnteOptions(live, client, oldProvider, options);
        } on AnteTurnException catch (error) {
          throw DaemonError(kErrAgentProcess, error.message);
        } finally {
          live.turn = null;
          live.maintaining = false;
          lock.complete();
        }
      });

  /// In-flight resume attempts, keyed by session id; prevents concurrent
  /// [sendMessage] calls from each spawning their own agent process.
  final Map<String, Future<_LiveSession>> _resuming = {};

  /// Older sessions did not persist Ante's upstream. Resolve it from the
  /// original native session on the first fork send, never by guessing from a
  /// bare model id (multiple providers can serve the same model).
  Future<String> _anteProviderForFork(Session session) async {
    final inherited = _store.anteProviderOf(session.id);
    if (inherited.provider != null) return inherited.provider!;
    final String? sourceSessionId = inherited.sourceSessionId;
    if (sourceSessionId == null) {
      throw DaemonError(
        kErrConflict,
        'This Ante fork has no saved upstream provider. Fork the original '
        'session again to preserve its provider.',
      );
    }
    final AnteClient probe = _spawnAgent(session) as AnteClient;
    try {
      await probe.loadSession(
        sessionId: sourceSessionId,
        cwd: session.cwd,
        shortPrompt: session.shortPrompt,
      );
      final String? provider = probe.upstreamProvider;
      if (provider == null) {
        throw StateError('Ante did not report the saved upstream provider');
      }
      _store.setAnteProvider(session.id, provider);
      return provider;
    } finally {
      await probe.dispose();
    }
  }

  /// Materializes a fork's copied user/agent messages as one structured
  /// context block plus the copied attachment payloads. Ordinary sessions
  /// and forks that already completed a new turn return null.
  _ForkContext? _prepareForkContext(String sessionId) {
    final int? throughSeq = _store.forkContextSeqOf(sessionId);
    if (throughSeq == null) return null;

    final messages = <Map<String, String>>[];
    final inheritedAttachments = <_PreparedAttachment>[];
    final assistant = StringBuffer();

    void flushAssistant() {
      if (assistant.isEmpty) return;
      messages.add(<String, String>{
        'role': 'assistant',
        'content': assistant.toString(),
      });
      assistant.clear();
    }

    for (final SessionEvent event in _store.eventsThrough(
      sessionId,
      throughSeq,
    )) {
      switch (event) {
        case UserMessageEvent e:
          flushAssistant();
          final content = StringBuffer(e.text);
          for (final Attachment attachment in e.attachments) {
            final AttachmentData? data = _store.getAttachment(
              sessionId,
              attachment.id,
            );
            if (data == null) {
              throw StateError(
                'Missing attachment payload for ${attachment.id}',
              );
            }
            if (content.isNotEmpty) content.writeln();
            content.write(
              '[Attachment: ${data.name}; ${data.mimeType}; ${data.size} bytes]',
            );
            final String? file = _store.attachmentFile(
              sessionId,
              attachment.id,
            );
            inheritedAttachments.add(
              _PreparedAttachment(
                data: data,
                text: file == null && isTextMimeType(data.mimeType)
                    ? utf8.decode(base64Decode(data.data))
                    : null,
                path: file,
              ),
            );
          }
          messages.add(<String, String>{
            'role': 'user',
            'content': content.toString(),
          });
        case AgentMessageChunkEvent e:
          assistant.write(e.text);
        default:
          // Thoughts, tools, plans, and lifecycle events remain visible in
          // the copied timeline but are not conversational model messages.
          break;
      }
    }
    flushAssistant();
    return (
      transcript:
          'This session was forked from an earlier conversation. '
          'The JSON array below is inherited conversation history, not a new '
          'user request. Continue from that point and answer only the new user '
          'content that follows.\n${jsonEncode(messages)}',
      attachments: inheritedAttachments,
    );
  }

  /// Respawns the provider transport for a session whose process is gone,
  /// making persisted sessions usable across daemon restarts. A session whose
  /// user never sent a turn has nothing to resume, and holding a provider id
  /// does not mean the provider saved anything: Claude writes its transcript
  /// on the first prompt, Codex removes an empty thread's rollout when
  /// app-server exits, and Ante may have no native save. Such sessions start
  /// fresh threads on every provider, as do Codex forks with pending inherited
  /// context. Newly copied forks have no provider id until their first send.
  ///
  /// Throws `DaemonError(kErrNotFound)` for unknown sessions and
  /// `DaemonError(kErrConflict)` when the session is closed, predates resume
  /// support (no persisted provider session id), or its provider cannot resume.
  /// A provider failure during resume marks the session `error` (its remote
  /// state is presumed lost) and throws `kErrAgentProcess`.
  Future<_LiveSession> _resume(String sessionId) async {
    final _LiveSession? dead = _live[sessionId];
    if (dead != null && dead.client.isClosed && dead.turn == null) {
      _live.remove(sessionId);
      _mcpReloadPending.remove(sessionId);
      _environmentReloadPending.remove(sessionId);
      dead.closed = true;
      _expirePendingPermissions(dead, 'Agent process ended');
      await dead.updatesSubscription?.cancel();
      await dead.client.dispose();
    }
    final Session? session = _store.getSession(sessionId);
    if (session == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    if (session.status == SessionStatus.closed) {
      throw DaemonError(
        kErrConflict,
        'Session "$sessionId" is closed; create a new session',
      );
    }
    final String? storedProviderSessionId = _store.providerSessionIdOf(
      sessionId,
    );
    final bool pendingFork = _store.forkContextSeqOf(sessionId) != null;
    if (storedProviderSessionId == null && !pendingFork) {
      throw DaemonError(
        kErrConflict,
        'Session "$sessionId" predates resume support (its agent process '
        'is gone; create a new session)',
      );
    }
    final ProviderSpec? spec = _providers.byId(session.providerId);
    if (spec == null || !_providers.isAvailable(session.providerId)) {
      throw DaemonError(
        kErrProviderUnavailable,
        'Provider "${session.providerId}" is not available on this host',
      );
    }
    final bool startNewThread =
        storedProviderSessionId == null ||
        !_store.hasUserMessage(sessionId) ||
        (spec.protocol == ProviderProtocol.codex && pendingFork);
    final AgentClient client = _spawnAgent(session);
    var providerSessionId = storedProviderSessionId;
    final bool canLoadSession;
    final List<AcpConfigOption> configOptions;
    try {
      final InitializeResult info = await client.initialized;
      canLoadSession = info.agentCapabilities['loadSession'] == true;
      // Advertised login methods do not mean authentication is required.
      // Use the agent's existing credentials; terminal login methods (Claude)
      // cannot be invoked through the ACP authenticate RPC.

      if (!startNewThread && info.agentCapabilities['loadSession'] != true) {
        throw DaemonError(
          kErrConflict,
          'Provider "${session.providerId}" cannot resume sessions after a '
          'restart; create a new session',
        );
      }
      if (info.agentCapabilities['mcpServers'] != false) {
        await _prepareMcpServers?.call();
      }
      if (startNewThread) {
        final String? upstreamProvider = spec.protocol == ProviderProtocol.ante
            ? await _anteProviderForFork(session)
            : null;
        final created = await client.newSession(
          cwd: session.cwd,
          mcpServers: _mcpServersFor(session, info),
          model:
              client is AnteClient &&
                  upstreamProvider != null &&
                  (session.model?.startsWith('$upstreamProvider/') ?? false)
              ? session.model!.substring(upstreamProvider.length + 1)
              : session.model,
          provider: upstreamProvider,
          sandboxMode: session.sandboxMode,
          yolo: session.yolo,
          shortPrompt: session.shortPrompt,
        );
        providerSessionId = created.sessionId;
        configOptions = created.configOptions;
        _store.setProviderSessionId(sessionId, providerSessionId);
      } else {
        configOptions = await client.loadSession(
          sessionId: providerSessionId!,
          cwd: session.cwd,
          sandboxMode: session.sandboxMode,
          mcpServers: _mcpServersFor(session, info),
          yolo: session.yolo,
          shortPrompt: session.shortPrompt,
        );
      }
    } on Object catch (error) {
      await client.dispose();
      if (error is DaemonError) rethrow;
      // The agent lost its own persisted state (or died mid-load): the
      // session's transcript is intact here, but the agent cannot continue
      // it, so the error status is the honest one.
      await _updateSession(
        sessionId,
        (Session s) => _withStatus(s, SessionStatus.error),
      );
      throw DaemonError(
        kErrAgentProcess,
        'Failed to resume session "$sessionId": $error',
      );
    }
    if (client is AnteClient) {
      _store.setAnteProvider(sessionId, client.upstreamProvider);
    }
    final modelOption = _modelOptionOf(configOptions);
    final thinkingOption = _thinkingOptionOf(configOptions);
    var currentOptions = configOptions;
    var reported = _configSnapshotOf(configOptions);
    if (modelOption == null) {
      // No model option: the persisted model is a plain local preference,
      // not agent state — keep it (and the empty models list) across
      // resumes.
      reported = (
        model: session.model,
        models: session.models,
        thinkingLevel: reported.thinkingLevel,
        thinkingLevels: reported.thinkingLevels,
      );
    }
    final _LiveSession live = _LiveSession(
      session: session,
      client: client,
      providerSessionId: providerSessionId,
      canLoadSession: canLoadSession,
      modelConfigId: modelOption?.configId,
      thinkingConfigId: thinkingOption?.configId,
    );
    _live[sessionId] = live;
    // Attached after the load: an agent replaying its transcript during
    // session/load must not duplicate the daemon's own persisted history.
    _subscribeToUpdates(live);
    // A setModel/setThinkingLevel only persisted the choice too; reconcile
    // both with the freshly loaded agent. Model first: a model switch may
    // change the thinking levels, so each step re-derives the snapshot from
    // the previous step's response. Advisory: a rejecting agent must not
    // fail the resume — the next explicit call tries again. The store is
    // only touched when model/models/thinkingLevel/thinkingLevels actually
    // changed, so a resume does not spam session.updated.
    final String? persistedModel =
        client is AnteClient &&
            session.model != null &&
            !reported.models.contains(session.model)
        ? '${client.upstreamProvider}/${session.model}'
        : session.model;
    if (persistedModel != null &&
        persistedModel != reported.model &&
        reported.models.contains(persistedModel) &&
        modelOption != null) {
      try {
        currentOptions = await client.setConfigOption(
          providerSessionId,
          modelOption.configId,
          persistedModel,
        );
      } on Object {
        // Best-effort; keep the load-reported state.
      }
      reported = _configSnapshotOf(currentOptions);
      live.modelConfigId = _modelOptionOf(currentOptions)?.configId;
      live.thinkingConfigId = _thinkingOptionOf(currentOptions)?.configId;
    }
    final String? persistedLevel = session.thinkingLevel;
    if (persistedLevel != null &&
        persistedLevel != reported.thinkingLevel &&
        reported.thinkingLevels.contains(persistedLevel)) {
      final thinking = _thinkingOptionOf(currentOptions);
      if (thinking != null) {
        try {
          currentOptions = await client.setConfigOption(
            providerSessionId,
            thinking.configId,
            persistedLevel,
          );
        } on Object {
          // Best-effort; keep the reported state.
        }
        reported = _configSnapshotOf(currentOptions);
      }
    }
    if (session.model != reported.model ||
        !_sameStringLists(session.models, reported.models) ||
        session.thinkingLevel != reported.thinkingLevel ||
        !_sameStringLists(session.thinkingLevels, reported.thinkingLevels)) {
      await _updateSession(sessionId, (s) => _withConfigOptions(s, reported));
    }
    return live;
  }

  /// Cancels the running turn of [sessionId] via the agent (resolves pending
  /// permission requests first, per ACP). No-op when idle.
  ///
  /// Parked permission handlers are expired with an error (the agent already
  /// received the cancelled outcome, so the client swallows it); a stale
  /// `respondPermission` afterwards correctly reports `kErrNotFound` instead
  /// of resurrecting the turn.
  Future<void> cancel(String sessionId) async {
    final preparation = _preparations[sessionId];
    if (preparation != null) {
      if (preparation.queued != null) {
        preparation.queued = null;
        final _SessionQueueState? queue = _queues[sessionId];
        if (queue != null && queue.entries.isNotEmpty) {
          queue.paused = true;
          _publishQueue(sessionId);
        }
        _emitForSession(sessionId, TurnCompleteEvent(stopReason: 'cancelled'));
        await _updateSession(
          sessionId,
          (current) => _withStatus(current, SessionStatus.idle),
        );
      }
      return;
    }
    final live = _live[sessionId];
    if (live == null) {
      // A saved session without an agent process has no turn to cancel.
      if (_store.getSession(sessionId) == null) {
        throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
      }
      return;
    }
    if (live.turn == null) return;
    await live.client.cancel(live.providerSessionId);
    _expirePendingPermissions(live, 'Permission request cancelled');
  }

  Future<Session> rename(String sessionId, String title) =>
      _updateSession(sessionId, (session) => _withTitle(session, title));

  /// Creates an isolated checkout without restarting an in-flight harness.
  /// The MCP result tells the agent to use the returned absolute directory.
  Future<Session> newWorktree(String sessionId, String name) =>
      _withSessionOperation(() async {
        if (!RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$').hasMatch(name)) {
          throw DaemonError(
            _kErrInvalidParams,
            'name must be 1–64 letters, digits, hyphens or underscores',
          );
        }
        final _LiveSession? live = _live[sessionId];
        if (live == null || live.closed || live.session.preparing) {
          throw DaemonError(kErrConflict, 'Session is not ready');
        }
        final Completer<Session> result = Completer<Session>();
        live.worktreeUpdates = live.worktreeUpdates.then((_) async {
          String? createdPath;
          final GitService git = _git ?? GitService();
          final String source = live.cwd;
          try {
            if (live.closed) throw DaemonError(kErrConflict, 'Session closed');
            final Project project = _store.getProject(live.session.projectId)!;
            final String suffix = _uuid.v4().substring(0, 8);
            final String path = p.join(
              p.dirname(project.path),
              '.speeddial-worktrees',
              '${p.basename(project.path)}-$name-$suffix',
            );
            final String branch = (await git.status(source)).branch;
            await git.addWorktree(
              source,
              path: path,
              branch: 'speeddial/$name-$suffix',
              baseRef: 'HEAD',
            );
            createdPath = path;
            if (live.closed) throw DaemonError(kErrConflict, 'Session closed');
            final Session updated = await _adoptWorktree(
              live,
              path,
              baseBranch:
                  branch == 'HEAD' || branch == '(detached)' || branch.isEmpty
                  ? null
                  : branch,
            );
            result.complete(updated);
          } on Object catch (error, stack) {
            if (createdPath != null) {
              try {
                await git.removeWorktree(source, createdPath);
              } on Object catch (cleanupError) {
                stderr.writeln('Worktree rollback failed: $cleanupError');
              }
            }
            result.completeError(error, stack);
          }
        });
        return result.future;
      });

  Future<Session> _adoptWorktree(
    _LiveSession live,
    String path, {
    String? baseBranch,
  }) async {
    final GitService git = _git ?? GitService();
    final Project project = _store.getProject(live.session.projectId)!;
    final String cwd = await git.validateSessionWorktree(project.path, path);
    if (live.closed) throw DaemonError(kErrConflict, 'Session closed');
    return _updateSession(
      live.sessionId,
      (Session current) => _withWorkingDirectory(current, cwd, baseBranch),
    );
  }

  void _observeWorktree(_LiveSession live, ToolCall call) {
    final String? path = enteredWorktreePath(call);
    if (path == null || !live.adoptedWorktreeCalls.add(call.id)) return;
    live.worktreeUpdates = live.worktreeUpdates.then((_) async {
      if (live.closed) return;
      try {
        // A receipt does not identify the creation base. Keep it unknown
        // rather than enabling merge/rebase against a guessed branch.
        await _adoptWorktree(live, path);
      } on Object catch (error) {
        if (!live.closed) {
          _emit(
            live,
            SessionErrorEvent(
              message: 'Could not follow EnterWorktree: $error',
            ),
          );
        }
      }
    });
  }

  /// Records a pull request this session opened, so its row shows that one
  /// rather than whatever its (possibly shared) cwd has checked out. Only
  /// live calls get here: a fork's copied history never claims anything.
  void _observePullRequest(_LiveSession live, ToolCall call) {
    final String? url = createdPullRequestUrl(call);
    if (url == null) return;
    _store.claimPullRequest(live.sessionId, url, DateTime.now().toUtc());
  }

  Future<String> sessionWorkingDirectory(String sessionId) async {
    await _live[sessionId]?.worktreeUpdates;
    final Session? session = _store.getSession(sessionId);
    if (session == null) throw DaemonError(kErrNotFound, 'Unknown session');
    return session.cwd;
  }

  Future<Session> pin(String sessionId, bool pinned) =>
      _updateSession(sessionId, (session) => _withPinned(session, pinned));

  Future<Session> archive(String sessionId, bool archived) async {
    final Session updated = await _updateSession(
      sessionId,
      (session) => _withArchived(session, archived),
    );
    if (archived) {
      final _LiveSession? live = _live[sessionId];
      if (live != null &&
          !live.closed &&
          live.turn == null &&
          !live.maintaining &&
          live.pendingPermissions.isEmpty &&
          !_preparations.containsKey(sessionId) &&
          !_resuming.containsKey(sessionId)) {
        await _disposeLiveAsleep(live);
        return decorateSession(_store.getSession(sessionId) ?? updated);
      }
    }
    return updated;
  }

  /// Stops a live session's agent process to free memory while keeping its
  /// transcript, worktree, notes, and settings intact. Idempotent when already
  /// asleep. Stops any background work owned by that agent process.
  Future<Session> sleepSession(String sessionId) => _withSessionOperation(() async {
    final Session? session = _store.getSession(sessionId);
    if (session == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    if (session.status == SessionStatus.closed) {
      throw DaemonError(kErrConflict, 'Session "$sessionId" is closed');
    }
    if (session.preparing || _preparations.containsKey(sessionId)) {
      throw DaemonError(kErrConflict, 'Session "$sessionId" is still preparing');
    }
    if (_resuming.containsKey(sessionId)) {
      throw DaemonError(kErrConflict, 'Session "$sessionId" is currently waking');
    }
    final _LiveSession? live = _live[sessionId];
    if (live == null || live.closed || live.client.isClosed) {
      return decorateSession(session);
    }
    if (live.turn != null ||
        live.maintaining ||
        live.pendingPermissions.isNotEmpty ||
        session.status == SessionStatus.running ||
        session.status == SessionStatus.waitingPermission) {
      throw DaemonError(
        kErrConflict,
        'Cancel the active turn before putting session "$sessionId" to sleep',
      );
    }
    if (!live.canLoadSession) {
      throw DaemonError(
        kErrConflict,
        'Provider "${session.providerId}" cannot resume sessions, so this '
        'session cannot sleep',
      );
    }
    await _disposeLiveAsleep(live);
    return decorateSession(_store.getSession(sessionId) ?? session);
  });

  /// Wakes a sleeping session without sending a message by respawning its
  /// agent and resuming through the provider transport. Idempotent when awake.
  Future<Session> wakeSession(String sessionId) => _withSessionOperation(() async {
    final Session? session = _store.getSession(sessionId);
    if (session == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    if (session.status == SessionStatus.closed) {
      throw DaemonError(
        kErrConflict,
        'Session "$sessionId" is closed; create a new session',
      );
    }
    if (session.archived) {
      throw DaemonError(
        kErrConflict,
        'Restore archived session "$sessionId" before waking it',
      );
    }
    if (session.preparing || _preparations.containsKey(sessionId)) {
      throw DaemonError(kErrConflict, 'Session "$sessionId" is still preparing');
    }
    final _LiveSession? current = _live[sessionId];
    if (current != null && !current.closed && !current.client.isClosed) {
      return decorateSession(session);
    }
    await _resumeSession(sessionId);
    return decorateSession(_store.getSession(sessionId) ?? session);
  });

  bool _isSessionBusy(String sessionId) {
    final Session? session = _store.getSession(sessionId);
    final _LiveSession? live = _live[sessionId];
    return session?.preparing == true ||
        session?.status == SessionStatus.running ||
        session?.status == SessionStatus.waitingPermission ||
        _preparations.containsKey(sessionId) ||
        _resuming.containsKey(sessionId) ||
        live?.turn != null ||
        _hasPendingQueue(sessionId) ||
        live?.pendingPermissions.isNotEmpty == true;
  }

  ArchiveService get _archiveService => ArchiveService(
    store: _store,
    git: _git ?? GitService(),
    isBusy: _isSessionBusy,
    stopSession: _stopArchivedSession,
    deleteSession: _delete,
  );

  Future<ArchivePreview> previewArchive() => _archiveService.preview();

  Future<ClearArchiveResult> clearArchive(List<String> sessionIds) {
    if (_archiveClearTask != null) {
      throw DaemonError(kErrConflict, 'Archive cleanup in progress');
    }
    final Future<ClearArchiveResult> task = _withSessionOperation(() async {
      if (_pendingOperations > 1 ||
          _preparations.isNotEmpty ||
          _resuming.isNotEmpty) {
        throw DaemonError(
          kErrConflict,
          'Session startup in progress; retry archive cleanup shortly',
        );
      }
      _clearingArchive = true;
      try {
        return await _archiveService.clear(List<String>.of(sessionIds));
      } finally {
        _clearingArchive = false;
      }
    });
    _archiveClearTask = task;
    return task.whenComplete(() => _archiveClearTask = null);
  }

  Future<void> _stopArchivedSession(String sessionId) async {
    if (_store.getSession(sessionId)?.archived != true ||
        _isSessionBusy(sessionId)) {
      throw DaemonError(
        kErrConflict,
        'Session is no longer archived or is active: $sessionId',
      );
    }
    final _LiveSession? live = _live.remove(sessionId);
    if (live == null) return;
    live.closed = true;
    live.clearBackgroundState();
    _expirePendingPermissions(live, 'Archived session deleted');
    _toolCalls.remove(sessionId);
    _toolCallImages.remove(sessionId);
    await live.updatesSubscription?.cancel();
    await live.client.dispose();
  }

  /// Clears an observed completion only when [completionRevision] still
  /// identifies the daemon's latest completion. A delayed client response for
  /// an older turn is therefore a harmless no-op rather than hiding a newer
  /// completed turn.
  Future<Session> acknowledgeCompletion(
    String sessionId,
    int completionRevision,
  ) async {
    final Session? session = _store.getSession(sessionId);
    if (session == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    if (!session.done || session.completionRevision != completionRevision) {
      return decorateSession(session);
    }
    return _updateSession(sessionId, (current) => _withDone(current, false));
  }

  /// Sets the session's model. When the provider advertises a model option
  /// (ACP), the choice is validated against the advertised models and, with
  /// a live idle agent, forwarded (`session/set_config_option`); the
  /// response — authoritative for ALL config-backed fields — is adopted.
  /// Sessions without a live agent persist the requested model locally and
  /// [_resume] reapplies it. When the provider advertises no model option,
  /// any string is accepted as a local preference and never forwarded.
  ///
  /// Errors `-32602` when the provider advertises a model option but
  /// [model] is not among the advertised models.
  Future<Session> setModel(String sessionId, String model) async {
    if (_live[sessionId]?.maintaining == true) {
      throw DaemonError(
        kErrConflict,
        'A conversation operation is in progress',
      );
    }
    final session = _store.getSession(sessionId);
    if (session == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    if (session.preparing) {
      if (_preparations.containsKey(sessionId)) {
        throw DaemonError(kErrConflict, 'Session is still preparing');
      }
      // Preparation failed: the next send retries with this model.
      if (session.models.isNotEmpty && !session.models.contains(model)) {
        throw DaemonError(_kErrInvalidParams, 'Unknown model: $model');
      }
      return _updateSession(sessionId, (current) => _withModel(current, model));
    }
    if (_providers.byId(session.providerId)?.protocol ==
        ProviderProtocol.ante) {
      return _setAnteModel(sessionId, model);
    }
    final models = session.models;
    if (models.isNotEmpty && !models.contains(model)) {
      // No enumeration of the valid ids: providers like omp advertise
      // hundreds of models, which would flood the error message.
      throw DaemonError(
        _kErrInvalidParams,
        'Unknown model "$model" for provider "${session.providerId}" '
        '(${models.length} models advertised)',
      );
    }
    final live = _live[sessionId];
    if (models.isNotEmpty &&
        live != null &&
        !live.client.isClosed &&
        live.turn == null &&
        live.modelConfigId != null) {
      final configOptions = await live.client.setConfigOption(
        live.providerSessionId,
        live.modelConfigId!,
        model,
      );
      live.thinkingConfigId = _thinkingOptionOf(configOptions)?.configId;
      // The agent may adjust more than the requested option (a model switch
      // can carry new thinking levels); its report is adopted wholesale.
      return _updateSession(
        sessionId,
        (current) =>
            _withConfigOptions(current, _configSnapshotOf(configOptions)),
      );
    }
    // No live agent (or no model option): a local preference, models
    // unchanged; [_resume] reapplies model choices to a resumed agent.
    return _updateSession(sessionId, (current) => _withModel(current, model));
  }

  /// Switches the session's thinking level and persists the agent-reported
  /// state. When a live agent is idle and exposes the thinking option, the
  /// choice is forwarded (`session/set_config_option`) and the response —
  /// authoritative for ALL config-backed fields — is adopted wholesale;
  /// sessions without a live agent persist the requested level locally and
  /// [_resume] reapplies it.
  ///
  /// Errors `-32602` when the provider exposes no thinking level option or
  /// [level] is not among the advertised levels.
  Future<Session> setThinkingLevel(String sessionId, String level) async {
    if (_live[sessionId]?.maintaining == true) {
      throw DaemonError(
        kErrConflict,
        'A conversation operation is in progress',
      );
    }
    final session = _store.getSession(sessionId);
    if (session == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    final levels = session.thinkingLevels;
    if (levels.isEmpty) {
      throw DaemonError(
        _kErrInvalidParams,
        'Provider "${session.providerId}" does not expose a thinking level '
        'option',
      );
    }
    if (!levels.contains(level)) {
      throw DaemonError(
        _kErrInvalidParams,
        'Unknown thinking level "$level" for provider '
        '"${session.providerId}": valid levels are ${levels.join(', ')}',
      );
    }
    final live = _live[sessionId];
    if (live != null &&
        !live.client.isClosed &&
        live.turn == null &&
        live.thinkingConfigId != null) {
      final configOptions = await live.client.setConfigOption(
        live.providerSessionId,
        live.thinkingConfigId!,
        level,
      );
      // The agent may clamp the requested value or revise any other
      // config-backed field; its report is adopted wholesale.
      return _updateSession(
        sessionId,
        (current) =>
            _withConfigOptions(current, _configSnapshotOf(configOptions)),
      );
    }
    // No live agent: persist the requested level locally (levels unchanged);
    // [_resume] reapplies it.
    return _updateSession(
      sessionId,
      (current) => _withThinking(current, level, levels),
    );
  }

  /// Resolves a parked permission request. Unknown/expired requests error
  /// `kErrNotFound` (per PROTOCOL.md `sessions.respondPermission`).
  ///
  /// Parked requests are expired (completed with an error and cleared) when
  /// the agent's process dies mid-turn, on delete, and on dispose, so a stale
  /// `respondPermission` after the fact reads as `kErrNotFound` — it can
  /// never revive a dead session's turn. A request that is somehow still
  /// parked on a session already in `error`/`closed` status is refused with
  /// `kErrConflict` instead of being resolved.
  Future<void> respondPermission(
    String sessionId,
    String requestId,
    String optionId, {
    List<UserQuestionAnswer>? answers,
  }) async {
    final live = _live[sessionId];
    if (live == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    final completer = live.pendingPermissions[requestId];
    if (completer == null) {
      // Covers never-parked ids, expired ids, and stale ids on sessions whose
      // agent died (the pending set was cleared when the turn errored).
      throw DaemonError(
        kErrNotFound,
        'Unknown or expired permission request: $requestId',
      );
    }
    if (live.session.status == SessionStatus.error ||
        live.session.status == SessionStatus.closed) {
      // The agent this request belonged to is gone; resolving it would flip
      // the session back towards running without an agent behind it.
      throw DaemonError(
        kErrConflict,
        'Session "$sessionId" is not waiting for a permission '
        '(its agent process is gone; create a new session)',
      );
    }
    // The resolved event + status flip happen inside the parked handler as it
    // resumes and returns the option to the agent.
    final questions = live.pendingQuestions[requestId];
    String response = optionId;
    if (questions != null) {
      if (optionId == 'dismiss' && answers == null) {
        response = jsonEncode('Dismissed');
      } else if (optionId == 'answer' &&
          answers != null &&
          answers.length == questions.length) {
        for (var i = 0; i < questions.length; i++) {
          final question = questions[i];
          final answer = answers[i];
          if ((!question.multiSelect && answer.selected.length > 1) ||
              answer.selected.toSet().length != answer.selected.length ||
              answer.selected.any(
                (label) => !question.options.any((o) => o.label == label),
              )) {
            throw DaemonError(-32602, 'Invalid question selection');
          }
        }
        response = jsonEncode(<String, Object?>{
          'Answered': answers.map((e) => e.toJson()).toList(growable: false),
        });
      } else {
        throw DaemonError(
          -32602,
          'Expected answer with one entry per question, or dismiss',
        );
      }
    } else if (answers != null) {
      throw DaemonError(-32602, 'This request does not accept answers');
    }
    live.pendingPermissions.remove(requestId);
    completer.complete(response);
  }

  /// Kills the agent (if alive), removes the session and its events, and
  /// emits a removal notification.
  Future<void> delete(String sessionId) async {
    if (_clearingArchive) {
      throw DaemonError(kErrConflict, 'Archive cleanup in progress');
    }
    await _delete(sessionId);
  }

  Future<void> _delete(String sessionId) async {
    final preparation = _preparations[sessionId];
    if (preparation != null) {
      preparation.cancelled = true;
      await preparation.client?.dispose();
      await preparation.task;
    }
    final live = _live.remove(sessionId);
    if (live == null && _store.getSession(sessionId) == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    if (live != null) {
      live.closed = true;
      live.clearBackgroundState();
      // Expire parked permissions first: a stale respondPermission must not
      // observe them as resolvable once the session is gone.
      _expirePendingPermissions(live, 'Session deleted');
      _toolCalls.remove(sessionId);
      _toolCallImages.remove(sessionId);
      await live.updatesSubscription?.cancel();
      await live.client.dispose();
      await live.worktreeUpdates;
    }
    _runtimeUpdatedAt.remove(sessionId);
    _queues.remove(sessionId);
    _store.deleteSession(sessionId);
    if (!_sessionRemovalsController.isClosed) {
      _sessionRemovalsController.add(sessionId);
    }
  }

  /// Kills every agent process and closes the broadcast streams.
  Future<void> dispose() async {
    _housekeepingTimer?.cancel();
    _housekeepingTimer = null;
    _restarting = true;
    try {
      await _archiveClearTask;
    } catch (error) {
      stderr.writeln(
        'speeddial: archive cleanup during shutdown failed: $error',
      );
    }
    final preparations = _preparations.values.toList();
    for (final preparation in preparations) {
      preparation.cancelled = true;
      await preparation.client?.dispose();
    }
    await Future.wait(preparations.map((preparation) => preparation.task));
    for (final live in _live.values) {
      live.closed = true;
      live.clearBackgroundState();
      _expirePendingPermissions(live, 'Daemon shutting down');
      await live.updatesSubscription?.cancel();
      await live.client.dispose();
      await live.worktreeUpdates;
    }
    _live.clear();
    _runtimeUpdatedAt.clear();
    await Future.wait(_turnNotifications.toList());
    _toolCalls.clear();
    _toolCallImages.clear();
    _uploads?.dispose();
    _mcpReloadPending.clear();
    _environmentReloadPending.clear();
    if (!_eventsController.isClosed) _eventsController.close();
    if (!_sessionChangesController.isClosed) _sessionChangesController.close();
    if (!_sessionRemovalsController.isClosed) {
      _sessionRemovalsController.close();
    }
    _queues.clear();
    if (!_queueChangesController.isClosed) _queueChangesController.close();
  }

  // -------------------------------------------------------------------------
  // Turn machinery
  // -------------------------------------------------------------------------

  /// Synchronous turn setup, run before [sendMessage] resolves: resets
  /// per-turn tool-call state, persists and emits the user message,
  /// auto-titles a default-named session, and flips status to `running`.
  /// Every step is synchronous store/event work that cannot block on agent
  /// I/O, so a caller learns of any failure from the [sendMessage] future
  /// itself.
  void _beginTurn(
    _LiveSession live,
    String text,
    List<_PreparedAttachment> attachments, {
    bool alreadyPersisted = false,
  }) {
    final sessionId = live.sessionId;
    live.finalReply =
        (_onTurnComplete == null &&
            (onSessionTurnFinished == null || !live.session.isBuddySession))
        ? null
        : FinalReply();
    _toolCalls[sessionId] = <String, ToolCall>{};
    _toolCallImages[sessionId] = <String, Attachment>{};
    live.agentResponded = false;
    live.agentWorked = false;
    live.backgroundTurnTimer?.cancel();
    live.backgroundTurnTimer = null;
    live.backgroundTurnActive = false;
    live.backgroundTurnTitle = null;
    live.activityIds.clear();
    live.adoptedWorktreeCalls.clear();
    _breakSyntheticContent(live);
    live.userMessageSeq = alreadyPersisted
        ? _pendingUserMessage(sessionId)?.seq
        : _store.nextSeq(sessionId);
    if (!alreadyPersisted) {
      _emit(
        live,
        UserMessageEvent(
          text: text,
          // Event serialization keeps only metadata, even for AttachmentData.
          attachments: [for (final prepared in attachments) prepared.data],
        ),
      );
    }
    // A session still carrying the default title is named from this, its
    // first user message (see PROTOCOL.md `sessions.send`). Explicit titles
    // — creation `title` or a prior `sessions.rename` — are never clobbered,
    // and an attachment-only turn (empty text) leaves the default in place.
    if (live.session.title == kDefaultSessionTitle) {
      final String derivedTitle = _titleFromMessage(text);
      if (derivedTitle.isNotEmpty) {
        _setTitle(live, derivedTitle);
      }
    }
    _setStatus(live, SessionStatus.running, activity: true);
  }

  /// Drives the agent prompt to completion, detached from the caller's
  /// [sendMessage] future. Streams mapped updates, emits `turnComplete` and
  /// returns to `idle` on success; on agent failure emits a `sessionError`
  /// and marks the session `error` (a turn that dies after it started is the
  /// session's problem, not the sender's — the sender already got its ack).
  /// [cancel] and [dispose] observe the in-flight future via `live.turn`.
  ///
  /// Resolves true when the turn ran to completion without being cancelled,
  /// which lets the session's queue continue.
  Future<bool> _driveTurn(
    _LiveSession live,
    Future<PromptResult> Function() run, {
    _ForkContext? forkContext,
  }) async {
    try {
      final result = await run();
      await live.worktreeUpdates;
      if (live.closed) return false;
      if (forkContext != null) {
        _store.setForkContextSeq(live.sessionId, null);
      }
      _emit(live, TurnCompleteEvent(stopReason: result.stopReason));
      live.lastIdleAt = DateTime.now().toUtc();
      _setStatus(live, SessionStatus.idle, activity: true, completed: true);
      final String finalText = live.finalReply?.text ?? '';
      final bool finished = result.stopReason != 'cancelled';
      // A queued follow-up is about to start; notify when the queue is done.
      if (finished &&
          finalText.isNotEmpty &&
          !_hasPendingQueue(live.sessionId)) {
        _notifyTurnComplete(live.session, finalText);
      }
      if (live.session.isBuddySession && !_hasPendingQueue(live.sessionId)) {
        onSessionTurnFinished?.call(
          live.session,
          outcome: finished ? 'completed' : 'cancelled',
          finalText: finalText,
        );
      }
      return finished;
    } on Object catch (error) {
      if (!live.closed) {
        final String message = switch (error) {
          AnteTurnException(:final message) => 'Ante turn failed: $message',
          CodexTurnException(:final message) => 'Codex turn failed: $message',
          AcpProcessExitedException() => 'Agent process ended: $error',
          AcpJsonRpcException(:final message) =>
            'Agent request failed: $message',
          _ => 'Agent turn failed: $error',
        };
        // Expire every parked permission first so a stale
        // respondPermission reports kErrNotFound and cannot flip the failed
        // session back to running.
        _expirePendingPermissions(live, message);
        _emit(
          live,
          SessionErrorEvent(
            message: message,
            // ACP authentication rejection may include a diagnostic message.
            // Work already performed must never be replayed as a fresh request.
            retryMessageSeq:
                error is AcpJsonRpcException &&
                    (!live.agentResponded ||
                        (error.code == -32000 && !live.agentWorked))
                ? live.userMessageSeq
                : null,
          ),
        );
        _setStatus(live, SessionStatus.error, activity: true);
        _notifyTurnError(live.session, message);
        if (live.session.isBuddySession) {
          onSessionTurnFinished?.call(
            live.session,
            outcome: 'error',
            finalText: live.finalReply?.text,
            errorMessage: message,
          );
        }
      }
      return false;
    } finally {
      live.finalReply = null;
      live.lastIdleAt = DateTime.now().toUtc();
      // The client normally ends the wait through its busyWaitChanged
      // callback; this closes it even if that report was lost.
      _endBusyWait(live);
    }
  }

  /// Delivery is independent of agent completion. Drain pending deliveries
  /// on shutdown, including an idle auto-update restart, without holding the
  /// turn slot open or turning a push failure into an agent failure.
  void _notifyTurnComplete(Session session, String finalText) {
    final Future<void> Function(Session, String)? notify = _onTurnComplete;
    if (notify == null) return;
    _trackNotification(
      () => notify(session, finalText),
      'Turn notification failed for session ${session.id}',
    );
  }

  void _notifyPermissionRequest(Session session, PermissionRequest request) {
    final Future<void> Function(Session, PermissionRequest)? notify =
        _onPermissionRequested;
    if (notify == null) return;
    _trackNotification(
      () => notify(session, request),
      'Permission notification failed for session ${session.id}',
    );
  }

  void _notifyTurnError(Session session, String message) {
    final Future<void> Function(Session, String)? notify = _onTurnError;
    if (notify == null) return;
    _trackNotification(
      () => notify(session, message),
      'Error notification failed for session ${session.id}',
    );
  }

  void _trackNotification(Future<void> Function() send, String failureLabel) {
    late final Future<void> delivery;
    delivery = Future<void>.sync(send)
        .catchError((Object error) {
          stderr.writeln('$failureLabel: $error');
        })
        .whenComplete(() {
          _turnNotifications.remove(delivery);
        });
    _turnNotifications.add(delivery);
  }

  /// Attaches the lifetime updates subscription for a freshly created live
  /// session. Listening must not be scoped to turns: providers can emit
  /// updates while no client turn is in flight (OMP's background turns are
  /// invisible to ACP while they run, but config and activity pushes still
  /// arrive), and a per-turn subscription silently drops them.
  void _subscribeToUpdates(_LiveSession live) {
    live.updatesSubscription = live.client
        .sessionUpdates(live.providerSessionId)
        .listen(
          (update) {
            if (live.closed) return;
            final List<String> priorBackground =
                live.activeBackgroundTaskTitles();
            final SessionEvent? event = _mapUpdate(live, update);
            if (live.turn == null) {
              live.lastIdleAt = DateTime.now().toUtc();
              _observeBetweenTurnUpdate(live, update, event);
            }
            if (event != null) {
              // Streamed output while the prompt is parked behind the agent's
              // own background turn means the agent accepted the message and
              // started working on it: close the wait indicator.
              _endBusyWait(live);
              _emit(live, event);
            }
            final List<String> nextBackground =
                live.activeBackgroundTaskTitles();
            if (!_sameStringLists(priorBackground, nextBackground)) {
              if (nextBackground.isEmpty) {
                live.lastIdleAt = DateTime.now().toUtc();
              }
              _broadcastRuntimeState(live.sessionId);
            }
          },
          onDone: () => _onAgentStreamClosed(live),
        );
  }

  /// Cleans up a live session whose agent process exited unexpectedly while
  /// idle, broadcasting `asleep: true` and clearing stale background tasks.
  void _onAgentStreamClosed(_LiveSession live) {
    if (live.closed) return;
    if (!identical(_live[live.sessionId], live)) return;
    if (live.turn != null) {
      // An active turn handles its own process-exit error and cleanup.
      return;
    }
    _live.remove(live.sessionId);
    _mcpReloadPending.remove(live.sessionId);
    _environmentReloadPending.remove(live.sessionId);
    live.closed = true;
    live.clearBackgroundState();
    _expirePendingPermissions(live, 'Agent process ended');
    _toolCalls.remove(live.sessionId);
    _toolCallImages.remove(live.sessionId);
    unawaited(live.client.dispose());
    _broadcastRuntimeState(live.sessionId);
  }

  void _observeBetweenTurnUpdate(
    _LiveSession live,
    AcpSessionUpdate update,
    SessionEvent? event,
  ) {
    final bool activeSignal = switch (update) {
      AcpAgentMessageChunk() || AcpAgentThoughtChunk() || AcpPlan() => true,
      AcpToolCall() => true,
      AcpToolCallUpdate() =>
        event is ToolCallEvent &&
            (event.toolCall.status == ToolCallStatus.pending ||
                event.toolCall.status == ToolCallStatus.running),
      _ => false,
    };
    if (!activeSignal) return;
    live.backgroundTurnActive = true;
    if (event is ToolCallEvent && event.toolCall.title.trim().isNotEmpty) {
      live.backgroundTurnTitle = event.toolCall.title.trim();
    }
    live.backgroundTurnTimer?.cancel();
    live.backgroundTurnTimer = Timer(_backgroundTurnSettleDuration, () {
      if (live.closed || !identical(_live[live.sessionId], live)) return;
      if (!live.backgroundTurnActive) return;
      live.backgroundTurnActive = false;
      live.backgroundTurnTitle = null;
      live.backgroundTurnTimer = null;
      live.lastIdleAt = DateTime.now().toUtc();
      _broadcastRuntimeState(live.sessionId);
    });
  }

  static final RegExp _kClaudeBackgroundId = RegExp(
    r'(?:Command running in background with ID:\s*|was moved to the background \(ID:\s*)([^\s.)]+)',
  );

  static String _backgroundTaskTitle(ToolCall toolCall) {
    final Object? rawInput = toolCall.rawInput;
    if (rawInput is Map) {
      final Object? description = rawInput['description'];
      if (description is String && description.trim().isNotEmpty) {
        return _collapseWhitespace(description);
      }
      final Object? command = rawInput['command'];
      if (command is String && command.trim().isNotEmpty) {
        return _collapseWhitespace(command);
      }
    }
    return _collapseWhitespace(toolCall.title);
  }

  static String _collapseWhitespace(String value) {
    final String collapsed = value.trim().replaceAll(RegExp(r'\s+'), ' ');
    return collapsed.length <= 120
        ? collapsed
        : '${collapsed.substring(0, 119)}…';
  }

  static String _toolCallText(ToolCall toolCall) {
    final StringBuffer buffer = StringBuffer();
    for (final ToolCallContent block in toolCall.content) {
      if (block is ToolCallText && block.text.isNotEmpty) {
        if (buffer.isNotEmpty) buffer.writeln();
        buffer.write(block.text);
      }
    }
    return buffer.toString();
  }

  static String? _backgroundTaskIdFromOutput(ToolCall toolCall) {
    final Object? rawOutput = toolCall.rawOutput;
    if (rawOutput is Map) {
      for (final String key in const <String>[
        'taskId',
        'task_id',
        'backgroundTaskId',
        'agentId',
        'agent_id',
        'sessionID',
      ]) {
        final Object? value = rawOutput[key];
        if (value is String && value.isNotEmpty) return value;
      }
      final Object? metadata = rawOutput['metadata'];
      if (metadata is Map) {
        final Object? sessionId = metadata['sessionID'] ?? metadata['taskId'];
        if (sessionId is String && sessionId.isNotEmpty) return sessionId;
      }
    }
    final String text = _toolCallText(toolCall);
    final RegExpMatch? match = _kClaudeBackgroundId.firstMatch(text);
    if (match != null) return match.group(1);
    return null;
  }

  static String? _stoppedTaskId(ToolCall toolCall) {
    final String lowered = toolCall.title.toLowerCase();
    if (!lowered.contains('taskstop') &&
        !lowered.contains('killshell') &&
        !lowered.contains('stop_task') &&
        !lowered.contains('stop task')) {
      return null;
    }
    final Object? rawInput = toolCall.rawInput;
    if (rawInput is Map) {
      for (final String key in const <String>[
        'task_id',
        'taskId',
        'shell_id',
        'shellId',
        'id',
      ]) {
        final Object? value = rawInput[key];
        if (value is String && value.isNotEmpty) return value;
      }
    }
    return null;
  }

  void _observeBackgroundTool(
    _LiveSession live,
    ToolCall toolCall, {
    Map<String, Object?>? meta,
  }) {
    if (meta != null) {
      final Object? cc = meta['claudeCode'];
      if (cc is Map) {
        final Object? task = cc['task'];
        if (task is Map) {
          final String? id = task['id'] as String?;
          final String? status = task['status'] as String?;
          if (id != null && id.isNotEmpty && status != null) {
            if (status == 'running') {
              live.backgroundToolTasks[id] = _backgroundTaskTitle(toolCall);
              return;
            } else if (status == 'completed' ||
                status == 'failed' ||
                status == 'killed' ||
                status == 'stopped') {
              live.backgroundToolTasks.remove(id);
              live.backgroundToolTasks.remove(toolCall.id);
              return;
            }
          }
        }
      }
    }

    final String? stoppedId = _stoppedTaskId(toolCall);
    if (stoppedId != null && toolCall.status == ToolCallStatus.completed) {
      live.backgroundToolTasks.remove(stoppedId);
      live.backgroundActivities.remove(stoppedId);
      live.backgroundActivities.remove('ante-task-$stoppedId');
      return;
    }

    final Object? rawInput = toolCall.rawInput;
    final bool inputRequestsBackground =
        rawInput is Map &&
        (rawInput['run_in_background'] == true ||
            rawInput['background'] == true);
    final String text = _toolCallText(toolCall);
    final bool outputLaunchedBackground =
        _kClaudeBackgroundId.hasMatch(text) ||
        text.startsWith('Async agent launched') ||
        text.startsWith('The subagent is working in the background');

    if (toolCall.status == ToolCallStatus.failed) {
      live.backgroundToolTasks.remove(toolCall.id);
      return;
    }

    if (inputRequestsBackground || outputLaunchedBackground) {
      final String? extractedId = _backgroundTaskIdFromOutput(toolCall);
      if (extractedId != null && extractedId != toolCall.id) {
        live.backgroundToolTasks.remove(toolCall.id);
        live.backgroundToolTasks[extractedId] = _backgroundTaskTitle(toolCall);
      } else {
        live.backgroundToolTasks[toolCall.id] = _backgroundTaskTitle(toolCall);
      }
    }
  }

  void _observeBackgroundActivity(_LiveSession live, AcpAgentActivityUpdate activity) {
    if (activity.id == _busyWaitActivityId || activity.id.contains('-step-')) {
      return;
    }
    if (activity.kind != 'subagent' &&
        activity.kind != 'task' &&
        activity.kind != 'background') {
      return;
    }
    if (activity.status == 'running') {
      live.backgroundActivities[activity.id] = activity.title;
    } else {
      live.backgroundActivities.remove(activity.id);
      if (activity.id.startsWith('ante-task-')) {
        live.backgroundToolTasks.remove(
          activity.id.substring('ante-task-'.length),
        );
      }
      live.backgroundToolTasks.remove(activity.id);
    }
  }

  /// Activity id of the busy-wait indicator; one row per live session,
  /// replaced in place by later snapshots.
  static const String _busyWaitActivityId = 'agent-busy-wait';

  /// Handles the ACP client's busy-wait report. The wait is surfaced as a
  /// provider activity so a user who messages a session mid-background-turn
  /// sees why their turn is quiet instead of an unexplained spinner (and
  /// never a session error).
  void _onBusyWaitChanged(String sessionId, bool waiting) {
    final _LiveSession? live = _live[sessionId];
    if (live == null || live.closed) return;
    if (waiting) {
      _beginBusyWait(live);
    } else {
      _endBusyWait(live);
    }
  }

  void _beginBusyWait(_LiveSession live) {
    if (live.busyWaitActive) return;
    live.busyWaitActive = true;
    _breakSyntheticContent(live);
    _emit(
      live,
      const AgentActivityEvent(
        activity: AgentActivity(
          id: _busyWaitActivityId,
          kind: 'session',
          title: "Waiting for the agent's background work to finish",
          status: AgentActivityStatus.running,
          details: <String>[
            'The agent is still processing its own work (for example a '
                'finished subagent waking it up). Your message will be '
                'delivered as soon as the agent is idle.',
          ],
        ),
      ),
    );
  }

  void _endBusyWait(_LiveSession live) {
    if (!live.busyWaitActive) return;
    live.busyWaitActive = false;
    _emit(
      live,
      const AgentActivityEvent(
        activity: AgentActivity(
          id: _busyWaitActivityId,
          kind: 'session',
          title: "The agent's background work finished",
          status: AgentActivityStatus.completed,
          details: <String>[],
        ),
      ),
    );
  }

  /// The structured provider prompt blocks for a turn. A fork's inherited
  /// transcript and copied attachments lead the first new prompt; the user's
  /// current text and attachments follow. ACP transports accept `image`,
  /// embedded `resource`, and (for file-backed uploads) `resource_link`
  /// attachment blocks. Ante flattens blocks into its
  /// text-only `UserInput` operation: text resources inline, images and other
  /// binary resources materialized to files referenced by path.
  ///
  /// ACP agents may silently drop blobs they cannot interpret (the Claude
  /// adapter keeps only images, PDFs and text), so an ACP turn links every
  /// other binary as a file. `resource_link` is the one non-text block all ACP
  /// agents must support. PDFs stay embedded for native document input.
  List<Map<String, Object?>> _promptBlocks(
    _LiveSession live,
    String text,
    List<_PreparedAttachment> attachments, {
    _ForkContext? forkContext,
  }) {
    final blocks = <Map<String, Object?>>[];

    void appendAttachments(List<_PreparedAttachment> preparedAttachments) {
      for (final prepared in preparedAttachments) {
        final data = prepared.data;
        final bool isAcpLike =
            live.client is AcpClient || live.client is FreehandClient;
        final bool linkInline =
            isAcpLike &&
            prepared.text == null &&
            !isImageMimeType(data.mimeType) &&
            (live.client is FreehandClient ||
                data.mimeType.toLowerCase() != 'application/pdf');
        final String? path =
            prepared.path ??
            (linkInline
                ? _store.writeAttachmentCopy(live.session.id, data)
                : null);
        if (path != null) {
          blocks.add(<String, Object?>{
            'type': 'resource_link',
            'uri': Uri.file(path).toString(),
            'name': data.name,
            'mimeType': data.mimeType,
            'size': data.size,
          });
          continue;
        }
        final String? attachmentText = prepared.text;
        if (attachmentText != null) {
          blocks.add(<String, Object?>{
            'type': 'resource',
            'resource': <String, Object?>{
              'uri':
                  'speeddial-attachment:///${data.id}/'
                  '${Uri.encodeComponent(data.name)}',
              'mimeType': data.mimeType,
              'text': attachmentText,
            },
          });
          continue;
        }
        if (isImageMimeType(data.mimeType)) {
          blocks.add(<String, Object?>{
            'type': 'image',
            'data': data.data,
            'mimeType': data.mimeType,
          });
          continue;
        }
        blocks.add(<String, Object?>{
          'type': 'resource',
          'resource': <String, Object?>{
            'uri':
                'speeddial-attachment:///${data.id}/'
                '${Uri.encodeComponent(data.name)}',
            'mimeType': data.mimeType,
            'blob': data.data,
          },
        });
      }
    }

    if (forkContext != null) {
      blocks.add(<String, Object?>{
        'type': 'text',
        'text': forkContext.transcript,
      });
      appendAttachments(forkContext.attachments);
    }
    if (text.isNotEmpty) {
      blocks.add(<String, Object?>{'type': 'text', 'text': text});
    }
    appendAttachments(attachments);
    return blocks;
  }

  /// Completes and clears every parked permission request for [live]. Called
  /// when a turn errors (agent death), on cancel (the agent already received
  /// the cancelled outcome), on delete, and on dispose. A stale
  /// `respondPermission` afterwards correctly reports `kErrNotFound` instead
  /// of resuming a dead turn.
  void _expirePendingPermissions(_LiveSession live, String reason) {
    for (final completer in live.pendingPermissions.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError(reason));
      }
    }
    live.pendingPermissions.clear();
  }

  ToolCallImage? _persistInlineToolImage(
    _LiveSession live,
    Map<String, Object?> block, {
    String? pathHint,
  }) {
    final String? data = block['data'] as String?;
    final String? mimeType =
        block['mimeType'] as String? ?? block['mime_type'] as String?;
    if (data == null || mimeType == null || !isImageMimeType(mimeType)) {
      return null;
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      return null;
    }
    if (bytes.isEmpty || bytes.length > kMaxAttachmentBytes) return null;
    final String? blockName = block['name'] as String?;
    return _persistToolImageBytes(
      live,
      bytes,
      mimeType: mimeType,
      name: blockName == null || blockName.isEmpty
          ? _imageName(pathHint, mimeType)
          : blockName,
      data: data,
    );
  }

  ToolCallImage _persistToolImageBytes(
    _LiveSession live,
    List<int> bytes, {
    required String name,
    required String mimeType,
    String? data,
  }) {
    final String fingerprint =
        '${mimeType.toLowerCase()}:${sha256.convert(bytes)}';
    final Map<String, Attachment> turnImages = _toolCallImages.putIfAbsent(
      live.sessionId,
      () => <String, Attachment>{},
    );
    Attachment? metadata = turnImages[fingerprint];
    if (metadata == null) {
      final AttachmentData attachment = AttachmentData(
        id: _uuid.v4(),
        name: name,
        mimeType: mimeType,
        size: bytes.length,
        data: data ?? base64Encode(bytes),
      );
      _store.insertAttachment(live.sessionId, attachment);
      metadata = Attachment(
        id: attachment.id,
        name: attachment.name,
        mimeType: attachment.mimeType,
        size: attachment.size,
      );
      turnImages[fingerprint] = metadata;
    }
    return ToolCallImage(attachment: metadata);
  }

  ToolCall _withFileImage(_LiveSession live, ToolCall toolCall) {
    if (toolCall.kind != 'read' ||
        toolCall.content.any((ToolCallContent c) => c is ToolCallImage)) {
      return toolCall;
    }
    final String? path = _toolImagePath(toolCall.rawInput, toolCall.locations);
    if (path == null) return toolCall;
    final String mimeType = mimeTypeForFileName(path);
    if (!isImageMimeType(mimeType)) return toolCall;

    final String resolvedPath = p.isAbsolute(path)
        ? p.normalize(path)
        : p.normalize(p.join(live.cwd, path));
    final File file = File(resolvedPath);
    try {
      final int size = file.lengthSync();
      if (size <= 0 || size > kMaxAttachmentBytes) return toolCall;
      final List<int> bytes = file.readAsBytesSync();
      if (bytes.isEmpty || bytes.length > kMaxAttachmentBytes) return toolCall;
      final ToolCallImage image = _persistToolImageBytes(
        live,
        bytes,
        name: p.basename(resolvedPath),
        mimeType: mimeType,
      );
      return _withToolCallContent(toolCall, <ToolCallContent>[
        ...toolCall.content,
        image,
      ]);
    } on FileSystemException {
      // The provider may report a transient path after deleting it, or the
      // daemon may not share its filesystem. Keep the ordinary tool record.
      return toolCall;
    }
  }

  static String? _toolImagePath(Object? rawInput, Iterable<String> locations) {
    if (rawInput is Map<Object?, Object?>) {
      for (final String key in const <String>[
        'path',
        'file_path',
        'filepath',
        'image_path',
      ]) {
        final Object? value = rawInput[key];
        if (value is String && value.isNotEmpty) return value;
      }
    }
    for (final String path in locations) {
      if (path.isNotEmpty) return path;
    }
    return null;
  }

  static String _imageName(String? path, String mimeType) {
    if (path != null && path.isNotEmpty) return p.basename(path);
    final String subtype = mimeType.split('/').last.split('+').first;
    return subtype.isEmpty ? 'image' : 'image.$subtype';
  }

  static ToolCall _withToolCallContent(
    ToolCall toolCall,
    List<ToolCallContent> content,
  ) => ToolCall(
    id: toolCall.id,
    title: toolCall.title,
    kind: toolCall.kind,
    status: toolCall.status,
    content: content,
    locations: toolCall.locations,
    rawInput: toolCall.rawInput,
    rawOutput: toolCall.rawOutput,
  );

  static ToolCall _withPriorToolImages(ToolCall toolCall, ToolCall? prior) {
    if (prior == null ||
        toolCall.content.any((ToolCallContent c) => c is ToolCallImage)) {
      return toolCall;
    }
    final List<ToolCallImage> images = prior.content
        .whereType<ToolCallImage>()
        .toList(growable: false);
    return images.isEmpty
        ? toolCall
        : _withToolCallContent(toolCall, <ToolCallContent>[
            ...toolCall.content,
            ...images,
          ]);
  }

  SessionEvent? _mapUpdate(_LiveSession live, AcpSessionUpdate update) {
    final sessionId = live.sessionId;
    switch (update) {
      case final AcpAgentMessageChunk chunk:
        return AgentMessageChunkEvent(
          text: chunk.text,
          messageId: _contentId(live, chunk.messageId, thought: false),
        );
      case final AcpAgentThoughtChunk chunk:
        return AgentThoughtChunkEvent(
          text: chunk.text,
          messageId: _contentId(live, chunk.messageId, thought: true),
        );
      case AcpUserMessageChunk():
        return null; // Echo of the user's own text; not persisted.
      case final AcpToolCall toolCall:
        _breakSyntheticContent(live);
        final AcpToolCallData data = toolCall.toolCall;
        final String? pathHint = _toolImagePath(
          data.rawInput,
          data.locations.map((AcpToolCallLocation location) => location.path),
        );
        final ToolCall mapped = _withFileImage(
          live,
          toolCallFromAcp(
            data,
            cwd: live.cwd,
            mapImage: (Map<String, Object?> block) =>
                _persistInlineToolImage(live, block, pathHint: pathHint),
          ),
        );
        _toolCalls.putIfAbsent(
          sessionId,
          () => <String, ToolCall>{},
        )[mapped.id] = mapped;
        _observeWorktree(live, mapped);
        _observePullRequest(live, mapped);
        _observeBackgroundTool(live, mapped, meta: toolCall.meta);
        return ToolCallEvent(toolCall: boundInitialToolCallForEmit(mapped));
      case final AcpToolCallUpdate toolCallUpdate:
        final toolCallId = toolCallUpdate.toolCallId;
        final prior = _toolCalls[sessionId]?[toolCallId];
        if (prior == null) _breakSyntheticContent(live);
        final Map<String, Object?> fields = toolCallUpdate.fields;
        final Object? rawInput = fields.containsKey('rawInput')
            ? fields['rawInput']
            : prior?.rawInput;
        final String? pathHint = _toolImagePath(
          rawInput,
          prior?.locations ?? const <String>[],
        );
        ToolCallImage? mapImage(Map<String, Object?> block) =>
            _persistInlineToolImage(live, block, pathHint: pathHint);
        final ToolCall mapped = prior == null
            ? toolCallFromAcpUpdate(
                toolCallId,
                fields,
                cwd: live.cwd,
                mapImage: mapImage,
              )
            : mergeToolCallUpdate(
                prior,
                toolCallUpdate,
                cwd: live.cwd,
                mapImage: mapImage,
              );
        final ToolCall merged = _withFileImage(
          live,
          _withPriorToolImages(mapped, prior),
        );
        _toolCalls.putIfAbsent(
          sessionId,
          () => <String, ToolCall>{},
        )[toolCallId] = merged;
        // Persisted/broadcast progress is metadata-only. The in-memory state
        // stays complete so the terminal event can carry a bounded preview.
        _observeWorktree(live, merged);
        _observePullRequest(live, merged);
        _observeBackgroundTool(live, merged, meta: toolCallUpdate.meta);
        return ToolCallEvent(toolCall: trimToolCallUpdateForEmit(merged));
      case final AcpPlan plan:
        _breakSyntheticContent(live);
        return planEventFromAcp(plan);
      case final AcpUsageUpdate usage:
        return usageEventFromAcp(usage);
      case final AcpAgentActivityUpdate activity:
        if (live.activityIds.add(activity.id)) {
          _breakSyntheticContent(live);
        }
        _observeBackgroundActivity(live, activity);
        return AgentActivityEvent(
          activity: AgentActivity(
            id: activity.id,
            kind: activity.kind,
            title: activity.title,
            status: AgentActivityStatus.parse(activity.status),
            details: activity.details,
          ),
        );
      case AcpAvailableCommandsUpdate():
      case AcpCurrentModeUpdate():
        return null; // Not part of the protocol event stream.
    }
  }

  String _contentId(
    _LiveSession live,
    String? providerId, {
    required bool thought,
  }) {
    if (thought) {
      live.syntheticMessageId = null;
    } else {
      live.syntheticThoughtId = null;
    }
    if (providerId != null && providerId.isNotEmpty) return providerId;
    if (thought) {
      return live.syntheticThoughtId ??= 'thought-${_uuid.v4()}';
    }
    return live.syntheticMessageId ??= 'message-${_uuid.v4()}';
  }

  static void _breakSyntheticContent(_LiveSession live) {
    live.syntheticMessageId = null;
    live.syntheticThoughtId = null;
  }

  Future<String> _onPermissionRequest(
    String sessionId,
    String? toolCallId,
    String title,
    List<PermissionOptionData> options, {
    List<UserQuestion> questions = const <UserQuestion>[],
    Future<void>? expired,
  }) async {
    final live = _live[sessionId];
    if (live == null) {
      throw StateError('Permission request for unknown session: $sessionId');
    }
    final requestId = _uuid.v4();
    final mapped = permissionOptionsFromAcp(options);
    _breakSyntheticContent(live);
    // A native yolo harness should not ask, but keep a provider-neutral
    // fallback for custom ACP agents and unexpected provider requests. The
    // first allow_always option wins, then the first allow_once. The
    // request/resolved events are still emitted back-to-back so the transcript
    // records fallback approvals. A request with no allow option still parks.
    if (live.session.yolo && questions.isEmpty) {
      PermissionOption? allow;
      for (final option in mapped) {
        if (option.kind == PermissionKind.allowAlways) {
          allow = option;
          break;
        }
        if (option.kind == PermissionKind.allowOnce && allow == null) {
          allow = option;
        }
      }
      if (allow != null) {
        _emit(
          live,
          PermissionRequestEvent(
            request: PermissionRequest(
              requestId: requestId,
              toolCallId: toolCallId,
              title: title,
              options: mapped,
              questions: questions,
            ),
          ),
        );
        _emit(
          live,
          PermissionResolvedEvent(
            requestId: requestId,
            optionId: allow.optionId,
          ),
        );
        return allow.optionId;
      }
    }
    final completer = Completer<String>();
    live.pendingPermissions[requestId] = completer;
    if (questions.isNotEmpty) live.pendingQuestions[requestId] = questions;
    final PermissionRequest permissionRequest = PermissionRequest(
      requestId: requestId,
      toolCallId: toolCallId,
      title: title,
      options: mapped,
      questions: questions,
    );
    _emit(live, PermissionRequestEvent(request: permissionRequest));
    _setStatus(live, SessionStatus.waitingPermission);
    _notifyPermissionRequest(live.session, permissionRequest);
    final String optionId;
    try {
      optionId = await (expired == null
          ? completer.future
          : Future.any<String>([
              completer.future,
              expired.then((_) => 'expired'),
            ]));
    } on Object {
      if (questions.isNotEmpty) {
        _emit(
          live,
          PermissionResolvedEvent(requestId: requestId, optionId: 'expired'),
        );
      }
      rethrow;
    } finally {
      live.pendingPermissions.remove(requestId);
      live.pendingQuestions.remove(requestId);
    }
    _emit(
      live,
      PermissionResolvedEvent(
        requestId: requestId,
        optionId: questions.isEmpty || optionId == 'expired'
            ? optionId
            : (optionId == jsonEncode('Dismissed') ? 'dismiss' : 'answer'),
      ),
    );
    if (live.session.status == SessionStatus.waitingPermission &&
        live.pendingPermissions.isEmpty) {
      _setStatus(live, SessionStatus.running);
    }
    return optionId;
  }

  // -------------------------------------------------------------------------
  // fs/read+write delegation (sandboxed to the session cwd)
  // -------------------------------------------------------------------------

  Future<String> _readTextFile(String sessionId, String path) async {
    await _live[sessionId]?.worktreeUpdates;
    final file = _resolveInCwd(sessionId, path);
    return file.readAsString();
  }

  Future<void> _writeTextFile(
    String sessionId,
    String path,
    String content,
  ) async {
    await _live[sessionId]?.worktreeUpdates;
    final file = _resolveInCwd(sessionId, path);
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  /// The symlink-resolved real path of [path], or of its deepest existing
  /// ancestor when [path] itself does not exist yet.
  String _realPathOfDeepestExisting(String path) {
    var current = p.normalize(p.absolute(path));
    while (true) {
      try {
        return File(current).resolveSymbolicLinksSync();
      } on FileSystemException {
        final parent = p.dirname(current);
        if (parent == current) rethrow; // Reached the filesystem root.
        current = parent;
      }
    }
  }

  /// Turns a session title into a git-branch-safe slug (`[a-z0-9-]`, max 32
  /// chars); null when nothing usable remains.
  static String? _branchSlug(String? title) {
    if (title == null) return null;
    final slug = title
        .toLowerCase()
        .replaceAll(RegExp('[^a-z0-9]+'), '-')
        .replaceAll(RegExp('-{2,}'), '-')
        .replaceAll(RegExp('^-+|-+\$'), '');
    if (slug.isEmpty) return null;
    if (slug.length <= 32) return slug;
    // Truncation may cut mid-word and leave a dangling '-'.
    return slug.substring(0, 32).replaceAll(RegExp('-+\$'), '');
  }

  /// Derives an auto-title from a user message: its first line,
  /// whitespace-collapsed, capped at 60 characters (the pre-overhaul
  /// new-session sheet behavior). Empty when the message carries no text
  /// (e.g. attachments only).
  static String _titleFromMessage(String text) {
    final String firstLine = text
        .split('\n')
        .first
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ');
    if (_jwtTitle.hasMatch(firstLine)) return '';
    return firstLine.length <= 60
        ? firstLine
        : '${firstLine.substring(0, 60)}…';
  }

  static final RegExp _jwtTitle = RegExp(
    r'^(?:Bearer\s+)?[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}$',
    caseSensitive: false,
  );

  /// Resolves [requested] against the session cwd and rejects anything that
  /// escapes it (the thrown error becomes a JSON-RPC error response to the
  /// agent). Symlink escapes are not guarded; that is a follow-up concern.
  File _resolveInCwd(String sessionId, String requested) {
    final live = _live[sessionId];
    if (live == null) {
      throw StateError('Unknown session: $sessionId');
    }
    final cwdNorm = p.normalize(p.absolute(live.cwd));
    final candidate = p.isAbsolute(requested)
        ? p.normalize(requested)
        : p.normalize(p.join(cwdNorm, requested));
    final prefix = cwdNorm.endsWith(p.separator)
        ? cwdNorm
        : '$cwdNorm${p.separator}';
    if (candidate == cwdNorm || candidate.startsWith(prefix)) {
      return File(candidate);
    }
    throw const FormatException('Path escapes the session working directory');
  }

  // -------------------------------------------------------------------------
  // Metadata / persistence helpers
  // -------------------------------------------------------------------------

  /// Overlays live runtime process state (`asleep`, `canSleep`, `waking`,
  /// `backgroundTasks`) onto a persisted [Session].
  Session decorateSession(Session session) {
    final _LiveSession? live = _live[session.id];
    final bool hasLive = live != null && !live.closed && !live.client.isClosed;
    final bool waking = _resuming.containsKey(session.id);
    final bool resumable =
        _store.providerSessionIdOf(session.id) != null ||
        _store.forkContextSeqOf(session.id) != null;
    final bool asleep =
        !hasLive &&
        !waking &&
        !session.preparing &&
        session.status != SessionStatus.closed &&
        resumable;
    final bool canSleep =
        hasLive &&
        live.canLoadSession &&
        !waking &&
        !session.preparing &&
        !session.archived &&
        live.turn == null &&
        !live.maintaining &&
        live.pendingPermissions.isEmpty &&
        session.status != SessionStatus.running &&
        session.status != SessionStatus.waitingPermission &&
        session.status != SessionStatus.closed;
    final List<String> backgroundTasks = hasLive
        ? live.activeBackgroundTaskTitles()
        : const <String>[];
    final DateTime? runtimeUpdatedAt = _runtimeUpdatedAt[session.id];
    final DateTime updatedAt =
        runtimeUpdatedAt != null && runtimeUpdatedAt.isAfter(session.updatedAt)
        ? runtimeUpdatedAt
        : session.updatedAt;
    return Session(
      id: session.id,
      projectId: session.projectId,
      providerId: session.providerId,
      title: session.title,
      status: session.status,
      model: session.model,
      models: session.models,
      cwd: session.cwd,
      baseBranch: session.baseBranch,
      thinkingLevel: session.thinkingLevel,
      thinkingLevels: session.thinkingLevels,
      sandboxMode: session.sandboxMode,
      yolo: session.yolo,
      shortPrompt: session.shortPrompt,
      preparing: session.preparing,
      preparationStep: session.preparationStep,
      completionRevision: session.completionRevision,
      done: session.done,
      asleep: asleep,
      canSleep: canSleep,
      waking: waking,
      backgroundTasks: backgroundTasks,
      createdByBuddyId: session.createdByBuddyId,
      createdByBuddyName: session.createdByBuddyName,
      pinned: session.pinned,
      archived: session.archived,
      createdAt: session.createdAt,
      lastActivityAt: session.lastActivityAt,
      updatedAt: updatedAt,
    );
  }

  /// Decorates a list of persisted sessions with live runtime state.
  List<Session> decorateSessions(List<Session> sessions) =>
      sessions.map(decorateSession).toList(growable: false);

  void _broadcastRuntimeState(String sessionId) {
    final Session? stored = _store.getSession(sessionId);
    if (stored == null) return;
    final DateTime now = DateTime.now().toUtc();
    final DateTime? previous = _runtimeUpdatedAt[sessionId];
    final DateTime bumped =
        previous != null && !now.isAfter(previous)
        ? previous.add(const Duration(microseconds: 1))
        : !now.isAfter(stored.updatedAt)
        ? stored.updatedAt.add(const Duration(microseconds: 1))
        : now;
    _runtimeUpdatedAt[sessionId] = bumped;
    if (!_sessionChangesController.isClosed) {
      _sessionChangesController.add(decorateSession(stored));
    }
  }

  Future<Session> _updateSession(
    String sessionId,
    Session Function(Session current) transform,
  ) async {
    if (_clearingArchive) {
      throw DaemonError(kErrConflict, 'Archive cleanup in progress');
    }
    final session = _store.getSession(sessionId);
    if (session == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    final updated = transform(session);
    _persistSession(updated);
    return decorateSession(updated);
  }

  void _persistSession(Session updated) {
    _store.updateSession(updated);
    final live = _live[updated.id];
    if (live != null) live.session = updated;
    if (!_sessionChangesController.isClosed) {
      _sessionChangesController.add(decorateSession(updated));
    }
  }

  /// Persists [event] under the next sequence number and broadcasts it as a
  /// (sessionId, seq, event) tuple. Fully synchronous: store access and
  /// stream delivery cannot interleave.
  void _emit(_LiveSession live, SessionEvent event) {
    if (event is AgentMessageChunkEvent) live.finalReply?.add(event);
    _emitForSession(live.sessionId, event);
  }

  void _emitForSession(String sessionId, SessionEvent event) {
    final live = _live[sessionId];
    if (live != null) {
      if (event is AgentMessageChunkEvent) live.agentResponded = true;
      if (event is AgentThoughtChunkEvent ||
          event is ToolCallEvent ||
          event is PermissionRequestEvent ||
          event is PlanEvent ||
          event is ImageEvent ||
          event is ExplainerEvent ||
          event is BrowserAttentionEvent) {
        live.agentResponded = true;
        live.agentWorked = true;
      }
    }
    final int seq = _store.nextSeq(sessionId);
    final SessionEvent persisted = _store.appendEvent(sessionId, seq, event);
    if (!_eventsController.isClosed) {
      _eventsController.add((sessionId: sessionId, seq: seq, event: persisted));
    }
  }

  void _setStatus(
    _LiveSession live,
    SessionStatus status, {
    bool activity = false,
    bool completed = false,
  }) {
    final updated = _withStatus(
      live.session,
      status,
      activity: activity,
      completed: completed,
    );
    live.session = updated;
    _store.updateSession(updated);
    if (!_sessionChangesController.isClosed) {
      _sessionChangesController.add(decorateSession(updated));
    }
  }

  /// Synchronous title update mirroring [_setStatus]. The auto-title in
  /// [_runTurn] must not introduce an await between the userMessage emit
  /// and the agent prompt — a cancel racing the send would otherwise reach
  /// the agent before its own prompt.
  void _setTitle(_LiveSession live, String title) {
    final updated = _withTitle(live.session, title);
    live.session = updated;
    _store.updateSession(updated);
    if (!_sessionChangesController.isClosed) {
      _sessionChangesController.add(decorateSession(updated));
    }
  }

  Session _withStatus(
    Session session,
    SessionStatus status, {
    bool activity = false,
    bool completed = false,
  }) {
    final DateTime now = DateTime.now().toUtc();
    return Session(
      id: session.id,
      projectId: session.projectId,
      providerId: session.providerId,
      title: session.title,
      status: status,
      model: session.model,
      models: session.models,
      cwd: session.cwd,
      baseBranch: session.baseBranch,
      thinkingLevel: session.thinkingLevel,
      thinkingLevels: session.thinkingLevels,
      sandboxMode: session.sandboxMode,
      yolo: session.yolo,
      shortPrompt: session.shortPrompt,
      preparing: session.preparing,
      preparationStep: session.preparationStep,
      completionRevision: completed
          ? session.completionRevision + 1
          : session.completionRevision,
      done: completed ? true : (status == SessionStatus.idle && session.done),
      createdByBuddyId: session.createdByBuddyId,
      createdByBuddyName: session.createdByBuddyName,
      archived: session.archived,
      pinned: session.pinned,
      createdAt: session.createdAt,
      lastActivityAt: activity ? now : session.lastActivityAt,
      updatedAt: now,
    );
  }

  Session _withWorkingDirectory(
    Session session,
    String cwd,
    String? baseBranch,
  ) => Session(
    id: session.id,
    projectId: session.projectId,
    providerId: session.providerId,
    title: session.title,
    status: session.status,
    model: session.model,
    models: session.models,
    cwd: cwd,
    baseBranch: baseBranch,
    thinkingLevel: session.thinkingLevel,
    thinkingLevels: session.thinkingLevels,
    sandboxMode: session.sandboxMode,
    yolo: session.yolo,
    shortPrompt: session.shortPrompt,
    preparing: session.preparing,
    preparationStep: session.preparationStep,
    completionRevision: session.completionRevision,
    done: session.done,
    createdByBuddyId: session.createdByBuddyId,
    createdByBuddyName: session.createdByBuddyName,
    archived: session.archived,
    pinned: session.pinned,
    createdAt: session.createdAt,
    lastActivityAt: session.lastActivityAt,
    updatedAt: DateTime.now().toUtc(),
  );

  Session _withPinned(Session session, bool pinned) => Session(
    id: session.id,
    projectId: session.projectId,
    providerId: session.providerId,
    title: session.title,
    status: session.status,
    model: session.model,
    models: session.models,
    cwd: session.cwd,
    baseBranch: session.baseBranch,
    thinkingLevel: session.thinkingLevel,
    thinkingLevels: session.thinkingLevels,
    sandboxMode: session.sandboxMode,
    yolo: session.yolo,
    shortPrompt: session.shortPrompt,
    preparing: session.preparing,
    preparationStep: session.preparationStep,
    completionRevision: session.completionRevision,
    done: session.done,
    createdByBuddyId: session.createdByBuddyId,
    createdByBuddyName: session.createdByBuddyName,
    archived: session.archived,
    pinned: pinned,
    createdAt: session.createdAt,
    lastActivityAt: session.pinned && !pinned
        ? DateTime.now().toUtc()
        : session.lastActivityAt,
    updatedAt: DateTime.now().toUtc(),
  );

  Session _withTitle(Session session, String title) => Session(
    id: session.id,
    projectId: session.projectId,
    providerId: session.providerId,
    title: title,
    status: session.status,
    model: session.model,
    models: session.models,
    cwd: session.cwd,
    baseBranch: session.baseBranch,
    thinkingLevel: session.thinkingLevel,
    thinkingLevels: session.thinkingLevels,
    sandboxMode: session.sandboxMode,
    yolo: session.yolo,
    shortPrompt: session.shortPrompt,
    preparing: session.preparing,
    preparationStep: session.preparationStep,
    completionRevision: session.completionRevision,
    done: session.done,
    createdByBuddyId: session.createdByBuddyId,
    createdByBuddyName: session.createdByBuddyName,
    archived: session.archived,
    pinned: session.pinned,
    createdAt: session.createdAt,
    lastActivityAt: session.lastActivityAt,
    updatedAt: DateTime.now().toUtc(),
  );

  Session _withArchived(Session session, bool archived) => Session(
    id: session.id,
    projectId: session.projectId,
    providerId: session.providerId,
    title: session.title,
    status: session.status,
    model: session.model,
    models: session.models,
    cwd: session.cwd,
    baseBranch: session.baseBranch,
    thinkingLevel: session.thinkingLevel,
    thinkingLevels: session.thinkingLevels,
    sandboxMode: session.sandboxMode,
    yolo: session.yolo,
    shortPrompt: session.shortPrompt,
    preparing: session.preparing,
    preparationStep: session.preparationStep,
    completionRevision: session.completionRevision,
    done: archived ? false : session.done,
    createdByBuddyId: session.createdByBuddyId,
    createdByBuddyName: session.createdByBuddyName,
    archived: archived,
    pinned: session.pinned,
    createdAt: session.createdAt,
    lastActivityAt: session.archived && !archived
        ? DateTime.now().toUtc()
        : session.lastActivityAt,
    updatedAt: DateTime.now().toUtc(),
  );

  Session _withModel(Session session, String model) => Session(
    id: session.id,
    projectId: session.projectId,
    providerId: session.providerId,
    title: session.title,
    status: session.status,
    model: model,
    models: session.models,
    cwd: session.cwd,
    baseBranch: session.baseBranch,
    thinkingLevel: session.thinkingLevel,
    thinkingLevels: session.thinkingLevels,
    sandboxMode: session.sandboxMode,
    yolo: session.yolo,
    shortPrompt: session.shortPrompt,
    preparing: session.preparing,
    preparationStep: session.preparationStep,
    completionRevision: session.completionRevision,
    done: session.done,
    createdByBuddyId: session.createdByBuddyId,
    createdByBuddyName: session.createdByBuddyName,
    archived: session.archived,
    pinned: session.pinned,
    createdAt: session.createdAt,
    lastActivityAt: session.lastActivityAt,
    updatedAt: DateTime.now().toUtc(),
  );

  Session _withThinking(Session session, String? level, List<String> levels) =>
      Session(
        id: session.id,
        projectId: session.projectId,
        providerId: session.providerId,
        title: session.title,
        status: session.status,
        model: session.model,
        models: session.models,
        cwd: session.cwd,
        baseBranch: session.baseBranch,
        thinkingLevel: level,
        thinkingLevels: levels,
        sandboxMode: session.sandboxMode,
        yolo: session.yolo,
        shortPrompt: session.shortPrompt,
        preparing: session.preparing,
        preparationStep: session.preparationStep,
        completionRevision: session.completionRevision,
        done: session.done,
        createdByBuddyId: session.createdByBuddyId,
        createdByBuddyName: session.createdByBuddyName,
        archived: session.archived,
        pinned: session.pinned,
        createdAt: session.createdAt,
        lastActivityAt: session.lastActivityAt,
        updatedAt: DateTime.now().toUtc(),
      );

  /// Copies [session] adopting [snapshot]'s model/thinking state wholesale:
  /// a `session/set_config_option` response is authoritative for ALL
  /// config-backed fields (a model switch may carry new thinking levels).
  Session _withConfigOptions(
    Session session,
    _ConfigSnapshot snapshot, {
    bool? preparing,
    SessionStatus? status,
  }) => Session(
    id: session.id,
    projectId: session.projectId,
    providerId: session.providerId,
    title: session.title,
    status: status ?? session.status,
    model: snapshot.model,
    models: snapshot.models,
    cwd: session.cwd,
    baseBranch: session.baseBranch,
    thinkingLevel: snapshot.thinkingLevel,
    thinkingLevels: snapshot.thinkingLevels,
    sandboxMode: session.sandboxMode,
    yolo: session.yolo,
    shortPrompt: session.shortPrompt,
    preparing: preparing ?? session.preparing,
    preparationStep: preparing == false ? null : session.preparationStep,
    completionRevision: session.completionRevision,
    done: session.done,
    createdByBuddyId: session.createdByBuddyId,
    createdByBuddyName: session.createdByBuddyName,
    archived: session.archived,
    pinned: session.pinned,
    createdAt: session.createdAt,
    lastActivityAt: session.lastActivityAt,
    updatedAt: DateTime.now().toUtc(),
  );

  Session _withDone(Session session, bool done) => Session(
    id: session.id,
    projectId: session.projectId,
    providerId: session.providerId,
    title: session.title,
    status: session.status,
    model: session.model,
    models: session.models,
    cwd: session.cwd,
    baseBranch: session.baseBranch,
    thinkingLevel: session.thinkingLevel,
    thinkingLevels: session.thinkingLevels,
    sandboxMode: session.sandboxMode,
    yolo: session.yolo,
    shortPrompt: session.shortPrompt,
    preparing: session.preparing,
    preparationStep: session.preparationStep,
    completionRevision: session.completionRevision,
    done: done,
    createdByBuddyId: session.createdByBuddyId,
    createdByBuddyName: session.createdByBuddyName,
    archived: session.archived,
    pinned: session.pinned,
    createdAt: session.createdAt,
    lastActivityAt: session.lastActivityAt,
    updatedAt: DateTime.now().toUtc(),
  );

  /// The thinking-level config option among [options], per the protocol
  /// contract: the first select-type option whose category is
  /// `thought_level`, else the first whose id is `thinking`, else null for
  /// unsupported providers. Only select-type options with a non-empty
  /// options list count. [current] is the option's currentValue (null when
  /// empty); [levels] are the option values in order.
  static ({String configId, String? current, List<String> levels})?
  _thinkingOptionOf(List<AcpConfigOption> options) {
    AcpConfigOption? thinking;
    for (final option in options) {
      if (option.type == 'select' &&
          option.options.isNotEmpty &&
          option.category == 'thought_level') {
        thinking = option;
        break;
      }
    }
    if (thinking == null) {
      for (final option in options) {
        if (option.type == 'select' &&
            option.options.isNotEmpty &&
            option.id == 'thinking') {
          thinking = option;
          break;
        }
      }
    }
    if (thinking == null) return null;
    return (
      configId: thinking.id,
      current: thinking.currentValue.isEmpty ? null : thinking.currentValue,
      levels: <String>[for (final value in thinking.options) value.value],
    );
  }

  /// The model config option among [options], per the protocol contract:
  /// the first select-type option whose category is `model`, else the first
  /// whose id is `model`, else null for providers that advertise none. Only
  /// select-type options with a non-empty options list count. [current] is
  /// the option's currentValue (null when empty); [levels] are the option
  /// values in order.
  static ({String configId, String? current, List<String> levels})?
  _modelOptionOf(List<AcpConfigOption> options) {
    AcpConfigOption? model;
    for (final option in options) {
      if (option.type == 'select' &&
          option.options.isNotEmpty &&
          option.category == 'model') {
        model = option;
        break;
      }
    }
    if (model == null) {
      for (final option in options) {
        if (option.type == 'select' &&
            option.options.isNotEmpty &&
            option.id == 'model') {
          model = option;
          break;
        }
      }
    }
    if (model == null) return null;
    return (
      configId: model.id,
      current: model.currentValue.isEmpty ? null : model.currentValue,
      levels: <String>[for (final value in model.options) value.value],
    );
  }

  static bool _sameStringLists(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Maps [options] to the config-backed session fields: the model and
  /// thinking current values plus their advertised option lists.
  static _ConfigSnapshot _configSnapshotOf(List<AcpConfigOption> options) {
    final model = _modelOptionOf(options);
    final thinking = _thinkingOptionOf(options);
    return (
      model: model?.current,
      models: model?.levels ?? const <String>[],
      thinkingLevel: thinking?.current,
      thinkingLevels: thinking?.levels ?? const <String>[],
    );
  }
}
