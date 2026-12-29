import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../store/daemon_store.dart';

/// Delivers mobile push notifications through the centralized SpeedDial push
/// relay (`https://speeddial.sh/api/push/send` by default) so individual
/// daemons never need Firebase credentials.
class PushNotifier {
  PushNotifier({
    required DaemonStore store,
    Uri? relayUrl,
    this.timeout = const Duration(seconds: 10),
    HttpClient Function()? httpClientFactory,
    void Function(String message)? log,
  }) : _store = store, // ignore: prefer_initializing_formals
       relayUrl = relayUrl ?? Uri.parse(kDefaultPushRelayUrl),
       _httpClientFactory = httpClientFactory ?? HttpClient.new,
       _log = log ?? stderr.writeln;

  final DaemonStore _store;
  final Uri relayUrl;
  final Duration timeout;
  final HttpClient Function() _httpClientFactory;
  final void Function(String message) _log;
  final Set<Future<void>> _inFlight = <Future<void>>{};

  /// Called when stale unregistered devices are automatically removed.
  void Function(List<PushDevice> devices)? onDevicesChanged;

  Future<void> publishTurnComplete(Session session, String finalText) {
    final String body = finalText.trim();
    if (body.isEmpty) return Future<void>.value();
    return _publish(
      event: 'turn_complete',
      title: session.title,
      body: body,
      sessionId: session.id,
      projectId: session.projectId,
      completionRevision: session.completionRevision,
      senderName: _providerLabel(session.providerId),
    );
  }

  Future<void> publishPermissionRequest(
    Session session,
    PermissionRequest request,
  ) {
    final String body = request.questions.isNotEmpty
        ? 'Question: ${request.questions.first.question}'
        : 'Approval needed: ${request.title}';
    String? allowOptionId;
    String? rejectOptionId;
    if (request.questions.isEmpty) {
      for (final PermissionOption option in request.options) {
        if (allowOptionId == null &&
            (option.kind == PermissionKind.allowOnce ||
                option.kind == PermissionKind.allowAlways)) {
          allowOptionId = option.optionId;
        }
        if (rejectOptionId == null &&
            (option.kind == PermissionKind.rejectOnce ||
                option.kind == PermissionKind.rejectAlways)) {
          rejectOptionId = option.optionId;
        }
      }
    }
    return _publish(
      event: 'permission_request',
      title: session.title,
      body: body,
      sessionId: session.id,
      projectId: session.projectId,
      requestId: request.requestId,
      allowOptionId: allowOptionId,
      rejectOptionId: rejectOptionId,
      senderName: _providerLabel(session.providerId),
    );
  }

  Future<void> publishTurnError(Session session, String message) {
    final String body = message.trim().isEmpty
        ? 'Session encountered an error.'
        : message.trim();
    return _publish(
      event: 'session_error',
      title: session.title,
      body: body,
      sessionId: session.id,
      projectId: session.projectId,
      senderName: _providerLabel(session.providerId),
    );
  }

  Future<void> publishBuddyReply(Buddy buddy, String text) {
    final String body = text.trim();
    if (body.isEmpty) return Future<void>.value();
    return _publish(
      event: 'buddy_reply',
      title: buddy.name,
      body: body,
      buddyId: buddy.id,
      buddyColor: buddy.color,
      senderName: buddy.name,
    );
  }

  Future<void> publishBuddyError(Buddy buddy, String message) {
    final String body = message.trim().isEmpty
        ? 'Buddy turn encountered an error.'
        : message.trim();
    return _publish(
      event: 'session_error',
      title: buddy.name,
      body: body,
      buddyId: buddy.id,
      buddyColor: buddy.color,
      senderName: buddy.name,
    );
  }

  /// Notifies registered mobile devices that an agent or Buddy needs human
  /// intervention in the daemon's shared browser (login, 2FA, CAPTCHA, etc.).
  Future<void> publishBrowserAttention({
    required BrowserAttention attention,
    Session? session,
    Buddy? buddy,
  }) {
    final String body = 'Browser needs you: ${attention.reason}';
    if (buddy != null) {
      return _publish(
        event: 'permission_request',
        title: buddy.name,
        body: body,
        buddyId: buddy.id,
        buddyColor: buddy.color,
        senderName: buddy.name,
      );
    }
    return _publish(
      event: 'permission_request',
      title: session?.title ?? 'Shared Browser',
      body: body,
      sessionId: session?.id,
      projectId: session?.projectId,
      senderName: session == null ? 'Browser' : _providerLabel(session.providerId),
    );
  }

  /// Sends a test notification to [deviceId] (or all registered devices when
  /// null), ignoring the per-daemon `mobilePushEnabled` toggle so users can
  /// verify setup directly.
  Future<PushTestResult> sendTest({String? deviceId}) async {
    final List<StoredPushDevice> targets = _store.listStoredPushDevices(
      deviceId: deviceId,
    );
    if (deviceId != null && targets.isEmpty) {
      throw const DaemonError(
        kErrNotFound,
        'Push device is not registered on this daemon',
      );
    }
    return _deliverToTargets(
      targets,
      event: 'test',
      title: 'SpeedDial',
      body: 'Push notifications are working.',
    );
  }

  /// Waits for any background push deliveries to finish before shutdown.
  Future<void> drain() async {
    while (_inFlight.isNotEmpty) {
      await Future.wait<void>(_inFlight.toList());
    }
  }

  Future<void> _publish({
    required String event,
    required String title,
    required String body,
    String? sessionId,
    String? projectId,
    String? buddyId,
    String? buddyColor,
    String? requestId,
    String? allowOptionId,
    String? rejectOptionId,
    int? completionRevision,
    String? senderName,
  }) {
    if (!_store.getMobilePushEnabled()) return Future<void>.value();
    final List<StoredPushDevice> targets = _store.listStoredPushDevices();
    if (targets.isEmpty) return Future<void>.value();

    late final Future<void> delivery;
    delivery =
        _deliverToTargets(
              targets,
              event: event,
              title: title,
              body: body,
              sessionId: sessionId,
              projectId: projectId,
              buddyId: buddyId,
              buddyColor: buddyColor,
              requestId: requestId,
              allowOptionId: allowOptionId,
              rejectOptionId: rejectOptionId,
              completionRevision: completionRevision,
              senderName: senderName,
            )
            .then<void>((_) {})
            .catchError((Object error) {
              _log('Mobile push delivery failed ($event): $error');
            })
            .whenComplete(() {
              _inFlight.remove(delivery);
            });
    _inFlight.add(delivery);
    return delivery;
  }

  Future<PushTestResult> _deliverToTargets(
    List<StoredPushDevice> targets, {
    required String event,
    required String title,
    required String body,
    String? sessionId,
    String? projectId,
    String? buddyId,
    String? buddyColor,
    String? requestId,
    String? allowOptionId,
    String? rejectOptionId,
    int? completionRevision,
    String? senderName,
  }) async {
    if (targets.isEmpty) {
      return const PushTestResult(sent: 0, failed: 0, removed: 0);
    }
    final String boundedTitle = _limitChars(
      title.trim().isEmpty ? 'SpeedDial' : title.trim(),
      256,
    );
    final String boundedBody = _limitChars(body.trim(), 1024);

    int sent = 0;
    int failed = 0;
    int removed = 0;

    await Future.wait<void>(
      targets.map((StoredPushDevice target) async {
        final Map<String, Object?> payload = <String, Object?>{
          'token': target.token,
          'event': event,
          'title': boundedTitle,
          'body': boundedBody,
          'sessionId': ?sessionId,
          'projectId': ?projectId,
          'buddyId': ?buddyId,
          'buddyColor': ?buddyColor,
          'requestId': ?requestId,
          'allowOptionId': ?allowOptionId,
          'rejectOptionId': ?rejectOptionId,
          'completionRevision': ?completionRevision,
          'senderName': ?senderName,
        };
        try {
          final _RelayOutcome outcome = await _post(payload);
          switch (outcome) {
            case _RelayOutcome.sent:
              sent += 1;
            case _RelayOutcome.unregistered:
              failed += 1;
              if (_store.removePushDevice(target.device.id)) {
                removed += 1;
              }
            case _RelayOutcome.failed:
              failed += 1;
          }
        } on Object catch (error) {
          failed += 1;
          _log(
            'Mobile push failed for device ${target.device.id} ($event): $error',
          );
        }
      }),
    );

    if (removed > 0) {
      onDevicesChanged?.call(_store.listPushDevices());
    }
    return PushTestResult(sent: sent, failed: failed, removed: removed);
  }

  Future<_RelayOutcome> _post(Map<String, Object?> payload) async {
    final HttpClient client = _httpClientFactory();
    client.connectionTimeout = timeout;
    try {
      return await _exchange(client, payload).timeout(timeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<_RelayOutcome> _exchange(
    HttpClient client,
    Map<String, Object?> payload,
  ) async {
    final HttpClientRequest request = await client.postUrl(relayUrl);
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    final List<int> body = utf8.encode(jsonEncode(payload));
    request.contentLength = body.length;
    request.add(body);
    final HttpClientResponse response = await request.close();
    final String responseText = await _readBoundedResponse(response, 8192);
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return _RelayOutcome.sent;
    }
    String? errorCode;
    try {
      final Object? decoded = jsonDecode(responseText);
      if (decoded is Map<String, Object?> && decoded['error'] is String) {
        errorCode = decoded['error']! as String;
      }
    } on FormatException {
      // Non-JSON error response.
    }
    if (response.statusCode == 410 ||
        errorCode == 'UNREGISTERED' ||
        errorCode == 'INVALID_TOKEN' ||
        errorCode == 'SENDER_ID_MISMATCH') {
      return _RelayOutcome.unregistered;
    }
    throw HttpException(
      'push relay returned HTTP ${response.statusCode}'
      '${errorCode == null ? '' : ' ($errorCode)'}',
    );
  }

  static Future<String> _readBoundedResponse(
    HttpClientResponse response,
    int maxBytes,
  ) async {
    final BytesBuilder builder = BytesBuilder(copy: false);
    await for (final List<int> chunk in response) {
      final int remaining = maxBytes - builder.length;
      if (remaining <= 0) break;
      if (chunk.length <= remaining) {
        builder.add(chunk);
      } else {
        builder.add(chunk.sublist(0, remaining));
        break;
      }
    }
    return utf8.decode(builder.takeBytes(), allowMalformed: true);
  }
}

enum _RelayOutcome { sent, unregistered, failed }

String _providerLabel(String providerId) => switch (providerId) {
  'claude' => 'Claude',
  'codex' => 'Codex',
  'omp' => 'OMP',
  'ante' => 'Ante',
  'goose' => 'Goose',
  'antigravity' => 'Antigravity',
  'freehand' => 'Freehand',
  final String other =>
    other.isEmpty ? 'Agent' : '${other[0].toUpperCase()}${other.substring(1)}',
};

String _limitChars(String text, int maxChars) {
  if (text.length <= maxChars) return text;
  final StringBuffer buffer = StringBuffer();
  int length = 0;
  for (final int rune in text.runes) {
    final String char = String.fromCharCode(rune);
    if (length + char.length > maxChars - 1) break;
    buffer.write(char);
    length += char.length;
  }
  return '$buffer…';
}
