/// Session event stream: a discriminated union on `type`, plus shared
/// optional `seq`/`timestamp` metadata added by the daemon when persisting.
///
/// Clients construct events without `seq`/`timestamp` (both null); the daemon
/// fills them in. `toJson` includes them only when non-null.
library;

import 'browser.dart';
import 'explainer/explainer.dart';
import 'models.dart';

/// Amount of event detail requested from `sessions.history`.
enum SessionHistoryDetail {
  /// Returns persisted events without projection.
  full('full'),

  /// Keeps timeline semantics and sequence metadata while dropping large
  /// fields that compact clients do not render.
  summary('summary');

  const SessionHistoryDetail(this.wire);

  final String wire;

  static SessionHistoryDetail parse(String value) => switch (value) {
    'full' => full,
    'summary' => summary,
    _ => throw FormatException('Unknown session history detail: $value'),
  };
}

DateTime? _parseTimestamp(Object? value) {
  if (value == null) return null;
  return DateTime.parse(value as String).toUtc();
}

String _formatTimestamp(DateTime value) => value.toUtc().toIso8601String();

/// Base of every event on a session's event stream.
sealed class SessionEvent {
  const SessionEvent({this.seq, this.timestamp});

  /// Per-session monotonically increasing sequence number, assigned by the
  /// daemon; null on client-constructed events.
  final int? seq;

  /// When the daemon persisted/broadcast the event; null when client-made.
  final DateTime? timestamp;

  factory SessionEvent.fromJson(Map<String, Object?> json) =>
      switch (json['type']) {
        'historyRewound' => HistoryRewoundEvent.fromJson(json),
        'userMessage' => UserMessageEvent.fromJson(json),
        'image' => ImageEvent.fromJson(json),
        'explainer' => ExplainerEvent.fromJson(json),
        'browserAttention' => BrowserAttentionEvent.fromJson(json),
        'agentMessageChunk' => AgentMessageChunkEvent.fromJson(json),
        'agentThoughtChunk' => AgentThoughtChunkEvent.fromJson(json),
        'toolCall' => ToolCallEvent.fromJson(json),
        'plan' => PlanEvent.fromJson(json),
        'permissionRequest' => PermissionRequestEvent.fromJson(json),
        'permissionResolved' => PermissionResolvedEvent.fromJson(json),
        'usage' => UsageEvent.fromJson(json),
        'agentActivity' => AgentActivityEvent.fromJson(json),
        'turnComplete' => TurnCompleteEvent.fromJson(json),
        'sessionError' => SessionErrorEvent.fromJson(json),
        _ => throw FormatException(
          'Unknown SessionEvent type: ${json['type']}',
        ),
      };

  Map<String, Object?> toJson();
}

/// Projects a persisted event for a compact history client.
///
/// Event kinds, ordering, sequence numbers, timestamps, user/agent messages,
/// and permission data remain intact. Only verbose details that compact
/// timelines summarize are removed, so live sequence reconciliation remains
/// correct and the result still decodes as an ordinary [SessionEvent].
SessionEvent summarizeSessionEvent(SessionEvent event) => switch (event) {
  AgentThoughtChunkEvent e => AgentThoughtChunkEvent(
    text: '',
    messageId: e.messageId,
    seq: e.seq,
    timestamp: e.timestamp,
  ),
  ToolCallEvent e => ToolCallEvent(
    toolCall: ToolCall(
      id: e.toolCall.id,
      title: e.toolCall.title,
      kind: e.toolCall.kind,
      status: e.toolCall.status,
      content: const <ToolCallContent>[],
      locations: const <String>[],
    ),
    seq: e.seq,
    timestamp: e.timestamp,
  ),
  PlanEvent e => PlanEvent(
    entries: <PlanEntry>[
      for (final PlanEntry entry in e.entries)
        PlanEntry(content: '', priority: entry.priority, status: entry.status),
    ],
    seq: e.seq,
    timestamp: e.timestamp,
  ),
  AgentActivityEvent e => AgentActivityEvent(
    activity: AgentActivity(
      id: e.activity.id,
      kind: e.activity.kind,
      title: e.activity.title,
      status: e.activity.status,
    ),
    seq: e.seq,
    timestamp: e.timestamp,
  ),
  ExplainerEvent e => ExplainerEvent(
    explainer: ExplainerSpec(title: e.explainer.title, svg: ''),
    seq: e.seq,
    timestamp: e.timestamp,
  ),
  BrowserAttentionEvent e => e,
  _ => event,
};

/// Compacts an ascending `sessions.history` page without changing its logical
/// timeline or sequence reconciliation invariants.
///
/// - Consecutive same-kind (`agentMessageChunk` or `agentThoughtChunk`) deltas
///   with the same `messageId` coalesce into one event carrying the combined
///   text and the run's last `seq` and `timestamp`.
/// - Consecutive `usage` events collapse to the newest one in each run.
/// - Redundant intermediate snapshots of the same non-legacy tool call
///   generation (`title.toLowerCase() != "agent"`) or `agentActivity` id are
///   dropped while keeping the first snapshot (preserving timeline position,
///   `firstSeq`, and `startedAt`) and the final snapshot (preserving latest
///   state and `maxSeq`). Immediately adjacent snapshots of the same
///   `agentActivity` id collapse to the newer snapshot.
/// - When [preserveFirstSeq] is true (e.g. `hasMore == true`), the first event
///   in [events] is never merged or dropped so `events.first.seq` remains the
///   exact `beforeSeq` cursor for loading older pages without duplicates.
List<SessionEvent> compactHistoryEvents(
  List<SessionEvent> events, {
  bool preserveFirstSeq = false,
}) {
  if (events.length <= 1) return List<SessionEvent>.of(events);

  // Pass 1: coalesce consecutive same-kind/same-messageId chunks and
  // consecutive usage ticks.
  final List<SessionEvent> pass1 = <SessionEvent>[];
  final int startIndex = preserveFirstSeq ? 1 : 0;
  if (preserveFirstSeq) pass1.add(events[0]);

  bool? chunkIsMessage;
  String? chunkMessageId;
  StringBuffer? chunkText;
  int? chunkSeq;
  DateTime? chunkTimestamp;

  void flushChunk() {
    final StringBuffer? text = chunkText;
    if (text == null) return;
    pass1.add(
      chunkIsMessage!
          ? AgentMessageChunkEvent(
              text: text.toString(),
              messageId: chunkMessageId,
              seq: chunkSeq,
              timestamp: chunkTimestamp,
            )
          : AgentThoughtChunkEvent(
              text: text.toString(),
              messageId: chunkMessageId,
              seq: chunkSeq,
              timestamp: chunkTimestamp,
            ),
    );
    chunkIsMessage = null;
    chunkMessageId = null;
    chunkText = null;
    chunkSeq = null;
    chunkTimestamp = null;
  }

  for (int i = startIndex; i < events.length; i++) {
    final SessionEvent event = events[i];
    switch (event) {
      case AgentMessageChunkEvent(
        :final text,
        :final messageId,
        :final seq,
        :final timestamp,
      ):
        if (chunkText != null &&
            chunkIsMessage == true &&
            chunkMessageId == messageId) {
          chunkText!.write(text);
          chunkSeq = seq;
          chunkTimestamp = timestamp ?? chunkTimestamp;
        } else {
          flushChunk();
          chunkIsMessage = true;
          chunkMessageId = messageId;
          chunkText = StringBuffer(text);
          chunkSeq = seq;
          chunkTimestamp = timestamp;
        }
      case AgentThoughtChunkEvent(
        :final text,
        :final messageId,
        :final seq,
        :final timestamp,
      ):
        if (chunkText != null &&
            chunkIsMessage == false &&
            chunkMessageId == messageId) {
          chunkText!.write(text);
          chunkSeq = seq;
          chunkTimestamp = timestamp ?? chunkTimestamp;
        } else {
          flushChunk();
          chunkIsMessage = false;
          chunkMessageId = messageId;
          chunkText = StringBuffer(text);
          chunkSeq = seq;
          chunkTimestamp = timestamp;
        }
      case UsageEvent():
        flushChunk();
        if (pass1.isNotEmpty &&
            pass1.last is UsageEvent &&
            !(preserveFirstSeq && pass1.length == 1)) {
          pass1[pass1.length - 1] = event;
        } else {
          pass1.add(event);
        }
      default:
        flushChunk();
        pass1.add(event);
    }
  }
  flushChunk();

  if (pass1.length <= 2) return pass1;

  // Pass 2: drop redundant intermediate toolCall / agentActivity snapshots.
  final List<bool> keep = List<bool>.filled(pass1.length, true);
  final Map<String, ({List<int> indices, bool legacy, ToolCallStatus last})>
  tools = <String, ({List<int> indices, bool legacy, ToolCallStatus last})>{};
  final Map<String, List<int>> activities = <String, List<int>>{};

  void dropMiddle(List<int> indices, {bool collapseAdjacentPair = false}) {
    if (indices.length < 2) return;
    if (collapseAdjacentPair &&
        indices.length == 2 &&
        indices[1] == indices[0] + 1 &&
        !(preserveFirstSeq && indices[0] == 0)) {
      keep[indices[0]] = false;
      return;
    }
    for (int k = 1; k < indices.length - 1; k++) {
      final int idx = indices[k];
      if (preserveFirstSeq && idx == 0) continue;
      keep[idx] = false;
    }
    // After dropping the middle, if first and last were only separated by
    // dropped middle snapshots of the same activity, check whether any kept
    // event remains between first and last.
    if (collapseAdjacentPair &&
        indices.length > 2 &&
        !(preserveFirstSeq && indices.first == 0)) {
      bool hasKeptBetween = false;
      for (int j = indices.first + 1; j < indices.last; j++) {
        if (keep[j]) {
          hasKeptBetween = true;
          break;
        }
      }
      if (!hasKeptBetween) {
        keep[indices.first] = false;
      }
    }
  }

  void flushTools() {
    for (final entry in tools.values) {
      if (!entry.legacy) dropMiddle(entry.indices);
    }
    tools.clear();
  }

  void flushActivities() {
    for (final List<int> indices in activities.values) {
      dropMiddle(indices, collapseAdjacentPair: true);
    }
    activities.clear();
  }

  for (int i = 0; i < pass1.length; i++) {
    final SessionEvent event = pass1[i];
    switch (event) {
      case ToolCallEvent(:final toolCall):
        final bool isLegacy = toolCall.title.toLowerCase() == 'agent';
        final existing = tools[toolCall.id];
        final bool reused =
            existing != null &&
            _isTerminalToolStatus(existing.last) &&
            !_isTerminalToolStatus(toolCall.status);
        if (existing != null && !reused) {
          existing.indices.add(i);
          tools[toolCall.id] = (
            indices: existing.indices,
            legacy: existing.legacy || isLegacy,
            last: toolCall.status,
          );
        } else {
          if (existing != null && !existing.legacy) {
            dropMiddle(existing.indices);
          }
          tools[toolCall.id] = (
            indices: <int>[i],
            legacy: isLegacy,
            last: toolCall.status,
          );
        }
      case AgentActivityEvent(:final activity):
        (activities[activity.id] ??= <int>[]).add(i);
      case HistoryRewoundEvent():
        flushTools();
        flushActivities();
      case UserMessageEvent() || TurnCompleteEvent() || SessionErrorEvent():
        flushTools();
      default:
        break;
    }
  }
  flushTools();
  flushActivities();

  return <SessionEvent>[
    for (int i = 0; i < pass1.length; i++)
      if (keep[i]) pass1[i],
  ];
}

bool _isTerminalToolStatus(ToolCallStatus status) => switch (status) {
  ToolCallStatus.pending || ToolCallStatus.running => false,
  ToolCallStatus.completed || ToolCallStatus.failed => true,
};

/// A message the user sent to the session.
class UserMessageEvent extends SessionEvent {
  const UserMessageEvent({
    required this.text,
    this.attachments = const <Attachment>[],
    super.seq,
    super.timestamp,
  });

  final String text;

  /// Files attached to the message (metadata only; payloads are fetched via
  /// `attachments.read`). Empty when the message carries no files.
  final List<Attachment> attachments;

  factory UserMessageEvent.fromJson(Map<String, Object?> json) =>
      UserMessageEvent(
        text: json['text']! as String,
        attachments:
            (json['attachments'] as List<Object?>?)
                ?.map((e) => Attachment.fromJson(e! as Map<String, Object?>))
                .toList(growable: false) ??
            const <Attachment>[],
        seq: json['seq'] as int?,
        timestamp: _parseTimestamp(json['timestamp']),
      );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'userMessage',
      'text': text,
      if (attachments.isNotEmpty)
        'attachments': attachments
            .map((a) => a.toMetadataJson())
            .toList(growable: false),
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// An image the agent asked SpeedDial to display directly in the timeline.
/// Its payload is fetched lazily through `attachments.read`.
class ImageEvent extends SessionEvent {
  const ImageEvent({required this.attachment, super.seq, super.timestamp});

  final Attachment attachment;

  factory ImageEvent.fromJson(Map<String, Object?> json) => ImageEvent(
    attachment: Attachment.fromJson(
      (json['attachment']! as Map).cast<String, Object?>(),
    ),
    seq: json['seq'] as int?,
    timestamp: _parseTimestamp(json['timestamp']),
  );

  @override
  Map<String, Object?> toJson() {
    final int? localSeq = seq;
    final DateTime? localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'image',
      'attachment': attachment.toMetadataJson(),
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// An interactive explainer the agent displayed through `show_explainer`.
/// The daemon validated it before emitting; clients still parse defensively
/// and fall back to a plain card when it does not render.
class ExplainerEvent extends SessionEvent {
  const ExplainerEvent({required this.explainer, super.seq, super.timestamp});

  final ExplainerSpec explainer;

  factory ExplainerEvent.fromJson(Map<String, Object?> json) => ExplainerEvent(
    explainer: ExplainerSpec.fromJson(
      (json['explainer']! as Map).cast<String, Object?>(),
    ),
    seq: json['seq'] as int?,
    timestamp: _parseTimestamp(json['timestamp']),
  );

  @override
  Map<String, Object?> toJson() {
    final int? localSeq = seq;
    final DateTime? localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'explainer',
      'explainer': explainer.toJson(),
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// A streaming delta of the agent's message.
class AgentMessageChunkEvent extends SessionEvent {
  const AgentMessageChunkEvent({
    required this.text,
    this.messageId,
    super.seq,
    super.timestamp,
  });

  final String text;

  /// Stable identity of the logical message within its turn.
  ///
  /// Null only for events persisted by daemon versions that predate message
  /// identity. New daemon events always carry a non-empty value.
  final String? messageId;

  factory AgentMessageChunkEvent.fromJson(Map<String, Object?> json) =>
      AgentMessageChunkEvent(
        text: json['text']! as String,
        messageId: json['messageId'] as String?,
        seq: json['seq'] as int?,
        timestamp: _parseTimestamp(json['timestamp']),
      );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'agentMessageChunk',
      'text': text,
      if (messageId case final String value) 'messageId': value,
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// A streaming delta of the agent's reasoning; collapsible in the UI.
class AgentThoughtChunkEvent extends SessionEvent {
  const AgentThoughtChunkEvent({
    required this.text,
    this.messageId,
    super.seq,
    super.timestamp,
  });

  final String text;

  /// Stable identity of the logical thought item within its turn.
  ///
  /// Null only for events persisted by daemon versions that predate message
  /// identity. New daemon events always carry a non-empty value.
  final String? messageId;

  factory AgentThoughtChunkEvent.fromJson(Map<String, Object?> json) =>
      AgentThoughtChunkEvent(
        text: json['text']! as String,
        messageId: json['messageId'] as String?,
        seq: json['seq'] as int?,
        timestamp: _parseTimestamp(json['timestamp']),
      );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'agentThoughtChunk',
      'text': text,
      if (messageId case final String value) 'messageId': value,
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// A tool call was created or updated; match by [ToolCall.id].
class ToolCallEvent extends SessionEvent {
  const ToolCallEvent({required this.toolCall, super.seq, super.timestamp});

  final ToolCall toolCall;

  factory ToolCallEvent.fromJson(Map<String, Object?> json) => ToolCallEvent(
    toolCall: ToolCall.fromJson(json['toolCall']! as Map<String, Object?>),
    seq: json['seq'] as int?,
    timestamp: _parseTimestamp(json['timestamp']),
  );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'toolCall',
      'toolCall': toolCall.toJson(),
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// Full replacement of the session's plan.
class PlanEvent extends SessionEvent {
  const PlanEvent({required this.entries, super.seq, super.timestamp});

  final List<PlanEntry> entries;

  factory PlanEvent.fromJson(Map<String, Object?> json) => PlanEvent(
    entries: (json['entries']! as List<Object?>)
        .map((e) => PlanEntry.fromJson(e! as Map<String, Object?>))
        .toList(growable: false),
    seq: json['seq'] as int?,
    timestamp: _parseTimestamp(json['timestamp']),
  );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'plan',
      'entries': entries.map((e) => e.toJson()).toList(growable: false),
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// The agent is asking the user to allow/reject an action.
class PermissionRequestEvent extends SessionEvent {
  const PermissionRequestEvent({
    required this.request,
    super.seq,
    super.timestamp,
  });

  final PermissionRequest request;

  factory PermissionRequestEvent.fromJson(Map<String, Object?> json) =>
      PermissionRequestEvent(
        request: PermissionRequest.fromJson(
          json['request']! as Map<String, Object?>,
        ),
        seq: json['seq'] as int?,
        timestamp: _parseTimestamp(json['timestamp']),
      );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'permissionRequest',
      'request': request.toJson(),
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// A permission request was resolved with the given option.
class PermissionResolvedEvent extends SessionEvent {
  const PermissionResolvedEvent({
    required this.requestId,
    required this.optionId,
    super.seq,
    super.timestamp,
  });

  final String requestId;
  final String optionId;

  factory PermissionResolvedEvent.fromJson(Map<String, Object?> json) =>
      PermissionResolvedEvent(
        requestId: json['requestId']! as String,
        optionId: json['optionId']! as String,
        seq: json['seq'] as int?,
        timestamp: _parseTimestamp(json['timestamp']),
      );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'permissionResolved',
      'requestId': requestId,
      'optionId': optionId,
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// Token usage accumulated for the current turn.
class UsageEvent extends SessionEvent {
  const UsageEvent({required this.usage, super.seq, super.timestamp});

  final UsageInfo usage;

  factory UsageEvent.fromJson(Map<String, Object?> json) => UsageEvent(
    usage: UsageInfo.fromJson(json['usage']! as Map<String, Object?>),
    seq: json['seq'] as int?,
    timestamp: _parseTimestamp(json['timestamp']),
  );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'usage',
      'usage': usage.toJson(),
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// A provider-reported lifecycle or background activity.
class AgentActivityEvent extends SessionEvent {
  const AgentActivityEvent({
    required this.activity,
    super.seq,
    super.timestamp,
  });

  final AgentActivity activity;

  factory AgentActivityEvent.fromJson(Map<String, Object?> json) =>
      AgentActivityEvent(
        activity: AgentActivity.fromJson(
          json['activity']! as Map<String, Object?>,
        ),
        seq: json['seq'] as int?,
        timestamp: _parseTimestamp(json['timestamp']),
      );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'agentActivity',
      'activity': activity.toJson(),
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// The agent finished its turn.
class TurnCompleteEvent extends SessionEvent {
  const TurnCompleteEvent({
    required this.stopReason,
    super.seq,
    super.timestamp,
  });

  /// "end_turn" | "cancelled" | "refusal" | "max_tokens" | ...
  final String stopReason;

  factory TurnCompleteEvent.fromJson(Map<String, Object?> json) =>
      TurnCompleteEvent(
        stopReason: json['stopReason']! as String,
        seq: json['seq'] as int?,
        timestamp: _parseTimestamp(json['timestamp']),
      );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'turnComplete',
      'stopReason': stopReason,
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// The session hit an unrecoverable error.
class SessionErrorEvent extends SessionEvent {
  const SessionErrorEvent({
    required this.message,
    this.retryMessageSeq,
    super.seq,
    super.timestamp,
  });

  final String message;

  /// Original input to resend after a rejected request or failed preparation.
  final int? retryMessageSeq;

  factory SessionErrorEvent.fromJson(Map<String, Object?> json) =>
      SessionErrorEvent(
        message: json['message']! as String,
        retryMessageSeq: json['retryMessageSeq'] as int?,
        seq: json['seq'] as int?,
        timestamp: _parseTimestamp(json['timestamp']),
      );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    return <String, Object?>{
      'type': 'sessionError',
      'message': message,
      'retryMessageSeq': ?retryMessageSeq,
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}

/// A durable tombstone for events removed by a native rewind. Sequence numbers
/// never restart: remove cached events in [beforeSeq, seq), then keep this marker.
class HistoryRewoundEvent extends SessionEvent {
  const HistoryRewoundEvent({
    required this.beforeSeq,
    super.seq,
    super.timestamp,
  });
  final int beforeSeq;
  factory HistoryRewoundEvent.fromJson(Map<String, Object?> json) =>
      HistoryRewoundEvent(
        beforeSeq: json['beforeSeq'] as int,
        seq: json['seq'] as int?,
        timestamp: _parseTimestamp(json['timestamp']),
      );
  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'historyRewound',
    'beforeSeq': beforeSeq,
    if (seq != null) 'seq': seq,
    if (timestamp != null) 'timestamp': _formatTimestamp(timestamp!),
  };
}

/// An agent or Buddy asked the user to intervene in the daemon's shared
/// browser (login, 2FA, CAPTCHA, or confirmation).
class BrowserAttentionEvent extends SessionEvent {
  const BrowserAttentionEvent({
    required this.attention,
    this.resolved = false,
    this.outcome,
    super.seq,
    super.timestamp,
  });

  final BrowserAttention attention;
  final bool resolved;
  final String? outcome;

  factory BrowserAttentionEvent.fromJson(Map<String, Object?> json) =>
      BrowserAttentionEvent(
        attention: BrowserAttention.fromJson(
          json['attention']! as Map<String, Object?>,
        ),
        resolved: (json['resolved'] as bool?) ?? false,
        outcome: json['outcome'] as String?,
        seq: json['seq'] as int?,
        timestamp: _parseTimestamp(json['timestamp']),
      );

  @override
  Map<String, Object?> toJson() {
    final localSeq = seq;
    final localTimestamp = timestamp;
    final localOutcome = outcome;
    return <String, Object?>{
      'type': 'browserAttention',
      'attention': attention.toJson(),
      if (resolved) 'resolved': true,
      'outcome': ?localOutcome,
      'seq': ?localSeq,
      if (localTimestamp != null) 'timestamp': _formatTimestamp(localTimestamp),
    };
  }
}
