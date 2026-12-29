/// Loopback-only lazy-boot HTTP + WebSocket CDP proxy.
///
/// Managed MCP servers (such as official `chrome-devtools-mcp`) connect to this
/// stable `http://127.0.0.1:<port>` address via `SPEEDDIAL_BROWSER_CDP_URL`.
/// When Chromium is asleep, the first incoming HTTP or WebSocket request wakes
/// Chromium on demand; while active, proxied CDP traffic is passively inspected
/// to emit live [BrowserAgentActivity] updates (click ripples, navigations,
/// typing indicator) without ever logging sensitive text values.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:speeddial_protocol/speeddial_protocol.dart';

/// Callback that ensures Chromium is running and returns its loopback CDP port.
typedef EnsureChromePort = Future<int> Function();

/// Callback that resolves a CDP sessionId or targetId to a page targetId.
typedef ResolveTargetId = String? Function(String? sessionId, String? pathTargetId);

/// Loopback-only HTTP + WebSocket proxy in front of Chromium's CDP endpoint.
class CdpLazyProxy {
  CdpLazyProxy({
    required EnsureChromePort ensureChromePort,
    this.resolveTargetId,
    this.onAgentActivity,
  }) : _ensureChromePort = ensureChromePort; // ignore: prefer_initializing_formals

  final EnsureChromePort _ensureChromePort;
  final ResolveTargetId? resolveTargetId;
  final void Function(BrowserAgentActivity activity)? onAgentActivity;

  HttpServer? _server;
  final Set<WebSocket> _activeSockets = <WebSocket>{};
  final HttpClient _httpClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10);
  DateTime _lastActivitySent = DateTime.fromMillisecondsSinceEpoch(0);
  bool _closed = false;

  int get port => _server?.port ?? 0;

  String? get url => _server == null ? null : 'http://127.0.0.1:${_server!.port}';

  Future<void> start() async {
    if (_closed || _server != null) return;
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    _server = server;
    unawaited(server.forEach(_handleRequest).catchError((Object _) {}));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final List<WebSocket> sockets = _activeSockets.toList(growable: false);
    _activeSockets.clear();
    for (final WebSocket ws in sockets) {
      unawaited(ws.close().catchError((Object _) {}));
    }
    _httpClient.close(force: true);
    final HttpServer? server = _server;
    _server = null;
    if (server != null) {
      await server.close(force: true);
    }
  }

  static bool _isLoopbackHostHeader(String? host) {
    if (host == null || host.isEmpty) return true;
    final String lower = host.trim().toLowerCase();
    return lower == '127.0.0.1' ||
        lower.startsWith('127.0.0.1:') ||
        lower == 'localhost' ||
        lower.startsWith('localhost:') ||
        lower == '[::1]' ||
        lower.startsWith('[::1]:');
  }

  Future<void> _handleRequest(HttpRequest request) async {
    if (_closed) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await request.response.close();
      return;
    }

    // Reject non-loopback Host headers to prevent DNS-rebinding attacks against
    // the local CDP proxy.
    if (!_isLoopbackHostHeader(request.headers.value(HttpHeaders.hostHeader))) {
      request.response.statusCode = HttpStatus.forbidden;
      request.response.write('Forbidden host');
      await request.response.close();
      return;
    }

    final int chromePort;
    try {
      chromePort = await _ensureChromePort();
    } on Object catch (error) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(<String, Object?>{'error': error.toString()}),
      );
      await request.response.close();
      return;
    }

    if (WebSocketTransformer.isUpgradeRequest(request)) {
      await _proxyWebSocket(request, chromePort);
      return;
    }
    await _proxyHttp(request, chromePort);
  }

  Future<void> _proxyHttp(HttpRequest request, int chromePort) async {
    final Uri targetUri = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: chromePort,
      path: request.uri.path,
      query: request.uri.hasQuery ? request.uri.query : null,
    );
    try {
      final HttpClientRequest upstreamReq = await _httpClient.openUrl(
        request.method,
        targetUri,
      );
      final String? contentType =
          request.headers.value(HttpHeaders.contentTypeHeader);
      if (contentType != null) {
        upstreamReq.headers.set(HttpHeaders.contentTypeHeader, contentType);
      }
      await upstreamReq.addStream(request);
      final HttpClientResponse upstreamRes = await upstreamReq.close();
      final List<int> bodyBytes = await upstreamRes.fold<List<int>>(
        <int>[],
        (List<int> acc, List<int> chunk) => acc..addAll(chunk),
      );
      request.response.statusCode = upstreamRes.statusCode;
      final ContentType? ct = upstreamRes.headers.contentType;
      if (ct != null) {
        request.response.headers.contentType = ct;
      }
      final int proxyPort = port;
      if (ct != null &&
          (ct.subType == 'json' || ct.primaryType == 'text') &&
          proxyPort > 0) {
        final String text = utf8.decode(bodyBytes, allowMalformed: true);
        final String rewritten = text
            .replaceAll('ws://127.0.0.1:$chromePort/', 'ws://127.0.0.1:$proxyPort/')
            .replaceAll('ws://localhost:$chromePort/', 'ws://127.0.0.1:$proxyPort/')
            .replaceAll('http://127.0.0.1:$chromePort/', 'http://127.0.0.1:$proxyPort/');
        request.response.add(utf8.encode(rewritten));
      } else {
        request.response.add(bodyBytes);
      }
      await request.response.close();
    } on Object catch (error) {
      try {
        request.response.statusCode = HttpStatus.badGateway;
        request.response.write('CDP proxy error: $error');
        await request.response.close();
      } on Object {
        // Response already committed.
      }
    }
  }

  Future<void> _proxyWebSocket(HttpRequest request, int chromePort) async {
    final String? pathTargetId = _extractTargetIdFromPath(request.uri.path);
    final Uri upstreamUri = Uri(
      scheme: 'ws',
      host: '127.0.0.1',
      port: chromePort,
      path: request.uri.path,
      query: request.uri.hasQuery ? request.uri.query : null,
    );
    WebSocket? upstream;
    WebSocket? downstream;
    try {
      upstream = await WebSocket.connect(upstreamUri.toString());
      downstream = await WebSocketTransformer.upgrade(request);
    } on Object {
      unawaited(upstream?.close().catchError((Object _) {}));
      try {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
      } on Object {
        // Already upgraded or closed.
      }
      return;
    }

    _activeSockets
      ..add(upstream)
      ..add(downstream);

    // Maps per-connection CDP sessionIds discovered via Target.attachedToTarget
    // back to page targetIds so flat-session clicks land on the right tab.
    final Map<String, String> sessionToTarget = <String, String>{};

    void closeBoth() {
      _activeSockets
        ..remove(upstream)
        ..remove(downstream);
      unawaited(upstream?.close().catchError((Object _) {}));
      unawaited(downstream?.close().catchError((Object _) {}));
    }

    downstream.listen(
      (Object? data) {
        if (data is String) {
          _observeClientCommand(data, pathTargetId, sessionToTarget);
        }
        try {
          upstream?.add(data);
        } on Object {
          closeBoth();
        }
      },
      onError: (Object _) => closeBoth(),
      onDone: closeBoth,
    );

    upstream.listen(
      (Object? data) {
        if (data is String) {
          _observeUpstreamEvent(data, sessionToTarget);
        }
        try {
          downstream?.add(data);
        } on Object {
          closeBoth();
        }
      },
      onError: (Object _) => closeBoth(),
      onDone: closeBoth,
    );
  }

  static String? _extractTargetIdFromPath(String path) {
    const String prefix = '/devtools/page/';
    if (!path.startsWith(prefix)) return null;
    final String rest = path.substring(prefix.length);
    return rest.isEmpty ? null : rest;
  }

  void _observeUpstreamEvent(String raw, Map<String, String> sessionToTarget) {
    if (!raw.contains('attachedToTarget') && !raw.contains('sessionId')) return;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<Object?, Object?>) return;
      final Object? method = decoded['method'];
      if (method == 'Target.attachedToTarget') {
        final Object? params = decoded['params'];
        if (params is Map) {
          final Object? sid = params['sessionId'];
          final Object? info = params['targetInfo'];
          if (sid is String && info is Map && info['targetId'] is String) {
            sessionToTarget[sid] = info['targetId'] as String;
          }
        }
      }
    } on Object {
      // Ignore malformed/unrelated frames.
    }
  }

  void _observeClientCommand(
    String raw,
    String? pathTargetId,
    Map<String, String> sessionToTarget,
  ) {
    final void Function(BrowserAgentActivity)? listener = onAgentActivity;
    if (listener == null) return;
    if (!raw.contains('Input.') && !raw.contains('Page.navigate')) return;
    final DateTime now = DateTime.now();
    if (now.difference(_lastActivitySent) < const Duration(milliseconds: 100)) {
      return;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (decoded is! Map<Object?, Object?>) return;
    final Object? method = decoded['method'];
    if (method is! String) return;
    final String? sessionId = decoded['sessionId'] as String?;
    final Map<String, Object?> params = decoded['params'] is Map
        ? (decoded['params']! as Map).cast<String, Object?>()
        : const <String, Object?>{};
    final String? targetId =
        (sessionId != null ? sessionToTarget[sessionId] : null) ??
        resolveTargetId?.call(sessionId, pathTargetId) ??
        pathTargetId;
    if (targetId == null || targetId.isEmpty) return;

    BrowserAgentActivity? activity;
    if (method == 'Input.dispatchMouseEvent' &&
        params['type'] == 'mousePressed') {
      activity = BrowserAgentActivity(
        targetId: targetId,
        action: 'click',
        x: (params['x'] as num?)?.toDouble(),
        y: (params['y'] as num?)?.toDouble(),
      );
    } else if (method == 'Input.insertText' ||
        method == 'Input.dispatchKeyEvent') {
      // Never inspect or forward typed text payloads.
      activity = BrowserAgentActivity(targetId: targetId, action: 'type');
    } else if (method == 'Page.navigate') {
      final String? url = params['url'] as String?;
      activity = BrowserAgentActivity(
        targetId: targetId,
        action: 'navigate',
        label: url,
      );
    }
    if (activity != null) {
      _lastActivitySent = now;
      listener(activity);
    }
  }
}
