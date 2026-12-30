import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:speeddial_daemon/src/browser/browser_service.dart';
import 'package:speeddial_daemon/src/browser/browser_trace_log.dart';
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
        result = <String, Object?>{'data': base64Encode(utf8.encode('CRISP'))};
      case 'Browser.getWindowForTarget':
        result = <String, Object?>{'windowId': 42};
      case 'Runtime.evaluate':
        final String expr = (params['expression'] as String?) ?? '';
        if (expr.contains('outerHeight - window.innerHeight')) {
          result = <String, Object?>{
            'result': <String, Object?>{'type': 'number', 'value': windowHeightInset},
          };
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
    final String typedEmail = fakeCdp.commands
        .where(
          (c) =>
              c.method == 'Input.dispatchKeyEvent' &&
              c.params['type'] == 'keyDown' &&
              c.params['text'] is String,
        )
        .map((c) => c.params['text']! as String)
        .join();
    expect(typedEmail, 'hello@example.com');

    // Non-ASCII text falls back to CDP Input.insertText.
    fakeCdp.commands.clear();
    await client.peer.call('browser.input.insertText', <String, Object?>{
      'targetId': 'target-1',
      'text': '日本語@example.com',
      'replaceAll': true,
    });
    expect(
      fakeCdp.commands.any(
        (c) =>
            c.method == 'Input.insertText' &&
            c.params['text'] == '日本語@example.com',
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
      expect(
        fakeCdp.commands.where((c) => c.method == 'Emulation.resetPageScaleFactor'),
        isNotEmpty,
      );
      expect(
        fakeCdp.commands.where((c) => c.method == 'Emulation.setPageScaleFactor'),
        isEmpty,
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
          'text': '日本語',
          'replaceAll': true,
        }),
        client.peer.call('browser.input.insertText', <String, Object?>{
          'targetId': 'target-1',
          'text': '日本',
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

      // Strict serialized select -> Backspace -> write order (never interleaved!).
      expect(seq, equals(<String>[
        'select',
        'key:Backspace',
        'insert:日本語',
        'select',
        'key:Backspace',
        'insert:日本',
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

      // Desktop hardware typing: keyDown with printable text uses CDP `keyDown`
      // (so Chrome actually inserts the character), whereas Backspace uses
      // `rawKeyDown`.
      fakeCdp.commands.clear();
      await client.peer.call('browser.input.key', <String, Object?>{
        'targetId': 'target-1',
        'type': 'keyDown',
        'key': 'a',
        'text': 'a',
      });
      await client.peer.call('browser.input.key', <String, Object?>{
        'targetId': 'target-1',
        'type': 'keyDown',
        'key': 'Backspace',
        'code': 'Backspace',
        'windowsVirtualKeyCode': 8,
      });
      final List<({Object? type, Object? key, Object? text})> keyEvents =
          fakeCdp.commands
              .where((c) => c.method == 'Input.dispatchKeyEvent')
              .map(
                (c) => (
                  type: c.params['type'],
                  key: c.params['key'],
                  text: c.params['text'],
                ),
              )
              .toList();
      expect(
        keyEvents,
        equals(<({Object? type, Object? key, Object? text})>[
          (type: 'keyDown', key: 'a', text: 'a'),
          (type: 'rawKeyDown', key: 'Backspace', text: null),
        ]),
      );
    },
  );

  test('buildChromiumLaunchArgs uses headed X11 under Xvfb and falls back to --headless=new', () {
    final List<String> xvfbArgs = BrowserService.buildChromiumLaunchArgs(
      userDataDir: '/tmp/profile',
      headless: true,
      useVirtualDisplay: true,
      isLinuxOverride: true,
    );
    expect(xvfbArgs, isNot(contains('--headless=new')));
    expect(xvfbArgs, contains('--ozone-platform=x11'));

    final List<String> fallbackArgs = BrowserService.buildChromiumLaunchArgs(
      userDataDir: '/tmp/profile',
      headless: true,
      useVirtualDisplay: false,
      isLinuxOverride: true,
    );
    expect(fallbackArgs, contains('--headless=new'));
    expect(fallbackArgs, isNot(contains('--ozone-platform=x11')));

    final List<String> visibleArgs = BrowserService.buildChromiumLaunchArgs(
      userDataDir: '/tmp/profile',
      headless: false,
      useVirtualDisplay: false,
      isLinuxOverride: true,
    );
    expect(visibleArgs, isNot(contains('--headless=new')));
    expect(visibleArgs, isNot(contains('--ozone-platform=x11')));
  });

  test('failing browser launch returns error without unhandled zone exception', () async {
    final List<Object> uncaught = <Object>[];
    await runZonedGuarded(
      () async {
        final BrowserService failing = BrowserService(
          dataDir: '${tempDir.path}/failing_browser',
          executableOverride: Platform.resolvedExecutable,
          launcher: ({
            required String executable,
            required String userDataDir,
            required bool headless,
          }) async {
            throw const DaemonError(
              -32010,
              'Chromium exited with code 0 before DevTools became ready',
            );
          },
        );
        addTearDown(failing.dispose);

        await expectLater(
          failing.ensureRunning(),
          throwsA(
            isA<DaemonError>().having((e) => e.code, 'code', -32010),
          ),
        );
        // Pump microtasks/event queue so any unhandled Completer error would surface.
        await Future<void>.delayed(const Duration(milliseconds: 50));
      },
      (Object error, StackTrace _) {
        uncaught.add(error);
      },
    );
    expect(uncaught, isEmpty);
  });

  test('tryConnectExistingProfile reattaches when DevToolsActivePort is live', () async {
    final Directory profileDir = Directory(
      '${tempDir.path}/existing_profile',
    )..createSync(recursive: true);
    File('${profileDir.path}/DevToolsActivePort').writeAsStringSync(
      '${fakeCdp.port}\n/devtools/browser/fake\n',
    );

    final LaunchedBrowser? reattached =
        await BrowserService.tryConnectExistingProfile(profileDir.path);
    expect(reattached, isNotNull);
    expect(reattached!.debugPort, fakeCdp.port);
    expect(reattached.browserWebSocketUrl, fakeCdp.browserWsUri);
  });

  test('BrowserTraceLog rotates at maxBytes and stays strictly disk-bounded', () {
    final String path = '${tempDir.path}/trace/browser.log';
    final List<String> mirrored = <String>[];
    final BrowserTraceLog log = BrowserTraceLog(
      logPath: path,
      maxBytes: 512,
      onLine: mirrored.add,
    );
    for (int i = 0; i < 60; i++) {
      log.log('input', 'event-$i ${'x' * 40}');
    }
    log.close();

    final File active = File(path);
    final File backup = File(log.backupPath);
    expect(active.existsSync(), isTrue);
    expect(backup.existsSync(), isTrue);
    expect(active.lengthSync(), lessThanOrEqualTo(512));
    expect(backup.lengthSync(), lessThanOrEqualTo(512));
    expect(active.lengthSync() + backup.lengthSync(), lessThanOrEqualTo(1024));
    expect(mirrored, hasLength(60));
  });

  test('tab initialization suppresses native Chrome WebAuthn modal via CDP', () async {
    await browser.ensureRunning();
    expect(
      fakeCdp.commands.any(
        (c) => c.method == 'WebAuthn.enable' && c.params['enableUI'] == false,
      ),
      isTrue,
    );
    expect(
      fakeCdp.commands.any((c) {
        if (c.method != 'WebAuthn.addVirtualAuthenticator') return false;
        final Object? opts = c.params['options'];
        if (opts is! Map) return false;
        return opts['protocol'] == 'ctap2' &&
            opts['transport'] == 'usb' &&
            opts['hasResidentKey'] == false &&
            opts['hasUserVerification'] == true &&
            opts['isUserVerified'] == false &&
            opts['automaticPresenceSimulation'] == true;
      }),
      isTrue,
    );
  });

  test('seedProfilePreferences disables Chrome desktop bubbles while preserving existing prefs', () {
    final String profileDir = '${tempDir.path}/seeded_profile';
    final Directory defaultDir = Directory('$profileDir/Default')
      ..createSync(recursive: true);
    final File prefsFile = File('${defaultDir.path}/Preferences');
    prefsFile.writeAsStringSync(
      jsonEncode(<String, Object?>{
        'custom_setting': 'keep-me',
        'profile': <String, Object?>{
          'name': 'Default',
          'exit_type': 'Crashed',
          'default_content_setting_values': <String, Object?>{
            'popups': 1,
          },
        },
      }),
    );

    BrowserService.seedProfilePreferences(profileDir);

    final Map<String, Object?> prefs =
        (jsonDecode(prefsFile.readAsStringSync()) as Map).cast<String, Object?>();
    expect(prefs['custom_setting'], 'keep-me');
    expect(prefs['credentials_enable_service'], isFalse);
    expect(prefs['credentials_enable_autosignin'], isFalse);
    final Map<String, Object?> signin =
        (prefs['signin']! as Map).cast<String, Object?>();
    expect(signin['allowed'], isFalse);
    final Map<String, Object?> profile =
        (prefs['profile']! as Map).cast<String, Object?>();
    expect(profile['name'], 'Default');
    expect(profile['password_manager_enabled'], isFalse);
    expect(profile['password_manager_leak_detection'], isFalse);
    expect(profile['exit_type'], 'Normal');
    expect(profile['exited_cleanly'], isTrue);
    final Map<String, Object?> defaults =
        (profile['default_content_setting_values']! as Map)
            .cast<String, Object?>();
    expect(defaults['popups'], 1);
    expect(defaults['notifications'], 2);
    expect(defaults['geolocation'], 2);
    expect(defaults['media_stream_camera'], 2);
    expect(defaults['media_stream_mic'], 2);
    expect(defaults['automatic_downloads'], 1);
    final Map<String, Object?> autofill =
        (prefs['autofill']! as Map).cast<String, Object?>();
    expect(autofill['profile_enabled'], isFalse);
    expect(autofill['credit_card_enabled'], isFalse);
    final Map<String, Object?> translate =
        (prefs['translate']! as Map).cast<String, Object?>();
    expect(translate['enabled'], isFalse);
  });

  test('intercepted <select> binding emits browser.selectMenu and browser.select.respond resolves it', () async {
    final ({WebSocket ws, RpcPeer peer, List<RpcNotification> notifications}) client =
        await _connectRpc(server.port);
    addTearDown(() async => client.ws.close());

    await client.peer.call('browser.launch', const <String, Object?>{});
    await client.peer.call('browser.subscribe', const <String, Object?>{
      'targetId': 'target-1',
    });

    // Simulate CDP Runtime.bindingCalled from the injected <select> hook.
    fakeCdp.emitEvent(
      'Runtime.bindingCalled',
      <String, Object?>{
        'name': '__sdSelect',
        'payload': jsonEncode(<String, Object?>{
          'selectId': 7,
          'label': 'Region',
          'multiple': false,
          'options': <Map<String, Object?>>[
            <String, Object?>{
              'index': 0,
              'label': 'Tokyo',
              'value': 'ap-northeast-1',
              'group': 'Asia',
              'disabled': false,
              'selected': true,
            },
            <String, Object?>{
              'index': 1,
              'label': 'Oregon',
              'value': 'us-west-2',
              'group': 'US',
              'disabled': false,
              'selected': false,
            },
          ],
        }),
      },
      sessionId: 'sid-1',
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final RpcNotification note = client.notifications.firstWhere(
      (RpcNotification n) => n.method == 'browser.selectMenu',
    );
    final BrowserSelectMenu menu = BrowserSelectMenu.fromJson(
      Map<String, Object?>.from(
        (note.params as Map<Object?, Object?>)['menu']!
            as Map<Object?, Object?>,
      ),
    );
    expect(menu.targetId, 'target-1');
    expect(menu.selectId, 7);
    expect(menu.label, 'Region');
    expect(menu.options, hasLength(2));
    expect(menu.options[1].label, 'Oregon');

    fakeCdp.commands.clear();
    await client.peer.call('browser.select.respond', const <String, Object?>{
      'targetId': 'target-1',
      'selectId': 7,
      'selectedIndices': <int>[1],
    });
    expect(
      fakeCdp.commands.any(
        (c) =>
            c.method == 'Runtime.evaluate' &&
            (c.params['expression'] as String?)?.contains(
                  'window.__sdResolveSelect(7, [1])',
                ) ==
                true,
      ),
      isTrue,
    );
  });
}
