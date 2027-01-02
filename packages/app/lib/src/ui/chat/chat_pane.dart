import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../state/chat_store.dart';
import '../../state/replies_store.dart';
import '../../state/turn_cache.dart';
import '../daemon_error_text.dart';
import '../home/home_pane.dart';
import '../session_restored_notice.dart';
import '../toast.dart';
import 'ante_controls.dart';
import 'history_notice.dart';
import 'composer.dart';
import 'file_action_dialog.dart';
import 'file_transfer_banner.dart';
import 'history_skeleton.dart';
import 'model_picker.dart';
import 'permission_banner.dart';
import 'question_banner.dart';
import 'session_handoff.dart';
import 'timeline.dart';

/// Center pane: the selected session's timeline, pending permission banner and
/// composer. Tracks `selection.selectedSessionId` via [AppScope]; watching a
/// session subscribes the [ChatStore] to its live event stream.
class ChatPane extends StatefulWidget {
  const ChatPane({super.key, this.composerFocusNode, this.mobileHomeChip});

  final FocusNode? composerFocusNode;

  /// Optional compact Home chip placed in the center of the composer's usage
  /// footer on narrow/mobile layouts.
  final Widget? mobileHomeChip;

  @override
  State<ChatPane> createState() => _ChatPaneState();
}

class _ChatPaneState extends State<ChatPane> {
  AppData? _data;
  String? _watchedDaemonId;
  String? _watchedSessionId;
  final GlobalKey _paneKey = GlobalKey();

  /// The left session's last frame while [SessionHandoff] shows it.
  ui.Image? _handoff;
  bool _still = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final AppData data = AppScope.of(context);
    if (!identical(_data, data)) {
      _data?.selection.removeListener(_onSelectionChanged);
      _data = data;
      // Selection changes are plain store notifications (not inherited-widget
      // changes), so didChangeDependencies alone would miss re-watching a
      // newly selected session; listen directly for those transitions.
      data.selection.addListener(_onSelectionChanged);
    }
    _syncWatch(
      data.chat,
      data.selection.selectedDaemonId,
      data.selection.selectedSessionId,
    );
  }

  void _onSelectionChanged() {
    final AppData? data = _data;
    if (data == null || !mounted) return;
    _holdFrame(data.selection.selectedSessionId);
    _syncWatch(
      data.chat,
      data.selection.selectedDaemonId,
      data.selection.selectedSessionId,
    );
  }

  /// Captures what is on screen as the selection moves to [next], before
  /// anything rebuilds.
  void _holdFrame(String? next) {
    if (_still || next == null || _watchedSessionId == null) return;
    if (next == _watchedSessionId) return;
    final RenderObject? pane = _paneKey.currentContext?.findRenderObject();
    if (pane is! RenderRepaintBoundary || !pane.hasSize) return;
    // The capture asserts a clean frame in debug builds only; a release
    // build just takes the last painted one, which is what is on screen.
    bool dirty = false;
    assert(() {
      dirty = pane.debugNeedsPaint;
      return true;
    }());
    if (dirty) return;
    final ui.Image frame = pane.toImageSync(
      pixelRatio: View.of(context).devicePixelRatio,
    );
    final ui.Image? replaced = _handoff;
    _handoff = frame;
    // Still on screen until the frame that swaps it in.
    if (replaced != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => replaced.dispose());
    }
  }

  void _handoffDone() {
    final ui.Image? frame = _handoff;
    setState(() => _handoff = null);
    WidgetsBinding.instance.addPostFrameCallback((_) => frame?.dispose());
  }

  @override
  void dispose() {
    _handoff?.dispose();
    _data?.selection.removeListener(_onSelectionChanged);
    final String? watched = _watchedSessionId;
    if (watched != null) {
      _data?.chat.unwatch(watched);
    }
    super.dispose();
  }

  /// Keeps exactly one session watched, unwatching any previous one.
  void _syncWatch(ChatStore chat, String? daemonId, String? sessionId) {
    if (sessionId == null || daemonId == null) {
      if (_watchedSessionId != null) {
        chat.unwatch(_watchedSessionId!);
        _watchedSessionId = null;
        _watchedDaemonId = null;
      }
      return;
    }
    if (sessionId == _watchedSessionId && daemonId == _watchedDaemonId) {
      return;
    }
    if (_watchedSessionId != null) {
      chat.unwatch(_watchedSessionId!);
    }
    chat.watchSession(daemonId, sessionId);
    _watchedSessionId = sessionId;
    _watchedDaemonId = daemonId;
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[data.selection, data.shares]),
      builder: (BuildContext context, Widget? _) {
        // Re-sync on every rebuild, not just on selection changes. When a
        // pane is recreated while a session is already selected (layout
        // switches, future navigation), its first watch can be unwound by a
        // sibling pane's `dispose` running later in the same frame (that
        // unwatch removes the buffer this pane just recreated), which would
        // otherwise leave the timeline permanently empty. Idempotent, so
        // this is a no-op once the watch is stable.
        _syncWatch(
          data.chat,
          data.selection.selectedDaemonId,
          data.selection.selectedSessionId,
        );
        final String? daemonId = data.selection.selectedDaemonId;
        final String? sessionId = data.selection.selectedSessionId;
        if (daemonId == null || sessionId == null) {
          return Column(
            children: <Widget>[
              const FileTransferBanner(),
              Expanded(
                child: HomePane(
                  onSessionCreated: () =>
                      widget.composerFocusNode?.requestFocus(),
                ),
              ),
            ],
          );
        }
        final ui.Image? handoff = _handoff;
        return RepaintBoundary(
          key: _paneKey,
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              _SessionSurface(
                key: ValueKey<String>('$daemonId/$sessionId'),
                data: data,
                daemonId: daemonId,
                sessionId: sessionId,
                composerFocusNode: widget.composerFocusNode,
                mobileHomeChip: widget.mobileHomeChip,
                handingOff: handoff != null,
              ),
              if (handoff != null)
                SessionHandoff(
                  key: ObjectKey(handoff),
                  image: handoff,
                  chat: data.chat,
                  sessionId: sessionId,
                  onDone: _handoffDone,
                ),
            ],
          ),
        );
      },
    );
  }
}

/// Renders the selected session's live surface. Stateful so the timeline
/// completed turns are cached while the live tail updates, and so
/// send/cancel failures can surface a toast.
class _SessionSurface extends StatefulWidget {
  const _SessionSurface({
    super.key,
    required this.data,
    required this.daemonId,
    required this.sessionId,
    this.composerFocusNode,
    this.mobileHomeChip,
    this.handingOff = false,
  });

  final AppData data;
  final String daemonId;
  final String sessionId;
  final FocusNode? composerFocusNode;
  final Widget? mobileHomeChip;

  /// A [SessionHandoff] covers the pane and does the fading itself.
  final bool handingOff;

  @override
  State<_SessionSurface> createState() => _SessionSurfaceState();
}

class _SessionSurfaceState extends State<_SessionSurface> {
  /// Revision of the buffered events underlying [_items]/[_pending]. Starts
  /// at -1 so the first build always derives.
  int _revision = -1;
  final TurnCache<TimelineItem> _timeline = TurnCache<TimelineItem>(
    (events, running) => deriveTimelineItems(events, running: running),
  );

  /// Session-running flag underlying [_items]; a turn start/stop (or the
  /// daemon dropping out of reach) can change the derived in-progress
  /// markers without adding events.
  bool _running = false;

  /// True from mount until the session's history first settles (loaded, not
  /// catching up). Switching to a session refreshes it; that is routine, not
  /// a reconnect, so its updating strip is more patient.
  bool _opening = true;

  List<TimelineItem> _items = const <TimelineItem>[];
  int _turnSeed = 0;
  PermissionRequest? _pending;

  /// Newest buffered event. New events and streamed text replace it, while
  /// older history pages prepend and leave it alone, so a change here is
  /// activity at the live end; [_activity] counts those changes.
  SessionEvent? _tail;
  int _activity = 0;
  bool _forking = false;
  bool _controlling = false;
  final ValueNotifier<bool> _continuing = ValueNotifier<bool>(false);
  bool _draftErrorShown = false;
  final ValueNotifier<int> _followLatestRequest = ValueNotifier<int>(0);
  List<NativeCommand> _commands = const <NativeCommand>[];
  bool _loadingCommands = false;
  bool _refreshCommandsAfterLoad = false;
  bool _choosingFile = false;
  bool _restoring = false;
  bool _waking = false;
  int _lastReconciledSendRevision = 0;

  Future<void> _restore() async {
    if (_restoring) return;
    setState(() => _restoring = true);
    try {
      await widget.data.sessions.archive(
        widget.daemonId,
        widget.sessionId,
        false,
      );
      if (mounted) showSessionRestoredNotice(context);
    } on Object catch (error) {
      if (error is DaemonError) {
        await _showError(error);
      } else {
        await _showMessage('Could not restore session: $error');
      }
    } finally {
      if (mounted) setState(() => _restoring = false);
    }
  }

  Future<void> _wake() async {
    if (_waking) return;
    setState(() => _waking = true);
    try {
      await widget.data.sessions.wake(widget.daemonId, widget.sessionId);
    } on Object catch (error) {
      if (error is DaemonError) {
        await _showError(error);
      } else {
        await _showMessage('Could not wake session: $error');
      }
    } finally {
      if (mounted) setState(() => _waking = false);
    }
  }

  @override
  void initState() {
    super.initState();
    _lastReconciledSendRevision = widget.data.drafts.reconciledRevisionFor(
      widget.daemonId,
      widget.sessionId,
    );
    _commands = switch (widget.data.sessions
        .byId(widget.sessionId)
        ?.providerId) {
      'codex' => const <NativeCommand>[
        NativeCommand(
          name: 'compact',
          description: 'Compact conversation context',
        ),
        NativeCommand(
          name: 'review',
          description: 'Review uncommitted changes',
          argumentHint: 'review instructions',
        ),
      ],
      'ante' => const <NativeCommand>[
        NativeCommand(
          name: 'compact',
          description: 'Compact conversation context',
          argumentHint: 'instructions',
        ),
        NativeCommand(
          name: 'context',
          description: 'Show context usage by category',
        ),
      ],
      _ => const <NativeCommand>[],
    };
    final Session? initialSession = widget.data.sessions.byId(widget.sessionId);
    if (initialSession == null ||
        (!initialSession.asleep && !initialSession.archived)) {
      unawaited(_loadCommands());
    }
  }

  Future<void> _loadCommands() async {
    if (_loadingCommands) {
      _refreshCommandsAfterLoad = true;
      return;
    }
    _loadingCommands = true;
    try {
      final List<NativeCommand> commands = await widget.data.chat.listCommands(
        widget.daemonId,
        widget.sessionId,
      );
      if (mounted) setState(() => _commands = commands);
    } on Object catch (error) {
      if (mounted) await _showMessage('Could not load commands: $error');
    } finally {
      _loadingCommands = false;
      if (_refreshCommandsAfterLoad && mounted) {
        _refreshCommandsAfterLoad = false;
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 75), _loadCommands),
        );
      }
    }
  }

  @override
  void dispose() {
    _followLatestRequest.dispose();
    _continuing.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = widget.data;
    final String daemonId = widget.daemonId;
    final String sessionId = widget.sessionId;
    final ChatStore chat = data.chat;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        chat,
        data.sessions,
        data.connections,
        data.drafts,
        data.replies,
        _followLatestRequest,
        _continuing,
      ]),
      builder: (BuildContext context, Widget? _) {
        final int reconciledSendRevision = data.drafts.reconciledRevisionFor(
          daemonId,
          sessionId,
        );
        if (reconciledSendRevision != _lastReconciledSendRevision) {
          _lastReconciledSendRevision = reconciledSendRevision;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) dismissToast(context, kConnectionLostMessage);
          });
        }
        final List<SessionEvent> events = chat.eventViewFor(sessionId);
        final SessionStatus status = chat.statusOf(sessionId);
        // A turn last heard running on a daemon out of reach may be long
        // over, so nothing in it shows as still going.
        final bool running =
            status == SessionStatus.running &&
            !data.connections.statusOf(daemonId).outOfReach;
        // ChatStore bumps a per-session counter on every buffer mutation,
        // so the cached derivation is skipped for rebuilds that carry no
        // new content (unrelated sessions' notifications, status/usage-only
        // updates). Completed turns are reused when new content arrives.
        final int revision = chat.revisionFor(sessionId);
        if (revision != _revision || running != _running) {
          _revision = revision;
          _running = running;
          _items = _timeline.update(events, running: running);
          _turnSeed = latestTurnSeed(_items);
          _pending = chat.pendingPermissionFor(sessionId);
          // Loading or reloading history is not activity.
          final SessionEvent? tail = events.isEmpty ? null : events.last;
          if (_tail != null && tail != null && !identical(tail, _tail)) {
            _activity++;
          }
          _tail = tail;
        }
        // Messages still on their way: shown at once, and the flame lights
        // before the daemon reports the turn running.
        final List<OutgoingMessage> outgoing = chat.outgoingFor(sessionId);
        final bool sending = outgoing.isNotEmpty;
        final UsageInfo? usage = chat.usageOf(sessionId);
        final PermissionRequest? pending = _pending;
        final Session? session = data.sessions.byId(sessionId);
        final HistoryStatus historyStatus = chat.historyStatusFor(sessionId);
        // A just-reconnected daemon refetches what was missed offline; the
        // buffered timeline is stale for that window (but valid — nothing
        // is lost), so say so instead of silently showing old content.
        final bool offline = data.connections.statusOf(daemonId).outOfReach;
        final bool catchingUp = chat.isCatchingUp(sessionId) && !offline;
        if (!catchingUp && historyStatus != HistoryStatus.loading) {
          _opening = false;
        }

        // While the first fetch runs (or after it failed with nothing live
        // to show), a bare timeline would read as an empty session.
        final bool bare = events.isEmpty && !sending;
        final bool failed = historyStatus == HistoryStatus.failed;
        final Widget surface;
        if (bare && (historyStatus == HistoryStatus.loading || failed)) {
          // One placeholder for both, so a failure dims it in place.
          surface = Stack(
            key: const ValueKey<String>('history-placeholder'),
            fit: StackFit.expand,
            children: <Widget>[
              HistorySkeleton(
                failed: failed,
                caption: failed ? null : 'Loading history…',
              ),
              if (failed)
                Align(
                  alignment: Alignment.bottomCenter,
                  child: _HistoryError(
                    error: chat.historyErrorFor(sessionId),
                    onRetry: () => chat.retryHistory(daemonId, sessionId),
                  ),
                ),
            ],
          );
        } else {
          surface = Timeline(
            key: const ValueKey<String>('timeline'),
            items: _items,
            outgoing: outgoing,
            delivered: chat.deliveredSeqsFor(sessionId),
            heat: turnHeatFor(
              status,
              _items,
              sending: sending,
              waking: (session?.waking ?? false) || _waking,
              inBackground: session?.isInBackground ?? false,
            ),
            turnSeed: _turnSeed,
            backgroundTasks: session?.backgroundTasks ?? const <String>[],
            activity: _activity,
            cwd: session?.cwd,
            // A turn last heard running may be long over: say so instead.
            unreachable: switch (data.connections.statusOf(daemonId)) {
              ConnectionStatus.failed => 'Daemon unreachable',
              final ConnectionStatus link when link.outOfReach =>
                'Reconnecting…',
              _ => null,
            },
            onRewind:
                session?.providerId == 'ante' &&
                    !running &&
                    !_controlling &&
                    !sending &&
                    !data.connections.statusOf(daemonId).outOfReach
                ? (int seq) =>
                      unawaited(_runControl('rewind', arguments: '$seq'))
                : null,
            onContinue:
                status == SessionStatus.error &&
                    !sending &&
                    !_continuing.value &&
                    !_controlling &&
                    !catchingUp &&
                    !(session?.archived ?? false) &&
                    !data.connections.statusOf(daemonId).outOfReach
                ? () => unawaited(_continueSession())
                : null,
            followLatestRequest: _followLatestRequest.value,
            catchingUp: catchingUp,
            historyReplacementRevision: chat.historyReplacementRevisionFor(
              sessionId,
            ),
            hasOlder: chat.hasOlderHistory(sessionId),
            loadingOlder: chat.isLoadingOlderHistory(sessionId),
            olderError: chat.olderHistoryErrorFor(sessionId),
            onLoadOlder: () {
              unawaited(chat.loadOlderHistory(daemonId, sessionId));
            },
            attachmentLoader: (String attachmentId) =>
                chat.attachmentData(daemonId, sessionId, attachmentId),
            onFork:
                _forking ||
                    (session?.providerId == 'ante' && (running || _controlling))
                ? null
                : (int seq) {
                    unawaited(_forkFrom(seq));
                  },
            openLocalFile: _openLocalFile,
            onReply: (String quote, String reply) =>
                data.replies.add(daemonId, sessionId, quote, reply),
            stagedQuotes: <String>[
              for (final ReplyDraft reply in data.replies.repliesFor(
                daemonId,
                sessionId,
              ))
                reply.quote,
            ],
          );
        }

        return Column(
          children: <Widget>[
            const FileTransferBanner(),
            _ArchivedSessionBanner(
              archived: session?.archived ?? false,
              restoring: _restoring,
              onRestore: data.connections.statusOf(daemonId).outOfReach
                  ? null
                  : _restore,
            ),
            _AsleepSessionBanner(
              asleep:
                  session != null &&
                  session.asleep &&
                  !session.archived &&
                  !session.waking &&
                  !session.preparing &&
                  !_waking &&
                  session.status != SessionStatus.closed,
              waking: (session?.waking ?? false) || _waking,
              onWake: data.connections.statusOf(daemonId).outOfReach
                  ? null
                  : _wake,
            ),
            Expanded(
              child: _SurfaceSwitcher(
                instant: widget.handingOff,
                child: surface,
              ),
            ),
            HistoryNotice(
              offline: offline,
              hasContent: !bare || chat.isSavedHistory(sessionId),
              updating: catchingUp,
              opening: _opening,
              savedOnly: chat.isSavedHistory(sessionId),
              savedComplete: chat.isSavedHistoryComplete(sessionId),
              failed: failed,
              onRetry: () => chat.retryHistory(daemonId, sessionId),
            ),
            if (pending != null && pending.questions.isNotEmpty)
              QuestionBanner(
                key: ValueKey(pending.requestId),
                request: pending,
                onSubmit: (answers) => chat.respondPermission(
                  daemonId,
                  sessionId,
                  pending.requestId,
                  answers == null ? 'dismiss' : 'answer',
                  answers: answers,
                ),
              ),
            if (pending != null && pending.questions.isEmpty)
              PermissionBanner(
                request: pending,
                onOptionSelected: (PermissionOption option) {
                  unawaited(
                    chat.respondPermission(
                      daemonId,
                      sessionId,
                      pending.requestId,
                      option.optionId,
                    ),
                  );
                },
              ),
            Padding(
              // Keep the composer above the system navigation area on
              // edge-to-edge Android without adding a dead nav-bar gap above
              // the keyboard (`padding.bottom` collapses to zero while the
              // keyboard covers the nav bar).
              padding: EdgeInsets.only(
                bottom: MediaQuery.paddingOf(context).bottom,
              ),
              child: Composer(
                focusNode: widget.composerFocusNode,
                sessionControls: session?.providerId == 'ante'
                    ? AnteControls(
                        enabled:
                            !running &&
                            !sending &&
                            !_forking &&
                            !_controlling &&
                            !(session?.preparing ?? false) &&
                            !data.connections.statusOf(daemonId).outOfReach,
                        onRewind: () => unawaited(_runControl('rewind')),
                        onFork: () => unawaited(_forkFrom(null)),
                      )
                    : null,
                status: status,
                sending: sending,
                preparing:
                    (session?.preparing ?? false) &&
                    !data.connections.statusOf(daemonId).outOfReach,
                preparationStep: session?.preparationStep,
                commands: _commands,
                onSlashStarted: () => unawaited(_loadCommands()),
                usage: usage,
                footerCenter: widget.mobileHomeChip,
                providerQualifiedModels:
                    session?.providerId == 'ante' ||
                    session?.providerId == 'freehand',
                model: session?.model,
                models: session?.models ?? const <String>[],
                onModelChanged:
                    (session?.providerId == 'ante' ||
                            session?.providerId == 'freehand') &&
                        (running || sending || _controlling || _forking)
                    ? null
                    : (String model) {
                        unawaited(_setModel(model));
                      },
                thinkingLevel: session?.thinkingLevel,
                thinkingLevels: session?.thinkingLevels ?? const <String>[],
                onThinkingChanged: (String level) {
                  unawaited(_setThinkingLevel(level));
                },
                draft: data.drafts.textFor(daemonId, sessionId),
                onDraftChanged: _saveDraft,
                reconciledSendRevision: reconciledSendRevision,
                reconciledDraftText: data.drafts.lastReconciledDraftTextFor(
                  daemonId,
                  sessionId,
                ),
                sharedAttachments: data.shares.stagedFor(daemonId, sessionId),
                onRemoveSharedAttachment: (OutgoingAttachment file) =>
                    data.shares.removeStaged(
                      daemonId,
                      sessionId,
                      <OutgoingAttachment>[file],
                    ),
                onSharedAttachmentsSent: (List<OutgoingAttachment> files) =>
                    data.shares.removeStaged(daemonId, sessionId, files),
                replies: data.replies.repliesFor(daemonId, sessionId),
                onEditReply: (int id, String reply) =>
                    data.replies.edit(daemonId, sessionId, id, reply),
                onRemoveReply: (int id) =>
                    data.replies.remove(daemonId, sessionId, <int>[id]),
                onRepliesSent: (List<int> ids) =>
                    data.replies.remove(daemonId, sessionId, ids),
                onSend:
                    (String text, List<OutgoingAttachment> attachments) async {
                      await _sendOrRunCommand(text, attachments);
                      if (mounted) _followLatestRequest.value++;
                    },
                onStop: () => unawaited(_cancelTurn()),
                queue: chat.queueFor(sessionId),
                queueEnabled: !data.connections.statusOf(daemonId).outOfReach,
                onSendQueued: _sendQueued,
                onEditQueued: _editQueued,
                onRemoveQueued: _removeQueued,
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _continueSession() async {
    if (_continuing.value) return;
    final int? retrySeq = switch (_items.lastOrNull) {
      SessionErrorItem(:final retryMessageSeq) => retryMessageSeq,
      _ => null,
    };
    _continuing.value = true;
    try {
      if (retrySeq != null) {
        await widget.data.chat.retryMessage(
          widget.daemonId,
          widget.sessionId,
          retrySeq,
        );
      } else {
        await widget.data.chat.send(
          widget.daemonId,
          widget.sessionId,
          'Keep going',
        );
      }
      if (mounted) _followLatestRequest.value++;
    } on Object catch (error) {
      if (!mounted) return;
      if (error is DaemonError) {
        await _showError(error);
      } else {
        await _showMessage(
          'Could not ${retrySeq == null ? 'continue' : 'try again'}: $error',
        );
      }
    } finally {
      if (mounted) _continuing.value = false;
    }
  }

  Future<void> _runControl(String name, {String arguments = ''}) async {
    if (_controlling) return;
    setState(() => _controlling = true);
    try {
      await widget.data.chat.runCommand(
        widget.daemonId,
        widget.sessionId,
        name,
        arguments: arguments,
      );
    } on Object catch (error) {
      if (mounted) await _showMessage('Could not $name: $error');
    } finally {
      if (mounted) setState(() => _controlling = false);
    }
  }

  Future<void> _chooseProvider() async {
    final session = widget.data.sessions.byId(widget.sessionId);
    if (session == null) return;
    await showModelPicker(
      context,
      models: session.models,
      model: session.model,
      providerQualified: true,
      onChanged: (model) => unawaited(_setModel(model)),
    );
  }

  Future<void> _forkFrom(int? seq, {bool rethrowFailure = false}) async {
    if (_forking) return;
    setState(() => _forking = true);
    try {
      final Session fork = await widget.data.sessions.fork(
        widget.daemonId,
        widget.sessionId,
        seq,
      );
      widget.data.selection
        ..selectedProjectId = fork.projectId
        ..selectedSessionId = fork.id;
    } on DaemonError catch (error) {
      await _showError(error);
      if (rethrowFailure) rethrow;
    } finally {
      if (mounted) setState(() => _forking = false);
    }
  }

  Future<void> _openLocalFile(String path) async {
    if (_choosingFile) return;
    _choosingFile = true;
    try {
      await openSessionLocalFile(
        context,
        client: widget.data.clientFor(widget.daemonId),
        sessionId: widget.sessionId,
        path: path,
      );
    } finally {
      _choosingFile = false;
    }
  }

  Future<void> _sendMessage(
    String text,
    List<OutgoingAttachment> attachments, {
    String? draftText,
    VoidCallback? onDraftConfirmed,
  }) async {
    try {
      await widget.data.chat.send(
        widget.daemonId,
        widget.sessionId,
        text,
        attachments: attachments,
        draftText: draftText,
        onDraftConfirmed: onDraftConfirmed,
      );
    } on DaemonError catch (error) {
      await _showError(error);
      // Delegate the text+attachments restore to the composer, which knows
      // the draft.
      rethrow;
    }
  }

  Future<void> _sendQueued(QueuedMessage message) async {
    try {
      await widget.data.chat.sendQueued(
        widget.daemonId,
        widget.sessionId,
        message.id,
      );
      if (mounted) _followLatestRequest.value++;
    } on Object catch (error) {
      await _reportQueueFailure('send', error);
      rethrow;
    }
  }

  /// Re-fetches the queued message's files first, so a message whose files
  /// cannot come back stays queued instead of losing them.
  Future<({String text, List<OutgoingAttachment> attachments})> _editQueued(
    QueuedMessage message,
  ) async {
    try {
      final List<OutgoingAttachment> attachments = <OutgoingAttachment>[
        for (final Attachment file in message.attachments)
          await widget.data.chat
              .attachmentData(widget.daemonId, widget.sessionId, file.id)
              .then(
                (AttachmentData data) => OutgoingAttachment(
                  name: data.name,
                  mimeType: data.mimeType,
                  data: data.data,
                ),
              ),
      ];
      final QueuedMessage removed = await widget.data.chat.unqueue(
        widget.daemonId,
        widget.sessionId,
        message.id,
      );
      return (text: removed.text, attachments: attachments);
    } on Object catch (error) {
      await _reportQueueFailure('edit', error);
      rethrow;
    }
  }

  Future<void> _removeQueued(QueuedMessage message) async {
    try {
      await widget.data.chat.unqueue(
        widget.daemonId,
        widget.sessionId,
        message.id,
      );
    } on Object catch (error) {
      await _reportQueueFailure('remove', error);
      rethrow;
    }
  }

  Future<void> _reportQueueFailure(String action, Object error) async {
    if (error is DaemonConnectionError) {
      await _showError(error);
    } else {
      await _showMessage(
        'Could not $action the queued message: '
        '${error is DaemonError ? error.message : error}',
      );
    }
  }

  Future<void> _sendOrRunCommand(
    String text,
    List<OutgoingAttachment> attachments,
  ) async {
    final AppData data = widget.data;
    final List<OutgoingAttachment> shared = List<OutgoingAttachment>.of(
      data.shares.stagedFor(widget.daemonId, widget.sessionId),
    );
    final List<ReplyDraft> replies = List<ReplyDraft>.of(
      data.replies.repliesFor(widget.daemonId, widget.sessionId),
    );
    final List<int> replyIds = <int>[
      for (final ReplyDraft reply in replies) reply.id,
    ];
    final String draftText = replies.isEmpty ? text : parseReplies(text).body;
    void onDraftConfirmed() {
      if (shared.isNotEmpty) {
        data.shares.removeStaged(widget.daemonId, widget.sessionId, shared);
      }
      if (replyIds.isNotEmpty) {
        data.replies.remove(widget.daemonId, widget.sessionId, replyIds);
      }
    }

    final String? providerId = data.sessions
        .byId(widget.sessionId)
        ?.providerId;
    final int space = text.indexOf(' ');
    final String name = text.startsWith('/')
        ? text.substring(1, space < 0 ? text.length : space)
        : '';
    if ((providerId != 'codex' && providerId != 'ante') || name.isEmpty) {
      await _sendMessage(
        text,
        attachments,
        draftText: draftText,
        onDraftConfirmed: onDraftConfirmed,
      );
      return;
    }
    if (attachments.isNotEmpty) {
      final error = DaemonError(
        -32602,
        'Native commands do not accept attachments',
      );
      await _showError(error);
      throw error;
    }
    final String arguments = space < 0 ? '' : text.substring(space + 1).trim();
    if (providerId == 'ante' && name == 'fork') {
      final int? seq = arguments.isEmpty ? null : int.tryParse(arguments);
      if (arguments.isNotEmpty && (seq == null || seq < 1)) {
        throw const DaemonError(-32602, 'Use /fork [message sequence]');
      }
      await _forkFrom(seq, rethrowFailure: true);
      return;
    }
    if (providerId == 'ante' && name == 'provider' && arguments.isEmpty) {
      await _chooseProvider();
      return;
    }
    try {
      await data.chat.runCommand(
        widget.daemonId,
        widget.sessionId,
        name,
        arguments: arguments,
        draftText: draftText,
        onDraftConfirmed: onDraftConfirmed,
      );
    } on DaemonError catch (error) {
      await _showError(error);
      rethrow;
    }
  }

  Future<void> _saveDraft(String text) async {
    try {
      await widget.data.drafts.setText(widget.daemonId, widget.sessionId, text);
      _draftErrorShown = false;
    } on Object {
      if (!mounted || _draftErrorShown) return;
      _draftErrorShown = true;
      await _showMessage('Could not save this draft');
    }
  }

  Future<void> _cancelTurn() async {
    try {
      await widget.data.chat.cancel(widget.daemonId, widget.sessionId);
    } on DaemonError catch (error) {
      await _showError(error);
    }
  }

  Future<void> _setThinkingLevel(String level) async {
    try {
      await widget.data.sessions.setThinkingLevel(
        widget.daemonId,
        widget.sessionId,
        level,
      );
    } on DaemonError catch (error) {
      await _showError(error);
    }
  }

  Future<void> _setModel(String model) async {
    if (_controlling) return;
    setState(() => _controlling = true);
    try {
      await widget.data.sessions.setModel(
        widget.daemonId,
        widget.sessionId,
        model,
      );
    } on DaemonError catch (error) {
      await _showError(error);
    } finally {
      if (mounted) setState(() => _controlling = false);
    }
  }

  Future<void> _showError(DaemonError error) async {
    if (!mounted) return;
    // A connection drop (device sleep, network flap) self-heals via
    // auto-reconnect + resync: show a transient notice, not the raw error.
    final String text = error is DaemonConnectionError
        ? kConnectionLostMessage
        : error.message;
    showToast(context, text, tone: ToastTone.error);
  }

  /// Every caller reports a failure ("Could not …").
  Future<void> _showMessage(String text) async {
    if (!mounted) return;
    showToast(context, text, tone: ToastTone.error);
  }
}

/// The archived notice settles away once restoration returns the session.
class _ArchivedSessionBanner extends StatelessWidget {
  const _ArchivedSessionBanner({
    required this.archived,
    required this.restoring,
    required this.onRestore,
  });

  final bool archived;
  final bool restoring;
  final VoidCallback? onRestore;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    // An icon, a heavier label and a bottom rule mark this as pane chrome,
    // so it doesn't read as the first line of the transcript beneath it.
    final Widget child = archived
        ? Material(
            color: scheme.surfaceContainerHighest,
            shape: Border(bottom: BorderSide(color: scheme.outlineVariant)),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
              child: Row(
                children: <Widget>[
                  Icon(
                    Icons.archive_outlined,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Archived session',
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    key: const Key('restore-session'),
                    onPressed: restoring ? null : onRestore,
                    icon: const Icon(Icons.unarchive_outlined, size: 18),
                    label: Text(restoring ? 'Restoring…' : 'Restore'),
                  ),
                ],
              ),
            ),
          )
        : const SizedBox.shrink();
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return AnimatedSize(
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: child,
    );
  }
}

/// Quiet strip noting that a session's agent process is currently asleep to
/// save memory, offering a one-tap Wake button while leaving the composer ready.
class _AsleepSessionBanner extends StatelessWidget {
  const _AsleepSessionBanner({
    required this.asleep,
    required this.waking,
    required this.onWake,
  });

  final bool asleep;
  final bool waking;
  final VoidCallback? onWake;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Widget child = asleep
        ? Material(
            key: const Key('asleep-session-banner'),
            color: scheme.surfaceContainerLow,
            shape: Border(bottom: BorderSide(color: scheme.outlineVariant)),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
              child: Row(
                children: <Widget>[
                  Icon(
                    Icons.bedtime_outlined,
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Session is asleep · Send a message to wake',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    key: const Key('wake-session'),
                    onPressed: waking ? null : onWake,
                    icon: const Icon(Icons.wb_sunny_outlined, size: 16),
                    label: Text(waking ? 'Waking…' : 'Wake'),
                  ),
                ],
              ),
            ),
          )
        : const SizedBox.shrink();
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return AnimatedSize(
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: child,
    );
  }
}

/// Hands the session's surface over — loading placeholder to conversation —
/// with a short crossfade, the incoming side settling up into place.
class _SurfaceSwitcher extends StatelessWidget {
  const _SurfaceSwitcher({required this.child, this.instant = false});

  final Widget child;
  final bool instant;

  @override
  Widget build(BuildContext context) {
    final bool still =
        instant || (MediaQuery.maybeDisableAnimationsOf(context) ?? false);
    return AnimatedSwitcher(
      duration: still ? Duration.zero : const Duration(milliseconds: 320),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      layoutBuilder: (Widget? current, List<Widget> previous) => Stack(
        fit: StackFit.expand,
        children: <Widget>[...previous, ?current],
      ),
      transitionBuilder: (Widget child, Animation<double> animation) =>
          FadeTransition(
            opacity: animation,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, 0.015),
                end: Offset.zero,
              ).animate(animation),
              child: child,
            ),
          ),
      child: child,
    );
  }
}

/// Shown along the foot of the cold placeholder when the history fetch
/// failed before any event arrived (typically because the daemon was
/// unreachable); [onRetry] re-runs the fetch.
class _HistoryError extends StatelessWidget {
  const _HistoryError({required this.error, required this.onRetry});

  final Object? error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Material(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
          child: Row(
            children: <Widget>[
              Icon(Icons.cloud_off_outlined, size: 20, color: scheme.error),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      'Could not load history',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          '$error',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonalIcon(
                key: const Key('history-retry'),
                onPressed: onRetry,
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('Retry'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
