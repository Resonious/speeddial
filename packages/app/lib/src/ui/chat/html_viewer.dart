import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../api/daemon_client.dart';
import '../../files/downloaded_file_saver.dart';
import '../../files/file_download_transfer.dart';
import '../../state/share_store.dart';
import '../toast.dart';

const String _htmlViewType = 'sh.speeddial/html_view';

/// Test override for [HtmlWebView] so widget tests do not require native
/// Android/iOS platform views.
@visibleForTesting
Widget Function(
  BuildContext context, {
  String? filePath,
  String? contentUri,
  VoidCallback? onLoaded,
  void Function(String message)? onError,
})?
debugHtmlWebViewBuilder;

/// Formats an error thrown while opening a downloaded file for display.
String formatOpenFileError(Object error) {
  if (error is PlatformException) {
    final String? message = error.message;
    if (message != null && message.isNotEmpty) return message;
  }
  if (error is DaemonError) return error.message;
  final String text = error.toString();
  return text.startsWith('Bad state: ') ? text.substring(11) : text;
}

/// Opens a remote daemon HTML file inline in a full-screen mobile WebView.
///
/// The file streams once into a temporary cache file so Download and Float in
/// the app bar reuse the already-transferred bytes without a second RPC.
Future<void> showRemoteHtmlViewer(
  BuildContext context, {
  required DaemonClient client,
  required String sessionId,
  required String path,
  required ShareStore shares,
  VoidCallback? onDownloadFallback,
}) => showDialog<void>(
  context: context,
  builder: (BuildContext context) => Dialog.fullscreen(
    child: _RemoteHtmlViewer(
      client: client,
      sessionId: sessionId,
      path: path,
      shares: shares,
      onDownloadFallback: onDownloadFallback,
    ),
  ),
);

/// Opens a previously saved HTML file inline in a full-screen mobile WebView.
Future<void> showSavedHtmlViewer(
  BuildContext context, {
  required String name,
  String? path,
  String? uri,
}) => showDialog<void>(
  context: context,
  builder: (BuildContext context) => Dialog.fullscreen(
    child: _SavedHtmlViewer(name: name, path: path, uri: uri),
  ),
);

/// Embeds the platform's native sandboxed WebView (`android.webkit.WebView` on
/// Android, `WKWebView` on iOS) for a local cached file or Android content URI.
class HtmlWebView extends StatefulWidget {
  const HtmlWebView({
    super.key,
    this.filePath,
    this.contentUri,
    this.onLoaded,
    this.onError,
  }) : assert(filePath != null || contentUri != null);

  final String? filePath;
  final String? contentUri;
  final VoidCallback? onLoaded;
  final void Function(String message)? onError;

  @override
  State<HtmlWebView> createState() => _HtmlWebViewState();
}

class _HtmlWebViewState extends State<HtmlWebView> {
  MethodChannel? _channel;

  void _onPlatformViewCreated(int viewId) {
    _channel?.setMethodCallHandler(null);
    final MethodChannel channel = MethodChannel('${_htmlViewType}_$viewId');
    _channel = channel;
    channel.setMethodCallHandler((MethodCall call) async {
      if (!mounted) return;
      switch (call.method) {
        case 'onLoaded':
          widget.onLoaded?.call();
        case 'onError':
          final Object? arg = call.arguments;
          widget.onError?.call(
            arg is String && arg.isNotEmpty
                ? arg
                : 'Could not load HTML document',
          );
      }
    });
  }

  @override
  void dispose() {
    _channel?.setMethodCallHandler(null);
    _channel = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final override = debugHtmlWebViewBuilder;
    if (override != null) {
      return override(
        context,
        filePath: widget.filePath,
        contentUri: widget.contentUri,
        onLoaded: widget.onLoaded,
        onError: widget.onError,
      );
    }

    final Map<String, Object?> creationParams = <String, Object?>{
      if (widget.filePath != null) 'path': widget.filePath,
      if (widget.contentUri != null) 'uri': widget.contentUri,
    };

    if (defaultTargetPlatform == TargetPlatform.android) {
      return PlatformViewLink(
        viewType: _htmlViewType,
        surfaceFactory:
            (BuildContext context, PlatformViewController controller) =>
                AndroidViewSurface(
                  controller: controller as AndroidViewController,
                  gestureRecognizers:
                      const <Factory<OneSequenceGestureRecognizer>>{
                        Factory<OneSequenceGestureRecognizer>(
                          EagerGestureRecognizer.new,
                        ),
                      },
                  hitTestBehavior: PlatformViewHitTestBehavior.opaque,
                ),
        onCreatePlatformView: (PlatformViewCreationParams params) {
          return PlatformViewsService.initExpensiveAndroidView(
              id: params.id,
              viewType: _htmlViewType,
              layoutDirection: Directionality.of(context),
              creationParams: creationParams,
              creationParamsCodec: const StandardMessageCodec(),
              onFocus: () => params.onFocusChanged(true),
            )
            ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
            ..addOnPlatformViewCreatedListener(_onPlatformViewCreated)
            ..create();
        },
      );
    }

    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return UiKitView(
        viewType: _htmlViewType,
        layoutDirection: Directionality.of(context),
        creationParams: creationParams,
        creationParamsCodec: const StandardMessageCodec(),
        gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{
          Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
        },
        onPlatformViewCreated: _onPlatformViewCreated,
      );
    }

    return const Center(
      child: Text('Inline HTML preview is only available on mobile.'),
    );
  }
}

class _RemoteHtmlViewer extends StatefulWidget {
  const _RemoteHtmlViewer({
    required this.client,
    required this.sessionId,
    required this.path,
    required this.shares,
    this.onDownloadFallback,
  });

  final DaemonClient client;
  final String sessionId;
  final String path;
  final ShareStore shares;
  final VoidCallback? onDownloadFallback;

  @override
  State<_RemoteHtmlViewer> createState() => _RemoteHtmlViewerState();
}

class _RemoteHtmlViewerState extends State<_RemoteHtmlViewer> {
  late String _name = widget.path.split(RegExp(r'[/\\]')).last;
  FileDownloadTransfer? _transfer;
  StagedHtmlFile? _staged;
  bool _loading = true;
  bool _webLoaded = false;
  int _received = 0;
  int _total = 0;
  String? _error;
  bool _tooLarge = false;
  bool _saving = false;
  bool _floating = false;
  String? _notice;
  bool _noticeFailed = false;
  bool _noticeSaved = false;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final StagedHtmlFile? previous = _staged;
    _staged = null;
    if (previous != null) unawaited(previous.dispose());
    if (mounted) {
      setState(() {
        _loading = true;
        _webLoaded = false;
        _received = 0;
        _total = 0;
        _error = null;
        _tooLarge = false;
      });
    }
    final FileDownloadTransfer transfer = FileDownloadTransfer(
      widget.client,
      widget.sessionId,
      widget.path,
    );
    _transfer = transfer;
    try {
      await transfer.prepare();
      if (_disposed || !mounted) return;
      setState(() {
        _name = transfer.name;
        _total = transfer.size;
      });
      if (transfer.size > kMaxInlineHtmlBytes) {
        throw InlineHtmlTooLargeException(transfer.size, kMaxInlineHtmlBytes);
      }
      final Stream<Uint8List> stream = transfer.bytes((
        int received,
        int total,
      ) {
        if (_disposed || !mounted) return;
        setState(() {
          _received = received;
          _total = total;
        });
      });
      final StagedHtmlFile staged = await stageHtmlStream(
        transfer.name,
        stream,
      );
      if (_disposed || !mounted) {
        await staged.dispose();
        return;
      }
      setState(() {
        _staged = staged;
        _loading = false;
      });
    } on DownloadCancelled {
      if (!_disposed && mounted) {
        Navigator.of(context).pop();
      }
    } on InlineHtmlTooLargeException catch (error) {
      if (!_disposed && mounted) {
        setState(() {
          _loading = false;
          _tooLarge = true;
          _error = error.toString();
        });
      }
    } on Object catch (error) {
      if (!_disposed && mounted) {
        setState(() {
          _loading = false;
          _error = error is DaemonError ? error.message : error.toString();
        });
      }
    } finally {
      if (identical(_transfer, transfer)) _transfer = null;
    }
  }

  void _cancelLoad() {
    _transfer?.cancelled = true;
    Navigator.of(context).pop();
  }

  Future<void> _download() async {
    final StagedHtmlFile? staged = _staged;
    if (staged == null || _saving) return;
    setState(() {
      _saving = true;
      _notice = 'Saving file…';
      _noticeFailed = false;
      _noticeSaved = false;
    });
    try {
      final DownloadedFileResult result = await saveDownloadedStream(
        _name,
        staged.openRead(),
      );
      if (!mounted) return;
      if (result.status == DownloadedFileStatus.unsupported) {
        throw UnsupportedError('Saving files is not supported on this platform');
      }
      setState(() {
        _noticeSaved = result.status == DownloadedFileStatus.saved;
        _notice = switch (result.status) {
          DownloadedFileStatus.saved => 'Saved to your chosen location',
          DownloadedFileStatus.browserDownload =>
            'Sent to browser · Check your downloads',
          DownloadedFileStatus.cancelled => 'Download cancelled',
          DownloadedFileStatus.unsupported => null,
        };
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _noticeFailed = true;
        _notice = 'Download failed: ${formatOpenFileError(error)}';
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _float() async {
    final StagedHtmlFile? staged = _staged;
    if (staged == null || _floating) return;
    setState(() => _floating = true);
    try {
      final Uint8List bytes = await staged.readAsBytes();
      if (!mounted) return;
      widget.shares.floatFile(
        OutgoingAttachment(
          name: _name,
          mimeType: mimeTypeForFileName(_name),
          data: base64Encode(bytes),
        ),
      );
      Navigator.of(context).pop();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _noticeFailed = true;
        _noticeSaved = false;
        _notice = 'Could not float file: ${formatOpenFileError(error)}';
      });
    } finally {
      if (mounted) setState(() => _floating = false);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _transfer?.cancelled = true;
    final StagedHtmlFile? staged = _staged;
    _staged = null;
    if (staged != null) unawaited(staged.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool reduceMotion = MediaQuery.disableAnimationsOf(context);
    final StagedHtmlFile? staged = _staged;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: Text(_name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: <Widget>[
          IconButton(
            tooltip: _saving ? 'Saving…' : 'Download',
            onPressed: staged == null || _saving ? null : _download,
            icon: const Icon(Icons.download_outlined),
          ),
          ListenableBuilder(
            listenable: widget.shares,
            builder: (BuildContext context, Widget? _) {
              final bool withinLimit =
                  staged != null && staged.size <= kMaxAttachmentBytes;
              final bool canFloat =
                  staged != null &&
                  withinLimit &&
                  widget.shares.canFloat &&
                  !_floating;
              final String tooltip = staged == null
                  ? 'Float'
                  : !withinLimit
                  ? 'Files larger than 8 MiB cannot be floated'
                  : !widget.shares.canFloat
                  ? 'Attach or dismiss the current shared file first'
                  : 'Float';
              return IconButton(
                tooltip: tooltip,
                onPressed: canFloat ? _float : null,
                icon: const Icon(Icons.picture_in_picture_alt_outlined),
              );
            },
          ),
          IconButton(
            tooltip: 'Close',
            onPressed: _loading ? _cancelLoad : () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: <Widget>[
            Expanded(
              child: _error != null
                  ? _HtmlErrorView(
                      message: _error!,
                      primaryLabel: _tooLarge && widget.onDownloadFallback != null
                          ? 'Download'
                          : 'Retry',
                      onPrimary: _tooLarge && widget.onDownloadFallback != null
                          ? () {
                              Navigator.of(context).pop();
                              widget.onDownloadFallback!();
                            }
                          : _load,
                    )
                  : _loading || staged == null
                  ? _HtmlLoadingView(
                      received: _received,
                      total: _total,
                      reduceMotion: reduceMotion,
                      onCancel: _cancelLoad,
                    )
                  : Stack(
                      children: <Widget>[
                        HtmlWebView(
                          filePath: staged.path,
                          onLoaded: () {
                            if (mounted && !_webLoaded) {
                              setState(() => _webLoaded = true);
                            }
                          },
                          onError: (String message) {
                            if (mounted) setState(() => _error = message);
                          },
                        ),
                        if (!_webLoaded && !reduceMotion)
                          const Positioned(
                            top: 0,
                            left: 0,
                            right: 0,
                            child: LinearProgressIndicator(minHeight: 2),
                          ),
                      ],
                    ),
            ),
            _SaveNoticeBar(
              notice: _notice,
              saving: _saving,
              saved: _noticeSaved,
              failed: _noticeFailed,
              reduceMotion: reduceMotion,
              theme: theme,
            ),
          ],
        ),
      ),
    );
  }
}

class _SavedHtmlViewer extends StatefulWidget {
  const _SavedHtmlViewer({required this.name, this.path, this.uri});

  final String name;
  final String? path;
  final String? uri;

  @override
  State<_SavedHtmlViewer> createState() => _SavedHtmlViewerState();
}

class _SavedHtmlViewerState extends State<_SavedHtmlViewer> {
  bool _loaded = false;
  bool _openingExternal = false;
  String? _error;

  Future<void> _openExternally() async {
    if (_openingExternal) return;
    setState(() => _openingExternal = true);
    try {
      final bool opened = await openDownloadedFile(
        path: widget.path,
        uri: widget.uri,
        name: widget.name,
      );
      if (!opened && mounted) {
        showToast(
          context,
          'Could not open ${widget.name}',
          tone: ToastTone.error,
        );
      }
    } on Object catch (error) {
      if (mounted) {
        showToast(
          context,
          formatOpenFileError(error),
          tone: ToastTone.error,
        );
      }
    } finally {
      if (mounted) setState(() => _openingExternal = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool reduceMotion = MediaQuery.disableAnimationsOf(context);
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: <Widget>[
          IconButton(
            tooltip: 'Open in another app',
            onPressed: _openingExternal ? null : _openExternally,
            icon: const Icon(Icons.open_in_new),
          ),
          IconButton(
            tooltip: 'Close',
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      body: SafeArea(
        child: _error != null
            ? _HtmlErrorView(
                message: _error!,
                primaryLabel: 'Open in another app',
                onPrimary: _openExternally,
              )
            : Stack(
                children: <Widget>[
                  HtmlWebView(
                    filePath: widget.path,
                    contentUri: widget.uri,
                    onLoaded: () {
                      if (mounted && !_loaded) setState(() => _loaded = true);
                    },
                    onError: (String message) {
                      if (mounted) setState(() => _error = message);
                    },
                  ),
                  if (!_loaded && !reduceMotion)
                    const Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: LinearProgressIndicator(minHeight: 2),
                    ),
                ],
              ),
      ),
    );
  }
}

class _HtmlLoadingView extends StatelessWidget {
  const _HtmlLoadingView({
    required this.received,
    required this.total,
    required this.reduceMotion,
    required this.onCancel,
  });

  final int received;
  final int total;
  final bool reduceMotion;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final double? progress = total > 0
        ? (received / total).clamp(0.0, 1.0)
        : null;
    final String label = total > 0
        ? 'Loading ${(progress! * 100).floor()}% '
              '(${(received / 1048576).toStringAsFixed(1)} / '
              '${(total / 1048576).toStringAsFixed(1)} MiB)'
        : 'Preparing preview…';
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (progress != null)
                LinearProgressIndicator(value: progress)
              else if (!reduceMotion)
                const LinearProgressIndicator(),
              const SizedBox(height: 16),
              Text(
                label,
                style: theme.textTheme.bodyMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              TextButton(onPressed: onCancel, child: const Text('Cancel')),
            ],
          ),
        ),
      ),
    );
  }
}

class _HtmlErrorView extends StatelessWidget {
  const _HtmlErrorView({
    required this.message,
    required this.primaryLabel,
    required this.onPrimary,
  });

  final String message;
  final String primaryLabel;
  final VoidCallback onPrimary;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.error_outline,
                size: 40,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(height: 12),
              Text('Unable to preview page', style: theme.textTheme.titleSmall),
              const SizedBox(height: 6),
              Text(
                message,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              FilledButton.tonal(
                onPressed: onPrimary,
                child: Text(primaryLabel),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SaveNoticeBar extends StatelessWidget {
  const _SaveNoticeBar({
    required this.notice,
    required this.saving,
    required this.saved,
    required this.failed,
    required this.reduceMotion,
    required this.theme,
  });

  final String? notice;
  final bool saving;
  final bool saved;
  final bool failed;
  final bool reduceMotion;
  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 150),
      child: notice == null
          ? const SizedBox.shrink()
          : Padding(
              key: ValueKey<String>(notice!),
              padding: const EdgeInsets.all(12),
              child: Semantics(
                liveRegion: true,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    Icon(
                      failed
                          ? Icons.error_outline
                          : saving
                          ? Icons.save_alt
                          : saved
                          ? Icons.check
                          : Icons.info_outline,
                      size: 18,
                      color: failed
                          ? theme.colorScheme.error
                          : saved
                          ? theme.colorScheme.primary
                          : null,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        notice!,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: failed ? theme.colorScheme.error : null,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
    );
  }
}
