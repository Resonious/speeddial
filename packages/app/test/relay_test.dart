import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speeddial_app/src/api/relay_frame_channel.dart';
import 'package:speeddial_app/src/api/ws_daemon_client.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/left/left_rail.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

/// In-memory [DaemonFrameChannel] playing the daemon side of Noise_NK over the
/// relay, answering JSON-RPC calls inside the encrypted tunnel.
class _FakeNoiseRelayDaemonChannel implements CloseInfoDaemonFrameChannel {
  _FakeNoiseRelayDaemonChannel({
    required this.expectedUri,
    required this.daemonKeyPair,
    required this.onRpcMessage,
    this.supportCompression = false,
  });

  final Uri expectedUri;
  final NoiseKeyPair daemonKeyPair;
  final Map<String, Object?>? Function(Map<String, Object?> request)
  onRpcMessage;
  final bool supportCompression;
  bool autoPong = true;
  int pingsReceived = 0;
  int packetsSent = 0;
  int? _closeCode;
  String? _closeReason;

  final StreamController<Object?> _toClient = StreamController<Object?>();
  late final NoiseNkResponder _responder = NoiseNkResponder(
    localStaticKeyPair: daemonKeyPair,
  );
  NoiseTransport? _transport;
  bool _closed = false;

  Future<void> closeWith(int code, String reason) async {
    _closeCode = code;
    _closeReason = reason;
    await close();
  }

  void pushNotification(String method, Map<String, Object?> params) {
    final NoiseTransport? transport = _transport;
    if (transport == null || _closed) return;
    final String json = jsonEncode(<String, Object?>{
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
    });
    for (final Uint8List packet in transport.encryptTextFrame(json)) {
      _toClient.add(packet);
    }
  }

  @override
  Future<void> get ready => Future<void>.value();

  @override
  int? get closeCode => _closeCode;

  @override
  String? get closeReason => _closeReason;

  @override
  Stream<Object?> get stream => _toClient.stream;

  @override
  void add(Object? data) {
    if (_closed) return;
    if (data is String) {
      if (data == 'ping') {
        pingsReceived++;
        if (autoPong) _toClient.add('pong');
      }
      return;
    }
    if (data is! List<int>) return;
    final NoiseTransport? transport = _transport;
    if (transport == null) {
      try {
        final Uint8List clientCaps = _responder.readMessage1(data);
        final bool useZlib =
            supportCompression &&
            noiseCompressionSupported &&
            parseNoiseRelayCapabilities(clientCaps).zlib;
        final reply = _responder.writeMessage2(
          encodeNoiseRelayCapabilities(zlib: useZlib),
        );
        reply.transport.compressionEnabled = useZlib;
        _transport = reply.transport;
        _toClient.add(reply.message);
      } on NoiseException {
        unawaited(close());
      }
      return;
    }

    final String? frame = transport.decryptPacket(data);
    if (frame == null) return;
    final Map<String, Object?> msg =
        Map<String, Object?>.from(jsonDecode(frame) as Map);
    final Map<String, Object?>? response = onRpcMessage(msg);
    if (response != null) {
      for (final Uint8List packet in transport.encryptTextFrame(
        jsonEncode(response),
      )) {
        packetsSent++;
        _toClient.add(packet);
      }
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _toClient.close();
  }
}

void main() {
  group('App anonymous Noise relay client', () {
    test(
      'WsDaemonClient connects over speeddial+relay:// with Noise_NK, auth, '
      'notifications, and chunked payloads',
      () async {
        final NoiseKeyPair daemonKeys = NoiseKeyPair.generate();
        final RelayAddress relayAddr = RelayAddress(
          publicKey: daemonKeys.publicKey,
        );
        late _FakeNoiseRelayDaemonChannel fakeServer;
        Uri? connectedRelayUri;
        bool authed = false;

        final WsDaemonClient client = WsDaemonClient(
          url: relayAddr.toEndpointUri().toString(),
          token: 'top-secret',
          channelFactory: (Uri uri) {
            connectedRelayUri = uri;
            fakeServer = _FakeNoiseRelayDaemonChannel(
              expectedUri: relayAddr.clientWebSocketUri(),
              daemonKeyPair: daemonKeys,
              onRpcMessage: (Map<String, Object?> req) {
                final Object? id = req['id'];
                final String method = req['method']! as String;
                final Map<String, Object?> params =
                    (req['params'] as Map?)?.cast<String, Object?>() ??
                    <String, Object?>{};
                if (method == 'auth.authenticate') {
                  authed = params['token'] == 'top-secret';
                  return <String, Object?>{
                    'jsonrpc': '2.0',
                    'id': id,
                    'result': <String, Object?>{
                      'ok': authed,
                      'daemon': <String, Object?>{
                        'version': '0.1.0',
                        'protocolVersion': 1,
                        'authRequired': true,
                        'providers': <Object?>[],
                      },
                    },
                  };
                }
                if (method == 'projects.list') {
                  return <String, Object?>{
                    'jsonrpc': '2.0',
                    'id': id,
                    'result': <String, Object?>{
                      'projects': <Object?>[
                        <String, Object?>{
                          'id': 'p1',
                          'name': 'BigRepo',
                          // Large string > 65 KiB forces multi-chunk Noise.
                          'path': '/tmp/${'a' * 70000}',
                          'addedAt': '2026-01-01T00:00:00Z',
                          'lastActiveAt': '2026-01-01T00:00:00Z',
                        },
                      ],
                    },
                  };
                }
                return <String, Object?>{
                  'jsonrpc': '2.0',
                  'id': id,
                  'error': <String, Object?>{'code': -32601, 'message': 'nope'},
                };
              },
            );
            return fakeServer;
          },
        );
        addTearDown(client.dispose);

        await client.connect();
        expect(connectedRelayUri, equals(relayAddr.clientWebSocketUri()));
        expect(authed, isTrue);
        expect(client.isConnected, isTrue);

        // Large response traverses Noise chunking transparently.
        final List<Project> projects = await client.listProjects();
        expect(projects, hasLength(1));
        expect(projects.single.path.length, 70005);

        // Server notifications flow over the encrypted Noise tunnel.
        final Future<DaemonSettings> nextSettings =
            client.daemonSettingsUpdates.first;
        fakeServer.pushNotification('daemon.settingsUpdated', <String, Object?>{
          'settings': <String, Object?>{
            'autoSleepMinutes': 15,
            'mobilePushEnabled': false,
          },
        });
        final DaemonSettings updated = await nextSettings;
        expect(updated.autoSleepMinutes, 15);
        expect(updated.mobilePushEnabled, isFalse);

        // Daemon-callback OAuth gives a clear error on relay endpoints.
        await expectLater(
          client.beginMcpOAuth('srv-1'),
          throwsA(
            isA<DaemonError>().having(
              (DaemonError e) => e.message,
              'message',
              contains('anonymous relay'),
            ),
          ),
        );
      },
    );

    test(
      'NoiseRelayFrameChannel sends text pings and fails when pong times out',
      () async {
        final NoiseKeyPair daemonKeys = NoiseKeyPair.generate();
        final RelayAddress relayAddr = RelayAddress(
          publicKey: daemonKeys.publicKey,
        );
        late _FakeNoiseRelayDaemonChannel fakeServer;

        final NoiseRelayFrameChannel channel = NoiseRelayFrameChannel(
          address: relayAddr,
          pingInterval: const Duration(milliseconds: 40),
          pongTimeout: const Duration(milliseconds: 60),
          rawChannelFactory: (Uri uri) {
            fakeServer = _FakeNoiseRelayDaemonChannel(
              expectedUri: relayAddr.clientWebSocketUri(),
              daemonKeyPair: daemonKeys,
              onRpcMessage: (_) => null,
            );
            return fakeServer;
          },
        );
        addTearDown(channel.close);
        await channel.ready;

        final Completer<Object> errorSeen = Completer<Object>();
        final StreamSubscription<Object?> sub = channel.stream.listen(
          (_) {},
          onError: (Object error) {
            if (!errorSeen.isCompleted) errorSeen.complete(error);
          },
        );
        addTearDown(sub.cancel);

        // Wait long enough for at least one ping/pong exchange to succeed.
        await Future<void>.delayed(const Duration(milliseconds: 110));
        expect(fakeServer.pingsReceived, greaterThanOrEqualTo(1));
        expect(errorSeen.isCompleted, isFalse);

        // Stop answering pongs -> watchdog fires with keepalive timeout.
        fakeServer.autoPong = false;
        final Object error = await errorSeen.future.timeout(
          const Duration(seconds: 2),
        );
        expect(
          error,
          isA<DaemonConnectionError>().having(
            (DaemonConnectionError e) => e.message,
            'message',
            contains('keepalive timed out'),
          ),
        );
      },
    );

    test(
      'NoiseRelayFrameChannel surfaces relay close code instead of peer closed',
      () async {
        final NoiseKeyPair daemonKeys = NoiseKeyPair.generate();
        final RelayAddress relayAddr = RelayAddress(
          publicKey: daemonKeys.publicKey,
        );
        late _FakeNoiseRelayDaemonChannel fakeServer;

        final WsDaemonClient client = WsDaemonClient(
          url: relayAddr.toEndpointUri().toString(),
          pingInterval: null,
          channelFactory: (Uri uri) {
            fakeServer = _FakeNoiseRelayDaemonChannel(
              expectedUri: relayAddr.clientWebSocketUri(),
              daemonKeyPair: daemonKeys,
              onRpcMessage: (_) => null, // Hold RPC open until drop.
            );
            return fakeServer;
          },
        );
        addTearDown(client.dispose);

        expect(client.livenessProbeTimeout, const Duration(seconds: 8));
        await client.connect();

        final Future<List<Project>> pending = client.listProjects();
        await fakeServer.closeWith(
          kRelayCloseDaemonOffline,
          'daemon disconnected',
        );

        await expectLater(
          pending,
          throwsA(
            isA<DaemonConnectionError>().having(
              (DaemonConnectionError e) => e.message,
              'message',
              allOf(contains('daemon disconnected'), contains('4404')),
            ),
          ),
        );
      },
    );

    test('ConnectionsStore normalizes relay IDs and pairing URIs', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final NoiseKeyPair kp = NoiseKeyPair.generate();
      final RelayAddress addr = RelayAddress(publicKey: kp.publicKey);
      final ConnectionsStore store = ConnectionsStore();

      expect(
        ConnectionsStore.normalizeEndpointUrl(addr.copyableId),
        addr.toEndpointUri().toString(),
      );
      expect(
        ConnectionsStore.normalizeEndpointUrl(
          addr.toPairingUri(name: 'Box', token: 'tok').toString(),
        ),
        addr.toEndpointUri().toString(),
      );
      expect(
        ConnectionsStore.normalizeEndpointUrl('localhost:7331'),
        'ws://localhost:7331/ws',
      );

      await store.addEndpoint(
        name: 'Home Box',
        url: addr.copyableId,
        token: '',
      );
      expect(store.endpoints, hasLength(1));
      expect(store.endpoints.single.isRelay, isTrue);
      expect(store.endpoints.single.displayAddress, addr.displayLabel);
    });

    test(
      'NoiseRelayFrameChannel negotiates zlib compression with modern daemons',
      () async {
        final NoiseKeyPair daemonKeys = NoiseKeyPair.generate();
        final RelayAddress relayAddr = RelayAddress(
          publicKey: daemonKeys.publicKey,
        );
        late _FakeNoiseRelayDaemonChannel fakeServer;

        final WsDaemonClient client = WsDaemonClient(
          url: relayAddr.toEndpointUri().toString(),
          pingInterval: null,
          channelFactory: (Uri uri) {
            fakeServer = _FakeNoiseRelayDaemonChannel(
              expectedUri: relayAddr.clientWebSocketUri(),
              daemonKeyPair: daemonKeys,
              supportCompression: true,
              onRpcMessage: (Map<String, Object?> req) => <String, Object?>{
                'jsonrpc': '2.0',
                'id': req['id'],
                'result': <String, Object?>{
                  'projects': <Object?>[
                    <String, Object?>{
                      'id': 'p1',
                      'name': 'BigRepo',
                      'path': '/tmp/${'a' * 140000}',
                      'addedAt': '2026-01-01T00:00:00Z',
                      'lastActiveAt': '2026-01-01T00:00:00Z',
                    },
                  ],
                },
              },
            );
            return fakeServer;
          },
        );
        addTearDown(client.dispose);

        await client.connect();
        final List<Project> projects = await client.listProjects();
        expect(projects, hasLength(1));
        expect(projects.single.path.length, 140005);
        // 140 KB compressible response fits into 1 compressed Noise packet.
        expect(fakeServer.packetsSent, 1);
      },
    );
  });

  group('Add daemon relay UI', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });

    testWidgets('auto-detects pasted pairing URI and adds relay daemon', (
      WidgetTester tester,
    ) async {
      final NoiseKeyPair kp = NoiseKeyPair.generate();
      final RelayAddress addr = RelayAddress(publicKey: kp.publicKey);
      final Uri pairingUri = addr.toPairingUri(
        name: 'Studio Linux',
        token: 'tok123',
      );
      final AppData data = AppData(
        clientFor: (_) => throw UnimplementedError(),
      );
      addTearDown(data.dispose);

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: const Scaffold(body: LeftRail()),
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('add-daemon')));
      await tester.pumpAndSettle();

      // Paste a speeddial://relay?... URI into the address field -> switches
      // to Relay mode and populates Name and Token automatically.
      await tester.enterText(
        find.byKey(const Key('add-daemon-url')),
        pairingUri.toString(),
      );
      await tester.pump();

      expect(find.text('Studio Linux'), findsOneWidget);
      expect(find.textContaining('Noise protocol'), findsOneWidget);

      await tester.tap(find.byKey(const Key('add-daemon-submit')));
      await tester.pumpAndSettle();

      expect(data.connections.endpoints, hasLength(1));
      final DaemonEndpoint saved = data.connections.endpoints.single;
      expect(saved.name, 'Studio Linux');
      expect(saved.token, 'tok123');
      expect(saved.isRelay, isTrue);
      expect(saved.url, addr.toEndpointUri().toString());
      expect(find.text(addr.displayLabel), findsOneWidget);
    });

    testWidgets('validates invalid relay IDs and prefills QR deep links', (
      WidgetTester tester,
    ) async {
      final NoiseKeyPair kp = NoiseKeyPair.generate();
      final RelayAddress addr = RelayAddress(publicKey: kp.publicKey);
      final ConnectionsStore connections = ConnectionsStore();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          home: Builder(
            builder: (BuildContext context) => Scaffold(
              body: Column(
                children: <Widget>[
                  ElevatedButton(
                    key: const Key('open-empty'),
                    onPressed: () => showDaemonDialog(
                      context,
                      connections: connections,
                    ),
                    child: const Text('Open'),
                  ),
                  ElevatedButton(
                    key: const Key('open-qr'),
                    onPressed: () => showDaemonDialog(
                      context,
                      connections: connections,
                      initialRelay: RelayPairingLink(
                        address: addr,
                        name: 'Scanned Host',
                      ),
                    ),
                    child: const Text('Open QR'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      // Invalid Relay ID triggers form validation error.
      await tester.tap(find.byKey(const Key('open-empty')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Relay'));
      await tester.pump();
      await tester.enterText(
        find.byKey(const Key('add-daemon-url')),
        'not-a-valid-relay-id',
      );
      await tester.tap(find.byKey(const Key('add-daemon-submit')));
      await tester.pump();
      expect(find.textContaining('Enter a valid sd1_'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      // Prefilled QR deep link opens directly in Relay mode with details filled.
      await tester.tap(find.byKey(const Key('open-qr')));
      await tester.pumpAndSettle();
      expect(find.text('Scanned Host'), findsOneWidget);
      expect(find.text(addr.copyableId), findsOneWidget);

      await tester.tap(find.byKey(const Key('add-daemon-submit')));
      await tester.pumpAndSettle();
      expect(connections.endpoints, hasLength(1));
      expect(connections.endpoints.single.name, 'Scanned Host');
      expect(connections.endpoints.single.url, addr.toEndpointUri().toString());
    });
  });
}
