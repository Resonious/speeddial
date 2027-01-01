import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../state/buddy_voice_store.dart';
import '../../state/chat_store.dart';
import '../../state/replies_store.dart';
import '../../state/turn_cache.dart';
import '../../theme.dart';
import '../chat/composer.dart';
import '../chat/file_action_dialog.dart';
import '../chat/file_transfer_banner.dart';
import '../chat/history_skeleton.dart';
import '../chat/oven.dart';
import '../chat/replies.dart';
import '../chat/timeline.dart';
import '../toast.dart';
import 'buddy_call_view.dart';
import 'buddy_color.dart';
import 'buddy_config_page.dart';
import 'buddy_status_glyph.dart';

/// Oven heat for a Buddy timeline: [sending] lights the flame immediately
/// before the daemon echoes the user message or marks the Buddy running.
TurnHeat buddyTurnHeatFor(
  BuddyStatus status,
  List<TimelineItem> items, {
  bool sending = false,
}) {
  if (sending) return TurnHeat.preheating;
  return switch (status) {
    BuddyStatus.waking => TurnHeat.waking,
    BuddyStatus.checking => TurnHeat.keepingWarm,
    BuddyStatus.running =>
      items.isEmpty || items.last is UserMessageItem
          ? TurnHeat.preheating
          : TurnHeat.cooking,
    BuddyStatus.onCall => TurnHeat.off,
    _ => TurnHeat.off,
  };
}

/// Center conversation pane for the selected Buddy.
///
/// Reuses SpeedDial's [Timeline] and oven effects so streaming text, tool
/// runs, explainers, and images match regular sessions while layering Buddy's
/// proactive controls (pause/resume, check now, quiet-checks toggle, config).
class BuddyChatPane extends StatefulWidget {
  const BuddyChatPane({
    super.key,
    required this.daemonId,
    required this.buddyId,
    this.onOpenWatchers,
    this.mobileHomeChip,
    this.attachmentPicker,
    this.clipboardImageReader,
  });

  final String daemonId;
  final String buddyId;
  final VoidCallback? onOpenWatchers;

  /// Optional compact Home chip tucked below the Buddy composer on narrow
  /// mobile layouts.
  final Widget? mobileHomeChip;
  final AttachmentPicker? attachmentPicker;
  final ClipboardImageReader? clipboardImageReader;

  @override
  State<BuddyChatPane> createState() => _BuddyChatPaneState();
}

class _BuddyChatPaneState extends State<BuddyChatPane>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  final TextEditingController _composerController = TextEditingController();
  final FocusNode _composerFocus = FocusNode();
  final List<OutgoingAttachment> _attachments = <OutgoingAttachment>[];
  final Set<int> _settledReplies = <int>{};
  late final PasteImageAction _pasteImageAction;
  late final AnimationController _bounce = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 460),
  );
  TurnCache<TimelineItem> _timeline = TurnCache<TimelineItem>(
    (List<SessionEvent> events, bool running) =>
        deriveTimelineItems(events, running: running),
  );
  int _revision = -1;
  bool _active = false;
  List<TimelineItem> _items = const <TimelineItem>[];
  int _turnSeed = 0;
  SessionEvent? _tail;
  int _activity = 0;
  int? _openReply;
  int _followLatestRequest = 0;
  int _pastedImageCount = 0;
  bool _sending = false;
  bool _choosingFile = false;
  bool _markingRead = false;
  bool _endingRemoteCall = false;
  int _lastMarkReadAttemptedUnread = 0;
  int _seenVoiceErrorSeq = 0;
  int _lastReconciledSendRevision = 0;
  ({
    String draftText,
    List<OutgoingAttachment> localAttachments,
    List<OutgoingAttachment> sharedAttachments,
    List<int> replyIds,
  })?
  _restoredOnConnectionLoss;
  String? _loadedKey;
  AppData? _data;
  ConnectionStatus? _lastConnStatus;

  String get _buddySessionKey => 'buddy:${widget.buddyId}';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pasteImageAction = PasteImageAction(_pasteImage);
    _composerController.addListener(_onComposerTextChanged);
  }

  void _onComposerTextChanged() {
    final restored = _restoredOnConnectionLoss;
    if (restored != null &&
        _composerController.text.trim() != restored.draftText) {
      _restoredOnConnectionLoss = null;
      _data?.buddies.clearPendingSend(widget.daemonId, widget.buddyId);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final AppData data = AppScope.of(context);
    if (!identical(_data, data)) {
      _data?.connections.removeListener(_onConnectionsChanged);
      _data?.buddies.removeListener(_onBuddiesChanged);
      _data?.buddyVoice.removeListener(_onVoiceChanged);
      _data = data;
      _lastConnStatus = data.connections.statusOf(widget.daemonId);
      _seenVoiceErrorSeq = data.buddyVoice.errorSequence;
      _lastReconciledSendRevision = data.buddies.reconciledSendRevisionFor(
        widget.daemonId,
        widget.buddyId,
      );
      data.connections.addListener(_onConnectionsChanged);
      data.buddies.addListener(_onBuddiesChanged);
      data.buddyVoice.addListener(_onVoiceChanged);
    }
    _ensureLoaded();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _lastMarkReadAttemptedUnread = 0;
      _maybeMarkRead();
    }
  }

  @override
  void didUpdateWidget(BuddyChatPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.daemonId != widget.daemonId ||
        oldWidget.buddyId != widget.buddyId) {
      _attachments.clear();
      _pastedImageCount = 0;
      _openReply = null;
      _settledReplies.clear();
      _revision = -1;
      _active = false;
      _timeline = TurnCache<TimelineItem>(
        (List<SessionEvent> events, bool running) =>
            deriveTimelineItems(events, running: running),
      );
      _items = const <TimelineItem>[];
      _turnSeed = 0;
      _tail = null;
      _activity = 0;
      _markingRead = false;
      _lastMarkReadAttemptedUnread = 0;
      _restoredOnConnectionLoss = null;
      _lastReconciledSendRevision =
          _data?.buddies.reconciledSendRevisionFor(
            widget.daemonId,
            widget.buddyId,
          ) ??
          0;
      _lastConnStatus = _data?.connections.statusOf(widget.daemonId);
      _ensureLoaded();
    }
  }

  void _onConnectionsChanged() {
    final AppData? data = _data;
    if (data == null || !mounted) return;
    final ConnectionStatus next = data.connections.statusOf(widget.daemonId);
    final ConnectionStatus? prev = _lastConnStatus;
    _lastConnStatus = next;
    if (next == ConnectionStatus.connected &&
        prev != ConnectionStatus.connected) {
      unawaited(data.buddyVoice.refreshAvailability(widget.daemonId));
      if ((!data.buddies.hasLoadedHistoryFor(widget.daemonId, widget.buddyId) ||
              data.buddies.historyStatusFor(widget.daemonId, widget.buddyId) ==
                  HistoryStatus.failed) &&
          !data.buddies.isLoadingHistoryFor(widget.daemonId, widget.buddyId)) {
        _retryLoadHistory();
      }
    } else if (!next.outOfReach) {
      _maybeMarkRead();
    }
  }

  void _onBuddiesChanged() {
    _maybeMarkRead();
    final AppData? data = _data;
    if (data == null || !mounted) return;
    final int revision = data.buddies.reconciledSendRevisionFor(
      widget.daemonId,
      widget.buddyId,
    );
    if (revision == _lastReconciledSendRevision) return;
    _lastReconciledSendRevision = revision;
    final restored = _restoredOnConnectionLoss;
    if (restored == null) return;
    _restoredOnConnectionLoss = null;
    if (_composerController.text.trim() == restored.draftText &&
        _composerController.text.isNotEmpty) {
      _composerController.clear();
    }
    if (restored.localAttachments.isNotEmpty) {
      setState(() {
        for (final OutgoingAttachment file in restored.localAttachments) {
          _attachments.remove(file);
        }
      });
    }
    if (restored.sharedAttachments.isNotEmpty) {
      data.shares.removeStaged(
        widget.daemonId,
        _buddySessionKey,
        restored.sharedAttachments,
      );
    }
    if (restored.replyIds.isNotEmpty) {
      data.replies.remove(widget.daemonId, _buddySessionKey, restored.replyIds);
    }
  }

  void _onVoiceChanged() {
    final AppData? data = _data;
    if (data == null || !mounted) return;
    final int seq = data.buddyVoice.errorSequence;
    if (seq != _seenVoiceErrorSeq) {
      _seenVoiceErrorSeq = seq;
      final String? msg = data.buddyVoice.lastErrorMessage;
      if (msg != null && msg.isNotEmpty) {
        showToast(context, msg, tone: ToastTone.error);
      }
    }
  }

  bool get _isAppForeground {
    final AppLifecycleState? state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  void _maybeMarkRead({bool defer = false}) {
    final AppData? data = _data;
    if (data == null || !mounted || !_isAppForeground) return;
    final bool dormant = data.connections.statusOf(widget.daemonId).outOfReach;
    final Buddy? buddy = data.buddies.buddyById(widget.daemonId, widget.buddyId);
    if (buddy == null) return;
    if (buddy.unreadCount == 0) {
      if (!_markingRead) _lastMarkReadAttemptedUnread = 0;
      return;
    }
    if (dormant ||
        _markingRead ||
        buddy.unreadCount == _lastMarkReadAttemptedUnread ||
        !data.buddies.hasLoadedHistoryFor(widget.daemonId, widget.buddyId)) {
      return;
    }
    _markingRead = true;
    _lastMarkReadAttemptedUnread = buddy.unreadCount;
    final String daemonId = widget.daemonId;
    final String buddyId = widget.buddyId;
    Future<void> run() async {
      try {
        if (!mounted ||
            !_isAppForeground ||
            widget.daemonId != daemonId ||
            widget.buddyId != buddyId) {
          return;
        }
        await data.buddies.markRead(daemonId, buddyId);
        _lastMarkReadAttemptedUnread = 0;
      } on Object {
        // Keep _lastMarkReadAttemptedUnread so a failing markRead never loops.
      } finally {
        _markingRead = false;
      }
    }

    if (defer) {
      Future<void>.microtask(run);
    } else {
      unawaited(run());
    }
  }

  void _retryLoadHistory() {
    final AppData? data = _data;
    if (data == null || !mounted) return;
    _lastMarkReadAttemptedUnread = 0;
    final String daemonId = widget.daemonId;
    final String buddyId = widget.buddyId;
    unawaited(
      data.buddies
          .loadBuddyDetails(daemonId, buddyId)
          .catchError((Object _) {}),
    );
  }

  void _ensureLoaded() {
    final String key = '${widget.daemonId}:${widget.buddyId}';
    if (_loadedKey == key) return;
    _loadedKey = key;
    final AppData data = AppScope.of(context);
    _settledReplies
      ..clear()
      ..addAll(
        data.replies
            .repliesFor(widget.daemonId, _buddySessionKey)
            .map((ReplyDraft r) => r.id),
      );
    final String daemonId = widget.daemonId;
    final String buddyId = widget.buddyId;
    Future<void>.microtask(() {
      if (!mounted) return;
      unawaited(
        data.buddies
            .loadBuddyDetails(daemonId, buddyId)
            .catchError((Object _) {}),
      );
      if (data.buddyVoice.isSupported) {
        unawaited(data.buddyVoice.refreshAvailability(daemonId));
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _data?.connections.removeListener(_onConnectionsChanged);
    _data?.buddies.removeListener(_onBuddiesChanged);
    _data?.buddyVoice.removeListener(_onVoiceChanged);
    _bounce.dispose();
    _composerController
      ..removeListener(_onComposerTextChanged)
      ..dispose();
    _composerFocus.dispose();
    super.dispose();
  }

  Future<void> _pickFiles() async {
    final AttachmentPicker picker =
        widget.attachmentPicker ?? defaultAttachmentPicker;
    final List<({String name, Uint8List bytes})> picked;
    try {
      picked = await picker();
    } on Object {
      return;
    }
    if (!mounted || picked.isEmpty) return;
    setState(() {
      _attachments.addAll(<OutgoingAttachment>[
        for (final ({String name, Uint8List bytes}) file in picked)
          OutgoingAttachment(
            name: file.name,
            mimeType: mimeTypeForFileName(file.name),
            data: base64Encode(file.bytes),
          ),
      ]);
    });
  }

  Future<bool> _pasteImage() async {
    final ClipboardImageReader reader =
        widget.clipboardImageReader ?? (() => Pasteboard.image);
    final Uint8List? bytes;
    try {
      bytes = await reader();
    } on Object {
      return false;
    }
    if (!mounted || bytes == null || bytes.isEmpty) return false;
    await _addPastedImage(bytes);
    return true;
  }

  void _onContentInserted(KeyboardInsertedContent content) {
    final Uint8List? bytes = content.data;
    if (!isImageMimeType(content.mimeType) || bytes == null || bytes.isEmpty) {
      return;
    }
    unawaited(_addPastedImage(bytes, fallbackMimeType: content.mimeType));
  }

  Future<void> _addPastedImage(
    Uint8List bytes, {
    String? fallbackMimeType,
  }) async {
    final OutgoingAttachment staged = await preparePastedImageAttachment(
      bytes,
      sequenceNumber: _pastedImageCount + 1,
      fallbackMimeType: fallbackMimeType,
    );
    if (!mounted) return;
    setState(() {
      _pastedImageCount += 1;
      _attachments.add(staged);
    });
  }

  Widget _buildContextMenu(
    BuildContext context,
    EditableTextState editableTextState,
  ) {
    final List<ContextMenuButtonItem> items = <ContextMenuButtonItem>[
      for (final ContextMenuButtonItem item
          in editableTextState.contextMenuButtonItems)
        if (item.type == ContextMenuButtonType.paste)
          item.copyWith(
            onPressed: () {
              editableTextState.hideToolbar();
              unawaited(_pasteFromToolbar(editableTextState));
            },
          )
        else
          item,
    ];
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: items,
    );
  }

  Future<void> _pasteFromToolbar(EditableTextState editableTextState) async {
    if (!await _pasteImage()) {
      await editableTextState.pasteText(SelectionChangedCause.toolbar);
    }
  }

  Future<void> _openLocalFile(String path) async {
    if (_choosingFile) return;
    _choosingFile = true;
    try {
      final AppData data = AppScope.of(context);
      await openSessionLocalFile(
        context,
        client: data.clientFor(widget.daemonId),
        sessionId: _buddySessionKey,
        path: path,
      );
    } finally {
      _choosingFile = false;
    }
  }

  Future<void> _send() async {
    final AppData data = AppScope.of(context);
    final String text = _composerController.text.trim();
    final List<OutgoingAttachment> localAttachments =
        List<OutgoingAttachment>.of(_attachments);
    final List<OutgoingAttachment> sharedAttachments =
        List<OutgoingAttachment>.of(
          data.shares.stagedFor(widget.daemonId, _buddySessionKey),
        );
    final List<OutgoingAttachment> allAttachments = <OutgoingAttachment>[
      ...localAttachments,
      ...sharedAttachments,
    ];
    final List<ReplyDraft> replies = List<ReplyDraft>.of(
      data.replies.repliesFor(widget.daemonId, _buddySessionKey),
    );
    final List<int> replyIds = <int>[
      for (final ReplyDraft reply in replies) reply.id,
    ];
    final String message = formatMessageWithReplies(replies, text);
    final bool alreadySending =
        _sending ||
        data.buddies.outgoingFor(widget.daemonId, widget.buddyId).isNotEmpty;
    if ((message.isEmpty && allAttachments.isEmpty) || alreadySending) return;
    _restoredOnConnectionLoss = null;
    final int reconciledBefore = data.buddies.reconciledSendRevisionFor(
      widget.daemonId,
      widget.buddyId,
    );
    setState(() {
      _sending = true;
      _openReply = null;
      _followLatestRequest++;
      _composerController.clear();
      _attachments.clear();
    });
    try {
      await data.buddies.sendMessage(
        widget.daemonId,
        widget.buddyId,
        message,
        attachments: allAttachments,
        draftText: text,
        onDraftConfirmed: () {
          if (sharedAttachments.isNotEmpty) {
            data.shares.removeStaged(
              widget.daemonId,
              _buddySessionKey,
              sharedAttachments,
            );
          }
          if (replyIds.isNotEmpty) {
            data.replies.remove(widget.daemonId, _buddySessionKey, replyIds);
          }
        },
      );
      if (sharedAttachments.isNotEmpty) {
        data.shares.removeStaged(
          widget.daemonId,
          _buddySessionKey,
          sharedAttachments,
        );
      }
      if (replies.isNotEmpty) {
        data.replies.remove(widget.daemonId, _buddySessionKey, replyIds);
      }
      if (!mounted) return;
      setState(() => _followLatestRequest++);
    } on Object catch (error) {
      if (!mounted) return;
      if (error is DaemonConnectionError &&
          data.buddies.reconciledSendRevisionFor(
                widget.daemonId,
                widget.buddyId,
              ) !=
              reconciledBefore) {
        if (sharedAttachments.isNotEmpty) {
          data.shares.removeStaged(
            widget.daemonId,
            _buddySessionKey,
            sharedAttachments,
          );
        }
        if (replyIds.isNotEmpty) {
          data.replies.remove(widget.daemonId, _buddySessionKey, replyIds);
        }
        setState(() => _followLatestRequest++);
        return;
      }
      if (error is DaemonConnectionError) {
        _restoredOnConnectionLoss = (
          draftText: text,
          localAttachments: localAttachments,
          sharedAttachments: sharedAttachments,
          replyIds: replyIds,
        );
      } else {
        _restoredOnConnectionLoss = null;
      }
      _composerController.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      setState(() => _attachments.addAll(localAttachments));
      if (!(MediaQuery.maybeDisableAnimationsOf(context) ?? false)) {
        unawaited(_bounce.forward(from: 0));
      }
      showToast(context, 'Send failed: $error', tone: ToastTone.error);
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Future<void> _cancel() async {
    try {
      await AppScope.of(
        context,
      ).buddies.cancel(widget.daemonId, widget.buddyId);
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Cancel failed: $error', tone: ToastTone.error);
    }
  }

  Future<void> _nudge() async {
    try {
      await AppScope.of(context).buddies.nudge(widget.daemonId, widget.buddyId);
      if (!mounted) return;
      showToast(context, 'Triggered heartbeat check', tone: ToastTone.info);
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Check failed: $error', tone: ToastTone.error);
    }
  }

  Future<void> _togglePause(Buddy buddy) async {
    try {
      await AppScope.of(context).buddies.updateBuddy(
        widget.daemonId,
        buddy.id,
        paused: !buddy.paused,
      );
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Could not update Buddy: $error', tone: ToastTone.error);
    }
  }

  Future<void> _openConfig(Buddy buddy) async {
    final AppData data = AppScope.of(context);
    await Navigator.of(context).push<Buddy>(
      MaterialPageRoute<Buddy>(
        builder: (BuildContext _) => AppScope(
          data: data,
          child: BuddyConfigPage(daemonId: widget.daemonId, existing: buddy),
        ),
      ),
    );
  }

  Future<void> _endRemoteCall(Buddy buddy) async {
    if (_endingRemoteCall) return;
    setState(() => _endingRemoteCall = true);
    try {
      await AppScope.of(context).buddyVoice.endRemoteCall(
        daemonId: widget.daemonId,
        buddyId: buddy.id,
        reason: 'ended by user',
      );
      if (!mounted) return;
      showToast(context, 'Ended voice call with ${buddy.name}', tone: ToastTone.info);
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Could not end call: $error', tone: ToastTone.error);
    } finally {
      if (mounted) setState(() => _endingRemoteCall = false);
    }
  }

  Future<void> _toggleCall(Buddy buddy) async {
    final AppData data = AppScope.of(context);
    final ActiveBuddyVoiceCall? current = data.buddyVoice.activeCall;
    if (current != null &&
        current.daemonId == widget.daemonId &&
        current.buddyId == buddy.id) {
      await data.buddyVoice.endCall(reason: 'ended by user');
      return;
    }
    if (buddy.status == BuddyStatus.onCall) {
      await _endRemoteCall(buddy);
      return;
    }
    if (current != null) {
      showToast(
        context,
        'Already on a call with ${current.buddyName}',
        tone: ToastTone.info,
      );
      return;
    }
    if (data.buddyVoice.hasCheckedAvailabilityFor(widget.daemonId) &&
        !data.buddyVoice.isVoiceAvailableFor(widget.daemonId)) {
      final bool available = await data.buddyVoice.refreshAvailability(
        widget.daemonId,
      );
      if (!mounted) return;
      if (!available) {
        showToast(
          context,
          'Set GEMINI_API_KEY in Daemon Environment to call ${buddy.name}',
          tone: ToastTone.info,
        );
        return;
      }
    }
    try {
      await data.buddyVoice.startCall(daemonId: widget.daemonId, buddy: buddy);
    } on DaemonError catch (error) {
      if (!mounted) return;
      if (error.code == kErrProviderUnavailable) {
        unawaited(data.buddyVoice.refreshAvailability(widget.daemonId));
        showToast(
          context,
          'Set GEMINI_API_KEY in Daemon Environment to call ${buddy.name}',
          tone: ToastTone.info,
        );
      } else {
        showToast(context, 'Could not start call: $error', tone: ToastTone.error);
      }
    } on Object catch (error) {
      if (!mounted) return;
      showToast(context, 'Could not start call: $error', tone: ToastTone.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final SpeedDialColors colors = Theme.of(context).speedDialColors;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.buddies,
        data.buddyVoice,
        data.connections,
        data.shares,
        data.replies,
      ]),
      builder: (BuildContext context, Widget? _) {
        final Buddy? buddy = data.buddies.buddyById(
          widget.daemonId,
          widget.buddyId,
        );
        if (buddy == null) {
          return const Center(child: Text('Select a Buddy to start chatting.'));
        }
        final List<OutgoingAttachment> sharedAttachments = data.shares
            .stagedFor(widget.daemonId, _buddySessionKey);
        final List<ReplyDraft> replies = data.replies.repliesFor(
          widget.daemonId,
          _buddySessionKey,
        );
        final ConnectionStatus conn = data.connections.statusOf(widget.daemonId);
        final bool dormant = conn.outOfReach;
        final Color? buddyColor = parseBuddyColor(buddy.color);
        final List<SessionEvent> events = data.buddies.eventsFor(
          widget.daemonId,
          widget.buddyId,
        );
        final List<OutgoingMessage> outgoing = data.buddies.outgoingFor(
          widget.daemonId,
          widget.buddyId,
        );
        final bool sending = _sending || outgoing.isNotEmpty;
        final ActiveBuddyVoiceCall? activeVoiceCall =
            data.buddyVoice.activeCall;
        final bool onCallWithThisBuddy =
            activeVoiceCall != null &&
            activeVoiceCall.daemonId == widget.daemonId &&
            activeVoiceCall.buddyId == buddy.id;
        final bool remoteCallActive =
            !onCallWithThisBuddy && buddy.status == BuddyStatus.onCall;
        final bool onCall = onCallWithThisBuddy || remoteCallActive;
        final bool active =
            !dormant &&
            (buddy.status == BuddyStatus.running ||
                buddy.status == BuddyStatus.checking ||
                buddy.status == BuddyStatus.waking);
        final int revision = data.buddies.revisionFor(
          widget.daemonId,
          widget.buddyId,
        );
        if (revision != _revision || active != _active) {
          _revision = revision;
          _active = active;
          _items = _timeline.update(events, running: active);
          _turnSeed = latestTurnSeed(_items);
          final SessionEvent? tail = events.isEmpty ? null : events.last;
          if (_tail != null && tail != null && !identical(tail, _tail)) {
            _activity++;
          }
          _tail = tail;
        }
        final TurnHeat heat = buddyTurnHeatFor(
          buddy.status,
          _items,
          sending: sending,
        );
        final String? turnStatusLabel =
            !dormant && buddy.status == BuddyStatus.checking
                ? buddy.activeTurnLabel
                : null;
        final DateTime? turnSince =
            !dormant &&
                (buddy.status == BuddyStatus.checking ||
                    buddy.status == BuddyStatus.running)
            ? buddy.activeTurnStartedAt
            : null;
        final String? unreachable = switch (conn) {
          ConnectionStatus.failed => 'Daemon unreachable',
          final ConnectionStatus link when link.outOfReach => 'Reconnecting…',
          _ => null,
        };
        final bool catchingUp =
            data.buddies.isCatchingUpFor(widget.daemonId, widget.buddyId) &&
            !dormant;
        final bool showQuiet = data.buddies.showQuietChecksFor(
          widget.daemonId,
          widget.buddyId,
        );
        final HistoryStatus historyStatus = data.buddies.historyStatusFor(
          widget.daemonId,
          widget.buddyId,
        );
        final Object? historyError = data.buddies.historyErrorFor(
          widget.daemonId,
          widget.buddyId,
        );
        final bool hasLoadedHistory = data.buddies.hasLoadedHistoryFor(
          widget.daemonId,
          widget.buddyId,
        );
        if (buddy.unreadCount == 0) {
          if (!_markingRead) _lastMarkReadAttemptedUnread = 0;
        } else {
          _maybeMarkRead(defer: true);
        }
        final bool bare = _items.isEmpty && outgoing.isEmpty && !active;
        final bool historyFailed = historyStatus == HistoryStatus.failed;
        final bool loadingHistory =
            historyStatus == HistoryStatus.loading ||
            (!hasLoadedHistory && !historyFailed);

        final bool reducedMotion =
            MediaQuery.maybeDisableAnimationsOf(context) ?? false;
        final Widget callStageSection = onCallWithThisBuddy
            ? BuddyCallStage(
                call: activeVoiceCall,
                dormant: dormant,
                onToggleMute: () => unawaited(data.buddyVoice.toggleMute()),
                onToggleSpeakerphone: () =>
                    unawaited(data.buddyVoice.toggleSpeakerphone()),
                onEndCall: () => unawaited(
                  data.buddyVoice.endCall(reason: 'ended by user'),
                ),
              )
            : remoteCallActive
            ? Container(
                key: const Key('buddy-remote-call-banner'),
                margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: colors.running.withValues(alpha: 0.12),
                  border: Border.all(
                    color: colors.running.withValues(alpha: 0.55),
                  ),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.phone_in_talk_outlined,
                      size: 16,
                      color: colors.running,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${buddy.name} has an active voice call on another '
                        'device (or left open after a restart).',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    TextButton(
                      key: const Key('buddy-remote-call-end-button'),
                      onPressed: dormant || _endingRemoteCall
                          ? null
                          : () => unawaited(_endRemoteCall(buddy)),
                      child: Text(
                        _endingRemoteCall ? 'Ending…' : 'End call',
                        style: TextStyle(color: colors.error),
                      ),
                    ),
                  ],
                ),
              )
            : const SizedBox.shrink();

        return Column(
          children: <Widget>[
            const FileTransferBanner(),
            // Slim single-line status strip (the app top bar already shows the
            // Buddy's name, so avoid repeating a second full title header).
            Container(
              padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Row(
                children: <Widget>[
                  BuddyStatusGlyph(
                    status: sending && buddy.status == BuddyStatus.idle
                        ? BuddyStatus.waking
                        : buddy.status,
                    size: 17,
                    dormant: dormant,
                    color: buddyColor,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _subtitleFor(buddy, dormant: dormant),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (showQuiet)
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: Tooltip(
                        message: 'Showing silent heartbeats in timeline',
                        child: Icon(
                          Icons.visibility_outlined,
                          size: 15,
                          color: scheme.primary,
                        ),
                      ),
                    ),
                  if (data.buddyVoice.isSupported || remoteCallActive)
                    IconButton(
                      key: const Key('buddy-call-button'),
                      tooltip: onCallWithThisBuddy
                          ? (activeVoiceCall.phase ==
                                    BuddyVoiceCallPhase.ringing
                                ? 'Cancel call'
                                : 'End voice call')
                          : (remoteCallActive
                                ? 'End active voice call'
                                : 'Call ${buddy.name}'),
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        onCall ? Icons.call_end : Icons.call,
                        size: 18,
                        color: onCall
                            ? colors.error
                            : (!dormant && !active && !sending
                                  ? scheme.primary
                                  : null),
                      ),
                      onPressed: dormant ||
                              _endingRemoteCall ||
                              (!onCall && (active || sending))
                          ? null
                          : () => unawaited(_toggleCall(buddy)),
                    ),
                  IconButton(
                    key: const Key('buddy-config-button'),
                    tooltip: 'Configure Buddy',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.tune, size: 18),
                    onPressed: () => _openConfig(buddy),
                  ),
                  PopupMenuButton<_BuddyMenuAction>(
                    key: const Key('buddy-more-menu'),
                    tooltip: 'More Buddy actions',
                    icon: const Icon(Icons.more_horiz, size: 18),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 36,
                      minHeight: 36,
                    ),
                    onSelected: (_BuddyMenuAction action) {
                      switch (action) {
                        case _BuddyMenuAction.nudge:
                          if (!dormant && !buddy.paused) _nudge();
                        case _BuddyMenuAction.togglePause:
                          if (!dormant) _togglePause(buddy);
                        case _BuddyMenuAction.toggleSilent:
                          if (!dormant) {
                            data.buddies.toggleShowQuietChecks(
                              widget.daemonId,
                              widget.buddyId,
                            );
                          }
                      }
                    },
                    itemBuilder: (BuildContext context) =>
                        <PopupMenuEntry<_BuddyMenuAction>>[
                          PopupMenuItem<_BuddyMenuAction>(
                            key: const Key('buddy-nudge-button'),
                            value: _BuddyMenuAction.nudge,
                            enabled: !dormant && !buddy.paused,
                            child: const ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(Icons.bolt_outlined, size: 18),
                              title: Text('Check in now'),
                            ),
                          ),
                          PopupMenuItem<_BuddyMenuAction>(
                            key: const Key('buddy-pause-button'),
                            value: _BuddyMenuAction.togglePause,
                            enabled: !dormant,
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(
                                buddy.paused
                                    ? Icons.play_arrow_outlined
                                    : Icons.pause_outlined,
                                size: 18,
                              ),
                              title: Text(
                                buddy.paused ? 'Resume Buddy' : 'Pause Buddy',
                              ),
                            ),
                          ),
                          const PopupMenuDivider(),
                          CheckedPopupMenuItem<_BuddyMenuAction>(
                            key: const Key('buddy-toggle-quiet-checks'),
                            value: _BuddyMenuAction.toggleSilent,
                            enabled: !dormant,
                            checked: showQuiet,
                            child: const Text('Show silent heartbeats'),
                          ),
                        ],
                  ),
                ],
              ),
            ),

            if (reducedMotion)
              callStageSection
            else
              AnimatedSize(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: callStageSection,
              ),

            if (!dormant && buddy.status == BuddyStatus.error)
              _BuddyErrorBanner(
                message: buddy.lastError,
                onRetry: !buddy.paused && !active && !sending ? _nudge : null,
              ),

            // Pending watcher approval callout (steady ember/amber border)
            if (buddy.pendingWatcherApprovals > 0)
              Container(
                key: const Key('buddy-pending-approvals-banner'),
                margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: colors.waitingPermission.withValues(alpha: 0.12),
                  border: Border.all(
                    color: colors.waitingPermission.withValues(alpha: 0.55),
                  ),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.shield_outlined,
                      size: 16,
                      color: colors.waitingPermission,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${buddy.pendingWatcherApprovals} watcher '
                        '${buddy.pendingWatcherApprovals == 1 ? 'script awaits' : 'scripts await'} '
                        'approval in the Watchers tab.',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    if (widget.onOpenWatchers != null)
                      TextButton(
                        onPressed: widget.onOpenWatchers,
                        child: const Text('Review'),
                      ),
                  ],
                ),
              ),

            // Timeline
            Expanded(
              child: bare && (loadingHistory || historyFailed)
                  ? Stack(
                      key: const ValueKey<String>('buddy-history-placeholder'),
                      fit: StackFit.expand,
                      children: <Widget>[
                        HistorySkeleton(
                          failed: historyFailed || dormant,
                          caption: historyFailed || dormant
                              ? null
                              : 'Loading history…',
                        ),
                        if (historyFailed)
                          Align(
                            alignment: Alignment.bottomCenter,
                            child: _BuddyHistoryError(
                              error: historyError,
                              onRetry: _retryLoadHistory,
                            ),
                          ),
                      ],
                    )
                  : bare
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            BuddyStatusGlyph(
                              status: buddy.status,
                              size: 64,
                              dormant: dormant,
                              glow: true,
                              color: buddyColor,
                            ),
                            const SizedBox(height: 14),
                            Text(
                              'Say hi to ${buddy.name}',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              buddy.persona.isNotEmpty
                                  ? buddy.persona
                                  : 'One continuous stream backed by SQLite memory, memos, and watchers.',
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                    )
                  : Column(
                      children: <Widget>[
                        if (historyFailed && !dormant)
                          _BuddyHistoryError(
                            error: historyError,
                            onRetry: _retryLoadHistory,
                          ),
                        Expanded(
                          child: Timeline(
                            items: _items,
                            outgoing: outgoing,
                            delivered: data.buddies.deliveredSeqsFor(
                              widget.daemonId,
                              widget.buddyId,
                            ),
                            heat: heat,
                            turnSeed: _turnSeed,
                            activity: _activity,
                            followLatestRequest: _followLatestRequest,
                            catchingUp: catchingUp,
                            hasOlder: data.buddies.hasMoreHistoryFor(
                              widget.daemonId,
                              widget.buddyId,
                            ),
                            loadingOlder: data.buddies.isLoadingOlderHistoryFor(
                              widget.daemonId,
                              widget.buddyId,
                            ),
                            onLoadOlder: () => data.buddies.loadMoreHistory(
                              widget.daemonId,
                              widget.buddyId,
                            ),
                            unreachable: unreachable,
                            flameColor: buddyColor,
                            turnStatusLabel: turnStatusLabel,
                            turnSince: turnSince,
                            openLocalFile: _openLocalFile,
                            onReply: (String quote, String reply) =>
                                data.replies.add(
                                  widget.daemonId,
                                  _buddySessionKey,
                                  quote,
                                  reply,
                                ),
                            stagedQuotes: <String>[
                              for (final ReplyDraft reply in replies)
                                reply.quote,
                            ],
                            attachmentLoader: (String attachmentId) => data
                                .clientFor(widget.daemonId)
                                .readAttachment(_buddySessionKey, attachmentId),
                          ),
                        ),
                      ],
                    ),
            ),

            // Composer — matches regular chat Composer (file attach, paste,
            // attachment chips, and send/stop inside TextField suffixIcon so
            // Android padded tap targets never drift out of vertical alignment
            // with the input border).
            Material(
              color: scheme.surfaceContainerLow,
              child: SafeArea(
                top: false,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    const Divider(height: 1),
                    AnimatedBuilder(
                      animation: _bounce,
                      builder: _shake,
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          8,
                          8,
                          8,
                          widget.mobileHomeChip == null ? 8 : 4,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            if (_attachments.isNotEmpty ||
                                sharedAttachments.isNotEmpty ||
                                replies.isNotEmpty)
                              AttachmentChips(
                                key: const Key('buddy-attachment-chips'),
                                replies: <Widget>[
                                  for (final ReplyDraft reply in replies)
                                    ReplyChip(
                                      key: ValueKey<String>(
                                        'reply-chip-${reply.id}',
                                      ),
                                      reply: reply,
                                      open: reply.id == _openReply,
                                      fresh: !_settledReplies.contains(
                                        reply.id,
                                      ),
                                      onTap: () => setState(
                                        () => _openReply =
                                            _openReply == reply.id
                                            ? null
                                            : reply.id,
                                      ),
                                      onRemove: () {
                                        if (_openReply == reply.id) {
                                          setState(() => _openReply = null);
                                        }
                                        data.replies.remove(
                                          widget.daemonId,
                                          _buddySessionKey,
                                          <int>[reply.id],
                                        );
                                      },
                                    ),
                                ],
                                attachments: <OutgoingAttachment>[
                                  ..._attachments,
                                  ...sharedAttachments,
                                ],
                                onRemove: (OutgoingAttachment attachment) {
                                  if (sharedAttachments.contains(attachment)) {
                                    data.shares.removeStaged(
                                      widget.daemonId,
                                      _buddySessionKey,
                                      <OutgoingAttachment>[attachment],
                                    );
                                  } else {
                                    setState(
                                      () => _attachments.remove(attachment),
                                    );
                                  }
                                },
                              ),
                            _openReplyEditor(data, replies),
                            Actions(
                              actions: <Type, Action<Intent>>{
                                PasteTextIntent: _pasteImageAction,
                              },
                              child: Focus(
                                onKeyEvent: (FocusNode _, KeyEvent event) {
                                  if (event is KeyDownEvent &&
                                      event.logicalKey ==
                                          LogicalKeyboardKey.enter &&
                                      !HardwareKeyboard
                                          .instance
                                          .isShiftPressed) {
                                    unawaited(_send());
                                    return KeyEventResult.handled;
                                  }
                                  return KeyEventResult.ignored;
                                },
                                child: TextField(
                                  key: const Key('buddy-composer-input'),
                                  controller: _composerController,
                                  focusNode: _composerFocus,
                                  enabled: !dormant && !onCall,
                                  minLines: 1,
                                  maxLines: 5,
                                  keyboardType: TextInputType.multiline,
                                  textInputAction: TextInputAction.newline,
                                  contentInsertionConfiguration:
                                      ContentInsertionConfiguration(
                                        onContentInserted: _onContentInserted,
                                      ),
                                  contextMenuBuilder: _buildContextMenu,
                                  decoration: InputDecoration(
                                    hintText: dormant
                                        ? 'Daemon unreachable…'
                                        : (onCall
                                              ? 'On a voice call — hang up to type…'
                                              : (active
                                                    ? 'Queue a message for ${buddy.name}…'
                                                    : 'Message ${buddy.name}…')),
                                    prefixIcon: IconButton(
                                      key: const Key('buddy-attach-button'),
                                      tooltip: 'Attach files',
                                      icon: const Icon(Icons.attach_file),
                                      onPressed: dormant || onCall || sending
                                          ? null
                                          : _pickFiles,
                                    ),
                                    suffixIcon:
                                        ValueListenableBuilder<
                                          TextEditingValue
                                        >(
                                          valueListenable: _composerController,
                                          builder: (
                                            BuildContext context,
                                            TextEditingValue value,
                                            Widget? _,
                                          ) {
                                            final bool hasContent =
                                                value.text.trim().isNotEmpty ||
                                                _attachments.isNotEmpty ||
                                                sharedAttachments.isNotEmpty ||
                                                replies.isNotEmpty;
                                            final bool canSend =
                                                !dormant &&
                                                !sending &&
                                                hasContent;
                                            if (active) {
                                              return Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: <Widget>[
                                                  if (canSend)
                                                    IconButton(
                                                      key: const Key(
                                                        'buddy-send-button',
                                                      ),
                                                      tooltip:
                                                          'Queue for after this turn',
                                                      onPressed: _send,
                                                      style:
                                                          IconButton.styleFrom(
                                                            backgroundColor:
                                                                scheme.primary,
                                                            foregroundColor:
                                                                scheme
                                                                    .onPrimary,
                                                          ),
                                                      icon: const Icon(
                                                        Icons
                                                            .schedule_send_outlined,
                                                        size: 18,
                                                      ),
                                                    ),
                                                  Padding(
                                                    padding:
                                                        const EdgeInsets.all(4),
                                                    child: IconButton(
                                                      key: const Key(
                                                        'buddy-cancel-button',
                                                      ),
                                                      tooltip: 'Cancel turn',
                                                      onPressed: _cancel,
                                                      icon: const Icon(
                                                        Icons
                                                            .stop_circle_outlined,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              );
                                            }
                                            return Padding(
                                              padding: const EdgeInsets.all(4),
                                              child: IconButton(
                                                key: const Key(
                                                  'buddy-send-button',
                                                ),
                                                tooltip: 'Send message',
                                                onPressed: canSend
                                                    ? _send
                                                    : null,
                                                style: IconButton.styleFrom(
                                                  backgroundColor:
                                                      scheme.primary,
                                                  foregroundColor:
                                                      scheme.onPrimary,
                                                  disabledBackgroundColor:
                                                      Colors.transparent,
                                                  disabledForegroundColor:
                                                      scheme.onSurfaceVariant,
                                                ),
                                                icon: const Icon(
                                                  Icons.send,
                                                  size: 18,
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (widget.mobileHomeChip != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Center(child: widget.mobileHomeChip),
                      ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _shake(BuildContext context, Widget? child) => Transform.translate(
    offset: Offset(
      7 * math.sin(_bounce.value * math.pi * 5) * (1 - _bounce.value),
      0,
    ),
    child: child,
  );

  Widget _openReplyEditor(AppData data, List<ReplyDraft> replies) {
    ReplyDraft? open;
    for (final ReplyDraft reply in replies) {
      if (reply.id == _openReply) open = reply;
    }
    final ReplyDraft? reply = open;
    final Widget editor = reply == null
        ? const SizedBox(width: double.infinity)
        : ReplyEditor(
            key: ValueKey<int>(reply.id),
            reply: reply,
            onChanged: (String text) => data.replies.edit(
              widget.daemonId,
              _buddySessionKey,
              reply.id,
              text,
            ),
            onClose: () => setState(() => _openReply = null),
          );
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) return editor;
    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: editor,
    );
  }

  static String _subtitleFor(Buddy buddy, {required bool dormant}) {
    if (dormant) return 'Daemon unreachable';
    final List<String> parts = <String>[
      buddy.providerId,
      if (buddy.model != null && buddy.model!.isNotEmpty) buddy.model!,
      if (buddy.paused)
        'Paused'
      else if (buddy.heartbeatMinutes > 0)
        'Every ${_formatCadence(buddy.heartbeatMinutes)}'
      else
        'Manual only',
    ];
    return parts.join(' · ');
  }

  static String _formatCadence(int minutes) {
    if (minutes % 60 == 0) {
      final int hours = minutes ~/ 60;
      return '${hours}h';
    }
    return '${minutes}m';
  }
}

enum _BuddyMenuAction { nudge, togglePause, toggleSilent }

class _BuddyErrorBanner extends StatelessWidget {
  const _BuddyErrorBanner({required this.message, required this.onRetry});

  final String? message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final SpeedDialColors colors = theme.speedDialColors;
    final String? trimmed = message?.trim();
    final String detail = trimmed != null && trimmed.isNotEmpty
        ? trimmed
        : 'An error occurred during the last turn.';

    return Container(
      key: const Key('buddy-error-banner'),
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: colors.error.withValues(alpha: 0.10),
        border: Border.all(color: colors.error.withValues(alpha: 0.50)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(Icons.error_outline, size: 16, color: colors.error),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  'Last turn failed',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: colors.error,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 120),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      detail,
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (trimmed != null && trimmed.isNotEmpty)
            IconButton(
              key: const Key('buddy-error-copy-button'),
              tooltip: 'Copy error',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.copy_outlined, size: 16),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: trimmed));
                showToast(context, 'Copied error', tone: ToastTone.success);
              },
            ),
          if (onRetry != null)
            TextButton(
              key: const Key('buddy-error-retry-button'),
              onPressed: onRetry,
              child: const Text('Check in'),
            ),
        ],
      ),
    );
  }
}

class _BuddyHistoryError extends StatelessWidget {
  const _BuddyHistoryError({required this.error, required this.onRetry});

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
                key: const Key('buddy-history-retry'),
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
