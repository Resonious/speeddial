import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../api/daemon_client.dart';
import 'chat_store.dart';
import 'drafts_store.dart' show PendingDraftSend;
import 'streamed_attachment.dart';

typedef _BuddyKey = ({String daemonId, String buddyId});

class _DaemonSubs {
  _DaemonSubs({
    required this.updates,
    required this.removals,
    required this.memos,
    required this.watchers,
    required this.resynced,
  });

  final StreamSubscription<Buddy> updates;
  final StreamSubscription<String> removals;
  final StreamSubscription<({String buddyId, List<BuddyMemo> memos})> memos;
  final StreamSubscription<({String buddyId, List<BuddyWatcher> watchers})>
  watchers;
  final StreamSubscription<void> resynced;

  void cancel() {
    unawaited(updates.cancel());
    unawaited(removals.cancel());
    unawaited(memos.cancel());
    unawaited(watchers.cancel());
    unawaited(resynced.cancel());
  }
}

/// Manages Buddy state across configured daemons: Buddy lists, chat histories,
/// live event streams, memos, watchers, and turn audit logs.
class BuddiesStore extends ChangeNotifier {
  BuddiesStore({
    required DaemonClient Function(String daemonId) clientFor,
    this.historyPageSize = 500,
  }) : assert(historyPageSize > 0),
       _clientFor = clientFor; // ignore: prefer_initializing_formals

  final DaemonClient Function(String daemonId) _clientFor;
  final int historyPageSize;

  final Map<String, List<Buddy>> _buddiesByDaemon = <String, List<Buddy>>{};
  final Map<String, bool> _loadingByDaemon = <String, bool>{};
  final Map<String, Object?> _errorByDaemon = <String, Object?>{};
  final Map<String, _DaemonSubs> _daemonSubs = <String, _DaemonSubs>{};

  final Map<_BuddyKey, List<SessionEvent>> _events =
      <_BuddyKey, List<SessionEvent>>{};
  final Map<_BuddyKey, int> _revisions = <_BuddyKey, int>{};
  final Map<_BuddyKey, int> _oldestSeq = <_BuddyKey, int>{};
  final Map<_BuddyKey, int> _maxSeq = <_BuddyKey, int>{};
  final Map<_BuddyKey, bool> _hasMoreHistory = <_BuddyKey, bool>{};
  final Map<_BuddyKey, bool> _loadingHistory = <_BuddyKey, bool>{};
  final Map<_BuddyKey, bool> _loadingOlderHistory = <_BuddyKey, bool>{};
  final Map<_BuddyKey, bool> _resyncing = <_BuddyKey, bool>{};
  final Map<_BuddyKey, bool> _historyLoaded = <_BuddyKey, bool>{};
  final Map<_BuddyKey, Object?> _historyError = <_BuddyKey, Object?>{};
  final Map<_BuddyKey, int> _loadGeneration = <_BuddyKey, int>{};
  final Map<_BuddyKey, List<({int seq, SessionEvent event})>> _pendingLive =
      <_BuddyKey, List<({int seq, SessionEvent event})>>{};
  final Map<_BuddyKey, List<OutgoingMessage>> _outgoing =
      <_BuddyKey, List<OutgoingMessage>>{};
  final Map<_BuddyKey, Map<int, int>> _acknowledgedSeqs =
      <_BuddyKey, Map<int, int>>{};
  final Map<_BuddyKey, Set<int>> _retiredByEcho = <_BuddyKey, Set<int>>{};
  final Map<_BuddyKey, PendingDraftSend> _pendingSends =
      <_BuddyKey, PendingDraftSend>{};
  final Map<_BuddyKey, int> _reconciledSendRevisions = <_BuddyKey, int>{};
  final Map<_BuddyKey, Set<int>> _deliveredSeqs = <_BuddyKey, Set<int>>{};
  final Map<_BuddyKey, bool> _showQuietChecks = <_BuddyKey, bool>{};
  final Map<_BuddyKey, List<BuddyMemo>> _memos = <_BuddyKey, List<BuddyMemo>>{};
  final Map<_BuddyKey, List<BuddyWatcher>> _watchers =
      <_BuddyKey, List<BuddyWatcher>>{};
  final Map<_BuddyKey, List<BuddyTurn>> _turns = <_BuddyKey, List<BuddyTurn>>{};
  final Map<_BuddyKey, StreamSubscription<({int seq, bool visible, SessionEvent event})>>
  _eventSubs =
      <_BuddyKey, StreamSubscription<({int seq, bool visible, SessionEvent event})>>{};

  int _nextOutgoingId = 0;
  Object? _lastError;
  bool _disposed = false;

  Object? get lastError => _lastError;

  Object? errorFor(String daemonId) => _errorByDaemon[daemonId];

  bool isLoading(String daemonId) => _loadingByDaemon[daemonId] ?? false;

  List<Buddy> buddiesFor(String daemonId) =>
      UnmodifiableListView<Buddy>(_buddiesByDaemon[daemonId] ?? const <Buddy>[]);

  Buddy? buddyById(String daemonId, String buddyId) {
    final List<Buddy>? list = _buddiesByDaemon[daemonId];
    if (list == null) return null;
    for (final Buddy b in list) {
      if (b.id == buddyId) return b;
    }
    return null;
  }

  /// Caches a Buddy resolved directly (e.g. from a notification deep link) so
  /// [BuddyChatPane] can render immediately even before [refresh] finishes.
  void rememberBuddy(String daemonId, Buddy buddy) {
    if (_disposed) return;
    _ensureDaemonSubscribed(daemonId);
    _upsertBuddyLocal(daemonId, buddy);
    notifyListeners();
  }

  List<SessionEvent> eventsFor(String daemonId, String buddyId) =>
      UnmodifiableListView<SessionEvent>(
        _events[(daemonId: daemonId, buddyId: buddyId)] ??
            const <SessionEvent>[],
      );

  /// Monotonic mutation counter for one Buddy's buffered timeline events.
  int revisionFor(String daemonId, String buddyId) =>
      _revisions[(daemonId: daemonId, buddyId: buddyId)] ?? 0;

  /// Messages sent to this Buddy from this client that the daemon has not
  /// echoed back yet, oldest first.
  List<OutgoingMessage> outgoingFor(String daemonId, String buddyId) =>
      UnmodifiableListView<OutgoingMessage>(
        _outgoing[(daemonId: daemonId, buddyId: buddyId)] ??
            const <OutgoingMessage>[],
      );

  /// Seqs of `userMessage` events that confirmed a message sent from this
  /// client while watching this Buddy.
  Set<int> deliveredSeqsFor(String daemonId, String buddyId) =>
      UnmodifiableSetView<int>(
        _deliveredSeqs[(daemonId: daemonId, buddyId: buddyId)] ?? const <int>{},
      );

  /// Increments when a connection-interrupted send to `(daemonId, buddyId)` is
  /// confirmed delivered on reconnect/resync.
  int reconciledSendRevisionFor(String daemonId, String buddyId) =>
      _reconciledSendRevisions[(daemonId: daemonId, buddyId: buddyId)] ?? 0;

  /// Clears any unconfirmed send record for `(daemonId, buddyId)` (for example
  /// when the user edits the restored draft).
  void clearPendingSend(String daemonId, String buddyId) {
    _pendingSends.remove((daemonId: daemonId, buddyId: buddyId));
  }

  bool hasMoreHistoryFor(String daemonId, String buddyId) =>
      _hasMoreHistory[(daemonId: daemonId, buddyId: buddyId)] ?? false;

  bool isLoadingHistoryFor(String daemonId, String buddyId) {
    final _BuddyKey key = (daemonId: daemonId, buddyId: buddyId);
    return (_loadingHistory[key] ?? false) ||
        (_loadingOlderHistory[key] ?? false);
  }

  bool isLoadingOlderHistoryFor(String daemonId, String buddyId) =>
      _loadingOlderHistory[(daemonId: daemonId, buddyId: buddyId)] ?? false;

  /// True while a reconnect resync is refetching timeline history for an
  /// already-loaded Buddy.
  bool isCatchingUpFor(String daemonId, String buddyId) =>
      _resyncing[(daemonId: daemonId, buddyId: buddyId)] ?? false;

  bool hasLoadedHistoryFor(String daemonId, String buddyId) =>
      _historyLoaded[(daemonId: daemonId, buddyId: buddyId)] ?? false;

  HistoryStatus historyStatusFor(String daemonId, String buddyId) {
    final _BuddyKey key = (daemonId: daemonId, buddyId: buddyId);
    if (_loadingHistory[key] == true && !(_historyLoaded[key] ?? false)) {
      return HistoryStatus.loading;
    }
    if (_historyError[key] != null) return HistoryStatus.failed;
    return HistoryStatus.ready;
  }

  Object? historyErrorFor(String daemonId, String buddyId) =>
      _historyError[(daemonId: daemonId, buddyId: buddyId)];

  bool showQuietChecksFor(String daemonId, String buddyId) =>
      _showQuietChecks[(daemonId: daemonId, buddyId: buddyId)] ?? false;

  List<BuddyMemo> memosFor(String daemonId, String buddyId) =>
      UnmodifiableListView<BuddyMemo>(
        _memos[(daemonId: daemonId, buddyId: buddyId)] ?? const <BuddyMemo>[],
      );

  List<BuddyWatcher> watchersFor(String daemonId, String buddyId) =>
      UnmodifiableListView<BuddyWatcher>(
        _watchers[(daemonId: daemonId, buddyId: buddyId)] ??
            const <BuddyWatcher>[],
      );

  List<BuddyTurn> turnsFor(String daemonId, String buddyId) =>
      UnmodifiableListView<BuddyTurn>(
        _turns[(daemonId: daemonId, buddyId: buddyId)] ?? const <BuddyTurn>[],
      );

  void _ensureDaemonSubscribed(String daemonId) {
    if (_daemonSubs.containsKey(daemonId)) return;
    final DaemonClient client = _clientFor(daemonId);
    _daemonSubs[daemonId] = _DaemonSubs(
      updates: client.buddyUpdates.listen((Buddy buddy) {
        if (_disposed) return;
        _upsertBuddyLocal(daemonId, buddy);
        // Refresh turns when a turn completes.
        if (buddy.status == BuddyStatus.idle ||
            buddy.status == BuddyStatus.error) {
          final _BuddyKey key = (daemonId: daemonId, buddyId: buddy.id);
          if (_turns.containsKey(key)) {
            unawaited(_refreshTurnsQuietly(daemonId, buddy.id));
          }
        }
        notifyListeners();
      }),
      removals: client.buddyRemovals.listen((String buddyId) {
        if (_disposed) return;
        _removeBuddyLocal(daemonId, buddyId);
        notifyListeners();
      }),
      memos: client.buddyMemosUpdates.listen((entry) {
        if (_disposed) return;
        _memos[(daemonId: daemonId, buddyId: entry.buddyId)] =
            List<BuddyMemo>.of(entry.memos);
        notifyListeners();
      }),
      watchers: client.buddyWatchersUpdates.listen((entry) {
        if (_disposed) return;
        _watchers[(daemonId: daemonId, buddyId: entry.buddyId)] =
            List<BuddyWatcher>.of(entry.watchers);
        notifyListeners();
      }),
      resynced: client.resynced.listen((_) {
        if (_disposed) return;
        unawaited(refresh(daemonId).catchError((Object _) {}));
        for (final _BuddyKey key in _eventSubs.keys.toList()) {
          if (key.daemonId == daemonId) {
            unawaited(
              loadBuddyDetails(
                daemonId,
                key.buddyId,
                resync: true,
              ).catchError((Object _) {}),
            );
          }
        }
      }),
    );
  }

  void _ensureEventSubscribed(String daemonId, String buddyId) {
    final _BuddyKey key = (daemonId: daemonId, buddyId: buddyId);
    if (_eventSubs.containsKey(key)) return;
    final DaemonClient client = _clientFor(daemonId);
    _eventSubs[key] = client.buddyEvents(buddyId).listen((entry) {
      if (_disposed) return;
      final bool includeSilent = _showQuietChecks[key] ?? false;
      if (!entry.visible && !includeSilent) return;
      final List<({int seq, SessionEvent event})>? inflight = _pendingLive[key];
      if (inflight != null) {
        inflight.add((seq: entry.seq, event: entry.event));
      }
      // Avoid duplicates if a buffered proactive event is flushed or replayed.
      if (entry.seq > 0 && entry.seq <= (_maxSeq[key] ?? 0)) {
        if (_retireAcknowledgedBySeq(key, entry.seq)) {
          notifyListeners();
        }
        return;
      }
      final List<SessionEvent> list = _events[key] ??= <SessionEvent>[];
      if (entry.seq > 0) {
        _maxSeq[key] = entry.seq;
        _oldestSeq.putIfAbsent(key, () => entry.seq);
      }
      _appendOrMerge(list, entry.event);
      _bumpRevision(key);
      _noteLiveEvent(key, entry.event);
      notifyListeners();
    });
  }

  void _bumpRevision(_BuddyKey key) {
    _revisions[key] = (_revisions[key] ?? 0) + 1;
  }

  void _noteLiveEvent(_BuddyKey key, SessionEvent event) {
    switch (event) {
      case final UserMessageEvent message:
        _deliverOutgoing(key, message);
        _reconcilePendingSend(key, message);
      case TurnCompleteEvent():
      case SessionErrorEvent():
        _dropAcknowledged(key);
      default:
        break;
    }
  }

  /// Retires the oldest outgoing message [event] echoes, remembering its seq
  /// so the timeline can celebrate that arrival with [DeliveredPop].
  void _deliverOutgoing(_BuddyKey key, UserMessageEvent event) {
    final List<OutgoingMessage>? outgoing = _outgoing[key];
    if (outgoing == null || outgoing.isEmpty) return;
    final int? seq = event.seq;
    if (seq != null && _retireAcknowledgedBySeq(key, seq)) return;
    for (int i = 0; i < outgoing.length; i++) {
      final OutgoingMessage message = outgoing[i];
      if (message.text != event.text ||
          message.attachments.length != event.attachments.length) {
        continue;
      }
      outgoing.removeAt(i);
      (_retiredByEcho[key] ??= <int>{}).add(message.id);
      _acknowledgedSeqs[key]?.remove(message.id);
      if (seq != null) {
        (_deliveredSeqs[key] ??= <int>{}).add(seq);
      }
      return;
    }
  }

  void _reconcilePendingSend(_BuddyKey key, UserMessageEvent event) {
    final PendingDraftSend? pending = _pendingSends[key];
    if (pending == null || !pending.matchesUserMessage(event)) return;
    _pendingSends.remove(key);
    final int? seq = event.seq;
    if (seq != null) (_deliveredSeqs[key] ??= <int>{}).add(seq);
    _reconciledSendRevisions[key] = (_reconciledSendRevisions[key] ?? 0) + 1;
    pending.onConfirmed?.call();
  }

  /// Retires an acknowledged outgoing message whose exact daemon-assigned [seq]
  /// has appeared in live events or a resynced history page.
  bool _retireAcknowledgedBySeq(_BuddyKey key, int? seq) {
    if (seq == null) return false;
    final Map<int, int>? acked = _acknowledgedSeqs[key];
    if (acked == null || acked.isEmpty) return false;
    int? matchedId;
    for (final MapEntry<int, int> entry in acked.entries) {
      if (entry.value == seq) {
        matchedId = entry.key;
        break;
      }
    }
    if (matchedId == null) return false;
    acked.remove(matchedId);
    final List<OutgoingMessage>? outgoing = _outgoing[key];
    outgoing?.removeWhere((OutgoingMessage m) => m.id == matchedId);
    (_deliveredSeqs[key] ??= <int>{}).add(seq);
    return true;
  }

  void _dropAcknowledged(_BuddyKey key) {
    final Map<int, int>? acked = _acknowledgedSeqs[key];
    if (acked == null || acked.isEmpty) return;
    final Set<int> ids = Set<int>.of(acked.keys);
    _outgoing[key]?.removeWhere((OutgoingMessage m) => ids.contains(m.id));
    acked.clear();
  }

  static void _appendOrMerge(List<SessionEvent> list, SessionEvent event) {
    if (list.isNotEmpty) {
      final SessionEvent last = list.last;
      if (last is AgentMessageChunkEvent &&
          event is AgentMessageChunkEvent &&
          last.messageId != null &&
          last.messageId == event.messageId) {
        list[list.length - 1] = AgentMessageChunkEvent(
          text: '${last.text}${event.text}',
          messageId: last.messageId,
          seq: last.seq ?? event.seq,
          timestamp: last.timestamp ?? event.timestamp,
        );
        return;
      }
      if (last is AgentThoughtChunkEvent &&
          event is AgentThoughtChunkEvent &&
          last.messageId != null &&
          last.messageId == event.messageId) {
        list[list.length - 1] = AgentThoughtChunkEvent(
          text: '${last.text}${event.text}',
          messageId: last.messageId,
          seq: last.seq ?? event.seq,
          timestamp: last.timestamp ?? event.timestamp,
        );
        return;
      }
    }
    list.add(event);
  }

  Future<void> refresh(String daemonId) async {
    _loadingByDaemon[daemonId] = true;
    _errorByDaemon[daemonId] = null;
    notifyListeners();
    try {
      _ensureDaemonSubscribed(daemonId);
      final List<Buddy> list = await _clientFor(daemonId).listBuddies();
      if (_disposed) return;
      _buddiesByDaemon[daemonId] = List<Buddy>.of(list);
      _errorByDaemon[daemonId] = null;
    } on Object catch (error) {
      if (_disposed) return;
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      rethrow;
    } finally {
      if (!_disposed) {
        _loadingByDaemon[daemonId] = false;
        notifyListeners();
      }
    }
  }

  static Future<({T? value, Object? error, StackTrace? stack})> _capture<T>(
    Future<T> future,
  ) async {
    try {
      return (value: await future, error: null, stack: null);
    } on Object catch (error, stack) {
      return (value: null, error: error, stack: stack);
    }
  }

  /// Loads timeline history, memos, watchers, and recent turns for one Buddy.
  ///
  /// Each endpoint settles independently so a failure in a secondary panel
  /// (for example `buddies.turns` failing to decode a newer turn source) never
  /// discards the chat timeline. Does not call [markRead] — only an actively
  /// viewed foreground [BuddyChatPane] marks a Buddy read so background
  /// reconnect resyncs never wipe unreads for unseen Buddies.
  Future<void> loadBuddyDetails(
    String daemonId,
    String buddyId, {
    bool resync = false,
  }) async {
    final _BuddyKey key = (daemonId: daemonId, buddyId: buddyId);
    final int generation = (_loadGeneration[key] ?? 0) + 1;
    _loadGeneration[key] = generation;
    _ensureDaemonSubscribed(daemonId);
    _ensureEventSubscribed(daemonId, buddyId);
    _loadingHistory[key] = true;
    if (resync && (_historyLoaded[key] ?? false)) {
      _resyncing[key] = true;
    }
    _historyError.remove(key);
    _pendingLive[key] = <({int seq, SessionEvent event})>[];
    notifyListeners();
    try {
      final DaemonClient client = _clientFor(daemonId);
      final bool includeSilent = _showQuietChecks[key] ?? false;
      final Future<({BuddyHistoryPage? value, Object? error, StackTrace? stack})>
      historyFuture = _capture(
        client.buddyHistory(
          buddyId,
          limit: historyPageSize,
          includeSilent: includeSilent,
        ),
      );
      final Future<({List<BuddyMemo>? value, Object? error, StackTrace? stack})>
      memosFuture = _capture(client.listBuddyMemos(buddyId));
      final Future<
        ({List<BuddyWatcher>? value, Object? error, StackTrace? stack})
      >
      watchersFuture = _capture(client.listBuddyWatchers(buddyId));
      final Future<({List<BuddyTurn>? value, Object? error, StackTrace? stack})>
      turnsFuture = _capture(client.listBuddyTurns(buddyId));

      final ({BuddyHistoryPage? value, Object? error, StackTrace? stack})
      historyRes = await historyFuture;
      final ({List<BuddyMemo>? value, Object? error, StackTrace? stack})
      memosRes = await memosFuture;
      final ({List<BuddyWatcher>? value, Object? error, StackTrace? stack})
      watchersRes = await watchersFuture;
      final ({List<BuddyTurn>? value, Object? error, StackTrace? stack})
      turnsRes = await turnsFuture;

      if (_disposed || _loadGeneration[key] != generation) return;

      final List<({int seq, SessionEvent event})> inflightLive =
          _pendingLive.remove(key) ?? const <({int seq, SessionEvent event})>[];

      if (historyRes.error == null) {
        final BuddyHistoryPage page = historyRes.value!;
        final List<SessionEvent> merged = <SessionEvent>[];
        for (final SessionEvent event in page.events) {
          _appendOrMerge(merged, event);
          _retireAcknowledgedBySeq(key, event.seq);
          if (event is UserMessageEvent) _reconcilePendingSend(key, event);
        }
        int? firstSeq = page.events.isEmpty ? null : page.events.first.seq;
        int? lastSeq = page.events.isEmpty ? null : page.events.last.seq;
        for (final ({int seq, SessionEvent event}) live in inflightLive) {
          if (live.seq > 0 && live.seq <= (lastSeq ?? 0)) continue;
          _appendOrMerge(merged, live.event);
          _noteLiveEvent(key, live.event);
          if (live.seq > 0) {
            firstSeq ??= live.seq;
            lastSeq = live.seq;
          }
        }
        _events[key] = merged;
        _bumpRevision(key);
        if (firstSeq != null) {
          _oldestSeq[key] = firstSeq;
        } else {
          _oldestSeq.remove(key);
        }
        if (lastSeq != null) {
          _maxSeq[key] = lastSeq;
        } else {
          _maxSeq.remove(key);
        }
        _hasMoreHistory[key] = page.hasMore;
        _historyLoaded[key] = true;
        _historyError.remove(key);
      } else {
        _historyError[key] = historyRes.error;
      }

      if (memosRes.error == null) {
        _memos[key] = List<BuddyMemo>.of(memosRes.value!);
      }
      if (watchersRes.error == null) {
        _watchers[key] = List<BuddyWatcher>.of(watchersRes.value!);
      }
      if (turnsRes.error == null) {
        _turns[key] = List<BuddyTurn>.of(turnsRes.value!);
      }

      final Object? firstError =
          historyRes.error ??
          memosRes.error ??
          watchersRes.error ??
          turnsRes.error;
      if (firstError != null) {
        final StackTrace? firstStack = historyRes.error != null
            ? historyRes.stack
            : memosRes.error != null
            ? memosRes.stack
            : watchersRes.error != null
            ? watchersRes.stack
            : turnsRes.stack;
        _lastError = firstError;
        _errorByDaemon[daemonId] = firstError;
        if (firstStack != null) {
          Error.throwWithStackTrace(firstError, firstStack);
        }
        throw firstError;
      }
    } on Object catch (error) {
      if (_disposed) return;
      if (_loadGeneration[key] == generation) {
        _pendingLive.remove(key);
        if (!(_historyLoaded[key] ?? false) && _historyError[key] == null) {
          _historyError[key] = error;
        }
      }
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      rethrow;
    } finally {
      if (!_disposed && _loadGeneration[key] == generation) {
        _loadingHistory[key] = false;
        _resyncing[key] = false;
        notifyListeners();
      }
    }
  }

  Future<void> loadMoreHistory(String daemonId, String buddyId) async {
    final _BuddyKey key = (daemonId: daemonId, buddyId: buddyId);
    if ((_loadingOlderHistory[key] ?? false) ||
        (_loadingHistory[key] ?? false) ||
        !(_hasMoreHistory[key] ?? false)) {
      return;
    }
    final int? beforeSeq = _oldestSeq[key];
    if (beforeSeq == null) {
      _hasMoreHistory[key] = false;
      notifyListeners();
      return;
    }
    _loadingOlderHistory[key] = true;
    notifyListeners();
    try {
      final BuddyHistoryPage page = await _clientFor(daemonId).buddyHistory(
        buddyId,
        beforeSeq: beforeSeq,
        limit: historyPageSize,
        includeSilent: _showQuietChecks[key] ?? false,
      );
      if (_disposed) return;
      if (page.events.isEmpty) {
        _hasMoreHistory[key] = false;
        return;
      }
      final int? pageOldest = page.events.first.seq;
      if (pageOldest == null || pageOldest >= beforeSeq) {
        _hasMoreHistory[key] = false;
        return;
      }
      _oldestSeq[key] = pageOldest;
      final List<SessionEvent> current = _events[key] ?? const <SessionEvent>[];
      final List<SessionEvent> combined = <SessionEvent>[];
      for (final SessionEvent event in page.events) {
        _appendOrMerge(combined, event);
      }
      for (final SessionEvent event in current) {
        _appendOrMerge(combined, event);
      }
      _events[key] = combined;
      _bumpRevision(key);
      _hasMoreHistory[key] = page.hasMore;
    } on Object catch (error) {
      if (_disposed) return;
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      rethrow;
    } finally {
      if (!_disposed) {
        _loadingOlderHistory[key] = false;
        notifyListeners();
      }
    }
  }

  Future<void> toggleShowQuietChecks(String daemonId, String buddyId) async {
    final _BuddyKey key = (daemonId: daemonId, buddyId: buddyId);
    _showQuietChecks[key] = !(_showQuietChecks[key] ?? false);
    notifyListeners();
    await loadBuddyDetails(daemonId, buddyId);
  }

  Future<Buddy> createBuddy(
    String daemonId, {
    required String name,
    required String providerId,
    String persona = '',
    String? color,
    String? model,
    String? thinkingLevel,
    String? subSessionProviderId,
    String? subSessionModel,
    String? subSessionThinkingLevel,
    String? voiceModel,
    String? voiceName,
    int heartbeatMinutes = kDefaultBuddyHeartbeatMinutes,
    int sessionIdleMinutes = kDefaultBuddySessionIdleMinutes,
    int maxContextTokens = kDefaultBuddyMaxContextTokens,
    int maxSessionTurns = kDefaultBuddyMaxSessionTurns,
    String? quietHoursStart,
    String? quietHoursEnd,
    bool autoApproveWatchers = false,
  }) async {
    try {
      _ensureDaemonSubscribed(daemonId);
      final Buddy created = await _clientFor(daemonId).createBuddy(
        name: name,
        providerId: providerId,
        persona: persona,
        color: color,
        model: model,
        thinkingLevel: thinkingLevel,
        subSessionProviderId: subSessionProviderId,
        subSessionModel: subSessionModel,
        subSessionThinkingLevel: subSessionThinkingLevel,
        voiceModel: voiceModel,
        voiceName: voiceName,
        heartbeatMinutes: heartbeatMinutes,
        sessionIdleMinutes: sessionIdleMinutes,
        maxContextTokens: maxContextTokens,
        maxSessionTurns: maxSessionTurns,
        quietHoursStart: quietHoursStart,
        quietHoursEnd: quietHoursEnd,
        autoApproveWatchers: autoApproveWatchers,
      );
      if (!_disposed) {
        _upsertBuddyLocal(daemonId, created);
        notifyListeners();
      }
      return created;
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<Buddy> updateBuddy(
    String daemonId,
    String buddyId, {
    String? name,
    String? persona,
    bool clearColor = false,
    String? color,
    String? providerId,
    bool clearModel = false,
    String? model,
    bool clearThinkingLevel = false,
    String? thinkingLevel,
    bool clearSubSessionProvider = false,
    String? subSessionProviderId,
    bool clearSubSessionModel = false,
    String? subSessionModel,
    bool clearSubSessionThinkingLevel = false,
    String? subSessionThinkingLevel,
    bool clearVoiceModel = false,
    String? voiceModel,
    bool clearVoiceName = false,
    String? voiceName,
    int? heartbeatMinutes,
    int? sessionIdleMinutes,
    int? maxContextTokens,
    int? maxSessionTurns,
    bool clearQuietHours = false,
    String? quietHoursStart,
    String? quietHoursEnd,
    bool? autoApproveWatchers,
    bool? paused,
  }) async {
    try {
      final Buddy updated = await _clientFor(daemonId).updateBuddy(
        buddyId,
        name: name,
        persona: persona,
        clearColor: clearColor,
        color: color,
        providerId: providerId,
        clearModel: clearModel,
        model: model,
        clearThinkingLevel: clearThinkingLevel,
        thinkingLevel: thinkingLevel,
        clearSubSessionProvider: clearSubSessionProvider,
        subSessionProviderId: subSessionProviderId,
        clearSubSessionModel: clearSubSessionModel,
        subSessionModel: subSessionModel,
        clearSubSessionThinkingLevel: clearSubSessionThinkingLevel,
        subSessionThinkingLevel: subSessionThinkingLevel,
        clearVoiceModel: clearVoiceModel,
        voiceModel: voiceModel,
        clearVoiceName: clearVoiceName,
        voiceName: voiceName,
        heartbeatMinutes: heartbeatMinutes,
        sessionIdleMinutes: sessionIdleMinutes,
        maxContextTokens: maxContextTokens,
        maxSessionTurns: maxSessionTurns,
        clearQuietHours: clearQuietHours,
        quietHoursStart: quietHoursStart,
        quietHoursEnd: quietHoursEnd,
        autoApproveWatchers: autoApproveWatchers,
        paused: paused,
      );
      if (!_disposed) {
        _upsertBuddyLocal(daemonId, updated);
        notifyListeners();
      }
      return updated;
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<void> deleteBuddy(String daemonId, String buddyId) async {
    try {
      await _clientFor(daemonId).deleteBuddy(buddyId);
      if (!_disposed) {
        _removeBuddyLocal(daemonId, buddyId);
        notifyListeners();
      }
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<void> sendMessage(
    String daemonId,
    String buddyId,
    String text, {
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
    void Function(double progress)? onUploadProgress,
    String? draftText,
    VoidCallback? onDraftConfirmed,
  }) async {
    final _BuddyKey key = (daemonId: daemonId, buddyId: buddyId);
    final List<OutgoingAttachment> outgoing = streamOversizedAttachments(
      attachments,
    );
    final bool hasStreamed = outgoing.any(
      (OutgoingAttachment a) => a is StreamedAttachment,
    );
    final DaemonClient client = _clientFor(daemonId);
    final List<String> uploadIds = <String>[];
    final ValueNotifier<double>? progress = hasStreamed
        ? ValueNotifier<double>(0)
        : null;
    void forwardProgress() => onUploadProgress?.call(progress!.value);
    if (progress != null && onUploadProgress != null) {
      progress.addListener(forwardProgress);
    }
    final OutgoingMessage pending = OutgoingMessage(
      id: _nextOutgoingId++,
      text: text,
      attachments: outgoing,
      upload: progress,
      timestamp: DateTime.now().toUtc(),
    );
    (_outgoing[key] ??= <OutgoingMessage>[]).add(pending);
    if (!_disposed) notifyListeners();
    PendingDraftSend? tracked;
    try {
      _ensureDaemonSubscribed(daemonId);
      _ensureEventSubscribed(daemonId, buddyId);
      final List<OutgoingAttachment> sent = hasStreamed
          ? await uploadStreamedAttachments(
              client,
              outgoing,
              uploadIds,
              progress!,
            )
          : outgoing;
      if (draftText != null &&
          (_historyLoaded[key] ?? false) &&
          client.isConnected) {
        tracked = PendingDraftSend(
          draftText: draftText,
          wireText: text,
          attachmentNames: <String>[
            for (final OutgoingAttachment a in attachments) a.name,
          ],
          attachmentMimeTypes: <String>[
            for (final OutgoingAttachment a in attachments) a.mimeType,
          ],
          afterSeq: _maxSeq[key] ?? 0,
          onConfirmed: onDraftConfirmed,
        );
        _pendingSends[key] = tracked;
      } else {
        _pendingSends.remove(key);
      }
      final int seq = await client.sendBuddyMessage(
        buddyId,
        text,
        attachments: sent,
      );
      if (tracked != null && identical(_pendingSends[key], tracked)) {
        _pendingSends.remove(key);
      }
      _retiredByEcho[key]?.remove(pending.id);
      if (_disposed) return;
      final List<OutgoingMessage>? list = _outgoing[key];
      if (list != null && list.contains(pending)) {
        final bool alreadyPersisted =
            _events[key]?.any((SessionEvent e) => e.seq == seq) ?? false;
        if (alreadyPersisted) {
          list.remove(pending);
          (_deliveredSeqs[key] ??= <int>{}).add(seq);
          notifyListeners();
        } else {
          (_acknowledgedSeqs[key] ??= <int, int>{})[pending.id] = seq;
        }
      }
    } on Object catch (error) {
      if (error is DaemonConnectionError &&
          (_retiredByEcho[key]?.remove(pending.id) ?? false)) {
        if (tracked != null && identical(_pendingSends[key], tracked)) {
          _pendingSends.remove(key);
        }
        return;
      }
      _retiredByEcho[key]?.remove(pending.id);
      if (error is! DaemonConnectionError &&
          tracked != null &&
          identical(_pendingSends[key], tracked)) {
        _pendingSends.remove(key);
      }
      _outgoing[key]?.remove(pending);
      _acknowledgedSeqs[key]?.remove(pending.id);
      for (final String id in uploadIds) {
        unawaited(
          client.cancelUpload(id).then<void>((_) {}, onError: (Object _) {}),
        );
      }
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    } finally {
      if (progress != null && onUploadProgress != null) {
        progress.removeListener(forwardProgress);
      }
    }
  }

  Future<void> cancel(String daemonId, String buddyId) async {
    try {
      await _clientFor(daemonId).cancelBuddy(buddyId);
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<Buddy> markRead(String daemonId, String buddyId) async {
    final Buddy? previous = buddyById(daemonId, buddyId);
    if (previous != null && previous.unreadCount > 0 && !_disposed) {
      _upsertBuddyLocal(daemonId, previous.copyWith(unreadCount: 0));
      notifyListeners();
    }
    try {
      final Buddy updated = await _clientFor(daemonId).markBuddyRead(buddyId);
      if (!_disposed) {
        _upsertBuddyLocal(daemonId, updated);
        notifyListeners();
      }
      return updated;
    } on Object catch (error) {
      if (!_disposed && previous != null && previous.unreadCount > 0) {
        final Buddy? current = buddyById(daemonId, buddyId);
        if (current != null && current.unreadCount == 0) {
          _upsertBuddyLocal(
            daemonId,
            current.copyWith(unreadCount: previous.unreadCount),
          );
        }
      }
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<void> nudge(String daemonId, String buddyId) async {
    try {
      _ensureEventSubscribed(daemonId, buddyId);
      await _clientFor(daemonId).nudgeBuddy(buddyId);
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<Buddy> probeModels(String daemonId, String buddyId) async {
    try {
      final Buddy updated = await _clientFor(daemonId).probeBuddyModels(buddyId);
      if (!_disposed) {
        _upsertBuddyLocal(daemonId, updated);
        notifyListeners();
      }
      return updated;
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<BuddyMemo> upsertMemo(
    String daemonId,
    String buddyId, {
    int? id,
    String? key,
    required String content,
    DateTime? expiresAt,
  }) async {
    try {
      final BuddyMemo memo = await _clientFor(daemonId).upsertBuddyMemo(
        buddyId,
        id: id,
        key: key,
        content: content,
        expiresAt: expiresAt,
      );
      if (!_disposed) {
        final List<BuddyMemo> memos = await _clientFor(daemonId).listBuddyMemos(
          buddyId,
        );
        _memos[(daemonId: daemonId, buddyId: buddyId)] = List<BuddyMemo>.of(
          memos,
        );
        notifyListeners();
      }
      return memo;
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<void> deleteMemo(String daemonId, String buddyId, int memoId) async {
    try {
      await _clientFor(daemonId).deleteBuddyMemo(buddyId, memoId);
      if (!_disposed) {
        _memos[(daemonId: daemonId, buddyId: buddyId)]?.removeWhere(
          (BuddyMemo m) => m.id == memoId,
        );
        notifyListeners();
      }
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<BuddyWatcher> approveWatcher(
    String daemonId,
    String buddyId,
    String watcherId,
  ) async {
    try {
      final BuddyWatcher approved = await _clientFor(daemonId)
          .approveBuddyWatcher(buddyId, watcherId);
      if (!_disposed) {
        _replaceWatcherLocal(daemonId, buddyId, approved);
        notifyListeners();
      }
      return approved;
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<BuddyWatcher> setWatcherEnabled(
    String daemonId,
    String buddyId,
    String watcherId,
    bool enabled,
  ) async {
    try {
      final BuddyWatcher updated = await _clientFor(daemonId)
          .setBuddyWatcherEnabled(buddyId, watcherId, enabled);
      if (!_disposed) {
        _replaceWatcherLocal(daemonId, buddyId, updated);
        notifyListeners();
      }
      return updated;
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<void> deleteWatcher(
    String daemonId,
    String buddyId,
    String watcherId,
  ) async {
    try {
      await _clientFor(daemonId).deleteBuddyWatcher(buddyId, watcherId);
      if (!_disposed) {
        _watchers[(daemonId: daemonId, buddyId: buddyId)]?.removeWhere(
          (BuddyWatcher w) => w.id == watcherId,
        );
        notifyListeners();
      }
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<({BuddyWatcher watcher, bool matched})> runWatcherNow(
    String daemonId,
    String buddyId,
    String watcherId,
  ) async {
    try {
      final ({BuddyWatcher watcher, bool matched}) res = await _clientFor(
        daemonId,
      ).runBuddyWatcherNow(buddyId, watcherId);
      if (!_disposed) {
        _replaceWatcherLocal(daemonId, buddyId, res.watcher);
        notifyListeners();
      }
      return res;
    } on Object catch (error) {
      _lastError = error;
      _errorByDaemon[daemonId] = error;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  Future<void> _refreshTurnsQuietly(String daemonId, String buddyId) async {
    try {
      final List<BuddyTurn> turns = await _clientFor(daemonId).listBuddyTurns(
        buddyId,
      );
      if (_disposed) return;
      _turns[(daemonId: daemonId, buddyId: buddyId)] = List<BuddyTurn>.of(
        turns,
      );
      notifyListeners();
    } on Object {
      // Background refresh on turn completion; ignore transient errors.
    }
  }

  void _upsertBuddyLocal(String daemonId, Buddy buddy) {
    final List<Buddy> list = _buddiesByDaemon[daemonId] ??= <Buddy>[];
    final int idx = list.indexWhere((Buddy b) => b.id == buddy.id);
    if (idx >= 0) {
      list[idx] = buddy;
    } else {
      list.add(buddy);
    }
  }

  void _removeBuddyLocal(String daemonId, String buddyId) {
    _buddiesByDaemon[daemonId]?.removeWhere((Buddy b) => b.id == buddyId);
    final _BuddyKey key = (daemonId: daemonId, buddyId: buddyId);
    unawaited(_eventSubs.remove(key)?.cancel());
    _events.remove(key);
    _revisions.remove(key);
    _oldestSeq.remove(key);
    _maxSeq.remove(key);
    _hasMoreHistory.remove(key);
    _loadingHistory.remove(key);
    _loadingOlderHistory.remove(key);
    _resyncing.remove(key);
    _historyLoaded.remove(key);
    _historyError.remove(key);
    _loadGeneration.remove(key);
    _pendingLive.remove(key);
    _outgoing.remove(key);
    _acknowledgedSeqs.remove(key);
    _retiredByEcho.remove(key);
    _pendingSends.remove(key);
    _reconciledSendRevisions.remove(key);
    _deliveredSeqs.remove(key);
    _showQuietChecks.remove(key);
    _memos.remove(key);
    _watchers.remove(key);
    _turns.remove(key);
  }

  void _replaceWatcherLocal(
    String daemonId,
    String buddyId,
    BuddyWatcher watcher,
  ) {
    final List<BuddyWatcher> list =
        _watchers[(daemonId: daemonId, buddyId: buddyId)] ??= <BuddyWatcher>[];
    final int idx = list.indexWhere((BuddyWatcher w) => w.id == watcher.id);
    if (idx >= 0) {
      list[idx] = watcher;
    } else {
      list.add(watcher);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    for (final _DaemonSubs subs in _daemonSubs.values) {
      subs.cancel();
    }
    _daemonSubs.clear();
    for (final StreamSubscription<({int seq, bool visible, SessionEvent event})>
        sub in _eventSubs.values) {
      unawaited(sub.cancel());
    }
    _eventSubs.clear();
    super.dispose();
  }
}
