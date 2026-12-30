import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'daemon_client.dart';
import 'daemon_frame_channel.dart';
import 'local_history.dart';
import 'relay_frame_channel.dart';
import 'saved_history_client.dart';
import 'ws_frame_channel.dart';

export 'daemon_frame_channel.dart';

/// Notification feeds belong to the configured endpoint, surviving edits to
/// its connection parameters. Stores may subscribe for the app's lifetime.
class _DaemonNotifications {
  final StreamController<void> resynced = StreamController<void>.broadcast();
  final StreamController<({String sessionId, SessionEvent event})> events =
      StreamController.broadcast();
  final StreamController<Session> sessions =
      StreamController<Session>.broadcast();
  final StreamController<String> git = StreamController<String>.broadcast();
  final StreamController<String> removals =
      StreamController<String>.broadcast();
  final StreamController<void> projects = StreamController<void>.broadcast();
  final StreamController<SessionNote> notes =
      StreamController<SessionNote>.broadcast();
  final StreamController<String> noteRemovals =
      StreamController<String>.broadcast();
  final StreamController<SessionQueue> queues =
      StreamController<SessionQueue>.broadcast();
  final StreamController<DaemonSettings> daemonSettings =
      StreamController<DaemonSettings>.broadcast();
  final StreamController<List<PushDevice>> pushDevices =
      StreamController<List<PushDevice>>.broadcast();
  final StreamController<Buddy> buddies = StreamController<Buddy>.broadcast();
  final StreamController<String> buddyRemovals =
      StreamController<String>.broadcast();
  final StreamController<
    ({String buddyId, int seq, bool visible, SessionEvent event})
  >
  buddyEvents = StreamController.broadcast();
  final StreamController<({String buddyId, List<BuddyMemo> memos})> buddyMemos =
      StreamController.broadcast();
  final StreamController<({String buddyId, List<BuddyWatcher> watchers})>
  buddyWatchers = StreamController.broadcast();
  final StreamController<BrowserStatus> browserStatus =
      StreamController<BrowserStatus>.broadcast();
  final StreamController<BrowserFrame> browserFrames =
      StreamController<BrowserFrame>.broadcast();
  final StreamController<BrowserTile> browserTiles =
      StreamController<BrowserTile>.broadcast();
  final StreamController<BrowserSceneCommit> browserScenes =
      StreamController<BrowserSceneCommit>.broadcast();
  final StreamController<({String targetId, List<String> tileIds})>
  browserTilesEvicted =
      StreamController<({String targetId, List<String> tileIds})>.broadcast();
  final StreamController<BrowserInputFocus> browserInputFocus =
      StreamController<BrowserInputFocus>.broadcast();
  final StreamController<BrowserDialog> browserDialogs =
      StreamController<BrowserDialog>.broadcast();
  final StreamController<BrowserFileChooser> browserFileChoosers =
      StreamController<BrowserFileChooser>.broadcast();
  final StreamController<BrowserSelectMenu> browserSelectMenus =
      StreamController<BrowserSelectMenu>.broadcast();
  final StreamController<BrowserDownload> browserDownloads =
      StreamController<BrowserDownload>.broadcast();
  final StreamController<BrowserAgentActivity> browserAgentActivities =
      StreamController<BrowserAgentActivity>.broadcast();

  Future<void> close() async {
    await browserAgentActivities.close();
    await browserDownloads.close();
    await browserSelectMenus.close();
    await browserFileChoosers.close();
    await browserDialogs.close();
    await browserInputFocus.close();
    await browserTilesEvicted.close();
    await browserScenes.close();
    await browserTiles.close();
    await browserFrames.close();
    await browserStatus.close();
    await buddyWatchers.close();
    await buddyMemos.close();
    await buddyEvents.close();
    await buddyRemovals.close();
    await buddies.close();
    await pushDevices.close();
    await daemonSettings.close();
    await notes.close();
    await noteRemovals.close();
    await queues.close();
    await sessions.close();
    await git.close();
    await events.close();
    await removals.close();
    await projects.close();
    await resynced.close();
  }
}

/// Live [DaemonClient] speaking PROTOCOL.md's JSON-RPC 2.0 envelope over a
/// WebSocket. Transport uses a per-attempt native `dart:io` WebSocket on
/// native platforms (with bounded connect timeout, force-abortable handshakes,
/// and protocol pings) and `package:web_socket_channel` on web; decoded frames
/// are fed to an [RpcPeer].
///
/// [connect] must be called before use: the client authenticates first when a
/// [token] is configured and then switches `connState` to connected. Socket
/// drops (server close or network error) and failed initial connects alike
/// are retried with exponential backoff starting at [reconnectBase] (doubling
/// per attempt, capped at 15s); after each successful connect that followed
/// a failure the client re-authenticates and emits on [resynced] so stores
/// can backfill history missed while offline. [retryNow] resets the backoff,
/// aborts any hung in-flight attempt, and retries immediately.
///
/// Live notifications are broadcast without buffering: a session that nobody
/// is watching simply loses its events (stores watch deliberately and recover
/// through [resynced] + `history()`).
class WsDaemonClient implements DaemonClient, SavedHistoryClient {
  WsDaemonClient({
    required this.url,
    this.token,
    this.localHistory,
    DaemonFrameChannelFactory? channelFactory,
    // The explicit initializers (rather than `this.` formals) keep each
    // field's default next to its declaration.
    Duration reconnectBase = const Duration(milliseconds: 500),
    Duration? livenessProbeTimeout,
    Duration connectTimeout = const Duration(seconds: 10),
    Duration? pingInterval = const Duration(seconds: 25),
    this.historyDetail = SessionHistoryDetail.full,
  }) : _notifications = _DaemonNotifications(),
       _channelFactory =
           channelFactory ??
           ((Uri uri) => connectWebSocketFrameChannel(
             uri,
             connectTimeout: connectTimeout,
             pingInterval: pingInterval,
           )),
       reconnectBase = reconnectBase, // ignore: prefer_initializing_formals
       // Relay hops traverse a hibernatable Cloudflare Durable Object plus the
       // daemon's outbound link, so allow a wider liveness window on app resume
       // than a direct loopback/LAN socket.
       livenessProbeTimeout =
           livenessProbeTimeout ??
           (RelayAddress.isRelayEndpointUrl(url)
               ? const Duration(seconds: 8)
               : const Duration(seconds: 3)),
       connectTimeout = connectTimeout, // ignore: prefer_initializing_formals
       pingInterval = pingInterval; // ignore: prefer_initializing_formals

  WsDaemonClient._replacement(
    WsDaemonClient previous, {
    required this.url,
    this.token,
  }) : _notifications = previous._notifications,
       _channelFactory = previous._channelFactory,
       reconnectBase = previous.reconnectBase,
       livenessProbeTimeout = previous.livenessProbeTimeout,
       connectTimeout = previous.connectTimeout,
       pingInterval = previous.pingInterval,
       historyDetail = previous.historyDetail,
       localHistory = previous.localHistory {
    _resyncNeeded = true;
  }

  final LocalHistory? localHistory;
  Object? historyCacheError;
  void _cacheEvent(String id, SessionEvent event) {
    final cache = localHistory;
    if (cache != null) _cacheOperation(cache.record(id, event));
  }

  void _cacheOperation(Future<void> operation) {
    unawaited(
      operation.catchError((Object error) {
        historyCacheError = error;
        debugPrint('Offline history: $error');
      }),
    );
  }

  final _DaemonNotifications _notifications;
  bool _ownsNotifications = true;

  /// Replaces the connection while keeping existing store subscriptions alive.
  /// The next successful connect backfills state missed during the edit.
  /// This instance is disposed and notification ownership moves to the result.
  WsDaemonClient reconfigured({required String url, String? token}) {
    if (_disposed) throw StateError('Daemon client is disposed');
    final WsDaemonClient replacement = WsDaemonClient._replacement(
      this,
      url: url,
      token: token,
    );
    _ownsNotifications = false;
    unawaited(dispose());
    return replacement;
  }

  /// WebSocket endpoint, e.g. `ws://127.0.0.1:7331/ws`.
  final String url;

  /// Token for `auth.authenticate`; null means the daemon requires none
  /// (loopback per PROTOCOL.md).
  final String? token;

  final DaemonFrameChannelFactory _channelFactory;

  /// Delay of the first reconnect attempt; every retry doubles this,
  /// capped at 15 seconds.
  final Duration reconnectBase;

  /// How long [verifyLiveness] waits for the daemon to answer its probe
  /// before declaring the socket half-dead (see there).
  final Duration livenessProbeTimeout;

  /// Maximum time allowed for each connection phase (socket handshake and
  /// `auth.authenticate`) before tearing down and retrying. Bounds stalls
  /// caused by silent packet drops during mobile backgrounding or handoffs.
  final Duration connectTimeout;

  /// Native WebSocket keepalive ping interval; null disables protocol pings.
  final Duration? pingInterval;

  /// Projection requested for persisted history pages. Compact targets use
  /// summary events while desktop/mobile retain the full payload by default.
  final SessionHistoryDetail historyDetail;

  /// Live connection state; drive UI/status off this (or [isConnected]).
  /// Starts at [DaemonConnectionState.connecting].
  final ValueNotifier<DaemonConnectionState> connState =
      ValueNotifier<DaemonConnectionState>(DaemonConnectionState.connecting);

  /// Emits after reconnects, including the first connect after an endpoint edit.
  StreamController<void> get _resyncController => _notifications.resynced;

  /// Every decoded `session.event` notification, keyed by session id.
  StreamController<({String sessionId, SessionEvent event})>
  get _sessionEventFeed => _notifications.events;
  StreamController<Session> get _sessionUpdatesController =>
      _notifications.sessions;

  StreamController<String> get _gitChangedController => _notifications.git;

  StreamController<String> get _sessionRemovalsController =>
      _notifications.removals;

  StreamController<void> get _projectsChangedController =>
      _notifications.projects;

  static const Duration _maxReconnectDelay = Duration(seconds: 15);
  static const Duration _gracefulCloseTimeout = Duration(seconds: 2);

  DaemonFrameChannel? _channel;

  /// Whether [_channel] has completed its connect handshake (`ready`). Only
  /// an established channel gets a graceful (awaited) close on disposal;
  /// failed, timed-out, or aborted channels are released without awaiting.
  bool _socketReady = false;
  RpcPeer? _peer;
  StreamSubscription<dynamic>? _socketSub;
  StreamSubscription<RpcNotification>? _notificationSub;
  Timer? _reconnectTimer;
  Timer? _connectTimer;
  Future<void>? _inFlightConnect;
  Future<void>? _inFlightProbe;

  /// Monotonically incremented on each connect attempt, forced retry, liveness
  /// teardown, and disposal so an abandoned attempt can never clobber a newer
  /// connection's socket, state, or retry timer.
  int _connectEpoch = 0;

  /// Completed when the active establish attempt is superseded by [retryNow]
  /// or [dispose], unblocking any hung handshake or auth call immediately.
  Completer<void>? _attemptAbort;

  /// Completed by the next inbound frame while [verifyLiveness] is probing.
  Completer<void>? _inboundFrame;
  bool _establishing = false;
  int _reconnectAttempt = 0;

  /// Set by any connect failure or socket drop; the next successful
  /// establish emits [resynced] (stores may have missed events meanwhile)
  /// and clears it. Keeps the very first clean connect from emitting.
  bool _resyncNeeded = false;
  bool _disposed = false;

  // ---------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------

  /// Opens the socket (authenticating when [token] is set) and switches
  /// [connState] to connected. Idempotent: joins any connection attempt
  /// already in flight (including an automatic reconnect), or is a no-op when
  /// the client is already connected. A failed auth (or any other
  /// initial-connect failure) propagates as a [DaemonError] and leaves
  /// [connState] at [DaemonConnectionState.failed], with the backoff retry
  /// armed — the state self-heals to connected once the daemon answers.
  Future<void> connect() => _startEstablish(initial: true);

  Future<void> _startEstablish({
    required bool initial,
    bool forceRestart = false,
  }) {
    if (_disposed) return Future<void>.value();
    if (!forceRestart) {
      final Future<void>? inFlight = _inFlightConnect;
      if (inFlight != null) return inFlight;
    }
    if (connState.value == DaemonConnectionState.connected &&
        _channel != null &&
        _socketReady &&
        _peer != null) {
      return Future<void>.value();
    }
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (forceRestart) {
      _abortInFlightAttempt();
    }
    final int epoch = ++_connectEpoch;
    final Completer<void> abort = Completer<void>();
    _attemptAbort = abort;
    late final Future<void> attempt;
    attempt = _establish(epoch: epoch, initial: initial, abort: abort)
        .whenComplete(() {
          if (identical(_inFlightConnect, attempt)) _inFlightConnect = null;
          if (identical(_attemptAbort, abort)) _attemptAbort = null;
        });
    _inFlightConnect = attempt;
    return attempt;
  }

  /// Aborts any active establish attempt synchronously so a replacement
  /// attempt can start right away without waiting on a wedged handshake.
  void _abortInFlightAttempt() {
    _connectTimer?.cancel();
    _connectTimer = null;
    final Completer<void>? abort = _attemptAbort;
    _attemptAbort = null;
    if (abort != null && !abort.isCompleted) {
      abort.complete();
    }
    _establishing = false;
    unawaited(_tearDownSocket(graceful: false));
  }

  /// Races [operation] against [abort] and [connectTimeout] using a timer that
  /// is cancelled synchronously on completion, abort, or disposal.
  Future<T> _awaitConnectPhase<T>(
    Future<T> operation, {
    required Completer<void> abort,
    required String phase,
  }) {
    final Completer<T> result = Completer<T>();
    _connectTimer?.cancel();
    late final Timer timer;
    timer = Timer(connectTimeout, () {
      if (identical(_connectTimer, timer)) _connectTimer = null;
      if (!result.isCompleted) {
        result.completeError(
          TimeoutException('Daemon $phase timed out', connectTimeout),
        );
      }
    });
    _connectTimer = timer;
    void finish() {
      timer.cancel();
      if (identical(_connectTimer, timer)) _connectTimer = null;
    }

    operation.then(
      (T value) {
        finish();
        if (!result.isCompleted) result.complete(value);
      },
      onError: (Object error, StackTrace stackTrace) {
        finish();
        if (!result.isCompleted) result.completeError(error, stackTrace);
      },
    );
    abort.future.then((void _) {
      finish();
      if (!result.isCompleted) {
        result.completeError(const DaemonConnectionError('connect aborted'));
      }
    });
    return result.future;
  }

  /// Establishes one connection. [initial] distinguishes the user-visible
  /// first connect (failures propagate, state ends `failed`) from automatic
  /// reconnects (failures only schedule another backoff retry). Either way a
  /// failure arms the backoff timer, so a `failed` initial connect still
  /// self-heals once the daemon comes up.
  Future<void> _establish({
    required int epoch,
    required bool initial,
    required Completer<void> abort,
  }) async {
    await _establishAttempt(epoch: epoch, initial: initial, abort: abort);
    if (!_disposed && epoch != _connectEpoch) {
      final Future<void>? replacement = _inFlightConnect;
      if (replacement != null) return replacement;
    }
  }

  Future<void> _establishAttempt({
    required int epoch,
    required bool initial,
    required Completer<void> abort,
  }) async {
    if (_disposed || epoch != _connectEpoch) return;
    _establishing = true;
    try {
      connState.value = initial
          ? DaemonConnectionState.connecting
          : DaemonConnectionState.reconnecting;
      await _openSocket(epoch: epoch, abort: abort);
      if (_disposed || epoch != _connectEpoch) return;
      final String? token = this.token;
      if (token != null) {
        final Future<Object?> authCall = _peer!.call(
          'auth.authenticate',
          <String, Object?>{'token': token},
        );
        await _awaitConnectPhase<Object?>(
          authCall,
          abort: abort,
          phase: 'authentication',
        );
        if (_disposed || epoch != _connectEpoch) return;
      }
      if (_disposed || epoch != _connectEpoch) return;
      connState.value = DaemonConnectionState.connected;
      _reconnectAttempt = 0;
      // Stores may already be displaying disk snapshots while the first
      // connection opens; they need authoritative catch-up on that connect too.
      if (!initial || _resyncNeeded || localHistory != null) {
        // Back on the wire after a gap: stores backfill what they missed
        // while offline (or while the first connect was failing).
        _resyncNeeded = false;
        _resyncController.add(null);
      }
    } on Object {
      if (_disposed || epoch != _connectEpoch) return;
      _resyncNeeded = true;
      await _tearDownSocket(graceful: false);
      if (_disposed || epoch != _connectEpoch) return;
      _scheduleReconnect();
      if (initial) connState.value = DaemonConnectionState.failed;
      rethrow;
    } finally {
      if (epoch == _connectEpoch) {
        _establishing = false;
      }
    }
  }

  /// Closes the current socket and its peer, if any. Idempotent; safe to run
  /// when the transport already shut the channel down on its own.
  ///
  /// Every live field is captured and cleared synchronously before any `await`
  /// so an older teardown can never clobber a replacement connection. When
  /// [graceful] is false (failed, timed-out, or aborted connections), the
  /// underlying channel closes without awaiting so a dead peer never stalls
  /// reconnection.
  Future<void> _tearDownSocket({bool graceful = true}) async {
    final DaemonFrameChannel? channel = _channel;
    final bool established = _socketReady;
    final StreamSubscription<RpcNotification>? notificationSub =
        _notificationSub;
    final StreamSubscription<dynamic>? socketSub = _socketSub;
    final RpcPeer? peer = _peer;
    _channel = null;
    _socketReady = false;
    _notificationSub = null;
    _socketSub = null;
    _peer = null;
    final bool awaitClose = graceful && established;
    if (channel != null && !awaitClose) {
      // The channel never completed its handshake or is already known dead:
      // start closing immediately without awaiting so any wedged HttpClient
      // aborts synchronously and reconnection never stalls.
      unawaited(_closeQuietly(channel));
    }
    if (notificationSub != null) await notificationSub.cancel();
    if (socketSub != null) await socketSub.cancel();
    if (peer != null) await peer.close();
    if (channel != null && awaitClose) {
      // The handshake completed, so a close frame normally round-trips quickly;
      // bound it anyway so disposal never hangs on a half-dead peer.
      try {
        await channel.close().timeout(_gracefulCloseTimeout);
      } on Object {
        // Already closed by the transport or peer unreachable.
      }
    }
  }

  /// Best-effort close that never blocks or propagates.
  Future<void> _closeQuietly(DaemonFrameChannel channel) async {
    try {
      await channel.close();
    } on Object {
      // The socket was never established or already closed; nothing to clean up.
    }
  }

  /// Opens a fresh socket and attaches a fresh [RpcPeer] to it.
  Future<void> _openSocket({
    required int epoch,
    required Completer<void> abort,
  }) async {
    final Uri uri = Uri.parse(url);
    final DaemonFrameChannel channel;
    if (uri.scheme == kRelayEndpointScheme) {
      final RelayAddress relayAddress = RelayAddress.parseEndpointUri(uri);
      channel = NoiseRelayFrameChannel(
        address: relayAddress,
        rawChannelFactory: _channelFactory,
        pingInterval: pingInterval,
      );
    } else if (uri.scheme == 'ws' || uri.scheme == 'wss') {
      channel = _channelFactory(uri);
    } else {
      throw ArgumentError.value(
        url,
        'url',
        'Daemon URL must use ws://, wss://, or $kRelayEndpointScheme://',
      );
    }
    _channel = channel;
    final Future<void> ready = channel.ready;
    // If the handshake resolves or errors after a timeout or forced retry,
    // close the orphaned socket quietly and absorb any late error.
    unawaited(
      ready.then(
        (void _) {
          if (_disposed ||
              epoch != _connectEpoch ||
              !identical(_channel, channel)) {
            unawaited(_closeQuietly(channel));
          }
        },
        onError: (Object _) {
          // Handled by the active attempt or ignored once superseded.
        },
      ),
    );
    await _awaitConnectPhase<void>(ready, abort: abort, phase: 'handshake');
    if (_disposed || epoch != _connectEpoch || !identical(_channel, channel)) {
      unawaited(_closeQuietly(channel));
      return;
    }
    _socketReady = true;
    final RpcPeer? previousPeer = _peer;
    _peer = null;
    unawaited(previousPeer?.close());
    final StreamSubscription<RpcNotification>? previousNotificationSub =
        _notificationSub;
    _notificationSub = null;
    if (previousNotificationSub != null) {
      await previousNotificationSub.cancel();
    }
    if (_disposed || epoch != _connectEpoch || !identical(_channel, channel)) {
      unawaited(_closeQuietly(channel));
      return;
    }

    final StreamController<Object?> incoming = StreamController<Object?>();
    final RpcPeer peer = RpcPeer(
      incoming: incoming.stream,
      send: (Object? message) {
        try {
          channel.add(jsonEncode(message));
        } on Object {
          // Socket may be closing underneath; the drop handler covers it.
        }
      },
    );
    _peer = peer;
    _notificationSub = peer.notifications.listen(_handleNotification);
    _socketSub = channel.stream.listen(
      (Object? data) {
        final Completer<void>? inbound = _inboundFrame;
        if (inbound != null && !inbound.isCompleted) inbound.complete();
        if (data is String) {
          try {
            incoming.add(jsonDecode(data));
          } on FormatException {
            // Malformed frame: ignore, mirroring RpcPeer's tolerance.
          }
        }
      },
      onError: (Object error) {
        _handleSocketClosed(
          channel,
          error: DaemonConnectionError(_transportErrorText(error)),
        );
        unawaited(incoming.close());
      },
      onDone: () {
        _handleSocketClosed(channel);
        unawaited(incoming.close());
      },
    );
  }

  /// The socket ended or errored: unblock pending calls and schedule a
  /// reconnect. During an in-flight [connect]/[reconnect] the establish flow
  /// itself disposes of the failure, so it does nothing here.
  void _handleSocketClosed(
    DaemonFrameChannel source, {
    DaemonConnectionError error = const DaemonConnectionError('peer closed'),
  }) {
    if (_disposed || !identical(_channel, source)) return;
    _channel = null;
    _socketReady = false;
    unawaited(_peer?.close(error));
    if (_establishing) return;
    _resyncNeeded = true;
    connState.value = DaemonConnectionState.reconnecting;
    _scheduleReconnect();
  }

  static String _transportErrorText(Object error) {
    if (error is PlatformException) {
      final String? message = error.message?.trim();
      return message == null || message.isEmpty ? error.code : message;
    }
    if (error is DaemonError) return error.message;
    return error.toString();
  }

  /// Arms the exponential-backoff retry timer. base * 2^n, capped at 15s.
  /// Touches no state: the caller owns the visible state (`reconnecting` for
  /// a dropped socket, `failed` until the retry starts for an initial
  /// connect), and the attempt itself flips to `reconnecting` when it runs.
  void _scheduleReconnect() {
    if (_disposed) return;
    final int attempt = _reconnectAttempt++;
    var ms = reconnectBase.inMilliseconds;
    for (
      var i = 0;
      i < attempt && ms < _maxReconnectDelay.inMilliseconds;
      i++
    ) {
      ms *= 2;
    }
    if (ms > _maxReconnectDelay.inMilliseconds) {
      ms = _maxReconnectDelay.inMilliseconds;
    }
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(milliseconds: ms < 1 ? 1 : ms), () {
      if (_disposed || _establishing) return;
      // A manual connect() may have won the race since this was scheduled.
      if (connState.value == DaemonConnectionState.connected) return;
      // Automatic retries are best-effort, but they still occupy the shared
      // single-flight future so a foreground action can join this exact
      // attempt instead of opening a competing socket.
      unawaited(
        _startEstablish(initial: false).catchError((Object _) {
          // The failed attempt scheduled the next retry before rethrowing.
        }),
      );
    });
  }

  @override
  bool get isConnected => connState.value == DaemonConnectionState.connected;

  /// Manual retry and resume hook: cancels any pending backoff attempt,
  /// resets the backoff counter, aborts any hung in-flight attempt (such as a
  /// handshake stalled while Android suspended or switched networks), and
  /// reconnects immediately. No-op when disposed or already connected.
  void retryNow() {
    if (_disposed) return;
    if (connState.value == DaemonConnectionState.connected) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempt = 0;
    unawaited(
      _startEstablish(initial: true, forceRestart: true).catchError((Object _) {
        // The failed attempt scheduled the next retry before rethrowing.
      }),
    );
  }

  /// Probes a socket that believes itself connected and tears it down when
  /// the daemon does not answer within [livenessProbeTimeout].
  ///
  /// Device suspend can kill the TCP connection without delivering a close
  /// event: [connState] then stays `connected` while every call hangs and
  /// no resync ever runs. Call this on app resume; a failed probe flips to
  /// [DaemonConnectionState.reconnecting] and arms the backoff retry, whose
  /// successful establish emits [resynced] like any other reconnect. A
  /// merely slow answer is treated as dead too — the reconnect it triggers
  /// is cheap, unlike a stale socket. `daemon.info` is answered pre-auth,
  /// so the probe works even if the daemon forgot the authentication.
  ///
  /// Any inbound frame during the probe also proves the socket alive: the
  /// probe's answer can queue behind large responses (e.g. download chunks
  /// that resume when a native save dialog hands focus back), and tearing
  /// that socket down would fail the healthy transfer with "peer closed".
  Future<void> verifyLiveness() {
    if (_disposed || connState.value != DaemonConnectionState.connected) {
      return Future<void>.value();
    }
    final Future<void>? inFlight = _inFlightProbe;
    if (inFlight != null) return inFlight;
    final RpcPeer? peer = _peer;
    if (peer == null || !_socketReady) return Future<void>.value();
    final int epoch = _connectEpoch;
    late final Future<void> probe;
    probe = _runLivenessProbe(peer: peer, epoch: epoch).whenComplete(() {
      if (identical(_inFlightProbe, probe)) _inFlightProbe = null;
    });
    _inFlightProbe = probe;
    return probe;
  }

  Future<void> _runLivenessProbe({
    required RpcPeer peer,
    required int epoch,
  }) async {
    final Completer<void> inbound = Completer<void>();
    _inboundFrame = inbound;
    try {
      await Future.any<Object?>(<Future<Object?>>[
        peer.call('daemon.info'),
        inbound.future,
      ]).timeout(livenessProbeTimeout);
    } on Object {
      // A genuine drop or reconnect raced the probe: its handler already tore
      // the socket down and armed its own reconnect; do not double up.
      if (_disposed ||
          epoch != _connectEpoch ||
          connState.value != DaemonConnectionState.connected) {
        return;
      }
      final int teardownEpoch = ++_connectEpoch;
      _resyncNeeded = true;
      _reconnectAttempt = 0;
      connState.value = DaemonConnectionState.reconnecting;
      await _tearDownSocket(graceful: false);
      if (_disposed || teardownEpoch != _connectEpoch) return;
      _scheduleReconnect();
    } finally {
      if (identical(_inboundFrame, inbound)) _inboundFrame = null;
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _connectEpoch++;
    _connectTimer?.cancel();
    _connectTimer = null;
    final Completer<void>? abort = _attemptAbort;
    _attemptAbort = null;
    if (abort != null && !abort.isCompleted) {
      abort.complete();
    }
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _tearDownSocket();
    if (_ownsNotifications) await _notifications.close();
    connState.dispose();
  }

  // ---------------------------------------------------------------------
  // Inbound notifications
  // ---------------------------------------------------------------------

  void _handleNotification(RpcNotification notification) {
    if (_disposed) return;
    final Map<String, Object?> params = notification.params;
    switch (notification.method) {
      case 'session.event':
        final Object? sessionId = params['sessionId'];
        final Object? event = params['event'];
        if (sessionId is String && event is Map) {
          // The daemon stamps seq/timestamp into the event itself; fall back
          // to the envelope-level fields for lenient servers.
          final Map<String, Object?> eventJson = Map<String, Object?>.from(
            event,
          );
          eventJson.putIfAbsent('seq', () => params['seq']);
          eventJson.putIfAbsent('timestamp', () => params['timestamp']);
          try {
            final decoded = SessionEvent.fromJson(eventJson);
            _sessionEventFeed.add((sessionId: sessionId, event: decoded));
            _cacheEvent(sessionId, decoded);
          } on Object {
            // Malformed event: drop rather than kill the notification feed.
          }
        }
      case 'session.created':
      case 'session.updated':
        // Decode the full snapshot, including optional preparationStep.
        final Object? session = params['session'];
        if (session is Map) {
          try {
            final decoded = Session.fromJson(
              Map<String, Object?>.from(session),
            );
            _sessionUpdatesController.add(decoded);
            if (localHistory != null) {
              _cacheOperation(
                localHistory!.writeIndex('sessions', [decoded.toJson()]),
              );
            }
          } on Object {
            // Malformed session: drop.
          }
        }
      case 'session.removed':
        final Object? sessionId = params['sessionId'];
        if (sessionId is String) {
          _sessionRemovalsController.add(sessionId);
          if (localHistory != null) {
            _cacheOperation(
              localHistory!.writeIndex('sessions', [], removeId: sessionId),
            );
          }
          if (localHistory != null) {
            _cacheOperation(localHistory!.remove(sessionId));
          }
        }
      case 'session.queue':
        final Object? queue = params['queue'];
        if (queue is Map) {
          try {
            _notifications.queues.add(
              SessionQueue.fromJson(Map<String, Object?>.from(queue)),
            );
          } on Object {
            // Malformed queue: drop.
          }
        }
      case 'git.changed':
        final Object? projectId = params['projectId'];
        if (projectId is String) {
          _gitChangedController.add(projectId);
        }
      case 'projects.changed':
        _projectsChangedController.add(null);
      case 'daemon.settingsUpdated':
        final Object? settings = params['settings'];
        if (settings is Map) {
          try {
            _notifications.daemonSettings.add(
              DaemonSettings.fromJson(Map<String, Object?>.from(settings)),
            );
          } on Object {
            // Malformed settings: drop.
          }
        }
      case 'push.devicesUpdated':
        final Object? devices = params['devices'];
        if (devices is List) {
          try {
            _notifications.pushDevices.add(
              devices
                  .map(
                    (Object? item) => PushDevice.fromJson(
                      Map<String, Object?>.from(item! as Map),
                    ),
                  )
                  .toList(growable: false),
            );
          } on Object {
            // Malformed push device list: drop.
          }
        }
      case 'note.updated':
        final Object? note = params['note'];
        if (note is Map) {
          try {
            _notifications.notes.add(
              SessionNote.fromJson(note.cast<String, Object?>()),
            );
          } on Object {
            // Malformed note: drop.
          }
        }
      case 'note.removed':
        final Object? noteId = params['noteId'];
        if (noteId is String) {
          _notifications.noteRemovals.add(noteId);
        }
      case 'buddy.created':
      case 'buddy.updated':
        final Object? buddy = params['buddy'];
        if (buddy is Map) {
          try {
            _notifications.buddies.add(
              Buddy.fromJson(Map<String, Object?>.from(buddy)),
            );
          } on Object {
            // Malformed buddy: drop.
          }
        }
      case 'buddy.removed':
        final Object? buddyId = params['buddyId'];
        if (buddyId is String) {
          _notifications.buddyRemovals.add(buddyId);
        }
      case 'buddy.event':
        final Object? buddyId = params['buddyId'];
        final Object? event = params['event'];
        if (buddyId is String && event is Map) {
          final Map<String, Object?> eventJson = Map<String, Object?>.from(
            event,
          );
          eventJson.putIfAbsent('seq', () => params['seq']);
          try {
            final SessionEvent decoded = SessionEvent.fromJson(eventJson);
            final int seq = (params['seq'] as int?) ?? decoded.seq ?? 0;
            final bool visible = params['visible'] as bool? ?? true;
            _notifications.buddyEvents.add((
              buddyId: buddyId,
              seq: seq,
              visible: visible,
              event: decoded,
            ));
          } on Object {
            // Malformed buddy event: drop.
          }
        }
      case 'buddy.memosUpdated':
        final Object? buddyId = params['buddyId'];
        final Object? rawMemos = params['memos'];
        if (buddyId is String && rawMemos is List) {
          try {
            final List<BuddyMemo> memos = <BuddyMemo>[
              for (final Object? item in rawMemos)
                if (item is Map)
                  BuddyMemo.fromJson(Map<String, Object?>.from(item)),
            ];
            _notifications.buddyMemos.add((buddyId: buddyId, memos: memos));
          } on Object {
            // Malformed memo update: drop.
          }
        }
      case 'buddy.watchersUpdated':
        final Object? buddyId = params['buddyId'];
        final Object? rawWatchers = params['watchers'];
        if (buddyId is String && rawWatchers is List) {
          final List<BuddyWatcher> watchers = <BuddyWatcher>[];
          for (final Object? item in rawWatchers) {
            if (item is! Map) continue;
            try {
              watchers.add(
                BuddyWatcher.fromJson(Map<String, Object?>.from(item)),
              );
            } on Object {
              // Skip individual unrecognized/malformed watchers rather than
              // dropping the whole list.
            }
          }
          _notifications.buddyWatchers.add((
            buddyId: buddyId,
            watchers: watchers,
          ));
        }
      case 'browser.status':
        final Object? rawStatus = params['status'];
        if (rawStatus is Map) {
          try {
            _notifications.browserStatus.add(
              BrowserStatus.fromJson(Map<String, Object?>.from(rawStatus)),
            );
          } on Object {
            // Malformed status: drop.
          }
        }
      case 'browser.frame':
        try {
          _notifications.browserFrames.add(BrowserFrame.fromJson(params));
        } on Object {
          // Malformed frame: drop.
        }
      case 'browser.tile':
        try {
          _notifications.browserTiles.add(BrowserTile.fromJson(params));
        } on Object {
          // Malformed tile: drop.
        }
      case 'browser.scene':
        try {
          _notifications.browserScenes.add(BrowserSceneCommit.fromJson(params));
        } on Object {
          // Malformed scene commit: drop.
        }
      case 'browser.tilesEvict':
        final String? targetId = params['targetId'] as String?;
        final Object? rawIds = params['tileIds'];
        if (targetId != null && rawIds is List) {
          _notifications.browserTilesEvicted.add((
            targetId: targetId,
            tileIds: rawIds.whereType<String>().toList(growable: false),
          ));
        }
      case 'browser.inputFocus':
        final Object? rawFocus = params['focus'];
        if (rawFocus is Map) {
          try {
            _notifications.browserInputFocus.add(
              BrowserInputFocus.fromJson(Map<String, Object?>.from(rawFocus)),
            );
          } on Object {
            // Malformed focus: drop.
          }
        }
      case 'browser.dialog':
        final Object? rawDialog = params['dialog'];
        if (rawDialog is Map) {
          try {
            _notifications.browserDialogs.add(
              BrowserDialog.fromJson(Map<String, Object?>.from(rawDialog)),
            );
          } on Object {
            // Malformed dialog: drop.
          }
        }
      case 'browser.fileChooser':
        final Object? rawChooser = params['chooser'];
        if (rawChooser is Map) {
          try {
            _notifications.browserFileChoosers.add(
              BrowserFileChooser.fromJson(
                Map<String, Object?>.from(rawChooser),
              ),
            );
          } on Object {
            // Malformed file chooser: drop.
          }
        }
      case 'browser.selectMenu':
        final Object? rawMenu = params['menu'];
        if (rawMenu is Map) {
          try {
            _notifications.browserSelectMenus.add(
              BrowserSelectMenu.fromJson(Map<String, Object?>.from(rawMenu)),
            );
          } on Object {
            // Malformed select menu: drop.
          }
        }
      case 'browser.download':
        final Object? rawDownload = params['download'];
        if (rawDownload is Map) {
          try {
            _notifications.browserDownloads.add(
              BrowserDownload.fromJson(Map<String, Object?>.from(rawDownload)),
            );
          } on Object {
            // Malformed download: drop.
          }
        }
      case 'browser.agentActivity':
        final Object? rawActivity = params['activity'];
        if (rawActivity is Map) {
          try {
            _notifications.browserAgentActivities.add(
              BrowserAgentActivity.fromJson(
                Map<String, Object?>.from(rawActivity),
              ),
            );
          } on Object {
            // Malformed agent activity: drop.
          }
        }
    }
  }

  // ---------------------------------------------------------------------
  // Live streams
  // ---------------------------------------------------------------------

  @override
  Stream<SessionEvent> sessionEvents(String sessionId) => _sessionEventFeed
      .stream
      .where(
        (({String sessionId, SessionEvent event}) entry) =>
            entry.sessionId == sessionId,
      )
      .map((({String sessionId, SessionEvent event}) entry) => entry.event);

  @override
  Stream<Session> get sessionUpdates => _sessionUpdatesController.stream;

  @override
  Stream<Buddy> get buddyUpdates => _notifications.buddies.stream;

  @override
  Stream<String> get buddyRemovals => _notifications.buddyRemovals.stream;

  @override
  Stream<({int seq, bool visible, SessionEvent event})> buddyEvents(
    String buddyId,
  ) => _notifications.buddyEvents.stream
      .where((entry) => entry.buddyId == buddyId)
      .map(
        (entry) => (seq: entry.seq, visible: entry.visible, event: entry.event),
      );

  @override
  Stream<({String buddyId, List<BuddyMemo> memos})> get buddyMemosUpdates =>
      _notifications.buddyMemos.stream;

  @override
  Stream<({String buddyId, List<BuddyWatcher> watchers})>
  get buddyWatchersUpdates => _notifications.buddyWatchers.stream;

  @override
  bool get isRelay => RelayAddress.isRelayEndpointUrl(url);

  @override
  Stream<BrowserStatus> get browserStatusUpdates =>
      _notifications.browserStatus.stream;

  @override
  Stream<BrowserFrame> get browserFrames =>
      _notifications.browserFrames.stream;

  @override
  Stream<BrowserTile> get browserTiles => _notifications.browserTiles.stream;

  @override
  Stream<BrowserSceneCommit> get browserScenes =>
      _notifications.browserScenes.stream;

  @override
  Stream<({String targetId, List<String> tileIds})> get browserTilesEvicted =>
      _notifications.browserTilesEvicted.stream;

  @override
  Stream<BrowserInputFocus> get browserInputFocusUpdates =>
      _notifications.browserInputFocus.stream;

  @override
  Stream<BrowserDialog> get browserDialogs =>
      _notifications.browserDialogs.stream;

  @override
  Stream<BrowserFileChooser> get browserFileChoosers =>
      _notifications.browserFileChoosers.stream;

  @override
  Stream<BrowserSelectMenu> get browserSelectMenus =>
      _notifications.browserSelectMenus.stream;

  @override
  Stream<BrowserDownload> get browserDownloads =>
      _notifications.browserDownloads.stream;

  @override
  Stream<BrowserAgentActivity> get browserAgentActivities =>
      _notifications.browserAgentActivities.stream;

  @override
  Stream<String> get sessionRemovals => _sessionRemovalsController.stream;

  @override
  Stream<SessionQueue> get queueUpdates => _notifications.queues.stream;

  @override
  Stream<String> get gitChanged => _gitChangedController.stream;

  @override
  Stream<void> get projectsChanged => _projectsChangedController.stream;

  @override
  Stream<DaemonSettings> get daemonSettingsUpdates =>
      _notifications.daemonSettings.stream;

  @override
  Stream<List<PushDevice>> get pushDevicesUpdates =>
      _notifications.pushDevices.stream;

  @override
  Stream<void> get resynced => _resyncController.stream;

  @override
  Stream<SessionNote> get noteUpdates => _notifications.notes.stream;

  @override
  Stream<String> get noteRemovals => _notifications.noteRemovals.stream;

  // ---------------------------------------------------------------------
  // Daemon / projects
  // ---------------------------------------------------------------------

  @override
  Future<DaemonInfo> info() async {
    final Object? result = await _requirePeer().call('daemon.info');
    return DaemonInfo.fromJson(_resultMap(result));
  }

  @override
  Future<DaemonSettings> daemonSettings() async {
    final Object? result = await _requirePeer().call('daemon.settings');
    return DaemonSettings.fromJson(
      _resultMap(_resultField(result, 'settings')),
    );
  }

  @override
  Future<DaemonSettings> updateDaemonSettings({
    int? autoSleepMinutes,
    bool? mobilePushEnabled,
  }) async {
    final Object? result = await _requirePeer().call(
      'daemon.updateSettings',
      <String, Object?>{
        'autoSleepMinutes': ?autoSleepMinutes,
        'mobilePushEnabled': ?mobilePushEnabled,
      },
    );
    return DaemonSettings.fromJson(
      _resultMap(_resultField(result, 'settings')),
    );
  }

  @override
  Future<PushDevice> registerPushDevice({
    required String deviceId,
    required PushPlatform platform,
    required String token,
    String? name,
  }) async {
    final Object? result = await _requirePeer().call(
      'push.register',
      <String, Object?>{
        'deviceId': deviceId,
        'platform': platform.wire,
        'token': token,
        'name': ?name,
      },
    );
    return PushDevice.fromJson(_resultMap(_resultField(result, 'device')));
  }

  @override
  Future<void> unregisterPushDevice(String deviceId) async {
    await _requirePeer().call(
      'push.unregister',
      <String, Object?>{'deviceId': deviceId},
    );
  }

  @override
  Future<List<PushDevice>> listPushDevices() async {
    final Object? result = await _requirePeer().call('push.list');
    return _decodeList(_resultField(result, 'devices'), PushDevice.fromJson);
  }

  @override
  Future<PushTestResult> sendTestPush({String? deviceId}) async {
    final Object? result = await _requirePeer().call(
      'push.test',
      <String, Object?>{'deviceId': ?deviceId},
    );
    return PushTestResult.fromJson(_resultMap(result));
  }

  @override
  Future<List<HarnessInfo>> listHarnesses() async {
    final Object? result = await _requirePeer().call('harnesses.list');
    return _decodeList(_resultField(result, 'harnesses'), HarnessInfo.fromJson);
  }

  @override
  Future<HarnessInfo> updateHarness(String id) async {
    final Object? result = await _requirePeer().call(
      'harnesses.update',
      <String, Object?>{'id': id},
    );
    return HarnessInfo.fromJson(_resultMap(_resultField(result, 'harness')));
  }

  @override
  Future<List<String>> listEnvironmentNames() async {
    final Object? result = await _requirePeer().call('environment.list');
    return (_resultField(result, 'names') as List<Object?>)
        .cast<String>()
        .toList(growable: false);
  }

  @override
  Future<List<String>> updateEnvironment({
    Map<String, String> set = const <String, String>{},
    List<String> remove = const <String>[],
  }) async {
    final Object? result = await _requirePeer().call(
      'environment.update',
      <String, Object?>{'set': set, 'remove': remove},
    );
    return (_resultField(result, 'names') as List<Object?>)
        .cast<String>()
        .toList(growable: false);
  }

  @override
  Future<List<Project>> listProjects() async {
    if (!isConnected && localHistory != null) {
      final saved = await localHistory!.readIndex('projects');
      if (saved != null) return saved.map(Project.fromJson).toList();
    }
    final Object? result = await _requirePeer().call('projects.list');
    final projects = _decodeList(
      _resultField(result, 'projects'),
      Project.fromJson,
    );
    if (localHistory != null) {
      _cacheOperation(
        localHistory!.writeIndex(
          'projects',
          projects.map((p) => p.toJson()).toList(),
          replace: true,
        ),
      );
    }
    return projects;
  }

  @override
  Future<Project> addProject(String path, {String? name}) async {
    final Object? result = await _requirePeer().call(
      'projects.add',
      <String, Object?>{'path': path, 'name': ?name},
    );
    return Project.fromJson(_resultMap(_resultField(result, 'project')));
  }

  @override
  Future<void> removeProject(String id) async {
    await _requirePeer().call('projects.remove', <String, Object?>{'id': id});
  }
  // ---------------------------------------------------------------------
  // MCP servers
  // ---------------------------------------------------------------------

  @override
  Future<List<McpServerProfile>> listMcpServers() async {
    final Object? result = await _requirePeer().call('mcp.list');
    return _decodeList(
      _resultField(result, 'servers'),
      McpServerProfile.fromJson,
    );
  }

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
    final Object? result = await _requirePeer().call(
      'mcp.create',
      <String, Object?>{
        'name': name,
        'transport': transport.wire,
        'enabled': enabled,
        'projectId': ?(projectIds == null ? projectId : projectIds.firstOrNull),
        'projectIds': ?projectIds,
        'buddyIds': ?buddyIds,
        'command': ?command,
        'args': args,
        'url': ?url,
        'secrets': secrets,
        'authType': authType.wire,
        'oauthClientId': ?oauthClientId,
        'oauthClientSecret': ?oauthClientSecret,
      },
    );
    return McpServerProfile.fromJson(
      _resultMap(_resultField(result, 'server')),
    );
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
    final Object? result = await _requirePeer().call(
      'mcp.update',
      <String, Object?>{
        'id': id,
        'name': name,
        'transport': transport.wire,
        'enabled': enabled,
        'projectId': projectIds == null ? projectId : projectIds.firstOrNull,
        'projectIds': ?projectIds,
        'buddyIds': ?buddyIds,
        'command': ?command,
        'args': args,
        'url': ?url,
        'secrets': secrets,
        'removeSecretNames': removeSecretNames,
        'authType': authType.wire,
        'oauthClientId': ?oauthClientId,
        'oauthClientSecret': ?oauthClientSecret,
      },
    );
    return McpServerProfile.fromJson(
      _resultMap(_resultField(result, 'server')),
    );
  }

  @override
  Future<void> deleteMcpServer(String id) async {
    await _requirePeer().call('mcp.delete', <String, Object?>{'id': id});
  }

  @override
  Future<McpOAuthFlow> beginMcpOAuth(String id, {Uri? redirectUri}) async {
    final Uri callback = redirectUri ?? _daemonOAuthRedirectUri();
    final Object? result = await _requirePeer().call(
      'mcp.oauth.begin',
      <String, Object?>{'id': id, 'redirectUri': callback.toString()},
    );
    return McpOAuthFlow.fromJson(_resultMap(_resultField(result, 'flow')));
  }

  Uri _daemonOAuthRedirectUri() {
    final Uri endpoint = Uri.parse(url);
    if (endpoint.scheme == kRelayEndpointScheme) {
      throw DaemonError(
        kErrProviderUnavailable,
        'MCP daemon-callback OAuth is not available over an anonymous relay; '
        'use OAuth 2.1 (localhost) instead',
      );
    }
    final bool secure = endpoint.scheme == 'wss';
    if (!secure && !_isLoopbackOAuthHost(endpoint.host)) {
      throw DaemonError(
        kErrProviderUnavailable,
        'MCP OAuth for a remote daemon requires a wss:// endpoint with '
        'HTTPS /oauth/callback routing, or OAuth 2.1 (localhost)',
      );
    }
    return endpoint.replace(
      scheme: secure ? 'https' : 'http',
      // Canonicalize local IPv4 aliases because authorization servers may
      // recognize only numeric loopback redirect URIs. IPv6 stays on ::1.
      host: secure
          ? endpoint.host
          : endpoint.host == '::1'
          ? '::1'
          : '127.0.0.1',
      path: '/oauth/callback',
      query: null,
      fragment: null,
    );
  }

  bool _isLoopbackOAuthHost(String host) {
    final String normalized = host.toLowerCase();
    return normalized == 'localhost' ||
        normalized == '::1' ||
        normalized == '0:0:0:0:0:0:0:1' ||
        normalized.startsWith('127.');
  }

  @override
  Future<McpServerProfile> completeMcpOAuth(
    String id,
    String flowId,
    Uri callbackUri,
  ) async {
    final Object? result = await _requirePeer().call(
      'mcp.oauth.complete',
      <String, Object?>{
        'id': id,
        'flowId': flowId,
        'callbackUri': callbackUri.toString(),
      },
    );
    return McpServerProfile.fromJson(
      _resultMap(_resultField(result, 'server')),
    );
  }

  @override
  Future<McpServerProfile> mcpOAuthStatus(String id, String flowId) async {
    final Object? result = await _requirePeer().call(
      'mcp.oauth.status',
      <String, Object?>{'id': id, 'flowId': flowId},
    );
    return McpServerProfile.fromJson(
      _resultMap(_resultField(result, 'server')),
    );
  }

  @override
  Future<McpServerProfile> disconnectMcpOAuth(String id) async {
    final Object? result = await _requirePeer().call(
      'mcp.oauth.disconnect',
      <String, Object?>{'id': id},
    );
    return McpServerProfile.fromJson(
      _resultMap(_resultField(result, 'server')),
    );
  }

  // ---------------------------------------------------------------------
  // Sessions
  // ---------------------------------------------------------------------

  @override
  Future<List<Session>> findSessionsByPullRequest(String url) async {
    final Object? result = await _requirePeer().call(
      'sessions.findByPullRequest',
      <String, Object?>{'url': url},
    );
    return _decodeList(_resultField(result, 'sessions'), Session.fromJson);
  }

  @override
  Future<List<Session>> listSessions({
    String? projectId,
    bool includeArchived = false,
  }) async {
    if (!isConnected && localHistory != null) {
      final saved = await localHistory!.readIndex('sessions');
      if (saved != null) {
        return saved
            .map(Session.fromJson)
            .where(
              (s) =>
                  (projectId == null || s.projectId == projectId) &&
                  (includeArchived || !s.archived),
            )
            .toList();
      }
    }
    final Object? result = await _requirePeer().call(
      'sessions.list',
      <String, Object?>{
        'projectId': ?projectId,
        'includeArchived': includeArchived,
      },
    );
    final sessions = _decodeList(
      _resultField(result, 'sessions'),
      Session.fromJson,
    );
    if (localHistory != null) {
      _cacheOperation(
        localHistory!.writeIndex(
          'sessions',
          sessions.map((s) => s.toJson()).toList(),
          replace: projectId == null && includeArchived,
        ),
      );
    }
    return sessions;
  }

  @override
  Future<SessionSearchPage> searchSessions({
    required String query,
    String? projectId,
    bool includeArchived = false,
    int limit = 50,
    SessionSearchCursor? cursor,
  }) async {
    final Object? result = await _requirePeer().call(
      'sessions.search',
      <String, Object?>{
        'query': query,
        'projectId': ?projectId,
        'includeArchived': includeArchived,
        'limit': limit,
        'cursor': ?cursor?.toJson(),
      },
    );
    return SessionSearchPage.fromJson(result as Map<String, Object?>);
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
    final Object? result = await _requirePeer().call(
      'sessions.create',
      <String, Object?>{
        'projectId': projectId,
        'providerId': providerId,
        'model': ?model,
        'title': ?title,
        'baseBranch': ?baseBranch,
        'sandboxMode': ?sandboxMode?.wire,
        if (yolo) 'yolo': true,
        if (shortPrompt) 'shortPrompt': true,
      },
    );
    return Session.fromJson(_resultMap(_resultField(result, 'session')));
  }

  @override
  Future<Session> forkSession(String sessionId, int? seq) async {
    final Object? result = await _requirePeer().call(
      'sessions.fork',
      <String, Object?>{'sessionId': sessionId, 'seq': ?seq},
    );
    return Session.fromJson(_resultMap(_resultField(result, 'session')));
  }

  @override
  Future<void> retryMessage(String sessionId, int seq) async {
    await _requirePeer().call('sessions.retry', <String, Object?>{
      'sessionId': sessionId,
      'seq': seq,
    });
  }

  @override
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  }) async {
    await _requirePeer().call('sessions.send', <String, Object?>{
      'sessionId': sessionId,
      'text': text,
      // PROTOCOL.md: the wire param is omitted entirely when empty; the
      // daemon rejects `sessions.send` without text *and* without
      // attachments, so clients never send a bare attachment list here.
      if (attachments.isNotEmpty)
        'attachments': attachments
            .map((OutgoingAttachment a) => a.toJson())
            .toList(growable: false),
    });
  }

  @override
  Future<QueuedMessage?> queueMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  }) async {
    final Object? result = await _requirePeer().call(
      'sessions.send',
      <String, Object?>{
        'sessionId': sessionId,
        'text': text,
        if (attachments.isNotEmpty)
          'attachments': attachments
              .map((OutgoingAttachment a) => a.toJson())
              .toList(growable: false),
        'queue': true,
      },
    );
    final Object? queued = result is Map ? result['queued'] : null;
    return queued is Map
        ? QueuedMessage.fromJson(Map<String, Object?>.from(queued))
        : null;
  }

  @override
  Future<SessionQueue> sessionQueue(String sessionId) async {
    final Object? result = await _requirePeer().call(
      'sessions.queue',
      <String, Object?>{'sessionId': sessionId},
    );
    return SessionQueue.fromJson(_resultMap(_resultField(result, 'queue')));
  }

  @override
  Future<QueuedMessage> unqueueMessage(
    String sessionId,
    String messageId,
  ) async {
    final Object? result = await _requirePeer().call(
      'sessions.unqueue',
      <String, Object?>{'sessionId': sessionId, 'messageId': messageId},
    );
    return QueuedMessage.fromJson(_resultMap(_resultField(result, 'message')));
  }

  @override
  Future<bool> sendQueuedMessage(String sessionId, String messageId) async {
    final Object? result = await _requirePeer().call(
      'sessions.sendQueued',
      <String, Object?>{'sessionId': sessionId, 'messageId': messageId},
    );
    return _resultField(result, 'steered') == true;
  }

  @override
  Future<List<NativeCommand>> listCommands(String sessionId) async {
    final Object? result = await _requirePeer().call(
      'sessions.commands',
      <String, Object?>{'sessionId': sessionId},
    );
    final Object? raw = _resultField(result, 'commands');
    return (raw as List<Object?>)
        .map((Object? value) => NativeCommand.fromJson(_resultMap(value)))
        .toList(growable: false);
  }

  @override
  Future<void> runCommand(
    String sessionId,
    String name, {
    String arguments = '',
  }) async {
    await _requirePeer().call('sessions.command', <String, Object?>{
      'sessionId': sessionId,
      'name': name,
      if (arguments.isNotEmpty) 'arguments': arguments,
    });
  }

  @override
  Future<AttachmentData> readAttachment(
    String sessionId,
    String attachmentId,
  ) async {
    final Object? result = await _requirePeer().call(
      'attachments.read',
      <String, Object?>{'sessionId': sessionId, 'attachmentId': attachmentId},
    );
    return AttachmentData.fromJson(
      _resultMap(_resultField(result, 'attachment')),
    );
  }

  @override
  Future<String> beginUpload(int size) async {
    final Object? result = await _requirePeer().call(
      'uploads.begin',
      <String, Object?>{'size': size},
    );
    return _resultField(result, 'uploadId')! as String;
  }

  @override
  Future<int> appendUpload(String uploadId, int offset, Uint8List bytes) async {
    final Object? result = await _requirePeer().call(
      'uploads.append',
      <String, Object?>{
        'uploadId': uploadId,
        'offset': offset,
        'data': base64Encode(bytes),
      },
    );
    return _resultField(result, 'received')! as int;
  }

  @override
  Future<void> cancelUpload(String uploadId) async {
    await _requirePeer().call('uploads.cancel', <String, Object?>{
      'uploadId': uploadId,
    });
  }

  @override
  Future<void> cancelSession(String sessionId) async {
    await _requirePeer().call('sessions.cancel', <String, Object?>{
      'sessionId': sessionId,
    });
  }

  @override
  Future<Session> sleepSession(String sessionId) async {
    final Object? result = await _requirePeer().call(
      'sessions.sleep',
      <String, Object?>{'sessionId': sessionId},
    );
    return Session.fromJson(_resultMap(_resultField(result, 'session')));
  }

  @override
  Future<Session> wakeSession(String sessionId) async {
    final Object? result = await _requirePeer().call(
      'sessions.wake',
      <String, Object?>{'sessionId': sessionId},
    );
    return Session.fromJson(_resultMap(_resultField(result, 'session')));
  }

  @override
  Future<Session> renameSession(String sessionId, String title) async {
    final Object? result = await _requirePeer().call(
      'sessions.rename',
      <String, Object?>{'sessionId': sessionId, 'title': title},
    );
    return Session.fromJson(_resultMap(_resultField(result, 'session')));
  }

  @override
  Future<Session> pinSession(String sessionId, bool pinned) async {
    final Object? result = await _requirePeer().call(
      'sessions.pin',
      <String, Object?>{'sessionId': sessionId, 'pinned': pinned},
    );
    return Session.fromJson(_resultMap(_resultField(result, 'session')));
  }

  @override
  Future<Session> archiveSession(String sessionId, bool archived) async {
    final Object? result = await _requirePeer().call(
      'sessions.archive',
      <String, Object?>{'sessionId': sessionId, 'archived': archived},
    );
    return Session.fromJson(_resultMap(_resultField(result, 'session')));
  }

  @override
  Future<ArchivePreview> previewArchive() async {
    final Object? result = await _requirePeer().call(
      'sessions.archivePreview',
      <String, Object?>{},
    );
    return ArchivePreview.fromJson(_resultMap(_resultField(result, 'archive')));
  }

  @override
  Future<ClearArchiveResult> clearArchive(List<String> sessionIds) async =>
      ClearArchiveResult.fromJson(
        _resultMap(
          await _requirePeer().call('sessions.clearArchive', <String, Object?>{
            'sessionIds': sessionIds,
          }),
        ),
      );

  @override
  Future<Session> acknowledgeCompletion(
    String sessionId,
    int completionRevision,
  ) async {
    final Object? result = await _requirePeer().call(
      'sessions.acknowledgeCompletion',
      <String, Object?>{
        'sessionId': sessionId,
        'completionRevision': completionRevision,
      },
    );
    return Session.fromJson(_resultMap(_resultField(result, 'session')));
  }

  @override
  Future<void> deleteSession(String sessionId) async {
    await _requirePeer().call('sessions.delete', <String, Object?>{
      'sessionId': sessionId,
    });
  }

  @override
  Future<Session> setModel(String sessionId, String model) async {
    final Object? result = await _requirePeer().call(
      'sessions.setModel',
      <String, Object?>{'sessionId': sessionId, 'model': model},
    );
    return Session.fromJson(_resultMap(_resultField(result, 'session')));
  }

  @override
  Future<Session> setThinkingLevel(String sessionId, String level) async {
    final Object? result = await _requirePeer().call(
      'sessions.setThinkingLevel',
      <String, Object?>{'sessionId': sessionId, 'level': level},
    );
    return Session.fromJson(_resultMap(_resultField(result, 'session')));
  }

  @override
  Future<({List<SessionEvent> events, bool hasMore})> history(
    String sessionId, {
    int limit = 200,
    int? beforeSeq,
    int? afterSeq,
  }) async {
    if (!isConnected) {
      final saved = await savedHistory(
        sessionId,
        limit: limit,
        beforeSeq: beforeSeq,
      );
      if (saved != null) {
        final List<SessionEvent> filtered = afterSeq == null
            ? saved.events
            : saved.events
                  .where((SessionEvent e) => (e.seq ?? 0) > afterSeq)
                  .toList();
        return (events: filtered, hasMore: afterSeq == null && saved.hasMore);
      }
    }
    final page = await _remoteHistory(
      sessionId,
      limit: limit,
      beforeSeq: beforeSeq,
      afterSeq: afterSeq,
    );
    // Rewinds invalidate existing saved messages; history text itself is never cached.
    for (final rewind in page.events.whereType<HistoryRewoundEvent>()) {
      _cacheEvent(sessionId, rewind);
    }
    return page;
  }

  @override
  Future<({List<SessionEvent> events, bool hasMore, bool complete})?>
  savedHistory(String sessionId, {required int limit, int? beforeSeq}) async {
    final saved = await localHistory?.read(sessionId);
    if (saved == null) return null;
    final events = saved.events
        .where((e) => beforeSeq == null || e.seq! < beforeSeq)
        .toList();
    final start = events.length > limit ? events.length - limit : 0;
    return (
      events: events.sublist(start),
      hasMore: start > 0,
      complete: saved.complete,
    );
  }

  Future<({List<SessionEvent> events, bool hasMore})> _remoteHistory(
    String sessionId, {
    required int limit,
    int? beforeSeq,
    int? afterSeq,
    SessionHistoryDetail? detail,
  }) async {
    final Object? result = await _requirePeer().call(
      'sessions.history',
      <String, Object?>{
        'sessionId': sessionId,
        'limit': limit,
        'beforeSeq': ?beforeSeq,
        'afterSeq': ?afterSeq,
        'compact': true,
        if ((detail ?? historyDetail) != SessionHistoryDetail.full)
          'detail': (detail ?? historyDetail).wire,
      },
    );
    return (
      events: _decodeList(
        _resultField(result, 'events'),
        SessionEvent.fromJson,
      ),
      hasMore: _resultField(result, 'hasMore') == true,
    );
  }

  @override
  Future<void> respondPermission(
    String sessionId,
    String requestId,
    String optionId, {
    List<UserQuestionAnswer>? answers,
  }) async {
    await _requirePeer().call('sessions.respondPermission', <String, Object?>{
      'sessionId': sessionId,
      'requestId': requestId,
      'optionId': optionId,
      if (answers != null) 'answers': answers.map((e) => e.toJson()).toList(),
    });
  }

  // ---------------------------------------------------------------------
  // Files
  // ---------------------------------------------------------------------

  @override
  Future<List<FileEntry>> listFiles(
    String projectId, [
    String path = '.',
  ]) async {
    final Object? result = await _requirePeer().call(
      'fs.list',
      <String, Object?>{'projectId': projectId, 'path': path},
    );
    return _decodeList(_resultField(result, 'entries'), FileEntry.fromJson);
  }

  @override
  Future<FileReadResult> readFile(
    String projectId,
    String path, {
    int? maxBytes,
  }) async {
    final Object? result = await _requirePeer().call(
      'fs.read',
      <String, Object?>{
        'projectId': projectId,
        'path': path,
        'maxBytes': ?maxBytes,
      },
    );
    return FileReadResult.fromJson(_resultMap(result));
  }

  @override
  Future<FileDownloadChunk> downloadFileChunk(
    String sessionId,
    String path, {
    required int offset,
    String? revision,
  }) async {
    final Object? result = await _requirePeer().call(
      'fs.downloadChunk',
      <String, Object?>{
        'sessionId': sessionId,
        'path': path,
        'offset': offset,
        'revision': ?revision,
      },
    );
    return FileDownloadChunk.fromJson(_resultMap(result));
  }

  @override
  Future<FileDownload> downloadFile(String sessionId, String path) async {
    final Object? result = await _requirePeer().call(
      'fs.download',
      <String, Object?>{'sessionId': sessionId, 'path': path},
    );
    return FileDownload.fromJson(_resultMap(result));
  }

  // ---------------------------------------------------------------------
  // Git
  // ---------------------------------------------------------------------

  @override
  Future<GitStatus> gitStatus(String projectId, {String? sessionId}) async {
    final Object? result = await _requirePeer().call(
      'git.status',
      <String, Object?>{'projectId': projectId, 'sessionId': ?sessionId},
    );
    return GitStatus.fromJson(_resultMap(_resultField(result, 'status')));
  }

  @override
  Future<List<GitDiff>> gitDiff(
    String projectId, {
    String? sessionId,
    String? path,
    bool staged = false,
  }) async {
    final Object? result = await _requirePeer().call(
      'git.diff',
      <String, Object?>{
        'projectId': projectId,
        'sessionId': ?sessionId,
        'path': ?path,
        'staged': staged,
      },
    );
    return _decodeList(_resultField(result, 'diffs'), GitDiff.fromJson);
  }

  @override
  Future<void> gitPrefetch(String projectId, String branch) async {
    await _requirePeer().call('git.prefetch', <String, Object?>{
      'projectId': projectId,
      'branch': branch,
    });
  }

  @override
  Future<List<Branch>> gitBranches(
    String projectId, {
    String? sessionId,
  }) async {
    final Object? result = await _requirePeer().call(
      'git.branches',
      <String, Object?>{'projectId': projectId, 'sessionId': ?sessionId},
    );
    return _decodeList(_resultField(result, 'branches'), Branch.fromJson);
  }

  @override
  Future<void> gitCheckout(
    String projectId,
    String branch, {
    String? sessionId,
  }) async {
    await _requirePeer().call('git.checkout', <String, Object?>{
      'projectId': projectId,
      'sessionId': ?sessionId,
      'branch': branch,
    });
  }

  @override
  Future<String> gitCommit(
    String projectId,
    String message, {
    String? sessionId,
    bool stageAll = false,
  }) async {
    final Object? result = await _requirePeer().call(
      'git.commit',
      <String, Object?>{
        'projectId': projectId,
        'sessionId': ?sessionId,
        'message': message,
        'stageAll': stageAll,
      },
    );
    return _resultField(result, 'commitHash')! as String;
  }

  @override
  Future<void> gitPush(String projectId, {String? sessionId}) async {
    await _requirePeer().call('git.push', <String, Object?>{
      'projectId': projectId,
      'sessionId': ?sessionId,
    });
  }

  @override
  Future<MergeResult> gitMergeToBase(
    String projectId, {
    required String sessionId,
  }) async {
    final Object? result = await _requirePeer().call(
      'git.mergeToBase',
      <String, Object?>{'projectId': projectId, 'sessionId': sessionId},
    );
    return MergeResult.fromJson(_resultMap(_resultField(result, 'merge')));
  }

  @override
  Future<RebaseResult> gitRebaseOntoBase(
    String projectId, {
    required String sessionId,
  }) async {
    final Object? result = await _requirePeer().call(
      'git.rebaseOntoBase',
      <String, Object?>{'projectId': projectId, 'sessionId': sessionId},
    );
    return RebaseResult.fromJson(_resultMap(_resultField(result, 'rebase')));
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
    final Object? result = await _requirePeer().call(
      'git.createPullRequest',
      <String, Object?>{
        'projectId': projectId,
        'sessionId': ?sessionId,
        'title': ?title,
        'body': ?body,
        'base': ?base,
        'draft': draft,
      },
    );
    return _resultField(result, 'url')! as String;
  }

  @override
  Future<List<SessionGitSummary>> gitSessionSummaries(String projectId) async {
    final Object? result = await _requirePeer().call(
      'git.sessionSummaries',
      <String, Object?>{'projectId': projectId},
    );
    return _decodeList(
      _resultField(result, 'summaries'),
      SessionGitSummary.fromJson,
    );
  }

  @override
  Future<List<SessionNote>> listNotes({
    String? sessionId,
    bool open = false,
  }) async {
    final Object? result = await _requirePeer().call(
      'notes.list',
      <String, Object?>{'sessionId': ?sessionId, if (open) 'open': true},
    );
    return _decodeList(_resultField(result, 'notes'), SessionNote.fromJson);
  }

  @override
  Future<SessionNote> createNote(String sessionId, String text) async {
    final Object? result = await _requirePeer().call(
      'notes.create',
      <String, Object?>{'sessionId': sessionId, 'text': text},
    );
    return SessionNote.fromJson(_resultMap(_resultField(result, 'note')));
  }

  @override
  Future<SessionNote> updateNote(
    String noteId, {
    String? text,
    bool? done,
  }) async {
    final Object? result = await _requirePeer().call(
      'notes.update',
      <String, Object?>{'noteId': noteId, 'text': ?text, 'done': ?done},
    );
    return SessionNote.fromJson(_resultMap(_resultField(result, 'note')));
  }

  @override
  Future<void> deleteNote(String noteId) async {
    await _requirePeer().call('notes.delete', <String, Object?>{
      'noteId': noteId,
    });
  }

  // ---------------------------------------------------------------------
  // Buddies
  // ---------------------------------------------------------------------

  @override
  Future<List<Buddy>> listBuddies() async {
    final Object? result = await _requirePeer().call('buddies.list');
    return _decodeList(_resultField(result, 'buddies'), Buddy.fromJson);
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
    final Object? result = await _requirePeer().call(
      'buddies.create',
      <String, Object?>{
        'name': name,
        'providerId': providerId,
        'persona': persona,
        'color': ?color,
        'model': ?model,
        'thinkingLevel': ?thinkingLevel,
        'subSessionProviderId': ?subSessionProviderId,
        'subSessionModel': ?subSessionModel,
        'subSessionThinkingLevel': ?subSessionThinkingLevel,
        'voiceModel': ?voiceModel,
        'voiceName': ?voiceName,
        'heartbeatMinutes': heartbeatMinutes,
        'sessionIdleMinutes': sessionIdleMinutes,
        'maxContextTokens': maxContextTokens,
        'maxSessionTurns': maxSessionTurns,
        'quietHoursStart': ?quietHoursStart,
        'quietHoursEnd': ?quietHoursEnd,
        'autoApproveWatchers': autoApproveWatchers,
      },
    );
    return Buddy.fromJson(_resultMap(_resultField(result, 'buddy')));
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
    final Map<String, Object?> params = <String, Object?>{
      'buddyId': buddyId,
      'name': ?name,
      'persona': ?persona,
      if (clearColor) 'color': null else 'color': ?color,
      'providerId': ?providerId,
      if (clearModel) 'model': null else 'model': ?model,
      if (clearThinkingLevel)
        'thinkingLevel': null
      else
        'thinkingLevel': ?thinkingLevel,
      if (clearSubSessionProvider)
        'subSessionProviderId': null
      else
        'subSessionProviderId': ?subSessionProviderId,
      if (clearSubSessionModel)
        'subSessionModel': null
      else
        'subSessionModel': ?subSessionModel,
      if (clearSubSessionThinkingLevel)
        'subSessionThinkingLevel': null
      else
        'subSessionThinkingLevel': ?subSessionThinkingLevel,
      if (clearVoiceModel) 'voiceModel': null else 'voiceModel': ?voiceModel,
      if (clearVoiceName) 'voiceName': null else 'voiceName': ?voiceName,
      'heartbeatMinutes': ?heartbeatMinutes,
      'sessionIdleMinutes': ?sessionIdleMinutes,
      'maxContextTokens': ?maxContextTokens,
      'maxSessionTurns': ?maxSessionTurns,
      if (clearQuietHours) ...<String, Object?>{
        'quietHoursStart': null,
        'quietHoursEnd': null,
      } else ...<String, Object?>{
        'quietHoursStart': ?quietHoursStart,
        'quietHoursEnd': ?quietHoursEnd,
      },
      'autoApproveWatchers': ?autoApproveWatchers,
      'paused': ?paused,
    };
    final Object? result = await _requirePeer().call('buddies.update', params);
    return Buddy.fromJson(_resultMap(_resultField(result, 'buddy')));
  }

  @override
  Future<void> deleteBuddy(String buddyId) async {
    await _requirePeer().call('buddies.delete', <String, Object?>{
      'buddyId': buddyId,
    });
  }

  @override
  Future<BuddyHistoryPage> buddyHistory(
    String buddyId, {
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  }) async {
    final Object? result = await _requirePeer().call(
      'buddies.history',
      <String, Object?>{
        'buddyId': buddyId,
        'beforeSeq': ?beforeSeq,
        'limit': limit,
        'includeSilent': includeSilent,
      },
    );
    final Map<String, Object?> map = _resultMap(result);
    return BuddyHistoryPage(
      events: List<SessionEvent>.unmodifiable(
        _decodeTolerantList(
          map['events'] ?? const <Object?>[],
          SessionEvent.fromJson,
        ),
      ),
      hasMore: map['hasMore'] as bool? ?? false,
    );
  }

  @override
  Future<int> sendBuddyMessage(
    String buddyId,
    String text, {
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
  }) async {
    final Object? result = await _requirePeer().call(
      'buddies.send',
      <String, Object?>{
        'buddyId': buddyId,
        'text': text,
        if (attachments.isNotEmpty)
          'attachments': <Map<String, Object?>>[
            for (final OutgoingAttachment a in attachments) a.toJson(),
          ],
      },
    );
    final Object? seq = _resultField(result, 'seq');
    if (seq is int) return seq;
    throw DaemonError(kErrInternal, 'malformed result: invalid seq');
  }

  @override
  Future<void> cancelBuddy(String buddyId) async {
    await _requirePeer().call('buddies.cancel', <String, Object?>{
      'buddyId': buddyId,
    });
  }

  @override
  Future<Buddy> markBuddyRead(String buddyId) async {
    final Object? result = await _requirePeer().call(
      'buddies.markRead',
      <String, Object?>{'buddyId': buddyId},
    );
    return Buddy.fromJson(_resultMap(_resultField(result, 'buddy')));
  }

  @override
  Future<void> nudgeBuddy(String buddyId) async {
    await _requirePeer().call('buddies.nudge', <String, Object?>{
      'buddyId': buddyId,
    });
  }

  @override
  Future<Buddy> probeBuddyModels(String buddyId) async {
    final Object? result = await _requirePeer().call(
      'buddies.probeModels',
      <String, Object?>{'buddyId': buddyId},
    );
    return Buddy.fromJson(_resultMap(_resultField(result, 'buddy')));
  }

  @override
  Future<List<BuddyTurn>> listBuddyTurns(
    String buddyId, {
    int limit = 50,
  }) async {
    final Object? result = await _requirePeer().call(
      'buddies.turns',
      <String, Object?>{'buddyId': buddyId, 'limit': limit},
    );
    return _decodeTolerantList(
      _resultField(result, 'turns'),
      BuddyTurn.fromJson,
    );
  }

  @override
  Future<List<BuddyMemo>> listBuddyMemos(String buddyId) async {
    final Object? result = await _requirePeer().call(
      'buddies.memos.list',
      <String, Object?>{'buddyId': buddyId},
    );
    return _decodeList(_resultField(result, 'memos'), BuddyMemo.fromJson);
  }

  @override
  Future<BuddyMemo> upsertBuddyMemo(
    String buddyId, {
    int? id,
    String? key,
    required String content,
    DateTime? expiresAt,
  }) async {
    final Object? result = await _requirePeer().call(
      'buddies.memos.upsert',
      <String, Object?>{
        'buddyId': buddyId,
        'id': ?id,
        'key': ?key,
        'content': content,
        if (expiresAt != null) 'expiresAt': expiresAt.toUtc().toIso8601String(),
      },
    );
    return BuddyMemo.fromJson(_resultMap(_resultField(result, 'memo')));
  }

  @override
  Future<void> deleteBuddyMemo(String buddyId, int memoId) async {
    await _requirePeer().call('buddies.memos.delete', <String, Object?>{
      'buddyId': buddyId,
      'memoId': memoId,
    });
  }

  @override
  Future<List<BuddyWatcher>> listBuddyWatchers(String buddyId) async {
    final Object? result = await _requirePeer().call(
      'buddies.watchers.list',
      <String, Object?>{'buddyId': buddyId},
    );
    return _decodeTolerantList(
      _resultField(result, 'watchers'),
      BuddyWatcher.fromJson,
    );
  }

  @override
  Future<BuddyWatcher> approveBuddyWatcher(
    String buddyId,
    String watcherId,
  ) async {
    final Object? result = await _requirePeer().call(
      'buddies.watchers.approve',
      <String, Object?>{'buddyId': buddyId, 'watcherId': watcherId},
    );
    return BuddyWatcher.fromJson(_resultMap(_resultField(result, 'watcher')));
  }

  @override
  Future<BuddyWatcher> setBuddyWatcherEnabled(
    String buddyId,
    String watcherId,
    bool enabled,
  ) async {
    final Object? result = await _requirePeer().call(
      'buddies.watchers.setEnabled',
      <String, Object?>{
        'buddyId': buddyId,
        'watcherId': watcherId,
        'enabled': enabled,
      },
    );
    return BuddyWatcher.fromJson(_resultMap(_resultField(result, 'watcher')));
  }

  @override
  Future<void> deleteBuddyWatcher(String buddyId, String watcherId) async {
    await _requirePeer().call('buddies.watchers.delete', <String, Object?>{
      'buddyId': buddyId,
      'watcherId': watcherId,
    });
  }

  @override
  Future<({BuddyWatcher watcher, bool matched})> runBuddyWatcherNow(
    String buddyId,
    String watcherId,
  ) async {
    final Object? result = await _requirePeer().call(
      'buddies.watchers.runNow',
      <String, Object?>{'buddyId': buddyId, 'watcherId': watcherId},
    );
    final Map<String, Object?> map = _resultMap(result);
    return (
      watcher: BuddyWatcher.fromJson(_resultMap(map['watcher'])),
      matched: map['matched'] as bool? ?? false,
    );
  }

  @override
  Future<BuddyVoiceCallSession> startBuddyVoiceCall(
    String buddyId, {
    String? model,
    String? voice,
  }) async {
    final Object? result = await _requirePeer().call(
      'buddies.call.start',
      <String, Object?>{
        'buddyId': buddyId,
        'model': ?model,
        'voice': ?voice,
      },
    );
    return BuddyVoiceCallSession.fromJson(
      _resultMap(_resultField(result, 'call')),
    );
  }

  @override
  Future<BuddyVoiceToolResult> executeBuddyVoiceToolCall(
    String buddyId, {
    required String callId,
    required String toolCallId,
    required String name,
    Map<String, Object?> arguments = const <String, Object?>{},
  }) async {
    final Object? result = await _requirePeer().call(
      'buddies.call.toolCall',
      <String, Object?>{
        'buddyId': buddyId,
        'callId': callId,
        'toolCallId': toolCallId,
        'name': name,
        'arguments': arguments,
      },
    );
    return BuddyVoiceToolResult.fromJson(
      _resultMap(_resultField(result, 'result')),
    );
  }

  @override
  Future<int> appendBuddyVoiceTranscript(
    String buddyId, {
    required String callId,
    required List<BuddyVoiceTranscriptSegment> segments,
  }) async {
    final Object? result = await _requirePeer().call(
      'buddies.call.appendTranscript',
      <String, Object?>{
        'buddyId': buddyId,
        'callId': callId,
        'segments': <Map<String, Object?>>[
          for (final BuddyVoiceTranscriptSegment s in segments) s.toJson(),
        ],
      },
    );
    final Object? accepted = _resultField(result, 'accepted');
    if (accepted is int) return accepted;
    throw DaemonError(kErrInternal, 'malformed result: invalid accepted');
  }

  @override
  Future<BuddyVoiceTokenRefresh> refreshBuddyVoiceToken(
    String buddyId, {
    required String callId,
    bool newInteraction = false,
  }) async {
    final Object? result = await _requirePeer().call(
      'buddies.call.refreshToken',
      <String, Object?>{
        'buddyId': buddyId,
        'callId': callId,
        'newInteraction': newInteraction,
      },
    );
    return BuddyVoiceTokenRefresh.fromJson(
      _resultMap(_resultField(result, 'token')),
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
    final Object? result = await _requirePeer().call(
      'buddies.call.end',
      <String, Object?>{
        'buddyId': buddyId,
        'callId': ?callId,
        'reason': ?reason,
        if (segments.isNotEmpty)
          'segments': <Map<String, Object?>>[
            for (final BuddyVoiceTranscriptSegment s in segments) s.toJson(),
          ],
      },
    );
    return BuddyTurn.fromJson(_resultMap(_resultField(result, 'turn')));
  }

  // ---------------------------------------------------------------------
  // Shared Browser (CDP)
  // ---------------------------------------------------------------------

  @override
  Future<BrowserStatus> browserStatus() async {
    final Object? result = await _requirePeer().call('browser.status');
    return BrowserStatus.fromJson(_resultMap(_resultField(result, 'status')));
  }

  @override
  Future<BrowserStatus> browserLaunch({String? profileId}) async {
    final Object? result = await _requirePeer().call(
      'browser.launch',
      <String, Object?>{'profileId': ?profileId},
    );
    return BrowserStatus.fromJson(_resultMap(_resultField(result, 'status')));
  }

  @override
  Future<void> browserStop() async {
    await _requirePeer().call('browser.stop');
  }

  @override
  Future<BrowserTab> browserCreateTab({String? url}) async {
    final Object? result = await _requirePeer().call(
      'browser.tabs.create',
      <String, Object?>{'url': ?url},
    );
    return BrowserTab.fromJson(_resultMap(_resultField(result, 'tab')));
  }

  @override
  Future<void> browserCloseTab(String targetId) async {
    await _requirePeer().call(
      'browser.tabs.close',
      <String, Object?>{'targetId': targetId},
    );
  }

  @override
  Future<BrowserTab> browserActivateTab(String targetId) async {
    final Object? result = await _requirePeer().call(
      'browser.tabs.activate',
      <String, Object?>{'targetId': targetId},
    );
    return BrowserTab.fromJson(_resultMap(_resultField(result, 'tab')));
  }

  @override
  Future<BrowserTab> browserNavigate(
    String targetId, {
    String? url,
    String? action,
  }) async {
    final Object? result = await _requirePeer().call(
      'browser.navigate',
      <String, Object?>{
        'targetId': targetId,
        'url': ?url,
        'action': ?action,
      },
    );
    return BrowserTab.fromJson(_resultMap(_resultField(result, 'tab')));
  }

  @override
  Future<BrowserTab> browserSetViewport(
    String targetId, {
    required BrowserViewportMode mode,
    int? width,
    int? height,
    double? deviceScaleFactor,
  }) async {
    final Object? result = await _requirePeer().call(
      'browser.setViewport',
      <String, Object?>{
        'targetId': targetId,
        'mode': mode.wire,
        'width': ?width,
        'height': ?height,
        'deviceScaleFactor': ?deviceScaleFactor,
      },
    );
    return BrowserTab.fromJson(_resultMap(_resultField(result, 'tab')));
  }

  @override
  Future<({BrowserTab tab, BrowserFrame? frame})> browserSubscribe(
    String targetId, {
    required int maxWidth,
    required int maxHeight,
    int quality = 70,
    int maxFps = 12,
  }) async {
    final Object? result = await _requirePeer().call(
      'browser.subscribe',
      <String, Object?>{
        'targetId': targetId,
        'maxWidth': maxWidth,
        'maxHeight': maxHeight,
        'quality': quality,
        'maxFps': maxFps,
      },
    );
    final Map<String, Object?> map = _resultMap(result);
    final BrowserTab tab = BrowserTab.fromJson(_resultMap(map['tab']));
    final Object? rawFrame = map['frame'];
    final BrowserFrame? frame = rawFrame is Map
        ? BrowserFrame.fromJson(Map<String, Object?>.from(rawFrame))
        : null;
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
    final Object? result = await _requirePeer().call(
      'browser.compositor.subscribe',
      <String, Object?>{
        'targetId': targetId,
        'maxWidth': maxWidth,
        'maxHeight': maxHeight,
        'quality': quality,
        'maxFps': maxFps,
      },
    );
    final Map<String, Object?> map = _resultMap(result);
    final BrowserTab tab = BrowserTab.fromJson(_resultMap(map['tab']));
    final bool compositorActive = (map['compositorActive'] as bool?) ?? false;
    final Object? rawFrame = map['frame'];
    final BrowserFrame? frame = rawFrame is Map
        ? BrowserFrame.fromJson(Map<String, Object?>.from(rawFrame))
        : null;
    return (tab: tab, compositorActive: compositorActive, frame: frame);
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
    final RpcPeer? peer = _peer;
    if (_disposed ||
        peer == null ||
        connState.value != DaemonConnectionState.connected) {
      return;
    }
    peer.notify('browser.compositor.scroll', <String, Object?>{
      'targetId': targetId,
      'scrollNodeId': scrollNodeId,
      'scrollX': scrollX,
      'scrollY': scrollY,
      'velocityX': velocityX,
      'velocityY': velocityY,
      'phase': phase,
      'pageScale': ?pageScale,
    });
  }

  @override
  void browserCompositorAck(String targetId, int seq) {
    final RpcPeer? peer = _peer;
    if (_disposed ||
        peer == null ||
        connState.value != DaemonConnectionState.connected) {
      return;
    }
    peer.notify('browser.compositor.ack', <String, Object?>{
      'targetId': targetId,
      'seq': seq,
    });
  }

  @override
  void browserCompositorEvict(String targetId, List<String> tileIds) {
    final RpcPeer? peer = _peer;
    if (_disposed ||
        peer == null ||
        tileIds.isEmpty ||
        connState.value != DaemonConnectionState.connected) {
      return;
    }
    peer.notify('browser.compositor.evict', <String, Object?>{
      'targetId': targetId,
      'tileIds': tileIds,
    });
  }

  @override
  Future<void> browserUnsubscribe({String? targetId}) async {
    final RpcPeer? peer = _peer;
    if (_disposed ||
        peer == null ||
        connState.value != DaemonConnectionState.connected) {
      return;
    }
    await peer.call('browser.unsubscribe', <String, Object?>{
      'targetId': ?targetId,
    });
  }

  @override
  void browserAckFrame(String targetId, int frameId, {int? quality}) {
    final RpcPeer? peer = _peer;
    if (_disposed ||
        peer == null ||
        connState.value != DaemonConnectionState.connected) {
      return;
    }
    peer.notify('browser.ackFrame', <String, Object?>{
      'targetId': targetId,
      'frameId': frameId,
      'quality': ?quality,
    });
  }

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
    await _requirePeer().call('browser.input.pointer', <String, Object?>{
      'targetId': targetId,
      'kind': kind,
      'x': x,
      'y': y,
      if (deltaX != 0) 'deltaX': deltaX,
      if (deltaY != 0) 'deltaY': deltaY,
      'button': button,
      'clickCount': clickCount,
      if (modifiers != 0) 'modifiers': modifiers,
    });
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
    await _requirePeer().call('browser.input.key', <String, Object?>{
      'targetId': targetId,
      'type': type,
      'key': ?key,
      'code': ?code,
      'text': ?text,
      'windowsVirtualKeyCode': ?windowsVirtualKeyCode,
      if (modifiers != 0) 'modifiers': modifiers,
    });
  }

  @override
  Future<void> browserInputInsertText(
    String targetId,
    String text, {
    bool replaceAll = false,
  }) async {
    await _requirePeer().call('browser.input.insertText', <String, Object?>{
      'targetId': targetId,
      'text': text,
      if (replaceAll) 'replaceAll': true,
    });
  }

  @override
  Future<void> browserInputBlur(String targetId) async {
    await _requirePeer().call('browser.input.blur', <String, Object?>{
      'targetId': targetId,
    });
  }

  @override
  Future<void> browserHandleDialog(
    String targetId, {
    required bool accept,
    String? promptText,
  }) async {
    await _requirePeer().call('browser.dialog.handle', <String, Object?>{
      'targetId': targetId,
      'accept': accept,
      'promptText': ?promptText,
    });
  }

  @override
  Future<void> browserRespondFileChooser(
    String targetId, {
    required int backendNodeId,
    List<String> uploadIds = const <String>[],
  }) async {
    await _requirePeer().call('browser.fileChooser.respond', <String, Object?>{
      'targetId': targetId,
      'backendNodeId': backendNodeId,
      'uploadIds': uploadIds,
    });
  }

  @override
  Future<void> browserRespondSelectMenu(
    String targetId, {
    required int selectId,
    List<int>? selectedIndices,
  }) async {
    await _requirePeer().call('browser.select.respond', <String, Object?>{
      'targetId': targetId,
      'selectId': selectId,
      'selectedIndices': ?selectedIndices,
    });
  }

  @override
  Future<void> browserResolveAttention(
    String attentionId, {
    String outcome = 'done',
    String? note,
  }) async {
    await _requirePeer().call('browser.attention.resolve', <String, Object?>{
      'attentionId': attentionId,
      'outcome': outcome,
      'note': ?note,
    });
  }

  // ---------------------------------------------------------------------
  // Result decoding helpers
  // ---------------------------------------------------------------------

  RpcPeer _requirePeer() {
    if (_disposed) {
      throw const DaemonConnectionError('daemon client disposed');
    }
    final RpcPeer? peer = _peer;
    if (peer == null || connState.value != DaemonConnectionState.connected) {
      throw const DaemonConnectionError('daemon client is not connected');
    }
    return peer;
  }

  static Map<String, Object?> _resultMap(Object? raw) {
    if (raw is Map) return Map<String, Object?>.from(raw);
    throw DaemonError(kErrInternal, 'malformed result: expected an object');
  }

  static Object? _resultField(Object? result, String key) {
    final Map<String, Object?> map = _resultMap(result);
    if (!map.containsKey(key)) {
      throw DaemonError(kErrInternal, 'malformed result: missing "$key"');
    }
    return map[key];
  }

  static List<T> _decodeList<T>(
    Object? raw,
    T Function(Map<String, Object?>) fromJson,
  ) {
    if (raw is! List) {
      throw DaemonError(kErrInternal, 'malformed result: expected a list');
    }
    return <T>[for (final Object? item in raw) fromJson(_resultMap(item))];
  }

  /// Decodes a JSON list while skipping individual entries whose enum/union
  /// tag is unrecognized by this client (e.g. a newer auto-updated daemon
  /// emitting a newly added `BuddyTurnSource` or `SessionEvent` type).
  static List<T> _decodeTolerantList<T>(
    Object? raw,
    T Function(Map<String, Object?>) fromJson,
  ) {
    if (raw is! List) {
      throw DaemonError(kErrInternal, 'malformed result: expected a list');
    }
    final List<T> out = <T>[];
    for (final Object? item in raw) {
      final Map<String, Object?> map = _resultMap(item);
      try {
        out.add(fromJson(map));
      } on FormatException {
        // Skip forward-incompatible entries rather than failing the whole page.
      }
    }
    return out;
  }
}
