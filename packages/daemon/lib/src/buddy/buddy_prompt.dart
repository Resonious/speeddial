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
/// contract, reply rules, and the current active memo pad.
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

  final ({String rendered, int count, int bytes, bool truncated}) memoBlock =
      _renderMemos(memos);
  final String kbUsed = (memoBlock.bytes / 1024).toStringAsFixed(1);
  final String kbMax = (kMaxBuddyMemosBytes / 1024).toStringAsFixed(1);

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
      '- memos(id, key, content, expires_at, created_at, updated_at): '
      'always shown below on fresh sessions. Keep clean, concise, and up to date; prune stale memos and set expires_at on temporary ones.',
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
      'On heartbeat, watcher, or sub-session notifications, skip pre-tool commentary; if nothing needs the user\'s attention, reply with exactly: $kBuddyNoReplySentinel',
    )
    ..writeln()
    ..writeln(
      'Memos (${memoBlock.count}/$kMaxBuddyMemos, $kbUsed/$kbMax KB)${memoBlock.truncated ? ' [truncated — prune memos]' : ''}:',
    );
  if (memoBlock.count == 0) {
    out.writeln('(none)');
  } else {
    out.write(memoBlock.rendered);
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
    final String keyTag = memo.key != null && memo.key!.isNotEmpty
        ? ' | ${memo.key}'
        : '';
    final String expTag = memo.expiresAt != null
        ? ', expires ${_shortIso(memo.expiresAt!)}'
        : '';
    final String line =
        '- [#${memo.id}$keyTag] ${memo.content} '
        '(updated ${_shortIso(memo.updatedAt)}$expTag)\n';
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

/// Builds the compact fresh-session context block included only on the first
/// prompt of a newly rotated underlying session: the latest visible Buddy
/// message plus any unseen user messages accumulated before the incoming turn.
String buildFreshSessionContextPrefix({
  required BuddyMessageRecord? lastBuddyMessage,
  required List<BuddyMessageRecord> priorUnseenUserMessages,
  required DateTime now,
}) {
  final StringBuffer out = StringBuffer()
    ..writeln('[Session Context · UTC ${_shortIso(now)}]');
  if (lastBuddyMessage != null) {
    out
      ..writeln(
        'Latest message from you (#${lastBuddyMessage.id}, ${_shortIso(lastBuddyMessage.createdAt)}):',
      )
      ..writeln(lastBuddyMessage.content.trim())
      ..writeln(
        '(If you need earlier messages, query `SELECT id, role, content, created_at FROM messages WHERE id < ${lastBuddyMessage.id} ORDER BY id DESC LIMIT 10`.)',
      );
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

/// Builds the prompt text for a heartbeat activation.
String buildHeartbeatPrompt({required DateTime now, DateTime? lastVisibleAt}) {
  final String since = lastVisibleAt == null
      ? 'no prior messages'
      : '${_formatDuration(now.difference(lastVisibleAt))} since last message';
  return '[Heartbeat · UTC ${_shortIso(now)} · $since] '
      'Check memos, watchers, or context if helpful. Speak only if something '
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
