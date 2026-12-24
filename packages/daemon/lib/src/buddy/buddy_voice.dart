/// Gemini Live Interactions voice calling support for SpeedDial Buddies.
///
/// The daemon acts as the secure control plane for Buddy voice calls:
/// - Keeps `GEMINI_API_KEY` (or `GOOGLE_API_KEY`) strictly daemon-side.
/// - Seeds `gemini-live-duplex-1` (or `gemini-live-1`) silently from
///   `buddy.db` (`messages`, `memos`, `watchers`).
/// - Exposes the Buddy's full SpeedDial + enabled MCP toolset (via an
///   in-process `BuiltInMcpServer` + `LiveMcpProxy` handle) alongside direct
///   read-only `buddy.db` peek tools, memo helpers, and hands-free `end_call`.
/// - Mints interaction-scoped ephemeral tokens so mobile clients establish a
///   direct low-latency WebRTC Opus connection with Google.
/// - Streams and persists the coalesced call transcript back into `buddy.db`
///   so the Buddy's regular harness ingests the call on its next turn.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'buddy_store.dart';

/// Default base URL for Google's Gemini Live Interactions API (`v1beta`).
const String kGeminiLiveInteractionsBaseUrl =
    'https://generativelanguage.googleapis.com/v1beta';

/// Soft tool budget kept comfortably below Gemini Live's 128-tool cap so
/// real-time constrained decoding stays responsive.
const int kMaxGeminiVoiceTools = 100;

/// Maximum UTF-8 bytes returned for a single voice tool result (safely below
/// WebRTC's ~64 KiB SCTP DataChannel message ceiling).
const int kMaxVoiceToolOutputBytes = 24 * 1024;

/// Maximum UTF-8 bytes included in the silent conversation history seed.
const int kMaxVoiceSeedBytes = 14 * 1024;

/// Maximum time a single voice tool invocation may run before returning a
/// timeout error to keep within Duplex's 20-second tool window.
const Duration kVoiceToolTimeout = Duration(seconds: 18);

/// Default inactivity timeout before an abandoned voice call is finalized
/// automatically by the daemon's orphan sweeper.
const Duration kDefaultVoiceOrphanTimeout = Duration(minutes: 30);

/// Injectable HTTP POST transport for Gemini Live Interactions REST calls.
typedef GeminiVoiceHttpPost =
    Future<({int statusCode, String body})> Function(
      Uri uri, {
      required Map<String, String> headers,
      required String body,
    });

/// Handle wrapping an in-process `BuiltInMcpServer` + `LiveMcpProxy` scoped to
/// a single Buddy voice call.
class BuddyVoiceMcpHandle {
  const BuddyVoiceMcpHandle({
    required this.listTools,
    required this.callTool,
    required this.close,
  });

  final Future<Map<String, Object?>> Function({bool waitFull}) listTools;
  final Future<Map<String, Object?>> Function(
    String name,
    Map<String, Object?> arguments,
  )
  callTool;
  final Future<void> Function() close;
}

/// Factory supplied by `SpeedDialServer` to open an in-process MCP bridge
/// exposing every SpeedDial Buddy tool and enabled MCP server for [buddy].
typedef BuddyVoiceMcpFactory = BuddyVoiceMcpHandle Function(Buddy buddy);

/// Lightweight REST client for Google's Gemini Live Interactions API.
class GeminiLiveInteractionsClient {
  GeminiLiveInteractionsClient({
    String baseUrl = kGeminiLiveInteractionsBaseUrl,
    GeminiVoiceHttpPost? httpPost,
    Duration requestTimeout = const Duration(seconds: 20),
  }) : _baseUrl = baseUrl.endsWith('/')
           ? baseUrl.substring(0, baseUrl.length - 1)
           : baseUrl,
       _httpPost = httpPost, // ignore: prefer_initializing_formals
       _requestTimeout = requestTimeout; // ignore: prefer_initializing_formals

  final String _baseUrl;
  final GeminiVoiceHttpPost? _httpPost;
  final Duration _requestTimeout;

  /// Creates a `store: false` Live Interaction and returns its normalized ID.
  ///
  /// Background context (prior chat history, watchers, memos) is carried inside
  /// [systemInstruction] rather than `input` so `gemini-live-duplex-1` never
  /// treats seeded history as an unanswered user turn on WebRTC connect.
  Future<String> createInteraction({
    required String apiKey,
    required String model,
    required String systemInstruction,
    String silentSeed = '',
    required List<Map<String, Object?>> tools,
    required String voice,
    String language = 'en-US',
    String thinkingLevel = 'medium',
  }) async {
    final Map<String, Object?> payload = <String, Object?>{
      'model': model,
      'store': false,
      'system_instruction': systemInstruction,
      if (silentSeed.trim().isNotEmpty) ...<String, Object?>{
        'input': silentSeed,
        'input_mode': 'silent',
      },
      if (tools.isNotEmpty) 'tools': tools,
      'generation_config': <String, Object?>{
        'thinking_level': thinkingLevel,
        'speech_config': <Map<String, Object?>>[
          <String, Object?>{'voice': voice, 'language': language},
        ],
      },
    };
    final Uri uri = Uri.parse('$_baseUrl/interactions');
    final Map<String, Object?> response = await _postJson(
      uri,
      apiKey: apiKey,
      body: payload,
      operation: 'create Gemini Live interaction',
    );
    final String? rawId = response['id'] as String?;
    if (rawId == null || rawId.trim().isEmpty) {
      throw DaemonError(
        kErrAgentProcess,
        'Gemini Live interaction response missing interaction id',
      );
    }
    return normalizeInteractionId(rawId);
  }

  /// Mints an interaction-scoped ephemeral auth token (`auth_tokens/...`) so
  /// mobile clients never receive the daemon's master API key.
  Future<String> mintAuthToken({
    required String apiKey,
    required String interactionId,
  }) async {
    final String bareId = normalizeInteractionId(interactionId);
    final Uri uri = Uri.parse(
      '$_baseUrl/interactions/${Uri.encodeComponent(bareId)}/auth_tokens',
    );
    final Map<String, Object?> response = await _postJson(
      uri,
      apiKey: apiKey,
      body: const <String, Object?>{},
      operation: 'mint Gemini Live auth token',
    );
    final String? token =
        (response['auth_token'] as String?) ?? (response['token'] as String?);
    if (token == null || token.trim().isEmpty) {
      throw DaemonError(
        kErrAgentProcess,
        'Gemini Live auth token response missing auth_token',
      );
    }
    return token.trim();
  }

  /// Returns the `:webrtc` SDP negotiation endpoint for [interactionId].
  String webrtcUrlFor(String interactionId) {
    final String bareId = normalizeInteractionId(interactionId);
    return '$_baseUrl/interactions/${Uri.encodeComponent(bareId)}:webrtc';
  }

  /// Strips any leading `interactions/` resource prefix from [rawId].
  static String normalizeInteractionId(String rawId) {
    final String trimmed = rawId.trim();
    if (trimmed.startsWith('interactions/')) {
      return trimmed.substring('interactions/'.length);
    }
    return trimmed;
  }

  Future<Map<String, Object?>> _postJson(
    Uri uri, {
    required String apiKey,
    required Map<String, Object?> body,
    required String operation,
  }) async {
    final Map<String, String> headers = <String, String>{
      'Content-Type': 'application/json',
      'x-goog-api-key': apiKey,
    };
    final String encoded = jsonEncode(body);
    final ({int statusCode, String body}) res;
    try {
      res = await (_httpPost ?? _defaultHttpPost)(
        uri,
        headers: headers,
        body: encoded,
      ).timeout(_requestTimeout);
    } on TimeoutException {
      throw DaemonError(
        kErrAgentProcess,
        'Timed out trying to $operation',
      );
    } on Object catch (error) {
      if (error is DaemonError) rethrow;
      throw DaemonError(
        kErrAgentProcess,
        'Failed to $operation: $error',
      );
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final String detail = _extractApiErrorMessage(res.body);
      throw DaemonError(
        kErrAgentProcess,
        'Failed to $operation (HTTP ${res.statusCode}): $detail',
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(res.body);
    } on FormatException {
      throw DaemonError(
        kErrAgentProcess,
        'Failed to $operation: invalid JSON response',
      );
    }
    if (decoded is! Map) {
      throw DaemonError(
        kErrAgentProcess,
        'Failed to $operation: unexpected JSON payload',
      );
    }
    return decoded.cast<String, Object?>();
  }

  Future<({int statusCode, String body})> _defaultHttpPost(
    Uri uri, {
    required Map<String, String> headers,
    required String body,
  }) async {
    final HttpClient client = HttpClient()..connectionTimeout = _requestTimeout;
    try {
      final HttpClientRequest req = await client.postUrl(uri);
      headers.forEach(req.headers.set);
      req.add(utf8.encode(body));
      final HttpClientResponse response = await req.close();
      final String responseBody = await utf8.decoder.bind(response).join();
      return (statusCode: response.statusCode, body: responseBody);
    } finally {
      client.close(force: true);
    }
  }

  static String _extractApiErrorMessage(String rawBody) {
    final String trimmed = rawBody.trim();
    if (trimmed.isEmpty) return 'empty error body';
    try {
      final Object? decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final Object? err = decoded['error'];
        if (err is Map && err['message'] is String) {
          return (err['message'] as String).trim();
        }
        if (decoded['message'] is String) {
          return (decoded['message'] as String).trim();
        }
      }
    } on Object {
      // Fall through to raw snippet.
    }
    return trimmed.length > 300 ? '${trimmed.substring(0, 300)}…' : trimmed;
  }
}

/// Resolves a Gemini API key from daemon-managed environment first, falling
/// back to the process environment.
String? resolveGeminiApiKey({
  required Map<String, String> daemonEnvironment,
  Map<String, String>? processEnvironment,
}) {
  final Map<String, String> procEnv =
      processEnvironment ?? Platform.environment;
  for (final String name in const <String>[
    'GEMINI_API_KEY',
    'GOOGLE_API_KEY',
  ]) {
    final String? managed = daemonEnvironment[name]?.trim();
    if (managed != null && managed.isNotEmpty) return managed;
    final String? proc = procEnv[name]?.trim();
    if (proc != null && proc.isNotEmpty) return proc;
  }
  return null;
}

/// Direct Buddy DB & call-control function declarations exposed alongside
/// SpeedDial's built-in + managed MCP tools during a voice call.
const List<Map<String, Object?>> kBuddyVoiceLocalTools = <Map<String, Object?>>[
  <String, Object?>{
    'name': 'search_buddy_messages',
    'description':
        'Full-text search older messages in this Buddy conversation history '
        '(buddy.db messages_fts).',
    'inputSchema': <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'query': <String, Object?>{
          'type': 'string',
          'description': 'Search query words or phrase.',
        },
        'limit': <String, Object?>{
          'type': 'integer',
          'description': 'Max matching messages to return (1-30, default 10).',
        },
      },
      'required': <String>['query'],
    },
  },
  <String, Object?>{
    'name': 'get_buddy_messages',
    'description':
        'Read chronological messages from this Buddy conversation history, '
        'optionally paging older than before_id.',
    'inputSchema': <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'before_id': <String, Object?>{
          'type': 'integer',
          'description': 'Return messages with id < before_id.',
        },
        'limit': <String, Object?>{
          'type': 'integer',
          'description': 'Number of messages to return (1-50, default 15).',
        },
      },
    },
  },
  <String, Object?>{
    'name': 'list_buddy_tables',
    'description':
        'List SQLite tables and schemas in buddy.db (including custom tables '
        'created by the Buddy harness).',
    'inputSchema': <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{},
    },
  },
  <String, Object?>{
    'name': 'query_buddy_db',
    'description':
        'Run a read-only SELECT query against buddy.db to inspect memos, '
        'messages, watchers, turns, or custom tables.',
    'inputSchema': <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'sql': <String, Object?>{
          'type': 'string',
          'description': 'Read-only SQLite SELECT statement.',
        },
        'max_rows': <String, Object?>{
          'type': 'integer',
          'description': 'Maximum rows to return (1-100, default 30).',
        },
      },
      'required': <String>['sql'],
    },
  },
  <String, Object?>{
    'name': 'upsert_memo',
    'description':
        'Save or update a pinned working-memory memo in buddy.db so both '
        'future calls and the Buddy harness remember it.',
    'inputSchema': <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'content': <String, Object?>{
          'type': 'string',
          'description': 'Concise memo text (1-1000 characters).',
        },
        'key': <String, Object?>{
          'type': 'string',
          'description': 'Optional unique key to upsert by.',
        },
        'id': <String, Object?>{
          'type': 'integer',
          'description': 'Optional existing memo id to update.',
        },
        'expires_at': <String, Object?>{
          'type': 'string',
          'description': 'Optional ISO-8601 UTC expiration timestamp.',
        },
      },
      'required': <String>['content'],
    },
  },
  <String, Object?>{
    'name': 'delete_memo',
    'description': 'Delete a pinned memo from buddy.db by id.',
    'inputSchema': <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'memo_id': <String, Object?>{
          'type': 'integer',
          'description': 'Memo id to delete.',
        },
      },
      'required': <String>['memo_id'],
    },
  },
  <String, Object?>{
    'name': 'list_watchers',
    'description':
        'List background watcher scripts configured for this Buddy and their '
        'latest status/output.',
    'inputSchema': <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{},
    },
  },
  <String, Object?>{
    'name': 'end_call',
    'description':
        'End the active voice call cleanly when the user says goodbye or asks '
        'to hang up.',
    'inputSchema': <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'reason': <String, Object?>{
          'type': 'string',
          'description': 'Optional short reason (e.g. user said goodbye).',
        },
      },
    },
  },
];

/// Names of local Buddy voice tools handled directly rather than through MCP.
final Set<String> kBuddyVoiceLocalToolNames = <String>{
  for (final Map<String, Object?> tool in kBuddyVoiceLocalTools)
    tool['name']! as String,
};

/// Sanitizes an arbitrary MCP JSON Schema into the subset accepted by Gemini
/// Live Interactions function declarations.
Map<String, Object?> sanitizeGeminiToolParameters(
  Map<String, Object?>? rawSchema,
) {
  if (rawSchema == null || rawSchema.isEmpty) {
    return <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{},
    };
  }
  final Map<String, Map<String, Object?>> defs =
      <String, Map<String, Object?>>{};
  for (final String defKey in const <String>[r'$defs', 'definitions']) {
    final Object? rawDefs = rawSchema[defKey];
    if (rawDefs is Map) {
      rawDefs.forEach((Object? key, Object? value) {
        if (key is String && value is Map) {
          defs[key] = value.cast<String, Object?>();
        }
      });
    }
  }
  final Map<String, Object?> sanitized = _sanitizeSchemaNode(
    rawSchema,
    defs: defs,
    visitedRefs: <String>{},
    depth: 0,
  );
  sanitized['type'] = 'object';
  if (sanitized['properties'] is! Map) {
    sanitized['properties'] = <String, Object?>{};
  }
  return sanitized;
}

Map<String, Object?> _sanitizeSchemaNode(
  Map<String, Object?> node, {
  required Map<String, Map<String, Object?>> defs,
  required Set<String> visitedRefs,
  required int depth,
}) {
  if (depth > 12) {
    return <String, Object?>{'type': 'string'};
  }
  // Resolve simple local $ref pointers (e.g. "#/$defs/Foo").
  final Object? rawRef = node[r'$ref'];
  if (rawRef is String && rawRef.startsWith('#/')) {
    final String refName = rawRef.split('/').last;
    final Map<String, Object?>? target = defs[refName];
    if (target != null && visitedRefs.add(refName)) {
      try {
        final Map<String, Object?> merged = <String, Object?>{
          ...target,
          if (node['description'] is String) 'description': node['description'],
        };
        return _sanitizeSchemaNode(
          merged,
          defs: defs,
          visitedRefs: visitedRefs,
          depth: depth + 1,
        );
      } finally {
        visitedRefs.remove(refName);
      }
    }
    return <String, Object?>{
      'type': 'string',
      if (node['description'] is String) 'description': node['description'],
    };
  }

  // Flatten simple anyOf / oneOf unions by choosing the first non-null branch.
  for (final String unionKey in const <String>['anyOf', 'oneOf']) {
    final Object? rawUnion = node[unionKey];
    if (rawUnion is List && rawUnion.isNotEmpty) {
      Map<String, Object?>? chosen;
      for (final Object? branch in rawUnion) {
        if (branch is! Map) continue;
        final Map<String, Object?> map = branch.cast<String, Object?>();
        if (map['type'] == 'null') continue;
        chosen = map;
        break;
      }
      if (chosen != null) {
        final Map<String, Object?> merged = <String, Object?>{
          ...chosen,
          if (node['description'] is String && chosen['description'] == null)
            'description': node['description'],
        };
        return _sanitizeSchemaNode(
          merged,
          defs: defs,
          visitedRefs: visitedRefs,
          depth: depth + 1,
        );
      }
    }
  }

  String? resolvedType;
  final Object? rawType = node['type'];
  if (rawType is String && rawType != 'null') {
    resolvedType = rawType;
  } else if (rawType is List) {
    for (final Object? entry in rawType) {
      if (entry is String && entry != 'null') {
        resolvedType = entry;
        break;
      }
    }
  }
  if (resolvedType == null) {
    if (node['properties'] is Map) {
      resolvedType = 'object';
    } else if (node['items'] != null) {
      resolvedType = 'array';
    } else if (node['enum'] is List) {
      resolvedType = 'string';
    } else {
      resolvedType = 'string';
    }
  }

  final Map<String, Object?> out = <String, Object?>{'type': resolvedType};
  final Object? description = node['description'];
  if (description is String && description.trim().isNotEmpty) {
    out['description'] = _truncateText(description.trim(), 512);
  }

  if (node['enum'] is List) {
    final List<Object?> rawEnum = node['enum']! as List<Object?>;
    final List<String> enumValues = <String>[
      for (final Object? item in rawEnum)
        if (item != null) item.toString(),
    ];
    if (enumValues.isNotEmpty && resolvedType == 'string') {
      out['enum'] = enumValues;
    }
  }

  if (resolvedType == 'object') {
    final Map<String, Object?> cleanProps = <String, Object?>{};
    final Object? rawProps = node['properties'];
    if (rawProps is Map) {
      rawProps.forEach((Object? key, Object? value) {
        if (key is String && value is Map) {
          cleanProps[key] = _sanitizeSchemaNode(
            value.cast<String, Object?>(),
            defs: defs,
            visitedRefs: visitedRefs,
            depth: depth + 1,
          );
        }
      });
    }
    out['properties'] = cleanProps;
    final Object? rawRequired = node['required'];
    if (rawRequired is List) {
      final List<String> requiredKeys = <String>[
        for (final Object? key in rawRequired)
          if (key is String && cleanProps.containsKey(key)) key,
      ];
      if (requiredKeys.isNotEmpty) {
        out['required'] = requiredKeys;
      }
    }
  } else if (resolvedType == 'array') {
    final Object? rawItems = node['items'];
    if (rawItems is Map) {
      out['items'] = _sanitizeSchemaNode(
        rawItems.cast<String, Object?>(),
        defs: defs,
        visitedRefs: visitedRefs,
        depth: depth + 1,
      );
    } else {
      out['items'] = <String, Object?>{'type': 'string'};
    }
  }

  return out;
}

/// Converts a list of MCP-style tool descriptors into Gemini Live Interactions
/// `type: "function"` tool declarations, respecting [maxTools].
({
  List<Map<String, Object?>> declarations,
  List<String> deferredNames,
  Set<String> declaredNames,
})
buildGeminiVoiceToolDeclarations({
  required List<Map<String, Object?>> localTools,
  required List<Map<String, Object?>> mcpTools,
  int maxTools = kMaxGeminiVoiceTools,
}) {
  final List<Map<String, Object?>> declarations = <Map<String, Object?>>[];
  final Set<String> declaredNames = <String>{};
  final List<String> deferredNames = <String>[];

  void addTool(Map<String, Object?> raw) {
    final String? name = raw['name'] as String?;
    if (name == null || name.trim().isEmpty) return;
    if (!declaredNames.add(name)) return;
    final String description = (raw['description'] as String? ?? '').trim();
    final Object? rawSchema = raw['inputSchema'];
    final Map<String, Object?>? schemaMap = rawSchema is Map
        ? rawSchema.cast<String, Object?>()
        : null;
    declarations.add(<String, Object?>{
      'type': 'function',
      'name': name,
      if (description.isNotEmpty)
        'description': _truncateText(description, 1024),
      'parameters': sanitizeGeminiToolParameters(schemaMap),
    });
  }

  // Always include direct Buddy DB + call tools first.
  for (final Map<String, Object?> tool in localTools) {
    addTool(tool);
  }

  // Split MCP tools into built-in SpeedDial tools (no `__` server qualifier)
  // vs managed upstream MCP tools (`<server>__<tool>`).
  final List<Map<String, Object?>> builtInMcp = <Map<String, Object?>>[];
  final List<Map<String, Object?>> managedMcp = <Map<String, Object?>>[];
  for (final Map<String, Object?> tool in mcpTools) {
    final String name = tool['name'] as String? ?? '';
    if (name.contains('__')) {
      managedMcp.add(tool);
    } else {
      builtInMcp.add(tool);
    }
  }

  for (final Map<String, Object?> tool in builtInMcp) {
    addTool(tool);
  }

  final int remainingBudget = maxTools - declarations.length;
  if (managedMcp.length <= remainingBudget) {
    for (final Map<String, Object?> tool in managedMcp) {
      addTool(tool);
    }
  } else {
    // Keep the top-level catalog under the tool cap; Duplex can inspect and
    // invoke any managed upstream tool via discover_mcp_tools + call_mcp_tool.
    for (final Map<String, Object?> tool in managedMcp) {
      final String name = tool['name'] as String? ?? '';
      if (name.isNotEmpty) deferredNames.add(name);
    }
  }

  return (
    declarations: declarations,
    deferredNames: deferredNames,
    declaredNames: declaredNames,
  );
}

/// Builds the voice-optimized `system_instruction` for a Buddy call,
/// optionally including read-only background history/watchers and any in-call
/// transcript accumulated before a temporary network reconnect.
String buildBuddyVoiceSystemInstruction({
  required Buddy buddy,
  required List<BuddyMemo> memos,
  List<BuddyMessageRecord> recentMessages = const <BuddyMessageRecord>[],
  List<BuddyWatcher> watchers = const <BuddyWatcher>[],
  List<BuddyVoiceTranscriptSegment> inCallTranscript =
      const <BuddyVoiceTranscriptSegment>[],
  List<String> deferredMcpTools = const <String>[],
  List<String> mcpWarnings = const <String>[],
  required DateTime now,
}) {
  final StringBuffer out = StringBuffer()
    ..writeln(
      'You are "${buddy.name}", the user\'s SpeedDial Buddy on a live voice call '
      '(UTC ${_shortIso(now)}).',
    );
  if (buddy.persona.trim().isNotEmpty) {
    out
      ..writeln()
      ..writeln(buddy.persona.trim());
  }
  out
    ..writeln()
    ..writeln('Voice call rules & style:')
    ..writeln(
      '- When the call connects, stay completely silent and wait for the user '
      'to address you. Do NOT speak unprompted, do NOT greet unless spoken to, '
      'and do NOT run tools or start investigations on your own.',
    )
    ..writeln(
      '- Ignore overheard background speech, side conversations between other '
      'people, and ambient noise that are not clearly directed at you.',
    )
    ..writeln(
      '- Be completely transparent about your actions: NEVER deny, hide, or '
      'brush off a tool call or investigation you ran. If the user asks what '
      'you are doing or why you called a tool, answer plainly and honestly.',
    )
    ..writeln(
      '- The user is typically walking hands-free with earbuds and their phone '
      'screen off. Speak naturally, concisely, and conversationally — never '
      'read raw markdown, tables, file paths, or JSON aloud unless asked.',
    )
    ..writeln(
      '- Keep answers tight and easy to follow by ear; offer to dig deeper '
      'instead of lecturing.',
    )
    ..writeln(
      '- Before calling a slower external tool or kicking off a session, say a '
      'brief natural cue if helpful, and keep chatting while tools run.',
    )
    ..writeln(
      '- When the user says goodbye or asks to hang up, say a short farewell '
      'and call `end_call`.',
    )
    ..writeln()
    ..writeln('Capabilities during this call:')
    ..writeln(
      '- Memory & Buddy DB: use `search_buddy_messages`, `get_buddy_messages`, '
      '`list_buddy_tables`, `query_buddy_db` (read-only SQL), `upsert_memo`, '
      '`delete_memo`, and `list_watchers`.',
    )
    ..writeln(
      '- SpeedDial sessions: use `search_projects`, `search_sessions`, '
      '`read_session_transcript`, `start_session`, and `send_session_message` '
      'to inspect or delegate coding/shell work into regular SpeedDial '
      'sessions (which wake your text harness automatically when finished).',
    )
    ..writeln(
      '- Integrations: all MCP servers enabled for this Buddy are available '
      'directly as tools or via `discover_mcp_tools` and `call_mcp_tool`. '
      'Always check `discover_mcp_tools` before saying an integration is '
      'unavailable.',
    );

  if (deferredMcpTools.isNotEmpty) {
    final Set<String> servers = <String>{
      for (final String name in deferredMcpTools)
        if (name.contains('__')) name.split('__').first,
    };
    out
      ..writeln()
      ..writeln(
        'Additional MCP integrations available via `discover_mcp_tools` / '
        '`call_mcp_tool` (${deferredMcpTools.length} tools across '
        '${servers.join(', ')}).',
      );
  }
  if (mcpWarnings.isNotEmpty) {
    out
      ..writeln()
      ..writeln(
        'Note: some MCP integrations were still initializing at call start; '
        'call `discover_mcp_tools` to retry them if needed.',
      );
  }

  if (memos.isNotEmpty) {
    out
      ..writeln()
      ..writeln('Pinned memos:');
    int count = 0;
    int bytes = 0;
    for (final BuddyMemo memo in memos) {
      if (count >= kMaxBuddyMemos) break;
      final String keyPrefix =
          memo.key != null && memo.key!.isNotEmpty ? '[${memo.key}] ' : '';
      final String line = '- (#${memo.id}) $keyPrefix${memo.content}\n';
      final int lineBytes = utf8.encode(line).length;
      if (bytes + lineBytes > kMaxBuddyMemosBytes) break;
      out.write(line);
      bytes += lineBytes;
      count++;
    }
  }

  final bool hasBackground =
      recentMessages.isNotEmpty ||
      watchers.any((BuddyWatcher w) => w.enabled) ||
      inCallTranscript.isNotEmpty;
  if (hasBackground) {
    final String background = buildBuddyVoiceSilentSeed(
      buddy: buddy,
      recentMessages: recentMessages,
      watchers: watchers,
      inCallTranscript: inCallTranscript,
    );
    if (background.isNotEmpty) {
      out
        ..writeln()
        ..writeln(
          '=== READ-ONLY BACKGROUND CONTEXT (ALREADY HAPPENED BEFORE NOW) ===',
        )
        ..writeln(
          'Everything below is past reference memory only. Do NOT reply to, '
          'investigate, follow up on, or call tools for any item below unless '
          'the user explicitly asks about it aloud during this call.',
        )
        ..writeln()
        ..writeln(background)
        ..writeln('=== END READ-ONLY BACKGROUND CONTEXT ===');
    }
  }

  return out.toString().trimRight();
}

/// Builds the silent create-time context seed (`input` + `input_mode: "silent"`)
/// containing recent conversation history, active watchers, and (on dead-zone
/// recovery) the transcript accumulated so far during the current call.
String buildBuddyVoiceSilentSeed({
  required Buddy buddy,
  required List<BuddyMessageRecord> recentMessages,
  required List<BuddyWatcher> watchers,
  List<BuddyVoiceTranscriptSegment> inCallTranscript =
      const <BuddyVoiceTranscriptSegment>[],
}) {
  final StringBuffer out = StringBuffer();
  if (recentMessages.isNotEmpty) {
    out.writeln(
      'Recent Buddy chat history before this voice call (oldest to newest):',
    );
    for (final BuddyMessageRecord msg in recentMessages) {
      final String who = msg.role == 'user' ? 'User' : buddy.name;
      final String content = _truncateText(msg.content.trim(), 900);
      if (content.isEmpty) continue;
      out.writeln('[#${msg.id}, ${_shortIso(msg.createdAt)}] $who: $content');
    }
  } else {
    out.writeln('No prior chat history with the user yet.');
  }

  final List<BuddyWatcher> enabledWatchers = watchers
      .where((BuddyWatcher w) => w.enabled)
      .toList(growable: false);
  if (enabledWatchers.isNotEmpty) {
    out
      ..writeln()
      ..writeln('Active watchers:');
    for (final BuddyWatcher w in enabledWatchers.take(10)) {
      final String approval = w.approved ? 'approved' : 'awaiting approval';
      out.writeln('- ${w.name} ($approval)');
    }
  }

  if (inCallTranscript.isNotEmpty) {
    out
      ..writeln()
      ..writeln(
        'Voice call transcript so far before temporary network reconnect '
        '(continue seamlessly without repeating yourself):',
      );
    for (final ({String speaker, String text}) turn
        in coalesceVoiceTranscript(inCallTranscript)) {
      final String who = turn.speaker == 'user' ? 'User' : buddy.name;
      out.writeln('$who: ${turn.text}');
    }
  }

  return _truncateUtf8Tail(out.toString().trim(), kMaxVoiceSeedBytes);
}

/// Coalesces streaming/overlapping transcript segments into clean consecutive
/// speaker turns, deduplicating by segment id while preserving order.
List<({String speaker, String text})> coalesceVoiceTranscript(
  List<BuddyVoiceTranscriptSegment> segments,
) {
  final Map<String, BuddyVoiceTranscriptSegment> deduped =
      <String, BuddyVoiceTranscriptSegment>{};
  final List<String> order = <String>[];
  for (final BuddyVoiceTranscriptSegment seg in segments) {
    final String text = seg.text.trim();
    if (text.isEmpty) continue;
    final String key = seg.id.trim().isEmpty
        ? 'anon-${order.length}'
        : seg.id.trim();
    if (!deduped.containsKey(key)) {
      order.add(key);
    }
    deduped[key] = BuddyVoiceTranscriptSegment(
      id: key,
      speaker: seg.speaker == 'user' ? 'user' : 'buddy',
      text: text,
      timestamp: seg.timestamp,
    );
  }

  final List<({String speaker, String text})> turns =
      <({String speaker, String text})>[];
  for (final String key in order) {
    final BuddyVoiceTranscriptSegment seg = deduped[key]!;
    if (turns.isNotEmpty && turns.last.speaker == seg.speaker) {
      final ({String speaker, String text}) prev = turns.removeLast();
      turns.add((speaker: prev.speaker, text: '${prev.text} ${seg.text}'));
    } else {
      turns.add((speaker: seg.speaker, text: seg.text));
    }
  }
  return turns;
}

/// Formats a finished voice call into a clean `messages` row for `buddy.db`
/// (searchable via `messages_fts` and readable by the Buddy's regular harness).
String formatVoiceCallMessage({
  required String buddyName,
  required String model,
  required Duration duration,
  required List<({String speaker, String text})> turns,
  String? reason,
}) {
  final StringBuffer out = StringBuffer()
    ..writeln(
      '[Voice call · ${formatVoiceDuration(duration)} · $model'
      '${reason != null && reason.trim().isNotEmpty ? ' · ${reason.trim()}' : ''}]',
    );
  if (turns.isEmpty) {
    out.write('(No speech captured.)');
    return out.toString();
  }
  out.writeln();
  for (final ({String speaker, String text}) turn in turns) {
    final String who = turn.speaker == 'user' ? 'User' : buddyName;
    out.writeln('$who: ${turn.text}');
  }
  return out.toString().trimRight();
}

/// Formats timeline detail lines for the collapsible voice call card.
List<String> formatVoiceCallActivityDetails({
  required String buddyName,
  required List<({String speaker, String text})> turns,
  int toolCallsRun = 0,
}) {
  final List<String> lines = <String>[
    if (toolCallsRun > 0)
      'Ran $toolCallsRun ${toolCallsRun == 1 ? 'tool' : 'tools'} during call',
  ];
  for (final ({String speaker, String text}) turn in turns) {
    final String who = turn.speaker == 'user' ? 'You' : buddyName;
    lines.add('$who: ${turn.text}');
  }
  if (lines.isEmpty) {
    lines.add('No transcript captured.');
  }
  return lines;
}

/// Formats a duration compactly (`42s`, `4m 12s`, `1h 05m`).
String formatVoiceDuration(Duration duration) {
  final int totalSeconds = duration.inSeconds < 0 ? 0 : duration.inSeconds;
  if (totalSeconds < 60) return '${totalSeconds}s';
  final int minutes = totalSeconds ~/ 60;
  final int seconds = totalSeconds % 60;
  if (minutes < 60) {
    return seconds == 0 ? '${minutes}m' : '${minutes}m ${seconds}s';
  }
  final int hours = minutes ~/ 60;
  final int remMinutes = minutes % 60;
  return '${hours}h ${remMinutes.toString().padLeft(2, '0')}m';
}

/// Converts an MCP `tools/call` result map into bounded plain text for Gemini's
/// `function_result.result`.
({String output, bool isError}) formatMcpToolResultForVoice(
  Map<String, Object?> rawResult,
) {
  final bool isError = rawResult['isError'] == true;
  final Object? rawContent = rawResult['content'];
  final StringBuffer out = StringBuffer();
  if (rawContent is List) {
    for (final Object? entry in rawContent) {
      if (entry is! Map) continue;
      final Map<String, Object?> block = entry.cast<String, Object?>();
      final String type = block['type'] as String? ?? 'text';
      if (type == 'text' && block['text'] is String) {
        if (out.isNotEmpty) out.writeln();
        out.write(block['text'] as String);
      } else if (type == 'image') {
        if (out.isNotEmpty) out.writeln();
        out.write('[Image content returned (${block['mimeType'] ?? 'image'})]');
      } else if (type == 'resource' && block['resource'] is Map) {
        final Map<String, Object?> res = (block['resource']! as Map)
            .cast<String, Object?>();
        if (out.isNotEmpty) out.writeln();
        if (res['text'] is String) {
          out.write(res['text'] as String);
        } else {
          out.write('[Resource: ${res['uri'] ?? 'embedded'}]');
        }
      } else {
        if (out.isNotEmpty) out.writeln();
        out.write(jsonEncode(block));
      }
    }
  }
  if (out.isEmpty) {
    out.write(jsonEncode(rawResult));
  }
  return (
    output: boundVoiceToolOutput(out.toString()),
    isError: isError,
  );
}

/// Truncates a tool response string cleanly within [kMaxVoiceToolOutputBytes].
String boundVoiceToolOutput(
  String text, {
  int maxBytes = kMaxVoiceToolOutputBytes,
}) {
  final List<int> bytes = utf8.encode(text);
  if (bytes.length <= maxBytes) return text;
  const String suffix = '\n…[truncated for voice response]';
  final int target = maxBytes - utf8.encode(suffix).length;
  if (target <= 0) return suffix;
  int end = target;
  while (end > 0 && (bytes[end] & 0xC0) == 0x80) {
    end -= 1;
  }
  return '${utf8.decode(bytes.sublist(0, end), allowMalformed: true)}$suffix';
}

String _truncateText(String text, int maxChars) {
  if (text.length <= maxChars) return text;
  return '${text.substring(0, maxChars - 1)}…';
}

String _truncateUtf8Tail(String text, int maxBytes) {
  final List<int> bytes = utf8.encode(text);
  if (bytes.length <= maxBytes) return text;
  const String prefix = '…[earlier context truncated]\n';
  final int keepBytes = maxBytes - utf8.encode(prefix).length;
  if (keepBytes <= 0) return text;
  int start = bytes.length - keepBytes;
  while (start < bytes.length && (bytes[start] & 0xC0) == 0x80) {
    start += 1;
  }
  return '$prefix${utf8.decode(bytes.sublist(start), allowMalformed: true)}';
}

String _shortIso(DateTime dt) {
  final DateTime u = dt.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${u.year}-${two(u.month)}-${two(u.day)}T'
      '${two(u.hour)}:${two(u.minute)}:${two(u.second)}Z';
}
