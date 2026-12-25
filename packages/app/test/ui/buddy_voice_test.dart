import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/state/buddy_voice_store.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/buddy/buddy_call_view.dart';
import 'package:speeddial_app/src/ui/buddy/buddy_chat_pane.dart';
import 'package:speeddial_app/src/ui/buddy/buddy_config_page.dart';
import 'package:speeddial_app/src/voice/buddy_voice_transport.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

class _FakeBuddyVoiceTransport implements BuddyVoiceTransport {
  _FakeBuddyVoiceTransport();

  bool supported = true;
  bool permissionGranted = true;
  final StreamController<Map<String, Object?>> _events =
      StreamController<Map<String, Object?>>.broadcast();

  final List<String> sentEvents = <String>[];
  final List<String> playedCues = <String>[];
  String? lastStartUrl;
  String? lastStartToken;
  String? lastReconnectUrl;
  String? lastReconnectToken;
  bool muted = false;
  bool speakerphone = false;
  int endCallCount = 0;

  @override
  bool get isSupported => supported;

  @override
  Stream<Map<String, Object?>> get events => _events.stream;

  void emit(Map<String, Object?> event) => _events.add(event);

  @override
  Future<bool> requestPermissions() async => permissionGranted;

  @override
  Future<void> startCall({
    required String buddyId,
    required String buddyName,
    required String callId,
    required String webrtcUrl,
    required String authToken,
  }) async {
    lastStartUrl = webrtcUrl;
    lastStartToken = authToken;
  }

  @override
  Future<void> reconnect({
    required String webrtcUrl,
    required String authToken,
  }) async {
    lastReconnectUrl = webrtcUrl;
    lastReconnectToken = authToken;
  }

  @override
  Future<bool> sendEvent(String json) async {
    sentEvents.add(json);
    return true;
  }

  @override
  Future<void> setMuted(bool value) async {
    muted = value;
  }

  @override
  Future<void> setSpeakerphone(bool enabled) async {
    speakerphone = enabled;
  }

  @override
  Future<void> playCue(String cue) async {
    playedCues.add(cue);
  }

  @override
  Future<void> endCall() async {
    endCallCount += 1;
  }

  @override
  void dispose() {
    unawaited(_events.close());
  }
}

class _DelayedVoiceStartDaemonClient extends FakeDaemonClient {
  _DelayedVoiceStartDaemonClient()
    : super(sendLatency: Duration.zero, toolDuration: Duration.zero);

  Completer<void>? startGate;
  int endCallCount = 0;

  @override
  Future<BuddyVoiceCallSession> startBuddyVoiceCall(
    String buddyId, {
    String? model,
    String? voice,
  }) async {
    final Completer<void>? gate = startGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return super.startBuddyVoiceCall(buddyId, model: model, voice: voice);
  }

  @override
  Future<BuddyTurn> endBuddyVoiceCall(
    String buddyId, {
    String? callId,
    String? reason,
    List<BuddyVoiceTranscriptSegment> segments =
        const <BuddyVoiceTranscriptSegment>[],
  }) async {
    endCallCount += 1;
    return super.endBuddyVoiceCall(
      buddyId,
      callId: callId,
      reason: reason,
      segments: segments,
    );
  }
}

void main() {
  group('BuddyVoiceStore', () {
    test('handles full call lifecycle, captions, tool calls, reconnect, and end', () async {
      final FakeDaemonClient fake = FakeDaemonClient(
        sendLatency: Duration.zero,
        toolDuration: Duration.zero,
      );
      final _FakeBuddyVoiceTransport transport = _FakeBuddyVoiceTransport();
      final BuddyVoiceStore store = BuddyVoiceStore(
        clientFor: (_) => fake,
        transport: transport,
      );
      addTearDown(() {
        store.dispose();
        fake.dispose();
      });

      final List<Buddy> buddies = await fake.listBuddies();
      final Buddy buddy = buddies.first;

      expect(await store.refreshAvailability('d1'), isTrue);
      expect(store.isVoiceAvailableFor('d1'), isTrue);

      await store.startCall(daemonId: 'd1', buddy: buddy);
      expect(store.activeCall, isNotNull);
      expect(store.activeCall!.phase, equals(BuddyVoiceCallPhase.connecting));
      expect(transport.lastStartUrl, contains(':webrtc'));
      expect(transport.lastStartToken, startsWith('auth_tokens/'));

      transport.emit(<String, Object?>{
        'type': 'connectionState',
        'state': 'connected',
      });
      await Future<void>.delayed(Duration.zero);
      expect(store.activeCall!.phase, equals(BuddyVoiceCallPhase.connected));

      // Streaming user caption → finalized segment flushed to daemon.
      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'output.transcript.start',
          'transcript_id': 'tr_u1',
          'source': 'user',
        }),
      });
      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'output.transcript.delta',
          'transcript_id': 'tr_u1',
          'source': 'user',
          'text': 'Check Linear issues',
        }),
      });
      await Future<void>.delayed(Duration.zero);
      expect(store.activeCall!.liveCaption, equals('Check Linear issues'));
      expect(store.activeCall!.captionSpeaker, equals('user'));

      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'output.transcript.stop',
          'transcript_id': 'tr_u1',
        }),
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(store.activeCall!.transcript, hasLength(1));

      // Incoming function_call executes against daemon and replies over DataChannel.
      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'function_call',
          'call_id': 'fc_99',
          'name': 'Linear__list_issues',
          'arguments': <String, Object?>{'team': 'CORE'},
        }),
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(transport.sentEvents, hasLength(1));
      final Map<String, Object?> sent =
          (jsonDecode(transport.sentEvents.single) as Map)
              .cast<String, Object?>();
      expect(sent['event_type'], equals('function_result'));
      expect(sent['call_id'], equals('fc_99'));
      expect(sent['name'], equals('Linear__list_issues'));

      // Server-requested reconnection refreshes ephemeral token and reconnects.
      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'interaction.requires_reconnection',
        }),
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(transport.lastReconnectToken, startsWith('auth_tokens/refreshed-'));

      // Earbuds disconnect auto-mutes.
      transport.emit(<String, Object?>{'type': 'earbudsDisconnected'});
      await Future<void>.delayed(Duration.zero);
      expect(store.activeCall!.muted, isTrue);

      await store.endCall(reason: 'done walking');
      expect(store.activeCall, isNull);
      expect(transport.endCallCount, equals(1));
      final List<BuddyTurn> turns = await fake.listBuddyTurns(buddy.id);
      expect(turns.first.source, equals(BuddyTurnSource.voiceCall));
    });
  });

  group('Buddy voice UI', () {
    testWidgets('BuddyChatPane starts, controls, and ends a voice call', (
      WidgetTester tester,
    ) async {
      final FakeDaemonClient fake = FakeDaemonClient(
        sendLatency: Duration.zero,
        toolDuration: Duration.zero,
      );
      final _FakeBuddyVoiceTransport transport = _FakeBuddyVoiceTransport();
      final AppData data = AppData(voiceTransport: transport);
      data.registerClient('d1', fake);
      await data.connections.addEndpoint(
        id: 'd1',
        name: 'Local',
        url: 'fake://local',
        token: '',
        persist: false,
      );
      data.connections.setStatus('d1', ConnectionStatus.connected);
      await data.buddies.refresh('d1');
      final Buddy buddy = data.buddies.buddiesFor('d1').first;

      addTearDown(() {
        data.dispose();
        fake.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialLightTheme(),
          home: AppScope(
            data: data,
            child: Scaffold(
              body: BuddyChatPane(daemonId: 'd1', buddyId: buddy.id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Call button is visible because voiceTransport.isSupported is true.
      expect(find.byKey(const Key('buddy-call-button')), findsOneWidget);
      expect(find.byKey(const Key('buddy-call-stage')), findsNothing);

      await tester.tap(find.byKey(const Key('buddy-call-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byKey(const Key('buddy-call-stage')), findsOneWidget);

      transport.emit(<String, Object?>{
        'type': 'connectionState',
        'state': 'connected',
      });
      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'output.transcript.delta',
          'transcript_id': 'c1',
          'source': 'model',
          'text': 'Hey, ready for our walk?',
        }),
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byKey(const Key('buddy-call-caption')), findsOneWidget);
      expect(find.textContaining('ready for our walk?'), findsOneWidget);

      // Mute toggle works.
      await tester.tap(find.byKey(const Key('buddy-call-mute-button')));
      await tester.pump();
      expect(transport.muted, isTrue);

      // End call removes stage and settles animations cleanly.
      await tester.tap(find.byKey(const Key('buddy-call-end-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const Key('buddy-call-stage')), findsNothing);
      expect(transport.endCallCount, equals(1));
    });

    testWidgets('ActiveBuddyCallStrip shows when browsing away and jumps back', (
      WidgetTester tester,
    ) async {
      final FakeDaemonClient fake = FakeDaemonClient(
        sendLatency: Duration.zero,
        toolDuration: Duration.zero,
      );
      final _FakeBuddyVoiceTransport transport = _FakeBuddyVoiceTransport();
      final AppData data = AppData(voiceTransport: transport);
      data.registerClient('d1', fake);
      await data.connections.addEndpoint(
        id: 'd1',
        name: 'Local',
        url: 'fake://local',
        token: '',
        persist: false,
      );
      data.connections.setStatus('d1', ConnectionStatus.connected);
      await data.buddies.refresh('d1');
      final Buddy buddy = data.buddies.buddiesFor('d1').first;

      addTearDown(() {
        data.dispose();
        fake.dispose();
      });

      await data.buddyVoice.startCall(daemonId: 'd1', buddy: buddy);
      // Selected selection is Home (not the Buddy) -> strip should appear.
      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: AppScope(
              data: data,
              child: const Scaffold(body: ActiveBuddyCallStrip()),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('active-buddy-call-strip')), findsOneWidget);
      expect(
        find.textContaining('Connecting to ${buddy.name}'),
        findsOneWidget,
      );

      transport.emit(<String, Object?>{
        'type': 'connectionState',
        'state': 'connected',
      });
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('On call with ${buddy.name}'), findsOneWidget);

      await tester.tap(find.byKey(const Key('active-buddy-call-strip')));
      await tester.pump();

      expect(data.selection.selectedBuddyId, equals(buddy.id));
      expect(find.byKey(const Key('active-buddy-call-strip')), findsNothing);
    });

    testWidgets('BuddyConfigPage persists voice model and voice preset', (
      WidgetTester tester,
    ) async {
      final FakeDaemonClient fake = FakeDaemonClient(
        sendLatency: Duration.zero,
        toolDuration: Duration.zero,
      );
      final AppData data = AppData();
      data.registerClient('d1', fake);
      await data.connections.addEndpoint(
        id: 'd1',
        name: 'Local',
        url: 'fake://local',
        token: '',
        persist: false,
      );
      data.connections.setStatus('d1', ConnectionStatus.connected);
      await data.buddies.refresh('d1');
      final Buddy buddy = data.buddies.buddiesFor('d1').first;

      addTearDown(() {
        data.dispose();
        fake.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialLightTheme(),
          home: AppScope(
            data: data,
            child: BuddyConfigPage(daemonId: 'd1', existing: buddy),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const Key('buddy-config-voice-name')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(
        find.byKey(const Key('buddy-config-voice-name')),
        'Puck',
      );
      await tester.tap(find.byKey(const Key('buddy-config-save')));
      await tester.pumpAndSettle();

      final Buddy updated = data.buddies.buddyById('d1', buddy.id)!;
      expect(updated.voiceName, equals('Puck'));
    });

    testWidgets(
      'orphaned onCall buddy shows recovery banner and allows ending call',
      (WidgetTester tester) async {
        final FakeDaemonClient fake = FakeDaemonClient(
          sendLatency: Duration.zero,
          toolDuration: Duration.zero,
        );
        final _FakeBuddyVoiceTransport transport = _FakeBuddyVoiceTransport();
        final AppData data = AppData(voiceTransport: transport);
        data.registerClient('d1', fake);
        await data.connections.addEndpoint(
          id: 'd1',
          name: 'Local',
          url: 'fake://local',
          token: '',
          persist: false,
        );
        data.connections.setStatus('d1', ConnectionStatus.connected);
        await data.buddies.refresh('d1');
        final Buddy buddy = data.buddies.buddiesFor('d1').first;

        addTearDown(() {
          data.dispose();
          fake.dispose();
        });

        // Simulate a voice call left open on the daemon (e.g. another device
        // or previous app crash) while this client holds no local activeCall.
        await fake.startBuddyVoiceCall(buddy.id);
        await tester.pump();
        expect(data.buddyVoice.activeCall, isNull);
        expect(
          data.buddies.buddyById('d1', buddy.id)!.status,
          equals(BuddyStatus.onCall),
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildSpeedDialTheme(),
            home: MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: AppScope(
                data: data,
                child: Scaffold(
                  body: BuddyChatPane(daemonId: 'd1', buddyId: buddy.id),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          find.byKey(const Key('buddy-remote-call-banner')),
          findsOneWidget,
        );
        final IconButton callBtn = tester.widget<IconButton>(
          find.byKey(const Key('buddy-call-button')),
        );
        expect(callBtn.onPressed, isNotNull);

        await tester.tap(find.byKey(const Key('buddy-remote-call-end-button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byKey(const Key('buddy-remote-call-banner')), findsNothing);
        expect(
          data.buddies.buddyById('d1', buddy.id)!.status,
          equals(BuddyStatus.idle),
        );
      },
    );

    test('replaces interim output.transcript.delta instead of duplicating words', () async {
      final FakeDaemonClient fake = FakeDaemonClient(
        sendLatency: Duration.zero,
        toolDuration: Duration.zero,
      );
      final _FakeBuddyVoiceTransport transport = _FakeBuddyVoiceTransport();
      final BuddyVoiceStore store = BuddyVoiceStore(
        clientFor: (_) => fake,
        transport: transport,
      );
      addTearDown(() {
        store.dispose();
        fake.dispose();
      });

      final List<Buddy> buddies = await fake.listBuddies();
      await store.startCall(daemonId: 'd1', buddy: buddies.first);

      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'output.transcript.start',
          'transcript_id': 'tr_interim',
          'source': 'user',
        }),
      });
      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'output.transcript.delta',
          'transcript_id': 'tr_interim',
          'transcription_type': 'interim',
          'text': 'check the',
        }),
      });
      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'output.transcript.delta',
          'transcript_id': 'tr_interim',
          'transcription_type': 'interim',
          'text': 'check the build',
        }),
      });
      await Future<void>.delayed(Duration.zero);
      expect(store.activeCall!.liveCaption, equals('check the build'));

      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'output.transcript.delta',
          'transcript_id': 'tr_interim',
          'transcription_type': 'final',
          'text': 'Check the build status.',
        }),
      });
      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'output.transcript.stop',
          'transcript_id': 'tr_interim',
        }),
      });
      await Future<void>.delayed(Duration.zero);
      expect(store.activeCall!.transcript.single.text, equals('Check the build status.'));
      await store.endCall();
    });

    test('increments errorSequence on native error events before teardown', () async {
      final FakeDaemonClient fake = FakeDaemonClient(
        sendLatency: Duration.zero,
        toolDuration: Duration.zero,
      );
      final _FakeBuddyVoiceTransport transport = _FakeBuddyVoiceTransport();
      final BuddyVoiceStore store = BuddyVoiceStore(
        clientFor: (_) => fake,
        transport: transport,
      );
      addTearDown(() {
        store.dispose();
        fake.dispose();
      });

      final List<Buddy> buddies = await fake.listBuddies();
      await store.startCall(daemonId: 'd1', buddy: buddies.first);
      expect(store.errorSequence, equals(0));

      transport.emit(<String, Object?>{
        'type': 'error',
        'message': 'Gemini WebRTC handshake failed (HTTP 400)',
      });
      transport.emit(<String, Object?>{
        'type': 'connectionState',
        'state': 'ended',
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(store.errorSequence, equals(1));
      expect(
        store.lastErrorMessage,
        equals('Gemini WebRTC handshake failed (HTTP 400)'),
      );
      expect(store.activeCall, isNull);
    });

    test('flushes open in-progress caption buffer on hangup', () async {
      final FakeDaemonClient fake = FakeDaemonClient(
        sendLatency: Duration.zero,
        toolDuration: Duration.zero,
      );
      final _FakeBuddyVoiceTransport transport = _FakeBuddyVoiceTransport();
      final BuddyVoiceStore store = BuddyVoiceStore(
        clientFor: (_) => fake,
        transport: transport,
      );
      addTearDown(() {
        store.dispose();
        fake.dispose();
      });

      final List<Buddy> buddies = await fake.listBuddies();
      await store.startCall(daemonId: 'd1', buddy: buddies.first);

      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'output.transcript.start',
          'transcript_id': 'tr_open',
          'source': 'user',
        }),
      });
      transport.emit(<String, Object?>{
        'type': 'dataChannelMessage',
        'payload': jsonEncode(<String, Object?>{
          'event_type': 'output.transcript.delta',
          'transcript_id': 'tr_open',
          'transcription_type': 'interim',
          'text': 'Mid-sentence hangup test',
        }),
      });
      await Future<void>.delayed(Duration.zero);

      // Hang up BEFORE output.transcript.stop arrives.
      await store.endCall(reason: 'ended by user');
      final BuddyHistoryPage history = await fake.buddyHistory(buddies.first.id);
      final AgentActivityEvent activity = history.events
          .whereType<AgentActivityEvent>()
          .last;
      expect(
        activity.activity.details.join('\n'),
        contains('Mid-sentence hangup test'),
      );
    });

    testWidgets(
      'shows ringing stage immediately on tap before daemon responds and cancels cleanly',
      (WidgetTester tester) async {
        final _DelayedVoiceStartDaemonClient fake =
            _DelayedVoiceStartDaemonClient();
        final Completer<void> gate = Completer<void>();
        fake.startGate = gate;
        final _FakeBuddyVoiceTransport transport = _FakeBuddyVoiceTransport();
        final AppData data = AppData(voiceTransport: transport);
        data.registerClient('d1', fake);
        await data.connections.addEndpoint(
          id: 'd1',
          name: 'Local',
          url: 'fake://local',
          token: '',
          persist: false,
        );
        data.connections.setStatus('d1', ConnectionStatus.connected);
        await data.buddies.refresh('d1');
        final Buddy buddy = data.buddies.buddiesFor('d1').first;

        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
          data.dispose();
          fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildSpeedDialTheme(),
            home: AppScope(
              data: data,
              child: Scaffold(
                body: BuddyChatPane(daemonId: 'd1', buddyId: buddy.id),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Tap Call while startBuddyVoiceCall is still blocked on gate.
        await tester.tap(find.byKey(const Key('buddy-call-button')));
        await tester.pump();

        expect(data.buddyVoice.activeCall, isNotNull);
        expect(
          data.buddyVoice.activeCall!.phase,
          equals(BuddyVoiceCallPhase.ringing),
        );
        expect(find.byKey(const Key('buddy-call-stage')), findsOneWidget);
        expect(find.text('Ringing…'), findsOneWidget);
        expect(find.text('Cancel'), findsOneWidget);
        expect(tester.hasRunningAnimations, isTrue);

        // Let the stage finish easing open, then cancel while still ringing.
        await tester.pump(const Duration(milliseconds: 250));
        await tester.tap(find.byKey(const Key('buddy-call-end-button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(data.buddyVoice.activeCall, isNull);
        expect(find.byKey(const Key('buddy-call-stage')), findsNothing);

        gate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(fake.endCallCount, equals(1));
        expect(
          data.buddies.buddyById('d1', buddy.id)!.status,
          equals(BuddyStatus.idle),
        );
      },
    );

    testWidgets(
      'BuddyCallStage ringing halo paints waves, stops on live/muted, and holds still under reduced motion and dormant',
      (WidgetTester tester) async {
        final ActiveBuddyVoiceCall ringingCall = ActiveBuddyVoiceCall(
          daemonId: 'd1',
          buddyId: 'b1',
          buddyName: 'Walk Buddy',
          model: 'gemini-live-duplex-1',
          startedAt: DateTime.now().toUtc(),
          phase: BuddyVoiceCallPhase.ringing,
          muted: false,
          speakerphone: false,
          audioRoute: 'bluetooth',
          runningTools: const <String>[],
          transcript: const <BuddyVoiceTranscriptSegment>[],
        );

        final ThemeData darkTheme = buildSpeedDialTheme();
        Widget buildStage({
          required ActiveBuddyVoiceCall call,
          bool reducedMotion = false,
          bool dormant = false,
        }) => MaterialApp(
          theme: darkTheme,
          builder: (BuildContext context, Widget? _) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: reducedMotion,
            ),
            child: Scaffold(
              body: BuddyCallStage(
                call: call,
                dormant: dormant,
                onToggleMute: () {},
                onToggleSpeakerphone: () {},
                onEndCall: () {},
              ),
            ),
          ),
        );

        // Live ringing animates and paints expanding wave circles.
        await tester.pumpWidget(buildStage(call: ringingCall));
        await tester.pump(const Duration(milliseconds: 450));
        expect(tester.hasRunningAnimations, isTrue);
        expect(
          find.byKey(const Key('buddy-call-ring-halo')),
          paints..circle(),
        );

        // Reduced motion holds completely still (no running tickers).
        await tester.pumpWidget(
          buildStage(call: ringingCall, reducedMotion: true),
        );
        await tester.pump();
        expect(tester.hasRunningAnimations, isFalse);
        expect(
          find.byKey(const Key('buddy-call-ring-halo')),
          paints..circle(),
        );

        // Dormant holds completely still once dormancy eases to grey.
        await tester.pumpWidget(
          buildStage(call: ringingCall, dormant: true),
        );
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.hasRunningAnimations, isFalse);

        // Connected + muted stops all ring tickers and flame flicker once the
        // 450 ms Flame pilot->ember ease finishes.
        await tester.pumpWidget(
          buildStage(
            call: ringingCall.copyWith(
              phase: BuddyVoiceCallPhase.connected,
              connectedAt: () => DateTime.now().toUtc(),
              muted: true,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump(const Duration(milliseconds: 500));
        expect(tester.hasRunningAnimations, isFalse);
      },
    );
  });
}
