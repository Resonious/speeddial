import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../state/replies_store.dart';
import '../../theme.dart';
import 'compaction.dart' show compactTokens;
import 'image_viewer.dart';
import 'model_picker.dart';
import 'queued_messages.dart';
import 'replies.dart';
import 'typed_text.dart';

/// Picks files for attachment. The record carries the file name and raw
/// bytes; the composer turns them into base64 [OutgoingAttachment]s.
typedef AttachmentPicker =
    Future<List<({String name, Uint8List bytes})>> Function();

typedef ClipboardImageReader = Future<Uint8List?> Function();

({String extension, String mimeType}) _imageFormat(
  Uint8List bytes, {
  String? fallbackMimeType,
}) {
  bool startsWith(List<int> signature) {
    if (bytes.length < signature.length) return false;
    for (int i = 0; i < signature.length; i++) {
      if (bytes[i] != signature[i]) return false;
    }
    return true;
  }

  if (startsWith(const <int>[0x89, 0x50, 0x4e, 0x47])) {
    return (extension: 'png', mimeType: 'image/png');
  }
  if (startsWith(const <int>[0xff, 0xd8, 0xff])) {
    return (extension: 'jpg', mimeType: 'image/jpeg');
  }
  if (startsWith(const <int>[0x47, 0x49, 0x46, 0x38])) {
    return (extension: 'gif', mimeType: 'image/gif');
  }
  if (startsWith(const <int>[0x42, 0x4d])) {
    return (extension: 'bmp', mimeType: 'image/bmp');
  }
  if (bytes.length >= 12 &&
      startsWith(const <int>[0x52, 0x49, 0x46, 0x46]) &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return (extension: 'webp', mimeType: 'image/webp');
  }
  if (startsWith(const <int>[0x49, 0x49, 0x2a, 0x00]) ||
      startsWith(const <int>[0x4d, 0x4d, 0x00, 0x2a])) {
    return (extension: 'tiff', mimeType: 'image/tiff');
  }
  if (_looksLikeSvg(bytes)) {
    return (extension: 'svg', mimeType: 'image/svg+xml');
  }
  final String? fallback = fallbackMimeType
      ?.split(';')
      .first
      .trim()
      .toLowerCase();
  return switch (fallback) {
    'image/jpeg' || 'image/jpg' => (extension: 'jpg', mimeType: 'image/jpeg'),
    'image/gif' => (extension: 'gif', mimeType: 'image/gif'),
    'image/bmp' => (extension: 'bmp', mimeType: 'image/bmp'),
    'image/webp' => (extension: 'webp', mimeType: 'image/webp'),
    'image/tiff' => (extension: 'tiff', mimeType: 'image/tiff'),
    'image/svg+xml' => (extension: 'svg', mimeType: 'image/svg+xml'),
    _ => (extension: 'png', mimeType: 'image/png'),
  };
}

bool _looksLikeSvg(Uint8List bytes) {
  if (bytes.isEmpty) return false;
  final int end = bytes.length < 512 ? bytes.length : 512;
  int start = 0;
  if (end >= 3 && bytes[0] == 0xef && bytes[1] == 0xbb && bytes[2] == 0xbf) {
    start = 3;
  }
  final String head = utf8
      .decode(bytes.sublist(start, end), allowMalformed: true)
      .trimLeft()
      .toLowerCase();
  return head.startsWith('<svg') ||
      (head.startsWith('<?xml') && head.contains('<svg'));
}

/// Multiline message composer: Enter sends, Shift+Enter inserts a newline,
/// send is disabled while empty, and while the session is running a stop
/// button sits beside send, which then queues the message for after the
/// turn. Also mode/model controls, a file-attach button, the queued-message
/// tray, a pending-attachment chip row and a usage footer.
class Composer extends StatefulWidget {
  const Composer({
    super.key,
    this.focusNode,
    required this.status,
    this.sending = false,
    this.preparing = false,
    this.preparationStep,
    this.commands = const <NativeCommand>[],
    this.onSlashStarted,
    this.sessionControls,
    this.providerQualifiedModels = false,
    this.usage,
    this.footerCenter,
    this.model,
    this.models = const <String>[],
    this.onModelChanged,
    this.thinkingLevel,
    this.thinkingLevels = const <String>[],
    this.onThinkingChanged,
    this.draft = '',
    this.onDraftChanged,
    this.reconciledSendRevision = 0,
    this.reconciledDraftText,
    this.attachmentPicker,
    this.clipboardImageReader,
    this.sharedAttachments = const <OutgoingAttachment>[],
    this.onRemoveSharedAttachment,
    this.onSharedAttachmentsSent,
    this.replies = const <ReplyDraft>[],
    this.onEditReply,
    this.onRemoveReply,
    this.onRepliesSent,
    required this.onSend,
    required this.onStop,
    this.queue,
    this.queueEnabled = true,
    this.onSendQueued,
    this.onEditQueued,
    this.onRemoveQueued,
  });

  /// Optional focus node owned by the shell so session creation can move
  /// keyboard focus into the newly mounted composer.
  final FocusNode? focusNode;

  /// Current session status; drives the send/stop switch.
  final SessionStatus status;

  /// A sent message is still on its way to the daemon; sending again waits.
  final bool sending;
  final bool preparing;
  final String? preparationStep;

  /// Native commands advertised by the active harness session.
  final List<NativeCommand> commands;
  final VoidCallback? onSlashStarted;
  final Widget? sessionControls;
  final bool providerQualifiedModels;

  /// Latest context measurements and cost. The footer always reserves a line.
  final UsageInfo? usage;

  /// Optional compact control (such as the mobile Home chip) placed in the
  /// open middle of the usage footer row without adding vertical height.
  final Widget? footerCenter;

  /// Current model id: the picker's highlight when contained in [models],
  /// otherwise shown as static text (or as the picker button's label).
  final String? model;

  /// Selectable model ids advertised by the agent (ACP config option);
  /// empty when the provider has no model option.
  final List<String> models;

  /// Fires with the newly selected model id. When non-null (and [models] is
  /// non-empty) a searchable selector renders in place of the static model
  /// text.
  final ValueChanged<String>? onModelChanged;

  /// Current thinking level; shown only when [thinkingLevels] is non-empty.
  final String? thinkingLevel;

  /// Advertised thinking levels; when non-empty (and [onThinkingChanged] is
  /// given) a selector renders between the mode control and the model label.
  final List<String> thinkingLevels;

  /// Fires with the newly selected thinking level.
  final ValueChanged<String>? onThinkingChanged;

  /// Exact text saved for this session, restored when the composer mounts.
  final String draft;

  /// Persists exact composer text. During a send the previous draft remains
  /// saved until [onSend] succeeds, so closing the app while the request is
  /// in flight cannot discard it.
  final Future<void> Function(String text)? onDraftChanged;

  /// Increments whenever an ambiguous (connection-dropped or pre-restart) send
  /// is confirmed delivered on the daemon, so any untouched restored draft for
  /// [reconciledDraftText] can be cleared cleanly.
  final int reconciledSendRevision;
  final String? reconciledDraftText;

  /// Injectable file picker for tests; defaults to [FilePicker.platform]
  /// with `withData: true` when null. Files whose bytes come back null are
  /// skipped.
  final AttachmentPicker? attachmentPicker;

  /// Injectable clipboard image reader for tests; defaults to
  /// [Pasteboard.image].
  final ClipboardImageReader? clipboardImageReader;

  /// Attachment staged from Android sharing for this session. Kept by the
  /// share store so it survives composer remounts and send failures.
  final List<OutgoingAttachment> sharedAttachments;
  final ValueChanged<OutgoingAttachment>? onRemoveSharedAttachment;
  final ValueChanged<List<OutgoingAttachment>>? onSharedAttachmentsSent;

  /// Replies to selected timeline text, staged as chips beside the
  /// attachments. They ride ahead of the text (see
  /// [formatMessageWithReplies]) and are cleared through [onRepliesSent]
  /// only once the send succeeds.
  final List<ReplyDraft> replies;
  final void Function(int id, String reply)? onEditReply;
  final ValueChanged<int>? onRemoveReply;
  final ValueChanged<List<int>>? onRepliesSent;

  /// Starts a turn with [text] and [attachments]. Completes when the daemon
  /// accepted it; on failure (a [DaemonError] surfaced as a toast by the
  /// caller) the composer restores BOTH the text into the field and the
  /// attachments into the chip row so the draft is never lost. Returning a
  /// future is what lets the composer know the send outcome.
  final Future<void> Function(String text, List<OutgoingAttachment> attachments)
  onSend;
  final VoidCallback onStop;

  /// Messages the daemon holds until the running turn ends; the tray shows
  /// when non-empty.
  final SessionQueue? queue;

  /// False while the daemon is out of reach: queued actions are disabled.
  final bool queueEnabled;

  /// Steers a queued message into the running turn, or sends it now.
  final Future<void> Function(QueuedMessage message)? onSendQueued;

  /// Takes a queued message out of the queue, returning its draft (text and
  /// re-fetched attachments) for the composer to restore.
  final Future<({String text, List<OutgoingAttachment> attachments})> Function(
    QueuedMessage message,
  )?
  onEditQueued;
  final Future<void> Function(QueuedMessage message)? onRemoveQueued;

  @override
  State<Composer> createState() => _ComposerState();
}

class _SendMessageIntent extends Intent {
  const _SendMessageIntent();
}

class _InsertNewlineIntent extends Intent {
  const _InsertNewlineIntent();
}

class _MoveCommandIntent extends Intent {
  const _MoveCommandIntent(this.delta);
  final int delta;
}

class _DismissCommandIntent extends Intent {
  const _DismissCommandIntent();
}

/// Draft payload restored into the composer after a [DaemonConnectionError].
/// Cleared automatically if reconnect/resync confirms the daemon received it
/// before the user edits the draft.
class _RestoredOnConnectionLoss {
  const _RestoredOnConnectionLoss({
    required this.draftText,
    required this.localAttachments,
    required this.sharedAttachments,
    required this.replyIds,
  });

  final String draftText;
  final List<OutgoingAttachment> localAttachments;
  final List<OutgoingAttachment> sharedAttachments;
  final List<int> replyIds;
}

/// Default file picker: multi-select with bytes on every desktop, mobile,
/// and web platform (`file_picker` returns null on cancel).
Future<List<({String name, Uint8List bytes})>> defaultAttachmentPicker() async {
  final FilePickerResult? result = await FilePicker.platform.pickFiles(
    allowMultiple: true,
    withData: true,
  );
  if (result == null) return const <({String name, Uint8List bytes})>[];
  return <({String name, Uint8List bytes})>[
    for (final PlatformFile file in result.files)
      if (file.bytes != null) (name: file.name, bytes: file.bytes!),
  ];
}

/// Converts raw clipboard or keyboard image [bytes] into an
/// [OutgoingAttachment], re-encoding uncompressed BMPs (e.g. from Windows)
/// as PNG off the UI thread when possible.
Future<OutgoingAttachment> preparePastedImageAttachment(
  Uint8List bytes, {
  required int sequenceNumber,
  String? fallbackMimeType,
}) async {
  Uint8List imageBytes = bytes;
  ({String extension, String mimeType}) format = _imageFormat(
    imageBytes,
    fallbackMimeType: fallbackMimeType,
  );
  if (format.mimeType == 'image/bmp') {
    final Uint8List? png = await _bmpToPng(imageBytes);
    if (png != null) {
      imageBytes = png;
      format = (extension: 'png', mimeType: 'image/png');
    }
  }
  return OutgoingAttachment(
    name: sequenceNumber == 1
        ? 'pasted-image.${format.extension}'
        : 'pasted-image-$sequenceNumber.${format.extension}',
    mimeType: format.mimeType,
    data: base64Encode(imageBytes),
  );
}

Future<Uint8List?> _bmpToPng(Uint8List bmp) async {
  ui.Codec? codec;
  ui.Image? image;
  try {
    codec = await ui.instantiateImageCodec(bmp);
    image = (await codec.getNextFrame()).image;
    final ByteData? png = await image.toByteData(
      format: ui.ImageByteFormat.png,
    );
    return png?.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  } on Object {
    return null;
  } finally {
    image?.dispose();
    codec?.dispose();
  }
}

/// Intercepts [PasteTextIntent] so pasting an image stages an attachment
/// before falling back to normal text paste.
class PasteImageAction extends Action<PasteTextIntent> {
  PasteImageAction(this.onPaste);

  final Future<bool> Function() onPaste;

  @override
  Object? invoke(PasteTextIntent intent) {
    final Action<PasteTextIntent>? fallback = callingAction;
    unawaited(_invoke(intent, fallback));
    return null;
  }

  Future<void> _invoke(
    PasteTextIntent intent,
    Action<PasteTextIntent>? fallback,
  ) async {
    if (!await onPaste()) {
      fallback?.invoke(intent);
    }
  }

  @override
  bool get isActionEnabled => callingAction?.isActionEnabled ?? false;

  @override
  bool consumesKey(PasteTextIntent intent) =>
      callingAction?.consumesKey(intent) ?? false;
}

class _ComposerState extends State<Composer>
    with SingleTickerProviderStateMixin {
  static final RegExp _commandWhitespace = RegExp(r'\s');

  late final TextEditingController _controller;
  final FocusNode _ownedFocusNode = FocusNode();
  late final PasteImageAction _pasteImageAction;

  /// Shakes the field when a rejected message comes back into it.
  late final AnimationController _bounce = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 460),
  );
  bool _hasText = false;
  bool _suppressDraftSave = false;
  bool _menuDismissed = false;
  late String _lastText;
  List<NativeCommand> _commandMatches = const <NativeCommand>[];
  int _activeCommand = 0;
  int _pastedImageCount = 0;

  /// Files picked but not yet sent; cleared on send, restored on failure.
  final List<OutgoingAttachment> _attachments = <OutgoingAttachment>[];

  /// Draft restored after a connection drop, awaiting possible reconciliation.
  _RestoredOnConnectionLoss? _restoredOnConnectionLoss;
  bool _userEditedSinceMount = false;
  bool _reconcileClearScheduled = false;

  /// The staged reply whose editor is open, if any.
  int? _openReply;

  /// Queued messages with an action in flight.
  final Set<String> _queueBusy = <String>{};

  /// Replies staged before this composer mounted; only later ones pop in.
  late final Set<int> _settledReplies = <int>{
    for (final ReplyDraft reply in widget.replies) reply.id,
  };

  bool get _running => widget.status == SessionStatus.running;

  /// Send is enabled with text, attachments, or both (PROTOCOL.md allows
  /// `sessions.send` with empty text when attachments are present).
  bool get _canSend =>
      !widget.sending &&
      (_hasText ||
          _attachments.isNotEmpty ||
          widget.sharedAttachments.isNotEmpty ||
          widget.replies.isNotEmpty);

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.draft);
    _lastText = widget.draft;
    _hasText = widget.draft.trim().isNotEmpty;
    _pasteImageAction = PasteImageAction(_pasteImage);
    _controller.addListener(_onTextChanged);
    _refilterCommands();
  }

  @override
  void didUpdateWidget(Composer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.commands, widget.commands)) {
      _refilterCommands();
    }
    if (widget.reconciledSendRevision != oldWidget.reconciledSendRevision) {
      _scheduleReconciledClear();
    }
  }

  void _scheduleReconciledClear() {
    if (_reconcileClearScheduled) return;
    _reconcileClearScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reconcileClearScheduled = false;
      if (!mounted) return;
      _applyReconciledClear();
    });
  }

  void _applyReconciledClear() {
    final _RestoredOnConnectionLoss? restored = _restoredOnConnectionLoss;
    if (restored != null) {
      _restoredOnConnectionLoss = null;
      if (_controller.text.trim() == restored.draftText &&
          _controller.text.isNotEmpty) {
        _suppressDraftSave = true;
        _controller.clear();
        _suppressDraftSave = false;
      }
      if (restored.localAttachments.isNotEmpty) {
        setState(() {
          for (final OutgoingAttachment file in restored.localAttachments) {
            _attachments.remove(file);
          }
        });
      }
      if (restored.sharedAttachments.isNotEmpty) {
        widget.onSharedAttachmentsSent?.call(restored.sharedAttachments);
      }
      if (restored.replyIds.isNotEmpty) {
        widget.onRepliesSent?.call(restored.replyIds);
      }
      return;
    }
    final String? reconciledText = widget.reconciledDraftText;
    if (!_userEditedSinceMount &&
        reconciledText != null &&
        _controller.text.trim() == reconciledText &&
        _controller.text.isNotEmpty) {
      _suppressDraftSave = true;
      _controller.clear();
      _suppressDraftSave = false;
    }
  }

  @override
  void dispose() {
    _controller
      ..removeListener(_onTextChanged)
      ..dispose();
    _ownedFocusNode.dispose();
    _bounce.dispose();
    super.dispose();
  }

  void _onTextChanged() {
    final String previousText = _lastText;
    _lastText = _controller.text;
    if (!_suppressDraftSave && _controller.text != previousText) {
      _userEditedSinceMount = true;
    }
    final _RestoredOnConnectionLoss? restored = _restoredOnConnectionLoss;
    if (restored != null && _controller.text.trim() != restored.draftText) {
      _restoredOnConnectionLoss = null;
    }
    final bool hasText = _controller.text.trim().isNotEmpty;
    final List<NativeCommand> oldMatches = _commandMatches;
    final bool wasShowing = _showCommandMenu;
    _menuDismissed = false;
    _refilterCommands();
    if (_controller.text == '/' && previousText != '/') {
      widget.onSlashStarted?.call();
    }
    if (hasText != _hasText ||
        wasShowing != _showCommandMenu ||
        !_sameCommands(oldMatches, _commandMatches)) {
      setState(() => _hasText = hasText);
    }
    final Future<void> Function(String text)? onDraftChanged =
        widget.onDraftChanged;
    if (!_suppressDraftSave && onDraftChanged != null) {
      unawaited(onDraftChanged(_controller.text));
    }
  }

  bool get _showCommandMenu =>
      !_menuDismissed && _commandMatches.isNotEmpty && !_running;

  static bool _sameCommands(List<NativeCommand> a, List<NativeCommand> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i].name != b[i].name) return false;
    }
    return true;
  }

  void _refilterCommands() {
    final String text = _controller.text;
    if (!text.startsWith('/') || text.contains(_commandWhitespace)) {
      _commandMatches = const <NativeCommand>[];
      _activeCommand = 0;
      return;
    }
    final String query = text.substring(1).toLowerCase();
    _commandMatches = <NativeCommand>[
      for (final NativeCommand command in widget.commands)
        if (command.name.toLowerCase().startsWith(query)) command,
    ];
    _activeCommand = 0;
  }

  void _selectCommand(NativeCommand command) {
    _menuDismissed = true;
    _controller.value = TextEditingValue(
      text: '/${command.name} ',
      selection: TextSelection.collapsed(offset: command.name.length + 2),
    );
    setState(() => _commandMatches = const <NativeCommand>[]);
    (widget.focusNode ?? _ownedFocusNode).requestFocus();
  }

  void _moveCommand(int delta) {
    if (!_showCommandMenu) return;
    setState(() {
      _activeCommand = (_activeCommand + delta).clamp(
        0,
        _commandMatches.length - 1,
      );
    });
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

  /// Stages a pasted image (see [preparePastedImageAttachment]).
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

  void _removeAttachment(OutgoingAttachment attachment) {
    setState(() => _attachments.remove(attachment));
  }

  void _send() {
    final String text = _controller.text.trim();
    final List<OutgoingAttachment> attachments = List<OutgoingAttachment>.of(
      _attachments,
    );
    final List<OutgoingAttachment> shared = List<OutgoingAttachment>.of(
      widget.sharedAttachments,
    );
    attachments.addAll(shared);
    final List<ReplyDraft> replies = List<ReplyDraft>.of(widget.replies);
    final String message = formatMessageWithReplies(replies, text);
    if ((message.isEmpty && attachments.isEmpty) ||
        widget.sending ||
        !mounted) {
      return;
    }
    _restoredOnConnectionLoss = null;
    _userEditedSinceMount = true;
    _suppressDraftSave = true;
    _controller.clear();
    _suppressDraftSave = false;
    setState(() {
      _hasText = false;
      _attachments.clear();
      _openReply = null;
      _commandMatches = const <NativeCommand>[];
    });
    unawaited(_dispatch(message, text, attachments, shared, replies));
  }

  void _submitFromKeyboard() {
    if (_showCommandMenu) {
      _selectCommand(_commandMatches[_activeCommand]);
      return;
    }
    _send();
  }

  /// Runs the send future; restores the draft (text into the field AND
  /// attachments into the chip row) when it fails so a rejected send (e.g.
  /// a conflict surfaced as a toast by the pane) never loses the user's
  /// message.
  Future<void> _dispatch(
    String message,
    String text,
    List<OutgoingAttachment> attachments,
    List<OutgoingAttachment> shared,
    List<ReplyDraft> replies,
  ) async {
    final int reconciledBefore = widget.reconciledSendRevision;
    try {
      await widget.onSend(message, attachments);
    } catch (error) {
      if (!mounted) return;
      if (error is DaemonConnectionError &&
          widget.reconciledSendRevision != reconciledBefore) {
        if (shared.isNotEmpty) widget.onSharedAttachmentsSent?.call(shared);
        if (replies.isNotEmpty) {
          widget.onRepliesSent?.call(<int>[
            for (final ReplyDraft reply in replies) reply.id,
          ]);
        }
        return;
      }
      final List<OutgoingAttachment> localOnly = attachments
          .where((OutgoingAttachment a) => !shared.contains(a))
          .toList(growable: false);
      if (error is DaemonConnectionError) {
        _restoredOnConnectionLoss = _RestoredOnConnectionLoss(
          draftText: text,
          localAttachments: localOnly,
          sharedAttachments: shared,
          replyIds: <int>[for (final ReplyDraft reply in replies) reply.id],
        );
      } else {
        _restoredOnConnectionLoss = null;
      }
      _controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      setState(() => _attachments.addAll(localOnly));
      if (!(MediaQuery.maybeDisableAnimationsOf(context) ?? false)) {
        unawaited(_bounce.forward(from: 0));
      }
      return;
    }
    if (shared.isNotEmpty) widget.onSharedAttachmentsSent?.call(shared);
    if (replies.isNotEmpty) {
      widget.onRepliesSent?.call(<int>[
        for (final ReplyDraft reply in replies) reply.id,
      ]);
    }
    final Future<void> Function(String text)? onDraftChanged =
        widget.onDraftChanged;
    if (onDraftChanged != null) {
      // Usually empty. If the user already started a following message while
      // the send was being accepted, preserve that newer text.
      await onDraftChanged(mounted ? _controller.text : '');
    }
  }

  void _insertNewline() => insertNewline(_controller);

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return Material(
      color: scheme.surfaceContainerLow,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const Divider(height: 1),
          if (widget.preparing)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: widget.status == SessionStatus.error
                  ? Text(
                      'Preparation failed. Send a message to retry.',
                      style: Theme.of(context).textTheme.bodySmall,
                    )
                  : _PreparationNotice(
                      step: widget.preparationStep ?? 'Preparing session',
                      queued: _running,
                    ),
            ),
          _ControlsRow(
            sessionControls: widget.sessionControls,
            providerQualifiedModels: widget.providerQualifiedModels,
            model: widget.model,
            models: widget.models,
            onModelChanged: widget.onModelChanged,
            thinkingLevel: widget.thinkingLevel,
            thinkingLevels: widget.thinkingLevels,
            onThinkingChanged: widget.onThinkingChanged,
          ),
          AnimatedBuilder(
            animation: _bounce,
            builder: _shake,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _queueTray(),
                  if (_attachments.isNotEmpty ||
                      widget.sharedAttachments.isNotEmpty ||
                      widget.replies.isNotEmpty)
                    AttachmentChips(
                      replies: <Widget>[
                        for (final ReplyDraft reply in widget.replies)
                          ReplyChip(
                            key: ValueKey<String>('reply-chip-${reply.id}'),
                            reply: reply,
                            open: reply.id == _openReply,
                            fresh: !_settledReplies.contains(reply.id),
                            onTap: () => setState(
                              () => _openReply = _openReply == reply.id
                                  ? null
                                  : reply.id,
                            ),
                            onRemove: () {
                              if (_openReply == reply.id) {
                                setState(() => _openReply = null);
                              }
                              widget.onRemoveReply?.call(reply.id);
                            },
                          ),
                      ],
                      attachments: <OutgoingAttachment>[
                        ..._attachments,
                        ...widget.sharedAttachments,
                      ],
                      onRemove: (OutgoingAttachment attachment) {
                        if (widget.sharedAttachments.contains(attachment)) {
                          widget.onRemoveSharedAttachment?.call(attachment);
                        } else {
                          _removeAttachment(attachment);
                        }
                      },
                    ),
                  _openReplyEditor(),
                  if (_showCommandMenu)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 224),
                      child: ListView.builder(
                        key: const Key('slash-command-menu'),
                        shrinkWrap: true,
                        itemCount: _commandMatches.length,
                        itemBuilder: (BuildContext context, int index) {
                          final NativeCommand command = _commandMatches[index];
                          return ListTile(
                            key: Key('slash-command-/${command.name}'),
                            dense: true,
                            selected: index == _activeCommand,
                            title: Text(
                              '/${command.name}${command.argumentHint == null ? '' : ' ${command.argumentHint}'}',
                            ),
                            subtitle: Text(command.description),
                            onTap: () => _selectCommand(command),
                          );
                        },
                      ),
                    ),
                  Shortcuts(
                    shortcuts: <ShortcutActivator, Intent>{
                      const SingleActivator(LogicalKeyboardKey.enter):
                          const _SendMessageIntent(),
                      const SingleActivator(LogicalKeyboardKey.numpadEnter):
                          const _SendMessageIntent(),
                      const SingleActivator(
                        LogicalKeyboardKey.enter,
                        shift: true,
                      ): const _InsertNewlineIntent(),
                      if (_showCommandMenu) ...<ShortcutActivator, Intent>{
                        const SingleActivator(LogicalKeyboardKey.arrowDown):
                            const _MoveCommandIntent(1),
                        const SingleActivator(LogicalKeyboardKey.arrowUp):
                            const _MoveCommandIntent(-1),
                        const SingleActivator(LogicalKeyboardKey.escape):
                            const _DismissCommandIntent(),
                        const SingleActivator(LogicalKeyboardKey.tab):
                            const _SendMessageIntent(),
                      },
                    },
                    child: Actions(
                      actions: <Type, Action<Intent>>{
                        PasteTextIntent: _pasteImageAction,
                        _SendMessageIntent: CallbackAction<_SendMessageIntent>(
                          onInvoke: (_) {
                            _submitFromKeyboard();
                            return null;
                          },
                        ),
                        _InsertNewlineIntent:
                            CallbackAction<_InsertNewlineIntent>(
                              onInvoke: (_) {
                                _insertNewline();
                                return null;
                              },
                            ),
                        _MoveCommandIntent: CallbackAction<_MoveCommandIntent>(
                          onInvoke: (_MoveCommandIntent intent) {
                            _moveCommand(intent.delta);
                            return null;
                          },
                        ),
                        _DismissCommandIntent:
                            CallbackAction<_DismissCommandIntent>(
                              onInvoke: (_) {
                                setState(() => _menuDismissed = true);
                                return null;
                              },
                            ),
                      },
                      child: TextField(
                        focusNode: widget.focusNode ?? _ownedFocusNode,
                        controller: _controller,
                        minLines: 1,
                        maxLines: 8,
                        keyboardType: TextInputType.multiline,
                        textInputAction: TextInputAction.newline,
                        contentInsertionConfiguration:
                            ContentInsertionConfiguration(
                              onContentInserted: _onContentInserted,
                            ),
                        contextMenuBuilder: _buildContextMenu,
                        decoration: InputDecoration(
                          hintText: _running
                              ? 'Queue a message for after this turn…'
                              : 'Message the agent…',
                          prefixIcon: IconButton(
                            tooltip: 'Attach files',
                            icon: const Icon(Icons.attach_file),
                            onPressed: _pickFiles,
                          ),
                          suffixIcon: _running
                              ? Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: <Widget>[
                                    if (_canSend)
                                      IconButton(
                                        key: const Key('composer-queue'),
                                        tooltip: 'Queue for after this turn',
                                        icon: const Icon(
                                          Icons.schedule_send_outlined,
                                          size: 18,
                                        ),
                                        style: IconButton.styleFrom(
                                          backgroundColor: scheme.primary,
                                          foregroundColor: scheme.onPrimary,
                                        ),
                                        onPressed: _send,
                                      ),
                                    IconButton(
                                      tooltip: 'Stop',
                                      icon: const Icon(
                                        Icons.stop_circle_outlined,
                                      ),
                                      onPressed: widget.onStop,
                                    ),
                                  ],
                                )
                              : Padding(
                                  padding: const EdgeInsets.all(4),
                                  child: IconButton(
                                    tooltip: 'Send',
                                    icon: const Icon(Icons.send, size: 18),
                                    style: IconButton.styleFrom(
                                      backgroundColor: scheme.primary,
                                      foregroundColor: scheme.onPrimary,
                                      disabledBackgroundColor:
                                          Colors.transparent,
                                    ),
                                    onPressed: _canSend ? _send : null,
                                  ),
                                ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          _UsageFooter(usage: widget.usage, center: widget.footerCenter),
        ],
      ),
    );
  }

  /// The queued-message tray, easing open and shut above the draft.
  Widget _queueTray() {
    final SessionQueue? queue = widget.queue;
    final Widget tray = queue == null || queue.messages.isEmpty
        ? const SizedBox(width: double.infinity)
        : QueuedMessagesTray(
            queue: queue,
            running: _running,
            enabled: widget.queueEnabled,
            busy: _queueBusy,
            onSend: (QueuedMessage message) =>
                _runQueued(message, widget.onSendQueued),
            onRemove: (QueuedMessage message) =>
                _runQueued(message, widget.onRemoveQueued),
            onEdit: _editQueued,
          );
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) return tray;
    return AnimatedSize(
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      alignment: Alignment.bottomCenter,
      child: tray,
    );
  }

  void _runQueued(
    QueuedMessage message,
    Future<void> Function(QueuedMessage message)? action,
  ) {
    if (action == null || _queueBusy.contains(message.id)) return;
    setState(() => _queueBusy.add(message.id));
    unawaited(
      action(message)
          .then<void>(
            (_) {},
            onError: (Object _) {
              // The pane reports the failure; the message stays queued.
            },
          )
          .whenComplete(() {
            if (mounted) setState(() => _queueBusy.remove(message.id));
          }),
    );
  }

  /// Pulls a queued message back into the draft: its text joins whatever is
  /// already typed, its files rejoin the chip row.
  void _editQueued(QueuedMessage message) {
    final Future<({String text, List<OutgoingAttachment> attachments})>
    Function(QueuedMessage message)?
    edit = widget.onEditQueued;
    if (edit == null || _queueBusy.contains(message.id)) return;
    setState(() => _queueBusy.add(message.id));
    unawaited(
      edit(message)
          .then<void>(
            (({String text, List<OutgoingAttachment> attachments}) draft) {
              if (!mounted) return;
              final String current = _controller.text.trimRight();
              final String text = current.isEmpty
                  ? draft.text
                  : '$current\n\n${draft.text}';
              _controller.value = TextEditingValue(
                text: text,
                selection: TextSelection.collapsed(offset: text.length),
              );
              setState(() => _attachments.addAll(draft.attachments));
              (widget.focusNode ?? _ownedFocusNode).requestFocus();
            },
            onError: (Object _) {
              // The pane reports the failure; the message stays queued.
            },
          )
          .whenComplete(() {
            if (mounted) setState(() => _queueBusy.remove(message.id));
          }),
    );
  }

  /// The open reply's editor, easing open and shut beneath the chips.
  Widget _openReplyEditor() {
    ReplyDraft? open;
    for (final ReplyDraft reply in widget.replies) {
      if (reply.id == _openReply) open = reply;
    }
    final ReplyDraft? reply = open;
    final Widget editor = reply == null
        ? const SizedBox(width: double.infinity)
        : ReplyEditor(
            key: ValueKey<int>(reply.id),
            reply: reply,
            onChanged: (String text) =>
                widget.onEditReply?.call(reply.id, text),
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

  /// A damped side-to-side wobble: the message bounced back.
  Widget _shake(BuildContext context, Widget? child) => Transform.translate(
    offset: Offset(
      7 * math.sin(_bounce.value * math.pi * 5) * (1 - _bounce.value),
      0,
    ),
    child: child,
  );
}

/// What preparation is doing now. A new step backspaces the old one and
/// types itself in, quicker than a rename since steps can fly by. The hint
/// sits at the far end so the typing never pushes it around.
class _PreparationNotice extends StatelessWidget {
  const _PreparationNotice({required this.step, required this.queued});

  final String step;
  final bool queued;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final SpeedDialColors colors = context.speedDialColors;
    final TextStyle? style = theme.textTheme.bodySmall;
    return Row(
      children: <Widget>[
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: TypedText(
              '$step…',
              style: style,
              typeRate: 220,
              eraseRate: 480,
              caretColor: theme.brightness == Brightness.dark
                  ? colors.flameTip
                  : colors.flameRoot,
            ),
          ),
        ),
        const SizedBox(width: 12),
        Text(
          queued ? 'Your message is queued.' : 'You can send a message now.',
          maxLines: 1,
          style: style?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

class _ControlsRow extends StatelessWidget {
  const _ControlsRow({
    required this.model,
    this.sessionControls,
    this.providerQualifiedModels = false,
    required this.models,
    required this.onModelChanged,
    required this.thinkingLevel,
    required this.thinkingLevels,
    required this.onThinkingChanged,
  });

  final String? model;
  final Widget? sessionControls;
  final bool providerQualifiedModels;
  final List<String> models;
  final ValueChanged<String>? onModelChanged;
  final String? thinkingLevel;
  final List<String> thinkingLevels;
  final ValueChanged<String>? onThinkingChanged;

  /// "auto" → "Auto"; any advertised level is labeled capitalized here.
  String _label(String level) =>
      level.isEmpty ? level : level[0].toUpperCase() + level.substring(1);

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Color muted = theme.colorScheme.onSurfaceVariant;
    final ValueChanged<String>? onThinking = onThinkingChanged;
    final ValueChanged<String>? onModel = onModelChanged;

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 2),
      child: Row(
        children: <Widget>[
          if (thinkingLevels.isNotEmpty && onThinking != null) ...<Widget>[
            Tooltip(
              message: 'Thinking level',
              child: DropdownButton<String>(
                value: thinkingLevels.contains(thinkingLevel)
                    ? thinkingLevel
                    : null,
                hint: const Text('Thinking'),
                underline: const SizedBox.shrink(),
                isDense: true,
                iconSize: 16,
                style: context.speedDialColors.mono.copyWith(
                  fontSize: 11,
                  color: muted,
                ),
                items: <DropdownMenuItem<String>>[
                  for (final String level in thinkingLevels)
                    DropdownMenuItem<String>(
                      value: level,
                      child: Text(_label(level)),
                    ),
                ],
                onChanged: (String? value) {
                  if (value != null) onThinking(value);
                },
              ),
            ),
            const SizedBox(width: 10),
          ],
          if (models.isNotEmpty && (onModel != null || providerQualifiedModels))
            Flexible(
              fit: sessionControls == null ? FlexFit.loose : FlexFit.tight,
              // Raw model ids as labels: they are the agent's config values,
              // not display names. IntrinsicWidth keeps the button compact
              // (its natural width) yet lets it shrink to the row's remaining
              // space, where the Flexible label ellipsizes instead of
              // overflowing the row. The picker itself is searchable —
              // openrouter-scale model lists don't fit a flat dropdown menu.
              child: Align(
                alignment: Alignment.centerLeft,
                widthFactor: 1,
                child: Tooltip(
                  message: 'Model',
                  child: IntrinsicWidth(
                    child: ModelPickerButton(
                      models: models,
                      providerQualified: providerQualifiedModels,
                      model: model,
                      onChanged: onModel,
                    ),
                  ),
                ),
              ),
            )
          else if (model != null)
            Flexible(
              child: Text(
                model!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.speedDialColors.mono.copyWith(
                  fontSize: 11,
                  color: muted,
                ),
              ),
            ),
          ?sessionControls,
        ],
      ),
    );
  }
}

class _UsageFooter extends StatelessWidget {
  const _UsageFooter({required this.usage, this.center});

  final UsageInfo? usage;
  final Widget? center;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TextStyle style = theme.textTheme.labelSmall!.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      fontSize: 11,
      height: 1.4,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );
    final int? used = usage?.contextUsedTokens;
    final int? limit = usage?.contextLimitTokens;
    final bool hasContext =
        used != null && used >= 0 && limit != null && limit > 0;
    final String? percent = hasContext
        ? (used * 100 / limit).toStringAsFixed(1)
        : null;
    final String? cost = usage?.cost;
    final bool hasCost = cost != null && cost.isNotEmpty;
    final Widget? centerWidget = center;

    // Reserve the same line even before usage arrives or when a provider only
    // reports turn totals. Width changes must never add a second line. Scale
    // the reservation with accessibility text size, including while empty.
    return SizedBox(
      height:
          MediaQuery.textScalerOf(context).scale(style.fontSize!) *
              style.height! +
          6,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          12,
          0,
          12,
          centerWidget == null ? 6 : 2,
        ),
        child: DefaultTextStyle(
          style: style,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              if (centerWidget != null && !hasContext && !hasCost) {
                return Center(child: centerWidget);
              }
              final Widget contextLabel = hasContext
                  ? Tooltip(
                      message: 'Context: $used / $limit tokens ($percent%)',
                      child: Text(
                        'Context ${compactTokens(used)} / '
                        '${compactTokens(limit)} · $percent%',
                      ),
                    )
                  : const SizedBox.shrink();
              final Widget? costLabel = hasCost
                  ? ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth:
                            constraints.maxWidth *
                            (centerWidget == null ? 0.35 : 0.28),
                      ),
                      child: Tooltip(
                        message: 'Estimated cost: \$$cost',
                        child: Text('≈ \$$cost'),
                      ),
                    )
                  : null;
              if (centerWidget == null) {
                return Row(
                  children: <Widget>[
                    Expanded(child: contextLabel),
                    if (costLabel != null) ...<Widget>[
                      const SizedBox(width: 8),
                      costLabel,
                    ],
                  ],
                );
              }
              return CustomMultiChildLayout(
                delegate: _UsageFooterLayoutDelegate(
                  hasContext: hasContext,
                  hasCost: hasCost,
                ),
                children: <Widget>[
                  if (hasContext)
                    LayoutId(id: _UsageFooterSlot.context, child: contextLabel),
                  LayoutId(id: _UsageFooterSlot.center, child: centerWidget),
                  if (costLabel != null)
                    LayoutId(id: _UsageFooterSlot.cost, child: costLabel),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

enum _UsageFooterSlot { context, center, cost }

/// Places the context label on the left, the cost on the right, and keeps the
/// compact center control dead-center whenever it fits — only nudging it into
/// the open gap before truncating the context label.
class _UsageFooterLayoutDelegate extends MultiChildLayoutDelegate {
  _UsageFooterLayoutDelegate({
    required this.hasContext,
    required this.hasCost,
  });

  final bool hasContext;
  final bool hasCost;

  static const double _gap = 6;

  @override
  void performLayout(Size size) {
    final Size centerSize = layoutChild(
      _UsageFooterSlot.center,
      BoxConstraints.loose(size),
    );
    final Size costSize = hasCost
        ? layoutChild(
            _UsageFooterSlot.cost,
            BoxConstraints(
              maxWidth: math.max(0, size.width - centerSize.width - _gap),
              maxHeight: size.height,
            ),
          )
        : Size.zero;
    final double leftReserve = hasCost ? costSize.width + _gap : 0;
    final double maxContextWidth = math.max(
      0,
      size.width - centerSize.width - leftReserve - (hasContext ? _gap : 0),
    );
    final Size contextSize = hasContext
        ? layoutChild(
            _UsageFooterSlot.context,
            BoxConstraints(maxWidth: maxContextWidth, maxHeight: size.height),
          )
        : Size.zero;

    if (hasContext) {
      positionChild(
        _UsageFooterSlot.context,
        Offset(0, (size.height - contextSize.height) / 2),
      );
    }
    if (hasCost) {
      positionChild(
        _UsageFooterSlot.cost,
        Offset(
          size.width - costSize.width,
          (size.height - costSize.height) / 2,
        ),
      );
    }
    final double minCenterX = hasContext ? contextSize.width + _gap : 0;
    final double maxCenterX = math.max(
      minCenterX,
      size.width - costSize.width - centerSize.width - (hasCost ? _gap : 0),
    );
    final double idealCenterX = (size.width - centerSize.width) / 2;
    final double centerX = idealCenterX.clamp(minCenterX, maxCenterX);
    positionChild(
      _UsageFooterSlot.center,
      Offset(centerX, (size.height - centerSize.height) / 2),
    );
  }

  @override
  bool shouldRelayout(_UsageFooterLayoutDelegate oldDelegate) =>
      oldDelegate.hasContext != hasContext || oldDelegate.hasCost != hasCost;
}

/// Horizontally scrollable row of pending-attachment chips, shown above the
/// text field while files are staged for the next send.
class AttachmentChips extends StatelessWidget {
  const AttachmentChips({
    super.key,
    this.replies = const <Widget>[],
    required this.attachments,
    required this.onRemove,
  });

  /// Staged reply chips, leading the row.
  final List<Widget> replies;
  final List<OutgoingAttachment> attachments;
  final ValueChanged<OutgoingAttachment> onRemove;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: <Widget>[
          for (final Widget reply in replies)
            Padding(padding: const EdgeInsets.only(right: 8), child: reply),
          for (final OutgoingAttachment attachment in attachments)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: _AttachmentChip(
                attachment: attachment,
                onRemove: onRemove,
              ),
            ),
        ],
      ),
    );
  }
}

/// One pending attachment: an image thumbnail (or a file icon plus name) and
/// a remove affordance.
class _AttachmentChip extends StatefulWidget {
  const _AttachmentChip({required this.attachment, required this.onRemove});

  final OutgoingAttachment attachment;
  final ValueChanged<OutgoingAttachment> onRemove;

  @override
  State<_AttachmentChip> createState() => _AttachmentChipState();
}

class _AttachmentChipState extends State<_AttachmentChip> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _decode();
  }

  @override
  void didUpdateWidget(_AttachmentChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.attachment.data != widget.attachment.data ||
        oldWidget.attachment.mimeType != widget.attachment.mimeType) {
      _decode();
    }
  }

  void _decode() {
    final String? data = widget.attachment.data;
    if (!isImageMimeType(widget.attachment.mimeType) || data == null) {
      _bytes = null;
      return;
    }
    try {
      _bytes = base64Decode(data);
    } on FormatException {
      _bytes = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Uint8List? bytes = _bytes;
    final bool image = bytes != null;
    final bool svg = isSvgMimeType(widget.attachment.mimeType);
    final Widget leading = image
        ? ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: RenderedImage(
              bytes: bytes,
              mimeType: widget.attachment.mimeType,
              width: svg ? 32 : 40,
              height: svg ? 32 : 40,
              fit: svg ? BoxFit.contain : BoxFit.cover,
              semanticsLabel: widget.attachment.name,
              svgImageBuilder: svg
                  ? (BuildContext context, Widget child) => SizedBox(
                      width: 40,
                      height: 40,
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: child,
                      ),
                    )
                  : null,
              errorBuilder:
                  (
                    BuildContext context,
                    Object error,
                    StackTrace? stackTrace,
                  ) => Icon(
                    Icons.broken_image_outlined,
                    size: 20,
                    color: scheme.onSurfaceVariant,
                  ),
            ),
          )
        : Icon(
            Icons.insert_drive_file_outlined,
            size: 18,
            color: scheme.onSurfaceVariant,
          );
    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      padding: const EdgeInsets.only(left: 4, right: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          leading,
          if (image) const SizedBox(width: 4),
          if (!image) ...<Widget>[
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 160),
              child: Text(
                widget.attachment.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelMedium,
              ),
            ),
            const SizedBox(width: 4),
          ],
          IconButton(
            tooltip: 'Remove',
            visualDensity: VisualDensity.compact,
            iconSize: 16,
            icon: const Icon(Icons.close),
            onPressed: () => widget.onRemove(widget.attachment),
          ),
        ],
      ),
    );
  }
}
