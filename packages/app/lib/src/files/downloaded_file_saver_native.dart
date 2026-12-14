library;

import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../ui/chat/external_link_launcher.dart';
import 'downloaded_file_result.dart';

const MethodChannel _downloads = MethodChannel('sh.speeddial/downloads');

String _safeFileName(String name) {
  final String basename = name.split(RegExp(r'[/\\]')).last;
  final String sanitized = basename
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
      .trim();
  return sanitized.isEmpty || sanitized == '.' || sanitized == '..'
      ? 'download'
      : sanitized;
}

Future<Directory> _androidCacheDirectory() async {
  // Use the same cache root the native saver and WebView validate. Dart's
  // system temp directory is not guaranteed to be Android's Context.cacheDir.
  final String? cachePath = await _downloads.invokeMethod<String>(
    'getCacheDirectory',
  );
  if (cachePath == null || cachePath.isEmpty) {
    throw StateError('Android download cache directory is unavailable');
  }
  return Directory(cachePath);
}

Future<DownloadedFileResult> saveDownloadedStream(
  String name,
  Stream<Uint8List> bytes,
) async {
  final bool mobile =
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;
  final String safeName = _safeFileName(name);
  final String? destination;
  if (mobile) {
    destination = null;
  } else {
    destination = await FilePicker.platform.saveFile(
      dialogTitle: 'Download file',
      fileName: safeName,
      lockParentWindow: true,
    );
    if (destination == null) {
      return const DownloadedFileResult(DownloadedFileStatus.cancelled);
    }
  }

  // Stage beside the destination on desktop so a completed transfer can be
  // renamed into place. Cancellation or an RPC error must not truncate an
  // existing file selected in the picker.
  final Directory parent;
  if (defaultTargetPlatform == TargetPlatform.android) {
    parent = await _androidCacheDirectory();
  } else {
    parent = destination == null
        ? Directory.systemTemp
        : File(destination).parent;
  }
  final Directory directory = await parent.createTemp('.speeddial-download-');
  final File file = File('${directory.path}${Platform.pathSeparator}$safeName');
  try {
    final RandomAccessFile output = await file.open(mode: FileMode.write);
    try {
      await for (final Uint8List chunk in bytes) {
        await output.writeFrom(chunk);
      }
      await output.flush();
    } finally {
      await output.close();
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      final Object? saved = await _downloads.invokeMethod<Object?>(
        'save',
        <String, Object?>{'path': file.path, 'name': safeName},
      );
      if (saved is String && saved.isNotEmpty) {
        return DownloadedFileResult(DownloadedFileStatus.saved, uri: saved);
      }
      return DownloadedFileResult(
        saved == true
            ? DownloadedFileStatus.saved
            : DownloadedFileStatus.cancelled,
      );
    }
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final String? path = await FilePicker.platform.saveFile(
        fileName: safeName,
        bytes: await file.readAsBytes(),
      );
      return DownloadedFileResult(
        path == null
            ? DownloadedFileStatus.cancelled
            : DownloadedFileStatus.saved,
        path: path,
      );
    }
    await file.rename(destination!);
    return DownloadedFileResult(DownloadedFileStatus.saved, path: destination);
  } finally {
    await directory.delete(recursive: true);
  }
}

Future<bool> openDownloadedFile({
  String? path,
  String? uri,
  String? name,
  Future<bool> Function(Uri)? desktopLauncher,
}) async {
  final String? mimeType = name != null && name.isNotEmpty
      ? mimeTypeForFileName(name)
      : null;
  if (defaultTargetPlatform == TargetPlatform.android) {
    if (uri == null || uri.isEmpty) {
      throw StateError('No saved file location is available to open');
    }
    final bool? opened = await _downloads.invokeMethod<bool>(
      'open',
      <String, Object?>{'uri': uri, 'mimeType': mimeType},
    );
    return opened == true;
  }
  if (defaultTargetPlatform == TargetPlatform.iOS) {
    if (path == null || path.isEmpty) {
      throw StateError('No saved file location is available to open');
    }
    final bool? opened = await _downloads.invokeMethod<bool>(
      'open',
      <String, Object?>{'path': path, 'mimeType': mimeType},
    );
    return opened == true;
  }
  if (path == null || path.isEmpty) {
    throw StateError('No saved file location is available to open');
  }
  final File file = File(path);
  if (!await file.exists()) {
    throw FileSystemException('Downloaded file is no longer available', path);
  }
  return (desktopLauncher ?? launchExternalLink)(Uri.file(file.path));
}

Future<StagedHtmlFile> stageHtmlStream(
  String name,
  Stream<Uint8List> bytes, {
  int maxBytes = kMaxInlineHtmlBytes,
}) async {
  final String safeName = _safeFileName(name);
  final Directory parent = defaultTargetPlatform == TargetPlatform.android
      ? await _androidCacheDirectory()
      : Directory.systemTemp;
  final Directory directory = await parent.createTemp('.speeddial-html-');
  final File file = File('${directory.path}${Platform.pathSeparator}$safeName');
  bool keep = false;
  try {
    int written = 0;
    final RandomAccessFile output = await file.open(mode: FileMode.write);
    try {
      await for (final Uint8List chunk in bytes) {
        written += chunk.length;
        if (written > maxBytes) {
          throw InlineHtmlTooLargeException(written, maxBytes);
        }
        await output.writeFrom(chunk);
      }
      await output.flush();
    } finally {
      await output.close();
    }
    keep = true;
    return _NativeStagedHtmlFile(directory, file, written);
  } finally {
    if (!keep) {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        // Best-effort cleanup if the directory was already removed.
      }
    }
  }
}

class _NativeStagedHtmlFile implements StagedHtmlFile {
  _NativeStagedHtmlFile(this._directory, this._file, this.size);

  final Directory _directory;
  final File _file;
  @override
  final int size;
  bool _disposed = false;

  @override
  String get path => _file.path;

  @override
  Stream<Uint8List> openRead() => _file.openRead().map(
    (List<int> chunk) =>
        chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
  );

  @override
  Future<Uint8List> readAsBytes() => _file.readAsBytes();

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    try {
      await _directory.delete(recursive: true);
    } on FileSystemException {
      // Directory was already removed.
    }
  }
}
