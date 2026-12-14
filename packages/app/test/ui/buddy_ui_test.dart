import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/state/buddies_store.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/buddy/buddy_chat_pane.dart';
import 'package:speeddial_app/src/ui/buddy/buddy_status_glyph.dart';
import 'package:speeddial_app/src/ui/chat/replies.dart';
import 'package:speeddial_app/src/ui/chat/timeline.dart';
import 'package:speeddial_app/src/ui/flame.dart';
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
