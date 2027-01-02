/// Multi-Buddy proactive orchestration engine.
///
/// Manages N independent Buddies per daemon, each backed by its own isolated
/// `<buddiesPath>/<id>/buddy.db` SQLite file while keeping daemon-enforced
/// configuration and watcher-script approval hashes in `speeddial.db`.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:uuid/uuid.dart';

import '../acp/acp_client.dart';
import '../acp/acp_types.dart';
import '../agents/agent_client.dart';
import '../ante/ante_client.dart';
import '../codex/codex_client.dart';
import '../engine/event_mapper.dart';
import '../freehand/freehand_client.dart';
import '../providers/provider_registry.dart';
import '../store/daemon_store.dart';
import '../store/upload_store.dart';
import 'buddy_prompt.dart';
import 'buddy_reflection.dart';
import 'buddy_store.dart';
import 'buddy_voice.dart';
import 'watcher_runner.dart';

const int _kErrInvalidParams = -32602;
const int _kMaxHeartbeatBackoffHours = 4;

/// Default silence window after a proactive Buddy turn emits a real
/// non-`NO_REPLY` message (with no subsequent tool call or thought) before
/// assuming the harness is wedged on a dangling background task, recovering
/// that reply, and recycling the live client.
const Duration kDefaultBuddyPostReplyStallTimeout = Duration(minutes: 2);

/// Default inactivity window (zero transport updates of any kind) before a
/// proactive Buddy turn is considered hung, cancelled, and recycled so it
/// cannot block heartbeats, watchers, or user messages indefinitely.
const Duration kDefaultBuddyProactiveInactivityTimeout = Duration(minutes: 10);

/// Grace period after sending `session/cancel` to a stalled proactive turn
/// before force-disposing the live client.
const Duration kDefaultBuddyStallCancelGrace = Duration(seconds: 3);

/// Grace period after user-initiated `cancel()` before force-disposing a
/// wedged live client that ignores `session/cancel`.
const Duration kDefaultBuddyCancelForceDisposeTimeout = Duration(seconds: 5);

/// Prefix used to identify Buddy sessions on the internal MCP bridge.
const String kBuddyMcpSessionPrefix = 'buddy:';

/// Custom agent spawner signature (injectable in tests).
typedef BuddyAgentSpawner = AgentClient Function({
  required ProviderSpec spec,
  required String cwd,
  required Map<String, String>? environment,
  required String? systemPromptAppend,
  required AgentPermissionHandler requestPermission,
  required AgentQuestionHandler requestQuestions,
  required AcpReadTextFileHandler readTextFile,
  required AcpWriteTextFileHandler writeTextFile,
});

/// Callback returning MCP server descriptors (typically the built-in
/// `speeddial` bridge — loopback HTTP when [supportsHttp] is true, stdio
/// otherwise) for a Buddy's provider session.
typedef BuddyMcpServersProvider = List<Map<String, Object?>> Function(
  Buddy buddy, {
  bool supportsHttp,
});

/// Prepared attachment ready to convert into provider prompt blocks.
class _PreparedBuddyAttachment {
  const _PreparedBuddyAttachment({
    required this.blob,
    required this.text,
    this.path,
  });

  final BuddyAttachmentBlob blob;
  final String? text;
  final String? path;
}

/// Queued user turn waiting for the active Buddy turn to finish.
class _PendingUserTurn {
  _PendingUserTurn({
    required this.text,
    required this.messageId,
    required this.attachments,
    required this.preparedAttachments,
  });

  final String text;
  final int messageId;
  final List<Attachment> attachments;
  final List<_PreparedBuddyAttachment> preparedAttachments;
}

class _ActiveVoiceCall {
  _ActiveVoiceCall({
    required this.callId,
    required this.buddyId,
    required this.interactionId,
    required this.model,
    required this.voice,
    required this.startedAt,
    required this.lastActivityAt,
    required this.systemInstruction,
    required this.tools,
    this.mcpHandle,
  });

  final String callId;
  final String buddyId;
  String interactionId;
  final String model;
  final String voice;
  final DateTime startedAt;
  DateTime lastActivityAt;
  final String systemInstruction;
  final List<Map<String, Object?>> tools;
  final BuddyVoiceMcpHandle? mcpHandle;
  final List<BuddyVoiceTranscriptSegment> segments =
      <BuddyVoiceTranscriptSegment>[];
  int toolCallCount = 0;
  bool ending = false;
}

class _BuddyRuntime {
  _BuddyRuntime({required this.id, required this.store});

  final String id;
  final BuddyStore store;

  AgentClient? client;
  String? providerSessionId;
  StreamSubscription<AcpSessionUpdate>? updatesSub;
  DateTime? activeSessionStartedAt;
  DateTime? lastTurnAt;
  String? sessionConfigFingerprint;
  int sessionTurnCount = 0;
  int sessionContextTokens = 0;
  int? sessionContextLimit;
  bool nativeSystemPromptUsed = false;

  BuddyStatus status = BuddyStatus.idle;
  String? lastError;
  int consecutiveHeartbeatErrors = 0;
  DateTime? nextHeartbeatAt;
  Timer? heartbeatTimer;
  Timer? idleDisposeTimer;

  bool running = false;
  bool activeCallStarting = false;
  _ActiveVoiceCall? activeCall;
  bool cancelling = false;
  bool mcpReloadPending = false;
  String? activeTurnId;
  BuddyTurnSource? activeTurnSource;
  String? activeTurnLabel;
  DateTime? activeTurnStartedAt;
  bool activeTurnSpoke = false;
  Timer? cancelForceDisposeTimer;
  void Function()? abortActivePrompt;
  int lastObservedDataVersion = 0;

  final Queue<_PendingUserTurn> pendingUserTurns = Queue<_PendingUserTurn>();
  final List<SubSessionFinishedEvent> pendingSubSessions =
      <SubSessionFinishedEvent>[];
  final List<FiredWatcherEvent> pendingWatchers = <FiredWatcherEvent>[];
  bool pendingHeartbeat = false;
  BuddyRedundancyReport? pendingReflection;

  /// Active tool-call snapshots for merging `tool_call_update` deltas.
  final Map<String, ToolCall> toolCalls = <String, ToolCall>{};
}

/// Orchestrates all Buddies belonging to one SpeedDial daemon.
class BuddyEngine {
  BuddyEngine({
    required DaemonStore store,
    required ProviderRegistry providers,
    DateTime Function()? now,
    WatcherScriptExecutor? watcherExecutor,
    BuddyAgentSpawner? agentSpawner,
    Duration watcherPollInterval = const Duration(seconds: 15),
    Duration reflectionCooldown = kDefaultReflectionCooldown,
    Duration reflectionNoopCooldown = kDefaultReflectionNoopCooldown,
    int reflectionHeavyToolThreshold = kDefaultReflectionHeavyToolThreshold,
    GeminiLiveInteractionsClient? voiceClient,
    Map<String, String>? voiceProcessEnvironment,
    Duration voiceOrphanTimeout = kDefaultVoiceOrphanTimeout,
    Duration postReplyStallTimeout = kDefaultBuddyPostReplyStallTimeout,
    Duration proactiveInactivityTimeout =
        kDefaultBuddyProactiveInactivityTimeout,
    Duration stallCancelGrace = kDefaultBuddyStallCancelGrace,
    Duration cancelForceDisposeTimeout =
        kDefaultBuddyCancelForceDisposeTimeout,
    this.uploads,
    this.mcpServersForBuddy,
    this.voiceMcpFactory,
    this.onBuddyCreated,
    this.onBuddyUpdated,
    this.onBuddyRemoved,
    this.onBuddyEvent,
    this.onBuddyMemosUpdated,
    this.onBuddyWatchersUpdated,
    this.onProactiveReply,
    this.onReply,
    this.onTurnError,
    this.onIdleChanged,
  }) : _store = store, // ignore: prefer_initializing_formals — public API name
       _providers = providers, // ignore: prefer_initializing_formals — public API name
       _now = now ?? DateTime.now,
       _watcherExecutor = watcherExecutor ?? runWatcherScript,
       _agentSpawner = agentSpawner, // ignore: prefer_initializing_formals — public API name
       _watcherPollInterval = watcherPollInterval, // ignore: prefer_initializing_formals — public API name
       _reflectionCooldown = reflectionCooldown, // ignore: prefer_initializing_formals — public API name
       _reflectionNoopCooldown = reflectionNoopCooldown, // ignore: prefer_initializing_formals — public API name
       _reflectionHeavyToolThreshold = reflectionHeavyToolThreshold, // ignore: prefer_initializing_formals — public API name
       _voiceClient = voiceClient ?? GeminiLiveInteractionsClient(),
       // ignore: prefer_initializing_formals
       _voiceProcessEnvironment = voiceProcessEnvironment,
       // ignore: prefer_initializing_formals
       _voiceOrphanTimeout = voiceOrphanTimeout,
       // ignore: prefer_initializing_formals
       _postReplyStallTimeout = postReplyStallTimeout,
       // ignore: prefer_initializing_formals
       _proactiveInactivityTimeout = proactiveInactivityTimeout,
       // ignore: prefer_initializing_formals
       _stallCancelGrace = stallCancelGrace,
       // ignore: prefer_initializing_formals
       _cancelForceDisposeTimeout = cancelForceDisposeTimeout;

  final DaemonStore _store;
  final ProviderRegistry _providers;
  final DateTime Function() _now;
  final WatcherScriptExecutor _watcherExecutor;
  final BuddyAgentSpawner? _agentSpawner;
  final Duration _watcherPollInterval;
  final Duration _reflectionCooldown;
  final Duration _reflectionNoopCooldown;
  final int _reflectionHeavyToolThreshold;
  final GeminiLiveInteractionsClient _voiceClient;
  final Map<String, String>? _voiceProcessEnvironment;
  final Duration _voiceOrphanTimeout;
  final Duration _postReplyStallTimeout;
  final Duration _proactiveInactivityTimeout;
  final Duration _stallCancelGrace;
  final Duration _cancelForceDisposeTimeout;

  UploadStore? uploads;
  BuddyMcpServersProvider? mcpServersForBuddy;
  BuddyVoiceMcpFactory? voiceMcpFactory;
  Future<void> Function()? prepareMcpAuth;
  void Function(Buddy buddy)? onBuddyCreated;
  void Function(Buddy buddy)? onBuddyUpdated;
  void Function(String buddyId)? onBuddyRemoved;
  void Function(String buddyId, int seq, bool visible, SessionEvent event)?
  onBuddyEvent;
  void Function(String buddyId, List<BuddyMemo> memos)? onBuddyMemosUpdated;
  void Function(String buddyId, List<BuddyWatcher> watchers)?
  onBuddyWatchersUpdated;
  void Function(Buddy buddy, String text)? onProactiveReply;
  void Function(Buddy buddy, String text)? onReply;
  void Function(Buddy buddy, String message)? onTurnError;
  void Function()? onIdleChanged;

  final Uuid _uuid = const Uuid();
  final Map<String, _BuddyRuntime> _runtimes = <String, _BuddyRuntime>{};
  final Set<String> _pollingWatchers = <String>{};
  Timer? _watcherTimer;
  Timer? _voiceSweepTimer;
  bool _disposed = false;

  /// True when any Buddy is actively running a turn or on a voice call.
  bool get isBusy => _runtimes.values.any(
    (_BuddyRuntime r) =>
        r.running || r.activeCallStarting || r.activeCall != null,
  );

  /// True when a Gemini API key is available for Buddy voice calls.
  bool get isVoiceAvailable =>
      resolveGeminiApiKey(
        daemonEnvironment: _store.daemonEnvironment(),
        processEnvironment: _voiceProcessEnvironment,
      ) !=
      null;

  /// Restores persisted Buddies on daemon startup and arms heartbeat & watcher
  /// timers without firing backlogged missed heartbeats.
  Future<void> restore() async {
    if (_disposed) return;
    final List<StoredBuddyConfig> configs = _store.listBuddyConfigs();
    for (final StoredBuddyConfig config in configs) {
      final _BuddyRuntime runtime = _openRuntime(config);
      runtime.lastTurnAt = runtime.store.lastTurnStartedAt();
      runtime.status = config.paused ? BuddyStatus.paused : BuddyStatus.idle;
      _syncSnapshot(runtime, config);
      _scheduleHeartbeat(runtime, config);
    }
    _startWatcherPolling();
  }

  /// Lists all Buddies with live runtime metadata.
  List<Buddy> listBuddies() {
    final List<StoredBuddyConfig> configs = _store.listBuddyConfigs();
    return <Buddy>[
      for (final StoredBuddyConfig config in configs) _decorate(config),
    ];
  }

  /// Returns one Buddy by id, or null if unknown.
  Buddy? getBuddy(String buddyId) {
    final StoredBuddyConfig? config = _store.getBuddyConfig(buddyId);
    if (config == null) return null;
    return _decorate(config);
  }

  /// Returns the workspace directory for [buddyId] (used by internal MCP).
  String workspaceDirectory(String buddyId) {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    return runtime.store.workspaceDir;
  }

  /// Creates a new Buddy with its own isolated `buddy.db`.
  Future<Buddy> createBuddy({
    required String name,
    required String providerId,
    String persona = '',
    String? color,
    String? model,
    String? thinkingLevel,
    String? subSessionProviderId,
    String? subSessionModel,
    String? subSessionThinkingLevel,
    String? voiceModel,
    String? voiceName,
    int heartbeatMinutes = kDefaultBuddyHeartbeatMinutes,
    int sessionIdleMinutes = kDefaultBuddySessionIdleMinutes,
    int maxContextTokens = kDefaultBuddyMaxContextTokens,
    int maxSessionTurns = kDefaultBuddyMaxSessionTurns,
    String? quietHoursStart,
    String? quietHoursEnd,
    bool autoApproveWatchers = false,
  }) async {
    final String trimmedName = _validateName(name);
    final String trimmedPersona = _validatePersona(persona);
    final String? validatedColor = _validateColor(color);
    _requireProvider(providerId);
    final String? normalizedSubProvider = _normalizeNullable(
      subSessionProviderId,
    );
    if (normalizedSubProvider != null) {
      _requireProvider(normalizedSubProvider);
    }
    _validateTimingAndLimits(
      heartbeatMinutes: heartbeatMinutes,
      sessionIdleMinutes: sessionIdleMinutes,
      maxContextTokens: maxContextTokens,
      maxSessionTurns: maxSessionTurns,
      quietHoursStart: quietHoursStart,
      quietHoursEnd: quietHoursEnd,
    );

    final List<String> initialModels = await _providerModels(providerId);
    final DateTime nowUtc = _now().toUtc();
    final String id = _uuid.v4().replaceAll('-', '').substring(0, 16);
    final StoredBuddyConfig config = StoredBuddyConfig(
      id: id,
      name: trimmedName,
      persona: trimmedPersona,
      color: validatedColor,
      providerId: providerId,
      model: _normalizeNullable(model),
      models: initialModels,
      thinkingLevel: _normalizeNullable(thinkingLevel),
      thinkingLevels: const <String>[],
      subSessionProviderId: normalizedSubProvider,
      subSessionModel: _normalizeNullable(subSessionModel),
      subSessionThinkingLevel: _normalizeNullable(subSessionThinkingLevel),
      voiceModel: _validateVoiceModel(voiceModel),
      voiceName: _validateVoiceName(voiceName),
      heartbeatMinutes: heartbeatMinutes,
      sessionIdleMinutes: sessionIdleMinutes,
      maxContextTokens: maxContextTokens,
      maxSessionTurns: maxSessionTurns,
      quietHoursStart: _normalizeNullable(quietHoursStart),
      quietHoursEnd: _normalizeNullable(quietHoursEnd),
      autoApproveWatchers: autoApproveWatchers,
      paused: false,
      unreadCount: 0,
      createdAt: nowUtc,
      updatedAt: nowUtc,
    );
    _store.insertBuddyConfig(config);
    final _BuddyRuntime runtime = _openRuntime(config);
    _syncSnapshot(runtime, config);
    _scheduleHeartbeat(runtime, config);
    final Buddy buddy = _decorate(config);
    onBuddyCreated?.call(buddy);
    return buddy;
  }

  /// Updates an existing Buddy's configuration. Changes to harness, model,
  /// thinking level, or persona rotate the underlying session on the next turn.
  Future<Buddy> updateBuddy(
    String buddyId, {
    String? name,
    String? persona,
    bool clearColor = false,
    String? color,
    String? providerId,
    bool clearModel = false,
    String? model,
    bool clearThinkingLevel = false,
    String? thinkingLevel,
    bool clearSubSessionProvider = false,
    String? subSessionProviderId,
    bool clearSubSessionModel = false,
    String? subSessionModel,
    bool clearSubSessionThinkingLevel = false,
    String? subSessionThinkingLevel,
    bool clearVoiceModel = false,
    String? voiceModel,
    bool clearVoiceName = false,
    String? voiceName,
    int? heartbeatMinutes,
    int? sessionIdleMinutes,
    int? maxContextTokens,
    int? maxSessionTurns,
    bool clearQuietHours = false,
    String? quietHoursStart,
    String? quietHoursEnd,
    bool? autoApproveWatchers,
    bool? paused,
  }) async {
    final StoredBuddyConfig existing = _requireConfig(buddyId);
    final String nextName = name == null ? existing.name : _validateName(name);
    final String nextPersona = persona == null
        ? existing.persona
        : _validatePersona(persona);
    final String? nextColor = clearColor
        ? null
        : (color != null ? _validateColor(color) : existing.color);
    final String nextProviderId = providerId ?? existing.providerId;
    if (providerId != null) _requireProvider(providerId);
    final bool providerChanged = nextProviderId != existing.providerId;

    final String? nextSubProviderId = clearSubSessionProvider
        ? null
        : (subSessionProviderId != null
              ? _normalizeNullable(subSessionProviderId)
              : existing.subSessionProviderId);
    if (nextSubProviderId != null) {
      _requireProvider(nextSubProviderId);
    }
    final bool subProviderChanged =
        nextSubProviderId != existing.subSessionProviderId;

    final int nextHeartbeat = heartbeatMinutes ?? existing.heartbeatMinutes;
    final int nextIdle = sessionIdleMinutes ?? existing.sessionIdleMinutes;
    final int nextMaxTokens = maxContextTokens ?? existing.maxContextTokens;
    final int nextMaxTurns = maxSessionTurns ?? existing.maxSessionTurns;
    final String? nextQuietStart = clearQuietHours
        ? null
        : (quietHoursStart ?? existing.quietHoursStart);
    final String? nextQuietEnd = clearQuietHours
        ? null
        : (quietHoursEnd ?? existing.quietHoursEnd);

    _validateTimingAndLimits(
      heartbeatMinutes: nextHeartbeat,
      sessionIdleMinutes: nextIdle,
      maxContextTokens: nextMaxTokens,
      maxSessionTurns: nextMaxTurns,
      quietHoursStart: nextQuietStart,
      quietHoursEnd: nextQuietEnd,
    );

    final List<String> nextModels = providerChanged
        ? await _providerModels(nextProviderId)
        : existing.models;
    final List<String> nextThinkingLevels = providerChanged
        ? const <String>[]
        : existing.thinkingLevels;

    final StoredBuddyConfig updated = StoredBuddyConfig(
      id: existing.id,
      name: nextName,
      persona: nextPersona,
      color: nextColor,
      providerId: nextProviderId,
      model: clearModel
          ? null
          : (model != null
                ? _normalizeNullable(model)
                : (providerChanged ? null : existing.model)),
      models: nextModels,
      thinkingLevel: clearThinkingLevel
          ? null
          : (thinkingLevel != null
                ? _normalizeNullable(thinkingLevel)
                : (providerChanged ? null : existing.thinkingLevel)),
      thinkingLevels: nextThinkingLevels,
      subSessionProviderId: nextSubProviderId,
      subSessionModel: clearSubSessionModel
          ? null
          : (subSessionModel != null
                ? _normalizeNullable(subSessionModel)
                : (subProviderChanged ? null : existing.subSessionModel)),
      subSessionThinkingLevel: clearSubSessionThinkingLevel
          ? null
          : (subSessionThinkingLevel != null
                ? _normalizeNullable(subSessionThinkingLevel)
                : (subProviderChanged
                      ? null
                      : existing.subSessionThinkingLevel)),
      voiceModel: clearVoiceModel
          ? null
          : (voiceModel != null
                ? _validateVoiceModel(voiceModel)
                : existing.voiceModel),
      voiceName: clearVoiceName
          ? null
          : (voiceName != null
                ? _validateVoiceName(voiceName)
                : existing.voiceName),
      heartbeatMinutes: nextHeartbeat,
      sessionIdleMinutes: nextIdle,
      maxContextTokens: nextMaxTokens,
      maxSessionTurns: nextMaxTurns,
      quietHoursStart: _normalizeNullable(nextQuietStart),
      quietHoursEnd: _normalizeNullable(nextQuietEnd),
      autoApproveWatchers: autoApproveWatchers ?? existing.autoApproveWatchers,
      paused: paused ?? existing.paused,
      unreadCount: existing.unreadCount,
      createdAt: existing.createdAt,
      updatedAt: _now().toUtc(),
    );
    _store.updateBuddyConfig(updated);

    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    _syncSnapshot(runtime, updated);
    if (!runtime.running && runtime.activeCall == null) {
      runtime.status = updated.paused ? BuddyStatus.paused : BuddyStatus.idle;
    }
    if (runtime.sessionConfigFingerprint != null &&
        runtime.sessionConfigFingerprint != _configFingerprint(updated) &&
        !runtime.running) {
      await _disposeLiveClient(runtime);
    }
    _scheduleHeartbeat(runtime, updated);
    final Buddy buddy = _decorate(updated);
    onBuddyUpdated?.call(buddy);
    if (autoApproveWatchers != null &&
        autoApproveWatchers != existing.autoApproveWatchers) {
      onBuddyWatchersUpdated?.call(buddyId, listWatchers(buddyId));
    }
    return buddy;
  }

  /// Deletes a Buddy, terminating its process/timers and deleting its DB folder.
  Future<void> deleteBuddy(String buddyId) async {
    final _BuddyRuntime? runtime = _runtimes.remove(buddyId);
    if (runtime != null) {
      runtime.heartbeatTimer?.cancel();
      runtime.idleDisposeTimer?.cancel();
      runtime.cancelForceDisposeTimer?.cancel();
      runtime.cancelForceDisposeTimer = null;
      final _ActiveVoiceCall? call = runtime.activeCall;
      runtime.activeCall = null;
      if (call != null) {
        try {
          await call.mcpHandle?.close();
        } on Object {
          // Best-effort MCP proxy cleanup.
        }
      }
      await _disposeLiveClient(runtime);
      final String workspace = runtime.store.workspaceDir;
      runtime.store.dispose();
      try {
        final Directory dir = Directory(workspace);
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      } on Object {
        // Best-effort filesystem cleanup.
      }
    }
    if (!_store.deleteBuddyConfig(buddyId)) {
      throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
    }
    onBuddyRemoved?.call(buddyId);
    onIdleChanged?.call();
  }

  /// Probes the Buddy's provider to populate advertised models/thinking levels.
  Future<Buddy> probeModels(String buddyId) async {
    final StoredBuddyConfig config = _requireConfig(buddyId);
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final ProviderSpec spec = _requireProvider(config.providerId);
    if (spec.protocol == ProviderProtocol.ante) {
      final List<String> catalogModels = await _providerModels(spec.id);
      final StoredBuddyConfig updated = _withAdvertisedOptions(
        config,
        models: catalogModels,
        thinkingLevels: config.thinkingLevels,
      );
      _store.updateBuddyConfig(updated);
      final Buddy buddy = _decorate(updated);
      onBuddyUpdated?.call(buddy);
      return buddy;
    }
    if (spec.id == 'freehand') {
      FreehandClient.clearCaches();
      if (!runtime.running) {
        // Force a fresh Freehand session probe even when a warm client exists
        // so newly configured Freehand connections and models are discovered.
        await _ensureFreshSession(runtime, config, probeOnly: true);
      } else {
        final Map<String, String> managedEnv = _store.daemonEnvironment();
        final List<String> catalogModels =
            await FreehandClient.discoverCatalogModels(
              _providers.resolveCommand(spec.commandFor(yolo: true)),
              managedEnv,
              forceRefresh: true,
            );
        if (catalogModels.isNotEmpty) {
          final StoredBuddyConfig updated = _withAdvertisedOptions(
            config,
            models: catalogModels,
            thinkingLevels: config.thinkingLevels,
          );
          _store.updateBuddyConfig(updated);
        }
      }
      final StoredBuddyConfig refreshed = _requireConfig(buddyId);
      final Buddy buddy = _decorate(refreshed);
      onBuddyUpdated?.call(buddy);
      return buddy;
    }
    if (!runtime.running && runtime.client == null) {
      await _ensureFreshSession(runtime, config, probeOnly: true);
    }
    final StoredBuddyConfig refreshed = _requireConfig(buddyId);
    final Buddy buddy = _decorate(refreshed);
    onBuddyUpdated?.call(buddy);
    return buddy;
  }

  /// Paginated timeline history for [buddyId].
  BuddyHistoryPage history(
    String buddyId, {
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  }) {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    return runtime.store.listHistory(
      beforeSeq: beforeSeq,
      limit: limit,
      includeSilent: includeSilent,
    );
  }

  /// Recent turns (including silent heartbeats) for [buddyId].
  List<BuddyTurn> listTurns(String buddyId, {int limit = 50}) {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    return runtime.store.listTurns(limit: limit);
  }

  /// Clears unread reply count for [buddyId].
  Buddy markRead(String buddyId) {
    _requireConfig(buddyId);
    _store.clearBuddyUnread(buddyId);
    final Buddy buddy = _decorate(_requireConfig(buddyId));
    onBuddyUpdated?.call(buddy);
    return buddy;
  }

  /// Sends a user message to [buddyId]. Persists immediately and runs or queues
  /// behind any active turn.
  Future<int> sendMessage(
    String buddyId, {
    required String text,
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
  }) async {
    final StoredBuddyConfig config = _requireConfig(buddyId);
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    if (runtime.activeCall != null || runtime.activeCallStarting) {
      throw const DaemonError(
        kErrConflict,
        'Buddy is currently on a voice call',
      );
    }
    final String trimmed = text.trim();
    if (trimmed.isEmpty && attachments.isEmpty) {
      throw DaemonError(_kErrInvalidParams, 'Message text cannot be empty');
    }

    final List<Attachment> savedAttachments = <Attachment>[];
    final List<_PreparedBuddyAttachment> preparedAttachments =
        <_PreparedBuddyAttachment>[];
    for (final OutgoingAttachment outgoing in attachments) {
      final String attId = _uuid.v4().replaceAll('-', '').substring(0, 16);
      final String? uploadId = outgoing.uploadId;
      final Uint8List bytes;
      if (uploadId != null) {
        final UploadStore? uploadStore = uploads;
        if (uploadStore == null) {
          throw DaemonError(
            _kErrInvalidParams,
            'Chunked attachment uploads are not enabled',
          );
        }
        final ({String path, int size}) upload = uploadStore.take(uploadId);
        if (upload.size > kMaxAttachmentBytes) {
          final ({Attachment attachment, String path}) savedFile;
          try {
            savedFile = runtime.store.saveFileAttachment(
              id: attId,
              name: outgoing.name,
              mimeType: outgoing.mimeType,
              size: upload.size,
              stagedPath: upload.path,
            );
          } on Object {
            final File staged = File(upload.path);
            if (staged.existsSync()) staged.deleteSync();
            rethrow;
          }
          savedAttachments.add(savedFile.attachment);
          preparedAttachments.add(
            _PreparedBuddyAttachment(
              blob: BuddyAttachmentBlob(
                id: attId,
                name: outgoing.name,
                mimeType: outgoing.mimeType,
                size: upload.size,
                data: Uint8List(0),
                path: savedFile.path,
              ),
              text: null,
              path: savedFile.path,
            ),
          );
          continue;
        }
        final File staged = File(upload.path);
        try {
          bytes = staged.readAsBytesSync();
        } finally {
          if (staged.existsSync()) staged.deleteSync();
        }
      } else if (outgoing.data != null) {
        try {
          bytes = base64Decode(outgoing.data!);
        } on FormatException {
          throw DaemonError(
            _kErrInvalidParams,
            'Attachment "${outgoing.name}" carries malformed base64 data',
          );
        }
      } else {
        throw DaemonError(
          _kErrInvalidParams,
          'Attachment "${outgoing.name}" must provide data or uploadId',
        );
      }

      String? attachmentText;
      if (isTextMimeType(outgoing.mimeType)) {
        try {
          attachmentText = utf8.decode(bytes);
        } on FormatException {
          throw DaemonError(
            _kErrInvalidParams,
            'Attachment "${outgoing.name}" is not valid UTF-8 text',
          );
        }
      }

      final Attachment saved = runtime.store.saveAttachment(
        id: attId,
        name: outgoing.name,
        mimeType: outgoing.mimeType,
        bytes: bytes,
      );
      savedAttachments.add(saved);
      preparedAttachments.add(
        _PreparedBuddyAttachment(
          blob: BuddyAttachmentBlob(
            id: attId,
            name: outgoing.name,
            mimeType: outgoing.mimeType,
            size: bytes.length,
            data: bytes,
          ),
          text: attachmentText,
        ),
      );
    }

    final DateTime nowUtc = _now().toUtc();
    final String preTurnTag = 'user-${_uuid.v4().substring(0, 8)}';
    final BuddyMessageRecord msg = runtime.store.insertMessage(
      role: 'user',
      content: text,
      source: 'user',
      turnId: preTurnTag,
      attachments: savedAttachments,
      createdAt: nowUtc,
    );
    final ({int seq, DateTime timestamp, SessionEvent event}) persisted =
        runtime.store.appendEvent(
          preTurnTag,
          UserMessageEvent(text: text, attachments: savedAttachments),
          visible: true,
          timestamp: nowUtc,
        );
    onBuddyEvent?.call(buddyId, persisted.seq, true, persisted.event);

    if (config.unreadCount > 0) {
      _store.clearBuddyUnread(buddyId);
      onBuddyUpdated?.call(_decorate(_requireConfig(buddyId)));
    }

    runtime.pendingUserTurns.add(
      _PendingUserTurn(
        text: text,
        messageId: msg.id,
        attachments: savedAttachments,
        preparedAttachments: preparedAttachments,
      ),
    );
    unawaited(_drainQueue(buddyId));
    return persisted.seq;
  }

  /// Cancels any currently running turn for [buddyId].
  Future<void> cancel(String buddyId) async {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    if (!runtime.running) return;
    runtime.cancelling = true;
    final String? turnIdAtCancel = runtime.activeTurnId;
    final AgentClient? client = runtime.client;
    final String? sessionId = runtime.providerSessionId;
    if (turnIdAtCancel != null &&
        _cancelForceDisposeTimeout > Duration.zero &&
        runtime.cancelForceDisposeTimer == null) {
      runtime.cancelForceDisposeTimer = Timer(_cancelForceDisposeTimeout, () {
        runtime.cancelForceDisposeTimer = null;
        if (_disposed ||
            !runtime.running ||
            runtime.activeTurnId != turnIdAtCancel) {
          return;
        }
        unawaited(() async {
          await _disposeLiveClient(runtime);
          runtime.abortActivePrompt?.call();
        }());
      });
    }
    if (client != null && !client.isClosed && sessionId != null) {
      try {
        await client.cancel(sessionId);
      } on Object {
        // Best-effort cancel.
      }
    }
  }

  /// Immediately enqueues a manual heartbeat check for [buddyId].
  Future<void> nudge(String buddyId) async {
    _requireConfig(buddyId);
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    runtime.pendingHeartbeat = true;
    unawaited(_drainQueue(buddyId));
  }

  /// Resolves the provider/model/thinking setup for a regular SpeedDial session
  /// started by [buddyId], falling back from explicit call overrides → Buddy's
  /// `subSession*` settings → Buddy's own harness/model/thinking settings.
  ({
    String buddyName,
    String providerId,
    String? model,
    String? thinkingLevel,
  })
  resolveSubSessionSetup(
    String buddyId, {
    String? providerId,
    String? model,
    String? thinkingLevel,
  }) {
    final StoredBuddyConfig config = _requireConfig(buddyId);
    final String effectiveProvider =
        _normalizeNullable(providerId) ??
        config.subSessionProviderId ??
        config.providerId;
    final bool inheritsBuddyModel = effectiveProvider == config.providerId;
    final bool inheritsSubModel =
        config.subSessionProviderId == null ||
        effectiveProvider == config.subSessionProviderId;
    final String? effectiveModel =
        _normalizeNullable(model) ??
        (inheritsSubModel ? config.subSessionModel : null) ??
        (inheritsBuddyModel ? config.model : null);
    final String? effectiveThinking =
        _normalizeNullable(thinkingLevel) ??
        (inheritsSubModel ? config.subSessionThinkingLevel : null) ??
        (inheritsBuddyModel ? config.thinkingLevel : null);
    return (
      buddyName: config.name,
      providerId: effectiveProvider,
      model: effectiveModel,
      thinkingLevel: effectiveThinking,
    );
  }

  /// Enqueues a sub-session completion notification onto [buddyId] so Buddy can
  /// inspect the result, reply via `send_session_message`, or update the user.
  void notifySubSessionFinished(
    SubSessionFinishedEvent event, {
    required String buddyId,
  }) {
    if (_disposed) return;
    final StoredBuddyConfig? config = _store.getBuddyConfig(buddyId);
    if (config == null || config.paused) return;
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    runtime.pendingSubSessions.add(event);
    unawaited(_drainQueue(buddyId));
  }

  // -------------------------------------------------------------------------
  // Memos & Watchers API
  // -------------------------------------------------------------------------

  List<BuddyMemo> listMemos(String buddyId) {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    return runtime.store.listActiveMemos(now: _now());
  }

  BuddyMemo upsertMemo(
    String buddyId, {
    int? id,
    String? key,
    required String content,
    DateTime? expiresAt,
  }) {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final String trimmed = content.trim();
    if (trimmed.isEmpty || trimmed.length > kMaxBuddyMemoLength) {
      throw DaemonError(
        _kErrInvalidParams,
        'Memo content must be 1–$kMaxBuddyMemoLength characters',
      );
    }
    final BuddyMemo memo = runtime.store.upsertMemo(
      id: id,
      key: key,
      content: trimmed,
      expiresAt: expiresAt,
      now: _now(),
    );
    final List<BuddyMemo> all = runtime.store.listActiveMemos(now: _now());
    onBuddyMemosUpdated?.call(buddyId, all);
    onBuddyUpdated?.call(_decorate(_requireConfig(buddyId)));
    return memo;
  }

  void deleteMemo(String buddyId, int memoId) {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    if (!runtime.store.deleteMemo(memoId)) {
      throw DaemonError(kErrNotFound, 'Unknown memo: $memoId');
    }
    final List<BuddyMemo> all = runtime.store.listActiveMemos(now: _now());
    onBuddyMemosUpdated?.call(buddyId, all);
    onBuddyUpdated?.call(_decorate(_requireConfig(buddyId)));
  }

  List<BuddyWatcher> listWatchers(String buddyId) {
    final StoredBuddyConfig config = _requireConfig(buddyId);
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final Map<String, String> approvals = _store.listBuddyWatcherApprovals(
      buddyId,
    );
    final List<RawBuddyWatcher> raw = runtime.store.listWatchers();
    return <BuddyWatcher>[
      for (final RawBuddyWatcher w in raw)
        w.withApproval(
          approved:
              config.autoApproveWatchers ||
              approvals[w.id] == computeWatcherScriptHash(w.script, w.cwd),
        ),
    ];
  }

  BuddyWatcher approveWatcher(String buddyId, String watcherId) {
    _requireConfig(buddyId);
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final RawBuddyWatcher? raw = runtime.store.getWatcher(watcherId);
    if (raw == null) {
      throw DaemonError(kErrNotFound, 'Unknown watcher: $watcherId');
    }
    final String hash = computeWatcherScriptHash(raw.script, raw.cwd);
    _store.setBuddyWatcherApprovalHash(buddyId, watcherId, hash);
    final List<BuddyWatcher> all = listWatchers(buddyId);
    final BuddyWatcher approved = all.firstWhere(
      (BuddyWatcher w) => w.id == watcherId,
    );
    onBuddyWatchersUpdated?.call(buddyId, all);
    onBuddyUpdated?.call(_decorate(_requireConfig(buddyId)));
    return approved;
  }

  BuddyWatcher setWatcherEnabled(
    String buddyId,
    String watcherId,
    bool enabled,
  ) {
    _requireConfig(buddyId);
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    if (!runtime.store.setWatcherEnabled(watcherId, enabled)) {
      throw DaemonError(kErrNotFound, 'Unknown watcher: $watcherId');
    }
    final List<BuddyWatcher> all = listWatchers(buddyId);
    final BuddyWatcher updated = all.firstWhere(
      (BuddyWatcher w) => w.id == watcherId,
    );
    onBuddyWatchersUpdated?.call(buddyId, all);
    onBuddyUpdated?.call(_decorate(_requireConfig(buddyId)));
    return updated;
  }

  void deleteWatcher(String buddyId, String watcherId) {
    _requireConfig(buddyId);
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    if (!runtime.store.deleteWatcher(watcherId)) {
      throw DaemonError(kErrNotFound, 'Unknown watcher: $watcherId');
    }
    _store.deleteBuddyWatcherApproval(buddyId, watcherId);
    final List<BuddyWatcher> all = listWatchers(buddyId);
    onBuddyWatchersUpdated?.call(buddyId, all);
    onBuddyUpdated?.call(_decorate(_requireConfig(buddyId)));
  }

  /// Runs an approved watcher immediately and triggers Buddy if matched.
  Future<({BuddyWatcher watcher, bool matched})> runWatcherNow(
    String buddyId,
    String watcherId,
  ) async {
    final StoredBuddyConfig config = _requireConfig(buddyId);
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final BuddyWatcher? watcher = listWatchers(buddyId)
        .where((BuddyWatcher w) => w.id == watcherId)
        .firstOrNull;
    if (watcher == null) {
      throw DaemonError(kErrNotFound, 'Unknown watcher: $watcherId');
    }
    if (!watcher.approved) {
      throw DaemonError(
        kErrConflict,
        'Watcher "${watcher.name}" requires approval before running',
      );
    }
    final bool matched = await _executeWatcher(runtime, config, watcher, force: true);
    final List<BuddyWatcher> all = listWatchers(buddyId);
    final BuddyWatcher updated = all.firstWhere(
      (BuddyWatcher w) => w.id == watcherId,
    );
    onBuddyWatchersUpdated?.call(buddyId, all);
    onBuddyUpdated?.call(_decorate(_requireConfig(buddyId)));
    return (watcher: updated, matched: matched);
  }

  // -------------------------------------------------------------------------
  // MCP image / explainer display & attachment read
  // -------------------------------------------------------------------------

  Future<void> displayImage(
    String buddyId, {
    required String name,
    required String mimeType,
    required String data,
  }) async {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final Uint8List bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      throw DaemonError(_kErrInvalidParams, 'Invalid base64 image data');
    }
    final String attId = _uuid.v4().replaceAll('-', '').substring(0, 16);
    final Attachment attachment = runtime.store.saveAttachment(
      id: attId,
      name: name,
      mimeType: mimeType,
      bytes: bytes,
    );
    final String turnId = runtime.activeTurnId ?? 'mcp-$attId';
    runtime.activeTurnSpoke = true;
    final ({int seq, DateTime timestamp, SessionEvent event}) persisted =
        runtime.store.appendEvent(
          turnId,
          ImageEvent(attachment: attachment),
          visible: true,
          timestamp: _now(),
        );
    onBuddyEvent?.call(buddyId, persisted.seq, true, persisted.event);
  }

  Future<void> showExplainer(String buddyId, ExplainerSpec explainer) async {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final String turnId =
        runtime.activeTurnId ?? 'mcp-${_uuid.v4().substring(0, 8)}';
    runtime.activeTurnSpoke = true;
    final ({int seq, DateTime timestamp, SessionEvent event}) persisted =
        runtime.store.appendEvent(
          turnId,
          ExplainerEvent(explainer: explainer),
          visible: true,
          timestamp: _now(),
        );
    onBuddyEvent?.call(buddyId, persisted.seq, true, persisted.event);
  }

  Future<void> emitBrowserAttention(
    String buddyId,
    BrowserAttention attention, {
    bool resolved = false,
    String? outcome,
  }) async {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final String turnId =
        runtime.activeTurnId ?? 'mcp-${_uuid.v4().substring(0, 8)}';
    runtime.activeTurnSpoke = true;
    final ({int seq, DateTime timestamp, SessionEvent event}) persisted =
        runtime.store.appendEvent(
          turnId,
          BrowserAttentionEvent(
            attention: attention,
            resolved: resolved,
            outcome: outcome,
          ),
          visible: true,
          timestamp: _now(),
        );
    onBuddyEvent?.call(buddyId, persisted.seq, true, persisted.event);
  }

  AttachmentData? readAttachment(String buddyId, String attachmentId) {
    final _BuddyRuntime? runtime = _runtimes[buddyId];
    if (runtime == null) return null;
    final BuddyAttachmentBlob? blob = runtime.store.getAttachment(attachmentId);
    if (blob == null) return null;
    if (blob.path != null) {
      throw DaemonError(
        _kErrInvalidParams,
        'Attachment "${blob.name}" is ${blob.size} bytes; only '
        'attachments up to $kMaxAttachmentBytes bytes can be read',
      );
    }
    return AttachmentData(
      id: blob.id,
      name: blob.name,
      mimeType: blob.mimeType,
      size: blob.size,
      data: base64Encode(blob.data),
    );
  }

  /// Rotates live Buddy sessions after an MCP server or OAuth change so the
  /// next turn discovers the updated tools immediately instead of waiting for
  /// the 30-minute idle timeout. Idle Buddies disconnect right away; running
  /// Buddies rotate before their next turn.
  Future<void> reloadMcpServers({String? buddyId}) async {
    final Iterable<_BuddyRuntime> targets = buddyId != null
        ? <_BuddyRuntime>[if (_runtimes[buddyId] case final _BuddyRuntime r) r]
        : _runtimes.values.toList();
    for (final _BuddyRuntime runtime in targets) {
      if (runtime.running) {
        runtime.mcpReloadPending = true;
      } else if (runtime.client != null) {
        runtime.mcpReloadPending = false;
        await _disposeLiveClient(runtime);
      }
    }
  }

  /// Disposes all live agent processes, timers, and per-Buddy SQLite handles.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _watcherTimer?.cancel();
    _watcherTimer = null;
    _voiceSweepTimer?.cancel();
    _voiceSweepTimer = null;
    for (final _BuddyRuntime runtime in _runtimes.values.toList()) {
      runtime.heartbeatTimer?.cancel();
      runtime.idleDisposeTimer?.cancel();
      runtime.cancelForceDisposeTimer?.cancel();
      runtime.cancelForceDisposeTimer = null;
      final _ActiveVoiceCall? call = runtime.activeCall;
      runtime.activeCall = null;
      if (call != null) {
        try {
          await call.mcpHandle?.close();
        } on Object {
          // Best-effort cleanup.
        }
      }
      await _disposeLiveClient(runtime);
      runtime.store.dispose();
    }
    _runtimes.clear();
  }

  // -------------------------------------------------------------------------
  // Voice calls (Gemini Live Interactions API)
  // -------------------------------------------------------------------------

  /// Starts a full-duplex Gemini Live voice call for [buddyId].
  Future<BuddyVoiceCallSession> startVoiceCall(
    String buddyId, {
    String? model,
    String? voice,
  }) async {
    final StoredBuddyConfig config = _requireConfig(buddyId);
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    if (runtime.running ||
        runtime.activeCallStarting ||
        runtime.activeCall != null) {
      throw const DaemonError(
        kErrConflict,
        'Buddy is busy or already on a voice call',
      );
    }
    final String? apiKey = resolveGeminiApiKey(
      daemonEnvironment: _store.daemonEnvironment(),
      processEnvironment: _voiceProcessEnvironment,
    );
    if (apiKey == null) {
      throw const DaemonError(
        kErrProviderUnavailable,
        'Gemini API key not configured (set GEMINI_API_KEY in daemon Environment)',
      );
    }

    final String effectiveModel =
        _validateVoiceModel(model) ??
        config.voiceModel ??
        kDefaultBuddyVoiceModel;
    final String effectiveVoice =
        _validateVoiceName(voice) ??
        config.voiceName ??
        kDefaultBuddyVoiceName;

    runtime.activeCallStarting = true;
    onIdleChanged?.call();
    BuddyVoiceMcpHandle? mcpHandle;
    try {
      await prepareMcpAuth?.call();
      final DateTime nowUtc = _now().toUtc();
      final Buddy decorated = _decorate(config);
      mcpHandle = voiceMcpFactory?.call(decorated);

      List<Map<String, Object?>> mcpTools = const <Map<String, Object?>>[];
      List<String> mcpWarnings = const <String>[];
      if (mcpHandle != null) {
        try {
          final Map<String, Object?> listed = await mcpHandle.listTools(
            waitFull: false,
          );
          final Object? rawTools = listed['tools'];
          if (rawTools is List) {
            mcpTools = <Map<String, Object?>>[
              for (final Object? entry in rawTools)
                if (entry is Map) entry.cast<String, Object?>(),
            ];
          }
          final Object? meta = listed['_meta'];
          if (meta is Map && meta['speeddial/warnings'] is List) {
            mcpWarnings = (meta['speeddial/warnings']! as List)
                .whereType<String>()
                .toList(growable: false);
          }
        } on Object catch (error) {
          mcpWarnings = <String>['MCP discovery warning: $error'];
        }
      }

      final ({
        List<Map<String, Object?>> declarations,
        List<String> deferredNames,
        Set<String> declaredNames,
      })
      toolBundle = buildGeminiVoiceToolDeclarations(
        localTools: kBuddyVoiceLocalTools,
        mcpTools: mcpTools,
      );

      final List<BuddyMemo> memos = runtime.store.listActiveMemos(now: nowUtc);
      final List<BuddyMessageRecord> recentMessages = runtime.store
          .recentMessages(limit: 25);
      final List<BuddyWatcher> watchers = listWatchers(buddyId);

      // Keep the base prompt (without background history) on _ActiveVoiceCall
      // so dead-zone replacement interactions rebuild background + in-call
      // transcript cleanly inside system_instruction without duplicating text.
      final String baseSystemInstruction = buildBuddyVoiceSystemInstruction(
        buddy: decorated,
        memos: memos,
        deferredMcpTools: toolBundle.deferredNames,
        mcpWarnings: mcpWarnings,
        now: nowUtc,
      );
      final String systemInstruction = buildBuddyVoiceSystemInstruction(
        buddy: decorated,
        memos: memos,
        recentMessages: recentMessages,
        watchers: watchers,
        deferredMcpTools: toolBundle.deferredNames,
        mcpWarnings: mcpWarnings,
        now: nowUtc,
      );

      final String interactionId = await _voiceClient.createInteraction(
        apiKey: apiKey,
        model: effectiveModel,
        systemInstruction: systemInstruction,
        tools: toolBundle.declarations,
        voice: effectiveVoice,
      );
      final String authToken = await _voiceClient.mintAuthToken(
        apiKey: apiKey,
        interactionId: interactionId,
      );
      final String webrtcUrl = _voiceClient.webrtcUrlFor(interactionId);

      final String callId = 'call-${_uuid.v4().replaceAll('-', '').substring(0, 12)}';
      runtime.store.insertTurn(
        BuddyTurn(
          id: callId,
          providerSessionId: interactionId,
          providerId: 'gemini_live',
          model: effectiveModel,
          source: BuddyTurnSource.voiceCall,
          spoke: false,
          status: 'running',
          startedAt: nowUtc,
        ),
      );
      final ({int seq, DateTime timestamp, SessionEvent event}) originEvt =
          runtime.store.appendEvent(
            callId,
            AgentActivityEvent(
              activity: AgentActivity(
                id: 'buddy-voice-$callId',
                kind: 'buddy_voice_call',
                title: 'Voice call · live',
                status: AgentActivityStatus.running,
                details: <String>['$effectiveModel · $effectiveVoice'],
              ),
            ),
            visible: true,
            timestamp: nowUtc,
          );
      onBuddyEvent?.call(buddyId, originEvt.seq, true, originEvt.event);

      runtime.activeCall = _ActiveVoiceCall(
        callId: callId,
        buddyId: buddyId,
        interactionId: interactionId,
        model: effectiveModel,
        voice: effectiveVoice,
        startedAt: nowUtc,
        lastActivityAt: nowUtc,
        systemInstruction: baseSystemInstruction,
        tools: toolBundle.declarations,
        mcpHandle: mcpHandle,
      );
      runtime.status = BuddyStatus.onCall;
      runtime.lastError = null;
      if (config.unreadCount > 0) {
        _store.clearBuddyUnread(buddyId);
      }
      _ensureVoiceSweepTimer();
      onBuddyUpdated?.call(_decorate(_requireConfig(buddyId)));
      return BuddyVoiceCallSession(
        callId: callId,
        buddyId: buddyId,
        interactionId: interactionId,
        authToken: authToken,
        webrtcUrl: webrtcUrl,
        model: effectiveModel,
        voice: effectiveVoice,
        startedAt: nowUtc,
      );
    } on Object {
      try {
        await mcpHandle?.close();
      } on Object {
        // Best-effort cleanup.
      }
      rethrow;
    } finally {
      runtime.activeCallStarting = false;
      onIdleChanged?.call();
    }
  }

  /// Executes one Gemini `function_call` on the daemon for an active Buddy call.
  Future<BuddyVoiceToolResult> executeVoiceToolCall(
    String buddyId, {
    required String callId,
    required String toolCallId,
    required String name,
    Map<String, Object?> arguments = const <String, Object?>{},
  }) async {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final _ActiveVoiceCall call = _requireActiveCall(runtime, callId);
    call.lastActivityAt = _now().toUtc();
    call.toolCallCount += 1;

    final String eventToolId = 'voice-$toolCallId';
    final ({int seq, DateTime timestamp, SessionEvent event}) startEvt =
        runtime.store.appendEvent(
          call.callId,
          ToolCallEvent(
            toolCall: ToolCall(
              id: eventToolId,
              title: name,
              kind: _voiceToolKind(name),
              status: ToolCallStatus.running,
              content: const <ToolCallContent>[],
              locations: const <String>[],
              rawInput: arguments.isEmpty ? null : arguments,
            ),
          ),
          visible: true,
          timestamp: _now(),
        );
    onBuddyEvent?.call(buddyId, startEvt.seq, true, startEvt.event);

    String output;
    bool isError = false;
    bool endCall = false;
    try {
      final ({String output, bool isError, bool endCall}) res =
          await _dispatchVoiceTool(
            runtime,
            call,
            name: name,
            arguments: arguments,
          ).timeout(kVoiceToolTimeout);
      output = boundVoiceToolOutput(res.output);
      isError = res.isError;
      endCall = res.endCall;
    } on TimeoutException {
      isError = true;
      output = jsonEncode(<String, Object?>{
        'error':
            'Tool "$name" timed out after ${kVoiceToolTimeout.inSeconds}s',
      });
    } on Object catch (error) {
      isError = true;
      output = boundVoiceToolOutput(
        jsonEncode(<String, Object?>{'error': error.toString()}),
      );
    }

    final ({int seq, DateTime timestamp, SessionEvent event}) finishEvt =
        runtime.store.appendEvent(
          call.callId,
          ToolCallEvent(
            toolCall: ToolCall(
              id: eventToolId,
              title: name,
              kind: _voiceToolKind(name),
              status: isError ? ToolCallStatus.failed : ToolCallStatus.completed,
              content: <ToolCallContent>[
                ToolCallText(
                  text: output.length > 2000
                      ? '${output.substring(0, 2000)}…'
                      : output,
                ),
              ],
              locations: const <String>[],
              rawInput: arguments.isEmpty ? null : arguments,
            ),
          ),
          visible: true,
          timestamp: _now(),
        );
    onBuddyEvent?.call(buddyId, finishEvt.seq, true, finishEvt.event);

    return BuddyVoiceToolResult(
      callId: toolCallId,
      name: name,
      output: output,
      isError: isError,
      endCall: endCall,
    );
  }

  /// Appends finalized transcript segments during an active call.
  int appendVoiceTranscript(
    String buddyId, {
    required String callId,
    required List<BuddyVoiceTranscriptSegment> segments,
  }) {
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final _ActiveVoiceCall call = _requireActiveCall(runtime, callId);
    call.lastActivityAt = _now().toUtc();
    int accepted = 0;
    for (final BuddyVoiceTranscriptSegment seg in segments) {
      if (seg.text.trim().isEmpty) continue;
      call.segments.add(seg);
      accepted += 1;
    }
    return accepted;
  }

  /// Mints a fresh ephemeral token for WebRTC reconnection (or creates a
  /// replacement interaction seeded with the in-call transcript when
  /// [newInteraction] is true).
  Future<BuddyVoiceTokenRefresh> refreshVoiceToken(
    String buddyId, {
    required String callId,
    bool newInteraction = false,
  }) async {
    final StoredBuddyConfig config = _requireConfig(buddyId);
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final _ActiveVoiceCall call = _requireActiveCall(runtime, callId);
    final String? apiKey = resolveGeminiApiKey(
      daemonEnvironment: _store.daemonEnvironment(),
      processEnvironment: _voiceProcessEnvironment,
    );
    if (apiKey == null) {
      throw const DaemonError(
        kErrProviderUnavailable,
        'Gemini API key not configured',
      );
    }

    if (newInteraction) {
      final Buddy decorated = _decorate(config);
      final String background = buildBuddyVoiceSilentSeed(
        buddy: decorated,
        recentMessages: runtime.store.recentMessages(limit: 20),
        watchers: listWatchers(buddyId),
        inCallTranscript: call.segments,
      );
      final String refreshedInstruction = background.isEmpty
          ? call.systemInstruction
          : '${call.systemInstruction}\n\n'
              '=== READ-ONLY BACKGROUND CONTEXT (ALREADY HAPPENED BEFORE NOW) ===\n'
              'Everything below is past reference memory only. Do NOT reply to, '
              'investigate, follow up on, or call tools for any item below '
              'unless the user explicitly asks about it aloud during this call.\n\n'
              '$background\n'
              '=== END READ-ONLY BACKGROUND CONTEXT ===';
      call.interactionId = await _voiceClient.createInteraction(
        apiKey: apiKey,
        model: call.model,
        systemInstruction: refreshedInstruction,
        tools: call.tools,
        voice: call.voice,
      );
    }

    final String authToken = await _voiceClient.mintAuthToken(
      apiKey: apiKey,
      interactionId: call.interactionId,
    );
    call.lastActivityAt = _now().toUtc();
    return BuddyVoiceTokenRefresh(
      interactionId: call.interactionId,
      authToken: authToken,
      webrtcUrl: _voiceClient.webrtcUrlFor(call.interactionId),
    );
  }

  /// Ends an active voice call, persists the coalesced transcript into
  /// `buddy.db`, rotates any warm Buddy harness client so the next text turn
  /// ingests the call, and resumes queued proactive work.
  ///
  /// When [callId] is omitted, closes whichever voice call is currently active
  /// on [buddyId] so a restarted or remote client can recover an orphaned call.
  Future<BuddyTurn> endVoiceCall(
    String buddyId, {
    String? callId,
    String? reason,
    List<BuddyVoiceTranscriptSegment> segments =
        const <BuddyVoiceTranscriptSegment>[],
  }) async {
    final StoredBuddyConfig config = _requireConfig(buddyId);
    final _BuddyRuntime runtime = _requireRuntime(buddyId);
    final _ActiveVoiceCall call = callId == null
        ? _requireAnyActiveCall(runtime)
        : _requireActiveCall(runtime, callId);
    if (call.ending) {
      throw const DaemonError(kErrConflict, 'Voice call is already ending');
    }
    call.ending = true;
    for (final BuddyVoiceTranscriptSegment seg in segments) {
      if (seg.text.trim().isEmpty) continue;
      call.segments.add(seg);
    }

    runtime.activeCall = null;
    try {
      await call.mcpHandle?.close();
    } on Object {
      // Best-effort cleanup.
    }

    final DateTime finishedAt = _now().toUtc();
    final Duration duration = finishedAt.difference(call.startedAt);
    final List<({String speaker, String text})> coalesced =
        coalesceVoiceTranscript(call.segments);
    final bool spoke = coalesced.isNotEmpty || call.toolCallCount > 0;

    final String messageText = formatVoiceCallMessage(
      buddyName: config.name,
      model: call.model,
      duration: duration,
      turns: coalesced,
      reason: reason,
    );
    if (spoke) {
      runtime.store.insertMessage(
        role: 'buddy',
        content: messageText,
        source: BuddyTurnSource.voiceCall.wire,
        turnId: call.callId,
        createdAt: finishedAt,
      );
    }

    final List<String> details = formatVoiceCallActivityDetails(
      buddyName: config.name,
      turns: coalesced,
      toolCallsRun: call.toolCallCount,
    );
    final ({int seq, DateTime timestamp, SessionEvent event}) doneEvt =
        runtime.store.appendEvent(
          call.callId,
          AgentActivityEvent(
            activity: AgentActivity(
              id: 'buddy-voice-${call.callId}',
              kind: 'buddy_voice_call',
              title: 'Voice call · ${formatVoiceDuration(duration)}',
              status: AgentActivityStatus.completed,
              details: details,
            ),
          ),
          visible: true,
          timestamp: finishedAt,
        );
    onBuddyEvent?.call(buddyId, doneEvt.seq, true, doneEvt.event);

    final ({int seq, DateTime timestamp, SessionEvent event}) completeEvt =
        runtime.store.appendEvent(
          call.callId,
          const TurnCompleteEvent(stopReason: 'end_turn'),
          visible: true,
          timestamp: finishedAt,
        );
    onBuddyEvent?.call(buddyId, completeEvt.seq, true, completeEvt.event);

    final String? estimatedCost = call.model == kDefaultBuddyVoiceModel
        ? (duration.inSeconds.clamp(0, 86400) * 0.09 / 60.0).toStringAsFixed(4)
        : null;
    runtime.store.finishTurn(
      id: call.callId,
      providerSessionId: call.interactionId,
      model: call.model,
      spoke: spoke,
      status: 'completed',
      cost: estimatedCost,
      finishedAt: finishedAt,
    );

    // Rotate any warm regular harness client so its next turn starts fresh
    // with buildFreshSessionContextPrefix() containing the voice transcript.
    await _disposeLiveClient(runtime);

    runtime.lastTurnAt = finishedAt;
    if (!_disposed && _runtimes.containsKey(buddyId)) {
      final StoredBuddyConfig current = _requireConfig(buddyId);
      runtime.status = current.paused ? BuddyStatus.paused : BuddyStatus.idle;
      onBuddyUpdated?.call(_decorate(current));
      onIdleChanged?.call();
      unawaited(_drainQueue(buddyId));
    }

    final BuddyTurn finalized = BuddyTurn(
      id: call.callId,
      providerSessionId: call.interactionId,
      providerId: 'gemini_live',
      model: call.model,
      source: BuddyTurnSource.voiceCall,
      spoke: spoke,
      status: 'completed',
      cost: estimatedCost,
      startedAt: call.startedAt,
      finishedAt: finishedAt,
    );
    _maybeCancelVoiceSweepTimer();
    return finalized;
  }

  /// Sweeps abandoned voice calls that have exceeded [_voiceOrphanTimeout].
  /// Exposed so tests can drive orphan cleanup deterministically.
  Future<void> sweepOrphanVoiceCallsOnce() async {
    if (_disposed) return;
    final DateTime nowUtc = _now().toUtc();
    for (final _BuddyRuntime runtime in _runtimes.values.toList()) {
      final _ActiveVoiceCall? call = runtime.activeCall;
      if (call == null || call.ending) continue;
      if (nowUtc.difference(call.lastActivityAt) >= _voiceOrphanTimeout) {
        try {
          await endVoiceCall(
            runtime.id,
            callId: call.callId,
            reason: 'timed out',
          );
        } on Object {
          // Best-effort sweep.
        }
      }
    }
  }

  void _ensureVoiceSweepTimer() {
    _voiceSweepTimer ??= Timer.periodic(
      const Duration(seconds: 60),
      (_) => unawaited(sweepOrphanVoiceCallsOnce()),
    );
  }

  void _maybeCancelVoiceSweepTimer() {
    if (_runtimes.values.every((_BuddyRuntime r) => r.activeCall == null)) {
      _voiceSweepTimer?.cancel();
      _voiceSweepTimer = null;
    }
  }

  _ActiveVoiceCall _requireActiveCall(_BuddyRuntime runtime, String callId) {
    final _ActiveVoiceCall? active = runtime.activeCall;
    if (active == null || active.callId != callId) {
      throw DaemonError(kErrNotFound, 'Unknown or ended voice call: $callId');
    }
    return active;
  }

  _ActiveVoiceCall _requireAnyActiveCall(_BuddyRuntime runtime) {
    final _ActiveVoiceCall? active = runtime.activeCall;
    if (active == null) {
      throw DaemonError(
        kErrNotFound,
        'No active voice call for buddy: ${runtime.id}',
      );
    }
    return active;
  }

  Future<({String output, bool isError, bool endCall})> _dispatchVoiceTool(
    _BuddyRuntime runtime,
    _ActiveVoiceCall call, {
    required String name,
    required Map<String, Object?> arguments,
  }) async {
    switch (name) {
      case 'search_buddy_messages':
        final String query = (arguments['query'] as String? ?? '').trim();
        if (query.isEmpty) {
          return (
            output: jsonEncode(<String, Object?>{'error': 'query is required'}),
            isError: true,
            endCall: false,
          );
        }
        final int limit = _intArg(arguments['limit'], fallback: 10, min: 1, max: 30);
        final List<BuddyMessageRecord> hits = runtime.store.searchMessages(
          query,
          limit: limit,
        );
        return (
          output: jsonEncode(<String, Object?>{
            'messages': <Map<String, Object?>>[
              for (final BuddyMessageRecord m in hits)
                <String, Object?>{
                  'id': m.id,
                  'role': m.role,
                  'source': m.source,
                  'content': m.content,
                  'createdAt': m.createdAt.toUtc().toIso8601String(),
                },
            ],
          }),
          isError: false,
          endCall: false,
        );
      case 'get_buddy_messages':
        final int? beforeId = _optionalIntArg(arguments['before_id']);
        final int limit = _intArg(arguments['limit'], fallback: 15, min: 1, max: 50);
        final List<BuddyMessageRecord> rows = runtime.store.recentMessages(
          limit: limit,
          beforeId: beforeId,
        );
        return (
          output: jsonEncode(<String, Object?>{
            'messages': <Map<String, Object?>>[
              for (final BuddyMessageRecord m in rows)
                <String, Object?>{
                  'id': m.id,
                  'role': m.role,
                  'source': m.source,
                  'content': m.content,
                  'createdAt': m.createdAt.toUtc().toIso8601String(),
                },
            ],
          }),
          isError: false,
          endCall: false,
        );
      case 'list_buddy_tables':
        return (
          output: jsonEncode(<String, Object?>{
            'tables': runtime.store.listTables(),
          }),
          isError: false,
          endCall: false,
        );
      case 'query_buddy_db':
        final String sql = (arguments['sql'] as String? ?? '').trim();
        if (sql.isEmpty) {
          return (
            output: jsonEncode(<String, Object?>{'error': 'sql is required'}),
            isError: true,
            endCall: false,
          );
        }
        final int maxRows = _intArg(
          arguments['max_rows'],
          fallback: 30,
          min: 1,
          max: 100,
        );
        final Map<String, Object?> result = runtime.store.runReadOnlyQuery(
          sql,
          maxRows: maxRows,
        );
        return (output: jsonEncode(result), isError: false, endCall: false);
      case 'upsert_memo':
        final String content = (arguments['content'] as String? ?? '').trim();
        final String? key = arguments['key'] as String?;
        final int? id = _optionalIntArg(arguments['id']);
        final String? rawExpires = arguments['expires_at'] as String?;
        DateTime? expiresAt;
        if (rawExpires != null && rawExpires.trim().isNotEmpty) {
          expiresAt = DateTime.parse(rawExpires.trim()).toUtc();
        }
        final BuddyMemo memo = upsertMemo(
          runtime.id,
          id: id,
          key: key,
          content: content,
          expiresAt: expiresAt,
        );
        return (
          output: jsonEncode(<String, Object?>{'memo': memo.toJson()}),
          isError: false,
          endCall: false,
        );
      case 'delete_memo':
        final int? memoId = _optionalIntArg(arguments['memo_id']);
        if (memoId == null) {
          return (
            output: jsonEncode(<String, Object?>{'error': 'memo_id is required'}),
            isError: true,
            endCall: false,
          );
        }
        deleteMemo(runtime.id, memoId);
        return (
          output: jsonEncode(<String, Object?>{'deleted': memoId}),
          isError: false,
          endCall: false,
        );
      case 'list_watchers':
        final List<BuddyWatcher> watchers = listWatchers(runtime.id);
        return (
          output: jsonEncode(<String, Object?>{
            'watchers': <Map<String, Object?>>[
              for (final BuddyWatcher w in watchers)
                <String, Object?>{
                  'id': w.id,
                  'name': w.name,
                  'enabled': w.enabled,
                  'approved': w.approved,
                  'lastMatched': w.lastMatched,
                  'lastCheckedAt': w.lastCheckedAt?.toUtc().toIso8601String(),
                  'lastTriggeredAt':
                      w.lastTriggeredAt?.toUtc().toIso8601String(),
                  'lastOutput': w.lastOutput,
                },
            ],
          }),
          isError: false,
          endCall: false,
        );
      case 'end_call':
        final String? reason = arguments['reason'] as String?;
        return (
          output: jsonEncode(<String, Object?>{
            'ok': true,
            'ending': true,
            if (reason != null && reason.trim().isNotEmpty)
              'reason': reason.trim(),
          }),
          isError: false,
          endCall: true,
        );
      default:
        final BuddyVoiceMcpHandle? mcp = call.mcpHandle;
        if (mcp == null) {
          return (
            output: jsonEncode(<String, Object?>{
              'error': 'Unknown voice tool: $name',
            }),
            isError: true,
            endCall: false,
          );
        }
        final Map<String, Object?> raw = await mcp.callTool(name, arguments);
        final ({String output, bool isError}) formatted =
            formatMcpToolResultForVoice(raw);
        return (
          output: formatted.output,
          isError: formatted.isError,
          endCall: false,
        );
    }
  }

  static String _voiceToolKind(String name) => switch (name) {
    'search_buddy_messages' ||
    'search_projects' ||
    'search_sessions' ||
    'discover_mcp_tools' => 'search',
    'get_buddy_messages' ||
    'list_buddy_tables' ||
    'query_buddy_db' ||
    'list_watchers' ||
    'read_session_transcript' => 'read',
    'upsert_memo' || 'delete_memo' => 'edit',
    'start_session' || 'send_session_message' => 'execute',
    _ => 'other',
  };

  static int _intArg(
    Object? raw, {
    required int fallback,
    required int min,
    required int max,
  }) {
    if (raw is int) return raw.clamp(min, max);
    if (raw is num) return raw.toInt().clamp(min, max);
    return fallback;
  }

  static int? _optionalIntArg(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return null;
  }

  // -------------------------------------------------------------------------
  // Turn queue & execution
  // -------------------------------------------------------------------------

  Future<void> _drainQueue(String buddyId) async {
    if (_disposed) return;
    final _BuddyRuntime? runtime = _runtimes[buddyId];
    if (runtime == null ||
        runtime.running ||
        runtime.activeCallStarting ||
        runtime.activeCall != null) {
      return;
    }
    final StoredBuddyConfig? config = _store.getBuddyConfig(buddyId);
    if (config == null) return;

    if (runtime.pendingUserTurns.isNotEmpty) {
      final _PendingUserTurn next = runtime.pendingUserTurns.removeFirst();
      await _runTurn(
        runtime,
        config,
        source: BuddyTurnSource.user,
        userTurn: next,
      );
      if (!_disposed && _runtimes.containsKey(buddyId)) {
        unawaited(_drainQueue(buddyId));
      }
      return;
    }

    if (runtime.pendingSubSessions.isNotEmpty) {
      if (config.paused) {
        runtime.pendingSubSessions.clear();
        return;
      }
      final List<SubSessionFinishedEvent> batch =
          List<SubSessionFinishedEvent>.of(runtime.pendingSubSessions);
      runtime.pendingSubSessions.clear();
      await _runTurn(
        runtime,
        config,
        source: BuddyTurnSource.subSession,
        finishedSubSessions: batch,
      );
      if (!_disposed && _runtimes.containsKey(buddyId)) {
        unawaited(_drainQueue(buddyId));
      }
      return;
    }

    if (runtime.pendingWatchers.isNotEmpty) {
      if (config.paused) {
        runtime.pendingWatchers.clear();
        return;
      }
      final List<FiredWatcherEvent> batch = List<FiredWatcherEvent>.of(
        runtime.pendingWatchers,
      );
      runtime.pendingWatchers.clear();
      await _runTurn(
        runtime,
        config,
        source: BuddyTurnSource.watcher,
        firedWatchers: batch,
      );
      if (!_disposed && _runtimes.containsKey(buddyId)) {
        unawaited(_drainQueue(buddyId));
      }
      return;
    }

    if (runtime.pendingHeartbeat) {
      runtime.pendingHeartbeat = false;
      if (config.paused) return;
      await _runTurn(runtime, config, source: BuddyTurnSource.heartbeat);
      if (!_disposed && _runtimes.containsKey(buddyId)) {
        unawaited(_drainQueue(buddyId));
      }
      return;
    }

    if (runtime.pendingReflection != null) {
      final BuddyRedundancyReport report = runtime.pendingReflection!;
      runtime.pendingReflection = null;
      // Only run efficiency reflection on an already-warm session; never spin
      // up a cold session just to reflect.
      if (config.paused ||
          runtime.client == null ||
          runtime.client!.isClosed ||
          _needsRotation(runtime, config, _now().toUtc())) {
        return;
      }
      await _runTurn(
        runtime,
        config,
        source: BuddyTurnSource.reflection,
        reflectionReport: report,
      );
      if (!_disposed && _runtimes.containsKey(buddyId)) {
        unawaited(_drainQueue(buddyId));
      }
    }
  }

  Future<void> _runTurn(
    _BuddyRuntime runtime,
    StoredBuddyConfig config, {
    required BuddyTurnSource source,
    _PendingUserTurn? userTurn,
    List<FiredWatcherEvent> firedWatchers = const <FiredWatcherEvent>[],
    List<SubSessionFinishedEvent> finishedSubSessions =
        const <SubSessionFinishedEvent>[],
    BuddyRedundancyReport? reflectionReport,
  }) async {
    final DateTime startedAt = _now().toUtc();
    final String turnId = _uuid.v4().replaceAll('-', '').substring(0, 16);
    final bool isProactive = source != BuddyTurnSource.user;
    final bool alwaysSilent = source == BuddyTurnSource.reflection;
    final int preTurnMaxMessageId = runtime.store.maxMessageId();
    final int preTurnDataVersion = runtime.store.dataVersion();

    final String? primaryWatcherId = switch (source) {
      BuddyTurnSource.watcher when firedWatchers.isNotEmpty =>
        firedWatchers.first.watcherId,
      BuddyTurnSource.subSession when finishedSubSessions.isNotEmpty =>
        finishedSubSessions.first.sessionId,
      _ => null,
    };
    final String? primaryWatcherName = switch (source) {
      BuddyTurnSource.watcher when firedWatchers.isNotEmpty =>
        firedWatchers.map((FiredWatcherEvent e) => e.watcherName).join(', '),
      BuddyTurnSource.subSession when finishedSubSessions.isNotEmpty =>
        finishedSubSessions
            .map((SubSessionFinishedEvent e) => e.title)
            .join(', '),
      _ => null,
    };
    final String originTitle = switch (source) {
      BuddyTurnSource.heartbeat => 'Heartbeat check-in',
      BuddyTurnSource.watcher =>
        'Watcher · ${primaryWatcherName ?? 'trigger'}',
      BuddyTurnSource.subSession =>
        'Sub-session · ${primaryWatcherName ?? 'finished'}',
      BuddyTurnSource.reflection => 'Efficiency reflection',
      BuddyTurnSource.voiceCall => 'Voice call',
      BuddyTurnSource.user => 'User',
    };
    final String shortOrigin = switch (source) {
      BuddyTurnSource.heartbeat => 'Heartbeat',
      BuddyTurnSource.watcher => 'Watcher',
      BuddyTurnSource.subSession => 'Sub-session',
      BuddyTurnSource.reflection => 'Reflection',
      BuddyTurnSource.voiceCall => 'Voice call',
      BuddyTurnSource.user => 'User',
    };
    final String originKind = switch (source) {
      BuddyTurnSource.heartbeat => 'buddy_heartbeat',
      BuddyTurnSource.watcher => 'buddy_watcher',
      BuddyTurnSource.subSession => 'buddy_sub_session',
      BuddyTurnSource.reflection => 'buddy_reflection',
      BuddyTurnSource.voiceCall => 'buddy_voice_call',
      BuddyTurnSource.user => 'buddy_user',
    };

    runtime.running = true;
    runtime.cancelling = false;
    runtime.activeTurnId = turnId;
    runtime.activeTurnSource = source;
    runtime.activeTurnLabel = isProactive ? originTitle : null;
    runtime.activeTurnStartedAt = startedAt;
    runtime.activeTurnSpoke = false;
    runtime.toolCalls.clear();
    runtime.idleDisposeTimer?.cancel();
    runtime.lastError = null;
    runtime.status = isProactive ? BuddyStatus.checking : BuddyStatus.running;
    onBuddyUpdated?.call(_decorate(config));
    onIdleChanged?.call();

    runtime.store.insertTurn(
      BuddyTurn(
        id: turnId,
        providerSessionId: runtime.providerSessionId,
        providerId: config.providerId,
        model: config.model,
        source: source,
        watcherId: primaryWatcherId,
        watcherName: primaryWatcherName,
        spoke: false,
        status: 'running',
        startedAt: startedAt,
      ),
    );

    final List<({int seq, SessionEvent event})> bufferedProactiveEvents =
        <({int seq, SessionEvent event})>[];
    // For proactive turns, record an activity header (initially hidden until
    // Buddy decides to speak, or shown when user enables quiet-checks view).
    final String originActivityId = 'buddy-origin-$turnId';
    if (isProactive) {
      final ({int seq, DateTime timestamp, SessionEvent event}) originEvt =
          runtime.store.appendEvent(
            turnId,
            AgentActivityEvent(
              activity: AgentActivity(
                id: originActivityId,
                kind: originKind,
                title: originTitle,
                status: AgentActivityStatus.running,
              ),
            ),
            visible: false,
            timestamp: startedAt,
          );
      bufferedProactiveEvents.add((seq: originEvt.seq, event: originEvt.event));
      onBuddyEvent?.call(runtime.id, originEvt.seq, false, originEvt.event);
    }

    bool flushedProactive = !isProactive;
    final StringBuffer assistantText = StringBuffer();
    final Map<String, StringBuffer> messagesById = <String, StringBuffer>{};
    final List<String> messageOrder = <String>[];
    String? syntheticMessageId;
    String? syntheticThoughtId;
    String? lastAssistantMessageId;
    final Set<String> activityIds = <String>{};
    UsageInfo? lastUsage;
    String finalStatus = 'completed';

    String contentId(String? providerId, {required bool thought}) {
      if (thought) {
        syntheticMessageId = null;
      } else {
        syntheticThoughtId = null;
      }
      if (providerId != null && providerId.isNotEmpty) return providerId;
      if (thought) {
        return syntheticThoughtId ??= 'thought-$turnId-${_uuid.v4()}';
      }
      return syntheticMessageId ??= 'msg-$turnId-${_uuid.v4()}';
    }

    void breakSyntheticContent() {
      syntheticMessageId = null;
      syntheticThoughtId = null;
    }

    void flushProactiveNow() {
      if (flushedProactive) return;
      flushedProactive = true;
      runtime.activeTurnSpoke = true;
      runtime.store.markTurnEventsVisible(turnId, true);
      for (final ({int seq, SessionEvent event}) buffered
          in bufferedProactiveEvents) {
        onBuddyEvent?.call(runtime.id, buffered.seq, true, buffered.event);
      }
      bufferedProactiveEvents.clear();
    }

    void recordAndEmit(SessionEvent event, {bool forceBuffer = false}) {
      final bool visibleNow = flushedProactive && !forceBuffer;
      final ({int seq, DateTime timestamp, SessionEvent event}) persisted =
          runtime.store.appendEvent(
            turnId,
            event,
            visible: visibleNow,
            timestamp: _now(),
          );
      if (visibleNow) {
        onBuddyEvent?.call(runtime.id, persisted.seq, true, persisted.event);
      } else {
        bufferedProactiveEvents.add((seq: persisted.seq, event: persisted.event));
        // Still notify listeners with visible=false so "show quiet checks"
        // views can update live.
        onBuddyEvent?.call(runtime.id, persisted.seq, false, persisted.event);
      }
    }

    void updateActiveTurnLabel(String nextLabel) {
      if (!isProactive || flushedProactive || _disposed) return;
      if (runtime.activeTurnLabel == nextLabel) return;
      runtime.activeTurnLabel = nextLabel;
      final StoredBuddyConfig? cfg = _store.getBuddyConfig(runtime.id);
      if (cfg != null) {
        onBuddyUpdated?.call(_decorate(cfg));
      }
    }

    String latestNonEmptyMessage() {
      for (int i = messageOrder.length - 1; i >= 0; i--) {
        final String candidate = messagesById[messageOrder[i]]!
            .toString()
            .trim();
        if (candidate.isNotEmpty) return candidate;
      }
      return '';
    }

    bool lastSubstantiveWasMessage = false;
    bool stalledAfterReply = false;
    bool stalledOnInactivity = false;
    bool promptSettled = false;
    Timer? watchdogTimer;
    final Completer<void> promptSettledSignal = Completer<void>();
    final Completer<PromptResult> promptAbort = Completer<PromptResult>();

    void cancelWatchdog() {
      watchdogTimer?.cancel();
      watchdogTimer = null;
    }

    String inactivityTimeoutMessage() =>
        'Proactive turn timed out after '
        '${_formatWatchdogDuration(_proactiveInactivityTimeout)} '
        'with no activity (a tool or background command may have hung).';

    void onWatchdogFired({required bool afterReply}) {
      watchdogTimer = null;
      if (_disposed ||
          promptSettled ||
          stalledAfterReply ||
          stalledOnInactivity) {
        return;
      }
      if (afterReply) {
        stalledAfterReply = true;
      } else {
        stalledOnInactivity = true;
      }
      unawaited(() async {
        final AgentClient? liveClient = runtime.client;
        final String? sid = runtime.providerSessionId;
        if (liveClient != null && !liveClient.isClosed && sid != null) {
          try {
            await liveClient.cancel(sid);
          } on Object {
            // Best-effort cancel before recycling wedged process.
          }
        }
        if (!promptSettled && _stallCancelGrace > Duration.zero) {
          await Future.any<void>(<Future<void>>[
            promptSettledSignal.future,
            Future<void>.delayed(_stallCancelGrace),
          ]);
        }
        await _disposeLiveClient(runtime);
        if (!promptAbort.isCompleted) {
          if (afterReply) {
            promptAbort.complete(const PromptResult(stopReason: 'end_turn'));
          } else {
            promptAbort.completeError(
              TimeoutException(inactivityTimeoutMessage()),
            );
          }
        }
      }());
    }

    void resetWatchdog() {
      if (!isProactive ||
          _disposed ||
          promptSettled ||
          stalledAfterReply ||
          stalledOnInactivity) {
        return;
      }
      cancelWatchdog();
      final String latest = latestNonEmptyMessage();
      final bool hasFinalReply =
          !alwaysSilent &&
          lastSubstantiveWasMessage &&
          latest.isNotEmpty &&
          !isNoReplyReply(latest);
      if (hasFinalReply && _postReplyStallTimeout > Duration.zero) {
        watchdogTimer = Timer(
          _postReplyStallTimeout,
          () => onWatchdogFired(afterReply: true),
        );
      } else if (_proactiveInactivityTimeout > Duration.zero) {
        watchdogTimer = Timer(
          _proactiveInactivityTimeout,
          () => onWatchdogFired(afterReply: false),
        );
      }
    }

    StreamSubscription<AcpSessionUpdate>? turnSub;
    try {
      final bool rotated = _needsRotation(runtime, config, startedAt);
      String? preamble;
      if (rotated) {
        preamble = await _ensureFreshSession(runtime, config, probeOnly: false);
      }
      final StoredBuddyConfig liveConfig = _requireConfig(runtime.id);
      final AgentClient client = runtime.client!;
      final String providerSessionId = runtime.providerSessionId!;

      final String bodyText = switch (source) {
        BuddyTurnSource.user => userTurn!.text,
        BuddyTurnSource.heartbeat => buildHeartbeatPrompt(
          now: startedAt,
          lastVisibleAt: runtime.store.latestVisibleMessage()?.createdAt,
        ),
        BuddyTurnSource.watcher => buildWatcherPrompt(
          fired: firedWatchers,
          now: startedAt,
        ),
        BuddyTurnSource.subSession => buildSubSessionPrompt(
          finished: finishedSubSessions,
          now: startedAt,
        ),
        BuddyTurnSource.reflection => buildReflectionPrompt(
          report: reflectionReport!,
          dbPath: runtime.store.dbPath,
          now: startedAt,
        ),
        BuddyTurnSource.voiceCall => '',
      };

      final String promptText;
      if (rotated) {
        final BuddyMessageRecord? lastBuddy = runtime.store
            .latestBuddyMessage();
        final int indexLimit = source == BuddyTurnSource.user
            ? kFreshSessionIndexLimitUser
            : kFreshSessionIndexLimitProactive;
        final List<BuddyMessageRecord> recentMessages = lastBuddy == null
            ? const <BuddyMessageRecord>[]
            : runtime.store.recentMessagesBefore(
                lastBuddy.id,
                limit: indexLimit,
              );
        final List<BuddyMessageRecord> priorUnseen = runtime.store
            .unseenUserMessagesSince(
              lastBuddy?.id,
              excludeMessageId: userTurn?.messageId,
            );
        final String contextPrefix = buildFreshSessionContextPrefix(
          lastBuddyMessage: lastBuddy,
          recentMessages: recentMessages,
          priorUnseenUserMessages: priorUnseen,
          now: startedAt,
        );
        promptText = <String>[
          if (preamble != null && preamble.isNotEmpty) preamble,
          contextPrefix,
          bodyText,
        ].join('\n\n');
      } else {
        promptText = bodyText;
      }

      final List<Map<String, Object?>> promptBlocks = <Map<String, Object?>>[
        if (promptText.isNotEmpty ||
            userTurn == null ||
            userTurn.preparedAttachments.isEmpty)
          <String, Object?>{'type': 'text', 'text': promptText},
        if (userTurn != null)
          ..._attachmentPromptBlocks(
            runtime,
            client,
            userTurn.preparedAttachments,
          ),
      ];

      turnSub = client.sessionUpdates(providerSessionId).listen((
        AcpSessionUpdate update,
      ) {
        switch (update) {
          case AcpAgentMessageChunk(:final text, :final messageId):
            final String resolvedId = contentId(messageId, thought: false);
            if (lastAssistantMessageId != null &&
                lastAssistantMessageId != resolvedId &&
                assistantText.isNotEmpty) {
              assistantText.write('\n\n');
            }
            lastAssistantMessageId = resolvedId;
            assistantText.write(text);
            messagesById.putIfAbsent(resolvedId, () {
              messageOrder.add(resolvedId);
              return StringBuffer();
            }).write(text);
            lastSubstantiveWasMessage = true;
            if (isProactive && !alwaysSilent) {
              final String latest = latestNonEmptyMessage();
              if (latest.length > kBuddyNoReplySentinel.length &&
                  !isNoReplyReply(latest)) {
                updateActiveTurnLabel('$shortOrigin · Writing reply…');
              }
            }
            resetWatchdog();
            // Buffer proactive turns (heartbeat, watcher, sub_session,
            // reflection) until completion so pre-tool commentary never leaks
            // into visible chat when the final reply is NO_REPLY.
            recordAndEmit(
              AgentMessageChunkEvent(text: text, messageId: resolvedId),
              forceBuffer: alwaysSilent || !flushedProactive,
            );
          case AcpAgentThoughtChunk(:final text, :final messageId):
            lastSubstantiveWasMessage = false;
            resetWatchdog();
            recordAndEmit(
              AgentThoughtChunkEvent(
                text: text,
                messageId: contentId(messageId, thought: true),
              ),
              forceBuffer: !flushedProactive,
            );
          case AcpToolCall(:final toolCall):
            breakSyntheticContent();
            lastSubstantiveWasMessage = false;
            final ToolCall mapped = toolCallFromAcp(
              toolCall,
              cwd: runtime.store.workspaceDir,
            );
            runtime.toolCalls[mapped.id] = mapped;
            updateActiveTurnLabel(
              _formatActiveToolLabel(shortOrigin, mapped.title),
            );
            resetWatchdog();
            recordAndEmit(
              ToolCallEvent(toolCall: boundInitialToolCallForEmit(mapped)),
              forceBuffer: !flushedProactive,
            );
          case AcpToolCallUpdate():
            final ToolCall? prior = runtime.toolCalls[update.toolCallId];
            if (prior == null) breakSyntheticContent();
            final ToolCall merged = prior != null
                ? mergeToolCallUpdate(
                    prior,
                    update,
                    cwd: runtime.store.workspaceDir,
                  )
                : toolCallFromAcpUpdate(
                    update.toolCallId,
                    update.fields,
                    cwd: runtime.store.workspaceDir,
                  );
            runtime.toolCalls[merged.id] = merged;
            resetWatchdog();
            recordAndEmit(
              ToolCallEvent(toolCall: trimToolCallUpdateForEmit(merged)),
              forceBuffer: !flushedProactive,
            );
          case AcpPlan():
            breakSyntheticContent();
            lastSubstantiveWasMessage = false;
            resetWatchdog();
            recordAndEmit(
              planEventFromAcp(update),
              forceBuffer: !flushedProactive,
            );
          case AcpUsageUpdate():
            final UsageEvent usageEvt = usageEventFromAcp(update);
            final UsageInfo mapped = usageEvt.usage;
            lastUsage = mapped;
            if (mapped.contextUsedTokens != null) {
              runtime.sessionContextTokens = mapped.contextUsedTokens!;
            } else {
              runtime.sessionContextTokens +=
                  mapped.inputTokens + mapped.outputTokens;
            }
            if (mapped.contextLimitTokens != null) {
              runtime.sessionContextLimit = mapped.contextLimitTokens;
            }
            resetWatchdog();
            recordAndEmit(
              usageEvt,
              forceBuffer: !flushedProactive,
            );
          case AcpAgentActivityUpdate(
            :final id,
            :final kind,
            :final title,
            :final status,
            :final details,
          ):
            if (activityIds.add(id)) breakSyntheticContent();
            resetWatchdog();
            final AgentActivityStatus mappedStatus = switch (status) {
              'completed' => AgentActivityStatus.completed,
              'failed' => AgentActivityStatus.failed,
              _ => AgentActivityStatus.running,
            };
            recordAndEmit(
              AgentActivityEvent(
                activity: AgentActivity(
                  id: id,
                  kind: kind,
                  title: title,
                  status: mappedStatus,
                  details: details,
                ),
              ),
              forceBuffer: !flushedProactive,
            );
          default:
            break;
        }
      });

      runtime.abortActivePrompt = () {
        if (!promptAbort.isCompleted) {
          promptAbort.complete(const PromptResult(stopReason: 'cancelled'));
        }
      };
      resetWatchdog();
      final Future<PromptResult> promptFuture = client.prompt(
        providerSessionId,
        promptBlocks,
      );
      unawaited(
        promptFuture.then(
          (_) {
            promptSettled = true;
            if (!promptSettledSignal.isCompleted) {
              promptSettledSignal.complete();
            }
          },
          onError: (Object _, StackTrace _) {
            promptSettled = true;
            if (!promptSettledSignal.isCompleted) {
              promptSettledSignal.complete();
            }
          },
        ),
      );
      PromptResult result;
      try {
        result = await Future.any<PromptResult>(<Future<PromptResult>>[
          promptFuture,
          promptAbort.future,
        ]);
      } on Object {
        if (stalledAfterReply) {
          result = const PromptResult(stopReason: 'end_turn');
        } else if (stalledOnInactivity) {
          throw TimeoutException(inactivityTimeoutMessage());
        } else if (runtime.cancelling) {
          result = const PromptResult(stopReason: 'cancelled');
        } else {
          rethrow;
        }
      } finally {
        cancelWatchdog();
      }
      if (stalledOnInactivity) {
        await _disposeLiveClient(runtime);
        throw TimeoutException(inactivityTimeoutMessage());
      }
      if (stalledAfterReply) {
        await _disposeLiveClient(runtime);
      }

      final String trimmedReply = assistantText.toString().trim();
      final String finalMessageText = latestNonEmptyMessage();
      final bool cancelled =
          !stalledAfterReply &&
          (runtime.cancelling || result.stopReason == 'cancelled');
      final bool preserveCancelledProactiveReply =
          isProactive &&
          cancelled &&
          !alwaysSilent &&
          lastSubstantiveWasMessage &&
          finalMessageText.isNotEmpty &&
          !isNoReplyReply(finalMessageText);
      final bool nativeSpoke =
          !alwaysSilent &&
          (isProactive
              ? ((!cancelled || preserveCancelledProactiveReply) &&
                    !isNoReplyReply(finalMessageText))
              : trimmedReply.isNotEmpty);

      if (nativeSpoke && !flushedProactive) {
        flushProactiveNow();
      }

      final String spokenNativeText = finalMessageText.isNotEmpty
          ? finalMessageText
          : trimmedReply;

      if (nativeSpoke) {
        runtime.activeTurnSpoke = true;
        runtime.store.insertMessage(
          role: 'buddy',
          content: isProactive ? finalMessageText : trimmedReply,
          source: source.wire,
          watcherId: primaryWatcherId,
          turnId: turnId,
          createdAt: _now(),
        );
      }

      // Detect any rows Buddy inserted directly via SQL into `messages`.
      final List<BuddyMessageRecord> directMessages = alwaysSilent
          ? const <BuddyMessageRecord>[]
          : runtime.store.directBuddyMessagesAfter(
              preTurnMaxMessageId,
              daemonTurnId: turnId,
            );
      final List<String> spokenTexts = <String>[
        if (nativeSpoke && spokenNativeText.isNotEmpty) spokenNativeText,
      ];
      for (final BuddyMessageRecord direct in directMessages) {
        runtime.store.claimDirectMessage(direct.id, turnId);
        runtime.activeTurnSpoke = true;
        spokenTexts.add(direct.content);
        final ({int seq, DateTime timestamp, SessionEvent event}) directEvt =
            runtime.store.appendEvent(
              turnId,
              AgentMessageChunkEvent(
                text: direct.content,
                messageId: 'direct-${direct.id}',
              ),
              visible: true,
              timestamp: _now(),
            );
        onBuddyEvent?.call(runtime.id, directEvt.seq, true, directEvt.event);
      }

      final bool spoke = !alwaysSilent && runtime.activeTurnSpoke;
      if (isProactive) {
        final String doneTitle = switch (source) {
          BuddyTurnSource.heartbeat =>
            spoke ? 'Heartbeat' : 'Heartbeat · nothing new',
          BuddyTurnSource.watcher =>
            'Watcher · ${primaryWatcherName ?? 'trigger'}',
          BuddyTurnSource.subSession =>
            'Sub-session · ${primaryWatcherName ?? 'finished'}',
          BuddyTurnSource.reflection => 'Efficiency reflection',
          BuddyTurnSource.voiceCall => 'Voice call',
          BuddyTurnSource.user => 'User',
        };
        final String doneKind = switch (source) {
          BuddyTurnSource.heartbeat => 'buddy_heartbeat',
          BuddyTurnSource.watcher => 'buddy_watcher',
          BuddyTurnSource.subSession => 'buddy_sub_session',
          BuddyTurnSource.reflection => 'buddy_reflection',
          BuddyTurnSource.voiceCall => 'buddy_voice_call',
          BuddyTurnSource.user => 'buddy_user',
        };
        final ({int seq, DateTime timestamp, SessionEvent event}) doneOrigin =
            runtime.store.appendEvent(
              turnId,
              AgentActivityEvent(
                activity: AgentActivity(
                  id: originActivityId,
                  kind: doneKind,
                  title: doneTitle,
                  status: AgentActivityStatus.completed,
                ),
              ),
              visible: spoke,
              timestamp: _now(),
            );
        onBuddyEvent?.call(runtime.id, doneOrigin.seq, spoke, doneOrigin.event);
      }

      final ({int seq, DateTime timestamp, SessionEvent event}) completeEvt =
          runtime.store.appendEvent(
            turnId,
            TurnCompleteEvent(stopReason: result.stopReason),
            visible: spoke || !isProactive,
            timestamp: _now(),
          );
      onBuddyEvent?.call(
        runtime.id,
        completeEvt.seq,
        spoke || !isProactive,
        completeEvt.event,
      );

      final String pushBody = spokenTexts.join('\n\n').trim();
      if (spoke && !cancelled) {
        _store.incrementBuddyUnread(runtime.id);
        final Buddy updated = _decorate(_requireConfig(runtime.id));
        if (isProactive && pushBody.isNotEmpty) {
          onProactiveReply?.call(updated, pushBody);
        }
        if (pushBody.isNotEmpty) {
          onReply?.call(updated, pushBody);
        }
      }

      runtime.sessionTurnCount += 1;
      runtime.lastTurnAt = _now().toUtc();
      if (source == BuddyTurnSource.heartbeat) {
        runtime.consecutiveHeartbeatErrors = 0;
      }
      finalStatus = result.stopReason == 'cancelled' ? 'cancelled' : 'completed';

      // Refresh advertised model info if it changed during turn.
      runtime.store.finishTurn(
        id: turnId,
        providerSessionId: providerSessionId,
        model: liveConfig.model,
        spoke: spoke,
        status: finalStatus,
        inputTokens: lastUsage?.inputTokens,
        outputTokens: lastUsage?.outputTokens,
        cacheReadTokens: lastUsage?.cacheReadTokens,
        cost: lastUsage?.cost,
        finishedAt: _now(),
      );

      // Queue a warm-cache efficiency reflection if this completed turn showed
      // cross-session tool repetition or heavy unattended proactive work.
      if (source != BuddyTurnSource.reflection &&
          finalStatus == 'completed' &&
          !liveConfig.paused &&
          runtime.pendingReflection == null &&
          runtime.client != null &&
          !runtime.client!.isClosed &&
          !_needsRotation(runtime, liveConfig, _now().toUtc())) {
        final DateTime nowUtc = _now().toUtc();
        final ({DateTime startedAt, bool ranTools})? lastReflection = runtime
            .store
            .lastReflectionTurn();
        final Duration requiredCooldown = (lastReflection?.ranTools ?? true)
            ? _reflectionCooldown
            : _reflectionNoopCooldown;
        final bool cooldownElapsed =
            lastReflection == null ||
            nowUtc.difference(lastReflection.startedAt) >= requiredCooldown;
        if (cooldownElapsed) {
          final List<RecordedBuddyToolCall> recentCalls = runtime.store
              .listRecentToolCalls(
                maxSessions: 10,
                since: nowUtc.subtract(const Duration(days: 7)),
              );
          final List<BuddyMemo> activeMemos = runtime.store.listActiveMemos(
            now: nowUtc,
          );
          runtime.pendingReflection = analyzeBuddyRedundancy(
            recentToolCalls: recentCalls,
            currentSessionId: providerSessionId,
            currentTurnId: turnId,
            triggerSource: source,
            activeMemos: activeMemos,
            heavyProactiveToolThreshold: _reflectionHeavyToolThreshold,
          );
        }
      }
    } on Object catch (error) {
      finalStatus = runtime.cancelling ? 'cancelled' : 'error';
      final String message = error is TimeoutException && error.message != null
          ? error.message!
          : error.toString();
      if (!runtime.cancelling) {
        runtime.lastError = message;
        if (source == BuddyTurnSource.heartbeat) {
          runtime.consecutiveHeartbeatErrors += 1;
        }
        if (!isProactive) {
          onTurnError?.call(_decorate(_requireConfig(runtime.id)), message);
        }
      }
      final ({int seq, DateTime timestamp, SessionEvent event}) errEvt =
          runtime.store.appendEvent(
            turnId,
            runtime.cancelling
                ? const TurnCompleteEvent(stopReason: 'cancelled')
                : SessionErrorEvent(message: message),
            visible: !isProactive || flushedProactive,
            timestamp: _now(),
          );
      onBuddyEvent?.call(
        runtime.id,
        errEvt.seq,
        !isProactive || flushedProactive,
        errEvt.event,
      );
      runtime.store.finishTurn(
        id: turnId,
        providerSessionId: runtime.providerSessionId,
        model: config.model,
        spoke: runtime.activeTurnSpoke,
        status: finalStatus,
        inputTokens: lastUsage?.inputTokens,
        outputTokens: lastUsage?.outputTokens,
        cacheReadTokens: lastUsage?.cacheReadTokens,
        cost: lastUsage?.cost,
        finishedAt: _now(),
      );
      if (runtime.client?.isClosed ?? false) {
        await _disposeLiveClient(runtime);
      }
    } finally {
      cancelWatchdog();
      runtime.cancelForceDisposeTimer?.cancel();
      runtime.cancelForceDisposeTimer = null;
      runtime.abortActivePrompt = null;
      await turnSub?.cancel();
      runtime.running = false;
      runtime.cancelling = false;
      runtime.activeTurnId = null;
      runtime.activeTurnSource = null;
      runtime.activeTurnLabel = null;
      runtime.activeTurnStartedAt = null;

      final StoredBuddyConfig? currentConfig = _store.getBuddyConfig(runtime.id);
      if (currentConfig != null && !_disposed) {
        runtime.status = currentConfig.paused
            ? BuddyStatus.paused
            : (finalStatus == 'error' ? BuddyStatus.error : BuddyStatus.idle);
        _armIdleDisposeTimer(runtime, currentConfig);
        _scheduleHeartbeat(runtime, currentConfig);

        // Check for external SQLite writes (agent editing memos/watchers).
        final int afterDataVersion = runtime.store.dataVersion();
        if (afterDataVersion != preTurnDataVersion ||
            afterDataVersion != runtime.lastObservedDataVersion) {
          runtime.lastObservedDataVersion = afterDataVersion;
          onBuddyMemosUpdated?.call(
            runtime.id,
            runtime.store.listActiveMemos(now: _now()),
          );
          onBuddyWatchersUpdated?.call(runtime.id, listWatchers(runtime.id));
        }
        onBuddyUpdated?.call(_decorate(currentConfig));
      }
      onIdleChanged?.call();
    }
  }

  /// Converts prepared user attachments into ACP/Codex/Ante prompt blocks
  /// (mirroring `SessionEngine._promptBlocks`).
  List<Map<String, Object?>> _attachmentPromptBlocks(
    _BuddyRuntime runtime,
    AgentClient client,
    List<_PreparedBuddyAttachment> attachments,
  ) {
    final List<Map<String, Object?>> blocks = <Map<String, Object?>>[];
    final bool isAcpLike = client is AcpClient || client is FreehandClient;
    for (final _PreparedBuddyAttachment prepared in attachments) {
      final BuddyAttachmentBlob blob = prepared.blob;
      final bool linkInline =
          isAcpLike &&
          prepared.text == null &&
          !isImageMimeType(blob.mimeType) &&
          (client is FreehandClient ||
              blob.mimeType.toLowerCase() != 'application/pdf');
      final String? path =
          prepared.path ??
          (linkInline ? runtime.store.writeAttachmentCopy(blob) : null);
      if (path != null) {
        blocks.add(<String, Object?>{
          'type': 'resource_link',
          'uri': Uri.file(path).toString(),
          'name': blob.name,
          'mimeType': blob.mimeType,
          'size': blob.size,
        });
        continue;
      }
      final String? attachmentText = prepared.text;
      if (attachmentText != null) {
        blocks.add(<String, Object?>{
          'type': 'resource',
          'resource': <String, Object?>{
            'uri':
                'speeddial-attachment:///${blob.id}/'
                '${Uri.encodeComponent(blob.name)}',
            'mimeType': blob.mimeType,
            'text': attachmentText,
          },
        });
        continue;
      }
      if (isImageMimeType(blob.mimeType)) {
        blocks.add(<String, Object?>{
          'type': 'image',
          'mimeType': blob.mimeType,
          'data': base64Encode(blob.data),
        });
        continue;
      }
      blocks.add(<String, Object?>{
        'type': 'resource',
        'resource': <String, Object?>{
          'uri':
              'speeddial-attachment:///${blob.id}/'
              '${Uri.encodeComponent(blob.name)}',
          'mimeType': blob.mimeType,
          'blob': base64Encode(blob.data),
        },
      });
    }
    return blocks;
  }

  static final RegExp _noReplyLinePattern = RegExp(
    r'''^[`*_"'\s]*'''
    '$kBuddyNoReplySentinel'
    r'''[`*_"'\s.!]*$''',
  );

  /// Returns true when a proactive turn's final assistant message is empty,
  /// equals `NO_REPLY` (optionally wrapped in light punctuation/markdown such
  /// as `` `NO_REPLY` `` or `NO_REPLY.`), or ends with a standalone `NO_REPLY`
  /// sentinel line.
  static bool isNoReplyReply(String text) {
    final String trimmed = text.trim();
    if (trimmed.isEmpty) return true;
    if (_noReplyLinePattern.hasMatch(trimmed)) return true;
    final List<String> lines = trimmed.split('\n');
    for (int i = lines.length - 1; i >= 0; i--) {
      final String line = lines[i].trim();
      if (line.isEmpty) continue;
      return _noReplyLinePattern.hasMatch(line);
    }
    return false;
  }

  // -------------------------------------------------------------------------
  // Underlying session lifecycle & rotation
  // -------------------------------------------------------------------------

  bool _needsRotation(
    _BuddyRuntime runtime,
    StoredBuddyConfig config,
    DateTime now,
  ) {
    if (runtime.client == null ||
        runtime.client!.isClosed ||
        runtime.providerSessionId == null ||
        runtime.mcpReloadPending) {
      return true;
    }
    if (runtime.sessionConfigFingerprint != _configFingerprint(config)) {
      return true;
    }
    final DateTime? lastTurn = runtime.lastTurnAt;
    if (lastTurn != null &&
        now.difference(lastTurn) >= Duration(minutes: config.sessionIdleMinutes)) {
      return true;
    }
    if (config.maxContextTokens > 0 &&
        runtime.sessionContextTokens >= config.maxContextTokens) {
      return true;
    }
    if (runtime.sessionContextLimit != null &&
        runtime.sessionContextLimit! > 0 &&
        runtime.sessionContextTokens >=
            (runtime.sessionContextLimit! * 0.6).floor()) {
      return true;
    }
    if (config.maxSessionTurns > 0 &&
        runtime.sessionTurnCount >= config.maxSessionTurns) {
      return true;
    }
    return false;
  }

  /// Starts a fresh underlying provider session. Returns a preamble string to
  /// prepend to the first prompt when the provider does not support native
  /// boot system-prompt injection, or null when injected natively.
  Future<String?> _ensureFreshSession(
    _BuddyRuntime runtime,
    StoredBuddyConfig config, {
    required bool probeOnly,
  }) async {
    await _disposeLiveClient(runtime);
    final ProviderSpec spec = _requireProvider(config.providerId);
    final DateTime nowUtc = _now().toUtc();
    final Buddy decorated = _decorate(config);
    final List<BuddyMemo> memos = runtime.store.listActiveMemos(now: nowUtc);
    final String buddySystemPrompt = buildBuddySystemPrompt(
      buddy: decorated,
      memos: memos,
      now: nowUtc,
    );
    final bool useNativeSystemPrompt = _supportsNativeSystemPrompt(spec);
    final String? nativeAppend = useNativeSystemPrompt
        ? <String>[
            if (spec.systemPromptAppend case final String base
                when base.isNotEmpty)
              base,
            buddySystemPrompt,
          ].join('\n\n')
        : spec.systemPromptAppend;

    if (!probeOnly) {
      runtime.status = BuddyStatus.waking;
      onBuddyUpdated?.call(_decorate(config));
    }

    final Map<String, String> managedEnv = _store.daemonEnvironment();
    final Map<String, String>? env = managedEnv.isEmpty ? null : managedEnv;

    Future<String> permissionHandler(
      String providerSessionId,
      String? toolCallId,
      String title,
      List<PermissionOptionData> options,
    ) async {
      // Buddy always runs in yolo mode; auto-allow any fallback request.
      for (final String preferred in const <String>[
        'allow_always',
        'allow_once',
      ]) {
        for (final PermissionOptionData option in options) {
          if (option.kind == preferred) return option.optionId;
        }
      }
      return options.isNotEmpty ? options.first.optionId : 'allow_once';
    }

    Future<String> questionHandler(
      String? toolCallId,
      List<UserQuestion> questions,
      Future<void> expired,
    ) async {
      // Unattended or Buddy turns never stall waiting on interactive modals.
      return 'dismiss';
    }

    Future<String> readTextFile(String providerSessionId, String rawPath) async {
      final String resolved = _resolveBuddyFile(
        runtime.store.workspaceDir,
        rawPath,
      );
      return File(resolved).readAsString();
    }

    Future<void> writeTextFile(
      String providerSessionId,
      String rawPath,
      String content,
    ) async {
      final String resolved = _resolveBuddyFile(
        runtime.store.workspaceDir,
        rawPath,
      );
      await File(resolved).writeAsString(content);
    }

    final AgentClient client =
        _agentSpawner?.call(
          spec: spec,
          cwd: runtime.store.workspaceDir,
          environment: env,
          systemPromptAppend: nativeAppend,
          requestPermission: permissionHandler,
          requestQuestions: questionHandler,
          readTextFile: readTextFile,
          writeTextFile: writeTextFile,
        ) ??
        _spawnDefaultAgent(
          spec: spec,
          cwd: runtime.store.workspaceDir,
          environment: env,
          systemPromptAppend: nativeAppend,
          requestPermission: permissionHandler,
          requestQuestions: questionHandler,
          readTextFile: readTextFile,
          writeTextFile: writeTextFile,
        );

    try {
      final InitializeResult info = await client.initialized;
      final Object? rawMcpCaps =
          info.agentCapabilities['mcpCapabilities'] ??
          info.agentCapabilities['mcp_capabilities'];
      final bool supportsHttpMcp =
          rawMcpCaps is Map && rawMcpCaps['http'] == true;
      final List<Map<String, Object?>> mcpServers =
          info.agentCapabilities['mcpServers'] == false
          ? const <Map<String, Object?>>[]
          : (mcpServersForBuddy?.call(
                  decorated,
                  supportsHttp: supportsHttpMcp,
                ) ??
                const <Map<String, Object?>>[]);
      if (mcpServers.isNotEmpty) {
        await prepareMcpAuth?.call();
      }
      final ({String sessionId, List<AcpConfigOption> configOptions}) created =
          await client.newSession(
            cwd: runtime.store.workspaceDir,
            mcpServers: mcpServers,
            model: config.model,
            yolo: true,
          );

      List<AcpConfigOption> options = created.configOptions;
      if (config.model != null && config.model!.isNotEmpty) {
        final AcpConfigOption? modelOpt = _findConfigOption(options, 'model');
        if (modelOpt != null && modelOpt.currentValue != config.model) {
          try {
            options = await client.setConfigOption(
              created.sessionId,
              modelOpt.id,
              config.model!,
            );
          } on Object {
            // Keep provider default if requested model is no longer available.
          }
        }
      }
      if (config.thinkingLevel != null && config.thinkingLevel!.isNotEmpty) {
        final AcpConfigOption? thinkingOpt = _findConfigOption(
          options,
          'thought_level',
        );
        if (thinkingOpt != null &&
            thinkingOpt.currentValue != config.thinkingLevel) {
          try {
            options = await client.setConfigOption(
              created.sessionId,
              thinkingOpt.id,
              config.thinkingLevel!,
            );
          } on Object {
            // Keep provider default if requested thinking level is unavailable.
          }
        }
      }

      _persistAdvertisedOptions(runtime.id, options);

      runtime.client = client;
      runtime.providerSessionId = created.sessionId;
      runtime.activeSessionStartedAt = nowUtc;
      runtime.sessionConfigFingerprint = _configFingerprint(
        _requireConfig(runtime.id),
      );
      runtime.sessionTurnCount = 0;
      runtime.sessionContextTokens = 0;
      runtime.sessionContextLimit = null;
      runtime.nativeSystemPromptUsed = useNativeSystemPrompt;
      runtime.mcpReloadPending = false;

      if (!probeOnly) {
        runtime.status = runtime.activeTurnSource == BuddyTurnSource.user
            ? BuddyStatus.running
            : BuddyStatus.checking;
        onBuddyUpdated?.call(_decorate(_requireConfig(runtime.id)));
      }
      return useNativeSystemPrompt ? null : buddySystemPrompt;
    } on Object {
      await client.dispose();
      rethrow;
    }
  }

  static bool _supportsNativeSystemPrompt(ProviderSpec spec) =>
      switch (spec.protocol) {
        ProviderProtocol.codex => true,
        ProviderProtocol.ante => true,
        ProviderProtocol.acp =>
          spec.id == 'claude' || spec.systemPromptAppend != null,
      };

  AgentClient _spawnDefaultAgent({
    required ProviderSpec spec,
    required String cwd,
    required Map<String, String>? environment,
    required String? systemPromptAppend,
    required AgentPermissionHandler requestPermission,
    required AgentQuestionHandler requestQuestions,
    required AcpReadTextFileHandler readTextFile,
    required AcpWriteTextFileHandler writeTextFile,
  }) {
    final List<String> command = _providers.resolveCommand(
      spec.commandFor(yolo: true),
    );
    return switch (spec.protocol) {
      ProviderProtocol.acp when spec.id == 'freehand' => FreehandClient.spawn(
        command,
        cwd: cwd,
        environment: environment,
        requestPermission: requestPermission,
        requestQuestions: requestQuestions,
        readTextFile: readTextFile,
        writeTextFile: writeTextFile,
      ),
      ProviderProtocol.acp => AcpClient.spawn(
        command,
        cwd: cwd,
        environment: environment,
        systemPromptAppend: systemPromptAppend,
        requestPermission: requestPermission,
        requestQuestions: requestQuestions,
        readTextFile: readTextFile,
        writeTextFile: writeTextFile,
      ),
      ProviderProtocol.codex => CodexClient.spawn(
        command,
        cwd: cwd,
        environment: environment,
        systemPromptAppend: systemPromptAppend,
        includeSessionSummaryInstruction: false,
        requestPermission: requestPermission,
      ),
      ProviderProtocol.ante => AnteClient.spawn(
        command,
        cwd: cwd,
        catalogCommand: spec.catalogCommand == null
            ? null
            : _providers.resolveCommand(spec.catalogCommand!),
        environment: environment,
        systemPromptAppend: systemPromptAppend,
        includeSessionSummaryInstruction: false,
        requestPermission: requestPermission,
        requestQuestions: requestQuestions,
      ),
    };
  }

  Future<void> _disposeLiveClient(_BuddyRuntime runtime) async {
    runtime.idleDisposeTimer?.cancel();
    runtime.idleDisposeTimer = null;
    await runtime.updatesSub?.cancel();
    runtime.updatesSub = null;
    final AgentClient? client = runtime.client;
    runtime.client = null;
    runtime.providerSessionId = null;
    runtime.activeSessionStartedAt = null;
    runtime.sessionConfigFingerprint = null;
    runtime.sessionTurnCount = 0;
    runtime.sessionContextTokens = 0;
    runtime.sessionContextLimit = null;
    runtime.pendingReflection = null;
    if (client != null) {
      try {
        await client.dispose();
      } on Object {
        // Best effort.
      }
    }
  }

  void _armIdleDisposeTimer(_BuddyRuntime runtime, StoredBuddyConfig config) {
    runtime.idleDisposeTimer?.cancel();
    if (runtime.client == null) return;
    runtime.idleDisposeTimer = Timer(
      Duration(minutes: config.sessionIdleMinutes),
      () {
        if (_disposed || runtime.running) return;
        unawaited(() async {
          await _disposeLiveClient(runtime);
          final StoredBuddyConfig? cfg = _store.getBuddyConfig(runtime.id);
          if (cfg != null && !_disposed) {
            onBuddyUpdated?.call(_decorate(cfg));
          }
        }());
      },
    );
  }

  // -------------------------------------------------------------------------
  // Heartbeat & Watcher Schedulers
  // -------------------------------------------------------------------------

  void _scheduleHeartbeat(_BuddyRuntime runtime, StoredBuddyConfig config) {
    runtime.heartbeatTimer?.cancel();
    runtime.heartbeatTimer = null;
    if (config.paused || config.heartbeatMinutes <= 0) {
      runtime.nextHeartbeatAt = null;
      return;
    }
    int delayMinutes = config.heartbeatMinutes;
    if (runtime.consecutiveHeartbeatErrors > 0) {
      final int shift = runtime.consecutiveHeartbeatErrors.clamp(0, 4);
      final int backoffMinutes = config.heartbeatMinutes * (1 << shift);
      delayMinutes = backoffMinutes.clamp(
        config.heartbeatMinutes,
        _kMaxHeartbeatBackoffHours * 60,
      );
    }
    final Duration delay = Duration(minutes: delayMinutes);
    runtime.nextHeartbeatAt = _now().toUtc().add(delay);
    runtime.heartbeatTimer = Timer(delay, () => _onHeartbeatTick(runtime.id));
  }

  void _onHeartbeatTick(String buddyId) {
    if (_disposed) return;
    final _BuddyRuntime? runtime = _runtimes[buddyId];
    final StoredBuddyConfig? config = _store.getBuddyConfig(buddyId);
    if (runtime == null || config == null) return;
    if (config.paused || config.heartbeatMinutes <= 0) {
      runtime.nextHeartbeatAt = null;
      return;
    }
    // Always reschedule the next tick from now so downtime never causes bursts.
    _scheduleHeartbeat(runtime, config);
    if (runtime.running) return;
    if (isWithinQuietHours(
      _now().toLocal(),
      config.quietHoursStart,
      config.quietHoursEnd,
    )) {
      return;
    }
    runtime.pendingHeartbeat = true;
    unawaited(_drainQueue(buddyId));
  }

  void _startWatcherPolling() {
    _watcherTimer?.cancel();
    _watcherTimer = Timer.periodic(
      _watcherPollInterval,
      (_) => unawaited(pollWatchersOnce()),
    );
  }

  /// Runs one watcher polling pass across all non-paused Buddies.
  /// Exposed so tests can drive watcher polling deterministically.
  Future<void> pollWatchersOnce() async {
    if (_disposed) return;
    final DateTime nowUtc = _now().toUtc();
    for (final _BuddyRuntime runtime in _runtimes.values.toList()) {
      if (_disposed) return;
      final StoredBuddyConfig? config = _store.getBuddyConfig(runtime.id);
      if (config == null || config.paused) continue;

      final int version = runtime.store.dataVersion();
      if (version != runtime.lastObservedDataVersion) {
        runtime.lastObservedDataVersion = version;
        onBuddyMemosUpdated?.call(
          runtime.id,
          runtime.store.listActiveMemos(now: nowUtc),
        );
        onBuddyWatchersUpdated?.call(runtime.id, listWatchers(runtime.id));
        onBuddyUpdated?.call(_decorate(config));
      }

      final List<BuddyWatcher> watchers = listWatchers(runtime.id);
      int activeCount = 0;
      for (final BuddyWatcher watcher in watchers) {
        if (!watcher.enabled || !watcher.approved) continue;
        activeCount++;
        if (activeCount > kMaxActiveWatchersPerBuddy) break;
        final DateTime? lastChecked = watcher.lastCheckedAt;
        if (lastChecked != null &&
            nowUtc.difference(lastChecked).inSeconds <
                watcher.intervalSeconds) {
          continue;
        }
        final String key = '${runtime.id}:${watcher.id}';
        if (!_pollingWatchers.add(key)) continue;
        try {
          await _executeWatcher(runtime, config, watcher, force: false);
        } finally {
          _pollingWatchers.remove(key);
        }
      }
    }
  }

  Future<bool> _executeWatcher(
    _BuddyRuntime runtime,
    StoredBuddyConfig config,
    BuddyWatcher watcher, {
    required bool force,
  }) async {
    final DateTime checkedAt = _now().toUtc();
    final String effectiveCwd =
        (watcher.cwd != null && watcher.cwd!.trim().isNotEmpty)
        ? watcher.cwd!.trim()
        : runtime.store.workspaceDir;
    final Map<String, String> managedEnv = _store.daemonEnvironment();
    WatcherRunOutput result;
    bool runError = false;
    try {
      result = await _watcherExecutor(
        script: watcher.script,
        cwd: effectiveCwd,
        timeout: Duration(seconds: watcher.timeoutSeconds),
        environment: managedEnv.isEmpty ? null : managedEnv,
      );
      if (result.timedOut) runError = true;
    } on Object catch (error) {
      runError = true;
      result = WatcherRunOutput(
        exitCode: -1,
        stdout: '',
        stderr: error.toString(),
        timedOut: false,
      );
    }

    final int nextErrors = runError ? watcher.consecutiveErrors + 1 : 0;
    final bool autoDisable = nextErrors >= kMaxWatcherConsecutiveErrors;
    final bool matched =
        !runError &&
        evaluateWatcherMatch(
          watcher: watcher,
          exitCode: result.exitCode,
          stdout: result.stdout,
        );
    final bool fire =
        !runError &&
        (force
            ? matched
            : shouldFireWatcher(
                watcher: watcher,
                matched: matched,
                now: checkedAt,
              ));

    final String recordedOutput = result.stdout.isNotEmpty
        ? result.stdout
        : result.stderr;
    runtime.store.updateWatcherRunResult(
      id: watcher.id,
      checkedAt: checkedAt,
      exitCode: result.exitCode,
      output: recordedOutput,
      matched: matched,
      triggered: fire,
      disableAfterOneShot: fire && watcher.oneShot,
      consecutiveErrors: nextErrors,
      autoDisableOnErrors: autoDisable,
    );
    onBuddyWatchersUpdated?.call(runtime.id, listWatchers(runtime.id));
    onBuddyUpdated?.call(_decorate(_requireConfig(runtime.id)));

    if (fire) {
      runtime.pendingWatchers.add(
        FiredWatcherEvent(
          watcherId: watcher.id,
          watcherName: watcher.name,
          exitCode: result.exitCode,
          stdout: result.stdout,
          firedAt: checkedAt,
        ),
      );
      unawaited(_drainQueue(runtime.id));
    }
    return fire;
  }

  // -------------------------------------------------------------------------
  // Helpers
  // -------------------------------------------------------------------------

  _BuddyRuntime _openRuntime(StoredBuddyConfig config) {
    final String dbPath = _dbPathFor(config.id);
    final BuddyStore store = BuddyStore(dbPath);
    final _BuddyRuntime runtime = _BuddyRuntime(id: config.id, store: store);
    runtime.lastObservedDataVersion = store.dataVersion();
    _runtimes[config.id] = runtime;
    return runtime;
  }

  String _dbPathFor(String buddyId) =>
      p.join(_store.buddiesPath, buddyId, 'buddy.db');

  StoredBuddyConfig _requireConfig(String buddyId) {
    final StoredBuddyConfig? config = _store.getBuddyConfig(buddyId);
    if (config == null) {
      throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
    }
    return config;
  }

  _BuddyRuntime _requireRuntime(String buddyId) {
    final _BuddyRuntime? runtime = _runtimes[buddyId];
    if (runtime != null) return runtime;
    final StoredBuddyConfig? config = _store.getBuddyConfig(buddyId);
    if (config == null) {
      throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
    }
    return _openRuntime(config);
  }

  ProviderSpec _requireProvider(String providerId) {
    final ProviderSpec? spec = _providers.byId(providerId);
    if (spec == null) {
      throw DaemonError(kErrProviderUnavailable, 'Unknown provider: $providerId');
    }
    return spec;
  }

  Future<List<String>> _providerModels(String providerId) async {
    final List<ProviderInfo> list = await _providers.list();
    for (final ProviderInfo info in list) {
      if (info.id == providerId) return info.models;
    }
    return const <String>[];
  }

  Buddy _decorate(StoredBuddyConfig config) {
    final _BuddyRuntime? runtime = _runtimes[config.id];
    int pendingApprovals = 0;
    int activeWatchers = 0;
    int memoCount = 0;
    if (runtime != null) {
      final Map<String, String> approvals = _store.listBuddyWatcherApprovals(
        config.id,
      );
      for (final RawBuddyWatcher w in runtime.store.listWatchers()) {
        if (!w.enabled) continue;
        final bool approved =
            config.autoApproveWatchers ||
            approvals[w.id] == computeWatcherScriptHash(w.script, w.cwd);
        if (approved) {
          activeWatchers++;
        } else {
          pendingApprovals++;
        }
      }
      memoCount = runtime.store.countActiveMemos(now: _now());
    }
    return Buddy(
      id: config.id,
      name: config.name,
      persona: config.persona,
      color: config.color,
      providerId: config.providerId,
      model: config.model,
      models: config.models,
      thinkingLevel: config.thinkingLevel,
      thinkingLevels: config.thinkingLevels,
      subSessionProviderId: config.subSessionProviderId,
      subSessionModel: config.subSessionModel,
      subSessionThinkingLevel: config.subSessionThinkingLevel,
      voiceModel: config.voiceModel,
      voiceName: config.voiceName,
      heartbeatMinutes: config.heartbeatMinutes,
      sessionIdleMinutes: config.sessionIdleMinutes,
      maxContextTokens: config.maxContextTokens,
      maxSessionTurns: config.maxSessionTurns,
      quietHoursStart: config.quietHoursStart,
      quietHoursEnd: config.quietHoursEnd,
      autoApproveWatchers: config.autoApproveWatchers,
      paused: config.paused,
      status: runtime?.status ??
          (config.paused ? BuddyStatus.paused : BuddyStatus.idle),
      dbPath: _dbPathFor(config.id),
      unreadCount: config.unreadCount,
      pendingWatcherApprovals: pendingApprovals,
      activeWatcherCount: activeWatchers,
      memoCount: memoCount,
      activeSessionStartedAt: runtime?.activeSessionStartedAt,
      activeTurnSource: runtime?.activeTurnSource,
      activeTurnLabel: runtime?.activeTurnLabel,
      activeTurnStartedAt: runtime?.activeTurnStartedAt,
      lastTurnAt: runtime?.lastTurnAt,
      nextHeartbeatAt: runtime?.nextHeartbeatAt,
      lastError: runtime?.lastError,
      createdAt: config.createdAt,
      updatedAt: config.updatedAt,
    );
  }

  void _syncSnapshot(_BuddyRuntime runtime, StoredBuddyConfig config) {
    runtime.store.syncConfigSnapshot(
      name: config.name,
      persona: config.persona,
      providerId: config.providerId,
      model: config.model,
      heartbeatMinutes: config.heartbeatMinutes,
      sessionIdleMinutes: config.sessionIdleMinutes,
      maxContextTokens: config.maxContextTokens,
      maxSessionTurns: config.maxSessionTurns,
      quietHoursStart: config.quietHoursStart,
      quietHoursEnd: config.quietHoursEnd,
      paused: config.paused,
      updatedAt: config.updatedAt,
    );
  }

  void _persistAdvertisedOptions(
    String buddyId,
    List<AcpConfigOption> options,
  ) {
    final StoredBuddyConfig? existing = _store.getBuddyConfig(buddyId);
    if (existing == null) return;
    final AcpConfigOption? modelOpt = _findConfigOption(options, 'model');
    final AcpConfigOption? thinkingOpt = _findConfigOption(
      options,
      'thought_level',
    );
    final List<String> models = modelOpt == null
        ? existing.models
        : <String>[
            for (final AcpConfigOptionValue v in modelOpt.options) v.value,
          ];
    final List<String> thinkingLevels = thinkingOpt == null
        ? existing.thinkingLevels
        : <String>[
            for (final AcpConfigOptionValue v in thinkingOpt.options) v.value,
          ];
    final String? reportedModel = modelOpt?.currentValue;
    final bool upgradeUnqualifiedFreehand =
        existing.providerId == 'freehand' &&
        existing.model != null &&
        reportedModel != null &&
        reportedModel.endsWith('/${existing.model}');
    final String? effectiveModel = upgradeUnqualifiedFreehand
        ? reportedModel
        : (existing.model ?? reportedModel);
    final String? effectiveThinking =
        existing.thinkingLevel ?? thinkingOpt?.currentValue;
    final StoredBuddyConfig updated = _withAdvertisedOptions(
      existing,
      model: effectiveModel,
      models: models,
      thinkingLevel: effectiveThinking,
      thinkingLevels: thinkingLevels,
    );
    _store.updateBuddyConfig(updated);
  }

  static StoredBuddyConfig _withAdvertisedOptions(
    StoredBuddyConfig existing, {
    String? model,
    required List<String> models,
    String? thinkingLevel,
    required List<String> thinkingLevels,
  }) => StoredBuddyConfig(
    id: existing.id,
    name: existing.name,
    persona: existing.persona,
    color: existing.color,
    providerId: existing.providerId,
    model: model ?? existing.model,
    models: models,
    thinkingLevel: thinkingLevel ?? existing.thinkingLevel,
    thinkingLevels: thinkingLevels,
    subSessionProviderId: existing.subSessionProviderId,
    subSessionModel: existing.subSessionModel,
    subSessionThinkingLevel: existing.subSessionThinkingLevel,
    voiceModel: existing.voiceModel,
    voiceName: existing.voiceName,
    heartbeatMinutes: existing.heartbeatMinutes,
    sessionIdleMinutes: existing.sessionIdleMinutes,
    maxContextTokens: existing.maxContextTokens,
    maxSessionTurns: existing.maxSessionTurns,
    quietHoursStart: existing.quietHoursStart,
    quietHoursEnd: existing.quietHoursEnd,
    autoApproveWatchers: existing.autoApproveWatchers,
    paused: existing.paused,
    unreadCount: existing.unreadCount,
    createdAt: existing.createdAt,
    updatedAt: existing.updatedAt,
  );

  static AcpConfigOption? _findConfigOption(
    List<AcpConfigOption> options,
    String categoryOrId,
  ) {
    for (final AcpConfigOption option in options) {
      if (option.category == categoryOrId || option.id == categoryOrId) {
        return option;
      }
    }
    return null;
  }

  static String _configFingerprint(StoredBuddyConfig config) =>
      '${config.providerId}\u0000${config.model ?? ''}\u0000'
      '${config.thinkingLevel ?? ''}\u0000${config.persona}';

  static String _resolveBuddyFile(String workspaceDir, String rawPath) {
    final String normalizedRoot = p.normalize(p.absolute(workspaceDir));
    final String candidate = p.isAbsolute(rawPath)
        ? p.normalize(rawPath)
        : p.normalize(p.join(normalizedRoot, rawPath));
    if (candidate != normalizedRoot &&
        !p.isWithin(normalizedRoot, candidate)) {
      throw DaemonError(_kErrInvalidParams, 'Path escapes Buddy workspace');
    }
    return candidate;
  }

  static String _validateName(String name) {
    final String trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.length > kMaxBuddyNameLength) {
      throw DaemonError(
        _kErrInvalidParams,
        'Buddy name must be 1–$kMaxBuddyNameLength characters',
      );
    }
    return trimmed;
  }

  static String _validatePersona(String persona) {
    final String trimmed = persona.trim();
    if (trimmed.length > kMaxBuddyPersonaLength) {
      throw DaemonError(
        _kErrInvalidParams,
        'Buddy persona must be at most $kMaxBuddyPersonaLength characters',
      );
    }
    return trimmed;
  }

  static String? _validateColor(String? color) {
    if (color == null) return null;
    final String trimmed = color.trim();
    if (trimmed.isEmpty) return null;
    if (!isValidBuddyColor(trimmed)) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Buddy color must be a #RRGGBB hex color',
      );
    }
    return trimmed.toUpperCase();
  }

  static String? _validateVoiceModel(String? model) {
    final String? normalized = _normalizeNullable(model);
    if (normalized == null) return null;
    if (normalized.length > 128) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Buddy voiceModel must be at most 128 characters',
      );
    }
    return normalized;
  }

  static String? _validateVoiceName(String? voice) {
    final String? normalized = _normalizeNullable(voice);
    if (normalized == null) return null;
    if (normalized.length > kMaxBuddyVoiceNameLength) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Buddy voiceName must be at most $kMaxBuddyVoiceNameLength characters',
      );
    }
    return normalized;
  }

  static void _validateTimingAndLimits({
    required int heartbeatMinutes,
    required int sessionIdleMinutes,
    required int maxContextTokens,
    required int maxSessionTurns,
    required String? quietHoursStart,
    required String? quietHoursEnd,
  }) {
    if (heartbeatMinutes != 0 && heartbeatMinutes < kMinBuddyHeartbeatMinutes) {
      throw DaemonError(
        _kErrInvalidParams,
        'heartbeatMinutes must be 0 or at least $kMinBuddyHeartbeatMinutes',
      );
    }
    if (sessionIdleMinutes < 1) {
      throw DaemonError(
        _kErrInvalidParams,
        'sessionIdleMinutes must be at least 1',
      );
    }
    if (maxContextTokens < 0) {
      throw DaemonError(
        _kErrInvalidParams,
        'maxContextTokens must be non-negative',
      );
    }
    if (maxSessionTurns < 0) {
      throw DaemonError(
        _kErrInvalidParams,
        'maxSessionTurns must be non-negative',
      );
    }
    final String? start = _normalizeNullable(quietHoursStart);
    final String? end = _normalizeNullable(quietHoursEnd);
    if ((start == null) != (end == null)) {
      throw DaemonError(
        _kErrInvalidParams,
        'quietHoursStart and quietHoursEnd must both be set or both omitted',
      );
    }
    if (start != null && !isValidBuddyQuietTime(start)) {
      throw DaemonError(
        _kErrInvalidParams,
        'quietHoursStart must use 24h HH:MM format',
      );
    }
    if (end != null && !isValidBuddyQuietTime(end)) {
      throw DaemonError(
        _kErrInvalidParams,
        'quietHoursEnd must use 24h HH:MM format',
      );
    }
  }

  static String? _normalizeNullable(String? value) {
    if (value == null) return null;
    final String trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static final RegExp _whitespacePattern = RegExp(r'\s+');

  static String _formatActiveToolLabel(String originTitle, String toolTitle) {
    final String collapsed = toolTitle.trim().replaceAll(
      _whitespacePattern,
      ' ',
    );
    if (collapsed.isEmpty) return originTitle;
    const int maxToolChars = 48;
    final String clipped = collapsed.length <= maxToolChars
        ? collapsed
        : '${collapsed.substring(0, maxToolChars - 1).trimRight()}…';
    return '$originTitle · $clipped';
  }

  static String _formatWatchdogDuration(Duration d) {
    if (d.inMinutes >= 1 && d.inSeconds % 60 == 0) {
      return '${d.inMinutes}m';
    }
    if (d.inSeconds >= 1) return '${d.inSeconds}s';
    return '${d.inMilliseconds}ms';
  }
}
