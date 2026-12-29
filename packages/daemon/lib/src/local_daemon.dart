/// In-process daemon: the same WebSocket JSON-RPC server, engine, and store
/// as `speeddial serve`, but without the CLI arg parsing, discovery file, or
/// signal handling. The embedding app owns the lifecycle via [start]/[stop].
///
/// Defaults to loopback (`127.0.0.1`) with no auth token (per PROTOCOL.md)
/// on an OS-chosen free port; [start] also accepts a fixed port, a custom
/// bind interface, and a token. A non-loopback bind requires a non-empty
/// token. [port]/[url] are available after [start]. Shares
/// `~/.speeddial/speeddial.db` with the standalone CLI daemon so projects and
/// sessions are visible from both surfaces. Only one daemon may own a database
/// at a time; stop the standalone daemon before starting an embedded one against
/// the same database (or give it a different [start] `dbPath`).
library;

import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'buddy/buddy_engine.dart';
import 'client.dart';
import 'daemon_config.dart';
import 'engine/session_engine.dart';
import 'git/git_service.dart';
import 'git/pr_service.dart';
import 'notifications/push_notifier.dart';
import 'paths.dart';
import 'providers/provider_registry.dart';
import 'server/ws_server.dart';
import 'store/daemon_store.dart';

/// A SpeedDial daemon running in the current process, driven directly by the
/// embedding app instead of the CLI.
class LocalDaemon {
  LocalDaemon._(
    this._server,
    this._engine,
    this._buddies,
    this._pushNotifier,
    this._store,
    this._bindHost,
  );

  final SpeedDialServer _server;
  final SessionEngine _engine;
  final BuddyEngine _buddies;
  final PushNotifier _pushNotifier;
  final DaemonStore _store;
  final String _bindHost;

  /// The bound port (meaningful after [start]).
  int get port => _server.port;

  /// The interface the server is bound to, exactly as requested from
  /// [start] (meaningful after [start]).
  String get host => _bindHost;

  /// `ws://<host>:<port>/ws` — the endpoint URL for a WebSocket client.
  ///
  /// Any-interface binds report a loopback address (`0.0.0.0` → `127.0.0.1`,
  /// `::` → `[::1]`), and IPv6 literals get URL brackets; every other host is
  /// used verbatim.
  String get url => 'ws://${_clientHost(_bindHost)}:${_server.port}$kWsPath';

  static String _clientHost(String bindHost) {
    if (bindHost == '0.0.0.0') return '127.0.0.1';
    if (bindHost == '::') return '[::1]';
    if (bindHost.contains(':')) return '[$bindHost]'; // IPv6 literal
    return bindHost;
  }

  static bool _isLoopback(String host) =>
      host == '127.0.0.1' || host == '::1' || host == 'localhost';

  /// Starts the daemon: opens the store, restores sessions, and binds the
  /// WebSocket server.
  ///
  /// [host] defaults to `127.0.0.1` (loopback, no auth required); any other
  /// interface requires a non-empty [authToken] (matching `speeddial serve`
  /// policy) and throws [ArgumentError] otherwise. [port] defaults to 0
  /// (OS-assigned free port). [dbPath] defaults to
  /// `~/.speeddial/speeddial.db`.
  /// [autoArchiveHours] overrides config.json's inactivity timeout (72 hours
  /// by default). Zero disables automatic archival.
  /// [autoArchiveKeep] overrides the per-project minimum of five unpinned
  /// unarchived sessions. Zero removes the minimum.
  static Future<LocalDaemon> start({
    String host = '127.0.0.1',
    int port = 0,
    String? authToken,
    String? dbPath,
    int? autoArchiveHours,
    int? autoArchiveKeep,
    int? autoSleepMinutes,
  }) async {
    final String token = (authToken ?? '').trim();
    if (!_isLoopback(host) && token.isEmpty) {
      throw ArgumentError.value(
        host,
        'host',
        'binding a non-loopback interface requires a non-empty authToken',
      );
    }
    final DaemonConfig config = DaemonConfig.load(
      autoArchiveHours: autoArchiveHours,
      autoArchiveKeep: autoArchiveKeep,
      autoSleepMinutes: autoSleepMinutes,
    );
    final String resolvedDb =
        dbPath ??
        p.join(
          homeDir() ?? Directory.current.path,
          '.speeddial',
          'speeddial.db',
        );
    Directory(p.dirname(resolvedDb)).createSync(recursive: true);

    final store = DaemonStore.forDaemon(resolvedDb);
    final pushNotifier = PushNotifier(
      store: store,
      relayUrl: config.resolvedPushRelayUrl,
    );
    final providers = ProviderRegistry(
      environmentProvider: store.daemonEnvironment,
    );
    final git = GitService();
    final int effectiveAutoSleepMinutes =
        autoSleepMinutes ??
        store.getAutoSleepMinutes() ??
        config.autoSleepMinutes;
    final engine = SessionEngine(
      store: store,
      providers: providers,
      git: git,
      onTurnComplete: pushNotifier.publishTurnComplete,
      onPermissionRequest: pushNotifier.publishPermissionRequest,
      onTurnError: pushNotifier.publishTurnError,
      autoArchiveAfter: config.autoArchiveAfter,
      autoArchiveKeep: config.autoArchiveKeep,
      autoSleepAfter: Duration(minutes: effectiveAutoSleepMinutes),
    );
    final buddies = BuddyEngine(
      store: store,
      providers: providers,
      onReply: (buddy, text) {
        unawaited(pushNotifier.publishBuddyReply(buddy, text));
      },
      onTurnError: (buddy, message) {
        unawaited(pushNotifier.publishBuddyError(buddy, message));
      },
    );
    final pr = PrService();

    final SpeedDialServer server;
    try {
      await engine.restore();
      await buddies.restore();
      server = await SpeedDialServer.bind(
        host: host,
        port: port,
        engine: engine,
        store: store,
        providers: providers,
        buddies: buddies,
        authToken: token.isEmpty ? null : token,
        git: git,
        pr: pr,
        pushNotifier: pushNotifier,
        browserHeadless: config.browserHeadless,
        browserExecutable: config.browserExecutable,
      );
    } on Object {
      await buddies.dispose();
      await engine.dispose();
      await pushNotifier.drain();
      store.dispose();
      rethrow;
    }

    return LocalDaemon._(server, engine, buddies, pushNotifier, store, host);
  }

  /// Shuts the daemon down: disposes the engine (kills agent processes),
  /// closes the server, disposes the store. Idempotent.
  Future<void> stop() async {
    await _buddies.dispose();
    await _engine.dispose();
    await _pushNotifier.drain();
    await _server.close();
    _store.dispose();
  }
}
