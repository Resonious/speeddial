library;

import 'dart:typed_data';

import 'downloaded_file_result.dart';

Future<DownloadedFileResult> saveDownloadedStream(
  String name,
  Stream<Uint8List> bytes,
) async => const DownloadedFileResult(DownloadedFileStatus.unsupported);

Future<bool> openDownloadedFile({
  String? path,
  String? uri,
  String? name,
  Future<bool> Function(Uri)? desktopLauncher,
}) async => throw UnsupportedError(
  'Opening downloaded files is not supported on this platform',
);

Future<StagedHtmlFile> stageHtmlStream(
  String name,
  Stream<Uint8List> bytes, {
  int maxBytes = kMaxInlineHtmlBytes,
}) async => throw UnsupportedError(
  'Inline HTML preview is not supported on this platform',
);
