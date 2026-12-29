import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../scope.dart';
import '../state/browser_store.dart';
import '../state/notes_store.dart';
import '../state/settings_store.dart';
import '../theme.dart';
import 'browser/browser_pane.dart';
import 'buddy/buddy_call_view.dart';
import 'buddy/buddy_chat_pane.dart';
import 'buddy/buddy_right_panel.dart';
import 'chat/chat_pane.dart';
import 'chat/typed_text.dart';
import 'connection_status_indicator.dart';
import 'home/home_chip.dart';
import 'home/home_pane.dart';
import 'left/left_rail.dart';
import 'native_title_bar.dart';
import 'session_title_dialog.dart';
import 'title_marquee.dart';
import 'right/right_panel.dart';
import 'toast.dart';
import 'touch_slop.dart';
import 'pull_request_drop_region.dart';

/// Width at which the three-column desktop layout kicks in.
const double kDesktopBreakpoint = 1000;
const double _initialLeftRailWidth = 280;
const double _minimumLeftRailWidth = 240;
const double _maximumLeftRailWidth = 480;
const double _leftRailHandleWidth = 8;
const double _rightPanelWidth = 360;
const double _initialBrowserWidth = 480;
const double _minimumBrowserWidth = 360;
const double _maximumBrowserWidth = 900;
const double _minimumChatWidth = 320;

/// SpeedDial shell: three-column responsive control surface. Wide layouts get
/// left rail + chat + right panel in a row; narrow layouts get chat
/// full-screen with the rail in a drawer and the right panel in a bottom
/// sheet.
///
/// Android 15+ enforces edge-to-edge, so system bars overlay the app: pane
/// backgrounds deliberately extend under them (the drawer sliding under the
/// status bar is part of the look) while interactive content is padded off
/// the top/bottom insets — here for the bars/top bar, and inside the panes
/// ([LeftRail]'s bottom action, [ChatPane]'s composer, [RightPanel]'s root)
/// for everything that touches the bottom edge.
class SpeedDialShell extends StatelessWidget {
  const SpeedDialShell({super.key, this.nativeTitleBar});

  /// The GTK header bar on Linux; when set, it replaces the Flutter top bar.
  final NativeTitleBar? nativeTitleBar;

  @override
  Widget build(BuildContext context) {
    // System bars stay transparent; icon brightness follows the active
    // theme so icons stay legible in both light and dark mode. The narrow
    // AppBar sets this for itself, but the wide layout has no AppBar.
    final Brightness icons = Theme.of(context).brightness == Brightness.dark
        ? Brightness.light
        : Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: icons,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarIconBrightness: icons,
      ),
      child: PullRequestDropRegion(
        child: Stack(
          children: <Widget>[
            _Shell(nativeTitleBar: nativeTitleBar),
            const _FloatingShare(),
            const PullRequestMatches(),
          ],
        ),
      ),
    );
  }
}

/// The floating card for a shared or floated file. It starts in the top
/// right corner; drag it anywhere on screen so it never hides what you need.
/// The spot it is dropped at holds for later files too.
class _FloatingShare extends StatefulWidget {
  const _FloatingShare();

  @override
  State<_FloatingShare> createState() => _FloatingShareState();
}

class _FloatingShareState extends State<_FloatingShare> {
  static const double _margin = 8;

  final GlobalKey _cardKey = GlobalKey();

  /// How far the card has been dragged from its top-right home.
  Offset _offset = Offset.zero;
  bool _dragging = false;

  /// Where the pointer went down and where the card was then, so the card
  /// stays under the pointer instead of lagging by the drag slop.
  Offset _grabPointer = Offset.zero;
  Offset _grabOffset = Offset.zero;

  /// Keeps the whole card inside the window (less safe-area insets).
  Offset _clamp(Offset offset, Size screen, EdgeInsets padding) {
    final RenderBox? box =
        _cardKey.currentContext?.findRenderObject() as RenderBox?;
    final Size card = box != null && box.hasSize ? box.size : Size.zero;
    final double maxLeft = math.max(
      0,
      screen.width - padding.horizontal - card.width - _margin * 2,
    );
    final double maxDown = math.max(
      0,
      screen.height - padding.vertical - card.height - _margin * 2,
    );
    return Offset(
      offset.dx.clamp(-maxLeft, 0).toDouble(),
      offset.dy.clamp(0, maxDown).toDouble(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final Size screen = MediaQuery.sizeOf(context);
    final EdgeInsets padding = MediaQuery.paddingOf(context);
    final bool reduceMotion = MediaQuery.disableAnimationsOf(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[data.shares, data.selection]),
      builder: (BuildContext context, Widget? _) {
        final OutgoingAttachment? file = data.shares.pending;
        final String? error = data.shares.error;
        if (file == null && error == null) return const SizedBox.shrink();
        final String? daemonId = data.selection.selectedDaemonId;
        final String? sessionId = data.selection.selectedSessionId;
        final String? buddyId = data.selection.selectedBuddyId;
        final String? targetId = sessionId ??
            (buddyId != null ? 'buddy:$buddyId' : null);
        final bool isBuddyTarget = sessionId == null && buddyId != null;
        final bool canAttach =
            file != null &&
            daemonId != null &&
            targetId != null &&
            !data.shares.creating;
        // A shrunk window may leave the card partly off screen; pull it back.
        final Offset offset = _clamp(_offset, screen, padding);
        return Positioned(
          top: padding.top + _margin + offset.dy,
          right: padding.right + _margin - offset.dx,
          child: MouseRegion(
            cursor: _dragging
                ? SystemMouseCursors.grabbing
                : SystemMouseCursors.grab,
            child: GestureDetector(
              key: const Key('shared-file-drag'),
              onPanDown: (DragDownDetails details) {
                _grabPointer = details.globalPosition;
                _grabOffset = offset;
              },
              onPanStart: (DragStartDetails _) =>
                  setState(() => _dragging = true),
              onPanUpdate: (DragUpdateDetails details) => setState(
                () => _offset = _clamp(
                  _grabOffset + details.globalPosition - _grabPointer,
                  screen,
                  padding,
                ),
              ),
              onPanEnd: (DragEndDetails _) => setState(() => _dragging = false),
              onPanCancel: () => setState(() => _dragging = false),
              child: ConstrainedBox(
                key: _cardKey,
                constraints: BoxConstraints(
                  maxWidth: (screen.width - 16).clamp(0, 300),
                ),
                child: Material(
                  // Lifted a little higher while it is being carried.
                  elevation: _dragging ? 14 : 8,
                  animationDuration: reduceMotion
                      ? Duration.zero
                      : kThemeChangeDuration,
                  color: Theme.of(context).colorScheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(12),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 4, 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            const Icon(Icons.attach_file, size: 18),
                            const SizedBox(width: 5),
                            Expanded(
                              child: Text(
                                file?.name ?? 'Share failed',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            IconButton(
                              key: const Key('cancel-shared-file'),
                              tooltip: 'Dismiss shared file',
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.close, size: 18),
                              onPressed: data.shares.cancel,
                            ),
                          ],
                        ),
                        if (error != null)
                          Text(
                            error,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        if (data.shares.creating)
                          const LinearProgressIndicator()
                        else if (file != null)
                          Align(
                            alignment: Alignment.centerRight,
                            child: TextButton.icon(
                              key: const Key('attach-shared-file'),
                              onPressed: canAttach
                                  ? () => data.shares.attachTo(
                                      daemonId,
                                      targetId,
                                    )
                                  : null,
                              icon: const Icon(Icons.add, size: 18),
                              label: Text(
                                canAttach
                                    ? (isBuddyTarget
                                          ? 'Attach to Buddy'
                                          : 'Attach to session')
                                    : 'Open a session to attach',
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
        );
      },
    );
  }
}

class _Shell extends StatefulWidget {
  const _Shell({required this.nativeTitleBar});

  final NativeTitleBar? nativeTitleBar;

  @override
  State<_Shell> createState() => _ShellState();
}

class _ShellState extends State<_Shell> {
  bool _leftOpen = true;
  bool _rightOpen = true;

  /// Which layout the last build chose; native title bar presses act on it.
  bool _wide = true;
  double _leftRailWidth = _initialLeftRailWidth;
  double? _resizeStartX;
  double? _resizeStartWidth;
  double _browserWidth = _initialBrowserWidth;
  double? _browserResizeStartX;
  double? _browserResizeStartWidth;
  final GlobalKey<ScaffoldState> _narrowScaffoldKey =
      GlobalKey<ScaffoldState>();
  final FocusNode _composerFocusNode = FocusNode();

  /// Keeps the chat pane's element (and therefore its session watch, cache
  /// and composer draft) alive across wide↔narrow layout switches. Without
  /// it the pane remounts on every resize and a freshly recreated watch can
  /// be unwound by the old pane's `dispose` running later in the same
  /// frame, leaving the timeline empty.
  final GlobalKey _chatPaneKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    widget.nativeTitleBar?.onAction = _onNativeAction;
  }

  @override
  void didUpdateWidget(_Shell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nativeTitleBar != widget.nativeTitleBar) {
      oldWidget.nativeTitleBar?.onAction = null;
      widget.nativeTitleBar?.onAction = _onNativeAction;
    }
  }

  @override
  void dispose() {
    widget.nativeTitleBar?.onAction = null;
    _composerFocusNode.dispose();
    super.dispose();
  }

  void _onNativeAction(NativeTitleBarAction action) {
    switch (action) {
      case NativeTitleBarAction.toggleLeft:
        if (_wide) {
          setState(() => _leftOpen = !_leftOpen);
          return;
        }
        final ScaffoldState? scaffold = _narrowScaffoldKey.currentState;
        if (scaffold == null) return;
        if (scaffold.isDrawerOpen) {
          scaffold.closeDrawer();
        } else {
          scaffold.openDrawer();
        }
      case NativeTitleBarAction.toggleRight:
        if (_wide) {
          setState(() => _rightOpen = !_rightOpen);
        } else {
          _openRightSheet(context);
        }
      case NativeTitleBarAction.cycleTheme:
        unawaited(_cycleThemeMode(context));
      case NativeTitleBarAction.goHome:
        AppScope.of(context).selection.goHome();
        final ScaffoldState? scaffold = _narrowScaffoldKey.currentState;
        if (scaffold != null && scaffold.isDrawerOpen) {
          scaffold.closeDrawer();
        }
    }
  }

  void _onSessionCreated() {
    final ScaffoldState? scaffold = _narrowScaffoldKey.currentState;
    if (scaffold != null && scaffold.isDrawerOpen) {
      scaffold.closeDrawer();
    }
    _composerFocusNode.requestFocus();
  }

  double _constrainLeftRailWidth(double width, double availableWidth) {
    final double rightWidth = _rightOpen ? _rightPanelWidth + 1 : 0;
    final double maximumForLayout =
        (availableWidth - rightWidth - _leftRailHandleWidth - _minimumChatWidth)
            .clamp(_minimumLeftRailWidth, _maximumLeftRailWidth);
    return width.clamp(_minimumLeftRailWidth, maximumForLayout);
  }

  void _startLeftRailResize(DragDownDetails details, double availableWidth) {
    _resizeStartX = details.globalPosition.dx;
    _resizeStartWidth = _constrainLeftRailWidth(_leftRailWidth, availableWidth);
  }

  void _updateLeftRailResize(DragUpdateDetails details, double availableWidth) {
    final double? startX = _resizeStartX;
    final double? startWidth = _resizeStartWidth;
    if (startX == null || startWidth == null) return;
    final double direction = Directionality.of(context) == TextDirection.ltr
        ? 1
        : -1;
    final double proposedWidth =
        startWidth + (details.globalPosition.dx - startX) * direction;
    setState(
      () => _leftRailWidth = _constrainLeftRailWidth(
        proposedWidth,
        availableWidth,
      ),
    );
  }

  void _endLeftRailResize() {
    _resizeStartX = null;
    _resizeStartWidth = null;
  }

  @override
  Widget build(BuildContext context) {
    final NativeTitleBar? nativeTitleBar = widget.nativeTitleBar;
    final Widget layout = _buildLayout(context, nativeTitleBar == null);
    if (nativeTitleBar == null) return layout;
    return _NativeTitleBarSync(
      bar: nativeTitleBar,
      leftOpen: _wide && _leftOpen,
      rightOpen: _wide && _rightOpen,
      child: layout,
    );
  }

  Widget _buildLayout(BuildContext context, bool flutterTopBar) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool wide = constraints.maxWidth >= kDesktopBreakpoint;
        if (widget.nativeTitleBar != null && wide != _wide) {
          // The native bar's toggle state depends on the layout; resync it
          // after this frame rather than mid-layout.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) setState(() {});
          });
        }
        _wide = wide;
        if (wide) {
          return Scaffold(
            body: Column(
              children: <Widget>[
                if (flutterTopBar)
                  _DesktopTopBar(
                    leftOpen: _leftOpen,
                    rightOpen: _rightOpen,
                    onToggleLeft: () => setState(() => _leftOpen = !_leftOpen),
                    onToggleRight: () =>
                        setState(() => _rightOpen = !_rightOpen),
                  ),
                Expanded(
                  // Side insets only (landscape cutouts); the top bar handles
                  // the top inset itself and the panes pad their own bottoms.
                  child: SafeArea(
                    top: false,
                    bottom: false,
                    child: LayoutBuilder(
                      builder:
                          (BuildContext context, BoxConstraints paneBounds) {
                            final double availableWidth = paneBounds.maxWidth;
                            final AppData data = AppScope.of(context);
                            return ListenableBuilder(
                              listenable: data.browser,
                              builder: (BuildContext context, Widget? _) {
                                final String? browserDaemonId =
                                    data.browser.openDaemonId;
                                final bool browserOpen =
                                    browserDaemonId != null;
                                final bool browserExpanded =
                                    browserOpen && data.browser.expanded;
                                return Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: <Widget>[
                                    if (_leftOpen)
                                      SizedBox(
                                        width: _constrainLeftRailWidth(
                                          _leftRailWidth,
                                          availableWidth,
                                        ),
                                        child: LeftRail(
                                          onSessionCreated: _onSessionCreated,
                                        ),
                                      ),
                                    if (_leftOpen)
                                      MouseRegion(
                                        cursor: SystemMouseCursors.resizeColumn,
                                        child: GestureDetector(
                                          key: const Key(
                                            'left-rail-resize-handle',
                                          ),
                                          behavior: HitTestBehavior.opaque,
                                          onHorizontalDragDown:
                                              (DragDownDetails details) =>
                                                  _startLeftRailResize(
                                                    details,
                                                    availableWidth,
                                                  ),
                                          onHorizontalDragUpdate:
                                              (DragUpdateDetails details) =>
                                                  _updateLeftRailResize(
                                                    details,
                                                    availableWidth,
                                                  ),
                                          onHorizontalDragEnd:
                                              (DragEndDetails _) =>
                                                  _endLeftRailResize(),
                                          onHorizontalDragCancel:
                                              _endLeftRailResize,
                                          child: const VerticalDivider(
                                            width: _leftRailHandleWidth,
                                            thickness: 1,
                                          ),
                                        ),
                                      ),
                                    if (browserExpanded)
                                      Expanded(
                                        child: BrowserPane(
                                          key: ValueKey<String>(
                                            'browser-pane:$browserDaemonId',
                                          ),
                                          daemonId: browserDaemonId,
                                          isMobileLayout: false,
                                        ),
                                      )
                                    else ...<Widget>[
                                      Expanded(
                                        child: _CenterPane(
                                          chatPaneKey: _chatPaneKey,
                                          composerFocusNode: _composerFocusNode,
                                          onOpenWatchers: () {
                                            if (!_rightOpen) {
                                              setState(() => _rightOpen = true);
                                            }
                                          },
                                        ),
                                      ),
                                      if (browserOpen) ...<Widget>[
                                        MouseRegion(
                                          cursor:
                                              SystemMouseCursors.resizeColumn,
                                          child: GestureDetector(
                                            key: const Key(
                                              'browser-resize-handle',
                                            ),
                                            behavior: HitTestBehavior.opaque,
                                            onHorizontalDragDown:
                                                (DragDownDetails details) {
                                                  _browserResizeStartX = details
                                                      .globalPosition
                                                      .dx;
                                                  _browserResizeStartWidth =
                                                      _constrainBrowserWidth(
                                                        _browserWidth,
                                                        availableWidth,
                                                      );
                                                },
                                            onHorizontalDragUpdate:
                                                (DragUpdateDetails details) {
                                                  final double? startX =
                                                      _browserResizeStartX;
                                                  final double? startW =
                                                      _browserResizeStartWidth;
                                                  if (startX == null ||
                                                      startW == null) {
                                                    return;
                                                  }
                                                  final double next =
                                                      _constrainBrowserWidth(
                                                        startW -
                                                            (details
                                                                    .globalPosition
                                                                    .dx -
                                                                startX),
                                                        availableWidth,
                                                      );
                                                  if (next != _browserWidth) {
                                                    setState(
                                                      () =>
                                                          _browserWidth = next,
                                                    );
                                                  }
                                                },
                                            onHorizontalDragEnd: (_) {
                                              _browserResizeStartX = null;
                                              _browserResizeStartWidth = null;
                                            },
                                            onHorizontalDragCancel: () {
                                              _browserResizeStartX = null;
                                              _browserResizeStartWidth = null;
                                            },
                                            child: const VerticalDivider(
                                              width: _leftRailHandleWidth,
                                              thickness: 1,
                                            ),
                                          ),
                                        ),
                                        SizedBox(
                                          width: _constrainBrowserWidth(
                                            _browserWidth,
                                            availableWidth,
                                          ),
                                          child: BrowserPane(
                                            key: ValueKey<String>(
                                              'browser-pane:$browserDaemonId',
                                            ),
                                            daemonId: browserDaemonId,
                                            isMobileLayout: false,
                                          ),
                                        ),
                                      ],
                                    ],
                                    if (_rightOpen && !browserExpanded)
                                      const VerticalDivider(
                                        width: 1,
                                        thickness: 1,
                                      ),
                                    if (_rightOpen && !browserExpanded)
                                      const SizedBox(
                                        width: _rightPanelWidth,
                                        child: _RightPaneSlot(),
                                      ),
                                  ],
                                );
                              },
                            );
                          },
                    ),
                  ),
                ),
              ],
            ),
          );
        }
        // The drawer swipe covers the whole screen and its recognizer sits
        // ahead of the chat's in the gesture arena, so on equal slop it wins
        // every sideways drag. The chat gets a shorter slop so wide tables
        // and code blocks scroll; the drawer keeps the default, which still
        // ties (and so beats) text selection's fixed touch drag.
        final double? deviceSlop = MediaQuery.gestureSettingsOf(context)
            .touchSlop;
        final double chatSlop = math.min(
          deviceSlop ?? kTouchSlop,
          kTouchSlop / 2,
        );
        final bool keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
        final BrowserStore browserStore = AppScope.of(context).browser;
        return ListenableBuilder(
          listenable: browserStore,
          builder: (BuildContext context, Widget? _) {
            final String? browserDaemonId = browserStore.openDaemonId;
            final bool browserOpen = browserDaemonId != null;
            return TouchSlop(
              slop: kTouchSlop,
              child: Scaffold(
                key: _narrowScaffoldKey,
                // Disable full-screen drawer drag while the browser is open so
                // horizontal scrolling, panning, and pinch-zoom never fight the
                // SpeedDial navigation drawer.
                drawerEnableOpenDragGesture: !browserOpen,
                drawerEdgeDragWidth: browserOpen ? 0 : constraints.maxWidth,
                appBar: flutterTopBar
                    ? AppBar(
                        titleSpacing: 4,
                        leading: IconButton(
                          tooltip: 'Open navigation menu',
                          icon: const Icon(Icons.menu),
                          onPressed: () =>
                              _narrowScaffoldKey.currentState?.openDrawer(),
                        ),
                        title: const _TopBarTitle(expandable: true),
                        actions: <Widget>[
                          const _DaemonStatusChip(),
                          _BrowserButton(
                            compact: true,
                            onPressed: () => _openOrToggleBrowser(context),
                          ),
                          const _ThemeModeButton(),
                          IconButton(
                            tooltip: 'Open notes',
                            visualDensity: VisualDensity.compact,
                            icon: const _NotesIcon(),
                            onPressed: () => _openRightSheet(context),
                          ),
                        ],
                      )
                    : null,
                // The drawer surface extends under the status bar; only its
                // content is padded down.
                drawer: Drawer(
                  child: SafeArea(
                    bottom: false,
                    left: false,
                    right: false,
                    child: TouchSlop(
                      slop: deviceSlop,
                      child: LeftRail(onSessionCreated: _onSessionCreated),
                    ),
                  ),
                ),
                body: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    TouchSlop(
                      slop: chatSlop,
                      child: _CenterPane(
                        chatPaneKey: _chatPaneKey,
                        composerFocusNode: _composerFocusNode,
                        mobileHomeChip: flutterTopBar && !keyboardOpen
                            ? const MobileHomeChip()
                            : null,
                        onOpenWatchers: () =>
                            _openRightSheet(context, initialBuddyTab: 1),
                      ),
                    ),
                    if (browserDaemonId != null)
                      PopScope(
                        canPop: false,
                        onPopInvokedWithResult: (bool didPop, Object? _) {
                          if (!didPop) {
                            unawaited(browserStore.closeBrowser());
                          }
                        },
                        child: BrowserPane(
                          key: ValueKey<String>(
                            'mobile-browser:$browserDaemonId',
                          ),
                          daemonId: browserDaemonId,
                          isMobileLayout: true,
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  double _constrainBrowserWidth(double desired, double availableWidth) {
    final double leftSpace = _leftOpen ? _leftRailWidth + _leftRailHandleWidth : 0;
    final double rightSpace = _rightOpen ? _rightPanelWidth + 1 : 0;
    final double maxAllowed = math.min(
      _maximumBrowserWidth,
      math.max(_minimumBrowserWidth, availableWidth - leftSpace - rightSpace - _minimumChatWidth),
    );
    return desired.clamp(_minimumBrowserWidth, maxAllowed).toDouble();
  }

  void _openOrToggleBrowser(BuildContext context) {
    final AppData data = AppScope.of(context);
    if (data.browser.isOpen) {
      unawaited(data.browser.closeBrowser());
      return;
    }
    final String? daemonId =
        data.selection.selectedDaemonId ??
        (data.connections.activeEndpoints.isNotEmpty
            ? data.connections.activeEndpoints.first.id
            : null);
    if (daemonId == null) {
      showToast(context, 'Connect a daemon to open the browser');
      return;
    }
    final Size size = MediaQuery.sizeOf(context);
    final bool mobile = size.width < kDesktopBreakpoint;
    final double dpr = MediaQuery.devicePixelRatioOf(context);
    unawaited(
      data.browser
          .openBrowser(
            daemonId,
            autoMobileFit: mobile,
            mobileWidth: mobile ? size.width.round() : null,
            mobileHeight: mobile ? math.max(520, (size.height - 190).round()) : null,
            devicePixelRatio: dpr,
          )
          .catchError((Object error) {
            if (context.mounted) {
              showToast(
                context,
                'Could not open browser: $error',
                tone: ToastTone.error,
              );
            }
          }),
    );
  }

  void _openRightSheet(BuildContext context, {int initialBuddyTab = 0}) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      // The modal route doesn't consume the keyboard's viewInsets, so pad
      // the sheet here (same as the new-session sheet in left_rail.dart):
      // the note fields ride up above the keyboard.
      builder: (BuildContext context) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.75,
          child: _RightPaneSlot(initialBuddyTab: initialBuddyTab),
        ),
      ),
    );
  }
}

class _CenterPane extends StatelessWidget {
  const _CenterPane({
    required this.chatPaneKey,
    required this.composerFocusNode,
    required this.onOpenWatchers,
    this.mobileHomeChip,
  });

  final GlobalKey chatPaneKey;
  final FocusNode composerFocusNode;
  final VoidCallback onOpenWatchers;
  final Widget? mobileHomeChip;

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    return Column(
      children: <Widget>[
        const ActiveBuddyCallStrip(),
        Expanded(
          child: ListenableBuilder(
            listenable: data.selection,
            builder: (BuildContext context, Widget? _) {
              final String? daemonId = data.selection.selectedDaemonId;
              final String? buddyId = data.selection.selectedBuddyId;
              if (daemonId != null && buddyId != null) {
                return BuddyChatPane(
                  key: ValueKey<String>('buddy-chat:$daemonId:$buddyId'),
                  daemonId: daemonId,
                  buddyId: buddyId,
                  onOpenWatchers: onOpenWatchers,
                  mobileHomeChip: mobileHomeChip,
                );
              }
              return ChatPane(
                key: chatPaneKey,
                composerFocusNode: composerFocusNode,
                mobileHomeChip: mobileHomeChip,
              );
            },
          ),
        ),
      ],
    );
  }
}

class _RightPaneSlot extends StatelessWidget {
  const _RightPaneSlot({this.initialBuddyTab = 0});

  final int initialBuddyTab;

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    return ListenableBuilder(
      listenable: data.selection,
      builder: (BuildContext context, Widget? _) {
        final String? daemonId = data.selection.selectedDaemonId;
        final String? buddyId = data.selection.selectedBuddyId;
        if (daemonId != null && buddyId != null) {
          return BuddyRightPanel(
            key: ValueKey<String>('buddy-right:$daemonId:$buddyId'),
            daemonId: daemonId,
            buddyId: buddyId,
            initialTab: initialBuddyTab,
          );
        }
        return const RightPanel();
      },
    );
  }
}

/// The right-panel toggle icon: shows Buddy memos/watchers badge when a Buddy
/// is selected, or the open session notes badge otherwise.
class _NotesIcon extends StatelessWidget {
  const _NotesIcon();

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final NotesStore notes = data.notes;
    for (final DaemonEndpoint endpoint in data.connections.activeEndpoints) {
      notes.ensureLoaded(endpoint.id);
    }
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.selection,
        data.buddies,
        notes,
      ]),
      builder: (BuildContext context, Widget? _) {
        final String? daemonId = data.selection.selectedDaemonId;
        final String? buddyId = data.selection.selectedBuddyId;
        if (daemonId != null && buddyId != null) {
          final Buddy? buddy = data.buddies.buddyById(daemonId, buddyId);
          final int pending = buddy?.pendingWatcherApprovals ?? 0;
          return Badge(
            isLabelVisible: pending > 0,
            label: Text('$pending'),
            child: const Icon(Icons.layers_outlined),
          );
        }
        final int open = notes.openCount;
        return Badge(
          isLabelVisible: open > 0,
          label: Text('$open'),
          child: const Icon(Icons.checklist_rounded),
        );
      },
    );
  }
}

class _DesktopTopBar extends StatelessWidget {
  const _DesktopTopBar({
    required this.leftOpen,
    required this.rightOpen,
    required this.onToggleLeft,
    required this.onToggleRight,
  });

  final bool leftOpen;
  final bool rightOpen;
  final VoidCallback onToggleLeft;
  final VoidCallback onToggleRight;

  @override
  Widget build(BuildContext context) {
    final TextTheme textTheme = Theme.of(context).textTheme;
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        border: Border(
          bottom: BorderSide(color: context.speedDialColors.border),
        ),
      ),
      // The bar's surface extends under the status bar (edge-to-edge); the
      // content sits below it.
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: 48,
          child: Row(
            children: <Widget>[
              IconButton(
                tooltip: 'Toggle left rail',
                icon: Icon(leftOpen ? Icons.menu_open : Icons.menu),
                onPressed: onToggleLeft,
              ),
              const _DesktopHomeButton(),
              const SizedBox(width: 6),
              Expanded(
                child: _TopBarTitle(
                  style: textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const _DaemonStatusChip(),
              _BrowserButton(
                onPressed: () =>
                    context.findAncestorStateOfType<_ShellState>()?._openOrToggleBrowser(
                      context,
                    ),
              ),
              const _ThemeModeButton(),
              const SizedBox(width: 4),
              IconButton(
                tooltip: 'Toggle notes',
                icon: rightOpen
                    ? const Icon(Icons.chevron_right)
                    : const _NotesIcon(),
                onPressed: onToggleRight,
              ),
              const SizedBox(width: 4),
            ],
          ),
        ),
      ),
    );
  }
}

/// Top-bar Home button on the wide desktop layout: highlights when Home is
/// showing and carries an unread badge for finished/waiting sessions and
/// unread Buddy messages across all active daemons.
class _DesktopHomeButton extends StatelessWidget {
  const _DesktopHomeButton();

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.selection,
        data.connections,
        data.sessions,
        data.buddies,
        data.settings,
      ]),
      builder: (BuildContext context, Widget? _) {
        final bool atHome = data.selection.isHome;
        final int unread = homeUnreadCount(data);
        final bool dormant = homeAllOutOfReach(data);
        final Color activeTone = dormant ? scheme.onSurface : scheme.primary;
        return IconButton(
          key: const Key('desktop-home-button'),
          tooltip: unread > 0 ? 'Home ($unread unread)' : 'Home',
          isSelected: atHome,
          constraints: const BoxConstraints.tightFor(width: 34, height: 34),
          padding: EdgeInsets.zero,
          style: IconButton.styleFrom(
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(Radius.circular(8)),
            ),
            backgroundColor: atHome
                ? activeTone.withValues(alpha: 0.14)
                : null,
            foregroundColor: atHome ? activeTone : null,
          ),
          icon: Badge(
            key: const Key('desktop-home-unread-badge'),
            isLabelVisible: unread > 0,
            offset: const Offset(4, -4),
            backgroundColor: dormant
                ? scheme.surfaceContainerHighest
                : scheme.primary,
            textColor: dormant ? scheme.onSurfaceVariant : scheme.onPrimary,
            label: Text(_formatBadgeCount(unread)),
            child: Icon(atHome ? Icons.home : Icons.home_outlined, size: 20),
          ),
          onPressed: data.selection.goHome,
        );
      },
    );
  }
}

String _formatBadgeCount(int count) => count > 99 ? '99+' : '$count';

/// Cycles the persisted theme mode: system → light → dark. Lives in the
/// top bar of both layouts.
class _ThemeModeButton extends StatelessWidget {
  const _ThemeModeButton();

  @override
  Widget build(BuildContext context) {
    final SettingsStore settings = AppScope.of(context).settings;
    return ListenableBuilder(
      listenable: settings,
      builder: (BuildContext context, Widget? _) {
        final ThemeMode mode = settings.themeMode;
        final (IconData icon, String label) = switch (mode) {
          ThemeMode.system => (Icons.contrast, 'System'),
          ThemeMode.light => (Icons.light_mode_outlined, 'Light'),
          ThemeMode.dark => (Icons.dark_mode_outlined, 'Dark'),
        };
        return IconButton(
          tooltip: 'Theme: $label',
          icon: Icon(icon),
          onPressed: () => _cycleThemeMode(context),
        );
      },
    );
  }
}

/// Advances the persisted theme mode: system → light → dark → system.
Future<void> _cycleThemeMode(BuildContext context) async {
  final SettingsStore settings = AppScope.of(context).settings;
  try {
    await settings.setThemeMode(switch (settings.themeMode) {
      ThemeMode.system => ThemeMode.light,
      ThemeMode.light => ThemeMode.dark,
      ThemeMode.dark => ThemeMode.system,
    });
  } catch (_) {
    if (!context.mounted) return;
    showToast(
      context,
      'Could not save theme preference',
      tone: ToastTone.error,
    );
  }
}

/// Mirrors the top bar's content — session title, daemon status, pane and
/// theme state — into the native header bar. Renders [child] unchanged.
///
/// A rename types into the header bar as it does in the left rail: the
/// title is fed through a [TextTyper] here and each step pushed across.
/// The window title (taskbar, switcher) takes the new name at once.
class _NativeTitleBarSync extends StatefulWidget {
  const _NativeTitleBarSync({
    required this.bar,
    required this.leftOpen,
    required this.rightOpen,
    required this.child,
  });

  final NativeTitleBar bar;
  final bool leftOpen;
  final bool rightOpen;
  final Widget child;

  @override
  State<_NativeTitleBarSync> createState() => _NativeTitleBarSyncState();
}

class _NativeTitleBarSyncState extends State<_NativeTitleBarSync>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_tick);
  TextTyper? _typer;
  Object? _titleOwner;
  Duration? _last;

  /// The typed title for [owner]'s [title]. A different owner (another
  /// session, or none) swaps the title at once; only a rename types.
  String _typedTitle(Object owner, String title) {
    final TextTyper? typer = _typer;
    if (typer == null || owner != _titleOwner) {
      _titleOwner = owner;
      _typer = TextTyper(title);
      _ticker.stop();
      return title;
    }
    typer.retarget(title);
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      typer.finish();
      _ticker.stop();
    } else if (typer.busy && !_ticker.isActive) {
      _last = null;
      _ticker.start();
    }
    return typer.visible;
  }

  void _tick(Duration elapsed) {
    final Duration? last = _last;
    _last = elapsed;
    final TextTyper? typer = _typer;
    if (last == null || typer == null) return;
    final bool changed = typer.advance(
      (elapsed - last).inMicroseconds / Duration.microsecondsPerSecond,
    );
    if (!typer.busy) _ticker.stop();
    if (changed) setState(() {});
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.selection,
        data.sessions,
        data.buddies,
        data.connections,
        data.settings,
      ]),
      builder: (BuildContext context, Widget? child) {
        final String? daemonId = data.selection.selectedDaemonId;
        final ConnectionStatus status = daemonId == null
            ? ConnectionStatus.disconnected
            : data.connections.statusOf(daemonId);
        final String title = _topBarTitle(data);
        widget.bar.show(
          NativeTitleBarState(
            title: _typedTitle(_topBarTitleOwner(data), title),
            windowTitle: title,
            status: daemonId == null ? 'Not connected' : status.name,
            statusColor: connectionStatusColor(context, status),
            leftOpen: widget.leftOpen,
            rightOpen: widget.rightOpen,
            themeMode: data.settings.themeMode,
            dark: Theme.of(context).brightness == Brightness.dark,
            atHome: data.selection.isHome,
            homeUnread: homeUnreadCount(data),
          ),
        );
        return child!;
      },
      child: widget.child,
    );
  }
}

/// The selected session's title, or the app name when no session is
/// selected (or the store hasn't loaded it yet).
String _topBarTitle(AppData data) {
  final String? daemonId = data.selection.selectedDaemonId;
  final String? buddyId = data.selection.selectedBuddyId;
  if (daemonId != null && buddyId != null) {
    return data.buddies.buddyById(daemonId, buddyId)?.name ?? 'Buddy';
  }
  final String? sessionId = data.selection.selectedSessionId;
  if (sessionId == null) return 'SpeedDial';
  return data.sessions.byId(sessionId)?.title ?? 'SpeedDial';
}

/// What [_topBarTitle] is the title of. A change of owner swaps the title
/// at once; a new title for the same owner is a rename and types in.
Object _topBarTitleOwner(AppData data) {
  final String? daemonId = data.selection.selectedDaemonId;
  final String? buddyId = data.selection.selectedBuddyId;
  if (daemonId != null && buddyId != null) {
    return 'buddy:$daemonId:$buddyId';
  }
  final String? sessionId = data.selection.selectedSessionId;
  if (sessionId == null || data.sessions.byId(sessionId) == null) {
    return const _NoSessionTitle();
  }
  return sessionId;
}

class _NoSessionTitle {
  const _NoSessionTitle();
}

/// Top-bar title: the selected session's title, falling back to the app
/// name when no session is selected (or the store hasn't loaded it yet).
/// Long titles ellipsize; the wide layout hands the bar's remaining width
/// to this via `Expanded`. A rename backspaces and types in under an ember
/// caret, as in the left rail; switching sessions swaps it at once.
class _TopBarTitle extends StatelessWidget {
  const _TopBarTitle({this.style, this.expandable = false});

  final bool expandable;

  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.selection,
        data.sessions,
        data.buddies,
      ]),
      builder: (BuildContext context, Widget? _) {
        final String text = _topBarTitle(data);
        final TextStyle effectiveStyle =
            style ?? DefaultTextStyle.of(context).style;
        final Color caretColor = Theme.of(context).brightness == Brightness.dark
            ? context.speedDialColors.flameTip
            : context.speedDialColors.flameRoot;
        final Widget title = KeyedSubtree(
          key: const Key('top-bar-title'),
          child: TitleMarquee(
            text: text,
            style: effectiveStyle,
            builder: (BuildContext context, bool overflowing) => TypedText(
              text,
              key: ValueKey<Object>(_topBarTitleOwner(data)),
              style: effectiveStyle,
              caretColor: caretColor,
              overflow: overflowing
                  ? TextOverflow.visible
                  : TextOverflow.ellipsis,
            ),
          ),
        );
        if (!expandable || data.selection.selectedSessionId == null) {
          return title;
        }
        return Tooltip(
          message: 'Show full session title',
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => showSessionTitleDialog(context, _topBarTitle(data)),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Align(alignment: Alignment.centerLeft, child: title),
            ),
          ),
        );
      },
    );
  }
}

/// Status dot + label for the selected daemon; grey with "Not connected" when
/// nothing is selected.
class _DaemonStatusChip extends StatelessWidget {
  const _DaemonStatusChip();

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.connections,
        data.selection,
      ]),
      builder: (BuildContext context, Widget? _) {
        final String? id = data.selection.selectedDaemonId;
        final ConnectionStatus status = id == null
            ? ConnectionStatus.disconnected
            : data.connections.statusOf(id);
        return Tooltip(
          message: id == null ? 'No daemon selected' : status.name,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: const BorderRadius.all(Radius.circular(999)),
                border: Border.all(color: context.speedDialColors.border),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(9, 3, 11, 3),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    ConnectionStatusIndicator(status: status, size: 7),
                    const SizedBox(width: 7),
                    Text(
                      id == null ? 'Not connected' : status.name,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Top-bar button to open/close the daemon's shared browser. Displays an amber
/// attention dot when an agent/Buddy is waiting on human login/2FA, and tints
/// with ember while open or while an agent is actively driving a tab.
class _BrowserButton extends StatelessWidget {
  const _BrowserButton({required this.onPressed, this.compact = false});

  final VoidCallback onPressed;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final SpeedDialColors sdColors = Theme.of(context).speedDialColors;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.browser,
        data.selection,
        data.connections,
      ]),
      builder: (BuildContext context, Widget? _) {
        final String? daemonId =
            data.selection.selectedDaemonId ??
            (data.connections.activeEndpoints.isNotEmpty
                ? data.connections.activeEndpoints.first.id
                : null);
        final bool offline = daemonId == null
            ? false
            : data.connections.statusOf(daemonId).outOfReach;
        final bool hasAttention =
            daemonId != null && data.browser.hasAttentionFor(daemonId);
        final bool agentActive =
            daemonId != null && data.browser.isAgentActiveFor(daemonId);
        final bool open = data.browser.isOpen;
        return IconButton(
          key: const Key('toggle-browser-button'),
          visualDensity: compact ? VisualDensity.compact : null,
          tooltip: hasAttention
              ? 'Browser needs you'
              : (open ? 'Close browser' : 'Open shared browser'),
          onPressed: onPressed,
          icon: Badge(
            isLabelVisible: hasAttention && !offline,
            backgroundColor: sdColors.waitingPermission,
            smallSize: 8,
            child: Icon(
              Icons.public_rounded,
              size: compact ? 20 : null,
              color: (open || (agentActive && !offline))
                  ? scheme.primary
                  : null,
            ),
          ),
        );
      },
    );
  }
}
