import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:speeddial_daemon/src/cli/qr_terminal.dart';
import 'package:speeddial_daemon/src/daemon_config.dart';
import 'package:speeddial_daemon/src/engine/session_engine.dart';
import 'package:speeddial_daemon/src/providers/provider_registry.dart';
import 'package:speeddial_daemon/src/server/relay_connector.dart';
import 'package:speeddial_daemon/src/server/ws_server.dart';
import 'package:speeddial_daemon/src/store/daemon_store.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

/// Local Dart test double mirroring the Cloudflare `RelayRoom` Durable Object.
class _FakeRelayServer {
  _FakeRelayServer._(this._http);

  final HttpServer _http;
  final Map<String, String> _hostProofByRoom = <String, String>{};
  final Map<String, WebSocket> _daemonByRoom = <String, WebSocket>{};
  final Map<String, Map<int, WebSocket>> _clientsByRoom =
      <String, Map<int, WebSocket>>{};
  int _nextConnId = 1;
  bool dropDaemonPongs = false;

  Uri get baseWsUri =>
      Uri.parse('ws://127.0.0.1:${_http.port}/api/relay/v1');

  static Future<_FakeRelayServer> start() async {
    final HttpServer http = await HttpServer.bind('127.0.0.1', 0);
    final _FakeRelayServer relay = _FakeRelayServer._(http);
    http.listen(relay._handle);
    return relay;
  }

  Future<void> dropDaemon(String roomId) async {
    final WebSocket? daemon = _daemonByRoom.remove(roomId);
    if (daemon != null) {
      await daemon.close(WebSocketStatus.goingAway, 'test drop');
    }
    final Map<int, WebSocket>? clients = _clientsByRoom.remove(roomId);
    if (clients != null) {
      for (final WebSocket ws in clients.values) {
        unawaited(ws.close(kRelayCloseDaemonOffline, 'daemon disconnected'));
      }
    }
  }

  Future<void> close() async {
    for (final WebSocket ws in _daemonByRoom.values) {
      unawaited(ws.close().catchError((Object _) {}));
    }
    for (final Map<int, WebSocket> room in _clientsByRoom.values) {
      for (final WebSocket ws in room.values) {
        unawaited(ws.close().catchError((Object _) {}));
      }
    }
    await _http.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    const String prefix = '/api/relay/v1/';
    if (!req.uri.path.startsWith(prefix) ||
        !WebSocketTransformer.isUpgradeRequest(req)) {
      req.response
        ..statusCode = HttpStatus.notFound
        ..close();
      return;
    }
    final String roomId = req.uri.path.substring(prefix.length);
    final String? role = req.uri.queryParameters['role'];
    if (role == 'daemon') {
      final String? hostSecret = req.headers.value(kRelayHostHeader);
      if (hostSecret == null || hostSecret.isEmpty) {
        req.response
          ..statusCode = HttpStatus.unauthorized
          ..close();
        return;
      }
      final String? existingProof = _hostProofByRoom[roomId];
      if (existingProof != null && existingProof != hostSecret) {
        req.response
          ..statusCode = HttpStatus.forbidden
          ..close();
        return;
      }
      _hostProofByRoom[roomId] = hostSecret;

      final WebSocket ws = await WebSocketTransformer.upgrade(req);
      final WebSocket? prev = _daemonByRoom[roomId];
      if (prev != null) {
        unawaited(prev.close(kRelayCloseReplaced, 'replaced'));
      }
      _daemonByRoom[roomId] = ws;
      ws.add(encodeRelayMuxFrame(RelayMuxType.daemonReady, 0));
      ws.listen(
        (Object? data) {
          if (data is String) {
            if (data == 'ping' && !dropDaemonPongs) ws.add('pong');
            return;
          }
          if (data is! List<int>) return;
          final frame = decodeRelayMuxFrame(data);
          final Map<int, WebSocket>? clients = _clientsByRoom[roomId];
          if (frame.type == RelayMuxType.clientData) {
            final WebSocket? target = clients?[frame.connId];
            if (target != null) {
              target.add(frame.payload);
            } else {
              ws.add(encodeRelayMuxFrame(RelayMuxType.clientClose, frame.connId));
            }
          } else if (frame.type == RelayMuxType.clientClose) {
            final WebSocket? target = clients?.remove(frame.connId);
            if (target != null) {
              unawaited(target.close(kRelayCloseRejected, 'closed by daemon'));
            }
          }
        },
        onDone: () {
          if (identical(_daemonByRoom[roomId], ws)) {
            _daemonByRoom.remove(roomId);
            final Map<int, WebSocket>? clients = _clientsByRoom.remove(roomId);
            if (clients != null) {
              for (final WebSocket c in clients.values) {
                unawaited(c.close(kRelayCloseDaemonOffline, 'daemon offline'));
              }
            }
          }
        },
      );
      return;
    }

    if (role == 'client') {
      final WebSocket ws = await WebSocketTransformer.upgrade(req);
      final WebSocket? daemon = _daemonByRoom[roomId];
      if (daemon == null) {
        await ws.close(kRelayCloseDaemonOffline, 'daemon offline');
        return;
      }
      final int connId = _nextConnId++;
      (_clientsByRoom[roomId] ??= <int, WebSocket>{})[connId] = ws;
      daemon.add(encodeRelayMuxFrame(RelayMuxType.clientOpen, connId));
      ws.listen(
        (Object? data) {
          if (data is String && data == 'ping') {
            ws.add('pong');
            return;
          }
          if (data is! List<int>) return;
          final WebSocket? currentDaemon = _daemonByRoom[roomId];
          if (currentDaemon == null) {
            unawaited(ws.close(kRelayCloseDaemonOffline, 'daemon offline'));
            return;
          }
          currentDaemon.add(
            encodeRelayMuxFrame(RelayMuxType.clientData, connId, data),
          );
        },
        onDone: () {
          _clientsByRoom[roomId]?.remove(connId);
          final WebSocket? currentDaemon = _daemonByRoom[roomId];
          if (currentDaemon != null) {
            currentDaemon.add(
              encodeRelayMuxFrame(RelayMuxType.clientClose, connId),
            );
          }
        },
      );
      return;
    }

    req.response
      ..statusCode = HttpStatus.badRequest
      ..close();
  }
}

/// Minimal Noise_NK JSON-RPC test client connecting over the relay.
class _RelayTestRpcClient {
  _RelayTestRpcClient._(this._socket, this.peer, this._sub);

  final WebSocket _socket;
  final RpcPeer peer;
  final StreamSubscription<Object?> _sub;

  static Future<_RelayTestRpcClient> connect(RelayAddress address) async {
    final WebSocket socket = await WebSocket.connect(
      address.clientWebSocketUri().toString(),
    );
    final NoiseNkInitiator initiator = NoiseNkInitiator(
      remoteStaticPublicKey: address.publicKey,
    );
    final Completer<NoiseTransport> handshakeDone = Completer<NoiseTransport>();
    final StreamController<Object?> incoming = StreamController<Object?>();
    NoiseTransport? transport;

    final StreamSubscription<Object?> sub = socket.listen(
      (Object? data) {
        if (data is! List<int>) return;
        if (transport == null) {
          try {
            final result = initiator.readMessage2(data);
            transport = result.transport;
            if (!handshakeDone.isCompleted) {
              handshakeDone.complete(transport);
            }
          } on Object catch (error, stackTrace) {
            if (!handshakeDone.isCompleted) {
              handshakeDone.completeError(error, stackTrace);
            }
          }
          return;
        }
        final String? text = transport!.decryptPacket(data);
        if (text != null && !incoming.isClosed) {
          incoming.add(jsonDecode(text));
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!handshakeDone.isCompleted) {
          handshakeDone.completeError(error, stackTrace);
        }
        if (!incoming.isClosed) unawaited(incoming.close());
      },
      onDone: () {
        if (!handshakeDone.isCompleted) {
          handshakeDone.completeError(
            StateError('Closed during handshake: ${socket.closeCode}'),
          );
        }
        if (!incoming.isClosed) unawaited(incoming.close());
      },
    );

    socket.add(initiator.writeMessage1());
    final NoiseTransport readyTransport = await handshakeDone.future.timeout(
      const Duration(seconds: 5),
    );
    final RpcPeer peer = RpcPeer(
      incoming: incoming.stream,
      send: (Object? message) {
        for (final Uint8List packet in readyTransport.encryptTextFrame(
          jsonEncode(message),
        )) {
          socket.add(packet);
        }
      },
    );
    return _RelayTestRpcClient._(socket, peer, sub);
  }

  Future<void> close() async {
    await _sub.cancel();
    await peer.close();
    await _socket.close();
  }
}

void main() {
  group('Anonymous Noise relay (daemon)', () {
    late Directory tempDir;
    late DaemonStore store;
    late SessionEngine engine;
    late SpeedDialServer server;
    late _FakeRelayServer relay;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('speeddial_relay_test_');
      store = DaemonStore(p.join(tempDir.path, 'speeddial.db'));
      final ProviderRegistry providers = ProviderRegistry();
      engine = SessionEngine(store: store, providers: providers);
      await engine.restore();
      relay = await _FakeRelayServer.start();
    });

    tearDown(() async {
      await server.close();
      await engine.dispose();
      store.dispose();
      await relay.close();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('multiplexes Noise_NK JSON-RPC clients and rejects bad keys', () async {
      server = await SpeedDialServer.bind(
        host: '127.0.0.1',
        port: 0,
        engine: engine,
        store: store,
        providers: ProviderRegistry(),
      );
      final NoiseKeyPair keyPair = store.getOrCreateRelayKeyPair();
      final RelayConnector connector = RelayConnector(
        server: server,
        keyPair: keyPair,
        relayUrl: relay.baseWsUri,
        reconnectBase: const Duration(milliseconds: 50),
      )..start();
      addTearDown(connector.close);
      await connector.waitUntilConnected();

      // Connect two concurrent Noise clients.
      final _RelayTestRpcClient clientA = await _RelayTestRpcClient.connect(
        connector.address,
      );
      final _RelayTestRpcClient clientB = await _RelayTestRpcClient.connect(
        connector.address,
      );
      addTearDown(clientA.close);
      addTearDown(clientB.close);

      // Both can call RPC methods concurrently.
      final Object? infoA = await clientA.peer.call('daemon.info');
      expect((infoA! as Map<String, Object?>)['protocolVersion'], 1);

      // Notifications broadcast across multiplexed Noise clients.
      final Future<RpcNotification> settingsNotif = clientB.peer.notifications
          .firstWhere((RpcNotification n) => n.method == 'daemon.settingsUpdated');
      await clientA.peer.call('daemon.updateSettings', <String, Object?>{
        'autoSleepMinutes': 45,
      });
      final RpcNotification received = await settingsNotif.timeout(
        const Duration(seconds: 5),
      );
      expect(
        (received.params['settings']! as Map<String, Object?>)['autoSleepMinutes'],
        45,
      );

      // Large payload (> 65 KiB) chunks transparently over Noise transport.
      final String hugeValue = 'v' * 90000;
      await clientA.peer.call('environment.update', <String, Object?>{
        'set': <String, String>{'HUGE_RELAY_VAR': hugeValue},
      });
      final Object? envNames = await clientB.peer.call('environment.list');
      expect(
        (envNames! as Map<String, Object?>)['names'],
        contains('HUGE_RELAY_VAR'),
      );

      // Internal MCP methods are blocked on relayed channels.
      await expectLater(
        clientA.peer.call('internal.mcpAuthenticate', <String, Object?>{
          'secret': 'x',
          'sessionId': 's',
        }),
        throwsA(isA<DaemonError>()),
      );

      // An unauthorized client knowing only roomId (wrong static public key)
      // fails Noise_NK handshake and is closed with 4403.
      final NoiseKeyPair wrongKey = NoiseKeyPair.generate();
      final WebSocket attackerWs = await WebSocket.connect(
        connector.address.clientWebSocketUri().toString(),
      );
      final NoiseNkInitiator attackerInit = NoiseNkInitiator(
        remoteStaticPublicKey: wrongKey.publicKey,
      );
      final Completer<int?> closedCode = Completer<int?>();
      attackerWs.listen(
        (_) {},
        onDone: () {
          if (!closedCode.isCompleted) closedCode.complete(attackerWs.closeCode);
        },
      );
      attackerWs.add(attackerInit.writeMessage1());
      expect(
        await closedCode.future.timeout(const Duration(seconds: 5)),
        kRelayCloseRejected,
      );

      // Healthy clients continue working undisturbed.
      final Object? infoB = await clientB.peer.call('daemon.info');
      expect((infoB! as Map<String, Object?>)['protocolVersion'], 1);
    });

    test('enforces daemon authToken inside Noise tunnel and reconnects on drop', () async {
      server = await SpeedDialServer.bind(
        host: '127.0.0.1',
        port: 0,
        engine: engine,
        store: store,
        providers: ProviderRegistry(),
        authToken: 'relay-secret-token',
      );
      final NoiseKeyPair keyPair = store.getOrCreateRelayKeyPair();
      final Completer<void> reconnected = Completer<void>();
      int connects = 0;
      final RelayConnector connector = RelayConnector(
        server: server,
        keyPair: keyPair,
        relayUrl: relay.baseWsUri,
        reconnectBase: const Duration(milliseconds: 50),
        onConnected: () {
          connects++;
          if (connects == 2 && !reconnected.isCompleted) {
            reconnected.complete();
          }
        },
      )..start();
      addTearDown(connector.close);
      await connector.waitUntilConnected();

      final _RelayTestRpcClient client = await _RelayTestRpcClient.connect(
        connector.address,
      );
      addTearDown(client.close);

      // Pre-auth requests other than daemon.info fail with -32001.
      await expectLater(
        client.peer.call('projects.list'),
        throwsA(
          isA<DaemonError>().having((DaemonError e) => e.code, 'code', -32001),
        ),
      );
      await client.peer.call('auth.authenticate', <String, Object?>{
        'token': 'relay-secret-token',
      });
      final Object? projects = await client.peer.call('projects.list');
      expect((projects! as Map<String, Object?>)['projects'], isEmpty);

      // Drop the relay connection -> connector automatically reconnects.
      await relay.dropDaemon(connector.address.roomId);
      await reconnected.future.timeout(const Duration(seconds: 5));

      final _RelayTestRpcClient client2 = await _RelayTestRpcClient.connect(
        connector.address,
      );
      addTearDown(client2.close);
      final Object? info = await client2.peer.call('daemon.info');
      expect((info! as Map<String, Object?>)['authRequired'], isTrue);
    });

    test('reconnects when keepalive pong times out on a half-dead socket', () async {
      server = SpeedDialServer(
        engine: engine,
        store: store,
        providers: ProviderRegistry(),
      );
      final NoiseKeyPair keyPair = store.getOrCreateRelayKeyPair();
      final Completer<void> disconnected = Completer<void>();
      final Completer<void> reconnected = Completer<void>();
      int connects = 0;

      final RelayConnector connector = RelayConnector(
        server: server,
        keyPair: keyPair,
        relayUrl: relay.baseWsUri,
        reconnectBase: const Duration(milliseconds: 25),
        pingInterval: const Duration(milliseconds: 60),
        pongTimeout: const Duration(milliseconds: 80),
        onConnected: () {
          connects++;
          if (connects == 2 && !reconnected.isCompleted) {
            reconnected.complete();
          }
        },
        onDisconnected: () {
          relay.dropDaemonPongs = false;
          if (!disconnected.isCompleted) disconnected.complete();
        },
      );
      addTearDown(connector.close);
      connector.start();
      await connector.waitUntilConnected().timeout(const Duration(seconds: 5));

      // Simulate a half-open socket that stops answering text pings.
      relay.dropDaemonPongs = true;
      await disconnected.future.timeout(const Duration(seconds: 3));
      await reconnected.future.timeout(const Duration(seconds: 3));
      expect(connector.isConnected, isTrue);
    });

    test('persists and rotates relay static keypair in DaemonStore', () {
      server = SpeedDialServer(
        engine: engine,
        store: store,
        providers: ProviderRegistry(),
      );
      final NoiseKeyPair first = store.getOrCreateRelayKeyPair();
      final NoiseKeyPair loaded = store.getOrCreateRelayKeyPair();
      expect(loaded.publicKey, equals(first.publicKey));
      expect(loaded.privateKey, equals(first.privateKey));

      final NoiseKeyPair rotated = store.getOrCreateRelayKeyPair(rotate: true);
      expect(rotated.publicKey, isNot(equals(first.publicKey)));
      expect(
        store.getOrCreateRelayKeyPair().publicKey,
        equals(rotated.publicKey),
      );
    });

    test('parses relay options in DaemonConfig and renders terminal QR codes', () {
      server = SpeedDialServer(
        engine: engine,
        store: store,
        providers: ProviderRegistry(),
      );
      final DaemonConfig cfg = DaemonConfig.fromJson(<String, Object?>{
        'relay': true,
        'relayUrl': 'wss://relay.example.com/api/relay/v1/',
      });
      expect(cfg.relayEnabled, isTrue);
      expect(
        cfg.resolvedRelayUrl.toString(),
        'wss://relay.example.com/api/relay/v1',
      );

      expect(
        () => DaemonConfig.fromJson(<String, Object?>{'relay': 'yes'}),
        throwsFormatException,
      );
      expect(
        () => DaemonConfig.fromJson(<String, Object?>{
          'relayUrl': 'https://not-a-ws.example.com',
        }),
        throwsFormatException,
      );

      final NoiseKeyPair kp = NoiseKeyPair.generate();
      final Uri uri = RelayAddress(publicKey: kp.publicKey).toPairingUri(
        name: 'workstation',
      );
      final String plain = renderTerminalQrCode(uri.toString(), ansi: false);
      final String ansi = renderTerminalQrCode(uri.toString(), ansi: true);
      expect(plain.split('\n').length, greaterThan(10));
      expect(plain, contains('█'));
      expect(ansi, contains('\x1b[30;47m'));
      expect(ansi, contains('\x1b[0m'));
    });
  });
}
