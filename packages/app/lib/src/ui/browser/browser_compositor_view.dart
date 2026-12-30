import 'dart:async';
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
  double _zoomScale = 1.0;
  Offset _zoomOffset = Offset.zero;
  double _lastSyncedScale = 1.0;

  bool _dragging = false;
  bool _reduceMotion = false;
  bool _offline = false;

  Ticker? _flingTicker;
  Simulation? _flingSimX;
  Simulation? _flingSimY;
  double _flingElapsedSeconds = 0;
  Timer? _syncTimer;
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

  /// Reconciles local bounds and (when idle) server-committed scroll offset
  /// with an incoming [BrowserSceneCommit].
  void syncScene(BrowserSceneCommit scene) {
    final BrowserScrollNode? root = scene.rootScrollNode;
    if (root == null) return;
    _maxScrollX = math.max(0, root.maxScrollX);
    _maxScrollY = math.max(0, root.maxScrollY);

    double nextX = _scrollX;
    double nextY = _scrollY;
    if (!isInteracting) {
      nextX = root.scrollX;
      nextY = root.scrollY;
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
    _lastSyncedScale = 1.0;
    notifyListeners();
  }

  void resetZoom() {
    if (_zoomScale == 1.0 && _zoomOffset == Offset.zero) return;
    _zoomScale = 1.0;
    _zoomOffset = Offset.zero;
    notifyListeners();
    if (_lastSyncedScale != 1.0 && !_offline) {
      _lastSyncedScale = 1.0;
      onScrollSync(
        scrollNodeId: 0,
        scrollX: _scrollX,
        scrollY: _scrollY,
        velocityX: 0,
        velocityY: 0,
        phase: 'end',
        pageScale: 1.0,
      );
    }
  }

  void setZoom(double scale, Offset offset) {
    if (scale == _zoomScale && offset == _zoomOffset) return;
    _zoomScale = scale;
    _zoomOffset = offset;
    notifyListeners();
  }

  void commitSettledZoom() {
    if (_offline) return;
    final double quantized = (_zoomScale <= 1.03)
        ? 1.0
        : double.parse(_zoomScale.clamp(1.0, 3.0).toStringAsFixed(2));
    if ((quantized - _lastSyncedScale).abs() >= 0.08) {
      _lastSyncedScale = quantized;
      onScrollSync(
        scrollNodeId: 0,
        scrollX: _scrollX,
        scrollY: _scrollY,
        velocityX: 0,
        velocityY: 0,
        phase: 'end',
        pageScale: quantized,
      );
    }
  }

  void beginDrag() {
    _stopFling(sendEnd: false);
    _dragging = true;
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
    _flingTicker ??= _vsync.createTicker(_onFlingTick);
    if (!_flingTicker!.isActive) {
      _flingTicker!.start();
    }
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
      notifyListeners();
      _scheduleSync();
    }

    if (!active) {
      _stopFling(sendEnd: true);
    }
  }

  void _stopFling({required bool sendEnd}) {
    _flingTicker?.stop();
    _flingSimX = null;
    _flingSimY = null;
    if (sendEnd && !_offline) {
      _flushSync(phase: 'end');
    }
  }

  void _scheduleSync() {
    if (_syncTimer != null) return;
    _syncTimer = Timer(const Duration(milliseconds: 32), () {
      _syncTimer = null;
      _flushSync(phase: 'update');
    });
  }

  void _flushSync({required String phase}) {
    _syncTimer?.cancel();
    _syncTimer = null;
    if (_disposed || _offline) return;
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
  double _gestureStartScale = 1.0;
  Offset _gestureStartOffset = Offset.zero;
  Offset _gestureStartFocal = Offset.zero;
  bool _gestureWasPinch = false;
  bool _gesturePassThrough = false;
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
    final BrowserSceneCommit? initial = widget.store.currentScene;
    if (initial != null) {
      _controller.syncScene(initial);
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
    if (_lastTargetId != widget.store.activeTargetId) {
      _lastTargetId = widget.store.activeTargetId;
      _controller.reset();
    }
    final BrowserSceneCommit? scene = widget.store.currentScene;
    if (scene != null) {
      _controller.syncScene(scene);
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

  bool _isInsideNestedScroller(Offset viewportCssPos) {
    final BrowserSceneCommit? scene = widget.store.currentScene;
    if (scene == null) return false;
    for (final BrowserScrollNode node in scene.scrollNodes) {
      if (node.id == 0) continue;
      if (node.maxScrollX <= 0 && node.maxScrollY <= 0) continue;
      if (viewportCssPos.dx >= node.x &&
          viewportCssPos.dx <= node.x + node.width &&
          viewportCssPos.dy >= node.y &&
          viewportCssPos.dy <= node.y + node.height) {
        return true;
      }
    }
    return false;
  }

  Offset _clampZoomOffset(Offset raw, double scale, Size viewportSize) {
    if (scale <= 1.0) return Offset.zero;
    final double minX = viewportSize.width * (1 - scale);
    final double minY = viewportSize.height * (1 - scale);
    return Offset(raw.dx.clamp(minX, 0.0), raw.dy.clamp(minY, 0.0));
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
                if (_isPassThrough(pos) ||
                    _isInsideNestedScroller(pos) ||
                    (_controller.maxScrollX <= 0 &&
                        _controller.maxScrollY <= 0)) {
                  widget.onPassThroughWheel(
                    pagePos: pos,
                    deltaX: signal.scrollDelta.dx,
                    deltaY: signal.scrollDelta.dy,
                  );
                  return;
                }
                _controller.applyScrollDelta(
                  signal.scrollDelta.dx * cssPerWidgetX,
                  signal.scrollDelta.dy * cssPerWidgetY,
                );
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
                    _clampZoomOffset(rawOffset, nextScale, viewportSize),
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
                    ),
                  );
                  return;
                }
                final Offset delta = event.localPanDelta;
                if (delta == Offset.zero) return;
                final Offset pos = screenToViewportCss(event.localPosition);
                if (_isPassThrough(pos) ||
                    _isInsideNestedScroller(pos) ||
                    (_controller.maxScrollX <= 0 &&
                        _controller.maxScrollY <= 0)) {
                  widget.onPassThroughWheel(
                    pagePos: pos,
                    deltaX: -delta.dx,
                    deltaY: -delta.dy,
                  );
                  return;
                }
                _controller.applyScrollDelta(
                  -delta.dx * cssPerWidgetX,
                  -delta.dy * cssPerWidgetY,
                );
              },
              onPointerPanZoomEnd: (_) {
                _trackpadPinching = false;
                if (_controller.zoomScale <= 1.03) {
                  _controller.resetZoom();
                } else {
                  _controller.commitSettledZoom();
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
                      _clampZoomOffset(rawOffset, nextScale, viewportSize),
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
                    _controller.setZoom(
                      _controller.zoomScale,
                      _clampZoomOffset(
                        _controller.zoomOffset + details.focalPointDelta,
                        _controller.zoomScale,
                        viewportSize,
                      ),
                    );
                    return;
                  }

                  if (!_gestureWasPinch) {
                    final Offset delta = details.focalPointDelta;
                    if (delta == Offset.zero) return;
                    final Offset pos = screenToViewportCss(
                      details.localFocalPoint,
                    );
                    if (_isInsideNestedScroller(pos)) {
                      widget.onPassThroughWheel(
                        pagePos: pos,
                        deltaX: -delta.dx * cssPerWidgetX,
                        deltaY: -delta.dy * cssPerWidgetY,
                      );
                      return;
                    }
                    _controller.applyScrollDelta(
                      -delta.dx * cssPerWidgetX,
                      -delta.dy * cssPerWidgetY,
                    );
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
                  _gestureWasPinch = false;
                  if (wasPinch) {
                    if (_controller.zoomScale <= 1.03) {
                      _controller.resetZoom();
                    } else {
                      _controller.commitSettledZoom();
                    }
                    return;
                  }
                  if (_controller.zoomScale > 1.02) return;
                  final Offset pxPerSec = details.velocity.pixelsPerSecond;
                  _controller.endDrag(
                    velocityX: -pxPerSec.dx * cssPerWidgetX,
                    velocityY: -pxPerSec.dy * cssPerWidgetY,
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

/// Paints a [BrowserSceneCommit] directly onto Impeller's [Canvas] using
/// cached GPU [ui.Image] tiles, exact source sub-rects, clip rects, and
/// 120fps delta-predicted local scroll offsets.
class BrowserCompositorPainter extends CustomPainter {
  BrowserCompositorPainter({
    required this.store,
    required this.controller,
  }) : super(repaint: Listenable.merge(<Listenable>[store, controller]));

  final BrowserStore store;
  final BrowserCompositorController controller;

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
    // Chromium viz quads are already positioned at `root.scrollX/scrollY`.
    // During a 120fps local scroll/fling, translate by the predicted delta
    // `(controller.scroll - root.scroll)` until the next viz commit catches up.
    final double deltaX = controller.scrollX - (root?.scrollX ?? 0);
    final double deltaY = controller.scrollY - (root?.scrollY ?? 0);

    canvas.save();
    canvas.clipRect(Offset.zero & size);

    _bgPaint.color = Color(scene.backgroundColor);
    canvas.drawRect(Offset.zero & size, _bgPaint);

    int drawnTiles = 0;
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
