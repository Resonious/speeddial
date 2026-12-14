import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/state/chat_store.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/buddy/buddy_chat_pane.dart';
import 'package:speeddial_app/src/ui/chat/message_timestamp.dart';
import 'package:speeddial_app/src/ui/chat/queued_messages.dart';
import 'package:speeddial_app/src/ui/chat/timeline.dart';
import 'package:speeddial_app/src/ui/wear/wear_chat.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

void main() {
  group('formatMessageTimestamp', () {
    Future<({String compact, String full})> formatInApp(
      WidgetTester tester,
      DateTime timestamp, {
      required DateTime now,
      bool use24Hour = false,
    }) async {
      late String compact;
      late String full;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          builder: (BuildContext context, Widget? child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(alwaysUse24HourFormat: use24Hour),
            child: child!,
          ),
          home: Builder(
            builder: (BuildContext context) {
              compact = formatMessageTimestamp(context, timestamp, now: now);
              full = formatFullMessageTimestamp(context, timestamp);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      return (compact: compact, full: full);
    }

    testWidgets('always shows day and seconds for same-year and earlier-year timestamps', (
      WidgetTester tester,
    ) async {
      final DateTime now = DateTime(2026, 12, 14, 15, 30, 0);

      final today12 = await formatInApp(
        tester,
        DateTime(2026, 12, 14, 14, 5, 32),
        now: now,
      );
      expect(today12.compact, 'Mon, Dec 14, 2:05:32 PM');
      expect(today12.full, contains('2026'));
      expect(today12.full, contains('2:05:32 PM'));

      final today24 = await formatInApp(
        tester,
        DateTime(2026, 12, 14, 14, 5, 9),
        now: now,
        use24Hour: true,
      );
      expect(today24.compact, 'Mon, Dec 14, 14:05:09');
      expect(today24.full, contains('14:05:09'));

      final midnight = await formatInApp(
        tester,
        DateTime(2026, 12, 14, 0, 5, 7),
        now: now,
      );
      expect(midnight.compact, 'Mon, Dec 14, 12:05:07 AM');

      final noon = await formatInApp(
        tester,
        DateTime(2026, 12, 14, 12, 0, 4),
        now: now,
      );
      expect(noon.compact, 'Mon, Dec 14, 12:00:04 PM');

      final yesterday = await formatInApp(
        tester,
        DateTime(2026, 12, 13, 9, 15, 3),
        now: now,
      );
      expect(yesterday.compact, 'Sun, Dec 13, 9:15:03 AM');

      final sameYear = await formatInApp(
        tester,
        DateTime(2026, 10, 4, 8, 0, 45),
        now: now,
      );
      expect(sameYear.compact, 'Sun, Oct 4, 8:00:45 AM');

      final earlierYear = await formatInApp(
        tester,
        DateTime(2025, 11, 20, 18, 45, 12),
        now: now,
      );
      expect(earlierYear.compact, 'Thu, Nov 20, 2025, 6:45:12 PM');
    });

    testWidgets('converts UTC timestamps to local time', (
      WidgetTester tester,
    ) async {
      final DateTime localTarget = DateTime(2026, 12, 14, 14, 5, 32);
      final DateTime utcTarget = localTarget.toUtc();
      final result = await formatInApp(
        tester,
        utcTarget,
        now: DateTime(2026, 12, 14, 15, 0),
      );
      expect(result.compact, 'Mon, Dec 14, 2:05:32 PM');
    });
  });

  group('deriveTimelineItems timestamps', () {
    test('preserves timestamps on user and agent messages including writing', () {
      final DateTime t1 = DateTime.utc(2026, 12, 14, 10, 0);
      final DateTime t2 = DateTime.utc(2026, 12, 14, 10, 1);
      final DateTime t3 = DateTime.utc(2026, 12, 14, 10, 2);

      final List<TimelineItem> items = deriveTimelineItems(<SessionEvent>[
        UserMessageEvent(text: 'Hello', seq: 1, timestamp: t1),
        AgentMessageChunkEvent(
          text: 'Part 1 ',
          messageId: 'm1',
          seq: 2,
          timestamp: t2,
        ),
        AgentMessageChunkEvent(
          text: 'Part 2',
          messageId: 'm1',
          seq: 3,
          timestamp: t3,
        ),
        // Trailing chunk without timestamp must not erase t3.
        const AgentMessageChunkEvent(text: '!', messageId: 'm1', seq: 4),
      ], running: true);

      final UserMessageItem user = items.whereType<UserMessageItem>().single;
      final AgentMessageItem agent = items.whereType<AgentMessageItem>().single;
      expect(user.timestamp, t1);
      expect(agent.timestamp, t3);
      expect(agent.writing, isTrue);
    });
  });

  group('Timeline message timestamps', () {
    for (final bool dark in <bool>[true, false]) {
      testWidgets(
        'shows aligned timestamps for user, agent, attachment-only, and outgoing messages (${dark ? 'dark' : 'light'})',
        (WidgetTester tester) async {
          final DateTime now = DateTime.now();
          final DateTime tUser = now.subtract(const Duration(minutes: 3));
          final DateTime tAttach = now.subtract(const Duration(minutes: 2));
          final DateTime tAgent = now.subtract(const Duration(minutes: 1));
          final ValueNotifier<double> uploadProgress = ValueNotifier<double>(
            0.4,
          );
          addTearDown(uploadProgress.dispose);

          await tester.pumpWidget(
            MaterialApp(
              theme: dark ? buildSpeedDialTheme() : buildSpeedDialLightTheme(),
              builder: (BuildContext context, Widget? child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(disableAnimations: true),
                child: child!,
              ),
              home: Scaffold(
                body: Timeline(
                  items: <TimelineItem>[
                    UserMessageItem(
                      id: 1,
                      text: 'Hello from user',
                      forkSeq: 1,
                      timestamp: tUser,
                    ),
                    UserMessageItem(
                      id: 2,
                      text: '',
                      attachments: const <Attachment>[
                        Attachment(
                          id: 'a1',
                          name: 'spec.pdf',
                          mimeType: 'application/pdf',
                          size: 2048,
                        ),
                      ],
                      forkSeq: 2,
                      timestamp: tAttach,
                    ),
                    AgentMessageItem(
                      id: 3,
                      text: 'Hello from agent',
                      forkSeq: 3,
                      timestamp: tAgent,
                    ),
                  ],
                  outgoing: <OutgoingMessage>[
                    OutgoingMessage(
                      id: 1,
                      text: 'Pending plain message',
                      timestamp: now,
                    ),
                    OutgoingMessage(
                      id: 2,
                      text: 'Pending upload message',
                      upload: uploadProgress,
                      timestamp: now,
                    ),
                  ],
                  onFork: (_) {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          // 3 persisted messages + 1 plain pending message = 4 timestamps
          // (the uploading pending message keeps its upload progress label).
          final Finder timestamps = find.byType(MessageTimestamp);
          expect(timestamps, findsNWidgets(4));

          final List<MessageTimestamp> widgets = tester
              .widgetList<MessageTimestamp>(timestamps)
              .toList();
          expect(widgets.where((w) => w.alignRight).length, 3);
          expect(widgets.where((w) => !w.alignRight).length, 1);

          // Full date/time tooltip is wired on every timestamp.
          for (final Element element in timestamps.evaluate()) {
            final Finder tooltipFinder = find.descendant(
              of: find.byElementPredicate((e) => e == element),
              matching: find.byType(Tooltip),
            );
            final Tooltip tooltip = tester.widget<Tooltip>(tooltipFinder);
            expect(tooltip.message, isNotEmpty);
            expect(tooltip.message, contains(' at '));
          }

          expect(tester.hasRunningAnimations, isFalse);
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets('timestamps are excluded from text selection', (
      WidgetTester tester,
    ) async {
      final DateTime sentAt = DateTime.now();
      SelectedContent? selected;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          home: Scaffold(
            body: SelectionArea(
              onSelectionChanged: (SelectedContent? content) =>
                  selected = content,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  const Text('Only selectable text'),
                  MessageTimestamp(timestamp: sentAt),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final Rect textRect = tester.getRect(find.text('Only selectable text'));
      final Rect tsRect = tester.getRect(find.byType(MessageTimestamp));
      final TestGesture gesture = await tester.startGesture(
        textRect.centerLeft,
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveTo(tsRect.bottomRight);
      await tester.pump();
      await gesture.up();
      await tester.pump();

      expect(selected?.plainText.trim(), 'Only selectable text');
    });
  });

  group('QueuedMessagesTray timestamps', () {
    testWidgets('shows timestamp with and without file count', (
      WidgetTester tester,
    ) async {
      final DateTime created = DateTime.now();
      late String expectedTime;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          builder: (BuildContext context, Widget? child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (BuildContext context) {
                expectedTime = formatMessageTimestamp(context, created);
                return QueuedMessagesTray(
                  queue: SessionQueue(
                    sessionId: 's1',
                    messages: <QueuedMessage>[
                      QueuedMessage(
                        id: 'q1',
                        text: 'Plain queued message',
                        createdAt: created,
                      ),
                      QueuedMessage(
                        id: 'q2',
                        text: 'Queued with file',
                        attachments: const <Attachment>[
                          Attachment(
                            id: 'a1',
                            name: 'notes.txt',
                            mimeType: 'text/plain',
                            size: 12,
                          ),
                        ],
                        createdAt: created,
                      ),
                    ],
                    canSteer: false,
                  ),
                  running: true,
                  enabled: true,
                  busy: const <String>{},
                  onSend: (_) {},
                  onEdit: (_) {},
                  onRemove: (_) {},
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(expectedTime), findsOneWidget);
      expect(find.text('1 file · $expectedTime'), findsOneWidget);
    });
  });

  group('WearChatPage timestamps', () {
    testWidgets('renders timestamps on Wear user and agent messages', (
      WidgetTester tester,
    ) async {
      final AppData data = AppData();
      addTearDown(data.dispose);
      final FakeDaemonClient fake = FakeDaemonClient(
        eventDelay: const Duration(milliseconds: 5),
      );
      data.registerClient('d1', fake);
      await data.connections.addEndpoint(
        id: 'd1',
        name: 'Test',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('d1', ConnectionStatus.connected);
      await data.projects.refresh('d1');
      await data.sessions.refresh('d1');
      final Project project = data.projects.projectsFor('d1').first;
      final Session session = data.sessions
          .sessionsFor(project.id, daemonId: 'd1')
          .first;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          home: WearChatPage(data: data, daemonId: 'd1', sessionId: session.id),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('wear-message-field')),
        'Ping from watch',
      );
      await tester.tap(find.byKey(const Key('wear-send')));
      await tester.pumpAndSettle();

      // Both the user message and agent reply carry timestamps.
      expect(find.byType(MessageTimestamp), findsAtLeastNWidgets(2));
    });
  });

  group('BuddyChatPane timestamps', () {
    testWidgets('renders timestamps on Buddy conversation messages', (
      WidgetTester tester,
    ) async {
      final AppData data = AppData();
      addTearDown(data.dispose);
      final FakeDaemonClient fake = FakeDaemonClient(
        eventDelay: const Duration(milliseconds: 5),
      );
      data.registerClient('d1', fake);
      await data.connections.addEndpoint(
        id: 'd1',
        name: 'Test',
        url: 'fake://test',
        token: '',
        persist: false,
      );
      data.connections.setStatus('d1', ConnectionStatus.connected);
      await data.buddies.refresh('d1');
      final Buddy buddy = data.buddies.buddiesFor('d1').first;

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: Scaffold(
              body: BuddyChatPane(daemonId: 'd1', buddyId: buddy.id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Seeded Buddy history has a user message and a Buddy reply.
      expect(find.byType(MessageTimestamp), findsNWidgets(2));
    });
  });
}
