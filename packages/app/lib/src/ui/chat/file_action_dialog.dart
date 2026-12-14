import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../api/daemon_client.dart';
import '../../files/downloaded_file_saver.dart';
import '../../scope.dart';
import '../../state/file_transfer_store.dart';
import 'html_viewer.dart';

/// Handles tapping a daemon-local file link in chat or Buddy panes.
///
/// On mobile, HTML files open inline in a WebView (with Download and Float
/// available in the viewer's app bar). Other files and desktop/web platforms
/// show [chooseFileAction] and stream through [FileTransferStore].
Future<void> openSessionLocalFile(
  BuildContext context, {
  required DaemonClient client,
  required String sessionId,
  required String path,
}) async {
  final AppData data = AppScope.of(context);
  final FileTransferStore transfers = data.fileTransfers;
  if (canPreviewHtmlInline(path)) {
    await showRemoteHtmlViewer(
      context,
      client: client,
      sessionId: sessionId,
      path: path,
      shares: data.shares,
      onDownloadFallback: () {
        if (transfers.busy) return;
        unawaited(
          transfers
              .start(client, sessionId, path, FileAction.download)
              .catchError((Object error, StackTrace stackTrace) {
                if (transfers.lastError == null) {
                  Error.throwWithStackTrace(error, stackTrace);
                }
              }),
        );
      },
    );
    return;
  }
  if (transfers.busy) return;
  try {
    final FileAction? action = await chooseFileAction(context, path);
    if (action == null || !context.mounted) return;
    await transfers.start(client, sessionId, path, action);
  } on Object {
    // The transfer store records the failure in its persistent banner.
    if (transfers.lastError == null) rethrow;
  }
}

Future<FileAction?> chooseFileAction(BuildContext context, String path) {
  final AppData data = AppScope.of(context);
  return showDialog<FileAction>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(path.split(RegExp(r'[/\\]')).last),
      content: SizedBox(
        width: 360,
        child: ListenableBuilder(
          listenable: data.shares,
          builder: (context, _) => Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.download_outlined),
                title: const Text('Download'),
                subtitle: Text(
                  kIsWeb
                      ? 'Save using your browser.'
                      : 'Choose where to save this file on your device.',
                ),
                onTap: () => Navigator.pop(context, FileAction.download),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.picture_in_picture_alt_outlined),
                title: const Text('Float'),
                subtitle: Text(
                  data.shares.canFloat
                      ? 'Keep in the top right to attach to another session. Up to 8 MiB.'
                      : 'Attach or dismiss the current shared file first.',
                ),
                enabled: data.shares.canFloat,
                onTap: () => Navigator.pop(context, FileAction.float),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
      ],
    ),
  );
}
