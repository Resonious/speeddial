import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../api/daemon_client.dart';
import '../voice/buddy_voice_transport.dart';

/// Lifecycle phase of the active Buddy voice call.
enum BuddyVoiceCallPhase { ringing, connecting, connected, reconnecting, ending }

/// Snapshot of the currently active Buddy voice call.
@immutable
class ActiveBuddyVoiceCall {
  const ActiveBuddyVoiceCall({
    required this.daemonId,
    required this.buddyId,
    required this.buddyName,
    required this.model,
    required this.startedAt,
    required this.phase,
    required this.muted,
    required this.speakerphone,
    required this.audioRoute,
    required this.runningTools,
    required this.transcript,
    this.session,
    this.connectedAt,
    this.buddyColor,
    this.liveCaption,
    this.captionSpeaker,
    this.notice,
  });

  final String daemonId;
  final String buddyId;
  final String buddyName;
  final String? buddyColor;
  final String model;
  final DateTime startedAt;
  final DateTime? connectedAt;

  /// Null while still in [BuddyVoiceCallPhase.ringing] waiting for the daemon
  /// to create the Gemini Live interaction and mint an ephemeral token.
  final BuddyVoiceCallSession? session;
  final BuddyVoiceCallPhase phase;
  final bool muted;
  final bool speakerphone;

  /// `'bluetooth' | 'wired' | 'speaker' | 'earpiece'`.
  final String audioRoute;
  final List<String> runningTools;
  final List<BuddyVoiceTranscriptSegment> transcript;
  final String? liveCaption;
  final String? captionSpeaker;
  final String? notice;

  ActiveBuddyVoiceCall copyWith({
    String? model,
    DateTime? Function()? connectedAt,
    BuddyVoiceCallSession? Function()? session,
    BuddyVoiceCallPhase? phase,
    bool? muted,
    bool? speakerphone,
    String? audioRoute,
    List<String>? runningTools,
    List<BuddyVoiceTranscriptSegment>? transcript,
    String? Function()? liveCaption,
    String? Function()? captionSpeaker,
    String? Function()? notice,
  }) => ActiveBuddyVoiceCall(
    daemonId: daemonId,
    buddyId: buddyId,
    buddyName: buddyName,
    buddyColor: buddyColor,
    model: model ?? this.model,
    startedAt: startedAt,
    connectedAt: connectedAt == null ? this.connectedAt : connectedAt(),
    session: session == null ? this.session : session(),
    phase: phase ?? this.phase,
    muted: muted ?? this.muted,
    speakerphone: speakerphone ?? this.speakerphone,
    audioRoute: audioRoute ?? this.audioRoute,
    runningTools: runningTools ?? this.runningTools,
    transcript: transcript ?? this.transcript,
    liveCaption: liveCaption == null ? this.liveCaption : liveCaption(),
    captionSpeaker: captionSpeaker == null
        ? this.captionSpeaker
        : captionSpeaker(),
    notice: notice == null ? this.notice : notice(),
  );
}

/// Manages the single live Buddy voice call across daemons, bridging Gemini
/// Live WebRTC `"events"` DataChannel payloads (`output.transcript.*`,
/// `function_call`, `interaction.requires_reconnection`) with the owning
/// SpeedDial daemon's `buddies.call.*` RPCs.
class BuddyVoiceStore extends ChangeNotifier {
  BuddyVoiceStore({
    required DaemonClient Function(String daemonId) clientFor,
    BuddyVoiceTransport? transport,
    DateTime Function()? now,
  }) : // ignore: prefer_initializing_formals
       _clientFor = clientFor,
       _transport = transport ?? MethodChannelBuddyVoiceTransport(),
       _now = now ?? DateTime.now;

  final DaemonClient Function(String daemonId) _clientFor;
  final BuddyVoiceTransport _transport;
  final DateTime Function() _now;

  final Map<String, bool> _voiceAvailableByDaemon = <String, bool>{};
  final Map<String, StringBuffer> _captionBuffers = <String, StringBuffer>{};
  final Map<String, String> _interimCaptions = <String, String>{};
  final Map<String, String> _captionSpeakers = <String, String>{};
  final List<BuddyVoiceTranscriptSegment> _unsyncedSegments =
      <BuddyVoiceTranscriptSegment>[];

  StreamSubscription<Map<String, Object?>>? _eventsSub;
  Timer? _reconnectTimer;
  Timer? _autoEndTimer;
  ActiveBuddyVoiceCall? _activeCall;
  Object? _lastError;
  String? _lastErrorMessage;
  int _errorSequence = 0;
  int _callAttemptId = 0;
  DateTime? _disconnectedAt;
  bool _reconnecting = false;
  bool _ending = false;
  bool _disposed = false;

  bool get isSupported => _transport.isSupported;

  ActiveBuddyVoiceCall? get activeCall => _activeCall;

  bool get hasActiveCall => _activeCall != null;

  Object? get lastError => _lastError;

  /// Human-readable message for the most recent async voice call error.
  String? get lastErrorMessage => _lastErrorMessage;

  /// Increments each time an async transport or stream error is reported so UI
  /// listeners can surface a toast even if the call immediately tears down.
  int get errorSequence => _errorSequence;

  bool isVoiceAvailableFor(String daemonId) =>
      _voiceAvailableByDaemon[daemonId] ?? false;

  bool hasCheckedAvailabilityFor(String daemonId) =>
      _voiceAvailableByDaemon.containsKey(daemonId);

  /// Probes `daemon.info` to learn whether the daemon has a Gemini API key
  /// configured for Buddy voice calls.
  Future<bool> refreshAvailability(String daemonId) async {
    try {
      final DaemonInfo info = await _clientFor(daemonId).info();
      if (_disposed) return false;
      final bool prev = _voiceAvailableByDaemon[daemonId] ?? false;
      _voiceAvailableByDaemon[daemonId] = info.voiceAvailable;
      if (prev != info.voiceAvailable) notifyListeners();
      return info.voiceAvailable;
    } on Object {
      return _voiceAvailableByDaemon[daemonId] ?? false;
    }
  }

  /// Starts a full-duplex voice call with [buddy] on [daemonId].
  ///
  /// Enters [BuddyVoiceCallPhase.ringing] synchronously so the UI responds on
  /// the very first frame while permissions, daemon MCP discovery, and Gemini
  /// Live interaction setup run asynchronously. Calling [endCall] while still
  /// ringing cancels the attempt cleanly and finalizes any late-arriving daemon
  /// session so nothing leaks into `onCall`.
  Future<void> startCall({
    required String daemonId,
    required Buddy buddy,
  }) async {
    if (!isSupported) {
      throw StateError('Buddy voice calls are supported on Android.');
    }
    if (_activeCall != null) {
      throw StateError('Another Buddy voice call is already active.');
    }
    _lastError = null;
    final int attemptId = ++_callAttemptId;
    final DateTime startedAt = _now().toUtc();

    _captionBuffers.clear();
    _interimCaptions.clear();
    _captionSpeakers.clear();
    _unsyncedSegments.clear();
    _disconnectedAt = null;
    _reconnecting = false;
    _ending = false;
    _ensureEventsSubscribed();

    _activeCall = ActiveBuddyVoiceCall(
      daemonId: daemonId,
      buddyId: buddy.id,
      buddyName: buddy.name,
      buddyColor: buddy.color,
      model: buddy.voiceModel ?? kDefaultBuddyVoiceModel,
      startedAt: startedAt,
      phase: BuddyVoiceCallPhase.ringing,
      muted: false,
      speakerphone: false,
      audioRoute: 'earpiece',
      runningTools: const <String>[],
      transcript: const <BuddyVoiceTranscriptSegment>[],
    );
    notifyListeners();

    BuddyVoiceCallSession? session;
    try {
      final bool granted = await _transport.requestPermissions();
      if (_disposed || _callAttemptId != attemptId) return;
      if (!granted) {
        throw StateError('Microphone permission is required to call Buddy.');
      }

      session = await _clientFor(daemonId).startBuddyVoiceCall(buddy.id);
      if (_disposed || _callAttemptId != attemptId) {
        unawaited(
          _clientFor(daemonId)
              .endBuddyVoiceCall(
                buddy.id,
                callId: session.callId,
                reason: 'cancelled while ringing',
              )
              .then<void>((_) {}, onError: (Object _) {}),
        );
        return;
      }

      _activeCall = _activeCall!.copyWith(
        model: session.model,
        session: () => session,
        phase: BuddyVoiceCallPhase.connecting,
      );
      notifyListeners();

      await _transport.startCall(
        buddyId: buddy.id,
        buddyName: buddy.name,
        callId: session.callId,
        webrtcUrl: session.webrtcUrl,
        authToken: session.authToken,
      );
    } on Object catch (error) {
      if (_callAttemptId != attemptId) {
        if (session != null) {
          unawaited(
            _clientFor(daemonId)
                .endBuddyVoiceCall(
                  buddy.id,
                  callId: session.callId,
                  reason: 'cancelled while ringing',
                )
                .then<void>((_) {}, onError: (Object _) {}),
          );
        }
        return;
      }
      _lastError = error;
      if (session != null) {
        unawaited(
          _clientFor(daemonId)
              .endBuddyVoiceCall(
                buddy.id,
                callId: session.callId,
                reason: 'failed to connect',
              )
              .then<void>((_) {}, onError: (Object _) {}),
        );
      }
      _activeCall = null;
      if (!_disposed) notifyListeners();
      rethrow;
    }
  }

  /// Toggles microphone mute on the active call.
  Future<void> toggleMute() async {
    final ActiveBuddyVoiceCall? call = _activeCall;
    if (call == null) return;
    final bool next = !call.muted;
    _activeCall = call.copyWith(muted: next);
    notifyListeners();
    await _transport.setMuted(next);
  }

  /// Toggles speakerphone vs Bluetooth earbuds / earpiece routing.
  Future<void> toggleSpeakerphone() async {
    final ActiveBuddyVoiceCall? call = _activeCall;
    if (call == null) return;
    final bool next = !call.speakerphone;
    _activeCall = call.copyWith(speakerphone: next);
    notifyListeners();
    await _transport.setSpeakerphone(next);
  }

  /// Plays a gentle local audio cue in the earbuds when a delegated Buddy
  /// sub-session finishes while a voice call is active.
  void notifySubSessionFinishedCue(String daemonId, String buddyId) {
    final ActiveBuddyVoiceCall? call = _activeCall;
    if (call == null ||
        call.daemonId != daemonId ||
        call.buddyId != buddyId ||
        call.phase != BuddyVoiceCallPhase.connected) {
      return;
    }
    unawaited(_transport.playCue('sub_session_done'));
    _activeCall = call.copyWith(
      notice: () => 'Background session finished — ask ${call.buddyName} for an update',
    );
    notifyListeners();
  }

  /// Cleanly ends the active call (or cancels a call that is still ringing),
  /// flushing any unsynced transcript segments back to the daemon so `buddy.db`
  /// records the full conversation.
  Future<void> endCall({String? reason}) async {
    final ActiveBuddyVoiceCall? call = _activeCall;
    if (call == null || _ending) return;

    // Cancel immediately if we are still ringing before the daemon has
    // returned a call session; startCall() observes the incremented attempt id
    // and cleans up any late daemon session in the background.
    final BuddyVoiceCallSession? session = call.session;
    if (session == null) {
      _callAttemptId += 1;
      _activeCall = null;
      _captionBuffers.clear();
      _interimCaptions.clear();
      _captionSpeakers.clear();
      _unsyncedSegments.clear();
      if (!_disposed) notifyListeners();
      return;
    }

    _ending = true;
    _callAttemptId += 1;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _autoEndTimer?.cancel();
    _autoEndTimer = null;

    _activeCall = call.copyWith(phase: BuddyVoiceCallPhase.ending);
    notifyListeners();

    try {
      await _transport.endCall();
    } on Object {
      // Always finalize daemon state even if native teardown reported an error.
    }

    // Flush any in-progress utterance buffer if the user hung up mid-sentence
    // before Gemini emitted `output.transcript.stop`.
    final Set<String> openIds = <String>{
      ..._captionBuffers.keys,
      ..._interimCaptions.keys,
    };
    for (final String openId in openIds) {
      final StringBuffer? buf = _captionBuffers.remove(openId);
      final String? interim = _interimCaptions.remove(openId);
      final String speaker = _captionSpeakers.remove(openId) ?? 'buddy';
      final String text = _combineCaption(buf, interim);
      if (text.isEmpty) continue;
      _unsyncedSegments.add(
        BuddyVoiceTranscriptSegment(
          id: openId,
          speaker: speaker,
          text: text,
          timestamp: _now().toUtc(),
        ),
      );
    }

    final List<BuddyVoiceTranscriptSegment> remaining =
        List<BuddyVoiceTranscriptSegment>.of(_unsyncedSegments);
    _unsyncedSegments.clear();
    try {
      await _clientFor(call.daemonId).endBuddyVoiceCall(
        call.buddyId,
        callId: session.callId,
        reason: reason,
        segments: remaining,
      );
    } on Object catch (error) {
      _lastError = error;
    } finally {
      _activeCall = null;
      _ending = false;
      _reconnecting = false;
      _disconnectedAt = null;
      _captionBuffers.clear();
      _interimCaptions.clear();
      _captionSpeakers.clear();
      if (!_disposed) notifyListeners();
    }
  }

  /// Ends a voice call owned by another device or orphaned after an app crash
  /// when this client does not hold a local [activeCall].
  Future<void> endRemoteCall({
    required String daemonId,
    required String buddyId,
    String? reason,
  }) async {
    final ActiveBuddyVoiceCall? current = _activeCall;
    if (current != null &&
        current.daemonId == daemonId &&
        current.buddyId == buddyId) {
      await endCall(reason: reason);
      return;
    }
    try {
      await _clientFor(daemonId).endBuddyVoiceCall(
        buddyId,
        reason: reason ?? 'ended remotely',
      );
    } on Object catch (error) {
      _recordError(error);
      rethrow;
    }
  }

  void _recordError(Object error) {
    _lastError = error;
    _lastErrorMessage = error.toString();
    _errorSequence += 1;
    if (!_disposed) notifyListeners();
  }

  // -------------------------------------------------------------------------
  // Native event & Gemini DataChannel dispatch
  // -------------------------------------------------------------------------

  void _ensureEventsSubscribed() {
    if (_eventsSub != null) return;
    _eventsSub = _transport.events.listen(
      _handleTransportEvent,
      onError: (Object error) {
        if (_disposed) return;
        _lastError = error;
        notifyListeners();
      },
    );
  }

  void _handleTransportEvent(Map<String, Object?> event) {
    if (_disposed) return;
    final ActiveBuddyVoiceCall? call = _activeCall;
    if (call == null) return;
    final String type = event['type'] as String? ?? '';
    switch (type) {
      case 'connectionState':
        final String state = event['state'] as String? ?? '';
        switch (state) {
          case 'connected':
            _disconnectedAt = null;
            _reconnecting = false;
            _reconnectTimer?.cancel();
            _reconnectTimer = null;
            _activeCall = call.copyWith(
              phase: BuddyVoiceCallPhase.connected,
              connectedAt: () => call.connectedAt ?? _now().toUtc(),
              notice: () => null,
            );
            notifyListeners();
          case 'reconnecting':
            _activeCall = call.copyWith(
              phase: BuddyVoiceCallPhase.reconnecting,
              notice: () => 'Reconnecting…',
            );
            notifyListeners();
          case 'disconnected':
          case 'failed':
            _disconnectedAt ??= _now().toUtc();
            _activeCall = call.copyWith(
              phase: BuddyVoiceCallPhase.reconnecting,
              notice: () => 'Signal dropped — reconnecting…',
            );
            notifyListeners();
            _scheduleReconnect(immediate: state == 'failed');
          case 'ended':
            if (!_ending) {
              unawaited(endCall(reason: 'connection closed'));
            }
        }
      case 'muteChanged':
        final bool muted = event['muted'] as bool? ?? false;
        _activeCall = call.copyWith(muted: muted);
        notifyListeners();
      case 'audioRouteChanged':
        final String route = event['route'] as String? ?? call.audioRoute;
        final bool speaker = event['speakerphone'] as bool? ?? call.speakerphone;
        _activeCall = call.copyWith(audioRoute: route, speakerphone: speaker);
        notifyListeners();
      case 'earbudsDisconnected':
        _activeCall = call.copyWith(
          muted: true,
          notice: () => 'Earbuds disconnected — muted',
        );
        notifyListeners();
      case 'audioFocusLost':
        _activeCall = call.copyWith(
          muted: true,
          notice: () => 'Paused for another call or audio app',
        );
        notifyListeners();
      case 'notificationEndRequested':
        unawaited(endCall(reason: 'ended from notification'));
      case 'error':
        final String msg = event['message'] as String? ?? 'Voice call error';
        _lastError = msg;
        _lastErrorMessage = msg;
        _errorSequence += 1;
        _activeCall = call.copyWith(notice: () => msg);
        notifyListeners();
      case 'dataChannelMessage':
        final String raw = event['payload'] as String? ?? '';
        if (raw.isNotEmpty) {
          _handleGeminiDataChannelJson(raw);
        }
    }
  }

  void _handleGeminiDataChannelJson(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    final Map<String, Object?> payload = decoded.cast<String, Object?>();
    final String eventType = payload['event_type'] as String? ?? '';

    switch (eventType) {
      case 'output.transcript.start':
        final String id =
            (payload['transcript_id'] as String?) ??
            'tr-${_now().microsecondsSinceEpoch}';
        final String speaker = _normalizeSpeaker(payload['source'] as String?);
        _captionBuffers.putIfAbsent(id, StringBuffer.new);
        _captionSpeakers[id] = speaker;

      case 'output.transcript.delta':
      case 'output.transcript':
        final String id =
            (payload['transcript_id'] as String?) ??
            'tr-${_now().microsecondsSinceEpoch}';
        final String speaker = _normalizeSpeaker(
          (payload['source'] as String?) ?? _captionSpeakers[id],
        );
        final String text =
            (payload['text'] as String?) ??
            (payload['delta'] as String?) ??
            '';
        if (text.isEmpty) return;
        final StringBuffer buf = _captionBuffers.putIfAbsent(
          id,
          StringBuffer.new,
        );
        final String transcriptionType =
            payload['transcription_type'] as String? ?? '';
        if (transcriptionType == 'interim') {
          _interimCaptions[id] = text;
        } else {
          _interimCaptions.remove(id);
          buf.write(text);
        }
        _captionSpeakers[id] = speaker;
        final String combined = _combineCaption(buf, _interimCaptions[id]);
        final ActiveBuddyVoiceCall? current = _activeCall;
        if (current != null && combined.isNotEmpty) {
          _activeCall = current.copyWith(
            liveCaption: () => combined,
            captionSpeaker: () => speaker,
          );
          notifyListeners();
        }
        if (eventType == 'output.transcript' && transcriptionType == 'final') {
          _finalizeTranscriptSegment(id);
        }

      case 'output.transcript.stop':
        final String? id = payload['transcript_id'] as String?;
        if (id != null) {
          _finalizeTranscriptSegment(id);
        }

      case 'function_call':
        final String callId =
            (payload['call_id'] as String?) ?? (payload['id'] as String?) ?? '';
        final String name = payload['name'] as String? ?? '';
        if (callId.isEmpty || name.isEmpty) return;
        final Object? rawArgs = payload['arguments'] ?? payload['args'];
        final Map<String, Object?> args = rawArgs is Map
            ? rawArgs.cast<String, Object?>()
            : const <String, Object?>{};
        unawaited(_handleFunctionCall(toolCallId: callId, name: name, args: args));

      case 'interaction.requires_reconnection':
        unawaited(_performReconnect(newInteraction: false));

      case 'error':
        final String msg =
            (payload['message'] as String?) ??
            ((payload['error'] is Map)
                ? ((payload['error']! as Map)['message'] as String?)
                : null) ??
            'Gemini Live stream error';
        _lastError = msg;
        _lastErrorMessage = msg;
        _errorSequence += 1;
        final ActiveBuddyVoiceCall? current = _activeCall;
        if (current != null) {
          _activeCall = current.copyWith(notice: () => msg);
          notifyListeners();
        }
    }
  }

  void _finalizeTranscriptSegment(String transcriptId) {
    final StringBuffer? buf = _captionBuffers.remove(transcriptId);
    final String? interim = _interimCaptions.remove(transcriptId);
    final String speaker = _captionSpeakers.remove(transcriptId) ?? 'buddy';
    final String text = _combineCaption(buf, interim);
    final ActiveBuddyVoiceCall? call = _activeCall;
    if (text.isEmpty || call == null) return;

    final BuddyVoiceTranscriptSegment segment = BuddyVoiceTranscriptSegment(
      id: transcriptId,
      speaker: speaker,
      text: text,
      timestamp: _now().toUtc(),
    );
    final List<BuddyVoiceTranscriptSegment> nextTranscript =
        <BuddyVoiceTranscriptSegment>[...call.transcript, segment];
    _activeCall = call.copyWith(
      transcript: UnmodifiableListView<BuddyVoiceTranscriptSegment>(
        nextTranscript,
      ),
      liveCaption: () => text,
      captionSpeaker: () => speaker,
    );
    notifyListeners();

    _unsyncedSegments.add(segment);
    final String? callId = call.session?.callId;
    if (callId != null) {
      unawaited(_flushUnsyncedSegments(call.daemonId, call.buddyId, callId));
    }
  }

  Future<void> _flushUnsyncedSegments(
    String daemonId,
    String buddyId,
    String callId,
  ) async {
    if (_unsyncedSegments.isEmpty) return;
    final List<BuddyVoiceTranscriptSegment> batch =
        List<BuddyVoiceTranscriptSegment>.of(_unsyncedSegments);
    _unsyncedSegments.clear();
    try {
      await _clientFor(daemonId).appendBuddyVoiceTranscript(
        buddyId,
        callId: callId,
        segments: batch,
      );
    } on Object {
      // Retain batch for next flush or endCall so disconnects never drop text.
      _unsyncedSegments.insertAll(0, batch);
    }
  }

  Future<void> _handleFunctionCall({
    required String toolCallId,
    required String name,
    required Map<String, Object?> args,
  }) async {
    final ActiveBuddyVoiceCall? call = _activeCall;
    final BuddyVoiceCallSession? session = call?.session;
    if (call == null || session == null || _ending) return;

    final List<String> nextRunning = <String>[...call.runningTools, name];
    _activeCall = call.copyWith(
      runningTools: UnmodifiableListView<String>(nextRunning),
    );
    notifyListeners();

    BuddyVoiceToolResult result;
    try {
      result = await _clientFor(call.daemonId).executeBuddyVoiceToolCall(
        call.buddyId,
        callId: session.callId,
        toolCallId: toolCallId,
        name: name,
        arguments: args,
      );
    } on Object catch (error) {
      result = BuddyVoiceToolResult(
        callId: toolCallId,
        name: name,
        output: jsonEncode(<String, Object?>{'error': error.toString()}),
        isError: true,
      );
    }

    if (!_disposed && _activeCall != null) {
      final List<String> remaining = List<String>.of(_activeCall!.runningTools)
        ..remove(name);
      _activeCall = _activeCall!.copyWith(
        runningTools: UnmodifiableListView<String>(remaining),
      );
      notifyListeners();
    }

    final String responseFrame = jsonEncode(<String, Object?>{
      'event_type': 'function_result',
      'call_id': result.callId,
      'name': result.name,
      'is_error': result.isError,
      'result': <Map<String, Object?>>[
        <String, Object?>{'type': 'text', 'text': result.output},
      ],
    });
    await _transport.sendEvent(responseFrame);

    if (result.endCall && !_ending && !_disposed) {
      // Allow Buddy ~1.5s to finish uttering goodbye before closing the peer.
      _autoEndTimer?.cancel();
      _autoEndTimer = Timer(const Duration(milliseconds: 1500), () {
        if (!_disposed && !_ending && _activeCall != null) {
          unawaited(endCall(reason: 'ended by voice'));
        }
      });
    }
  }

  void _scheduleReconnect({required bool immediate}) {
    if (_reconnecting || _ending || _activeCall == null) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(
      immediate ? const Duration(milliseconds: 400) : const Duration(seconds: 2),
      () {
        final DateTime? droppedAt = _disconnectedAt;
        final bool likelyExpired =
            droppedAt != null &&
            _now().toUtc().difference(droppedAt) >= const Duration(seconds: 50);
        unawaited(_performReconnect(newInteraction: likelyExpired));
      },
    );
  }

  Future<void> _performReconnect({required bool newInteraction}) async {
    final ActiveBuddyVoiceCall? call = _activeCall;
    final BuddyVoiceCallSession? session = call?.session;
    if (call == null || session == null || _reconnecting || _ending) return;
    _reconnecting = true;
    _activeCall = call.copyWith(
      phase: BuddyVoiceCallPhase.reconnecting,
      notice: () => 'Reconnecting…',
    );
    notifyListeners();

    try {
      await _flushUnsyncedSegments(
        call.daemonId,
        call.buddyId,
        session.callId,
      );
      BuddyVoiceTokenRefresh refreshed;
      try {
        refreshed = await _clientFor(call.daemonId).refreshBuddyVoiceToken(
          call.buddyId,
          callId: session.callId,
          newInteraction: newInteraction,
        );
      } on Object {
        if (newInteraction) rethrow;
        // Fall back to a replacement interaction seeded with in-call transcript.
        refreshed = await _clientFor(call.daemonId).refreshBuddyVoiceToken(
          call.buddyId,
          callId: session.callId,
          newInteraction: true,
        );
      }
      if (_disposed || _ending || _activeCall == null) return;
      final BuddyVoiceCallSession nextSession = BuddyVoiceCallSession(
        callId: session.callId,
        buddyId: call.buddyId,
        interactionId: refreshed.interactionId,
        authToken: refreshed.authToken,
        webrtcUrl: refreshed.webrtcUrl,
        model: session.model,
        voice: session.voice,
        startedAt: session.startedAt,
      );
      _activeCall = _activeCall!.copyWith(
        session: () => nextSession,
      );
      notifyListeners();
      await _transport.reconnect(
        webrtcUrl: refreshed.webrtcUrl,
        authToken: refreshed.authToken,
      );
    } on Object catch (error) {
      _lastError = error;
      if (!_disposed && _activeCall != null) {
        _activeCall = _activeCall!.copyWith(
          notice: () => 'Reconnect failed — retrying…',
        );
        notifyListeners();
      }
    } finally {
      _reconnecting = false;
    }
  }

  static String _combineCaption(StringBuffer? finalized, String? interim) {
    final String head = finalized?.toString() ?? '';
    final String tail = interim ?? '';
    if (head.isEmpty) return tail.trim();
    if (tail.isEmpty) return head.trim();
    final bool needsSpace =
        !head.endsWith(' ') && !tail.startsWith(' ');
    return '${head.trimRight()}${needsSpace ? ' ' : ''}${tail.trimLeft()}'.trim();
  }

  static String _normalizeSpeaker(String? raw) =>
      raw?.trim().toLowerCase() == 'user' ? 'user' : 'buddy';

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _reconnectTimer?.cancel();
    _autoEndTimer?.cancel();
    unawaited(_eventsSub?.cancel());
    _transport.dispose();
    super.dispose();
  }
}
