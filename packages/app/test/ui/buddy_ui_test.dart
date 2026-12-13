import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/buddy/buddy_status_glyph.dart';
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
}
