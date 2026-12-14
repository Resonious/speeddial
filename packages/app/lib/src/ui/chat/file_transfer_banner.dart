import 'package:flutter/material.dart';

import '../../files/downloaded_file_saver.dart';
import '../../scope.dart';
import '../../state/file_transfer_store.dart';
import '../toast.dart';
import 'html_viewer.dart';

class FileTransferBanner extends StatelessWidget {
  const FileTransferBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final FileTransferStore store = AppScope.of(context).fileTransfers;
    // Keep the scrolling banner's layer separate from the chat. Collapsing
    // its last receipt must not leave the web timeline waiting for a repaint.
    return RepaintBoundary(
      child: ListenableBuilder(
        listenable: store,
        builder: (context, _) {
          final FileTransferNotice? active = store.active;
          final List<FileTransferNotice> finished = store.finished;
          if (active == null && finished.isEmpty) {
            return const SizedBox.shrink();
          }
          return ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.3,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (active != null)
                    _Notice(
                      notice: active,
                      busy: true,
                      action: store.canCancel ? store.cancel : null,
                    ),
                  for (final FileTransferNotice notice in finished)
                    _Notice(
                      notice: notice,
                      action: () => store.dismiss(notice),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _Notice extends StatefulWidget {
  const _Notice({
    required this.notice,
    required this.action,
    this.busy = false,
  });

  final FileTransferNotice notice;
  final VoidCallback? action;
  final bool busy;

  @override
  State<_Notice> createState() => _NoticeState();
}

class _NoticeState extends State<_Notice> {
  bool _opening = false;

  Future<void> _open() async {
    final FileTransferNotice notice = widget.notice;
    if (_opening || !notice.canOpen) return;
    final String name = notice.fileName ?? 'file';
    if (canPreviewHtmlInline(notice.fileName)) {
      await showSavedHtmlViewer(
        context,
        name: name,
        path: notice.savedPath,
        uri: notice.savedUri,
      );
      return;
    }
    setState(() => _opening = true);
    try {
      final bool opened = await openDownloadedFile(
        path: notice.savedPath,
        uri: notice.savedUri,
        name: notice.fileName,
      );
      if (!opened && mounted) {
        showToast(context, 'Could not open $name', tone: ToastTone.error);
      }
    } on Object catch (error) {
      if (mounted) {
        showToast(context, formatOpenFileError(error), tone: ToastTone.error);
      }
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final FileTransferNotice notice = widget.notice;
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Semantics(
      liveRegion: true,
      child: Material(
        color: notice.error ? colors.errorContainer : colors.surfaceContainer,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: widget.busy
                    ? const SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(
                        notice.error
                            ? Icons.error_outline
                            : notice.complete
                            ? Icons.check_circle_outline
                            : Icons.info_outline,
                        size: 20,
                        color: notice.error
                            ? colors.error
                            : notice.complete
                            ? colors.primary
                            : null,
                      ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      notice.title,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    SelectableText(
                      notice.detail,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (!widget.busy && notice.canOpen)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    FilledButton.tonal(
                      onPressed: _opening ? null : _open,
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      child: const Text('Open'),
                    ),
                    const SizedBox(width: 4),
                    TextButton(
                      onPressed: widget.action,
                      style: TextButton.styleFrom(
                        foregroundColor: colors.onSurfaceVariant,
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      child: const Text('Dismiss'),
                    ),
                  ],
                )
              else
                TextButton(
                  onPressed: widget.action,
                  child: Text(widget.busy ? 'Cancel' : 'Dismiss'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
