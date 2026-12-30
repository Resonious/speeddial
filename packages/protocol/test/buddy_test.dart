import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

void main() {
  group('Buddy protocol models', () {
    test('Buddy JSON round-trip preserves all fields', () {
      final DateTime created = DateTime.utc(2026, 12, 13, 5, 0);
      final DateTime updated = DateTime.utc(2026, 12, 13, 5, 30);
      final DateTime nextHeartbeat = DateTime.utc(2026, 12, 13, 6, 30);
      final Buddy buddy = Buddy(
        id: 'buddy-1',
        name: 'Ops Buddy',
        persona: 'Watch deployments and summarize incidents.',
        color: '#3B82F6',
        providerId: 'claude',
        model: 'claude-sonnet-4',
        models: const <String>['claude-sonnet-4', 'claude-opus-4'],
        thinkingLevel: 'medium',
        thinkingLevels: const <String>['low', 'medium', 'high'],
        heartbeatMinutes: 60,
        sessionIdleMinutes: 30,
        maxContextTokens: 100000,
        maxSessionTurns: 20,
        quietHoursStart: '23:00',
        quietHoursEnd: '08:00',
        autoApproveWatchers: true,
        paused: false,
        status: BuddyStatus.checking,
        dbPath: '/tmp/buddies/buddy-1/buddy.db',
        unreadCount: 2,
        pendingWatcherApprovals: 1,
        activeWatcherCount: 3,
        memoCount: 4,
        activeSessionStartedAt: created,
        activeTurnSource: BuddyTurnSource.subSession,
        activeTurnLabel: 'Sub-session · Build Staging · Writing reply…',
        activeTurnStartedAt: updated,
        lastTurnAt: updated,
        nextHeartbeatAt: nextHeartbeat,
        lastError: null,
        createdAt: created,
        updatedAt: updated,
      );

      final Buddy decoded = Buddy.fromJson(buddy.toJson());
      expect(decoded, equals(buddy));
      expect(decoded.hashCode, equals(buddy.hashCode));

      // Older daemons or unknown activeTurnSource values decode gracefully.
      final Map<String, Object?> legacy = Map<String, Object?>.of(
        buddy.toJson(),
      )
        ..remove('activeTurnLabel')
        ..remove('activeTurnStartedAt')
        ..['activeTurnSource'] = 'future_source';
      final Buddy decodedLegacy = Buddy.fromJson(legacy);
      expect(decodedLegacy.activeTurnSource, isNull);
      expect(decodedLegacy.activeTurnLabel, isNull);
      expect(decodedLegacy.activeTurnStartedAt, isNull);
    });

    test('BuddyMemo JSON round-trip', () {
      final DateTime now = DateTime.utc(2026, 12, 13, 5, 0);
      final BuddyMemo memo = BuddyMemo(
        id: 7,
        key: 'deploy',
        content: 'Waiting on staging migration',
        expiresAt: now.add(const Duration(hours: 12)),
        createdAt: now,
        updatedAt: now,
      );
      final BuddyMemo decoded = BuddyMemo.fromJson(memo.toJson());
      expect(decoded, equals(memo));
    });

    test('BuddyWatcher JSON round-trip and pendingApproval', () {
      final DateTime now = DateTime.utc(2026, 12, 13, 5, 0);
      final BuddyWatcher watcher = BuddyWatcher(
        id: 'w-1',
        name: 'CI check',
        script: 'gh run list --limit 1',
        cwd: '/tmp/repo',
        intervalSeconds: 120,
        timeoutSeconds: 15,
        matchKind: BuddyWatcherMatchKind.stdoutContains,
        matchValue: 'completed',
        oneShot: true,
        edgeTriggered: true,
        cooldownSeconds: 300,
        enabled: true,
        approved: false,
        lastMatched: false,
        lastCheckedAt: now,
        lastExitCode: 0,
        lastOutput: 'in_progress',
        consecutiveErrors: 0,
        createdAt: now,
        updatedAt: now,
      );
      expect(watcher.pendingApproval, isTrue);
      final BuddyWatcher decoded = BuddyWatcher.fromJson(watcher.toJson());
      expect(decoded, equals(watcher));
      expect(decoded.pendingApproval, isTrue);
    });

    test('BuddyTurn and BuddyHistoryPage JSON round-trip', () {
      final DateTime now = DateTime.utc(2026, 12, 13, 5, 0);
      final BuddyTurn turn = BuddyTurn(
        id: 't-1',
        providerSessionId: 'acp-123',
        providerId: 'claude',
        model: 'claude-sonnet-4',
        source: BuddyTurnSource.watcher,
        watcherId: 'w-1',
        watcherName: 'CI check',
        spoke: true,
        status: 'completed',
        inputTokens: 1200,
        outputTokens: 150,
        cacheReadTokens: 800,
        cost: '0.012',
        startedAt: now,
        finishedAt: now.add(const Duration(seconds: 4)),
      );
      expect(BuddyTurn.fromJson(turn.toJson()), equals(turn));

      final BuddyHistoryPage page = BuddyHistoryPage(
        events: <SessionEvent>[
          UserMessageEvent(text: 'Hello', seq: 1, timestamp: now),
          AgentMessageChunkEvent(text: 'Hi!', seq: 2, timestamp: now),
        ],
        hasMore: true,
      );
      final BuddyHistoryPage decodedPage = BuddyHistoryPage.fromJson(
        page.toJson(),
      );
      expect(decodedPage.hasMore, isTrue);
      expect(decodedPage.events, hasLength(2));
    });

    test('isValidBuddyQuietTime validates 24h HH:MM strings', () {
      expect(isValidBuddyQuietTime('00:00'), isTrue);
      expect(isValidBuddyQuietTime('23:59'), isTrue);
      expect(isValidBuddyQuietTime('08:30'), isTrue);
      expect(isValidBuddyQuietTime('24:00'), isFalse);
      expect(isValidBuddyQuietTime('8:30'), isFalse);
      expect(isValidBuddyQuietTime('12:60'), isFalse);
      expect(isValidBuddyQuietTime('noon'), isFalse);
    });

    test('isValidBuddyColor and normalizeBuddyColor validate #RRGGBB hex', () {
      expect(isValidBuddyColor('#3B82F6'), isTrue);
      expect(isValidBuddyColor('#abcdef'), isTrue);
      expect(isValidBuddyColor('#000000'), isTrue);
      expect(isValidBuddyColor('3B82F6'), isFalse);
      expect(isValidBuddyColor('#FFF'), isFalse);
      expect(isValidBuddyColor('#12345678'), isFalse);
      expect(isValidBuddyColor('#GGGGGG'), isFalse);
      expect(isValidBuddyColor('blue'), isFalse);

      expect(normalizeBuddyColor('  #3b82f6  '), equals('#3B82F6'));
      expect(normalizeBuddyColor(''), isNull);
      expect(normalizeBuddyColor('   '), isNull);
      expect(normalizeBuddyColor('#XYZ123'), isNull);
      expect(normalizeBuddyColor(null), isNull);
    });

    test('Session carries optional Buddy initiator metadata', () {
      final DateTime now = DateTime.utc(2026, 12, 13, 6, 0);
      final Session human = Session(
        id: 's1',
        projectId: 'p1',
        providerId: 'claude',
        title: 'Human session',
        status: SessionStatus.idle,
        model: null,
        cwd: '/tmp',
        baseBranch: null,
        yolo: false,
        archived: false,
        createdAt: now,
        updatedAt: now,
      );
      expect(human.isBuddySession, isFalse);
      expect(human.toJson().containsKey('createdByBuddyId'), isFalse);

      final Session delegated = Session(
        id: 's2',
        projectId: 'p1',
        providerId: 'codex',
        title: 'Fix CI',
        status: SessionStatus.running,
        model: 'gpt-5',
        cwd: '/tmp',
        baseBranch: null,
        yolo: true,
        createdByBuddyId: 'buddy-1',
        createdByBuddyName: 'Ops Buddy',
        archived: false,
        createdAt: now,
        updatedAt: now,
      );
      expect(delegated.isBuddySession, isTrue);
      final Session decoded = Session.fromJson(delegated.toJson());
      expect(decoded.isBuddySession, isTrue);
      expect(decoded.createdByBuddyId, equals('buddy-1'));
      expect(decoded.createdByBuddyName, equals('Ops Buddy'));
      expect(BuddyTurnSource.parse('sub_session'), equals(BuddyTurnSource.subSession));
      expect(BuddyTurnSource.parse('reflection'), equals(BuddyTurnSource.reflection));
      expect(BuddyTurnSource.parse('voice_call'), equals(BuddyTurnSource.voiceCall));
      expect(BuddyStatus.parse('on_call'), equals(BuddyStatus.onCall));
      expect(kDefaultBuddyHeartbeatMinutes, equals(720));
    });

    test('Buddy voice config and call wire models round-trip', () {
      final DateTime now = DateTime.utc(2026, 12, 24, 8, 0);
      final Buddy buddy = Buddy(
        id: 'b-voice',
        name: 'Walk Buddy',
        providerId: 'claude',
        voiceModel: 'gemini-live-duplex-1',
        voiceName: 'Fola',
        status: BuddyStatus.onCall,
        dbPath: '/tmp/buddies/b-voice/buddy.db',
        createdAt: now,
        updatedAt: now,
      );
      expect(Buddy.fromJson(buddy.toJson()), equals(buddy));

      final BuddyVoiceCallSession call = BuddyVoiceCallSession(
        callId: 'call-1',
        buddyId: 'b-voice',
        interactionId: 'int_abc123',
        authToken: 'auth_tokens/xyz',
        webrtcUrl:
            'https://generativelanguage.googleapis.com/v1beta/interactions/int_abc123:webrtc',
        model: 'gemini-live-duplex-1',
        voice: 'Fola',
        startedAt: now,
      );
      expect(BuddyVoiceCallSession.fromJson(call.toJson()), equals(call));

      final BuddyVoiceTranscriptSegment seg = BuddyVoiceTranscriptSegment(
        id: 'tr_1',
        speaker: 'user',
        text: 'Check my memos',
        timestamp: now,
      );
      expect(BuddyVoiceTranscriptSegment.fromJson(seg.toJson()), equals(seg));
      expect(
        BuddyVoiceTranscriptSegment.fromJson(<String, Object?>{
          ...seg.toJson(),
          'speaker': 'model',
        }).speaker,
        equals('buddy'),
      );

      const BuddyVoiceToolResult toolRes = BuddyVoiceToolResult(
        callId: 'fc_1',
        name: 'end_call',
        output: '{"ok":true}',
        isError: false,
        endCall: true,
      );
      expect(
        BuddyVoiceToolResult.fromJson(toolRes.toJson()),
        equals(toolRes),
      );

      const BuddyVoiceTokenRefresh refreshed = BuddyVoiceTokenRefresh(
        interactionId: 'int_abc123',
        authToken: 'auth_tokens/next',
        webrtcUrl:
            'https://generativelanguage.googleapis.com/v1beta/interactions/int_abc123:webrtc',
      );
      expect(
        BuddyVoiceTokenRefresh.fromJson(refreshed.toJson()),
        equals(refreshed),
      );
    });
  });
}
