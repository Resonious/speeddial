/// Per-tab Chrome DevTools Protocol controller: screencast streaming with
/// per-client conflated backpressure, post-motion crisp still captures,
/// viewport overrides, input dispatch, focus tracking, dialogs, and file
/// choosers.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'browser_focus_hook.dart';
import 'cdp_client.dart';

/// Callbacks receiving unicast notifications for one subscribed client.
class BrowserTabSubscriber {
  BrowserTabSubscriber({
    required this.clientId,
    required this.maxWidth,
    required this.maxHeight,
    required this.quality,
    required this.maxFps,
    this.compositorOnly = false,
    required this.onFrame,
    required this.onInputFocus,
    required this.onDialog,
    required this.onFileChooser,
    this.onSelectMenu,
    required this.onDownload,
    required this.onAgentActivity,
  });

  final String clientId;
  int maxWidth;
  int maxHeight;
  int quality;
  int maxFps;

  /// True when this client receives frames via the native `viz` compositor
  /// tile/scene pipeline and does not need CDP `Page.startScreencast`.
  final bool compositorOnly;
  final void Function(BrowserFrame frame) onFrame;
  final void Function(BrowserInputFocus focus) onInputFocus;
  final void Function(BrowserDialog dialog) onDialog;
  final void Function(BrowserFileChooser chooser) onFileChooser;
  final void Function(BrowserSelectMenu menu)? onSelectMenu;
  final void Function(BrowserDownload download) onDownload;
  final void Function(BrowserAgentActivity activity) onAgentActivity;

  BrowserFrame? pendingFrame;
  bool waitingAck = false;
  DateTime lastSentAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? paceTimer;
}

/// Manages one attached CDP page target (`flatten: true`).
class BrowserTabController {
  BrowserTabController({
    required this.targetId,
    required this.sessionId,
    required CdpClient cdp,
    required BrowserTab initialTab,
    required this.onTabChanged,
    int Function()? windowHeightInset,
    this.settleDelay = const Duration(milliseconds: 150),
    this.onLog,
  }) : _cdp = cdp, // ignore: prefer_initializing_formals
       _tab = initialTab,
       _windowHeightInset = windowHeightInset ?? _zeroInset;

  static int _zeroInset() => 0;

  final String targetId;
  final String sessionId;
  final CdpClient _cdp;
  final void Function(BrowserTab tab) onTabChanged;
  final int Function() _windowHeightInset;
  final Duration settleDelay;
  final void Function(String message)? onLog;

  final Map<String, BrowserTabSubscriber> _subscribers =
      <String, BrowserTabSubscriber>{};
  BrowserTab _tab;
  BrowserFrame? _latestFrame;
  BrowserInputFocus? _lastFocus;
  BrowserDialog? _activeDialog;
  int _nextFrameId = 1;
  bool _screencastActive = false;
  int _screencastQuality = 70;
  int _screencastMaxWidth = kBrowserDefaultDesktopWidth;
  int _screencastMaxHeight = kBrowserDefaultDesktopHeight;
  Timer? _settleTimer;
  Timer? _agentActiveTimer;
  Future<BrowserFrame?>? _inFlightCapture;
  bool _resyncingWindow = false;
  DateTime _lastWindowResyncAt = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void> _inputQueue = Future<void>.value();
  bool _scrollSyncInFlight = false;
  ({int scrollNodeId, double scrollX, double scrollY, double? pageScale})?
  _pendingScrollSync;
  bool _disposed = false;

  BrowserTab get tab => _tab;
  BrowserFrame? get latestFrame => _latestFrame;
  bool get hasSubscribers => _subscribers.isNotEmpty;
  List<BrowserTabSubscriber> get subscribers =>
      _subscribers.values.toList(growable: false);
  bool get _hasFrameSubscribers =>
      _subscribers.values.any((BrowserTabSubscriber s) => !s.compositorOnly);

  /// Enables required CDP domains, installs the focus preload hook, and applies
  /// the initial desktop viewport.
  Future<void> initialize() async {
    await _cdpCallSafe('Page.enable');
    await _cdpCallSafe('Runtime.enable');
    await _cdpCallSafe('DOM.enable');
    await _cdpCallSafe('Page.setInterceptFileChooserDialog', <String, Object?>{
      'enabled': true,
    });
    // Suppress unreachable native Chrome Views WebAuthn / Security Key modal
    // dialogs that dim and freeze the tab over CDP. Attaching an empty,
    // unverified CTAP2 USB virtual authenticator makes `navigator.credentials`
    // reject cleanly with `NotAllowedError` (~1ms, native code intact) so 2FA
    // flows like Google Sign-In immediately allow "Try another way" (Google
    // Prompt / Authenticator / SMS) instead of trapping the remote viewer.
    await _cdpCallSafe('WebAuthn.enable', const <String, Object?>{
      'enableUI': false,
    });
    await _cdpCallSafe(
      'WebAuthn.addVirtualAuthenticator',
      const <String, Object?>{
        'options': <String, Object?>{
          'protocol': 'ctap2',
          'transport': 'usb',
          'hasResidentKey': false,
          'hasUserVerification': true,
          'isUserVerified': false,
          'automaticPresenceSimulation': true,
        },
      },
    );
    await _cdpCallSafe('Runtime.addBinding', <String, Object?>{
      'name': kBrowserFocusBindingName,
    });
    await _cdpCallSafe('Runtime.addBinding', <String, Object?>{
      'name': kBrowserSelectBindingName,
    });
    await _cdpCallSafe(
      'Page.addScriptToEvaluateOnNewDocument',
      <String, Object?>{'source': kBrowserFocusHookScript},
    );
    await _cdpCallSafe('Runtime.evaluate', <String, Object?>{
      'expression': kBrowserFocusHookScript,
      'silent': true,
    });
    // Do not resize the shared Chromium window when attaching a background tab,
    // or opening another tab would clobber an active mobile viewer's window.
    await _applyViewport(
      _tab.viewportMode,
      _tab.width,
      _tab.height,
      _tab.deviceScaleFactor,
      syncWindowBounds: false,
    );
    await _refreshNavigationHistory();
  }

  /// Updates cached URL/title from browser-level `Target.targetInfoChanged`.
  void updateTargetInfo({String? url, String? title}) {
    final String nextUrl = url ?? _tab.url;
    final String nextTitle = title ?? _tab.title;
    if (nextUrl == _tab.url && nextTitle == _tab.title) return;
    _tab = _tab.copyWith(url: nextUrl, title: nextTitle);
    onTabChanged(_tab);
  }

  /// Records observed agent CDP activity and forwards it to subscribers.
  void notifyAgentActivity(BrowserAgentActivity activity) {
    if (_disposed) return;
    if (!_tab.agentActive) {
      _tab = _tab.copyWith(agentActive: true);
      onTabChanged(_tab);
    }
    _agentActiveTimer?.cancel();
    _agentActiveTimer = Timer(const Duration(seconds: 4), () {
      if (_disposed) return;
      if (_tab.agentActive) {
        _tab = _tab.copyWith(agentActive: false);
        onTabChanged(_tab);
      }
    });
    for (final BrowserTabSubscriber sub in _subscribers.values) {
      sub.onAgentActivity(activity);
    }
  }

  /// Forwards a download event associated with this tab to subscribed clients.
  void notifyDownload(BrowserDownload download) {
    if (_disposed) return;
    for (final BrowserTabSubscriber sub in _subscribers.values) {
      sub.onDownload(download);
    }
  }

  /// Handles one CDP event belonging to this tab's flattened [sessionId].
  void handleCdpEvent(CdpEvent event) {
    if (_disposed) return;
    switch (event.method) {
      case 'Page.screencastFrame':
        _handleScreencastFrame(event.params);
      case 'Page.frameStartedLoading':
        if (!_tab.loading) {
          _tab = _tab.copyWith(loading: true);
          onTabChanged(_tab);
        }
      case 'Page.frameStoppedLoading':
      case 'Page.loadEventFired':
        if (_tab.loading) {
          _tab = _tab.copyWith(loading: false);
          onTabChanged(_tab);
        }
        unawaited(_refreshNavigationHistory());
        _scheduleCrispSettle();
      case 'Page.frameNavigated':
        final Object? frame = event.params['frame'];
        if (frame is Map && frame['parentId'] == null) {
          final String? url = frame['url'] as String?;
          if (url != null && url != _tab.url) {
            _latestFrame = null;
            _tab = _tab.copyWith(url: url);
            onTabChanged(_tab);
          }
          unawaited(_refreshNavigationHistory());
        }
      case 'Page.navigatedWithinDocument':
        final String? url = event.params['url'] as String?;
        if (url != null && url != _tab.url) {
          _tab = _tab.copyWith(url: url);
          onTabChanged(_tab);
        }
        unawaited(_refreshNavigationHistory());
      case 'Runtime.bindingCalled':
        final Object? name = event.params['name'];
        if (name == kBrowserFocusBindingName) {
          _handleFocusBinding(event.params['payload'] as String?);
        } else if (name == kBrowserSelectBindingName) {
          _handleSelectBinding(event.params['payload'] as String?);
        }
      case 'Page.javascriptDialogOpening':
        final BrowserDialog dialog = BrowserDialog(
          targetId: targetId,
          type: (event.params['type'] as String?) ?? 'alert',
          message: (event.params['message'] as String?) ?? '',
          defaultPrompt: event.params['defaultPrompt'] as String?,
        );
        _activeDialog = dialog;
        for (final BrowserTabSubscriber sub in _subscribers.values) {
          sub.onDialog(dialog);
        }
      case 'Page.javascriptDialogClosed':
        _activeDialog = null;
      case 'Page.fileChooserOpened':
        final int? nodeId = (event.params['backendNodeId'] as num?)?.toInt();
        if (nodeId != null) {
          final BrowserFileChooser chooser = BrowserFileChooser(
            targetId: targetId,
            backendNodeId: nodeId,
            multiple: event.params['mode'] == 'selectMultiple',
          );
          for (final BrowserTabSubscriber sub in _subscribers.values) {
            sub.onFileChooser(chooser);
          }
        }
    }
  }

  /// Subscribes a client to frames and interactive events for this tab.
  Future<BrowserFrame?> subscribe(BrowserTabSubscriber subscriber) async {
    if (_disposed) return null;
    final BrowserTabSubscriber? existing = _subscribers.remove(
      subscriber.clientId,
    );
    existing?.paceTimer?.cancel();
    _subscribers[subscriber.clientId] = subscriber;

    // Sync Chromium's window bounds to this tab's viewport before starting the
    // screencast so multi-tab switches or reopening an already-mobile tab never
    // stream a mismatched 1280x800 backing surface.
    await syncWindowBounds();
    await _syncScreencast();

    // Deliver current focus/dialog state if already active.
    final BrowserInputFocus? focus = _lastFocus;
    if (focus != null && focus.focused) {
      subscriber.onInputFocus(focus);
    }
    final BrowserDialog? dialog = _activeDialog;
    if (dialog != null) {
      subscriber.onDialog(dialog);
    }

    // Always grab a fresh still screenshot after syncing window bounds for
    // screencast subscribers so they never see a stale/blank static page.
    if (subscriber.compositorOnly) {
      return null;
    }
    final BrowserFrame? fresh = await captureStillFrame(
      crisp: true,
      excludeClientId: subscriber.clientId,
    );
    return fresh ?? _latestFrame;
  }

  /// Removes a client subscription and stops CDP screencast if no frame
  /// subscribers remain.
  Future<void> unsubscribe(String clientId) async {
    final BrowserTabSubscriber? removed = _subscribers.remove(clientId);
    removed?.paceTimer?.cancel();
    if (!_hasFrameSubscribers && _screencastActive) {
      _settleTimer?.cancel();
      _settleTimer = null;
      _screencastActive = false;
      await _cdpCallSafe('Page.stopScreencast');
    } else if (_hasFrameSubscribers) {
      await _syncScreencast();
    }
  }

  /// Applies a coalesced 1-slot latest-wins scroll/zoom update from a 120fps
  /// compositor client so Chromium's main thread never queues stale scrollTo
  /// calls while fast-scrolling.
  Future<void> syncCompositorScroll({
    required int scrollNodeId,
    required double scrollX,
    required double scrollY,
    double? pageScale,
  }) async {
    if (_disposed) return;
    _pendingScrollSync = (
      scrollNodeId: scrollNodeId,
      scrollX: scrollX,
      scrollY: scrollY,
      pageScale: pageScale,
    );
    if (_scrollSyncInFlight) return;
    _scrollSyncInFlight = true;
    try {
      while (!_disposed && _pendingScrollSync != null) {
        final ({
          int scrollNodeId,
          double scrollX,
          double scrollY,
          double? pageScale,
        })
        next = _pendingScrollSync!;
        _pendingScrollSync = null;
        if (next.scrollNodeId == 0) {
          final double sx = next.scrollX.isFinite
              ? math.max(0, next.scrollX)
              : 0;
          final double sy = next.scrollY.isFinite
              ? math.max(0, next.scrollY)
              : 0;
          final Map<String, Object?> evalRes = await _cdpCallSafeResult(
            'Runtime.evaluate',
            <String, Object?>{
              'expression':
                  '(() => {'
                  'window.scrollTo({left:${sx.toStringAsFixed(1)},top:${sy.toStringAsFixed(1)},behavior:"instant"});'
                  'const vv = window.visualViewport;'
                  'return [window.scrollX||0, window.scrollY||0, vv?vv.offsetLeft||0:0, vv?vv.offsetTop||0:0];'
                  '})()',
              'returnByValue': true,
              'silent': true,
            },
          );
          // On mobile viewports with wide non-responsive content (e.g. a 900px
          // page inside a 411px visual viewport), horizontal/vertical overflow
          // lives in Chromium's inner visualViewport rather than window.scrollX/Y.
          // Dispatch the unsatisfied delta via mouseWheel so inner visualViewport
          // pans smoothly to the exact target offset.
          final Object? resultObj = evalRes['result'];
          final Object? val = resultObj is Map ? resultObj['value'] : null;
          if (val is List && val.length >= 4) {
            final double actualX =
                ((val[0] as num?)?.toDouble() ?? 0) +
                ((val[2] as num?)?.toDouble() ?? 0);
            final double actualY =
                ((val[1] as num?)?.toDouble() ?? 0) +
                ((val[3] as num?)?.toDouble() ?? 0);
            final double remX = sx - actualX;
            final double remY = sy - actualY;
            if (remX.abs() > 1.5 || remY.abs() > 1.5) {
              await _cdpCallSafe('Input.dispatchMouseEvent', <String, Object?>{
                'type': 'mouseWheel',
                'x': (_tab.width / 2).roundToDouble(),
                'y': (_tab.height / 2).roundToDouble(),
                'deltaX': remX,
                'deltaY': remY,
              });
            }
          }
        }
        if (next.pageScale != null && next.pageScale!.isFinite) {
          await _cdpCallSafe('Emulation.setPageScaleFactor', <String, Object?>{
            'pageScaleFactor': next.pageScale!.clamp(1.0, 4.0),
          });
        }
      }
    } finally {
      _scrollSyncInFlight = false;
    }
  }

  /// Releases the next conflated frame for [clientId] and optionally updates
  /// its adaptive quality hint.
  void ackFrame(String clientId, int frameId, {int? quality}) {
    final BrowserTabSubscriber? sub = _subscribers[clientId];
    if (sub == null) return;
    sub.waitingAck = false;
    if (quality != null) {
      final int clamped = quality.clamp(25, 95);
      if ((clamped - sub.quality).abs() >= 10) {
        sub.quality = clamped;
        unawaited(_syncScreencast());
      }
    }
    _tryFlushSubscriber(sub);
  }

  /// Resizes the tab's viewport and updates touch emulation.
  Future<BrowserTab> setViewport({
    required BrowserViewportMode mode,
    int? width,
    int? height,
    double? deviceScaleFactor,
  }) async {
    final int nextWidth =
        (width ??
                (mode == BrowserViewportMode.desktop
                    ? kBrowserDefaultDesktopWidth
                    : _tab.width))
            .clamp(240, 3840);
    final int nextHeight =
        (height ??
                (mode == BrowserViewportMode.desktop
                    ? kBrowserDefaultDesktopHeight
                    : _tab.height))
            .clamp(240, 2160);
    final double nextDpr =
        (deviceScaleFactor ??
                (mode == BrowserViewportMode.mobile ? 2.0 : 1.0))
            .clamp(1.0, 3.0);

    await _applyViewport(
      mode,
      nextWidth,
      nextHeight,
      nextDpr,
      syncWindowBounds: true,
    );
    _latestFrame = null;
    _tab = _tab.copyWith(
      viewportMode: mode,
      width: nextWidth,
      height: nextHeight,
      deviceScaleFactor: nextDpr,
    );
    onTabChanged(_tab);

    if (_hasFrameSubscribers) {
      await _syncScreencast(forceRestart: true);
      unawaited(captureStillFrame(crisp: true));
    }
    return _tab;
  }

  /// Navigates by URL or history/reload action.
  Future<BrowserTab> navigate({String? url, String? action}) async {
    if (url != null && url.trim().isNotEmpty) {
      final String normalized = normalizeBrowserUrl(url);
      await _cdp.call(
        'Page.navigate',
        <String, Object?>{'url': normalized},
        sessionId,
      );
      _tab = _tab.copyWith(url: normalized, loading: true);
      onTabChanged(_tab);
    } else if (action == 'reload') {
      await _cdp.call('Page.reload', const <String, Object?>{}, sessionId);
      _tab = _tab.copyWith(loading: true);
      onTabChanged(_tab);
    } else if (action == 'stop') {
      await _cdpCallSafe('Page.stopLoading');
      _tab = _tab.copyWith(loading: false);
      onTabChanged(_tab);
    } else if (action == 'back' || action == 'forward') {
      final Map<String, Object?> history = await _cdp.call(
        'Page.getNavigationHistory',
        const <String, Object?>{},
        sessionId,
      );
      final int currentIndex =
          (history['currentIndex'] as num?)?.toInt() ?? 0;
      final List<Object?> entries =
          (history['entries'] as List<Object?>?) ?? const <Object?>[];
      final int targetIndex =
          action == 'back' ? currentIndex - 1 : currentIndex + 1;
      if (targetIndex >= 0 && targetIndex < entries.length) {
        final Map<Object?, Object?> entry =
            entries[targetIndex]! as Map<Object?, Object?>;
        final int entryId = (entry['id']! as num).toInt();
        await _cdp.call(
          'Page.navigateToHistoryEntry',
          <String, Object?>{'entryId': entryId},
          sessionId,
        );
      }
    }
    await _refreshNavigationHistory();
    _scheduleCrispSettle();
    return _tab;
  }

  /// Dispatches a pointer/mouse/wheel interaction to CDP.
  Future<void> dispatchPointer({
    required String kind,
    required double x,
    required double y,
    double deltaX = 0,
    double deltaY = 0,
    String button = 'left',
    int clickCount = 1,
    int modifiers = 0,
  }) async {
    final Stopwatch sw = Stopwatch()..start();
    if (kind != 'move' && kind != 'wheel') {
      onLog?.call(
        'pointer kind=$kind pos=(${x.toStringAsFixed(1)},${y.toStringAsFixed(1)}) mode=${_tab.viewportMode.name}',
      );
    }
    try {
      await _dispatchPointerImpl(
        kind: kind,
        x: x,
        y: y,
        deltaX: deltaX,
        deltaY: deltaY,
        button: button,
        clickCount: clickCount,
        modifiers: modifiers,
      );
      if (kind != 'move' && kind != 'wheel') {
        onLog?.call('pointer kind=$kind ok in ${sw.elapsedMilliseconds}ms');
      }
    } on Object catch (error) {
      onLog?.call(
        'pointer kind=$kind FAILED after ${sw.elapsedMilliseconds}ms: $error',
      );
      rethrow;
    }
  }

  Future<void> _dispatchPointerImpl({
    required String kind,
    required double x,
    required double y,
    double deltaX = 0,
    double deltaY = 0,
    String button = 'left',
    int clickCount = 1,
    int modifiers = 0,
  }) async {
    switch (kind) {
      case 'tap':
        if (_tab.viewportMode == BrowserViewportMode.mobile) {
          await _cdp.call('Input.dispatchTouchEvent', <String, Object?>{
            'type': 'touchStart',
            'touchPoints': <Map<String, Object?>>[
              <String, Object?>{'x': x, 'y': y, 'id': 1},
            ],
            'modifiers': modifiers,
          }, sessionId);
          await _cdp.call('Input.dispatchTouchEvent', <String, Object?>{
            'type': 'touchEnd',
            'touchPoints': const <Map<String, Object?>>[],
            'modifiers': modifiers,
          }, sessionId);
        } else {
          await _cdp.call('Input.dispatchMouseEvent', <String, Object?>{
            'type': 'mouseMoved',
            'x': x,
            'y': y,
            'modifiers': modifiers,
          }, sessionId);
          await _cdp.call('Input.dispatchMouseEvent', <String, Object?>{
            'type': 'mousePressed',
            'x': x,
            'y': y,
            'button': button,
            'buttons': 1,
            'clickCount': clickCount,
            'modifiers': modifiers,
          }, sessionId);
          await _cdp.call('Input.dispatchMouseEvent', <String, Object?>{
            'type': 'mouseReleased',
            'x': x,
            'y': y,
            'button': button,
            'buttons': 0,
            'clickCount': clickCount,
            'modifiers': modifiers,
          }, sessionId);
        }
      case 'contextMenu':
        await _cdp.call('Input.dispatchMouseEvent', <String, Object?>{
          'type': 'mouseMoved',
          'x': x,
          'y': y,
          'modifiers': modifiers,
        }, sessionId);
        await _cdp.call('Input.dispatchMouseEvent', <String, Object?>{
          'type': 'mousePressed',
          'x': x,
          'y': y,
          'button': 'right',
          'clickCount': 1,
          'modifiers': modifiers,
        }, sessionId);
        await _cdp.call('Input.dispatchMouseEvent', <String, Object?>{
          'type': 'mouseReleased',
          'x': x,
          'y': y,
          'button': 'right',
          'clickCount': 1,
          'modifiers': modifiers,
        }, sessionId);
      case 'down':
        await _cdp.call('Input.dispatchMouseEvent', <String, Object?>{
          'type': 'mousePressed',
          'x': x,
          'y': y,
          'button': button,
          'clickCount': clickCount,
          'modifiers': modifiers,
        }, sessionId);
      case 'move':
        await _cdp.call('Input.dispatchMouseEvent', <String, Object?>{
          'type': 'mouseMoved',
          'x': x,
          'y': y,
          'modifiers': modifiers,
        }, sessionId);
      case 'up':
        await _cdp.call('Input.dispatchMouseEvent', <String, Object?>{
          'type': 'mouseReleased',
          'x': x,
          'y': y,
          'button': button,
          'clickCount': clickCount,
          'modifiers': modifiers,
        }, sessionId);
      case 'wheel':
        await _cdp.call('Input.dispatchMouseEvent', <String, Object?>{
          'type': 'mouseWheel',
          'x': x,
          'y': y,
          'deltaX': deltaX,
          'deltaY': deltaY,
          'modifiers': modifiers,
        }, sessionId);
      default:
        throw DaemonError(-32602, 'Unsupported pointer kind: $kind');
    }
    _scheduleCrispSettle();
  }

  /// Dispatches a keyboard event to CDP, serialized with [insertText] so
  /// pipelined backspace + text diffs execute in strict FIFO order.
  Future<void> dispatchKey({
    required String type,
    String? key,
    String? code,
    String? text,
    int? windowsVirtualKeyCode,
    int modifiers = 0,
  }) {
    final String cdpType = switch (type) {
      // CDP `rawKeyDown` ignores `text`; use `keyDown` whenever text is
      // supplied so printable characters and Enter (`\r`) actually insert.
      'keyDown' => (text != null && text.isNotEmpty) ? 'keyDown' : 'rawKeyDown',
      'rawKeyDown' => 'rawKeyDown',
      'keyUp' => 'keyUp',
      'char' => 'char',
      _ => throw DaemonError(-32602, 'Unsupported key type: $type'),
    };
    // Translate Mac Cmd+A/C/X/Z/Y to Ctrl on Linux/Windows hosts so laptop
    // editing shortcuts work across OSes.
    int effectiveModifiers = modifiers;
    if (!Platform.isMacOS &&
        (modifiers & 4) != 0 &&
        (modifiers & 2) == 0 &&
        key != null &&
        const <String>{
          'a',
          'A',
          'c',
          'C',
          'x',
          'X',
          'z',
          'Z',
          'y',
          'Y',
        }.contains(key)) {
      effectiveModifiers = (modifiers & ~4) | 2;
    }
    const Set<String> loggedControlKeys = <String>{
      'Enter',
      'Backspace',
      'Tab',
      'Escape',
      'Delete',
    };
    return _enqueueInput(() async {
      final bool logKey =
          (cdpType == 'keyDown' || cdpType == 'rawKeyDown') &&
          key != null &&
          loggedControlKeys.contains(key);
      if (logKey) {
        onLog?.call('key $cdpType key=$key mods=$effectiveModifiers');
      }
      try {
        await _cdp.call('Input.dispatchKeyEvent', <String, Object?>{
          'type': cdpType,
          'key': ?key,
          'code': ?code,
          'text': ?text,
          'windowsVirtualKeyCode': ?windowsVirtualKeyCode,
          'nativeVirtualKeyCode': ?windowsVirtualKeyCode,
          'modifiers': effectiveModifiers,
        }, sessionId);
        _scheduleCrispSettle();
      } on Object catch (error) {
        onLog?.call('key $cdpType FAILED: $error');
        rethrow;
      }
    });
  }

  /// Inserts trusted text into the focused element, optionally replacing its
  /// current contents first (used by mobile IME / password autofill).
  ///
  /// Serialized per tab with [dispatchKey] so rapid edits never interleave.
  Future<void> insertText(String text, {bool replaceAll = false}) =>
      _enqueueInput(() => _insertTextLocked(text, replaceAll: replaceAll));

  Future<void> _enqueueInput(Future<void> Function() action) {
    final Completer<void> done = Completer<void>();
    _inputQueue = _inputQueue.catchError((Object _) {}).then((_) async {
      if (_disposed) {
        done.complete();
        return;
      }
      try {
        await action();
        done.complete();
      } on Object catch (error, stackTrace) {
        done.completeError(error, stackTrace);
      }
    });
    return done.future;
  }

  static bool _isPrintableAscii(String text, {int maxLength = 256}) {
    if (text.isEmpty || text.length > maxLength) return false;
    for (int i = 0; i < text.length; i++) {
      final int cu = text.codeUnitAt(i);
      if (cu < 0x20 || cu > 0x7E) return false;
    }
    return true;
  }

  Future<void> _insertTextLocked(String text, {bool replaceAll = false}) async {
    final Stopwatch sw = Stopwatch()..start();
    final bool isPassword = _lastFocus?.inputType == 'password';
    final ({String? active, bool hasFocus, int? valLen}) before =
        await _inspectActiveElement(isPassword: isPassword);
    final bool ascii = _isPrintableAscii(text);
    onLog?.call(
      'insertText start len=${text.length} replaceAll=$replaceAll ascii=$ascii '
      'active=${before.active} hasFocus=${before.hasFocus} beforeLen=${before.valLen}',
    );
    try {
      await _insertTextBody(text, replaceAll: replaceAll, ascii: ascii);
      final ({String? active, bool hasFocus, int? valLen}) after =
          await _inspectActiveElement(isPassword: isPassword);
      onLog?.call(
        'insertText ok in ${sw.elapsedMilliseconds}ms '
        'active=${after.active} afterLen=${after.valLen}',
      );
    } on Object catch (error) {
      onLog?.call(
        'insertText FAILED after ${sw.elapsedMilliseconds}ms: $error',
      );
      rethrow;
    }
  }

  Future<void> _insertTextBody(
    String text, {
    required bool replaceAll,
    required bool ascii,
  }) async {
    if (replaceAll) {
      await _cdpCallSafe('Runtime.evaluate', <String, Object?>{
        'expression': '''
(() => {
  let el = document.activeElement;
  while (el && el.shadowRoot && el.shadowRoot.activeElement) {
    el = el.shadowRoot.activeElement;
  }
  if (!el) return;
  if (typeof el.focus === 'function') {
    try { el.focus(); } catch (_) {}
  }
  if (typeof el.select === 'function') {
    el.select();
    if (typeof el.setSelectionRange === 'function' && typeof el.value === 'string') {
      try { el.setSelectionRange(0, el.value.length); } catch (_) {}
    }
  } else if (el.isContentEditable) {
    const sel = window.getSelection();
    if (sel) {
      const range = document.createRange();
      range.selectNodeContents(el);
      sel.removeAllRanges();
      sel.addRange(range);
    }
  }
})()
''',
        'silent': true,
      });
      await _cdp.call('Input.dispatchKeyEvent', const <String, Object?>{
        'type': 'rawKeyDown',
        'key': 'Backspace',
        'code': 'Backspace',
        'windowsVirtualKeyCode': 8,
      }, sessionId);
      await _cdp.call('Input.dispatchKeyEvent', const <String, Object?>{
        'type': 'keyUp',
        'key': 'Backspace',
        'code': 'Backspace',
        'windowsVirtualKeyCode': 8,
      }, sessionId);
      if (text.isEmpty) {
        _scheduleCrispSettle();
        return;
      }
    }
    if (text.isNotEmpty) {
      if (ascii) {
        // Dispatching keyDown(text) + keyUp per character routes through
        // Blink's direct keyboard pipeline (never blocked by Aura/X11 IME
        // focus quirks that can silently drop Input.insertText) and fires
        // keydown, keypress, beforeinput, input, and keyup — making 6-box OTP
        // inputs, autofill suggestions, and keydown-driven React/Google forms
        // work reliably. Pipeline in chunks over the ordered CDP socket.
        const int chunkChars = 16;
        for (int start = 0; start < text.length; start += chunkChars) {
          final int end = math.min(text.length, start + chunkChars);
          final List<Future<Object?>> batch = <Future<Object?>>[];
          for (int i = start; i < end; i++) {
            final String ch = text[i];
            batch.add(
              _cdp.call('Input.dispatchKeyEvent', <String, Object?>{
                'type': 'keyDown',
                'key': ch,
                'text': ch,
              }, sessionId),
            );
            batch.add(
              _cdp.call('Input.dispatchKeyEvent', <String, Object?>{
                'type': 'keyUp',
                'key': ch,
              }, sessionId),
            );
          }
          await Future.wait<Object?>(batch);
        }
      } else {
        final String? beforeVal = await _readActiveEditableValue();
        await _cdp.call(
          'Input.insertText',
          <String, Object?>{'text': text},
          sessionId,
        );
        // On some Linux Ozone/Xvfb builds, Input.insertText can be silently
        // ignored if Chromium's TextInputClient lacks OS window focus. Verify
        // and fall back to document.execCommand('insertText') when unchanged.
        if (beforeVal != null) {
          final String? afterVal = await _readActiveEditableValue();
          if (afterVal == beforeVal) {
            onLog?.call(
              'insertText cdp Input.insertText made no change; falling back to execCommand',
            );
            final String encoded = jsonEncode(text);
            await _cdpCallSafe('Runtime.evaluate', <String, Object?>{
              'expression': '''
(() => {
  let el = document.activeElement;
  while (el && el.shadowRoot && el.shadowRoot.activeElement) {
    el = el.shadowRoot.activeElement;
  }
  if (!el) return;
  if (typeof el.focus === 'function') {
    try { el.focus(); } catch (_) {}
  }
  document.execCommand('insertText', false, $encoded);
})()
''',
              'silent': true,
            });
          }
        }
      }
    }
    _scheduleCrispSettle();
  }

  Future<({String? active, bool hasFocus, int? valLen})> _inspectActiveElement({
    required bool isPassword,
  }) async {
    final Map<String, Object?> res = await _cdpCallSafeResult(
      'Runtime.evaluate',
      <String, Object?>{
        'expression': '''
(() => {
  let el = document.activeElement;
  while (el && el.shadowRoot && el.shadowRoot.activeElement) {
    el = el.shadowRoot.activeElement;
  }
  const tag = el ? (el.tagName + (el.id ? '#' + el.id : '') + (el.type ? '[' + el.type + ']' : '')) : 'null';
  const isPw = ${isPassword ? 'true' : 'false'} || (el && el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'password');
  let valLen = null;
  if (!isPw && el) {
    if (typeof el.value === 'string') valLen = el.value.length;
    else if (el.isContentEditable) valLen = (el.innerText || el.textContent || '').length;
  }
  return JSON.stringify({ active: tag, hasFocus: document.hasFocus(), valLen });
})()
''',
        'returnByValue': true,
        'silent': true,
      },
    );
    final Object? result = res['result'];
    if (result is Map && result['value'] is String) {
      try {
        final Object? decoded = jsonDecode(result['value']! as String);
        if (decoded is Map) {
          return (
            active: decoded['active'] as String?,
            hasFocus: (decoded['hasFocus'] as bool?) ?? false,
            valLen: (decoded['valLen'] as num?)?.toInt(),
          );
        }
      } on FormatException {
        // Ignore.
      }
    }
    return (active: null, hasFocus: false, valLen: null);
  }

  Future<String?> _readActiveEditableValue() async {
    final Map<String, Object?> res = await _cdpCallSafeResult(
      'Runtime.evaluate',
      const <String, Object?>{
        'expression': '''
(() => {
  let el = document.activeElement;
  while (el && el.shadowRoot && el.shadowRoot.activeElement) {
    el = el.shadowRoot.activeElement;
  }
  if (!el) return null;
  if (el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'password') {
    return null;
  }
  if (typeof el.value === 'string') return el.value;
  if (el.isContentEditable) return el.innerText || el.textContent || '';
  return null;
})()
''',
        'returnByValue': true,
        'silent': true,
      },
    );
    final Object? result = res['result'];
    if (result is Map && result['value'] is String) {
      return result['value'] as String;
    }
    return null;
  }

  /// Blurs the currently focused element in the page.
  Future<void> blur() async {
    await _cdpCallSafe('Runtime.evaluate', const <String, Object?>{
      'expression': '''
(() => {
  let el = document.activeElement;
  while (el && el.shadowRoot && el.shadowRoot.activeElement) {
    el = el.shadowRoot.activeElement;
  }
  if (el && typeof el.blur === 'function') el.blur();
})()
''',
      'silent': true,
    });
  }

  /// Accepts or dismisses an open JS alert/confirm/prompt dialog.
  Future<void> handleDialog({required bool accept, String? promptText}) async {
    await _cdp.call('Page.handleJavaScriptDialog', <String, Object?>{
      'accept': accept,
      'promptText': ?promptText,
    }, sessionId);
    _activeDialog = null;
    _scheduleCrispSettle();
  }

  /// Supplies uploaded file paths to an intercepted `<input type="file">`.
  Future<void> respondFileChooser({
    required int backendNodeId,
    required List<String> files,
  }) async {
    await _cdp.call('DOM.setFileInputFiles', <String, Object?>{
      'backendNodeId': backendNodeId,
      'files': files,
    }, sessionId);
    _scheduleCrispSettle();
  }

  /// Applies (or cancels) a selection on an intercepted HTML `<select>` menu.
  Future<void> respondSelectMenu({
    required int selectId,
    List<int>? selectedIndices,
  }) async {
    final String indicesJson = selectedIndices == null
        ? 'null'
        : jsonEncode(selectedIndices);
    onLog?.call('select respond id=$selectId indices=$indicesJson');
    await _cdpCallSafe('Runtime.evaluate', <String, Object?>{
      'expression':
          'typeof window.__sdResolveSelect === "function" && window.__sdResolveSelect($selectId, $indicesJson)',
      'silent': true,
    });
    _scheduleCrispSettle();
  }

  /// Captures a single crisp frame via `Page.captureScreenshot` and fans it
  /// out to subscribers.
  Future<BrowserFrame?> captureStillFrame({
    bool crisp = true,
    String? excludeClientId,
  }) async {
    if (_disposed) return _latestFrame;
    final Future<BrowserFrame?>? inFlight = _inFlightCapture;
    if (inFlight != null) {
      return inFlight;
    }
    final Future<BrowserFrame?> capture = _runCaptureStillFrame(
      crisp: crisp,
      excludeClientId: excludeClientId,
    );
    _inFlightCapture = capture;
    try {
      return await capture;
    } finally {
      if (identical(_inFlightCapture, capture)) {
        _inFlightCapture = null;
      }
    }
  }

  Future<BrowserFrame?> _runCaptureStillFrame({
    required bool crisp,
    String? excludeClientId,
  }) async {
    try {
      String format = 'webp';
      Map<String, Object?> result;
      try {
        result = await _cdp
            .call('Page.captureScreenshot', <String, Object?>{
              'format': 'webp',
              'quality': 84,
              'optimizeForSpeed': true,
            }, sessionId)
            .timeout(const Duration(seconds: 4));
      } on Object {
        format = 'jpeg';
        result = await _cdp
            .call('Page.captureScreenshot', <String, Object?>{
              'format': 'jpeg',
              'quality': 86,
              'optimizeForSpeed': true,
            }, sessionId)
            .timeout(const Duration(seconds: 4));
      }
      final String? data = result['data'] as String?;
      if (data == null || data.isEmpty || _disposed) return _latestFrame;
      final BrowserFrame frame = BrowserFrame(
        targetId: targetId,
        frameId: _nextFrameId++,
        format: format,
        width: _tab.width,
        height: _tab.height,
        data: data,
        crisp: crisp,
      );
      _latestFrame = frame;
      _enqueueFrame(frame, excludeClientId: excludeClientId);
      return frame;
    } on Object {
      return _latestFrame;
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _settleTimer?.cancel();
    _agentActiveTimer?.cancel();
    for (final BrowserTabSubscriber sub in _subscribers.values) {
      sub.paceTimer?.cancel();
    }
    _subscribers.clear();
    if (_screencastActive) {
      _screencastActive = false;
      await _cdpCallSafe('Page.stopScreencast');
    }
  }

  /// Resizes Chromium's shared window to match this tab's viewport (including
  /// headless browser chrome height inset) and reapplies device metrics.
  Future<void> syncWindowBounds() async {
    if (_disposed) return;
    await _applyViewport(
      _tab.viewportMode,
      _tab.width,
      _tab.height,
      _tab.deviceScaleFactor,
      syncWindowBounds: true,
    );
  }

  // -------------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------------

  Future<void> _applyViewport(
    BrowserViewportMode mode,
    int width,
    int height,
    double dpr, {
    required bool syncWindowBounds,
  }) async {
    final bool isMobile = mode == BrowserViewportMode.mobile;
    // Resize the underlying Chromium window alongside Emulation metrics so
    // Page.screencastFrame always matches the exact emulated portrait/landscape
    // dimensions instead of painting a mobile viewport inside a 1280x800
    // window backing store. Add the measured browser chrome height inset
    // (~143px in --headless=new) so the inner content area matches [height].
    if (syncWindowBounds && !_cdp.isClosed) {
      try {
        final Map<String, Object?> win = await _cdp.call(
          'Browser.getWindowForTarget',
          <String, Object?>{'targetId': targetId},
        );
        final int? windowId = (win['windowId'] as num?)?.toInt();
        if (windowId != null) {
          final int outerHeight = height + math.max(0, _windowHeightInset());
          await _cdp.call('Browser.setWindowBounds', <String, Object?>{
            'windowId': windowId,
            'bounds': <String, Object?>{'width': width, 'height': outerHeight},
          });
        }
      } on Object {
        // Fake/older CDP servers may omit Browser.getWindowForTarget.
      }
    }
    await _cdpCallSafe('Emulation.setDeviceMetricsOverride', <String, Object?>{
      'width': width,
      'height': height,
      'screenWidth': width,
      'screenHeight': height,
      'deviceScaleFactor': dpr,
      'mobile': isMobile,
    });
    await _cdpCallSafe('Emulation.resetPageScaleFactor');
    await _cdpCallSafe('Emulation.setTouchEmulationEnabled', <String, Object?>{
      'enabled': isMobile,
      'maxTouchPoints': isMobile ? 5 : 1,
    });
  }

  Future<void> _syncScreencast({bool forceRestart = false}) async {
    if (_disposed) return;
    if (!_hasFrameSubscribers) {
      if (_screencastActive) {
        _settleTimer?.cancel();
        _settleTimer = null;
        _screencastActive = false;
        await _cdpCallSafe('Page.stopScreencast');
      }
      return;
    }
    int maxW = 0;
    int maxH = 0;
    int bestQuality = 65;
    for (final BrowserTabSubscriber sub in _subscribers.values) {
      if (sub.compositorOnly) continue;
      maxW = math.max(maxW, sub.maxWidth);
      maxH = math.max(maxH, sub.maxHeight);
      bestQuality = math.max(bestQuality, sub.quality);
    }
    final int targetW = maxW.clamp(320, 2560);
    final int targetH = maxH.clamp(320, 2560);
    final int targetQ = bestQuality.clamp(25, 95);

    if (_screencastActive &&
        !forceRestart &&
        targetW == _screencastMaxWidth &&
        targetH == _screencastMaxHeight &&
        (targetQ - _screencastQuality).abs() < 10) {
      return;
    }

    if (_screencastActive) {
      await _cdpCallSafe('Page.stopScreencast');
    }
    _screencastMaxWidth = targetW;
    _screencastMaxHeight = targetH;
    _screencastQuality = targetQ;
    _screencastActive = true;
    await _cdpCallSafe('Page.startScreencast', <String, Object?>{
      'format': 'jpeg',
      'quality': targetQ,
      'maxWidth': targetW,
      'maxHeight': targetH,
      'everyNthFrame': 1,
    });
  }

  void _handleScreencastFrame(Map<String, Object?> params) {
    final int? cdpFrameSessionId = (params['sessionId'] as num?)?.toInt();
    if (cdpFrameSessionId != null) {
      unawaited(
        _cdpCallSafe('Page.screencastFrameAck', <String, Object?>{
          'sessionId': cdpFrameSessionId,
        }),
      );
    }
    final String? data = params['data'] as String?;
    if (data == null || data.isEmpty) return;

    // Guard against Chromium streaming a frame from a mismatched window backing
    // surface (e.g. 1280x657 landscape when the tab is emulated at 411x720
    // mobile). Drop the distorted frame, re-sync the window bounds, and keep
    // the last good frame on screen until the next aligned frame arrives.
    final Object? rawMeta = params['metadata'];
    if (rawMeta is Map) {
      final double? metaW = (rawMeta['deviceWidth'] as num?)?.toDouble();
      final double? metaH = (rawMeta['deviceHeight'] as num?)?.toDouble();
      if (metaW != null && metaW > 0 && metaH != null && metaH > 0) {
        final double expectedAspect = _tab.width / math.max(1, _tab.height);
        final double actualAspect = metaW / metaH;
        final double ratio = expectedAspect > actualAspect
            ? expectedAspect / actualAspect
            : actualAspect / expectedAspect;
        if (ratio > 1.15) {
          _scheduleWindowBoundsResync();
          _scheduleCrispSettle();
          return;
        }
      }
    }

    final BrowserFrame frame = BrowserFrame(
      targetId: targetId,
      frameId: _nextFrameId++,
      format: 'jpeg',
      width: _tab.width,
      height: _tab.height,
      data: data,
      crisp: false,
    );
    _latestFrame = frame;
    _enqueueFrame(frame);
    _scheduleCrispSettle();
  }

  void _scheduleWindowBoundsResync() {
    if (_disposed || _resyncingWindow || _subscribers.isEmpty) return;
    final DateTime now = DateTime.now();
    if (now.difference(_lastWindowResyncAt) <
        const Duration(milliseconds: 400)) {
      return;
    }
    _lastWindowResyncAt = now;
    _resyncingWindow = true;
    unawaited(
      Future<void>(() async {
        try {
          await syncWindowBounds();
          if (!_disposed && _subscribers.isNotEmpty) {
            await _syncScreencast(forceRestart: true);
          }
        } finally {
          _resyncingWindow = false;
        }
      }),
    );
  }

  void _scheduleCrispSettle() {
    if (_disposed || !_hasFrameSubscribers) return;
    _settleTimer?.cancel();
    _settleTimer = Timer(settleDelay, () {
      if (_disposed || !_hasFrameSubscribers) return;
      unawaited(captureStillFrame(crisp: true));
    });
  }

  void _enqueueFrame(BrowserFrame frame, {String? excludeClientId}) {
    for (final BrowserTabSubscriber sub in _subscribers.values) {
      if (sub.compositorOnly || sub.clientId == excludeClientId) continue;
      // Conflated 1-slot mailbox: always retain only the freshest frame.
      sub.pendingFrame = frame;
      _tryFlushSubscriber(sub);
    }
  }

  void _tryFlushSubscriber(BrowserTabSubscriber sub) {
    if (_disposed) return;
    final BrowserFrame? frame = sub.pendingFrame;
    if (frame == null) return;
    final DateTime now = DateTime.now();
    // Recover automatically if a client ack was dropped (>4s).
    if (sub.waitingAck &&
        now.difference(sub.lastSentAt) < const Duration(seconds: 4)) {
      return;
    }
    final int minMs = (1000 / math.max(1, sub.maxFps)).round();
    final int elapsedMs = now.difference(sub.lastSentAt).inMilliseconds;
    if (!frame.crisp && elapsedMs < minMs) {
      sub.paceTimer ??= Timer(Duration(milliseconds: minMs - elapsedMs), () {
        sub.paceTimer = null;
        _tryFlushSubscriber(sub);
      });
      return;
    }
    sub.paceTimer?.cancel();
    sub.paceTimer = null;
    sub.pendingFrame = null;
    sub.waitingAck = true;
    sub.lastSentAt = now;
    sub.onFrame(frame);
  }

  void _handleFocusBinding(String? rawPayload) {
    if (rawPayload == null || rawPayload.isEmpty) return;
    try {
      final Object? decoded = jsonDecode(rawPayload);
      if (decoded is! Map<Object?, Object?>) return;
      final Map<String, Object?> map = decoded.cast<String, Object?>();
      final String? inputType = map['inputType'] as String?;
      final bool isPassword = inputType == 'password';
      final BrowserInputFocus focus = BrowserInputFocus(
        targetId: targetId,
        focused: (map['focused'] as bool?) ?? false,
        inputType: inputType,
        autocomplete: map['autocomplete'] as String?,
        placeholder: map['placeholder'] as String?,
        value: isPassword ? '' : ((map['value'] as String?) ?? ''),
        hasValue: (map['hasValue'] as bool?) ?? false,
        selectionStart: isPassword
            ? null
            : (map['selectionStart'] as num?)?.toInt(),
        selectionEnd: isPassword
            ? null
            : (map['selectionEnd'] as num?)?.toInt(),
      );
      _lastFocus = focus;
      onLog?.call(
        'focus focused=${focus.focused} type=${focus.inputType} ac=${focus.autocomplete} '
        'valLen=${isPassword ? "[redacted]" : focus.value.length}',
      );
      for (final BrowserTabSubscriber sub in _subscribers.values) {
        sub.onInputFocus(focus);
      }
    } on FormatException {
      // Ignore malformed focus payload.
    }
  }

  void _handleSelectBinding(String? payload) {
    if (payload == null || payload.isEmpty) return;
    try {
      final Object? decoded = jsonDecode(payload);
      if (decoded is! Map) return;
      final Map<String, Object?> map = Map<String, Object?>.from(decoded);
      final int? selectId = (map['selectId'] as num?)?.toInt();
      if (selectId == null) return;
      final List<BrowserSelectOption> options = <BrowserSelectOption>[];
      final Object? rawOptions = map['options'];
      if (rawOptions is List) {
        for (final Object? rawOpt in rawOptions) {
          if (rawOpt is! Map) continue;
          final Map<String, Object?> opt = Map<String, Object?>.from(rawOpt);
          final int? index = (opt['index'] as num?)?.toInt();
          if (index == null) continue;
          options.add(
            BrowserSelectOption(
              index: index,
              label: (opt['label'] as String?) ?? '',
              value: (opt['value'] as String?) ?? '',
              group: opt['group'] as String?,
              disabled: (opt['disabled'] as bool?) ?? false,
              selected: (opt['selected'] as bool?) ?? false,
            ),
          );
        }
      }
      final BrowserSelectMenu menu = BrowserSelectMenu(
        targetId: targetId,
        selectId: selectId,
        label: map['label'] as String?,
        multiple: (map['multiple'] as bool?) ?? false,
        options: options,
      );
      onLog?.call(
        'select opened id=$selectId label=${menu.label} multiple=${menu.multiple} options=${options.length}',
      );
      for (final BrowserTabSubscriber sub in _subscribers.values) {
        sub.onSelectMenu?.call(menu);
      }
    } on FormatException {
      // Ignore malformed select payload.
    }
  }

  Future<void> _refreshNavigationHistory() async {
    if (_disposed) return;
    try {
      final Map<String, Object?> history = await _cdp.call(
        'Page.getNavigationHistory',
        const <String, Object?>{},
        sessionId,
      );
      final int currentIndex =
          (history['currentIndex'] as num?)?.toInt() ?? 0;
      final List<Object?> entries =
          (history['entries'] as List<Object?>?) ?? const <Object?>[];
      final bool canBack = currentIndex > 0;
      final bool canForward = currentIndex + 1 < entries.length;
      String nextUrl = _tab.url;
      String nextTitle = _tab.title;
      if (currentIndex >= 0 && currentIndex < entries.length) {
        final Object? current = entries[currentIndex];
        if (current is Map) {
          if (current['url'] is String) nextUrl = current['url'] as String;
          if (current['title'] is String &&
              (current['title'] as String).isNotEmpty) {
            nextTitle = current['title'] as String;
          }
        }
      }
      if (canBack != _tab.canGoBack ||
          canForward != _tab.canGoForward ||
          nextUrl != _tab.url ||
          nextTitle != _tab.title) {
        _tab = _tab.copyWith(
          url: nextUrl,
          title: nextTitle,
          canGoBack: canBack,
          canGoForward: canForward,
        );
        onTabChanged(_tab);
      }
    } on Object {
      // Best-effort history refresh.
    }
  }

  Future<Map<String, Object?>> _cdpCallSafeResult(
    String method, [
    Map<String, Object?> params = const <String, Object?>{},
  ]) async {
    if (_cdp.isClosed) return const <String, Object?>{};
    try {
      return await _cdp.call(method, params, sessionId);
    } on Object {
      return const <String, Object?>{};
    }
  }

  Future<void> _cdpCallSafe(
    String method, [
    Map<String, Object?> params = const <String, Object?>{},
  ]) async {
    if (_cdp.isClosed) return;
    try {
      await _cdp.call(method, params, sessionId);
    } on Object {
      // Ignore non-fatal CDP domain failures during setup/teardown.
    }
  }
}

/// Normalizes a user-typed address bar entry into a valid URL.
String normalizeBrowserUrl(String raw) {
  final String trimmed = raw.trim();
  if (trimmed.isEmpty) return 'about:blank';
  if (trimmed.startsWith('http://') ||
      trimmed.startsWith('https://') ||
      trimmed.startsWith('about:') ||
      trimmed.startsWith('chrome://') ||
      trimmed.startsWith('file://')) {
    return trimmed;
  }
  return 'https://$trimmed';
}
