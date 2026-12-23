import 'dart:async';
import 'dart:ui' show FlutterView;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Recovers from phantom Android keyboard insets left behind when no editable
/// text input has focus.
///
/// The primary Android fix lives in `ImeInsetsSynchronizer` (which replaces
/// Flutter's API 30+ `ImeSyncDeferringInsetsCallback` and resyncs insets on
/// foreground/focus). This widget catches the remaining OS-level case where
/// Android's `InsetsController` itself keeps reporting a non-zero IME inset
/// after returning from Recent apps or dismissing a route.
class ImeInsetsGuard extends StatefulWidget {
  const ImeInsetsGuard({
    super.key,
    required this.child,
    this.settleDelay = const Duration(milliseconds: 500),
    this.channel = defaultChannel,
  });

  static const MethodChannel defaultChannel = MethodChannel(
    'sh.speeddial/insets',
  );

  final Widget child;
  final Duration settleDelay;
  final MethodChannel channel;

  @override
  State<ImeInsetsGuard> createState() => _ImeInsetsGuardState();
}

class _ImeInsetsGuardState extends State<ImeInsetsGuard>
    with WidgetsBindingObserver {
  Timer? _timer;
  double _lastBottomInset = 0;
  bool _clearedCurrentStale = false;

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addListener(_onFocusChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _evaluate());
  }

  @override
  void dispose() {
    _timer?.cancel();
    FocusManager.instance.removeListener(_onFocusChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    _evaluate();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _clearedCurrentStale = false;
      _evaluate();
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _onFocusChanged() {
    _evaluate();
  }

  double _bottomViewInset() {
    final FlutterView? view = View.maybeOf(context);
    return view?.viewInsets.bottom ?? 0;
  }

  bool _hasFocusedTextInput() {
    final BuildContext? focusContext =
        FocusManager.instance.primaryFocus?.context;
    if (focusContext == null) return false;
    final EditableTextState? editable = focusContext
        .findAncestorStateOfType<EditableTextState>();
    return editable != null && !editable.widget.readOnly;
  }

  bool _isForeground() {
    final AppLifecycleState? state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  void _evaluate() {
    if (!mounted || !_isAndroid) return;
    final double inset = _bottomViewInset();
    final bool insetChanged = inset != _lastBottomInset;
    _lastBottomInset = inset;
    if (inset <= 0 || _hasFocusedTextInput()) {
      _timer?.cancel();
      _timer = null;
      _clearedCurrentStale = false;
      return;
    }
    if (!_isForeground()) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    if (insetChanged) {
      // Wait for an active keyboard animation (or newly-stuck inset) to settle.
      _clearedCurrentStale = false;
      _timer?.cancel();
      _timer = null;
    }
    if (_clearedCurrentStale || _timer != null) return;
    _timer = Timer(widget.settleDelay, _onSettleTimer);
  }

  void _onSettleTimer() {
    _timer = null;
    if (!mounted || !_isAndroid || !_isForeground()) return;
    if (_bottomViewInset() <= 0 || _hasFocusedTextInput()) {
      _clearedCurrentStale = false;
      return;
    }
    _clearedCurrentStale = true;
    unawaited(_clearStaleIme());
  }

  Future<void> _clearStaleIme() async {
    try {
      await widget.channel.invokeMethod<void>('clearStaleIme');
    } on MissingPluginException {
      // No native handler registered (for example in widget tests).
    } on PlatformException {
      // Best-effort recovery; never surface an error during window teardown.
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
