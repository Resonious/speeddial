import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../api/daemon_client.dart';
import '../../scope.dart';
import '../../state/browser_store.dart';
import '../../theme.dart';
import '../flame.dart';
import '../toast.dart';
import 'browser_compositor_view.dart';
import 'browser_select_sheet.dart';

/// Shared remote browser surface driven by CDP over direct WS or Noise relay.
///
/// Used both as a resizable docked / expanded pane on desktop and as a
/// full-screen route on mobile.
class BrowserPane extends StatefulWidget {
  const BrowserPane({
    super.key,
    required this.daemonId,
    required this.isMobileLayout,
    this.onClose,
  });

  final String daemonId;
  final bool isMobileLayout;
  final VoidCallback? onClose;

  @override
  State<BrowserPane> createState() => _BrowserPaneState();
}

class _BrowserPaneState extends State<BrowserPane>
    with TickerProviderStateMixin {
  final TextEditingController _urlController = TextEditingController();
  final FocusNode _urlFocus = FocusNode();
  final FocusNode _viewportFocus = FocusNode();

  final TextEditingController _imeController = TextEditingController();
  final FocusNode _imeFocus = FocusNode();
  bool _manualImeOpen = false;
  bool _wasRemoteFocused = false;
  bool _syncNextRemoteFocus = true;
  bool _requestKeyboardOnNextFocus = false;
  BrowserInputFocus? _lastVisibleFocus;
  String _imeBaseline = '';
  String _lastObservedImeText = '';
  bool _suppressImeControllerListener = false;
  BrowserStore? _boundStore;
  static const Duration _kImeRpcTimeout = Duration(seconds: 8);

  String? _lastSyncedFocusType;
  String? _lastSyncedFocusPlaceholder;
  String? _lastSyncedFocusAutocomplete;
  String? _pendingImeText;
  String? _lastReconciledSignature;
  Future<void>? _imeFlushFuture;
  Timer? _imeRetryTimer;
  Timer? _imeReconcileTimer;
  DateTime _lastLocalImeEditAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastInputErrorToastAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool _dialogShowing = false;
  String? _handledChooserKey;
  String? _handledSelectKey;
  String? _announcedDownloadGuid;

  // Unified local 120fps pinch-to-zoom & pan state (works in both Desktop and
  // Mobile views without fighting a nested PanGestureRecognizer).
  double _zoomScale = 1.0;
  Offset _zoomOffset = Offset.zero;
  double _gestureStartScale = 1.0;
  Offset _gestureStartOffset = Offset.zero;
  Offset _gestureStartFocal = Offset.zero;
  bool _gestureWasPinch = false;
  PointerDeviceKind? _gestureKind;
  bool _mouseDragging = false;
  Offset _lastMouseDragPagePos = Offset.zero;
  Offset? _pendingMouseMovePagePos;
  Timer? _mouseMoveFlushTimer;

  // Laptop two-finger trackpad pan/zoom state (handled directly in Listener so
  // trackpad scrolling starts immediately with zero touch-slop delay).
  double _trackpadStartScale = 1.0;
  Offset _trackpadStartOffset = Offset.zero;
  Offset _trackpadStartFocal = Offset.zero;
  bool _trackpadPinching = false;

  String? _lastActiveTargetId;

  // Coalesce touch/drag scroll deltas to avoid flooding relay connections.
  double _pendingScrollDx = 0;
  double _pendingScrollDy = 0;
  Offset _lastScrollPagePos = Offset.zero;
  Timer? _scrollFlushTimer;

  // Finite 450ms ember ripple animation for user taps and observed agent clicks.
  // Kept in a ValueNotifier so CustomPaint repaints at the exact tap location
  // without needing a widget rebuild.
  late final AnimationController _rippleController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 450),
  );
  int _lastSeenRippleId = 0;
  final ValueNotifier<Offset?> _ripplePagePoint = ValueNotifier<Offset?>(null);

  @override
  void initState() {
    super.initState();
    _imeController.addListener(_onImeControllerChanged);
  }

  void _onImeControllerChanged() {
    if (_suppressImeControllerListener) return;
    final String text = _imeController.text;
    if (text == _lastObservedImeText) return;
    _lastObservedImeText = text;
    final BrowserStore? store = _boundStore;
    if (store != null) {
      _queueImeText(store, text);
    }
  }

  void _reportInputError(Object error) {
    if (!mounted) return;
    final DateTime now = DateTime.now();
    if (now.difference(_lastInputErrorToastAt) < const Duration(seconds: 4)) {
      return;
    }
    _lastInputErrorToastAt = now;
    showToast(
      context,
      'Browser input failed: $error',
      tone: ToastTone.error,
    );
  }

  void _setImeControllerText(String text) {
    _suppressImeControllerListener = true;
    try {
      _lastObservedImeText = text;
      if (text.isEmpty) {
        if (_imeController.text.isNotEmpty) {
          _imeController.clear();
        }
      } else if (_imeController.text != text) {
        _imeController.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
      }
    } finally {
      _suppressImeControllerListener = false;
    }
  }

  @override
  void dispose() {
    _imeController.removeListener(_onImeControllerChanged);
    _scrollFlushTimer?.cancel();
    _mouseMoveFlushTimer?.cancel();
    _imeRetryTimer?.cancel();
    _imeReconcileTimer?.cancel();
    _rippleController.dispose();
    _ripplePagePoint.dispose();
    _urlController.dispose();
    _urlFocus.dispose();
    _viewportFocus.dispose();
    _imeController.dispose();
    _imeFocus.dispose();
    super.dispose();
  }

  void _resetZoom() {
    if (_zoomScale == 1.0 && _zoomOffset == Offset.zero) return;
    setState(() {
      _zoomScale = 1.0;
      _zoomOffset = Offset.zero;
    });
  }

  Offset _clampZoomOffset(Offset offset, double scale, Size viewportSize) {
    if (scale <= 1.0) return Offset.zero;
    final double minX = viewportSize.width * (1 - scale);
    final double minY = viewportSize.height * (1 - scale);
    return Offset(
      offset.dx.clamp(minX, 0.0).toDouble(),
      offset.dy.clamp(minY, 0.0).toDouble(),
    );
  }

  void _syncFromStore(
    BrowserStore store, {
    required bool reduceMotion,
    required bool offline,
  }) {
    _boundStore = store;
    if (!offline && _pendingImeText != null && _imeFlushFuture == null) {
      unawaited(_flushImeQueue(store));
    }
    if (store.activeTargetId != _lastActiveTargetId) {
      _lastActiveTargetId = store.activeTargetId;
      _zoomScale = 1.0;
      _zoomOffset = Offset.zero;
      _wasRemoteFocused = false;
      _syncNextRemoteFocus = true;
      _requestKeyboardOnNextFocus = false;
      _lastVisibleFocus = null;
      _imeBaseline = '';
      _lastSyncedFocusType = null;
      _lastSyncedFocusPlaceholder = null;
      _lastSyncedFocusAutocomplete = null;
      _pendingImeText = null;
      _lastReconciledSignature = null;
      _imeRetryTimer?.cancel();
      _imeReconcileTimer?.cancel();
      _lastLocalImeEditAt = DateTime.fromMillisecondsSinceEpoch(0);
      _setImeControllerText('');
    }
    final BrowserTab? tab = store.activeTab;
    if (tab != null && !_urlFocus.hasFocus && _urlController.text != tab.url) {
      _urlController.text = tab.url;
    }

    // Sync native IME bar with remote editable focus.
    final BrowserInputFocus? focus = store.inputFocus;
    if (focus != null && focus.focused) {
      final bool newlyFocused = !_wasRemoteFocused;
      _wasRemoteFocused = true;
      _lastVisibleFocus = focus;
      final bool isPassword = focus.inputType == 'password';
      final bool inputChanged =
          newlyFocused ||
          focus.inputType != _lastSyncedFocusType ||
          focus.placeholder != _lastSyncedFocusPlaceholder ||
          focus.autocomplete != _lastSyncedFocusAutocomplete;
      // Never overwrite the local IME field with delayed focus-hook echoes
      // while the user is actively typing/deleting in the IME bar (including
      // multi-box OTP inputs where each remote box only holds 1 digit while
      // the local IME bar holds the full code).
      final bool recentlyEditedLocally =
          _imeFlushFuture != null ||
          _pendingImeText != null ||
          DateTime.now().difference(_lastLocalImeEditAt) <
              const Duration(milliseconds: 600);
      final bool shouldSyncValue =
          inputChanged || (_syncNextRemoteFocus && !recentlyEditedLocally);

      if (isPassword) {
        if (shouldSyncValue) {
          _syncNextRemoteFocus = false;
          _lastSyncedFocusType = 'password';
          _lastSyncedFocusPlaceholder = focus.placeholder;
          _lastSyncedFocusAutocomplete = focus.autocomplete;
          _lastReconciledSignature = null;
          _imeRetryTimer?.cancel();
          _imeReconcileTimer?.cancel();
          _imeBaseline = '';
          _setImeControllerText('');
        }
      } else if (shouldSyncValue ||
          (!_imeFocus.hasFocus &&
              !recentlyEditedLocally &&
              focus.value != _imeBaseline)) {
        _syncNextRemoteFocus = false;
        _lastSyncedFocusType = focus.inputType;
        _lastSyncedFocusPlaceholder = focus.placeholder;
        _lastSyncedFocusAutocomplete = focus.autocomplete;
        _lastReconciledSignature = null;
        _imeRetryTimer?.cancel();
        _imeReconcileTimer?.cancel();
        _imeBaseline = focus.value;
        _setImeControllerText(focus.value);
      } else if (_imeFocus.hasFocus &&
          !offline &&
          !recentlyEditedLocally &&
          focus.value != _imeController.text) {
        // Remote value disagrees with local IME bar after all in-flight edits
        // settled (e.g. dropped edit, autofill/suggestion mismatch, or caret
        // drift). Automatically heal on non-OTP inputs without resetting an
        // already-armed timer on every 60fps scene frame.
        _scheduleImeReconcile(
          store,
          delay: const Duration(milliseconds: 120),
          resetIfActive: false,
        );
      }
      // Request mobile keyboard ONLY when focus newly lands on a remote input
      // (or after tapping the viewport) — never re-open on every video frame
      // after the user taps Done / dismisses the keyboard.
      if (widget.isMobileLayout &&
          (newlyFocused || _requestKeyboardOnNextFocus) &&
          !_imeFocus.hasFocus &&
          !_urlFocus.hasFocus) {
        _requestKeyboardOnNextFocus = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_imeFocus.hasFocus && !_urlFocus.hasFocus) {
            _imeFocus.requestFocus();
          }
        });
      }
    } else {
      _wasRemoteFocused = false;
      if (!_manualImeOpen && !_imeFocus.hasFocus) {
        _syncNextRemoteFocus = true;
        _lastVisibleFocus = null;
        _imeBaseline = '';
        _lastSyncedFocusType = null;
        _lastSyncedFocusPlaceholder = null;
        _lastSyncedFocusAutocomplete = null;
        _pendingImeText = null;
        _lastReconciledSignature = null;
        _imeRetryTimer?.cancel();
        _imeReconcileTimer?.cancel();
        _setImeControllerText('');
      }
    }

    // Trigger finite ember click ripple for newly observed agent clicks.
    final List<BrowserRippleEvent> ripples = store.ripples;
    if (ripples.isNotEmpty && ripples.last.id != _lastSeenRippleId) {
      final BrowserRippleEvent latest = ripples.last;
      _lastSeenRippleId = latest.id;
      if (latest.activity.action == 'click' &&
          latest.activity.x != null &&
          latest.activity.y != null) {
        _ripplePagePoint.value = Offset(latest.activity.x!, latest.activity.y!);
        if (reduceMotion) {
          _rippleController.value = 1.0;
        } else {
          _rippleController.forward(from: 0);
        }
      }
    }

    // Native JS dialog prompt.
    final BrowserDialog? dialog = store.pendingDialog;
    if (dialog != null && !_dialogShowing) {
      _dialogShowing = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_showJsDialog(store, dialog));
      });
    }

    // Intercepted file chooser.
    final BrowserFileChooser? chooser = store.pendingFileChooser;
    if (chooser != null) {
      final String key = '${chooser.targetId}:${chooser.backendNodeId}';
      if (_handledChooserKey != key) {
        _handledChooserKey = key;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_handleFileChooser(store, chooser));
        });
      }
    } else {
      _handledChooserKey = null;
    }

    // Intercepted HTML <select> dropdown menu.
    final BrowserSelectMenu? selectMenu = store.pendingSelectMenu;
    if (selectMenu != null) {
      final String key = '${selectMenu.targetId}:${selectMenu.selectId}';
      if (_handledSelectKey != key) {
        _handledSelectKey = key;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_handleSelectMenu(store, selectMenu));
        });
      }
    } else {
      _handledSelectKey = null;
    }

    // Download completion toast.
    final BrowserDownload? dl = store.latestDownload;
    if (dl != null &&
        dl.state == 'completed' &&
        dl.guid != _announcedDownloadGuid) {
      _announcedDownloadGuid = dl.guid;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          showToast(
            context,
            'Downloaded ${dl.filename} on daemon host',
            tone: ToastTone.success,
          );
        }
      });
    }
  }

  Future<void> _showJsDialog(BrowserStore store, BrowserDialog dialog) async {
    final TextEditingController promptController = TextEditingController(
      text: dialog.defaultPrompt ?? '',
    );
    try {
      final bool? accepted = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (BuildContext ctx) => AlertDialog(
          title: Text(switch (dialog.type) {
            'confirm' => 'Confirm',
            'prompt' => 'Input required',
            'beforeunload' => 'Leave page?',
            _ => 'Page says',
          }),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(dialog.message),
              if (dialog.type == 'prompt') ...<Widget>[
                const SizedBox(height: 12),
                TextField(
                  controller: promptController,
                  autofocus: true,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ],
            ],
          ),
          actions: <Widget>[
            if (dialog.type != 'alert')
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('OK'),
            ),
          ],
        ),
      );
      await store.handleDialog(
        accept: accepted ?? false,
        promptText: dialog.type == 'prompt' ? promptController.text : null,
      );
    } on Object catch (error) {
      if (mounted) {
        showToast(context, 'Dialog failed: $error', tone: ToastTone.error);
      }
    } finally {
      promptController.dispose();
      _dialogShowing = false;
    }
  }

  Future<void> _handleFileChooser(
    BrowserStore store,
    BrowserFileChooser chooser,
  ) async {
    try {
      final FilePickerResult? picked = await FilePicker.platform.pickFiles(
        allowMultiple: chooser.multiple,
        withData: true,
      );
      if (!mounted) return;
      if (picked == null || picked.files.isEmpty) {
        store.dismissFileChooser();
        return;
      }
      final DaemonClient client = AppScope.of(
        context,
      ).clientFor(widget.daemonId);
      final List<String> uploadIds = <String>[];
      for (final PlatformFile file in picked.files) {
        final Uint8List? bytes = file.bytes;
        if (bytes == null) continue;
        final String uploadId = await client.beginUpload(bytes.length);
        int offset = 0;
        while (offset < bytes.length) {
          final int end = math.min(offset + kMaxUploadChunkBytes, bytes.length);
          await client.appendUpload(
            uploadId,
            offset,
            Uint8List.sublistView(bytes, offset, end),
          );
          offset = end;
        }
        uploadIds.add(uploadId);
      }
      await store.respondFileChooser(uploadIds);
    } on Object catch (error) {
      store.dismissFileChooser();
      if (mounted) {
        showToast(context, 'File upload failed: $error', tone: ToastTone.error);
      }
    }
  }

  Future<void> _handleSelectMenu(
    BrowserStore store,
    BrowserSelectMenu menu,
  ) async {
    try {
      final List<int>? chosen = await showBrowserSelectSheet(context, menu);
      await store.respondSelectMenu(chosen);
    } on Object catch (error) {
      if (mounted) {
        showToast(context, 'Selection failed: $error', tone: ToastTone.error);
      }
    }
  }

  Future<void> _toggleViewportMode(BrowserStore store, BrowserTab tab) async {
    final bool toMobile = tab.viewportMode != BrowserViewportMode.mobile;
    _resetZoom();
    try {
      if (toMobile) {
        final Size size = MediaQuery.sizeOf(context);
        final double dpr = MediaQuery.devicePixelRatioOf(context);
        final int w = size.width.round().clamp(360, 460);
        final int h = math.max(520, (size.height - 190).round()).clamp(520, 960);
        await store.setViewport(
          mode: BrowserViewportMode.mobile,
          width: w,
          height: h,
          deviceScaleFactor: dpr.clamp(1.0, 2.0),
        );
      } else {
        await store.setViewport(
          mode: BrowserViewportMode.desktop,
          width: kBrowserDefaultDesktopWidth,
          height: kBrowserDefaultDesktopHeight,
          deviceScaleFactor: 1.0,
        );
      }
    } on Object catch (error) {
      if (mounted) {
        showToast(
          context,
          'Could not switch viewport: $error',
          tone: ToastTone.error,
        );
      }
    }
  }

  bool _isOtpLikeFocus(BrowserInputFocus? focus, String localText) {
    final String? type = focus?.inputType ?? _lastVisibleFocus?.inputType;
    if (type == 'one-time-code') return true;
    final String? ac = focus?.autocomplete?.toLowerCase();
    if (ac != null && ac.split(RegExp(r'\s+')).contains('one-time-code')) {
      return true;
    }
    // Heuristic for unlabeled multi-box numeric OTP inputs where each remote
    // box holds at most 1 digit while the local IME bar accumulates the code.
    if (focus != null &&
        focus.value.length <= 1 &&
        localText.length > 1 &&
        RegExp(r'^\d+$').hasMatch(localText) &&
        (type == 'number' || type == 'tel' || focus.placeholder == '0')) {
      return true;
    }
    return false;
  }

  void _queueImeText(BrowserStore store, String text) {
    _lastObservedImeText = text;
    _syncNextRemoteFocus = false;
    _lastReconciledSignature = null;
    _imeRetryTimer?.cancel();
    _imeReconcileTimer?.cancel();
    _lastLocalImeEditAt = DateTime.now();
    _pendingImeText = text;
    unawaited(_flushImeQueue(store));
  }

  void _scheduleImeReconcile(
    BrowserStore store, {
    Duration delay = const Duration(milliseconds: 500),
    bool resetIfActive = true,
  }) {
    if (!resetIfActive && (_imeReconcileTimer?.isActive ?? false)) {
      return;
    }
    _imeReconcileTimer?.cancel();
    _imeReconcileTimer = Timer(delay, () {
      _imeReconcileTimer = null;
      if (!mounted) return;
      if (_imeFlushFuture != null || _pendingImeText != null) return;
      final BrowserInputFocus? focus = store.inputFocus;
      if (focus == null || !focus.focused) return;
      if (focus.inputType == 'password') return;
      final String local = _imeController.text;
      final bool isOtpLike = _isOtpLikeFocus(focus, local);
      if (isOtpLike) {
        // Multi-box OTP inputs only report the active 1-digit box in
        // `focus.value`, so never overwrite a non-empty remote box or re-send
        // text that already flushed. When the remote OTP input is still empty
        // and local text was never flushed, self-heal without replaceAll.
        if (focus.value.isNotEmpty || local.isEmpty || _imeBaseline == local) {
          return;
        }
      } else if (focus.value == local) {
        _imeBaseline = local;
        return;
      }
      final String sig = '$local\u0000${focus.value}';
      if (_lastReconciledSignature == sig) return;
      _lastReconciledSignature = sig;
      _imeBaseline = focus.value;
      _lastLocalImeEditAt = DateTime.now();
      unawaited(
        store
            .insertText(local, replaceAll: !isOtpLike)
            .timeout(_kImeRpcTimeout)
            .then((_) {
              if (mounted) {
                _imeBaseline = local;
                _lastLocalImeEditAt = DateTime.now();
              }
            })
            .catchError((Object error) {
              // Allow retry on reconnect / next focus update.
              if (mounted && _lastReconciledSignature == sig) {
                _lastReconciledSignature = null;
              }
              _reportInputError(error);
            }),
      );
    });
  }

  Future<void> _flushImeQueue(BrowserStore store) {
    final Future<void>? existing = _imeFlushFuture;
    if (existing != null) return existing;
    // Fast-path when nothing is queued (e.g. Enter/Tab pressed while idle).
    // Crucially, assign `_imeFlushFuture` before any completion callback can
    // clear it: in Dart, synchronous completion inside an `async` body runs
    // its `finally` before returning, which would otherwise overwrite
    // `_imeFlushFuture` with an already-completed Future and wedge all future
    // edits for the lifetime of this pane.
    if (_pendingImeText == null) return Future<void>.value();
    bool hadError = false;
    late final Future<void> run;
    run = _drainImeQueue(store)
        .then((bool failed) {
          hadError = failed;
        })
        .whenComplete(() {
          if (identical(_imeFlushFuture, run)) {
            _imeFlushFuture = null;
          }
          if (!mounted) return;
          if (hadError && _pendingImeText != null) {
            _imeRetryTimer?.cancel();
            _imeRetryTimer = Timer(const Duration(milliseconds: 350), () {
              _imeRetryTimer = null;
              if (mounted && _pendingImeText != null) {
                unawaited(_flushImeQueue(store));
              }
            });
          } else if (_pendingImeText != null) {
            unawaited(_flushImeQueue(store));
          } else if (_imeFocus.hasFocus) {
            _scheduleImeReconcile(store);
          }
        });
    _imeFlushFuture = run;
    return run;
  }

  Future<bool> _drainImeQueue(BrowserStore store) async {
    bool hadError = false;
    while (mounted && _pendingImeText != null) {
      final String next = _pendingImeText!;
      _pendingImeText = null;
      final String prev = _imeBaseline;
      if (next == prev) continue;

      int prefix = 0;
      final int minLen = math.min(prev.length, next.length);
      while (prefix < minLen &&
          prev.codeUnitAt(prefix) == next.codeUnitAt(prefix)) {
        prefix++;
      }
      final int deletes = prev.length - prefix;
      final String insert = next.substring(prefix);

      final BrowserInputFocus? focus = store.inputFocus ?? _lastVisibleFocus;
      final bool isPassword = focus?.inputType == 'password';
      final bool isOtpLike = _isOtpLikeFocus(focus, next);
      // Use atomic replaceAll for mid-string replacements / autocomplete
      // rewrites / bulk clears on regular inputs so cursor position or
      // keyboard suggestions can never drift from the remote input.
      // Keep incremental Backspaces + keystrokes for normal typing,
      // single-char backspaces, passwords, and OTP boxes.
      final bool useReplaceAll =
          !isOtpLike &&
          !isPassword &&
          ((next.isEmpty && deletes > 6) ||
              (deletes > 0 && insert.isNotEmpty) ||
              insert.length > 4 ||
              deletes > 12);
      try {
        if (useReplaceAll) {
          await store
              .insertText(next, replaceAll: true)
              .timeout(_kImeRpcTimeout);
        } else {
          final List<Future<void>> ops = <Future<void>>[];
          for (int i = 0; i < deletes; i++) {
            ops.add(
              store.sendKey(
                type: 'keyDown',
                key: 'Backspace',
                code: 'Backspace',
                windowsVirtualKeyCode: 8,
              ),
            );
            ops.add(
              store.sendKey(
                type: 'keyUp',
                key: 'Backspace',
                code: 'Backspace',
                windowsVirtualKeyCode: 8,
              ),
            );
          }
          if (insert.isNotEmpty) {
            ops.add(store.insertText(insert, replaceAll: false));
          }
          if (ops.isNotEmpty) {
            await Future.wait<void>(ops).timeout(_kImeRpcTimeout);
          }
        }
      } on Object catch (error) {
        // Preserve unsent text and retry shortly instead of silently
        // dropping the user's edit on a transient transport error or timeout.
        _pendingImeText ??= next;
        hadError = true;
        _reportInputError(error);
        break;
      }
      _imeBaseline = next;
      _lastLocalImeEditAt = DateTime.now();
    }
    return hadError;
  }

  void _queueMouseMove(BrowserStore store, Offset pagePos) {
    _lastMouseDragPagePos = pagePos;
    _pendingMouseMovePagePos = pagePos;
    _mouseMoveFlushTimer ??= Timer(const Duration(milliseconds: 33), () {
      _mouseMoveFlushTimer = null;
      final Offset? pos = _pendingMouseMovePagePos;
      _pendingMouseMovePagePos = null;
      if (pos == null) return;
      unawaited(
        store
            .sendPointer(kind: 'move', x: pos.dx, y: pos.dy)
            .catchError((Object _) {}),
      );
    });
  }

  void _queueScroll(BrowserStore store, Offset pagePos, double dx, double dy) {
    _lastScrollPagePos = pagePos;
    _pendingScrollDx += dx;
    _pendingScrollDy += dy;
    _scrollFlushTimer ??= Timer(const Duration(milliseconds: 33), () {
      _scrollFlushTimer = null;
      final double sx = _pendingScrollDx;
      final double sy = _pendingScrollDy;
      _pendingScrollDx = 0;
      _pendingScrollDy = 0;
      if (sx == 0 && sy == 0) return;
      unawaited(
        store
            .sendPointer(
              kind: 'wheel',
              x: _lastScrollPagePos.dx,
              y: _lastScrollPagePos.dy,
              deltaX: sx,
              deltaY: sy,
            )
            .catchError((Object _) {}),
      );
    });
  }

  KeyEventResult _handleHardwareKey(BrowserStore store, KeyEvent event) {
    if (_urlFocus.hasFocus || _imeFocus.hasFocus) {
      return KeyEventResult.ignored;
    }
    final int modifiers = _hardwareModifiers();
    final LogicalKeyboardKey logical = event.logicalKey;

    // Handle desktop Cmd/Ctrl+V paste via Pasteboard -> insertText.
    if (event is KeyDownEvent &&
        logical == LogicalKeyboardKey.keyV &&
        ((modifiers & 2) != 0 || (modifiers & 4) != 0)) {
      unawaited(_pasteFromClipboard(store));
      return KeyEventResult.handled;
    }

    final String? type = switch (event) {
      KeyDownEvent() => 'keyDown',
      KeyRepeatEvent() => 'keyDown',
      KeyUpEvent() => 'keyUp',
      _ => null,
    };
    if (type == null) return KeyEventResult.ignored;

    final String? keyName = _cdpKeyName(logical);
    final int? vk = _windowsVirtualKeyCode(logical);
    final String? rawChar = event is KeyUpEvent ? null : event.character;
    // Strip control chars (e.g. '\x08' Backspace, '\t' Tab) so non-printable
    // keys dispatch as rawKeyDown, while Enter passes '\r' to insert newlines
    // in textareas and submit forms.
    final bool hasShortcutMod = (modifiers & (2 | 4 | 1)) != 0;
    final bool isEnter =
        logical == LogicalKeyboardKey.enter ||
        logical == LogicalKeyboardKey.numpadEnter;
    String? printableText;
    if (event is! KeyUpEvent && !hasShortcutMod) {
      if (isEnter) {
        printableText = '\r';
      } else if (rawChar != null &&
          rawChar.isNotEmpty &&
          rawChar.codeUnitAt(0) >= 0x20 &&
          rawChar.codeUnitAt(0) != 0x7F) {
        printableText = rawChar;
      }
    }

    unawaited(
      store
          .sendKey(
            type: type,
            key:
                keyName ??
                (printableText != null && printableText != '\r'
                    ? printableText
                    : (logical.keyLabel.length == 1
                          ? logical.keyLabel
                          : null)),
            code: keyName,
            text: printableText,
            windowsVirtualKeyCode: vk,
            modifiers: modifiers,
          )
          .catchError((Object _) {}),
    );
    return KeyEventResult.handled;
  }

  Future<void> _pasteFromClipboard(BrowserStore store) async {
    try {
      final String? text = await Pasteboard.text;
      if (text == null || text.isEmpty) return;
      if (_manualImeOpen ||
          _imeFocus.hasFocus ||
          (store.inputFocus?.focused ?? false)) {
        final String next = '${_imeController.text}$text';
        _setImeControllerText(next);
        _queueImeText(store, next);
      } else {
        await store.insertText(text);
      }
    } on Object {
      // Ignore clipboard access failures.
    }
  }

  void _openTabSheet(BrowserStore store, BrowserStatus status) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (BuildContext ctx) {
        return SafeArea(
          child: ListenableBuilder(
            listenable: store,
            builder: (BuildContext context, Widget? _) {
              final List<BrowserTab> tabs =
                  store.statusFor(widget.daemonId)?.tabs ?? status.tabs;
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
                    child: Row(
                      children: <Widget>[
                        Text(
                          'Browser tabs (${tabs.length})',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const Spacer(),
                        IconButton(
                          key: const Key('browser-restart'),
                          tooltip: 'Restart browser',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.restart_alt_rounded, size: 19),
                          onPressed: () {
                            Navigator.pop(ctx);
                            unawaited(
                              store
                                  .restartBrowser(widget.daemonId)
                                  .catchError((Object error) {
                                    if (mounted) {
                                      showToast(
                                        this.context,
                                        'Could not restart browser: $error',
                                        tone: ToastTone.error,
                                      );
                                    }
                                  }),
                            );
                          },
                        ),
                        const SizedBox(width: 4),
                        FilledButton.tonalIcon(
                          key: const Key('browser-new-tab'),
                          onPressed: () {
                            Navigator.pop(ctx);
                            unawaited(
                              store.createTab().catchError((Object error) {
                                if (mounted) {
                                  showToast(
                                    this.context,
                                    'Could not open tab: $error',
                                    tone: ToastTone.error,
                                  );
                                }
                              }),
                            );
                          },
                          icon: const Icon(Icons.add, size: 18),
                          label: const Text('New tab'),
                        ),
                      ],
                    ),
                  ),
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: tabs.length,
                      itemBuilder: (BuildContext context, int index) {
                        final BrowserTab tab = tabs[index];
                        final bool selected = tab.id == store.activeTargetId;
                        return ListTile(
                          selected: selected,
                          leading: tab.agentActive
                              ? const Flame(size: 16)
                              : const Icon(Icons.public, size: 18),
                          title: Text(
                            tab.title.isEmpty ? tab.url : tab.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            tab.url,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: IconButton(
                            tooltip: 'Close tab',
                            icon: const Icon(Icons.close, size: 18),
                            onPressed: () {
                              unawaited(
                                store.closeTab(tab.id).catchError((Object _) {}),
                              );
                            },
                          ),
                          onTap: () {
                            Navigator.pop(ctx);
                            unawaited(
                              store.selectTab(tab.id).catchError((Object _) {}),
                            );
                          },
                        );
                      },
                    ),
                  ),
                ],
              );
            },
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final BrowserStore store = data.browser;
    final bool reduceMotion = MediaQuery.disableAnimationsOf(context);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final SpeedDialColors sdColors = Theme.of(context).speedDialColors;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        store,
        data.connections,
        _imeFocus,
      ]),
      builder: (BuildContext context, Widget? _) {
        final bool offline = data.connections
            .statusOf(widget.daemonId)
            .outOfReach;
        _syncFromStore(store, reduceMotion: reduceMotion, offline: offline);
        final BrowserStatus? status = store.statusFor(widget.daemonId);
        final BrowserTab? tab = store.activeTab;
        final BrowserAttention? attention = status?.attention;
        // The bottom IME bar is only needed on mobile touch layouts; desktop /
        // laptop users type directly into the focused page via hardware keys.
        final bool showImeBar =
            widget.isMobileLayout &&
            (_manualImeOpen ||
                (store.inputFocus?.focused ?? false) ||
                _imeFocus.hasFocus);

        return Material(
          color: scheme.surface,
          child: SafeArea(
            top: widget.isMobileLayout,
            bottom: false,
            child: Column(
              children: <Widget>[
                _buildToolbar(
                  context,
                  store: store,
                  status: status,
                  tab: tab,
                  offline: offline,
                  reduceMotion: reduceMotion,
                ),
                if (attention != null)
                  _AttentionBanner(
                    attention: attention,
                    offline: offline,
                    onDone: () => _resolveAttention(store, attention, 'done'),
                    onCancel: () =>
                        _resolveAttention(store, attention, 'cancel'),
                  ),
                Expanded(
                  child: Container(
                    decoration: attention != null && !offline
                        ? BoxDecoration(
                            border: Border.all(
                              color: sdColors.waitingPermission,
                              width: 2,
                            ),
                          )
                        : null,
                    child: _buildViewportBody(
                      context,
                      store: store,
                      status: status,
                      tab: tab,
                      offline: offline,
                      reduceMotion: reduceMotion,
                    ),
                  ),
                ),
                if (showImeBar)
                  _BrowserImeBar(
                    controller: _imeController,
                    focusNode: _imeFocus,
                    inputFocus: store.inputFocus ?? _lastVisibleFocus,
                    onChanged: (String text) {
                      if (text != _lastObservedImeText) {
                        _queueImeText(store, text);
                      }
                    },
                    onSubmit: () {
                      unawaited(
                        _flushImeQueue(store).then((_) async {
                          final BrowserInputFocus? focus = store.inputFocus;
                          final String local = _imeController.text;
                          if (focus != null &&
                              focus.focused &&
                              focus.inputType != 'password') {
                            final bool isOtpLike = _isOtpLikeFocus(
                              focus,
                              local,
                            );
                            if (isOtpLike) {
                              if (focus.value.isEmpty &&
                                  local.isNotEmpty &&
                                  _imeBaseline != local) {
                                await store
                                    .insertText(local, replaceAll: false)
                                    .timeout(_kImeRpcTimeout);
                                _imeBaseline = local;
                              }
                            } else if (focus.value != local) {
                              await store
                                  .insertText(local, replaceAll: true)
                                  .timeout(_kImeRpcTimeout);
                              _imeBaseline = local;
                            }
                          }
                          await store.sendKey(
                            type: 'keyDown',
                            key: 'Enter',
                            code: 'Enter',
                            windowsVirtualKeyCode: 13,
                          );
                          await store.sendKey(
                            type: 'keyUp',
                            key: 'Enter',
                            code: 'Enter',
                            windowsVirtualKeyCode: 13,
                          );
                        }).catchError((Object _) {}),
                      );
                    },
                    onTab: () {
                      _syncNextRemoteFocus = true;
                      _lastLocalImeEditAt = DateTime.fromMillisecondsSinceEpoch(
                        0,
                      );
                      unawaited(
                        _flushImeQueue(store).then((_) {
                          return store.sendKey(
                            type: 'keyDown',
                            key: 'Tab',
                            code: 'Tab',
                            windowsVirtualKeyCode: 9,
                          );
                        }).catchError((Object _) {}),
                      );
                    },
                    onPaste: () => _pasteFromClipboard(store),
                    onClose: () {
                      setState(() => _manualImeOpen = false);
                      _imeFocus.unfocus();
                      _syncNextRemoteFocus = true;
                      _requestKeyboardOnNextFocus = false;
                      unawaited(store.blurInput().catchError((Object _) {}));
                    },
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _resolveAttention(
    BrowserStore store,
    BrowserAttention attention,
    String outcome,
  ) async {
    try {
      await store.resolveAttention(
        widget.daemonId,
        attention.id,
        outcome: outcome,
      );
      if (mounted) {
        showToast(
          context,
          outcome == 'done' ? 'Handed back to agent' : 'Attention cancelled',
          tone: outcome == 'done' ? ToastTone.success : ToastTone.info,
        );
      }
    } on Object catch (error) {
      if (mounted) {
        showToast(context, 'Failed to resolve: $error', tone: ToastTone.error);
      }
    }
  }

  Widget _buildToolbar(
    BuildContext context, {
    required BrowserStore store,
    required BrowserStatus? status,
    required BrowserTab? tab,
    required bool offline,
    required bool reduceMotion,
  }) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final SpeedDialColors sdColors = Theme.of(context).speedDialColors;
    final bool isMobileViewport =
        tab?.viewportMode == BrowserViewportMode.mobile;
    final int tabCount = status?.tabs.length ?? 0;

    final OutlineInputBorder urlBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: BorderSide(color: sdColors.border),
    );

    return Container(
      constraints: const BoxConstraints(minHeight: 46),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        border: Border(bottom: BorderSide(color: sdColors.border)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          IconButton(
            key: const Key('browser-back'),
            tooltip: 'Back',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.arrow_back_rounded, size: 18),
            onPressed: (tab?.canGoBack ?? false) && !offline
                ? () => unawaited(
                    store
                        .navigate(action: 'back')
                        .catchError((Object _) {}),
                  )
                : null,
          ),
          if (!widget.isMobileLayout)
            IconButton(
              key: const Key('browser-forward'),
              tooltip: 'Forward',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.arrow_forward_rounded, size: 18),
              onPressed: (tab?.canGoForward ?? false) && !offline
                  ? () => unawaited(
                      store
                          .navigate(action: 'forward')
                          .catchError((Object _) {}),
                    )
                  : null,
            ),
          IconButton(
            key: const Key('browser-reload'),
            tooltip: (tab?.loading ?? false) ? 'Stop' : 'Reload',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              (tab?.loading ?? false)
                  ? Icons.close_rounded
                  : Icons.refresh_rounded,
              size: 18,
            ),
            onPressed: tab != null && !offline
                ? () => unawaited(
                    store
                        .navigate(
                          action: tab.loading ? 'stop' : 'reload',
                        )
                        .catchError((Object _) {}),
                  )
                : null,
          ),
          const SizedBox(width: 4),
          Expanded(
            child: TextField(
              key: const Key('browser-url-field'),
              controller: _urlController,
              focusNode: _urlFocus,
              enabled: tab != null && !offline,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.go,
              textAlignVertical: TextAlignVertical.center,
              maxLines: 1,
              style: Theme.of(context).textTheme.bodySmall,
              decoration: InputDecoration(
                hintText: 'Enter URL…',
                isDense: true,
                filled: true,
                fillColor: scheme.surface,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                border: urlBorder,
                enabledBorder: urlBorder,
                disabledBorder: urlBorder,
                focusedBorder: urlBorder.copyWith(
                  borderSide: BorderSide(color: scheme.primary, width: 1.5),
                ),
              ),
              onSubmitted: (String value) {
                _urlFocus.unfocus();
                if (value.trim().isEmpty) return;
                unawaited(
                  store.navigate(url: value.trim()).catchError((Object err) {
                    if (mounted) {
                      showToast(
                        this.context,
                        'Navigation failed: $err',
                        tone: ToastTone.error,
                      );
                    }
                  }),
                );
              },
            ),
          ),
          const SizedBox(width: 4),
          if (tab?.agentActive ?? false) ...<Widget>[
            const SizedBox(width: 6),
            Tooltip(
              message: offline
                  ? 'Daemon unreachable'
                  : 'Agent is driving this tab',
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: BoxDecoration(
                  color: offline
                      ? scheme.surfaceContainerHighest
                      : scheme.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Flame(
                      size: 13,
                      dormant: offline,
                      steady: reduceMotion || offline,
                    ),
                    if (!widget.isMobileLayout) ...<Widget>[
                      const SizedBox(width: 4),
                      Text(
                        'Agent',
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
          if (tab != null)
            IconButton(
              key: const Key('browser-viewport-toggle'),
              tooltip: isMobileViewport
                  ? 'Switch to Desktop (1280×800)'
                  : 'Switch to Mobile fit',
              visualDensity: VisualDensity.compact,
              icon: Icon(
                isMobileViewport
                    ? Icons.smartphone_rounded
                    : Icons.desktop_windows_rounded,
                size: 18,
                color: isMobileViewport ? scheme.primary : null,
              ),
              onPressed: offline
                  ? null
                  : () => unawaited(_toggleViewportMode(store, tab)),
            ),
          if (widget.isMobileLayout)
            IconButton(
              key: const Key('browser-keyboard-toggle'),
              tooltip: 'Toggle keyboard bar',
              visualDensity: VisualDensity.compact,
              icon: Icon(
                Icons.keyboard_rounded,
                size: 18,
                color: _manualImeOpen ? scheme.primary : null,
              ),
              onPressed: offline
                  ? null
                  : () {
                      setState(() => _manualImeOpen = !_manualImeOpen);
                      if (_manualImeOpen) {
                        _imeFocus.requestFocus();
                      } else {
                        _imeFocus.unfocus();
                      }
                    },
            ),
          if (status != null)
            InkWell(
              key: const Key('browser-tabs-button'),
              borderRadius: BorderRadius.circular(6),
              onTap: offline ? null : () => _openTabSheet(store, status),
              child: Container(
                margin: const EdgeInsets.symmetric(horizontal: 2),
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  border: Border.all(color: sdColors.border),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '$tabCount',
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ),
            ),
          if (!widget.isMobileLayout)
            IconButton(
              key: const Key('browser-expand-toggle'),
              tooltip: store.expanded ? 'Dock side-by-side' : 'Expand browser',
              visualDensity: VisualDensity.compact,
              icon: Icon(
                store.expanded
                    ? Icons.close_fullscreen_rounded
                    : Icons.open_in_full_rounded,
                size: 17,
              ),
              onPressed: () => store.setExpanded(!store.expanded),
            ),
          IconButton(
            key: const Key('browser-close'),
            tooltip: 'Close browser',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close_rounded, size: 18),
            onPressed: () {
              unawaited(store.closeBrowser());
              widget.onClose?.call();
            },
          ),
        ],
      ),
    );
  }

  Widget _buildViewportBody(
    BuildContext context, {
    required BrowserStore store,
    required BrowserStatus? status,
    required BrowserTab? tab,
    required bool offline,
    required bool reduceMotion,
  }) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Object? error = store.errorFor(widget.daemonId);

    if (status != null && !status.available) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.public_off_rounded,
                size: 36,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(height: 12),
              Text(
                'No Chromium or Chrome binary found on this daemon host.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 6),
              Text(
                'Install Google Chrome or Chromium on the daemon machine '
                '(or set SPEEDDIAL_BROWSER_EXECUTABLE) to use the shared browser.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final BrowserSceneCommit? scene = store.currentScene;
    final ui.Image? image = store.currentImage;
    if (store.compositorActive && scene != null) {
      // CDP Input.dispatchTouchEvent / dispatchMouseEvent operate in layout
      // viewport coordinates, while the rendered scene is in visual DIPs scaled
      // by `scene.pageScale` (e.g. ~0.42 on non-responsive desktop pages viewed
      // in mobile mode). Keep tap ripples in visual DIPs so they appear right
      // under the finger, and convert pointer coordinates by `1 / pageScale`.
      Offset visualToCdpCoords(Offset visualPos) {
        final double scale = (store.currentScene?.pageScale ?? 1.0).clamp(
          0.1,
          10.0,
        );
        if ((scale - 1.0).abs() < 0.005) return visualPos;
        return Offset(visualPos.dx / scale, visualPos.dy / scale);
      }

      return Focus(
        focusNode: _viewportFocus,
        onKeyEvent: (FocusNode node, KeyEvent event) =>
            _handleHardwareKey(store, event),
        child: Container(
          color: scheme.surfaceContainerLowest,
          child: BrowserCompositorView(
            store: store,
            offline: offline,
            reduceMotion: reduceMotion,
            onPointerFocus: () {
              if (!_viewportFocus.hasFocus) {
                _viewportFocus.requestFocus();
              }
              _urlFocus.unfocus();
            },
            onTapPage: (Offset p) {
              final bool wasImeFocused = _imeFocus.hasFocus;
              _viewportFocus.requestFocus();
              _urlFocus.unfocus();
              _syncNextRemoteFocus = true;
              _requestKeyboardOnNextFocus = !wasImeFocused;
              _lastLocalImeEditAt = DateTime.fromMillisecondsSinceEpoch(0);
              _ripplePagePoint.value = p;
              if (reduceMotion) {
                _rippleController.value = 1.0;
              } else {
                _rippleController.forward(from: 0);
              }
              final Offset cdp = visualToCdpCoords(p);
              unawaited(
                store
                    .sendPointer(kind: 'tap', x: cdp.dx, y: cdp.dy)
                    .catchError((Object error) {
                      _reportInputError(error);
                    }),
              );
            },
            onSecondaryTapPage: (Offset p) {
              final Offset cdp = visualToCdpCoords(p);
              unawaited(
                store
                    .sendPointer(kind: 'contextMenu', x: cdp.dx, y: cdp.dy)
                    .catchError((Object _) {}),
              );
            },
            onLongPressPage: (Offset p) {
              final Offset cdp = visualToCdpCoords(p);
              unawaited(
                store
                    .sendPointer(kind: 'contextMenu', x: cdp.dx, y: cdp.dy)
                    .catchError((Object _) {}),
              );
            },
            onPassThroughPointer: ({
              required String kind,
              required Offset pagePos,
            }) {
              final Offset cdp = visualToCdpCoords(pagePos);
              unawaited(
                store
                    .sendPointer(kind: kind, x: cdp.dx, y: cdp.dy)
                    .catchError((Object _) {}),
              );
            },
            onPassThroughWheel: ({
              required Offset pagePos,
              required double deltaX,
              required double deltaY,
            }) {
              final Offset cdp = visualToCdpCoords(pagePos);
              _queueScroll(store, cdp, deltaX, deltaY);
            },
            overlay: !offline
                ? IgnorePointer(
                    child: CustomPaint(
                      painter: _AgentRipplePainter(
                        progress: _rippleController,
                        pagePoint: _ripplePagePoint,
                        pageSize: Size(
                          store.frameWidth.toDouble(),
                          store.frameHeight.toDouble(),
                        ),
                        color: scheme.primary,
                      ),
                    ),
                  )
                : null,
          ),
        ),
      );
    }

    if (image == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (error != null) ...<Widget>[
                Icon(Icons.error_outline_rounded, color: scheme.error),
                const SizedBox(height: 8),
                Text(
                  error.toString(),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
                FilledButton.tonal(
                  onPressed: () => unawaited(
                    store
                        .openBrowser(
                          widget.daemonId,
                          autoMobileFit: widget.isMobileLayout,
                        )
                        .catchError((Object _) {}),
                  ),
                  child: const Text('Retry'),
                ),
              ] else ...<Widget>[
                Flame(
                  size: 28,
                  intensity: FlameIntensity.pilot,
                  dormant: offline,
                  steady: reduceMotion || offline,
                ),
                const SizedBox(height: 10),
                Text(
                  offline
                      ? 'Daemon unreachable'
                      : (store.loading
                            ? 'Starting shared browser…'
                            : 'Waiting for browser frame…'),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    // Use the actual decoded image aspect ratio so a frame is never stretched
    // or clipped during a viewport transition.
    final double aspect = image.width / math.max(1, image.height);

    return Focus(
      focusNode: _viewportFocus,
      onKeyEvent: (FocusNode node, KeyEvent event) =>
          _handleHardwareKey(store, event),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          Container(
            color: scheme.surfaceContainerLowest,
            child: LayoutBuilder(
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

                // Maps a screen-space coordinate inside the viewport (accounting
                // for active pinch-zoom & pan) into exact remote page CSS pixels.
                Offset screenToPageCoords(Offset viewportLocal) {
                  final Offset unzoomed =
                      (viewportLocal - _zoomOffset) / _zoomScale;
                  final Offset inImage = unzoomed - fittedOrigin;
                  final double px =
                      (inImage.dx / math.max(1, fitted.width)) *
                      store.frameWidth;
                  final double py =
                      (inImage.dy / math.max(1, fitted.height)) *
                      store.frameHeight;
                  return Offset(
                    px.clamp(0, store.frameWidth.toDouble()),
                    py.clamp(0, store.frameHeight.toDouble()),
                  );
                }

                final Matrix4 transform = Matrix4.identity()
                  ..translateByDouble(_zoomOffset.dx, _zoomOffset.dy, 0, 1)
                  ..scaleByDouble(_zoomScale, _zoomScale, 1, 1);

                return Listener(
                  onPointerDown: (_) {
                    if (offline) return;
                    if (!_viewportFocus.hasFocus) {
                      _viewportFocus.requestFocus();
                    }
                    _urlFocus.unfocus();
                  },
                  onPointerSignal: (PointerSignalEvent signal) {
                    if (offline || signal is! PointerScrollEvent) return;
                    final Offset pagePos = screenToPageCoords(
                      signal.localPosition,
                    );
                    _queueScroll(
                      store,
                      pagePos,
                      signal.scrollDelta.dx,
                      signal.scrollDelta.dy,
                    );
                  },
                  onPointerPanZoomStart: (PointerPanZoomStartEvent event) {
                    _trackpadStartScale = _zoomScale;
                    _trackpadStartOffset = _zoomOffset;
                    _trackpadStartFocal = event.localPosition;
                    _trackpadPinching = false;
                  },
                  onPointerPanZoomUpdate: (PointerPanZoomUpdateEvent event) {
                    if (offline) return;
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
                      final Offset clamped = _clampZoomOffset(
                        rawOffset,
                        nextScale,
                        viewportSize,
                      );
                      setState(() {
                        _zoomScale = nextScale;
                        _zoomOffset = clamped;
                      });
                      return;
                    }

                    if (_zoomScale > 1.02) {
                      final Offset nextOffset = _clampZoomOffset(
                        _zoomOffset + event.localPanDelta,
                        _zoomScale,
                        viewportSize,
                      );
                      if (nextOffset != _zoomOffset) {
                        setState(() => _zoomOffset = nextOffset);
                      }
                      return;
                    }

                    // Normal two-finger laptop trackpad scroll at 1.0x:
                    // localPanDelta matches Flutter's Scrollable sign (fingers
                    // up -> negative dy -> positive scroll deltaY = scroll down).
                    final Offset delta = event.localPanDelta;
                    if (delta == Offset.zero) return;
                    final Offset pagePos = screenToPageCoords(
                      event.localPosition,
                    );
                    _queueScroll(store, pagePos, -delta.dx, -delta.dy);
                  },
                  onPointerPanZoomEnd: (_) {
                    _trackpadPinching = false;
                    if (_zoomScale <= 1.03 &&
                        (_zoomScale != 1.0 || _zoomOffset != Offset.zero)) {
                      _resetZoom();
                    }
                  },
                  child: GestureDetector(
                    key: const Key('browser-viewport-gesture'),
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (TapUpDetails details) {
                      if (offline) return;
                      _viewportFocus.requestFocus();
                      _urlFocus.unfocus();
                      // Tapping the page may focus a different input; allow the
                      // next remote focus event to populate & open the IME bar.
                      _syncNextRemoteFocus = true;
                      _requestKeyboardOnNextFocus = true;
                      _lastLocalImeEditAt = DateTime.fromMillisecondsSinceEpoch(
                        0,
                      );
                      final Offset p = screenToPageCoords(
                        details.localPosition,
                      );
                      // Immediate local ripple feedback while the tap crosses
                      // the relay round-trip.
                      _ripplePagePoint.value = p;
                      if (reduceMotion) {
                        _rippleController.value = 1.0;
                      } else {
                        _rippleController.forward(from: 0);
                      }
                      unawaited(
                        store
                            .sendPointer(kind: 'tap', x: p.dx, y: p.dy)
                            .catchError((Object _) {}),
                      );
                    },
                    onSecondaryTapUp: (TapUpDetails details) {
                      if (offline) return;
                      final Offset p = screenToPageCoords(
                        details.localPosition,
                      );
                      unawaited(
                        store
                            .sendPointer(kind: 'contextMenu', x: p.dx, y: p.dy)
                            .catchError((Object _) {}),
                      );
                    },
                    onLongPressStart: (LongPressStartDetails details) {
                      if (offline) return;
                      final Offset p = screenToPageCoords(
                        details.localPosition,
                      );
                      unawaited(
                        store
                            .sendPointer(kind: 'contextMenu', x: p.dx, y: p.dy)
                            .catchError((Object _) {}),
                      );
                    },
                    onScaleStart: (ScaleStartDetails details) {
                      _gestureKind = details.kind;
                      if (details.kind == PointerDeviceKind.trackpad) {
                        // Handled directly by Listener.onPointerPanZoom*.
                        return;
                      }
                      _gestureStartScale = _zoomScale;
                      _gestureStartOffset = _zoomOffset;
                      _gestureStartFocal = details.localFocalPoint;
                      _gestureWasPinch = details.pointerCount >= 2;
                      _mouseDragging = false;
                      if (!offline &&
                          details.kind == PointerDeviceKind.mouse &&
                          _zoomScale <= 1.02 &&
                          details.pointerCount == 1) {
                        _viewportFocus.requestFocus();
                        _urlFocus.unfocus();
                        _mouseDragging = true;
                        final Offset p = screenToPageCoords(
                          details.localFocalPoint,
                        );
                        _lastMouseDragPagePos = p;
                        unawaited(
                          store
                              .sendPointer(kind: 'down', x: p.dx, y: p.dy)
                              .catchError((Object _) {}),
                        );
                      }
                    },
                    onScaleUpdate: (ScaleUpdateDetails details) {
                      if (offline) return;
                      if (_gestureKind == PointerDeviceKind.trackpad) {
                        return;
                      }
                      if (_mouseDragging) {
                        final Offset p = screenToPageCoords(
                          details.localFocalPoint,
                        );
                        _queueMouseMove(store, p);
                        return;
                      }
                      final bool isPinch =
                          details.pointerCount >= 2 ||
                          (details.scale - 1.0).abs() > 0.01;
                      if (isPinch) {
                        _gestureWasPinch = true;
                        final double nextScale =
                            (_gestureStartScale * details.scale).clamp(
                              1.0,
                              4.0,
                            );
                        // Keep the content point under the fingers anchored.
                        final Offset contentFocal =
                            (_gestureStartFocal - _gestureStartOffset) /
                            _gestureStartScale;
                        final Offset rawOffset =
                            details.localFocalPoint - contentFocal * nextScale;
                        final Offset clamped = _clampZoomOffset(
                          rawOffset,
                          nextScale,
                          viewportSize,
                        );
                        setState(() {
                          _zoomScale = nextScale;
                          _zoomOffset = clamped;
                        });
                        return;
                      }

                      // Single-finger drag: pan smoothly when zoomed in; scroll
                      // the remote page when at 1.0x.
                      if (_zoomScale > 1.02) {
                        if (_gestureWasPinch) {
                          // Re-anchor smoothly if a finger lifted mid-pinch.
                          _gestureWasPinch = false;
                          _gestureStartOffset = _zoomOffset;
                          _gestureStartFocal = details.localFocalPoint;
                          return;
                        }
                        final Offset nextOffset = _clampZoomOffset(
                          _zoomOffset + details.focalPointDelta,
                          _zoomScale,
                          viewportSize,
                        );
                        if (nextOffset != _zoomOffset) {
                          setState(() => _zoomOffset = nextOffset);
                        }
                      } else if (!_gestureWasPinch) {
                        final Offset delta = details.focalPointDelta;
                        if (delta == Offset.zero) return;
                        final Offset pagePos = screenToPageCoords(
                          details.localFocalPoint,
                        );
                        // Natural touch scroll direction: drag up scrolls down.
                        _queueScroll(
                          store,
                          pagePos,
                          -delta.dx * 1.4,
                          -delta.dy * 1.4,
                        );
                      }
                    },
                    onScaleEnd: (_) {
                      final bool wasTrackpad =
                          _gestureKind == PointerDeviceKind.trackpad;
                      _gestureKind = null;
                      if (wasTrackpad) return;
                      if (_mouseDragging) {
                        _mouseDragging = false;
                        _mouseMoveFlushTimer?.cancel();
                        _mouseMoveFlushTimer = null;
                        final Offset? pendingMove = _pendingMouseMovePagePos;
                        _pendingMouseMovePagePos = null;
                        if (pendingMove != null) {
                          unawaited(
                            store
                                .sendPointer(
                                  kind: 'move',
                                  x: pendingMove.dx,
                                  y: pendingMove.dy,
                                )
                                .catchError((Object _) {}),
                          );
                        }
                        unawaited(
                          store
                              .sendPointer(
                                kind: 'up',
                                x: _lastMouseDragPagePos.dx,
                                y: _lastMouseDragPagePos.dy,
                              )
                              .catchError((Object _) {}),
                        );
                        return;
                      }
                      _gestureWasPinch = false;
                      if (_zoomScale <= 1.03 &&
                          (_zoomScale != 1.0 || _zoomOffset != Offset.zero)) {
                        _resetZoom();
                      }
                    },
                    child: ClipRect(
                      child: Transform(
                        transform: transform,
                        child: Center(
                          child: SizedBox(
                            width: fitted.width,
                            height: fitted.height,
                            child: RepaintBoundary(
                              child: Stack(
                                fit: StackFit.expand,
                                children: <Widget>[
                                  RawImage(
                                    image: image,
                                    fit: BoxFit.fill,
                                    filterQuality: FilterQuality.medium,
                                  ),
                                  if (!offline)
                                    IgnorePointer(
                                      child: CustomPaint(
                                        painter: _AgentRipplePainter(
                                          progress: _rippleController,
                                          pagePoint: _ripplePagePoint,
                                          pageSize: Size(
                                            store.frameWidth.toDouble(),
                                            store.frameHeight.toDouble(),
                                          ),
                                          color: scheme.primary,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          if (_zoomScale > 1.03)
            Positioned(
              right: 12,
              bottom: 12,
              child: FilledButton.tonal(
                key: const Key('browser-reset-zoom'),
                onPressed: _resetZoom,
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                ),
                child: Text('${_zoomScale.toStringAsFixed(1)}× · Reset'),
              ),
            ),
          if (offline)
            Positioned.fill(
              child: ColoredBox(
                color: scheme.scrim.withValues(alpha: 0.35),
                child: Center(
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          const Flame(size: 16, dormant: true, steady: true),
                          const SizedBox(width: 8),
                          Text(
                            'Daemon unreachable · Reconnecting…',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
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

class _AttentionBanner extends StatelessWidget {
  const _AttentionBanner({
    required this.attention,
    required this.offline,
    required this.onDone,
    required this.onCancel,
  });

  final BrowserAttention attention;
  final bool offline;
  final VoidCallback onDone;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final SpeedDialColors sdColors = Theme.of(context).speedDialColors;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Color accent = offline
        ? scheme.onSurfaceVariant
        : sdColors.waitingPermission;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.12),
        border: Border(bottom: BorderSide(color: accent.withValues(alpha: 0.4))),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.pan_tool_alt_rounded, size: 18, color: accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              attention.reason,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: offline ? null : onCancel,
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            child: const Text('Cancel'),
          ),
          const SizedBox(width: 4),
          FilledButton(
            key: const Key('browser-attention-done'),
            onPressed: offline ? null : onDone,
            style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
            child: const Text('Done — Hand back'),
          ),
        ],
      ),
    );
  }
}

class _BrowserImeBar extends StatelessWidget {
  const _BrowserImeBar({
    required this.controller,
    required this.focusNode,
    required this.inputFocus,
    required this.onChanged,
    required this.onSubmit,
    required this.onTab,
    required this.onPaste,
    required this.onClose,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final BrowserInputFocus? inputFocus;
  final ValueChanged<String> onChanged;
  final VoidCallback onSubmit;
  final VoidCallback onTab;
  final VoidCallback onPaste;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final SpeedDialColors sdColors = Theme.of(context).speedDialColors;
    final String type = inputFocus?.inputType ?? 'text';
    final bool isPassword = type == 'password';
    final Set<String> acTokens =
        inputFocus?.autocomplete
            ?.toLowerCase()
            .split(RegExp(r'\s+'))
            .where((String t) => t.isNotEmpty)
            .toSet() ??
        const <String>{};
    final bool isEmailOrUsername =
        type == 'email' ||
        acTokens.contains('email') ||
        acTokens.contains('username');
    final TextInputType keyboardType = switch (type) {
      'email' => TextInputType.emailAddress,
      'number' || 'one-time-code' => TextInputType.number,
      'tel' => TextInputType.phone,
      'url' => TextInputType.url,
      'textarea' => TextInputType.multiline,
      _ => isEmailOrUsername ? TextInputType.emailAddress : TextInputType.text,
    };
    final Iterable<String>? autofillHints = switch (type) {
      'email' => const <String>[AutofillHints.email, AutofillHints.username],
      'password' => const <String>[AutofillHints.password],
      'one-time-code' => const <String>[AutofillHints.oneTimeCode],
      'tel' => const <String>[AutofillHints.telephoneNumber],
      'url' => const <String>[AutofillHints.url],
      _ =>
        acTokens.contains('email')
            ? const <String>[AutofillHints.email, AutofillHints.username]
            : acTokens.contains('username')
            ? const <String>[AutofillHints.username, AutofillHints.email]
            : acTokens.contains('current-password')
            ? const <String>[AutofillHints.password]
            : acTokens.contains('new-password')
            ? const <String>[AutofillHints.newPassword]
            : acTokens.contains('one-time-code')
            ? const <String>[AutofillHints.oneTimeCode]
            : null,
    };

    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
        decoration: BoxDecoration(
          color: scheme.surfaceContainer,
          border: Border(top: BorderSide(color: sdColors.border)),
        ),
        child: AutofillGroup(
          child: Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const Key('browser-ime-field'),
                  controller: controller,
                  focusNode: focusNode,
                  obscureText: isPassword,
                  autocorrect:
                      !isPassword && type != 'url' && !isEmailOrUsername,
                  enableSuggestions: !isPassword,
                  keyboardType: keyboardType,
                  autofillHints: autofillHints,
                  textInputAction: TextInputAction.done,
                  maxLines: type == 'textarea' ? 3 : 1,
                  minLines: 1,
                  decoration: InputDecoration(
                    hintText:
                        inputFocus?.placeholder ??
                        (isPassword ? 'Password…' : 'Type into page…'),
                    isDense: true,
                    filled: true,
                    fillColor: scheme.surface,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  onChanged: onChanged,
                  onSubmitted: (_) => onSubmit(),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: 'Tab',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.keyboard_tab_rounded, size: 18),
                onPressed: onTab,
              ),
              IconButton(
                tooltip: 'Paste',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.content_paste_rounded, size: 18),
                onPressed: onPaste,
              ),
              IconButton(
                tooltip: 'Submit (Enter)',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.keyboard_return_rounded, size: 18),
                onPressed: onSubmit,
              ),
              IconButton(
                tooltip: 'Hide keyboard bar',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.keyboard_hide_rounded, size: 18),
                onPressed: onClose,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AgentRipplePainter extends CustomPainter {
  _AgentRipplePainter({
    required this.progress,
    required this.pagePoint,
    required this.pageSize,
    required this.color,
  }) : super(repaint: Listenable.merge(<Listenable>[progress, pagePoint]));

  final Animation<double> progress;
  final ValueListenable<Offset?> pagePoint;
  final Size pageSize;
  final Color color;

  final Paint _strokePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2.0;

  @override
  void paint(Canvas canvas, Size size) {
    final Offset? pt = pagePoint.value;
    final double t = progress.value;
    if (pt == null ||
        t <= 0 ||
        t >= 1 ||
        pageSize.width <= 0 ||
        pageSize.height <= 0) {
      return;
    }
    final double eased = Curves.easeOut.transform(t);
    final Offset center = Offset(
      (pt.dx / pageSize.width) * size.width,
      (pt.dy / pageSize.height) * size.height,
    );
    _strokePaint.color = color.withValues(alpha: (1 - eased) * 0.85);
    canvas.drawCircle(center, 6 + eased * 22, _strokePaint);
  }

  @override
  bool shouldRepaint(_AgentRipplePainter oldDelegate) =>
      oldDelegate.pagePoint != pagePoint ||
      oldDelegate.pageSize != pageSize ||
      oldDelegate.color != color;
}

int _hardwareModifiers() {
  final Set<LogicalKeyboardKey> pressed =
      HardwareKeyboard.instance.logicalKeysPressed;
  int mods = 0;
  if (pressed.contains(LogicalKeyboardKey.altLeft) ||
      pressed.contains(LogicalKeyboardKey.altRight)) {
    mods |= 1;
  }
  if (pressed.contains(LogicalKeyboardKey.controlLeft) ||
      pressed.contains(LogicalKeyboardKey.controlRight)) {
    mods |= 2;
  }
  if (pressed.contains(LogicalKeyboardKey.metaLeft) ||
      pressed.contains(LogicalKeyboardKey.metaRight)) {
    mods |= 4;
  }
  if (pressed.contains(LogicalKeyboardKey.shiftLeft) ||
      pressed.contains(LogicalKeyboardKey.shiftRight)) {
    mods |= 8;
  }
  return mods;
}

String? _cdpKeyName(LogicalKeyboardKey key) {
  if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
    return 'Enter';
  }
  if (key == LogicalKeyboardKey.backspace) return 'Backspace';
  if (key == LogicalKeyboardKey.tab) return 'Tab';
  if (key == LogicalKeyboardKey.escape) return 'Escape';
  if (key == LogicalKeyboardKey.delete) return 'Delete';
  if (key == LogicalKeyboardKey.arrowUp) return 'ArrowUp';
  if (key == LogicalKeyboardKey.arrowDown) return 'ArrowDown';
  if (key == LogicalKeyboardKey.arrowLeft) return 'ArrowLeft';
  if (key == LogicalKeyboardKey.arrowRight) return 'ArrowRight';
  if (key == LogicalKeyboardKey.home) return 'Home';
  if (key == LogicalKeyboardKey.end) return 'End';
  if (key == LogicalKeyboardKey.pageUp) return 'PageUp';
  if (key == LogicalKeyboardKey.pageDown) return 'PageDown';
  return null;
}

int? _windowsVirtualKeyCode(LogicalKeyboardKey key) {
  if (key == LogicalKeyboardKey.backspace) return 8;
  if (key == LogicalKeyboardKey.tab) return 9;
  if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
    return 13;
  }
  if (key == LogicalKeyboardKey.escape) return 27;
  if (key == LogicalKeyboardKey.pageUp) return 33;
  if (key == LogicalKeyboardKey.pageDown) return 34;
  if (key == LogicalKeyboardKey.end) return 35;
  if (key == LogicalKeyboardKey.home) return 36;
  if (key == LogicalKeyboardKey.arrowLeft) return 37;
  if (key == LogicalKeyboardKey.arrowUp) return 38;
  if (key == LogicalKeyboardKey.arrowRight) return 39;
  if (key == LogicalKeyboardKey.arrowDown) return 40;
  if (key == LogicalKeyboardKey.delete) return 46;
  return null;
}
