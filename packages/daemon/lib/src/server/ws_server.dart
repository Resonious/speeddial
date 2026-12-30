/// WebSocket JSON-RPC server implementing PROTOCOL.md exactly.
///
/// One HTTP server upgrades `GET /ws` connections to WebSockets; each
/// connection is one [RpcPeer] answering the full protocol method surface.
/// Text frames carry exactly one JSON-RPC message. When an [authToken] is
/// configured, connections start unauthenticated: only `auth.authenticate`
/// and `daemon.info` are answered until the token is proven, and
/// notifications fan out to authenticated clients only.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:uuid/uuid.dart';

import '../browser/browser_service.dart';
import '../browser/browser_tab_controller.dart';
import '../buddy/buddy_engine.dart';
import '../buddy/buddy_prompt.dart';
import '../buddy/buddy_voice.dart';
import '../engine/session_engine.dart';
import '../git/git_service.dart';
import '../git/pr_service.dart';
import '../harnesses/harness_service.dart';
import '../mcp/built_in_mcp_server.dart';
import '../mcp/live_mcp_proxy.dart';
import '../mcp/mcp_proxy.dart';
import '../notifications/push_notifier.dart';
import '../paths.dart';
import '../git/summary_watcher.dart';
import '../providers/provider_registry.dart';
import '../store/daemon_store.dart';
import 'fs_service.dart';
import 'mcp_oauth_service.dart';

/// Daemon semver reported by `daemon.info`; keep in sync with pubspec.yaml.
const String kDaemonVersion = '0.1.0';

/// JSON-RPC code: invalid params.
const int _kErrInvalidParams = -32602;

/// Wire protocol version (PROTOCOL.md).
const int _kProtocolVersion = 1;

/// Every method PROTOCOL.md defines; one handler is registered per method.
const List<String> _kProtocolMethods = <String>[
  'auth.authenticate',
  'daemon.info',
  'daemon.settings',
  'daemon.updateSettings',
  'push.register',
  'push.unregister',
  'push.list',
  'push.test',
  'providers.list',
  'harnesses.list',
  'harnesses.update',
  'environment.list',
  'environment.update',
  'attachments.read',
  'uploads.begin',
  'uploads.append',
  'uploads.cancel',
  'mcp.list',
  'mcp.create',
  'mcp.update',
  'mcp.delete',
  'mcp.oauth.begin',
  'mcp.oauth.complete',
  'mcp.oauth.status',
  'mcp.oauth.disconnect',
  'projects.list',
  'projects.add',
  'projects.remove',
  'projects.rename',
  'sessions.list',
  'sessions.findByPullRequest',
  'sessions.search',
  'sessions.create',
  'sessions.fork',
  'sessions.send',
  'sessions.queue',
  'sessions.unqueue',
  'sessions.sendQueued',
  'sessions.retry',
  'sessions.commands',
  'sessions.command',
  'sessions.cancel',
  'sessions.sleep',
  'sessions.wake',
  'sessions.rename',
  'sessions.archive',
  'sessions.archivePreview',
  'sessions.clearArchive',
  'sessions.pin',
  'sessions.acknowledgeCompletion',
  'sessions.delete',
  'sessions.setModel',
  'sessions.setThinkingLevel',
  'sessions.history',
  'sessions.respondPermission',
  'notes.list',
  'notes.create',
  'notes.update',
  'notes.delete',
  'fs.list',
  'fs.read',
  'fs.download',
  'fs.downloadChunk',
  'git.status',
  'git.diff',
  'git.branches',
  'git.prefetch',
  'git.checkout',
  'git.createBranch',
  'git.commit',
  'git.push',
  'git.createPullRequest',
  'git.mergeToBase',
  'git.rebaseOntoBase',
  'git.sessionSummaries',
  'buddies.list',
  'buddies.create',
  'buddies.update',
  'buddies.delete',
  'buddies.history',
  'buddies.send',
  'buddies.cancel',
  'buddies.markRead',
  'buddies.nudge',
  'buddies.probeModels',
  'buddies.turns',
  'buddies.memos.list',
  'buddies.memos.upsert',
  'buddies.memos.delete',
  'buddies.watchers.list',
  'buddies.watchers.approve',
  'buddies.watchers.setEnabled',
  'buddies.watchers.delete',
  'buddies.watchers.runNow',
  'buddies.call.start',
  'buddies.call.toolCall',
  'buddies.call.appendTranscript',
  'buddies.call.refreshToken',
  'buddies.call.end',
  'browser.status',
  'browser.launch',
  'browser.stop',
  'browser.tabs.create',
  'browser.tabs.close',
  'browser.tabs.activate',
  'browser.navigate',
  'browser.setViewport',
  'browser.subscribe',
  'browser.compositor.subscribe',
  'browser.compositor.scroll',
  'browser.compositor.ack',
  'browser.compositor.evict',
  'browser.unsubscribe',
  'browser.ackFrame',
  'browser.input.pointer',
  'browser.input.key',
  'browser.input.insertText',
  'browser.input.blur',
  'browser.dialog.handle',
  'browser.fileChooser.respond',
  'browser.select.respond',
  'browser.attention.resolve',
];

const List<String> _kInternalMcpMethods = <String>[
  'internal.mcpAuthenticate',
  'internal.mcpListTools',
  'internal.mcpCallTool',
  'internal.mcpSearchProjects',
  'internal.mcpSearchSessions',
  'internal.mcpReadSessionTranscript',
  'internal.mcpArchiveSession',
  'internal.mcpSetSessionSummary',
  'internal.mcpNewWorktree',
  'internal.mcpStartSession',
  'internal.mcpSendSessionMessage',
  'internal.mcpSessionContext',
  'internal.mcpDisplayImage',
  'internal.mcpShowExplainer',
  'internal.mcpBrowserStatus',
  'internal.mcpBrowserOpenTab',
  'internal.mcpBrowserRequestAttention',
  'internal.mcpBrowserReleaseAttention',
];

typedef _McpCredential = ({String secret, String projectId, String cwd});

const int _kMaxMcpHttpBodyBytes = 16 * 1024 * 1024;

/// One active loopback Streamable HTTP MCP session served directly by the
/// daemon for HTTP-capable agents (skipping the stdio subprocess hop).
class _HttpMcpSession {
  _HttpMcpSession({
    required this.mcpSessionId,
    required this.speedDialSessionId,
    required this.proxy,
    required this.server,
  });

  final String mcpSessionId;
  final String speedDialSessionId;
  final LiveMcpProxy proxy;
  final BuiltInMcpServer server;
}

/// One connected client: its peer, close callback, and authentication state.
class _Client {
  _Client({
    required this.id,
    required this.peer,
    required this.closeTransport,
    required this.authenticated,
    required this.allowInternalMcp,
  });

  final String id;
  final RpcPeer peer;
  final Future<void> Function() closeTransport;
  final bool allowInternalMcp;
  bool authenticated;
  String? mcpSessionId;
  LiveMcpProxy? mcpProxy;
}

/// Implements the SpeedDial daemon wire API over WebSocket JSON-RPC.
class SpeedDialServer {
  SpeedDialServer({
    required SessionEngine engine,
    required DaemonStore store,
    required ProviderRegistry providers,
    BuddyEngine? buddies,
    GitService? git,
    PrService? pr,
    String? authToken,
    McpUpstreamConnector? mcpConnector,
    HarnessService? harnesses,
    PushNotifier? pushNotifier,
    BrowserService? browser,
    bool browserHeadless = true,
    String? browserExecutable,
    this.gitPollInterval = const Duration(seconds: 15),
    this.gitFetchInterval = const Duration(minutes: 2),
    this.gitPullRequestInterval = const Duration(minutes: 1),
  }) : _engine = engine, // ignore: prefer_initializing_formals
       _store = store, // ignore: prefer_initializing_formals
       _providers = providers, // ignore: prefer_initializing_formals
       _buddies =
           buddies ?? BuddyEngine(store: store, providers: providers),
       _ownsBuddies = buddies == null,
       _harnesses =
           harnesses ??
           HarnessService(environmentProvider: store.daemonEnvironment),
       _pushNotifier = pushNotifier ?? PushNotifier(store: store),
       _browser =
           browser ??
           BrowserService(
             headless: browserHeadless,
             executableOverride: browserExecutable,
             environmentProvider: store.daemonEnvironment,
           ),
       _ownsBrowser = browser == null,
       _authToken = authToken, // ignore: prefer_initializing_formals
       _git = git ?? GitService(),
       _pr = pr ?? PrService(),
       _mcpConnector = mcpConnector ?? connectMcpUpstream {
    _init();
  }

  /// Binds an [HttpServer] on [host]:[port] and wires it to [engine]/[store].
  static Future<SpeedDialServer> bind({
    required String host,
    required int port,
    required SessionEngine engine,
    required DaemonStore store,
    required ProviderRegistry providers,
    BuddyEngine? buddies,
    String? authToken,
    GitService? git,
    PrService? pr,
    McpUpstreamConnector? mcpConnector,
    HarnessService? harnesses,
    PushNotifier? pushNotifier,
    BrowserService? browser,
    bool browserHeadless = true,
    String? browserExecutable,
    Duration gitPollInterval = const Duration(seconds: 15),
    Duration gitFetchInterval = const Duration(minutes: 2),
    Duration gitPullRequestInterval = const Duration(minutes: 1),
  }) async {
    final server = SpeedDialServer(
      engine: engine,
      store: store,
      providers: providers,
      buddies: buddies,
      authToken: authToken,
      git: git,
      pr: pr,
      mcpConnector: mcpConnector,
      harnesses: harnesses,
      pushNotifier: pushNotifier,
      browser: browser,
      browserHeadless: browserHeadless,
      browserExecutable: browserExecutable,
      gitPollInterval: gitPollInterval,
      gitFetchInterval: gitFetchInterval,
      gitPullRequestInterval: gitPullRequestInterval,
    );
    await server._bind(host, port);
    return server;
  }

  final SessionEngine _engine;
  final DaemonStore _store;
  final ProviderRegistry _providers;
  final BuddyEngine _buddies;
  final bool _ownsBuddies;
  final HarnessService _harnesses;
  final PushNotifier _pushNotifier;
  final BrowserService _browser;
  final bool _ownsBrowser;
  final String? _authToken;
  final GitService _git;
  final PrService _pr;
  final McpUpstreamConnector _mcpConnector;
  final FsService _fs = FsService();
  final Uuid _uuid = const Uuid();
  final Map<String, _McpCredential> _mcpCredentialsBySession =
      <String, _McpCredential>{};
  final Map<String, _HttpMcpSession> _httpMcpSessions =
      <String, _HttpMcpSession>{};
  ({String command, List<String> args}) _mcpStdioLaunch =
      builtInMcpLaunchCommand();
  Directory? _mcpKernelSnapshotDir;
  McpOAuthService? _oauth;

  String _mcpSecretForSession(Session session) {
    final _McpCredential? existing = _mcpCredentialsBySession[session.id];
    if (existing != null) return existing.secret;
    final String secret = '${_uuid.v4()}${_uuid.v4()}';
    _mcpCredentialsBySession[session.id] = (
      secret: secret,
      projectId: session.projectId,
      cwd: session.cwd,
    );
    return secret;
  }

  /// How often the summary watcher recomputes session summaries, and how
  /// often it refetches a project's base branches. Injectable for tests.
  final Duration gitPollInterval;
  final Duration gitFetchInterval;
  final Duration gitPullRequestInterval;
  late final SummaryWatcher _summaryWatcher;

  HttpServer? _httpServer;
  final List<_Client> _clients = <_Client>[];
  late final StreamSubscription<
    ({String sessionId, int seq, SessionEvent event})
  >
  _eventsSub;
  late final StreamSubscription<Session> _changesSub;
  late final StreamSubscription<String> _removalsSub;
  late final StreamSubscription<SessionQueue> _queueSub;
  late final StreamSubscription<BrowserStatus> _browserStatusSub;
  bool _closed = false;

  /// Session ids whose `session.created` broadcast has been sent. The engine
  /// publishes `session.updated` during `sessions.create` (before the wire
  /// handler has broadcast `session.created`); relaying those would deliver
  /// an update for a session the client has never seen created. The relay
  /// skips ids absent from this set, the create handler adds the id right
  /// after broadcasting `session.created`, and removals drop it.
  final Set<String> _createdBroadcast = <String>{};

  /// The bound port (meaningful after [bind]).
  int get port => _httpServer?.port ?? 0;

  /// Shuts the server down: closes every client connection, cancels the
  /// engine subscriptions, and releases the [HttpServer]. Idempotent.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _summaryWatcher.close();
    await _eventsSub.cancel();
    await _changesSub.cancel();
    await _removalsSub.cancel();
    await _queueSub.cancel();
    await _browserStatusSub.cancel();
    for (final client in _clients.toList()) {
      await client.mcpProxy?.close();
      client.peer.close();
      unawaited(client.closeTransport().catchError((Object _) {}));
    }
    _clients.clear();
    final List<_HttpMcpSession> httpSessions = _httpMcpSessions.values.toList(
      growable: false,
    );
    _httpMcpSessions.clear();
    await Future.wait(httpSessions.map((session) => session.proxy.close()));
    final Directory? snapshotDir = _mcpKernelSnapshotDir;
    _mcpKernelSnapshotDir = null;
    if (snapshotDir != null) {
      try {
        await snapshotDir.delete(recursive: true);
      } on Object {
        // Best-effort temp cleanup.
      }
    }
    _oauth?.close();
    _buddies.voiceMcpFactory = (Buddy buddy) {
      final String sessionId = '$kBuddyMcpSessionPrefix${buddy.id}';
      final String cwd = p.dirname(buddy.dbPath);
      final LiveMcpProxy proxy = LiveMcpProxy(
        servers: () => _store.listEnabledMcpServersForBuddy(buddy.id),
        cwd: cwd,
        currentCwd: () => cwd,
        connector: _mcpConnector,
      );
      final BuiltInMcpServer server = BuiltInMcpServer(
        sessionId: sessionId,
        cwd: cwd,
        initialListWait: const Duration(milliseconds: 1200),
        daemonCall: (String method, Map<String, Object?> params) =>
            Future<Object?>.value(
              _dispatchInternalMcp(sessionId, proxy, method, params),
            ),
      );
      return BuddyVoiceMcpHandle(
        listTools: ({bool waitFull = false}) async {
          final Map<String, Object?>? response = await server.handle(
            <String, Object?>{
              'jsonrpc': '2.0',
              'id': 1,
              'method': 'tools/list',
              'params': const <String, Object?>{},
            },
          );
          final Object? result = response?['result'];
          if (result is Map) return result.cast<String, Object?>();
          return const <String, Object?>{'tools': <Object?>[]};
        },
        callTool: (String name, Map<String, Object?> arguments) async {
          final Map<String, Object?>? response = await server.handle(
            <String, Object?>{
              'jsonrpc': '2.0',
              'id': 1,
              'method': 'tools/call',
              'params': <String, Object?>{
                'name': name,
                'arguments': arguments,
              },
            },
          );
          final Object? err = response?['error'];
          if (err is Map) {
            return <String, Object?>{
              'isError': true,
              'content': <Object?>[
                <String, Object?>{
                  'type': 'text',
                  'text': '${err['message'] ?? err}',
                },
              ],
            };
          }
          final Object? result = response?['result'];
          if (result is Map) return result.cast<String, Object?>();
          return const <String, Object?>{};
        },
        close: proxy.close,
      );
    };
    if (_ownsBuddies) {
      await _buddies.dispose();
    }
    if (_ownsBrowser) {
      await _browser.dispose();
    }
    await _httpServer?.close(force: true);
  }

  // -------------------------------------------------------------------------
  // Startup wiring
  // -------------------------------------------------------------------------
  void _init() {
    _pushNotifier.onDevicesChanged = _broadcastPushDevicesUpdated;
    _summaryWatcher = SummaryWatcher(
      store: _store,
      git: _git,
      pr: _pr,
      hasClients: () => _clients.any((_Client client) => client.authenticated),
      pollInterval: gitPollInterval,
      fetchInterval: gitFetchInterval,
      pullRequestInterval: gitPullRequestInterval,
      onChanged: (String projectId) =>
          _broadcast('git.changed', <String, Object?>{'projectId': projectId}),
    )..start();

    // Broadcast every engine emission as a PROTOCOL.md notification. The
    // events stream carries persisted events (seq + timestamp already
    // stamped by the engine), so they are forwarded verbatim.
    _eventsSub = _engine.events.listen((tuple) {
      _broadcast('session.event', <String, Object?>{
        'sessionId': tuple.sessionId,
        'seq': tuple.seq,
        'event': tuple.event.toJson(),
      });
    });
    // Sessions persisted before this server process started never get a
    // `session.created` broadcast (clients discover them via
    // `sessions.list`), so the gate set below is seeded with everything
    // already in the store. Without this, a daemon restart would suppress
    // every `session.updated` for pre-existing sessions for the life of the
    // process, leaving connected clients with stale statuses (e.g. a session
    // stuck at `idle` while its turn runs).
    _createdBroadcast.addAll(
      _store.listSessions(includeArchived: true).map((session) => session.id),
    );
    _changesSub = _engine.sessionChanges.listen((session) {
      // Skip updates for sessions whose `session.created` has not been
      // broadcast yet: the engine emits updates while `sessions.create` is
      // still in flight, and a client must observe created before updated.
      if (!_createdBroadcast.contains(session.id)) return;
      // Full snapshots include preparationStep so reconnects and live clients agree.
      _broadcast('session.updated', <String, Object?>{
        'session': session.toJson(),
      });
    });
    _queueSub = _engine.queueChanges.listen((SessionQueue queue) {
      if (!_createdBroadcast.contains(queue.sessionId)) return;
      _broadcast('session.queue', <String, Object?>{'queue': queue.toJson()});
    });
    _removalsSub = _engine.sessionRemovals.listen((sessionId) {
      _createdBroadcast.remove(sessionId);
      _mcpCredentialsBySession.remove(sessionId);
      _browser.cancelAttentionForSession(sessionId);
      unawaited(_closeHttpMcpSessionsFor(sessionId));
      _broadcast('session.removed', <String, Object?>{'sessionId': sessionId});
    });
    _browserStatusSub = _browser.statusChanges.listen((BrowserStatus status) {
      _broadcast('browser.status', <String, Object?>{'status': status.toJson()});
    });

    _buddies
      ..uploads ??= _engine.uploads
      ..onBuddyCreated = (Buddy buddy) {
        _broadcast('buddy.created', <String, Object?>{'buddy': buddy.toJson()});
      }
      ..onBuddyUpdated = (Buddy buddy) {
        _broadcast('buddy.updated', <String, Object?>{'buddy': buddy.toJson()});
      }
      ..onBuddyRemoved = (String buddyId) {
        final String key = '$kBuddyMcpSessionPrefix$buddyId';
        _mcpCredentialsBySession.remove(key);
        unawaited(_closeHttpMcpSessionsFor(key));
        _broadcast('buddy.removed', <String, Object?>{'buddyId': buddyId});
      }
      ..onBuddyEvent =
          (String buddyId, int seq, bool visible, SessionEvent event) {
            _broadcast('buddy.event', <String, Object?>{
              'buddyId': buddyId,
              'seq': seq,
              'visible': visible,
              'event': event.toJson(),
            });
          }
      ..onBuddyMemosUpdated = (String buddyId, List<BuddyMemo> memos) {
        _broadcast('buddy.memosUpdated', <String, Object?>{
          'buddyId': buddyId,
          'memos': <Map<String, Object?>>[
            for (final BuddyMemo memo in memos) memo.toJson(),
          ],
        });
      }
      ..onBuddyWatchersUpdated = (String buddyId, List<BuddyWatcher> watchers) {
        _broadcast('buddy.watchersUpdated', <String, Object?>{
          'buddyId': buddyId,
          'watchers': <Map<String, Object?>>[
            for (final BuddyWatcher w in watchers) w.toJson(),
          ],
        });
      };

    _engine.onSessionTurnFinished =
        (
          Session session, {
          required String outcome,
          String? finalText,
          String? errorMessage,
        }) {
          final String? buddyId = session.createdByBuddyId;
          if (buddyId == null || buddyId.isEmpty) return;
          final String? projectName = _store
              .getProject(session.projectId)
              ?.name;
          _buddies.notifySubSessionFinished(
            SubSessionFinishedEvent(
              sessionId: session.id,
              projectId: session.projectId,
              projectName: projectName,
              title: session.title,
              outcome: outcome,
              finalText: finalText,
              errorMessage: errorMessage,
              finishedAt: DateTime.now().toUtc(),
            ),
            buddyId: buddyId,
          );
        };
  }

  String _mcpSecretForBuddy(Buddy buddy) {
    final String key = '$kBuddyMcpSessionPrefix${buddy.id}';
    final _McpCredential? existing = _mcpCredentialsBySession[key];
    if (existing != null) return existing.secret;
    final String secret = '${_uuid.v4()}${_uuid.v4()}';
    _mcpCredentialsBySession[key] = (
      secret: secret,
      projectId: '',
      cwd: p.dirname(buddy.dbPath),
    );
    return secret;
  }

  Future<void> _bind(String host, int port) async {
    await _browser.startProxy();
    _httpServer = await HttpServer.bind(host, port);
    final String loopbackHost =
        _httpServer!.address.type == InternetAddressType.IPv6
        ? '::1'
        : '127.0.0.1';
    final String daemonUrl = Uri(
      scheme: 'ws',
      host: loopbackHost,
      port: _httpServer!.port,
      path: '/ws',
    ).toString();
    final String mcpHttpUrl = Uri(
      scheme: 'http',
      host: loopbackHost,
      port: _httpServer!.port,
      path: kBuiltInMcpHttpPath,
    ).toString();
    _mcpStdioLaunch = builtInMcpLaunchCommand();
    void configureMcpLaunch() {
      _engine.configureBuiltInMcp(
        daemonUrl: daemonUrl,
        httpUrl: mcpHttpUrl,
        secretForSession: _mcpSecretForSession,
        command: _mcpStdioLaunch.command,
        args: _mcpStdioLaunch.args,
      );
    }

    configureMcpLaunch();
    unawaited(
      compileBuiltInMcpKernelSnapshot().then((snapshot) async {
        if (snapshot == null) return;
        if (_closed) {
          try {
            await snapshot.snapshotDir.delete(recursive: true);
          } on Object {
            // Best-effort temp cleanup.
          }
          return;
        }
        _mcpKernelSnapshotDir = snapshot.snapshotDir;
        _mcpStdioLaunch = (command: snapshot.command, args: snapshot.args);
        configureMcpLaunch();
      }),
    );
    _buddies.mcpServersForBuddy = (Buddy buddy, {bool supportsHttp = false}) {
      final String sessionId = '$kBuddyMcpSessionPrefix${buddy.id}';
      final String secret = _mcpSecretForBuddy(buddy);
      if (supportsHttp) {
        return <Map<String, Object?>>[
          <String, Object?>{
            'type': 'http',
            'name': kMcpServerName,
            'url': mcpHttpUrl,
            'headers': <Map<String, String>>[
              <String, String>{
                'name': 'Authorization',
                'value': 'Bearer $secret',
              },
              <String, String>{
                'name': kMcpSessionIdHeader,
                'value': sessionId,
              },
            ],
          },
        ];
      }
      final String cwd = p.dirname(buddy.dbPath);
      return <Map<String, Object?>>[
        <String, Object?>{
          'name': kMcpServerName,
          'command': _mcpStdioLaunch.command,
          'args': _mcpStdioLaunch.args,
          'env': <Map<String, String>>[
            <String, String>{'name': kMcpDaemonUrlEnv, 'value': daemonUrl},
            <String, String>{'name': kMcpSecretEnv, 'value': secret},
            <String, String>{'name': kMcpSessionIdEnv, 'value': sessionId},
            <String, String>{'name': kMcpSessionCwdEnv, 'value': cwd},
          ],
        },
      ];
    };
    _buddies.voiceMcpFactory = (Buddy buddy) {
      final String sessionId = '$kBuddyMcpSessionPrefix${buddy.id}';
      final String cwd = p.dirname(buddy.dbPath);
      final LiveMcpProxy proxy = LiveMcpProxy(
        servers: () => _store.listEnabledMcpServersForBuddy(buddy.id),
        cwd: cwd,
        currentCwd: () => cwd,
        connector: _mcpConnector,
      );
      final BuiltInMcpServer server = BuiltInMcpServer(
        sessionId: sessionId,
        cwd: cwd,
        initialListWait: const Duration(milliseconds: 1200),
        daemonCall: (String method, Map<String, Object?> params) =>
            Future<Object?>.value(
              _dispatchInternalMcp(sessionId, proxy, method, params),
            ),
      );
      return BuddyVoiceMcpHandle(
        listTools: ({bool waitFull = false}) async {
          final Map<String, Object?>? response = await server.handle(
            <String, Object?>{
              'jsonrpc': '2.0',
              'id': 1,
              'method': 'tools/list',
              'params': const <String, Object?>{},
            },
          );
          final Object? result = response?['result'];
          if (result is Map) return result.cast<String, Object?>();
          return const <String, Object?>{'tools': <Object?>[]};
        },
        callTool: (String name, Map<String, Object?> arguments) async {
          final Map<String, Object?>? response = await server.handle(
            <String, Object?>{
              'jsonrpc': '2.0',
              'id': 1,
              'method': 'tools/call',
              'params': <String, Object?>{
                'name': name,
                'arguments': arguments,
              },
            },
          );
          final Object? err = response?['error'];
          if (err is Map) {
            return <String, Object?>{
              'isError': true,
              'content': <Object?>[
                <String, Object?>{
                  'type': 'text',
                  'text': '${err['message'] ?? err}',
                },
              ],
            };
          }
          final Object? result = response?['result'];
          if (result is Map) return result.cast<String, Object?>();
          return const <String, Object?>{};
        },
        close: proxy.close,
      );
    };
    if (_ownsBuddies) {
      await _buddies.restore();
    }
    _oauth = McpOAuthService(
      store: _store,
      onChanged: (String serverId) {
        final McpServerProfile? server = _store.getMcpServer(serverId);
        return _reloadMcpScopes(
          projectIds: server?.projectIds ?? const <String>[],
          buddyIds: server?.buddyIds ?? const <String>[],
        );
      },
    );
    _engine.configureMcpAuth(prepare: _oauth!.refreshEnabled);
    _buddies.prepareMcpAuth = _oauth!.refreshEnabled;
    _httpServer!.listen(_handleRequest);
  }

  // -------------------------------------------------------------------------
  // Connection handling
  // -------------------------------------------------------------------------

  Future<void> _handleRequest(HttpRequest request) async {
    if (request.uri.path == kBuiltInMcpHttpPath) {
      await _handleMcpHttpRequest(request);
      return;
    }
    if (request.method == 'GET' && request.uri.path == '/oauth/callback') {
      await _oauth!.handleCallback(request);
      return;
    }
    if (request.uri.path == '/ws' &&
        WebSocketTransformer.isUpgradeRequest(request)) {
      // Cross-Site WebSocket Hijacking: a browser page on any origin can open
      // a WebSocket to the daemon (cookies are not involved, but an Origin
      // check keeps third-party pages from driving the local daemon). When an
      // Origin is present its host must be loopback; non-browser clients
      // (like our CLI) send no Origin and are always allowed.
      final origin = request.headers.value('origin');
      if (origin != null && !_isLoopbackOrigin(origin)) {
        request.response
          ..statusCode = HttpStatus.forbidden
          ..write('forbidden')
          ..close();
        return;
      }
      try {
        final socket = await WebSocketTransformer.upgrade(request);
        unawaited(
          _handleSocket(socket).catchError((Object _) {
            // Connection died before the handler wiring settled.
          }),
        );
      } on Object {
        // Handshake failed mid-upgrade: nothing left to respond to.
      }
      return;
    }
    request.response
      ..statusCode = HttpStatus.notFound
      ..write('not found')
      ..close();
  }

  Future<void> _handleSocket(WebSocket socket) async {
    final StreamController<String> frames = StreamController<String>(
      sync: true,
    );
    attachClientChannel(
      incoming: frames.stream,
      send: (String frame) {
        try {
          // Text frame per PROTOCOL.md: one JSON-RPC message per string frame.
          socket.add(frame);
        } on Object {
          // Socket is closing; the done handler reaps this client.
        }
      },
      close: () => socket.close(WebSocketStatus.normalClosure, 'daemon closing'),
      allowInternalMcp: true,
    );
    socket.listen(
      (data) {
        if (data is! String) return; // Binary frames carry no JSON-RPC.
        if (!frames.isClosed) frames.add(data);
      },
      onDone: () {
        if (!frames.isClosed) frames.close();
      },
      onError: (Object _) {
        if (!frames.isClosed) frames.close();
      },
    );
  }

  /// Attaches an external bidirectional JSON-RPC text-frame channel (for
  /// example, a Noise-encrypted stream arriving through the anonymous relay).
  ///
  /// The client starts unauthenticated whenever [authToken] is configured, and
  /// is automatically cleaned up when [incoming] closes or errors.
  void attachClientChannel({
    required Stream<String> incoming,
    required void Function(String frame) send,
    required Future<void> Function() close,
    bool allowInternalMcp = false,
  }) {
    if (_closed) {
      unawaited(close().catchError((Object _) {}));
      return;
    }
    final incomingDecoded = StreamController<Object?>(sync: true);
    final client = _Client(
      id: _uuid.v4(),
      closeTransport: close,
      allowInternalMcp: allowInternalMcp,
      peer: RpcPeer(
        incoming: incomingDecoded.stream,
        send: (Object? message) {
          try {
            send(jsonEncode(message));
          } on Object {
            // Transport is closing; onDone will reap this client.
          }
        },
      ),
      authenticated: _authToken == null,
    );
    _clients.add(client);
    for (final method in _kProtocolMethods) {
      client.peer.registerHandler(
        method,
        (params) => _dispatch(client, method, params),
      );
    }
    if (allowInternalMcp) {
      for (final method in _kInternalMcpMethods) {
        client.peer.registerHandler(
          method,
          (params) => _dispatch(client, method, params),
        );
      }
    }
    incoming.listen(
      (String data) {
        Object? decoded;
        try {
          decoded = jsonDecode(data);
        } on FormatException {
          return; // Malformed frame: ignore.
        }
        incomingDecoded.add(decoded);
      },
      onDone: () => _dropClient(client, incomingDecoded),
      onError: (Object _) => _dropClient(client, incomingDecoded),
    );
  }

  /// Whether an Origin header's host is loopback (localhost / 127.0.0.1 /
  /// ::1). Malformed or opaque origins ("null") have no host and are not
  /// loopback.
  bool _isLoopbackOrigin(String origin) {
    final Uri? uri = Uri.tryParse(origin);
    return uri != null && _isLoopbackHost(uri.host);
  }

  bool _isLoopbackHost(String host) {
    if (host.toLowerCase() == 'localhost') return true;
    return InternetAddress.tryParse(host)?.isLoopback ?? false;
  }

  void _dropClient(_Client client, StreamController<Object?> incoming) {
    _clients.remove(client);
    unawaited(_browser.unsubscribe(client.id));
    final LiveMcpProxy? proxy = client.mcpProxy;
    client.mcpProxy = null;
    if (proxy != null) unawaited(proxy.close());
    client.peer.close();
    if (!incoming.isClosed) incoming.close();
  }

  void _broadcast(String method, Map<String, Object?> params) {
    for (final client in _clients) {
      if (!client.authenticated) continue;
      client.peer.notify(method, params);
    }
  }

  // -------------------------------------------------------------------------
  // Method dispatch
  // -------------------------------------------------------------------------

  FutureOr<Object?> _dispatch(
    _Client client,
    String method,
    Map<String, Object?> params,
  ) {
    if (method == 'internal.mcpAuthenticate') {
      if (!client.allowInternalMcp) {
        throw DaemonError(kErrUnauthenticated, 'MCP bridge is loopback-only');
      }
      return _mcpAuthenticate(client, params);
    }
    if (client.mcpSessionId != null) {
      return _dispatchInternalMcp(
        client.mcpSessionId!,
        client.mcpProxy!,
        method,
        params,
      );
    }
    if (method.startsWith('internal.')) {
      throw DaemonError(kErrUnauthenticated, 'MCP authentication required');
    }
    if (!client.authenticated) {
      return switch (method) {
        'auth.authenticate' => _authenticate(client, params),
        'daemon.info' => _daemonInfo(),
        _ => throw DaemonError(kErrUnauthenticated, 'authentication required'),
      };
    }
    return switch (method) {
      'auth.authenticate' => _authenticate(client, params),
      'daemon.info' => _daemonInfo(),
      'daemon.settings' => _daemonSettings(),
      'daemon.updateSettings' => _daemonUpdateSettings(params),
      'push.register' => _pushRegister(params),
      'push.unregister' => _pushUnregister(params),
      'push.list' => _pushList(),
      'push.test' => _pushTest(params),
      'providers.list' => _providersList(),
      'harnesses.list' => _harnessesList(),
      'harnesses.update' => _harnessesUpdate(params),
      'environment.list' => _environmentList(),
      'environment.update' => _environmentUpdate(params),
      'mcp.list' => _mcpList(),
      'mcp.create' => _mcpCreate(params),
      'mcp.update' => _mcpUpdate(params),
      'mcp.delete' => _mcpDelete(params),
      'mcp.oauth.begin' => _mcpOAuthBegin(params),
      'mcp.oauth.complete' => _mcpOAuthComplete(params),
      'mcp.oauth.status' => _mcpOAuthStatus(params),
      'mcp.oauth.disconnect' => _mcpOAuthDisconnect(params),
      'attachments.read' => _attachmentsRead(params),
      'uploads.begin' => _uploadsBegin(params),
      'uploads.append' => _uploadsAppend(params),
      'uploads.cancel' => _uploadsCancel(params),
      'projects.list' => _projectsList(),
      'projects.add' => _projectsAdd(params),
      'projects.remove' => _projectsRemove(params),
      'projects.rename' => _projectsRename(params),
      'sessions.list' => _sessionsList(params),
      'sessions.findByPullRequest' => _sessionsFindByPullRequest(params),
      'sessions.search' => _sessionsSearch(params),
      'sessions.create' => _sessionsCreate(params),
      'sessions.fork' => _sessionsFork(params),
      'sessions.send' => _sessionsSend(params),
      'sessions.queue' => _sessionsQueue(params),
      'sessions.unqueue' => _sessionsUnqueue(params),
      'sessions.sendQueued' => _sessionsSendQueued(params),
      'sessions.retry' => _sessionsRetry(params),
      'sessions.commands' => _sessionsCommands(params),
      'sessions.command' => _sessionsCommand(params),
      'sessions.cancel' => _sessionsCancel(params),
      'sessions.sleep' => _sessionsSleep(params),
      'sessions.wake' => _sessionsWake(params),
      'sessions.rename' => _sessionsRename(params),
      'sessions.archive' => _sessionsArchive(params),
      'sessions.archivePreview' => _sessionsArchivePreview(),
      'sessions.clearArchive' => _sessionsClearArchive(params),
      'sessions.pin' => _sessionsPin(params),
      'sessions.acknowledgeCompletion' => _sessionsAcknowledgeCompletion(
        params,
      ),
      'sessions.delete' => _sessionsDelete(params),
      'sessions.setModel' => _sessionsSetModel(params),
      'sessions.setThinkingLevel' => _sessionsSetThinkingLevel(params),
      'sessions.history' => _sessionsHistory(params),
      'sessions.respondPermission' => _sessionsRespondPermission(params),
      'notes.list' => _notesList(params),
      'notes.create' => _notesCreate(params),
      'notes.update' => _notesUpdate(params),
      'notes.delete' => _notesDelete(params),
      'fs.list' => _fsList(params),
      'fs.read' => _fsRead(params),
      'fs.download' => _fsDownload(params),
      'fs.downloadChunk' => _fsDownloadChunk(params),
      'git.status' => _gitStatus(params),
      'git.diff' => _gitDiff(params),
      'git.branches' => _gitBranches(params),
      'git.prefetch' => _gitPrefetch(params),
      'git.checkout' => _gitCheckout(params),
      'git.createBranch' => _gitCreateBranch(params),
      'git.commit' => _gitCommit(params),
      'git.push' => _gitPush(params),
      'git.createPullRequest' => _gitCreatePullRequest(params),
      'git.mergeToBase' => _gitMergeToBase(params),
      'git.rebaseOntoBase' => _gitRebaseOntoBase(params),
      'git.sessionSummaries' => _gitSessionSummaries(params),
      'buddies.list' => _buddiesList(),
      'buddies.create' => _buddiesCreate(params),
      'buddies.update' => _buddiesUpdate(params),
      'buddies.delete' => _buddiesDelete(params),
      'buddies.history' => _buddiesHistory(params),
      'buddies.send' => _buddiesSend(params),
      'buddies.cancel' => _buddiesCancel(params),
      'buddies.markRead' => _buddiesMarkRead(params),
      'buddies.nudge' => _buddiesNudge(params),
      'buddies.probeModels' => _buddiesProbeModels(params),
      'buddies.turns' => _buddiesTurns(params),
      'buddies.memos.list' => _buddiesMemosList(params),
      'buddies.memos.upsert' => _buddiesMemosUpsert(params),
      'buddies.memos.delete' => _buddiesMemosDelete(params),
      'buddies.watchers.list' => _buddiesWatchersList(params),
      'buddies.watchers.approve' => _buddiesWatchersApprove(params),
      'buddies.watchers.setEnabled' => _buddiesWatchersSetEnabled(params),
      'buddies.watchers.delete' => _buddiesWatchersDelete(params),
      'buddies.watchers.runNow' => _buddiesWatchersRunNow(params),
      'buddies.call.start' => _buddiesCallStart(params),
      'buddies.call.toolCall' => _buddiesCallToolCall(params),
      'buddies.call.appendTranscript' => _buddiesCallAppendTranscript(params),
      'buddies.call.refreshToken' => _buddiesCallRefreshToken(params),
      'buddies.call.end' => _buddiesCallEnd(params),
      'browser.status' => _browserStatus(),
      'browser.launch' => _runBrowserRpc(() => _browserLaunch(params)),
      'browser.stop' => _runBrowserRpc(_browserStop),
      'browser.tabs.create' => _runBrowserRpc(() => _browserTabsCreate(params)),
      'browser.tabs.close' => _runBrowserRpc(() => _browserTabsClose(params)),
      'browser.tabs.activate' => _runBrowserRpc(
        () => _browserTabsActivate(params),
      ),
      'browser.navigate' => _runBrowserRpc(() => _browserNavigate(params)),
      'browser.setViewport' => _runBrowserRpc(
        () => _browserSetViewport(params),
      ),
      'browser.subscribe' => _runBrowserRpc(
        () => _browserSubscribe(client, params),
      ),
      'browser.compositor.subscribe' => _runBrowserRpc(
        () => _browserCompositorSubscribe(client, params),
      ),
      'browser.compositor.scroll' => _runBrowserRpc(
        () => _browserCompositorScroll(params),
      ),
      'browser.compositor.ack' => _browserCompositorAck(client, params),
      'browser.compositor.evict' => _browserCompositorEvict(client, params),
      'browser.unsubscribe' => _runBrowserRpc(
        () => _browserUnsubscribe(client, params),
      ),
      'browser.ackFrame' => _browserAckFrame(client, params),
      'browser.input.pointer' => _runBrowserRpc(
        () => _browserInputPointer(params),
      ),
      'browser.input.key' => _runBrowserRpc(() => _browserInputKey(params)),
      'browser.input.insertText' => _runBrowserRpc(
        () => _browserInputInsertText(params),
      ),
      'browser.input.blur' => _runBrowserRpc(() => _browserInputBlur(params)),
      'browser.dialog.handle' => _runBrowserRpc(
        () => _browserDialogHandle(params),
      ),
      'browser.fileChooser.respond' => _runBrowserRpc(
        () => _browserFileChooserRespond(params),
      ),
      'browser.select.respond' => _runBrowserRpc(
        () => _browserSelectRespond(params),
      ),
      'browser.attention.resolve' => _runBrowserRpc(
        () => _browserAttentionResolve(params),
      ),
      _ => throw DaemonError(
        _kErrInvalidParams,
        'Unknown method: $method', // Unreachable: the peer answers -32601.
      ),
    };
  }

  Future<void> _closeHttpMcpSessionsFor(String speedDialSessionId) async {
    final List<String> ids = <String>[
      for (final MapEntry<String, _HttpMcpSession> entry
          in _httpMcpSessions.entries)
        if (entry.value.speedDialSessionId == speedDialSessionId) entry.key,
    ];
    for (final String id in ids) {
      final _HttpMcpSession? session = _httpMcpSessions.remove(id);
      if (session != null) await session.proxy.close();
    }
  }

  List<StoredMcpServer> _enabledMcpServersWithBrowserEnv(
    List<StoredMcpServer> servers,
  ) {
    final String? cdpUrl = _browser.cdpProxyUrl;
    if (cdpUrl == null) return servers;
    return <StoredMcpServer>[
      for (final StoredMcpServer server in servers)
        if (server.secrets.containsKey(kBrowserCdpUrlEnv) ||
            !mcpProfileUsesSharedBrowser(
              command: server.profile.command,
              args: server.profile.args,
              url: server.profile.url,
              secretNames: server.secrets.keys,
            ))
          server
        else
          (
            profile: server.profile,
            secrets: <String, String>{
              ...server.secrets,
              kBrowserCdpUrlEnv: cdpUrl,
            },
          ),
    ];
  }

  bool _sessionHasBrowserAccess(String sessionId) {
    final String? buddyId = _buddyIdFromMcpSession(sessionId);
    final List<StoredMcpServer> servers;
    if (buddyId != null) {
      servers = _store.listEnabledMcpServersForBuddy(buddyId);
    } else {
      final String? projectId =
          _mcpCredentialsBySession[sessionId]?.projectId ??
          _store.getSession(sessionId)?.projectId;
      if (projectId == null) return false;
      servers = _store.listEnabledMcpServersFor(projectId);
    }
    return servers.any(
      (StoredMcpServer s) => mcpProfileUsesSharedBrowser(
        command: s.profile.command,
        args: s.profile.args,
        url: s.profile.url,
        secretNames: s.secrets.keys,
      ),
    );
  }

  LiveMcpProxy _newMcpProxy(String sessionId, _McpCredential credential) {
    final String? buddyId = _buddyIdFromMcpSession(sessionId);
    return LiveMcpProxy(
      servers: () => _enabledMcpServersWithBrowserEnv(
        buddyId != null
            ? _store.listEnabledMcpServersForBuddy(buddyId)
            : _store.listEnabledMcpServersFor(credential.projectId),
      ),
      cwd: credential.cwd,
      currentCwd: () => buddyId != null
          ? credential.cwd
          : (_store.getSession(sessionId)?.cwd ?? credential.cwd),
      connector: _mcpConnector,
    );
  }

  Future<void> _handleMcpHttpRequest(HttpRequest request) async {
    final InternetAddress? remote = request.connectionInfo?.remoteAddress;
    if (remote == null || !remote.isLoopback) {
      request.response
        ..statusCode = HttpStatus.forbidden
        ..write('forbidden');
      await request.response.close();
      return;
    }
    final String? origin = request.headers.value('origin');
    if (origin != null && !_isLoopbackOrigin(origin)) {
      request.response
        ..statusCode = HttpStatus.forbidden
        ..write('forbidden');
      await request.response.close();
      return;
    }
    final String? sessionId = request.headers.value(kMcpSessionIdHeader);
    final String? auth = request.headers.value(HttpHeaders.authorizationHeader);
    final String? token = auth != null && auth.startsWith('Bearer ')
        ? auth.substring(7)
        : null;
    final _McpCredential? credential = sessionId == null
        ? null
        : _mcpCredentialsBySession[sessionId];
    if (credential == null || token == null || credential.secret != token) {
      request.response
        ..statusCode = HttpStatus.unauthorized
        ..write('unauthorized');
      await request.response.close();
      return;
    }

    switch (request.method) {
      case 'DELETE':
        final String? mcpSessionId = request.headers.value('mcp-session-id');
        final _HttpMcpSession? existing = mcpSessionId == null
            ? null
            : _httpMcpSessions[mcpSessionId];
        if (existing == null || existing.speedDialSessionId != sessionId) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        _httpMcpSessions.remove(mcpSessionId);
        await existing.proxy.close();
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        return;

      case 'POST':
        await _handleMcpHttpPost(request, sessionId!, credential);
        return;

      default:
        request.response
          ..statusCode = HttpStatus.methodNotAllowed
          ..headers.set(HttpHeaders.allowHeader, 'POST, DELETE');
        await request.response.close();
        return;
    }
  }

  Future<void> _handleMcpHttpPost(
    HttpRequest request,
    String sessionId,
    _McpCredential credential,
  ) async {
    final BytesBuilder builder = BytesBuilder(copy: false);
    int totalBytes = 0;
    await for (final List<int> chunk in request) {
      totalBytes += chunk.length;
      if (totalBytes > _kMaxMcpHttpBodyBytes) {
        request.response
          ..statusCode = HttpStatus.requestEntityTooLarge
          ..write('request body too large');
        await request.response.close();
        return;
      }
      builder.add(chunk);
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(builder.takeBytes()));
    } on FormatException {
      await _writeJsonResponse(
        request.response,
        HttpStatus.badRequest,
        <String, Object?>{
          'jsonrpc': '2.0',
          'id': null,
          'error': <String, Object?>{'code': -32700, 'message': 'Parse error'},
        },
      );
      return;
    }
    if (decoded is! Map) {
      await _writeJsonResponse(
        request.response,
        HttpStatus.badRequest,
        <String, Object?>{
          'jsonrpc': '2.0',
          'id': null,
          'error': <String, Object?>{
            'code': -32600,
            'message': 'Invalid Request',
          },
        },
      );
      return;
    }

    final Map<String, Object?> message = decoded.cast<String, Object?>();
    final Object? rawMethod = message['method'];
    final String? mcpSessionHeader = request.headers.value('mcp-session-id');

    if (rawMethod == 'initialize') {
      final String mcpSessionId = _uuid.v4();
      final LiveMcpProxy proxy = _newMcpProxy(sessionId, credential);
      final BuiltInMcpServer server = BuiltInMcpServer(
        sessionId: sessionId,
        cwd: credential.cwd,
        daemonCall: (String method, Map<String, Object?> params) =>
            Future<Object?>.value(
              _dispatchInternalMcp(sessionId, proxy, method, params),
            ),
      );
      _httpMcpSessions[mcpSessionId] = _HttpMcpSession(
        mcpSessionId: mcpSessionId,
        speedDialSessionId: sessionId,
        proxy: proxy,
        server: server,
      );
      final Map<String, Object?>? response = await server.handle(message);
      if (response == null) {
        request.response
          ..statusCode = HttpStatus.accepted
          ..headers.set('Mcp-Session-Id', mcpSessionId);
        await request.response.close();
        return;
      }
      request.response.headers.set('Mcp-Session-Id', mcpSessionId);
      await _writeJsonResponse(request.response, HttpStatus.ok, response);
      return;
    }

    if (mcpSessionHeader != null) {
      final _HttpMcpSession? httpSession = _httpMcpSessions[mcpSessionHeader];
      if (httpSession == null || httpSession.speedDialSessionId != sessionId) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      final Map<String, Object?>? response = await httpSession.server.handle(
        message,
      );
      if (response == null) {
        request.response.statusCode = HttpStatus.accepted;
        await request.response.close();
        return;
      }
      await _writeJsonResponse(request.response, HttpStatus.ok, response);
      return;
    }

    // Pre-initialization probe without Mcp-Session-Id (for example `ping` or
    // Antigravity's `server/discover` probe before falling back to initialize).
    if (!message.containsKey('id')) {
      request.response.statusCode = HttpStatus.accepted;
      await request.response.close();
      return;
    }
    if (rawMethod == 'ping') {
      await _writeJsonResponse(
        request.response,
        HttpStatus.ok,
        <String, Object?>{
          'jsonrpc': '2.0',
          'id': message['id'],
          'result': const <String, Object?>{},
        },
      );
      return;
    }
    if (rawMethod == 'tools/list' || rawMethod == 'tools/call') {
      await _writeJsonResponse(
        request.response,
        HttpStatus.badRequest,
        <String, Object?>{
          'jsonrpc': '2.0',
          'id': message['id'],
          'error': <String, Object?>{
            'code': -32600,
            'message': 'Missing Mcp-Session-Id header',
          },
        },
      );
      return;
    }
    await _writeJsonResponse(
      request.response,
      HttpStatus.ok,
      <String, Object?>{
        'jsonrpc': '2.0',
        'id': message['id'],
        'error': <String, Object?>{
          'code': -32601,
          'message': 'Method not found',
        },
      },
    );
  }

  Future<void> _writeJsonResponse(
    HttpResponse response,
    int statusCode,
    Map<String, Object?> body,
  ) async {
    final List<int> bytes = utf8.encode(jsonEncode(body));
    response
      ..statusCode = statusCode
      ..headers.contentType = ContentType.json
      ..headers.contentLength = bytes.length
      ..add(bytes);
    await response.close();
  }

  FutureOr<Object?> _dispatchInternalMcp(
    String sessionId,
    LiveMcpProxy proxy,
    String method,
    Map<String, Object?> params,
  ) {
    return switch (method) {
      'internal.mcpListTools' => _mcpListTools(sessionId, proxy, params),
      'internal.mcpCallTool' => _mcpCallTool(sessionId, proxy, params),
      'internal.mcpSearchProjects' => _mcpSearchProjects(params),
      'internal.mcpSearchSessions' => _mcpSearchSessions(sessionId, params),
      'internal.mcpReadSessionTranscript' => _mcpReadSessionTranscript(params),
      'internal.mcpArchiveSession' => _mcpArchiveSession(sessionId, params),
      'internal.mcpSetSessionSummary' => _mcpSetSessionSummary(
        sessionId,
        params,
      ),
      'internal.mcpNewWorktree' => _mcpNewWorktree(sessionId, params),
      'internal.mcpStartSession' => _mcpStartSession(sessionId, params),
      'internal.mcpSendSessionMessage' => _mcpSendSessionMessage(
        sessionId,
        params,
      ),
      'internal.mcpSessionContext' => _mcpSessionContext(sessionId),
      'internal.mcpDisplayImage' => _mcpDisplayImage(sessionId, params),
      'internal.mcpShowExplainer' => _mcpShowExplainer(sessionId, params),
      'internal.mcpBrowserStatus' => _mcpBrowserStatus(sessionId),
      'internal.mcpBrowserOpenTab' => _mcpBrowserOpenTab(sessionId, params),
      'internal.mcpBrowserRequestAttention' => _mcpBrowserRequestAttention(
        sessionId,
        params,
      ),
      'internal.mcpBrowserReleaseAttention' => _mcpBrowserReleaseAttention(
        sessionId,
        params,
      ),
      _ => throw DaemonError(
        kErrUnauthenticated,
        'MCP bridge connections may only call internal MCP methods',
      ),
    };
  }

  Object? _mcpAuthenticate(_Client client, Map<String, Object?> params) {
    final String secret = _requiredString(params, 'secret');
    final String sessionId = _requiredString(params, 'sessionId');
    final _McpCredential? credential = _mcpCredentialsBySession[sessionId];
    if (credential == null || credential.secret != secret) {
      throw DaemonError(kErrUnauthenticated, 'invalid MCP credentials');
    }
    final LiveMcpProxy? previous = client.mcpProxy;
    if (previous != null) unawaited(previous.close());
    client.authenticated = false;
    client.mcpSessionId = sessionId;
    client.mcpProxy = _newMcpProxy(sessionId, credential);
    return <String, Object?>{'ok': true};
  }

  String? _buddyIdFromMcpSession(String sessionId) =>
      sessionId.startsWith(kBuddyMcpSessionPrefix)
          ? sessionId.substring(kBuddyMcpSessionPrefix.length)
          : null;

  Future<String> _mcpWorkingDirectory(String sessionId) async {
    final String? buddyId = _buddyIdFromMcpSession(sessionId);
    if (buddyId != null) {
      return _buddies.workspaceDirectory(buddyId);
    }
    return _engine.sessionWorkingDirectory(sessionId);
  }

  Future<Object?> _mcpListTools(
    String sessionId,
    LiveMcpProxy proxy,
    Map<String, Object?> params,
  ) async {
    await _mcpWorkingDirectory(sessionId);
    final Object? rawWaitBudgetMs = params['waitBudgetMs'];
    final Duration? waitBudget = switch (rawWaitBudgetMs) {
      final int ms when ms > 0 => Duration(milliseconds: ms),
      null => null,
      _ => throw DaemonError(
        _kErrInvalidParams,
        'waitBudgetMs must be a positive integer',
      ),
    };
    final McpProxyListResult result = await proxy.listTools(
      waitBudget: waitBudget,
    );
    return <String, Object?>{
      'tools': result.tools,
      'warnings': result.warnings,
      'browserEnabled': _sessionHasBrowserAccess(sessionId),
    };
  }

  Future<Object?> _mcpCallTool(
    String sessionId,
    LiveMcpProxy proxy,
    Map<String, Object?> params,
  ) async {
    final String name = _requiredString(params, 'name');
    final Map<String, Object?> arguments = switch (params['arguments']) {
      null => const <String, Object?>{},
      final Map value => value.cast<String, Object?>(),
      _ => throw DaemonError(_kErrInvalidParams, 'arguments must be an object'),
    };
    await _mcpWorkingDirectory(sessionId);
    return proxy.callTool(name, arguments);
  }

  Object? _mcpSearchProjects(Map<String, Object?> params) {
    final String query = (params['query'] as String? ?? '').toLowerCase();
    final List<Project> projects = _store
        .listProjects()
        .where((Project project) {
          return query.isEmpty ||
              project.name.toLowerCase().contains(query) ||
              project.path.toLowerCase().contains(query);
        })
        .toList(growable: false);
    return <String, Object?>{
      'projects': projects
          .map((Project project) => project.toJson())
          .toList(growable: false),
    };
  }

  Object? _mcpSearchSessions(String sessionId, Map<String, Object?> params) {
    final Object? rawLimit = params['limit'];
    final int limit = rawLimit is int ? rawLimit : 20;
    if (limit < 1 || limit > 100) {
      throw DaemonError(_kErrInvalidParams, 'limit must be between 1 and 100');
    }
    final Object? rawProjectId = params['projectId'];
    if (rawProjectId != null && rawProjectId is! String) {
      throw DaemonError(_kErrInvalidParams, 'projectId must be a string');
    }
    final Object? rawQuery = params['query'];
    if (rawQuery != null && rawQuery is! String) {
      throw DaemonError(_kErrInvalidParams, 'query must be a string');
    }
    final Object? rawIncludeArchived = params['includeArchived'];
    if (rawIncludeArchived != null && rawIncludeArchived is! bool) {
      throw DaemonError(
        _kErrInvalidParams,
        'includeArchived must be a boolean',
      );
    }
    return <String, Object?>{
      'sessions': _store.searchSessions(
        query: rawQuery as String? ?? '',
        excludeSessionId: sessionId,
        projectId: rawProjectId as String?,
        includeArchived: rawIncludeArchived as bool? ?? false,
        limit: limit,
      ),
    };
  }

  Object? _mcpReadSessionTranscript(Map<String, Object?> params) {
    final String sessionId = _requiredString(params, 'sessionId');
    final Session? session = _store.getSession(sessionId);
    if (session == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    final Object? rawLimit = params['limit'];
    final int limit = rawLimit is int ? rawLimit : 50;
    if (limit < 1 || limit > 200) {
      throw DaemonError(_kErrInvalidParams, 'limit must be between 1 and 200');
    }
    final Object? rawBeforeSeq = params['beforeSeq'];
    if (rawBeforeSeq != null && (rawBeforeSeq is! int || rawBeforeSeq < 1)) {
      throw DaemonError(
        _kErrInvalidParams,
        'beforeSeq must be a positive integer',
      );
    }
    final page = _store.listTranscriptEvents(
      sessionId,
      limit: limit,
      beforeSeq: rawBeforeSeq as int?,
    );
    return <String, Object?>{
      'session': <String, Object?>{
        'id': session.id,
        'projectId': session.projectId,
        'providerId': session.providerId,
        'title': session.title,
        'status': session.status.wire,
        'archived': session.archived,
        'updatedAt': session.updatedAt.toIso8601String(),
      },
      'events': page.events
          .map((SessionEvent event) => event.toJson())
          .toList(growable: false),
      'hasMore': page.hasMore,
      'nextBeforeSeq': page.hasMore && page.events.isNotEmpty
          ? page.events.first.seq
          : null,
    };
  }

  Future<Object?> _mcpArchiveSession(
    String callerSessionId,
    Map<String, Object?> params,
  ) async {
    final String sessionId = _requiredString(params, 'sessionId');
    final Object? rawArchived = params['archived'];
    if (rawArchived is! bool) {
      throw DaemonError(_kErrInvalidParams, 'archived must be a boolean');
    }
    if (sessionId == callerSessionId) {
      throw DaemonError(
        _kErrInvalidParams,
        'The current session cannot change its own archive state',
      );
    }
    final Session? existing = _store.getSession(sessionId);
    if (existing == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    final Session session = existing.archived == rawArchived
        ? existing
        : await _engine.archive(sessionId, rawArchived);
    return <String, Object?>{'session': session.toJson()};
  }

  Future<Object?> _mcpSetSessionSummary(
    String sessionId,
    Map<String, Object?> params,
  ) async {
    final String summary = _requiredString(params, 'summary').trim();
    if (summary.isEmpty) {
      throw DaemonError(_kErrInvalidParams, 'summary must be non-empty');
    }
    final Session session = await _engine.rename(sessionId, summary);
    return <String, Object?>{'session': session.toJson()};
  }

  Future<Object?> _mcpSessionContext(String sessionId) async =>
      <String, Object?>{'cwd': await _mcpWorkingDirectory(sessionId)};

  Future<Object?> _mcpNewWorktree(
    String sessionId,
    Map<String, Object?> params,
  ) async {
    final Session session = await _engine.newWorktree(
      sessionId,
      _requiredString(params, 'name'),
    );
    return <String, Object?>{
      'session': session.toJson(),
      'instructions':
          'Use ${session.cwd} as the working directory for all '
          'subsequent commands and file edits. Use absolute paths or an explicit '
          'workdir/cd; this tool cannot change your running harness process cwd. '
          'Existing uncommitted changes remain in the previous directory.',
    };
  }

  Future<Object?> _mcpStartSession(
    String callerSessionId,
    Map<String, Object?> params,
  ) async {
    final String? buddyId = _buddyIdFromMcpSession(callerSessionId);
    if (buddyId == null) {
      throw DaemonError(
        kErrUnauthenticated,
        'start_session is only available to Buddy sessions',
      );
    }
    final String projectId = _requiredString(params, 'projectId');
    final String prompt = _requiredString(params, 'prompt').trim();
    if (prompt.isEmpty) {
      throw DaemonError(_kErrInvalidParams, 'prompt must be non-empty');
    }
    final String? title = params['title'] as String?;
    final String? baseBranch = params['baseBranch'] as String?;
    final setup = _buddies.resolveSubSessionSetup(
      buddyId,
      providerId: params['providerId'] as String?,
      model: params['model'] as String?,
      thinkingLevel: params['thinkingLevel'] as String?,
    );
    final Session session = await _engine.createSession(
      projectId: projectId,
      providerId: setup.providerId,
      model: setup.model,
      title: title,
      baseBranch: baseBranch,
      yolo: true,
      prepareInBackground: false,
      createdByBuddyId: buddyId,
      createdByBuddyName: setup.buddyName,
    );
    _createdBroadcast.add(session.id);
    _broadcast('session.created', <String, Object?>{'session': session.toJson()});
    if (setup.thinkingLevel != null && setup.thinkingLevel!.isNotEmpty) {
      try {
        await _engine.setThinkingLevel(session.id, setup.thinkingLevel!);
      } on Object {
        // Keep provider default if thinking level is unsupported for the model.
      }
    }
    await _engine.sendMessage(session.id, prompt);
    final Session latest = _store.getSession(session.id) ?? session;
    return <String, Object?>{
      'sessionId': latest.id,
      'projectId': latest.projectId,
      'title': latest.title,
      'providerId': latest.providerId,
      'model': latest.model,
      'status': latest.status.wire,
    };
  }

  Future<Object?> _mcpSendSessionMessage(
    String callerSessionId,
    Map<String, Object?> params,
  ) async {
    final String? buddyId = _buddyIdFromMcpSession(callerSessionId);
    if (buddyId == null) {
      throw DaemonError(
        kErrUnauthenticated,
        'send_session_message is only available to Buddy sessions',
      );
    }
    final String sessionId = _requiredString(params, 'sessionId');
    final String text = _requiredString(params, 'text').trim();
    if (text.isEmpty) {
      throw DaemonError(_kErrInvalidParams, 'text must be non-empty');
    }
    await _engine.sendMessage(sessionId, text, queue: true);
    return <String, Object?>{'ok': true, 'sessionId': sessionId};
  }

  Future<Object?> _mcpDisplayImage(
    String sessionId,
    Map<String, Object?> params,
  ) async {
    final String name = _requiredString(params, 'name');
    final String mimeType = _requiredString(params, 'mimeType');
    final String data = _requiredString(params, 'data');
    if (!isImageMimeType(mimeType)) {
      throw DaemonError(_kErrInvalidParams, 'mimeType must be image/*');
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      throw DaemonError(_kErrInvalidParams, 'data must be valid base64');
    }
    if (bytes.length > kMaxAttachmentBytes) {
      throw DaemonError(
        _kErrInvalidParams,
        'image exceeds $kMaxAttachmentBytes decoded bytes',
      );
    }
    final String? buddyId = _buddyIdFromMcpSession(sessionId);
    if (buddyId != null) {
      await _buddies.displayImage(
        buddyId,
        name: name,
        mimeType: mimeType,
        data: data,
      );
    } else {
      await _engine.displayImage(
        sessionId,
        name: name,
        mimeType: mimeType,
        data: data,
      );
    }
    return <String, Object?>{'ok': true};
  }

  Future<Object?> _mcpShowExplainer(
    String sessionId,
    Map<String, Object?> params,
  ) async {
    final Object? raw = params['explainer'];
    if (raw is! Map) {
      throw DaemonError(_kErrInvalidParams, 'explainer must be an object');
    }
    final ExplainerDocument document;
    try {
      document = ExplainerDocument.parse(
        ExplainerSpec.fromJson(raw.cast<String, Object?>()),
      );
    } on FormatException catch (error) {
      throw DaemonError(_kErrInvalidParams, error.message);
    } on ExplainerException catch (error) {
      throw DaemonError(_kErrInvalidParams, error.toString());
    }
    final String? buddyId = _buddyIdFromMcpSession(sessionId);
    if (buddyId != null) {
      await _buddies.showExplainer(buddyId, document.spec);
    } else {
      await _engine.showExplainer(sessionId, document.spec);
    }
    return <String, Object?>{'ok': true};
  }

  // -------------------------------------------------------------------------
  // daemon.* / providers.* / auth
  // -------------------------------------------------------------------------

  Future<Object?> _authenticate(
    _Client client,
    Map<String, Object?> params,
  ) async {
    if (!client.authenticated && params['token'] != _authToken) {
      throw DaemonError(kErrUnauthenticated, 'invalid token');
    }
    client.authenticated = true;
    return <String, Object?>{'ok': true, 'daemon': await _daemonInfo()};
  }

  Future<Map<String, Object?>> _daemonInfo() async => DaemonInfo(
    version: kDaemonVersion,
    protocolVersion: _kProtocolVersion,
    authRequired: _authToken != null,
    providers: await _providers.list(),
    voiceAvailable: _buddies.isVoiceAvailable,
  ).toJson();

  Object? _daemonSettings() => <String, Object?>{
    'settings': DaemonSettings(
      autoSleepMinutes: _engine.autoSleepMinutes,
      mobilePushEnabled: _store.getMobilePushEnabled(),
    ).toJson(),
  };

  Object? _daemonUpdateSettings(Map<String, Object?> params) {
    final Object? rawMinutes = params['autoSleepMinutes'];
    if (params.containsKey('autoSleepMinutes')) {
      if (rawMinutes is! int ||
          rawMinutes < 0 ||
          Duration(minutes: rawMinutes).inMinutes != rawMinutes) {
        throw DaemonError(
          _kErrInvalidParams,
          'autoSleepMinutes must be a non-negative whole number of minutes',
        );
      }
      _store.setAutoSleepMinutes(rawMinutes);
      _engine.setAutoSleepMinutes(rawMinutes);
    }
    if (params.containsKey('mobilePushEnabled')) {
      final Object? rawPush = params['mobilePushEnabled'];
      if (rawPush is! bool) {
        throw DaemonError(
          _kErrInvalidParams,
          'mobilePushEnabled must be a boolean',
        );
      }
      _store.setMobilePushEnabled(rawPush);
    }
    final DaemonSettings settings = DaemonSettings(
      autoSleepMinutes: _engine.autoSleepMinutes,
      mobilePushEnabled: _store.getMobilePushEnabled(),
    );
    _broadcast('daemon.settingsUpdated', <String, Object?>{
      'settings': settings.toJson(),
    });
    return <String, Object?>{'settings': settings.toJson()};
  }

  static final RegExp _pushDeviceIdRe = RegExp(r'^[A-Za-z0-9._-]{1,128}$');
  static final RegExp _whitespaceRe = RegExp(r'\s');

  void _broadcastPushDevicesUpdated(List<PushDevice> devices) {
    _broadcast('push.devicesUpdated', <String, Object?>{
      'devices': devices
          .map((PushDevice device) => device.toJson())
          .toList(growable: false),
    });
  }

  Object? _pushRegister(Map<String, Object?> params) {
    final String deviceId = _requiredString(params, 'deviceId').trim();
    if (!_pushDeviceIdRe.hasMatch(deviceId)) {
      throw DaemonError(
        _kErrInvalidParams,
        'deviceId must be 1–128 characters matching [A-Za-z0-9._-]',
      );
    }
    final String rawPlatform = _requiredString(params, 'platform').trim();
    final PushPlatform platform;
    try {
      platform = PushPlatform.parse(rawPlatform);
    } on FormatException catch (error) {
      throw DaemonError(_kErrInvalidParams, error.message);
    }
    final String token = _requiredString(params, 'token').trim();
    if (token.isEmpty || token.length > 4096 || _whitespaceRe.hasMatch(token)) {
      throw DaemonError(
        _kErrInvalidParams,
        'token must be 1–4096 non-whitespace characters',
      );
    }
    final Object? rawName = params['name'];
    if (rawName != null && rawName is! String) {
      throw DaemonError(_kErrInvalidParams, 'name must be a string');
    }
    final String? trimmedName = (rawName as String?)?.trim();
    if (trimmedName != null && trimmedName.length > 128) {
      throw DaemonError(
        _kErrInvalidParams,
        'name must be at most 128 characters',
      );
    }
    final PushDevice device = _store.upsertPushDevice(
      id: deviceId,
      platform: platform,
      token: token,
      name: trimmedName,
    );
    _broadcastPushDevicesUpdated(_store.listPushDevices());
    return <String, Object?>{'device': device.toJson()};
  }

  Object? _pushUnregister(Map<String, Object?> params) {
    final String deviceId = _requiredString(params, 'deviceId').trim();
    if (deviceId.isEmpty) {
      throw DaemonError(_kErrInvalidParams, 'deviceId must be non-empty');
    }
    if (_store.removePushDevice(deviceId)) {
      _broadcastPushDevicesUpdated(_store.listPushDevices());
    }
    return <String, Object?>{'ok': true};
  }

  Object? _pushList() => <String, Object?>{
    'devices': _store
        .listPushDevices()
        .map((PushDevice device) => device.toJson())
        .toList(growable: false),
  };

  Future<Object?> _pushTest(Map<String, Object?> params) async {
    final Object? rawDeviceId = params['deviceId'];
    if (rawDeviceId != null && rawDeviceId is! String) {
      throw DaemonError(_kErrInvalidParams, 'deviceId must be a string');
    }
    final String? deviceId = (rawDeviceId as String?)?.trim();
    final PushTestResult result = await _pushNotifier.sendTest(
      deviceId: deviceId == null || deviceId.isEmpty ? null : deviceId,
    );
    return result.toJson();
  }

  Future<Object?> _providersList() async => <String, Object?>{
    'providers': (await _providers.list())
        .map((info) => info.toJson())
        .toList(growable: false),
  };

  Future<Object?> _harnessesList() async => <String, Object?>{
    'harnesses': (await _harnesses.list())
        .map((HarnessInfo harness) => harness.toJson())
        .toList(growable: false),
  };

  Future<Object?> _harnessesUpdate(Map<String, Object?> params) async =>
      <String, Object?>{
        'harness': (await _harnesses.update(_requiredString(params, 'id')))
            .toJson(),
      };

  Object? _environmentList() => <String, Object?>{
    'names': _store.daemonEnvironmentNames(),
  };

  Future<Object?> _environmentUpdate(Map<String, Object?> params) async {
    final Map<String, String> set = _environmentSetParam(params);
    final List<String> remove = _stringListParam(params, 'remove');
    for (final String name in remove) {
      _validateEnvironmentName(name);
    }
    _store.updateDaemonEnvironment(set: set, remove: remove);
    _providers.environmentChanged();
    await _engine.reloadEnvironment();
    return _environmentList();
  }

  Map<String, String> _environmentSetParam(Map<String, Object?> params) {
    final Object? raw = params['set'];
    if (raw == null) return const <String, String>{};
    if (raw is! Map) {
      throw DaemonError(_kErrInvalidParams, 'set must be an object');
    }
    final Map<String, String> environment = <String, String>{};
    for (final MapEntry<Object?, Object?> entry in raw.entries) {
      if (entry.key is! String || entry.value is! String) {
        throw DaemonError(
          _kErrInvalidParams,
          'environment names and values must be strings',
        );
      }
      final String name = entry.key! as String;
      final String value = entry.value! as String;
      _validateEnvironmentName(name);
      if (value.contains('\u0000')) {
        throw DaemonError(
          _kErrInvalidParams,
          'environment values must not contain NUL',
        );
      }
      environment[name] = value;
    }
    return environment;
  }

  void _validateEnvironmentName(String name) {
    if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(name)) {
      throw DaemonError(
        _kErrInvalidParams,
        'environment names must match [A-Za-z_][A-Za-z0-9_]*',
      );
    }
  }
  // -------------------------------------------------------------------------
  // mcp.*
  // -------------------------------------------------------------------------

  Object? _mcpList() => <String, Object?>{
    'servers': _store
        .listMcpServers()
        .map((McpServerProfile profile) => profile.toJson())
        .toList(growable: false),
  };

  Future<Object?> _mcpCreate(Map<String, Object?> params) async {
    final DateTime now = DateTime.now().toUtc();
    final McpServerProfile profile = _mcpProfileFromParams(
      params,
      id: _uuid.v4(),
      projectIds: _mcpProjectIdsFromParams(params),
      buddyIds: _mcpBuddyIdsFromParams(params),
      createdAt: now,
      updatedAt: now,
    );
    _validateMcpOAuthParams(profile, params);
    _store.insertMcpServer(profile, _mcpSecretsParam(params));
    _configureMcpOAuth(profile, params, reset: true);
    await _reloadMcpScopes(
      projectIds: profile.projectIds,
      buddyIds: profile.buddyIds,
    );
    return <String, Object?>{
      'server': _store.getMcpServer(profile.id)!.toJson(),
    };
  }

  Future<Object?> _mcpUpdate(Map<String, Object?> params) async {
    final String id = _requiredString(params, 'id');
    final McpServerProfile? existing = _store.getMcpServer(id);
    if (existing == null) {
      throw DaemonError(kErrNotFound, 'Unknown MCP server: $id');
    }
    // Old clients echo the first project when toggling or editing a profile.
    // Preserve the full selection unless they actually choose a different scope.
    final bool legacyScopeUnchanged =
        !params.containsKey('projectIds') &&
        params['projectId'] == existing.projectId;
    final List<String> projectIds =
        legacyScopeUnchanged ||
            (!params.containsKey('projectIds') &&
                !params.containsKey('projectId'))
        ? existing.projectIds
        : _mcpProjectIdsFromParams(params);
    final List<String> buddyIds = params.containsKey('buddyIds')
        ? _mcpBuddyIdsFromParams(params)
        : existing.buddyIds;
    final McpServerProfile profile = _mcpProfileFromParams(
      params,
      id: id,
      projectIds: projectIds,
      buddyIds: buddyIds,
      createdAt: existing.createdAt,
      updatedAt: DateTime.now().toUtc(),
    );
    _validateMcpOAuthParams(
      profile,
      params,
      existingClientId: existing.oauthClientId,
    );
    final Object? rawClientId = params['oauthClientId'];
    final String? requestedClientId = switch (rawClientId) {
      final String value when value.trim().isNotEmpty => value.trim(),
      final String _ => null,
      _ => existing.oauthClientId,
    };
    final Object? rawClientSecret = params['oauthClientSecret'];
    final bool clientSecretChanged =
        rawClientSecret is String && rawClientSecret.isNotEmpty;
    final bool resetOAuth =
        existing.authType != profile.authType ||
        existing.url != profile.url ||
        requestedClientId != existing.oauthClientId ||
        clientSecretChanged;
    _store.updateMcpServer(
      profile,
      setSecrets: _mcpSecretsParam(params),
      removeSecretNames: _stringListParam(params, 'removeSecretNames'),
    );
    _configureMcpOAuth(profile, params, reset: resetOAuth);
    await _reloadMcpServersAfterScopeChange(
      previousProjects: existing.projectIds,
      currentProjects: profile.projectIds,
      previousBuddies: existing.buddyIds,
      currentBuddies: profile.buddyIds,
    );
    return <String, Object?>{'server': _store.getMcpServer(id)!.toJson()};
  }

  Future<void> _reloadMcpScopes({
    List<String> projectIds = const <String>[],
    List<String> buddyIds = const <String>[],
  }) async {
    if (projectIds.isEmpty && buddyIds.isEmpty) {
      await _engine.reloadMcpServers();
      await _buddies.reloadMcpServers();
      return;
    }
    for (final String projectId in projectIds.toSet()) {
      await _engine.reloadMcpServers(projectId: projectId);
    }
    for (final String buddyId in buddyIds.toSet()) {
      await _buddies.reloadMcpServers(buddyId: buddyId);
    }
  }

  Future<void> _reloadMcpServersAfterScopeChange({
    required List<String> previousProjects,
    required List<String> currentProjects,
    required List<String> previousBuddies,
    required List<String> currentBuddies,
  }) {
    final bool wasGlobal = previousProjects.isEmpty && previousBuddies.isEmpty;
    final bool isGlobal = currentProjects.isEmpty && currentBuddies.isEmpty;
    if (wasGlobal || isGlobal) {
      return _reloadMcpScopes();
    }
    return _reloadMcpScopes(
      projectIds: <String>[...previousProjects, ...currentProjects],
      buddyIds: <String>[...previousBuddies, ...currentBuddies],
    );
  }

  Future<Object?> _mcpDelete(Map<String, Object?> params) async {
    final String id = _requiredString(params, 'id');
    final McpServerProfile? existing = _store.getMcpServer(id);
    if (existing == null || !_store.deleteMcpServer(id)) {
      throw DaemonError(kErrNotFound, 'Unknown MCP server: $id');
    }
    await _reloadMcpScopes(
      projectIds: existing.projectIds,
      buddyIds: existing.buddyIds,
    );
    return const <String, Object?>{'ok': true};
  }

  Future<Object?> _mcpOAuthBegin(Map<String, Object?> params) async {
    final String id = _requiredString(params, 'id');
    final String rawRedirectUri = _requiredString(params, 'redirectUri');
    final Uri? redirectUri = Uri.tryParse(rawRedirectUri);
    if (redirectUri == null ||
        !redirectUri.hasAuthority ||
        redirectUri.hasFragment ||
        redirectUri.path != '/oauth/callback' ||
        (redirectUri.scheme != 'https' &&
            !(redirectUri.scheme == 'http' &&
                _isLoopbackHost(redirectUri.host)))) {
      throw DaemonError(
        _kErrInvalidParams,
        'redirectUri must be HTTPS or loopback HTTP at /oauth/callback',
      );
    }
    final McpOAuthFlow flow = await _oauth!.begin(id, redirectUri);
    return <String, Object?>{'flow': flow.toJson()};
  }

  Future<Object?> _mcpOAuthComplete(Map<String, Object?> params) async {
    final String id = _requiredString(params, 'id');
    final String flowId = _requiredString(params, 'flowId');
    final String rawCallbackUri = _requiredString(params, 'callbackUri');
    final Uri? callbackUri = Uri.tryParse(rawCallbackUri);
    if (callbackUri == null ||
        !callbackUri.hasAuthority ||
        callbackUri.hasFragment ||
        callbackUri.path != '/oauth/callback' ||
        (callbackUri.scheme != 'https' &&
            !(callbackUri.scheme == 'http' &&
                _isLoopbackHost(callbackUri.host)))) {
      throw DaemonError(
        _kErrInvalidParams,
        'callbackUri must be HTTPS or loopback HTTP at /oauth/callback',
      );
    }
    await _oauth!.complete(id, flowId, callbackUri);
    return <String, Object?>{'server': _store.getMcpServer(id)!.toJson()};
  }

  Object? _mcpOAuthStatus(Map<String, Object?> params) {
    final String id = _requiredString(params, 'id');
    final String flowId = _requiredString(params, 'flowId');
    final McpServerProfile? profile = _store.getMcpServer(id);
    if (profile == null) {
      throw DaemonError(kErrNotFound, 'Unknown MCP server: $id');
    }
    final Map<String, Object?> json = profile.toJson();
    if (_oauth!.isAuthorizing(id, flowId)) {
      json['oauthStatus'] = McpOAuthStatus.authorizing.wire;
      json.remove('oauthError');
    }
    return <String, Object?>{'server': json};
  }

  Future<Object?> _mcpOAuthDisconnect(Map<String, Object?> params) async {
    final String id = _requiredString(params, 'id');
    await _oauth!.disconnect(id);
    return <String, Object?>{'server': _store.getMcpServer(id)!.toJson()};
  }

  void _validateMcpOAuthParams(
    McpServerProfile profile,
    Map<String, Object?> params, {
    String? existingClientId,
  }) {
    final Object? rawClientId = params['oauthClientId'];
    final Object? rawClientSecret = params['oauthClientSecret'];
    if (rawClientId != null && rawClientId is! String) {
      throw DaemonError(_kErrInvalidParams, 'oauthClientId must be a string');
    }
    if (rawClientSecret != null && rawClientSecret is! String) {
      throw DaemonError(
        _kErrInvalidParams,
        'oauthClientSecret must be a string',
      );
    }
    final String? clientId = switch (rawClientId) {
      final String value when value.trim().isNotEmpty => value.trim(),
      final String _ => null,
      _ => existingClientId,
    };
    if (profile.authType.isOAuth &&
        rawClientSecret is String &&
        rawClientSecret.isNotEmpty &&
        clientId == null) {
      throw DaemonError(
        _kErrInvalidParams,
        'oauthClientSecret requires oauthClientId',
      );
    }
  }

  void _configureMcpOAuth(
    McpServerProfile profile,
    Map<String, Object?> params, {
    required bool reset,
  }) {
    final StoredMcpOAuth? existing = _store.getMcpOAuth(profile.id);
    final Object? rawClientId = params['oauthClientId'];
    final Object? rawClientSecret = params['oauthClientSecret'];
    if (rawClientId != null && rawClientId is! String) {
      throw DaemonError(_kErrInvalidParams, 'oauthClientId must be a string');
    }
    if (rawClientSecret != null && rawClientSecret is! String) {
      throw DaemonError(
        _kErrInvalidParams,
        'oauthClientSecret must be a string',
      );
    }
    final String? clientId = switch (rawClientId) {
      final String value when value.trim().isNotEmpty => value.trim(),
      _ => reset ? null : existing?.clientId,
    };
    if (profile.authType.isOAuth &&
        rawClientSecret is String &&
        rawClientSecret.isNotEmpty &&
        clientId == null) {
      throw DaemonError(
        _kErrInvalidParams,
        'oauthClientSecret requires oauthClientId',
      );
    }

    if (reset) _store.resetMcpOAuth(profile.id);
    if (!profile.authType.isOAuth) return;
    if (clientId == null) {
      _store.setMcpOAuthStatus(profile.id, McpOAuthStatus.notConnected);
      return;
    }
    _store.setMcpOAuthClient(
      profile.id,
      clientId: clientId,
      clientSecret: rawClientSecret is String && rawClientSecret.isNotEmpty
          ? rawClientSecret
          : reset
          ? null
          : existing?.clientSecret,
      tokenEndpointAuthMethod: reset ? null : existing?.tokenEndpointAuthMethod,
      redirectUri: reset ? null : existing?.redirectUri,
    );
    if (reset) {
      _store.setMcpOAuthStatus(profile.id, McpOAuthStatus.notConnected);
    }
  }

  McpServerProfile _mcpProfileFromParams(
    Map<String, Object?> params, {
    required String id,
    required List<String> projectIds,
    required List<String> buddyIds,
    required DateTime createdAt,
    required DateTime updatedAt,
  }) {
    final String name = _requiredString(params, 'name').trim();
    if (name.isEmpty) {
      throw DaemonError(_kErrInvalidParams, 'name must not be empty');
    }
    if (name.toLowerCase() == kMcpServerName) {
      throw DaemonError(
        _kErrInvalidParams,
        '"$kMcpServerName" is reserved for SpeedDial tools',
      );
    }
    final McpTransport transport;
    try {
      transport = McpTransport.parse(_requiredString(params, 'transport'));
    } on FormatException {
      throw DaemonError(
        _kErrInvalidParams,
        'transport must be "stdio" or "http"',
      );
    }
    final List<String> args = _stringListParam(params, 'args');
    String? command;
    String? url;
    switch (transport) {
      case McpTransport.stdio:
        command = _requiredString(params, 'command').trim();
        if (command.isEmpty) {
          throw DaemonError(_kErrInvalidParams, 'command must not be empty');
        }
      case McpTransport.http:
        url = _requiredString(params, 'url').trim();
        final Uri? parsed = Uri.tryParse(url);
        if (parsed == null ||
            !parsed.hasAuthority ||
            (parsed.scheme != 'http' && parsed.scheme != 'https')) {
          throw DaemonError(
            _kErrInvalidParams,
            'url must be an absolute http or https URL',
          );
        }
    }
    final McpAuthType authType;
    try {
      authType = McpAuthType.parse(
        (params['authType'] as String?) ?? McpAuthType.none.wire,
      );
    } on Object {
      throw DaemonError(
        _kErrInvalidParams,
        'authType must be "none", "oauth", or "oauth_localhost"',
      );
    }
    if (transport == McpTransport.stdio && authType != McpAuthType.none) {
      throw DaemonError(
        _kErrInvalidParams,
        'OAuth is available only for HTTP MCP servers',
      );
    }
    return McpServerProfile(
      projectIds: projectIds,
      buddyIds: buddyIds,
      id: id,
      name: name,
      transport: transport,
      enabled: params['enabled'] != false,
      command: command,
      args: transport == McpTransport.stdio ? args : const <String>[],
      url: url,
      authType: authType,
      secretNames: const <String>[],
      createdAt: createdAt,
      updatedAt: updatedAt,
    );
  }

  List<String> _mcpProjectIdsFromParams(Map<String, Object?> params) {
    final Object? raw = params['projectIds'];
    final List<String> ids;
    if (params.containsKey('projectIds')) {
      if (raw is! List || raw.any((id) => id is! String || id.isEmpty)) {
        throw DaemonError(
          _kErrInvalidParams,
          'projectIds must be an array of project IDs',
        );
      }
      ids = raw.cast<String>().toSet().toList();
    } else {
      final Object? legacy = params['projectId'];
      if (legacy != null && (legacy is! String || legacy.isEmpty)) {
        throw DaemonError(_kErrInvalidParams, 'projectId must be a string');
      }
      ids = [if (legacy != null) legacy as String];
    }
    for (final String id in ids) {
      if (_store.getProject(id) == null) {
        throw DaemonError(kErrNotFound, 'Unknown project: $id');
      }
    }
    return ids;
  }

  List<String> _mcpBuddyIdsFromParams(Map<String, Object?> params) {
    if (!params.containsKey('buddyIds')) return const <String>[];
    final Object? raw = params['buddyIds'];
    if (raw is! List || raw.any((Object? id) => id is! String || id.isEmpty)) {
      throw DaemonError(
        _kErrInvalidParams,
        'buddyIds must be an array of Buddy IDs',
      );
    }
    final List<String> ids = raw.cast<String>().toSet().toList();
    for (final String id in ids) {
      if (_store.getBuddyConfig(id) == null) {
        throw DaemonError(kErrNotFound, 'Unknown buddy: $id');
      }
    }
    return ids;
  }

  Map<String, String> _mcpSecretsParam(Map<String, Object?> params) {
    final Object? raw = params['secrets'];
    if (raw == null) return const <String, String>{};
    if (raw is! Map) {
      throw DaemonError(_kErrInvalidParams, 'secrets must be an object');
    }
    final Map<String, String> secrets = <String, String>{};
    for (final MapEntry<Object?, Object?> entry in raw.entries) {
      if (entry.key is! String ||
          (entry.key! as String).trim().isEmpty ||
          entry.value is! String) {
        throw DaemonError(
          _kErrInvalidParams,
          'secret names and values must be strings',
        );
      }
      secrets[(entry.key! as String).trim()] = entry.value! as String;
    }
    return secrets;
  }

  List<String> _stringListParam(Map<String, Object?> params, String field) {
    final Object? raw = params[field];
    if (raw == null) return const <String>[];
    if (raw is! List<Object?> || raw.any((Object? value) => value is! String)) {
      throw DaemonError(_kErrInvalidParams, '$field must be a string array');
    }
    return raw.cast<String>().toList(growable: false);
  }

  // -------------------------------------------------------------------------
  // projects.*
  // -------------------------------------------------------------------------

  Object? _projectsList() => <String, Object?>{
    'projects': _store
        .listProjects()
        .map((project) => project.toJson())
        .toList(growable: false),
  };

  Future<Object?> _projectsAdd(Map<String, Object?> params) async {
    final path = expandTilde(_requiredString(params, 'path'));
    if (!Directory(path).existsSync()) {
      throw DaemonError(_kErrInvalidParams, 'Not a directory: $path');
    }
    final rawName = params['name'];
    final name = rawName is String && rawName.isNotEmpty
        ? rawName
        : p.basename(p.normalize(path));
    final now = DateTime.now().toUtc();
    final project = Project(
      id: _uuid.v4(),
      name: name,
      path: p.normalize(path),
      addedAt: now,
      lastActiveAt: now,
    );
    _store.insertProject(project); // Duplicate path → kErrConflict.
    _broadcast('projects.changed', <String, Object?>{});
    return <String, Object?>{'project': project.toJson()};
  }

  Future<Object?> _projectsRemove(Map<String, Object?> params) async {
    final id = _requiredString(params, 'id');
    if (_store.getProject(id) == null) {
      throw DaemonError(kErrNotFound, 'Unknown project: $id');
    }
    _store.removeProject(id);
    _broadcast('projects.changed', <String, Object?>{});
    return <String, Object?>{};
  }

  Future<Object?> _projectsRename(Map<String, Object?> params) async {
    final id = _requiredString(params, 'id');
    final name = _requiredString(params, 'name');
    final project = _store.renameProject(id, name);
    _broadcast('projects.changed', <String, Object?>{});
    return <String, Object?>{'project': project.toJson()};
  }

  // -------------------------------------------------------------------------
  // sessions.*
  // -------------------------------------------------------------------------

  Future<Object?> _sessionsFindByPullRequest(
    Map<String, Object?> params,
  ) async {
    final String url = _requiredString(params, 'url');
    final List<Session> sessions = _engine.decorateSessions(
      await _pr.findSessions(url, _store.listSessions(includeArchived: true)),
    );
    return <String, Object?>{
      'sessions': sessions.map((session) => session.toJson()).toList(),
    };
  }

  Object? _sessionsList(Map<String, Object?> params) {
    final projectId = params['projectId'];
    final includeArchived = params['includeArchived'];
    final sessions = _engine.decorateSessions(
      _store.listSessions(
        projectId: projectId is String && projectId.isNotEmpty
            ? projectId
            : null,
        includeArchived: includeArchived is bool ? includeArchived : false,
      ),
    );
    return <String, Object?>{
      'sessions': sessions
          .map((session) => session.toJson())
          .toList(growable: false),
    };
  }

  Future<Object?> _sessionsSearch(Map<String, Object?> params) async {
    final String query = _requiredString(params, 'query');
    final Object? projectId = params['projectId'];
    final Object? includeArchived = params['includeArchived'];
    final Object? limit = params['limit'];
    if (projectId != null && projectId is! String ||
        includeArchived != null && includeArchived is! bool ||
        limit != null && limit is! int) {
      throw DaemonError(_kErrInvalidParams, 'Invalid search filters or limit');
    }
    SessionSearchCursor? cursor;
    if (params['cursor'] != null) {
      try {
        cursor = SessionSearchCursor.fromJson(
          params['cursor'] as Map<String, Object?>,
        );
        if (cursor.id.isEmpty || cursor.id.length > 256) {
          throw const FormatException('Invalid cursor id');
        }
      } on Object {
        throw DaemonError(_kErrInvalidParams, 'Invalid search cursor');
      }
    }
    final SessionSearchPage page = await _store.searchSessionText(
      query: query,
      projectId: projectId as String?,
      includeArchived: includeArchived as bool? ?? false,
      limit: limit as int? ?? 50,
      cursor: cursor,
    );
    return SessionSearchPage(
      results: page.results
          .map(
            (SessionSearchResult item) => SessionSearchResult(
              session: _engine.decorateSession(item.session),
              projectName: item.projectName,
              excerpt: item.excerpt,
            ),
          )
          .toList(growable: false),
      nextCursor: page.nextCursor,
      indexing: page.indexing,
    ).toJson();
  }

  Future<Object?> _sessionsCreate(Map<String, Object?> params) async {
    final projectId = _requiredString(params, 'projectId');
    final providerId = _requiredString(params, 'providerId');
    final rawModel = params['model'];
    final rawTitle = params['title'];
    final rawCwd = params['cwd'];
    final rawBaseBranch = params['baseBranch'];
    final rawSandboxMode = params['sandboxMode'];
    final rawYolo = params['yolo'];
    final rawShortPrompt = params['shortPrompt'];
    final session = await _engine.createSession(
      prepareInBackground: true,
      projectId: projectId,
      providerId: providerId,
      model: rawModel is String && rawModel.isNotEmpty ? rawModel : null,
      title: rawTitle is String && rawTitle.isNotEmpty ? rawTitle : null,
      cwd: rawCwd is String && rawCwd.isNotEmpty ? rawCwd : null,
      baseBranch: rawBaseBranch is String && rawBaseBranch.isNotEmpty
          ? rawBaseBranch
          : null,
      sandboxMode: rawSandboxMode == null
          ? null
          : _parseSandboxMode(rawSandboxMode),
      yolo: rawYolo is bool && rawYolo,
      shortPrompt: rawShortPrompt is bool && rawShortPrompt,
    );
    // The engine already published `session.updated` (suppressed by the
    // created-set while `sessions.create` is in flight); PROTOCOL.md wants an
    // explicit `session.created` for new sessions. Only after broadcasting it
    // may the sessionChanges relay let updates through. Broadcasts are
    // synchronous and per-connection FIFO, so on every socket
    // `session.created` is queued before any later `session.updated`.
    _broadcast('session.created', <String, Object?>{
      'session': session.toJson(),
    });
    _createdBroadcast.add(session.id);
    return <String, Object?>{'session': session.toJson()};
  }

  Future<Object?> _sessionsFork(Map<String, Object?> params) async {
    final sessionId = _requiredString(params, 'sessionId');
    final rawSeq = params['seq'];
    if (rawSeq != null && (rawSeq is! int || rawSeq < 1)) {
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: seq',
      );
    }
    // The engine selects native snapshots at completed Ante boundaries.
    final session = await _engine.forkSession(
      sourceSessionId: sessionId,
      throughSeq: rawSeq as int?,
    );
    _broadcast('session.created', <String, Object?>{
      'session': session.toJson(),
    });
    _createdBroadcast.add(session.id);
    return <String, Object?>{'session': session.toJson()};
  }

  Future<Object?> _sessionsCommands(Map<String, Object?> params) async {
    final String sessionId = _requiredString(params, 'sessionId');
    final commands = await _engine.availableCommands(sessionId);
    return <String, Object?>{
      'commands': commands.map((command) => command.toJson()).toList(),
    };
  }

  Future<Object?> _sessionsCommand(Map<String, Object?> params) async {
    final String sessionId = _requiredString(params, 'sessionId');
    final String name = _requiredString(params, 'name');
    final Object? rawArguments = params['arguments'];
    if (rawArguments != null && rawArguments is! String) {
      throw DaemonError(_kErrInvalidParams, 'Invalid parameter: arguments');
    }
    await _engine.runCommand(
      sessionId,
      name,
      arguments: rawArguments as String? ?? '',
    );
    return <String, Object?>{};
  }

  Future<Object?> _sessionsRetry(Map<String, Object?> params) async {
    final seq = params['seq'];
    if (seq is! int || seq < 1) {
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: seq',
      );
    }
    await _engine.retryMessage(_requiredString(params, 'sessionId'), seq);
    return <String, Object?>{};
  }

  List<OutgoingAttachment> _parseOutgoingAttachments(
    Map<String, Object?> params,
  ) {
    final Object? rawAttachments = params['attachments'];
    if (rawAttachments == null) return const <OutgoingAttachment>[];
    if (rawAttachments is! List) {
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: attachments',
      );
    }
    if (rawAttachments.length > kMaxAttachmentsPerMessage) {
      throw DaemonError(
        _kErrInvalidParams,
        'Too many attachments: ${rawAttachments.length} '
        '(max $kMaxAttachmentsPerMessage)',
      );
    }
    final List<OutgoingAttachment> attachments = <OutgoingAttachment>[];
    int totalBytes = 0;
    final Set<String> uploadIds = <String>{};
    for (final Object? entry in rawAttachments) {
      if (entry is! Map) {
        throw DaemonError(
          _kErrInvalidParams,
          'Each attachment must be an object with name, mimeType, and '
          'data or uploadId',
        );
      }
      final Map<String, Object?> map = Map<String, Object?>.from(entry);
      final Object? name = map['name'];
      final Object? mimeType = map['mimeType'];
      final Object? rawData = map['data'];
      final Object? rawUploadId = map['uploadId'];
      if (name is! String ||
          mimeType is! String ||
          (rawData is String) == (rawUploadId is String) ||
          (rawData != null && rawData is! String) ||
          (rawUploadId != null && rawUploadId is! String)) {
        throw DaemonError(
          _kErrInvalidParams,
          'Each attachment must be an object with string name, mimeType, '
          'and exactly one of data or uploadId',
        );
      }
      final int size;
      if (rawUploadId is String) {
        if (!uploadIds.add(rawUploadId)) {
          throw DaemonError(
            _kErrInvalidParams,
            'Upload $rawUploadId is attached more than once',
          );
        }
        size = _engine.uploads.completedSize(rawUploadId);
      } else {
        try {
          size = base64Decode(rawData! as String).length;
        } on FormatException {
          throw DaemonError(
            _kErrInvalidParams,
            'Attachment "$name" carries malformed base64 data',
          );
        }
        if (size > kMaxAttachmentBytes) {
          throw DaemonError(
            _kErrInvalidParams,
            'Attachment "$name" is $size bytes '
            '(max $kMaxAttachmentBytes per inline attachment)',
          );
        }
      }
      // Uploads above the inline cap reach the agent as a file path, so
      // only inline-sized payloads count toward the per-message total.
      if (size <= kMaxAttachmentBytes) totalBytes += size;
      if (totalBytes > kMaxAttachmentTotalBytes) {
        throw DaemonError(
          _kErrInvalidParams,
          'Attachments total $totalBytes bytes '
          '(max $kMaxAttachmentTotalBytes per message)',
        );
      }
      attachments.add(
        OutgoingAttachment(
          name: name,
          mimeType: mimeType,
          data: rawData as String?,
          uploadId: rawUploadId as String?,
        ),
      );
    }
    return attachments;
  }

  String _parseMessageText(
    Map<String, Object?> params,
    List<OutgoingAttachment> attachments,
  ) {
    final Object? rawText = params['text'];
    if (rawText is String) {
      if (rawText.isNotEmpty || attachments.isNotEmpty) {
        return rawText;
      }
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: text',
      );
    }
    if (rawText == null && attachments.isNotEmpty) return '';
    throw DaemonError(_kErrInvalidParams, 'Missing or invalid parameter: text');
  }

  Future<Object?> _sessionsSend(Map<String, Object?> params) async {
    final sessionId = _requiredString(params, 'sessionId');
    final List<OutgoingAttachment> attachments = _parseOutgoingAttachments(
      params,
    );
    // `text` may be empty only when attachments are present; otherwise it
    // keeps the non-empty required semantics.
    final String text = _parseMessageText(params, attachments);
    final Object? queue = params['queue'];
    if (queue != null && queue is! bool) {
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: queue',
      );
    }
    // Provider adapters handle binary uploads, including disk-path fallbacks.
    final QueuedMessage? queued = await _engine.sendMessage(
      sessionId,
      text,
      attachments: attachments,
      queue: queue == true,
    );
    return <String, Object?>{if (queued != null) 'queued': queued.toJson()};
  }

  Object? _sessionsQueue(Map<String, Object?> params) => <String, Object?>{
    'queue': _engine.queueOf(_requiredString(params, 'sessionId')).toJson(),
  };

  Object? _sessionsUnqueue(Map<String, Object?> params) => <String, Object?>{
    'message': _engine
        .unqueue(
          _requiredString(params, 'sessionId'),
          _requiredString(params, 'messageId'),
        )
        .toJson(),
  };

  Future<Object?> _sessionsSendQueued(Map<String, Object?> params) async {
    final bool steered = await _engine.sendQueued(
      _requiredString(params, 'sessionId'),
      _requiredString(params, 'messageId'),
    );
    return <String, Object?>{'steered': steered};
  }

  Object? _attachmentsRead(Map<String, Object?> params) {
    final sessionId = _requiredString(params, 'sessionId');
    final attachmentId = _requiredString(params, 'attachmentId');
    final String? buddyId = _buddyIdFromMcpSession(sessionId);
    if (buddyId != null) {
      final AttachmentData? data = _buddies.readAttachment(
        buddyId,
        attachmentId,
      );
      if (data == null) {
        throw DaemonError(kErrNotFound, 'Unknown attachment: $attachmentId');
      }
      return <String, Object?>{'attachment': data.toJson()};
    }
    if (_store.getSession(sessionId) == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    final attachment = _store.getAttachment(sessionId, attachmentId);
    if (attachment == null) {
      throw DaemonError(kErrNotFound, 'Unknown attachment: $attachmentId');
    }
    if (_store.attachmentFile(sessionId, attachmentId) != null) {
      throw DaemonError(
        _kErrInvalidParams,
        'Attachment "${attachment.name}" is ${attachment.size} bytes; only '
        'attachments up to $kMaxAttachmentBytes bytes can be read',
      );
    }
    return <String, Object?>{'attachment': attachment.toJson()};
  }

  Object? _uploadsBegin(Map<String, Object?> params) {
    final Object? size = params['size'];
    if (size is! int) {
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: size',
      );
    }
    return <String, Object?>{'uploadId': _engine.uploads.begin(size)};
  }

  Future<Object?> _uploadsAppend(Map<String, Object?> params) async {
    final String uploadId = _requiredString(params, 'uploadId');
    final Object? offset = params['offset'];
    if (offset is! int) {
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: offset',
      );
    }
    final Object? data = params['data'];
    if (data is! String) {
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: data',
      );
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      throw DaemonError(
        _kErrInvalidParams,
        'Upload chunk carries malformed base64 data',
      );
    }
    final int received = await _engine.uploads.append(uploadId, offset, bytes);
    return <String, Object?>{'received': received};
  }

  Object? _uploadsCancel(Map<String, Object?> params) {
    _engine.uploads.cancel(_requiredString(params, 'uploadId'));
    return <String, Object?>{};
  }

  Future<Object?> _sessionsCancel(Map<String, Object?> params) async {
    final sessionId = _requiredString(params, 'sessionId');
    _browser.cancelAttentionForSession(sessionId);
    await _engine.cancel(sessionId);
    return <String, Object?>{};
  }

  Future<Object?> _sessionsSleep(Map<String, Object?> params) async {
    final sessionId = _requiredString(params, 'sessionId');
    final session = await _engine.sleepSession(sessionId);
    return <String, Object?>{'session': session.toJson()};
  }

  Future<Object?> _sessionsWake(Map<String, Object?> params) async {
    final sessionId = _requiredString(params, 'sessionId');
    final session = await _engine.wakeSession(sessionId);
    return <String, Object?>{'session': session.toJson()};
  }

  Future<Object?> _sessionsRename(Map<String, Object?> params) async {
    final sessionId = _requiredString(params, 'sessionId');
    final title = _requiredString(params, 'title');
    final session = await _engine.rename(sessionId, title);
    return <String, Object?>{'session': session.toJson()};
  }

  Future<Object?> _sessionsPin(Map<String, Object?> params) async {
    final sessionId = _requiredString(params, 'sessionId');
    final pinned = params['pinned'];
    if (pinned is! bool) {
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: pinned',
      );
    }
    final session = await _engine.pin(sessionId, pinned);
    return <String, Object?>{'session': session.toJson()};
  }

  Future<Object?> _sessionsArchivePreview() async => <String, Object?>{
    'archive': (await _engine.previewArchive()).toJson(),
  };

  /// Deletes only the explicit snapshot confirmed by the app.
  Future<Object?> _sessionsClearArchive(Map<String, Object?> params) async {
    final Object? ids = params['sessionIds'];
    if (ids is! List || ids.any((Object? id) => id is! String || id.isEmpty)) {
      throw DaemonError(
        _kErrInvalidParams,
        'sessionIds must be an array of nonempty strings',
      );
    }
    return (await _engine.clearArchive(ids.cast<String>())).toJson();
  }

  /// Restoring through the engine also refreshes the inactivity window.
  Future<Object?> _sessionsArchive(Map<String, Object?> params) async {
    final sessionId = _requiredString(params, 'sessionId');
    final archived = params['archived'];
    if (archived is! bool) {
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: archived',
      );
    }
    final session = await _engine.archive(sessionId, archived);
    return <String, Object?>{'session': session.toJson()};
  }

  Future<Object?> _sessionsAcknowledgeCompletion(
    Map<String, Object?> params,
  ) async {
    final sessionId = _requiredString(params, 'sessionId');
    final completionRevision = params['completionRevision'];
    if (completionRevision is! int || completionRevision < 0) {
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: completionRevision',
      );
    }
    final session = await _engine.acknowledgeCompletion(
      sessionId,
      completionRevision,
    );
    return <String, Object?>{'session': session.toJson()};
  }

  Future<Object?> _sessionsDelete(Map<String, Object?> params) async {
    final sessionId = _requiredString(params, 'sessionId');
    await _engine.delete(sessionId);
    return <String, Object?>{};
  }

  Future<Object?> _sessionsSetModel(Map<String, Object?> params) async {
    final sessionId = _requiredString(params, 'sessionId');
    final model = _requiredString(params, 'model');
    final session = await _engine.setModel(sessionId, model);
    return <String, Object?>{'session': session.toJson()};
  }

  Future<Object?> _sessionsSetThinkingLevel(Map<String, Object?> params) async {
    final sessionId = _requiredString(params, 'sessionId');
    final level = _requiredString(params, 'level');
    final session = await _engine.setThinkingLevel(sessionId, level);
    return <String, Object?>{'session': session.toJson()};
  }

  Object? _sessionsHistory(Map<String, Object?> params) {
    final sessionId = _requiredString(params, 'sessionId');
    if (_store.getSession(sessionId) == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    final rawLimit = params['limit'];
    final limit = rawLimit is int && rawLimit > 0
        ? (rawLimit > 1000 ? 1000 : rawLimit)
        : 200;
    final rawBefore = params['beforeSeq'];
    final beforeSeq = rawBefore is int ? rawBefore : null;
    final Object? rawAfter = params['afterSeq'];
    if (rawAfter != null && rawAfter is! int) {
      throw DaemonError(_kErrInvalidParams, 'afterSeq must be an integer');
    }
    final int? afterSeq = rawAfter as int?;
    final Object? rawCompact = params['compact'];
    if (rawCompact != null && rawCompact is! bool) {
      throw DaemonError(_kErrInvalidParams, 'compact must be a boolean');
    }
    final bool compact = rawCompact == true;
    final Object? rawDetail = params['detail'];
    if (rawDetail != null && rawDetail is! String) {
      throw DaemonError(_kErrInvalidParams, 'detail must be a string');
    }
    final SessionHistoryDetail detail;
    try {
      detail = SessionHistoryDetail.parse((rawDetail as String?) ?? 'full');
    } on FormatException {
      throw DaemonError(
        _kErrInvalidParams,
        'detail must be "full" or "summary"',
      );
    }
    final page = _store.listEvents(
      sessionId,
      limit: limit,
      beforeSeq: beforeSeq,
      afterSeq: afterSeq,
    );
    final List<SessionEvent> events = compact
        ? compactHistoryEvents(page.events, preserveFirstSeq: page.hasMore)
        : page.events;
    return <String, Object?>{
      'events': events
          .map(
            (event) =>
                (detail == SessionHistoryDetail.summary
                        ? summarizeSessionEvent(event)
                        : event)
                    .toJson(),
          )
          .toList(growable: false),
      'hasMore': page.hasMore,
    };
  }

  Future<Object?> _sessionsRespondPermission(
    Map<String, Object?> params,
  ) async {
    final sessionId = _requiredString(params, 'sessionId');
    final requestId = _requiredString(params, 'requestId');
    final optionId = _requiredString(params, 'optionId');
    final rawAnswers = params['answers'];
    final List<UserQuestionAnswer>? answers;
    try {
      answers = rawAnswers == null
          ? null
          : (rawAnswers as List<Object?>)
                .map(
                  (e) =>
                      UserQuestionAnswer.fromJson(e! as Map<String, Object?>),
                )
                .toList();
    } on Object {
      throw DaemonError(_kErrInvalidParams, 'Invalid question answers');
    }
    await _engine.respondPermission(
      sessionId,
      requestId,
      optionId,
      answers: answers,
    );
    return <String, Object?>{};
  }

  // -------------------------------------------------------------------------
  // fs.*
  // -------------------------------------------------------------------------

  Object? _fsList(Map<String, Object?> params) {
    final project = _requireProject(_requiredString(params, 'projectId'));
    final rawPath = params['path'];
    final entries = _fs.list(
      rootPath: project.path,
      path: rawPath is String && rawPath.isNotEmpty ? rawPath : '.',
    );
    return <String, Object?>{
      'entries': entries.map((entry) => entry.toJson()).toList(growable: false),
    };
  }

  Object? _fsRead(Map<String, Object?> params) {
    final project = _requireProject(_requiredString(params, 'projectId'));
    final path = _requiredString(params, 'path');
    final rawMaxBytes = params['maxBytes'];
    final result = _fs.read(
      rootPath: project.path,
      path: path,
      maxBytes: rawMaxBytes is int && rawMaxBytes > 0 ? rawMaxBytes : null,
    );
    return result.toJson();
  }

  String _downloadRootForSession(String sessionId) {
    final String? buddyId = _buddyIdFromMcpSession(sessionId);
    if (buddyId != null) {
      return _buddies.workspaceDirectory(buddyId);
    }
    final Session? session = _store.getSession(sessionId);
    if (session == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    return session.cwd;
  }

  Future<Object?> _fsDownloadChunk(Map<String, Object?> params) async {
    final String sessionId = _requiredString(params, 'sessionId');
    final String rootPath = _downloadRootForSession(sessionId);
    final Object? offset = params['offset'];
    final Object? revision = params['revision'];
    if (offset is! int || (revision != null && revision is! String)) {
      throw const DaemonError(-32602, 'Invalid download parameters');
    }
    return (await _fs.downloadChunk(
      rootPath: rootPath,
      path: _requiredString(params, 'path'),
      offset: offset,
      revision: revision as String?,
    )).toJson();
  }

  Object? _fsDownload(Map<String, Object?> params) {
    final String sessionId = _requiredString(params, 'sessionId');
    final String rootPath = _downloadRootForSession(sessionId);
    return _fs
        .download(rootPath: rootPath, path: _requiredString(params, 'path'))
        .toJson();
  }

  // -------------------------------------------------------------------------
  // notes.*
  // -------------------------------------------------------------------------

  Object? _notesList(Map<String, Object?> params) {
    final Object? sessionId = params['sessionId'];
    if (sessionId != null && (sessionId is! String || sessionId.isEmpty)) {
      throw DaemonError(_kErrInvalidParams, 'sessionId must be a string');
    }
    final Object open = params['open'] ?? false;
    if (open is! bool) {
      throw DaemonError(_kErrInvalidParams, 'open must be a boolean');
    }
    return <String, Object?>{
      'notes': _store
          .listNotes(sessionId: sessionId as String?, openOnly: open)
          .map((SessionNote note) => note.toJson())
          .toList(growable: false),
    };
  }

  Object? _notesCreate(Map<String, Object?> params) {
    final String sessionId = _requiredString(params, 'sessionId');
    final String text = _noteText(params);
    if (_store.getSession(sessionId) == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $sessionId');
    }
    final DateTime now = DateTime.now().toUtc();
    final String id = _uuid.v4();
    _store.insertNote(
      SessionNote(
        id: id,
        sessionId: sessionId,
        projectId: '',
        text: text,
        done: false,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final SessionNote note = _store.getNote(id)!;
    _broadcast('note.updated', <String, Object?>{'note': note.toJson()});
    return <String, Object?>{'note': note.toJson()};
  }

  Object? _notesUpdate(Map<String, Object?> params) {
    final SessionNote existing = _requireNote(params);
    final String? text = params.containsKey('text') ? _noteText(params) : null;
    final Object? done = params['done'];
    if (done != null && done is! bool) {
      throw DaemonError(_kErrInvalidParams, 'done must be a boolean');
    }
    final bool nextDone = (done as bool?) ?? existing.done;
    final DateTime now = DateTime.now().toUtc();
    final SessionNote next = existing.copyWith(
      text: text,
      done: nextDone,
      updatedAt: now,
      doneAt: nextDone == existing.done ? null : () => nextDone ? now : null,
    );
    _store.updateNote(next);
    final SessionNote note = _store.getNote(existing.id)!;
    _broadcast('note.updated', <String, Object?>{'note': note.toJson()});
    return <String, Object?>{'note': note.toJson()};
  }

  Object? _notesDelete(Map<String, Object?> params) {
    final SessionNote existing = _requireNote(params);
    if (_store.deleteNote(existing.id)) {
      _broadcast('note.removed', <String, Object?>{
        'noteId': existing.id,
        'sessionId': existing.sessionId,
      });
    }
    return <String, Object?>{};
  }

  SessionNote _requireNote(Map<String, Object?> params) {
    final String noteId = _requiredString(params, 'noteId');
    final SessionNote? note = _store.getNote(noteId);
    if (note == null) {
      throw DaemonError(kErrNotFound, 'Unknown note: $noteId');
    }
    return note;
  }

  /// Trimmed, nonempty note text within [kMaxNoteLength].
  String _noteText(Map<String, Object?> params) {
    final Object? raw = params['text'];
    final String text = raw is String ? raw.trim() : '';
    if (text.isEmpty) {
      throw DaemonError(_kErrInvalidParams, 'text must be a nonempty string');
    }
    if (text.length > kMaxNoteLength) {
      throw DaemonError(
        _kErrInvalidParams,
        'text must be at most $kMaxNoteLength characters',
      );
    }
    return text;
  }

  // -------------------------------------------------------------------------
  // git.*
  // -------------------------------------------------------------------------

  Project _requireProject(String id) {
    final project = _store.getProject(id);
    if (project == null) {
      throw DaemonError(kErrNotFound, 'Unknown project: $id');
    }
    return project;
  }

  /// The directory git.* runs in: the session's working directory when
  /// `sessionId` is given (worktree sessions live outside the project path),
  /// otherwise the project path. The session must belong to the project.
  String _gitRepoPath(Map<String, Object?> params) {
    final project = _requireProject(_requiredString(params, 'projectId'));
    return _gitSession(params, project)?.cwd ?? project.path;
  }

  /// The session referenced by `sessionId` in [params], validated against
  /// [project]; null when no `sessionId` was given.
  Session? _gitSession(Map<String, Object?> params, Project project) {
    final rawSessionId = params['sessionId'];
    if (rawSessionId == null) return null;
    if (rawSessionId is! String || rawSessionId.isEmpty) {
      throw DaemonError(
        _kErrInvalidParams,
        'sessionId must be a non-empty string',
      );
    }
    final session = _store.getSession(rawSessionId);
    if (session == null) {
      throw DaemonError(kErrNotFound, 'Unknown session: $rawSessionId');
    }
    if (session.projectId != project.id) {
      throw DaemonError(
        _kErrInvalidParams,
        'session $rawSessionId does not belong to project ${project.id}',
      );
    }
    return session;
  }

  Future<Object?> _gitStatus(Map<String, Object?> params) async {
    final status = await _git.status(_gitRepoPath(params));
    return <String, Object?>{'status': status.toJson()};
  }

  Future<Object?> _gitDiff(Map<String, Object?> params) async {
    final rawPath = params['path'];
    final rawStaged = params['staged'];
    final diffs = await _git.diff(
      _gitRepoPath(params),
      path: rawPath is String && rawPath.isNotEmpty ? rawPath : null,
      staged: rawStaged is bool ? rawStaged : false,
    );
    return <String, Object?>{
      'diffs': diffs.map((diff) => diff.toJson()).toList(growable: false),
    };
  }

  Future<Object?> _gitPrefetch(Map<String, Object?> params) async {
    final projectId = _requiredString(params, 'projectId');
    final project = _store.getProject(projectId);
    if (project == null) {
      throw DaemonError(kErrNotFound, 'Unknown project: $projectId');
    }
    await _git.prefetchWorktreeBase(
      project.path,
      _requiredString(params, 'branch'),
    );
    return <String, Object?>{};
  }

  Future<Object?> _gitBranches(Map<String, Object?> params) async {
    final branches = await _git.branches(_gitRepoPath(params));
    return <String, Object?>{
      'branches': branches
          .map((branch) => branch.toJson())
          .toList(growable: false),
    };
  }

  Future<Object?> _gitCheckout(Map<String, Object?> params) async {
    await _git.checkout(
      _gitRepoPath(params),
      _requiredString(params, 'branch'),
    );
    return <String, Object?>{};
  }

  Future<Object?> _gitCreateBranch(Map<String, Object?> params) async {
    final rawCheckout = params['checkout'];
    await _git.createBranch(
      _gitRepoPath(params),
      _requiredString(params, 'name'),
      checkout: rawCheckout is bool ? rawCheckout : true,
    );
    return <String, Object?>{};
  }

  Future<Object?> _gitCommit(Map<String, Object?> params) async {
    final rawStageAll = params['stageAll'];
    final commitHash = await _git.commit(
      _gitRepoPath(params),
      _requiredString(params, 'message'),
      stageAll: rawStageAll is bool ? rawStageAll : false,
    );
    return <String, Object?>{'commitHash': commitHash};
  }

  Future<Object?> _gitPush(Map<String, Object?> params) async {
    final rawSetUpstream = params['setUpstream'];
    await _git.push(
      _gitRepoPath(params),
      setUpstream: rawSetUpstream is bool ? rawSetUpstream : false,
    );
    return <String, Object?>{};
  }

  Future<Object?> _gitCreatePullRequest(Map<String, Object?> params) async {
    final rawTitle = params['title'];
    final rawBody = params['body'];
    final rawBase = params['base'];
    final rawDraft = params['draft'];
    final project = _requireProject(_requiredString(params, 'projectId'));
    final session = _gitSession(params, project);
    // A worktree session's PR targets the branch it was created from unless
    // the caller overrides it; only with neither does gh pick the default.
    final explicitBase = rawBase is String && rawBase.isNotEmpty
        ? rawBase
        : null;
    final url = await _pr.createPullRequest(
      session?.cwd ?? project.path,
      title: rawTitle is String && rawTitle.isNotEmpty ? rawTitle : null,
      body: rawBody is String ? rawBody : null,
      base: explicitBase ?? session?.baseBranch,
      draft: rawDraft is bool ? rawDraft : false,
    );
    if (session != null && url.startsWith('https://')) {
      _store.claimPullRequest(session.id, url, DateTime.now().toUtc());
    }
    _summaryWatcher.expirePullRequests(project.id);
    return <String, Object?>{'url': url};
  }

  Future<Object?> _gitMergeToBase(Map<String, Object?> params) async {
    final project = _requireProject(_requiredString(params, 'projectId'));
    final session = _gitSession(params, project);
    if (session == null) {
      throw DaemonError(
        _kErrInvalidParams,
        'git.mergeToBase requires a sessionId',
      );
    }
    final baseBranch = session.baseBranch;
    if (baseBranch == null) {
      throw DaemonError(
        _kErrInvalidParams,
        'session ${session.id} has no base branch '
        '(not created with baseBranch)',
      );
    }
    final merge = await _git.mergeIntoBase(
      projectPath: project.path,
      worktreePath: session.cwd,
      baseBranch: baseBranch,
    );
    return <String, Object?>{'merge': merge.toJson()};
  }

  Future<Object?> _gitRebaseOntoBase(Map<String, Object?> params) async {
    final project = _requireProject(_requiredString(params, 'projectId'));
    final session = _gitSession(params, project);
    if (session == null) {
      throw DaemonError(
        _kErrInvalidParams,
        'git.rebaseOntoBase requires a sessionId',
      );
    }
    final baseBranch = session.baseBranch;
    if (baseBranch == null) {
      throw DaemonError(
        _kErrInvalidParams,
        'session ${session.id} has no base branch '
        '(not created with baseBranch)',
      );
    }
    final rebase = await _git.rebaseOntoBase(
      projectPath: project.path,
      worktreePath: session.cwd,
      baseBranch: baseBranch,
    );
    return <String, Object?>{'rebase': rebase.toJson()};
  }

  /// One [SessionGitSummary] per non-archived session of the project, for
  /// the left-rail badges. All sessions are probed concurrently; per-session
  /// failures degrade to null fields inside [GitService.sessionSummary].
  Future<Object?> _gitSessionSummaries(Map<String, Object?> params) async {
    final project = _requireProject(_requiredString(params, 'projectId'));
    final List<Session> sessions = _store.listSessions(projectId: project.id);
    final List<SessionGitSummary> summaries = await _git.sessionSummaries(
      sessions,
      pullRequestFor: _pr.sessionPullRequests(
        project.id,
        _store.pullRequestClaims(project.id),
      ),
    );
    return <String, Object?>{
      'summaries': summaries
          .map((summary) => summary.toJson())
          .toList(growable: false),
    };
  }

  // -------------------------------------------------------------------------
  // buddies.*
  // -------------------------------------------------------------------------

  Object? _buddiesList() => <String, Object?>{
    'buddies': <Map<String, Object?>>[
      for (final Buddy buddy in _buddies.listBuddies()) buddy.toJson(),
    ],
  };

  Future<Object?> _buddiesCreate(Map<String, Object?> params) async {
    final String name = _requiredString(params, 'name');
    final String providerId = _requiredString(params, 'providerId');
    final String persona = params['persona'] as String? ?? '';
    final Object? rawColor = params['color'];
    if (rawColor != null && rawColor is! String) {
      throw const DaemonError(
        _kErrInvalidParams,
        'color must be a string or null',
      );
    }
    final String? color = rawColor as String?;
    final String? model = params['model'] as String?;
    final String? thinkingLevel = params['thinkingLevel'] as String?;
    final String? subSessionProviderId =
        params['subSessionProviderId'] as String?;
    final String? subSessionModel = params['subSessionModel'] as String?;
    final String? subSessionThinkingLevel =
        params['subSessionThinkingLevel'] as String?;
    final String? voiceModel = params['voiceModel'] as String?;
    final String? voiceName = params['voiceName'] as String?;
    final int heartbeatMinutes =
        _optionalInt(params, 'heartbeatMinutes') ??
        kDefaultBuddyHeartbeatMinutes;
    final int sessionIdleMinutes =
        _optionalInt(params, 'sessionIdleMinutes') ??
        kDefaultBuddySessionIdleMinutes;
    final int maxContextTokens =
        _optionalInt(params, 'maxContextTokens') ??
        kDefaultBuddyMaxContextTokens;
    final int maxSessionTurns =
        _optionalInt(params, 'maxSessionTurns') ?? kDefaultBuddyMaxSessionTurns;
    final String? quietHoursStart = params['quietHoursStart'] as String?;
    final String? quietHoursEnd = params['quietHoursEnd'] as String?;
    final bool autoApproveWatchers =
        params['autoApproveWatchers'] as bool? ?? false;
    final Buddy buddy = await _buddies.createBuddy(
      name: name,
      providerId: providerId,
      persona: persona,
      color: color,
      model: model,
      thinkingLevel: thinkingLevel,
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
    );
    return <String, Object?>{'buddy': buddy.toJson()};
  }

  Future<Object?> _buddiesUpdate(Map<String, Object?> params) async {
    final String buddyId = _requiredString(params, 'buddyId');
    final Object? rawColor = params['color'];
    if (rawColor != null && rawColor is! String) {
      throw const DaemonError(
        _kErrInvalidParams,
        'color must be a string or null',
      );
    }
    final bool clearColor = params.containsKey('color') && rawColor == null;
    final bool clearModel =
        params.containsKey('model') && params['model'] == null;
    final bool clearThinking =
        params.containsKey('thinkingLevel') && params['thinkingLevel'] == null;
    final bool clearSubProvider =
        params.containsKey('subSessionProviderId') &&
        params['subSessionProviderId'] == null;
    final bool clearSubModel =
        params.containsKey('subSessionModel') &&
        params['subSessionModel'] == null;
    final bool clearSubThinking =
        params.containsKey('subSessionThinkingLevel') &&
        params['subSessionThinkingLevel'] == null;
    final bool clearVoiceModel =
        params.containsKey('voiceModel') && params['voiceModel'] == null;
    final bool clearVoiceName =
        params.containsKey('voiceName') && params['voiceName'] == null;
    final bool clearQuiet =
        (params.containsKey('quietHoursStart') &&
            params['quietHoursStart'] == null) ||
        (params.containsKey('quietHoursEnd') &&
            params['quietHoursEnd'] == null);
    final Buddy buddy = await _buddies.updateBuddy(
      buddyId,
      name: params['name'] as String?,
      persona: params['persona'] as String?,
      clearColor: clearColor,
      color: rawColor as String?,
      providerId: params['providerId'] as String?,
      clearModel: clearModel,
      model: params['model'] as String?,
      clearThinkingLevel: clearThinking,
      thinkingLevel: params['thinkingLevel'] as String?,
      clearSubSessionProvider: clearSubProvider,
      subSessionProviderId: params['subSessionProviderId'] as String?,
      clearSubSessionModel: clearSubModel,
      subSessionModel: params['subSessionModel'] as String?,
      clearSubSessionThinkingLevel: clearSubThinking,
      subSessionThinkingLevel: params['subSessionThinkingLevel'] as String?,
      clearVoiceModel: clearVoiceModel,
      voiceModel: params['voiceModel'] as String?,
      clearVoiceName: clearVoiceName,
      voiceName: params['voiceName'] as String?,
      heartbeatMinutes: _optionalInt(params, 'heartbeatMinutes'),
      sessionIdleMinutes: _optionalInt(params, 'sessionIdleMinutes'),
      maxContextTokens: _optionalInt(params, 'maxContextTokens'),
      maxSessionTurns: _optionalInt(params, 'maxSessionTurns'),
      clearQuietHours: clearQuiet,
      quietHoursStart: params['quietHoursStart'] as String?,
      quietHoursEnd: params['quietHoursEnd'] as String?,
      autoApproveWatchers: params['autoApproveWatchers'] as bool?,
      paused: params['paused'] as bool?,
    );
    return <String, Object?>{'buddy': buddy.toJson()};
  }

  Future<Object?> _buddiesDelete(Map<String, Object?> params) async {
    await _buddies.deleteBuddy(_requiredString(params, 'buddyId'));
    return const <String, Object?>{};
  }

  Object? _buddiesHistory(Map<String, Object?> params) {
    final String buddyId = _requiredString(params, 'buddyId');
    final int? beforeSeq = _optionalInt(params, 'beforeSeq');
    final int limit = _optionalInt(params, 'limit') ?? 200;
    final bool includeSilent = params['includeSilent'] as bool? ?? false;
    final BuddyHistoryPage page = _buddies.history(
      buddyId,
      beforeSeq: beforeSeq,
      limit: limit,
      includeSilent: includeSilent,
    );
    return page.toJson();
  }

  Future<Object?> _buddiesSend(Map<String, Object?> params) async {
    final String buddyId = _requiredString(params, 'buddyId');
    final List<OutgoingAttachment> attachments = _parseOutgoingAttachments(
      params,
    );
    final String text = _parseMessageText(params, attachments);
    final int seq = await _buddies.sendMessage(
      buddyId,
      text: text,
      attachments: attachments,
    );
    return <String, Object?>{'seq': seq};
  }

  Future<Object?> _buddiesCancel(Map<String, Object?> params) async {
    final String buddyId = _requiredString(params, 'buddyId');
    _browser.cancelAttentionForSession('$kBuddyMcpSessionPrefix$buddyId');
    await _buddies.cancel(buddyId);
    return const <String, Object?>{};
  }

  Object? _buddiesMarkRead(Map<String, Object?> params) {
    final Buddy buddy = _buddies.markRead(_requiredString(params, 'buddyId'));
    return <String, Object?>{'buddy': buddy.toJson()};
  }

  Future<Object?> _buddiesNudge(Map<String, Object?> params) async {
    await _buddies.nudge(_requiredString(params, 'buddyId'));
    return const <String, Object?>{};
  }

  Future<Object?> _buddiesProbeModels(Map<String, Object?> params) async {
    final Buddy buddy = await _buddies.probeModels(
      _requiredString(params, 'buddyId'),
    );
    return <String, Object?>{'buddy': buddy.toJson()};
  }

  Object? _buddiesTurns(Map<String, Object?> params) {
    final String buddyId = _requiredString(params, 'buddyId');
    final int limit = _optionalInt(params, 'limit') ?? 50;
    final List<BuddyTurn> turns = _buddies.listTurns(buddyId, limit: limit);
    return <String, Object?>{
      'turns': <Map<String, Object?>>[
        for (final BuddyTurn turn in turns) turn.toJson(),
      ],
    };
  }

  Object? _buddiesMemosList(Map<String, Object?> params) {
    final List<BuddyMemo> memos = _buddies.listMemos(
      _requiredString(params, 'buddyId'),
    );
    return <String, Object?>{
      'memos': <Map<String, Object?>>[
        for (final BuddyMemo memo in memos) memo.toJson(),
      ],
    };
  }

  Object? _buddiesMemosUpsert(Map<String, Object?> params) {
    final String buddyId = _requiredString(params, 'buddyId');
    final int? id = _optionalInt(params, 'id');
    final String? key = params['key'] as String?;
    final String content = _requiredString(params, 'content');
    final String? rawExpires = params['expiresAt'] as String?;
    DateTime? expiresAt;
    if (rawExpires != null && rawExpires.isNotEmpty) {
      try {
        expiresAt = DateTime.parse(rawExpires).toUtc();
      } on FormatException {
        throw DaemonError(_kErrInvalidParams, 'Invalid expiresAt timestamp');
      }
    }
    final BuddyMemo memo = _buddies.upsertMemo(
      buddyId,
      id: id,
      key: key,
      content: content,
      expiresAt: expiresAt,
    );
    return <String, Object?>{'memo': memo.toJson()};
  }

  Object? _buddiesMemosDelete(Map<String, Object?> params) {
    final String buddyId = _requiredString(params, 'buddyId');
    final int? memoId = _optionalInt(params, 'memoId');
    if (memoId == null) {
      throw DaemonError(_kErrInvalidParams, 'Missing or invalid parameter: memoId');
    }
    _buddies.deleteMemo(buddyId, memoId);
    return const <String, Object?>{};
  }

  Object? _buddiesWatchersList(Map<String, Object?> params) {
    final List<BuddyWatcher> watchers = _buddies.listWatchers(
      _requiredString(params, 'buddyId'),
    );
    return <String, Object?>{
      'watchers': <Map<String, Object?>>[
        for (final BuddyWatcher w in watchers) w.toJson(),
      ],
    };
  }

  Object? _buddiesWatchersApprove(Map<String, Object?> params) {
    final BuddyWatcher watcher = _buddies.approveWatcher(
      _requiredString(params, 'buddyId'),
      _requiredString(params, 'watcherId'),
    );
    return <String, Object?>{'watcher': watcher.toJson()};
  }

  Object? _buddiesWatchersSetEnabled(Map<String, Object?> params) {
    final Object? enabled = params['enabled'];
    if (enabled is! bool) {
      throw DaemonError(_kErrInvalidParams, 'Missing or invalid parameter: enabled');
    }
    final BuddyWatcher watcher = _buddies.setWatcherEnabled(
      _requiredString(params, 'buddyId'),
      _requiredString(params, 'watcherId'),
      enabled,
    );
    return <String, Object?>{'watcher': watcher.toJson()};
  }

  Object? _buddiesWatchersDelete(Map<String, Object?> params) {
    _buddies.deleteWatcher(
      _requiredString(params, 'buddyId'),
      _requiredString(params, 'watcherId'),
    );
    return const <String, Object?>{};
  }

  Future<Object?> _buddiesWatchersRunNow(Map<String, Object?> params) async {
    final ({BuddyWatcher watcher, bool matched}) result = await _buddies
        .runWatcherNow(
          _requiredString(params, 'buddyId'),
          _requiredString(params, 'watcherId'),
        );
    return <String, Object?>{
      'watcher': result.watcher.toJson(),
      'matched': result.matched,
    };
  }

  Future<Object?> _buddiesCallStart(Map<String, Object?> params) async {
    final BuddyVoiceCallSession call = await _buddies.startVoiceCall(
      _requiredString(params, 'buddyId'),
      model: params['model'] as String?,
      voice: params['voice'] as String?,
    );
    return <String, Object?>{'call': call.toJson()};
  }

  Future<Object?> _buddiesCallToolCall(Map<String, Object?> params) async {
    final Object? rawArgs = params['arguments'];
    if (rawArgs != null && rawArgs is! Map) {
      throw const DaemonError(
        _kErrInvalidParams,
        'arguments must be a JSON object',
      );
    }
    final BuddyVoiceToolResult result = await _buddies.executeVoiceToolCall(
      _requiredString(params, 'buddyId'),
      callId: _requiredString(params, 'callId'),
      toolCallId: _requiredString(params, 'toolCallId'),
      name: _requiredString(params, 'name'),
      arguments: rawArgs == null
          ? const <String, Object?>{}
          : (rawArgs as Map).cast<String, Object?>(),
    );
    return <String, Object?>{'result': result.toJson()};
  }

  Object? _buddiesCallAppendTranscript(Map<String, Object?> params) {
    final List<BuddyVoiceTranscriptSegment> segments =
        _parseVoiceTranscriptSegments(params['segments'], required: true);
    final int accepted = _buddies.appendVoiceTranscript(
      _requiredString(params, 'buddyId'),
      callId: _requiredString(params, 'callId'),
      segments: segments,
    );
    return <String, Object?>{'accepted': accepted};
  }

  Future<Object?> _buddiesCallRefreshToken(Map<String, Object?> params) async {
    final Object? rawNew = params['newInteraction'];
    if (rawNew != null && rawNew is! bool) {
      throw const DaemonError(
        _kErrInvalidParams,
        'newInteraction must be a boolean',
      );
    }
    final BuddyVoiceTokenRefresh token = await _buddies.refreshVoiceToken(
      _requiredString(params, 'buddyId'),
      callId: _requiredString(params, 'callId'),
      newInteraction: rawNew as bool? ?? false,
    );
    return <String, Object?>{'token': token.toJson()};
  }

  Future<Object?> _buddiesCallEnd(Map<String, Object?> params) async {
    final Object? rawCallId = params['callId'];
    if (rawCallId != null && (rawCallId is! String || rawCallId.isEmpty)) {
      throw const DaemonError(
        _kErrInvalidParams,
        'callId must be a non-empty string when provided',
      );
    }
    final List<BuddyVoiceTranscriptSegment> segments =
        _parseVoiceTranscriptSegments(params['segments'], required: false);
    final BuddyTurn turn = await _buddies.endVoiceCall(
      _requiredString(params, 'buddyId'),
      callId: rawCallId as String?,
      reason: params['reason'] as String?,
      segments: segments,
    );
    return <String, Object?>{'turn': turn.toJson()};
  }

  List<BuddyVoiceTranscriptSegment> _parseVoiceTranscriptSegments(
    Object? raw, {
    required bool required,
  }) {
    if (raw == null) {
      if (required) {
        throw const DaemonError(
          _kErrInvalidParams,
          'Missing or invalid parameter: segments',
        );
      }
      return const <BuddyVoiceTranscriptSegment>[];
    }
    if (raw is! List) {
      throw const DaemonError(
        _kErrInvalidParams,
        'segments must be a JSON array',
      );
    }
    final List<BuddyVoiceTranscriptSegment> out =
        <BuddyVoiceTranscriptSegment>[];
    for (final Object? item in raw) {
      if (item is! Map) {
        throw const DaemonError(
          _kErrInvalidParams,
          'Each transcript segment must be a JSON object',
        );
      }
      try {
        out.add(
          BuddyVoiceTranscriptSegment.fromJson(item.cast<String, Object?>()),
        );
      } on Object catch (error) {
        throw DaemonError(
          _kErrInvalidParams,
          'Invalid transcript segment: $error',
        );
      }
    }
    return out;
  }

  // -------------------------------------------------------------------------
  // Built-in MCP shared browser handoff
  // -------------------------------------------------------------------------

  void _requireBrowserAccessForSession(String sessionId) {
    if (!_sessionHasBrowserAccess(sessionId)) {
      throw const DaemonError(
        kErrUnauthenticated,
        'Shared browser access is not enabled for this project or Buddy. '
        'Enable the Shared Browser MCP server for this scope in MCP settings.',
      );
    }
  }

  Object? _mcpBrowserStatus(String sessionId) {
    _requireBrowserAccessForSession(sessionId);
    return <String, Object?>{'status': _browser.status().toJson()};
  }

  Future<Object?> _mcpBrowserOpenTab(
    String sessionId,
    Map<String, Object?> params,
  ) async {
    _requireBrowserAccessForSession(sessionId);
    final BrowserTab tab = await _browser.createTab(
      url: params['url'] as String?,
    );
    return <String, Object?>{'tab': tab.toJson()};
  }

  Future<Object?> _mcpBrowserRequestAttention(
    String sessionId,
    Map<String, Object?> params,
  ) async {
    _requireBrowserAccessForSession(sessionId);
    final String reason = _requiredString(params, 'reason');
    final String? tabId = params['tabId'] as String?;
    final String? url = params['url'] as String?;
    final bool blocking = (params['blocking'] as bool?) ?? false;
    final ({
      BrowserAttention attention,
      Future<({String outcome, String? note})>? completion,
    })
    request = await _browser.requestAttention(
      reason: reason,
      sessionId: sessionId,
      tabId: tabId,
      url: url,
      blocking: blocking,
    );

    final String? buddyId = _buddyIdFromMcpSession(sessionId);
    if (buddyId != null) {
      await _buddies.emitBrowserAttention(buddyId, request.attention);
      final Buddy? buddy = _buddies.getBuddy(buddyId);
      unawaited(
        _pushNotifier.publishBrowserAttention(
          attention: request.attention,
          buddy: buddy,
        ),
      );
    } else {
      await _engine.emitBrowserAttention(sessionId, request.attention);
      final Session? session = _store.getSession(sessionId);
      unawaited(
        _pushNotifier.publishBrowserAttention(
          attention: request.attention,
          session: session,
        ),
      );
    }

    if (!blocking || request.completion == null) {
      return <String, Object?>{
        'attention': request.attention.toJson(),
        'status': 'requested',
      };
    }

    final ({String outcome, String? note}) resolved = await request.completion!;
    return <String, Object?>{
      'attention': request.attention.toJson(),
      'outcome': resolved.outcome,
      if (resolved.note != null && resolved.note!.isNotEmpty)
        'note': resolved.note,
    };
  }

  Future<Object?> _mcpBrowserReleaseAttention(
    String sessionId,
    Map<String, Object?> params,
  ) async {
    _requireBrowserAccessForSession(sessionId);
    final String attentionId = _requiredString(params, 'attentionId');
    final BrowserAttention? resolved = _browser.resolveAttention(
      attentionId: attentionId,
      outcome: 'done',
    );
    if (resolved != null) {
      await _emitBrowserAttentionResolved(resolved, outcome: 'done');
    }
    return <String, Object?>{'ok': true};
  }

  Future<void> _emitBrowserAttentionResolved(
    BrowserAttention attention, {
    required String outcome,
  }) async {
    final String? sessionId = attention.sessionId;
    if (sessionId == null || sessionId.isEmpty) return;
    final String? buddyId = _buddyIdFromMcpSession(sessionId);
    try {
      if (buddyId != null) {
        await _buddies.emitBrowserAttention(
          buddyId,
          attention,
          resolved: true,
          outcome: outcome,
        );
      } else {
        await _engine.emitBrowserAttention(
          sessionId,
          attention,
          resolved: true,
          outcome: outcome,
        );
      }
    } on Object {
      // Originating session or Buddy may have been deleted.
    }
  }

  // -------------------------------------------------------------------------
  // browser.* RPC methods
  // -------------------------------------------------------------------------

  Future<Object?> _runBrowserRpc(Future<Object?> Function() action) async {
    try {
      return await action();
    } on DaemonError {
      rethrow;
    } on Object catch (error, stack) {
      final String topFrame = stack.toString().split('\n').first.trim();
      stderr.writeln('[browser] RPC error: $error ($topFrame)');
      throw DaemonError(-32010, '$error');
    }
  }

  Object? _browserStatus() => <String, Object?>{
    'status': _browser.status().toJson(),
  };

  Future<Object?> _browserLaunch(Map<String, Object?> params) async {
    final BrowserStatus status = await _browser.ensureRunning(
      profileId: params['profileId'] as String?,
    );
    return <String, Object?>{'status': status.toJson()};
  }

  Future<Object?> _browserStop() async {
    await _browser.stop();
    return <String, Object?>{'ok': true};
  }

  Future<Object?> _browserTabsCreate(Map<String, Object?> params) async {
    final BrowserTab tab = await _browser.createTab(
      url: params['url'] as String?,
    );
    return <String, Object?>{'tab': tab.toJson()};
  }

  Future<Object?> _browserTabsClose(Map<String, Object?> params) async {
    await _browser.closeTab(_requiredString(params, 'targetId'));
    return <String, Object?>{'ok': true};
  }

  Future<Object?> _browserTabsActivate(Map<String, Object?> params) async {
    final BrowserTab tab = await _browser.activateTab(
      _requiredString(params, 'targetId'),
    );
    return <String, Object?>{'tab': tab.toJson()};
  }

  Future<Object?> _browserNavigate(Map<String, Object?> params) async {
    final BrowserTab tab = await _browser.navigate(
      targetId: _requiredString(params, 'targetId'),
      url: params['url'] as String?,
      action: params['action'] as String?,
    );
    return <String, Object?>{'tab': tab.toJson()};
  }

  Future<Object?> _browserSetViewport(Map<String, Object?> params) async {
    final String rawMode = _requiredString(params, 'mode');
    final BrowserViewportMode mode;
    try {
      mode = BrowserViewportMode.parse(rawMode);
    } on FormatException {
      throw DaemonError(_kErrInvalidParams, 'Invalid viewport mode: $rawMode');
    }
    final BrowserTab tab = await _browser.setViewport(
      targetId: _requiredString(params, 'targetId'),
      mode: mode,
      width: _optionalInt(params, 'width'),
      height: _optionalInt(params, 'height'),
      deviceScaleFactor: (params['deviceScaleFactor'] as num?)?.toDouble(),
    );
    return <String, Object?>{'tab': tab.toJson()};
  }

  Future<Object?> _browserSubscribe(
    _Client client,
    Map<String, Object?> params,
  ) async {
    final String targetId = _requiredString(params, 'targetId');
    final int maxWidth = (_optionalInt(params, 'maxWidth') ?? 1280).clamp(
      320,
      2560,
    );
    final int maxHeight = (_optionalInt(params, 'maxHeight') ?? 800).clamp(
      320,
      2560,
    );
    final int quality = (_optionalInt(params, 'quality') ?? 70).clamp(25, 95);
    final int maxFps = (_optionalInt(params, 'maxFps') ?? 12).clamp(1, 30);

    final ({BrowserTab tab, BrowserFrame? frame}) result = await _browser
        .subscribe(
          targetId: targetId,
          subscriber: BrowserTabSubscriber(
            clientId: client.id,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            quality: quality,
            maxFps: maxFps,
            onFrame: (BrowserFrame frame) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.frame', frame.toJson());
            },
            onInputFocus: (BrowserInputFocus focus) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.inputFocus', <String, Object?>{
                'focus': focus.toJson(),
              });
            },
            onDialog: (BrowserDialog dialog) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.dialog', <String, Object?>{
                'dialog': dialog.toJson(),
              });
            },
            onFileChooser: (BrowserFileChooser chooser) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.fileChooser', <String, Object?>{
                'chooser': chooser.toJson(),
              });
            },
            onSelectMenu: (BrowserSelectMenu menu) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.selectMenu', <String, Object?>{
                'menu': menu.toJson(),
              });
            },
            onDownload: (BrowserDownload download) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.download', <String, Object?>{
                'download': download.toJson(),
              });
            },
            onAgentActivity: (BrowserAgentActivity activity) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.agentActivity', <String, Object?>{
                'activity': activity.toJson(),
              });
            },
          ),
        );
    return <String, Object?>{
      'tab': result.tab.toJson(),
      if (result.frame != null) 'frame': result.frame!.toJson(),
    };
  }

  Future<Object?> _browserCompositorSubscribe(
    _Client client,
    Map<String, Object?> params,
  ) async {
    final String targetId = _requiredString(params, 'targetId');
    final int maxWidth = (_optionalInt(params, 'maxWidth') ?? 1280).clamp(
      320,
      2560,
    );
    final int maxHeight = (_optionalInt(params, 'maxHeight') ?? 800).clamp(
      320,
      2560,
    );
    final int quality = (_optionalInt(params, 'quality') ?? 70).clamp(25, 95);
    final int maxFps = (_optionalInt(params, 'maxFps') ?? 12).clamp(1, 30);

    final ({BrowserTab tab, bool compositorActive, BrowserFrame? frame}) result =
        await _browser.subscribeCompositor(
          targetId: targetId,
          subscriber: BrowserTabSubscriber(
            clientId: client.id,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            quality: quality,
            maxFps: maxFps,
            onFrame: (BrowserFrame frame) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.frame', frame.toJson());
            },
            onInputFocus: (BrowserInputFocus focus) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.inputFocus', <String, Object?>{
                'focus': focus.toJson(),
              });
            },
            onDialog: (BrowserDialog dialog) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.dialog', <String, Object?>{
                'dialog': dialog.toJson(),
              });
            },
            onFileChooser: (BrowserFileChooser chooser) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.fileChooser', <String, Object?>{
                'chooser': chooser.toJson(),
              });
            },
            onSelectMenu: (BrowserSelectMenu menu) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.selectMenu', <String, Object?>{
                'menu': menu.toJson(),
              });
            },
            onDownload: (BrowserDownload download) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.download', <String, Object?>{
                'download': download.toJson(),
              });
            },
            onAgentActivity: (BrowserAgentActivity activity) {
              if (!_clients.contains(client)) return;
              client.peer.notify('browser.agentActivity', <String, Object?>{
                'activity': activity.toJson(),
              });
            },
          ),
          onTile: (BrowserTile tile) {
            if (!_clients.contains(client)) return;
            client.peer.notify('browser.tile', tile.toJson());
          },
          onScene: (BrowserSceneCommit scene) {
            if (!_clients.contains(client)) return;
            client.peer.notify('browser.scene', scene.toJson());
          },
          onTilesEvict: (String evictTargetId, List<String> tileIds) {
            if (!_clients.contains(client)) return;
            client.peer.notify('browser.tilesEvict', <String, Object?>{
              'targetId': evictTargetId,
              'tileIds': tileIds,
            });
          },
        );
    return <String, Object?>{
      'tab': result.tab.toJson(),
      'compositorActive': result.compositorActive,
      if (result.frame != null) 'frame': result.frame!.toJson(),
    };
  }

  Future<Object?> _browserCompositorScroll(Map<String, Object?> params) async {
    final String targetId = _requiredString(params, 'targetId');
    final Object? rawX = params['scrollX'];
    final Object? rawY = params['scrollY'];
    if (rawX is! num || rawY is! num) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Missing or invalid scroll coordinates: scrollX, scrollY',
      );
    }
    await _browser.compositorScroll(
      targetId: targetId,
      scrollNodeId: _optionalInt(params, 'scrollNodeId') ?? 0,
      scrollX: rawX.toDouble(),
      scrollY: rawY.toDouble(),
      pageScale: (params['pageScale'] as num?)?.toDouble(),
    );
    return <String, Object?>{};
  }

  Object? _browserCompositorAck(_Client client, Map<String, Object?> params) {
    final String targetId = _requiredString(params, 'targetId');
    final int? seq = _optionalInt(params, 'seq');
    if (seq == null) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: seq',
      );
    }
    _browser.ackCompositorScene(
      clientId: client.id,
      targetId: targetId,
      seq: seq,
    );
    return <String, Object?>{};
  }

  Object? _browserCompositorEvict(
    _Client client,
    Map<String, Object?> params,
  ) {
    _requiredString(params, 'targetId');
    final Object? rawIds = params['tileIds'];
    if (rawIds is! List) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: tileIds',
      );
    }
    final List<String> tileIds = rawIds
        .whereType<String>()
        .where((String id) => id.isNotEmpty)
        .toList(growable: false);
    if (tileIds.isNotEmpty) {
      _browser.reportCompositorEviction(
        clientId: client.id,
        tileIds: tileIds,
      );
    }
    return <String, Object?>{};
  }

  Future<Object?> _browserUnsubscribe(
    _Client client,
    Map<String, Object?> params,
  ) async {
    await _browser.unsubscribe(
      client.id,
      targetId: params['targetId'] as String?,
    );
    return <String, Object?>{'ok': true};
  }

  Object? _browserAckFrame(_Client client, Map<String, Object?> params) {
    final String targetId = _requiredString(params, 'targetId');
    final int? frameId = _optionalInt(params, 'frameId');
    if (frameId == null) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: frameId',
      );
    }
    _browser.ackFrame(
      clientId: client.id,
      targetId: targetId,
      frameId: frameId,
      quality: _optionalInt(params, 'quality'),
    );
    return <String, Object?>{};
  }

  Future<Object?> _browserInputPointer(Map<String, Object?> params) async {
    final String targetId = _requiredString(params, 'targetId');
    final String kind = _requiredString(params, 'kind');
    final Object? rawX = params['x'];
    final Object? rawY = params['y'];
    if (rawX is! num || rawY is! num) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Missing or invalid pointer coordinates: x, y',
      );
    }
    await _browser.dispatchPointer(
      targetId: targetId,
      kind: kind,
      x: rawX.toDouble(),
      y: rawY.toDouble(),
      deltaX: (params['deltaX'] as num?)?.toDouble() ?? 0,
      deltaY: (params['deltaY'] as num?)?.toDouble() ?? 0,
      button: (params['button'] as String?) ?? 'left',
      clickCount: _optionalInt(params, 'clickCount') ?? 1,
      modifiers: _optionalInt(params, 'modifiers') ?? 0,
    );
    return <String, Object?>{};
  }

  Future<Object?> _browserInputKey(Map<String, Object?> params) async {
    await _browser.dispatchKey(
      targetId: _requiredString(params, 'targetId'),
      type: _requiredString(params, 'type'),
      key: params['key'] as String?,
      code: params['code'] as String?,
      text: params['text'] as String?,
      windowsVirtualKeyCode: _optionalInt(params, 'windowsVirtualKeyCode'),
      modifiers: _optionalInt(params, 'modifiers') ?? 0,
    );
    return <String, Object?>{};
  }

  Future<Object?> _browserInputInsertText(Map<String, Object?> params) async {
    final String targetId = _requiredString(params, 'targetId');
    final Object? rawText = params['text'];
    if (rawText is! String) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: text',
      );
    }
    await _browser.insertText(
      targetId: targetId,
      text: rawText,
      replaceAll: (params['replaceAll'] as bool?) ?? false,
    );
    return <String, Object?>{};
  }

  Future<Object?> _browserInputBlur(Map<String, Object?> params) async {
    await _browser.blurInput(_requiredString(params, 'targetId'));
    return <String, Object?>{};
  }

  Future<Object?> _browserDialogHandle(Map<String, Object?> params) async {
    final Object? accept = params['accept'];
    if (accept is! bool) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: accept',
      );
    }
    await _browser.handleDialog(
      targetId: _requiredString(params, 'targetId'),
      accept: accept,
      promptText: params['promptText'] as String?,
    );
    return <String, Object?>{'ok': true};
  }

  Future<Object?> _browserFileChooserRespond(
    Map<String, Object?> params,
  ) async {
    final String targetId = _requiredString(params, 'targetId');
    final int? nodeId = _optionalInt(params, 'backendNodeId');
    if (nodeId == null) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: backendNodeId',
      );
    }
    final List<String> files = <String>[];
    final Object? rawUploadIds = params['uploadIds'];
    if (rawUploadIds is List) {
      for (final Object? rawId in rawUploadIds) {
        if (rawId is! String || rawId.isEmpty) {
          throw const DaemonError(
            _kErrInvalidParams,
            'uploadIds must contain non-empty strings',
          );
        }
        final ({String path, int size}) staged = _engine.uploads.take(rawId);
        files.add(staged.path);
      }
    }
    await _browser.respondFileChooser(
      targetId: targetId,
      backendNodeId: nodeId,
      files: files,
    );
    return <String, Object?>{'ok': true};
  }

  Future<Object?> _browserSelectRespond(Map<String, Object?> params) async {
    final String targetId = _requiredString(params, 'targetId');
    final int? selectId = _optionalInt(params, 'selectId');
    if (selectId == null) {
      throw const DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: selectId',
      );
    }
    List<int>? selectedIndices;
    final Object? rawIndices = params['selectedIndices'];
    if (rawIndices != null) {
      if (rawIndices is! List) {
        throw const DaemonError(
          _kErrInvalidParams,
          'selectedIndices must be a list of integers',
        );
      }
      selectedIndices = <int>[];
      for (final Object? raw in rawIndices) {
        if (raw is! int) {
          throw const DaemonError(
            _kErrInvalidParams,
            'selectedIndices must contain integers',
          );
        }
        selectedIndices.add(raw);
      }
    }
    await _browser.respondSelectMenu(
      targetId: targetId,
      selectId: selectId,
      selectedIndices: selectedIndices,
    );
    return <String, Object?>{'ok': true};
  }

  Future<Object?> _browserAttentionResolve(Map<String, Object?> params) async {
    final String attentionId = _requiredString(params, 'attentionId');
    final String outcome = (params['outcome'] as String?) ?? 'done';
    if (outcome != 'done' && outcome != 'cancel') {
      throw DaemonError(_kErrInvalidParams, 'Invalid outcome: $outcome');
    }
    final BrowserAttention? resolved = _browser.resolveAttention(
      attentionId: attentionId,
      outcome: outcome,
      note: params['note'] as String?,
    );
    if (resolved == null) {
      throw DaemonError(
        kErrNotFound,
        'Unknown browser attention request: $attentionId',
      );
    }
    await _emitBrowserAttentionResolved(resolved, outcome: outcome);
    // For non-blocking handoffs, tapping "Done — Hand back" automatically
    // resumes the originating session or Buddy with a short confirmation note.
    if (!resolved.blocking && outcome == 'done') {
      final String? sessionId = resolved.sessionId;
      if (sessionId != null && sessionId.isNotEmpty) {
        final String extra = (params['note'] as String?)?.trim() ?? '';
        final String resumeText = extra.isEmpty
            ? 'Browser handoff complete (${resolved.reason}). You can continue.'
            : 'Browser handoff complete (${resolved.reason}): $extra';
        final String? buddyId = _buddyIdFromMcpSession(sessionId);
        try {
          if (buddyId != null) {
            await _buddies.sendMessage(buddyId, text: resumeText);
          } else if (_store.getSession(sessionId) != null) {
            await _engine.sendMessage(sessionId, resumeText, queue: true);
          }
        } on Object {
          // Best-effort auto-resume; attention is already resolved.
        }
      }
    }
    return <String, Object?>{'ok': true};
  }

  int? _optionalInt(Map<String, Object?> params, String key) {
    final Object? value = params[key];
    if (value == null) return null;
    if (value is int) return value;
    throw DaemonError(_kErrInvalidParams, 'Invalid integer parameter: $key');
  }

  // -------------------------------------------------------------------------
  // Param helpers
  // -------------------------------------------------------------------------

  String _requiredString(Map<String, Object?> params, String key) {
    final value = params[key];
    if (value is String && value.isNotEmpty) return value;
    throw DaemonError(_kErrInvalidParams, 'Missing or invalid parameter: $key');
  }

  SessionSandboxMode _parseSandboxMode(Object? raw) {
    if (raw is! String) {
      throw DaemonError(
        _kErrInvalidParams,
        'Missing or invalid parameter: sandboxMode',
      );
    }
    try {
      return SessionSandboxMode.parse(raw);
    } on FormatException {
      throw DaemonError(_kErrInvalidParams, 'Invalid sandboxMode: $raw');
    }
  }
}
