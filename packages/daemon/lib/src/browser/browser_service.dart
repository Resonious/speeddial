/// Daemon-owned Chromium lifecycle, persistent profile management, tab
/// coordination, loopback CDP lazy-proxy, and human-in-the-loop attention queue.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:uuid/uuid.dart';

import '../executable_lookup.dart';
import '../paths.dart';
import 'browser_tab_controller.dart';
import 'browser_trace_log.dart';
import 'cdp_client.dart';
import 'cdp_lazy_proxy.dart';
import 'viz_browser_installer.dart';
import 'viz_sidecar_bridge.dart';

/// Handle returned by a [BrowserLauncher] representing one running Chromium.
class LaunchedBrowser {
  const LaunchedBrowser({
    required this.debugPort,
    required this.browserWebSocketUrl,
    required this.stop,
    this.onExit,
    this.vizBridge,
  });

  final int debugPort;
  final Uri browserWebSocketUrl;
  final Future<void> Function() stop;
  final Future<void>? onExit;
  final VizSidecarBridge? vizBridge;
}

/// Strategy for launching Chromium; overridden in tests to connect to an
/// in-process fake CDP server without invoking a real browser binary.
typedef BrowserLauncher = Future<LaunchedBrowser> Function({
  required String executable,
  required String userDataDir,
  required bool headless,
});

class _PendingAttention {
  _PendingAttention({required this.attention, this.completer});

  final BrowserAttention attention;
  final Completer<({String outcome, String? note})>? completer;
}

/// Manages the daemon's shared Chromium instance and exposes high-level
/// operations for both `browser.*` RPC handlers and built-in MCP tools.
class BrowserService {
  BrowserService({
    String? dataDir,
    this.headless = true,
    this.executableOverride,
    this.environmentProvider,
    BrowserLauncher? launcher,
    CdpWebSocketConnector? cdpConnector,
    this.settleDelay = const Duration(milliseconds: 150),
    this.onLog,
  }) : _dataDir = dataDir ?? _defaultBrowserDataDir(),
       _customLauncher = launcher,
       _cdpConnector = cdpConnector { // ignore: prefer_initializing_formals
    _trace = BrowserTraceLog(
      logPath: p.join(_dataDir, 'browser.log'),
      onLine: onLog,
    );
    _launcher =
        _customLauncher ??
        ({
          required String executable,
          required String userDataDir,
          required bool headless,
        }) => _launchSystemChromium(
          executable: executable,
          userDataDir: userDataDir,
          headless: headless,
          onLog: (String msg) => _trace.log('launch', msg),
        );
    _executable = resolveChromiumExecutable(
      override: executableOverride,
      extraEnvironment: environmentProvider?.call(),
    );
    _proxy = CdpLazyProxy(
      ensureChromePort: ensureRunningPort,
      resolveTargetId: _resolveTargetIdForProxy,
      onAgentActivity: _handleProxyAgentActivity,
    );
  }

  final String _dataDir;
  final bool headless;
  final String? executableOverride;
  final Map<String, String> Function()? environmentProvider;
  final BrowserLauncher? _customLauncher;
  late final BrowserLauncher _launcher;
  late final BrowserTraceLog _trace;
  final CdpWebSocketConnector? _cdpConnector;
  final Duration settleDelay;
  final void Function(String message)? onLog;
  final Uuid _uuid = const Uuid();

  /// Path to the rotating browser diagnostic log (`<dataDir>/browser.log`).
  String get traceLogPath => _trace.logPath;

  late final CdpLazyProxy _proxy;
  String? _executable;
  String _profileId = kBrowserDefaultProfileId;
  LaunchedBrowser? _launched;
  CdpClient? _cdp;
  StreamSubscription<CdpEvent>? _cdpSub;
  Future<void>? _launching;
  int? _windowHeightInset;
  bool _disposed = false;

  final Map<String, BrowserTabController> _tabsByTargetId =
      <String, BrowserTabController>{};
  final Map<String, BrowserTabController> _tabsBySessionId =
      <String, BrowserTabController>{};
  final Map<String, Future<BrowserTabController>> _attachingTargets =
      <String, Future<BrowserTabController>>{};
  final Map<String, ({String targetId, String filename})> _downloadsByGuid =
      <String, ({String targetId, String filename})>{};
  final List<_PendingAttention> _attentions = <_PendingAttention>[];
  final StreamController<BrowserStatus> _statusController =
      StreamController<BrowserStatus>.broadcast();

  /// Emits whenever browser running state, tab list, or active attention changes.
  Stream<BrowserStatus> get statusChanges => _statusController.stream;

  /// Stable loopback HTTP URL for `SPEEDDIAL_BROWSER_CDP_URL` (available once
  /// [startProxy] has completed).
  String? get cdpProxyUrl => _proxy.url;

  bool get isAvailable {
    _executable ??= resolveChromiumExecutable(
      override: executableOverride,
      extraEnvironment: environmentProvider?.call(),
    );
    return _executable != null;
  }

  bool get isRunning => _launched != null && _cdp != null && !_cdp!.isClosed;

  bool get isVizCompositorActive {
    final VizSidecarBridge? bridge = _launched?.vizBridge;
    return isRunning && bridge != null && !bridge.isDisposed;
  }

  /// Current browser status snapshot.
  BrowserStatus status() {
    final bool available = isAvailable;
    return BrowserStatus(
      available: available,
      running: isRunning,
      vizCompositor: isVizCompositorActive,
      executable: _executable,
      profileId: _profileId,
      cdpProxyUrl: _proxy.url,
      tabs: <BrowserTab>[
        for (final BrowserTabController tab in _tabsByTargetId.values) tab.tab,
      ],
      attention: _attentions.isEmpty ? null : _attentions.first.attention,
    );
  }

  /// Starts the loopback CDP lazy-proxy (0 MB Chromium overhead until first use).
  Future<void> startProxy() async {
    if (_disposed) return;
    await _proxy.start();
  }

  /// Ensures Chromium is running and returns its local CDP port.
  Future<int> ensureRunningPort({String? profileId}) async {
    await ensureRunning(profileId: profileId);
    final LaunchedBrowser? launched = _launched;
    if (launched == null) {
      throw DaemonError(-32010, 'Shared browser failed to start');
    }
    return launched.debugPort;
  }

  /// Lazily launches Chromium (if not already running) and attaches to existing
  /// page targets.
  Future<BrowserStatus> ensureRunning({String? profileId}) async {
    if (_disposed) {
      throw DaemonError(-32010, 'Browser service is closed');
    }
    final String requestedProfile = _sanitizeProfileId(
      profileId ?? _profileId,
    );
    if (isRunning && requestedProfile == _profileId) {
      return status();
    }
    if (isRunning && requestedProfile != _profileId) {
      await stop();
    }
    _profileId = requestedProfile;

    final Future<void>? inFlight = _launching;
    if (inFlight != null) {
      await inFlight;
      return status();
    }

    final Completer<void> completer = Completer<void>();
    // Attach a no-op error listener so if _startBrowserLocked throws while no
    // second concurrent caller awaits _launching, completeError cannot escape
    // as an unhandled async exception into the root zone.
    unawaited(completer.future.catchError((Object _) {}));
    _launching = completer.future;
    try {
      await _startBrowserLocked();
      completer.complete();
    } on Object catch (error, stackTrace) {
      completer.completeError(error, stackTrace);
      rethrow;
    } finally {
      _launching = null;
    }
    return status();
  }

  /// Stops the running Chromium process while preserving the persistent profile.
  Future<void> stop() async {
    final CdpClient? cdp = _cdp;
    _cdp = null;
    final StreamSubscription<CdpEvent>? sub = _cdpSub;
    _cdpSub = null;
    if (sub != null) await sub.cancel();

    final List<BrowserTabController> tabs = _tabsByTargetId.values.toList(
      growable: false,
    );
    _tabsByTargetId.clear();
    _tabsBySessionId.clear();
    _attachingTargets.clear();
    for (final BrowserTabController tab in tabs) {
      await tab.dispose();
    }
    if (cdp != null) {
      await cdp.close();
    }

    final LaunchedBrowser? launched = _launched;
    _launched = null;
    _windowHeightInset = null;
    if (launched != null) {
      try {
        await launched.stop();
      } on Object {
        // Best-effort process teardown.
      }
    }
    _emitStatus();
  }

  /// Creates a new page tab and returns its metadata. When [url] is non-blank
  /// and only a single `about:blank` tab is open, reuses that tab instead of
  /// accumulating empty tabs.
  Future<BrowserTab> createTab({String? url}) async {
    await ensureRunning();
    final String targetUrl =
        (url == null || url.trim().isEmpty)
            ? 'about:blank'
            : normalizeBrowserUrl(url);
    if (targetUrl != 'about:blank' && _tabsByTargetId.length == 1) {
      final BrowserTabController lone = _tabsByTargetId.values.first;
      if (lone.tab.url.isEmpty || lone.tab.url == 'about:blank') {
        return lone.navigate(url: targetUrl);
      }
    }
    final Map<String, Object?> result = await _cdp!.call(
      'Target.createTarget',
      <String, Object?>{'url': targetUrl},
    );
    final String targetId = result['targetId']! as String;
    final BrowserTabController controller = await _ensureTabAttached(
      targetId,
      url: targetUrl,
    );
    _emitStatus();
    return controller.tab;
  }

  /// Closes a page tab by [targetId].
  Future<void> closeTab(String targetId) async {
    if (!isRunning) return;
    await _cdp!.call(
      'Target.closeTarget',
      <String, Object?>{'targetId': targetId},
    );
    await _removeTab(targetId);
  }

  /// Brings [targetId] to front in Chromium.
  Future<BrowserTab> activateTab(String targetId) async {
    await ensureRunning();
    final BrowserTabController tab = _requireTab(targetId);
    await _cdp!.call(
      'Target.activateTarget',
      <String, Object?>{'targetId': targetId},
    );
    _launched?.vizBridge?.setActiveTargetId(targetId);
    if (tab.hasSubscribers) {
      await tab.syncWindowBounds();
    }
    _launched?.vizBridge?.requestSync();
    return tab.tab;
  }

  /// Navigates [targetId] by URL or history/reload action.
  Future<BrowserTab> navigate({
    required String targetId,
    String? url,
    String? action,
  }) async {
    await ensureRunning();
    final BrowserTabController tab = _requireTab(targetId);
    return tab.navigate(url: url, action: action);
  }

  /// Changes the viewport mode and dimensions for [targetId].
  Future<BrowserTab> setViewport({
    required String targetId,
    required BrowserViewportMode mode,
    int? width,
    int? height,
    double? deviceScaleFactor,
  }) async {
    await ensureRunning();
    _trace.log(
      'viewport',
      'target=$targetId mode=${mode.name} ${width ?? '-'}x${height ?? '-'}@${deviceScaleFactor ?? '-'}',
    );
    final BrowserTabController tab = _requireTab(targetId);
    return tab.setViewport(
      mode: mode,
      width: width,
      height: height,
      deviceScaleFactor: deviceScaleFactor,
    );
  }

  /// Subscribes [clientId] to frames and interactive events for [targetId].
  Future<({BrowserTab tab, BrowserFrame? frame})> subscribe({
    required String targetId,
    required BrowserTabSubscriber subscriber,
  }) async {
    await ensureRunning();
    final BrowserTabController tab = _requireTab(targetId);
    try {
      await _cdp!.call(
        'Target.activateTarget',
        <String, Object?>{'targetId': targetId},
      );
    } on Object {
      // Best-effort tab activation before streaming.
    }
    final BrowserFrame? frame = await tab.subscribe(subscriber);
    return (tab: tab.tab, frame: frame);
  }

  /// Subscribes [clientId] to native `viz` compositor tiles + scenes for
  /// [targetId] when the `viz-sidecar` pipeline is active, falling back
  /// transparently to standard CDP screencast when running stock Chrome.
  Future<({BrowserTab tab, bool compositorActive, BrowserFrame? frame})>
  subscribeCompositor({
    required String targetId,
    required BrowserTabSubscriber subscriber,
    required void Function(BrowserTile tile) onTile,
    required void Function(BrowserSceneCommit scene) onScene,
    void Function(String targetId, List<String> tileIds)? onTilesEvict,
  }) async {
    await ensureRunning();
    final VizSidecarBridge? bridge = _launched?.vizBridge;
    if (bridge == null || bridge.isDisposed) {
      _trace.log(
        'sub',
        'screencast fallback client=${subscriber.clientId} target=$targetId vizActive=false',
      );
      final ({BrowserTab tab, BrowserFrame? frame}) fallback = await subscribe(
        targetId: targetId,
        subscriber: subscriber,
      );
      return (tab: fallback.tab, compositorActive: false, frame: fallback.frame);
    }

    final BrowserTabController tab = _requireTab(targetId);
    _trace.log(
      'sub',
      'compositor client=${subscriber.clientId} target=$targetId vizActive=true',
    );
    try {
      await _cdp!.call(
        'Target.activateTarget',
        <String, Object?>{'targetId': targetId},
      );
    } on Object {
      // Best-effort tab activation before streaming.
    }
    await tab.subscribe(
      BrowserTabSubscriber(
        clientId: subscriber.clientId,
        maxWidth: subscriber.maxWidth,
        maxHeight: subscriber.maxHeight,
        quality: subscriber.quality,
        maxFps: subscriber.maxFps,
        compositorOnly: true,
        onFrame: subscriber.onFrame,
        onInputFocus: subscriber.onInputFocus,
        onDialog: subscriber.onDialog,
        onFileChooser: subscriber.onFileChooser,
        onSelectMenu: subscriber.onSelectMenu,
        onDownload: subscriber.onDownload,
        onAgentActivity: subscriber.onAgentActivity,
      ),
    );
    bridge.subscribe(
      VizCompositorSubscriber(
        clientId: subscriber.clientId,
        targetId: targetId,
        onTile: onTile,
        onScene: onScene,
        onTilesEvict: onTilesEvict,
      ),
    );
    return (tab: tab.tab, compositorActive: true, frame: null);
  }

  /// Synchronizes a compositor client's 120fps local scroll/zoom state back to
  /// Chromium so newly exposed tiles are rasterized immediately.
  Future<void> compositorScroll({
    required String targetId,
    int scrollNodeId = 0,
    required double scrollX,
    required double scrollY,
    double? pageScale,
  }) async {
    await ensureRunning();
    await _requireTab(targetId).syncCompositorScroll(
      scrollNodeId: scrollNodeId,
      scrollX: scrollX,
      scrollY: scrollY,
      pageScale: pageScale,
    );
  }

  /// Releases the next conflated compositor scene for [clientId].
  void ackCompositorScene({
    required String clientId,
    required String targetId,
    required int seq,
  }) {
    _launched?.vizBridge?.ackScene(clientId, seq);
  }

  /// Records tile IDs evicted from [clientId]'s GPU cache so they are
  /// re-uploaded if referenced by a future scene commit.
  void reportCompositorEviction({
    required String clientId,
    required List<String> tileIds,
  }) {
    _launched?.vizBridge?.reportClientEviction(clientId, tileIds);
  }

  /// Unsubscribes [clientId] from [targetId] (or all tabs if [targetId] is null).
  Future<void> unsubscribe(String clientId, {String? targetId}) async {
    _launched?.vizBridge?.unsubscribe(clientId, targetId: targetId);
    if (targetId != null) {
      await _tabsByTargetId[targetId]?.unsubscribe(clientId);
      return;
    }
    final List<BrowserTabController> tabs = _tabsByTargetId.values.toList(
      growable: false,
    );
    for (final BrowserTabController tab in tabs) {
      await tab.unsubscribe(clientId);
    }
  }

  /// Releases the next conflated frame for [clientId] on [targetId].
  void ackFrame({
    required String clientId,
    required String targetId,
    required int frameId,
    int? quality,
  }) {
    _tabsByTargetId[targetId]?.ackFrame(clientId, frameId, quality: quality);
  }

  Future<void> dispatchPointer({
    required String targetId,
    required String kind,
    required double x,
    required double y,
    double deltaX = 0,
    double deltaY = 0,
    String button = 'left',
    int clickCount = 1,
    int modifiers = 0,
  }) async {
    await ensureRunning();
    await _withTabRetry(
      targetId,
      (BrowserTabController tab) => tab.dispatchPointer(
        kind: kind,
        x: x,
        y: y,
        deltaX: deltaX,
        deltaY: deltaY,
        button: button,
        clickCount: clickCount,
        modifiers: modifiers,
      ),
    );
  }

  Future<void> dispatchKey({
    required String targetId,
    required String type,
    String? key,
    String? code,
    String? text,
    int? windowsVirtualKeyCode,
    int modifiers = 0,
  }) async {
    await ensureRunning();
    await _withTabRetry(
      targetId,
      (BrowserTabController tab) => tab.dispatchKey(
        type: type,
        key: key,
        code: code,
        text: text,
        windowsVirtualKeyCode: windowsVirtualKeyCode,
        modifiers: modifiers,
      ),
    );
  }

  Future<void> insertText({
    required String targetId,
    required String text,
    bool replaceAll = false,
  }) async {
    await ensureRunning();
    await _withTabRetry(
      targetId,
      (BrowserTabController tab) =>
          tab.insertText(text, replaceAll: replaceAll),
    );
  }

  static bool _isDetachedSessionError(Object error) {
    if (error is! CdpException) return false;
    final String msg = error.message.toLowerCase();
    return msg.contains('session with given id not found') ||
        msg.contains('target closed') ||
        msg.contains('session closed');
  }

  Future<T> _withTabRetry<T>(
    String targetId,
    Future<T> Function(BrowserTabController tab) action,
  ) async {
    final BrowserTabController tab = _requireTab(targetId);
    try {
      return await action(tab);
    } on Object catch (error) {
      _trace.log(
        'rpc-err',
        'target=$targetId session=${tab.sessionId} error=$error',
      );
      if (!_isDetachedSessionError(error) || _cdp == null || _cdp!.isClosed) {
        rethrow;
      }
      _trace.log('reattach', 'reattaching detached target=$targetId');
      final BrowserTab prev = tab.tab;
      final List<BrowserTabSubscriber> prevSubs = tab.subscribers;
      await _removeTab(targetId);
      final BrowserTabController reattached = await _ensureTabAttached(
        targetId,
        url: prev.url,
        title: prev.title,
      );
      await reattached.setViewport(
        mode: prev.viewportMode,
        width: prev.width,
        height: prev.height,
        deviceScaleFactor: prev.deviceScaleFactor,
      );
      for (final BrowserTabSubscriber sub in prevSubs) {
        await reattached.subscribe(sub);
      }
      return action(reattached);
    }
  }

  Future<void> blurInput(String targetId) async {
    if (!isRunning) return;
    await _tabsByTargetId[targetId]?.blur();
  }

  Future<void> handleDialog({
    required String targetId,
    required bool accept,
    String? promptText,
  }) async {
    await ensureRunning();
    await _requireTab(targetId).handleDialog(
      accept: accept,
      promptText: promptText,
    );
  }

  Future<void> respondFileChooser({
    required String targetId,
    required int backendNodeId,
    required List<String> files,
  }) async {
    await ensureRunning();
    await _requireTab(targetId).respondFileChooser(
      backendNodeId: backendNodeId,
      files: files,
    );
  }

  Future<void> respondSelectMenu({
    required String targetId,
    required int selectId,
    List<int>? selectedIndices,
  }) async {
    await ensureRunning();
    await _withTabRetry(
      targetId,
      (BrowserTabController tab) => tab.respondSelectMenu(
        selectId: selectId,
        selectedIndices: selectedIndices,
      ),
    );
  }

  // -------------------------------------------------------------------------
  // Human-in-the-loop Attention Queue
  // -------------------------------------------------------------------------

  /// Creates an attention request and optionally waits until the user resolves
  /// it via [resolveAttention].
  Future<({BrowserAttention attention, Future<({String outcome, String? note})>? completion})>
  requestAttention({
    required String reason,
    String? sessionId,
    String? tabId,
    String? url,
    bool blocking = true,
  }) async {
    await ensureRunning();
    BrowserTabController tab;
    if (tabId != null && _tabsByTargetId.containsKey(tabId)) {
      tab = _tabsByTargetId[tabId]!;
      if (url != null && url.trim().isNotEmpty) {
        await tab.navigate(url: url);
      }
    } else if (url != null && url.trim().isNotEmpty) {
      final BrowserTab created = await createTab(url: url);
      tab = _tabsByTargetId[created.id]!;
    } else if (_tabsByTargetId.isNotEmpty) {
      tab = _tabsByTargetId.values.first;
    } else {
      final BrowserTab created = await createTab(url: 'about:blank');
      tab = _tabsByTargetId[created.id]!;
    }

    final BrowserAttention attention = BrowserAttention(
      id: _uuid.v4().replaceAll('-', ''),
      sessionId: sessionId,
      tabId: tab.targetId,
      reason: reason.trim(),
      url: tab.tab.url.isEmpty ? url : tab.tab.url,
      createdAt: DateTime.now().toUtc(),
      blocking: blocking,
    );
    final Completer<({String outcome, String? note})>? completer = blocking
        ? Completer<({String outcome, String? note})>()
        : null;
    _attentions.add(
      _PendingAttention(attention: attention, completer: completer),
    );
    _emitStatus();
    return (attention: attention, completion: completer?.future);
  }

  /// Resolves an active attention request (called from `browser.attention.resolve`
  /// or `browser_release_attention`).
  BrowserAttention? resolveAttention({
    required String attentionId,
    required String outcome,
    String? note,
  }) {
    final int idx = _attentions.indexWhere(
      (_PendingAttention item) => item.attention.id == attentionId,
    );
    if (idx < 0) return null;
    final _PendingAttention removed = _attentions.removeAt(idx);
    final Completer<({String outcome, String? note})>? completer =
        removed.completer;
    if (completer != null && !completer.isCompleted) {
      completer.complete((outcome: outcome, note: note));
    }
    _emitStatus();
    return removed.attention;
  }

  /// Cancels any parked attention requests owned by [sessionId] (e.g. on turn
  /// cancel or session delete).
  void cancelAttentionForSession(String sessionId) {
    bool changed = false;
    _attentions.removeWhere((_PendingAttention item) {
      if (item.attention.sessionId != sessionId) return false;
      changed = true;
      final Completer<({String outcome, String? note})>? c = item.completer;
      if (c != null && !c.isCompleted) {
        c.complete((outcome: 'cancel', note: 'Session cancelled'));
      }
      return true;
    });
    if (changed) _emitStatus();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final _PendingAttention item in _attentions) {
      final Completer<({String outcome, String? note})>? c = item.completer;
      if (c != null && !c.isCompleted) {
        c.complete((outcome: 'cancel', note: 'Daemon shutting down'));
      }
    }
    _attentions.clear();
    await stop();
    await _proxy.close();
    _trace.close();
    if (!_statusController.isClosed) {
      await _statusController.close();
    }
  }

  // -------------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------------

  Future<void> _startBrowserLocked() async {
    _executable ??= resolveChromiumExecutable(
      override: executableOverride,
      extraEnvironment: environmentProvider?.call(),
    );
    final String? exe = _executable;
    if (exe == null) {
      throw DaemonError(
        -32010,
        'No Chromium or Google Chrome binary found on this host. '
        'Install Chrome/Chromium or set SPEEDDIAL_BROWSER_EXECUTABLE.',
      );
    }

    final String profileDir = p.join(_dataDir, 'profiles', _profileId);
    final String downloadDir = p.join(_dataDir, 'downloads');
    _ensurePrivateDir(profileDir);
    _ensurePrivateDir(downloadDir);

    final LaunchedBrowser launched = await _launcher(
      executable: exe,
      userDataDir: profileDir,
      headless: headless,
    );
    _launched = launched;

    final CdpClient cdp;
    try {
      cdp = await CdpClient.connect(
        launched.browserWebSocketUrl,
        connector: _cdpConnector,
      );
    } on Object {
      _launched = null;
      await launched.stop();
      rethrow;
    }

    _cdp = cdp;
    _cdpSub = cdp.events.listen(_handleCdpEvent);
    unawaited(
      cdp.done.then((_) {
        if (identical(_cdp, cdp) && !_disposed) {
          _trace.log('cdp', 'Shared Chromium CDP connection closed');
          unawaited(stop());
        }
      }),
    );

    // Enable download tracking & target discovery at the browser level.
    try {
      await cdp.call('Browser.setDownloadBehavior', <String, Object?>{
        'behavior': 'allowAndName',
        'downloadPath': downloadDir,
        'eventsEnabled': true,
      });
    } on Object {
      // Older/fake CDP servers may omit Browser.setDownloadBehavior.
    }
    try {
      await cdp.call('Target.setDiscoverTargets', const <String, Object?>{
        'discover': true,
      });
    } on Object {
      // Best-effort.
    }

    // Attach to existing page targets or open an initial blank tab.
    final Map<String, Object?> targetsRes = await cdp.call('Target.getTargets');
    final List<Object?> infos =
        (targetsRes['targetInfos'] as List<Object?>?) ?? const <Object?>[];
    for (final Object? raw in infos) {
      if (raw is! Map) continue;
      if (raw['type'] != 'page') continue;
      final String? id = raw['targetId'] as String?;
      if (id == null || id.isEmpty) continue;
      await _ensureTabAttached(
        id,
        url: raw['url'] as String?,
        title: raw['title'] as String?,
      );
    }
    if (_tabsByTargetId.isEmpty) {
      final Map<String, Object?> created = await cdp.call(
        'Target.createTarget',
        const <String, Object?>{'url': 'about:blank'},
      );
      final String? id = created['targetId'] as String?;
      if (id != null && id.isNotEmpty) {
        await _ensureTabAttached(id, url: 'about:blank');
      }
    }
    _emitStatus();
  }

  Future<BrowserTabController> _ensureTabAttached(
    String targetId, {
    String? url,
    String? title,
  }) async {
    final BrowserTabController? existing = _tabsByTargetId[targetId];
    if (existing != null) {
      existing.updateTargetInfo(url: url, title: title);
      return existing;
    }
    final Future<BrowserTabController>? inFlight = _attachingTargets[targetId];
    if (inFlight != null) {
      final BrowserTabController tab = await inFlight;
      tab.updateTargetInfo(url: url, title: title);
      return tab;
    }
    final Future<BrowserTabController> future = _attachTabLocked(
      targetId,
      url: url,
      title: title,
    );
    _attachingTargets[targetId] = future;
    try {
      return await future;
    } finally {
      if (identical(_attachingTargets[targetId], future)) {
        _attachingTargets.remove(targetId);
      }
    }
  }

  Future<BrowserTabController> _attachTabLocked(
    String targetId, {
    String? url,
    String? title,
  }) async {
    final CdpClient? cdp = _cdp;
    if (cdp == null || cdp.isClosed) {
      throw DaemonError(-32010, 'Browser is not running');
    }
    final Map<String, Object?> attached = await cdp.call(
      'Target.attachToTarget',
      <String, Object?>{'targetId': targetId, 'flatten': true},
    );
    final String sessionId = attached['sessionId']! as String;
    _windowHeightInset ??= await _measureWindowHeightInset(cdp, sessionId);
    final BrowserTabController controller = BrowserTabController(
      targetId: targetId,
      sessionId: sessionId,
      cdp: cdp,
      initialTab: BrowserTab(
        id: targetId,
        url: url ?? 'about:blank',
        title: title ?? '',
      ),
      windowHeightInset: () => _windowHeightInset ?? 0,
      settleDelay: settleDelay,
      onTabChanged: (_) => _emitStatus(),
      onLog: (String msg) => _trace.log('tab:$targetId', msg),
    );
    _trace.log(
      'target',
      'attached target=$targetId session=$sessionId url=${url ?? "about:blank"}',
    );
    _tabsByTargetId[targetId] = controller;
    _tabsBySessionId[sessionId] = controller;
    await controller.initialize();
    return controller;
  }

  Future<int> _measureWindowHeightInset(
    CdpClient cdp,
    String sessionId,
  ) async {
    try {
      final Map<String, Object?> res = await cdp.call(
        'Runtime.evaluate',
        const <String, Object?>{
          'expression': 'Math.max(0, window.outerHeight - window.innerHeight)',
          'returnByValue': true,
          'silent': true,
        },
        sessionId,
      );
      final Object? resultObj = res['result'];
      if (resultObj is Map) {
        final Object? val = resultObj['value'];
        if (val is num) {
          return val.round().clamp(0, 300);
        }
      }
    } on Object {
      // Fake/minimal CDP servers omit Runtime.evaluate results.
    }
    return 0;
  }

  Future<void> _removeTab(String targetId) async {
    final BrowserTabController? removed = _tabsByTargetId.remove(targetId);
    if (removed == null) return;
    _tabsBySessionId.remove(removed.sessionId);
    await removed.dispose();
    _emitStatus();
  }

  BrowserTabController _requireTab(String targetId) {
    final BrowserTabController? tab = _tabsByTargetId[targetId];
    if (tab == null) {
      throw DaemonError(-32002, 'Browser tab not found: $targetId');
    }
    return tab;
  }

  void _handleCdpEvent(CdpEvent event) {
    if (_disposed) return;
    final String? sid = event.sessionId;
    if (sid != null) {
      _tabsBySessionId[sid]?.handleCdpEvent(event);
      return;
    }
    switch (event.method) {
      case 'Target.targetCreated':
        final Object? info = event.params['targetInfo'];
        if (info is Map && info['type'] == 'page') {
          final String? id = info['targetId'] as String?;
          if (id != null && !_tabsByTargetId.containsKey(id)) {
            unawaited(
              _ensureTabAttached(
                id,
                url: info['url'] as String?,
                title: info['title'] as String?,
              ).then((_) => _emitStatus()).catchError((Object _) {}),
            );
          }
        }
      case 'Target.targetInfoChanged':
        final Object? info = event.params['targetInfo'];
        if (info is Map && info['type'] == 'page') {
          final String? id = info['targetId'] as String?;
          if (id != null) {
            _tabsByTargetId[id]?.updateTargetInfo(
              url: info['url'] as String?,
              title: info['title'] as String?,
            );
          }
        }
      case 'Target.targetDestroyed':
        final String? id = event.params['targetId'] as String?;
        if (id != null) {
          _trace.log('target', 'destroyed target=$id');
          unawaited(_removeTab(id));
        }
      case 'Target.detachedFromTarget':
        final String? detachedSid = event.params['sessionId'] as String?;
        final String? detachedTid =
            (event.params['targetId'] as String?) ??
            (detachedSid != null ? _tabsBySessionId[detachedSid]?.targetId : null);
        _trace.log(
          'target',
          'detachedFromTarget target=$detachedTid session=$detachedSid',
        );
        if (detachedTid != null && _tabsByTargetId.containsKey(detachedTid)) {
          final BrowserTabController oldTab = _tabsByTargetId[detachedTid]!;
          final BrowserTab prev = oldTab.tab;
          final List<BrowserTabSubscriber> prevSubs = oldTab.subscribers;
          unawaited(
            _removeTab(detachedTid).then((_) async {
              if (_disposed || _cdp == null || _cdp!.isClosed) return;
              try {
                final BrowserTabController reattached = await _ensureTabAttached(
                  detachedTid,
                  url: prev.url,
                  title: prev.title,
                );
                await reattached.setViewport(
                  mode: prev.viewportMode,
                  width: prev.width,
                  height: prev.height,
                  deviceScaleFactor: prev.deviceScaleFactor,
                );
                for (final BrowserTabSubscriber sub in prevSubs) {
                  await reattached.subscribe(sub);
                }
                _emitStatus();
              } on Object {
                // Target no longer exists; leave removed.
              }
            }),
          );
        }
      case 'Browser.downloadWillBegin':
        final String? guid = event.params['guid'] as String?;
        if (guid != null) {
          final String filename =
              (event.params['suggestedFilename'] as String?) ?? guid;
          final String targetId = _tabsByTargetId.keys.isNotEmpty
              ? _tabsByTargetId.keys.first
              : '';
          _downloadsByGuid[guid] = (targetId: targetId, filename: filename);
          _tabsByTargetId[targetId]?.notifyDownload(
            BrowserDownload(
              guid: guid,
              targetId: targetId,
              filename: filename,
              state: 'inProgress',
            ),
          );
        }
      case 'Browser.downloadProgress':
        final String? guid = event.params['guid'] as String?;
        if (guid == null) return;
        final ({String targetId, String filename})? meta =
            _downloadsByGuid[guid];
        if (meta == null) return;
        final String state = (event.params['state'] as String?) ?? 'inProgress';
        final String? path = state == 'completed'
            ? p.join(_dataDir, 'downloads', guid)
            : null;
        final BrowserDownload download = BrowserDownload(
          guid: guid,
          targetId: meta.targetId,
          filename: meta.filename,
          state: state,
          path: path,
          receivedBytes: (event.params['receivedBytes'] as num?)?.toInt() ?? 0,
          totalBytes: (event.params['totalBytes'] as num?)?.toInt(),
        );
        _tabsByTargetId[meta.targetId]?.notifyDownload(download);
        if (state != 'inProgress') {
          _downloadsByGuid.remove(guid);
        }
    }
  }

  String? _resolveTargetIdForProxy(String? sessionId, String? pathTargetId) {
    if (pathTargetId != null && _tabsByTargetId.containsKey(pathTargetId)) {
      return pathTargetId;
    }
    if (sessionId != null) {
      final BrowserTabController? tab = _tabsBySessionId[sessionId];
      if (tab != null) return tab.targetId;
    }
    return _tabsByTargetId.isNotEmpty ? _tabsByTargetId.keys.first : null;
  }

  void _handleProxyAgentActivity(BrowserAgentActivity activity) {
    _tabsByTargetId[activity.targetId]?.notifyAgentActivity(activity);
  }

  void _emitStatus() {
    if (_disposed || _statusController.isClosed) return;
    _statusController.add(status());
  }

  static String _sanitizeProfileId(String raw) {
    final String cleaned = raw.trim();
    if (cleaned.isEmpty ||
        !RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(cleaned)) {
      return kBrowserDefaultProfileId;
    }
    return cleaned;
  }

  static String _defaultBrowserDataDir() {
    final String home = homeDir() ?? Directory.current.path;
    return p.join(home, '.speeddial', 'browser');
  }

  static void _ensurePrivateDir(String path) {
    final Directory dir = Directory(path);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    if (!Platform.isWindows) {
      try {
        Process.runSync('chmod', <String>['0700', dir.path]);
      } on Object {
        // Best-effort POSIX permission hardening.
      }
    }
  }

  /// Discovers a Chrome/Chromium executable: explicit override, environment
  /// (`SPEEDDIAL_BROWSER_EXECUTABLE`), PATH, macOS app bundles, and cached
  /// Playwright / Puppeteer Chromium installs.
  static String? resolveChromiumExecutable({
    String? override,
    Map<String, String>? extraEnvironment,
    String? homeOverride,
  }) {
    final Map<String, String> env = <String, String>{
      ...Platform.environment,
      ...?extraEnvironment,
    };
    final String? envOverride = env['SPEEDDIAL_BROWSER_EXECUTABLE'];
    for (final String? candidate in <String?>[override, envOverride]) {
      if (candidate != null && candidate.trim().isNotEmpty) {
        final String resolved = expandTilde(
          candidate.trim(),
          home: homeOverride,
        );
        if (File(resolved).existsSync()) return resolved;
        final String? onPath = resolveExecutable(resolved, env);
        if (onPath != null) return onPath;
      }
    }

    // Prefer SpeedDial's installed viz-compositor Chromium bundle on Linux when
    // both `chrome` and `speeddial-viz-sidecar` are present.
    if (Platform.isLinux) {
      final VizBrowserInstallation? viz = resolveInstalledVizBrowser(
        homeOverride: homeOverride,
        extraEnvironment: extraEnvironment,
      );
      if (viz != null) return viz.chromePath;
    }

    const List<String> pathCandidates = <String>[
      'google-chrome',
      'google-chrome-stable',
      'chromium',
      'chromium-browser',
      'brave-browser',
      'microsoft-edge',
    ];
    for (final String name in pathCandidates) {
      final String? found = resolveExecutable(name, env);
      if (found != null) return found;
    }

    if (Platform.isLinux) {
      const List<String> linuxPaths = <String>[
        '/opt/google/chrome/chrome',
        '/opt/brave.com/brave/brave',
      ];
      for (final String path in linuxPaths) {
        if (File(path).existsSync()) return path;
      }
    }

    if (Platform.isMacOS) {
      const List<String> macPaths = <String>[
        '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
        '/Applications/Chromium.app/Contents/MacOS/Chromium',
        '/Applications/Brave Browser.app/Contents/MacOS/Brave Browser',
      ];
      for (final String path in macPaths) {
        if (File(path).existsSync()) return path;
      }
    }

    final String? home = homeOverride ?? homeDir();
    if (home != null && home.isNotEmpty) {
      final String? cached = _findCachedChromium(home);
      if (cached != null) return cached;
    }
    return null;
  }

  static String? _findCachedChromium(String home) {
    final List<String> playwrightRoots = <String>[
      if (Platform.isMacOS) p.join(home, 'Library', 'Caches', 'ms-playwright'),
      p.join(home, '.cache', 'ms-playwright'),
    ];
    for (final String root in playwrightRoots) {
      final Directory dir = Directory(root);
      if (!dir.existsSync()) continue;
      final List<Directory> entries = dir
          .listSync()
          .whereType<Directory>()
          .where((Directory d) => p.basename(d.path).startsWith('chromium-'))
          .toList()
        ..sort((Directory a, Directory b) => b.path.compareTo(a.path));
      for (final Directory entry in entries) {
        for (final List<String> rel in const <List<String>>[
          <String>['chrome-linux64', 'chrome'],
          <String>['chrome-linux', 'chrome'],
          <String>[
            'chrome-mac-arm64',
            'Google Chrome for Testing.app',
            'Contents',
            'MacOS',
            'Google Chrome for Testing',
          ],
          <String>[
            'chrome-mac-arm64',
            'Chromium.app',
            'Contents',
            'MacOS',
            'Chromium',
          ],
          <String>[
            'chrome-mac',
            'Chromium.app',
            'Contents',
            'MacOS',
            'Chromium',
          ],
          <String>['chrome-win', 'chrome.exe'],
          <String>['chrome-win64', 'chrome.exe'],
        ]) {
          final String candidate = p.joinAll(<String>[entry.path, ...rel]);
          if (File(candidate).existsSync()) return candidate;
        }
      }
    }

    final Directory puppeteerChrome = Directory(
      p.join(home, '.cache', 'puppeteer', 'chrome'),
    );
    if (puppeteerChrome.existsSync()) {
      final List<Directory> versions = puppeteerChrome
          .listSync()
          .whereType<Directory>()
          .toList()
        ..sort((Directory a, Directory b) => b.path.compareTo(a.path));
      for (final Directory version in versions) {
        for (final List<String> rel in const <List<String>>[
          <String>['chrome-linux64', 'chrome'],
          <String>['chrome-linux', 'chrome'],
          <String>['chrome-mac-arm64', 'Google Chrome for Testing.app', 'Contents', 'MacOS', 'Google Chrome for Testing'],
          <String>['chrome-win64', 'chrome.exe'],
        ]) {
          final String candidate = p.joinAll(<String>[version.path, ...rel]);
          if (File(candidate).existsSync()) return candidate;
        }
      }
    }
    return null;
  }

  /// Builds the Chromium launch CLI arguments.
  ///
  /// When [useVirtualDisplay] is true on Linux (headed inside a private Xvfb
  /// display), `--headless=new` is omitted and `--ozone-platform=x11` pins
  /// rendering to the off-screen Xvfb display instead of any Wayland desktop.
  static List<String> buildChromiumLaunchArgs({
    required String userDataDir,
    required bool headless,
    required bool useVirtualDisplay,
    bool enableVizExport = false,
    bool? isLinuxOverride,
  }) {
    final bool isLinux = isLinuxOverride ?? Platform.isLinux;
    return <String>[
      if (headless && !useVirtualDisplay) '--headless=new',
      if (useVirtualDisplay && isLinux) '--ozone-platform=x11',
      if (enableVizExport) '--disable-gpu',
      if (enableVizExport) '--disable-gpu-sandbox',
      if (enableVizExport) '--force-device-scale-factor=2',
      '--remote-debugging-port=0',
      '--remote-debugging-address=127.0.0.1',
      '--user-data-dir=$userDataDir',
      '--no-first-run',
      '--no-default-browser-check',
      '--disable-background-networking',
      '--disable-component-update',
      '--disable-sync',
      '--disable-blink-features=AutomationControlled',
      '--window-size=$kBrowserDefaultDesktopWidth,$kBrowserDefaultDesktopHeight',
      if (isLinux) '--password-store=basic',
      'about:blank',
    ];
  }

  /// Launches a private off-screen `Xvfb` display on Linux so Chromium can run
  /// headed (avoiding `--headless=new` incompatibilities) without opening a
  /// visible window on the host desktop. Returns null if `Xvfb` is unavailable
  /// or cannot bind a display.
  static Future<({String display, Future<void> Function() stop})?>
  _startVirtualDisplay() async {
    if (!Platform.isLinux) return null;
    final String? xvfbPath = resolveExecutable('Xvfb', Platform.environment);
    if (xvfbPath == null) return null;

    Process? xvfb;
    try {
      xvfb = await Process.start(xvfbPath, const <String>[
        '-displayfd',
        '1',
        '-screen',
        '0',
        '3840x2400x24',
        '-nolisten',
        'tcp',
      ]);
      final Completer<String> ready = Completer<String>();
      unawaited(ready.future.catchError((Object _) => ''));
      final StreamSubscription<String> stdoutSub = xvfb.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((String line) {
            final String trimmed = line.trim();
            if (trimmed.isNotEmpty && !ready.isCompleted) {
              ready.complete(':$trimmed');
            }
          });
      unawaited(xvfb.stderr.drain<void>());
      unawaited(
        xvfb.exitCode.then((int code) {
          if (!ready.isCompleted) {
            ready.completeError(
              StateError('Xvfb exited with code $code before ready'),
            );
          }
        }),
      );
      final String display;
      try {
        display = await ready.future.timeout(const Duration(seconds: 5));
      } finally {
        await stdoutSub.cancel();
      }
      final Process proc = xvfb;
      bool stopped = false;
      Future<void> stop() async {
        if (stopped) return;
        stopped = true;
        proc.kill(ProcessSignal.sigterm);
        try {
          await proc.exitCode.timeout(const Duration(seconds: 2));
        } on TimeoutException {
          proc.kill(ProcessSignal.sigkill);
        }
      }

      return (display: display, stop: stop);
    } on Object {
      xvfb?.kill(ProcessSignal.sigkill);
      return null;
    }
  }

  /// Checks whether a live Chromium instance is already running against
  /// [userDataDir] with an active `DevToolsActivePort` file and reachable
  /// loopback CDP endpoint. Reattaching avoids Chrome's singleton handoff
  /// (`Opening in existing browser session.` + exit code 0) after daemon
  /// restarts or lingering browser processes.
  static Future<LaunchedBrowser?> tryConnectExistingProfile(
    String userDataDir,
  ) async {
    final File portFile = File(p.join(userDataDir, 'DevToolsActivePort'));
    if (!portFile.existsSync()) return null;
    final List<String> lines;
    try {
      lines = portFile
          .readAsLinesSync()
          .map((String l) => l.trim())
          .where((String l) => l.isNotEmpty)
          .toList();
    } on Object {
      return null;
    }
    if (lines.length < 2) return null;
    final int? port = int.tryParse(lines[0]);
    final String wsPath = lines[1];
    if (port == null || port <= 0 || port > 65535 || !wsPath.startsWith('/')) {
      return null;
    }

    // Verify the loopback CDP HTTP endpoint actually responds before attaching.
    final HttpClient http = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 1200);
    try {
      final HttpClientRequest req = await http
          .get('127.0.0.1', port, '/json/version')
          .timeout(const Duration(milliseconds: 1500));
      final HttpClientResponse res = await req.close().timeout(
        const Duration(milliseconds: 1500),
      );
      await res.drain<void>();
      if (res.statusCode != HttpStatus.ok) return null;
    } on Object {
      return null;
    } finally {
      http.close(force: true);
    }

    final Uri wsUri = Uri(
      scheme: 'ws',
      host: '127.0.0.1',
      port: port,
      path: wsPath,
    );
    return LaunchedBrowser(
      debugPort: port,
      browserWebSocketUrl: wsUri,
      stop: () async {
        // Best-effort graceful close of the reattached browser on explicit stop.
        try {
          final CdpClient temp = await CdpClient.connect(wsUri);
          try {
            await temp.call('Browser.close').timeout(const Duration(seconds: 2));
          } finally {
            await temp.close();
          }
        } on Object {
          // Already closed or unreachable.
        }
      },
    );
  }

  /// Removes stale Chromium `Singleton*` lock files on Linux when the owning
  /// local PID is no longer alive.
  static void _cleanupStaleSingletonLocks(String userDataDir) {
    if (!Platform.isLinux) return;
    final Link lockLink = Link(p.join(userDataDir, 'SingletonLock'));
    if (!lockLink.existsSync()) return;
    try {
      final String target = lockLink.targetSync();
      final int dash = target.lastIndexOf('-');
      if (dash <= 0 || dash >= target.length - 1) return;
      final String host = target.substring(0, dash);
      final int? pid = int.tryParse(target.substring(dash + 1));
      if (pid == null || host != Platform.localHostname) return;
      if (Directory('/proc/$pid').existsSync()) return;
      for (final String name in const <String>[
        'SingletonLock',
        'SingletonSocket',
        'SingletonCookie',
      ]) {
        final FileSystemEntity entity = Link(p.join(userDataDir, name));
        if (entity.existsSync()) {
          entity.deleteSync();
        }
      }
    } on Object {
      // Best-effort stale lock cleanup.
    }
  }

  /// Merges remote-browser-safe defaults into Chromium's `Default/Preferences`
  /// before launch so unclickable native Chrome Views bubbles ("Save
  /// password?", "Sign in to Chrome?", "Restore pages?", "Save address?",
  /// "Translate?", and headless-unsupported permission prompts) do not float
  /// over the remote viewport where CDP input cannot dismiss them.
  ///
  /// Preserves all existing profile data (cookies, site exceptions, settings).
  static void seedProfilePreferences(String userDataDir) {
    try {
      final Directory defaultDir = Directory(p.join(userDataDir, 'Default'));
      if (!defaultDir.existsSync()) {
        defaultDir.createSync(recursive: true);
      }
      final File prefsFile = File(p.join(defaultDir.path, 'Preferences'));
      Map<String, Object?> root = <String, Object?>{};
      if (prefsFile.existsSync()) {
        try {
          final Object? parsed = jsonDecode(prefsFile.readAsStringSync());
          if (parsed is Map) {
            root = Map<String, Object?>.from(parsed);
          }
        } on Object {
          // Corrupted/partial Preferences file — start fresh.
        }
      }

      Map<String, Object?> ensureMap(Map<String, Object?> parent, String key) {
        final Object? existing = parent[key];
        final Map<String, Object?> map = existing is Map
            ? Map<String, Object?>.from(existing)
            : <String, Object?>{};
        parent[key] = map;
        return map;
      }

      // Disable Chrome's desktop Save/Update Password & auto-signin bubbles
      // (mobile/desktop clients use their own OS password manager via IME).
      root['credentials_enable_service'] = false;
      root['credentials_enable_autosignin'] = false;

      // Disable Chrome browser-profile Sign-In / Sync promo bubbles (does not
      // affect web sign-in cookies such as accounts.google.com).
      final Map<String, Object?> signin = ensureMap(root, 'signin');
      signin['allowed'] = false;
      signin['allowed_on_next_startup'] = false;

      final Map<String, Object?> profile = ensureMap(root, 'profile');
      profile['password_manager_enabled'] = false;
      profile['password_manager_leak_detection'] = false;
      // Suppress "Restore pages? Chrome didn't shut down correctly" bubble.
      profile['exit_type'] = 'Normal';
      profile['exited_cleanly'] = true;

      // Suppress unclickable permission bubbles for hardware/UI surfaces that
      // do not exist on a remote headless daemon; allow multi-file downloads
      // so Chrome does not show an unclickable multi-download prompt.
      final Map<String, Object?> contentDefaults = ensureMap(
        profile,
        'default_content_setting_values',
      );
      contentDefaults['notifications'] = 2;
      contentDefaults['geolocation'] = 2;
      contentDefaults['media_stream_camera'] = 2;
      contentDefaults['media_stream_mic'] = 2;
      contentDefaults['automatic_downloads'] = 1;

      // Disable desktop autofill address/card save bubbles & translate bubble.
      final Map<String, Object?> autofill = ensureMap(root, 'autofill');
      autofill['profile_enabled'] = false;
      autofill['credit_card_enabled'] = false;

      final Map<String, Object?> translate = ensureMap(root, 'translate');
      translate['enabled'] = false;

      final File tmpFile = File('${prefsFile.path}.sd.tmp');
      tmpFile.writeAsStringSync(jsonEncode(root));
      tmpFile.renameSync(prefsFile.path);
    } on Object {
      // Best-effort preferences seeding — never block browser launch.
    }
  }

  static Future<LaunchedBrowser> _launchSystemChromium({
    required String executable,
    required String userDataDir,
    required bool headless,
    void Function(String message)? onLog,
  }) async {
    final VizBrowserInstallation? vizInstall = Platform.isLinux
        ? resolveInstalledVizBrowser()
        : null;
    final bool useVizSidecar =
        vizInstall != null &&
        p.canonicalize(vizInstall.chromePath) == p.canonicalize(executable);
    onLog?.call(
      'starting exe=$executable viz=$useVizSidecar headless=$headless profile=$userDataDir',
    );

    // Reattach if a live Chromium with CDP is already running on this profile
    // (when launching viz-chrome, gracefully shut down any orphaned prior
    // instance holding this profile so we always attach a fresh viz-sidecar
    // instead of exiting with code 0 or binding to a wedged old process).
    final LaunchedBrowser? existing = await tryConnectExistingProfile(
      userDataDir,
    );
    if (existing != null) {
      if (!useVizSidecar) {
        onLog?.call('reattached existing Chrome on port ${existing.debugPort}');
        return existing;
      }
      onLog?.call(
        'closing orphaned Chrome on port ${existing.debugPort} before viz launch',
      );
      try {
        await existing.stop();
      } on Object catch (error) {
        onLog?.call('failed closing orphaned Chrome: $error');
      }
      final DateTime waitUntil = DateTime.now().add(
        const Duration(seconds: 2),
      );
      while (DateTime.now().isBefore(waitUntil)) {
        if (!Link(p.join(userDataDir, 'SingletonLock')).existsSync()) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    _cleanupStaleSingletonLocks(userDataDir);
    seedProfilePreferences(userDataDir);

    VizSidecarBridge? vizBridge;
    if (useVizSidecar) {
      vizBridge = await VizSidecarBridge.start(
        sidecarExecutable: vizInstall.sidecarPath,
        onLog: onLog,
      );
    }

    final ({String display, Future<void> Function() stop})? virtualDisplay =
        headless ? await _startVirtualDisplay() : null;
    final List<String> args = buildChromiumLaunchArgs(
      userDataDir: userDataDir,
      headless: headless,
      useVirtualDisplay: virtualDisplay != null,
      enableVizExport: vizBridge != null,
    );
    Map<String, String>? env;
    if (virtualDisplay != null || vizBridge != null) {
      env = Map<String, String>.from(Platform.environment);
      if (virtualDisplay != null) {
        env['DISPLAY'] = virtualDisplay.display;
        env.remove('WAYLAND_DISPLAY');
      }
      if (vizBridge != null) {
        env['SPEEDDIAL_VIZ_SOCKET'] = vizBridge.vizSocketPath;
      }
    }

    final Process process;
    try {
      process = await Process.start(executable, args, environment: env);
    } on Object {
      await virtualDisplay?.stop();
      await vizBridge?.dispose();
      rethrow;
    }
    final Completer<Uri> wsReady = Completer<Uri>();
    unawaited(wsReady.future.catchError((Object _) => Uri()));
    final StringBuffer outputTail = StringBuffer();
    final RegExp wsRegex = RegExp(
      r'DevTools listening on (ws://(?:127\.0\.0\.1|localhost):(\d+)/\S+)',
    );

    void recordLine(String line) {
      if (outputTail.length < 2048) outputTail.writeln(line);
      if (!wsReady.isCompleted) {
        final RegExpMatch? match = wsRegex.firstMatch(line);
        if (match != null) {
          wsReady.complete(Uri.parse(match.group(1)!));
        }
      }
    }

    final StreamSubscription<String> stderrSub = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(recordLine, onError: (Object _) {});
    final StreamSubscription<String> stdoutSub = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(recordLine, onError: (Object _) {});

    int? earlyExitCode;
    final Future<void> exitFuture = process.exitCode.then((int code) async {
      earlyExitCode = code;
      onLog?.call('Chromium exited code=$code');
      if (!wsReady.isCompleted) {
        wsReady.completeError(
          DaemonError(
            -32010,
            'Chromium exited with code $code before DevTools became ready: '
            '${outputTail.toString().trim()}',
          ),
        );
      }
      try {
        await virtualDisplay?.stop();
      } on Object {
        // Ignore teardown failures.
      }
      try {
        await vizBridge?.dispose();
      } on Object {
        // Ignore teardown failures.
      }
    });
    unawaited(exitFuture.catchError((Object _) {}));

    final Uri wsUri;
    try {
      wsUri = await wsReady.future.timeout(const Duration(seconds: 15));
    } on Object {
      await stderrSub.cancel();
      await stdoutSub.cancel();
      process.kill();
      await virtualDisplay?.stop();
      await vizBridge?.dispose();
      // If Chrome exited with code 0 because an existing instance handled the
      // singleton handoff, try reattaching to its DevToolsActivePort once.
      if (earlyExitCode == 0) {
        onLog?.call('Chromium exited 0 (singleton handoff); reattaching');
        final LaunchedBrowser? reattached = await tryConnectExistingProfile(
          userDataDir,
        );
        if (reattached != null) return reattached;
      }
      rethrow;
    }

    onLog?.call(
      'Chromium ready port=${wsUri.port} display=${virtualDisplay?.display ?? "none"} viz=${vizBridge != null}',
    );

    return LaunchedBrowser(
      debugPort: wsUri.port,
      browserWebSocketUrl: wsUri,
      vizBridge: vizBridge,
      onExit: exitFuture,
      stop: () async {
        await stderrSub.cancel();
        await stdoutSub.cancel();
        process.kill(ProcessSignal.sigterm);
        try {
          await process.exitCode.timeout(const Duration(seconds: 3));
        } on TimeoutException {
          process.kill(ProcessSignal.sigkill);
        }
        await virtualDisplay?.stop();
        await vizBridge?.dispose();
      },
    );
  }
}
