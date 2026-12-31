import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../state/browser_store.dart';

/// Drives 120fps local scroll prediction, momentum fling physics, and local
/// pinch-to-zoom for [BrowserCompositorView] without rebuilding widgets.
///
/// - While dragging or flinging, local `scrollX`/`scrollY` advances at display
///   refresh rate while coalesced `browser.compositor.scroll` syncs keep
///   Chromium scrolling and pushing newly exposed tiles via `viz`.
/// - When idle, incoming [BrowserSceneCommit] root scroll offsets reconcile
///   cleanly.
/// - Under reduced motion or when the daemon is offline, no momentum ticker
///   runs (honouring DESIGN.md).
class BrowserCompositorController extends ChangeNotifier {
  BrowserCompositorController({
    required TickerProvider vsync,
    required this.onScrollSync,
  }) : _vsync = vsync; // ignore: prefer_initializing_formals

  final TickerProvider _vsync;
  final void Function({
    required int scrollNodeId,
    required double scrollX,
    required double scrollY,
    required double velocityX,
    required double velocityY,
    required String phase,
    double? pageScale,
  })
  onScrollSync;

  double _scrollX = 0;
  double _scrollY = 0;
  double _maxScrollX = 0;
  double _maxScrollY = 0;
  double _viewportWidth = kBrowserDefaultDesktopWidth.toDouble();
  double _viewportHeight = kBrowserDefaultDesktopHeight.toDouble();
  double _zoomScale = 1.0;
  Offset _zoomOffset = Offset.zero;

  bool _dragging = false;
  bool _reduceMotion = false;
  bool _offline = false;

  Ticker? _flingTicker;
  Simulation? _flingSimX;
  Simulation? _flingSimY;
  double _flingElapsedSeconds = 0;
  double? _flingTargetX;
  double? _flingTargetY;
  double? _flingPrefetchedX;
  double? _flingPrefetchedY;
  Timer? _syncTimer;
  DateTime _lastSyncSentAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _scrollGraceUntil = DateTime.fromMillisecondsSinceEpoch(0);
  double _pendingVelX = 0;
  double _pendingVelY = 0;
  bool _disposed = false;

  double get scrollX => _scrollX;
  double get scrollY => _scrollY;
  double get maxScrollX => _maxScrollX;
  double get maxScrollY => _maxScrollY;
  double get zoomScale => _zoomScale;
  Offset get zoomOffset => _zoomOffset;
  bool get isFlinging => _flingTicker?.isActive ?? false;
  bool get isInteracting => _dragging || isFlinging;

  void configure({required bool reduceMotion, required bool offline}) {
    _reduceMotion = reduceMotion;
    _offline = offline;
    if (_reduceMotion || _offline) {
      _stopFling(sendEnd: false);
    }
  }

  /// Reconciles local bounds and (when idle and past the in-flight sync grace
  /// window) server-committed scroll offset with an incoming [BrowserSceneCommit].
  void syncScene(BrowserSceneCommit scene) {
    _viewportWidth = math.max(1, scene.viewportWidth).toDouble();
    _viewportHeight = math.max(1, scene.viewportHeight).toDouble();
    final BrowserScrollNode? root = scene.rootScrollNode;
    if (root == null) return;
    _maxScrollX = math.max(0, root.maxScrollX);
    _maxScrollY = math.max(0, root.maxScrollY);

    double nextX = _scrollX;
    double nextY = _scrollY;

    if (!isInteracting) {
      final bool serverCaughtUp =
          (root.scrollX - _scrollX).abs() <= 4.0 &&
          (root.scrollY - _scrollY).abs() <= 4.0;
      if (serverCaughtUp) {
        _scrollGraceUntil = DateTime.fromMillisecondsSinceEpoch(0);
        nextX = root.scrollX;
        nextY = root.scrollY;
      } else if (DateTime.now().isAfter(_scrollGraceUntil)) {
        // Once the in-flight sync grace window expires and the user is idle,
        // always reconcile to Chromium's authoritative scroll offset so
        // delta prediction can never remain permanently desynced.
        nextX = root.scrollX;
        nextY = root.scrollY;
      }
    }
    nextX = nextX.clamp(0.0, _maxScrollX);
    nextY = nextY.clamp(0.0, _maxScrollY);

    if (nextX != _scrollX || nextY != _scrollY) {
      _scrollX = nextX;
      _scrollY = nextY;
      notifyListeners();
    }
  }

  void reset() {
    _stopFling(sendEnd: false);
    _syncTimer?.cancel();
    _syncTimer = null;
    _dragging = false;
    _scrollX = 0;
    _scrollY = 0;
    _maxScrollX = 0;
    _maxScrollY = 0;
    _zoomScale = 1.0;
    _zoomOffset = Offset.zero;
    _scrollGraceUntil = DateTime.fromMillisecondsSinceEpoch(0);
    notifyListeners();
  }

  void resetZoom() {
    if (_zoomScale == 1.0 && _zoomOffset == Offset.zero) return;
    _zoomScale = 1.0;
    _zoomOffset = Offset.zero;
    notifyListeners();
  }

  void setZoom(double scale, Offset offset) {
    if (scale == _zoomScale && offset == _zoomOffset) return;
    _zoomScale = scale;
    _zoomOffset = offset;
    notifyListeners();
  }

  void beginDrag() {
    _stopFling(sendEnd: false);
    _dragging = true;
  }

  /// Cancels an active single-finger drag without starting a fling or sending
  /// a scroll end (used when transitioning into pinch or pass-through wheel).
  void cancelDrag({bool clearGrace = false}) {
    _dragging = false;
    if (clearGrace) {
      _scrollGraceUntil = DateTime.fromMillisecondsSinceEpoch(0);
    }
  }

  void applyScrollDelta(
    double dx,
    double dy, {
    double velocityX = 0,
    double velocityY = 0,
    bool immediateSync = false,
  }) {
    if (_offline) return;
    final double nextX = (_scrollX + dx).clamp(0.0, _maxScrollX);
    final double nextY = (_scrollY + dy).clamp(0.0, _maxScrollY);
    final bool moved = nextX != _scrollX || nextY != _scrollY;
    _scrollX = nextX;
    _scrollY = nextY;
    _pendingVelX = velocityX;
    _pendingVelY = velocityY;
    if (moved) {
      _bumpScrollGrace();
      notifyListeners();
    }
    if (immediateSync) {
      _flushSync(phase: 'end');
    } else if (moved) {
      _scheduleSync();
    }
  }

  void endDrag({required double velocityX, required double velocityY}) {
    _dragging = false;
    if (_offline) return;
    _bumpScrollGrace();

    final bool canFlingX =
        !_reduceMotion && _maxScrollX > 0 && velocityX.abs() > 80;
    final bool canFlingY =
        !_reduceMotion && _maxScrollY > 0 && velocityY.abs() > 80;

    if (!canFlingX && !canFlingY) {
      _flushSync(phase: 'end');
      return;
    }

    _flingSimX = canFlingX
        ? ClampingScrollSimulation(
            position: _scrollX,
            velocity: velocityX,
            tolerance: const Tolerance(distance: 0.5, velocity: 12),
          )
        : null;
    _flingSimY = canFlingY
        ? ClampingScrollSimulation(
            position: _scrollY,
            velocity: velocityY,
            tolerance: const Tolerance(distance: 0.5, velocity: 12),
          )
        : null;
    _flingElapsedSeconds = 0;

    // Pre-scroll Chromium directly toward the fling's landing position so
    // destination tiles rasterize and stream while the fling decelerates,
    // instead of flooding cellular links with 20 dead intermediate frames.
    final double finalX = (_flingSimX?.x(3.0) ?? _scrollX).clamp(
      0.0,
      _maxScrollX,
    );
    final double finalY = (_flingSimY?.x(3.0) ?? _scrollY).clamp(
      0.0,
      _maxScrollY,
    );
    _flingTargetX = finalX;
    _flingTargetY = finalY;
    _dispatchFlingLookahead(
      currentX: _scrollX,
      currentY: _scrollY,
      velocityX: velocityX,
      velocityY: velocityY,
    );

    _flingTicker ??= _vsync.createTicker(_onFlingTick);
    if (!_flingTicker!.isActive) {
      _flingTicker!.start();
    }
  }

  void _dispatchFlingLookahead({
    required double currentX,
    required double currentY,
    required double velocityX,
    required double velocityY,
  }) {
    final double finalX = _flingTargetX ?? currentX;
    final double finalY = _flingTargetY ?? currentY;
    final double maxStepX = math.max(240, _viewportWidth * 1.15);
    final double maxStepY = math.max(320, _viewportHeight * 1.15);
    final double stepX = (finalX - currentX).abs() <= maxStepX
        ? finalX
        : (currentX + (finalX > currentX ? maxStepX : -maxStepX)).clamp(
            0.0,
            _maxScrollX,
          );
    final double stepY = (finalY - currentY).abs() <= maxStepY
        ? finalY
        : (currentY + (finalY > currentY ? maxStepY : -maxStepY)).clamp(
            0.0,
            _maxScrollY,
          );
    _flingPrefetchedX = stepX;
    _flingPrefetchedY = stepY;
    _lastSyncSentAt = DateTime.now();
    _syncTimer?.cancel();
    _syncTimer = null;
    onScrollSync(
      scrollNodeId: 0,
      scrollX: stepX,
      scrollY: stepY,
      velocityX: velocityX,
      velocityY: velocityY,
      phase: 'update',
    );
  }

  void _onFlingTick(Duration elapsed) {
    if (_disposed || _offline || _reduceMotion) {
      _stopFling(sendEnd: false);
      return;
    }
    _flingElapsedSeconds = elapsed.inMicroseconds / 1e6;
    bool active = false;

    double nextX = _scrollX;
    double vx = 0;
    final Simulation? simX = _flingSimX;
    if (simX != null) {
      nextX = simX.x(_flingElapsedSeconds).clamp(0.0, _maxScrollX);
      vx = simX.dx(_flingElapsedSeconds);
      if (!simX.isDone(_flingElapsedSeconds) &&
          nextX > 0 &&
          nextX < _maxScrollX) {
        active = true;
      } else {
        _flingSimX = null;
      }
    }

    double nextY = _scrollY;
    double vy = 0;
    final Simulation? simY = _flingSimY;
    if (simY != null) {
      nextY = simY.x(_flingElapsedSeconds).clamp(0.0, _maxScrollY);
      vy = simY.dx(_flingElapsedSeconds);
      if (!simY.isDone(_flingElapsedSeconds) &&
          nextY > 0 &&
          nextY < _maxScrollY) {
        active = true;
      } else {
        _flingSimY = null;
      }
    }

    final bool moved = nextX != _scrollX || nextY != _scrollY;
    _scrollX = nextX;
    _scrollY = nextY;
    _pendingVelX = vx;
    _pendingVelY = vy;
    if (moved) {
      _bumpScrollGrace();
      notifyListeners();
      // For huge multi-viewport flings, advance the pre-scroll target once the
      // local viewport approaches the previous lookahead window.
      final double prefY = _flingPrefetchedY ?? nextY;
      final double finalY = _flingTargetY ?? nextY;
      final double prefX = _flingPrefetchedX ?? nextX;
      final double finalX = _flingTargetX ?? nextX;
      final bool needMoreY =
          (finalY - prefY).abs() > 20 &&
          (nextY - prefY).abs() < _viewportHeight * 0.55;
      final bool needMoreX =
          (finalX - prefX).abs() > 20 &&
          (nextX - prefX).abs() < _viewportWidth * 0.55;
      if (needMoreY || needMoreX) {
        _dispatchFlingLookahead(
          currentX: nextX,
          currentY: nextY,
          velocityX: vx,
          velocityY: vy,
        );
      }
    }

    if (!active) {
      _stopFling(sendEnd: true);
    }
  }

  void _stopFling({required bool sendEnd}) {
    _flingTicker?.stop();
    _flingSimX = null;
    _flingSimY = null;
    final double? prefX = _flingPrefetchedX;
    final double? prefY = _flingPrefetchedY;
    _flingTargetX = null;
    _flingTargetY = null;
    _flingPrefetchedX = null;
    _flingPrefetchedY = null;
    if (sendEnd && !_offline) {
      _bumpScrollGrace();
      // Skip redundant final sync if pre-scroll already landed on exact offset.
      if (prefX == null ||
          prefY == null ||
          (prefX - _scrollX).abs() > 2.0 ||
          (prefY - _scrollY).abs() > 2.0) {
        _flushSync(phase: 'end');
      }
    }
  }

  void _bumpScrollGrace() {
    _scrollGraceUntil = DateTime.now().add(const Duration(milliseconds: 1500));
  }

  void _scheduleSync() {
    final DateTime now = DateTime.now();
    // Leading-edge 0ms dispatch so finger drags start scrolling Chromium
    // immediately, followed by a 24ms coalesced trailing window.
    if (_syncTimer == null &&
        now.difference(_lastSyncSentAt) >= const Duration(milliseconds: 24)) {
      _flushSync(phase: 'update');
      return;
    }
    if (_syncTimer != null) return;
    _syncTimer = Timer(const Duration(milliseconds: 24), () {
      _syncTimer = null;
      _flushSync(phase: 'update');
    });
  }

  void _flushSync({required String phase}) {
    _syncTimer?.cancel();
    _syncTimer = null;
    if (_disposed || _offline) return;
    _lastSyncSentAt = DateTime.now();
    onScrollSync(
      scrollNodeId: 0,
      scrollX: _scrollX,
      scrollY: _scrollY,
      velocityX: _pendingVelX,
      velocityY: _pendingVelY,
      phase: phase,
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _syncTimer?.cancel();
    _flingTicker?.dispose();
    super.dispose();
  }
}

/// Interactive Impeller compositor surface rendering live Chromium `viz`
/// [BrowserSceneCommit] quads and GPU-cached [ui.Image] tiles at 120fps.
class BrowserCompositorView extends StatefulWidget {
  const BrowserCompositorView({
    super.key,
    required this.store,
    required this.offline,
    required this.reduceMotion,
    required this.onPointerFocus,
    required this.onTapPage,
    required this.onSecondaryTapPage,
    required this.onLongPressPage,
    required this.onPassThroughPointer,
    required this.onPassThroughWheel,
    this.overlay,
  });

  final BrowserStore store;
  final bool offline;
  final bool reduceMotion;
  final VoidCallback onPointerFocus;
  final void Function(Offset pagePos) onTapPage;
  final void Function(Offset pagePos) onSecondaryTapPage;
  final void Function(Offset pagePos) onLongPressPage;
  final void Function({required String kind, required Offset pagePos})
  onPassThroughPointer;
  final void Function({
    required Offset pagePos,
    required double deltaX,
    required double deltaY,
  })
  onPassThroughWheel;
  final Widget? overlay;

  @override
  State<BrowserCompositorView> createState() => _BrowserCompositorViewState();
}

class _BrowserCompositorViewState extends State<BrowserCompositorView>
    with SingleTickerProviderStateMixin {
  late final BrowserCompositorController _controller;

  String? _lastTargetId;
  String? _lastTabUrl;
  bool _lastTabLoading = false;
  int _lastVpW = 0;
  int _lastVpH = 0;
  double _lastPageScale = 0;
  int _lastRecordedSeq = -1;
  final LinkedHashMap<String, BrowserCompositorCachedQuad> _underlayQuads =
      LinkedHashMap<String, BrowserCompositorCachedQuad>();
  final Map<String, ({double docX, double docY, String cellKey})>
  _tileLastDocPos = <String, ({double docX, double docY, String cellKey})>{};
  final Set<String> _nonStaticTileIds = <String>{};
  static const int _kMaxUnderlayQuads = 96;
  double _gestureStartScale = 1.0;
  Offset _gestureStartOffset = Offset.zero;
  Offset _gestureStartFocal = Offset.zero;
  bool _gestureWasPinch = false;
  bool _gesturePassThrough = false;
  bool _gestureUsedPassThroughWheel = false;
  bool _mouseDragging = false;
  Offset _lastMouseDragPagePos = Offset.zero;
  PointerDeviceKind? _gestureKind;

  double _trackpadStartScale = 1.0;
  Offset _trackpadStartOffset = Offset.zero;
  Offset _trackpadStartFocal = Offset.zero;
  bool _trackpadPinching = false;

  @override
  void initState() {
    super.initState();
    _controller = BrowserCompositorController(
      vsync: this,
      onScrollSync: ({
        required int scrollNodeId,
        required double scrollX,
        required double scrollY,
        required double velocityX,
        required double velocityY,
        required String phase,
        double? pageScale,
      }) {
        widget.store.sendCompositorScroll(
          scrollNodeId: scrollNodeId,
          scrollX: scrollX,
          scrollY: scrollY,
          velocityX: velocityX,
          velocityY: velocityY,
          phase: phase,
          pageScale: pageScale,
        );
      },
    );
    _controller.configure(
      reduceMotion: widget.reduceMotion,
      offline: widget.offline,
    );
    _lastTargetId = widget.store.activeTargetId;
    _lastTabUrl = widget.store.activeTab?.url;
    _lastTabLoading = widget.store.activeTab?.loading ?? false;
    final BrowserSceneCommit? initial = widget.store.currentScene;
    if (initial != null) {
      _controller.syncScene(initial);
      if (!_lastTabLoading) {
        _recordUnderlayScene(initial);
      }
    }
    widget.store.addListener(_onStoreChanged);
  }

  @override
  void didUpdateWidget(covariant BrowserCompositorView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeListener(_onStoreChanged);
      widget.store.addListener(_onStoreChanged);
    }
    _controller.configure(
      reduceMotion: widget.reduceMotion,
      offline: widget.offline,
    );
  }

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    _controller.dispose();
    super.dispose();
  }

  void _onStoreChanged() {
    if (!mounted) return;
    final String? tabUrl = widget.store.activeTab?.url;
    final bool tabLoading = widget.store.activeTab?.loading ?? false;
    if (_lastTargetId != widget.store.activeTargetId) {
      _lastTargetId = widget.store.activeTargetId;
      _lastTabUrl = tabUrl;
      _lastTabLoading = tabLoading;
      _clearUnderlay();
      _controller.reset();
    } else if (_lastTabUrl != tabUrl) {
      _lastTabUrl = tabUrl;
      _lastTabLoading = tabLoading;
      _clearUnderlay();
      _controller.reset();
    } else if (tabLoading && !_lastTabLoading) {
      _lastTabLoading = true;
      _clearUnderlay();
    } else {
      _lastTabLoading = tabLoading;
    }
    final BrowserSceneCommit? scene = widget.store.currentScene;
    if (scene != null) {
      _controller.syncScene(scene);
      if (!tabLoading) {
        _recordUnderlayScene(scene);
      }
    }
  }

  void _clearUnderlay() {
    _underlayQuads.clear();
    _tileLastDocPos.clear();
    _nonStaticTileIds.clear();
    _lastRecordedSeq = -1;
    _lastVpW = 0;
    _lastVpH = 0;
    _lastPageScale = 0;
  }

  void _recordUnderlayScene(BrowserSceneCommit scene) {
    final double pageScale = scene.pageScale.clamp(0.1, 10.0);
    if (scene.viewportWidth != _lastVpW ||
        scene.viewportHeight != _lastVpH ||
        (_lastPageScale > 0 && (pageScale - _lastPageScale).abs() > 0.02)) {
      _underlayQuads.clear();
      _tileLastDocPos.clear();
      _nonStaticTileIds.clear();
      _lastVpW = scene.viewportWidth;
      _lastVpH = scene.viewportHeight;
      _lastPageScale = pageScale;
    } else if (_lastPageScale == 0) {
      _lastPageScale = pageScale;
    }
    if (scene.seq == _lastRecordedSeq) return;
    _lastRecordedSeq = scene.seq;
    final BrowserScrollNode? root = scene.rootScrollNode;
    final double sx = (root?.scrollX ?? 0) * pageScale;
    final double sy = (root?.scrollY ?? 0) * pageScale;

    for (final BrowserSceneQuad quad in scene.quads) {
      if (quad.kind != 'tile' || quad.tileId == null || quad.scrollNodeId < 0) {
        continue;
      }
      // Skip tiny/clipped/translucent fragments; translucent scroll-linked
      // fade-ins would otherwise leave ghost copies in document space.
      if (quad.width < 48 || quad.height < 48) continue;
      if (quad.clipX != null) continue;
      if ((quad.opacity ?? 1.0) < 0.99) continue;

      final String tileId = quad.tileId!;
      if (_nonStaticTileIds.contains(tileId)) continue;

      final double docX = quad.x + sx;
      final double docY = quad.y + sy;
      final String cellKey =
          '${(docX / 32).round()}_${(docY / 32).round()}_${(quad.width / 32).round()}_${(quad.height / 32).round()}';

      // A true document-scrolling tile keeps an invariant (docX, docY) across
      // scrolls. If the exact same tileId shifts in document space, it belongs
      // to a `position: fixed`, `position: sticky`, or animated layer (e.g. a
      // sticky top navbar) — purge it so it never stamps repeated copies.
      final ({double docX, double docY, String cellKey})? prev =
          _tileLastDocPos[tileId];
      if (prev != null &&
          ((prev.docX - docX).abs() > 4.0 || (prev.docY - docY).abs() > 4.0)) {
        _nonStaticTileIds.add(tileId);
        _tileLastDocPos.remove(tileId);
        _underlayQuads.removeWhere(
          (String _, BrowserCompositorCachedQuad q) => q.tileId == tileId,
        );
        continue;
      }
      _tileLastDocPos[tileId] = (docX: docX, docY: docY, cellKey: cellKey);
      if (_tileLastDocPos.length > 256) {
        _tileLastDocPos.remove(_tileLastDocPos.keys.first);
      }

      _underlayQuads.remove(cellKey);
      _underlayQuads[cellKey] = BrowserCompositorCachedQuad(
        tileId: tileId,
        docX: docX,
        docY: docY,
        width: quad.width,
        height: quad.height,
        srcX: quad.srcX,
        srcY: quad.srcY,
        srcW: quad.srcW,
        srcH: quad.srcH,
        opacity: quad.opacity ?? 1.0,
      );
      while (_underlayQuads.length > _kMaxUnderlayQuads) {
        _underlayQuads.remove(_underlayQuads.keys.first);
      }
    }
  }

  bool _isPassThrough(Offset viewportCssPos) {
    final BrowserSceneCommit? scene = widget.store.currentScene;
    if (scene == null) return false;
    for (final BrowserHitRegion region in scene.hitRegions) {
      if (!region.passThrough) continue;
      if (viewportCssPos.dx >= region.x &&
          viewportCssPos.dx <= region.x + region.width &&
          viewportCssPos.dy >= region.y &&
          viewportCssPos.dy <= region.y + region.height) {
        return true;
      }
    }
    return false;
  }

  /// Returns true only when [viewportCssPos] lies inside a nested scroll
  /// container that can actually scroll along the dominant drag axis in the
  /// requested direction. Horizontal-only carousels (maxScrollY == 0) never
  /// hijack vertical page scrolls, and scrollers at their boundary chain
  /// cleanly to root document scrolling.
  bool _shouldPassThroughNestedScroll(
    Offset viewportCssPos,
    double scrollDeltaX,
    double scrollDeltaY,
  ) {
    final BrowserSceneCommit? scene = widget.store.currentScene;
    if (scene == null) return false;
    final bool vertical = scrollDeltaY.abs() >= scrollDeltaX.abs();
    for (final BrowserScrollNode node in scene.scrollNodes) {
      if (node.id == 0) continue;
      if (viewportCssPos.dx < node.x ||
          viewportCssPos.dx > node.x + node.width ||
          viewportCssPos.dy < node.y ||
          viewportCssPos.dy > node.y + node.height) {
        continue;
      }
      if (vertical) {
        if (node.maxScrollY <= 1.0) continue;
        final bool canScroll = scrollDeltaY > 0
            ? node.scrollY < node.maxScrollY - 1.0
            : node.scrollY > 1.0;
        if (canScroll) return true;
      } else {
        if (node.maxScrollX <= 1.0) continue;
        final bool canScroll = scrollDeltaX > 0
            ? node.scrollX < node.maxScrollX - 1.0
            : node.scrollX > 1.0;
        if (canScroll) return true;
      }
    }
    return false;
  }

  Offset _clampZoomOffset(
    Offset raw,
    double scale,
    Size viewportSize,
    Size fitted,
    Offset fittedOrigin,
  ) {
    if (scale <= 1.0) return Offset.zero;
    // Clamp so the scaled fitted page stays inside the viewport without
    // letting the user drag letterboxed desktop views into giant black bars.
    final double scaledW = fitted.width * scale;
    final double scaledH = fitted.height * scale;

    double clampedX;
    if (scaledW <= viewportSize.width) {
      clampedX = (viewportSize.width - scaledW) / 2 - fittedOrigin.dx * scale;
    } else {
      final double maxX = -fittedOrigin.dx * scale;
      final double minX =
          viewportSize.width - (fittedOrigin.dx + fitted.width) * scale;
      clampedX = raw.dx.clamp(minX, maxX);
    }

    double clampedY;
    if (scaledH <= viewportSize.height) {
      clampedY = (viewportSize.height - scaledH) / 2 - fittedOrigin.dy * scale;
    } else {
      final double maxY = -fittedOrigin.dy * scale;
      final double minY =
          viewportSize.height - (fittedOrigin.dy + fitted.height) * scale;
      clampedY = raw.dy.clamp(minY, maxY);
    }
    return Offset(clampedX, clampedY);
  }

  @override
  Widget build(BuildContext context) {
    final BrowserSceneCommit? scene = widget.store.currentScene;
    final double vpW = math.max(
      1,
      scene?.viewportWidth ?? widget.store.frameWidth,
    ).toDouble();
    final double vpH = math.max(
      1,
      scene?.viewportHeight ?? widget.store.frameHeight,
    ).toDouble();
    final double aspect = vpW / vpH;

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final Size viewportSize = Size(
          constraints.maxWidth,
          constraints.maxHeight,
        );
        final Size fitted = _fitSize(viewportSize, aspect);
        final Offset fittedOrigin = Offset(
          (viewportSize.width - fitted.width) / 2,
          (viewportSize.height - fitted.height) / 2,
        );
        final double cssPerWidgetX = vpW / math.max(1, fitted.width);
        final double cssPerWidgetY = vpH / math.max(1, fitted.height);
        final double pageScale = (scene?.pageScale ?? 1.0).clamp(0.1, 10.0);
        final double layoutPerWidgetX = cssPerWidgetX / pageScale;
        final double layoutPerWidgetY = cssPerWidgetY / pageScale;

        Offset screenToViewportCss(Offset viewportLocal) {
          final Offset unzoomed =
              (viewportLocal - _controller.zoomOffset) / _controller.zoomScale;
          final Offset inImage = unzoomed - fittedOrigin;
          final double px = (inImage.dx / math.max(1, fitted.width)) * vpW;
          final double py = (inImage.dy / math.max(1, fitted.height)) * vpH;
          return Offset(px.clamp(0, vpW), py.clamp(0, vpH));
        }

        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            Listener(
              onPointerDown: (PointerDownEvent event) {
                if (widget.offline) return;
                _gestureKind = event.kind;
                widget.onPointerFocus();
              },
              onPointerSignal: (PointerSignalEvent signal) {
                if (widget.offline || signal is! PointerScrollEvent) return;
                final Offset pos = screenToViewportCss(signal.localPosition);
                final double scrollDx =
                    signal.scrollDelta.dx * layoutPerWidgetX;
                final double scrollDy =
                    signal.scrollDelta.dy * layoutPerWidgetY;
                if (_isPassThrough(pos) ||
                    _shouldPassThroughNestedScroll(pos, scrollDx, scrollDy) ||
                    (_controller.maxScrollX <= 0 &&
                        _controller.maxScrollY <= 0)) {
                  _controller.cancelDrag(clearGrace: true);
                  widget.onPassThroughWheel(
                    pagePos: pos,
                    deltaX: signal.scrollDelta.dx,
                    deltaY: signal.scrollDelta.dy,
                  );
                  return;
                }
                _controller.applyScrollDelta(scrollDx, scrollDy);
              },
              onPointerPanZoomStart: (PointerPanZoomStartEvent event) {
                _trackpadStartScale = _controller.zoomScale;
                _trackpadStartOffset = _controller.zoomOffset;
                _trackpadStartFocal = event.localPosition;
                _trackpadPinching = false;
              },
              onPointerPanZoomUpdate: (PointerPanZoomUpdateEvent event) {
                if (widget.offline) return;
                final bool isPinch =
                    _trackpadPinching || (event.scale - 1.0).abs() > 0.01;
                if (isPinch) {
                  _trackpadPinching = true;
                  final double nextScale =
                      (_trackpadStartScale * event.scale).clamp(1.0, 4.0);
                  final Offset contentFocal =
                      (_trackpadStartFocal - _trackpadStartOffset) /
                      _trackpadStartScale;
                  final Offset rawOffset =
                      event.localPosition - contentFocal * nextScale;
                  _controller.setZoom(
                    nextScale,
                    _clampZoomOffset(
                      rawOffset,
                      nextScale,
                      viewportSize,
                      fitted,
                      fittedOrigin,
                    ),
                  );
                  return;
                }
                if (_controller.zoomScale > 1.02) {
                  _controller.setZoom(
                    _controller.zoomScale,
                    _clampZoomOffset(
                      _controller.zoomOffset + event.localPanDelta,
                      _controller.zoomScale,
                      viewportSize,
                      fitted,
                      fittedOrigin,
                    ),
                  );
                  return;
                }
                final Offset delta = event.localPanDelta;
                if (delta == Offset.zero) return;
                final Offset pos = screenToViewportCss(event.localPosition);
                final double scrollDx = -delta.dx * layoutPerWidgetX;
                final double scrollDy = -delta.dy * layoutPerWidgetY;
                if (_isPassThrough(pos) ||
                    _shouldPassThroughNestedScroll(pos, scrollDx, scrollDy) ||
                    (_controller.maxScrollX <= 0 &&
                        _controller.maxScrollY <= 0)) {
                  _controller.cancelDrag(clearGrace: true);
                  widget.onPassThroughWheel(
                    pagePos: pos,
                    deltaX: -delta.dx,
                    deltaY: -delta.dy,
                  );
                  return;
                }
                _controller.applyScrollDelta(scrollDx, scrollDy);
              },
              onPointerPanZoomEnd: (_) {
                _trackpadPinching = false;
                if (_controller.zoomScale <= 1.03) {
                  _controller.resetZoom();
                }
              },
              child: GestureDetector(
                key: const Key('browser-viewport-gesture'),
                behavior: HitTestBehavior.opaque,
                onTapUp: (TapUpDetails details) {
                  if (widget.offline) return;
                  widget.onPointerFocus();
                  widget.onTapPage(screenToViewportCss(details.localPosition));
                },
                onSecondaryTapUp: (TapUpDetails details) {
                  if (widget.offline) return;
                  widget.onSecondaryTapPage(
                    screenToViewportCss(details.localPosition),
                  );
                },
                onLongPressStart: (LongPressStartDetails details) {
                  if (widget.offline) return;
                  widget.onLongPressPage(
                    screenToViewportCss(details.localPosition),
                  );
                },
                onScaleStart: (ScaleStartDetails details) {
                  if (widget.offline) return;
                  if (_gestureKind == PointerDeviceKind.trackpad) return;
                  if (_gestureKind == PointerDeviceKind.mouse &&
                      _controller.zoomScale <= 1.02) {
                    _mouseDragging = true;
                    _lastMouseDragPagePos = screenToViewportCss(
                      details.localFocalPoint,
                    );
                    widget.onPassThroughPointer(
                      kind: 'down',
                      pagePos: _lastMouseDragPagePos,
                    );
                    return;
                  }
                  _gestureStartScale = _controller.zoomScale;
                  _gestureStartOffset = _controller.zoomOffset;
                  _gestureStartFocal = details.localFocalPoint;
                  _gestureWasPinch = details.pointerCount >= 2;
                  _gestureUsedPassThroughWheel = false;
                  final Offset pos = screenToViewportCss(
                    details.localFocalPoint,
                  );
                  _gesturePassThrough =
                      !_gestureWasPinch &&
                      _controller.zoomScale <= 1.02 &&
                      _isPassThrough(pos);
                  if (_gesturePassThrough) {
                    widget.onPassThroughPointer(kind: 'down', pagePos: pos);
                  } else if (!_gestureWasPinch &&
                      _controller.zoomScale <= 1.02) {
                    _controller.beginDrag();
                  }
                },
                onScaleUpdate: (ScaleUpdateDetails details) {
                  if (widget.offline) return;
                  if (_gestureKind == PointerDeviceKind.trackpad) return;
                  if (_mouseDragging) {
                    _lastMouseDragPagePos = screenToViewportCss(
                      details.localFocalPoint,
                    );
                    widget.onPassThroughPointer(
                      kind: 'move',
                      pagePos: _lastMouseDragPagePos,
                    );
                    return;
                  }
                  final bool isPinch =
                      details.pointerCount >= 2 ||
                      (details.scale - 1.0).abs() > 0.01;
                  if (isPinch) {
                    if (!_gestureWasPinch) {
                      _controller.cancelDrag();
                      _gestureStartScale = _controller.zoomScale;
                      _gestureStartOffset = _controller.zoomOffset;
                      _gestureStartFocal = details.localFocalPoint;
                    }
                    _gestureWasPinch = true;
                    _gesturePassThrough = false;
                    final double nextScale =
                        (_gestureStartScale * details.scale).clamp(1.0, 4.0);
                    final Offset contentFocal =
                        (_gestureStartFocal - _gestureStartOffset) /
                        _gestureStartScale;
                    final Offset rawOffset =
                        details.localFocalPoint - contentFocal * nextScale;
                    _controller.setZoom(
                      nextScale,
                      _clampZoomOffset(
                        rawOffset,
                        nextScale,
                        viewportSize,
                        fitted,
                        fittedOrigin,
                      ),
                    );
                    return;
                  }

                  if (_gesturePassThrough) {
                    widget.onPassThroughPointer(
                      kind: 'move',
                      pagePos: screenToViewportCss(details.localFocalPoint),
                    );
                    return;
                  }

                  if (_controller.zoomScale > 1.02) {
                    if (_gestureWasPinch) {
                      _gestureWasPinch = false;
                      _gestureStartOffset = _controller.zoomOffset;
                      _gestureStartFocal = details.localFocalPoint;
                      return;
                    }
                    final Offset rawNext =
                        _controller.zoomOffset + details.focalPointDelta;
                    final Offset clamped = _clampZoomOffset(
                      rawNext,
                      _controller.zoomScale,
                      viewportSize,
                      fitted,
                      fittedOrigin,
                    );
                    _controller.setZoom(_controller.zoomScale, clamped);
                    // When panning hits the top/bottom edge of the zoomed page,
                    // forward the leftover vertical delta to document scroll so
                    // you can keep reading down a page while zoomed in.
                    final double leftoverDy = rawNext.dy - clamped.dy;
                    if (leftoverDy.abs() > 0.25) {
                      _controller.applyScrollDelta(
                        0,
                        (-leftoverDy / _controller.zoomScale) *
                            layoutPerWidgetY,
                      );
                    }
                    return;
                  }

                  if (!_gestureWasPinch) {
                    final Offset delta = details.focalPointDelta;
                    if (delta == Offset.zero) return;
                    final Offset pos = screenToViewportCss(
                      details.localFocalPoint,
                    );
                    final double scrollDx = -delta.dx * layoutPerWidgetX;
                    final double scrollDy = -delta.dy * layoutPerWidgetY;
                    if (_shouldPassThroughNestedScroll(
                      pos,
                      scrollDx,
                      scrollDy,
                    )) {
                      _gestureUsedPassThroughWheel = true;
                      _controller.cancelDrag(clearGrace: true);
                      widget.onPassThroughWheel(
                        pagePos: pos,
                        deltaX: scrollDx,
                        deltaY: scrollDy,
                      );
                      return;
                    }
                    _controller.applyScrollDelta(scrollDx, scrollDy);
                  }
                },
                onScaleEnd: (ScaleEndDetails details) {
                  final bool wasTrackpad =
                      _gestureKind == PointerDeviceKind.trackpad;
                  _gestureKind = null;
                  if (wasTrackpad) return;
                  if (_mouseDragging) {
                    _mouseDragging = false;
                    widget.onPassThroughPointer(
                      kind: 'up',
                      pagePos: _lastMouseDragPagePos,
                    );
                    return;
                  }
                  if (_gesturePassThrough) {
                    _gesturePassThrough = false;
                    widget.onPassThroughPointer(
                      kind: 'up',
                      pagePos: screenToViewportCss(_gestureStartFocal),
                    );
                    return;
                  }
                  final bool wasPinch = _gestureWasPinch;
                  final bool usedPassThroughWheel =
                      _gestureUsedPassThroughWheel;
                  _gestureWasPinch = false;
                  _gestureUsedPassThroughWheel = false;
                  if (wasPinch) {
                    if (_controller.zoomScale <= 1.03) {
                      _controller.resetZoom();
                    }
                    return;
                  }
                  if (usedPassThroughWheel) {
                    return;
                  }
                  if (_controller.zoomScale > 1.02) return;
                  final Offset pxPerSec = details.velocity.pixelsPerSecond;
                  _controller.endDrag(
                    velocityX: -pxPerSec.dx * layoutPerWidgetX,
                    velocityY: -pxPerSec.dy * layoutPerWidgetY,
                  );
                },
                child: ListenableBuilder(
                  listenable: _controller,
                  builder: (BuildContext context, Widget? child) {
                    final Matrix4 transform = Matrix4.identity()
                      ..translateByDouble(
                        _controller.zoomOffset.dx,
                        _controller.zoomOffset.dy,
                        0,
                        1,
                      )
                      ..scaleByDouble(
                        _controller.zoomScale,
                        _controller.zoomScale,
                        1,
                        1,
                      );
                    return ClipRect(
                      child: Transform(transform: transform, child: child),
                    );
                  },
                  child: Center(
                    child: SizedBox(
                      width: fitted.width,
                      height: fitted.height,
                      child: RepaintBoundary(
                        child: Stack(
                          fit: StackFit.expand,
                          children: <Widget>[
                            CustomPaint(
                              key: const Key('browser-compositor-canvas'),
                              painter: BrowserCompositorPainter(
                                store: widget.store,
                                controller: _controller,
                                underlayQuads: _underlayQuads,
                              ),
                            ),
                            if (widget.overlay != null) widget.overlay!,
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            ListenableBuilder(
              listenable: _controller,
              builder: (BuildContext context, Widget? _) {
                if (_controller.zoomScale <= 1.03) {
                  return const SizedBox.shrink();
                }
                return Positioned(
                  right: 12,
                  bottom: 12,
                  child: FilledButton.tonal(
                    key: const Key('browser-reset-zoom'),
                    onPressed: _controller.resetZoom,
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                    ),
                    child: Text(
                      '${_controller.zoomScale.toStringAsFixed(1)}× · Reset',
                    ),
                  ),
                );
              },
            ),
          ],
        );
      },
    );
  }

  static Size _fitSize(Size bounds, double aspect) {
    if (bounds.width <= 0 || bounds.height <= 0) return Size.zero;
    final double boundsAspect = bounds.width / bounds.height;
    if (boundsAspect > aspect) {
      return Size(bounds.height * aspect, bounds.height);
    }
    return Size(bounds.width, bounds.width / aspect);
  }
}

class BrowserCompositorCachedQuad {
  const BrowserCompositorCachedQuad({
    required this.tileId,
    required this.docX,
    required this.docY,
    required this.width,
    required this.height,
    this.srcX,
    this.srcY,
    this.srcW,
    this.srcH,
    this.opacity = 1.0,
  });

  final String tileId;
  final double docX;
  final double docY;
  final double width;
  final double height;
  final double? srcX;
  final double? srcY;
  final double? srcW;
  final double? srcH;
  final double opacity;
}

/// Paints a [BrowserSceneCommit] directly onto Impeller's [Canvas] using
/// cached GPU [ui.Image] tiles, exact source sub-rects, clip rects, a
/// document-space tile underlay (for instant back-scroll / fling continuity),
/// and 120fps delta-predicted local scroll offsets.
class BrowserCompositorPainter extends CustomPainter {
  BrowserCompositorPainter({
    required this.store,
    required this.controller,
    required this.underlayQuads,
  }) : super(repaint: Listenable.merge(<Listenable>[store, controller]));

  final BrowserStore store;
  final BrowserCompositorController controller;
  final LinkedHashMap<String, BrowserCompositorCachedQuad> underlayQuads;

  final Paint _bgPaint = Paint()..style = PaintingStyle.fill;
  final Paint _solidPaint = Paint()..style = PaintingStyle.fill;
  final Paint _tilePaint = Paint()..filterQuality = FilterQuality.medium;

  @override
  void paint(Canvas canvas, Size size) {
    final BrowserSceneCommit? scene = store.currentScene;
    if (scene == null || size.width <= 0 || size.height <= 0) return;

    final double vpW = math.max(1, scene.viewportWidth).toDouble();
    final double vpH = math.max(1, scene.viewportHeight).toDouble();
    final double scaleX = size.width / vpW;
    final double scaleY = size.height / vpH;
    final BrowserScrollNode? root = scene.rootScrollNode;
    final double pageScale = scene.pageScale.clamp(0.1, 10.0);
    // Chromium viz quads are already positioned in visual DIPs at
    // `root.scrollX/scrollY` (which are in layout CSS px). Scale the scroll
    // delta by `pageScale` so shrunk desktop pages (pageScale < 1) track the
    // finger 1:1 on screen.
    final double deltaX = (controller.scrollX - (root?.scrollX ?? 0)) * pageScale;
    final double deltaY = (controller.scrollY - (root?.scrollY ?? 0)) * pageScale;

    canvas.save();
    canvas.clipRect(Offset.zero & size);

    _bgPaint.color = Color(scene.backgroundColor);
    canvas.drawRect(Offset.zero & size, _bgPaint);

    int drawnTiles = 0;

    // 1. Document-space tile underlay: ONLY paint into the exposed scroll gap
    //    outside the shifted current viewport so cached tiles fill 120fps
    //    scroll/fling edges without ever bleeding through translucent layers
    //    or navigated pages.
    if (underlayQuads.isNotEmpty &&
        (deltaX.abs() > 1.5 || deltaY.abs() > 1.5)) {
      final double scrollX = controller.scrollX * pageScale;
      final double scrollY = controller.scrollY * pageScale;
      canvas.save();
      canvas.clipRect(
        Rect.fromLTWH(
          -deltaX * scaleX,
          -deltaY * scaleY,
          size.width,
          size.height,
        ),
        clipOp: ui.ClipOp.difference,
      );
      for (final BrowserCompositorCachedQuad cached in underlayQuads.values) {
        final double ux = cached.docX - scrollX;
        final double uy = cached.docY - scrollY;
        if (ux + cached.width <= 0 ||
            uy + cached.height <= 0 ||
            ux >= vpW ||
            uy >= vpH) {
          continue;
        }
        final ui.Image? tile = store.tileImage(cached.tileId);
        if (tile == null) continue;
        final double tw = tile.width.toDouble();
        final double th = tile.height.toDouble();
        final Rect src =
            (cached.srcX != null &&
                cached.srcY != null &&
                cached.srcW != null &&
                cached.srcH != null &&
                cached.srcW! > 0 &&
                cached.srcH! > 0)
            ? Rect.fromLTWH(
                cached.srcX!.clamp(0, tw),
                cached.srcY!.clamp(0, th),
                cached.srcW!.clamp(0, tw),
                cached.srcH!.clamp(0, th),
              )
            : Rect.fromLTWH(0, 0, tw, th);
        final Rect dst = Rect.fromLTWH(
          ux * scaleX,
          uy * scaleY,
          cached.width * scaleX,
          cached.height * scaleY,
        );
        _tilePaint.color = cached.opacity < 0.999
            ? Color.fromRGBO(255, 255, 255, cached.opacity)
            : const Color(0xFFFFFFFF);
        canvas.drawImageRect(tile, src, dst, _tilePaint);
        drawnTiles++;
      }
      canvas.restore();
    }

    // 2. Current authoritative Chromium viz scene quads on top.
    for (final BrowserSceneQuad quad in scene.quads) {
      final double dx = quad.scrollNodeId >= 0 ? quad.x - deltaX : quad.x;
      final double dy = quad.scrollNodeId >= 0 ? quad.y - deltaY : quad.y;
      if (dx + quad.width <= 0 ||
          dy + quad.height <= 0 ||
          dx >= vpW ||
          dy >= vpH) {
        continue;
      }

      final Rect dst = Rect.fromLTWH(
        dx * scaleX,
        dy * scaleY,
        quad.width * scaleX,
        quad.height * scaleY,
      );

      final bool hasClip =
          quad.clipX != null &&
          quad.clipY != null &&
          quad.clipW != null &&
          quad.clipH != null;
      if (hasClip) {
        final double cx = quad.scrollNodeId >= 0
            ? quad.clipX! - deltaX
            : quad.clipX!;
        final double cy = quad.scrollNodeId >= 0
            ? quad.clipY! - deltaY
            : quad.clipY!;
        canvas.save();
        canvas.clipRect(
          Rect.fromLTWH(
            cx * scaleX,
            cy * scaleY,
            quad.clipW! * scaleX,
            quad.clipH! * scaleY,
          ),
        );
      }

      final double opacity = (quad.opacity ?? 1.0).clamp(0.0, 1.0);
      if (quad.kind == 'solid') {
        final int? argb = quad.color;
        if (argb != null) {
          final Color base = Color(argb);
          _solidPaint.color = opacity < 0.999
              ? base.withValues(alpha: base.a * opacity)
              : base;
          canvas.drawRect(dst, _solidPaint);
        }
      } else {
        final String? tileId = quad.tileId;
        final ui.Image? tile = tileId == null ? null : store.tileImage(tileId);
        if (tile != null) {
          final double tw = tile.width.toDouble();
          final double th = tile.height.toDouble();
          final Rect src =
              (quad.srcX != null &&
                  quad.srcY != null &&
                  quad.srcW != null &&
                  quad.srcH != null &&
                  quad.srcW! > 0 &&
                  quad.srcH! > 0)
              ? Rect.fromLTWH(
                  quad.srcX!.clamp(0, tw),
                  quad.srcY!.clamp(0, th),
                  quad.srcW!.clamp(0, tw),
                  quad.srcH!.clamp(0, th),
                )
              : Rect.fromLTWH(0, 0, tw, th);
          _tilePaint.color = opacity < 0.999
              ? Color.fromRGBO(255, 255, 255, opacity)
              : const Color(0xFFFFFFFF);
          canvas.drawImageRect(tile, src, dst, _tilePaint);
          drawnTiles++;
        }
      }

      if (hasClip) {
        canvas.restore();
      }
    }

    if (drawnTiles == 0) {
      final ui.Image? fallback = store.currentImage;
      if (fallback != null) {
        _tilePaint.color = const Color(0xFFFFFFFF);
        canvas.drawImageRect(
          fallback,
          Rect.fromLTWH(
            0,
            0,
            fallback.width.toDouble(),
            fallback.height.toDouble(),
          ),
          Offset.zero & size,
          _tilePaint,
        );
      }
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(BrowserCompositorPainter oldDelegate) =>
      oldDelegate.store != store || oldDelegate.controller != controller;
}
