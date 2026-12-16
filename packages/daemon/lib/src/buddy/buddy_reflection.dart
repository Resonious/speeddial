/// Evidence-driven redundancy detection for warm-cache Buddy reflection turns.
///
/// Instead of prompting Buddy to speculatively memoize facts upfront, the daemon
/// inspects deduplicated `toolCall` events persisted across recent provider
/// sessions in `buddy.db` and flags concrete repetition or heavy unattended
/// proactive work so Buddy can consolidate only what actually recurs.
library;

import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'buddy_store.dart';

/// Minimum distinct tool calls in a single proactive (`heartbeat` / `watcher`)
/// turn to trigger an efficiency reflection pass.
const int kDefaultReflectionHeavyToolThreshold = 8;

/// Default minimum spacing after a reflection turn that acted (ran tools).
const Duration kDefaultReflectionCooldown = Duration(hours: 24);

/// Default minimum spacing after a no-op reflection turn (0 tool calls).
const Duration kDefaultReflectionNoopCooldown = Duration(hours: 4);

/// Minimum distinct sessions required before flagging generic non-discovery
/// command repeats (discovery lookups still trigger at 2 sessions).
const int kDefaultReflectionGenericMinSessions = 3;

/// Maximum number of repeated patterns surfaced in a reflection prompt.
const int kMaxReflectionReportedPatterns = 6;

/// One normalized tool-call pattern observed in the current session and at
/// least one earlier provider session.
class RepeatedToolPattern {
  const RepeatedToolPattern({
    required this.key,
    required this.sample,
    required this.sessionCount,
    required this.totalCount,
    required this.isDiscovery,
  });

  /// Canonical pattern key (e.g. `fetch:https://...`, `mcp_tools:speeddial:...`).
  final String key;

  /// Short verbatim example command or tool invocation from the current session.
  final String sample;

  /// Number of distinct `provider_session_id`s that ran this pattern.
  final int sessionCount;

  /// Total occurrences across those sessions.
  final int totalCount;

  /// True for pure lookup/discovery actions (docs fetch, MCP schema query,
  /// reading `AGENTS.md`/`migrations`/schema files) where even 1 cross-session
  /// repeat is a strong consolidation signal.
  final bool isDiscovery;
}

/// Summary of observed inefficiency attached to a reflection turn.
class BuddyRedundancyReport {
  const BuddyRedundancyReport({
    required this.triggerSource,
    required this.turnToolCallCount,
    required this.isHeavyProactiveTurn,
    required this.repeatedPatterns,
  });

  final BuddyTurnSource triggerSource;
  final int turnToolCallCount;
  final bool isHeavyProactiveTurn;
  final List<RepeatedToolPattern> repeatedPatterns;

  bool get shouldReflect =>
      isHeavyProactiveTurn ||
      repeatedPatterns.any((RepeatedToolPattern p) => p.isDiscovery) ||
      repeatedPatterns.length >= 2;
}

/// Analyzes [recentToolCalls] (from `BuddyStore.listRecentToolCalls`) for the
/// just-completed [currentTurnId] in [currentSessionId] and returns a
/// [BuddyRedundancyReport] when concrete redundancy or heavy proactive work is
/// detected, or `null` otherwise.
BuddyRedundancyReport? analyzeBuddyRedundancy({
  required List<RecordedBuddyToolCall> recentToolCalls,
  required String currentSessionId,
  required String currentTurnId,
  required BuddyTurnSource triggerSource,
  List<BuddyMemo> activeMemos = const <BuddyMemo>[],
  int heavyProactiveToolThreshold = kDefaultReflectionHeavyToolThreshold,
  int genericMinSessions = kDefaultReflectionGenericMinSessions,
}) {
  if (triggerSource == BuddyTurnSource.reflection) return null;
  if (recentToolCalls.isEmpty) return null;

  final String memoText = activeMemos
      .map((BuddyMemo m) => m.content.toLowerCase())
      .join('\n');

  int currentTurnToolCount = 0;
  final Map<String, _PatternBucket> buckets = <String, _PatternBucket>{};

  for (final RecordedBuddyToolCall call in recentToolCalls) {
    if (call.turnId == currentTurnId) {
      currentTurnToolCount += 1;
    }
    final List<_ExtractedPattern> extracted = _extractPatterns(
      call,
      memoText: memoText,
    );
    for (final _ExtractedPattern pat in extracted) {
      final _PatternBucket bucket = buckets.putIfAbsent(
        pat.key,
        () => _PatternBucket(
          key: pat.key,
          sample: pat.sample,
          isDiscovery: pat.isDiscovery,
        ),
      );
      bucket.sessions.add(call.providerSessionId);
      bucket.totalCount += 1;
      if (call.providerSessionId == currentSessionId) {
        bucket.inCurrentSession = true;
        bucket.sample = pat.sample;
      }
      if (pat.isDiscovery) {
        bucket.isDiscovery = true;
      }
    }
  }

  final bool isProactivePolling =
      triggerSource == BuddyTurnSource.heartbeat ||
      triggerSource == BuddyTurnSource.watcher;
  final bool isHeavyProactiveTurn =
      isProactivePolling && currentTurnToolCount >= heavyProactiveToolThreshold;

  final List<RepeatedToolPattern> repeated = <RepeatedToolPattern>[
    for (final _PatternBucket b in buckets.values)
      if (b.inCurrentSession &&
          b.sessions.length >= (b.isDiscovery ? 2 : genericMinSessions))
        RepeatedToolPattern(
          key: b.key,
          sample: b.sample,
          sessionCount: b.sessions.length,
          totalCount: b.totalCount,
          isDiscovery: b.isDiscovery,
        ),
  ]..sort((RepeatedToolPattern a, RepeatedToolPattern b) {
    if (a.isDiscovery != b.isDiscovery) return a.isDiscovery ? -1 : 1;
    final int bySessions = b.sessionCount.compareTo(a.sessionCount);
    if (bySessions != 0) return bySessions;
    return b.totalCount.compareTo(a.totalCount);
  });

  final BuddyRedundancyReport report = BuddyRedundancyReport(
    triggerSource: triggerSource,
    turnToolCallCount: currentTurnToolCount,
    isHeavyProactiveTurn: isHeavyProactiveTurn,
    repeatedPatterns: repeated.take(kMaxReflectionReportedPatterns).toList(),
  );
  return report.shouldReflect ? report : null;
}

class _PatternBucket {
  _PatternBucket({
    required this.key,
    required this.sample,
    required this.isDiscovery,
  });

  final String key;
  String sample;
  bool isDiscovery;
  bool inCurrentSession = false;
  int totalCount = 0;
  final Set<String> sessions = <String>{};
}

class _ExtractedPattern {
  const _ExtractedPattern({
    required this.key,
    required this.sample,
    required this.isDiscovery,
  });

  final String key;
  final String sample;
  final bool isDiscovery;
}

final RegExp _kShellSplit = RegExp(r'\s*(?:&&|\|\||;|\n)\s*');
final RegExp _kHttpUrl = RegExp(r'''https?://[^\s"'<>|)]+''');
final RegExp _kMcpTools = RegExp(
  r'\bfreehand\s+mcp\s+tools\s+([A-Za-z0-9_.-]+)(?:\s+([A-Za-z0-9_.-]+))?',
);
final RegExp _kDocRead = RegExp(
  r'''\b(?:cat|head|tail|sed|less|rg|grep)\b[^\n|]*?\b((?:[\w./~-]+/)?(?:AGENTS\.md|README\.md|CLAUDE\.md|schema\.sql|wrangler\.toml|package\.json|migrations(?:/[^\s;|"']*)?))''',
  caseSensitive: false,
);
final RegExp _kSingleQuoted = RegExp(r"'[^']*'");
final RegExp _kDoubleQuoted = RegExp(r'"(?:\\.|[^"\\])*"');
final RegExp _kIsoDate = RegExp(r'\b\d{4}-\d{2}-\d{2}(?:T[\d:.+-]+Z?)?\b');
final RegExp _kLongHexOrId = RegExp(r'\b[0-9a-fA-F]{8,}\b');
final RegExp _kNumberToken = RegExp(r'\b\d{2,}\b');
final RegExp _kWhitespace = RegExp(r'\s+');

const Set<String> _kIgnoredShellHead = <String>{
  'cd',
  'pwd',
  'ls',
  'date',
  'echo',
  'printf',
  'true',
  'false',
  'export',
  'set',
  'trap',
  'mktemp',
  'mkdir',
  'rm',
  'for',
  'while',
  'if',
  'then',
  'else',
  'fi',
  'done',
  'do',
};

const Set<String> _kScriptRunners = <String>{
  'python',
  'python3',
  'bash',
  'sh',
  'zsh',
  'node',
  'ruby',
  'perl',
  'dart',
};

final RegExp _kLocalAssetToken = RegExp(
  r'^(?:\./)?([A-Za-z0-9_.-]+\.(?:py|sh|md|txt|js|ts|rb|pl|dart|sql|json|yaml|yml))$',
  caseSensitive: false,
);

List<_ExtractedPattern> _extractPatterns(
  RecordedBuddyToolCall call, {
  required String memoText,
}) {
  final Map<String, Object?>? input = call.rawInput;
  final String? shellCommand = _extractShellCommand(input);
  if (shellCommand != null && shellCommand.trim().isNotEmpty) {
    return _extractShellPatterns(shellCommand, memoText: memoText);
  }
  // Non-shell tool calls (e.g., direct MCP tools or file readers).
  final String label = call.title.trim();
  if (label.isEmpty) return const <_ExtractedPattern>[];
  final String? pathArg = _extractPathArg(input);
  if (pathArg != null && pathArg.isNotEmpty) {
    final bool isDoc = _looksLikeDocOrSchemaPath(pathArg);
    return <_ExtractedPattern>[
      _ExtractedPattern(
        key: '${isDoc ? 'doc_read' : 'tool'}:${label.toLowerCase()}:$pathArg',
        sample: _truncate('$label ($pathArg)'),
        isDiscovery: isDoc,
      ),
    ];
  }
  final String norm = _normalizeTokens(label);
  if (norm.length < 4) return const <_ExtractedPattern>[];
  return <_ExtractedPattern>[
    _ExtractedPattern(
      key: 'tool:$norm',
      sample: _truncate(label),
      isDiscovery: false,
    ),
  ];
}

String? _extractShellCommand(Map<String, Object?>? input) {
  if (input == null) return null;
  for (final String k in const <String>['command', 'cmd', 'CommandLine']) {
    final Object? v = input[k];
    if (v is String && v.trim().isNotEmpty) return v;
  }
  return null;
}

String? _extractPathArg(Map<String, Object?>? input) {
  if (input == null) return null;
  for (final String k in const <String>['path', 'Path', 'file', 'uri', 'url']) {
    final Object? v = input[k];
    if (v is String && v.trim().isNotEmpty) return v.trim();
  }
  return null;
}

bool _looksLikeDocOrSchemaPath(String path) {
  final String lower = path.toLowerCase();
  return lower.endsWith('agents.md') ||
      lower.endsWith('readme.md') ||
      lower.endsWith('claude.md') ||
      lower.endsWith('schema.sql') ||
      lower.endsWith('wrangler.toml') ||
      lower.contains('/migrations');
}

List<_ExtractedPattern> _extractShellPatterns(
  String command, {
  required String memoText,
}) {
  final List<_ExtractedPattern> out = <_ExtractedPattern>[];
  final Set<String> seenInCall = <String>{};

  void addPattern(_ExtractedPattern p) {
    if (seenInCall.add(p.key)) out.add(p);
  }

  for (final String rawSegment in command.split(_kShellSplit)) {
    final String segment = rawSegment.trim();
    if (segment.isEmpty) continue;
    // Buddy's own SQLite memory lookups are expected on fresh sessions.
    if (segment.contains('buddy.db') && segment.contains('sqlite3')) {
      continue;
    }

    // 1. Doc / external URL fetch (`curl` / `wget`).
    if (RegExp(r'\b(?:curl|wget)\b').hasMatch(segment)) {
      final Iterable<RegExpMatch> urls = _kHttpUrl.allMatches(segment);
      bool matchedUrl = false;
      for (final RegExpMatch m in urls) {
        final String rawUrl = m.group(0)!;
        final String stripped = rawUrl.split('?').first.split('#').first;
        if (stripped.isEmpty) continue;
        matchedUrl = true;
        addPattern(
          _ExtractedPattern(
            key: 'fetch:$stripped',
            sample: _truncate('curl $stripped'),
            isDiscovery: true,
          ),
        );
      }
      if (matchedUrl) continue;
    }

    // 2. MCP schema discovery (`freehand mcp tools <server> [tool]`).
    final RegExpMatch? mcpTools = _kMcpTools.firstMatch(segment);
    if (mcpTools != null) {
      final String server = mcpTools.group(1)!;
      final String? tool = mcpTools.group(2);
      final String key = tool == null
          ? 'mcp_tools:$server'
          : 'mcp_tools:$server:$tool';
      final String sample = tool == null
          ? 'freehand mcp tools $server'
          : 'freehand mcp tools $server $tool';
      addPattern(
        _ExtractedPattern(key: key, sample: sample, isDiscovery: true),
      );
      continue;
    }

    // 3. Static doc / schema / migration file reads.
    final RegExpMatch? docRead = _kDocRead.firstMatch(segment);
    if (docRead != null) {
      final String target = docRead.group(1)!;
      final String canonicalTarget = target.contains('migrations')
          ? 'migrations'
          : target.split('/').last;
      addPattern(
        _ExtractedPattern(
          key: 'doc_read:$canonicalTarget',
          sample: _truncate(segment.split('|').first.trim()),
          isDiscovery: true,
        ),
      );
      continue;
    }

    // 4. General command pattern (strip pipe post-processing & variable assignments).
    final String primary = segment.split('|').first.trim();
    if (primary.isEmpty) continue;
    // Skip simple variable assignment like `tmp=$(mktemp -d)`.
    if (RegExp(r'^[A-Za-z_][A-Za-z0-9_]*=').hasMatch(primary)) continue;
    final List<String> parts = primary.split(_kWhitespace);
    if (parts.isEmpty) continue;
    final String head = parts.first.split('/').last;
    if (_kIgnoredShellHead.contains(head)) continue;
    // Skip intentional local workspace helper scripts (e.g. `python3 helper.py`,
    // `./check.sh`) and commands referencing files already documented in memos.
    if (_isLocalWorkspaceScript(parts)) continue;
    if (_isConsolidatedInMemos(primary, parts, memoText)) continue;

    final String normalized = _normalizeShellCommand(primary);
    if (normalized.length < 6) continue;
    addPattern(
      _ExtractedPattern(
        key: 'cmd:$normalized',
        sample: _truncate(primary),
        isDiscovery: false,
      ),
    );
  }
  return out;
}

String _normalizeShellCommand(String command) {
  String s = command.trim();
  // Normalize binary path prefix (e.g., `node_modules/.bin/wrangler` -> `wrangler`).
  final int firstSpace = s.indexOf(' ');
  if (firstSpace > 0) {
    final String head = s.substring(0, firstSpace).split('/').last;
    s = '$head${s.substring(firstSpace)}';
  } else {
    s = s.split('/').last;
  }
  s = s.replaceAll(_kSingleQuoted, '<arg>');
  s = s.replaceAll(_kDoubleQuoted, '<arg>');
  s = s.replaceAll(_kIsoDate, '<date>');
  s = s.replaceAll(_kLongHexOrId, '<id>');
  s = s.replaceAll(_kNumberToken, '<n>');
  return s.replaceAll(_kWhitespace, ' ').trim();
}

String _normalizeTokens(String text) {
  return text
      .toLowerCase()
      .replaceAll(_kIsoDate, '<date>')
      .replaceAll(_kLongHexOrId, '<id>')
      .replaceAll(_kNumberToken, '<n>')
      .replaceAll(_kWhitespace, ' ')
      .trim();
}

bool _isLocalWorkspaceScript(List<String> parts) {
  if (parts.isEmpty) return false;
  final String first = parts.first;
  if (first.startsWith('./') && first.length > 2) return true;
  final String head = first.split('/').last;
  if (!_kScriptRunners.contains(head)) return false;
  for (int i = 1; i < parts.length; i++) {
    final String arg = parts[i];
    if (arg == '-c' || arg == '-e' || arg == '-m') return false;
    if (arg == 'run' && head == 'dart') continue;
    if (arg.startsWith('-')) continue;
    final String unquoted = arg.replaceAll('"', '').replaceAll("'", '');
    // Relative script file in the Buddy workspace (no parent traversal, no
    // absolute path).
    if (!unquoted.startsWith('/') &&
        !unquoted.contains('..') &&
        _kLocalAssetToken.hasMatch(unquoted)) {
      return true;
    }
    return false;
  }
  return false;
}

bool _isConsolidatedInMemos(
  String primary,
  List<String> parts,
  String memoText,
) {
  if (memoText.isEmpty) return false;
  final String lowerPrimary = primary.toLowerCase();
  if (lowerPrimary.length >= 8 && memoText.contains(lowerPrimary)) return true;
  for (final String rawToken in parts.skip(1)) {
    final String token = rawToken.replaceAll('"', '').replaceAll("'", '');
    final RegExpMatch? m = _kLocalAssetToken.firstMatch(token);
    if (m != null && memoText.contains(m.group(1)!.toLowerCase())) {
      return true;
    }
  }
  return false;
}

String _truncate(String s, {int max = 140}) {
  final String singleLine = s.replaceAll(_kWhitespace, ' ').trim();
  if (singleLine.length <= max) return singleLine;
  return '${singleLine.substring(0, max - 1)}…';
}
