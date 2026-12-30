import 'dart:typed_data';

import 'package:speeddial_protocol/speeddial_protocol.dart';

/// Connection state of a live [DaemonClient], exposed through
/// `WsDaemonClient.connState` (a [ValueNotifier]) so stores and UI can track
/// an endpoint's health. Starts at [connecting]; a failed initial connect
/// lands on [failed].
enum DaemonConnectionState {
  /// First connection attempt in progress (or awaiting auth).
  connecting,

  /// Authenticated and receiving live notifications.
  connected,

  /// The socket dropped (or a connect attempt failed); waiting to retry with
  /// exponential backoff.
  reconnecting,

  /// The initial connection (or auth) failed. A backoff retry is armed and
  /// flips the state to [reconnecting] when it starts, so this state is
  /// transient unless the client is disposed.
  failed,
}

/// Client interface for a single SpeedDial daemon endpoint, as consumed by
/// the app's stores and panes.
///
/// A concrete implementation talks PROTOCOL.md (WebSocket JSON-RPC); the
/// [FakeDaemonClient] provides the same surface in memory for demos and
/// tests. All text in, text out; no BuildContext is ever held through this
/// interface.
///
/// Sessions are identified by daemon-scoped ids; projects likewise. Methods
/// may throw [DaemonError] from `package:speeddial_protocol` on failures.
abstract class DaemonClient {
  // ---------------------------------------------------------------------
  // Daemon / projects
  // ---------------------------------------------------------------------

  /// Static daemon identity: version, protocol, auth, providers.
  Future<DaemonInfo> info();

  /// Runtime daemon settings (e.g. idle auto-sleep timeout).
  Future<DaemonSettings> daemonSettings();

  /// Updates persisted runtime daemon settings and returns the new state.
  Future<DaemonSettings> updateDaemonSettings({
    int? autoSleepMinutes,
    bool? mobilePushEnabled,
  });

  /// Registers or updates a mobile push notification target on this daemon.
  Future<PushDevice> registerPushDevice({
    required String deviceId,
    required PushPlatform platform,
    required String token,
    String? name,
  });

  /// Removes a mobile push device registration from this daemon (idempotent).
  Future<void> unregisterPushDevice(String deviceId);

  /// Lists registered mobile push devices (tokens are omitted).
  Future<List<PushDevice>> listPushDevices();

  /// Sends a test mobile push notification to [deviceId] or all registered
  /// devices.
  Future<PushTestResult> sendTestPush({String? deviceId});

  /// Installed built-in harness CLIs and their current versions.
  Future<List<HarnessInfo>> listHarnesses();

  /// Runs the harness's native updater and returns its new version.
  Future<HarnessInfo> updateHarness(String id);

  /// Names of daemon-managed environment variables. Values are write-only.
  Future<List<String>> listEnvironmentNames();

  /// Atomically sets/replaces and removes daemon-managed variables.
  Future<List<String>> updateEnvironment({
    Map<String, String> set = const <String, String>{},
    List<String> remove = const <String>[],
  });

  /// All known projects, any order.
  Future<List<Project>> listProjects();

  /// Adds a project rooted at [path] (absolute path on the daemon host).
  Future<Project> addProject(String path, {String? name});

  /// Removes a project and archives its sessions. Does not touch the filesystem.
  Future<void> removeProject(String id);
  // ---------------------------------------------------------------------
  // MCP servers
  // ---------------------------------------------------------------------

  Future<List<McpServerProfile>> listMcpServers();

  Future<McpServerProfile> createMcpServer({
    required String name,
    required McpTransport transport,
    required bool enabled,
    String? projectId,
    List<String>? projectIds,
    List<String>? buddyIds,
    String? command,
    List<String> args = const <String>[],
    String? url,
    Map<String, String> secrets = const <String, String>{},
    McpAuthType authType = McpAuthType.none,
    String? oauthClientId,
    String? oauthClientSecret,
  });

  Future<McpServerProfile> updateMcpServer({
    required String id,
    required String name,
    required McpTransport transport,
    required bool enabled,
    required String? projectId,
    List<String>? projectIds,
    List<String>? buddyIds,
    String? command,
    List<String> args = const <String>[],
    String? url,
    Map<String, String> secrets = const <String, String>{},
    List<String> removeSecretNames = const <String>[],
    McpAuthType authType = McpAuthType.none,
    String? oauthClientId,
    String? oauthClientSecret,
  });

  Future<void> deleteMcpServer(String id);

  Future<McpOAuthFlow> beginMcpOAuth(String id, {Uri? redirectUri});

  Future<McpServerProfile> completeMcpOAuth(
    String id,
    String flowId,
    Uri callbackUri,
  );

  Future<McpServerProfile> mcpOAuthStatus(String id, String flowId);

  Future<McpServerProfile> disconnectMcpOAuth(String id);

  // ---------------------------------------------------------------------
  // Sessions
  // ---------------------------------------------------------------------

  /// Sessions, optionally filtered by project / archive state.
  /// Resolve a GitHub PR on the daemon using gh; includes archived sessions.
  Future<List<Session>> findSessionsByPullRequest(String url);

  Future<List<Session>> listSessions({
    String? projectId,
    bool includeArchived = false,
  });

  Future<SessionSearchPage> searchSessions({
    required String query,
    String? projectId,
    bool includeArchived = false,
    int limit = 50,
    SessionSearchCursor? cursor,
  });

  /// Creates a session and returns it; also surfaces on [sessionUpdates].
  /// When [baseBranch] is given the daemon fetches `origin/<baseBranch>` and
  /// runs the agent in a fresh worktree branched off the remote tip.
  /// Returns while [Session.preparing]; the daemon queues the first send until ready.
  /// [sandboxMode] selects provider isolation when advertised. [yolo] selects
  /// native no-prompt behavior where supported, with daemon auto-approval as
  /// a fallback. [shortPrompt] runs the Ante agent with its compact prompt
  /// set; other providers ignore it.
  Future<Session> createSession({
    required String projectId,
    required String providerId,
    String? model,
    String? title,
    String? baseBranch,
    SessionSandboxMode? sandboxMode,
    bool yolo = false,
    bool shortPrompt = false,
  });

  /// Forks [sessionId] into a new session whose history ends at the message
  /// event identified by [seq], or the full conversation when null. Ante
  /// preserves native state at complete boundaries; other cuts copy context.
  Future<Session> forkSession(String sessionId, int? seq);

  /// Resends the saved input identified by the latest error's retryMessageSeq.
  Future<void> retryMessage(String sessionId, int seq);

  /// Starts a turn with [text]. Events stream via [sessionEvents].
  ///
  /// Binary files are accepted; providers without native support receive a
  /// daemon-local file path so their tools can process the upload.
  /// [attachments] carries the files (base64 payloads) to attach to the
  /// message; `text` may be empty when at least one attachment is present.
  /// The daemon broadcasts the user's message (with attachment metadata) as
  /// the turn's first event; payloads are fetched via [readAttachment].
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  });

  /// Like [sendMessage], but a message that would collide with a running
  /// turn (or arrives behind earlier queued ones) waits in the daemon's
  /// queue and is returned; null when it started a turn right away
  /// (PROTOCOL.md `sessions.send` with `queue`).
  Future<QueuedMessage?> queueMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  });

  /// Current queue snapshot for [sessionId] (`sessions.queue`).
  Future<SessionQueue> sessionQueue(String sessionId);

  /// Removes a queued message without sending it (`sessions.unqueue`).
  Future<QueuedMessage> unqueueMessage(String sessionId, String messageId);

  /// Delivers a queued message now: steered into the running turn when the
  /// harness can, otherwise started as a turn. Returns whether it steered.
  Future<bool> sendQueuedMessage(String sessionId, String messageId);

  /// Native operations exposed by this session's harness.
  Future<List<NativeCommand>> listCommands(String sessionId);

  /// Starts a native harness operation. Ante provider/rewind/fork controls
  /// complete before acknowledgement; rewind emits a HistoryRewoundEvent that
  /// invalidates cached conversation. Other commands acknowledge turn startup.
  Future<void> runCommand(
    String sessionId,
    String name, {
    String arguments = '',
  });

  /// Fetches an attachment's base64 payload by id; errors `-32002` when the
  /// session or attachment is unknown, `-32602` for a file-backed attachment
  /// larger than [kMaxAttachmentBytes].
  Future<AttachmentData> readAttachment(String sessionId, String attachmentId);

  /// Reserves a chunked upload of exactly [size] bytes (PROTOCOL.md
  /// `uploads.begin`). Send it with an [OutgoingAttachment.uploadId] once
  /// every byte is appended.
  Future<String> beginUpload(int size);

  /// Appends [bytes] (at most [kMaxUploadChunkBytes]) at [offset], which
  /// must equal the bytes received so far. Returns the new received count.
  Future<int> appendUpload(String uploadId, int offset, Uint8List bytes);

  /// Discards a staged upload; unknown ids are ignored.
  Future<void> cancelUpload(String uploadId);

  /// Cancels the running turn, if any.
  Future<void> cancelSession(String sessionId);

  /// Stops a live idle resumable session's agent process to free memory.
  Future<Session> sleepSession(String sessionId);

  /// Wakes a sleeping session without sending a message.
  Future<Session> wakeSession(String sessionId);

  Future<Session> renameSession(String sessionId, String title);
  Future<Session> pinSession(String sessionId, bool pinned);

  /// Restoring an archived session starts a fresh daemon inactivity window.
  Future<Session> archiveSession(String sessionId, bool archived);
  Future<ArchivePreview> previewArchive();
  Future<ClearArchiveResult> clearArchive(List<String> sessionIds);

  /// Clears an observed completed turn if [completionRevision] still
  /// identifies the daemon's latest completion.
  Future<Session> acknowledgeCompletion(
    String sessionId,
    int completionRevision,
  );

  /// Deletes a session and kills its agent process if alive.
  Future<void> deleteSession(String sessionId);
  Future<Session> setModel(String sessionId, String model);

  /// Sets the session's thinking level. Valid levels come from
  /// `Session.thinkingLevels`; the current selection is `Session.thinkingLevel`.
  Future<Session> setThinkingLevel(String sessionId, String level);

  /// A page of persisted events for a session, ordered by `seq` ascending.
  /// Without [beforeSeq] the latest page (up to [limit]) is returned;
  /// [afterSeq] bounds the page strictly above a known sequence for
  /// incremental catch-up. [hasMore] reports whether an older page exists
  /// within the requested range.
  Future<({List<SessionEvent> events, bool hasMore})> history(
    String sessionId, {
    int limit = 200,
    int? beforeSeq,
    int? afterSeq,
  });

  /// Resolves a pending permission request; errors `-32002` if unknown/expired.
  Future<void> respondPermission(
    String sessionId,
    String requestId,
    String optionId, {
    List<UserQuestionAnswer>? answers,
  });

  // ---------------------------------------------------------------------
  // Files
  // ---------------------------------------------------------------------

  /// Directory listing; [path] defaults to the project root (`"."`).
  Future<List<FileEntry>> listFiles(String projectId, [String path = '.']);

  /// Reads a file, optionally capping the returned bytes.
  Future<FileReadResult> readFile(
    String projectId,
    String path, {
    int? maxBytes,
  });

  /// Downloads a complete binary-safe file referenced by an agent message.
  /// Relative paths resolve from the session's cwd, including `..`; absolute
  /// paths and symlinks may point to any readable file on the daemon host.
  Future<FileDownload> downloadFile(String sessionId, String path);

  /// Downloads a bounded chunk using the same path rules as [downloadFile].
  Future<FileDownloadChunk> downloadFileChunk(
    String sessionId,
    String path, {
    required int offset,
    String? revision,
  });

  // ---------------------------------------------------------------------
  // Git
  // ---------------------------------------------------------------------

  // Every git method takes an optional [sessionId]: when given, the daemon
  // runs the operation in that session's cwd (its worktree) instead of the
  // project path. The session must belong to the project.
  Future<GitStatus> gitStatus(String projectId, {String? sessionId});
  Future<List<GitDiff>> gitDiff(
    String projectId, {
    String? sessionId,
    String? path,
    bool staged = false,
  });

  /// Starts a shared, short-lived fetch for an upcoming worktree session.
  Future<void> gitPrefetch(String projectId, String branch);

  Future<List<Branch>> gitBranches(String projectId, {String? sessionId});
  Future<void> gitCheckout(
    String projectId,
    String branch, {
    String? sessionId,
  });
  Future<String> gitCommit(
    String projectId,
    String message, {
    String? sessionId,
    bool stageAll = false,
  });
  Future<void> gitPush(String projectId, {String? sessionId});

  /// Merges the session's worktree branch back into the base branch it was
  /// created from; fast-forwards the local base to origin first when the
  /// remote moved ahead.
  Future<MergeResult> gitMergeToBase(
    String projectId, {
    required String sessionId,
  });

  /// Rebases the session's worktree branch onto the base branch it was
  /// created from; fast-forwards the local base to origin first when the
  /// remote moved ahead.
  Future<RebaseResult> gitRebaseOntoBase(
    String projectId, {
    required String sessionId,
  });
  Future<String> gitCreatePr(
    String projectId, {
    String? sessionId,
    String? title,
    String? body,
    String? base,
    bool draft = false,
  });

  /// Per-session git summaries (dirty / ahead-of-base / merged-into-base)
  /// for every non-archived session of [projectId] — the left-rail badges.
  Future<List<SessionGitSummary>> gitSessionSummaries(String projectId);

  // ---------------------------------------------------------------------
  // Notes
  // ---------------------------------------------------------------------

  /// `notes.list`: every note on the daemon (or [sessionId]'s), oldest first;
  /// [open] limits the result to notes not yet checked off.
  Future<List<SessionNote>> listNotes({String? sessionId, bool open = false});

  Future<SessionNote> createNote(String sessionId, String text);

  /// Edits [text] and/or checks the note off ([done]).
  Future<SessionNote> updateNote(String noteId, {String? text, bool? done});

  Future<void> deleteNote(String noteId);

  // ---------------------------------------------------------------------
  // Buddies
  // ---------------------------------------------------------------------

  Future<List<Buddy>> listBuddies();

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
  });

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
  });

  Future<void> deleteBuddy(String buddyId);

  Future<BuddyHistoryPage> buddyHistory(
    String buddyId, {
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  });

  Future<int> sendBuddyMessage(
    String buddyId,
    String text, {
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
  });

  Future<void> cancelBuddy(String buddyId);

  Future<Buddy> markBuddyRead(String buddyId);

  Future<void> nudgeBuddy(String buddyId);

  Future<Buddy> probeBuddyModels(String buddyId);

  Future<List<BuddyTurn>> listBuddyTurns(String buddyId, {int limit = 50});

  Future<List<BuddyMemo>> listBuddyMemos(String buddyId);

  Future<BuddyMemo> upsertBuddyMemo(
    String buddyId, {
    int? id,
    String? key,
    required String content,
    DateTime? expiresAt,
  });

  Future<void> deleteBuddyMemo(String buddyId, int memoId);

  Future<List<BuddyWatcher>> listBuddyWatchers(String buddyId);

  Future<BuddyWatcher> approveBuddyWatcher(String buddyId, String watcherId);

  Future<BuddyWatcher> setBuddyWatcherEnabled(
    String buddyId,
    String watcherId,
    bool enabled,
  );

  Future<void> deleteBuddyWatcher(String buddyId, String watcherId);

  Future<({BuddyWatcher watcher, bool matched})> runBuddyWatcherNow(
    String buddyId,
    String watcherId,
  );

  Future<BuddyVoiceCallSession> startBuddyVoiceCall(
    String buddyId, {
    String? model,
    String? voice,
  });

  Future<BuddyVoiceToolResult> executeBuddyVoiceToolCall(
    String buddyId, {
    required String callId,
    required String toolCallId,
    required String name,
    Map<String, Object?> arguments = const <String, Object?>{},
  });

  Future<int> appendBuddyVoiceTranscript(
    String buddyId, {
    required String callId,
    required List<BuddyVoiceTranscriptSegment> segments,
  });

  Future<BuddyVoiceTokenRefresh> refreshBuddyVoiceToken(
    String buddyId, {
    required String callId,
    bool newInteraction = false,
  });

  Future<BuddyTurn> endBuddyVoiceCall(
    String buddyId, {
    String? callId,
    String? reason,
    List<BuddyVoiceTranscriptSegment> segments =
        const <BuddyVoiceTranscriptSegment>[],
  });

  // ---------------------------------------------------------------------
  // Live streams
  // ---------------------------------------------------------------------

  /// Live events for one session; one broadcast stream per session.
  Stream<SessionEvent> sessionEvents(String sessionId);

  /// `session.created` and `session.updated` notifications.
  Stream<Session> get sessionUpdates;

  /// Ids of sessions that were removed.
  Stream<String> get sessionRemovals;

  /// `session.queue` notifications: a session's message queue changed.
  Stream<SessionQueue> get queueUpdates;

  /// Project ids whose session git summaries moved daemon-side (the
  /// watcher noticed commits, dirty-state changes, or a periodic fetch
  /// advancing the base branch); consumers refetch
  /// `gitSessionSummaries(projectId)`.
  Stream<String> get gitChanged;

  /// `note.updated` notifications: a note was created or changed.
  Stream<SessionNote> get noteUpdates;

  /// Ids of notes removed through `notes.delete` (`note.removed`).
  Stream<String> get noteRemovals;

  /// Emits whenever the daemon announces `projects.changed` (a project was
  /// added, renamed, or removed on the daemon side); consumers refetch
  /// `listProjects()`.
  Stream<void> get projectsChanged;

  /// Emits whenever the daemon announces `daemon.settingsUpdated`.
  Stream<DaemonSettings> get daemonSettingsUpdates;

  /// Emits whenever the daemon announces `push.devicesUpdated`.
  Stream<List<PushDevice>> get pushDevicesUpdates;

  /// `buddy.created` and `buddy.updated` notifications.
  Stream<Buddy> get buddyUpdates;

  /// Ids of removed Buddies (`buddy.removed`).
  Stream<String> get buddyRemovals;

  /// Live events for one Buddy (`buddy.event`).
  Stream<({int seq, bool visible, SessionEvent event})> buddyEvents(
    String buddyId,
  );

  /// `buddy.memosUpdated` notifications.
  Stream<({String buddyId, List<BuddyMemo> memos})> get buddyMemosUpdates;

  /// `buddy.watchersUpdated` notifications.
  Stream<({String buddyId, List<BuddyWatcher> watchers})>
  get buddyWatchersUpdates;

  // ---------------------------------------------------------------------
  // Shared Browser (CDP)
  // ---------------------------------------------------------------------

  /// True when this client tunnels through SpeedDial's Noise relay (used by
  /// [BrowserStore] to pick relay-friendly default FPS/quality).
  bool get isRelay => false;

  Future<BrowserStatus> browserStatus();

  Future<BrowserStatus> browserLaunch({String? profileId});

  Future<void> browserStop();

  Future<BrowserTab> browserCreateTab({String? url});

  Future<void> browserCloseTab(String targetId);

  Future<BrowserTab> browserActivateTab(String targetId);

  Future<BrowserTab> browserNavigate(
    String targetId, {
    String? url,
    String? action,
  });

  Future<BrowserTab> browserSetViewport(
    String targetId, {
    required BrowserViewportMode mode,
    int? width,
    int? height,
    double? deviceScaleFactor,
  });

  Future<({BrowserTab tab, BrowserFrame? frame})> browserSubscribe(
    String targetId, {
    required int maxWidth,
    required int maxHeight,
    int quality = 70,
    int maxFps = 12,
  });

  Future<({BrowserTab tab, bool compositorActive, BrowserFrame? frame})>
  browserCompositorSubscribe(
    String targetId, {
    required int maxWidth,
    required int maxHeight,
    int quality = 70,
    int maxFps = 12,
  });

  void browserCompositorScroll(
    String targetId, {
    int scrollNodeId = 0,
    required double scrollX,
    required double scrollY,
    double velocityX = 0,
    double velocityY = 0,
    String phase = 'update',
    double? pageScale,
  });

  void browserCompositorAck(String targetId, int seq);

  void browserCompositorEvict(String targetId, List<String> tileIds);

  Future<void> browserUnsubscribe({String? targetId});

  void browserAckFrame(String targetId, int frameId, {int? quality});

  Future<void> browserInputPointer(
    String targetId, {
    required String kind,
    required double x,
    required double y,
    double deltaX = 0,
    double deltaY = 0,
    String button = 'left',
    int clickCount = 1,
    int modifiers = 0,
  });

  Future<void> browserInputKey(
    String targetId, {
    required String type,
    String? key,
    String? code,
    String? text,
    int? windowsVirtualKeyCode,
    int modifiers = 0,
  });

  Future<void> browserInputInsertText(
    String targetId,
    String text, {
    bool replaceAll = false,
  });

  Future<void> browserInputBlur(String targetId);

  Future<void> browserHandleDialog(
    String targetId, {
    required bool accept,
    String? promptText,
  });

  Future<void> browserRespondFileChooser(
    String targetId, {
    required int backendNodeId,
    List<String> uploadIds = const <String>[],
  });

  Future<void> browserRespondSelectMenu(
    String targetId, {
    required int selectId,
    List<int>? selectedIndices,
  });

  Future<void> browserResolveAttention(
    String attentionId, {
    String outcome = 'done',
    String? note,
  });

  Stream<BrowserStatus> get browserStatusUpdates;
  Stream<BrowserFrame> get browserFrames;
  Stream<BrowserTile> get browserTiles;
  Stream<BrowserSceneCommit> get browserScenes;
  Stream<({String targetId, List<String> tileIds})> get browserTilesEvicted;
  Stream<BrowserInputFocus> get browserInputFocusUpdates;
  Stream<BrowserDialog> get browserDialogs;
  Stream<BrowserFileChooser> get browserFileChoosers;
  Stream<BrowserSelectMenu> get browserSelectMenus;
  Stream<BrowserDownload> get browserDownloads;
  Stream<BrowserAgentActivity> get browserAgentActivities;

  /// Emits after every successful reconnect, once the client is authenticated
  /// again. Store-side consumers (e.g. ChatStore) refetch persisted history
  /// on this to backfill events missed while the socket was down. Never emits
  /// on the initial connect; implementations that never reconnect emit
  /// nothing.
  Stream<void> get resynced;

  // ---------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------

  bool get isConnected;

  Future<void> dispose();
}
