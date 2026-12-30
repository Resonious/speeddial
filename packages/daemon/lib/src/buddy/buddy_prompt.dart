/// Concise prompt builders and quiet-hours utilities for Buddy sessions.
library;

import 'dart:convert';

import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'buddy_reflection.dart';
import 'buddy_store.dart';

/// Describes a watcher firing batched into a Buddy activation turn.
class FiredWatcherEvent {
  const FiredWatcherEvent({
    required this.watcherId,
    required this.watcherName,
    required this.exitCode,
    required this.stdout,
    required this.firedAt,
  });

  final String watcherId;
  final String watcherName;
  final int exitCode;
  final String stdout;
  final DateTime firedAt;
}

/// Describes a completed/failed turn on a regular SpeedDial session started by
/// this Buddy.
class SubSessionFinishedEvent {
  const SubSessionFinishedEvent({
    required this.sessionId,
    required this.projectId,
    required this.title,
    required this.outcome,
    required this.finishedAt,
    this.projectName,
    this.finalText,
    this.errorMessage,
  });

  final String sessionId;
  final String projectId;
  final String? projectName;
  final String title;

  /// `'completed'`, `'cancelled'`, or `'error'`.
  final String outcome;
  final String? finalText;
  final String? errorMessage;
  final DateTime finishedAt;
}

/// Builds the brief Buddy system prompt containing identity, SQLite schema
/// contract, reply rules, and any active pinned notes.
///
/// Delivered natively at session boot on harnesses that support system-prompt
/// appends (Claude, Codex, Ante), or prepended to the first prompt of a fresh
/// underlying session on other harnesses.
String buildBuddySystemPrompt({
  required Buddy buddy,
  required List<BuddyMemo> memos,
  required DateTime now,
}) {
  final StringBuffer out = StringBuffer()
    ..writeln(
      'You are "${buddy.name}", a proactive persistent companion in SpeedDial.',
    );
  if (buddy.persona.trim().isNotEmpty) {
    out
      ..writeln()
      ..writeln(buddy.persona.trim());
  }

  out
    ..writeln()
    ..writeln('State DB (SQLite WAL): ${buddy.dbPath}')
    ..writeln(
      'Query/modify it directly (e.g. `sqlite3 -cmd ".timeout 5000" "${buddy.dbPath}" "..."`).',
    )
    ..writeln('Tables:')
    ..writeln(
      '- messages(id, role, content, source, watcher_id, turn_id, created_at) + messages_fts: '
      'full chat history. Query when you need older context. You may also INSERT INTO messages(role, content) VALUES (\'buddy\', \'...\') to send a message directly.',
    )
    ..writeln(
      '- watchers(id, name, script, cwd, interval_seconds, timeout_seconds, match_kind, match_value, one_shot, edge_triggered, cooldown_seconds, enabled, last_output): '
      'shell scripts polled by the daemon to wake you when matched (match_kind: exit_zero|exit_code|non_empty|stdout_equals|stdout_contains|stdout_regex|on_change; default one_shot=1, edge_triggered=1).',
    )
    ..writeln(
      '- You may CREATE additional tables in this DB for structured notes/state.',
    )
    ..writeln(
      'SpeedDial sessions: use the speeddial MCP tools `search_projects`, `start_session`, `send_session_message`, and `read_session_transcript` to delegate project work into regular SpeedDial sessions. You will automatically be notified when a session you started finishes a turn.',
    )
    ..writeln(
      'Do not leave finite background shell commands or tasks running when you finish a turn — wait for them, kill stalled ones, or delegate long-running work via `start_session` or a watcher. A dangling background task can keep your turn open and delay delivery of your reply.',
    )
    ..writeln(
      'On heartbeat, watcher, or sub-session notifications, skip pre-tool commentary; if nothing needs the user\'s attention, reply with exactly: $kBuddyNoReplySentinel',
    );

  final ({String rendered, int count, int bytes, bool truncated}) memoBlock =
      _renderMemos(memos);
  if (memoBlock.count > 0) {
    out
      ..writeln()
      ..writeln('Pinned:')
      ..write(memoBlock.rendered);
  }
  return out.toString().trimRight();
}

({String rendered, int count, int bytes, bool truncated}) _renderMemos(
  List<BuddyMemo> memos,
) {
  final StringBuffer buf = StringBuffer();
  int count = 0;
  int bytes = 0;
  bool truncated = false;
  for (final BuddyMemo memo in memos) {
    if (count >= kMaxBuddyMemos) {
      truncated = true;
      break;
    }
    final String keyPrefix = memo.key != null && memo.key!.isNotEmpty
        ? '[${memo.key}] '
        : '';
    final String line = '- $keyPrefix${memo.content}\n';
    final int lineBytes = utf8.encode(line).length;
    if (bytes + lineBytes > kMaxBuddyMemosBytes) {
      truncated = true;
      break;
    }
    buf.write(line);
    bytes += lineBytes;
    count++;
  }
  return (
    rendered: buf.toString(),
    count: count,
    bytes: bytes,
    truncated: truncated,
  );
}

/// Maximum length (in UTF-16 code units) before the latest Buddy message is
/// truncated (head + tail) in a fresh-session context prefix.
const int kFreshSessionLatestMessageMaxChars = 3200;
const int kFreshSessionLatestMessageHeadChars = 1800;
const int kFreshSessionLatestMessageTailChars = 1200;

/// Number of recent messages (prior to `lastBuddyMessage`) included in the
/// compact chronological index on a rotated session.
const int kFreshSessionIndexLimitUser = 8;
const int kFreshSessionIndexLimitProactive = 4;

/// Maximum length (in UTF-16 code units) before an index snippet is trimmed
/// to head + tail.
const int kFreshSessionIndexSnippetMaxChars = 180;
const int kFreshSessionIndexSnippetHeadChars = 90;
const int kFreshSessionIndexSnippetTailChars = 70;

final RegExp _whitespacePattern = RegExp(r'\s+');

/// Builds the compact fresh-session context block included only on the first
/// prompt of a newly rotated underlying session: a compact chronological index
/// of recent messages before the latest Buddy reply, the (size-capped) latest
/// visible Buddy message, and any unseen user messages accumulated before the
/// incoming turn.
String buildFreshSessionContextPrefix({
  required BuddyMessageRecord? lastBuddyMessage,
  List<BuddyMessageRecord> recentMessages = const <BuddyMessageRecord>[],
  required List<BuddyMessageRecord> priorUnseenUserMessages,
  required DateTime now,
}) {
  final StringBuffer out = StringBuffer()
    ..writeln('[Session Context · UTC ${_shortIso(now)}]');
  if (lastBuddyMessage != null) {
    if (recentMessages.isNotEmpty) {
      out.writeln(
        'Recent messages before #${lastBuddyMessage.id} '
        '(oldest to newest; truncated entries show total length):',
      );
      for (final BuddyMessageRecord msg in recentMessages) {
        out.writeln(
          '- [#${msg.id}, ${_formatIndexRole(msg)}, ${_shortIso(msg.createdAt)}] '
          '${_formatIndexSnippet(msg)}',
        );
      }
      out
        ..writeln(
          '(For full text of any entry, query `SELECT id, role, source, content, created_at FROM messages WHERE id IN (...)`; '
          'for earlier history, `WHERE id < ${recentMessages.first.id} ORDER BY id DESC LIMIT 10`.)',
        )
        ..writeln();
    }
    final String sourceTag =
        lastBuddyMessage.source == 'user' || lastBuddyMessage.source.isEmpty
        ? ''
        : ', ${lastBuddyMessage.source}';
    out
      ..writeln(
        'Latest message from you (#${lastBuddyMessage.id}$sourceTag, ${_shortIso(lastBuddyMessage.createdAt)}):',
      )
      ..writeln(_formatLatestBuddyContent(lastBuddyMessage));
    if (recentMessages.isEmpty) {
      out.writeln(
        '(If you need earlier messages, query `SELECT id, role, content, created_at FROM messages WHERE id < ${lastBuddyMessage.id} ORDER BY id DESC LIMIT 10`.)',
      );
    }
  } else {
    out.writeln('(No prior messages yet.)');
  }
  if (priorUnseenUserMessages.isNotEmpty) {
    out.writeln();
    out.writeln('Earlier unseen user messages since your last reply:');
    for (final BuddyMessageRecord msg in priorUnseenUserMessages) {
      final String attNote = msg.attachments.isEmpty
          ? ''
          : ' ${msg.attachments.map((Attachment a) => '[Attachment: ${a.name} (${a.mimeType}, ${a.size} bytes)]').join(' ')}';
      out.writeln(
        '- [#${msg.id}, ${_shortIso(msg.createdAt)}] ${msg.content.trim()}$attNote',
      );
    }
  }
  out.writeln('---');
  return out.toString();
}

String _formatIndexRole(BuddyMessageRecord msg) {
  if (msg.role == 'buddy' && msg.source != 'user' && msg.source.isNotEmpty) {
    return 'buddy/${msg.source}';
  }
  return msg.role;
}

String _formatIndexSnippet(BuddyMessageRecord msg) {
  final String collapsed = msg.content.trim().replaceAll(
    _whitespacePattern,
    ' ',
  );
  final String attNote = msg.attachments.isEmpty
      ? ''
      : ' [${msg.attachments.length == 1 ? 'Attachment: ${msg.attachments.first.name}' : '${msg.attachments.length} attachments'}]';
  if (collapsed.isEmpty) {
    return attNote.isEmpty ? '(empty)' : attNote.trimLeft();
  }
  if (collapsed.length <= kFreshSessionIndexSnippetMaxChars) {
    return '$collapsed$attNote';
  }
  final String head = _safePrefix(
    collapsed,
    kFreshSessionIndexSnippetHeadChars,
  ).trimRight();
  final String tail = _safeSuffix(
    collapsed,
    kFreshSessionIndexSnippetTailChars,
  ).trimLeft();
  return '$head … $tail [${collapsed.length} chars]$attNote';
}

String _formatLatestBuddyContent(BuddyMessageRecord message) {
  final String trimmed = message.content.trim();
  if (trimmed.length <= kFreshSessionLatestMessageMaxChars) {
    return trimmed;
  }
  final String head = _safePrefix(
    trimmed,
    kFreshSessionLatestMessageHeadChars,
  ).trimRight();
  final String tail = _safeSuffix(
    trimmed,
    kFreshSessionLatestMessageTailChars,
  ).trimLeft();
  final int omitted = trimmed.length - head.length - tail.length;
  return '$head\n'
      '…[truncated $omitted chars of ${trimmed.length}; query '
      '`SELECT content FROM messages WHERE id = ${message.id}` for full text]\n'
      '$tail';
}

bool _isHighSurrogate(int codeUnit) => codeUnit >= 0xD800 && codeUnit <= 0xDBFF;
bool _isLowSurrogate(int codeUnit) => codeUnit >= 0xDC00 && codeUnit <= 0xDFFF;

String _safePrefix(String s, int maxCodeUnits) {
  if (s.length <= maxCodeUnits) return s;
  int end = maxCodeUnits;
  if (end > 0 && _isHighSurrogate(s.codeUnitAt(end - 1))) {
    end -= 1;
  }
  return s.substring(0, end);
}

String _safeSuffix(String s, int maxCodeUnits) {
  if (s.length <= maxCodeUnits) return s;
  int start = s.length - maxCodeUnits;
  if (start < s.length && _isLowSurrogate(s.codeUnitAt(start))) {
    start += 1;
  }
  return s.substring(start);
}

/// Builds the prompt text for a heartbeat activation.
String buildHeartbeatPrompt({required DateTime now, DateTime? lastVisibleAt}) {
  final String since = lastVisibleAt == null
      ? 'no prior messages'
      : '${_formatDuration(now.difference(lastVisibleAt))} since last message';
  return '[Heartbeat · UTC ${_shortIso(now)} · $since] '
      'Check watchers or context if helpful. Speak only if something '
      'genuinely warrants the user\'s attention; otherwise reply $kBuddyNoReplySentinel.';
}

/// Builds the prompt text for one or more batched watcher firings.
String buildWatcherPrompt({
  required List<FiredWatcherEvent> fired,
  required DateTime now,
}) {
  final StringBuffer out = StringBuffer()
    ..writeln('[Watcher Trigger · UTC ${_shortIso(now)}]');
  for (final FiredWatcherEvent event in fired) {
    out
      ..writeln(
        'Watcher "${event.watcherName}" (id=${event.watcherId}, exit=${event.exitCode}):',
      )
      ..writeln(event.stdout.trim().isEmpty ? '(empty output)' : event.stdout);
  }
  out.write(
    'Act on the trigger above. Notify the user if relevant, or reply $kBuddyNoReplySentinel if no message is needed.',
  );
  return out.toString();
}

const int _kMaxSubSessionReplyPreview = 4000;

/// Builds the prompt text when one or more Buddy-started SpeedDial sessions
/// finish a turn.
String buildSubSessionPrompt({
  required List<SubSessionFinishedEvent> finished,
  required DateTime now,
}) {
  final StringBuffer out = StringBuffer()
    ..writeln('[Sub-Session Update · UTC ${_shortIso(now)}]');
  for (final SubSessionFinishedEvent event in finished) {
    final String proj = event.projectName != null &&
            event.projectName!.isNotEmpty
        ? '${event.projectName} (${event.projectId})'
        : event.projectId;
    out.writeln(
      'Session "${event.title}" (sessionId=${event.sessionId}, project=$proj, outcome=${event.outcome}):',
    );
    if (event.errorMessage != null && event.errorMessage!.trim().isNotEmpty) {
      out.writeln('Error: ${event.errorMessage!.trim()}');
    }
    final String reply = (event.finalText ?? '').trim();
    if (reply.isNotEmpty) {
      if (reply.length > _kMaxSubSessionReplyPreview) {
        out.writeln(
          '${reply.substring(0, _kMaxSubSessionReplyPreview)}\n'
          '…[truncated; call read_session_transcript for full output]',
        );
      } else {
        out.writeln(reply);
      }
    } else if (event.errorMessage == null || event.errorMessage!.trim().isEmpty) {
      out.writeln('(no final text)');
    }
    out.writeln();
  }
  out.write(
    'Review the update above. You may reply to a session with `send_session_message`, '
    'report to the user, or reply $kBuddyNoReplySentinel if no message to the user is needed.',
  );
  return out.toString();
}

/// Builds a concise internal reflection prompt run on the warm session cache
/// after observed cross-session tool repetition or a heavy proactive turn.
String buildReflectionPrompt({
  required BuddyRedundancyReport report,
  required String dbPath,
  required DateTime now,
}) {
  final StringBuffer out = StringBuffer()
    ..writeln('[Efficiency Reflection · UTC ${_shortIso(now)}]');
  if (report.isHeavyProactiveTurn) {
    out.writeln(
      'Your previous ${report.triggerSource.wire} turn ran '
      '${report.turnToolCallCount} tool calls.',
    );
  }
  if (report.repeatedPatterns.isNotEmpty) {
    out.writeln(
      'Repeated lookups/commands observed across recent fresh sessions:',
    );
    for (final RepeatedToolPattern p in report.repeatedPatterns) {
      out.writeln(
        '- (${p.sessionCount} sessions, ${p.totalCount}x) ${p.sample}',
      );
    }
  }
  out
    ..writeln()
    ..writeln(
      'You can inspect recent tool calls in `$dbPath` if needed '
      '(`SELECT t.provider_session_id, json_extract(e.json, \'\$.toolCall.title\'), '
      'json_extract(e.json, \'\$.toolCall.rawInput\') FROM events e JOIN turns t '
      'ON t.id = e.turn_id WHERE e.json LIKE \'%"toolCall"%\' ORDER BY e.seq DESC LIMIT 30`).',
    )
    ..writeln(
      'Always-loaded table in `$dbPath`: '
      '`memos(id, key, content, expires_at, created_at, updated_at)` '
      '(cap: $kMaxBuddyMemos entries / ${(kMaxBuddyMemosBytes / 1024).toStringAsFixed(0)} KB; '
      'upsert by unique `key`, prune stale entries).',
    )
    ..writeln(
      'If any of the above will recur on future fresh sessions, consolidate '
      'only what actually saves future work — e.g. a compact memo (exact CLI '
      'flags, schema, or MCP arg shape), a reusable helper script in your '
      'workspace, or a watcher script for mechanical polling. Avoid adding '
      'speculative or one-off notes to memos.',
    )
    ..write(
      'This is internal maintenance (do not message the user). '
      'Reply $kBuddyNoReplySentinel when done or if nothing needs consolidating.',
    );
  return out.toString();
}

/// Returns true when [localNow] falls inside `[start, end)`, supporting
/// overnight spans such as `23:00` → `08:00`.
bool isWithinQuietHours(DateTime localNow, String? start, String? end) {
  if (start == null || end == null) return false;
  if (!isValidBuddyQuietTime(start) || !isValidBuddyQuietTime(end)) {
    return false;
  }
  final int nowMin = localNow.hour * 60 + localNow.minute;
  final int startMin = _parseMinutes(start);
  final int endMin = _parseMinutes(end);
  if (startMin == endMin) return false;
  if (startMin < endMin) {
    return nowMin >= startMin && nowMin < endMin;
  }
  // Overnight window (e.g. 23:00 .. 08:00)
  return nowMin >= startMin || nowMin < endMin;
}

int _parseMinutes(String hhmm) {
  final List<String> parts = hhmm.split(':');
  return int.parse(parts[0]) * 60 + int.parse(parts[1]);
}

String _shortIso(DateTime dt) {
  final DateTime u = dt.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${u.year}-${two(u.month)}-${two(u.day)}T${two(u.hour)}:${two(u.minute)}:${two(u.second)}Z';
}

String _formatDuration(Duration d) {
  if (d.isNegative) return '0m';
  if (d.inDays >= 1) return '${d.inDays}d ${d.inHours % 24}h';
  if (d.inHours >= 1) return '${d.inHours}h ${d.inMinutes % 60}m';
  return '${d.inMinutes}m';
}
