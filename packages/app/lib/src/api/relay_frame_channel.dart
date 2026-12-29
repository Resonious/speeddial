import 'dart:async';
import 'dart:typed_data';

import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'daemon_frame_channel.dart';

/// [DaemonFrameChannel] tunneling SpeedDial JSON-RPC text frames through the
/// anonymous Cloudflare relay with end-to-end `Noise_NK_25519_ChaChaPoly_SHA256`
/// encryption.
///
/// The underlying WebSocket connects to
/// `<relayUrl>/<roomId>?role=client` (where `roomId` is a one-way SHA-256 hash
/// of the daemon's static public key). During [ready], this channel completes
/// the 1-RTT Noise_NK handshake against the daemon's known static public key;
/// after [ready] completes, [add] encrypts outgoing JSON-RPC text frames and
/// [stream] emits decrypted JSON-RPC text frames.
class NoiseRelayFrameChannel implements CloseInfoDaemonFrameChannel {
  NoiseRelayFrameChannel({
    required this.address,
    required DaemonFrameChannelFactory rawChannelFactory,
    this.pingInterval = const Duration(seconds: 25),
    this.pongTimeout = const Duration(seconds: 10),
  }) : _raw = rawChannelFactory(address.clientWebSocketUri()),
       _initiator = NoiseNkInitiator(remoteStaticPublicKey: address.publicKey) {
    _ready.future.ignore();
    unawaited(_start());
  }

  final RelayAddress address;
  final DaemonFrameChannel _raw;
  final NoiseNkInitiator _initiator;

  /// Periodic text `"ping"` keepalive interval. Leverages Cloudflare Durable
  /// Object WebSocket auto-response (`"ping"` -> `"pong"`) on both web and
  /// native platforms without waking hibernated rooms. Null disables keepalives.
  final Duration? pingInterval;

  /// Maximum time to wait for any inbound frame after sending a `"ping"`
  /// keepalive before declaring the relay socket half-dead.
  final Duration pongTimeout;

  final Completer<void> _ready = Completer<void>();
  final StreamController<Object?> _incoming = StreamController<Object?>();
  StreamSubscription<Object?>? _rawSub;
  Timer? _keepaliveTimer;
  Timer? _pongTimer;
  NoiseTransport? _transport;
  bool _closed = false;

  Future<void> _start() async {
    try {
      await _raw.ready;
      if (_closed) return;

      _rawSub = _raw.stream.listen(
        _handleRawFrame,
        onError: (Object error, StackTrace stackTrace) {
          _fail(error, stackTrace);
        },
        onDone: _handleRawDone,
      );

      // Send Noise_NK message 1 (`-> e, es`) as a binary WebSocket frame,
      // advertising zlib frame compression on runtimes that support it.
      final Uint8List msg1 = _initiator.writeMessage1(
        encodeNoiseRelayCapabilities(zlib: noiseCompressionSupported),
      );
      _raw.add(msg1);
    } on Object catch (error, stackTrace) {
      _fail(error, stackTrace);
    }
  }

  void _handleRawDone() {
    if (_closed) return;
    final String? detail = _describeClose();
    if (!_ready.isCompleted) {
      _fail(
        DaemonConnectionError(
          detail ??
              'Relay closed before Noise handshake completed '
                  '(daemon may be offline)',
        ),
      );
      return;
    }
    if (detail != null) {
      _failWithClose(DaemonConnectionError(detail), null, closeRaw: false);
    } else {
      unawaited(_finish(closeRaw: false));
    }
  }

  String? _describeClose() {
    final int? code = closeCode;
    final String reason = (closeReason ?? '').trim();
    if (code == null || code == 1000) return null;
    return switch (code) {
      kRelayCloseDaemonOffline =>
        reason.isNotEmpty
            ? 'Relay disconnected: $reason ($code)'
            : 'Relay disconnected: daemon offline ($code)',
      kRelayCloseRejected =>
        reason.isNotEmpty
            ? 'Relay connection closed by daemon: $reason ($code)'
            : 'Relay connection closed by daemon ($code)',
      kRelayCloseRoomFull => 'Relay room is full ($code)',
      kRelayCloseReplaced => 'Relay connection replaced ($code)',
      _ =>
        reason.isNotEmpty
            ? 'Relay disconnected: $reason ($code)'
            : 'Relay disconnected ($code)',
    };
  }

  void _startKeepalive() {
    final Duration? interval = pingInterval;
    if (interval == null || _closed) return;
    _keepaliveTimer?.cancel();
    _keepaliveTimer = Timer.periodic(interval, (_) {
      if (_closed) return;
      try {
        _raw.add('ping');
      } on Object {
        // Handled by socket done/error.
        return;
      }
      _pongTimer ??= Timer(pongTimeout, () {
        if (_closed) return;
        _fail(const DaemonConnectionError('Relay keepalive timed out'));
      });
    });
  }

  void _handleRawFrame(Object? data) {
    if (_closed) return;
    // Any inbound frame proves the relay connection is still alive.
    _pongTimer?.cancel();
    _pongTimer = null;
    if (data is String) {
      if (data == 'ping') {
        try {
          _raw.add('pong');
        } on Object {
          // Handled by socket done/error.
        }
      }
      return;
    }

    final Uint8List? bytes = _extractBytes(data);
    if (bytes == null) return;

    final NoiseTransport? transport = _transport;
    if (transport == null) {
      try {
        final ({Uint8List payload, NoiseTransport transport}) result =
            _initiator.readMessage2(bytes);
        result.transport.compressionEnabled =
            noiseCompressionSupported &&
            parseNoiseRelayCapabilities(result.payload).zlib;
        _transport = result.transport;
        _startKeepalive();
        if (!_ready.isCompleted) {
          _ready.complete();
        }
      } on Object catch (error, stackTrace) {
        _fail(
          DaemonConnectionError('Noise handshake failed: $error'),
          stackTrace,
        );
      }
      return;
    }

    try {
      final String? textFrame = transport.decryptPacket(bytes);
      if (textFrame != null && !_incoming.isClosed) {
        _incoming.add(textFrame);
      }
    } on Object catch (error, stackTrace) {
      _fail(
        DaemonConnectionError('Noise decrypt failed: $error'),
        stackTrace,
      );
    }
  }

  static Uint8List? _extractBytes(Object? data) {
    if (data is Uint8List) return data;
    if (data is ByteBuffer) return data.asUint8List();
    if (data is List<int>) return Uint8List.fromList(data);
    return null;
  }

  void _fail(Object error, [StackTrace? stackTrace]) =>
      _failWithClose(error, stackTrace, closeRaw: true);

  void _failWithClose(
    Object error,
    StackTrace? stackTrace, {
    required bool closeRaw,
  }) {
    if (_closed) return;
    if (!_ready.isCompleted) {
      _ready.completeError(error, stackTrace);
    } else if (!_incoming.isClosed) {
      _incoming.addError(error, stackTrace);
    }
    unawaited(_finish(closeRaw: closeRaw));
  }

  @override
  Future<void> get ready => _ready.future;

  @override
  int? get closeCode {
    final DaemonFrameChannel raw = _raw;
    return raw is CloseInfoDaemonFrameChannel ? raw.closeCode : null;
  }

  @override
  String? get closeReason {
    final DaemonFrameChannel raw = _raw;
    return raw is CloseInfoDaemonFrameChannel ? raw.closeReason : null;
  }

  @override
  Stream<Object?> get stream => _incoming.stream;

  @override
  void add(Object? data) {
    if (_closed) return;
    final NoiseTransport? transport = _transport;
    if (transport == null) {
      throw StateError('Noise relay channel is not ready');
    }
    if (data is! String) {
      throw ArgumentError.value(
        data,
        'data',
        'NoiseRelayFrameChannel accepts JSON-RPC String frames only',
      );
    }
    try {
      final List<Uint8List> packets = transport.encryptTextFrame(data);
      for (final Uint8List packet in packets) {
        _raw.add(packet);
      }
    } on Object catch (error, stackTrace) {
      _fail(error, stackTrace);
    }
  }

  @override
  Future<void> close() => _finish(closeRaw: true);

  Future<void> _finish({required bool closeRaw}) async {
    if (_closed) return;
    _closed = true;
    _keepaliveTimer?.cancel();
    _keepaliveTimer = null;
    _pongTimer?.cancel();
    _pongTimer = null;
    if (!_ready.isCompleted) {
      _ready.completeError(
        const DaemonConnectionError('Noise relay channel closed before ready'),
      );
    }
    final StreamSubscription<Object?>? sub = _rawSub;
    _rawSub = null;
    if (sub != null) {
      await sub.cancel();
    }
    if (closeRaw) {
      try {
        await _raw.close();
      } on Object {
        // Best-effort cleanup.
      }
    }
    if (!_incoming.isClosed) {
      unawaited(_incoming.close());
    }
  }
}
