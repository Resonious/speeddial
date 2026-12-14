/// Saves, opens, and stages daemon files across native and web platforms.
library;

import 'package:flutter/foundation.dart';

import 'downloaded_file_result.dart';
import 'downloaded_file_saver_stub.dart'
    if (dart.library.io) 'downloaded_file_saver_native.dart'
    if (dart.library.html) 'downloaded_file_saver_web.dart'
    as platform;

export 'downloaded_file_result.dart';

/// Test override for [openDownloadedFile], bypassing host process/platform calls.
@visibleForTesting
Future<bool> Function({String? path, String? uri, String? name})?
debugOpenDownloadedFileOverride;

Future<DownloadedFileResult> saveDownloadedStream(
  String name,
  Stream<Uint8List> bytes,
) => platform.saveDownloadedStream(name, bytes);

/// Opens a previously saved file using the platform's handler.
///
/// Returns `true` if the host launched a viewer. Throws [PlatformException],
/// [FileSystemException], or [UnsupportedError] when opening fails with an
/// actionable reason.
Future<bool> openDownloadedFile({
  String? path,
  String? uri,
  String? name,
  Future<bool> Function(Uri)? desktopLauncher,
}) {
  final override = debugOpenDownloadedFileOverride;
  if (override != null) {
    return override(path: path, uri: uri, name: name);
  }
  return platform.openDownloadedFile(
    path: path,
    uri: uri,
    name: name,
    desktopLauncher: desktopLauncher,
  );
}

/// Streams an HTML document into a temporary file for inline mobile WebView
/// rendering, enforcing [maxBytes].
Future<StagedHtmlFile> stageHtmlStream(
  String name,
  Stream<Uint8List> bytes, {
  int maxBytes = kMaxInlineHtmlBytes,
}) => platform.stageHtmlStream(name, bytes, maxBytes: maxBytes);
