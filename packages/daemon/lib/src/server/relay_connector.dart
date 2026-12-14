/// Outbound anonymous relay connector for the SpeedDial daemon.
///
/// Maintains a persistent WebSocket to the Cloudflare `RelayRoom` Durable
/// Object (`wss://speeddial.sh/api/relay/v1/<roomId>?role=daemon`), authenticates
/// room ownership with the derived `X-SpeedDial-Relay-Host` secret, and
/// terminates `Noise_NK_25519_ChaChaPoly_SHA256` sessions for each multiplexed
/// remote client before attaching decrypted JSON-RPC streams to
/// [SpeedDialServer].
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'ws_server.dart';

/// Callback that opens the daemon-side WebSocket to the relay server.
typedef RelayWebSocketConnector =
    Future<WebSocket> Function(Uri uri, {Map<String, Object?>? headers});

class _RelayClientSession {
  _RelayClientSession({required this.connId, required this.responder});

  final int connId;
  final NoiseNkResponder responder;
  NoiseTransport? transport;
  StreamController<String>? incoming;
  bool closed = false;
}

/// Connects a [SpeedDialServer] to an anonymous SpeedDial Noise relay.
class RelayConnector {
  RelayConnector({
    required this.server,
    required this.keyPair,
    Uri? relayUrl,
    RelayWebSocketConnector? webSocketConnector,
    this.reconnectBase = const Duration(milliseconds: 500),
    this.maxReconnectDelay = const Duration(seconds: 15),
    this.pingInterval = const Duration(seconds: 25),
    this.onLog,
    this.onConnected,
    this.onDisconnected,
  }) : address = RelayAddress(publicKey: keyPair.publicKey, relayUrl: relayUrl),
       _hostSecret = deriveRelayHostSecret(keyPair.privateKey),
       _connectWebSocket =
           webSocketConnector ??
           ((Uri uri, {Map<String, Object?>? headers}) =>
               WebSocket.connect(uri.toString(), headers: headers));

  final SpeedDialServer server;
  final NoiseKeyPair keyPair;
  final RelayAddress address;
  final String _hostSecret;
  final RelayWebSocketConnector _connectWebSocket;
  final Duration reconnectBase;
  final Duration maxReconnectDelay;
  final Duration? pingInterval;
  final void Function(String message)? onLog;
  final void Function()? onConnected;
  final void Function()? onDisconnected;

  final Map<int, _RelayClientSession> _peers = <int, _RelayClientSession>{};
  WebSocket? _socket;
  StreamSubscription<Object?>? _socketSub;
  Timer? _reconnectTimer;
  Timer? _keepaliveTimer;
  int _reconnectAttempt = 0;
  bool _started = false;
  bool _closed = false;
  bool _connected = false;
  Completer<void>? _initialConnect;

  /// True while the daemon's WebSocket to the relay room is registered.
  bool get isConnected => _connected;

  /// Starts maintaining the relay connection. Returns immediately once the
  /// first attempt is launched; retries automatically in the background.
  void start() {
    if (_started || _closed) return;
    _started = true;
    unawaited(_connectLoopAttempt());
  }

  /// Waits for the first successful connection (for tests and diagnostics).
  Future<void> waitUntilConnected() {
    if (_connected) return Future<void>.value();
    return (_initialConnect ??= Completer<void>()).future;
  }

  /// Permanently shuts down the relay connector and closes all relayed clients.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _keepaliveTimer?.cancel();
    _keepaliveTimer = null;
    final Completer<void>? pending = _initialConnect;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(StateError('RelayConnector closed'));
    }
    _dropAllPeers();
    final StreamSubscription<Object?>? sub = _socketSub;
    _socketSub = null;
    if (sub != null) await sub.cancel();
    final WebSocket? socket = _socket;
    _socket = null;
    _connected = false;
    if (socket != null) {
      try {
        await socket.close(WebSocketStatus.normalClosure, 'daemon closing');
      } on Object {
        // Best-effort close.
      }
    }
  }

  Future<void> _connectLoopAttempt() async {
    if (_closed) return;
    final Uri uri = address.daemonWebSocketUri();
    WebSocket? socket;
    try {
      socket = await _connectWebSocket(
        uri,
        headers: <String, Object?>{kRelayHostHeader: _hostSecret},
      );
    } on Object catch (error) {
      if (_closed) return;
      onLog?.call('Relay connect failed (${address.relayUrl}): $error');
      _scheduleReconnect();
      return;
    }

    if (_closed) {
      unawaited(socket.close().catchError((Object _) {}));
      return;
    }

    _socket = socket;
    if (pingInterval != null) {
      socket.pingInterval = pingInterval;
    }
    _reconnectAttempt = 0;

    // Text "ping" leverages Cloudflare DO WebSocket auto-response without
    // waking the hibernated Durable Object.
    _keepaliveTimer?.cancel();
    if (pingInterval != null) {
      _keepaliveTimer = Timer.periodic(pingInterval!, (_) {
        if (_closed || !identical(_socket, socket)) return;
        try {
          socket!.add('ping');
        } on Object {
          // Handled by socket done/error.
        }
      });
    }

    _socketSub = socket.listen(
      (Object? data) => _handleRelayMessage(socket!, data),
      onError: (Object error) {
        onLog?.call('Relay socket error: $error');
        _handleRelayDisconnected(socket!);
      },
      onDone: () => _handleRelayDisconnected(socket!),
    );
  }

  void _handleRelayMessage(WebSocket socket, Object? data) {
    if (_closed || !identical(_socket, socket)) return;
    if (data is String) {
      // Ignore auto-response "pong" or plain "ping".
      if (data == 'ping') _sendRaw(socket, 'pong');
      return;
    }
    final Uint8List? bytes = _toUint8List(data);
    if (bytes == null) return;
    final ({int type, int connId, Uint8List payload}) frame;
    try {
      frame = decodeRelayMuxFrame(bytes);
    } on FormatException {
      return;
    }

    switch (frame.type) {
      case RelayMuxType.daemonReady:
        if (!_connected) {
          _connected = true;
          final Completer<void>? pending = _initialConnect;
          if (pending != null && !pending.isCompleted) {
            pending.complete();
          }
          onConnected?.call();
        }
      case RelayMuxType.ping:
        _sendRaw(
          socket,
          encodeRelayMuxFrame(RelayMuxType.pong, frame.connId, frame.payload),
        );
      case RelayMuxType.pong:
        return;
      case RelayMuxType.clientOpen:
        _onClientOpen(frame.connId);
      case RelayMuxType.clientData:
        _onClientData(socket, frame.connId, frame.payload);
      case RelayMuxType.clientClose:
        _dropPeer(frame.connId, notifyRelay: false);
    }
  }

  void _onClientOpen(int connId) {
    _dropPeer(connId, notifyRelay: false);
    _peers[connId] = _RelayClientSession(
      connId: connId,
      responder: NoiseNkResponder(localStaticKeyPair: keyPair),
    );
  }

  void _onClientData(WebSocket socket, int connId, Uint8List payload) {
    final _RelayClientSession? session = _peers[connId];
    if (session == null || session.closed) {
      _sendRaw(socket, encodeRelayMuxFrame(RelayMuxType.clientClose, connId));
      return;
    }

    final NoiseTransport? transport = session.transport;
    if (transport == null) {
      // Expecting Noise_NK handshake message 1 (`-> e, es`).
      try {
        session.responder.readMessage1(payload);
        final ({Uint8List message, NoiseTransport transport}) reply =
            session.responder.writeMessage2();
        session.transport = reply.transport;
        _sendRaw(
          socket,
          encodeRelayMuxFrame(RelayMuxType.clientData, connId, reply.message),
        );
        final StreamController<String> incoming = StreamController<String>(
          sync: true,
        );
        session.incoming = incoming;
        server.attachClientChannel(
          incoming: incoming.stream,
          send: (String textFrame) => _sendEncryptedFrame(session, textFrame),
          close: () async => _dropPeer(connId, notifyRelay: true),
          allowInternalMcp: false,
        );
      } on NoiseException catch (error) {
        onLog?.call(
          'Rejected relay client $connId (Noise handshake failed): '
          '${error.message}',
        );
        _dropPeer(connId, notifyRelay: true);
      }
      return;
    }

    // Established Noise session: decrypt transport packet.
    try {
      final String? textFrame = transport.decryptPacket(payload);
      if (textFrame != null) {
        final StreamController<String>? incoming = session.incoming;
        if (incoming != null && !incoming.isClosed) {
          incoming.add(textFrame);
        }
      }
    } on NoiseException catch (error) {
      onLog?.call(
        'Closing relay client $connId (Noise decrypt failed): ${error.message}',
      );
      _dropPeer(connId, notifyRelay: true);
    }
  }

  void _sendEncryptedFrame(_RelayClientSession session, String textFrame) {
    if (_closed || session.closed) return;
    final WebSocket? socket = _socket;
    final NoiseTransport? transport = session.transport;
    if (socket == null || transport == null) return;
    try {
      final List<Uint8List> packets = transport.encryptTextFrame(textFrame);
      for (final Uint8List packet in packets) {
        _sendRaw(
          socket,
          encodeRelayMuxFrame(RelayMuxType.clientData, session.connId, packet),
        );
      }
    } on Object {
      _dropPeer(session.connId, notifyRelay: true);
    }
  }

  void _dropPeer(int connId, {required bool notifyRelay}) {
    final _RelayClientSession? session = _peers.remove(connId);
    if (session != null && !session.closed) {
      session.closed = true;
      final StreamController<String>? incoming = session.incoming;
      session.incoming = null;
      if (incoming != null && !incoming.isClosed) {
        unawaited(incoming.close());
      }
    }
    if (notifyRelay) {
      final WebSocket? socket = _socket;
      if (socket != null) {
        _sendRaw(socket, encodeRelayMuxFrame(RelayMuxType.clientClose, connId));
      }
    }
  }

  void _dropAllPeers() {
    for (final int connId in _peers.keys.toList(growable: false)) {
      _dropPeer(connId, notifyRelay: false);
    }
  }

  void _handleRelayDisconnected(WebSocket socket) {
    if (!identical(_socket, socket)) return;
    _socket = null;
    _keepaliveTimer?.cancel();
    _keepaliveTimer = null;
    final StreamSubscription<Object?>? sub = _socketSub;
    _socketSub = null;
    if (sub != null) unawaited(sub.cancel());
    final bool wasConnected = _connected;
    _connected = false;
    _dropAllPeers();
    if (wasConnected) {
      onDisconnected?.call();
    }
    if (!_closed) {
      _scheduleReconnect();
    }
  }

  void _scheduleReconnect() {
    if (_closed) return;
    final int attempt = _reconnectAttempt++;
    int ms = reconnectBase.inMilliseconds;
    for (int i = 0; i < attempt && ms < maxReconnectDelay.inMilliseconds; i++) {
      ms *= 2;
    }
    if (ms > maxReconnectDelay.inMilliseconds) {
      ms = maxReconnectDelay.inMilliseconds;
    }
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(milliseconds: ms < 1 ? 1 : ms), () {
      if (!_closed) unawaited(_connectLoopAttempt());
    });
  }

  void _sendRaw(WebSocket socket, Object data) {
    try {
      socket.add(data);
    } on Object {
      // Handled by socket done/error.
    }
  }

  Uint8List? _toUint8List(Object? data) {
    if (data is Uint8List) return data;
    if (data is List<int>) return Uint8List.fromList(data);
    return null;
  }
}
