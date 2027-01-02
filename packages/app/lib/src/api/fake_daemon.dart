import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'daemon_client.dart';
import 'demo_explainer.dart';

/// In-memory, scripted [DaemonClient] used by widget tests and `--demo` mode.
///
/// Seeds one project (`Demo Project`, path `/demo`) and two sessions. There is
/// no network or agent: every method returns immediately (the send script
/// steps through its event sequence on live streams with a small delay).
class FakeDaemonClient implements DaemonClient {
  FakeDaemonClient({
    this.eventDelay = const Duration(milliseconds: 50),
    this.sendLatency = Duration.zero,
    this.toolDuration,
  });

  /// Delay between scripted streaming events; tests may pass a tiny duration.
  final Duration eventDelay;

  /// How long a send takes to be accepted (the real daemon may first respawn
  /// and resume the agent); demo mode uses it to show messages in flight.
  final Duration sendLatency;

  /// How long the scripted tool call runs ([eventDelay] when null); demo
  /// mode lets it run like a real one.
  final Duration? toolDuration;

  bool _disposed = false;
  bool _seeded = false;
  int _projectCounter = 1;
  int _sessionCounter = 3;
  int _mcpServerCounter = 1;
  int _turnCounter = 0;

  final List<Project> _projects = <Project>[];
  final Map<String, Session> _sessions = <String, Session>{};
  final Map<String, McpServerProfile> _mcpServers =
      <String, McpServerProfile>{};
  final Map<String, Map<String, String>> _mcpSecrets =
      <String, Map<String, String>>{};
  final Map<String, Uri> _mcpOAuthRedirects = <String, Uri>{};
  final Map<String, HarnessInfo> _harnesses = <String, HarnessInfo>{
    'omp': const HarnessInfo(id: 'omp', name: 'OMP', version: 'omp/17.3.5'),
    'claude': const HarnessInfo(
      id: 'claude',
      name: 'Claude Code',
      version: '2.1.7 (Claude Code)',
    ),
    'codex': const HarnessInfo(
      id: 'codex',
      name: 'Codex',
      version: 'codex-cli 0.148.0',
    ),
    'ante': const HarnessInfo(
      id: 'ante',
      name: 'Ante',
      version: 'ante 0.preview.83',
    ),
    'goose': const HarnessInfo(id: 'goose', name: 'Goose', version: '1.9.0'),
    'antigravity': const HarnessInfo(
      id: 'antigravity',
      name: 'Google Antigravity',
      version: '1.5.9',
    ),
    'freehand': const HarnessInfo(
      id: 'freehand',
      name: 'Freehand',
      version: 'freehand 0.1.3',
    ),
  };
  final Map<String, String> _environment = <String, String>{};
  DaemonSettings _daemonSettings = const DaemonSettings();
  final Map<String, PushDevice> _pushDevices = <String, PushDevice>{};
  final Map<String, String> _pushTokens = <String, String>{};
  int testPushCalls = 0;

  /// Harness ids updated through [updateHarness], for demo/widget assertions.
  final List<String> harnessUpdateCalls = <String>[];
  int archivePreviewCalls = 0;
  final List<List<String>> clearArchiveCalls = <List<String>>[];
  final Map<String, List<SessionEvent>> _history =
      <String, List<SessionEvent>>{};
  final Map<String, int> _seqBySession = <String, int>{};
  final Map<String, StreamController<SessionEvent>> _eventControllers =
      <String, StreamController<SessionEvent>>{};

  /// sessions currently executing a scripted turn; a second send conflicts.
  final Set<String> _runningScripts = <String>{};
  final Set<String> _cancelRequested = <String>{};

  /// Messages queued behind a running turn, oldest first (PROTOCOL.md
  /// `sessions.send` with `queue`).
  final Map<String, List<QueuedMessage>> _queues =
      <String, List<QueuedMessage>>{};
  final Set<String> _pausedQueues = <String>{};
  int _queueCounter = 0;

  /// Whether the fake harness accepts steering (`SessionQueue.canSteer`).
  bool steering = true;
  final Map<String, String> _pendingPermissions = <String, String>{};

  /// Attachments per session, keyed by attachment id; payloads are served by
  /// [readAttachment] from here (mirroring the daemon's attachment store).
  final Map<String, Map<String, AttachmentData>> _attachmentsBySession =
      <String, Map<String, AttachmentData>>{};

  /// Per-session counters backing `att-<n>` attachment ids.
  final Map<String, int> _attachmentCounters = <String, int>{};
  final Map<String, ({int size, BytesBuilder bytes})> _uploads =
      <String, ({int size, BytesBuilder bytes})>{};
  int _uploadCounter = 0;

  final Map<String, List<FileEntry>> _fileTree = <String, List<FileEntry>>{};
  final Map<String, String> _fileContents = <String, String>{};

  // Git state is keyed by repo root (project path, or the session's worktree
  // cwd) so worktree sessions see their own tree, mirroring the daemon.
  final Map<String, GitStatus> _gitStatus = <String, GitStatus>{};
  final Map<String, List<Branch>> _gitBranches = <String, List<Branch>>{};
  final Map<String, List<GitDiff>> _gitDiffs = <String, List<GitDiff>>{};

  /// Scripted per-session git summaries for the left-rail badges
  /// (`gitSessionSummaries`), keyed by session id; seeded for the two demo
  /// sessions. Tests overwrite entries to drive the badges; the real daemon
  /// computes these from git state.
  final Map<String, SessionGitSummary> sessionGitSummaries =
      <String, SessionGitSummary>{};

  /// Demo/scripting hook: emitting a project id here is what the real
  /// daemon's `git.changed` notification does; tests use it to drive
  /// GitStore's watcher-driven refresh.
  late final StreamController<String> gitChangedController;
  late final StreamController<Session> _sessionUpdatesController;
  late final StreamController<String> _sessionRemovalsController;
  late final StreamController<SessionQueue> _queueController;
  late final StreamController<void> _projectsChangedController;
  late final StreamController<DaemonSettings> _daemonSettingsController;
  late final StreamController<List<PushDevice>> _pushDevicesController;
  late final StreamController<SessionNote> _noteUpdatesController;
  late final StreamController<String> _noteRemovalsController;

  /// Notes in creation order, keyed by note id (`notes.*`).
  final Map<String, SessionNote> _notes = <String, SessionNote>{};
  int _noteCounter = 0;

  // Buddy demo state
  late final StreamController<Buddy> _buddyUpdatesController;
  late final StreamController<String> _buddyRemovalsController;
  late final StreamController<
    ({String buddyId, int seq, bool visible, SessionEvent event})
  >
  _buddyEventsController;
  late final StreamController<({String buddyId, List<BuddyMemo> memos})>
  _buddyMemosController;
  late final StreamController<({String buddyId, List<BuddyWatcher> watchers})>
  _buddyWatchersController;
  final Map<String, Buddy> _buddies = <String, Buddy>{};
  final Map<String, List<({int seq, bool visible, SessionEvent event})>>
  _buddyHistory = <String, List<({int seq, bool visible, SessionEvent event})>>{};
  final Map<String, int> _buddySeq = <String, int>{};
  final Map<String, List<BuddyMemo>> _buddyMemos = <String, List<BuddyMemo>>{};
  final Map<String, List<BuddyWatcher>> _buddyWatchers =
      <String, List<BuddyWatcher>>{};
  final Map<String, List<BuddyTurn>> _buddyTurns = <String, List<BuddyTurn>>{};
  int _buddyCounter = 1;
  int _buddyMemoCounter = 10;
  int _buddyTurnCounter = 10;

  // ---------------------------------------------------------------------
  // Setup
  // ---------------------------------------------------------------------

  /// Seeds the demo project and two sessions. Called lazily on first use so
  /// `FakeDaemonClient()` is safe even when nothing consults it.
  void _ensureSeeded() {
    if (_seeded) return;
    _seeded = true;
    final DateTime now = DateTime.now().toUtc();
    final Project project = Project(
      id: 'proj-demo',
      name: 'Demo Project',
      path: '/demo',
      addedAt: now,
      lastActiveAt: now,
    );
    _projects.add(project);
    _sessions['sess-1'] = Session(
      id: 'sess-1',
      projectId: project.id,
      providerId: 'omp',
      title: 'Build the feature',
      status: SessionStatus.idle,
      model: 'omp-default',
      // omp advertises its selectable models; the current one is contained.
      models: const <String>['omp-default', 'kimi-k3', 'gpt-5.2'],
      // omp advertises its five thinking levels; demo starts at `max` so the
      // selector has a non-null current value (mirrors the real agent).
      thinkingLevel: 'max',
      thinkingLevels: const <String>['off', 'auto', 'low', 'high', 'max'],
      cwd: project.path,
      baseBranch: 'main',
      yolo: false,
      canSleep: true,
      archived: false,
      createdAt: now,
      updatedAt: now,
    );
    _sessions['sess-2'] = Session(
      id: 'sess-2',
      projectId: project.id,
      providerId: 'omp',
      title: 'Plan the refactor',
      status: SessionStatus.idle,
      model: null,
      cwd: project.path,
      baseBranch: null,
      yolo: false,
      canSleep: true,
      archived: false,
      createdAt: now,
      updatedAt: now,
    );
    _eventControllers.clear();
    _history.clear();
    _fileTree
      ..['.'] = List<FileEntry>.unmodifiable(<FileEntry>[
        FileEntry(
          name: 'lib',
          path: 'lib',
          isDir: true,
          size: 0,
          modifiedAt: now,
        ),
        FileEntry(
          name: 'main.dart',
          path: 'main.dart',
          isDir: false,
          size: 120,
          modifiedAt: now,
        ),
        FileEntry(
          name: 'pubspec.yaml',
          path: 'pubspec.yaml',
          isDir: false,
          size: 30,
          modifiedAt: now,
        ),
      ])
      ..['lib'] = List<FileEntry>.unmodifiable(<FileEntry>[
        FileEntry(
          name: 'main.dart',
          path: 'lib/main.dart',
          isDir: false,
          size: 64,
          modifiedAt: now,
        ),
      ]);
    _fileContents
      ..['main.dart'] = 'void main() { print("hi"); }\n'
      ..['pubspec.yaml'] = 'name: demo\n'
      ..['lib/main.dart'] =
          'import "package:flutter/material.dart";\n\n'
          'void main() => runApp(const App());\n';
    _gitStatus[project.path] = const GitStatus(
      branch: 'main',
      ahead: 0,
      behind: 0,
      files: <GitStatusFile>[
        GitStatusFile(
          path: 'lib/main.dart',
          indexStatus: '.',
          worktreeStatus: 'M',
          staged: false,
        ),
      ],
    );
    _gitBranches[project.path] = const <Branch>[
      Branch(name: 'main', isCurrent: true, upstream: 'origin/main'),
      Branch(name: 'feature/x', isCurrent: false, upstream: null),
    ];
    _gitDiffs[project.path] = const <GitDiff>[
      GitDiff(
        path: 'lib/main.dart',
        patch:
            '--- a/lib/main.dart\n+++ b/lib/main.dart\n@@ -1 +1 @@\n'
            '-void main()\n+void main() { print("hi"); }\n',
        isNew: false,
        isDeleted: false,
        isBinary: false,
      ),
    ];
    // Left-rail badges: sess-1 has uncommitted work, two unmerged commits and
    // a pull request under review; sess-2 shares the (dirty) project checkout and has no base branch.
    sessionGitSummaries
      ..['sess-1'] = const SessionGitSummary(
        sessionId: 'sess-1',
        dirty: true,
        aheadOfBase: 2,
        behindBase: 0,
        mergedIntoBase: false,
        pullRequest: SessionPullRequest(
          number: 42,
          url: 'https://github.com/example/speeddial/pull/42',
          state: PullRequestState.open,
          checks: PullRequestChecks.passing,
          review: PullRequestReview.reviewRequired,
        ),
      )
      ..['sess-2'] = const SessionGitSummary(
        sessionId: 'sess-2',
        dirty: true,
        aheadOfBase: null,
        behindBase: null,
        mergedIntoBase: null,
      );
    _sessionUpdatesController = StreamController<Session>.broadcast();
    _sessionRemovalsController = StreamController<String>.broadcast();
    _queueController = StreamController<SessionQueue>.broadcast();
    _projectsChangedController = StreamController<void>.broadcast();
    _daemonSettingsController = StreamController<DaemonSettings>.broadcast();
    _pushDevicesController = StreamController<List<PushDevice>>.broadcast();
    gitChangedController = StreamController<String>.broadcast();
    _noteUpdatesController = StreamController<SessionNote>.broadcast();
    _noteRemovalsController = StreamController<String>.broadcast();
    _buddyUpdatesController = StreamController<Buddy>.broadcast();
    _buddyRemovalsController = StreamController<String>.broadcast();
    _buddyEventsController = StreamController.broadcast();
    _buddyMemosController = StreamController.broadcast();
    _buddyWatchersController = StreamController.broadcast();

    // Seed one demo Buddy with memos, an approved watcher, and a pending
    // approval watcher so the full Buddy UI can be exercised in demo mode.
    const String demoBuddyId = 'buddy-demo';
    _buddyMemos[demoBuddyId] = <BuddyMemo>[
      BuddyMemo(
        id: 1,
        key: 'deploy',
        content: 'Keep an eye on the staging migration before releasing v2.',
        createdAt: now.subtract(const Duration(hours: 2)),
        updatedAt: now.subtract(const Duration(minutes: 45)),
      ),
      BuddyMemo(
        id: 2,
        key: 'prefs',
        content: 'Prefer concise updates; skip non-urgent pings late at night.',
        createdAt: now.subtract(const Duration(days: 1)),
        updatedAt: now.subtract(const Duration(days: 1)),
      ),
    ];
    _buddyWatchers[demoBuddyId] = <BuddyWatcher>[
      BuddyWatcher(
        id: 'w-ci',
        name: 'Staging CI checks',
        script: 'gh run list --branch staging --limit 1 --json conclusion',
        intervalSeconds: 180,
        timeoutSeconds: 15,
        matchKind: BuddyWatcherMatchKind.stdoutContains,
        matchValue: 'success',
        oneShot: true,
        edgeTriggered: true,
        cooldownSeconds: 300,
        enabled: true,
        approved: true,
        lastCheckedAt: now.subtract(const Duration(minutes: 2)),
        lastExitCode: 0,
        lastOutput: '[{"conclusion":"in_progress"}]',
        createdAt: now.subtract(const Duration(hours: 1)),
        updatedAt: now.subtract(const Duration(minutes: 2)),
      ),
      BuddyWatcher(
        id: 'w-disk',
        name: 'Disk space alert',
        script: "df -h / | awk 'NR==2 && int(\$5) > 85 {print \$5}'",
        intervalSeconds: 600,
        timeoutSeconds: 10,
        matchKind: BuddyWatcherMatchKind.nonEmpty,
        oneShot: false,
        edgeTriggered: true,
        cooldownSeconds: 1800,
        enabled: true,
        approved: false,
        createdAt: now.subtract(const Duration(minutes: 20)),
        updatedAt: now.subtract(const Duration(minutes: 20)),
      ),
    ];
    _buddyHistory[demoBuddyId] = <({int seq, bool visible, SessionEvent event})>[
      (
        seq: 1,
        visible: true,
        event: UserMessageEvent(
          text: 'Keep an eye on staging CI and let me know when it is green.',
          seq: 1,
          timestamp: now.subtract(const Duration(minutes: 45)),
        ),
      ),
      (
        seq: 2,
        visible: true,
        event: AgentMessageChunkEvent(
          text:
              'On it. I saved a memo and added a `Staging CI checks` watcher—I will ping you as soon as it passes.',
          messageId: 'demo-buddy-m1',
          seq: 2,
          timestamp: now.subtract(const Duration(minutes: 44)),
        ),
      ),
      (
        seq: 3,
        visible: true,
        event: TurnCompleteEvent(
          stopReason: 'end_turn',
          seq: 3,
          timestamp: now.subtract(const Duration(minutes: 44)),
        ),
      ),
    ];
    _buddySeq[demoBuddyId] = 3;
    _buddyTurns[demoBuddyId] = <BuddyTurn>[
      BuddyTurn(
        id: 'bt-2',
        providerSessionId: 'demo-acp-1',
        providerId: 'claude',
        model: 'claude-sonnet-4',
        source: BuddyTurnSource.heartbeat,
        spoke: false,
        status: 'completed',
        inputTokens: 920,
        outputTokens: 12,
        cacheReadTokens: 780,
        cost: '0.002',
        startedAt: now.subtract(const Duration(minutes: 15)),
        finishedAt: now.subtract(const Duration(minutes: 15)),
      ),
      BuddyTurn(
        id: 'bt-1',
        providerSessionId: 'demo-acp-1',
        providerId: 'claude',
        model: 'claude-sonnet-4',
        source: BuddyTurnSource.user,
        spoke: true,
        status: 'completed',
        inputTokens: 1450,
        outputTokens: 140,
        cost: '0.006',
        startedAt: now.subtract(const Duration(minutes: 45)),
        finishedAt: now.subtract(const Duration(minutes: 44)),
      ),
    ];
    _buddies[demoBuddyId] = Buddy(
      id: demoBuddyId,
      name: 'Ops Buddy',
      persona: 'Watch deployments, CI runs, and flag regressions proactively.',
      providerId: 'claude',
      model: 'claude-sonnet-4',
      models: const <String>['claude-sonnet-4', 'claude-opus-4'],
      thinkingLevel: 'medium',
      thinkingLevels: const <String>['low', 'medium', 'high'],
      heartbeatMinutes: 60,
      sessionIdleMinutes: 30,
      maxContextTokens: 100000,
      maxSessionTurns: 20,
      quietHoursStart: '23:00',
      quietHoursEnd: '08:00',
      autoApproveWatchers: false,
      paused: false,
      status: BuddyStatus.idle,
      dbPath: '/demo/.speeddial/buddies/buddy-demo/buddy.db',
      unreadCount: 0,
      pendingWatcherApprovals: 1,
      activeWatcherCount: 1,
      memoCount: 2,
      lastTurnAt: now.subtract(const Duration(minutes: 15)),
      nextHeartbeatAt: now.add(const Duration(minutes: 45)),
      createdAt: now.subtract(const Duration(days: 1)),
      updatedAt: now.subtract(const Duration(minutes: 15)),
    );
    // A short to-do list on each demo session, one item already done.
    for (final (String sessionId, String text, bool done)
        in <(String, String, bool)>[
          ('sess-1', 'Check the empty-state copy', true),
          ('sess-1', 'Add a widget test for the retry card', false),
          ('sess-2', 'Ask about the release date', false),
        ]) {
      final String id = 'note-${++_noteCounter}';
      _notes[id] = SessionNote(
        id: id,
        sessionId: sessionId,
        projectId: project.id,
        text: text,
        done: done,
        createdAt: now,
        updatedAt: now,
        doneAt: done ? now : null,
      );
    }
  }

  Project _project(String id) {
    for (final Project p in _projects) {
      if (p.id == id) return p;
    }
    throw DaemonError(kErrNotFound, 'unknown project: $id');
  }

  void _requireSession(String id) {
    if (!_sessions.containsKey(id)) {
      throw DaemonError(kErrNotFound, 'unknown session: $id');
    }
  }

  // ---------------------------------------------------------------------
  // Daemon / projects
  // ---------------------------------------------------------------------

  @override
  Future<DaemonInfo> info() async {
    _ensureSeeded();
    return const DaemonInfo(
      version: '0.0.0-fake',
      protocolVersion: 1,
      authRequired: false,
      voiceAvailable: true,
      providers: <ProviderInfo>[
        ProviderInfo(
          id: 'omp',
          name: 'OMP Agent',
          available: true,
          command: 'omp',
          models: <String>['omp-default', 'omp-fast'],
        ),
        ProviderInfo(
          id: 'claude',
          name: 'Claude',
          available: true,
          command: 'npx -y @zed-industries/claude-code-acp',
          models: <String>['claude-sonnet'],
        ),
        ProviderInfo(
          id: 'codex',
          name: 'Codex',
          available: true,
          command: 'codex app-server --stdio',
          models: <String>['gpt-5.4'],
          protocol: 'codex',
          sandboxModes: <SessionSandboxMode>[
            SessionSandboxMode.workspaceWrite,
            SessionSandboxMode.unrestricted,
          ],
        ),
        ProviderInfo(
          id: 'ante',
          name: 'Ante',
          available: true,
          command: 'ante serve --stdio',
          protocol: 'ante',
          // Provider-qualified: the same model id can exist under several
          // upstream Ante providers.
          models: <String>[
            'cerebras/gemma-4-31b',
            'openai-subscription/gpt-5.6-sol',
            'openai-subscription/gpt-5.6-luna',
            'zai/glm-5.2',
          ],
        ),
        ProviderInfo(
          id: 'goose',
          name: 'Goose',
          available: true,
          command: 'goose acp',
          models: <String>[],
        ),
        ProviderInfo(
          id: 'antigravity',
          name: 'Google Antigravity',
          available: true,
          command: 'agy acp',
          models: <String>[],
        ),
        ProviderInfo(
          id: 'freehand',
          name: 'Freehand',
          available: true,
          command: 'freehand acp',
          models: <String>[
            'Google Gemini/models/gemini-4-neon',
            'OpenRouter/openai/gpt-6.3-astra',
            'xAI/grok-4.7',
          ],
        ),
      ],
    );
  }

  @override
  Future<DaemonSettings> daemonSettings() async {
    _ensureSeeded();
    return _daemonSettings;
  }

  @override
  Future<DaemonSettings> updateDaemonSettings({
    int? autoSleepMinutes,
    bool? mobilePushEnabled,
  }) async {
    _ensureSeeded();
    if (autoSleepMinutes != null && autoSleepMinutes < 0) {
      throw DaemonError(
        -32602,
        'autoSleepMinutes must be a non-negative whole number of minutes',
      );
    }
    if (autoSleepMinutes != null || mobilePushEnabled != null) {
      _daemonSettings = DaemonSettings(
        autoSleepMinutes: autoSleepMinutes ?? _daemonSettings.autoSleepMinutes,
        mobilePushEnabled:
            mobilePushEnabled ?? _daemonSettings.mobilePushEnabled,
      );
      if (!_disposed) _daemonSettingsController.add(_daemonSettings);
    }
    return _daemonSettings;
  }

  List<PushDevice> _sortedPushDevices() {
    final List<PushDevice> devices = _pushDevices.values.toList()
      ..sort((PushDevice a, PushDevice b) {
        final int byTime = b.updatedAt.compareTo(a.updatedAt);
        return byTime != 0 ? byTime : a.id.compareTo(b.id);
      });
    return List<PushDevice>.unmodifiable(devices);
  }

  /// Test helper: inspect the last token registered for [deviceId].
  String? registeredPushToken(String deviceId) => _pushTokens[deviceId];

  @override
  Future<PushDevice> registerPushDevice({
    required String deviceId,
    required PushPlatform platform,
    required String token,
    String? name,
  }) async {
    _ensureSeeded();
    final PushDevice device = PushDevice(
      id: deviceId,
      platform: platform,
      name: name == null || name.trim().isEmpty ? null : name.trim(),
      updatedAt: DateTime.now().toUtc(),
    );
    _pushDevices[deviceId] = device;
    _pushTokens[deviceId] = token;
    if (!_disposed) _pushDevicesController.add(_sortedPushDevices());
    return device;
  }

  @override
  Future<void> unregisterPushDevice(String deviceId) async {
    _ensureSeeded();
    final bool removed = _pushDevices.remove(deviceId) != null;
    _pushTokens.remove(deviceId);
    if (removed && !_disposed) {
      _pushDevicesController.add(_sortedPushDevices());
    }
  }

  @override
  Future<List<PushDevice>> listPushDevices() async {
    _ensureSeeded();
    return _sortedPushDevices();
  }

  @override
  Future<PushTestResult> sendTestPush({String? deviceId}) async {
    _ensureSeeded();
    testPushCalls += 1;
    if (deviceId != null) {
      if (!_pushDevices.containsKey(deviceId)) {
        throw const DaemonError(
          kErrNotFound,
          'Push device is not registered on this daemon',
        );
      }
      return const PushTestResult(sent: 1, failed: 0, removed: 0);
    }
    return PushTestResult(sent: _pushDevices.length, failed: 0, removed: 0);
  }

  @override
  Future<List<HarnessInfo>> listHarnesses() async =>
      List<HarnessInfo>.unmodifiable(_harnesses.values);

  @override
  Future<HarnessInfo> updateHarness(String id) async {
    final HarnessInfo? current = _harnesses[id];
    if (current == null) {
      throw DaemonError(kErrNotFound, 'Unknown harness: $id');
    }
    harnessUpdateCalls.add(id);
    final HarnessInfo updated = HarnessInfo(
      id: current.id,
      name: current.name,
      version: current.version,
    );
    _harnesses[id] = updated;
    return updated;
  }

  @override
  Future<List<String>> listEnvironmentNames() async =>
      _environment.keys.toList(growable: false)..sort();

  @override
  Future<List<String>> updateEnvironment({
    Map<String, String> set = const <String, String>{},
    List<String> remove = const <String>[],
  }) async {
    for (final String name in remove) {
      _environment.remove(name);
    }
    _environment.addAll(set);
    return listEnvironmentNames();
  }

  @override
  Future<List<Project>> listProjects() async {
    _ensureSeeded();
    return List<Project>.unmodifiable(_projects);
  }

  @override
  Future<Project> addProject(String path, {String? name}) async {
    _ensureSeeded();
    final DateTime now = DateTime.now().toUtc();
    final String trimmed = path.endsWith('/')
        ? path.substring(0, path.length - 1)
        : path;
    final String fallback = trimmed.substring(trimmed.lastIndexOf('/') + 1);
    final Project project = Project(
      id: 'proj-${_projectCounter++}',
      name: name ?? (fallback.isEmpty ? path : fallback),
      path: path,
      addedAt: now,
      lastActiveAt: now,
    );
    _projects.add(project);
    _gitStatus[project.path] = const GitStatus(
      branch: 'main',
      ahead: 0,
      behind: 0,
      files: <GitStatusFile>[],
    );
    _gitBranches[project.path] = const <Branch>[
      Branch(name: 'main', isCurrent: true, upstream: null),
    ];
    _gitDiffs[project.path] = const <GitDiff>[];
    _projectsChangedController.add(null);
    return project;
  }

  @override
  Future<void> removeProject(String id) async {
    _ensureSeeded();
    _project(id);
    _projects.removeWhere((Project p) => p.id == id);
    final List<String> removed = <String>[
      for (final Session s in _sessions.values.where(
        (Session s) => s.projectId == id,
      ))
        s.id,
    ];
    for (final String sessionId in removed) {
      _removeSession(sessionId);
    }
    final List<String> removedMcpServers = <String>[
      for (final McpServerProfile profile in _mcpServers.values)
        if (profile.projectIds.length == 1 && profile.projectIds.contains(id))
          profile.id,
    ];
    for (final String serverId in removedMcpServers) {
      _mcpServers.remove(serverId);
      _mcpSecrets.remove(serverId);
      _mcpOAuthRedirects.remove(serverId);
    }
    for (final profile in _mcpServers.values.toList()) {
      if (!profile.projectIds.contains(id)) continue;
      _mcpServers[profile.id] = McpServerProfile.fromJson({
        ...profile.toJson(),
        'projectIds': profile.projectIds.where((value) => value != id).toList(),
      });
    }
    _projectsChangedController.add(null);
  }
  // ---------------------------------------------------------------------
  // MCP servers
  // ---------------------------------------------------------------------

  @override
  Future<List<McpServerProfile>> listMcpServers() async =>
      List<McpServerProfile>.unmodifiable(
        _mcpServers.values.toList()..sort(
          (McpServerProfile a, McpServerProfile b) =>
              b.createdAt.compareTo(a.createdAt),
        ),
      );

  @override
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
  }) async {
    _ensureSeeded();
    for (final id in projectIds ?? [?projectId]) {
      _project(id);
    }
    for (final String buddyId in buddyIds ?? const <String>[]) {
      if (!_buddies.containsKey(buddyId)) {
        throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
      }
    }
    final DateTime now = DateTime.now().toUtc();
    final String id = 'mcp-${_mcpServerCounter++}';
    _mcpSecrets[id] = Map<String, String>.of(secrets);
    final McpServerProfile profile = McpServerProfile(
      id: id,
      projectId: projectId,
      projectIds: projectIds,
      buddyIds: buddyIds?.toSet().toList() ?? const <String>[],
      name: name,
      transport: transport,
      enabled: enabled,
      command: command,
      args: List<String>.unmodifiable(args),
      url: url,
      secretNames: secrets.keys.toList(growable: false)..sort(),
      authType: authType,
      oauthClientId: oauthClientId,
      oauthClientSecretConfigured:
          oauthClientSecret != null && oauthClientSecret.isNotEmpty,
      createdAt: now,
      updatedAt: now,
    );
    _mcpServers[id] = profile;
    return profile;
  }

  @override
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
  }) async {
    _ensureSeeded();
    final McpServerProfile? current = _mcpServers[id];
    if (current == null) {
      throw DaemonError(kErrNotFound, 'Unknown MCP server: $id');
    }
    for (final id in projectIds ?? [?projectId]) {
      _project(id);
    }
    for (final String buddyId in buddyIds ?? const <String>[]) {
      if (!_buddies.containsKey(buddyId)) {
        throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
      }
    }
    final Map<String, String> stored = _mcpSecrets.putIfAbsent(
      id,
      () => <String, String>{},
    );
    for (final String secretName in removeSecretNames) {
      stored.remove(secretName);
    }
    stored.addAll(secrets);
    final bool resetOAuth =
        current.authType != authType ||
        current.url != url ||
        (oauthClientId != null && oauthClientId != current.oauthClientId);
    final McpServerProfile profile = McpServerProfile(
      projectId: projectId,
      projectIds: projectIds,
      buddyIds: buddyIds != null ? buddyIds.toSet().toList() : current.buddyIds,
      id: id,
      name: name,
      transport: transport,
      enabled: enabled,
      command: command,
      args: List<String>.unmodifiable(args),
      url: url,
      secretNames: stored.keys.toList(growable: false)..sort(),
      authType: authType,
      oauthStatus: authType.isOAuth && !resetOAuth
          ? current.oauthStatus
          : McpOAuthStatus.notConnected,
      oauthClientId: authType.isOAuth
          ? oauthClientId ?? current.oauthClientId
          : null,
      oauthClientSecretConfigured:
          authType.isOAuth &&
          ((oauthClientSecret != null && oauthClientSecret.isNotEmpty) ||
              (!resetOAuth && current.oauthClientSecretConfigured)),
      oauthScopes: resetOAuth ? const <String>[] : current.oauthScopes,
      oauthExpiresAt: resetOAuth ? null : current.oauthExpiresAt,
      oauthError: resetOAuth ? null : current.oauthError,
      createdAt: current.createdAt,
      updatedAt: DateTime.now().toUtc(),
    );
    _mcpServers[id] = profile;
    if (resetOAuth) _mcpOAuthRedirects.remove(id);
    return profile;
  }

  @override
  Future<void> deleteMcpServer(String id) async {
    if (_mcpServers.remove(id) == null) {
      throw DaemonError(kErrNotFound, 'Unknown MCP server: $id');
    }
    _mcpSecrets.remove(id);
    _mcpOAuthRedirects.remove(id);
  }

  @override
  Future<McpOAuthFlow> beginMcpOAuth(String id, {Uri? redirectUri}) async {
    final McpServerProfile current = _requireMcpOAuth(id);
    if (redirectUri == null) {
      _mcpOAuthRedirects.remove(id);
    } else {
      _mcpOAuthRedirects[id] = redirectUri;
    }
    _mcpServers[id] = _copyMcpOAuth(
      current,
      status: McpOAuthStatus.authorizing,
    );
    return McpOAuthFlow(
      flowId: 'fake-oauth-$id',
      authorizationUrl: 'https://auth.example/authorize?state=fake-oauth-$id',
    );
  }

  @override
  Future<McpServerProfile> completeMcpOAuth(
    String id,
    String flowId,
    Uri callbackUri,
  ) async {
    final McpServerProfile current = _requireMcpOAuth(id);
    final Uri? redirectUri = _mcpOAuthRedirects[id];
    if (flowId != 'fake-oauth-$id' ||
        redirectUri == null ||
        callbackUri.queryParameters['state'] != flowId ||
        callbackUri.scheme != redirectUri.scheme ||
        callbackUri.host != redirectUri.host ||
        callbackUri.port != redirectUri.port ||
        callbackUri.path != redirectUri.path) {
      throw DaemonError(kErrConflict, 'OAuth callback does not match flow');
    }
    final McpServerProfile authorized = _copyMcpOAuth(
      current,
      status: McpOAuthStatus.authorized,
      scopes: const <String>['mcp'],
      expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
    );
    _mcpServers[id] = authorized;
    _mcpOAuthRedirects.remove(id);
    return authorized;
  }

  @override
  Future<McpServerProfile> mcpOAuthStatus(String id, String flowId) async {
    final McpServerProfile current = _requireMcpOAuth(id);
    if (flowId != 'fake-oauth-$id') {
      throw DaemonError(kErrNotFound, 'Unknown OAuth flow');
    }
    if (current.oauthStatus == McpOAuthStatus.authorizing &&
        !_mcpOAuthRedirects.containsKey(id)) {
      final McpServerProfile authorized = _copyMcpOAuth(
        current,
        status: McpOAuthStatus.authorized,
        scopes: const <String>['mcp'],
        expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
      );
      _mcpServers[id] = authorized;
      return authorized;
    }
    return current;
  }

  @override
  Future<McpServerProfile> disconnectMcpOAuth(String id) async {
    final McpServerProfile current = _requireMcpOAuth(id);
    final McpServerProfile disconnected = _copyMcpOAuth(
      current,
      status: McpOAuthStatus.notConnected,
    );
    _mcpServers[id] = disconnected;
    _mcpOAuthRedirects.remove(id);
    return disconnected;
  }

  McpServerProfile _requireMcpOAuth(String id) {
    final McpServerProfile? profile = _mcpServers[id];
    if (profile == null) {
      throw DaemonError(kErrNotFound, 'Unknown MCP server: $id');
    }
    if (profile.transport != McpTransport.http || !profile.authType.isOAuth) {
      throw DaemonError(kErrConflict, 'MCP server does not use OAuth');
    }
    return profile;
  }

  McpServerProfile _copyMcpOAuth(
    McpServerProfile profile, {
    required McpOAuthStatus status,
    List<String> scopes = const <String>[],
    DateTime? expiresAt,
    String? error,
  }) => McpServerProfile(
    id: profile.id,
    projectIds: profile.projectIds,
    name: profile.name,
    transport: profile.transport,
    enabled: profile.enabled,
    command: profile.command,
    args: profile.args,
    url: profile.url,
    secretNames: profile.secretNames,
    authType: profile.authType,
    oauthStatus: status,
    oauthClientId: profile.oauthClientId,
    oauthClientSecretConfigured: profile.oauthClientSecretConfigured,
    oauthScopes: scopes,
    oauthExpiresAt: expiresAt,
    oauthError: error,
    createdAt: profile.createdAt,
    updatedAt: DateTime.now().toUtc(),
  );

  // ---------------------------------------------------------------------
  // Sessions
  // ---------------------------------------------------------------------

  @override
  Future<List<Session>> findSessionsByPullRequest(String url) async =>
      <Session>[];

  @override
  Future<List<Session>> listSessions({
    String? projectId,
    bool includeArchived = false,
  }) async {
    _ensureSeeded();
    return List<Session>.unmodifiable(
      _sessions.values.where(
        (Session s) =>
            (projectId == null || s.projectId == projectId) &&
            (includeArchived || !s.archived),
      ),
    );
  }

  @override
  Future<SessionSearchPage> searchSessions({
    required String query,
    String? projectId,
    bool includeArchived = false,
    int limit = 50,
    SessionSearchCursor? cursor,
  }) async {
    _ensureSeeded();
    final String needle = query.trim().toLowerCase();
    if (needle.runes.length < sessionSearchMinLength ||
        query.trim().length > sessionSearchMaxLength ||
        query.contains('\u0000') ||
        limit < 1 ||
        limit > 100) {
      throw DaemonError(-32602, 'Invalid search query or limit');
    }
    final List<Session> sessions =
        _sessions.values
            .where(
              (Session s) =>
                  (includeArchived || !s.archived) &&
                  (projectId == null || s.projectId == projectId) &&
                  (cursor == null ||
                      s.lastActivityAt.isBefore(cursor.lastActivityAt) ||
                      s.lastActivityAt == cursor.lastActivityAt &&
                          s.id.compareTo(cursor.id) < 0),
            )
            .toList()
          ..sort((Session a, Session b) {
            final int activity = b.lastActivityAt.compareTo(a.lastActivityAt);
            return activity == 0 ? b.id.compareTo(a.id) : activity;
          });
    final List<SessionSearchResult> results = <SessionSearchResult>[];
    for (final Session session in sessions) {
      final Map<String, StringBuffer> messages = <String, StringBuffer>{
        'title': StringBuffer(session.title),
      };
      int turn = 0;
      String lastKind = '';
      String lastKey = '';
      for (final SessionEvent event
          in _history[session.id] ?? <SessionEvent>[]) {
        final Map<String, Object?> json = event.toJson();
        final String kind = json['type'] as String;
        final int seq = event.seq!;
        if (kind == 'userMessage' || kind == 'turnComplete') turn = seq;
        final bool chunk =
            kind == 'agentMessageChunk' || kind == 'agentThoughtChunk';
        final String? id = json['messageId'] as String?;
        final String key = chunk && id != null
            ? '$kind:$turn:id:$id'
            : chunk && lastKind == kind && !lastKey.contains(':id:')
            ? lastKey
            : '$kind:$seq';
        final String? text = switch (kind) {
          'userMessage' ||
          'agentMessageChunk' ||
          'agentThoughtChunk' => json['text'] as String?,
          'sessionError' => json['message'] as String?,
          _ => null,
        };
        if (text != null) {
          messages.putIfAbsent(key, StringBuffer.new).write(text);
        }
        lastKind = kind;
        lastKey = key;
      }
      final String? match = messages.values
          .map((StringBuffer b) => b.toString())
          .where((String text) => text.toLowerCase().contains(needle))
          .firstOrNull;
      if (match == null) continue;
      results.add(
        SessionSearchResult(
          session: session,
          projectName: _projects
              .where((Project p) => p.id == session.projectId)
              .firstOrNull
              ?.name,
          excerpt: sessionSearchExcerpt(match, needle),
        ),
      );
      if (results.length > limit) break;
    }
    final bool hasMore = results.length > limit;
    if (hasMore) results.removeLast();
    final Session? last = results.lastOrNull?.session;
    return SessionSearchPage(
      results: results,
      nextCursor: hasMore && last != null
          ? SessionSearchCursor(
              lastActivityAt: last.lastActivityAt,
              id: last.id,
            )
          : null,
    );
  }

  @override
  Future<Session> createSession({
    required String projectId,
    required String providerId,
    String? model,
    String? title,
    String? baseBranch,
    SessionSandboxMode? sandboxMode,
    bool yolo = false,
    bool shortPrompt = false,
  }) async {
    _ensureSeeded();
    _project(projectId);
    final DateTime now = DateTime.now().toUtc();
    final String id = 'sess-${_sessionCounter++}';
    // omp, ante, and freehand advertise selectable models; other providers
    // expose none.
    final List<String> models = switch (providerId) {
      'omp' => const <String>['omp-default', 'kimi-k3', 'gpt-5.2'],
      'ante' => const <String>[
        'cerebras/gemma-4-31b',
        'openai-subscription/gpt-5.6-sol',
        'openai-subscription/gpt-5.6-luna',
        'zai/glm-5.2',
      ],
      'freehand' => const <String>[
        'Google Gemini/models/gemini-4-neon',
        'Google Gemini/models/gemini-4-argon',
        'OpenRouter/openai/gpt-6.3-astra',
        'xAI/grok-4.7',
      ],
      _ => const <String>[],
    };
    final String? resolvedModel;
    final List<String> sessionModels;
    if (providerId == 'ante' || providerId == 'freehand') {
      resolvedModel = model ?? models.first;
      sessionModels = <String>{...models, resolvedModel}.toList();
    } else {
      // Falls back to the provider's default model (mirrors the agent's
      // best-effort adoption of an unlisted model id). Providers without a
      // model option keep the caller's id as a locally persisted preference.
      resolvedModel = models.isEmpty
          ? model
          : (models.contains(model) ? model : models.first);
      sessionModels = models;
    }
    final Session session = Session(
      id: id,
      projectId: projectId,
      providerId: providerId,
      title: title ?? kDefaultSessionTitle,
      status: SessionStatus.idle,
      model: resolvedModel,
      models: sessionModels,
      // No real git here: a base branch just moves the cwd to a plausible
      // worktree path, mirroring the daemon's layout.
      cwd: baseBranch == null
          ? _project(projectId).path
          : '${_project(projectId).path}/../.speeddial-worktrees/'
                '${_project(projectId).name.toLowerCase()}-$id',
      baseBranch: baseBranch,
      // omp and freehand advertise thinking levels; other providers expose none.
      thinkingLevel: switch (providerId) {
        'omp' => 'max',
        'freehand' => 'high',
        _ => null,
      },
      thinkingLevels: switch (providerId) {
        'omp' => const <String>['off', 'auto', 'low', 'high', 'max'],
        'freehand' => const <String>['low', 'medium', 'high', 'xhigh'],
        _ => const <String>[],
      },
      sandboxMode: sandboxMode,
      yolo: yolo,
      shortPrompt: shortPrompt,
      archived: false,
      createdAt: now,
      updatedAt: now,
    );
    _sessions[session.id] = session;
    if (baseBranch != null) {
      // A fresh worktree branched off the remote tip is clean; give it its
      // own git state so session-scoped git calls see the worktree, not the
      // main checkout.
      final String branch = 'speeddial/${session.id}';
      _gitStatus[session.cwd] = GitStatus(
        branch: branch,
        ahead: 0,
        behind: 0,
        files: const <GitStatusFile>[],
      );
      _gitBranches[session.cwd] = <Branch>[
        Branch(name: branch, isCurrent: true, upstream: null),
      ];
      _gitDiffs[session.cwd] = const <GitDiff>[];
    }
    _sessionUpdatesController.add(session);
    return session;
  }

  @override
  Future<Session> forkSession(String sessionId, int? seq) async {
    _ensureSeeded();
    _requireSession(sessionId);
    final Session source = _sessions[sessionId]!;
    final List<SessionEvent> sourceHistory =
        _history[sessionId] ?? const <SessionEvent>[];
    SessionEvent? boundary;
    for (final SessionEvent event in sourceHistory) {
      if (event.seq == seq) {
        boundary = event;
        break;
      }
    }
    if (seq != null &&
        boundary is! UserMessageEvent &&
        boundary is! AgentMessageChunkEvent) {
      throw const DaemonError(
        -32602,
        'seq must identify a user or agent message event',
      );
    }

    final DateTime now = DateTime.now().toUtc();
    final String id = 'sess-${_sessionCounter++}';
    final Session fork = Session(
      id: id,
      projectId: source.projectId,
      providerId: source.providerId,
      title: 'Fork of ${source.title}',
      status: SessionStatus.idle,
      model: source.model,
      models: source.models,
      cwd: source.cwd,
      baseBranch: source.baseBranch,
      thinkingLevel: source.thinkingLevel,
      thinkingLevels: source.thinkingLevels,
      sandboxMode: source.sandboxMode,
      yolo: source.yolo,
      shortPrompt: source.shortPrompt,
      preparing: source.preparing,
      preparationStep: source.preparationStep,
      archived: false,
      createdAt: now,
      updatedAt: now,
    );

    final copiedEvents = <SessionEvent>[];
    final copiedAttachments = <String, AttachmentData>{};
    final copiedAttachmentIds = <String, Attachment>{};
    var attachmentCounter = 0;

    Attachment copyAttachment(Attachment attachment) {
      final Attachment? existing = copiedAttachmentIds[attachment.id];
      if (existing != null) return existing;
      final AttachmentData? data =
          _attachmentsBySession[sessionId]?[attachment.id];
      if (data == null) {
        throw StateError('Missing attachment payload for ${attachment.id}');
      }
      final String attachmentId = 'att-${++attachmentCounter}';
      final AttachmentData cloned = AttachmentData(
        id: attachmentId,
        name: data.name,
        mimeType: data.mimeType,
        size: data.size,
        data: data.data,
      );
      copiedAttachments[attachmentId] = cloned;
      final Attachment metadata = Attachment(
        id: cloned.id,
        name: cloned.name,
        mimeType: cloned.mimeType,
        size: cloned.size,
      );
      copiedAttachmentIds[attachment.id] = metadata;
      return metadata;
    }

    for (final SessionEvent event in sourceHistory) {
      final int? eventSeq = event.seq;
      if (eventSeq == null || (seq != null && eventSeq > seq)) break;
      final SessionEvent copy;
      if (event case UserMessageEvent(:final text, :final attachments)) {
        copy = UserMessageEvent(
          text: text,
          attachments: attachments.map(copyAttachment).toList(growable: false),
          seq: eventSeq,
          timestamp: event.timestamp,
        );
      } else if (event case ImageEvent(:final attachment)) {
        copy = ImageEvent(
          attachment: copyAttachment(attachment),
          seq: eventSeq,
          timestamp: event.timestamp,
        );
      } else if (event case ToolCallEvent(:final toolCall)) {
        copy = ToolCallEvent(
          toolCall: ToolCall(
            id: toolCall.id,
            title: toolCall.title,
            kind: toolCall.kind,
            status: toolCall.status,
            content: <ToolCallContent>[
              for (final ToolCallContent content in toolCall.content)
                if (content case ToolCallImage(:final attachment))
                  ToolCallImage(attachment: copyAttachment(attachment))
                else
                  content,
            ],
            locations: toolCall.locations,
            rawInput: toolCall.rawInput,
            rawOutput: toolCall.rawOutput,
          ),
          seq: eventSeq,
          timestamp: event.timestamp,
        );
      } else {
        copy = SessionEvent.fromJson(event.toJson());
      }
      copiedEvents.add(copy);
    }

    _sessions[id] = fork;
    _history[id] = copiedEvents;
    _seqBySession[id] = seq ?? (_seqBySession[sessionId] ?? 0);
    if (copiedAttachments.isNotEmpty) {
      _attachmentsBySession[id] = copiedAttachments;
      _attachmentCounters[id] = attachmentCounter;
    }
    _sessionUpdatesController.add(fork);
    return fork;
  }

  @override
  Future<List<NativeCommand>> listCommands(String sessionId) async {
    _ensureSeeded();
    _requireSession(sessionId);
    final Session session = _sessions[sessionId]!;
    return switch (session.providerId) {
      'codex' => const <NativeCommand>[
        NativeCommand(
          name: 'compact',
          description: 'Compact conversation context',
        ),
        NativeCommand(
          name: 'review',
          description: 'Review uncommitted changes',
          argumentHint: 'review instructions',
        ),
      ],
      'ante' => const <NativeCommand>[
        NativeCommand(
          name: 'provider',
          description: 'Show or switch the Ante upstream provider',
          argumentHint: '[provider] [model]',
        ),
        NativeCommand(
          name: 'rewind',
          description: 'Rewind before a user turn (latest by default); files stay unchanged',
          argumentHint: '[message sequence]',
        ),
        NativeCommand(
          name: 'fork',
          description: 'Fork the conversation through a message',
          argumentHint: '[message sequence]',
        ),
        NativeCommand(
          name: 'compact',
          description: 'Compact conversation context',
          argumentHint: 'instructions',
        ),
        NativeCommand(
          name: 'context',
          description: 'Show context usage by category',
        ),
      ],
      _ => const <NativeCommand>[],
    };
  }

  @override
  Future<void> runCommand(
    String sessionId,
    String name, {
    String arguments = '',
  }) async {
    final List<NativeCommand> commands = await listCommands(sessionId);
    if (!commands.any((NativeCommand command) => command.name == name)) {
      throw DaemonError(kErrConflict, 'Unknown native command: /$name');
    }
    if (_sessions[sessionId]!.providerId == 'ante' &&
        {'provider', 'rewind', 'fork'}.contains(name)) {
      if (_runningScripts.contains(sessionId)) {
        throw const DaemonError(kErrConflict, 'A turn is already running');
      }
      final args = arguments.trim();
      if (name == 'rewind') {
        final seq = args.isEmpty ? null : int.tryParse(args);
        final turns = (_history[sessionId] ?? [])
            .whereType<UserMessageEvent>()
            .where(
              (e) => !e.text.startsWith('/') && (seq == null || e.seq == seq),
            )
            .toList();
        if ((args.isNotEmpty && seq == null) || turns.isEmpty) {
          throw const DaemonError(
            kErrConflict,
            'No recorded turn at this boundary',
          );
        }
        final boundary = turns.last.seq!;
        _history[sessionId]!.removeWhere((e) => e.seq! >= boundary);
        _emit(sessionId, HistoryRewoundEvent(beforeSeq: boundary));
      } else if (name == 'provider' && args.isNotEmpty) {
        final parts = args.split(RegExp(r'\s+'));
        final models = (await info()).providers
            .firstWhere((p) => p.id == 'ante')
            .models
            .where((m) => m.startsWith('${parts.first}/'))
            .map((m) => m.substring(parts.first.length + 1))
            .toList();
        if (models.isEmpty ||
            parts.length > 2 ||
            (parts.length == 2 && !models.contains(parts.last))) {
          throw const DaemonError(-32602, 'Unknown provider or model');
        }
        await setModel(
          sessionId,
          '${parts.first}/${parts.length == 2 ? parts.last : models.first}',
        );
      } else if (name == 'fork') {
        final seq = args.isEmpty ? null : int.tryParse(args);
        if (args.isNotEmpty && seq == null) {
          throw const DaemonError(-32602, 'Invalid message sequence');
        }
        await forkSession(sessionId, seq);
      }
      _emit(
        sessionId,
        UserMessageEvent(text: '/$name${args.isEmpty ? '' : ' $args'}'),
      );
      _emit(sessionId, const TurnCompleteEvent(stopReason: 'command'));
      return;
    }
    await sendMessage(
      sessionId,
      '/$name${arguments.isEmpty ? '' : ' $arguments'}',
    );
  }

  @override
  Future<void> retryMessage(String sessionId, int seq) async {
    final events = _history[sessionId] ?? const <SessionEvent>[];
    if (events.isEmpty ||
        events.last is! SessionErrorEvent ||
        (events.last as SessionErrorEvent).retryMessageSeq != seq) {
      throw DaemonError(kErrConflict, 'This message is no longer retryable');
    }
    final message = events.whereType<UserMessageEvent>().firstWhere(
      (e) => e.seq == seq,
    );
    final attachments = <OutgoingAttachment>[];
    for (final metadata in message.attachments) {
      final data = await readAttachment(sessionId, metadata.id);
      attachments.add(
        OutgoingAttachment(
          name: data.name,
          mimeType: data.mimeType,
          data: data.data,
        ),
      );
    }
    await sendMessage(sessionId, message.text, attachments: attachments);
  }

  @override
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  }) async {
    _ensureSeeded();
    _requireSession(sessionId);
    if (_runningScripts.contains(sessionId)) {
      throw const DaemonError(kErrConflict, 'a turn is already running');
    }
    await _startTurn(
      sessionId,
      text,
      _persistAttachments(sessionId, attachments),
    );
  }

  @override
  Future<QueuedMessage?> queueMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  }) async {
    _ensureSeeded();
    _requireSession(sessionId);
    final List<QueuedMessage> queue = _queues[sessionId] ?? <QueuedMessage>[];
    final bool waiting = queue.isNotEmpty && !_pausedQueues.contains(sessionId);
    if (!_runningScripts.contains(sessionId) && !waiting) {
      await sendMessage(sessionId, text, attachments: attachments);
      return null;
    }
    final QueuedMessage message = QueuedMessage(
      id: 'queued-${++_queueCounter}',
      text: text,
      attachments: _persistAttachments(sessionId, attachments),
      createdAt: DateTime.now().toUtc(),
    );
    _queues.putIfAbsent(sessionId, () => <QueuedMessage>[]).add(message);
    _publishQueue(sessionId);
    return message;
  }

  @override
  Future<SessionQueue> sessionQueue(String sessionId) async {
    _ensureSeeded();
    _requireSession(sessionId);
    return _queueSnapshot(sessionId);
  }

  @override
  Future<QueuedMessage> unqueueMessage(
    String sessionId,
    String messageId,
  ) async {
    _ensureSeeded();
    final QueuedMessage message = _queuedMessage(sessionId, messageId);
    _queues[sessionId]!.remove(message);
    _publishQueue(sessionId);
    return message;
  }

  @override
  Future<bool> sendQueuedMessage(String sessionId, String messageId) async {
    _ensureSeeded();
    final QueuedMessage message = _queuedMessage(sessionId, messageId);
    if (_runningScripts.contains(sessionId)) {
      if (!steering) {
        throw const DaemonError(
          kErrConflict,
          'This agent cannot take messages during a turn',
        );
      }
      _queues[sessionId]!.remove(message);
      _publishQueue(sessionId);
      _emit(
        sessionId,
        UserMessageEvent(text: message.text, attachments: message.attachments),
      );
      return true;
    }
    _queues[sessionId]!.remove(message);
    _pausedQueues.remove(sessionId);
    _publishQueue(sessionId);
    await _startTurn(sessionId, message.text, message.attachments);
    return false;
  }

  QueuedMessage _queuedMessage(String sessionId, String messageId) {
    _requireSession(sessionId);
    for (final QueuedMessage message
        in _queues[sessionId] ?? const <QueuedMessage>[]) {
      if (message.id == messageId) return message;
    }
    throw DaemonError(kErrNotFound, 'Queued message not found: $messageId');
  }

  SessionQueue _queueSnapshot(String sessionId) {
    final List<QueuedMessage> messages =
        _queues[sessionId] ?? const <QueuedMessage>[];
    return SessionQueue(
      sessionId: sessionId,
      messages: List<QueuedMessage>.unmodifiable(messages),
      canSteer: steering,
      paused: messages.isNotEmpty && _pausedQueues.contains(sessionId),
    );
  }

  void _publishQueue(String sessionId) {
    if (_queues[sessionId]?.isEmpty ?? false) {
      _queues.remove(sessionId);
      _pausedQueues.remove(sessionId);
    }
    if (_disposed) return;
    _queueController.add(_queueSnapshot(sessionId));
  }

  /// After a turn: start the next queued message, or pause the queue when
  /// the turn was cancelled, like the daemon.
  void _afterTurn(String sessionId, String stopReason) {
    final List<QueuedMessage>? queue = _queues[sessionId];
    if (queue == null || queue.isEmpty) return;
    if (stopReason == 'cancelled') {
      _pausedQueues.add(sessionId);
      _publishQueue(sessionId);
      return;
    }
    if (_pausedQueues.contains(sessionId)) return;
    final QueuedMessage next = queue.removeAt(0);
    _publishQueue(sessionId);
    unawaited(_startTurn(sessionId, next.text, next.attachments));
  }

  /// Mirror the daemon: each outgoing file is persisted under an id unique
  /// within the session; message events carry only the metadata.
  List<Attachment> _persistAttachments(
    String sessionId,
    List<OutgoingAttachment> attachments,
  ) {
    final List<Attachment> metadata = <Attachment>[];
    if (attachments.isNotEmpty) {
      final Map<String, AttachmentData> store = _attachmentsBySession
          .putIfAbsent(sessionId, () => <String, AttachmentData>{});
      for (final OutgoingAttachment outgoing in attachments) {
        if (outgoing.uploadId case final String uploadId) {
          final ({int size, BytesBuilder bytes})? upload = _uploads[uploadId];
          if (upload == null) {
            throw DaemonError(kErrNotFound, 'Unknown upload: $uploadId');
          }
          if (upload.bytes.length != upload.size) {
            throw DaemonError(-32602, 'Upload $uploadId is incomplete');
          }
        }
      }
      for (final OutgoingAttachment outgoing in attachments) {
        final int n = (_attachmentCounters[sessionId] ?? 0) + 1;
        _attachmentCounters[sessionId] = n;
        final String data = switch (outgoing.uploadId) {
          final String uploadId => base64Encode(
            _uploads.remove(uploadId)!.bytes.takeBytes(),
          ),
          null => outgoing.data ?? '',
        };
        final AttachmentData stored = AttachmentData(
          id: 'att-$n',
          name: outgoing.name,
          mimeType: outgoing.mimeType,
          size: base64Decode(data).length,
          data: data,
        );
        store[stored.id] = stored;
        metadata.add(
          Attachment(
            id: stored.id,
            name: stored.name,
            mimeType: stored.mimeType,
            size: stored.size,
          ),
        );
      }
    }
    return metadata;
  }

  Future<void> _startTurn(
    String sessionId,
    String text,
    List<Attachment> metadata,
  ) async {
    _pausedQueues.remove(sessionId);
    _runningScripts.add(sessionId);
    _cancelRequested.remove(sessionId);
    if (sendLatency > Duration.zero) {
      await Future<void>.delayed(sendLatency);
      if (_disposed || !_sessions.containsKey(sessionId)) return;
    }
    // The daemon broadcasts the user's own message as the turn's first event
    // (see daemon SessionEngine._runTurn); mirror that here.
    _emit(sessionId, UserMessageEvent(text: text, attachments: metadata));
    // Mirror the daemon (SessionEngine._runTurn): a still-default-titled
    // session is named from this message's first line.
    if (_sessions[sessionId]!.title == kDefaultSessionTitle) {
      final String derivedTitle = _titleFromMessage(text);
      if (derivedTitle.isNotEmpty) {
        await renameSession(sessionId, derivedTitle);
      }
    }
    _setStatus(sessionId, SessionStatus.running, activity: true);
    unawaited(_runScript(sessionId, text));
  }

  @override
  Future<AttachmentData> readAttachment(
    String sessionId,
    String attachmentId,
  ) async {
    _ensureSeeded();
    if (sessionId.startsWith('buddy:')) {
      final String buddyId = sessionId.substring('buddy:'.length);
      if (!_buddies.containsKey(buddyId)) {
        throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
      }
    } else {
      _requireSession(sessionId);
    }
    final AttachmentData? stored =
        _attachmentsBySession[sessionId]?[attachmentId];
    if (stored == null) {
      throw DaemonError(kErrNotFound, 'unknown attachment: $attachmentId');
    }
    if (stored.size > kMaxAttachmentBytes) {
      throw DaemonError(-32602, 'attachment is file-backed: $attachmentId');
    }
    return stored;
  }

  @override
  Future<String> beginUpload(int size) async {
    _ensureSeeded();
    if (size < 0 || size > kMaxUploadBytes) {
      throw const DaemonError(-32602, 'invalid upload size');
    }
    final String id = 'upload-${++_uploadCounter}';
    _uploads[id] = (size: size, bytes: BytesBuilder(copy: false));
    return id;
  }

  @override
  Future<int> appendUpload(String uploadId, int offset, Uint8List bytes) async {
    final ({int size, BytesBuilder bytes})? upload = _uploads[uploadId];
    if (upload == null) {
      throw DaemonError(kErrNotFound, 'Unknown upload: $uploadId');
    }
    if (offset != upload.bytes.length ||
        bytes.length > kMaxUploadChunkBytes ||
        upload.bytes.length + bytes.length > upload.size) {
      throw DaemonError(-32602, 'invalid append to $uploadId');
    }
    upload.bytes.add(bytes);
    return upload.bytes.length;
  }

  @override
  Future<void> cancelUpload(String uploadId) async {
    _uploads.remove(uploadId);
  }

  @override
  Future<void> cancelSession(String sessionId) async {
    _ensureSeeded();
    _requireSession(sessionId);
    if (!_runningScripts.contains(sessionId)) return;
    _cancelRequested.add(sessionId);
    await _emitTurnTail(sessionId, stopReason: 'cancelled');
  }

  @override
  Future<Session> sleepSession(String sessionId) async {
    _ensureSeeded();
    _requireSession(sessionId);
    final Session current = _sessions[sessionId]!;
    if (current.status == SessionStatus.running ||
        current.status == SessionStatus.waitingPermission) {
      throw DaemonError(
        kErrConflict,
        'Cancel the active turn before putting session "$sessionId" to sleep',
      );
    }
    return _updateSession(
      sessionId,
      (Session s) => Session(
        id: s.id,
        projectId: s.projectId,
        providerId: s.providerId,
        title: s.title,
        status: s.status,
        model: s.model,
        models: s.models,
        cwd: s.cwd,
        baseBranch: s.baseBranch,
        thinkingLevel: s.thinkingLevel,
        thinkingLevels: s.thinkingLevels,
        sandboxMode: s.sandboxMode,
        yolo: s.yolo,
        shortPrompt: s.shortPrompt,
        preparing: s.preparing,
        preparationStep: s.preparationStep,
        completionRevision: s.completionRevision,
        done: s.done,
        asleep: true,
        canSleep: false,
        waking: false,
        backgroundTasks: const <String>[],
        archived: s.archived,
        pinned: s.pinned,
        createdAt: s.createdAt,
        lastActivityAt: s.lastActivityAt,
        updatedAt: DateTime.now().toUtc(),
      ),
    );
  }

  @override
  Future<Session> wakeSession(String sessionId) async {
    _ensureSeeded();
    _requireSession(sessionId);
    final Session current = _sessions[sessionId]!;
    if (current.archived) {
      throw DaemonError(
        kErrConflict,
        'Restore archived session "$sessionId" before waking it',
      );
    }
    if (!current.asleep && !current.waking) return current;
    if (sendLatency > Duration.zero) {
      _updateSession(
        sessionId,
        (Session s) => Session(
          id: s.id,
          projectId: s.projectId,
          providerId: s.providerId,
          title: s.title,
          status: s.status,
          model: s.model,
          models: s.models,
          cwd: s.cwd,
          baseBranch: s.baseBranch,
          thinkingLevel: s.thinkingLevel,
          thinkingLevels: s.thinkingLevels,
          sandboxMode: s.sandboxMode,
          yolo: s.yolo,
          shortPrompt: s.shortPrompt,
          preparing: s.preparing,
          preparationStep: s.preparationStep,
          completionRevision: s.completionRevision,
          done: s.done,
          asleep: false,
          canSleep: false,
          waking: true,
          backgroundTasks: s.backgroundTasks,
          archived: s.archived,
          pinned: s.pinned,
          createdAt: s.createdAt,
          lastActivityAt: s.lastActivityAt,
          updatedAt: DateTime.now().toUtc(),
        ),
      );
      await Future<void>.delayed(sendLatency);
    }
    return _updateSession(
      sessionId,
      (Session s) => Session(
        id: s.id,
        projectId: s.projectId,
        providerId: s.providerId,
        title: s.title,
        status: s.status == SessionStatus.error ? SessionStatus.idle : s.status,
        model: s.model,
        models: s.models,
        cwd: s.cwd,
        baseBranch: s.baseBranch,
        thinkingLevel: s.thinkingLevel,
        thinkingLevels: s.thinkingLevels,
        sandboxMode: s.sandboxMode,
        yolo: s.yolo,
        shortPrompt: s.shortPrompt,
        preparing: s.preparing,
        preparationStep: s.preparationStep,
        completionRevision: s.completionRevision,
        done: s.done,
        asleep: false,
        canSleep: true,
        waking: false,
        backgroundTasks: s.backgroundTasks,
        archived: s.archived,
        pinned: s.pinned,
        createdAt: s.createdAt,
        lastActivityAt: s.lastActivityAt,
        updatedAt: DateTime.now().toUtc(),
      ),
    );
  }

  /// Test helper: updates sleep/wake/background flags on [sessionId] and
  /// broadcasts `session.updated`.
  Session setSessionRuntimeState(
    String sessionId, {
    bool? asleep,
    bool? canSleep,
    bool? waking,
    List<String>? backgroundTasks,
  }) {
    _ensureSeeded();
    return _updateSession(
      sessionId,
      (Session s) => Session(
        id: s.id,
        projectId: s.projectId,
        providerId: s.providerId,
        title: s.title,
        status: s.status,
        model: s.model,
        models: s.models,
        cwd: s.cwd,
        baseBranch: s.baseBranch,
        thinkingLevel: s.thinkingLevel,
        thinkingLevels: s.thinkingLevels,
        sandboxMode: s.sandboxMode,
        yolo: s.yolo,
        shortPrompt: s.shortPrompt,
        preparing: s.preparing,
        preparationStep: s.preparationStep,
        completionRevision: s.completionRevision,
        done: s.done,
        asleep: asleep ?? s.asleep,
        canSleep: canSleep ?? s.canSleep,
        waking: waking ?? s.waking,
        backgroundTasks: backgroundTasks ?? s.backgroundTasks,
        archived: s.archived,
        pinned: s.pinned,
        createdAt: s.createdAt,
        lastActivityAt: s.lastActivityAt,
        updatedAt: DateTime.now().toUtc(),
      ),
    );
  }

  @override
  Future<Session> renameSession(String sessionId, String title) async {
    _ensureSeeded();
    final Session session = _updateSession(
      sessionId,
      (Session s) => Session(
        id: s.id,
        projectId: s.projectId,
        providerId: s.providerId,
        title: title,
        status: s.status,
        model: s.model,
        models: s.models,
        cwd: s.cwd,
        baseBranch: s.baseBranch,
        thinkingLevel: s.thinkingLevel,
        thinkingLevels: s.thinkingLevels,
        sandboxMode: s.sandboxMode,
        yolo: s.yolo,
        shortPrompt: s.shortPrompt,
        preparing: s.preparing,
        preparationStep: s.preparationStep,
        completionRevision: s.completionRevision,
        done: s.done,
        archived: s.archived,
        pinned: s.pinned,
        createdAt: s.createdAt,
        lastActivityAt: s.lastActivityAt,
        updatedAt: s.updatedAt,
      ),
    );
    return session;
  }

  @override
  Future<Session> pinSession(String sessionId, bool pinned) async {
    _ensureSeeded();
    final Session session = _updateSession(
      sessionId,
      (Session s) => Session(
        id: s.id,
        projectId: s.projectId,
        providerId: s.providerId,
        title: s.title,
        status: s.status,
        model: s.model,
        models: s.models,
        cwd: s.cwd,
        baseBranch: s.baseBranch,
        thinkingLevel: s.thinkingLevel,
        thinkingLevels: s.thinkingLevels,
        sandboxMode: s.sandboxMode,
        yolo: s.yolo,
        shortPrompt: s.shortPrompt,
        preparing: s.preparing,
        preparationStep: s.preparationStep,
        completionRevision: s.completionRevision,
        done: s.done,
        archived: s.archived,
        pinned: pinned,
        createdAt: s.createdAt,
        lastActivityAt: s.pinned && !pinned
            ? DateTime.now().toUtc()
            : s.lastActivityAt,
        updatedAt: DateTime.now().toUtc(),
      ),
    );
    return session;
  }

  @override
  Future<Session> archiveSession(String sessionId, bool archived) async {
    _ensureSeeded();
    final Session session = _updateSession(
      sessionId,
      (Session s) => Session(
        id: s.id,
        projectId: s.projectId,
        providerId: s.providerId,
        title: s.title,
        status: s.status,
        model: s.model,
        models: s.models,
        cwd: s.cwd,
        baseBranch: s.baseBranch,
        thinkingLevel: s.thinkingLevel,
        thinkingLevels: s.thinkingLevels,
        sandboxMode: s.sandboxMode,
        yolo: s.yolo,
        shortPrompt: s.shortPrompt,
        preparing: s.preparing,
        preparationStep: s.preparationStep,
        completionRevision: s.completionRevision,
        done: archived ? false : s.done,
        asleep: archived ? true : s.asleep,
        canSleep: archived ? false : s.canSleep,
        waking: s.waking,
        backgroundTasks: archived ? const <String>[] : s.backgroundTasks,
        archived: archived,
        pinned: s.pinned,
        createdAt: s.createdAt,
        lastActivityAt: s.archived && !archived
            ? DateTime.now().toUtc()
            : s.lastActivityAt,
        updatedAt: s.updatedAt,
      ),
    );
    return session;
  }

  @override
  Future<Session> acknowledgeCompletion(
    String sessionId,
    int completionRevision,
  ) async {
    _ensureSeeded();
    _requireSession(sessionId);
    final Session current = _sessions[sessionId]!;
    if (!current.done || current.completionRevision != completionRevision) {
      return current;
    }
    return _updateSession(
      sessionId,
      (Session s) => Session(
        id: s.id,
        projectId: s.projectId,
        providerId: s.providerId,
        title: s.title,
        status: s.status,
        model: s.model,
        models: s.models,
        cwd: s.cwd,
        baseBranch: s.baseBranch,
        thinkingLevel: s.thinkingLevel,
        thinkingLevels: s.thinkingLevels,
        sandboxMode: s.sandboxMode,
        yolo: s.yolo,
        shortPrompt: s.shortPrompt,
        preparing: s.preparing,
        preparationStep: s.preparationStep,
        completionRevision: s.completionRevision,
        done: false,
        archived: s.archived,
        pinned: s.pinned,
        createdAt: s.createdAt,
        lastActivityAt: s.lastActivityAt,
        updatedAt: s.updatedAt,
      ),
    );
  }

  @override
  Future<void> deleteSession(String sessionId) async {
    _ensureSeeded();
    _requireSession(sessionId);
    _removeSession(sessionId);
  }

  bool _archiveBusy(Session session) =>
      session.preparing ||
      session.status == SessionStatus.running ||
      session.status == SessionStatus.waitingPermission ||
      _runningScripts.contains(session.id);

  @override
  Future<ArchivePreview> previewArchive() async {
    _ensureSeeded();
    archivePreviewCalls++;
    final List<Session> archived = _sessions.values
        .where((Session session) => session.archived)
        .toList();
    final List<Session> ready = archived
        .where((Session session) => !_archiveBusy(session))
        .toList();
    final Set<String> ids = ready.map((Session session) => session.id).toSet();
    final Set<String> worktrees = <String>{
      for (final Session session in ready)
        if (session.baseBranch != null &&
            !_sessions.values.any(
              (Session other) =>
                  other.cwd == session.cwd && !ids.contains(other.id),
            ))
          session.cwd,
    };
    return ArchivePreview(
      sessionIds: ids.toList(growable: false),
      worktreeCount: worktrees.length,
      worktreeBytes: worktrees.length * 1024 * 1024,
      transcriptBytes: ready.fold<int>(
        0,
        (int sum, Session session) =>
            sum +
            (_history[session.id] ?? <SessionEvent>[]).fold<int>(
              0,
              (int bytes, SessionEvent event) =>
                  bytes + utf8.encode(jsonEncode(event.toJson())).length,
            ),
      ),
      attachmentBytes: ready.fold<int>(
        0,
        (int sum, Session session) =>
            sum +
            (_attachmentsBySession[session.id]?.values.fold<int>(
                  0,
                  (int bytes, AttachmentData attachment) =>
                      bytes + attachment.size,
                ) ??
                0),
      ),
      retainedWorktreeCount: ready
          .where(
            (Session session) =>
                session.baseBranch != null && !worktrees.contains(session.cwd),
          )
          .map((Session session) => session.cwd)
          .toSet()
          .length,
      blockedSessions: archived
          .where(_archiveBusy)
          .map(
            (Session session) => ArchiveFailure(
              sessionId: session.id,
              message: 'Session is active or preparing.',
            ),
          )
          .toList(growable: false),
    );
  }

  @override
  Future<ClearArchiveResult> clearArchive(List<String> sessionIds) async {
    _ensureSeeded();
    clearArchiveCalls.add(List<String>.of(sessionIds));
    final Set<String> selected = sessionIds.toSet();
    final List<String> deleted = <String>[];
    final List<ArchiveFailure> failures = <ArchiveFailure>[];
    final Set<String> worktrees = <String>{};
    for (final String id in selected) {
      final Session? session = _sessions[id];
      if (session == null) continue;
      if (!session.archived || _archiveBusy(session)) {
        failures.add(
          ArchiveFailure(
            sessionId: id,
            message: 'Session is no longer archived or is active.',
          ),
        );
        continue;
      }
      if (session.baseBranch != null &&
          !_sessions.values.any(
            (Session other) =>
                other.cwd == session.cwd &&
                (!selected.contains(other.id) ||
                    !other.archived ||
                    _archiveBusy(other)),
          )) {
        worktrees.add(session.cwd);
      }
      _removeSession(id);
      deleted.add(id);
    }
    return ClearArchiveResult(
      deletedSessionIds: deleted,
      removedWorktreeCount: worktrees.length,
      failures: failures,
    );
  }

  @override
  Future<Session> setModel(String sessionId, String model) async {
    _ensureSeeded();
    _requireSession(sessionId);
    final Session current = _sessions[sessionId]!;
    if (current.providerId == 'ante' && !current.models.contains(model)) {
      model = '${current.model?.split('/').first}/$model';
    }
    if (current.models.isNotEmpty && !current.models.contains(model)) {
      throw DaemonError(
        -32602,
        'invalid model: $model; must be one of ${current.models}',
      );
    }
    final Session session = _updateSession(
      sessionId,
      (Session s) => Session(
        id: s.id,
        projectId: s.projectId,
        providerId: s.providerId,
        title: s.title,
        status: s.status,
        model: model,
        models: s.models,
        cwd: s.cwd,
        baseBranch: s.baseBranch,
        thinkingLevel: s.thinkingLevel,
        thinkingLevels: s.thinkingLevels,
        sandboxMode: s.sandboxMode,
        yolo: s.yolo,
        shortPrompt: s.shortPrompt,
        preparing: s.preparing,
        preparationStep: s.preparationStep,
        completionRevision: s.completionRevision,
        done: s.done,
        archived: s.archived,
        pinned: s.pinned,
        createdAt: s.createdAt,
        lastActivityAt: s.lastActivityAt,
        updatedAt: s.updatedAt,
      ),
    );
    return session;
  }

  @override
  Future<Session> setThinkingLevel(String sessionId, String level) async {
    _ensureSeeded();
    _requireSession(sessionId);
    final Session current = _sessions[sessionId]!;
    if (current.thinkingLevels.isEmpty ||
        !current.thinkingLevels.contains(level)) {
      throw DaemonError(
        -32602,
        'invalid thinking level: $level; must be one of ${current.thinkingLevels}',
      );
    }
    final Session session = _updateSession(
      sessionId,
      (Session s) => Session(
        id: s.id,
        projectId: s.projectId,
        providerId: s.providerId,
        title: s.title,
        status: s.status,
        model: s.model,
        models: s.models,
        cwd: s.cwd,
        baseBranch: s.baseBranch,
        thinkingLevel: level,
        thinkingLevels: s.thinkingLevels,
        sandboxMode: s.sandboxMode,
        yolo: s.yolo,
        shortPrompt: s.shortPrompt,
        preparing: s.preparing,
        preparationStep: s.preparationStep,
        completionRevision: s.completionRevision,
        done: s.done,
        archived: s.archived,
        pinned: s.pinned,
        createdAt: s.createdAt,
        lastActivityAt: s.lastActivityAt,
        updatedAt: s.updatedAt,
      ),
    );
    return session;
  }

  @override
  Future<({List<SessionEvent> events, bool hasMore})> history(
    String sessionId, {
    int limit = 200,
    int? beforeSeq,
    int? afterSeq,
  }) async {
    _ensureSeeded();
    _requireSession(sessionId);
    final List<SessionEvent> all = List<SessionEvent>.of(
      _history[sessionId] ?? const <SessionEvent>[],
    );
    // Strictly below beforeSeq and above afterSeq (mirrors daemon listEvents).
    final List<SessionEvent> filtered = <SessionEvent>[
      for (final SessionEvent e in all)
        if ((beforeSeq == null || (e.seq ?? 0) < beforeSeq) &&
            (afterSeq == null || (e.seq ?? 0) > afterSeq))
          e,
    ];
    // The newest `limit` events ascending; hasMore means an older page exists.
    final bool hasMore = filtered.length > limit;
    return (
      events: hasMore ? filtered.sublist(filtered.length - limit) : filtered,
      hasMore: hasMore,
    );
  }

  /// Seeds persisted history for [sessionId] as if the daemon had recorded
  /// it earlier (e.g. to exercise multi-page `history` backfill in the app).
  /// Events are stamped with ascending `seq`s continuing from the session's
  /// current sequence; nothing is emitted on the live streams. Order given
  /// is the `seq` order.
  void seedHistory(String sessionId, Iterable<SessionEvent> events) {
    _ensureSeeded();
    _requireSession(sessionId);
    final List<SessionEvent> stamped = <SessionEvent>[];
    int seq = _seqBySession[sessionId] ?? 0;
    final DateTime now = DateTime.now().toUtc();
    for (final SessionEvent event in events) {
      seq += 1;
      stamped.add(_withSeq(event, seq, now));
    }
    _seqBySession[sessionId] = seq;
    _history.putIfAbsent(sessionId, () => <SessionEvent>[]).addAll(stamped);
  }

  @override
  Future<void> respondPermission(
    String sessionId,
    String requestId,
    String optionId, {
    List<UserQuestionAnswer>? answers,
  }) async {
    _ensureSeeded();
    _requireSession(sessionId);
    final String? pending = _pendingPermissions[sessionId];
    if (pending != requestId) {
      throw DaemonError(kErrNotFound, 'unknown permission request: $requestId');
    }
    await _delay();
    _emit(
      sessionId,
      PermissionResolvedEvent(requestId: requestId, optionId: optionId),
    );
    _setStatus(sessionId, SessionStatus.running);
    await _emitTurnTail(sessionId);
  }

  // ---------------------------------------------------------------------
  // Files
  // ---------------------------------------------------------------------

  @override
  Future<List<FileEntry>> listFiles(
    String projectId, [
    String path = '.',
  ]) async {
    _ensureSeeded();
    _project(projectId);
    final List<FileEntry>? entries = _fileTree[path];
    if (entries == null) {
      throw DaemonError(kErrNotFound, 'no such directory: $path');
    }
    return List<FileEntry>.unmodifiable(entries);
  }

  @override
  Future<FileReadResult> readFile(
    String projectId,
    String path, {
    int? maxBytes,
  }) async {
    _ensureSeeded();
    _project(projectId);
    final String? content = _fileContents[path];
    if (content == null) {
      throw DaemonError(kErrNotFound, 'file not found: $path');
    }
    if (maxBytes != null && content.length > maxBytes) {
      return FileReadResult(
        content: content.substring(0, maxBytes),
        truncated: true,
        isBinary: false,
      );
    }
    return FileReadResult(content: content, truncated: false, isBinary: false);
  }

  @override
  Future<FileDownloadChunk> downloadFileChunk(
    String sessionId,
    String path, {
    required int offset,
    String? revision,
  }) async {
    final FileDownload file = await downloadFile(sessionId, path);
    final bytes = base64Decode(file.data);
    if (offset < 0 || offset > bytes.length) {
      throw const DaemonError(-32602, 'Invalid offset');
    }
    final int end = (offset + 256 * 1024).clamp(0, bytes.length);
    return FileDownloadChunk(
      name: file.name,
      size: file.size,
      offset: offset,
      revision: 'demo',
      data: base64Encode(bytes.sublist(offset, end)),
    );
  }

  @override
  Future<FileDownload> downloadFile(String sessionId, String path) async {
    _ensureSeeded();
    final String rootPath;
    if (sessionId.startsWith('buddy:')) {
      final String buddyId = sessionId.substring('buddy:'.length);
      if (!_buddies.containsKey(buddyId)) {
        throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
      }
      rootPath = '/tmp/speeddial-buddies/$buddyId';
    } else {
      final Session? session = _sessions[sessionId];
      if (session == null) {
        throw DaemonError(kErrNotFound, 'unknown session: $sessionId');
      }
      rootPath = session.cwd;
    }
    var relative = path;
    final String cwdPrefix = rootPath.endsWith('/') ? rootPath : '$rootPath/';
    if (relative.startsWith(cwdPrefix)) {
      relative = relative.substring(cwdPrefix.length);
    }
    final String? content = _fileContents[relative];
    if (content == null) {
      throw DaemonError(kErrNotFound, 'file not found: $path');
    }
    final List<int> bytes = utf8.encode(content);
    return FileDownload(
      name: relative.split('/').last,
      size: bytes.length,
      data: base64Encode(bytes),
    );
  }

  // ---------------------------------------------------------------------
  // Git
  // ---------------------------------------------------------------------

  /// The repo root a git call runs against: the session's cwd (worktree)
  /// when [sessionId] is given, else the project path — same resolution and
  /// errors as the daemon (`kErrNotFound` unknown session, `-32602` when the
  /// session belongs to another project).
  String _gitRoot(String projectId, String? sessionId) {
    final Project project = _project(projectId);
    if (sessionId == null) return project.path;
    final Session? session = _sessions[sessionId];
    if (session == null) {
      throw DaemonError(kErrNotFound, 'unknown session: $sessionId');
    }
    if (session.projectId != project.id) {
      throw const DaemonError(-32602, 'session does not belong to project');
    }
    return session.cwd;
  }

  @override
  Future<GitStatus> gitStatus(String projectId, {String? sessionId}) async {
    _ensureSeeded();
    return _gitStatus[_gitRoot(projectId, sessionId)]!;
  }

  @override
  Future<List<GitDiff>> gitDiff(
    String projectId, {
    String? sessionId,
    String? path,
    bool staged = false,
  }) async {
    _ensureSeeded();
    final List<GitDiff> diffs =
        _gitDiffs[_gitRoot(projectId, sessionId)] ?? const <GitDiff>[];
    if (path == null) return List<GitDiff>.unmodifiable(diffs);
    return List<GitDiff>.unmodifiable(
      diffs.where((GitDiff d) => d.path == path),
    );
  }

  @override
  Future<void> gitPrefetch(String projectId, String branch) async {}

  @override
  Future<List<Branch>> gitBranches(
    String projectId, {
    String? sessionId,
  }) async {
    _ensureSeeded();
    return List<Branch>.unmodifiable(
      _gitBranches[_gitRoot(projectId, sessionId)] ?? const <Branch>[],
    );
  }

  @override
  Future<void> gitCheckout(
    String projectId,
    String branch, {
    String? sessionId,
  }) async {
    _ensureSeeded();
    final String root = _gitRoot(projectId, sessionId);
    final List<Branch> branches = _gitBranches[root]!;
    if (!branches.any((Branch b) => b.name == branch)) {
      throw DaemonError(kErrGit, 'no such branch: $branch');
    }
    _gitBranches[root] = List<Branch>.unmodifiable(
      branches
          .map(
            (Branch b) => Branch(
              name: b.name,
              isCurrent: b.name == branch,
              upstream: b.upstream,
            ),
          )
          .toList(),
    );
    final GitStatus status = _gitStatus[root]!;
    _gitStatus[root] = GitStatus(
      branch: branch,
      ahead: status.ahead,
      behind: status.behind,
      files: status.files,
    );
  }

  @override
  Future<String> gitCommit(
    String projectId,
    String message, {
    String? sessionId,
    bool stageAll = false,
  }) async {
    _ensureSeeded();
    final String root = _gitRoot(projectId, sessionId);
    if (message.trim().isEmpty) {
      throw const DaemonError(kErrGit, 'commit message is empty');
    }
    final GitStatus status = _gitStatus[root]!;
    _gitStatus[root] = GitStatus(
      branch: status.branch,
      ahead: status.ahead,
      behind: status.behind,
      files: const <GitStatusFile>[],
    );
    _gitDiffs[root] = const <GitDiff>[];
    return 'deadbeef';
  }

  @override
  Future<void> gitPush(String projectId, {String? sessionId}) async {
    _ensureSeeded();
    _gitRoot(projectId, sessionId);
  }

  @override
  Future<MergeResult> gitMergeToBase(
    String projectId, {
    required String sessionId,
  }) async {
    _ensureSeeded();
    final String root = _gitRoot(projectId, sessionId);
    final Session session = _sessions[sessionId]!;
    if (session.baseBranch == null) {
      throw const DaemonError(-32602, 'session has no base branch');
    }
    return MergeResult(
      baseBranch: session.baseBranch!,
      sessionBranch: _gitStatus[root]!.branch,
      baseFastForwarded: false,
      alreadyUpToDate: false,
      fastForward: true,
      commit: 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef',
    );
  }

  @override
  Future<RebaseResult> gitRebaseOntoBase(
    String projectId, {
    required String sessionId,
  }) async {
    _ensureSeeded();
    final String root = _gitRoot(projectId, sessionId);
    final Session session = _sessions[sessionId]!;
    if (session.baseBranch == null) {
      throw const DaemonError(-32602, 'session has no base branch');
    }
    return RebaseResult(
      baseBranch: session.baseBranch!,
      sessionBranch: _gitStatus[root]!.branch,
      baseFastForwarded: false,
      alreadyUpToDate: false,
      commit: 'feedfacefeedfacefeedfacefeedfacefeedface',
    );
  }

  @override
  Future<String> gitCreatePr(
    String projectId, {
    String? sessionId,
    String? title,
    String? body,
    String? base,
    bool draft = false,
  }) async {
    _ensureSeeded();
    _gitRoot(projectId, sessionId);
    return 'https://github.com/speeddial/demo/pull/1';
  }

  @override
  Future<List<SessionGitSummary>> gitSessionSummaries(String projectId) async {
    _ensureSeeded();
    final Project project = _project(projectId);
    // One entry per non-archived session, like the daemon; sessions without
    // a scripted entry report all-unknown.
    return <SessionGitSummary>[
      for (final Session session in _sessions.values)
        if (session.projectId == project.id && !session.archived)
          sessionGitSummaries[session.id] ??
              SessionGitSummary(
                sessionId: session.id,
                dirty: null,
                aheadOfBase: null,
                behindBase: null,
                mergedIntoBase: null,
              ),
    ];
  }

  // ---------------------------------------------------------------------
  // Notes
  // ---------------------------------------------------------------------

  @override
  Future<List<SessionNote>> listNotes({
    String? sessionId,
    bool open = false,
  }) async {
    _ensureSeeded();
    return <SessionNote>[
      for (final SessionNote note in _notes.values)
        if ((sessionId == null || note.sessionId == sessionId) &&
            (!open || !note.done))
          note,
    ];
  }

  @override
  Future<SessionNote> createNote(String sessionId, String text) async {
    _ensureSeeded();
    _requireSession(sessionId);
    final String trimmed = _noteText(text);
    final DateTime now = DateTime.now().toUtc();
    final String id = 'note-${++_noteCounter}';
    final SessionNote note = SessionNote(
      id: id,
      sessionId: sessionId,
      projectId: _sessions[sessionId]!.projectId,
      text: trimmed,
      done: false,
      createdAt: now,
      updatedAt: now,
    );
    _notes[id] = note;
    if (!_disposed) _noteUpdatesController.add(note);
    return note;
  }

  @override
  Future<SessionNote> updateNote(
    String noteId, {
    String? text,
    bool? done,
  }) async {
    _ensureSeeded();
    final SessionNote existing = _requireNote(noteId);
    final bool nextDone = done ?? existing.done;
    final DateTime now = DateTime.now().toUtc();
    final SessionNote note = existing.copyWith(
      text: text == null ? null : _noteText(text),
      done: nextDone,
      updatedAt: now,
      doneAt: nextDone == existing.done ? null : () => nextDone ? now : null,
    );
    _notes[noteId] = note;
    if (!_disposed) _noteUpdatesController.add(note);
    return note;
  }

  @override
  Future<void> deleteNote(String noteId) async {
    _ensureSeeded();
    _requireNote(noteId);
    _notes.remove(noteId);
    if (!_disposed) _noteRemovalsController.add(noteId);
  }

  SessionNote _requireNote(String noteId) {
    final SessionNote? note = _notes[noteId];
    if (note == null) throw DaemonError(kErrNotFound, 'unknown note: $noteId');
    return note;
  }

  static String _noteText(String text) {
    final String trimmed = text.trim();
    if (trimmed.isEmpty || trimmed.length > kMaxNoteLength) {
      throw const DaemonError(-32602, 'text must be a nonempty string');
    }
    return trimmed;
  }

  // ---------------------------------------------------------------------
  // Live streams
  // ---------------------------------------------------------------------

  @override
  Stream<SessionEvent> sessionEvents(String sessionId) {
    _ensureSeeded();
    _requireSession(sessionId);
    return _eventControllers
        .putIfAbsent(
          sessionId,
          () => StreamController<SessionEvent>.broadcast(),
        )
        .stream;
  }

  @override
  Stream<Session> get sessionUpdates {
    _ensureSeeded();
    return _sessionUpdatesController.stream;
  }

  @override
  Stream<String> get sessionRemovals {
    _ensureSeeded();
    return _sessionRemovalsController.stream;
  }

  @override
  Stream<SessionQueue> get queueUpdates {
    _ensureSeeded();
    return _queueController.stream;
  }

  @override
  Stream<String> get gitChanged {
    _ensureSeeded();
    return gitChangedController.stream;
  }

  @override
  Stream<void> get projectsChanged {
    _ensureSeeded();
    return _projectsChangedController.stream;
  }

  @override
  Stream<DaemonSettings> get daemonSettingsUpdates {
    _ensureSeeded();
    return _daemonSettingsController.stream;
  }

  @override
  Stream<List<PushDevice>> get pushDevicesUpdates {
    _ensureSeeded();
    return _pushDevicesController.stream;
  }

  @override
  Stream<SessionNote> get noteUpdates {
    _ensureSeeded();
    return _noteUpdatesController.stream;
  }

  @override
  Stream<String> get noteRemovals {
    _ensureSeeded();
    return _noteRemovalsController.stream;
  }

  final StreamController<void> _resyncController =
      StreamController<void>.broadcast();

  @override
  Stream<void> get resynced => _resyncController.stream;

  /// Test hook: simulate a reconnect-driven resync. The real client emits
  /// this after a successful reconnect that followed a failure; stores
  /// refetch whatever they missed while "offline".
  void triggerResync() {
    if (_disposed) return;
    _resyncController.add(null);
  }

  @override
  bool get isConnected => !_disposed;

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _runningScripts.clear();
    _pendingPermissions.clear();
    for (final StreamController<SessionEvent> controller
        in _eventControllers.values) {
      await controller.close();
    }
    _eventControllers.clear();
    await _resyncController.close();
    if (_seeded) {
      await _sessionUpdatesController.close();
      await _sessionRemovalsController.close();
      await _queueController.close();
      await _projectsChangedController.close();
      await _daemonSettingsController.close();
      await _pushDevicesController.close();
      await gitChangedController.close();
      await _noteUpdatesController.close();
      await _noteRemovalsController.close();
      await _buddyUpdatesController.close();
      await _buddyRemovalsController.close();
      await _buddyEventsController.close();
      await _buddyMemosController.close();
      await _buddyWatchersController.close();
    }
  }

  // ---------------------------------------------------------------------
  // Buddies
  // ---------------------------------------------------------------------

  @override
  Stream<Buddy> get buddyUpdates {
    _ensureSeeded();
    return _buddyUpdatesController.stream;
  }

  @override
  Stream<String> get buddyRemovals {
    _ensureSeeded();
    return _buddyRemovalsController.stream;
  }

  @override
  Stream<({int seq, bool visible, SessionEvent event})> buddyEvents(
    String buddyId,
  ) {
    _ensureSeeded();
    return _buddyEventsController.stream
        .where((e) => e.buddyId == buddyId)
        .map((e) => (seq: e.seq, visible: e.visible, event: e.event));
  }

  @override
  Stream<({String buddyId, List<BuddyMemo> memos})> get buddyMemosUpdates {
    _ensureSeeded();
    return _buddyMemosController.stream;
  }

  @override
  Stream<({String buddyId, List<BuddyWatcher> watchers})>
  get buddyWatchersUpdates {
    _ensureSeeded();
    return _buddyWatchersController.stream;
  }

  // ---------------------------------------------------------------------
  // Shared Browser (CDP) — in-memory fake for tests & --demo mode
  // ---------------------------------------------------------------------

  // Valid 1x1 dark-slate PNG (base64) so Flutter decodeImageFromList succeeds.
  static const String _kFakeBrowserPngBase64 =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

  final StreamController<BrowserStatus> _browserStatusController =
      StreamController<BrowserStatus>.broadcast();
  final StreamController<BrowserFrame> _browserFramesController =
      StreamController<BrowserFrame>.broadcast();
  final StreamController<BrowserTile> _browserTilesController =
      StreamController<BrowserTile>.broadcast();
  final StreamController<BrowserSceneCommit> _browserScenesController =
      StreamController<BrowserSceneCommit>.broadcast();
  final StreamController<({String targetId, List<String> tileIds})>
  _browserTilesEvictedController =
      StreamController<({String targetId, List<String> tileIds})>.broadcast();
  final StreamController<BrowserInputFocus> _browserFocusController =
      StreamController<BrowserInputFocus>.broadcast();
  final StreamController<BrowserDialog> _browserDialogController =
      StreamController<BrowserDialog>.broadcast();
  final StreamController<BrowserFileChooser> _browserChooserController =
      StreamController<BrowserFileChooser>.broadcast();
  final StreamController<BrowserSelectMenu> _browserSelectController =
      StreamController<BrowserSelectMenu>.broadcast();
  final StreamController<BrowserDownload> _browserDownloadController =
      StreamController<BrowserDownload>.broadcast();
  final StreamController<BrowserAgentActivity> _browserActivityController =
      StreamController<BrowserAgentActivity>.broadcast();

  bool _browserRunning = false;
  bool fakeVizCompositor = false;
  int _browserTabCounter = 1;
  int _browserFrameCounter = 1;
  final List<BrowserTab> _browserTabs = <BrowserTab>[];
  BrowserAttention? _browserAttention;
  final List<({String kind, double x, double y})> recordedBrowserPointers =
      <({String kind, double x, double y})>[];
  final List<({double scrollX, double scrollY, String phase})>
  recordedBrowserScrolls = <({double scrollX, double scrollY, String phase})>[];
  final List<({String type, String? key, String? text})> recordedBrowserKeys =
      <({String type, String? key, String? text})>[];
  final List<String> recordedBrowserText = <String>[];
  final List<({String targetId, int selectId, List<int>? selectedIndices})>
  recordedBrowserSelectResponses =
      <({String targetId, int selectId, List<int>? selectedIndices})>[];

  @override
  bool get isRelay => false;

  @override
  Stream<BrowserStatus> get browserStatusUpdates =>
      _browserStatusController.stream;

  @override
  Stream<BrowserFrame> get browserFrames => _browserFramesController.stream;

  @override
  Stream<BrowserTile> get browserTiles => _browserTilesController.stream;

  @override
  Stream<BrowserSceneCommit> get browserScenes =>
      _browserScenesController.stream;

  @override
  Stream<({String targetId, List<String> tileIds})> get browserTilesEvicted =>
      _browserTilesEvictedController.stream;

  void emitBrowserTile(BrowserTile tile) => _browserTilesController.add(tile);

  void emitBrowserScene(BrowserSceneCommit scene) =>
      _browserScenesController.add(scene);

  @override
  Stream<BrowserInputFocus> get browserInputFocusUpdates =>
      _browserFocusController.stream;

  @override
  Stream<BrowserDialog> get browserDialogs => _browserDialogController.stream;

  @override
  Stream<BrowserFileChooser> get browserFileChoosers =>
      _browserChooserController.stream;

  @override
  Stream<BrowserSelectMenu> get browserSelectMenus =>
      _browserSelectController.stream;

  void emitBrowserSelectMenu(BrowserSelectMenu menu) =>
      _browserSelectController.add(menu);

  @override
  Stream<BrowserDownload> get browserDownloads =>
      _browserDownloadController.stream;

  @override
  Stream<BrowserAgentActivity> get browserAgentActivities =>
      _browserActivityController.stream;

  BrowserStatus _currentBrowserStatus() => BrowserStatus(
    available: true,
    running: _browserRunning,
    executable: '/usr/bin/chromium',
    profileId: kBrowserDefaultProfileId,
    cdpProxyUrl: 'http://127.0.0.1:49222',
    tabs: List<BrowserTab>.unmodifiable(_browserTabs),
    attention: _browserAttention,
  );

  void _emitBrowserStatus() {
    if (!_browserStatusController.isClosed) {
      _browserStatusController.add(_currentBrowserStatus());
    }
  }

  /// Test helper: injects a focus notification into [browserInputFocusUpdates].
  void emitFakeBrowserFocus(BrowserInputFocus focus) {
    if (!_browserFocusController.isClosed) {
      _browserFocusController.add(focus);
    }
  }

  /// Test helper: injects an agent activity ripple.
  void emitFakeBrowserAgentActivity(BrowserAgentActivity activity) {
    if (!_browserActivityController.isClosed) {
      _browserActivityController.add(activity);
    }
  }

  /// Test helper: raises a human-attention request and broadcasts status.
  void setFakeBrowserAttention(BrowserAttention? attention) {
    _browserAttention = attention;
    _emitBrowserStatus();
  }

  @override
  Future<BrowserStatus> browserStatus() async => _currentBrowserStatus();

  @override
  Future<BrowserStatus> browserLaunch({String? profileId}) async {
    _browserRunning = true;
    if (_browserTabs.isEmpty) {
      _browserTabs.add(
        BrowserTab(
          id: 'fake-tab-${_browserTabCounter++}',
          url: 'https://dash.cloudflare.com',
          title: 'Cloudflare Dashboard',
          canGoBack: false,
          canGoForward: false,
        ),
      );
    }
    _emitBrowserStatus();
    return _currentBrowserStatus();
  }

  @override
  Future<void> browserStop() async {
    _browserRunning = false;
    _browserTabs.clear();
    _browserAttention = null;
    _emitBrowserStatus();
  }

  @override
  Future<BrowserTab> browserCreateTab({String? url}) async {
    _browserRunning = true;
    final String resolved =
        (url == null || url.trim().isEmpty) ? 'about:blank' : url.trim();
    final BrowserTab tab = BrowserTab(
      id: 'fake-tab-${_browserTabCounter++}',
      url: resolved,
      title: resolved == 'about:blank' ? 'New Tab' : resolved,
    );
    _browserTabs.add(tab);
    _emitBrowserStatus();
    return tab;
  }

  @override
  Future<void> browserCloseTab(String targetId) async {
    _browserTabs.removeWhere((BrowserTab t) => t.id == targetId);
    _emitBrowserStatus();
  }

  @override
  Future<BrowserTab> browserActivateTab(String targetId) async {
    return _browserTabs.firstWhere((BrowserTab t) => t.id == targetId);
  }

  @override
  Future<BrowserTab> browserNavigate(
    String targetId, {
    String? url,
    String? action,
  }) async {
    final int idx = _browserTabs.indexWhere((BrowserTab t) => t.id == targetId);
    if (idx < 0) throw DaemonError(kErrNotFound, 'Tab not found: $targetId');
    BrowserTab tab = _browserTabs[idx];
    if (url != null && url.trim().isNotEmpty) {
      final String normalized =
          url.contains('://') || url.startsWith('about:')
              ? url.trim()
              : 'https://${url.trim()}';
      tab = tab.copyWith(url: normalized, title: normalized, canGoBack: true);
      _browserTabs[idx] = tab;
    }
    _emitBrowserStatus();
    return tab;
  }

  @override
  Future<BrowserTab> browserSetViewport(
    String targetId, {
    required BrowserViewportMode mode,
    int? width,
    int? height,
    double? deviceScaleFactor,
  }) async {
    final int idx = _browserTabs.indexWhere((BrowserTab t) => t.id == targetId);
    if (idx < 0) throw DaemonError(kErrNotFound, 'Tab not found: $targetId');
    final BrowserTab next = _browserTabs[idx].copyWith(
      viewportMode: mode,
      width: width ??
          (mode == BrowserViewportMode.desktop
              ? kBrowserDefaultDesktopWidth
              : _browserTabs[idx].width),
      height: height ??
          (mode == BrowserViewportMode.desktop
              ? kBrowserDefaultDesktopHeight
              : _browserTabs[idx].height),
      deviceScaleFactor: deviceScaleFactor ??
          (mode == BrowserViewportMode.mobile ? 2.0 : 1.0),
    );
    _browserTabs[idx] = next;
    _emitBrowserStatus();
    return next;
  }

  @override
  Future<({BrowserTab tab, BrowserFrame? frame})> browserSubscribe(
    String targetId, {
    required int maxWidth,
    required int maxHeight,
    int quality = 70,
    int maxFps = 12,
  }) async {
    final BrowserTab tab = _browserTabs.firstWhere(
      (BrowserTab t) => t.id == targetId,
      orElse: () => throw DaemonError(kErrNotFound, 'Tab not found: $targetId'),
    );
    final BrowserFrame frame = BrowserFrame(
      targetId: targetId,
      frameId: _browserFrameCounter++,
      format: 'png',
      width: tab.width,
      height: tab.height,
      data: _kFakeBrowserPngBase64,
      crisp: true,
    );
    return (tab: tab, frame: frame);
  }

  @override
  Future<({BrowserTab tab, bool compositorActive, BrowserFrame? frame})>
  browserCompositorSubscribe(
    String targetId, {
    required int maxWidth,
    required int maxHeight,
    int quality = 70,
    int maxFps = 12,
  }) async {
    final BrowserTab tab = _browserTabs.firstWhere(
      (BrowserTab t) => t.id == targetId,
      orElse: () => throw DaemonError(kErrNotFound, 'Tab not found: $targetId'),
    );
    if (fakeVizCompositor) {
      const String tileId = 'fake_tile_0';
      Future<void>.microtask(() {
        if (_browserTilesController.isClosed) return;
        _browserTilesController.add(
          BrowserTile(
            targetId: targetId,
            tileId: tileId,
            format: 'png',
            width: 1,
            height: 1,
            dpr: tab.deviceScaleFactor,
            data: _kFakeBrowserPngBase64,
          ),
        );
        _browserScenesController.add(
          BrowserSceneCommit(
            targetId: targetId,
            seq: _browserFrameCounter++,
            viewportWidth: tab.width,
            viewportHeight: tab.height,
            deviceScaleFactor: tab.deviceScaleFactor,
            backgroundColor: 0xFF14181F,
            scrollNodes: <BrowserScrollNode>[
              BrowserScrollNode(
                id: 0,
                x: 0,
                y: 0,
                width: tab.width.toDouble(),
                height: tab.height.toDouble(),
                maxScrollY: 1600,
                contentWidth: tab.width.toDouble(),
                contentHeight: tab.height + 1600,
              ),
            ],
            quads: <BrowserSceneQuad>[
              BrowserSceneQuad(
                kind: 'tile',
                tileId: tileId,
                scrollNodeId: 0,
                x: 0,
                y: 0,
                width: tab.width.toDouble(),
                height: tab.height.toDouble(),
              ),
            ],
          ),
        );
      });
      return (tab: tab, compositorActive: true, frame: null);
    }
    final ({BrowserTab tab, BrowserFrame? frame}) fallback =
        await browserSubscribe(
          targetId,
          maxWidth: maxWidth,
          maxHeight: maxHeight,
          quality: quality,
          maxFps: maxFps,
        );
    return (tab: fallback.tab, compositorActive: false, frame: fallback.frame);
  }

  @override
  void browserCompositorScroll(
    String targetId, {
    int scrollNodeId = 0,
    required double scrollX,
    required double scrollY,
    double velocityX = 0,
    double velocityY = 0,
    String phase = 'update',
    double? pageScale,
  }) {
    recordedBrowserScrolls.add((
      scrollX: scrollX,
      scrollY: scrollY,
      phase: phase,
    ));
  }

  @override
  void browserCompositorAck(String targetId, int seq) {}

  @override
  void browserCompositorEvict(String targetId, List<String> tileIds) {}

  @override
  Future<void> browserUnsubscribe({String? targetId}) async {}

  @override
  void browserAckFrame(String targetId, int frameId, {int? quality}) {}

  @override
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
  }) async {
    recordedBrowserPointers.add((kind: kind, x: x, y: y));
  }

  @override
  Future<void> browserInputKey(
    String targetId, {
    required String type,
    String? key,
    String? code,
    String? text,
    int? windowsVirtualKeyCode,
    int modifiers = 0,
  }) async {
    recordedBrowserKeys.add((type: type, key: key, text: text));
  }

  @override
  Future<void> browserInputInsertText(
    String targetId,
    String text, {
    bool replaceAll = false,
  }) async {
    recordedBrowserText.add(text);
  }

  @override
  Future<void> browserInputBlur(String targetId) async {}

  @override
  Future<void> browserHandleDialog(
    String targetId, {
    required bool accept,
    String? promptText,
  }) async {}

  @override
  Future<void> browserRespondFileChooser(
    String targetId, {
    required int backendNodeId,
    List<String> uploadIds = const <String>[],
  }) async {}

  @override
  Future<void> browserRespondSelectMenu(
    String targetId, {
    required int selectId,
    List<int>? selectedIndices,
  }) async {
    recordedBrowserSelectResponses.add((
      targetId: targetId,
      selectId: selectId,
      selectedIndices: selectedIndices,
    ));
  }

  @override
  Future<void> browserResolveAttention(
    String attentionId, {
    String outcome = 'done',
    String? note,
  }) async {
    if (_browserAttention?.id == attentionId) {
      _browserAttention = null;
      _emitBrowserStatus();
    }
  }

  Buddy _recountBuddy(Buddy buddy) {
    final List<BuddyMemo> memos = _buddyMemos[buddy.id] ?? const <BuddyMemo>[];
    final List<BuddyWatcher> watchers =
        _buddyWatchers[buddy.id] ?? const <BuddyWatcher>[];
    int active = 0;
    int pending = 0;
    for (final BuddyWatcher w in watchers) {
      if (!w.enabled) continue;
      if (w.approved || buddy.autoApproveWatchers) {
        active++;
      } else {
        pending++;
      }
    }
    return buddy.copyWith(
      memoCount: memos.length,
      activeWatcherCount: active,
      pendingWatcherApprovals: pending,
    );
  }

  @override
  Future<List<Buddy>> listBuddies() async {
    _ensureSeeded();
    return _buddies.values.map(_recountBuddy).toList(growable: false);
  }

  @override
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
    _ensureSeeded();
    final DateTime now = DateTime.now().toUtc();
    final String id = 'buddy-${++_buddyCounter}';
    final Buddy buddy = Buddy(
      id: id,
      name: name.trim(),
      persona: persona.trim(),
      color: normalizeBuddyColor(color),
      providerId: providerId,
      model: model,
      models: const <String>['claude-sonnet-4', 'claude-opus-4'],
      thinkingLevel: thinkingLevel,
      thinkingLevels: const <String>['low', 'medium', 'high'],
      subSessionProviderId: subSessionProviderId,
      subSessionModel: subSessionModel,
      subSessionThinkingLevel: subSessionThinkingLevel,
      voiceModel: voiceModel,
      voiceName: voiceName,
      heartbeatMinutes: heartbeatMinutes,
      sessionIdleMinutes: sessionIdleMinutes,
      maxContextTokens: maxContextTokens,
      maxSessionTurns: maxSessionTurns,
      quietHoursStart: quietHoursStart,
      quietHoursEnd: quietHoursEnd,
      autoApproveWatchers: autoApproveWatchers,
      dbPath: '/demo/.speeddial/buddies/$id/buddy.db',
      nextHeartbeatAt: heartbeatMinutes > 0
          ? now.add(Duration(minutes: heartbeatMinutes))
          : null,
      createdAt: now,
      updatedAt: now,
    );
    _buddies[id] = buddy;
    _buddyHistory[id] = <({int seq, bool visible, SessionEvent event})>[];
    _buddySeq[id] = 0;
    _buddyMemos[id] = <BuddyMemo>[];
    _buddyWatchers[id] = <BuddyWatcher>[];
    _buddyTurns[id] = <BuddyTurn>[];
    _buddyUpdatesController.add(buddy);
    return buddy;
  }

  @override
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
    _ensureSeeded();
    final Buddy? existing = _buddies[buddyId];
    if (existing == null) {
      throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
    }
    final Buddy updated = _recountBuddy(
      existing.copyWith(
        name: name,
        persona: persona,
        color: clearColor
            ? () => null
            : (color != null ? () => normalizeBuddyColor(color) : null),
        providerId: providerId,
        model: clearModel ? () => null : (model != null ? () => model : null),
        thinkingLevel: clearThinkingLevel
            ? () => null
            : (thinkingLevel != null ? () => thinkingLevel : null),
        subSessionProviderId: clearSubSessionProvider
            ? () => null
            : (subSessionProviderId != null
                  ? () => subSessionProviderId
                  : null),
        subSessionModel: clearSubSessionModel
            ? () => null
            : (subSessionModel != null ? () => subSessionModel : null),
        subSessionThinkingLevel: clearSubSessionThinkingLevel
            ? () => null
            : (subSessionThinkingLevel != null
                  ? () => subSessionThinkingLevel
                  : null),
        voiceModel: clearVoiceModel
            ? () => null
            : (voiceModel != null ? () => voiceModel : null),
        voiceName: clearVoiceName
            ? () => null
            : (voiceName != null ? () => voiceName : null),
        heartbeatMinutes: heartbeatMinutes,
        sessionIdleMinutes: sessionIdleMinutes,
        maxContextTokens: maxContextTokens,
        maxSessionTurns: maxSessionTurns,
        quietHoursStart: clearQuietHours
            ? () => null
            : (quietHoursStart != null ? () => quietHoursStart : null),
        quietHoursEnd: clearQuietHours
            ? () => null
            : (quietHoursEnd != null ? () => quietHoursEnd : null),
        autoApproveWatchers: autoApproveWatchers,
        paused: paused,
        status: (paused ?? existing.paused)
            ? BuddyStatus.paused
            : BuddyStatus.idle,
        updatedAt: DateTime.now().toUtc(),
      ),
    );
    _buddies[buddyId] = updated;
    _buddyUpdatesController.add(updated);
    return updated;
  }

  /// Test helper: inserts a Buddy-initiated regular session into the demo
  /// project without disturbing existing tests that expect 2 default sessions.
  Session seedBuddySession({
    required String buddyId,
    required String buddyName,
    String title = 'Buddy delegated task',
    String providerId = 'claude',
  }) {
    _ensureSeeded();
    final DateTime now = DateTime.now().toUtc();
    final String id = 'sess-${++_sessionCounter}';
    final Session session = Session(
      id: id,
      projectId: _projects.first.id,
      providerId: providerId,
      title: title,
      status: SessionStatus.idle,
      model: 'claude-sonnet-4',
      cwd: _projects.first.path,
      baseBranch: null,
      yolo: true,
      createdByBuddyId: buddyId,
      createdByBuddyName: buddyName,
      archived: false,
      createdAt: now,
      updatedAt: now,
    );
    _sessions[id] = session;
    _history[id] = <SessionEvent>[];
    _seqBySession[id] = 0;
    if (!_disposed) _sessionUpdatesController.add(session);
    return session;
  }

  @override
  Future<void> deleteBuddy(String buddyId) async {
    _ensureSeeded();
    _buddies.remove(buddyId);
    _buddyHistory.remove(buddyId);
    _buddyMemos.remove(buddyId);
    _buddyWatchers.remove(buddyId);
    _buddyTurns.remove(buddyId);
    _buddyRemovalsController.add(buddyId);
  }

  @override
  Future<BuddyHistoryPage> buddyHistory(
    String buddyId, {
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  }) async {
    _ensureSeeded();
    final List<({int seq, bool visible, SessionEvent event})> all =
        _buddyHistory[buddyId] ??
        const <({int seq, bool visible, SessionEvent event})>[];
    final List<SessionEvent> filtered = <SessionEvent>[
      for (final entry in all)
        if ((includeSilent || entry.visible) &&
            (beforeSeq == null || entry.seq < beforeSeq))
          entry.event,
    ];
    final bool hasMore = filtered.length > limit;
    final List<SessionEvent> page = hasMore
        ? filtered.sublist(filtered.length - limit)
        : filtered;
    return BuddyHistoryPage(events: page, hasMore: hasMore);
  }

  void _emitBuddyEvent(String buddyId, SessionEvent event, {bool visible = true}) {
    final int seq = (_buddySeq[buddyId] ?? 0) + 1;
    _buddySeq[buddyId] = seq;
    final DateTime now = DateTime.now().toUtc();
    final SessionEvent stamped = _withSeq(event, seq, now);
    (_buddyHistory[buddyId] ??=
            <({int seq, bool visible, SessionEvent event})>[])
        .add((seq: seq, visible: visible, event: stamped));
    if (!_disposed) {
      _buddyEventsController.add((
        buddyId: buddyId,
        seq: seq,
        visible: visible,
        event: stamped,
      ));
    }
  }

  @override
  Future<int> sendBuddyMessage(
    String buddyId,
    String text, {
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
  }) async {
    _ensureSeeded();
    if (sendLatency > Duration.zero) {
      await Future<void>.delayed(sendLatency);
    }
    final Buddy? buddy = _buddies[buddyId];
    if (buddy == null) {
      throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
    }
    final List<Attachment> metadata = _persistAttachments(
      'buddy:$buddyId',
      attachments,
    );
    _emitBuddyEvent(
      buddyId,
      UserMessageEvent(text: text, attachments: metadata),
    );
    final int userSeq = _buddySeq[buddyId]!;
    final Buddy running = buddy.copyWith(
      status: BuddyStatus.running,
      unreadCount: 0,
      updatedAt: DateTime.now().toUtc(),
    );
    _buddies[buddyId] = running;
    _buddyUpdatesController.add(running);

    unawaited(() async {
      await _delay();
      if (_disposed || !_buddies.containsKey(buddyId)) return;
      final String msgId = 'buddy-msg-${++_buddyTurnCounter}';
      final String replySummary = metadata.isEmpty
          ? 'Got it ("$text"). I checked my SQLite memory and memos—everything is up to date.'
          : 'Received ${metadata.map((Attachment a) => a.name).join(', ')}'
                '${text.trim().isEmpty ? '' : ' ("$text")'}.';
      _emitBuddyEvent(
        buddyId,
        AgentMessageChunkEvent(text: replySummary, messageId: msgId),
      );
      _emitBuddyEvent(buddyId, const TurnCompleteEvent(stopReason: 'end_turn'));
      final DateTime doneAt = DateTime.now().toUtc();
      (_buddyTurns[buddyId] ??= <BuddyTurn>[]).insert(
        0,
        BuddyTurn(
          id: msgId,
          providerId: running.providerId,
          model: running.model,
          source: BuddyTurnSource.user,
          spoke: true,
          status: 'completed',
          inputTokens: 640,
          outputTokens: 48,
          startedAt: doneAt,
          finishedAt: doneAt,
        ),
      );
      final Buddy settled = _recountBuddy(
        _buddies[buddyId]!.copyWith(
          status: _buddies[buddyId]!.paused
              ? BuddyStatus.paused
              : BuddyStatus.idle,
          lastTurnAt: () => doneAt,
          updatedAt: doneAt,
        ),
      );
      _buddies[buddyId] = settled;
      if (!_disposed) _buddyUpdatesController.add(settled);
    }());
    return userSeq;
  }

  @override
  Future<void> cancelBuddy(String buddyId) async {
    _ensureSeeded();
    final Buddy? existing = _buddies[buddyId];
    if (existing == null) return;
    final Buddy settled = existing.copyWith(
      status: existing.paused ? BuddyStatus.paused : BuddyStatus.idle,
    );
    _buddies[buddyId] = settled;
    _buddyUpdatesController.add(settled);
  }

  @override
  Future<Buddy> markBuddyRead(String buddyId) async {
    _ensureSeeded();
    final Buddy? existing = _buddies[buddyId];
    if (existing == null) {
      throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
    }
    final Buddy updated = existing.copyWith(unreadCount: 0);
    _buddies[buddyId] = updated;
    _buddyUpdatesController.add(updated);
    return updated;
  }

  @override
  Future<void> nudgeBuddy(String buddyId) async {
    _ensureSeeded();
    final Buddy? existing = _buddies[buddyId];
    if (existing == null) {
      throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
    }
    final DateTime startedAt = DateTime.now().toUtc();
    final Buddy checking = existing.copyWith(
      status: BuddyStatus.checking,
      activeTurnSource: () => BuddyTurnSource.heartbeat,
      activeTurnLabel: () => 'Heartbeat check-in',
      activeTurnStartedAt: () => startedAt,
    );
    _buddies[buddyId] = checking;
    _buddyUpdatesController.add(checking);
    unawaited(() async {
      await _delay();
      if (_disposed || !_buddies.containsKey(buddyId)) return;
      final DateTime now = DateTime.now().toUtc();
      (_buddyTurns[buddyId] ??= <BuddyTurn>[]).insert(
        0,
        BuddyTurn(
          id: 'bt-${++_buddyTurnCounter}',
          providerId: existing.providerId,
          model: existing.model,
          source: BuddyTurnSource.heartbeat,
          spoke: false,
          status: 'completed',
          inputTokens: 410,
          outputTokens: 4,
          startedAt: now,
          finishedAt: now,
        ),
      );
      final Buddy settled = _buddies[buddyId]!.copyWith(
        status: _buddies[buddyId]!.paused
            ? BuddyStatus.paused
            : BuddyStatus.idle,
        activeTurnSource: () => null,
        activeTurnLabel: () => null,
        activeTurnStartedAt: () => null,
        lastTurnAt: () => now,
        updatedAt: now,
      );
      _buddies[buddyId] = settled;
      if (!_disposed) _buddyUpdatesController.add(settled);
    }());
  }

  @override
  Future<Buddy> probeBuddyModels(String buddyId) async {
    _ensureSeeded();
    final Buddy? existing = _buddies[buddyId];
    if (existing == null) {
      throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
    }
    final List<String> probedModels = switch (existing.providerId) {
      'omp' => const <String>['omp-default', 'kimi-k3', 'gpt-5.2'],
      'ante' => const <String>[
        'cerebras/gemma-4-31b',
        'openai-subscription/gpt-5.6-sol',
        'openai-subscription/gpt-5.6-luna',
        'zai/glm-5.2',
      ],
      'freehand' => const <String>[
        'Google Gemini/models/gemini-4-neon',
        'Google Gemini/models/gemini-4-argon',
        'OpenRouter/openai/gpt-6.3-astra',
        'xAI/grok-4.7',
      ],
      _ => existing.models,
    };
    final List<String> probedThinking = switch (existing.providerId) {
      'omp' => const <String>['off', 'auto', 'low', 'high', 'max'],
      'freehand' => const <String>['low', 'medium', 'high', 'xhigh'],
      _ => existing.thinkingLevels,
    };
    String? effectiveModel = existing.model;
    if (existing.providerId == 'freehand' && effectiveModel != null) {
      for (final String candidate in probedModels) {
        if (candidate.endsWith('/$effectiveModel')) {
          effectiveModel = candidate;
          break;
        }
      }
    }
    final Buddy updated = existing.copyWith(
      model: () =>
          effectiveModel ??
          (probedModels.isNotEmpty ? probedModels.first : null),
      models: probedModels,
      thinkingLevel: () =>
          existing.thinkingLevel ??
          (probedThinking.isNotEmpty ? probedThinking.first : null),
      thinkingLevels: probedThinking,
      updatedAt: DateTime.now().toUtc(),
    );
    _buddies[buddyId] = updated;
    if (!_disposed) _buddyUpdatesController.add(updated);
    return updated;
  }

  @override
  Future<List<BuddyTurn>> listBuddyTurns(
    String buddyId, {
    int limit = 50,
  }) async {
    _ensureSeeded();
    return List<BuddyTurn>.unmodifiable(
      (_buddyTurns[buddyId] ?? const <BuddyTurn>[]).take(limit),
    );
  }

  @override
  Future<List<BuddyMemo>> listBuddyMemos(String buddyId) async {
    _ensureSeeded();
    return List<BuddyMemo>.unmodifiable(
      _buddyMemos[buddyId] ?? const <BuddyMemo>[],
    );
  }

  @override
  Future<BuddyMemo> upsertBuddyMemo(
    String buddyId, {
    int? id,
    String? key,
    required String content,
    DateTime? expiresAt,
  }) async {
    _ensureSeeded();
    final List<BuddyMemo> list = _buddyMemos[buddyId] ??= <BuddyMemo>[];
    final DateTime now = DateTime.now().toUtc();
    final BuddyMemo memo = BuddyMemo(
      id: id ?? ++_buddyMemoCounter,
      key: key,
      content: content.trim(),
      expiresAt: expiresAt,
      createdAt: now,
      updatedAt: now,
    );
    final int idx = list.indexWhere(
      (BuddyMemo m) =>
          m.id == memo.id ||
          (key != null && key.isNotEmpty && m.key == key),
    );
    if (idx >= 0) {
      list[idx] = memo;
    } else {
      list.insert(0, memo);
    }
    _buddyMemosController.add((
      buddyId: buddyId,
      memos: List<BuddyMemo>.unmodifiable(list),
    ));
    if (_buddies[buddyId] case final Buddy b) {
      final Buddy updated = _recountBuddy(b);
      _buddies[buddyId] = updated;
      _buddyUpdatesController.add(updated);
    }
    return memo;
  }

  @override
  Future<void> deleteBuddyMemo(String buddyId, int memoId) async {
    _ensureSeeded();
    final List<BuddyMemo> list = _buddyMemos[buddyId] ??= <BuddyMemo>[];
    list.removeWhere((BuddyMemo m) => m.id == memoId);
    _buddyMemosController.add((
      buddyId: buddyId,
      memos: List<BuddyMemo>.unmodifiable(list),
    ));
    if (_buddies[buddyId] case final Buddy b) {
      final Buddy updated = _recountBuddy(b);
      _buddies[buddyId] = updated;
      _buddyUpdatesController.add(updated);
    }
  }

  @override
  Future<List<BuddyWatcher>> listBuddyWatchers(String buddyId) async {
    _ensureSeeded();
    return List<BuddyWatcher>.unmodifiable(
      _buddyWatchers[buddyId] ?? const <BuddyWatcher>[],
    );
  }

  @override
  Future<BuddyWatcher> approveBuddyWatcher(
    String buddyId,
    String watcherId,
  ) async {
    _ensureSeeded();
    final List<BuddyWatcher> list = _buddyWatchers[buddyId] ??= <BuddyWatcher>[];
    final int idx = list.indexWhere((BuddyWatcher w) => w.id == watcherId);
    if (idx < 0) throw DaemonError(kErrNotFound, 'Unknown watcher: $watcherId');
    final BuddyWatcher old = list[idx];
    final BuddyWatcher approved = BuddyWatcher(
      id: old.id,
      name: old.name,
      script: old.script,
      cwd: old.cwd,
      intervalSeconds: old.intervalSeconds,
      timeoutSeconds: old.timeoutSeconds,
      matchKind: old.matchKind,
      matchValue: old.matchValue,
      oneShot: old.oneShot,
      edgeTriggered: old.edgeTriggered,
      cooldownSeconds: old.cooldownSeconds,
      enabled: old.enabled,
      approved: true,
      lastMatched: old.lastMatched,
      lastCheckedAt: old.lastCheckedAt,
      lastTriggeredAt: old.lastTriggeredAt,
      lastExitCode: old.lastExitCode,
      lastOutput: old.lastOutput,
      consecutiveErrors: old.consecutiveErrors,
      createdAt: old.createdAt,
      updatedAt: DateTime.now().toUtc(),
    );
    list[idx] = approved;
    _buddyWatchersController.add((
      buddyId: buddyId,
      watchers: List<BuddyWatcher>.unmodifiable(list),
    ));
    if (_buddies[buddyId] case final Buddy b) {
      final Buddy updated = _recountBuddy(b);
      _buddies[buddyId] = updated;
      _buddyUpdatesController.add(updated);
    }
    return approved;
  }

  @override
  Future<BuddyWatcher> setBuddyWatcherEnabled(
    String buddyId,
    String watcherId,
    bool enabled,
  ) async {
    _ensureSeeded();
    final List<BuddyWatcher> list = _buddyWatchers[buddyId] ??= <BuddyWatcher>[];
    final int idx = list.indexWhere((BuddyWatcher w) => w.id == watcherId);
    if (idx < 0) throw DaemonError(kErrNotFound, 'Unknown watcher: $watcherId');
    final BuddyWatcher old = list[idx];
    final BuddyWatcher updatedWatcher = BuddyWatcher(
      id: old.id,
      name: old.name,
      script: old.script,
      cwd: old.cwd,
      intervalSeconds: old.intervalSeconds,
      timeoutSeconds: old.timeoutSeconds,
      matchKind: old.matchKind,
      matchValue: old.matchValue,
      oneShot: old.oneShot,
      edgeTriggered: old.edgeTriggered,
      cooldownSeconds: old.cooldownSeconds,
      enabled: enabled,
      approved: old.approved,
      lastMatched: old.lastMatched,
      lastCheckedAt: old.lastCheckedAt,
      lastTriggeredAt: old.lastTriggeredAt,
      lastExitCode: old.lastExitCode,
      lastOutput: old.lastOutput,
      consecutiveErrors: old.consecutiveErrors,
      createdAt: old.createdAt,
      updatedAt: DateTime.now().toUtc(),
    );
    list[idx] = updatedWatcher;
    _buddyWatchersController.add((
      buddyId: buddyId,
      watchers: List<BuddyWatcher>.unmodifiable(list),
    ));
    if (_buddies[buddyId] case final Buddy b) {
      final Buddy updated = _recountBuddy(b);
      _buddies[buddyId] = updated;
      _buddyUpdatesController.add(updated);
    }
    return updatedWatcher;
  }

  @override
  Future<void> deleteBuddyWatcher(String buddyId, String watcherId) async {
    _ensureSeeded();
    final List<BuddyWatcher> list = _buddyWatchers[buddyId] ??= <BuddyWatcher>[];
    list.removeWhere((BuddyWatcher w) => w.id == watcherId);
    _buddyWatchersController.add((
      buddyId: buddyId,
      watchers: List<BuddyWatcher>.unmodifiable(list),
    ));
    if (_buddies[buddyId] case final Buddy b) {
      final Buddy updated = _recountBuddy(b);
      _buddies[buddyId] = updated;
      _buddyUpdatesController.add(updated);
    }
  }

  @override
  Future<({BuddyWatcher watcher, bool matched})> runBuddyWatcherNow(
    String buddyId,
    String watcherId,
  ) async {
    _ensureSeeded();
    final List<BuddyWatcher> list = _buddyWatchers[buddyId] ??= <BuddyWatcher>[];
    final int idx = list.indexWhere((BuddyWatcher w) => w.id == watcherId);
    if (idx < 0) throw DaemonError(kErrNotFound, 'Unknown watcher: $watcherId');
    final BuddyWatcher old = list[idx];
    final DateTime now = DateTime.now().toUtc();
    final BuddyWatcher checked = BuddyWatcher(
      id: old.id,
      name: old.name,
      script: old.script,
      cwd: old.cwd,
      intervalSeconds: old.intervalSeconds,
      timeoutSeconds: old.timeoutSeconds,
      matchKind: old.matchKind,
      matchValue: old.matchValue,
      oneShot: old.oneShot,
      edgeTriggered: old.edgeTriggered,
      cooldownSeconds: old.cooldownSeconds,
      enabled: old.enabled,
      approved: old.approved,
      lastMatched: false,
      lastCheckedAt: now,
      lastTriggeredAt: old.lastTriggeredAt,
      lastExitCode: 0,
      lastOutput: old.lastOutput ?? 'checked ok',
      consecutiveErrors: 0,
      createdAt: old.createdAt,
      updatedAt: now,
    );
    list[idx] = checked;
    _buddyWatchersController.add((
      buddyId: buddyId,
      watchers: List<BuddyWatcher>.unmodifiable(list),
    ));
    return (watcher: checked, matched: false);
  }

  final Map<String, ({BuddyVoiceCallSession session, List<BuddyVoiceTranscriptSegment> segments})>
  _activeVoiceCalls =
      <String, ({BuddyVoiceCallSession session, List<BuddyVoiceTranscriptSegment> segments})>{};

  @override
  Future<BuddyVoiceCallSession> startBuddyVoiceCall(
    String buddyId, {
    String? model,
    String? voice,
  }) async {
    _ensureSeeded();
    final Buddy? buddy = _buddies[buddyId];
    if (buddy == null) {
      throw DaemonError(kErrNotFound, 'Unknown buddy: $buddyId');
    }
    if (_activeVoiceCalls.containsKey(buddyId)) {
      throw const DaemonError(kErrConflict, 'Buddy is already on a voice call');
    }
    final DateTime now = DateTime.now().toUtc();
    final String callId = 'fake-call-${++_buddyTurnCounter}';
    final String interactionId = 'int-fake-$_buddyTurnCounter';
    final BuddyVoiceCallSession session = BuddyVoiceCallSession(
      callId: callId,
      buddyId: buddyId,
      interactionId: interactionId,
      authToken: 'auth_tokens/fake-$_buddyTurnCounter',
      webrtcUrl:
          'https://generativelanguage.googleapis.com/v1beta/interactions/$interactionId:webrtc',
      model: model ?? buddy.voiceModel ?? kDefaultBuddyVoiceModel,
      voice: voice ?? buddy.voiceName ?? kDefaultBuddyVoiceName,
      startedAt: now,
    );
    _activeVoiceCalls[buddyId] = (
      session: session,
      segments: <BuddyVoiceTranscriptSegment>[],
    );
    final Buddy onCall = buddy.copyWith(
      status: BuddyStatus.onCall,
      unreadCount: 0,
      updatedAt: now,
    );
    _buddies[buddyId] = onCall;
    _buddyUpdatesController.add(onCall);
    _emitBuddyEvent(
      buddyId,
      AgentActivityEvent(
        activity: AgentActivity(
          id: 'buddy-voice-$callId',
          kind: 'buddy_voice_call',
          title: 'Voice call · live',
          status: AgentActivityStatus.running,
          details: <String>['${session.model} · ${session.voice}'],
        ),
      ),
    );
    return session;
  }

  @override
  Future<BuddyVoiceToolResult> executeBuddyVoiceToolCall(
    String buddyId, {
    required String callId,
    required String toolCallId,
    required String name,
    Map<String, Object?> arguments = const <String, Object?>{},
  }) async {
    _ensureSeeded();
    final active = _activeVoiceCalls[buddyId];
    if (active == null || active.session.callId != callId) {
      throw DaemonError(kErrNotFound, 'Unknown voice call: $callId');
    }
    final bool isEnd = name == 'end_call';
    return BuddyVoiceToolResult(
      callId: toolCallId,
      name: name,
      output: '{"ok":true,"tool":"$name"}',
      isError: false,
      endCall: isEnd,
    );
  }

  @override
  Future<int> appendBuddyVoiceTranscript(
    String buddyId, {
    required String callId,
    required List<BuddyVoiceTranscriptSegment> segments,
  }) async {
    _ensureSeeded();
    final active = _activeVoiceCalls[buddyId];
    if (active == null || active.session.callId != callId) {
      throw DaemonError(kErrNotFound, 'Unknown voice call: $callId');
    }
    active.segments.addAll(segments);
    return segments.length;
  }

  @override
  Future<BuddyVoiceTokenRefresh> refreshBuddyVoiceToken(
    String buddyId, {
    required String callId,
    bool newInteraction = false,
  }) async {
    _ensureSeeded();
    final active = _activeVoiceCalls[buddyId];
    if (active == null || active.session.callId != callId) {
      throw DaemonError(kErrNotFound, 'Unknown voice call: $callId');
    }
    final String nextId = newInteraction
        ? 'int-fake-${++_buddyTurnCounter}'
        : active.session.interactionId;
    return BuddyVoiceTokenRefresh(
      interactionId: nextId,
      authToken: 'auth_tokens/refreshed-${++_buddyTurnCounter}',
      webrtcUrl:
          'https://generativelanguage.googleapis.com/v1beta/interactions/$nextId:webrtc',
    );
  }

  @override
  Future<BuddyTurn> endBuddyVoiceCall(
    String buddyId, {
    String? callId,
    String? reason,
    List<BuddyVoiceTranscriptSegment> segments =
        const <BuddyVoiceTranscriptSegment>[],
  }) async {
    _ensureSeeded();
    final active = _activeVoiceCalls[buddyId];
    if (active == null || (callId != null && active.session.callId != callId)) {
      throw DaemonError(
        kErrNotFound,
        callId == null
            ? 'No active voice call for buddy: $buddyId'
            : 'Unknown voice call: $callId',
      );
    }
    _activeVoiceCalls.remove(buddyId);
    final String resolvedCallId = active.session.callId;
    active.segments.addAll(segments);
    final DateTime now = DateTime.now().toUtc();
    final Buddy? buddy = _buddies[buddyId];
    final List<String> lines = <String>[
      for (final BuddyVoiceTranscriptSegment seg in active.segments)
        '${seg.speaker == 'user' ? 'You' : (buddy?.name ?? 'Buddy')}: ${seg.text}',
    ];
    _emitBuddyEvent(
      buddyId,
      AgentActivityEvent(
        activity: AgentActivity(
          id: 'buddy-voice-$resolvedCallId',
          kind: 'buddy_voice_call',
          title: 'Voice call · ${now.difference(active.session.startedAt).inSeconds}s',
          status: AgentActivityStatus.completed,
          details: lines.isEmpty ? const <String>['No transcript captured.'] : lines,
        ),
      ),
    );
    _emitBuddyEvent(buddyId, const TurnCompleteEvent(stopReason: 'end_turn'));
    final BuddyTurn turn = BuddyTurn(
      id: resolvedCallId,
      providerSessionId: active.session.interactionId,
      providerId: 'gemini_live',
      model: active.session.model,
      source: BuddyTurnSource.voiceCall,
      spoke: active.segments.isNotEmpty,
      status: 'completed',
      startedAt: active.session.startedAt,
      finishedAt: now,
    );
    (_buddyTurns[buddyId] ??= <BuddyTurn>[]).insert(0, turn);
    if (buddy != null) {
      final Buddy settled = _recountBuddy(
        buddy.copyWith(
          status: buddy.paused ? BuddyStatus.paused : BuddyStatus.idle,
          lastTurnAt: () => now,
          updatedAt: now,
        ),
      );
      _buddies[buddyId] = settled;
      if (!_disposed) _buddyUpdatesController.add(settled);
    }
    return turn;
  }

  // ---------------------------------------------------------------------
  // Scripted turn
  // ---------------------------------------------------------------------

  Future<void> _runScript(String sessionId, String text) async {
    final int turn = ++_turnCounter;
    final String thoughtId = 'fake-thought-$turn';
    final String messageId = 'fake-message-$turn';
    const List<String> thoughts = <String>[
      'The user asked a question. ',
      'I should answer with a short demo response.',
    ];
    for (final String chunk in thoughts) {
      if (_isCancelled(sessionId)) return;
      await _delay();
      if (_isCancelled(sessionId)) return;
      _emit(
        sessionId,
        AgentThoughtChunkEvent(text: chunk, messageId: thoughtId),
      );
    }

    const List<String> chunks = <String>[
      'Working on it…\n\n',
      '```dart\nvoid main() {}\n```\n\n',
      'Done.',
    ];
    for (final String chunk in chunks) {
      if (_isCancelled(sessionId)) return;
      await _delay();
      if (_isCancelled(sessionId)) return;
      _emit(
        sessionId,
        AgentMessageChunkEvent(text: chunk, messageId: messageId),
      );
    }

    await _delay();
    if (_isCancelled(sessionId)) return;
    _emit(
      sessionId,
      ToolCallEvent(toolCall: _toolCall(ToolCallStatus.running)),
    );

    await Future<void>.delayed(toolDuration ?? eventDelay);
    if (_isCancelled(sessionId)) return;
    _emit(
      sessionId,
      ToolCallEvent(toolCall: _toolCall(ToolCallStatus.completed)),
    );

    await _delay();
    if (_isCancelled(sessionId)) return;
    _emit(sessionId, PlanEvent(entries: _planEntries()));

    if (text.toLowerCase().contains('explain')) {
      await _delay();
      if (_isCancelled(sessionId)) return;
      _emit(sessionId, const ExplainerEvent(explainer: kDemoExplainer));
    }

    if (text.toLowerCase().contains('permission')) {
      await _delay();
      if (_isCancelled(sessionId)) return;
      final PermissionRequest request = _permissionRequest();
      _emit(sessionId, PermissionRequestEvent(request: request));
      if (_sessions[sessionId]!.yolo) {
        // Yolo mirrors the daemon: resolve immediately with the first allow
        // option, never entering waitingPermission, and continue the turn.
        _emit(
          sessionId,
          PermissionResolvedEvent(
            requestId: request.requestId,
            optionId: request.options
                .firstWhere(
                  (PermissionOption o) => o.kind == PermissionKind.allowAlways,
                  orElse: () => request.options.firstWhere(
                    (PermissionOption o) => o.kind == PermissionKind.allowOnce,
                  ),
                )
                .optionId,
          ),
        );
      } else {
        _pendingPermissions[sessionId] = request.requestId;
        _setStatus(sessionId, SessionStatus.waitingPermission);
        // Parked: the turn stays "running" until respondPermission's tail
        // clears it, so a second send conflicts and cancel works.
        return;
      }
    }

    await _emitTurnTail(sessionId);
  }

  Future<void> _emitTurnTail(
    String sessionId, {
    String stopReason = 'end_turn',
  }) async {
    await _delay();
    if (_disposed || !_sessions.containsKey(sessionId)) return;
    _emit(
      sessionId,
      const AgentActivityEvent(
        activity: AgentActivity(
          id: 'demo-extensions',
          kind: 'extensions',
          title: '2 skills · 1 subagent · 1 MCP server · 4 tools',
          status: AgentActivityStatus.completed,
          details: <String>[
            'Skills: review, commit',
            'Subagents: explore',
            'MCP filesystem: 4 tools',
          ],
        ),
      ),
    );
    _emit(
      sessionId,
      const UsageEvent(
        usage: UsageInfo(
          inputTokens: 1180,
          outputTokens: 320,
          totalTokens: 1500,
          cost: '0.0021',
          cacheReadTokens: 640,
          contextUsedTokens: 12100,
          contextLimitTokens: 200000,
        ),
      ),
    );
    await _delay();
    if (_disposed || !_sessions.containsKey(sessionId)) return;
    // A pending cancel turns this into the cancelled tail; consume the flag
    // so the racing cancelSession path does not emit a second tail.
    final String reason = _cancelRequested.remove(sessionId)
        ? 'cancelled'
        : stopReason;
    _emit(sessionId, TurnCompleteEvent(stopReason: reason));
    _pendingPermissions.remove(sessionId);
    _runningScripts.remove(sessionId);
    _setStatus(sessionId, SessionStatus.idle, activity: true, completed: true);
    _afterTurn(sessionId, reason);
  }

  bool _isCancelled(String sessionId) => _cancelRequested.contains(sessionId);

  ToolCall _toolCall(ToolCallStatus status) => ToolCall(
    id: 'tc-exec-1',
    title: 'Run tests',
    kind: 'execute',
    status: status,
    content: status == ToolCallStatus.completed
        ? const <ToolCallContent>[ToolCallText(text: 'exit 0')]
        : const <ToolCallContent>[],
    locations: const <String>[],
  );

  List<PlanEntry> _planEntries() => const <PlanEntry>[
    PlanEntry(
      content: 'Update the build script',
      priority: PlanPriority.high,
      status: PlanEntryStatus.pending,
    ),
    PlanEntry(
      content: 'Run the test suite',
      priority: PlanPriority.medium,
      status: PlanEntryStatus.pending,
    ),
  ];

  PermissionRequest _permissionRequest() => const PermissionRequest(
    requestId: 'pr-1',
    toolCallId: 'tc-exec-1',
    title: 'Allow running `flutter test`?',
    options: <PermissionOption>[
      PermissionOption(
        optionId: 'allow-once',
        name: 'Allow once',
        kind: PermissionKind.allowOnce,
      ),
      PermissionOption(
        optionId: 'reject',
        name: 'Reject',
        kind: PermissionKind.rejectOnce,
      ),
    ],
  );

  // ---------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------

  Future<void> _delay() => Future<void>.delayed(eventDelay);

  Session _updateSession(
    String sessionId,
    Session Function(Session current) copy,
  ) {
    _requireSession(sessionId);
    final DateTime now = DateTime.now().toUtc();
    final Session current = _sessions[sessionId]!;
    final Session updated = Session(
      id: current.id,
      projectId: current.projectId,
      providerId: current.providerId,
      title: current.title,
      status: current.status,
      model: current.model,
      models: current.models,
      cwd: current.cwd,
      baseBranch: current.baseBranch,
      thinkingLevel: current.thinkingLevel,
      thinkingLevels: current.thinkingLevels,
      sandboxMode: current.sandboxMode,
      yolo: current.yolo,
      shortPrompt: current.shortPrompt,
      preparing: current.preparing,
      preparationStep: current.preparationStep,
      completionRevision: current.completionRevision,
      done: current.done,
      asleep: current.asleep,
      canSleep: current.canSleep,
      waking: current.waking,
      backgroundTasks: current.backgroundTasks,
      archived: current.archived,
      pinned: current.pinned,
      createdAt: current.createdAt,
      lastActivityAt: current.lastActivityAt,
      updatedAt: now,
    );
    final Session result = copy(updated);
    _sessions[sessionId] = result;
    _sessionUpdatesController.add(result);
    return result;
  }

  /// Mirrors the daemon's SessionEngine._titleFromMessage: first line,
  /// whitespace-collapsed, capped at 60 characters; empty when the message
  /// carries no text.
  static String _titleFromMessage(String text) {
    final String firstLine = text
        .split('\n')
        .first
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ');
    return firstLine.length <= 60
        ? firstLine
        : '${firstLine.substring(0, 60)}…';
  }

  void _setStatus(
    String sessionId,
    SessionStatus status, {
    bool activity = false,
    bool completed = false,
  }) {
    final Session? current = _sessions[sessionId];
    if (current == null || current.status == status) return;
    final DateTime now = DateTime.now().toUtc();
    _sessions[sessionId] = Session(
      id: current.id,
      projectId: current.projectId,
      providerId: current.providerId,
      title: current.title,
      status: status,
      model: current.model,
      models: current.models,
      cwd: current.cwd,
      baseBranch: current.baseBranch,
      thinkingLevel: current.thinkingLevel,
      thinkingLevels: current.thinkingLevels,
      sandboxMode: current.sandboxMode,
      yolo: current.yolo,
      shortPrompt: current.shortPrompt,
      preparing: current.preparing,
      preparationStep: current.preparationStep,
      completionRevision: completed
          ? current.completionRevision + 1
          : current.completionRevision,
      done: completed ? true : (status == SessionStatus.idle && current.done),
      asleep: status == SessionStatus.running ? false : current.asleep,
      canSleep: status == SessionStatus.idle && !current.archived && !current.asleep,
      waking: false,
      backgroundTasks: current.backgroundTasks,
      archived: current.archived,
      pinned: current.pinned,
      createdAt: current.createdAt,
      lastActivityAt: activity ? now : current.lastActivityAt,
      updatedAt: now,
    );
    _sessionUpdatesController.add(_sessions[sessionId]!);
  }

  void _removeSession(String sessionId) {
    _sessions.remove(sessionId);
    _history.remove(sessionId);
    _seqBySession.remove(sessionId);
    _runningScripts.remove(sessionId);
    _cancelRequested.remove(sessionId);
    _queues.remove(sessionId);
    _pausedQueues.remove(sessionId);
    _pendingPermissions.remove(sessionId);
    _attachmentsBySession.remove(sessionId);
    _attachmentCounters.remove(sessionId);
    _notes.removeWhere(
      (String _, SessionNote note) => note.sessionId == sessionId,
    );
    final StreamController<SessionEvent>? controller = _eventControllers.remove(
      sessionId,
    );
    if (_disposed) return;
    _sessionRemovalsController.add(sessionId);
    if (controller != null && !controller.isClosed) {
      unawaited(controller.close());
    }
  }

  /// Emits [event] outside any turn, like updates from an agent's own
  /// background work (a finished subagent or task waking it up). The real
  /// daemon forwards these without a status change or a turnComplete.
  void emitBackgroundEvent(String sessionId, SessionEvent event) =>
      _emit(sessionId, event);

  void _emit(String sessionId, SessionEvent event) {
    if (_disposed || !_sessions.containsKey(sessionId)) return;
    final int seq = (_seqBySession[sessionId] ?? 0) + 1;
    _seqBySession[sessionId] = seq;
    final SessionEvent stamped = _withSeq(event, seq, DateTime.now().toUtc());
    // History is the source for backfill and always records, listeners or not.
    _history.putIfAbsent(sessionId, () => <SessionEvent>[]).add(stamped);
    final StreamController<SessionEvent>? controller =
        _eventControllers[sessionId];
    if (controller != null && !controller.isClosed) {
      controller.add(stamped);
    }
  }

  SessionEvent _withSeq(SessionEvent event, int seq, DateTime timestamp) =>
      switch (event) {
        HistoryRewoundEvent e => HistoryRewoundEvent(
          beforeSeq: e.beforeSeq,
          seq: seq,
          timestamp: timestamp,
        ),
        UserMessageEvent e => UserMessageEvent(
          text: e.text,
          attachments: e.attachments,
          seq: seq,
          timestamp: timestamp,
        ),
        ImageEvent e => ImageEvent(
          attachment: e.attachment,
          seq: seq,
          timestamp: timestamp,
        ),
        ExplainerEvent e => ExplainerEvent(
          explainer: e.explainer,
          seq: seq,
          timestamp: timestamp,
        ),
        BrowserAttentionEvent e => BrowserAttentionEvent(
          attention: e.attention,
          resolved: e.resolved,
          outcome: e.outcome,
          seq: seq,
          timestamp: timestamp,
        ),
        AgentMessageChunkEvent e => AgentMessageChunkEvent(
          text: e.text,
          messageId: e.messageId,
          seq: seq,
          timestamp: timestamp,
        ),
        AgentThoughtChunkEvent e => AgentThoughtChunkEvent(
          text: e.text,
          messageId: e.messageId,
          seq: seq,
          timestamp: timestamp,
        ),
        ToolCallEvent e => ToolCallEvent(
          toolCall: e.toolCall,
          seq: seq,
          timestamp: timestamp,
        ),
        PlanEvent e => PlanEvent(
          entries: e.entries,
          seq: seq,
          timestamp: timestamp,
        ),
        PermissionRequestEvent e => PermissionRequestEvent(
          request: e.request,
          seq: seq,
          timestamp: timestamp,
        ),
        PermissionResolvedEvent e => PermissionResolvedEvent(
          requestId: e.requestId,
          optionId: e.optionId,
          seq: seq,
          timestamp: timestamp,
        ),
        UsageEvent e => UsageEvent(
          usage: e.usage,
          seq: seq,
          timestamp: timestamp,
        ),
        AgentActivityEvent e => AgentActivityEvent(
          activity: e.activity,
          seq: seq,
          timestamp: timestamp,
        ),
        TurnCompleteEvent e => TurnCompleteEvent(
          stopReason: e.stopReason,
          seq: seq,
          timestamp: timestamp,
        ),
        SessionErrorEvent e => SessionErrorEvent(
          message: e.message,
          retryMessageSeq: e.retryMessageSeq,
          seq: seq,
          timestamp: timestamp,
        ),
      };
}
