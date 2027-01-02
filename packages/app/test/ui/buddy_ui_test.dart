import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/state/buddies_store.dart';
import 'package:speeddial_app/src/state/chat_store.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/buddy/buddy_chat_pane.dart';
import 'package:speeddial_app/src/ui/buddy/buddy_config_page.dart';
import 'package:speeddial_app/src/ui/buddy/buddy_right_panel.dart';
import 'package:speeddial_app/src/ui/buddy/buddy_status_glyph.dart';
import 'package:speeddial_app/src/ui/chat/oven.dart';
import 'package:speeddial_app/src/ui/chat/replies.dart';
import 'package:speeddial_app/src/ui/chat/timeline.dart';
import 'package:speeddial_app/src/ui/flame.dart';
import 'package:speeddial_app/src/ui/home/fresh_arrival.dart';
import 'package:speeddial_app/src/ui/home/home_cards.dart';
import 'package:speeddial_app/src/ui/left/left_rail.dart';
import 'package:speeddial_app/src/ui/shell.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

Future<AppData> _createTestAppData() async {
  final AppData data = AppData();
  final FakeDaemonClient fake = FakeDaemonClient(
    eventDelay: const Duration(milliseconds: 5),
  );
  data.registerClient('test', fake);
  await data.connections.addEndpoint(
    id: 'test',
    name: 'Test Daemon',
    url: 'fake://test',
    token: '',
    persist: false,
  );
  data.connections.setStatus('test', ConnectionStatus.connected);
  data.selection.selectDaemon('test');
  await data.projects.refresh('test');
  await data.sessions.refresh('test');
  await data.buddies.refresh('test');
  return data;
}

Widget _wrapShell(AppData data, {bool disableAnimations = false}) {
  return MediaQuery(
    data: MediaQueryData(
      size: const Size(1280, 800),
      disableAnimations: disableAnimations,
    ),
    child: AppScope(
      data: data,
      child: MaterialApp(
        theme: buildSpeedDialLightTheme(),
        darkTheme: buildSpeedDialTheme(),
        home: const SpeedDialShell(),
      ),
    ),
  );
}

void main() {
  testWidgets('selects Buddy, chats, approves watcher, and adds memo', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final AppData data = await _createTestAppData();
    addTearDown(data.dispose);

    await tester.pumpWidget(_wrapShell(data));
    await tester.pumpAndSettle();

    // Seeded Ops Buddy appears in Left Rail.
    expect(find.byKey(const Key('buddy-row-buddy-demo')), findsOneWidget);
    await tester.tap(find.byKey(const Key('buddy-row-buddy-demo')));
    await tester.pumpAndSettle();

    // Pending watcher approval banner is visible.
    expect(
      find.byKey(const Key('buddy-pending-approvals-banner')),
      findsOneWidget,
    );

    // Send a message to Buddy and see the streamed response.
    await tester.enterText(
      find.byKey(const Key('buddy-composer-input')),
      'Check status',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('buddy-send-button')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Got it ("Check status")'), findsOneWidget);

    // Switch to Watchers tab and 1-click Approve the pending watcher.
    await tester.tap(find.byKey(const Key('buddy-tab-watchers')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('buddy-watcher-approve-w-disk')), findsOneWidget);
    await tester.tap(find.byKey(const Key('buddy-watcher-approve-w-disk')));
    await tester.pumpAndSettle();

    // Pending approval banner disappears once approved.
    expect(
      find.byKey(const Key('buddy-pending-approvals-banner')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('buddy-watcher-approve-w-disk')),
      findsNothing,
    );

    // Silent heartbeats toggle lives cleanly in the overflow menu.
    await tester.tap(find.byKey(const Key('buddy-more-menu')));
    await tester.pumpAndSettle();
    expect(find.text('Show silent heartbeats'), findsOneWidget);
    expect(find.text('Check in now'), findsOneWidget);
    await tester.tap(find.byKey(const Key('buddy-toggle-quiet-checks')));
    await tester.pumpAndSettle();
    expect(data.buddies.showQuietChecksFor('test', 'buddy-demo'), isTrue);
  });

  testWidgets('renders cleanly on narrow mobile screens without crowding', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final AppData data = await _createTestAppData();
    addTearDown(data.dispose);
    data.selection.selectBuddy(daemonId: 'test', buddyId: 'buddy-demo');

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(390, 844)),
        child: AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialLightTheme(),
            darkTheme: buildSpeedDialTheme(),
            themeMode: ThemeMode.dark,
            home: const SpeedDialShell(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // No redundant "Quiet checks" chip cluttering the top strip.
    expect(find.text('Quiet checks'), findsNothing);
    // Clean single-line metadata strip + configure + overflow menu.
    expect(find.textContaining('claude · claude-sonnet-4'), findsOneWidget);
    expect(find.byKey(const Key('buddy-config-button')), findsOneWidget);
    expect(find.byKey(const Key('buddy-more-menu')), findsOneWidget);
  });

  testWidgets(
    'aligns send button vertically centered inside composer on Android',
    (WidgetTester tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final AppData data = await _createTestAppData();
      addTearDown(data.dispose);
      data.selection.selectBuddy(daemonId: 'test', buddyId: 'buddy-demo');

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(390, 844)),
          child: AppScope(
            data: data,
            child: MaterialApp(
              theme: buildSpeedDialLightTheme(),
              darkTheme: buildSpeedDialTheme(),
              themeMode: ThemeMode.dark,
              home: const SpeedDialShell(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const Key('buddy-composer-input')), 'hi');
      await tester.pump();

      final Rect inputRect = tester.getRect(
        find.byKey(const Key('buddy-composer-input')),
      );
      final Rect sendRect = tester.getRect(
        find.byKey(const Key('buddy-send-button')),
      );
      final Rect iconRect = tester.getRect(
        find.descendant(
          of: find.byKey(const Key('buddy-send-button')),
          matching: find.byIcon(Icons.send),
        ),
      );
      expect(sendRect.top, greaterThanOrEqualTo(inputRect.top));
      expect(sendRect.bottom, lessThanOrEqualTo(inputRect.bottom));
      expect(
        (sendRect.center.dy - inputRect.center.dy).abs(),
        lessThanOrEqualTo(1.0),
      );
      expect(
        (iconRect.center.dy - inputRect.center.dy).abs(),
        lessThanOrEqualTo(1.0),
      );
    },
  );

  testWidgets('creates a new Buddy through BuddyConfigPage and validates heartbeat', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final AppData data = await _createTestAppData();
    addTearDown(data.dispose);

    await tester.pumpWidget(_wrapShell(data));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('add-buddy')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('buddy-config-name')),
      'Research Buddy',
    );
    // Enter an invalid heartbeat (< 60) first.
    await tester.enterText(
      find.byKey(const Key('buddy-config-heartbeat')),
      '15',
    );
    await tester.tap(find.byKey(const Key('buddy-config-save')));
    await tester.pumpAndSettle();
    expect(find.textContaining('at least 60 minutes'), findsOneWidget);

    // Fix heartbeat to 120 minutes and create.
    await tester.enterText(
      find.byKey(const Key('buddy-config-heartbeat')),
      '120',
    );
    await tester.tap(find.byKey(const Key('buddy-config-save')));
    await tester.pumpAndSettle();

    expect(
      data.buddies.buddiesFor('test').any((Buddy b) => b.name == 'Research Buddy'),
      isTrue,
    );
    expect(data.selection.selectedBuddyId, isNotNull);
  });

  testWidgets('differentiates Buddy-started sessions and filters them out in Sessions and Inbox', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final AppData data = AppData();
    final FakeDaemonClient fake = FakeDaemonClient(
      eventDelay: const Duration(milliseconds: 5),
    );
    final Session buddySession = fake.seedBuddySession(
      buddyId: 'buddy-demo',
      buddyName: 'Ops Buddy',
      title: 'Investigate staging flake',
    );
    data.registerClient('test', fake);
    await data.connections.addEndpoint(
      id: 'test',
      name: 'Test Daemon',
      url: 'fake://test',
      token: '',
      persist: false,
    );
    data.connections.setStatus('test', ConnectionStatus.connected);
    data.selection.selectDaemon('test');
    await data.projects.refresh('test');
    await data.sessions.refresh('test');
    await data.buddies.refresh('test');
    data.selection.selectedProjectId = data.projects.projectsFor('test').first.id;
    addTearDown(data.dispose);

    await tester.pumpWidget(_wrapShell(data));
    await tester.pumpAndSettle();

    // Buddy-started session is visible with a distinct Buddy badge in Sessions tab.
    expect(find.text('Investigate staging flake'), findsOneWidget);
    expect(
      find.byKey(Key('session-buddy-badge-${buddySession.id}')),
      findsOneWidget,
    );

    // Filter out Buddy sessions in Sessions tab.
    await tester.tap(find.byKey(const Key('filter-buddy-sessions')));
    await tester.pumpAndSettle();
    expect(find.text('Investigate staging flake'), findsNothing);
    expect(
      find.byKey(Key('session-buddy-badge-${buddySession.id}')),
      findsNothing,
    );

    // Switch to Inbox tab: filter persists and hides Buddy session there too.
    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();
    expect(find.text('Investigate staging flake'), findsNothing);

    // Uncheck "Hide Buddy" in Inbox -> Buddy session reappears with its badge.
    await tester.tap(find.byKey(const Key('inbox-hide-buddy-sessions')));
    await tester.pumpAndSettle();
    expect(find.text('Investigate staging flake'), findsOneWidget);
    expect(
      find.byKey(Key('session-buddy-badge-${buddySession.id}')),
      findsOneWidget,
    );
  });

  testWidgets('BuddyStatusGlyph holds still under reduced motion and when dormant', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: MaterialApp(
          theme: buildSpeedDialLightTheme(),
          home: const Scaffold(
            body: Column(
              children: <Widget>[
                BuddyStatusGlyph(status: BuddyStatus.running),
                BuddyStatusGlyph(status: BuddyStatus.checking),
                BuddyStatusGlyph(status: BuddyStatus.idle),
                BuddyStatusGlyph(status: BuddyStatus.paused),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.hasRunningAnimations, isFalse);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: const Scaffold(
          body: BuddyStatusGlyph(status: BuddyStatus.running, dormant: true),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets(
    'BuddyStatusGlyph is a flame character that only moves while working',
    (WidgetTester tester) async {
      Widget glyph(BuddyStatus status) => MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(body: BuddyStatusGlyph(status: status, size: 64)),
      );

      // Idle: a steady warm flame with a face (eyes and cheeks are ovals; a
      // bare flame paints only paths), and no ticker.
      await tester.pumpWidget(glyph(BuddyStatus.idle));
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.hasRunningAnimations, isFalse);
      int ovals = 0;
      expect(
        find.byType(Flame),
        paints..everything((Symbol method, List<dynamic> arguments) {
          if (method == #drawOval) ovals++;
          return true;
        }),
      );
      // Two eyes and two blushing cheeks.
      expect(ovals, 4);

      // Running: the flame flares and flickers.
      await tester.pumpWidget(glyph(BuddyStatus.running));
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.hasRunningAnimations, isTrue);

      // Back to idle: eases down, then holds still again.
      await tester.pumpWidget(glyph(BuddyStatus.idle));
      await tester.pump(const Duration(milliseconds: 600));
      expect(tester.hasRunningAnimations, isFalse);

      // Paused and error hold still too.
      for (final BuddyStatus status in <BuddyStatus>[
        BuddyStatus.paused,
        BuddyStatus.error,
      ]) {
        await tester.pumpWidget(glyph(status));
        await tester.pump(const Duration(milliseconds: 600));
        expect(tester.hasRunningAnimations, isFalse, reason: '$status');
      }
    },
  );

  testWidgets('attaches files in BuddyChatPane and sends with empty text', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final AppData data = await _createTestAppData();
    addTearDown(data.dispose);
    final Buddy buddy = data.buddies.buddiesFor('test').first;

    await tester.pumpWidget(
      AppScope(
        data: data,
        child: MaterialApp(
          theme: buildSpeedDialTheme(),
          home: Scaffold(
            body: BuddyChatPane(
              daemonId: 'test',
              buddyId: buddy.id,
              attachmentPicker: () async => <({String name, Uint8List bytes})>[
                (
                  name: 'spec.md',
                  bytes: Uint8List.fromList(utf8.encode('# Buddy Spec')),
                ),
                (
                  name: 'drop-me.txt',
                  bytes: Uint8List.fromList(utf8.encode('temp')),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Pick two files -> both chips appear.
    await tester.tap(find.byKey(const Key('buddy-attach-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('buddy-attachment-chips')), findsOneWidget);
    expect(find.text('spec.md'), findsOneWidget);
    expect(find.text('drop-me.txt'), findsOneWidget);

    // Remove the second chip before sending.
    await tester.tap(find.byTooltip('Remove').last);
    await tester.pumpAndSettle();
    expect(find.text('drop-me.txt'), findsNothing);
    expect(find.text('spec.md'), findsOneWidget);

    // Send with empty text (file-only message).
    await tester.tap(find.byKey(const Key('buddy-send-button')));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('buddy-attachment-chips')), findsNothing);
    expect(find.textContaining('Received spec.md'), findsOneWidget);
  });

  testWidgets('floating shared file attaches directly to selected Buddy', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final AppData data = await _createTestAppData();
    addTearDown(data.dispose);
    final Buddy buddy = data.buddies.buddiesFor('test').first;
    data.selection.selectBuddy(daemonId: 'test', buddyId: buddy.id);

    await tester.pumpWidget(_wrapShell(data));
    await tester.pumpAndSettle();

    data.shares.floatFile(
      OutgoingAttachment(
        name: 'metrics.csv',
        mimeType: 'text/csv',
        data: base64Encode(utf8.encode('k,v\na,1\n')),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Attach to Buddy'), findsOneWidget);
    await tester.tap(find.byKey(const Key('attach-shared-file')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('buddy-attachment-chips')), findsOneWidget);
    expect(find.text('metrics.csv'), findsOneWidget);

    await tester.tap(find.byKey(const Key('buddy-send-button')));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();

    expect(find.textContaining('Received metrics.csv'), findsOneWidget);
    expect(
      data.shares.stagedFor('test', 'buddy:${buddy.id}'),
      isEmpty,
    );
  });

  testWidgets('stages, edits, and sends context-menu replies in BuddyChatPane', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final AppData data = await _createTestAppData();
    addTearDown(data.dispose);
    final Buddy buddy = data.buddies.buddiesFor('test').first;

    await tester.pumpWidget(
      AppScope(
        data: data,
        child: MaterialApp(
          theme: buildSpeedDialTheme(),
          home: Scaffold(
            body: BuddyChatPane(daemonId: 'test', buddyId: buddy.id),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Seed a message so Timeline is mounted and exposes onReply.
    await tester.enterText(
      find.byKey(const Key('buddy-composer-input')),
      'Status?',
    );
    await tester.tap(find.byKey(const Key('buddy-send-button')));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();

    final Timeline timeline = tester.widget<Timeline>(find.byType(Timeline));
    expect(timeline.onReply, isNotNull);

    // Stage a reply through Timeline's context-menu onReply callback.
    timeline.onReply!('SQLite memory', 'Can you inspect memos?');
    await tester.pumpAndSettle();

    expect(find.byType(ReplyChip), findsOneWidget);
    expect(
      tester.widget<Timeline>(find.byType(Timeline)).stagedQuotes,
      equals(const <String>['SQLite memory']),
    );

    // Open the inline reply editor and refine the reply text.
    await tester.tap(find.byType(ReplyChip));
    await tester.pumpAndSettle();
    expect(find.byType(ReplyEditor), findsOneWidget);
    await tester.enterText(
      find.descendant(
        of: find.byType(ReplyEditor),
        matching: find.byType(TextField),
      ),
      'Double check memos please',
    );
    await tester.pumpAndSettle();

    // Send with empty main composer text (reply-only message).
    await tester.tap(find.byKey(const Key('buddy-send-button')));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();

    expect(find.byType(ReplyChip), findsNothing);
    expect(data.replies.repliesFor('test', 'buddy:${buddy.id}'), isEmpty);
    expect(find.byType(SentReplies), findsOneWidget);
    expect(
      find.textContaining('Double check memos please'),
      findsWidgets,
    );
  });

  test(
    'BuddiesStore paginates chunked history without duplicating or looping',
    () async {
      final List<SessionEvent> fullHistory = <SessionEvent>[
        UserMessageEvent(text: 'Reconcile 2026', seq: 1),
        for (int i = 0; i < 10; i++)
          AgentMessageChunkEvent(
            text: '[chunk-$i]',
            messageId: 'm-long',
            seq: i + 2,
          ),
      ];
      final _PagedHistoryBuddyClient client = _PagedHistoryBuddyClient(
        fullHistory,
      );
      final Buddy buddy = (await client.listBuddies()).first;
      final BuddiesStore store = BuddiesStore(
        clientFor: (_) => client,
        historyPageSize: 4,
      );
      addTearDown(store.dispose);

      await store.loadBuddyDetails('test', buddy.id);
      expect(store.hasMoreHistoryFor('test', buddy.id), isTrue);
      expect(store.eventsFor('test', buddy.id), hasLength(1));
      expect(
        (store.eventsFor('test', buddy.id).single as AgentMessageChunkEvent)
            .text,
        equals('[chunk-6][chunk-7][chunk-8][chunk-9]'),
      );

      // Concurrent loadMoreHistory calls must coalesce into one RPC with
      // beforeSeq = 8 (the oldest raw seq from page 1, NOT the newest seq 11).
      await Future.wait<void>(<Future<void>>[
        store.loadMoreHistory('test', buddy.id),
        store.loadMoreHistory('test', buddy.id),
      ]);
      expect(client.beforeSeqCalls, equals(<int?>[null, 8]));
      expect(store.hasMoreHistoryFor('test', buddy.id), isTrue);
      expect(store.eventsFor('test', buddy.id), hasLength(1));
      expect(
        (store.eventsFor('test', buddy.id).single as AgentMessageChunkEvent)
            .text,
        equals(
          '[chunk-2][chunk-3][chunk-4][chunk-5][chunk-6][chunk-7][chunk-8][chunk-9]',
        ),
      );

      // Final page reaches seq 1 and terminates pagination cleanly.
      await store.loadMoreHistory('test', buddy.id);
      expect(client.beforeSeqCalls, equals(<int?>[null, 8, 4]));
      expect(store.hasMoreHistoryFor('test', buddy.id), isFalse);
      final List<SessionEvent> events = store.eventsFor('test', buddy.id);
      expect(events, hasLength(2));
      expect((events[0] as UserMessageEvent).text, equals('Reconcile 2026'));
      expect(
        (events[1] as AgentMessageChunkEvent).text,
        equals(
          '[chunk-0][chunk-1][chunk-2][chunk-3][chunk-4][chunk-5][chunk-6][chunk-7][chunk-8][chunk-9]',
        ),
      );

      // Calling loadMoreHistory again after reaching the top is a no-op.
      await store.loadMoreHistory('test', buddy.id);
      expect(client.beforeSeqCalls, equals(<int?>[null, 8, 4]));
    },
  );

  testWidgets(
    'Buddy Activity tab shows newest-first order, day headers, timestamps, and tooltips',
    (WidgetTester tester) async {
      final DateTime now = DateTime(2026, 12, 15, 14, 30, 0);
      final List<BuddyTurn> seededTurns = <BuddyTurn>[
        // Intentionally out of order to verify defensive newest-first sorting.
        BuddyTurn(
          id: 't-old',
          providerId: 'claude',
          source: BuddyTurnSource.user,
          spoke: true,
          status: 'completed',
          startedAt: DateTime(2026, 12, 12, 9, 15, 5),
          finishedAt: DateTime(2026, 12, 12, 9, 16, 17),
        ),
        BuddyTurn(
          id: 't-today-new',
          providerId: 'claude',
          source: BuddyTurnSource.heartbeat,
          spoke: false,
          status: 'completed',
          startedAt: DateTime(2026, 12, 15, 14, 25, 10),
          finishedAt: DateTime(2026, 12, 15, 14, 25, 18),
        ),
        BuddyTurn(
          id: 't-yesterday',
          providerId: 'claude',
          source: BuddyTurnSource.watcher,
          spoke: false,
          status: 'error',
          startedAt: DateTime(2026, 12, 14, 21, 5, 3),
          finishedAt: DateTime(2026, 12, 14, 21, 5, 5),
        ),
        BuddyTurn(
          id: 't-today-earlier',
          providerId: 'claude',
          source: BuddyTurnSource.user,
          spoke: true,
          status: 'completed',
          inputTokens: 1200,
          outputTokens: 80,
          cost: '0.004',
          startedAt: DateTime(2026, 12, 15, 13, 0, 0),
          finishedAt: DateTime(2026, 12, 15, 13, 0, 42),
        ),
      ];

      final AppData data = AppData();
      final _CustomTurnsBuddyClient fake = _CustomTurnsBuddyClient(seededTurns);
      data.registerClient('test', fake);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      await data.buddies.loadBuddyDetails('test', 'buddy-demo');
      addTearDown(data.dispose);

      DateTime clock = now;
      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: Scaffold(
              body: SizedBox(
                width: 360,
                height: 700,
                child: BuddyRightPanel(
                  daemonId: 'test',
                  buddyId: 'buddy-demo',
                  initialTab: 2,
                  now: () => clock,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('4 turns'), findsOneWidget);
      expect(find.byKey(const Key('buddy-activity-order')), findsOneWidget);
      expect(find.text('Newest first'), findsOneWidget);

      // Day headers group turns chronologically.
      expect(find.text('Today'), findsOneWidget);
      expect(find.text('Yesterday'), findsOneWidget);
      expect(find.text('Sat, Dec 12'), findsOneWidget);

      // Newest turn is placed above older turns.
      final double newestY = tester
          .getTopLeft(find.byKey(const ValueKey<String>('buddy-turn-t-today-new')))
          .dy;
      final double earlierTodayY = tester
          .getTopLeft(
            find.byKey(const ValueKey<String>('buddy-turn-t-today-earlier')),
          )
          .dy;
      final double yesterdayY = tester
          .getTopLeft(find.byKey(const ValueKey<String>('buddy-turn-t-yesterday')))
          .dy;
      final double oldY = tester
          .getTopLeft(find.byKey(const ValueKey<String>('buddy-turn-t-old')))
          .dy;
      expect(newestY, lessThan(earlierTodayY));
      expect(earlierTodayY, lessThan(yesterdayY));
      expect(yesterdayY, lessThan(oldY));

      // Per-card relative + clock timestamps render with no dangling separator
      // on a watcher turn without a name.
      expect(find.textContaining('4m ago · 2:25:10 PM'), findsOneWidget);
      expect(find.textContaining('1h ago · 1:00:00 PM'), findsOneWidget);
      expect(find.textContaining('17h ago · 9:05:03 PM'), findsOneWidget);
      expect(find.textContaining('3d ago · 9:15:05 AM'), findsOneWidget);
      expect(find.text('Watcher'), findsOneWidget);
      expect(find.text('Error'), findsOneWidget);

      // Tooltip includes full timestamp and duration.
      final Tooltip newestTooltip = tester.widget<Tooltip>(
        find.descendant(
          of: find.byKey(const ValueKey<String>('buddy-turn-t-today-new')),
          matching: find.byType(Tooltip),
        ),
      );
      expect(newestTooltip.message, contains('2:25:10 PM'));
      expect(newestTooltip.message, contains('Duration: 8s'));

      // Relative labels refresh on a minute timer with no running animations.
      expect(tester.hasRunningAnimations, isFalse);
      clock = now.add(const Duration(minutes: 2));
      await tester.pump(const Duration(minutes: 1));
      expect(find.textContaining('6m ago · 2:25:10 PM'), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);
    },
  );

  testWidgets(
    'Buddy Activity animates newly arriving turns once and respects reduced motion and dormant states',
    (WidgetTester tester) async {
      final DateTime now = DateTime(2026, 12, 15, 14, 30, 0);
      final List<BuddyTurn> turns = <BuddyTurn>[
        BuddyTurn(
          id: 't-1',
          providerId: 'claude',
          source: BuddyTurnSource.heartbeat,
          spoke: false,
          status: 'completed',
          startedAt: now.subtract(const Duration(minutes: 10)),
          finishedAt: now.subtract(const Duration(minutes: 10)),
        ),
      ];
      final AppData data = AppData();
      final _CustomTurnsBuddyClient fake = _CustomTurnsBuddyClient(turns);
      data.registerClient('test', fake);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      await data.buddies.loadBuddyDetails('test', 'buddy-demo');
      addTearDown(data.dispose);

      final ThemeData theme = buildSpeedDialTheme();
      Widget panel({bool disableAnimations = false}) => AppScope(
        data: data,
        child: MaterialApp(
          theme: theme,
          themeAnimationDuration: Duration.zero,
          home: MediaQuery(
            data: MediaQueryData(
              size: const Size(360, 700),
              disableAnimations: disableAnimations,
            ),
            child: Scaffold(
              body: BuddyRightPanel(
                daemonId: 'test',
                buddyId: 'buddy-demo',
                initialTab: 2,
                now: () => now,
              ),
            ),
          ),
        ),
      );

      // Initial load shows existing turns plainly with no animation.
      await tester.pumpWidget(panel());
      await tester.pump();
      expect(tester.hasRunningAnimations, isFalse);

      // A new turn arriving while connected plays FreshArrival once and settles.
      turns.insert(
        0,
        BuddyTurn(
          id: 't-2',
          providerId: 'claude',
          source: BuddyTurnSource.user,
          spoke: true,
          status: 'completed',
          startedAt: now.subtract(const Duration(seconds: 5)),
          finishedAt: now,
        ),
      );
      fake.emitBuddyIdle(data.buddies.buddyById('test', 'buddy-demo')!);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.hasRunningAnimations, isTrue);
      expect(
        tester
            .widget<FreshArrival>(
              find.byKey(const ValueKey<String>('buddy-turn-t-2')),
            )
            .fresh,
        isTrue,
      );
      await tester.pump(FreshArrival.duration);
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.hasRunningAnimations, isFalse);

      // Under reduced motion, another arriving turn holds still immediately.
      await tester.pumpWidget(panel(disableAnimations: true));
      await tester.pump();
      turns.insert(
        0,
        BuddyTurn(
          id: 't-3',
          providerId: 'claude',
          source: BuddyTurnSource.heartbeat,
          spoke: false,
          status: 'running',
          startedAt: now,
        ),
      );
      fake.emitBuddyIdle(data.buddies.buddyById('test', 'buddy-demo')!);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.hasRunningAnimations, isFalse);

      // While dormant (daemon unreachable), Running turns render muted and
      // arriving turns stay still.
      data.connections.setStatus('test', ConnectionStatus.reconnecting);
      await tester.pumpWidget(panel(disableAnimations: false));
      await tester.pump();
      final Text runningLabel = tester.widget<Text>(find.text('Running'));
      expect(
        runningLabel.style?.color,
        equals(buildSpeedDialTheme().colorScheme.onSurfaceVariant),
      );
      turns.insert(
        0,
        BuddyTurn(
          id: 't-4',
          providerId: 'claude',
          source: BuddyTurnSource.user,
          spoke: true,
          status: 'cancelled',
          startedAt: now.add(const Duration(seconds: 2)),
        ),
      );
      fake.emitBuddyIdle(data.buddies.buddyById('test', 'buddy-demo')!);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.hasRunningAnimations, isFalse);
      expect(find.text('Cancelled'), findsOneWidget);
    },
  );

  testWidgets(
    'BuddyChatPane still displays history and clears unread when listBuddyTurns fails',
    (WidgetTester tester) async {
      final _FailingTurnsBuddyClient client = _FailingTurnsBuddyClient(
        historyEvents: <SessionEvent>[
          AgentMessageChunkEvent(
            text: 'Morning digest: deploy succeeded.',
            messageId: 'm-proactive',
            seq: 1,
          ),
          const TurnCompleteEvent(stopReason: 'end_turn', seq: 2),
        ],
      );
      final AppData data = AppData();
      addTearDown(data.dispose);
      data.registerClient('test', client);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      final Buddy buddy = data.buddies.buddiesFor('test').first;
      expect(buddy.unreadCount, equals(1));

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialLightTheme(),
            home: Scaffold(
              body: BuddyChatPane(daemonId: 'test', buddyId: buddy.id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Messages render despite the secondary listBuddyTurns failure.
      expect(
        find.textContaining('Morning digest: deploy succeeded.'),
        findsOneWidget,
      );
      expect(find.textContaining('Say hi to'), findsNothing);
      expect(
        data.buddies.historyStatusFor('test', buddy.id),
        equals(HistoryStatus.ready),
      );
      // Unread count is cleared because history succeeded.
      expect(data.buddies.buddyById('test', buddy.id)!.unreadCount, equals(0));
      // Secondary failure is still recorded on the store (never swallowed).
      expect(data.buddies.errorFor('test'), isA<FormatException>());
    },
  );

  testWidgets(
    'BuddyChatPane shows history error with Retry instead of empty state and recovers on retry',
    (WidgetTester tester) async {
      final _FlakyHistoryBuddyClient client = _FlakyHistoryBuddyClient(
        historyEvents: <SessionEvent>[
          AgentMessageChunkEvent(
            text: 'Recovered Buddy message',
            messageId: 'm-recovered',
            seq: 1,
          ),
          const TurnCompleteEvent(stopReason: 'end_turn', seq: 2),
        ],
      );
      final AppData data = AppData();
      addTearDown(data.dispose);
      data.registerClient('test', client);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      final Buddy buddy = data.buddies.buddiesFor('test').first;

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(412, 915),
            disableAnimations: true,
          ),
          child: AppScope(
            data: data,
            child: MaterialApp(
              theme: buildSpeedDialLightTheme(),
              home: Scaffold(
                body: BuddyChatPane(daemonId: 'test', buddyId: buddy.id),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Failed history never masquerades as an empty Buddy chat.
      expect(find.text('Could not load history'), findsOneWidget);
      expect(find.byKey(const Key('buddy-history-retry')), findsOneWidget);
      expect(find.textContaining('Say hi to'), findsNothing);
      expect(
        data.buddies.historyStatusFor('test', buddy.id),
        equals(HistoryStatus.failed),
      );

      // Tap Retry once the daemon responds again -> messages appear.
      client.failHistory = false;
      await tester.tap(find.byKey(const Key('buddy-history-retry')));
      await tester.pumpAndSettle();

      expect(find.text('Could not load history'), findsNothing);
      expect(find.textContaining('Recovered Buddy message'), findsOneWidget);
      expect(
        data.buddies.historyStatusFor('test', buddy.id),
        equals(HistoryStatus.ready),
      );
    },
  );

  test(
    'BuddiesStore preserves live events arriving while loadBuddyDetails is in flight',
    () async {
      final Completer<BuddyHistoryPage> historyGate =
          Completer<BuddyHistoryPage>();
      final _GatedHistoryBuddyClient client = _GatedHistoryBuddyClient(
        historyGate,
      );
      final Buddy buddy = (await client.listBuddies()).first;
      final BuddiesStore store = BuddiesStore(clientFor: (_) => client);
      addTearDown(store.dispose);

      final Future<void> loadFuture = store.loadBuddyDetails('test', buddy.id);
      // Emit a live event (seq 2) before the older history snapshot (seq 1)
      // resolves.
      client.emitLiveBuddyEvent(
        buddy.id,
        seq: 2,
        visible: true,
        event: const AgentMessageChunkEvent(
          text: 'Live proactive ping',
          messageId: 'm-live',
          seq: 2,
        ),
      );
      historyGate.complete(
        BuddyHistoryPage(
          events: const <SessionEvent>[
            UserMessageEvent(text: 'Earlier prompt', seq: 1),
          ],
          hasMore: false,
        ),
      );
      await loadFuture;

      final List<SessionEvent> events = store.eventsFor('test', buddy.id);
      expect(events, hasLength(2));
      expect((events[0] as UserMessageEvent).text, equals('Earlier prompt'));
      expect(
        (events[1] as AgentMessageChunkEvent).text,
        equals('Live proactive ping'),
      );
    },
  );

  testWidgets('BuddyStatusGlyph eases sprite color changes and honors reduced motion', (
    WidgetTester tester,
  ) async {
    Widget glyph(Color? color, {bool disableAnimations = false}) => MediaQuery(
      data: MediaQueryData(disableAnimations: disableAnimations),
      child: Theme(
        data: buildSpeedDialTheme(),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: BuddyStatusGlyph(
            status: BuddyStatus.idle,
            size: 48,
            color: color,
          ),
        ),
      ),
    );

    // First build holds still.
    await tester.pumpWidget(glyph(null));
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.hasRunningAnimations, isFalse);

    // Changing color plays a short finite tint transition, then stops.
    await tester.pumpWidget(glyph(const Color(0xFF3B82F6)));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.hasRunningAnimations, isTrue);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.hasRunningAnimations, isFalse);

    // Reduced motion swaps immediately without starting a ticker.
    await tester.pumpWidget(
      glyph(const Color(0xFF22B573), disableAnimations: true),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('BuddyConfigPage picks preset, custom hex, and resets Buddy color', (
    WidgetTester tester,
  ) async {
    final AppData data = await _createTestAppData();
    addTearDown(data.dispose);
    final Buddy existing = data.buddies.buddiesFor('test').first;
    expect(existing.color, isNull);

    Future<void> openConfig(Buddy buddy) async {
      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            key: ValueKey<String>('config-${buddy.color ?? 'default'}'),
            theme: buildSpeedDialTheme(),
            home: Builder(
              builder: (BuildContext context) => Scaffold(
                body: Center(
                  child: TextButton(
                    key: const Key('open-buddy-config'),
                    onPressed: () {
                      Navigator.of(context).push<Buddy>(
                        MaterialPageRoute<Buddy>(
                          builder: (BuildContext _) => AppScope(
                            data: data,
                            child: BuddyConfigPage(
                              daemonId: 'test',
                              existing: buddy,
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('open-buddy-config')));
      await tester.pumpAndSettle();
    }

    // Tap the Cobalt preset swatch and save.
    await openConfig(existing);
    await tester.tap(find.byKey(const Key('buddy-color-preset-#3B82F6')));
    await tester.pumpAndSettle();
    expect(find.text('Cobalt'), findsOneWidget);

    await tester.tap(find.byKey(const Key('buddy-config-save')));
    await tester.pumpAndSettle();

    final Buddy updated = data.buddies.buddyById('test', existing.id)!;
    expect(updated.color, equals('#3B82F6'));

    // Reopen config and set a custom hex color.
    await openConfig(updated);
    await tester.tap(find.byKey(const Key('buddy-color-custom')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('buddy-color-hex-input')),
      '#12ab34',
    );
    await tester.pumpAndSettle();
    expect(find.text('#12AB34'), findsOneWidget);

    await tester.tap(find.byKey(const Key('buddy-config-save')));
    await tester.pumpAndSettle();
    expect(
      data.buddies.buddyById('test', existing.id)?.color,
      equals('#12AB34'),
    );

    // Reopen config and reset back to default Ember.
    final Buddy customSaved = data.buddies.buddyById('test', existing.id)!;
    await openConfig(customSaved);
    await tester.tap(find.byKey(const Key('buddy-color-preset-default')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('buddy-config-save')));
    await tester.pumpAndSettle();
    expect(data.buddies.buddyById('test', existing.id)?.color, isNull);
  });

  testWidgets(
    'BuddyConfigPage uses searchable provider-filtered picker for Freehand and probes models',
    (WidgetTester tester) async {
      final AppData data = await _createTestAppData();
      addTearDown(data.dispose);
      final Buddy created = await data.buddies.createBuddy(
        'test',
        name: 'Freehand Buddy',
        providerId: 'freehand',
        model: 'openai/gpt-6.3-astra',
      );
      // Simulate a Buddy whose cached SQLite models came from the old flat
      // single-connection Grok probe before multi-connection qualification.
      final Buddy staleGrok = created.copyWith(
        models: const <String>['grok-4.7', 'grok-4.6', 'grok-imagine-image'],
      );

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: BuddyConfigPage(daemonId: 'test', existing: staleGrok),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open the searchable Model picker: stale unqualified grok entries and
      // the legacy unqualified model are filtered out so only real Freehand
      // connections appear as provider chips.
      await tester.ensureVisible(find.byKey(const Key('buddy-config-model')));
      await tester.tap(find.byKey(const Key('buddy-config-model')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('model-picker-query')), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'All providers'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'Google Gemini'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'OpenRouter'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'xAI'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'openai'), findsNothing);
      expect(find.text('grok-imagine-image'), findsNothing);

      // Dismiss picker and tap Probe: upgrades legacy `openai/gpt-6.3-astra`
      // to `OpenRouter/openai/gpt-6.3-astra` and loads all probed models.
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Probe'));
      await tester.pumpAndSettle();

      // Reopen picker, filter by Google Gemini, and pick a probed model.
      await tester.tap(find.byKey(const Key('buddy-config-model')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'Google Gemini'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.text('openai/gpt-6.3-astra'),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.text('models/gemini-4-argon'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('models/gemini-4-argon'));
      await tester.pumpAndSettle();

      // Save and verify the connection-qualified model persists.
      await tester.tap(find.byKey(const Key('buddy-config-save')));
      await tester.pumpAndSettle();
      expect(
        data.buddies.buddyById('test', created.id)?.model,
        'Google Gemini/models/gemini-4-argon',
      );
    },
  );

  testWidgets(
    'reconnect resync does not clear unread for a previously opened unseen Buddy',
    (WidgetTester tester) async {
      final _UnreadTrackingBuddyClient client = _UnreadTrackingBuddyClient();
      final AppData data = AppData();
      addTearDown(data.dispose);
      data.registerClient('test', client);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      final Buddy buddy = data.buddies.buddiesFor('test').first;

      // Opening Buddy subscribes its event stream and marks it read.
      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialLightTheme(),
            home: Scaffold(
              body: BuddyChatPane(daemonId: 'test', buddyId: buddy.id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(client.markReadCalls, equals(1));
      expect(data.buddies.buddyById('test', buddy.id)!.unreadCount, equals(0));

      // Navigate away so BuddyChatPane is no longer mounted, then receive new
      // unread messages and simulate a WebSocket reconnect resync.
      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialLightTheme(),
            home: const Scaffold(body: SizedBox.shrink()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      client.setUnreadAndResync(buddy, 2);
      await tester.pumpAndSettle();

      expect(client.markReadCalls, equals(1));
      expect(data.buddies.buddyById('test', buddy.id)!.unreadCount, equals(2));
    },
  );

  testWidgets(
    'BuddyChatPane waits for AppLifecycleState.resumed before marking unread read',
    (WidgetTester tester) async {
      final _UnreadTrackingBuddyClient client = _UnreadTrackingBuddyClient(
        initialUnread: 0,
      );
      final AppData data = AppData();
      addTearDown(data.dispose);
      addTearDown(
        () => tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        ),
      );
      data.registerClient('test', client);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      final Buddy buddy = data.buddies.buddiesFor('test').first;

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialLightTheme(),
            home: Scaffold(
              body: BuddyChatPane(daemonId: 'test', buddyId: buddy.id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(client.markReadCalls, equals(0));

      // Background the app through the real lifecycle transitions, then deliver
      // a new Buddy reply.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      client.emitUnreadUpdate(buddy, 1);
      await tester.pumpAndSettle();

      expect(client.markReadCalls, equals(0));
      expect(data.buddies.buddyById('test', buddy.id)!.unreadCount, equals(1));

      // Returning to the foreground clears the unread count only on resumed.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(client.markReadCalls, equals(0));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(client.markReadCalls, equals(1));
      expect(data.buddies.buddyById('test', buddy.id)!.unreadCount, equals(0));
    },
  );

  test('buddyTurnHeatFor maps Buddy statuses and sending state cleanly', () {
    const List<TimelineItem> asked = <TimelineItem>[
      UserMessageItem(text: 'hi', forkSeq: 1),
    ];
    const List<TimelineItem> answering = <TimelineItem>[
      UserMessageItem(text: 'hi', forkSeq: 1),
      AgentMessageItem(text: 'hello'),
    ];
    expect(buddyTurnHeatFor(BuddyStatus.idle, asked), TurnHeat.off);
    expect(
      buddyTurnHeatFor(BuddyStatus.idle, asked, sending: true),
      TurnHeat.preheating,
    );
    expect(buddyTurnHeatFor(BuddyStatus.waking, asked), TurnHeat.waking);
    expect(
      buddyTurnHeatFor(BuddyStatus.checking, asked),
      TurnHeat.keepingWarm,
    );
    expect(buddyTurnHeatFor(BuddyStatus.running, asked), TurnHeat.preheating);
    expect(buddyTurnHeatFor(BuddyStatus.running, answering), TurnHeat.cooking);
    expect(buddyTurnHeatFor(BuddyStatus.onCall, answering), TurnHeat.off);
    expect(buddyTurnHeatFor(BuddyStatus.error, answering), TurnHeat.off);
    expect(buddyTurnHeatFor(BuddyStatus.paused, answering), TurnHeat.off);
  });

  testWidgets(
    'Buddy send shows BakingBubble and Preheating immediately, prevents double send, and pops on echo',
    (WidgetTester tester) async {
      final FakeDaemonClient fake = FakeDaemonClient(
        eventDelay: const Duration(milliseconds: 20),
        sendLatency: const Duration(seconds: 2),
      );
      final AppData data = AppData();
      addTearDown(data.dispose);
      data.registerClient('test', fake);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      final Buddy buddy = data.buddies.buddiesFor('test').first;

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: Scaffold(
              body: BuddyChatPane(daemonId: 'test', buddyId: buddy.id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('buddy-composer-input')),
        'bake my buddy message',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('buddy-send-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Instant feedback before the daemon answers: baking bubble + preheating.
      expect(find.byKey(const Key('baking-bubble')), findsOneWidget);
      expect(find.text('bake my buddy message'), findsOneWidget);
      expect(find.byKey(const Key('turn-flame')), findsOneWidget);
      expect(find.text('Preheating…'), findsOneWidget);
      expect(find.byKey(const Key('delivered-pop')), findsNothing);
      expect(data.buddies.outgoingFor('test', buddy.id), hasLength(1));

      // Follow-up input cannot fire a duplicate while the first send is in flight.
      await tester.enterText(
        find.byKey(const Key('buddy-composer-input')),
        'second thought',
      );
      await tester.pump();
      final IconButton sendButton = tester.widget<IconButton>(
        find.byKey(const Key('buddy-send-button')),
      );
      expect(sendButton.onPressed, isNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('buddy-composer-input')))
            .controller!
            .text,
        'second thought',
      );

      // Once the daemon echoes, BakingBubble swaps for DeliveredPop.
      for (int i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (find.byKey(const Key('delivered-pop')).evaluate().isNotEmpty) break;
      }
      expect(find.byKey(const Key('delivered-pop')), findsOneWidget);
      expect(find.byKey(const Key('baking-bubble')), findsNothing);
      expect(find.text('bake my buddy message'), findsOneWidget);
      expect(data.buddies.outgoingFor('test', buddy.id), isEmpty);
      expect(data.buddies.deliveredSeqsFor('test', buddy.id), isNotEmpty);

      // Turn completes and all animations settle.
      for (int i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (data.buddies.buddyById('test', buddy.id)!.status ==
                BuddyStatus.idle &&
            !tester.hasRunningAnimations) {
          break;
        }
      }
      expect(find.byKey(const Key('turn-flame')), findsNothing);
      expect(tester.hasRunningAnimations, isFalse);
    },
  );

  testWidgets(
    'brand-new empty Buddy replaces empty state with BakingBubble and Preheating on first send',
    (WidgetTester tester) async {
      final _ControlledSendBuddyClient fake = _ControlledSendBuddyClient(
        initialEvents: const <SessionEvent>[],
      );
      final AppData data = AppData();
      addTearDown(data.dispose);
      data.registerClient('test', fake);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      final Buddy buddy = data.buddies.buddiesFor('test').first;

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialLightTheme(),
            home: Scaffold(
              body: BuddyChatPane(daemonId: 'test', buddyId: buddy.id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Say hi to ${buddy.name}'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('buddy-composer-input')),
        'first hello',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('buddy-send-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      // Empty placeholder yields immediately to the baking bubble + flame.
      expect(find.text('Say hi to ${buddy.name}'), findsNothing);
      expect(find.byKey(const Key('baking-bubble')), findsOneWidget);
      expect(find.text('first hello'), findsOneWidget);
      expect(find.text('Preheating…'), findsOneWidget);

      // Fail the send -> restores draft, drops baking bubble, returns to empty.
      fake.failNextSend(const DaemonConnectionError('offline'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('baking-bubble')), findsNothing);
      expect(find.text('Say hi to ${buddy.name}'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('buddy-composer-input')))
            .controller!
            .text,
        'first hello',
      );
      expect(find.textContaining('Send failed'), findsOneWidget);
      // Drain toast auto-dismiss timer so no pending timers outlive the test.
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'Buddy connection drop after daemon accepted send clears restored draft on resync',
    (WidgetTester tester) async {
      final _AcceptedThenDroppedBuddyClient fake =
          _AcceptedThenDroppedBuddyClient();
      final AppData data = AppData();
      addTearDown(data.dispose);
      data.registerClient('test', fake);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      final Buddy buddy = data.buddies.buddiesFor('test').first;

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: Scaffold(
              body: BuddyChatPane(daemonId: 'test', buddyId: buddy.id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      const String text = 'remember to check staging';
      await tester.enterText(
        find.byKey(const Key('buddy-composer-input')),
        text,
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('buddy-send-button')));
      await tester.pumpAndSettle();

      // Draft was restored on connection drop.
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('buddy-composer-input')))
            .controller!
            .text,
        text,
      );

      // Reconnect resync sees the accepted message in Buddy history and clears
      // the restored draft.
      fake.triggerResync();
      await tester.pumpAndSettle();

      expect(find.text(text), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('buddy-composer-input')))
            .controller!
            .text,
        isEmpty,
      );

      // Drain toast timer so no pending timers outlive the test.
      await tester.pump(const Duration(seconds: 8));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'Buddy oversized attachment shows upload progress crust in BakingBubble',
    (WidgetTester tester) async {
      final _ControlledSendBuddyClient fake = _ControlledSendBuddyClient();
      final AppData data = AppData();
      addTearDown(data.dispose);
      data.registerClient('test', fake);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      final Buddy buddy = data.buddies.buddiesFor('test').first;

      final Uint8List bigFile = Uint8List(kMaxAttachmentBytes + 4096);

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: Scaffold(
              body: BuddyChatPane(
                daemonId: 'test',
                buddyId: buddy.id,
                attachmentPicker: () async => <({String name, Uint8List bytes})>[
                  (name: 'big.bin', bytes: bigFile),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('buddy-attach-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('buddy-send-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(const Key('baking-bubble')), findsOneWidget);
      expect(find.byKey(const Key('upload-progress')), findsOneWidget);

      fake.completeSendAndEcho(
        buddy.id,
        text: '',
        attachments: <Attachment>[
          Attachment(
            id: 'att-big',
            name: 'big.bin',
            mimeType: 'application/octet-stream',
            size: bigFile.length,
          ),
        ],
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('baking-bubble')), findsNothing);
      expect(find.byKey(const Key('delivered-pop')), findsOneWidget);

      await tester.pump(const Duration(seconds: 2));
      expect(tester.hasRunningAnimations, isFalse);
    },
  );

  testWidgets(
    'Buddy oven holds still under reduced motion, shows dormant status when out of reach, and allows follow-up while active',
    (WidgetTester tester) async {
      final _ControlledSendBuddyClient fake = _ControlledSendBuddyClient();
      final AppData data = AppData();
      addTearDown(data.dispose);
      data.registerClient('test', fake);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      final Buddy buddy = data.buddies.buddiesFor('test').first;

      Widget buildPane() => AppScope(
        data: data,
        child: MaterialApp(
          theme: buildSpeedDialTheme(),
          home: Scaffold(
            body: BuddyChatPane(daemonId: 'test', buddyId: buddy.id),
          ),
        ),
      );

      // Reduced motion: baking + preheating render immediately with no ticker.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await tester.pumpWidget(buildPane());
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('buddy-composer-input')),
        'still bake',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('buddy-send-button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('baking-bubble')), findsOneWidget);
      expect(find.text('Preheating…'), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);

      // Daemon echoes and marks Buddy running.
      fake.completeSendAndEcho(
        buddy.id,
        text: 'still bake',
        nextStatus: BuddyStatus.running,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('delivered-pop')), findsOneWidget);
      expect(find.byKey(const Key('buddy-cancel-button')), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);

      // While Buddy is active, typing shows a queue-send button alongside Stop.
      await tester.enterText(
        find.byKey(const Key('buddy-composer-input')),
        'follow up on mobile',
      );
      await tester.pump();
      expect(find.byKey(const Key('buddy-send-button')), findsOneWidget);
      expect(find.byKey(const Key('buddy-cancel-button')), findsOneWidget);

      // Switch to normal motion, then drop daemon out of reach mid-turn:
      // flame stays visible as dormant Reconnecting… with no running ticker.
      tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
      await tester.pump();
      data.connections.setStatus('test', ConnectionStatus.reconnecting);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('turn-flame')), findsOneWidget);
      expect(find.text('Reconnecting…'), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);

      data.connections.setStatus('test', ConnectionStatus.failed);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const Key('turn-flame')),
          matching: find.text('Daemon unreachable'),
        ),
        findsOneWidget,
      );
      expect(tester.hasRunningAnimations, isFalse);
    },
  );

  test(
    'BuddiesStore retires acknowledged outgoing message via resync history without matching older identical text',
    () async {
      final _ResyncRaceBuddyClient fake = _ResyncRaceBuddyClient();
      final BuddiesStore store = BuddiesStore(clientFor: (_) => fake);
      addTearDown(store.dispose);

      await store.refresh('test');
      final Buddy buddy = store.buddiesFor('test').first;
      await store.loadBuddyDetails('test', buddy.id);
      // History already contains an old "hi" at seq 1.
      expect(store.eventsFor('test', buddy.id), hasLength(1));

      // User sends "hi" again; RPC returns seq 2 but live buddy.event is missed.
      await store.sendMessage('test', buddy.id, 'hi');
      expect(store.outgoingFor('test', buddy.id), hasLength(1));

      // Reconnect resync brings history containing [seq 1 ("hi"), seq 2 ("hi")].
      fake.includeSeq2 = true;
      await store.loadBuddyDetails('test', buddy.id, resync: true);
      expect(store.outgoingFor('test', buddy.id), isEmpty);
      expect(store.deliveredSeqsFor('test', buddy.id), contains(2));
      expect(store.deliveredSeqsFor('test', buddy.id), isNot(contains(1)));
      expect(store.isCatchingUpFor('test', buddy.id), isFalse);
    },
  );

  testWidgets(
    'BuddyStatusGlyph preserves sprite color and shows error badge on error',
    (WidgetTester tester) async {
      const Color cobalt = Color(0xFF3B82F6);
      final ThemeData theme = buildSpeedDialTheme();
      Widget buildGlyph({
        required BuddyStatus status,
        bool dormant = false,
        bool disableAnimations = false,
      }) => MediaQuery(
        data: MediaQueryData(disableAnimations: disableAnimations),
        child: MaterialApp(
          theme: theme,
          home: Scaffold(
            body: Center(
              child: BuddyStatusGlyph(
                status: status,
                size: 18,
                dormant: dormant,
                color: cobalt,
              ),
            ),
          ),
        ),
      );

      // Idle: keeps Buddy color, no error badge.
      await tester.pumpWidget(buildGlyph(status: BuddyStatus.idle));
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.widget<Flame>(find.byType(Flame)).color, equals(cobalt));
      expect(find.byKey(const Key('buddy-error-badge')), findsNothing);
      expect(tester.hasRunningAnimations, isFalse);

      // Error: still keeps Buddy color, adds steady `!` badge (circles + line).
      await tester.pumpWidget(buildGlyph(status: BuddyStatus.error));
      await tester.pump(const Duration(milliseconds: 50));
      final Flame errorFlame = tester.widget<Flame>(find.byType(Flame));
      expect(errorFlame.color, equals(cobalt));
      expect(errorFlame.face, equals(FlameFace.upset));
      expect(errorFlame.steady, isTrue);
      final Finder badge = find.byKey(const Key('buddy-error-badge'));
      expect(badge, findsOneWidget);
      expect(
        badge,
        paints
          ..circle()
          ..circle()
          ..line()
          ..circle(),
      );
      expect(tester.hasRunningAnimations, isFalse);

      // Dormant (daemon unreachable): badge hides and glyph eases to grey, then
      // holds still.
      await tester.pumpWidget(
        buildGlyph(status: BuddyStatus.error, dormant: true),
      );
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const Key('buddy-error-badge')), findsNothing);
      expect(tester.hasRunningAnimations, isFalse);

      // Reduced motion: badge shows immediately with no running animations.
      await tester.pumpWidget(
        buildGlyph(status: BuddyStatus.error, disableAnimations: true),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('buddy-error-badge')), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);
    },
  );

  testWidgets(
    'LeftRail and BuddyChatPane surface Buddy error badge, tooltip, and banner',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final AppData data = await _createTestAppData();
      addTearDown(data.dispose);
      final Buddy base = data.buddies.buddiesFor('test').first;
      data.selection.selectBuddy(daemonId: 'test', buddyId: base.id);

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: Scaffold(
              body: Row(
                children: <Widget>[
                  const SizedBox(width: 280, child: LeftRail()),
                  Expanded(
                    child: BuddyChatPane(
                      daemonId: 'test',
                      buddyId: base.id,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Simulate a Buddy entering error state after LeftRail's initial refresh.
      final Buddy errored = base.copyWith(
        color: () => '#3B82F6',
        status: BuddyStatus.error,
        lastError: () => 'Provider exited with code 1: expired auth token',
      );
      data.buddies.rememberBuddy('test', errored);
      await tester.pumpAndSettle();

      // Left rail shows the Buddy's own color, error badge, and error tooltip.
      final Finder railRow = find.byKey(Key('buddy-row-${errored.id}'));
      expect(railRow, findsOneWidget);
      expect(
        find.descendant(
          of: railRow,
          matching: find.byKey(const Key('buddy-error-badge')),
        ),
        findsOneWidget,
      );
      final Flame railFlame = tester.widget<Flame>(
        find.descendant(of: railRow, matching: find.byType(Flame)),
      );
      expect(railFlame.color, equals(const Color(0xFF3B82F6)));
      final Tooltip railTooltip = tester.widget<Tooltip>(
        find.ancestor(of: railRow, matching: find.byType(Tooltip)).first,
      );
      expect(
        railTooltip.message,
        equals('Provider exited with code 1: expired auth token'),
      );

      // BuddyChatPane displays the error banner with detail and Check in button.
      final Finder banner = find.byKey(const Key('buddy-error-banner'));
      expect(banner, findsOneWidget);
      expect(find.text('Last turn failed'), findsOneWidget);
      expect(
        find.text('Provider exited with code 1: expired auth token'),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('buddy-error-copy-button')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('buddy-error-retry-button')),
        findsOneWidget,
      );

      // Daemon unreachable hides the error banner and rail error badge.
      data.connections.setStatus('test', ConnectionStatus.failed);
      await tester.pump(const Duration(milliseconds: 50));
      expect(banner, findsNothing);
      expect(
        find.descendant(
          of: railRow,
          matching: find.byKey(const Key('buddy-error-badge')),
        ),
        findsNothing,
      );

      // Reconnecting restores the banner; tapping Check in runs a check-in
      // and clears the error once Buddy settles back to idle.
      data.connections.setStatus('test', ConnectionStatus.connected);
      await tester.pumpAndSettle();
      expect(banner, findsOneWidget);

      await tester.tap(find.byKey(const Key('buddy-error-retry-button')));
      await tester.pumpAndSettle();
      expect(banner, findsNothing);
      expect(
        data.buddies.buddyById('test', errored.id)?.status,
        equals(BuddyStatus.idle),
      );
    },
  );

  testWidgets(
    'Buddy checking shows active turn label and elapsed time, falls back to Keeping warm, and hides elapsed while dormant',
    (WidgetTester tester) async {
      final _ControlledSendBuddyClient fake = _ControlledSendBuddyClient(
        initialEvents: <SessionEvent>[
          UserMessageEvent(
            text: 'Build both apps',
            seq: 1,
            timestamp: DateTime.utc(2026, 12, 30, 7, 44),
          ),
        ],
      );
      final AppData data = AppData();
      addTearDown(data.dispose);
      data.registerClient('test', fake);
      await data.connections.addEndpoint(
        id: 'test',
        name: 'Test Daemon',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('test', ConnectionStatus.connected);
      await data.buddies.refresh('test');
      final Buddy base = data.buddies.buddiesFor('test').first;
      final DateTime startedAt = DateTime.now().toUtc().subtract(
        const Duration(seconds: 75),
      );

      // Checking with activeTurnLabel + activeTurnStartedAt shows the live
      // check label and elapsed time in BuddyChatPane and on BuddyHomeCard.
      final Buddy checkingLabeled = base.copyWith(
        status: BuddyStatus.checking,
        activeTurnSource: () => BuddyTurnSource.subSession,
        activeTurnLabel: () => 'Sub-session · Writing reply…',
        activeTurnStartedAt: () => startedAt,
      );
      data.buddies.rememberBuddy('test', checkingLabeled);

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: Scaffold(
              body: Column(
                children: <Widget>[
                  HomeBuddyCard(
                    buddy: checkingLabeled,
                    daemonName: 'Local',
                    dormant: false,
                    now: DateTime.now(),
                    onTap: () {},
                  ),
                  Expanded(
                    child: BuddyChatPane(daemonId: 'test', buddyId: base.id),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        find.text('Sub-session · Writing reply…'),
        findsOneWidget,
      );
      expect(
        find.text('Local · Sub-session · Writing reply…'),
        findsOneWidget,
      );
      expect(find.text('Keeping warm…'), findsNothing);
      expect(find.byKey(const Key('turn-flame-elapsed')), findsOneWidget);
      expect(find.textContaining('1m 1'), findsOneWidget);

      // Daemon unreachable turns the flame row dormant and hides elapsed time.
      data.connections.setStatus('test', ConnectionStatus.failed);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Daemon unreachable'), findsWidgets);
      expect(find.byKey(const Key('turn-flame-elapsed')), findsNothing);

      // Reconnected without activeTurnLabel (older daemon) falls back cleanly.
      data.connections.setStatus('test', ConnectionStatus.connected);
      data.buddies.rememberBuddy(
        'test',
        base.copyWith(
          status: BuddyStatus.checking,
          activeTurnSource: () => null,
          activeTurnLabel: () => null,
          activeTurnStartedAt: () => null,
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Keeping warm…'), findsOneWidget);
      expect(find.byKey(const Key('turn-flame-elapsed')), findsNothing);

      // Reduced motion: checking and settling back to idle leave zero running
      // animations.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      data.buddies.rememberBuddy('test', checkingLabeled);
      await tester.pumpAndSettle();
      expect(
        find.text('Sub-session · Writing reply…'),
        findsOneWidget,
      );
      expect(tester.hasRunningAnimations, isFalse);

      data.buddies.rememberBuddy(
        'test',
        base.copyWith(
          status: BuddyStatus.idle,
          activeTurnSource: () => null,
          activeTurnLabel: () => null,
          activeTurnStartedAt: () => null,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('turn-flame-elapsed')), findsNothing);
      expect(tester.hasRunningAnimations, isFalse);
    },
  );
}

class _ControlledSendBuddyClient extends FakeDaemonClient {
  _ControlledSendBuddyClient({this.initialEvents});

  final List<SessionEvent>? initialEvents;
  final StreamController<Buddy> _updates = StreamController<Buddy>.broadcast();
  final StreamController<
    ({String buddyId, int seq, bool visible, SessionEvent event})
  >
  _liveEvents = StreamController.broadcast();
  Completer<int>? _pendingSend;
  int _nextSeq = 10;

  @override
  Stream<Buddy> get buddyUpdates => _updates.stream;

  @override
  Stream<({int seq, bool visible, SessionEvent event})> buddyEvents(
    String buddyId,
  ) => _liveEvents.stream
      .where((e) => e.buddyId == buddyId)
      .map((e) => (seq: e.seq, visible: e.visible, event: e.event));

  @override
  Future<BuddyHistoryPage> buddyHistory(
    String buddyId, {
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  }) async {
    if (initialEvents != null) {
      return BuddyHistoryPage(events: initialEvents!, hasMore: false);
    }
    return super.buddyHistory(
      buddyId,
      beforeSeq: beforeSeq,
      limit: limit,
      includeSilent: includeSilent,
    );
  }

  @override
  Future<int> sendBuddyMessage(
    String buddyId,
    String text, {
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
  }) {
    final Completer<int> completer = Completer<int>();
    _pendingSend = completer;
    return completer.future;
  }

  void completeSendAndEcho(
    String buddyId, {
    required String text,
    List<Attachment> attachments = const <Attachment>[],
    BuddyStatus nextStatus = BuddyStatus.idle,
  }) {
    final int seq = ++_nextSeq;
    _liveEvents.add((
      buddyId: buddyId,
      seq: seq,
      visible: true,
      event: UserMessageEvent(
        text: text,
        attachments: attachments,
        seq: seq,
        timestamp: DateTime.now().toUtc(),
      ),
    ));
    _pendingSend?.complete(seq);
    _pendingSend = null;
    if (nextStatus != BuddyStatus.idle) {
      unawaited(
        listBuddies().then((List<Buddy> list) {
          if (_updates.isClosed) return;
          for (final Buddy b in list) {
            if (b.id == buddyId) {
              _updates.add(b.copyWith(status: nextStatus));
            }
          }
        }),
      );
    }
  }

  void failNextSend(Object error) {
    _pendingSend?.completeError(error);
    _pendingSend = null;
  }

  @override
  Future<void> dispose() async {
    await _updates.close();
    await _liveEvents.close();
    await super.dispose();
  }
}

class _ResyncRaceBuddyClient extends FakeDaemonClient {
  bool includeSeq2 = false;

  @override
  Future<BuddyHistoryPage> buddyHistory(
    String buddyId, {
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  }) async {
    return BuddyHistoryPage(
      events: <SessionEvent>[
        UserMessageEvent(
          text: 'hi',
          seq: 1,
          timestamp: DateTime.utc(2026, 12, 20),
        ),
        if (includeSeq2)
          UserMessageEvent(
            text: 'hi',
            seq: 2,
            timestamp: DateTime.utc(2026, 12, 27),
          ),
      ],
      hasMore: false,
    );
  }

  @override
  Future<int> sendBuddyMessage(
    String buddyId,
    String text, {
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
  }) async => 2;
}

class _UnreadTrackingBuddyClient extends FakeDaemonClient {
  _UnreadTrackingBuddyClient({int initialUnread = 1}) : _unread = initialUnread;

  final StreamController<Buddy> _updates = StreamController<Buddy>.broadcast();
  final StreamController<void> _resyncs = StreamController<void>.broadcast();
  int _unread;
  int markReadCalls = 0;

  @override
  Stream<Buddy> get buddyUpdates => _updates.stream;

  @override
  Stream<void> get resynced => _resyncs.stream;

  @override
  Future<List<Buddy>> listBuddies() async {
    final List<Buddy> base = await super.listBuddies();
    return <Buddy>[
      for (final Buddy b in base) b.copyWith(unreadCount: _unread),
    ];
  }

  @override
  Future<Buddy> markBuddyRead(String buddyId) async {
    markReadCalls++;
    _unread = 0;
    final Buddy updated = (await super.markBuddyRead(
      buddyId,
    )).copyWith(unreadCount: 0);
    return updated;
  }

  void emitUnreadUpdate(Buddy buddy, int count) {
    _unread = count;
    _updates.add(buddy.copyWith(unreadCount: count));
  }

  void setUnreadAndResync(Buddy buddy, int count) {
    _unread = count;
    _updates.add(buddy.copyWith(unreadCount: count));
    _resyncs.add(null);
  }

  @override
  Future<void> dispose() async {
    await _updates.close();
    await _resyncs.close();
    await super.dispose();
  }
}

class _FailingTurnsBuddyClient extends FakeDaemonClient {
  _FailingTurnsBuddyClient({required this.historyEvents}) {
    _unread = 1;
  }

  final List<SessionEvent> historyEvents;
  int _unread = 1;

  @override
  Future<List<Buddy>> listBuddies() async {
    final List<Buddy> base = await super.listBuddies();
    return <Buddy>[
      for (final Buddy b in base) b.copyWith(unreadCount: _unread),
    ];
  }

  @override
  Future<Buddy> markBuddyRead(String buddyId) async {
    _unread = 0;
    return super.markBuddyRead(buddyId);
  }

  @override
  Future<BuddyHistoryPage> buddyHistory(
    String buddyId, {
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  }) async => BuddyHistoryPage(events: historyEvents, hasMore: false);

  @override
  Future<List<BuddyTurn>> listBuddyTurns(
    String buddyId, {
    int limit = 50,
  }) async => throw const FormatException('Unknown BuddyTurnSource: future');
}

class _FlakyHistoryBuddyClient extends FakeDaemonClient {
  _FlakyHistoryBuddyClient({required this.historyEvents});

  final List<SessionEvent> historyEvents;
  bool failHistory = true;

  @override
  Future<BuddyHistoryPage> buddyHistory(
    String buddyId, {
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  }) async {
    if (failHistory) {
      throw const DaemonConnectionError('transient history error');
    }
    return BuddyHistoryPage(events: historyEvents, hasMore: false);
  }
}

class _GatedHistoryBuddyClient extends FakeDaemonClient {
  _GatedHistoryBuddyClient(this._historyGate);

  final Completer<BuddyHistoryPage> _historyGate;
  final StreamController<
    ({String buddyId, int seq, bool visible, SessionEvent event})
  >
  _liveEvents = StreamController.broadcast();

  void emitLiveBuddyEvent(
    String buddyId, {
    required int seq,
    required bool visible,
    required SessionEvent event,
  }) {
    _liveEvents.add((
      buddyId: buddyId,
      seq: seq,
      visible: visible,
      event: event,
    ));
  }

  @override
  Stream<({int seq, bool visible, SessionEvent event})> buddyEvents(
    String buddyId,
  ) => _liveEvents.stream
      .where((entry) => entry.buddyId == buddyId)
      .map(
        (entry) => (seq: entry.seq, visible: entry.visible, event: entry.event),
      );

  @override
  Future<BuddyHistoryPage> buddyHistory(
    String buddyId, {
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  }) => _historyGate.future;

  @override
  Future<void> dispose() async {
    await _liveEvents.close();
    await super.dispose();
  }
}

class _CustomTurnsBuddyClient extends FakeDaemonClient {
  _CustomTurnsBuddyClient(this._turns);

  final List<BuddyTurn> _turns;
  final StreamController<Buddy> _updates = StreamController<Buddy>.broadcast();

  @override
  Stream<Buddy> get buddyUpdates => _updates.stream;

  void emitBuddyIdle(Buddy buddy) {
    _updates.add(buddy.copyWith(status: BuddyStatus.idle));
  }

  @override
  Future<List<BuddyTurn>> listBuddyTurns(
    String buddyId, {
    int limit = 50,
  }) async {
    return List<BuddyTurn>.unmodifiable(_turns.take(limit));
  }

  @override
  Future<void> dispose() async {
    await _updates.close();
    await super.dispose();
  }
}

class _PagedHistoryBuddyClient extends FakeDaemonClient {
  _PagedHistoryBuddyClient(this._allEvents);

  final List<SessionEvent> _allEvents;
  final List<int?> beforeSeqCalls = <int?>[];

  @override
  Future<BuddyHistoryPage> buddyHistory(
    String buddyId, {
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  }) async {
    beforeSeqCalls.add(beforeSeq);
    // Yield a microtask so concurrent loadMoreHistory calls overlap.
    await Future<void>.delayed(Duration.zero);
    final List<SessionEvent> eligible = _allEvents
        .where((SessionEvent e) => beforeSeq == null || (e.seq ?? 0) < beforeSeq)
        .toList();
    final bool hasMore = eligible.length > limit;
    final List<SessionEvent> page = hasMore
        ? eligible.sublist(eligible.length - limit)
        : eligible;
    return BuddyHistoryPage(events: page, hasMore: hasMore);
  }
}

class _AcceptedThenDroppedBuddyClient extends FakeDaemonClient {
  final Map<String, List<SessionEvent>> _extraHistory =
      <String, List<SessionEvent>>{};
  int _nextSeq = 100;

  @override
  Future<int> sendBuddyMessage(
    String buddyId,
    String text, {
    List<OutgoingAttachment> attachments = const <OutgoingAttachment>[],
  }) async {
    final int seq = ++_nextSeq;
    _extraHistory
        .putIfAbsent(buddyId, () => <SessionEvent>[])
        .add(
          UserMessageEvent(
            text: text,
            seq: seq,
            timestamp: DateTime.now().toUtc(),
          ),
        );
    throw const DaemonConnectionError('peer closed');
  }

  @override
  Future<BuddyHistoryPage> buddyHistory(
    String buddyId, {
    int? beforeSeq,
    int limit = 200,
    bool includeSilent = false,
  }) async {
    final BuddyHistoryPage base = await super.buddyHistory(
      buddyId,
      beforeSeq: beforeSeq,
      limit: limit,
      includeSilent: includeSilent,
    );
    final List<SessionEvent> extra =
        _extraHistory[buddyId] ?? const <SessionEvent>[];
    if (extra.isEmpty || beforeSeq != null) return base;
    return BuddyHistoryPage(
      events: <SessionEvent>[...base.events, ...extra],
      hasMore: base.hasMore,
    );
  }
}
