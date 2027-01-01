import 'dart:convert';

import 'package:flutter/foundation.dart' show VoidCallback, immutable;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'store_base.dart';

/// Metadata about a composer draft that was sent to the daemon and has not
/// yet been confirmed delivered.
///
/// Persisted alongside the draft so that if the connection drops (or the app
/// is killed while backgrounded) after the daemon accepted the message but
/// before the `sessions.send` acknowledgement arrived, reloading or resyncing
/// history recognizes that the send succeeded and clears the stale draft.
@immutable
class PendingDraftSend {
  const PendingDraftSend({
    required this.draftText,
    required this.wireText,
    this.attachmentNames = const <String>[],
    this.attachmentMimeTypes = const <String>[],
    required this.afterSeq,
    this.existingQueueIds = const <String>{},
    this.onConfirmed,
  });

  /// Trimmed composer text that was sent.
  final String draftText;

  /// Exact text persisted by the daemon (`formatMessageWithReplies(...)` or
  /// normalized `/command args`).
  final String wireText;

  /// Ordered names and MIME types of attachments sent with the message.
  final List<String> attachmentNames;
  final List<String> attachmentMimeTypes;

  /// Highest `seq` known in the session before the send started; only
  /// `UserMessageEvent`s strictly newer than this can confirm the send.
  final int afterSeq;

  /// Queued message ids already present before the send started; only newly
  /// added `QueuedMessage`s can confirm a queued send.
  final Set<String> existingQueueIds;

  /// Optional in-memory cleanup (e.g. clearing staged shares/replies) invoked
  /// when reconciliation confirms delivery. Not persisted across app restarts.
  final VoidCallback? onConfirmed;

  bool matchesUserMessage(UserMessageEvent event) {
    final int? seq = event.seq;
    if (seq == null || seq <= afterSeq) return false;
    if (event.text != wireText) return false;
    return _attachmentsMatch(event.attachments);
  }

  bool matchesQueuedMessage(QueuedMessage message) {
    if (existingQueueIds.contains(message.id)) return false;
    if (message.text != wireText) return false;
    return _attachmentsMatch(message.attachments);
  }

  bool _attachmentsMatch(List<Attachment> attachments) {
    if (attachments.length != attachmentNames.length) return false;
    for (int i = 0; i < attachments.length; i++) {
      if (attachments[i].name != attachmentNames[i] ||
          attachments[i].mimeType != attachmentMimeTypes[i]) {
        return false;
      }
    }
    return true;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'draftText': draftText,
    'wireText': wireText,
    if (attachmentNames.isNotEmpty) 'attachmentNames': attachmentNames,
    if (attachmentMimeTypes.isNotEmpty)
      'attachmentMimeTypes': attachmentMimeTypes,
    'afterSeq': afterSeq,
    if (existingQueueIds.isNotEmpty)
      'existingQueueIds': existingQueueIds.toList(growable: false),
  };

  static PendingDraftSend? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? draftText = raw['draftText'];
    final Object? wireText = raw['wireText'];
    final Object? afterSeq = raw['afterSeq'];
    if (draftText is! String || wireText is! String || afterSeq is! int) {
      return null;
    }
    final List<String> names = raw['attachmentNames'] is List
        ? (raw['attachmentNames'] as List<Object?>).whereType<String>().toList(
            growable: false,
          )
        : const <String>[];
    final List<String> mimeTypes = raw['attachmentMimeTypes'] is List
        ? (raw['attachmentMimeTypes'] as List<Object?>)
              .whereType<String>()
              .toList(growable: false)
        : const <String>[];
    if (names.length != mimeTypes.length) return null;
    final Set<String> queueIds = raw['existingQueueIds'] is List
        ? (raw['existingQueueIds'] as List<Object?>).whereType<String>().toSet()
        : const <String>{};
    return PendingDraftSend(
      draftText: draftText,
      wireText: wireText,
      attachmentNames: names,
      attachmentMimeTypes: mimeTypes,
      afterSeq: afterSeq,
      existingQueueIds: queueIds,
    );
  }
}

/// Persists message-composer text per daemon/session.
///
/// Drafts are client-local UI state: they never cross the daemon protocol.
/// Each draft has its own preference entry so editing one session does not
/// rewrite every saved draft. Attachment bytes deliberately stay in the
/// composer; their protocol limits are too large for shared preferences,
/// especially on the web.
class DraftsStore extends StoreBase {
  static const String storagePrefix = 'speeddial.chatDraft.v1.';
  static const String pendingSendPrefix = 'speeddial.chatPendingSend.v1.';

  final Map<String, String> _textByKey = <String, String>{};
  final Map<String, PendingDraftSend> _pendingSendByKey =
      <String, PendingDraftSend>{};
  final Map<String, int> _reconciledRevisionByKey = <String, int>{};
  final Map<String, String> _lastReconciledDraftByKey = <String, String>{};
  final Map<String, Future<void>> _writeTails = <String, Future<void>>{};
  SharedPreferences? _preferences;
  Object? _lastError;

  Object? get lastError => _lastError;

  /// Loads every saved draft before the first composer is shown.
  Future<void> init() async {
    try {
      final SharedPreferences preferences = _preferences ??=
          await SharedPreferences.getInstance();
      _textByKey.clear();
      _pendingSendByKey.clear();
      for (final String key in preferences.getKeys()) {
        if (key.startsWith(storagePrefix)) {
          final String? text = preferences.getString(key);
          if (text != null && text.isNotEmpty) _textByKey[key] = text;
        } else if (key.startsWith(pendingSendPrefix)) {
          final String? raw = preferences.getString(key);
          if (raw == null || raw.isEmpty) continue;
          try {
            final PendingDraftSend? parsed = PendingDraftSend.fromJson(
              jsonDecode(raw),
            );
            if (parsed != null) _pendingSendByKey[key] = parsed;
          } on FormatException {
            // Ignore malformed persisted metadata.
          }
        }
      }
      _clearError();
    } on Object catch (error) {
      _recordError(error);
      rethrow;
    }
  }

  String textFor(String daemonId, String sessionId) =>
      _textByKey[_storageKey(daemonId, sessionId)] ?? '';

  PendingDraftSend? pendingSendFor(String daemonId, String sessionId) =>
      _pendingSendByKey[_pendingSendKey(daemonId, sessionId)];

  /// Increments whenever a pending send for `(daemonId, sessionId)` is
  /// reconciled as delivered after a connection drop or restart.
  int reconciledRevisionFor(String daemonId, String sessionId) =>
      _reconciledRevisionByKey[_storageKey(daemonId, sessionId)] ?? 0;

  /// The trimmed composer draft text cleared by the most recent reconciliation
  /// for `(daemonId, sessionId)`, if any.
  String? lastReconciledDraftTextFor(String daemonId, String sessionId) =>
      _lastReconciledDraftByKey[_storageKey(daemonId, sessionId)];

  /// Updates the in-memory draft immediately and serializes persistence for
  /// this session so slower writes can never overwrite newer keystrokes.
  Future<void> setText(String daemonId, String sessionId, String text) {
    final String pendingKey = _pendingSendKey(daemonId, sessionId);
    final PendingDraftSend? pending = _pendingSendByKey[pendingKey];
    Future<void>? pendingClear;
    if (pending != null && text.trim() != pending.draftText) {
      _pendingSendByKey.remove(pendingKey);
      pendingClear = _enqueueWrite(pendingKey, '');
    }

    final String key = _storageKey(daemonId, sessionId);
    final String current = _textByKey[key] ?? '';
    if (current == text) {
      return pendingClear ?? Future<void>.value();
    }
    if (text.isEmpty) {
      _textByKey.remove(key);
    } else {
      _textByKey[key] = text;
    }

    final Future<void> write = _enqueueWrite(key, text);
    if (pendingClear == null) return write;
    return Future.wait<void>(<Future<void>>[pendingClear, write]).then((_) {});
  }

  /// Records or clears an in-flight / connection-interrupted send for
  /// `(daemonId, sessionId)`.
  Future<void> setPendingSend(
    String daemonId,
    String sessionId,
    PendingDraftSend? send,
  ) {
    final String key = _pendingSendKey(daemonId, sessionId);
    if (send == null) {
      if (!_pendingSendByKey.containsKey(key)) return Future<void>.value();
      _pendingSendByKey.remove(key);
      return _enqueueWrite(key, '');
    }
    _pendingSendByKey[key] = send;
    return _enqueueWrite(key, jsonEncode(send.toJson()));
  }

  /// Clears the pending send for `(daemonId, sessionId)`. When [ifMatches] is
  /// supplied, leaves a newer replacement pending send intact.
  Future<void> clearPendingSend(
    String daemonId,
    String sessionId, {
    PendingDraftSend? ifMatches,
  }) {
    final String key = _pendingSendKey(daemonId, sessionId);
    final PendingDraftSend? current = _pendingSendByKey[key];
    if (current == null) return Future<void>.value();
    if (ifMatches != null && !identical(current, ifMatches)) {
      return Future<void>.value();
    }
    _pendingSendByKey.remove(key);
    return _enqueueWrite(key, '');
  }

  /// Marks [matched] as delivered on the daemon, clearing its pending record
  /// and removing the saved draft if it still holds the sent text.
  bool confirmPendingSend(
    String daemonId,
    String sessionId,
    PendingDraftSend matched,
  ) {
    final String pendingKey = _pendingSendKey(daemonId, sessionId);
    final PendingDraftSend? current = _pendingSendByKey[pendingKey];
    if (!identical(current, matched)) return false;
    _pendingSendByKey.remove(pendingKey);
    _enqueueWrite(pendingKey, '').then<void>((_) {}, onError: (Object _) {});

    final String draftKey = _storageKey(daemonId, sessionId);
    final String savedDraft = _textByKey[draftKey] ?? '';
    if (savedDraft.trim() == matched.draftText && savedDraft.isNotEmpty) {
      _textByKey.remove(draftKey);
      _enqueueWrite(draftKey, '').then<void>((_) {}, onError: (Object _) {});
    }
    _reconciledRevisionByKey[draftKey] =
        (_reconciledRevisionByKey[draftKey] ?? 0) + 1;
    _lastReconciledDraftByKey[draftKey] = matched.draftText;
    matched.onConfirmed?.call();
    notifyListeners();
    return true;
  }

  /// Completes after all writes currently queued by composers.
  Future<void> flush() => Future.wait<void>(_writeTails.values);

  Future<void> _enqueueWrite(String key, String text) {
    final Future<void> previous = _writeTails[key] ?? Future<void>.value();
    final Future<void> operation = previous.then(
      (_) => _write(key, text),
      onError: (Object _, StackTrace _) => _write(key, text),
    );
    _writeTails[key] = operation;
    return operation;
  }

  Future<void> _write(String key, String text) async {
    try {
      final SharedPreferences preferences = _preferences ??=
          await SharedPreferences.getInstance();
      final bool saved = text.isEmpty
          ? await preferences.remove(key)
          : await preferences.setString(key, text);
      if (!saved) throw StateError('Could not persist a chat draft');
      _clearError();
    } on Object catch (error) {
      _recordError(error);
      rethrow;
    }
  }

  void _recordError(Object error) {
    _lastError = error;
    notifyListeners();
  }

  void _clearError() {
    if (_lastError == null) return;
    _lastError = null;
    notifyListeners();
  }

  static String _storageKey(String daemonId, String sessionId) {
    String encode(String value) =>
        base64Url.encode(utf8.encode(value)).replaceAll('=', '');
    return '$storagePrefix${encode(daemonId)}.${encode(sessionId)}';
  }

  static String _pendingSendKey(String daemonId, String sessionId) {
    String encode(String value) =>
        base64Url.encode(utf8.encode(value)).replaceAll('=', '');
    return '$pendingSendPrefix${encode(daemonId)}.${encode(sessionId)}';
  }
}
