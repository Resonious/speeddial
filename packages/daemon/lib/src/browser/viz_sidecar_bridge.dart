/// Bridges the out-of-process `speeddial-viz-sidecar` binary over a local Unix
/// domain socket into SpeedDial's per-client `browser.tile` / `browser.scene`
/// compositor fan-out.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:speeddial_protocol/speeddial_protocol.dart';

/// Callbacks receiving native viz compositor notifications for one client.
class VizCompositorSubscriber {
  VizCompositorSubscriber({
    required this.clientId,
    required this.targetId,
    required this.onTile,
    required this.onScene,
    this.onTilesEvict,
  });

  final String clientId;
  String targetId;
  final void Function(BrowserTile tile) onTile;
  final void Function(BrowserSceneCommit scene) onScene;
  final void Function(String targetId, List<String> tileIds)? onTilesEvict;
  final Set<String> knownTileIds = <String>{};

  // Conflated 1-slot scene mailbox so slow cellular/relay links never queue
  // hundreds of stale intermediate tiles during fast flings.
  BrowserSceneCommit? pendingScene;
  bool waitingAck = false;
  DateTime lastSentAt = DateTime.fromMillisecondsSinceEpoch(0);
}

/// Manages one `speeddial-viz-sidecar` subprocess + JSONL Unix socket stream.
class VizSidecarBridge {
  VizSidecarBridge._({
    required this.vizSocketPath,
    required this.outSocketPath,
    required Directory? tempDir,
    required Process? process,
    this.onLog,
  }) : _tempDir = tempDir, // ignore: prefer_initializing_formals
       _process = process; // ignore: prefer_initializing_formals

  /// Launches `speeddial-viz-sidecar` on freshly created temp Unix sockets and
  /// connects the downstream JSONL subscriber stream.
  static Future<VizSidecarBridge> start({
    required String sidecarExecutable,
    void Function(String message)? onLog,
  }) async {
    final Directory tempDir = Directory.systemTemp.createTempSync(
      'speeddial-viz-',
    );
    if (!Platform.isWindows) {
      try {
        Process.runSync('chmod', <String>['0700', tempDir.path]);
      } on Object {
        // Best-effort POSIX permission hardening.
      }
    }
    final String vizSock = p.join(tempDir.path, 'viz.sock');
    final String outSock = p.join(tempDir.path, 'out.sock');

    final Process process;
    try {
      process = await Process.start(sidecarExecutable, <String>[
        '--viz-socket',
        vizSock,
        '--out-socket',
        outSock,
      ]);
    } on Object {
      try {
        tempDir.deleteSync(recursive: true);
      } on Object {
        // Ignore cleanup failure.
      }
      rethrow;
    }

    final VizSidecarBridge bridge = VizSidecarBridge._(
      vizSocketPath: vizSock,
      outSocketPath: outSock,
      tempDir: tempDir,
      process: process,
      onLog: onLog,
    );

    unawaited(
      process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(bridge.logSidecarLine)
          .asFuture<void>()
          .catchError((Object _) {}),
    );
    unawaited(process.stdout.drain<void>().catchError((Object _) {}));

    try {
      await bridge._waitForSocketAndConnect();
    } on Object {
      await bridge.dispose();
      rethrow;
    }
    return bridge;
  }

  /// Creates an in-memory bridge fed by synthetic JSONL lines (for unit tests).
  static VizSidecarBridge forTesting({
    required Stream<String> jsonlLines,
    void Function(String message)? onControlMessage,
    void Function(String message)? onLog,
  }) {
    final VizSidecarBridge bridge = VizSidecarBridge._(
      vizSocketPath: '/tmp/fake-viz.sock',
      outSocketPath: '/tmp/fake-out.sock',
      tempDir: null,
      process: null,
      onLog: onLog,
    );
    bridge._testControlSink = onControlMessage;
    bridge._lineSub = jsonlLines.listen(
      bridge._handleJsonLine,
      onError: (Object _) {},
    );
    return bridge;
  }

  static const int _kMaxCachedTiles = 512;
  static const Duration _kFrameLogInterval = Duration(seconds: 2);
  static const Duration _kMissingTileResyncCooldown = Duration(
    milliseconds: 500,
  );
  static final RegExp _kSidecarFramePattern = RegExp(
    r'\[viz-sidecar\] frame=(\d+)\b.*?\bcontent=(\S+)',
  );

  final String vizSocketPath;
  final String outSocketPath;
  final Directory? _tempDir;
  final Process? _process;
  final void Function(String message)? onLog;

  Socket? _outSocket;
  StreamSubscription<String>? _lineSub;
  void Function(String message)? _testControlSink;
  DateTime _lastFrameLogAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastMissingResyncAt = DateTime.fromMillisecondsSinceEpoch(0);
  String? _lastFrameContentSpec;

  final Map<String, VizCompositorSubscriber> _subscribers =
      <String, VizCompositorSubscriber>{};
  final LinkedHashMap<String, BrowserTile> _tileCache =
      LinkedHashMap<String, BrowserTile>();
  final Set<String> _activeSceneTileIds = <String>{};
  BrowserSceneCommit? _latestScene;
  String? _activeTargetId;
  bool _disposed = false;

  /// Forwards a `speeddial-viz-sidecar` stderr line to [onLog], throttling
  /// repetitive per-frame lines during 60Hz animations so diagnostic logs stay
  /// readable while always keeping startup, connection, error, and resize lines.
  void logSidecarLine(String line, {DateTime? now}) {
    final void Function(String message)? sink = onLog;
    if (sink == null) return;
    final RegExpMatch? match = _kSidecarFramePattern.firstMatch(line);
    if (match == null) {
      sink(line);
      return;
    }
    final int frameSeq = int.tryParse(match.group(1)!) ?? 0;
    final String contentSpec = match.group(2)!;
    final DateTime ts = now ?? DateTime.now();
    final bool contentChanged = contentSpec != _lastFrameContentSpec;
    if (frameSeq <= 5 ||
        contentChanged ||
        ts.difference(_lastFrameLogAt) >= _kFrameLogInterval) {
      _lastFrameLogAt = ts;
      _lastFrameContentSpec = contentSpec;
      sink(line);
    }
  }

  bool get isDisposed => _disposed;
  bool get hasSubscribers => _subscribers.isNotEmpty;
  BrowserSceneCommit? get latestScene => _latestScene;

  /// Updates which Chromium tab target ID owns the visible display surface.
  void setActiveTargetId(String targetId) {
    _activeTargetId = targetId;
  }

  /// Registers or updates a compositor subscriber and immediately replays the
  /// latest scene + any missing tiles so static pages paint with zero wait.
  void subscribe(VizCompositorSubscriber subscriber) {
    if (_disposed) return;
    _activeTargetId = subscriber.targetId;
    _subscribers[subscriber.clientId] = subscriber;
    final BrowserSceneCommit? latest = _latestScene;
    if (latest != null) {
      _enqueueSceneForSubscriber(subscriber, latest);
    } else {
      requestSync();
    }
  }

  /// Releases the next conflated scene (and only its referenced missing tiles)
  /// for [clientId].
  void ackScene(String clientId, int seq) {
    if (_disposed) return;
    final VizCompositorSubscriber? sub = _subscribers[clientId];
    if (sub == null) return;
    sub.waitingAck = false;
    _tryFlushSubscriber(sub);
  }

  /// Removes a client from compositor fan-out (all tabs or a specific tab).
  void unsubscribe(String clientId, {String? targetId}) {
    if (targetId == null) {
      _subscribers.remove(clientId);
      return;
    }
    final VizCompositorSubscriber? existing = _subscribers[clientId];
    if (existing != null && existing.targetId == targetId) {
      _subscribers.remove(clientId);
    }
  }

  /// Marks [tileIds] as evicted from [clientId]'s GPU texture cache so they
  /// will be re-uploaded if referenced by a future scene commit (or replayed
  /// immediately if still visible in [_latestScene]).
  void reportClientEviction(String clientId, List<String> tileIds) {
    final VizCompositorSubscriber? sub = _subscribers[clientId];
    if (sub == null) return;
    sub.knownTileIds.removeAll(tileIds);
    final BrowserSceneCommit? latest = _latestScene;
    if (latest != null &&
        tileIds.any((String id) => _activeSceneTileIds.contains(id))) {
      _enqueueSceneForSubscriber(sub, latest);
    }
  }

  /// Requests an immediate replay of the latest scene from `viz-sidecar`.
  void requestSync({bool reset = false}) {
    if (_disposed) return;
    final String msg = jsonEncode(<String, Object?>{
      'method': 'viz.sync',
      'params': <String, Object?>{'reset': reset},
    });
    final void Function(String)? testSink = _testControlSink;
    if (testSink != null) {
      testSink(msg);
      return;
    }
    final Socket? sock = _outSocket;
    if (sock != null) {
      try {
        sock.write('$msg\n');
      } on Object {
        // Best-effort control write.
      }
    }
  }

  Future<void> _waitForSocketAndConnect() async {
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline)) {
      if (_disposed) return;
      if (FileSystemEntity.typeSync(vizSocketPath) !=
              FileSystemEntityType.notFound &&
          FileSystemEntity.typeSync(outSocketPath) !=
              FileSystemEntityType.notFound) {
        try {
          final Socket sock = await Socket.connect(
            InternetAddress(outSocketPath, type: InternetAddressType.unix),
            0,
          ).timeout(const Duration(seconds: 2));
          _outSocket = sock;
          _lineSub = utf8.decoder
              .bind(sock)
              .transform(const LineSplitter())
              .listen(
                _handleJsonLine,
                onError: (Object error) {
                  onLog?.call('viz-sidecar socket error: $error');
                },
                onDone: () {
                  onLog?.call('viz-sidecar output stream closed');
                },
              );
          return;
        } on Object {
          // Sidecar listener not ready yet.
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    throw DaemonError(
      -32010,
      'Timed out waiting for speeddial-viz-sidecar sockets at $outSocketPath',
    );
  }

  void _handleJsonLine(String line) {
    if (_disposed || line.trim().isEmpty) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    final String? method = decoded['method'] as String?;
    final Object? rawParams = decoded['params'];
    if (method == null || rawParams is! Map) return;
    final Map<String, Object?> params = Map<String, Object?>.from(rawParams);

    if (method == 'browser.tile') {
      try {
        final BrowserTile tile = BrowserTile.fromJson(params);
        _cacheTile(tile);
      } on Object {
        // Ignore malformed tile line.
      }
      return;
    }

    if (method == 'browser.scene') {
      final BrowserSceneCommit scene;
      try {
        scene = BrowserSceneCommit.fromJson(params);
      } on Object {
        return;
      }
      _latestScene = scene;
      _touchActiveSceneTiles(scene);
      final String effectiveTarget = _activeTargetId ?? scene.targetId;
      for (final VizCompositorSubscriber sub
          in _subscribers.values.toList(growable: false)) {
        if (sub.targetId == effectiveTarget) {
          _enqueueSceneForSubscriber(sub, scene);
        }
      }
    }
  }

  /// Pins every tile referenced by [scene] and refreshes its LRU recency so
  /// high-frequency animations (e.g. animated backgrounds/spinners) can never
  /// evict static foreground tiles out of [_tileCache].
  void _touchActiveSceneTiles(BrowserSceneCommit scene) {
    _activeSceneTileIds.clear();
    for (final BrowserSceneQuad quad in scene.quads) {
      final String? tileId = quad.tileId;
      if (tileId == null) continue;
      _activeSceneTileIds.add(tileId);
      final BrowserTile? cached = _tileCache.remove(tileId);
      if (cached != null) {
        _tileCache[tileId] = cached;
      }
    }
  }

  void _cacheTile(BrowserTile tile) {
    _tileCache.remove(tile.tileId);
    _tileCache[tile.tileId] = tile;
    final List<String> evicted = <String>[];
    if (_tileCache.length > _kMaxCachedTiles) {
      final List<String> candidates = <String>[];
      for (final String key in _tileCache.keys) {
        if (_tileCache.length - candidates.length <= _kMaxCachedTiles) break;
        if (_activeSceneTileIds.contains(key)) continue;
        candidates.add(key);
      }
      for (final String key in candidates) {
        _tileCache.remove(key);
        evicted.add(key);
      }
    }
    if (evicted.isNotEmpty) {
      for (final VizCompositorSubscriber sub in _subscribers.values) {
        final List<String> relevant = evicted
            .where(sub.knownTileIds.remove)
            .toList(growable: false);
        if (relevant.isNotEmpty) {
          sub.onTilesEvict?.call(sub.targetId, relevant);
        }
      }
    }
  }

  void _enqueueSceneForSubscriber(
    VizCompositorSubscriber sub,
    BrowserSceneCommit scene,
  ) {
    sub.pendingScene = scene;
    _tryFlushSubscriber(sub);
  }

  void _tryFlushSubscriber(VizCompositorSubscriber sub) {
    if (_disposed) return;
    final BrowserSceneCommit? scene = sub.pendingScene;
    if (scene == null) return;
    final DateTime now = DateTime.now();
    // Safety valve: if a client doesn't send `browser.compositor.ack` (e.g.
    // older client or dropped packet), recover automatically after 5 seconds
    // without snowballing frames onto a congested mobile relay link.
    if (sub.waitingAck &&
        now.difference(sub.lastSentAt) < const Duration(seconds: 5)) {
      return;
    }
    if (sub.waitingAck) {
      onLog?.call(
        'viz ack safety-valve triggered for client=${sub.clientId} seq=${scene.seq}',
      );
    }
    sub.pendingScene = null;
    sub.waitingAck = true;
    sub.lastSentAt = now;
    _deliverSceneToSubscriber(sub, scene, sub.targetId);
  }

  void _deliverSceneToSubscriber(
    VizCompositorSubscriber sub,
    BrowserSceneCommit scene,
    String targetId,
  ) {
    final Set<String> seenInFrame = <String>{};
    int missingFromCache = 0;
    for (final BrowserSceneQuad quad in scene.quads) {
      final String? tileId = quad.tileId;
      if (tileId == null || !seenInFrame.add(tileId)) continue;
      if (sub.knownTileIds.contains(tileId)) continue;
      final BrowserTile? tile = _tileCache[tileId];
      if (tile == null) {
        missingFromCache++;
        continue;
      }
      sub.knownTileIds.add(tileId);
      sub.onTile(tile.withTargetId(targetId));
    }
    sub.onScene(scene.withTargetId(targetId));
    if (missingFromCache > 0) {
      final DateTime now = DateTime.now();
      if (now.difference(_lastMissingResyncAt) >= _kMissingTileResyncCooldown) {
        _lastMissingResyncAt = now;
        onLog?.call(
          'viz missing $missingFromCache tile(s) for client=${sub.clientId} seq=${scene.seq}; requesting sidecar resync',
        );
        requestSync(reset: true);
      }
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _subscribers.clear();
    _tileCache.clear();
    final StreamSubscription<String>? lineSub = _lineSub;
    _lineSub = null;
    if (lineSub != null) {
      await lineSub.cancel();
    }
    final Socket? sock = _outSocket;
    _outSocket = null;
    if (sock != null) {
      try {
        await sock.close();
      } on Object {
        sock.destroy();
      }
    }
    final Process? proc = _process;
    if (proc != null) {
      proc.kill(ProcessSignal.sigterm);
      try {
        await proc.exitCode.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        proc.kill(ProcessSignal.sigkill);
      }
    }
    final Directory? dir = _tempDir;
    if (dir != null && dir.existsSync()) {
      try {
        dir.deleteSync(recursive: true);
      } on Object {
        // Best-effort temp socket cleanup.
      }
    }
  }
}
