import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../api/daemon_client.dart';

/// Timestamped observed agent interaction for short-lived UI click ripples.
class BrowserRippleEvent {
  const BrowserRippleEvent({
    required this.id,
    required this.activity,
    required this.at,
  });

  final int id;
  final BrowserAgentActivity activity;
  final DateTime at;
}

class _DaemonBrowserSub {
  _DaemonBrowserSub(this.subs);

  final List<StreamSubscription<Object?>> subs;

  Future<void> cancel() async {
    for (final StreamSubscription<Object?> sub in subs) {
      await sub.cancel();
    }
  }
}

/// Manages shared-browser status, live screencast decoding, input focus,
/// dialogs, file choosers, and agent handoff state across daemons.
///
/// Follows SpeedDial's store contract: plain [ChangeNotifier], no
/// `BuildContext`, never swallows errors (records to [errorFor] / [lastError],
/// notifies, and rethrows).
class BrowserStore extends ChangeNotifier {
  BrowserStore({required DaemonClient Function(String daemonId) clientFor})
    : _clientFor = clientFor; // ignore: prefer_initializing_formals

  final DaemonClient Function(String daemonId) _clientFor;

  final Map<String, BrowserStatus> _statuses = <String, BrowserStatus>{};
  final Map<String, Object> _errors = <String, Object>{};
  final Map<String, _DaemonBrowserSub> _daemonSubs =
      <String, _DaemonBrowserSub>{};

  String? _openDaemonId;
  bool _expanded = false;
  bool _loading = false;
  bool _streamingPaused = false;
  String? _activeTargetId;
  bool _lastAutoMobileFit = false;
  int? _lastMobileWidth;
  int? _lastMobileHeight;
  double? _lastDevicePixelRatio;
  int _lastMaxWidth = 1280;
  int _lastMaxHeight = 800;

  ui.Image? _currentImage;
  int _frameWidth = kBrowserDefaultDesktopWidth;
  int _frameHeight = kBrowserDefaultDesktopHeight;
  bool _frameCrisp = false;
  int _decodingEpoch = 0;

  // Native viz compositor state (Moonshot B): GPU texture LRU + active scene.
  static const int _kMaxTileCacheEntries = 240;
  bool _compositorActive = false;
  BrowserSceneCommit? _currentScene;
  final LinkedHashMap<String, ui.Image> _tileCache =
      LinkedHashMap<String, ui.Image>();
  final Set<String> _activeSceneTileIds = <String>{};
  final Set<String> _inFlightTileIds = <String>{};
  DateTime _lastMissingTileReportAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _tileEpoch = 0;
  int _inFlightTileDecodes = 0;
  ({String daemonId, String targetId, int seq})? _pendingSceneAck;

  BrowserInputFocus? _inputFocus;
  BrowserDialog? _pendingDialog;
  BrowserFileChooser? _pendingFileChooser;
  BrowserSelectMenu? _pendingSelectMenu;
  BrowserDownload? _latestDownload;
  final List<BrowserRippleEvent> _ripples = <BrowserRippleEvent>[];
  int _nextRippleId = 1;
  Object? _lastError;
  bool _disposed = false;

  /// Daemon whose browser pane is currently open, or null when closed.
  String? get openDaemonId => _openDaemonId;
  bool get isOpen => _openDaemonId != null;

  /// On wide/desktop layouts, whether the browser is expanded to full center
  /// width instead of docked beside chat.
  bool get expanded => _expanded;

  bool get loading => _loading;
  String? get activeTargetId => _activeTargetId;
  ui.Image? get currentImage => _currentImage;
  bool get compositorActive => _compositorActive;
  BrowserSceneCommit? get currentScene => _currentScene;
  int get cachedTileCount => _tileCache.length;
  ui.Image? tileImage(String tileId) => _tileCache[tileId];
  int get frameWidth => _frameWidth;
  int get frameHeight => _frameHeight;
  bool get frameCrisp => _frameCrisp;
  BrowserInputFocus? get inputFocus => _inputFocus;
  BrowserDialog? get pendingDialog => _pendingDialog;
  BrowserFileChooser? get pendingFileChooser => _pendingFileChooser;
  BrowserSelectMenu? get pendingSelectMenu => _pendingSelectMenu;
  BrowserDownload? get latestDownload => _latestDownload;
  List<BrowserRippleEvent> get ripples =>
      List<BrowserRippleEvent>.unmodifiable(_ripples);
  Object? get lastError => _lastError;

  BrowserStatus? statusFor(String daemonId) => _statuses[daemonId];

  Object? errorFor(String daemonId) => _errors[daemonId];

  /// Active [BrowserTab] for the currently open browser, if any.
  BrowserTab? get activeTab {
    final String? daemonId = _openDaemonId;
    if (daemonId == null) return null;
    final BrowserStatus? status = _statuses[daemonId];
    if (status == null || status.tabs.isEmpty) return null;
    for (final BrowserTab tab in status.tabs) {
      if (tab.id == _activeTargetId) return tab;
    }
    return status.tabs.first;
  }

  /// True when [daemonId] has an active human-attention request waiting.
  bool hasAttentionFor(String daemonId) =>
      _statuses[daemonId]?.attention != null;

  /// True when any tab on [daemonId] currently shows live agent CDP activity.
  bool isAgentActiveFor(String daemonId) =>
      _statuses[daemonId]?.tabs.any((BrowserTab t) => t.agentActive) ?? false;

  /// Fetches current browser status and subscribes to live status broadcasts
  /// for [daemonId]. Safe to call repeatedly.
  Future<BrowserStatus> refreshStatus(String daemonId) async {
    _ensureDaemonListening(daemonId);
    try {
      final BrowserStatus status = await _clientFor(daemonId).browserStatus();
      _statuses[daemonId] = status;
      _errors.remove(daemonId);
      _notify();
      return status;
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  /// Opens the shared browser pane for [daemonId], lazily launching Chromium
  /// if needed, optionally auto-switching to mobile fit on narrow screens when
  /// no agent is actively driving, and subscribing to live frames.
  Future<void> openBrowser(
    String daemonId, {
    String? targetId,
    bool autoMobileFit = false,
    int? mobileWidth,
    int? mobileHeight,
    double? devicePixelRatio,
    int? maxWidth,
    int? maxHeight,
  }) async {
    if (_openDaemonId != null && _openDaemonId != daemonId) {
      await _unsubscribeActive();
    }
    _ensureDaemonListening(daemonId);
    _openDaemonId = daemonId;
    _lastAutoMobileFit = autoMobileFit;
    _lastMobileWidth = mobileWidth;
    _lastMobileHeight = mobileHeight;
    _lastDevicePixelRatio = devicePixelRatio;
    _loading = true;
    _streamingPaused = false;
    _errors.remove(daemonId);
    _notify();

    try {
      final DaemonClient client = _clientFor(daemonId);
      BrowserStatus status = await client.browserStatus();
      if (!status.running || status.tabs.isEmpty) {
        status = await client.browserLaunch();
      }
      if (status.tabs.isEmpty) {
        await client.browserCreateTab(url: 'about:blank');
        status = await client.browserStatus();
      }
      _statuses[daemonId] = status;

      String chosenId =
          targetId ??
          status.attention?.tabId ??
          (_activeTargetId != null &&
                  status.tabs.any((BrowserTab t) => t.id == _activeTargetId)
              ? _activeTargetId!
              : status.tabs.first.id);
      if (!status.tabs.any((BrowserTab t) => t.id == chosenId)) {
        chosenId = status.tabs.first.id;
      }
      _activeTargetId = chosenId;

      final BrowserTab chosenTab = status.tabs.firstWhere(
        (BrowserTab t) => t.id == chosenId,
      );

      // Auto-switch to mobile viewport on narrow screens when no agent is
      // actively driving the tab so dashboards fit cleanly without reflowing
      // an in-flight agent turn.
      if (autoMobileFit &&
          !chosenTab.agentActive &&
          chosenTab.viewportMode != BrowserViewportMode.mobile &&
          mobileWidth != null &&
          mobileHeight != null) {
        final BrowserTab updated = await client.browserSetViewport(
          chosenId,
          mode: BrowserViewportMode.mobile,
          width: mobileWidth.clamp(320, 900),
          height: mobileHeight.clamp(400, 1400),
          deviceScaleFactor: (devicePixelRatio ?? 2.0).clamp(1.0, 2.0),
        );
        _replaceTab(daemonId, updated);
      }

      // Keep motion screencast frames compact (~1 Noise chunk on mobile relay)
      // while post-motion crisp settle frames render at full Retina DPR.
      _lastMaxWidth = (maxWidth ?? (autoMobileFit ? 480 : 1280)).clamp(
        360,
        2560,
      );
      _lastMaxHeight = (maxHeight ?? (autoMobileFit ? 960 : 900)).clamp(
        400,
        2560,
      );
      await _subscribeCurrent(daemonId, chosenId);
      _loading = false;
      _notify();
    } on Object catch (error) {
      _loading = false;
      _recordError(daemonId, error);
      rethrow;
    }
  }

  /// Closes the browser pane and stops frame streaming.
  Future<void> closeBrowser() async {
    await _unsubscribeActive();
    _openDaemonId = null;
    _expanded = false;
    _loading = false;
    _inputFocus = null;
    _pendingDialog = null;
    _pendingFileChooser = null;
    _pendingSelectMenu = null;
    _ripples.clear();
    _setImage(null);
    _clearCompositorState();
    _notify();
  }

  void setExpanded(bool value) {
    if (_expanded == value) return;
    _expanded = value;
    _notify();
  }

  /// Pauses live frame streaming while the app is backgrounded so mobile
  /// clients don't consume relay bandwidth off-screen.
  Future<void> pauseStreaming() async {
    if (_streamingPaused || !isOpen) return;
    _streamingPaused = true;
    await _unsubscribeActive();
  }

  /// Resumes frame streaming when returning to the foreground.
  Future<void> resumeStreaming() async {
    if (!_streamingPaused) return;
    _streamingPaused = false;
    final String? daemonId = _openDaemonId;
    final String? targetId = _activeTargetId;
    if (daemonId == null) return;
    if (targetId == null) {
      await _onDaemonResynced(daemonId);
      return;
    }
    try {
      await _subscribeCurrent(daemonId, targetId);
    } on Object {
      // Tab may have been replaced while backgrounded (e.g. daemon restart).
      await _onDaemonResynced(daemonId);
    }
  }

  Future<void> selectTab(String targetId) async {
    final String? daemonId = _openDaemonId;
    if (daemonId == null) return;
    if (targetId == _activeTargetId) return;
    await _unsubscribeActive();
    _activeTargetId = targetId;
    _inputFocus = null;
    _pendingDialog = null;
    _pendingFileChooser = null;
    _pendingSelectMenu = null;
    _currentScene = null;
    _notify();
    try {
      await _clientFor(daemonId).browserActivateTab(targetId);
      await _subscribeCurrent(daemonId, targetId);
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> createTab({String? url}) async {
    final String? daemonId = _openDaemonId;
    if (daemonId == null) return;
    try {
      final BrowserTab created = await _clientFor(
        daemonId,
      ).browserCreateTab(url: url);
      await selectTab(created.id);
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> closeTab(String targetId) async {
    final String? daemonId = _openDaemonId;
    if (daemonId == null) return;
    try {
      if (_activeTargetId == targetId) {
        await _unsubscribeActive();
      }
      await _clientFor(daemonId).browserCloseTab(targetId);
      final BrowserStatus status = await refreshStatus(daemonId);
      if (_activeTargetId == targetId) {
        if (status.tabs.isNotEmpty) {
          _activeTargetId = status.tabs.first.id;
          await _subscribeCurrent(daemonId, _activeTargetId!);
        } else {
          _activeTargetId = null;
          _setImage(null);
          _notify();
        }
      }
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> navigate({String? url, String? action}) async {
    final String? daemonId = _openDaemonId;
    final String? targetId = _activeTargetId;
    if (daemonId == null || targetId == null) return;
    try {
      final BrowserTab updated = await _clientFor(
        daemonId,
      ).browserNavigate(targetId, url: url, action: action);
      _replaceTab(daemonId, updated);
      _notify();
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> setViewport({
    required BrowserViewportMode mode,
    int? width,
    int? height,
    double? deviceScaleFactor,
  }) async {
    final String? daemonId = _openDaemonId;
    final String? targetId = _activeTargetId;
    if (daemonId == null || targetId == null) return;
    try {
      final BrowserTab updated = await _clientFor(daemonId).browserSetViewport(
        targetId,
        mode: mode,
        width: width,
        height: height,
        deviceScaleFactor: deviceScaleFactor,
      );
      _replaceTab(daemonId, updated);
      _notify();
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> sendPointer({
    required String kind,
    required double x,
    required double y,
    double deltaX = 0,
    double deltaY = 0,
    String button = 'left',
    int clickCount = 1,
    int modifiers = 0,
  }) async {
    final String? daemonId = _openDaemonId;
    final String? targetId = _activeTargetId;
    if (daemonId == null || targetId == null) return;
    try {
      await _clientFor(daemonId).browserInputPointer(
        targetId,
        kind: kind,
        x: x,
        y: y,
        deltaX: deltaX,
        deltaY: deltaY,
        button: button,
        clickCount: clickCount,
        modifiers: modifiers,
      );
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> sendKey({
    required String type,
    String? key,
    String? code,
    String? text,
    int? windowsVirtualKeyCode,
    int modifiers = 0,
  }) async {
    final String? daemonId = _openDaemonId;
    final String? targetId = _activeTargetId;
    if (daemonId == null || targetId == null) return;
    try {
      await _clientFor(daemonId).browserInputKey(
        targetId,
        type: type,
        key: key,
        code: code,
        text: text,
        windowsVirtualKeyCode: windowsVirtualKeyCode,
        modifiers: modifiers,
      );
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> insertText(String text, {bool replaceAll = false}) async {
    final String? daemonId = _openDaemonId;
    final String? targetId = _activeTargetId;
    if (daemonId == null || targetId == null) return;
    try {
      await _clientFor(
        daemonId,
      ).browserInputInsertText(targetId, text, replaceAll: replaceAll);
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> blurInput() async {
    final String? daemonId = _openDaemonId;
    final String? targetId = _activeTargetId;
    if (daemonId == null || targetId == null) return;
    _inputFocus = null;
    _notify();
    try {
      await _clientFor(daemonId).browserInputBlur(targetId);
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> handleDialog({required bool accept, String? promptText}) async {
    final String? daemonId = _openDaemonId;
    final BrowserDialog? dialog = _pendingDialog;
    if (daemonId == null || dialog == null) return;
    _pendingDialog = null;
    _notify();
    try {
      await _clientFor(daemonId).browserHandleDialog(
        dialog.targetId,
        accept: accept,
        promptText: promptText,
      );
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> respondFileChooser(List<String> uploadIds) async {
    final String? daemonId = _openDaemonId;
    final BrowserFileChooser? chooser = _pendingFileChooser;
    if (daemonId == null || chooser == null) return;
    _pendingFileChooser = null;
    _notify();
    try {
      await _clientFor(daemonId).browserRespondFileChooser(
        chooser.targetId,
        backendNodeId: chooser.backendNodeId,
        uploadIds: uploadIds,
      );
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  void dismissFileChooser() {
    if (_pendingFileChooser == null) return;
    _pendingFileChooser = null;
    _notify();
  }

  Future<void> respondSelectMenu(List<int>? selectedIndices) async {
    final String? daemonId = _openDaemonId;
    final BrowserSelectMenu? menu = _pendingSelectMenu;
    if (daemonId == null || menu == null) return;
    _pendingSelectMenu = null;
    _notify();
    try {
      await _clientFor(daemonId).browserRespondSelectMenu(
        menu.targetId,
        selectId: menu.selectId,
        selectedIndices: selectedIndices,
      );
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> resolveAttention(
    String daemonId,
    String attentionId, {
    String outcome = 'done',
    String? note,
  }) async {
    try {
      await _clientFor(
        daemonId,
      ).browserResolveAttention(attentionId, outcome: outcome, note: note);
      await refreshStatus(daemonId);
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  Future<void> stopBrowser(String daemonId) async {
    try {
      if (_openDaemonId == daemonId) {
        await closeBrowser();
      }
      await _clientFor(daemonId).browserStop();
      await refreshStatus(daemonId);
    } on Object catch (error) {
      _recordError(daemonId, error);
      rethrow;
    }
  }

  /// Stops and relaunches the daemon's shared Chromium instance and re-opens
  /// the active browser pane (recovering cleanly from any hung renderer/tab).
  Future<void> restartBrowser(String daemonId) async {
    final String? resumeUrl = activeTab?.url;
    await stopBrowser(daemonId);
    await openBrowser(
      daemonId,
      autoMobileFit: _lastAutoMobileFit,
      mobileWidth: _lastMobileWidth,
      mobileHeight: _lastMobileHeight,
      devicePixelRatio: _lastDevicePixelRatio,
      maxWidth: _lastMaxWidth,
      maxHeight: _lastMaxHeight,
    );
    if (resumeUrl != null &&
        resumeUrl.isNotEmpty &&
        resumeUrl != 'about:blank' &&
        activeTab?.url != resumeUrl) {
      await navigate(url: resumeUrl);
    }
  }

  /// Drops subscriptions and cached state for removed/disabled daemons.
  /// Synchronizes a 120fps local scroll/zoom update back to the daemon.
  void sendCompositorScroll({
    int scrollNodeId = 0,
    required double scrollX,
    required double scrollY,
    double velocityX = 0,
    double velocityY = 0,
    String phase = 'update',
    double? pageScale,
  }) {
    final String? daemonId = _openDaemonId;
    final String? targetId = _activeTargetId;
    if (daemonId == null || targetId == null) return;
    try {
      _clientFor(daemonId).browserCompositorScroll(
        targetId,
        scrollNodeId: scrollNodeId,
        scrollX: scrollX,
        scrollY: scrollY,
        velocityX: velocityX,
        velocityY: velocityY,
        phase: phase,
        pageScale: pageScale,
      );
    } on Object {
      // Non-fatal transport error during gesture.
    }
  }

  void retainDaemons(Set<String> activeIds) {
    for (final String id in _daemonSubs.keys.toList(growable: false)) {
      if (!activeIds.contains(id)) {
        final _DaemonBrowserSub? sub = _daemonSubs.remove(id);
        if (sub != null) unawaited(sub.cancel());
        _statuses.remove(id);
        _errors.remove(id);
        if (_openDaemonId == id) {
          _openDaemonId = null;
          _activeTargetId = null;
          _setImage(null);
          _clearCompositorState();
        }
      }
    }
  }

  // -------------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------------

  Future<void> _subscribeCurrent(String daemonId, String targetId) async {
    final DaemonClient client = _clientFor(daemonId);
    final bool relay = client.isRelay;
    final int quality = relay ? 55 : 78;
    final int maxFps = relay ? 12 : 20;
    try {
      final ({BrowserTab tab, bool compositorActive, BrowserFrame? frame}) res =
          await client.browserCompositorSubscribe(
            targetId,
            maxWidth: _lastMaxWidth,
            maxHeight: _lastMaxHeight,
            quality: quality,
            maxFps: maxFps,
          );
      _compositorActive = res.compositorActive;
      _replaceTab(daemonId, res.tab);
      final BrowserFrame? initialFrame = res.frame;
      if (initialFrame != null) {
        unawaited(_decodeFrame(daemonId, initialFrame, sendAck: false));
      }
      _notify();
      return;
    } on DaemonError catch (error) {
      // Older daemons without `browser.compositor.subscribe` return -32601.
      if (error.code != -32601) rethrow;
    }

    _compositorActive = false;
    final ({BrowserTab tab, BrowserFrame? frame}) res = await client
        .browserSubscribe(
          targetId,
          maxWidth: _lastMaxWidth,
          maxHeight: _lastMaxHeight,
          quality: quality,
          maxFps: maxFps,
        );
    _replaceTab(daemonId, res.tab);
    final BrowserFrame? initialFrame = res.frame;
    if (initialFrame != null) {
      unawaited(_decodeFrame(daemonId, initialFrame, sendAck: false));
    }
  }

  Future<void> _unsubscribeActive() async {
    final String? daemonId = _openDaemonId;
    final String? targetId = _activeTargetId;
    if (daemonId == null) return;
    try {
      await _clientFor(daemonId).browserUnsubscribe(targetId: targetId);
    } on Object {
      // Ignore transport errors when tearing down an active view.
    }
  }

  void _ensureDaemonListening(String daemonId) {
    if (_daemonSubs.containsKey(daemonId)) return;
    final DaemonClient client;
    try {
      client = _clientFor(daemonId);
    } on Object {
      return;
    }
    final List<StreamSubscription<Object?>> subs = <StreamSubscription<Object?>>[
      client.browserStatusUpdates.listen((BrowserStatus status) {
        _statuses[daemonId] = status;
        if (_openDaemonId == daemonId &&
            _activeTargetId != null &&
            status.tabs.isNotEmpty &&
            !status.tabs.any((BrowserTab t) => t.id == _activeTargetId)) {
          final String nextId = status.tabs.first.id;
          _activeTargetId = nextId;
          if (!_streamingPaused) {
            unawaited(
              _subscribeCurrent(daemonId, nextId).catchError((Object _) {}),
            );
          }
        }
        _notify();
      }),
      client.browserFrames.listen((BrowserFrame frame) {
        if (_openDaemonId != daemonId ||
            _activeTargetId != frame.targetId ||
            _streamingPaused) {
          return;
        }
        unawaited(_decodeFrame(daemonId, frame, sendAck: true));
      }),
      client.browserTiles.listen((BrowserTile tile) {
        if (_openDaemonId != daemonId ||
            _activeTargetId != tile.targetId ||
            _streamingPaused) {
          return;
        }
        unawaited(_decodeTile(daemonId, tile));
      }),
      client.browserScenes.listen((BrowserSceneCommit scene) {
        if (_openDaemonId != daemonId ||
            _activeTargetId != scene.targetId ||
            _streamingPaused) {
          return;
        }
        _compositorActive = true;
        _currentScene = scene;
        _touchActiveSceneTiles(daemonId, scene);
        _frameWidth = math.max(1, scene.viewportWidth);
        _frameHeight = math.max(1, scene.viewportHeight);
        _frameCrisp = true;
        _pendingSceneAck = (
          daemonId: daemonId,
          targetId: scene.targetId,
          seq: scene.seq,
        );
        _tryFlushSceneAck();
        _notify();
      }),
      client.browserTilesEvicted.listen(
        (({String targetId, List<String> tileIds}) evict) {
          if (_openDaemonId != daemonId || _activeTargetId != evict.targetId) {
            return;
          }
          for (final String tileId in evict.tileIds) {
            if (_activeSceneTileIds.contains(tileId)) continue;
            _tileCache.remove(tileId)?.dispose();
          }
        },
      ),
      client.browserInputFocusUpdates.listen((BrowserInputFocus focus) {
        if (_openDaemonId != daemonId || _activeTargetId != focus.targetId) {
          return;
        }
        _inputFocus = focus.focused ? focus : null;
        _notify();
      }),
      client.browserDialogs.listen((BrowserDialog dialog) {
        if (_openDaemonId != daemonId || _activeTargetId != dialog.targetId) {
          return;
        }
        _pendingDialog = dialog;
        _notify();
      }),
      client.browserFileChoosers.listen((BrowserFileChooser chooser) {
        if (_openDaemonId != daemonId || _activeTargetId != chooser.targetId) {
          return;
        }
        _pendingFileChooser = chooser;
        _notify();
      }),
      client.browserSelectMenus.listen((BrowserSelectMenu menu) {
        if (_openDaemonId != daemonId || _activeTargetId != menu.targetId) {
          return;
        }
        _pendingSelectMenu = menu;
        _notify();
      }),
      client.browserDownloads.listen((BrowserDownload download) {
        if (_openDaemonId != daemonId) return;
        _latestDownload = download;
        _notify();
      }),
      client.browserAgentActivities.listen((BrowserAgentActivity activity) {
        if (_openDaemonId != daemonId || _activeTargetId != activity.targetId) {
          return;
        }
        final DateTime now = DateTime.now();
        _ripples.removeWhere(
          (BrowserRippleEvent r) =>
              now.difference(r.at) > const Duration(milliseconds: 600),
        );
        _ripples.add(
          BrowserRippleEvent(id: _nextRippleId++, activity: activity, at: now),
        );
        if (_ripples.length > 6) _ripples.removeAt(0);
        _notify();
      }),
      client.resynced.listen((_) {
        unawaited(_onDaemonResynced(daemonId));
      }),
    ];
    _daemonSubs[daemonId] = _DaemonBrowserSub(subs);
  }

  Future<void> _onDaemonResynced(String daemonId) async {
    try {
      final BrowserStatus status = await refreshStatus(daemonId);
      if (_openDaemonId != daemonId || _streamingPaused) return;
      if (!status.running || status.tabs.isEmpty) {
        await openBrowser(
          daemonId,
          autoMobileFit: _lastAutoMobileFit,
          mobileWidth: _lastMobileWidth,
          mobileHeight: _lastMobileHeight,
          devicePixelRatio: _lastDevicePixelRatio,
          maxWidth: _lastMaxWidth,
          maxHeight: _lastMaxHeight,
        );
        return;
      }
      String chosenId = _activeTargetId ?? status.tabs.first.id;
      if (!status.tabs.any((BrowserTab t) => t.id == chosenId)) {
        chosenId = status.attention?.tabId ?? status.tabs.first.id;
        if (!status.tabs.any((BrowserTab t) => t.id == chosenId)) {
          chosenId = status.tabs.first.id;
        }
        _activeTargetId = chosenId;
      }
      final BrowserTab chosenTab = status.tabs.firstWhere(
        (BrowserTab t) => t.id == chosenId,
      );
      if (_lastAutoMobileFit &&
          !chosenTab.agentActive &&
          chosenTab.viewportMode != BrowserViewportMode.mobile &&
          _lastMobileWidth != null &&
          _lastMobileHeight != null) {
        final BrowserTab updated = await _clientFor(daemonId)
            .browserSetViewport(
              chosenId,
              mode: BrowserViewportMode.mobile,
              width: _lastMobileWidth!.clamp(320, 900),
              height: _lastMobileHeight!.clamp(400, 1400),
              deviceScaleFactor: (_lastDevicePixelRatio ?? 2.0).clamp(1.0, 2.0),
            );
        _replaceTab(daemonId, updated);
      }
      await _subscribeCurrent(daemonId, chosenId);
      _notify();
    } on Object {
      // Transient reconnect failure; next resync retries.
    }
  }

  Future<void> _decodeFrame(
    String daemonId,
    BrowserFrame frame, {
    required bool sendAck,
  }) async {
    final int epoch = ++_decodingEpoch;
    final Stopwatch sw = Stopwatch()..start();
    try {
      final Uint8List bytes = base64Decode(frame.data);
      final Completer<ui.Image> decoded = Completer<ui.Image>();
      ui.decodeImageFromList(bytes, decoded.complete);
      final ui.Image image = await decoded.future;
      if (_disposed || epoch != _decodingEpoch || _openDaemonId != daemonId) {
        image.dispose();
        return;
      }
      _frameWidth = math.max(1, frame.width);
      _frameHeight = math.max(1, frame.height);
      _frameCrisp = frame.crisp;
      _setImage(image);
      _notify();
    } on Object {
      // Ignore corrupt/cancelled frame decode; still ack so stream never stalls.
    } finally {
      sw.stop();
      if (sendAck && !_disposed && _openDaemonId == daemonId) {
        try {
          final DaemonClient client = _clientFor(daemonId);
          final int? adaptiveQuality = client.isRelay
              ? (sw.elapsedMilliseconds > 180 ? 48 : 65)
              : null;
          client.browserAckFrame(
            frame.targetId,
            frame.frameId,
            quality: adaptiveQuality,
          );
        } on Object {
          // Ignore ack errors on dropped connection.
        }
      }
    }
  }

  void _touchActiveSceneTiles(String daemonId, BrowserSceneCommit scene) {
    _activeSceneTileIds.clear();
    final List<String> missing = <String>[];
    for (final BrowserSceneQuad quad in scene.quads) {
      final String? tileId = quad.tileId;
      if (tileId == null) continue;
      if (!_activeSceneTileIds.add(tileId)) continue;
      final ui.Image? existing = _tileCache.remove(tileId);
      if (existing != null) {
        _tileCache[tileId] = existing;
      } else if (!_inFlightTileIds.contains(tileId)) {
        missing.add(tileId);
      }
    }
    if (missing.isNotEmpty) {
      final DateTime now = DateTime.now();
      if (now.difference(_lastMissingTileReportAt) >=
          const Duration(milliseconds: 500)) {
        _lastMissingTileReportAt = now;
        try {
          _clientFor(daemonId).browserCompositorEvict(scene.targetId, missing);
        } on Object {
          // Best-effort missing tile recovery.
        }
      }
    }
  }

  Future<void> _decodeTile(String daemonId, BrowserTile tile) async {
    final int epoch = _tileEpoch;
    _inFlightTileDecodes++;
    _inFlightTileIds.add(tile.tileId);
    try {
      final Uint8List bytes = base64Decode(tile.data);
      final Completer<ui.Image> decoded = Completer<ui.Image>();
      ui.decodeImageFromList(bytes, decoded.complete);
      final ui.Image image = await decoded.future;
      if (_disposed || epoch != _tileEpoch || _openDaemonId != daemonId) {
        image.dispose();
        return;
      }
      final ui.Image? previous = _tileCache.remove(tile.tileId);
      previous?.dispose();
      _tileCache[tile.tileId] = image;

      final List<String> evicted = <String>[];
      if (_tileCache.length > _kMaxTileCacheEntries) {
        final List<String> candidates = <String>[];
        for (final String key in _tileCache.keys) {
          if (_tileCache.length - candidates.length <= _kMaxTileCacheEntries) {
            break;
          }
          if (_activeSceneTileIds.contains(key)) continue;
          candidates.add(key);
        }
        for (final String key in candidates) {
          _tileCache.remove(key)?.dispose();
          evicted.add(key);
        }
      }
      if (evicted.isNotEmpty) {
        try {
          _clientFor(daemonId).browserCompositorEvict(tile.targetId, evicted);
        } on Object {
          // Best-effort eviction ack.
        }
      }
      _notify();
    } on Object {
      // Ignore corrupt/cancelled tile decode.
    } finally {
      _inFlightTileIds.remove(tile.tileId);
      _inFlightTileDecodes = math.max(0, _inFlightTileDecodes - 1);
      _tryFlushSceneAck();
    }
  }

  void _tryFlushSceneAck() {
    if (_disposed || _inFlightTileDecodes > 0) return;
    final ({String daemonId, String targetId, int seq})? pending =
        _pendingSceneAck;
    if (pending == null) return;
    _pendingSceneAck = null;
    if (_openDaemonId != pending.daemonId ||
        _activeTargetId != pending.targetId) {
      return;
    }
    try {
      _clientFor(pending.daemonId).browserCompositorAck(
        pending.targetId,
        pending.seq,
      );
    } on Object {
      // Best-effort ack.
    }
  }

  void _clearCompositorState() {
    _tileEpoch++;
    _inFlightTileDecodes = 0;
    _inFlightTileIds.clear();
    _activeSceneTileIds.clear();
    _pendingSceneAck = null;
    _compositorActive = false;
    _currentScene = null;
    for (final ui.Image image in _tileCache.values) {
      image.dispose();
    }
    _tileCache.clear();
  }

  void _setImage(ui.Image? next) {
    final ui.Image? previous = _currentImage;
    _currentImage = next;
    if (previous != null && !identical(previous, next)) {
      previous.dispose();
    }
  }

  void _replaceTab(String daemonId, BrowserTab tab) {
    final BrowserStatus? status = _statuses[daemonId];
    if (status == null) return;
    final List<BrowserTab> nextTabs = <BrowserTab>[
      for (final BrowserTab existing in status.tabs)
        if (existing.id == tab.id) tab else existing,
    ];
    if (!nextTabs.any((BrowserTab t) => t.id == tab.id)) {
      nextTabs.add(tab);
    }
    _statuses[daemonId] = BrowserStatus(
      available: status.available,
      running: status.running,
      vizCompositor: status.vizCompositor,
      executable: status.executable,
      profileId: status.profileId,
      cdpProxyUrl: status.cdpProxyUrl,
      tabs: nextTabs,
      attention: status.attention,
    );
  }

  void _recordError(String daemonId, Object error) {
    _errors[daemonId] = error;
    _lastError = error;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final _DaemonBrowserSub sub in _daemonSubs.values) {
      unawaited(sub.cancel());
    }
    _daemonSubs.clear();
    _setImage(null);
    _clearCompositorState();
    super.dispose();
  }
}
