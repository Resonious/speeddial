/// Stock-Chromium tiled compositor producer for the Moonshot B trial spike.
///
/// Mirrors the `viz::Display` -> sidecar tile/scene architecture using stock
/// CDP (`Runtime.evaluate` for scroll bounds + pass-through hit regions and
/// `Page.captureScreenshot` with `captureBeyondViewport: true` + `clip` for
/// content-addressed tiles). Designed so a future Chromium `viz` shm hook can
/// swap in underneath the exact same `BrowserTile` / `BrowserSceneCommit`
/// protocol.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'cdp_client.dart';

/// Maximum cached tile payloads kept in daemon memory per tab.
const int _kMaxDaemonTilePayloads = 160;

/// Maximum tiles captured in a single capture pass so huge pages never stall
/// CDP input handling.
const int _kMaxTilesPerPass = 18;

/// JS snippet collecting document scroll bounds, background color, and
/// `touch-action: none` / `<canvas>` / `<iframe>` pass-through regions.
const String _kSceneGeometryScript = r'''
(() => {
  const doc = document.documentElement;
  const body = document.body;
  const vw = Math.max(1, window.innerWidth || (doc ? doc.clientWidth : 1) || 1);
  const vh = Math.max(1, window.innerHeight || (doc ? doc.clientHeight : 1) || 1);
  const sx = window.scrollX || window.pageXOffset || (doc ? doc.scrollLeft : 0) || 0;
  const sy = window.scrollY || window.pageYOffset || (doc ? doc.scrollTop : 0) || 0;
  const cw = Math.max(
    vw,
    doc ? doc.scrollWidth : 0,
    body ? body.scrollWidth : 0
  );
  const ch = Math.max(
    vh,
    doc ? doc.scrollHeight : 0,
    body ? body.scrollHeight : 0
  );

  function parseBg(el) {
    if (!el) return null;
    try {
      const bg = getComputedStyle(el).backgroundColor;
      if (!bg) return null;
      const m = bg.match(/rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)(?:\s*,\s*([\d.]+))?\s*\)/);
      if (!m) return null;
      const a = m[4] === undefined ? 1 : parseFloat(m[4]);
      if (!(a > 0.05)) return null;
      const r = parseInt(m[1], 10) & 255;
      const g = parseInt(m[2], 10) & 255;
      const b = parseInt(m[3], 10) & 255;
      return ((255 << 24) | (r << 16) | (g << 8) | b) >>> 0;
    } catch (_) {
      return null;
    }
  }
  const bg = parseBg(body) ?? parseBg(doc) ?? 0xFFFFFFFF;

  const hitRegions = [];
  const seen = new Set();
  function addRegion(el) {
    if (!el || seen.has(el) || hitRegions.length >= 24) return;
    seen.add(el);
    const rect = el.getBoundingClientRect();
    if (rect.width < 16 || rect.height < 16) return;
    if (rect.right <= 0 || rect.bottom <= 0 || rect.left >= vw || rect.top >= vh) return;
    hitRegions.push({
      x: Math.max(0, rect.left),
      y: Math.max(0, rect.top),
      width: Math.min(vw, rect.right) - Math.max(0, rect.left),
      height: Math.min(vh, rect.bottom) - Math.max(0, rect.top),
      scrollNodeId: 0,
      passThrough: true,
    });
  }

  try {
    const candidates = document.querySelectorAll(
      'canvas, iframe, [data-sd-passthrough], [style*="touch-action"]'
    );
    for (let i = 0; i < candidates.length && hitRegions.length < 24; i++) {
      const el = candidates[i];
      const tag = el.tagName;
      if (tag === 'CANVAS' || tag === 'IFRAME') {
        addRegion(el);
        continue;
      }
      const ta = getComputedStyle(el).touchAction;
      if (ta === 'none' || ta === 'pinch-zoom') {
        addRegion(el);
      }
    }
  } catch (_) {}

  return {
    vw,
    vh,
    sx,
    sy,
    cw,
    ch,
    bg,
    hitRegions,
  };
})()
''';

class _SceneGeometry {
  const _SceneGeometry({
    required this.viewportWidth,
    required this.viewportHeight,
    required this.scrollX,
    required this.scrollY,
    required this.contentWidth,
    required this.contentHeight,
    required this.backgroundColor,
    required this.hitRegions,
  });

  final double viewportWidth;
  final double viewportHeight;
  final double scrollX;
  final double scrollY;
  final double contentWidth;
  final double contentHeight;
  final int backgroundColor;
  final List<BrowserHitRegion> hitRegions;
}

class _TileCellKey {
  const _TileCellKey(this.col, this.row);

  final int col;
  final int row;

  @override
  bool operator ==(Object other) =>
      other is _TileCellKey && other.col == col && other.row == row;

  @override
  int get hashCode => Object.hash(col, row);
}

class _CapturedCell {
  const _CapturedCell({
    required this.tileId,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.scale,
  });

  final String tileId;
  final double x;
  final double y;
  final double width;
  final double height;
  final double scale;
}

/// Subscription sink used by [BrowserCompositorProducer] to push deduplicated
/// tiles and scene commits to each compositor-enabled client.
abstract interface class BrowserCompositorSink {
  String get clientId;
  bool get compositor;
  int get tileSize;
  int get quality;
  Set<String> get knownTileIds;
  void deliverTile(BrowserTile tile);
  void deliverScene(BrowserSceneCommit scene);
}

/// Captures content-addressed page tiles and emits atomic [BrowserSceneCommit]
/// snapshots for one tab.
class BrowserCompositorProducer {
  BrowserCompositorProducer({
    required this.targetId,
    required this.sessionId,
    required CdpClient cdp,
    required BrowserTab Function() currentTab,
    required Iterable<BrowserCompositorSink> Function() subscribers,
  }) : _cdp = cdp, // ignore: prefer_initializing_formals
       _currentTab = currentTab, // ignore: prefer_initializing_formals
       _subscribers = subscribers; // ignore: prefer_initializing_formals

  final String targetId;
  final String sessionId;
  final CdpClient _cdp;
  final BrowserTab Function() _currentTab;
  final Iterable<BrowserCompositorSink> Function() _subscribers;

  int _seq = 0;
  int _tileSize = kBrowserDefaultTileSize;
  double _pageScale = 1.0;
  double _velocityX = 0;
  double _velocityY = 0;
  bool _clientScrolling = false;
  bool _disposed = false;

  /// Current captured grid cells for `(tileSize, pageScale, viewport)`.
  final Map<_TileCellKey, _CapturedCell> _gridCells =
      <_TileCellKey, _CapturedCell>{};

  /// LRU cache of tile payloads keyed by content-addressed `tileId`.
  final Map<String, BrowserTile> _tilePayloads = <String, BrowserTile>{};

  BrowserSceneCommit? _latestScene;
  bool _captureRunning = false;
  bool _pendingRecapture = false;
  bool _pendingRefreshVisible = false;
  bool _pendingInvalidateAll = false;
  Timer? _coalesceTimer;
  Timer? _scrollEndSettleTimer;

  BrowserSceneCommit? get latestScene => _latestScene;
  bool get isClientScrolling => _clientScrolling;

  List<BrowserCompositorSink> get _compositorSubscribers =>
      _subscribers()
          .where((BrowserCompositorSink s) => s.compositor)
          .toList(growable: false);

  bool get hasCompositorSubscribers => _compositorSubscribers.isNotEmpty;

  /// Called when a compositor subscriber attaches: immediately delivers the
  /// cached scene (if any) and ensures visible + prepaint tiles are warm.
  void onSubscriberAttached(BrowserCompositorSink sink) {
    if (_disposed || !sink.compositor) return;
    final int desiredTileSize = sink.tileSize.clamp(128, 512);
    if (desiredTileSize != _tileSize) {
      _tileSize = desiredTileSize;
      _gridCells.clear();
    }
    final BrowserSceneCommit? warm = _latestScene;
    if (warm != null && _gridCells.isNotEmpty) {
      _pushSceneToSink(sink, warm);
    }
    scheduleCapture(refreshVisible: warm == null, delay: Duration.zero);
  }

  /// Clears all cached grid cells (navigation, viewport resize, reload).
  void invalidateAll({bool captureImmediately = true}) {
    if (_disposed) return;
    _gridCells.clear();
    _pageScale = 1.0;
    _velocityX = 0;
    _velocityY = 0;
    _clientScrolling = false;
    if (captureImmediately && hasCompositorSubscribers) {
      scheduleCapture(
        invalidateAll: true,
        refreshVisible: true,
        delay: Duration.zero,
      );
    }
  }

  /// Marks visible tiles dirty after user input or a page repaint.
  void scheduleVisibleRefresh({
    Duration delay = const Duration(milliseconds: 120),
  }) {
    if (_disposed || !hasCompositorSubscribers) return;
    scheduleCapture(refreshVisible: true, delay: delay);
  }

  /// Handles `browser.compositor.scroll`: moves Chromium's scroll position,
  /// updates directional prepaint velocity, and re-rasterizes at higher scale
  /// when a pinch-zoom settles.
  Future<void> handleClientScroll({
    required int scrollNodeId,
    required double scrollX,
    required double scrollY,
    double velocityX = 0,
    double velocityY = 0,
    String phase = 'update',
    double? pageScale,
  }) async {
    if (_disposed) return;
    _velocityX = velocityX;
    _velocityY = velocityY;
    _clientScrolling = phase != 'end';

    bool scaleChanged = false;
    if (pageScale != null) {
      final double clampedScale = pageScale.clamp(1.0, 3.0);
      if ((clampedScale - _pageScale).abs() >= 0.08) {
        _pageScale = clampedScale;
        scaleChanged = true;
      }
    }

    if (scrollNodeId == 0 && !_cdp.isClosed) {
      try {
        await _cdp.call('Runtime.evaluate', <String, Object?>{
          'expression':
              'window.scrollTo({left:${scrollX.toStringAsFixed(1)},'
              'top:${scrollY.toStringAsFixed(1)},behavior:"instant"})',
          'silent': true,
        }, sessionId);
      } on Object {
        // Best-effort scroll sync; next commit reconciles.
      }
    }

    if (scaleChanged) {
      scheduleCapture(
        invalidateAll: true,
        refreshVisible: true,
        delay: Duration.zero,
      );
      return;
    }

    // While scrolling, only capture newly exposed/prepaint cells; never waste
    // time re-capturing tiles already in the grid cache.
    scheduleCapture(
      refreshVisible: false,
      delay: phase == 'end'
          ? Duration.zero
          : const Duration(milliseconds: 45),
    );

    _scrollEndSettleTimer?.cancel();
    if (phase == 'end') {
      // After scroll settles, refresh visible tiles once so lazy-loaded media
      // or sticky headers land cleanly.
      _scrollEndSettleTimer = Timer(const Duration(milliseconds: 220), () {
        if (_disposed || !hasCompositorSubscribers) return;
        scheduleCapture(refreshVisible: true, delay: Duration.zero);
      });
    }
  }

  /// Updates the daemon's view of tiles evicted from a client's GPU LRU cache.
  void handleClientAck(
    BrowserCompositorSink sink, {
    required int seq,
    List<String> evictedTileIds = const <String>[],
  }) {
    for (final String id in evictedTileIds) {
      sink.knownTileIds.remove(id);
    }
  }

  /// Schedules a coalesced tile capture + scene commit pass.
  void scheduleCapture({
    bool refreshVisible = false,
    bool invalidateAll = false,
    Duration delay = const Duration(milliseconds: 40),
  }) {
    if (_disposed || !hasCompositorSubscribers) return;
    _pendingRefreshVisible = _pendingRefreshVisible || refreshVisible;
    _pendingInvalidateAll = _pendingInvalidateAll || invalidateAll;

    if (_captureRunning) {
      _pendingRecapture = true;
      return;
    }
    if (delay == Duration.zero) {
      _coalesceTimer?.cancel();
      _coalesceTimer = null;
      unawaited(_runCaptureLoop());
      return;
    }
    _coalesceTimer ??= Timer(delay, () {
      _coalesceTimer = null;
      if (_disposed || !hasCompositorSubscribers) return;
      unawaited(_runCaptureLoop());
    });
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _coalesceTimer?.cancel();
    _coalesceTimer = null;
    _scrollEndSettleTimer?.cancel();
    _scrollEndSettleTimer = null;
    _gridCells.clear();
    _tilePayloads.clear();
  }

  // -------------------------------------------------------------------------
  // Capture pipeline
  // -------------------------------------------------------------------------

  Future<void> _runCaptureLoop() async {
    if (_captureRunning || _disposed) return;
    _captureRunning = true;
    try {
      do {
        _pendingRecapture = false;
        final bool invalidate = _pendingInvalidateAll;
        final bool refreshVisible = _pendingRefreshVisible;
        _pendingInvalidateAll = false;
        _pendingRefreshVisible = false;
        if (invalidate) {
          _gridCells.clear();
        }
        if (!hasCompositorSubscribers || _cdp.isClosed) break;
        await _captureOnce(refreshVisible: refreshVisible);
      } while (!_disposed && _pendingRecapture && hasCompositorSubscribers);
    } finally {
      _captureRunning = false;
    }
  }

  Future<void> _captureOnce({required bool refreshVisible}) async {
    final List<BrowserCompositorSink> subs = _compositorSubscribers;
    if (subs.isEmpty || _disposed || _cdp.isClosed) return;

    final BrowserTab tab = _currentTab();
    final _SceneGeometry geo = await _inspectSceneGeometry(tab);
    if (_disposed || !hasCompositorSubscribers) return;

    final int tileSize = _tileSize;
    final double effectiveScale = (tab.deviceScaleFactor * _pageScale).clamp(
      1.0,
      3.0,
    );
    int quality = 78;
    for (final BrowserCompositorSink sub in subs) {
      quality = math.max(quality, sub.quality);
    }
    quality = quality.clamp(35, 92);

    final int maxCol = math.max(0, (geo.contentWidth / tileSize).ceil() - 1);
    final int maxRow = math.max(0, (geo.contentHeight / tileSize).ceil() - 1);

    final int visMinCol = (geo.scrollX / tileSize).floor().clamp(0, maxCol);
    final int visMaxCol =
        ((geo.scrollX + geo.viewportWidth - 1) / tileSize).floor().clamp(
          0,
          maxCol,
        );
    final int visMinRow = (geo.scrollY / tileSize).floor().clamp(0, maxRow);
    final int visMaxRow =
        ((geo.scrollY + geo.viewportHeight - 1) / tileSize).floor().clamp(
          0,
          maxRow,
        );

    // Directional prepaint window: 1 viewport above/below by default, biased
    // ahead of active fling velocity so 120fps scrolling hits warm GPU tiles.
    final double aboveFactor = _velocityY < -120
        ? 1.5
        : (_velocityY > 120 ? 0.35 : 0.75);
    final double belowFactor = _velocityY > 120
        ? 1.75
        : (_velocityY < -120 ? 0.35 : 1.15);
    final double sideFactor = 0.5;

    final double preLeft = math.max(
      0,
      geo.scrollX - geo.viewportWidth * sideFactor,
    );
    final double preRight = math.min(
      geo.contentWidth,
      geo.scrollX + geo.viewportWidth * (1 + sideFactor),
    );
    final double preTop = math.max(
      0,
      geo.scrollY - geo.viewportHeight * aboveFactor,
    );
    final double preBottom = math.min(
      geo.contentHeight,
      geo.scrollY + geo.viewportHeight * (1 + belowFactor),
    );

    final int preMinCol = (preLeft / tileSize).floor().clamp(0, maxCol);
    final int preMaxCol = ((preRight - 1) / tileSize).floor().clamp(0, maxCol);
    final int preMinRow = (preTop / tileSize).floor().clamp(0, maxRow);
    final int preMaxRow = ((preBottom - 1) / tileSize).floor().clamp(0, maxRow);

    final List<_TileCellKey> visibleTargets = <_TileCellKey>[];
    for (int r = visMinRow; r <= visMaxRow; r++) {
      for (int c = visMinCol; c <= visMaxCol; c++) {
        final _TileCellKey key = _TileCellKey(c, r);
        final _CapturedCell? existing = _gridCells[key];
        if (refreshVisible ||
            existing == null ||
            (existing.scale - effectiveScale).abs() > 0.05) {
          visibleTargets.add(key);
        }
      }
    }

    final List<_TileCellKey> prepaintTargets = <_TileCellKey>[];
    for (int r = preMinRow; r <= preMaxRow; r++) {
      for (int c = preMinCol; c <= preMaxCol; c++) {
        if (r >= visMinRow &&
            r <= visMaxRow &&
            c >= visMinCol &&
            c <= visMaxCol) {
          continue;
        }
        final _TileCellKey key = _TileCellKey(c, r);
        final _CapturedCell? existing = _gridCells[key];
        if (existing == null ||
            (existing.scale - effectiveScale).abs() > 0.05) {
          prepaintTargets.add(key);
        }
      }
    }

    // Prioritize prepaint tiles closest to the viewport center in the motion
    // direction.
    final double focusX =
        geo.scrollX + geo.viewportWidth / 2 + (_velocityX.clamp(-800, 800) * 0.35);
    final double focusY =
        geo.scrollY + geo.viewportHeight / 2 + (_velocityY.clamp(-1200, 1200) * 0.45);
    prepaintTargets.sort((_TileCellKey a, _TileCellKey b) {
      final double da = _distSqToTile(a, tileSize, focusX, focusY);
      final double db = _distSqToTile(b, tileSize, focusX, focusY);
      return da.compareTo(db);
    });

    // Phase 1: capture visible tiles first and commit immediately so first
    // paint and clicks/typing feel snappy.
    if (visibleTargets.isNotEmpty) {
      await _captureCellBatch(
        visibleTargets.take(_kMaxTilesPerPass).toList(growable: false),
        geo: geo,
        tileSize: tileSize,
        effectiveScale: effectiveScale,
        quality: quality,
      );
      if (_disposed) return;
      _commitScene(geo, tab);
    }

    // Phase 2: capture prepaint margin tiles (if budget remains) and commit.
    final int remainingBudget = math.max(
      0,
      _kMaxTilesPerPass - visibleTargets.length,
    );
    if (prepaintTargets.isNotEmpty && remainingBudget > 0 && !_disposed) {
      await _captureCellBatch(
        prepaintTargets.take(remainingBudget).toList(growable: false),
        geo: geo,
        tileSize: tileSize,
        effectiveScale: effectiveScale,
        quality: quality,
      );
      if (_disposed) return;
      _commitScene(geo, tab);
    } else if (visibleTargets.isEmpty) {
      // Even when every needed tile was already cached, emit an updated scene
      // commit if scroll offset, geometry, or hit regions moved.
      _commitScene(geo, tab);
    }
  }

  Future<void> _captureCellBatch(
    List<_TileCellKey> cells, {
    required _SceneGeometry geo,
    required int tileSize,
    required double effectiveScale,
    required int quality,
  }) async {
    for (final _TileCellKey cell in cells) {
      if (_disposed || _cdp.isClosed || !hasCompositorSubscribers) return;
      final double x = cell.col * tileSize.toDouble();
      final double y = cell.row * tileSize.toDouble();
      final double w = math.min(tileSize.toDouble(), geo.contentWidth - x);
      final double h = math.min(tileSize.toDouble(), geo.contentHeight - y);
      if (w < 1 || h < 1) continue;

      final ({String format, String data})? captured = await _captureClip(
        x: x,
        y: y,
        width: w,
        height: h,
        scale: effectiveScale,
        quality: quality,
      );
      if (captured == null || _disposed) continue;

      final Uint8List rawBytes = base64Decode(captured.data);
      final String tileId = _contentTileId(
        rawBytes,
        width: (w * effectiveScale).round(),
        height: (h * effectiveScale).round(),
        scale: effectiveScale,
      );
      final BrowserTile tile = BrowserTile(
        targetId: targetId,
        tileId: tileId,
        format: captured.format,
        width: math.max(1, (w * effectiveScale).round()),
        height: math.max(1, (h * effectiveScale).round()),
        dpr: effectiveScale,
        data: captured.data,
      );
      _rememberTilePayload(tile);
      _gridCells[cell] = _CapturedCell(
        tileId: tileId,
        x: x,
        y: y,
        width: w,
        height: h,
        scale: effectiveScale,
      );
    }
  }

  Future<({String format, String data})?> _captureClip({
    required double x,
    required double y,
    required double width,
    required double height,
    required double scale,
    required int quality,
  }) async {
    final Map<String, Object?> clip = <String, Object?>{
      'x': x,
      'y': y,
      'width': width,
      'height': height,
      'scale': scale,
    };
    try {
      final Map<String, Object?> res = await _cdp
          .call('Page.captureScreenshot', <String, Object?>{
            'format': 'webp',
            'quality': quality,
            'optimizeForSpeed': true,
            'captureBeyondViewport': true,
            'clip': clip,
          }, sessionId)
          .timeout(const Duration(seconds: 4));
      final String? data = res['data'] as String?;
      if (data != null && data.isNotEmpty) {
        return (format: 'webp', data: data);
      }
    } on Object {
      // Fallback to jpeg when WebP is unavailable.
    }
    try {
      final Map<String, Object?> res = await _cdp
          .call('Page.captureScreenshot', <String, Object?>{
            'format': 'jpeg',
            'quality': quality,
            'optimizeForSpeed': true,
            'captureBeyondViewport': true,
            'clip': clip,
          }, sessionId)
          .timeout(const Duration(seconds: 4));
      final String? data = res['data'] as String?;
      if (data != null && data.isNotEmpty) {
        return (format: 'jpeg', data: data);
      }
    } on Object {
      return null;
    }
    return null;
  }

  void _commitScene(_SceneGeometry geo, BrowserTab tab) {
    final List<BrowserCompositorSink> subs = _compositorSubscribers;
    if (subs.isEmpty || _disposed) return;

    // Emit quads for all currently valid captured cells intersecting the
    // document (capped to a reasonable window around the viewport).
    final List<BrowserSceneQuad> quads = <BrowserSceneQuad>[
      BrowserSceneQuad(
        kind: 'solid',
        color: geo.backgroundColor,
        scrollNodeId: -1,
        x: 0,
        y: 0,
        width: geo.viewportWidth,
        height: geo.viewportHeight,
      ),
    ];

    final List<_CapturedCell> cells = _gridCells.values.toList(growable: false)
      ..sort((_CapturedCell a, _CapturedCell b) {
        final int ry = a.y.compareTo(b.y);
        return ry != 0 ? ry : a.x.compareTo(b.x);
      });
    for (final _CapturedCell cell in cells) {
      if (!_tilePayloads.containsKey(cell.tileId)) continue;
      if (cell.x >= geo.contentWidth || cell.y >= geo.contentHeight) continue;
      quads.add(
        BrowserSceneQuad(
          kind: 'tile',
          tileId: cell.tileId,
          scrollNodeId: 0,
          x: cell.x,
          y: cell.y,
          width: math.min(cell.width, geo.contentWidth - cell.x),
          height: math.min(cell.height, geo.contentHeight - cell.y),
        ),
      );
    }

    final BrowserSceneCommit scene = BrowserSceneCommit(
      targetId: targetId,
      seq: ++_seq,
      viewportWidth: geo.viewportWidth.round().clamp(1, 4096),
      viewportHeight: geo.viewportHeight.round().clamp(1, 4096),
      deviceScaleFactor: tab.deviceScaleFactor,
      pageScale: _pageScale,
      backgroundColor: geo.backgroundColor,
      scrollNodes: <BrowserScrollNode>[
        BrowserScrollNode(
          id: 0,
          x: 0,
          y: 0,
          width: geo.viewportWidth,
          height: geo.viewportHeight,
          scrollX: geo.scrollX,
          scrollY: geo.scrollY,
          maxScrollX: math.max(0, geo.contentWidth - geo.viewportWidth),
          maxScrollY: math.max(0, geo.contentHeight - geo.viewportHeight),
          contentWidth: geo.contentWidth,
          contentHeight: geo.contentHeight,
        ),
      ],
      hitRegions: geo.hitRegions,
      quads: quads,
    );
    _latestScene = scene;

    for (final BrowserCompositorSink sink in subs) {
      _pushSceneToSink(sink, scene);
    }
  }

  void _pushSceneToSink(BrowserCompositorSink sink, BrowserSceneCommit scene) {
    // Upload any tile referenced by [scene] that this client does not already
    // hold in its GPU LRU cache.
    for (final BrowserSceneQuad quad in scene.quads) {
      final String? tileId = quad.tileId;
      if (quad.kind != 'tile' || tileId == null) continue;
      if (sink.knownTileIds.contains(tileId)) continue;
      final BrowserTile? payload = _tilePayloads[tileId];
      if (payload == null) continue;
      sink.knownTileIds.add(tileId);
      sink.deliverTile(payload);
    }
    sink.deliverScene(scene);
  }

  void _rememberTilePayload(BrowserTile tile) {
    _tilePayloads.remove(tile.tileId);
    _tilePayloads[tile.tileId] = tile;
    while (_tilePayloads.length > _kMaxDaemonTilePayloads) {
      _tilePayloads.remove(_tilePayloads.keys.first);
    }
  }

  Future<_SceneGeometry> _inspectSceneGeometry(BrowserTab tab) async {
    final double fallbackW = math.max(1, tab.width.toDouble());
    final double fallbackH = math.max(1, tab.height.toDouble());
    try {
      final Map<String, Object?> res = await _cdp
          .call('Runtime.evaluate', const <String, Object?>{
            'expression': _kSceneGeometryScript,
            'returnByValue': true,
            'silent': true,
          }, sessionId)
          .timeout(const Duration(seconds: 2));
      final Object? resultObj = res['result'];
      if (resultObj is Map && resultObj['value'] is Map) {
        final Map<Object?, Object?> v =
            resultObj['value']! as Map<Object?, Object?>;
        final double vw =
            (v['vw'] as num?)?.toDouble().clamp(1, 4096) ?? fallbackW;
        final double vh =
            (v['vh'] as num?)?.toDouble().clamp(1, 4096) ?? fallbackH;
        final double cw = math.max(
          vw,
          (v['cw'] as num?)?.toDouble() ?? fallbackW,
        );
        final double ch = math.max(
          vh,
          (v['ch'] as num?)?.toDouble() ?? fallbackH,
        );
        final double sx = ((v['sx'] as num?)?.toDouble() ?? 0).clamp(
          0,
          math.max(0, cw - vw),
        );
        final double sy = ((v['sy'] as num?)?.toDouble() ?? 0).clamp(
          0,
          math.max(0, ch - vh),
        );
        final int bg = (v['bg'] as num?)?.toInt() ?? 0xFFFFFFFF;
        final List<BrowserHitRegion> regions = <BrowserHitRegion>[];
        final Object? rawRegions = v['hitRegions'];
        if (rawRegions is List) {
          for (final Object? item in rawRegions) {
            if (item is Map) {
              regions.add(
                BrowserHitRegion.fromJson(Map<String, Object?>.from(item)),
              );
            }
          }
        }
        return _SceneGeometry(
          viewportWidth: vw,
          viewportHeight: vh,
          scrollX: sx,
          scrollY: sy,
          contentWidth: cw,
          contentHeight: ch,
          backgroundColor: bg,
          hitRegions: regions,
        );
      }
    } on Object {
      // Fake/minimal CDP servers omit Runtime.evaluate results.
    }
    return _SceneGeometry(
      viewportWidth: fallbackW,
      viewportHeight: fallbackH,
      scrollX: 0,
      scrollY: 0,
      contentWidth: fallbackW,
      contentHeight: fallbackH,
      backgroundColor: 0xFFFFFFFF,
      hitRegions: const <BrowserHitRegion>[],
    );
  }

  static String _contentTileId(
    Uint8List bytes, {
    required int width,
    required int height,
    required double scale,
  }) {
    final Digest digest = sha256.convert(<int>[
      ...utf8.encode('${width}x$height@${scale.toStringAsFixed(2)}:'),
      ...bytes,
    ]);
    return 't_${digest.toString().substring(0, 16)}';
  }

  static double _distSqToTile(
    _TileCellKey key,
    int tileSize,
    double focusX,
    double focusY,
  ) {
    final double cx = (key.col + 0.5) * tileSize;
    final double cy = (key.row + 0.5) * tileSize;
    final double dx = cx - focusX;
    final double dy = cy - focusY;
    return dx * dx + dy * dy;
  }
}
