import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/chat/chat_pane.dart';
import 'package:speeddial_app/src/ui/left/session_list.dart';
import 'package:speeddial_app/src/ui/left/session_status_glyph.dart';
import 'package:speeddial_app/src/ui/settings/daemon_settings_page.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

Widget _themed(Widget child, {bool dark = true}) => MaterialApp(
  theme: dark ? buildSpeedDialTheme() : buildSpeedDialLightTheme(),
  home: Scaffold(body: child),
);

void main() {
  testWidgets(
    'SessionStatusGlyph renders asleep, waking, and background states and respects reduced motion',
    (WidgetTester tester) async {
      // Asleep: completely still, no animation ticker.
      await tester.pumpWidget(
        _themed(
          const SessionStatusGlyph(
            status: SessionStatus.idle,
            color: Colors.grey,
            asleep: true,
          ),
        ),
      );
      expect(find.byKey(const ValueKey<String>('session-asleep')), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);

      // In background (live): animates simmering embers.
      await tester.pumpWidget(
        _themed(
          const SessionStatusGlyph(
            status: SessionStatus.idle,
            color: Colors.grey,
            inBackground: true,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.byKey(const ValueKey<String>('session-background')),
        findsOneWidget,
      );
      expect(tester.hasRunningAnimations, isTrue);

      // In background (dormant / daemon unreachable): holds still, no ticker.
      await tester.pumpWidget(
        _themed(
          const SessionStatusGlyph(
            status: SessionStatus.idle,
            color: Colors.grey,
            inBackground: true,
            dormant: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.hasRunningAnimations, isFalse);

      // In background under reduced motion: holds still, no ticker.
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: _themed(
            const SessionStatusGlyph(
              status: SessionStatus.idle,
              color: Colors.grey,
              inBackground: true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.hasRunningAnimations, isFalse);

      // Waking: shows pilot flame.
      await tester.pumpWidget(
        _themed(
          const SessionStatusGlyph(
            status: SessionStatus.idle,
            color: Colors.grey,
            waking: true,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey<String>('session-waking')), findsOneWidget);
    },
  );

  testWidgets(
    'SessionRow shows Asleep/In background chips and Sleep/Wake menu actions',
    (WidgetTester tester) async {
      final FakeDaemonClient client = FakeDaemonClient();
      final AppData data = AppData()..registerClient('d1', client);
      addTearDown(data.dispose);
      await data.projects.refresh('d1');
      await data.sessions.refresh('d1');

      client.setSessionRuntimeState(
        'sess-1',
        asleep: false,
        canSleep: true,
        backgroundTasks: const <String>['Watch test suite', 'Index repo'],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          home: AppScope(
            data: data,
            child: Scaffold(
              body: ListenableBuilder(
                listenable: data.sessions,
                builder: (BuildContext context, Widget? _) {
                  final Session session = data.sessions.byId('sess-1')!;
                  return SessionRow(
                    session: session,
                    selected: false,
                    daemonId: 'd1',
                    projectId: session.projectId,
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('in background · 2'), findsOneWidget);

      // Open menu -> Sleep -> confirms because background tasks are running.
      await tester.tap(find.byTooltip('Session actions'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const Key('session-action-sleep')), findsOneWidget);
      await tester.tap(find.byKey(const Key('session-action-sleep')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Sleep session?'), findsOneWidget);
      expect(find.textContaining('Watch test suite'), findsOneWidget);

      await tester.tap(find.byKey(const Key('session-sleep-confirm')));
      await tester.pumpAndSettle();

      expect(find.text('asleep'), findsOneWidget);

      // Open menu again -> Wake is now in Sleep's slot.
      await tester.tap(find.byTooltip('Session actions'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('session-action-wake')), findsOneWidget);
      await tester.tap(find.byKey(const Key('session-action-wake')));
      await tester.pumpAndSettle();

      expect(find.text('idle'), findsOneWidget);
      expect(data.sessions.byId('sess-1')!.asleep, isFalse);
    },
  );

  testWidgets(
    'ChatPane displays asleep banner with Wake button and background turn row',
    (WidgetTester tester) async {
      final FakeDaemonClient client = FakeDaemonClient();
      final AppData data = AppData()..registerClient('d1', client);
      addTearDown(data.dispose);
      await data.projects.refresh('d1');
      await data.sessions.refresh('d1');
      data.selection.selectSession(
        daemonId: 'd1',
        projectId: 'proj-demo',
        sessionId: 'sess-1',
      );
      client.setSessionRuntimeState('sess-1', asleep: true, canSleep: false);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          home: AppScope(data: data, child: const Scaffold(body: ChatPane())),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('asleep-session-banner')), findsOneWidget);
      expect(find.byKey(const Key('wake-session')), findsOneWidget);

      await tester.tap(find.byKey(const Key('wake-session')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('asleep-session-banner')), findsNothing);

      client.setSessionRuntimeState(
        'sess-1',
        asleep: false,
        canSleep: true,
        backgroundTasks: const <String>['Build release'],
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        data.sessions.byId('sess-1')!.backgroundTasks,
        <String>['Build release'],
      );
      expect(find.text('In background · Build release'), findsOneWidget);
    },
  );

  testWidgets('DaemonSettingsPage reads and updates autoSleepMinutes', (
    WidgetTester tester,
  ) async {
    final FakeDaemonClient client = FakeDaemonClient();
    final AppData data = AppData()..registerClient('daemon', client);
    addTearDown(data.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialLightTheme(),
        home: AppScope(
          data: data,
          child: const DaemonSettingsPage(
            daemonId: 'daemon',
            daemonName: 'Test daemon',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sleep idle sessions after'), findsOneWidget);
    expect(find.text('30 minutes'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('auto-sleep-option-60')));
    await tester.pumpAndSettle();
    expect((await client.daemonSettings()).autoSleepMinutes, 60);

    await tester.tap(find.byKey(const ValueKey<String>('auto-sleep-option-0')));
    await tester.pumpAndSettle();
    expect((await client.daemonSettings()).autoSleepMinutes, 0);
  });
}
