import 'package:flutter/foundation.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

enum DownloadedFileStatus { saved, cancelled, browserDownload, unsupported }

/// Maximum size for inline mobile HTML WebView previews (16 MiB).
const int kMaxInlineHtmlBytes = 16 * 1024 * 1024;

class DownloadedFileResult {
  const DownloadedFileResult(this.status, {this.path, this.uri});

  final DownloadedFileStatus status;

  /// Local filesystem path on desktop and iOS.
  final String? path;

  /// Content URI on Android (returned by `ACTION_CREATE_DOCUMENT`).
  final String? uri;

  bool get hasLocation =>
      (path != null && path!.isNotEmpty) || (uri != null && uri!.isNotEmpty);
}

/// Whether [name] refers to an HTML document (`.html` or `.htm`).
bool isHtmlFileName(String? name) {
  if (name == null || name.isEmpty) return false;
  return mimeTypeForFileName(name) == 'text/html';
}

/// Whether this platform previews HTML files inline using a native WebView.
bool get isMobileHtmlPreviewPlatform =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

/// Whether [name] should be previewed inline in a WebView on the current platform.
bool canPreviewHtmlInline(String? name) =>
    isMobileHtmlPreviewPlatform && isHtmlFileName(name);

/// Thrown when an HTML file exceeds [kMaxInlineHtmlBytes].
class InlineHtmlTooLargeException implements Exception {
  const InlineHtmlTooLargeException(this.size, this.limit);

  final int size;
  final int limit;

  @override
  String toString() =>
      'This HTML file is too large to preview inline '
      '(${(size / 1048576).toStringAsFixed(1)} MiB). '
      'Download it to view on your device.';
}

/// A staged temporary copy of a remote HTML file for inline WebView rendering.
abstract class StagedHtmlFile {
  String get path;
  int get size;
  Stream<Uint8List> openRead();
  Future<Uint8List> readAsBytes();
  Future<void> dispose();
}
