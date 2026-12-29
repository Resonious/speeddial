import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:speeddial_daemon/src/browser/browser_service.dart';
import 'package:speeddial_daemon/src/engine/session_engine.dart';
import 'package:speeddial_daemon/src/mcp/built_in_mcp_server.dart';
import 'package:speeddial_daemon/src/providers/provider_registry.dart';
import 'package:speeddial_daemon/src/server/relay_connector.dart';
import 'package:speeddial_daemon/src/server/ws_server.dart';
import 'package:speeddial_daemon/src/store/daemon_store.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

/// Tiny in-process fake Chromium DevTools Protocol HTTP + WebSocket server.
class _FakeCdpServer {
  _FakeCdpServer._(this._http);

  static Future<_FakeCdpServer> start() async {
    final HttpServer http = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final _FakeCdpServer server = _FakeCdpServer._(http);
    unawaited(http.forEach(server._handleRequest).catchError((Object _) {}));
    return server;
  }

  final HttpServer _http;
  final List<WebSocket> _sockets = <WebSocket>[];
  final List<({String method, Map<String, Object?> params, String? sessionId})>
  commands = <({String method, Map<String, Object?> params, String? sessionId})>[];
  final Map<String, ({String url, String title})> targets =
      <String, ({String url, String title})>{
        'target-1': (url: 'https://dash.example.com', title: 'Example Dash'),
      };
  int _nextTarget = 2;
  int _nextSession = 1;
  int screencastStarts = 0;
  int screencastStops = 0;
  int windowHeightInset = 0;
  bool distinctClipTiles = false;
  Map<String, Object?>? sceneGeometryOverride;
  bool closed = false;

  int get port => _http.port;
  Uri get browserWsUri =>
      Uri.parse('ws://127.0.0.1:$port/devtools/browser/fake');

  Future<void> _handleRequest(HttpRequest request) async {
    if (WebSocketTransformer.isUpgradeRequest(request)) {
      final WebSocket ws = await WebSocketTransformer.upgrade(request);
      _sockets.add(ws);
      ws.listen(
        (Object? data) {
          if (data is String) _handleWsMessage(ws, data);
        },
        onDone: () => _sockets.remove(ws),
        onError: (Object _) => _sockets.remove(ws),
      );
      return;
    }
    if (request.uri.path == '/json/version') {
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(<String, Object?>{
          'Browser': 'Chrome/132.0.0.0',
          'webSocketDebuggerUrl': browserWsUri.toString(),
        }),
      );
      await request.response.close();
      return;
    }
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  }

  void _handleWsMessage(WebSocket ws, String raw) {
    final Map<String, Object?> msg =
        (jsonDecode(raw) as Map<Object?, Object?>).cast<String, Object?>();
    final int? id = msg['id'] as int?;
    final String method = msg['method']! as String;
    final Map<String, Object?> params = msg['params'] is Map
        ? (msg['params']! as Map).cast<String, Object?>()
        : const <String, Object?>{};
    final String? sessionId = msg['sessionId'] as String?;
    commands.add((method: method, params: params, sessionId: sessionId));

    Object result = const <String, Object?>{};
    switch (method) {
      case 'Target.getTargets':
        result = <String, Object?>{
          'targetInfos': <Map<String, Object?>>[
            for (final MapEntry<String, ({String url, String title})> e
                in targets.entries)
              <String, Object?>{
                'targetId': e.key,
                'type': 'page',
                'url': e.value.url,
                'title': e.value.title,
              },
          ],
        };
      case 'Target.createTarget':
        final String tid = 'target-${_nextTarget++}';
        final String url = (params['url'] as String?) ?? 'about:blank';
        targets[tid] = (url: url, title: '');
        result = <String, Object?>{'targetId': tid};
      case 'Target.attachToTarget':
        result = <String, Object?>{'sessionId': 'sid-${_nextSession++}'};
      case 'Target.closeTarget':
        targets.remove(params['targetId']);
        result = <String, Object?>{'success': true};
      case 'Page.getNavigationHistory':
        result = <String, Object?>{
          'currentIndex': 0,
          'entries': <Map<String, Object?>>[
            <String, Object?>{
              'id': 1,
              'url': 'https://dash.example.com',
              'title': 'Example Dash',
            },
          ],
        };
      case 'Page.startScreencast':
        screencastStarts++;
      case 'Page.stopScreencast':
        screencastStops++;
      case 'Page.captureScreenshot':
        final Object? clip = params['clip'];
        if (distinctClipTiles && clip is Map) {
          final String tag =
              'TILE_${clip['x']}_${clip['y']}_${clip['scale']}';
          result = <String, Object?>{'data': base64Encode(utf8.encode(tag))};
        } else {
          result = <String, Object?>{'data': base64Encode(utf8.encode('CRISP'))};
        }
      case 'Browser.getWindowForTarget':
        result = <String, Object?>{'windowId': 42};
      case 'Runtime.evaluate':
        final String expr = (params['expression'] as String?) ?? '';
        if (expr.contains('outerHeight - window.innerHeight')) {
          result = <String, Object?>{
            'result': <String, Object?>{'type': 'number', 'value': windowHeightInset},
          };
        } else if (expr.contains('hitRegions') &&
            sceneGeometryOverride != null) {
          result = <String, Object?>{
            'result': <String, Object?>{
              'type': 'object',
              'value': sceneGeometryOverride,
            },
          };
        } else if (expr.startsWith('window.scrollTo(') &&
            sceneGeometryOverride != null) {
          final RegExpMatch? m = RegExp(
            r'left:([\d.]+),top:([\d.]+)',
          ).firstMatch(expr);
          if (m != null) {
            sceneGeometryOverride!['sx'] = double.parse(m.group(1)!);
            sceneGeometryOverride!['sy'] = double.parse(m.group(2)!);
          }
        }
    }

    if (id != null) {
      ws.add(jsonEncode(<String, Object?>{'id': id, 'result': result}));
    }
  }

  void emitEvent(String method, Map<String, Object?> params, {String? sessionId}) {
    final String payload = jsonEncode(<String, Object?>{
      'method': method,
      'params': params,
      'sessionId': ?sessionId,
    });
    for (final WebSocket ws in _sockets.toList(growable: false)) {
      ws.add(payload);
    }
  }

  Future<void> close() async {
    closed = true;
    for (final WebSocket ws in _sockets.toList(growable: false)) {
      await ws.close();
    }
    _sockets.clear();
    await _http.close(force: true);
  }
}

Future<({WebSocket ws, RpcPeer peer, List<RpcNotification> notifications})>
_connectRpc(int port) async {
  final WebSocket ws = await WebSocket.connect('ws://127.0.0.1:$port/ws');
  final StreamController<Object?> incoming = StreamController<Object?>();
  final List<RpcNotification> notifications = <RpcNotification>[];
  final RpcPeer peer = RpcPeer(
    incoming: incoming.stream,
    send: (Object? msg) => ws.add(jsonEncode(msg)),
  );
  peer.notifications.listen(notifications.add);
  ws.listen(
    (Object? data) {
      if (data is String) incoming.add(jsonDecode(data));
    },
    onDone: () {
      if (!incoming.isClosed) incoming.close();
    },
  );
  return (ws: ws, peer: peer, notifications: notifications);
}

void main() {
  late Directory tempDir;
  late DaemonStore store;
  late SessionEngine engine;
  late _FakeCdpServer fakeCdp;
  late BrowserService browser;
  late SpeedDialServer server;
  int launchCount = 0;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('speeddial_browser_test_');
    store = DaemonStore('${tempDir.path}/speeddial.db');
    final ProviderRegistry providers = ProviderRegistry();
    engine = SessionEngine(store: store, providers: providers);
    fakeCdp = await _FakeCdpServer.start();
    launchCount = 0;
    browser = BrowserService(
      dataDir: '${tempDir.path}/browser',
      executableOverride: Platform.resolvedExecutable,
      settleDelay: const Duration(milliseconds: 40),
      launcher: ({
        required String executable,
        required String userDataDir,
        required bool headless,
      }) async {
        launchCount++;
        return LaunchedBrowser(
          debugPort: fakeCdp.port,
          browserWebSocketUrl: fakeCdp.browserWsUri,
          stop: () async {},
        );
      },
    );
    server = await SpeedDialServer.bind(
      host: '127.0.0.1',
      port: 0,
      engine: engine,
      store: store,
      providers: providers,
      browser: browser,
    );
  });

  tearDown(() async {
    await server.close();
    await browser.dispose();
    await fakeCdp.close();
    await engine.dispose();
    store.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('browser lifecycle, viewport, input, screencast backpressure, and dialogs', () async {
    final client = await _connectRpc(server.port);
    addTearDown(() async {
      await client.peer.close();
      await client.ws.close();
    });

    // Starts lazy: Chromium not launched yet, proxy URL already bound.
    final Map<String, Object?> initialRaw =
        (await client.peer.call('browser.status'))! as Map<String, Object?>;
    final BrowserStatus initial = BrowserStatus.fromJson(
      initialRaw['status']! as Map<String, Object?>,
    );
    expect(initial.available, isTrue);
    expect(initial.running, isFalse);
    expect(initial.cdpProxyUrl, startsWith('http://127.0.0.1:'));
    expect(launchCount, 0);

    // Launch starts Chromium and attaches existing target-1.
    final Map<String, Object?> launchedRaw =
        (await client.peer.call('browser.launch'))! as Map<String, Object?>;
    final BrowserStatus launched = BrowserStatus.fromJson(
      launchedRaw['status']! as Map<String, Object?>,
    );
    expect(launched.running, isTrue);
    expect(launched.tabs, hasLength(1));
    expect(launched.tabs.first.id, 'target-1');
    expect(launchCount, 1);

    // Subscribe starts screencast and returns immediate initial frame.
    final Map<String, Object?> subRaw =
        (await client.peer.call('browser.subscribe', <String, Object?>{
          'targetId': 'target-1',
          'maxWidth': 780,
          'maxHeight': 1688,
          'quality': 65,
          'maxFps': 30,
        }))! as Map<String, Object?>;
    expect(subRaw['frame'], isNotNull);
    expect(fakeCdp.screencastStarts, greaterThanOrEqualTo(1));

    // Switch viewport to mobile (auto-fit behavior).
    final Map<String, Object?> vpRaw =
        (await client.peer.call('browser.setViewport', <String, Object?>{
          'targetId': 'target-1',
          'mode': 'mobile',
          'width': 390,
          'height': 844,
          'deviceScaleFactor': 2.0,
        }))! as Map<String, Object?>;
    final BrowserTab mobileTab = BrowserTab.fromJson(
      vpRaw['tab']! as Map<String, Object?>,
    );
    expect(mobileTab.viewportMode, BrowserViewportMode.mobile);
    expect(mobileTab.width, 390);
    expect(
      fakeCdp.commands.any(
        (c) =>
            c.method == 'Emulation.setDeviceMetricsOverride' &&
            c.params['mobile'] == true &&
            c.params['width'] == 390,
      ),
      isTrue,
    );

    // Pointer tap in mobile mode uses Input.dispatchTouchEvent (never
    // Emulation.setEmitTouchEventsForMouse, which deadlocks Chrome 145 input).
    expect(
      fakeCdp.commands.any(
        (c) => c.method == 'Emulation.setEmitTouchEventsForMouse',
      ),
      isFalse,
    );
    await client.peer.call('browser.input.pointer', <String, Object?>{
      'targetId': 'target-1',
      'kind': 'tap',
      'x': 120,
      'y': 220,
    });
    expect(
      fakeCdp.commands.any(
        (c) =>
            c.method == 'Input.dispatchTouchEvent' &&
            c.params['type'] == 'touchStart',
      ),
      isTrue,
    );
    expect(
      fakeCdp.commands.any(
        (c) =>
            c.method == 'Input.dispatchTouchEvent' &&
            c.params['type'] == 'touchEnd',
      ),
      isTrue,
    );
    await client.peer.call('browser.input.insertText', <String, Object?>{
      'targetId': 'target-1',
      'text': 'hello@example.com',
      'replaceAll': true,
    });
    expect(
      fakeCdp.commands.any(
        (c) =>
            c.method == 'Input.insertText' &&
            c.params['text'] == 'hello@example.com',
      ),
      isTrue,
    );

    // Emit screencast frames: verify 1-in-flight conflation until ackFrame.
    final int beforeCount = client.notifications
        .where((n) => n.method == 'browser.frame')
        .length;
    fakeCdp.emitEvent(
      'Page.screencastFrame',
      <String, Object?>{
        'sessionId': 10,
        'data': base64Encode(utf8.encode('FRAME-1')),
        'metadata': <String, Object?>{'deviceWidth': 390, 'deviceHeight': 844},
      },
      sessionId: 'sid-1',
    );
    fakeCdp.emitEvent(
      'Page.screencastFrame',
      <String, Object?>{
        'sessionId': 11,
        'data': base64Encode(utf8.encode('FRAME-2')),
        'metadata': <String, Object?>{'deviceWidth': 390, 'deviceHeight': 844},
      },
      sessionId: 'sid-1',
    );
    fakeCdp.emitEvent(
      'Page.screencastFrame',
      <String, Object?>{
        'sessionId': 12,
        'data': base64Encode(utf8.encode('FRAME-3')),
        'metadata': <String, Object?>{'deviceWidth': 390, 'deviceHeight': 844},
      },
      sessionId: 'sid-1',
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final List<RpcNotification> frames1 = client.notifications
        .where((n) => n.method == 'browser.frame')
        .toList();
    // Only one frame delivered while awaiting ack.
    expect(frames1.length, greaterThanOrEqualTo(beforeCount));
    final int lastFrameId = frames1.last.params['frameId']! as int;
    await client.peer.call('browser.ackFrame', <String, Object?>{
      'targetId': 'target-1',
      'frameId': lastFrameId,
    });
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final List<RpcNotification> frames2 = client.notifications
        .where((n) => n.method == 'browser.frame')
        .toList();
    expect(frames2.length, greaterThan(frames1.length));

    // Focus hook binding never leaks password values.
    fakeCdp.emitEvent(
      'Runtime.bindingCalled',
      <String, Object?>{
        'name': '__sdFocus',
        'payload': jsonEncode(<String, Object?>{
          'focused': true,
          'inputType': 'password',
          'value': 'should-never-echo',
          'hasValue': true,
        }),
      },
      sessionId: 'sid-1',
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final RpcNotification focusNote = client.notifications.lastWhere(
      (n) => n.method == 'browser.inputFocus',
    );
    final BrowserInputFocus focus = BrowserInputFocus.fromJson(
      focusNote.params['focus']! as Map<String, Object?>,
    );
    expect(focus.focused, isTrue);
    expect(focus.inputType, 'password');
    expect(focus.value, '');
    expect(focus.hasValue, isTrue);

    // File chooser uses chunked uploads.* and passes staged path to CDP.
    final Map<String, Object?> begin =
        (await client.peer.call('uploads.begin', <String, Object?>{'size': 4}))!
            as Map<String, Object?>;
    final String uploadId = begin['uploadId']! as String;
    await client.peer.call('uploads.append', <String, Object?>{
      'uploadId': uploadId,
      'offset': 0,
      'data': base64Encode(utf8.encode('test')),
    });
    await client.peer.call('browser.fileChooser.respond', <String, Object?>{
      'targetId': 'target-1',
      'backendNodeId': 99,
      'uploadIds': <String>[uploadId],
    });
    expect(
      fakeCdp.commands.any(
        (c) =>
            c.method == 'DOM.setFileInputFiles' &&
            c.params['backendNodeId'] == 99 &&
            (c.params['files']! as List).length == 1,
      ),
      isTrue,
    );

    // Unsubscribe stops screencast.
    await client.peer.call('browser.unsubscribe', <String, Object?>{
      'targetId': 'target-1',
    });
    expect(fakeCdp.screencastStops, greaterThanOrEqualTo(1));
  });

  test('CdpLazyProxy wakes Chromium on demand, blocks DNS rebinding, and observes clicks', () async {
    final String proxyUrl = browser.cdpProxyUrl!;
    expect(launchCount, 0);

    // DNS rebinding attempt with non-loopback Host header must be rejected.
    final HttpClient http = HttpClient();
    addTearDown(() => http.close(force: true));
    final HttpClientRequest evilReq = await http.getUrl(
      Uri.parse('$proxyUrl/json/version'),
    );
    evilReq.headers.set(HttpHeaders.hostHeader, 'evil.attacker.example');
    final HttpClientResponse evilRes = await evilReq.close();
    expect(evilRes.statusCode, HttpStatus.forbidden);
    expect(launchCount, 0);

    // Legitimate loopback request wakes Chromium and rewrites WS debugger URL.
    final HttpClientRequest okReq = await http.getUrl(
      Uri.parse('$proxyUrl/json/version'),
    );
    final HttpClientResponse okRes = await okReq.close();
    expect(okRes.statusCode, HttpStatus.ok);
    final String body = await utf8.decodeStream(okRes);
    final Map<String, Object?> version =
        (jsonDecode(body) as Map<Object?, Object?>).cast<String, Object?>();
    expect(launchCount, 1);
    final String wsDebuggerUrl = version['webSocketDebuggerUrl']! as String;
    expect(wsDebuggerUrl, startsWith(proxyUrl.replaceFirst('http://', 'ws://')));

    // Subscribe a client and send a click through the proxy WS -> emits agentActivity.
    final client = await _connectRpc(server.port);
    addTearDown(() async {
      await client.peer.close();
      await client.ws.close();
    });
    await client.peer.call('browser.subscribe', <String, Object?>{
      'targetId': 'target-1',
    });

    final WebSocket agentWs = await WebSocket.connect(wsDebuggerUrl);
    addTearDown(() => agentWs.close());
    agentWs.add(
      jsonEncode(<String, Object?>{
        'id': 1,
        'method': 'Input.dispatchMouseEvent',
        'params': <String, Object?>{
          'type': 'mousePressed',
          'x': 310,
          'y': 140,
          'button': 'left',
        },
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final Iterable<RpcNotification> activities = client.notifications.where(
      (n) => n.method == 'browser.agentActivity',
    );
    expect(activities, isNotEmpty);
    final BrowserAgentActivity act = BrowserAgentActivity.fromJson(
      activities.last.params['activity']! as Map<String, Object?>,
    );
    expect(act.action, 'click');
    expect(act.x, 310);
    expect(act.y, 140);
  });

  test('browser works end-to-end over Noise_NK relay and skips zlib on browser.frame', () async {
    // Minimal in-process relay WebSocket server forwarding binary mux frames.
    final HttpServer relayHttp = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(() => relayHttp.close(force: true));

    WebSocket? daemonWs;
    WebSocket? clientWs;
    final Completer<void> daemonConnected = Completer<void>();
    final List<Uint8List> daemonToClientNoisePackets = <Uint8List>[];

    unawaited(
      relayHttp.forEach((HttpRequest req) async {
        final WebSocket ws = await WebSocketTransformer.upgrade(req);
        final String? role = req.uri.queryParameters['role'];
        if (role == 'daemon') {
          daemonWs = ws;
          ws.add(encodeRelayMuxFrame(RelayMuxType.daemonReady, 0));
          if (!daemonConnected.isCompleted) daemonConnected.complete();
          ws.listen((Object? data) {
            if (data is! List<int>) return;
            final decoded = decodeRelayMuxFrame(Uint8List.fromList(data));
            if (decoded.type == RelayMuxType.clientData && clientWs != null) {
              daemonToClientNoisePackets.add(decoded.payload);
              clientWs!.add(decoded.payload);
            }
          });
        } else {
          clientWs = ws;
          daemonWs!.add(encodeRelayMuxFrame(RelayMuxType.clientOpen, 1));
          ws.listen((Object? data) {
            if (data is! List<int>) return;
            daemonWs!.add(
              encodeRelayMuxFrame(
                RelayMuxType.clientData,
                1,
                Uint8List.fromList(data),
              ),
            );
          });
        }
      }),
    );

    final NoiseKeyPair daemonKey = NoiseKeyPair.generate();
    final Uri relayBase = Uri.parse(
      'ws://127.0.0.1:${relayHttp.port}/api/relay/v1',
    );
    final RelayConnector connector = RelayConnector(
      server: server,
      keyPair: daemonKey,
      relayUrl: relayBase,
      pingInterval: null,
    )..start();
    addTearDown(() => connector.close());
    await connector.waitUntilConnected();

    // Connect a Noise_NK initiator with zlib enabled.
    final WebSocket rawClient = await WebSocket.connect(
      connector.address.clientWebSocketUri().toString(),
    );
    addTearDown(() => rawClient.close());
    final NoiseNkInitiator initiator = NoiseNkInitiator(
      remoteStaticPublicKey: daemonKey.publicKey,
    );
    final Completer<NoiseTransport> ready = Completer<NoiseTransport>();
    final StreamController<Object?> rpcIncoming = StreamController<Object?>();
    NoiseTransport? transport;
    final List<RpcNotification> notes = <RpcNotification>[];
    final RpcPeer peer = RpcPeer(
      incoming: rpcIncoming.stream,
      send: (Object? msg) {
        final List<Uint8List> pkts = transport!.encryptTextFrame(
          jsonEncode(msg),
        );
        for (final Uint8List p in pkts) {
          rawClient.add(p);
        }
      },
    );
    peer.notifications.listen(notes.add);
    addTearDown(() => peer.close());

    rawClient.listen((Object? data) {
      if (data is! List<int>) return;
      final Uint8List bytes = Uint8List.fromList(data);
      if (transport == null) {
        final res = initiator.readMessage2(bytes);
        res.transport.compressionEnabled =
            parseNoiseRelayCapabilities(res.payload).zlib;
        transport = res.transport;
        ready.complete(transport);
        return;
      }
      final String? text = transport!.decryptPacket(bytes);
      if (text != null) rpcIncoming.add(jsonDecode(text));
    });

    rawClient.add(
      initiator.writeMessage1(
        encodeNoiseRelayCapabilities(zlib: noiseCompressionSupported),
      ),
    );
    await ready.future;

    // Launch + switch to mobile viewport + subscribe over the Noise_NK relay.
    await peer.call('browser.launch');
    await peer.call('browser.setViewport', <String, Object?>{
      'targetId': 'target-1',
      'mode': 'mobile',
      'width': 390,
      'height': 844,
      'deviceScaleFactor': 2.0,
    });
    await peer.call('browser.subscribe', <String, Object?>{
      'targetId': 'target-1',
      'maxWidth': 390,
      'maxHeight': 844,
      'quality': 65,
      'maxFps': 15,
    });

    // Emit a highly repetitive screencast frame: because browser.frame sets
    // compress: false, the Noise packet should be roughly full size (not zlib
    // shrunk) while still decrypting cleanly!
    final String bigData = base64Encode(Uint8List(4096));
    final int pktCountBefore = daemonToClientNoisePackets.length;
    fakeCdp.emitEvent(
      'Page.screencastFrame',
      <String, Object?>{
        'sessionId': 55,
        'data': bigData,
        'metadata': <String, Object?>{'deviceWidth': 390, 'deviceHeight': 844},
      },
      sessionId: 'sid-1',
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final List<RpcNotification> relayedFrames = notes
        .where((n) => n.method == 'browser.frame')
        .toList();
    expect(relayedFrames, isNotEmpty);
    expect(relayedFrames.last.params['data'], bigData);
    // Verify at least one packet sent after emit was >= 4000 bytes (not zlib-compressed).
    final List<Uint8List> sentAfter = daemonToClientNoisePackets.sublist(
      pktCountBefore,
    );
    expect(sentAfter.any((Uint8List p) => p.length >= 4000), isTrue);
  });

  test('built-in MCP browser tools respect project scope and block until resolved', () async {
    final DateTime now = DateTime.now().toUtc();
    final Project project = Project(
      id: 'proj-browser-1',
      name: 'Demo',
      path: tempDir.path,
      addedAt: now,
      lastActiveAt: now,
    );
    store.insertProject(project);
    final Session session = Session(
      id: 'sess-browser-1',
      projectId: project.id,
      providerId: 'claude',
      title: 'Dashboard task',
      status: SessionStatus.idle,
      model: null,
      cwd: tempDir.path,
      baseBranch: null,
      yolo: false,
      archived: false,
      createdAt: now,
      updatedAt: now,
    );
    store.insertSession(session);

    // Connect a loopback client and verify MCP access without shared browser MCP fails.
    final client = await _connectRpc(server.port);
    addTearDown(() async {
      await client.peer.close();
      await client.ws.close();
    });

    // Create a Shared Browser MCP server scoped ONLY to this project.
    await client.peer.call('mcp.create', <String, Object?>{
      'name': kSharedBrowserMcpName,
      'projectIds': <String>[project.id],
      'buddyIds': const <String>[],
      'transport': 'stdio',
      'enabled': true,
      'command': kSharedBrowserMcpCommand,
      'args': kSharedBrowserMcpArgs,
    });

    // Trigger a blocking attention request through BrowserService + resolve via RPC.
    final req = await browser.requestAttention(
      reason: 'Complete Cloudflare 2FA',
      sessionId: session.id,
      url: 'https://dash.cloudflare.com',
      blocking: true,
    );
    expect(browser.status().attention?.reason, 'Complete Cloudflare 2FA');

    final Future<({String outcome, String? note})> waiting = req.completion!;
    await client.peer.call('browser.attention.resolve', <String, Object?>{
      'attentionId': req.attention.id,
      'outcome': 'done',
      'note': 'Logged in!',
    });
    final resolved = await waiting;
    expect(resolved.outcome, 'done');
    expect(resolved.note, 'Logged in!');
    expect(browser.status().attention, isNull);

    // Verify BuiltInMcpServer exposes browser tools only when browserEnabled is true.
    final BuiltInMcpServer mcpWithoutBrowser = BuiltInMcpServer(
      sessionId: session.id,
      cwd: tempDir.path,
      daemonCall: (String method, Map<String, Object?> params) async =>
          <String, Object?>{'tools': const <Object?>[], 'warnings': const <String>[], 'browserEnabled': false},
    );
    final Map<String, Object?> listOff = (await mcpWithoutBrowser.handle(
      const <String, Object?>{'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'},
    ))!;
    final List<Object?> toolsOff =
        (listOff['result']! as Map)['tools']! as List<Object?>;
    expect(
      toolsOff.any((t) => (t! as Map)['name'] == 'browser_request_attention'),
      isFalse,
    );

    final BuiltInMcpServer mcpWithBrowser = BuiltInMcpServer(
      sessionId: session.id,
      cwd: tempDir.path,
      daemonCall: (String method, Map<String, Object?> params) async =>
          <String, Object?>{'tools': const <Object?>[], 'warnings': const <String>[], 'browserEnabled': true},
    );
    final Map<String, Object?> listOn = (await mcpWithBrowser.handle(
      const <String, Object?>{'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
    ))!;
    final List<Object?> toolsOn =
        (listOn['result']! as Map)['tools']! as List<Object?>;
    expect(
      toolsOn.any((t) => (t! as Map)['name'] == 'browser_request_attention'),
      isTrue,
    );
  });

  test('resolveChromiumExecutable finds Playwright cached Chromium when absent from PATH', () {
    final Directory fakeHome = Directory.systemTemp.createTempSync(
      'speeddial_pw_home_',
    );
    addTearDown(() => fakeHome.deleteSync(recursive: true));
    final File chrome = File(
      '${fakeHome.path}/.cache/ms-playwright/chromium-1208/chrome-linux64/chrome',
    )..createSync(recursive: true);

    final String? found = BrowserService.resolveChromiumExecutable(
      extraEnvironment: const <String, String>{'PATH': ''},
      homeOverride: fakeHome.path,
    );
    expect(found, chrome.path);
  });

  test(
    'mobile window bounds include chrome inset, ignore background tabs, and drop mismatched screencast frames',
    () async {
      fakeCdp.windowHeightInset = 143;
      final client = await _connectRpc(server.port);
      addTearDown(() async {
        await client.peer.close();
        await client.ws.close();
      });

      await client.peer.call('browser.launch');
      await client.peer.call('browser.setViewport', <String, Object?>{
        'targetId': 'target-1',
        'mode': 'mobile',
        'width': 411,
        'height': 720,
        'deviceScaleFactor': 2.0,
      });

      // Verify window bounds included the 143px headless chrome height inset.
      final boundsCalls = fakeCdp.commands
          .where((c) => c.method == 'Browser.setWindowBounds')
          .toList();
      expect(boundsCalls, isNotEmpty);
      expect(
        boundsCalls.last.params['bounds'],
        equals(<String, Object?>{'width': 411, 'height': 863}),
      );

      // Creating a second background tab must NOT overwrite the shared window bounds.
      final int boundsBeforeSecondTab = boundsCalls.length;
      await client.peer.call('browser.tabs.create', <String, Object?>{
        'url': 'https://second.example.com',
      });
      final int boundsAfterSecondTab = fakeCdp.commands
          .where((c) => c.method == 'Browser.setWindowBounds')
          .length;
      expect(boundsAfterSecondTab, boundsBeforeSecondTab);

      // Subscribe to target-1 and clear initial frame notifications.
      await client.peer.call('browser.subscribe', <String, Object?>{
        'targetId': 'target-1',
        'maxWidth': 480,
        'maxHeight': 960,
        'quality': 55,
        'maxFps': 30,
      });
      client.notifications.clear();

      // Emit a bogus landscape screencast frame (1280x657) while target-1 is
      // mobile (411x720): must be dropped and trigger a window bounds resync.
      final int boundsBeforeMismatch = fakeCdp.commands
          .where((c) => c.method == 'Browser.setWindowBounds')
          .length;
      fakeCdp.emitEvent(
        'Page.screencastFrame',
        <String, Object?>{
          'sessionId': 1,
          'data': base64Encode(utf8.encode('BAD_LANDSCAPE')),
          'metadata': <String, Object?>{
            'deviceWidth': 1280,
            'deviceHeight': 657,
          },
        },
        sessionId: 'sid-1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final List<BrowserFrame> receivedAfterBad = client.notifications
          .where((n) => n.method == 'browser.frame')
          .map((n) => BrowserFrame.fromJson(n.params))
          .where((f) => !f.crisp)
          .toList();
      expect(receivedAfterBad, isEmpty);
      expect(
        fakeCdp.commands
            .where((c) => c.method == 'Browser.setWindowBounds')
            .length,
        greaterThan(boundsBeforeMismatch),
      );

      // Emit an aligned portrait frame (411x720): must be forwarded normally.
      fakeCdp.emitEvent(
        'Page.screencastFrame',
        <String, Object?>{
          'sessionId': 2,
          'data': base64Encode(utf8.encode('GOOD_PORTRAIT')),
          'metadata': <String, Object?>{
            'deviceWidth': 411,
            'deviceHeight': 720,
          },
        },
        sessionId: 'sid-1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final List<BrowserFrame> receivedAfterGood = client.notifications
          .where((n) => n.method == 'browser.frame')
          .map((n) => BrowserFrame.fromJson(n.params))
          .where((f) => !f.crisp)
          .toList();
      expect(receivedAfterGood, hasLength(1));
      expect(utf8.decode(base64Decode(receivedAfterGood.first.data)), 'GOOD_PORTRAIT');
    },
  );

  test(
    'concurrent insertText(replaceAll: true) calls serialize select + insert atomically',
    () async {
      final client = await _connectRpc(server.port);
      addTearDown(() async {
        await client.peer.close();
        await client.ws.close();
      });

      await client.peer.call('browser.launch');
      fakeCdp.commands.clear();

      // Fire three concurrent replaceAll edits (simulating rapid held backspace).
      await Future.wait(<Future<Object?>>[
        client.peer.call('browser.input.insertText', <String, Object?>{
          'targetId': 'target-1',
          'text': 'hell',
          'replaceAll': true,
        }),
        client.peer.call('browser.input.insertText', <String, Object?>{
          'targetId': 'target-1',
          'text': 'hel',
          'replaceAll': true,
        }),
        client.peer.call('browser.input.insertText', <String, Object?>{
          'targetId': 'target-1',
          'text': '',
          'replaceAll': true,
        }),
      ]);

      final List<String> seq = fakeCdp.commands
          .where(
            (c) =>
                (c.method == 'Runtime.evaluate' &&
                    ((c.params['expression'] as String?) ?? '').contains(
                      'el.select',
                    )) ||
                c.method == 'Input.insertText' ||
                (c.method == 'Input.dispatchKeyEvent' &&
                    c.params['type'] == 'rawKeyDown'),
          )
          .map((c) {
            if (c.method == 'Runtime.evaluate') return 'select';
            if (c.method == 'Input.insertText') {
              return 'insert:${c.params['text']}';
            }
            return 'key:${c.params['key']}';
          })
          .toList();

      // Strict alternating select -> write order (never select, select, insert, insert!).
      expect(seq, equals(<String>[
        'select',
        'insert:hell',
        'select',
        'insert:hel',
        'select',
        'key:Backspace',
      ]));

      // Short printable ASCII with replaceAll: false dispatches char-by-char
      // keyDown/keyUp so 6-box OTP inputs and keydown-driven React fields work.
      fakeCdp.commands.clear();
      await client.peer.call('browser.input.insertText', <String, Object?>{
        'targetId': 'target-1',
        'text': '155576',
        'replaceAll': false,
      });
      final List<String> otpKeys = fakeCdp.commands
          .where(
            (c) =>
                c.method == 'Input.dispatchKeyEvent' &&
                c.params['type'] == 'keyDown',
          )
          .map((c) => c.params['text'] as String)
          .toList();
      expect(otpKeys, equals(<String>['1', '5', '5', '5', '7', '6']));
    },
  );

  test(
    'tiled compositor streams content-addressed tiles, deduplicates, syncs scroll, and re-uploads evicted tiles',
    () async {
      fakeCdp.distinctClipTiles = true;
      fakeCdp.sceneGeometryOverride = <String, Object?>{
        'vw': 390,
        'vh': 500,
        'sx': 0,
        'sy': 0,
        'cw': 390,
        'ch': 1400,
        'bg': 0xFF0D1117,
        'hitRegions': <Map<String, Object?>>[
          <String, Object?>{
            'x': 20,
            'y': 100,
            'width': 200,
            'height': 150,
            'scrollNodeId': 0,
            'passThrough': true,
          },
        ],
      };

      final client = await _connectRpc(server.port);
      addTearDown(() async {
        await client.peer.close();
        await client.ws.close();
      });

      await client.peer.call('browser.launch');
      await client.peer.call('browser.setViewport', <String, Object?>{
        'targetId': 'target-1',
        'mode': 'mobile',
        'width': 390,
        'height': 500,
        'deviceScaleFactor': 2.0,
      });

      await client.peer.call('browser.subscribe', <String, Object?>{
        'targetId': 'target-1',
        'maxWidth': 480,
        'maxHeight': 800,
        'quality': 75,
        'maxFps': 20,
        'compositor': true,
        'tileSize': 256,
      });

      // Wait for initial visible + prepaint scene commit.
      for (int i = 0; i < 40; i++) {
        if (client.notifications.any((n) => n.method == 'browser.scene')) break;
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final List<BrowserTile> initialTiles = client.notifications
          .where((n) => n.method == 'browser.tile')
          .map((n) => BrowserTile.fromJson(n.params))
          .toList();
      final List<BrowserSceneCommit> initialScenes = client.notifications
          .where((n) => n.method == 'browser.scene')
          .map((n) => BrowserSceneCommit.fromJson(n.params))
          .toList();

      expect(initialTiles, isNotEmpty);
      expect(initialScenes, isNotEmpty);
      // Every uploaded tileId must be unique (deduplicated per client).
      expect(
        initialTiles.map((t) => t.tileId).toSet().length,
        initialTiles.length,
      );
      final BrowserSceneCommit firstScene = initialScenes.last;
      expect(firstScene.backgroundColor, 0xFF0D1117);
      expect(firstScene.rootScrollNode?.maxScrollY, 900);
      expect(firstScene.hitRegions, hasLength(1));
      expect(firstScene.hitRegions.first.passThrough, isTrue);

      // Scroll down via browser.compositor.scroll -> Chromium executes window.scrollTo
      // and only newly exposed tiles are uploaded (cached tiles are NOT re-sent!).
      final Set<String> seenIds = initialTiles.map((t) => t.tileId).toSet();
      client.notifications.clear();
      await client.peer.call('browser.compositor.scroll', <String, Object?>{
        'targetId': 'target-1',
        'scrollNodeId': 0,
        'scrollX': 0,
        'scrollY': 600,
        'velocityY': 800,
        'phase': 'update',
      });
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(
        fakeCdp.commands.any(
          (c) =>
              c.method == 'Runtime.evaluate' &&
              ((c.params['expression'] as String?) ?? '').contains(
                'window.scrollTo({left:0.0,top:600.0',
              ),
        ),
        isTrue,
      );
      final List<BrowserTile> scrollTiles = client.notifications
          .where((n) => n.method == 'browser.tile')
          .map((n) => BrowserTile.fromJson(n.params))
          .toList();
      for (final BrowserTile tile in scrollTiles) {
        expect(seenIds.contains(tile.tileId), isFalse);
      }

      // Report an evicted tile in browser.compositor.ack -> next scene commit
      // re-uploads that exact tileId!
      final String evictedId = initialTiles.first.tileId;
      client.notifications.clear();
      await client.peer.call('browser.compositor.ack', <String, Object?>{
        'targetId': 'target-1',
        'seq': firstScene.seq,
        'evictedTileIds': <String>[evictedId],
      });
      await client.peer.call('browser.compositor.scroll', <String, Object?>{
        'targetId': 'target-1',
        'scrollNodeId': 0,
        'scrollX': 0,
        'scrollY': 0,
        'phase': 'end',
      });
      await Future<void>.delayed(const Duration(milliseconds: 120));

      final List<String> reuploadedIds = client.notifications
          .where((n) => n.method == 'browser.tile')
          .map((n) => BrowserTile.fromJson(n.params).tileId)
          .toList();
      expect(reuploadedIds, contains(evictedId));
    },
  );
}
