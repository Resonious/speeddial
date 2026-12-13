import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../api/daemon_client.dart';

/// A local file too large to send inline. [ChatStore.send] and
/// [BuddiesStore.sendMessage] upload it in chunks (PROTOCOL.md `uploads.*`)
/// and send the upload id in its place; the bytes are never held in memory
/// all at once.
class StreamedAttachment extends OutgoingAttachment {
  StreamedAttachment({
    required super.name,
    required super.mimeType,
    required this.size,
    required this.read,
    this.release,
  });

  /// Total file size in bytes.
  final int size;

  /// Reads up to `length` bytes at `offset`; returns fewer only at the end
  /// of the file.
  final Future<Uint8List> Function(int offset, int length) read;

  /// Frees the platform handle once the file is sent or dropped.
  final Future<void> Function()? release;
}

/// Returns [attachments] with every inline payload that would break the
/// per-attachment or per-message inline cap swapped for an in-memory
/// [StreamedAttachment], so it travels through `uploads.*` instead.
List<OutgoingAttachment> streamOversizedAttachments(
  List<OutgoingAttachment> attachments,
) {
  int inlineTotal = 0;
  List<OutgoingAttachment>? result;
  for (int i = 0; i < attachments.length; i++) {
    final OutgoingAttachment attachment = attachments[i];
    final String? data = attachment.data;
    if (attachment is StreamedAttachment || data == null) continue;
    final int size = _decodedBase64Length(data);
    if (size <= kMaxAttachmentBytes &&
        inlineTotal + size <= kMaxAttachmentTotalBytes) {
      inlineTotal += size;
      continue;
    }
    final Uint8List bytes = base64Decode(data);
    result ??= List<OutgoingAttachment>.of(attachments);
    result[i] = StreamedAttachment(
      name: attachment.name,
      mimeType: attachment.mimeType,
      size: bytes.length,
      read: (int offset, int length) async => Uint8List.sublistView(
        bytes,
        offset,
        math.min(bytes.length, offset + length),
      ),
    );
  }
  return result ?? attachments;
}

int _decodedBase64Length(String data) {
  int padding = 0;
  if (data.endsWith('==')) {
    padding = 2;
  } else if (data.endsWith('=')) {
    padding = 1;
  }
  return data.length ~/ 4 * 3 - padding;
}

/// Uploads each [StreamedAttachment] in order, one chunk in flight at a time,
/// and returns [attachments] with those replaced by upload ids.
Future<List<OutgoingAttachment>> uploadStreamedAttachments(
  DaemonClient client,
  List<OutgoingAttachment> attachments,
  List<String> uploadIds,
  ValueNotifier<double> progress,
) async {
  int total = 0;
  for (final OutgoingAttachment attachment in attachments) {
    if (attachment is StreamedAttachment) total += attachment.size;
  }
  int done = 0;
  final List<OutgoingAttachment> sent = <OutgoingAttachment>[];
  for (final OutgoingAttachment attachment in attachments) {
    if (attachment is! StreamedAttachment) {
      sent.add(attachment);
      continue;
    }
    final String uploadId = await client.beginUpload(attachment.size);
    uploadIds.add(uploadId);
    int offset = 0;
    while (offset < attachment.size) {
      final Uint8List chunk = await attachment.read(
        offset,
        math.min(kMaxUploadChunkBytes, attachment.size - offset),
      );
      if (chunk.isEmpty) {
        throw StateError('${attachment.name} ended before its full size');
      }
      offset = await client.appendUpload(uploadId, offset, chunk);
      done += chunk.length;
      progress.value = total == 0 ? 1 : done / total;
    }
    sent.add(
      OutgoingAttachment(
        name: attachment.name,
        mimeType: attachment.mimeType,
        uploadId: uploadId,
      ),
    );
  }
  progress.value = 1;
  return sent;
}
