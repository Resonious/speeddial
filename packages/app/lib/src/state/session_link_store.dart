import 'dart:async';

import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../api/daemon_client.dart';
import '../api/local_history.dart';
import '../api/ws_daemon_client.dart';
import '../scope.dart';
import 'store_base.dart';

typedef _SessionLinkResult = ({
  String daemonId,
  Session? session,
  Object? error,
});

class _SupersededLinkRequest implements Exception {
  const _SupersededLinkRequest();
}

class SessionLinkException implements Exception {
  const SessionLinkException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Resolves notification links using saved daemon connections. Never adds a
/// connection or takes credentials from a link. Only the latest open wins.
class SessionLinkStore extends StoreBase {
  SessionLinkStore(
    this._data, {
    this.retryDelays = _defaultRetryDelays,
    this.fullTimeoutThreshold = _defaultFullTimeoutThreshold,
  });

  static const List<Duration> _defaultRetryDelays = <Duration>[
    Duration.zero,
    Duration(milliseconds: 350),
    Duration(milliseconds: 700),
  ];
  static const Duration _defaultFullTimeoutThreshold = Duration(seconds: 5);

  final AppData _data;
  final List<Duration> retryDelays;
  final Duration fullTimeoutThreshold;
  int _request = 0;
  Object? _lastError;
  Object? get lastError => _lastError;

  Future<bool> open(SessionLink link) async {
    final int request = ++_request;
    _lastError = null;
    notifyListeners();
    try {
      // Fast path: if this session is already cached on exactly one active
      // daemon (or already selected on one), switch to it immediately without
      // waiting on a stale background WebSocket to reconnect.
      final List<({String daemonId, Session session})> cached =
          <({String daemonId, Session session})>[];
      for (final DaemonEndpoint endpoint in _data.connections.activeEndpoints) {
        final Session? existing = _data.sessions.sessionOnDaemon(
          endpoint.id,
          link.sessionId,
        );
        if (existing != null && existing.projectId == link.projectId) {
          cached.add((daemonId: endpoint.id, session: existing));
        }
      }
      if (cached.length == 1) {
        final ({String daemonId, Session session}) match = cached.single;
        _data.selection.selectSession(
          daemonId: match.daemonId,
          projectId: match.session.projectId,
          sessionId: match.session.id,
        );
        return true;
      }
      if (cached.isEmpty && _isActiveSelectedSession(link)) {
        return true;
      }

      final List<_SessionLinkResult>
      results = await Future.wait<_SessionLinkResult>(
        _data.connections.activeEndpoints.map((DaemonEndpoint endpoint) async {
          try {
            final DaemonClient client = _data.clientFor(endpoint.id);
            final List<Session> listed = await _runWithReconnectRetry(
              client,
              request,
              () => client.listSessions(
                projectId: link.projectId,
                includeArchived: true,
              ),
            );
            if (isDisposed || _data.isDisposed || request != _request) {
              return (daemonId: endpoint.id, session: null, error: null);
            }
            Session? session;
            for (final Session candidate in listed) {
              if (candidate.id == link.sessionId &&
                  candidate.projectId == link.projectId) {
                session = candidate;
                break;
              }
            }
            return (daemonId: endpoint.id, session: session, error: null);
          } on _SupersededLinkRequest {
            return (daemonId: endpoint.id, session: null, error: null);
          } on Object catch (error) {
            // Other saved daemons may still resolve the link. Retain failures
            // and surface one if none succeeds.
            return (daemonId: endpoint.id, session: null, error: error);
          }
        }),
      );
      if (isDisposed || _data.isDisposed || request != _request) return false;
      final matches = results
          .where((result) => result.session != null)
          .toList();
      if (matches.length > 1) {
        throw const SessionLinkException(
          'This session exists on multiple daemons. Choose it in the session list.',
        );
      }
      if (matches.isEmpty) {
        final List<({String daemonId, Session session})> offlineMatches =
            await _findInLocalHistory(results, link);
        if (isDisposed || _data.isDisposed || request != _request) return false;
        if (offlineMatches.length > 1) {
          throw const SessionLinkException(
            'This session exists on multiple daemons. Choose it in the session list.',
          );
        }
        if (offlineMatches.length == 1) {
          final ({String daemonId, Session session}) match =
              offlineMatches.single;
          _data.sessions.rememberSearchResult(match.daemonId, match.session);
          _data.selection.selectSession(
            daemonId: match.daemonId,
            projectId: link.projectId,
            sessionId: link.sessionId,
          );
          return true;
        }
        for (final result in results) {
          if (result.error != null) throw result.error!;
        }
        throw const SessionLinkException(
          'This session is not available on your configured daemons.',
        );
      }
      final match = matches.single;
      _data.sessions.rememberSearchResult(match.daemonId, match.session!);
      _data.selection.selectSession(
        daemonId: match.daemonId,
        projectId: link.projectId,
        sessionId: link.sessionId,
      );
      return true;
    } on Object catch (error) {
      if (isDisposed || _data.isDisposed || request != _request) return false;
      _lastError = error;
      notifyListeners();
      rethrow;
    }
  }

  Future<bool> openBuddy(BuddyLink link) async {
    final int request = ++_request;
    _lastError = null;
    notifyListeners();
    try {
      // Fast path: if this Buddy is already cached on exactly one active
      // daemon (or already selected on one), switch to it immediately without
      // waiting on a stale background WebSocket to reconnect.
      final List<({String daemonId, Buddy buddy})> cached =
          <({String daemonId, Buddy buddy})>[];
      for (final DaemonEndpoint endpoint in _data.connections.activeEndpoints) {
        final Buddy? existing = _data.buddies.buddyById(
          endpoint.id,
          link.buddyId,
        );
        if (existing != null) {
          cached.add((daemonId: endpoint.id, buddy: existing));
        }
      }
      if (cached.length == 1) {
        final ({String daemonId, Buddy buddy}) match = cached.single;
        _data.selection.selectBuddy(
          daemonId: match.daemonId,
          buddyId: link.buddyId,
        );
        unawaited(
          _data.buddies
              .loadBuddyDetails(match.daemonId, link.buddyId)
              .catchError((Object _) {}),
        );
        return true;
      }
      if (cached.isEmpty && _isActiveSelectedBuddy(link)) {
        final String daemonId = _data.selection.selectedDaemonId!;
        unawaited(
          _data.buddies
              .loadBuddyDetails(daemonId, link.buddyId)
              .catchError((Object _) {}),
        );
        return true;
      }

      final List<({String daemonId, Buddy? buddy, Object? error})> results =
          await Future.wait(
            _data.connections.activeEndpoints.map((
              DaemonEndpoint endpoint,
            ) async {
              try {
                final DaemonClient client = _data.clientFor(endpoint.id);
                final List<Buddy> listed = await _runWithReconnectRetry(
                  client,
                  request,
                  client.listBuddies,
                );
                if (isDisposed || _data.isDisposed || request != _request) {
                  return (daemonId: endpoint.id, buddy: null, error: null);
                }
                Buddy? match;
                for (final Buddy candidate in listed) {
                  if (candidate.id == link.buddyId) {
                    match = candidate;
                    break;
                  }
                }
                return (daemonId: endpoint.id, buddy: match, error: null);
              } on _SupersededLinkRequest {
                return (daemonId: endpoint.id, buddy: null, error: null);
              } on Object catch (error) {
                return (daemonId: endpoint.id, buddy: null, error: error);
              }
            }),
          );
      if (isDisposed || _data.isDisposed || request != _request) return false;
      final matches = results.where((r) => r.buddy != null).toList();
      if (matches.length > 1) {
        throw const SessionLinkException(
          'This Buddy exists on multiple daemons. Choose it in the Buddy list.',
        );
      }
      if (matches.isEmpty) {
        for (final result in results) {
          if (result.error != null) throw result.error!;
        }
        throw const SessionLinkException(
          'This Buddy is not available on your configured daemons.',
        );
      }
      final match = matches.single;
      _data.buddies.rememberBuddy(match.daemonId, match.buddy!);
      _data.selection.selectBuddy(
        daemonId: match.daemonId,
        buddyId: link.buddyId,
      );
      unawaited(
        _data.buddies
            .loadBuddyDetails(match.daemonId, link.buddyId)
            .catchError((Object _) {}),
      );
      return true;
    } on Object catch (error) {
      if (isDisposed || _data.isDisposed || request != _request) return false;
      _lastError = error;
      notifyListeners();
      rethrow;
    }
  }

  bool _isActiveSelectedSession(SessionLink link) {
    final String? daemonId = _data.selection.selectedDaemonId;
    if (daemonId == null) return false;
    return _data.selection.selectedProjectId == link.projectId &&
        _data.selection.selectedSessionId == link.sessionId &&
        _data.connections.activeEndpoints.any(
          (DaemonEndpoint endpoint) => endpoint.id == daemonId,
        );
  }

  bool _isActiveSelectedBuddy(BuddyLink link) {
    final String? daemonId = _data.selection.selectedDaemonId;
    if (daemonId == null) return false;
    return _data.selection.selectedBuddyId == link.buddyId &&
        _data.connections.activeEndpoints.any(
          (DaemonEndpoint endpoint) => endpoint.id == daemonId,
        );
  }

  static bool _isProtocolError(Object error) =>
      error is DaemonError && error is! DaemonConnectionError;

  /// Runs [operation] against [client], ensuring a [WsDaemonClient] is
  /// connected and retrying transient transport/reconnect failures that occur
  /// while waking from mobile backgrounding or launching from a push
  /// notification. Protocol errors (such as invalid auth) fail fast.
  Future<T> _runWithReconnectRetry<T>(
    DaemonClient client,
    int request,
    Future<T> Function() operation,
  ) async {
    if (client is! WsDaemonClient) return operation();
    Object? lastError;
    Duration lastAttemptDuration = Duration.zero;
    for (int attempt = 0; attempt <= retryDelays.length; attempt++) {
      if (isDisposed || _data.isDisposed || request != _request) {
        throw const _SupersededLinkRequest();
      }
      if (attempt > 0) {
        // Avoid repeating a full connect timeout against an unreachable host,
        // while still retrying fast failures and stale in-flight handshakes.
        if (lastError is TimeoutException &&
            lastAttemptDuration >= fullTimeoutThreshold) {
          break;
        }
        final Duration delay = retryDelays[attempt - 1];
        if (delay > Duration.zero) {
          await Future<void>.delayed(delay);
          if (isDisposed || _data.isDisposed || request != _request) {
            throw const _SupersededLinkRequest();
          }
        }
        if (client.connState.value == DaemonConnectionState.connected) {
          await client.verifyLiveness();
          if (isDisposed || _data.isDisposed || request != _request) {
            throw const _SupersededLinkRequest();
          }
        }
        client.retryNow();
      }
      final Stopwatch attemptWatch = Stopwatch()..start();
      try {
        await client.connect();
        if (isDisposed || _data.isDisposed || request != _request) {
          throw const _SupersededLinkRequest();
        }
        if (!client.isConnected) {
          throw const DaemonConnectionError('daemon client is not connected');
        }
        return await operation();
      } on _SupersededLinkRequest {
        rethrow;
      } on Object catch (error) {
        if (_isProtocolError(error)) rethrow;
        lastError = error;
        lastAttemptDuration = attemptWatch.elapsed;
      }
    }
    throw lastError!;
  }

  /// Falls back to persisted offline session indices on daemons that failed
  /// with a transport error (not a protocol error), so cold notification taps
  /// can still open a previously synced session while reconnecting.
  Future<List<({String daemonId, Session session})>> _findInLocalHistory(
    List<_SessionLinkResult> results,
    SessionLink link,
  ) async {
    final List<({String daemonId, Session session})> matches =
        <({String daemonId, Session session})>[];
    for (final _SessionLinkResult result in results) {
      final Object? error = result.error;
      if (error == null || _isProtocolError(error)) continue;
      final DaemonClient client;
      try {
        client = _data.clientFor(result.daemonId);
      } on Object {
        continue;
      }
      if (client is! WsDaemonClient) continue;
      final LocalHistory? history = client.localHistory;
      if (history == null) continue;
      try {
        final List<Map<String, Object?>>? saved = await history.readIndex(
          'sessions',
        );
        if (saved == null) continue;
        for (final Map<String, Object?> row in saved) {
          final Session candidate = Session.fromJson(row);
          if (candidate.id == link.sessionId &&
              candidate.projectId == link.projectId) {
            matches.add((daemonId: result.daemonId, session: candidate));
            break;
          }
        }
      } on Object {
        // Ignore unreadable offline cache so the real transport error surfaces.
      }
    }
    return matches;
  }
}
