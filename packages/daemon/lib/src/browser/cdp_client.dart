/// Minimal Chrome DevTools Protocol (CDP) WebSocket client.
///
/// Supports browser-level commands and flat-session target commands
/// (`Target.attachToTarget` with `flatten: true`) over a single WebSocket.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// One CDP event notification received from Chromium.
class CdpEvent {
  const CdpEvent({required this.method, required this.params, this.sessionId});

  final String method;
  final Map<String, Object?> params;
  final String? sessionId;
}

/// Error returned by a CDP command.
class CdpException implements Exception {
  const CdpException(this.code, this.message);

  final int code;
  final String message;

  @override
  String toString() => 'CdpException($code): $message';
}

/// Callback that opens a raw WebSocket to Chromium's CDP endpoint.
typedef CdpWebSocketConnector = Future<WebSocket> Function(Uri uri);

/// Lightweight multiplexed CDP client over one WebSocket.
class CdpClient {
  CdpClient._(this._socket) {
    _sub = _socket.listen(
      _onMessage,
      onError: _onError,
      onDone: _onDone,
      cancelOnError: false,
    );
  }

  /// Connects to a Chromium browser WebSocket URL (e.g.
  /// `ws://127.0.0.1:9222/devtools/browser/...`).
  static Future<CdpClient> connect(
    Uri uri, {
    CdpWebSocketConnector? connector,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final WebSocket socket = await (connector != null
            ? connector(uri)
            : WebSocket.connect(uri.toString()))
        .timeout(timeout);
    return CdpClient._(socket);
  }

  final WebSocket _socket;
  late final StreamSubscription<Object?> _sub;
  final Map<int, ({Completer<Map<String, Object?>> completer, Timer? timer})>
  _pending =
      <int, ({Completer<Map<String, Object?>> completer, Timer? timer})>{};
  final StreamController<CdpEvent> _events =
      StreamController<CdpEvent>.broadcast();
  final Completer<void> _closedCompleter = Completer<void>();
  int _nextId = 1;
  bool _closed = false;

  bool get isClosed => _closed;

  Stream<CdpEvent> get events => _events.stream;

  Future<void> get done => _closedCompleter.future;

  /// Sends a browser-level or flat-session CDP command and awaits its result.
  Future<Map<String, Object?>> call(
    String method, [
    Map<String, Object?> params = const <String, Object?>{},
    String? sessionId,
    Duration timeout = const Duration(seconds: 8),
  ]) {
    if (_closed) {
      return Future<Map<String, Object?>>.error(
        StateError('CDP client is closed'),
      );
    }
    final int id = _nextId++;
    final Completer<Map<String, Object?>> completer =
        Completer<Map<String, Object?>>();
    Timer? timer;
    if (timeout > Duration.zero) {
      timer = Timer(timeout, () {
        final ({Completer<Map<String, Object?>> completer, Timer? timer})?
        entry = _pending.remove(id);
        if (entry != null && !entry.completer.isCompleted) {
          entry.completer.completeError(
            TimeoutException('CDP $method timed out', timeout),
          );
        }
      });
    }
    _pending[id] = (completer: completer, timer: timer);
    final Map<String, Object?> payload = <String, Object?>{
      'id': id,
      'method': method,
      if (params.isNotEmpty) 'params': params,
      'sessionId': ?sessionId,
    };
    try {
      _socket.add(jsonEncode(payload));
    } on Object catch (error, stackTrace) {
      final ({Completer<Map<String, Object?>> completer, Timer? timer})? entry =
          _pending.remove(id);
      entry?.timer?.cancel();
      completer.completeError(error, stackTrace);
    }
    return completer.future;
  }

  void _onMessage(Object? raw) {
    if (raw is! String) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (decoded is! Map<Object?, Object?>) return;
    final Map<String, Object?> message = decoded.cast<String, Object?>();
    final Object? id = message['id'];
    if (id is int) {
      final ({Completer<Map<String, Object?>> completer, Timer? timer})? entry =
          _pending.remove(id);
      if (entry == null) return;
      entry.timer?.cancel();
      final Completer<Map<String, Object?>> completer = entry.completer;
      if (completer.isCompleted) return;
      final Object? error = message['error'];
      if (error is Map) {
        final int code = (error['code'] as num?)?.toInt() ?? -32603;
        final String msg = (error['message'] as String?) ?? 'CDP error';
        completer.completeError(CdpException(code, msg));
      } else {
        final Object? result = message['result'];
        completer.complete(
          result is Map
              ? result.cast<String, Object?>()
              : const <String, Object?>{},
        );
      }
      return;
    }

    final Object? method = message['method'];
    if (method is String && !_events.isClosed) {
      final Object? params = message['params'];
      _events.add(
        CdpEvent(
          method: method,
          params: params is Map
              ? params.cast<String, Object?>()
              : const <String, Object?>{},
          sessionId: message['sessionId'] as String?,
        ),
      );
    }
  }

  void _onError(Object error) {
    _finish(error);
  }

  void _onDone() {
    _finish(StateError('CDP connection closed'));
  }

  void _finish(Object error) {
    if (_closed) return;
    _closed = true;
    final List<({Completer<Map<String, Object?>> completer, Timer? timer})>
    pending = _pending.values.toList(growable: false);
    _pending.clear();
    for (final ({Completer<Map<String, Object?>> completer, Timer? timer})
        entry in pending) {
      entry.timer?.cancel();
      if (!entry.completer.isCompleted) entry.completer.completeError(error);
    }
    if (!_events.isClosed) unawaited(_events.close());
    if (!_closedCompleter.isCompleted) _closedCompleter.complete();
  }

  Future<void> close() async {
    _finish(StateError('CDP client closed'));
    await _sub.cancel();
    try {
      await _socket.close();
    } on Object {
      // Best-effort close.
    }
  }
}
