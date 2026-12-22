/// Daemon-owned MCP clients and per-agent tool aggregation.
///
/// SpeedDial-managed MCP credentials and commands terminate here. Agents see
/// only the built-in `speeddial` MCP server; its dynamic tools are routed to
/// the matching upstream connection owned by [McpProxySession].
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../store/daemon_store.dart';
import 'mcp_upstream.dart';

export 'mcp_upstream.dart';

/// Maximum length for a managed tool's name inside the `speeddial` server.
///
/// Harnesses prefix MCP tool names with their server slug (for example
/// `mcp_speeddial_` = 14 chars on Antigravity, `mcp__speeddial__` = 16 chars
/// on Claude Code) and model APIs enforce a 64-character identifier limit
/// (`^[a-zA-Z0-9_-]{1,64}$`). Capping managed names at 48 characters guarantees
/// every exposed tool stays valid across harnesses.
const int kMaxManagedToolNameLength = 48;

/// Result of a best-effort list across every configured upstream server.
class McpProxyListResult {
  const McpProxyListResult({required this.tools, required this.warnings});

  final List<Map<String, Object?>> tools;
  final List<String> warnings;
}

/// Aggregates a fixed snapshot of the managed MCP profiles visible to one
/// agent session. Each authenticated built-in bridge owns one instance.
class McpProxySession {
  McpProxySession({
    required List<StoredMcpServer> servers,
    required this.cwd,
    this.discoveryTimeout = const Duration(seconds: 15),
    McpUpstreamConnector? connector,
    Map<String, McpUpstreamConnection> adopted =
        const <String, McpUpstreamConnection>{},
  }) : _servers = List<StoredMcpServer>.unmodifiable(servers),
       _connector = connector ?? connectMcpUpstream,
       _connections = Map<String, McpUpstreamConnection>.of(adopted);

  final List<StoredMcpServer> _servers;
  final String cwd;

  /// Total connection, initialization, and paginated listing budget per server.
  /// Leave headroom below the agent's 30-second bridge startup timeout.
  final Duration discoveryTimeout;
  final McpUpstreamConnector _connector;

  /// Open upstreams by server id. This session closes only what is still here;
  /// see [releaseConnection].
  final Map<String, McpUpstreamConnection> _connections;

  /// Active per-server discovery attempts so a short [listTools] `waitBudget`
  /// lets slow upstreams finish in the background and later listings reuse the
  /// same attempt instead of spawning duplicates.
  final Map<String, Future<_ServerTools>> _inFlight =
      <String, Future<_ServerTools>>{};
  final Map<String, _ToolRoute> _routes = <String, _ToolRoute>{};
  bool _closed = false;

  /// Lists tools from every configured upstream.
  ///
  /// When [waitBudget] is shorter than [discoveryTimeout], upstreams that are
  /// still connecting after [waitBudget] report a pending warning while their
  /// discovery continues in the background up to [discoveryTimeout]. A later
  /// listing (such as `discover_mcp_tools`) reuses the in-flight attempt or
  /// the resulting open connection.
  Future<McpProxyListResult> listTools({Duration? waitBudget}) async {
    if (_closed) throw StateError('MCP proxy session is closed');
    final Duration? effectiveWait =
        waitBudget != null && waitBudget < discoveryTimeout ? waitBudget : null;
    final List<_ServerTools> listed = await Future.wait(
      _servers.map((StoredMcpServer stored) {
        final Future<_ServerTools> discovery = _discoverServer(stored);
        if (effectiveWait == null) return discovery;
        return discovery.timeout(
          effectiveWait,
          onTimeout: () => _ServerTools(stored: stored, pending: true),
        );
      }),
    );
    if (_closed) throw StateError('MCP proxy session is closed');
    final List<Map<String, Object?>> tools = <Map<String, Object?>>[];
    final List<String> warnings = <String>[];
    final Map<String, _ToolRoute> routes = <String, _ToolRoute>{};

    for (final _ServerTools server in listed) {
      if (server.pending) {
        warnings.add(
          '${server.stored.profile.name}: still connecting after '
          '${effectiveWait!.inMilliseconds}ms; call discover_mcp_tools to '
          'load its tools once ready',
        );
        continue;
      }
      final Object? error = server.error;
      if (error != null) {
        warnings.add(
          '${server.stored.profile.name}: '
          '${_redactError(error, server.stored.secrets.values)}',
        );
        continue;
      }
      final Set<String> allocated = routes.keys.toSet();
      int strippedInServer = 0;
      for (final Map<String, Object?> upstream in server.tools) {
        final Object? rawName = upstream['name'];
        if (rawName is! String || rawName.isEmpty) {
          warnings.add(
            '${server.stored.profile.name}: ignored a tool without a name',
          );
          continue;
        }
        final String publicName = _qualifyToolName(
          server.stored.profile.name,
          rawName,
          allocated,
        );
        allocated.add(publicName);

        final Map<String, Object?> proxyTool = Map<String, Object?>.from(
          upstream,
        );
        proxyTool['name'] = publicName;
        final Object? description = upstream['description'];
        final String source = 'MCP server "${server.stored.profile.name}".';
        proxyTool['description'] =
            description is String && description.isNotEmpty
            ? '$source $description'
            : source;
        final Map<String, Object?> metadata = switch (upstream['_meta']) {
          final Map value => Map<String, Object?>.from(
            value.cast<String, Object?>(),
          ),
          _ => <String, Object?>{},
        };
        metadata['speeddial/serverId'] = server.stored.profile.id;
        metadata['speeddial/serverName'] = server.stored.profile.name;
        metadata['speeddial/upstreamToolName'] = rawName;
        proxyTool['_meta'] = metadata;
        final Object? rawSchema = upstream['inputSchema'];
        final ({Map<String, Object?> schema, int stripped}) sanitized =
            rawSchema is Map
            ? _sanitizeInputSchema(rawSchema.cast<String, Object?>())
            : (schema: const <String, Object?>{}, stripped: 0);
        if (sanitized.stripped > 0) {
          proxyTool['inputSchema'] = sanitized.schema;
          strippedInServer += sanitized.stripped;
        }
        tools.add(proxyTool);
        routes[publicName] = _ToolRoute(
          connection: server.connection!,
          upstreamName: rawName,
          secrets: server.stored.secrets.values.toList(growable: false),
        );
      }
      if (strippedInServer > 0) {
        warnings.add(
          '${server.stored.profile.name}: '
          'removed $strippedInServer JSON-schema pattern constraint(s) using '
          'regex lookaround unsupported by model providers',
        );
      }
    }

    // Preserve routes for servers that were still connecting during a bounded
    // listing, while replacing routes for every server that finished.
    if (effectiveWait == null) {
      _routes
        ..clear()
        ..addAll(routes);
    } else {
      _routes.addAll(routes);
    }
    return McpProxyListResult(
      tools: List<Map<String, Object?>>.unmodifiable(tools),
      warnings: List<String>.unmodifiable(warnings),
    );
  }

  Future<_ServerTools> _discoverServer(StoredMcpServer stored) {
    final String id = stored.profile.id;
    final Future<_ServerTools>? existing = _inFlight[id];
    if (existing != null) return existing;
    final Future<_ServerTools> attempt = _listServerTools(stored);
    _inFlight[id] = attempt;
    return attempt.whenComplete(() {
      if (identical(_inFlight[id], attempt)) _inFlight.remove(id);
    });
  }

  Future<_ServerTools> _listServerTools(StoredMcpServer stored) async {
    final String id = stored.profile.id;
    McpUpstreamConnection? connection;
    bool abandoned = false;

    Future<_ServerTools> discover() async {
      final McpUpstreamConnection upstream =
          _connections[id] ?? await _connector(stored, cwd);
      // Future.timeout does not cancel its source. A late connection must not
      // enter the cache or replace a connection from a subsequent retry.
      if (abandoned || _closed) {
        unawaited(_closeUpstream(upstream));
        throw StateError('MCP discovery was abandoned');
      }
      connection = upstream;
      _connections[id] = upstream;
      return _ServerTools(
        stored: stored,
        connection: upstream,
        tools: await upstream.listTools(),
      );
    }

    try {
      // listTools coalesces callers, so only this attempt owns the connection
      // until it completes or times out. The budget spans all discovery steps.
      return await discover().timeout(
        discoveryTimeout,
        onTimeout: () => throw TimeoutException(
          'MCP discovery timed out after '
          '${discoveryTimeout.inMilliseconds}ms (connect/initialize/tools/list)',
          discoveryTimeout,
        ),
      );
    } on Object catch (error) {
      abandoned = true;
      final McpUpstreamConnection? upstream = connection;
      // A connection released mid-discovery now belongs to its adopter.
      if (upstream != null && identical(_connections[id], upstream)) {
        _connections.remove(id);
        unawaited(_closeUpstream(upstream));
      }
      return _ServerTools(stored: stored, error: error);
    }
  }

  Future<Map<String, Object?>> callTool(
    String name,
    Map<String, Object?> arguments,
  ) async {
    if (_closed) throw StateError('MCP proxy session is closed');
    if (!_routes.containsKey(name)) await listTools();
    final _ToolRoute? route = _routes[name];
    if (route == null) throw ArgumentError('Unknown managed MCP tool: $name');
    try {
      return await route.connection.callTool(route.upstreamName, arguments);
    } on Object catch (error) {
      // Preserve transport failures as MCP tool errors before JSON-RPC's
      // generic exception handler replaces them with "Internal error".
      final String message = _redactError(error, route.secrets);
      return <String, Object?>{
        'isError': true,
        'content': <Object?>[
          <String, Object?>{
            'type': 'text',
            'text': 'MCP tool "$name" failed: $message',
          },
        ],
      };
    }
  }

  /// Hands the open upstream for [serverId] to a successor session, or returns
  /// null if there is none. Operations already routed to it keep working, but
  /// this session no longer closes it.
  McpUpstreamConnection? releaseConnection(String serverId) =>
      _connections.remove(serverId);

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final List<McpUpstreamConnection> connections = _connections.values.toList(
      growable: false,
    );
    _connections.clear();
    _inFlight.clear();
    _routes.clear();
    await Future.wait(connections.map(_closeUpstream));
  }
}

Future<void> _closeUpstream(McpUpstreamConnection connection) async {
  try {
    await connection.close();
  } on Object {
    // A broken upstream must not turn bridge or daemon cleanup into an error.
  }
}

String _qualifyToolName(
  String serverName,
  String rawToolName,
  Set<String> allocated,
) {
  final String baseName =
      '${_toolComponent(serverName)}__${_toolComponent(rawToolName)}';
  final String fitted;
  if (baseName.length <= kMaxManagedToolNameLength) {
    fitted = baseName;
  } else {
    final String hash = sha256
        .convert(utf8.encode('$serverName\u0000$rawToolName'))
        .toString()
        .substring(0, 8);
    final String prefix = baseName
        .substring(0, kMaxManagedToolNameLength - 9)
        .replaceFirst(RegExp(r'_+$'), '');
    fitted = prefix.isEmpty ? hash : '${prefix}_$hash';
  }
  String publicName = fitted;
  for (int suffix = 2; allocated.contains(publicName); suffix++) {
    final String tag = '__$suffix';
    final int maxPrefix = kMaxManagedToolNameLength - tag.length;
    final String prefix = fitted.length <= maxPrefix
        ? fitted
        : fitted.substring(0, maxPrefix).replaceFirst(RegExp(r'_+$'), '');
    publicName = '$prefix$tag';
  }
  return publicName;
}

String _toolComponent(String value) {
  final StringBuffer buffer = StringBuffer();
  bool separator = false;
  for (final int rune in value.runes) {
    final bool allowed =
        (rune >= 0x30 && rune <= 0x39) ||
        (rune >= 0x41 && rune <= 0x5a) ||
        (rune >= 0x61 && rune <= 0x7a) ||
        rune == 0x5f ||
        rune == 0x2d;
    if (allowed) {
      buffer.writeCharCode(rune);
      separator = false;
    } else if (!separator && buffer.isNotEmpty) {
      buffer.write('_');
      separator = true;
    }
  }
  final String result = buffer.toString().replaceFirst(RegExp(r'_+$'), '');
  return result.isEmpty ? 'unnamed' : result;
}

String _redactError(Object error, Iterable<String> secrets) {
  String message = _errorMessage(error);
  final List<String> values =
      secrets.where((value) => value.isNotEmpty).toList()
        ..sort((a, b) => b.length.compareTo(a.length));
  for (final String secret in values) {
    message = message.replaceAll(secret, '[redacted]');
  }
  return message;
}

String _errorMessage(Object error) => switch (error) {
  final TimeoutException value => value.message ?? 'request timed out',
  final FormatException value => value.message,
  final StateError value => value.message,
  final ProcessException value => value.message,
  _ => error.toString(),
};

/// JSON-schema `pattern` constraints are advisory and validated by model
/// providers before a turn runs. OpenAI- and Anthropic-family tool schema
/// validators compile patterns with an RE2-style engine that rejects regex
/// lookaround (`(?=`, `(?!`, `(?<=`, `(?<!`), returning an HTTP 400 that
/// fails every turn carrying the tool catalog. Upstream MCP servers such as
/// Resend publish email patterns with lookahead; the daemon is the only path
/// these descriptors take into agent configuration, so it strips the
/// unsupported constraint here. `format: email` stays intact, the tool stays
/// callable, and server-side validation remains authoritative.
final RegExp _kUnsupportedLookaround = RegExp(r'\(\?(?:=|!|<[!=])');

/// Returns a copy of [schema] with unsupported `pattern` constraints removed,
/// plus how many were dropped. Callers replace `inputSchema` only when
/// [stripped] is non-zero so untouched descriptors keep their upstream
/// identity.
({Map<String, Object?> schema, int stripped}) _sanitizeInputSchema(
  Map<String, Object?> schema,
) {
  int stripped = 0;
  final Map<String, Object?> sanitized = _stripLookaround(schema, () {
    stripped++;
  });
  return (schema: sanitized, stripped: stripped);
}

Map<String, Object?> _stripLookaround(
  Map<String, Object?> object,
  void Function() onRemoved,
) {
  final Map<String, Object?> out = <String, Object?>{};
  for (final MapEntry<String, Object?> entry in object.entries) {
    final Object? value = entry.value;
    if (entry.key == 'pattern' &&
        value is String &&
        _kUnsupportedLookaround.hasMatch(value)) {
      onRemoved();
      continue;
    }
    out[entry.key] = _stripLookaroundValue(value, onRemoved);
  }
  return out;
}

Object? _stripLookaroundValue(Object? value, void Function() onRemoved) {
  switch (value) {
    case Map<String, Object?> map:
      return _stripLookaround(map, onRemoved);
    case Map raw:
      return _stripLookaround(raw.cast<String, Object?>(), onRemoved);
    case List<Object?> list:
      bool changed = false;
      final List<Object?> out = <Object?>[];
      for (final Object? item in list) {
        final Object? sanitized = _stripLookaroundValue(item, onRemoved);
        if (!identical(sanitized, item)) changed = true;
        out.add(sanitized);
      }
      return changed ? out : value;
    default:
      return value;
  }
}

class _ToolRoute {
  const _ToolRoute({
    required this.connection,
    required this.upstreamName,
    required this.secrets,
  });

  final McpUpstreamConnection connection;
  final String upstreamName;
  final List<String> secrets;
}

class _ServerTools {
  const _ServerTools({
    required this.stored,
    this.connection,
    this.tools = const <Map<String, Object?>>[],
    this.error,
    this.pending = false,
  });

  final StoredMcpServer stored;
  final McpUpstreamConnection? connection;
  final List<Map<String, Object?>> tools;
  final Object? error;
  final bool pending;
}
