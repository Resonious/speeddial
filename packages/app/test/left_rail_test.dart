import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/state/settings_store.dart';
import 'package:speeddial_app/src/ui/shell.dart';
import 'package:speeddial_app/src/ui/left/left_rail.dart';
import 'package:speeddial_app/src/ui/left/session_list.dart';

/// Pumps the left rail at a phone-ish viewport with one fake daemon
/// registered as `'fake'` and visible as an endpoint tile.
Future<AppData> pumpRail(
  WidgetTester tester, {
  FakeDaemonClient? client,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final AppData app = AppData()
    ..registerClient(
      'fake',
      client ?? FakeDaemonClient(eventDelay: const Duration(milliseconds: 1)),
    );
  await app.connections.addEndpoint(
    id: 'fake',
    name: 'Fake daemon',
    url: 'fake://local',
    token: '',
  );
  addTearDown(app.dispose);

  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MaterialApp(
      theme: buildSpeedDialTheme(),
      home: Scaffold(
        body: AppScope(data: app, child: const LeftRail()),
      ),
    ),
  );
  await tester.pump();
  return app;
}

/// Taps the fake daemon tile and settles, mirroring what a user does to
/// populate the tree.
Future<AppData> selectFakeDaemon(WidgetTester tester, AppData app) async {
  await tester.tap(find.text('Fake daemon'));
  await tester.pumpAndSettle();
  return app;
}

/// Adds a second fake endpoint with the same seeded protocol IDs as the
/// first. Inbox rows must keep the daemon identity attached to each session.
Future<FakeDaemonClient> addOtherDaemon(AppData app, {bool load = true}) async {
  final FakeDaemonClient other = FakeDaemonClient(
    eventDelay: const Duration(milliseconds: 1),
  );
  app.registerClient('other', other);
  await app.connections.addEndpoint(
    id: 'other',
    name: 'Other daemon',
    url: 'fake://other',
    token: '',
  );
  if (load) {
    await app.projects.refresh('other');
    await app.sessions.refresh('other');
  }
  return other;
}

/// Holds [listProjects] open while [gate] is pending, so a test can look at
/// the rail mid-refresh.
class _GatedProjectsClient extends FakeDaemonClient {
  _GatedProjectsClient() : super(eventDelay: const Duration(milliseconds: 1));

  Completer<void>? gate;

  @override
  Future<List<Project>> listProjects() async {
    await gate?.future;
    return super.listProjects();
  }
}

Session testSession({
  required String id,
  required String title,
  required DateTime lastActivityAt,
}) => Session(
  id: id,
  projectId: 'project',
  providerId: 'omp',
  title: title,
  status: SessionStatus.idle,
  model: null,
  cwd: '/project',
  baseBranch: null,
  yolo: false,
  archived: false,
  createdAt: lastActivityAt.subtract(const Duration(days: 1)),
  lastActivityAt: lastActivityAt,
  updatedAt: lastActivityAt,
);

/// Answers inbox searches from the test: a gate holds the reply, and [hits]
/// names the sessions it returns with a message excerpt.
class _GatedSearchDaemon extends FakeDaemonClient {
  _GatedSearchDaemon() : super(eventDelay: const Duration(milliseconds: 1));

  final List<bool> archivedFlags = <bool>[];
  Map<String, String> hits = <String, String>{};
  Completer<void>? gate;
  Object? failure;

  @override
  Future<SessionSearchPage> searchSessions({
    required String query,
    String? projectId,
    bool includeArchived = false,
    int limit = 50,
    SessionSearchCursor? cursor,
  }) async {
    archivedFlags.add(includeArchived);
    final Completer<void>? wait = gate;
    if (wait != null) await wait.future;
    final Object? error = failure;
    if (error != null) throw error;
    final List<Session> sessions = await listSessions(
      includeArchived: includeArchived,
    );
    return SessionSearchPage(
      results: <SessionSearchResult>[
        for (final Session session in sessions)
          if (hits.containsKey(session.id))
            SessionSearchResult(
              session: session,
              projectName: null,
              excerpt: hits[session.id]!,
            ),
      ],
    );
  }
}

class _SearchCountingDaemon extends FakeDaemonClient {
  int listCalls = 0;
  int searchCalls = 0;

  @override
  Future<List<Session>> listSessions({
    String? projectId,
    bool includeArchived = false,
  }) {
    listCalls++;
    return super.listSessions(
      projectId: projectId,
      includeArchived: includeArchived,
    );
  }

  @override
  Future<SessionSearchPage> searchSessions({
    required String query,
    String? projectId,
    bool includeArchived = false,
    int limit = 50,
    SessionSearchCursor? cursor,
  }) {
    searchCalls++;
    return super.searchSessions(
      query: query,
      projectId: projectId,
      includeArchived: includeArchived,
      limit: limit,
      cursor: cursor,
    );
  }
}

void main() {
  testWidgets('mobile rail remembers taps and swipes after closing', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: AppScope(data: app, child: const SpeedDialShell()),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> openRail() async {
      await tester.tap(find.byTooltip('Open navigation menu'));
      await tester.pumpAndSettle();
    }

    Future<void> closeRail() async {
      tester.state<ScaffoldState>(find.byType(Scaffold)).closeDrawer();
      await tester.pumpAndSettle();
      expect(find.byType(LeftRail), findsNothing);
    }

    await openRail();
    expect(find.text('Daemons'), findsOneWidget);
    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();
    await closeRail();
    await openRail();
    expect(find.byKey(const Key('inbox-new-session')), findsOneWidget);
    expect(app.settings.leftRailTab, LeftRailTab.inbox);

    await tester.drag(find.byType(TabBarView), const Offset(300, 0));
    await tester.pumpAndSettle();
    expect(find.text('Daemons'), findsOneWidget);
    await closeRail();
    await openRail();
    expect(find.text('Daemons'), findsOneWidget);
    expect(app.settings.leftRailTab, LeftRailTab.sessions);
  });

  testWidgets('slow swipe to Inbox does not refresh stores mid-drag', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    int projectNotifications = 0;
    void countProjects() => projectNotifications++;
    app.projects.addListener(countProjects);
    addTearDown(() => app.projects.removeListener(countProjects));

    Future<void> slowSwipe(double dx) async {
      projectNotifications = 0;
      final TestGesture gesture = await tester.startGesture(
        tester.getCenter(find.byType(TabBarView)),
      );
      for (int i = 0; i < 60; i++) {
        await gesture.moveBy(Offset(dx, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      // Still held: the Inbox is on screen but must not have loaded yet.
      expect(find.byType(InboxSessionList), findsOneWidget);
      expect(projectNotifications, 0);
      await gesture.up();
      await tester.pumpAndSettle();
    }

    await slowSwipe(-4);
    expect(app.settings.leftRailTab, LeftRailTab.inbox);
    // Settled: the deferred load runs.
    expect(projectNotifications, greaterThan(0));

    // Swiping back and forth again reuses the kept-alive Inbox.
    await slowSwipe(4);
    expect(app.settings.leftRailTab, LeftRailTab.sessions);
    await slowSwipe(-4);
    await tester.pump(const Duration(seconds: 1));
    expect(projectNotifications, 0);
  });

  testWidgets('refreshing projects keeps the loaded tree mounted', (
    WidgetTester tester,
  ) async {
    final _GatedProjectsClient client = _GatedProjectsClient();
    final AppData app = await pumpRail(tester, client: client);
    await selectFakeDaemon(tester, app);
    app.selection.selectedProjectId = 'proj-demo';
    await tester.pumpAndSettle();
    final Finder tile = find.byType(ExpansionTile).first;
    final State<StatefulWidget> before = tester.state(tile);
    expect(tester.widget<ExpansionTile>(tile).controller!.isExpanded, isTrue);

    // The Inbox refreshes every daemon's projects when it first loads.
    final Completer<void> gate = client.gate = Completer<void>();
    final Future<void> refresh = app.projects.refresh('fake');
    await tester.pump();
    expect(app.projects.isLoading('fake'), isTrue);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    gate.complete();
    await refresh;
    await tester.pumpAndSettle();

    expect(identical(tester.state(tile), before), isTrue);
    expect(tester.widget<ExpansionTile>(tile).controller!.isExpanded, isTrue);
  });

  testWidgets('selected project mounts expanded without animating', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    app.selection.selectedProjectId = 'proj-demo';
    await tester.pumpAndSettle();
    // Remount the rail, as opening the phone drawer does.
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: AppScope(data: app, child: const LeftRail()),
        ),
      ),
    );
    final Finder tile = find.byType(ExpansionTile).first;
    expect(tester.widget<ExpansionTile>(tile).controller!.isExpanded, isTrue);
    await tester.pump();
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('rail restores the tab from client preferences', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      SettingsStore.leftRailTabStorageKey: 'inbox',
    });
    final AppData app = AppData();
    addTearDown(app.dispose);
    await app.settings.init();
    await tester.pumpWidget(
      MaterialApp(
        home: AppScope(
          data: app,
          child: const Scaffold(body: LeftRail()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('inbox-new-session')), findsOneWidget);
    expect(find.text('Daemons'), findsNothing);
  });

  testWidgets('search from Sessions selects the session and its project', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    final Finder search = find.byKey(const Key('search-sessions'));
    expect(search, findsOneWidget);
    expect(find.byKey(const Key('toggle-session-grouping')), findsNothing);
    await tester.tap(search);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('session-search-field')),
      'refactor',
    );
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('search-result-sess-2')));
    await tester.pumpAndSettle();
    expect(app.selection.selectedDaemonId, 'fake');
    expect(app.selection.selectedProjectId, 'proj-demo');
    expect(app.selection.selectedSessionId, 'sess-2');
  });

  testWidgets('session menu pins and unpins a session', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();
    final Finder row = find.byType(SessionRow).last;
    final String sessionId = tester.widget<SessionRow>(row).session.id;
    await tester.tap(
      find.descendant(of: row, matching: find.byTooltip('Session actions')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pin'));
    await tester.pumpAndSettle();
    expect(app.sessions.byId(sessionId)!.pinned, isTrue);
    expect(find.byTooltip('Pinned'), findsOneWidget);
    final Finder pinnedRow = find.byKey(ValueKey<String>('session-$sessionId'));
    await tester.tap(
      find.descendant(
        of: pinnedRow,
        matching: find.byTooltip('Session actions'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Unpin'));
    await tester.pumpAndSettle();
    expect(app.sessions.byId(sessionId)!.pinned, isFalse);
    expect(find.byTooltip('Pinned'), findsNothing);
  });

  testWidgets('empty state before any daemon is selected', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);

    expect(find.byKey(const Key('rail-tab-sessions')), findsOneWidget);
    expect(find.byKey(const Key('rail-tab-inbox')), findsOneWidget);
    expect(find.text('Daemons'), findsOneWidget);
    expect(find.text('Fake daemon'), findsOneWidget);
    expect(find.byTooltip('Add daemon'), findsOneWidget);
    expect(find.text('Add a daemon to begin'), findsOneWidget);
    expect(find.text('Projects'), findsNothing);
    expect(find.text('Demo Project'), findsNothing);
    expect(app.selection.selectedDaemonId, isNull);
  });
  testWidgets('daemon actions rename Settings to MCP servers', (
    WidgetTester tester,
  ) async {
    await pumpRail(tester);
    await tester.tap(find.byKey(const Key('endpoint-actions-fake')));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsNothing);
    expect(find.text('MCP servers'), findsOneWidget);
    expect(find.text('Harnesses'), findsOneWidget);
    expect(find.text('Environment'), findsOneWidget);
    expect(find.text('Notifications'), findsOneWidget);
    await tester.tap(find.byKey(const Key('endpoint-action-mcp-servers')));
    await tester.pumpAndSettle();

    expect(find.text('Fake daemon MCP servers'), findsOneWidget);
    expect(find.text('MCP servers'), findsOneWidget);
    expect(find.byKey(const Key('mcp-add-server')), findsOneWidget);
  });

  testWidgets('daemon actions open Harnesses and Environment pages', (
    WidgetTester tester,
  ) async {
    await pumpRail(tester);
    await tester.tap(find.byKey(const Key('endpoint-actions-fake')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('endpoint-action-harnesses')));
    await tester.pumpAndSettle();
    expect(find.text('Fake daemon Harnesses'), findsOneWidget);
    expect(find.byKey(const Key('harness-codex')), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('endpoint-actions-fake')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('endpoint-action-environment')));
    await tester.pumpAndSettle();
    expect(find.text('Fake daemon Environment'), findsOneWidget);
    expect(find.byKey(const Key('environment-add-variable')), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('endpoint-actions-fake')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('endpoint-action-archive')));
    await tester.pumpAndSettle();
    expect(find.text('Fake daemon Archive'), findsOneWidget);
    expect(find.text('The archive is empty.'), findsOneWidget);
  });

  testWidgets('selecting the fake daemon loads and lists the seeded project', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);

    await selectFakeDaemon(tester, app);

    expect(app.selection.selectedDaemonId, 'fake');
    expect(find.text('Projects'), findsOneWidget);
    expect(find.text('Demo Project'), findsOneWidget);
    expect(find.text('/demo'), findsOneWidget);
    expect(app.projects.projectsFor('fake'), hasLength(1));
  });

  testWidgets(
    'expanding the project shows the seeded sessions with status chips',
    (WidgetTester tester) async {
      final AppData app = await pumpRail(tester);
      await selectFakeDaemon(tester, app);

      await tester.tap(find.text('Demo Project'));
      await tester.pumpAndSettle();

      expect(find.text('Build the feature'), findsOneWidget);
      expect(find.text('Plan the refactor'), findsOneWidget);
      // Status chips for the two idle sessions.
      expect(find.text('idle'), findsNWidgets(2));
      // Provider badges remain, without build/plan labels.
      expect(find.text('omp'), findsNWidgets(2));
      expect(find.text('build'), findsNothing);
      expect(find.text('plan'), findsNothing);
      // Expanding selects the project.
      final Project demo = app.projects.projectsFor('fake').single;
      expect(demo.name, 'Demo Project');
      expect(app.selection.selectedProjectId, demo.id);
    },
  );

  testWidgets('Sessions keeps the project tree and Inbox lists all daemons', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await addOtherDaemon(app);
    final Project otherProject = await app.projects.add(
      'other',
      '/other',
      name: 'Other Project',
    );
    final Session newest = await app.sessions.create(
      'other',
      projectId: otherProject.id,
      providerId: 'omp',
      title: 'Newest other session',
    );
    await tester.pumpAndSettle();

    expect(find.text('Projects'), findsOneWidget);
    expect(find.text('Demo Project'), findsOneWidget);
    expect(find.text('Newest other session'), findsNothing);
    expect(find.byKey(const Key('toggle-session-grouping')), findsNothing);

    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();

    expect(find.byType(ExpansionTile), findsNothing);
    expect(find.text('Newest other session'), findsOneWidget);
    expect(find.text('Build the feature'), findsNWidgets(2));
    expect(find.text('Plan the refactor'), findsNWidgets(2));
    expect(find.text('Other Project'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Newest other session')).dy,
      lessThan(tester.getTopLeft(find.text('Build the feature').first).dy),
    );

    await tester.ensureVisible(find.text('Newest other session'));
    await tester.tap(find.text('Newest other session'));
    await tester.pump();
    expect(app.selection.selectedDaemonId, 'other');
    expect(app.selection.selectedProjectId, otherProject.id);
    expect(app.selection.selectedSessionId, newest.id);

    await tester.tap(find.byKey(const Key('rail-tab-sessions')));
    await tester.pumpAndSettle();
    expect(find.text('Daemons'), findsOneWidget);
    expect(find.text('Other daemon'), findsOneWidget);
    expect(find.text('Other Project'), findsOneWidget);
  });

  testWidgets('disabling a daemon hides its sessions until re-enabled', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await addOtherDaemon(app);
    final Project otherProject = await app.projects.add(
      'other',
      '/other',
      name: 'Other Project',
    );
    await app.sessions.create(
      'other',
      projectId: otherProject.id,
      providerId: 'omp',
      title: 'Only on other',
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('endpoint-actions-other')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('endpoint-action-toggle-disabled')));
    await tester.pumpAndSettle();
    expect(app.connections.isDisabled('other'), isTrue);
    expect(find.byKey(const Key('endpoint-disabled-other')), findsOneWidget);
    expect(find.textContaining('Disabled'), findsOneWidget);
    // The selection stayed on the still-enabled daemon.
    expect(app.selection.selectedDaemonId, 'fake');

    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();
    expect(find.text('Only on other'), findsNothing);
    expect(find.text('Build the feature'), findsOneWidget);

    await tester.tap(find.byKey(const Key('rail-tab-sessions')));
    await tester.pumpAndSettle();
    // A disabled tile only offers enable/edit/remove.
    await tester.tap(find.byKey(const Key('endpoint-actions-other')));
    await tester.pumpAndSettle();
    expect(find.text('MCP servers'), findsNothing);
    expect(find.text('Enable'), findsOneWidget);
    await tester.tap(find.byKey(const Key('endpoint-action-toggle-disabled')));
    await tester.pumpAndSettle();
    expect(app.connections.isDisabled('other'), isFalse);
    expect(app.selection.selectedDaemonId, 'other');

    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();
    expect(find.text('Only on other'), findsOneWidget);
  });

  testWidgets('disabling the selected daemon moves to another one', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await addOtherDaemon(app);
    await selectFakeDaemon(tester, app);

    await tester.tap(find.byKey(const Key('endpoint-actions-fake')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Disable'));
    await tester.pumpAndSettle();
    expect(app.selection.selectedDaemonId, 'other');

    await tester.tap(find.text('Fake daemon'));
    await tester.pumpAndSettle();
    expect(find.text('This daemon is disabled'), findsOneWidget);
    expect(find.text('Demo Project'), findsNothing);
    await tester.tap(find.byKey(const Key('enable-daemon')));
    await tester.pumpAndSettle();
    expect(app.connections.isDisabled('fake'), isFalse);
    expect(find.text('Demo Project'), findsOneWidget);
  });

  testWidgets(
    'Inbox filters summaries across daemons and follows title updates',
    (WidgetTester tester) async {
      final _SearchCountingDaemon client = _SearchCountingDaemon();
      final AppData app = await pumpRail(tester, client: client);
      final FakeDaemonClient other = await addOtherDaemon(app);
      await tester.tap(find.byKey(const Key('rail-tab-inbox')));
      await tester.pumpAndSettle();
      final Finder search = find.byKey(const Key('inbox-search-field'));
      final int initialListCalls = client.listCalls;

      await tester.enterText(search, '  BUILD  ');
      await tester.pumpAndSettle();
      expect(find.text('Build the feature'), findsNWidgets(2));
      expect(find.text('Plan the refactor'), findsNothing);

      await other.renameSession('sess-2', 'Build another feature');
      await tester.pumpAndSettle();
      expect(find.text('Build another feature'), findsOneWidget);
      await tester.tap(find.text('Build another feature'));
      await tester.pumpAndSettle();
      expect(app.selection.selectedDaemonId, 'other');
      expect(app.selection.selectedSessionId, 'sess-2');

      await tester.enterText(search, 'Demo Project');
      await tester.pumpAndSettle();
      expect(find.text('No matching sessions'), findsOneWidget);
      expect(find.byType(SessionRow), findsNothing);

      await tester.tap(find.byTooltip('Clear search'));
      await tester.pumpAndSettle();
      expect(find.text('Build the feature'), findsNWidgets(2));
      expect(find.text('Plan the refactor'), findsOneWidget);
      expect(find.text('Build another feature'), findsOneWidget);
      expect(tester.widget<TextField>(search).controller!.text, isEmpty);
      final int searchCalls = client.searchCalls;
      expect(searchCalls, greaterThan(0));

      await tester.enterText(search, '   ');
      await tester.pumpAndSettle();
      expect(find.byType(SessionRow), findsNWidgets(4));
      expect(client.listCalls, initialListCalls);
      expect(client.searchCalls, searchCalls);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Inbox loads sessions from a daemon never selected', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    final FakeDaemonClient other = await addOtherDaemon(app, load: false);
    final Project project = (await other.listProjects()).single;
    await other.createSession(
      projectId: project.id,
      providerId: 'omp',
      title: 'Session from unopened daemon',
    );

    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();

    expect(find.text('Session from unopened daemon'), findsOneWidget);
    expect(app.projects.projectsFor('other'), contains(project));
    expect(
      app.sessions.recentSessions(daemonIds: <String>{'other'}),
      isNotEmpty,
    );
  });

  testWidgets('Inbox loads a daemon after its connection becomes ready', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    final FakeDaemonClient other = await addOtherDaemon(app, load: false);
    final Project project = (await other.listProjects()).single;
    await other.createSession(
      projectId: project.id,
      providerId: 'omp',
      title: 'Session after connection',
    );
    app.connections.setStatus('other', ConnectionStatus.connecting);

    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();
    expect(find.text('Session after connection'), findsNothing);

    app.connections.setStatus('other', ConnectionStatus.connected);
    await tester.pumpAndSettle();
    expect(find.text('Session after connection'), findsOneWidget);
  });

  testWidgets('both rail tabs fit the desktop rail width', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    tester.view.physicalSize = const Size(280, 900);
    await tester.pump();
    await selectFakeDaemon(tester, app);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Build the feature'), findsOneWidget);
  });

  testWidgets('Inbox selects the correct daemon when session IDs overlap', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await addOtherDaemon(app);

    final Project firstProject = app.projects.projectsFor('fake').single;
    final Session fromFirst = await app.sessions.create(
      'fake',
      projectId: firstProject.id,
      providerId: 'omp',
      title: 'From first daemon',
    );
    final Session fromOther = await app.sessions.create(
      'other',
      projectId: app.projects.projectsFor('other').single.id,
      providerId: 'omp',
      title: 'From other daemon',
    );
    expect(fromFirst.id, fromOther.id);
    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();

    expect(find.text('From first daemon'), findsOneWidget);
    expect(find.text('From other daemon'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('From other daemon')).dy,
      lessThan(tester.getTopLeft(find.text('From first daemon')).dy),
    );

    await tester.ensureVisible(find.text('From other daemon'));
    await tester.tap(find.text('From other daemon'));
    await tester.pump();
    expect(app.selection.selectedDaemonId, 'other');
    expect(app.selection.selectedSessionId, fromOther.id);

    await tester.ensureVisible(find.text('From first daemon'));
    await tester.tap(find.text('From first daemon'));
    await tester.pump();
    expect(app.selection.selectedDaemonId, 'fake');
    expect(app.selection.selectedProjectId, firstProject.id);
    expect(app.selection.selectedSessionId, fromFirst.id);
  });

  testWidgets('Inbox new session chooses its daemon and project', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    tester.view.physicalSize = const Size(390, 844);
    await tester.pump();
    await selectFakeDaemon(tester, app);
    await addOtherDaemon(app);
    final Project target = await app.projects.add(
      'other',
      '/target',
      name: 'Target Project',
    );
    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('inbox-new-session')));
    await tester.pumpAndSettle();
    final Rect dialog = tester.getRect(find.byType(AlertDialog));
    expect(dialog.left, greaterThanOrEqualTo(0));
    expect(dialog.right, lessThanOrEqualTo(390));
    expect(find.byKey(const Key('inbox-new-session-daemon')), findsOneWidget);
    expect(find.byKey(const Key('inbox-new-session-project')), findsOneWidget);

    await tester.tap(find.byKey(const Key('inbox-new-session-daemon')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Other daemon').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('inbox-new-session-project')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Target Project').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('inbox-new-session-continue')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('new-session-submit')), findsOneWidget);
    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();

    final List<Session> targetSessions = app.sessions.sessionsFor(target.id);
    expect(targetSessions, hasLength(1));
    final Session created = targetSessions.single;
    expect(created.title, 'New session');
    expect(app.selection.selectedDaemonId, 'other');
    expect(app.selection.selectedProjectId, target.id);
    expect(app.selection.selectedSessionId, created.id);
  });

  testWidgets('unacknowledged completed session shows Done until selected', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();

    app.selection.selectedSessionId = 'sess-1';
    final FakeDaemonClient fake = app.clientFor('fake') as FakeDaemonClient;
    await fake.sendMessage('sess-2', 'finish in the background');
    for (int i = 0; i < 100 && !app.sessions.isDone('fake', 'sess-2'); i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }

    expect(app.sessions.isDone('fake', 'sess-2'), isTrue);
    expect(find.text('done'), findsOneWidget);
    expect(find.text('idle'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Plan the refactor')).dy,
      lessThan(tester.getTopLeft(find.text('Build the feature')).dy),
    );

    await tester.tap(find.text('Plan the refactor'));
    await tester.pump();
    expect(app.sessions.isDone('fake', 'sess-2'), isFalse);
    expect(find.text('done'), findsNothing);
    expect(find.text('idle'), findsNWidgets(2));
  });

  testWidgets('a working session burns a flame, a waiting one pings', (
    WidgetTester tester,
  ) async {
    final AppData app = AppData();
    addTearDown(app.dispose);
    Session withStatus(SessionStatus status) {
      final Session base = testSession(
        id: 'session-${status.name}',
        title: status.name,
        lastActivityAt: DateTime(2026, 8, 21, 9, 7),
      );
      return Session(
        id: base.id,
        projectId: base.projectId,
        providerId: base.providerId,
        title: base.title,
        status: status,
        model: base.model,
        cwd: base.cwd,
        baseBranch: base.baseBranch,
        yolo: base.yolo,
        archived: base.archived,
        createdAt: base.createdAt,
        lastActivityAt: base.lastActivityAt,
        updatedAt: base.updatedAt,
      );
    }

    Future<void> pumpRow(SessionStatus status) => tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: AppScope(
            data: app,
            child: SessionRow(
              session: withStatus(status),
              selected: false,
              daemonId: 'fake',
              projectId: 'project',
            ),
          ),
        ),
      ),
    );

    await pumpRow(SessionStatus.running);
    expect(find.byKey(const ValueKey<String>('session-flame')), findsOneWidget);
    expect(find.byTooltip('running'), findsOneWidget);

    await pumpRow(SessionStatus.waitingPermission);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey<String>('session-ping')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('session-flame')), findsNothing);

    // Back at rest the glyph settles to a plain dot; nothing keeps ticking.
    await pumpRow(SessionStatus.idle);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('session-ping')), findsNothing);
    expect(find.byKey(const ValueKey<String>('session-flame')), findsNothing);
  });

  testWidgets('a daemon out of reach leaves its running sessions grey and '
      'still', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final AppData app = AppData()..registerClient('fake', FakeDaemonClient());
    addTearDown(app.dispose);
    await app.connections.addEndpoint(
      id: 'fake',
      name: 'Fake daemon',
      url: 'fake://local',
      token: '',
    );
    app.connections.setStatus('fake', ConnectionStatus.reconnecting);
    final Session base = testSession(
      id: 'stale',
      title: 'Last heard running',
      lastActivityAt: DateTime(2026, 8, 21, 9, 7),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: AppScope(
            data: app,
            child: SessionRow(
              session: Session(
                id: base.id,
                projectId: base.projectId,
                providerId: base.providerId,
                title: base.title,
                status: SessionStatus.running,
                model: base.model,
                cwd: base.cwd,
                baseBranch: base.baseBranch,
                yolo: base.yolo,
                archived: base.archived,
                createdAt: base.createdAt,
                lastActivityAt: base.lastActivityAt,
                updatedAt: base.updatedAt,
              ),
              selected: false,
              daemonId: 'fake',
              projectId: 'project',
            ),
          ),
        ),
      ),
    );

    // Still a flame, but nothing flickers: the status may be long stale.
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('session-flame')), findsOneWidget);
    expect(
      find.byTooltip('running (last known)\nReconnecting to the daemon…'),
      findsOneWidget,
    );

    // Back in reach, it burns again.
    app.connections.setStatus('fake', ConnectionStatus.connected);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.hasRunningAnimations, isTrue);
    expect(find.byTooltip('running'), findsOneWidget);
  });

  testWidgets('idle session tooltip includes last activity timestamp', (
    WidgetTester tester,
  ) async {
    final AppData app = AppData();
    addTearDown(app.dispose);
    final Session session = testSession(
      id: 'idle-session',
      title: 'Idle session',
      lastActivityAt: DateTime(2026, 8, 21, 9, 7),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: AppScope(
            data: app,
            child: SessionRow(
              session: session,
              selected: false,
              daemonId: 'fake',
              projectId: 'project',
            ),
          ),
        ),
      ),
    );

    expect(
      find.byTooltip('idle\nLast activity: Friday, August 21, 2026 at 9:07 AM'),
      findsOneWidget,
    );
  });

  testWidgets('session list separates today from previous days', (
    WidgetTester tester,
  ) async {
    final AppData app = AppData();
    addTearDown(app.dispose);
    final DateTime now = DateTime(2026, 8, 21, 12);
    final List<Session> sessions = <Session>[
      Session.fromJson(
        testSession(
          id: 'pinned',
          title: 'Old pinned session',
          lastActivityAt: DateTime(2020),
        ).toJson()..['pinned'] = true,
      ),
      testSession(
        id: 'today',
        title: 'Today session',
        lastActivityAt: DateTime(2026, 8, 21, 9),
      ),
      testSession(
        id: 'older',
        title: 'Older session',
        lastActivityAt: DateTime(2026, 8, 20, 23, 59),
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: AppScope(
            data: app,
            child: SessionList(
              sessions: sessions,
              daemonId: 'fake',
              projectId: 'project',
              now: now,
            ),
          ),
        ),
      ),
    );

    expect(find.byTooltip('Pinned'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Old pinned session')).dy,
      lessThan(tester.getTopLeft(find.text('Today session')).dy),
    );
    expect(find.text('Previous days'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Today session')).dy,
      lessThan(tester.getTopLeft(find.text('Previous days')).dy),
    );
    expect(
      tester.getTopLeft(find.text('Previous days')).dy,
      lessThan(tester.getTopLeft(find.text('Older session')).dy),
    );
  });

  testWidgets('session rows show git badges from the daemon summaries', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);

    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();

    // Seeded fake: sess-1 is dirty and two commits ahead of main; sess-2
    // shares the dirty project checkout and has no base branch.
    expect(find.text('changes'), findsNWidgets(2));
    expect(find.text('↑2'), findsOneWidget);
    expect(find.text('merged'), findsNothing);

    // New scripted state lands on the next refresh: sess-1 merged, sess-2
    // reports all-unknown and renders no badges.
    final FakeDaemonClient fake = app.clientFor('fake') as FakeDaemonClient;
    fake.sessionGitSummaries['sess-1'] = const SessionGitSummary(
      sessionId: 'sess-1',
      dirty: false,
      aheadOfBase: 0,
      behindBase: 0,
      mergedIntoBase: true,
    );
    fake.sessionGitSummaries.remove('sess-2');
    await app.git.refreshSessionSummaries('fake', 'proj-demo');
    await tester.pumpAndSettle();
    expect(find.text('changes'), findsNothing);
    expect(find.text('↑2'), findsNothing);
    expect(find.text('merged'), findsOneWidget);

    // The daemon's watcher reports the base moving on: the notification
    // alone — no manual refresh, no turn having ended — must update the
    // rail. sess-1 is now 3 commits behind main.
    fake.sessionGitSummaries['sess-1'] = const SessionGitSummary(
      sessionId: 'sess-1',
      dirty: false,
      aheadOfBase: 0,
      behindBase: 3,
      mergedIntoBase: false,
    );
    fake.gitChangedController.add('proj-demo');
    await tester.pumpAndSettle();

    expect(find.text('merged'), findsNothing);
    expect(find.text('↓3'), findsOneWidget);
  });

  testWidgets('session rows show pull request status as it changes', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();
    expect(find.text('#42 in review'), findsOneWidget);

    final FakeDaemonClient fake = app.clientFor('fake') as FakeDaemonClient;
    fake.sessionGitSummaries['sess-1'] = const SessionGitSummary(
      sessionId: 'sess-1',
      dirty: false,
      aheadOfBase: 0,
      behindBase: 0,
      mergedIntoBase: true,
      pullRequest: SessionPullRequest(
        number: 42,
        url: 'https://github.com/example/speeddial/pull/42',
        state: PullRequestState.merged,
        checks: PullRequestChecks.passing,
        review: PullRequestReview.approved,
      ),
    );
    fake.gitChangedController.add('proj-demo');
    await tester.pumpAndSettle();
    expect(find.text('#42 in review'), findsNothing);
    expect(find.text('#42 merged'), findsOneWidget);
    // The pull request already says merged; no second pill repeats it.
    expect(find.text('merged'), findsNothing);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('a pull request status change holds still under reduced motion', (
    WidgetTester tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();

    final FakeDaemonClient fake = app.clientFor('fake') as FakeDaemonClient;
    fake.sessionGitSummaries['sess-1'] = const SessionGitSummary(
      sessionId: 'sess-1',
      dirty: false,
      aheadOfBase: 0,
      behindBase: 0,
      mergedIntoBase: false,
      pullRequest: SessionPullRequest(
        number: 42,
        url: 'https://github.com/example/speeddial/pull/42',
        state: PullRequestState.open,
        checks: PullRequestChecks.failing,
        review: null,
      ),
    );
    await app.git.refreshSessionSummaries('fake', 'proj-demo');
    await tester.pump();

    expect(find.text('#42 failing'), findsOneWidget);
    expect(find.text('#42 in review'), findsNothing);
    final Finder pill = find.text('#42 failing');
    expect(
      find.ancestor(of: pill, matching: find.byType(AnimatedSwitcher)),
      findsNothing,
    );
    expect(
      find.ancestor(of: pill, matching: find.byType(AnimatedSize)),
      findsNothing,
    );
  });

  testWidgets('Inbox rows show git badges without opening the Sessions tab', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();

    // Seeded fake: sess-1 and sess-2 are dirty, sess-1 is two commits ahead.
    expect(find.text('changes'), findsNWidgets(2));
    expect(find.text('↑2'), findsOneWidget);

    // Live updates must flow too, with no project ever expanded.
    final FakeDaemonClient fake = app.clientFor('fake') as FakeDaemonClient;
    fake.sessionGitSummaries['sess-1'] = const SessionGitSummary(
      sessionId: 'sess-1',
      dirty: false,
      aheadOfBase: 0,
      behindBase: 3,
      mergedIntoBase: false,
    );
    fake.gitChangedController.add('proj-demo');
    await tester.pumpAndSettle();
    expect(find.text('↑2'), findsNothing);
    expect(find.text('↓3'), findsOneWidget);
  });

  testWidgets('Inbox fetches git badges for a project added after loading', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();

    final Project added = await app.projects.add('fake', '/tmp/added');
    final FakeDaemonClient fake = app.clientFor('fake') as FakeDaemonClient;
    final Session session = await fake.createSession(
      projectId: added.id,
      providerId: 'claude',
    );
    fake.sessionGitSummaries[session.id] = SessionGitSummary(
      sessionId: session.id,
      dirty: false,
      aheadOfBase: 7,
      behindBase: 0,
      mergedIntoBase: false,
    );
    await app.projects.refresh('fake');
    await tester.pumpAndSettle();

    expect(
      app.git.sessionSummaryFor(session.id, daemonId: 'fake')?.aheadOfBase,
      7,
    );
  });

  testWidgets('a failed endpoint offers Retry now in its actions menu', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);

    // A healthy endpoint has no retry entry.
    app.connections.setStatus('fake', ConnectionStatus.connected);
    await tester.pump();
    await tester.tap(find.byKey(const Key('endpoint-actions-fake')));
    await tester.pumpAndSettle();
    expect(find.text('Retry now'), findsNothing);
    expect(find.text('Edit'), findsOneWidget);
    expect(find.text('Remove'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10)); // dismiss the menu
    await tester.pumpAndSettle();

    // A failed one does, and tapping it triggers AppData.reconnect (a no-op
    // for this registered fake, but the wiring must not throw).
    app.connections.setStatus('fake', ConnectionStatus.failed);
    await tester.pump();
    await tester.tap(find.byKey(const Key('endpoint-actions-fake')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('endpoint-action-retry')), findsOneWidget);
    await tester.tap(find.text('Retry now'));
    await tester.pumpAndSettle();
    expect(find.text('Retry now'), findsNothing); // menu closed
  });

  testWidgets(
    '+ Project adds a project row; a project without sessions says so',
    (WidgetTester tester) async {
      final AppData app = await pumpRail(tester);
      await selectFakeDaemon(tester, app);

      await tester.tap(find.byKey(const Key('add-project')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('add-project-path')),
        '/tmp/x',
      );
      await tester.tap(find.byKey(const Key('add-project-submit')));
      await tester.pumpAndSettle();

      expect(find.text('Demo Project'), findsOneWidget);
      expect(find.text('x'), findsOneWidget);
      expect(find.text('/tmp/x'), findsOneWidget);
      expect(app.projects.projectsFor('fake'), hasLength(2));

      // Empty project expands to a "No sessions" hint.
      await tester.tap(find.text('x'));
      await tester.pumpAndSettle();
      expect(find.text('No sessions'), findsOneWidget);
    },
  );

  testWidgets('new-session sheet creates a worktree session with no prompt, '
      'model or mode fields', (WidgetTester tester) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();

    // Open the sheet from the project's new-session button.
    await tester.tap(
      find.byKey(const ValueKey<String>('new-session-proj-demo')),
    );
    await tester.pumpAndSettle();

    expect(find.text('New session'), findsOneWidget);
    // Provider dropdown defaults to the daemon's first available provider.
    expect(find.text('OMP Agent'), findsOneWidget);
    // The reduced form: provider + yolo + worktree/default-branch. The
    // model picker is Ante-only — omp's models live in the composer (its
    // ACP config options), so there is no double switch control here.
    expect(find.byKey(const Key('new-session-prompt')), findsNothing);
    expect(find.byKey(const Key('new-session-model')), findsNothing);
    expect(find.byKey(const Key('new-session-mode')), findsNothing);
    expect(find.byKey(const Key('new-session-worktree')), findsOneWidget);
    expect(find.byKey(const Key('new-session-base-branch')), findsOneWidget);
    expect(find.text('main'), findsOneWidget);

    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();

    // Sheet closed; the daemon's default title appears in the rail.
    expect(find.byKey(const Key('new-session-submit')), findsNothing);
    expect(find.text('New session'), findsOneWidget);

    final Project demo = app.projects.projectsFor('fake').single;
    final List<Session> sessions = app.sessions.sessionsFor(demo.id);
    expect(sessions, hasLength(3));
    final Session created = sessions.lastWhere(
      (Session s) => s.id != 'sess-1' && s.id != 'sess-2',
    );
    expect(created.title, 'New session');
    expect(
      created.model,
      'omp-default',
      reason: 'no model picked up front; the agent default applies',
    );
    expect(
      created.cwd,
      contains('.speeddial-worktrees'),
      reason: 'a base branch routes the session into a worktree',
    );
    expect(created.projectId, demo.id);
    expect(app.selection.selectedSessionId, created.id);
    expect(app.selection.selectedProjectId, demo.id);

    // No turn was started: the created session has no events.
    app.chat.watchSession('fake', created.id);
    await tester.pump();
    await tester.pump();
    expect(app.chat.eventsFor(created.id), isEmpty);
  });

  testWidgets('unchecking the worktree box hides the base branch and keeps '
      'the project cwd', (WidgetTester tester) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('new-session-proj-demo')),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('new-session-worktree')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new-session-base-branch')), findsNothing);

    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();

    final Project demo = app.projects.projectsFor('fake').single;
    final Session created = app.sessions
        .sessionsFor(demo.id)
        .lastWhere((Session s) => s.id != 'sess-1' && s.id != 'sess-2');
    expect(created.baseBranch, isNull);
    expect(created.cwd, demo.path);
  });

  testWidgets('base branch selector filters the branch list by text', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('new-session-proj-demo')),
    );
    await tester.pumpAndSettle();

    // Typing filters the entries; non-matching branches leave the menu.
    await tester.tap(find.byKey(const Key('new-session-base-branch')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('branch-picker-query')),
      'feat',
    );
    await tester.pumpAndSettle();
    expect(find.text('feature/x'), findsOneWidget);
    expect(
      find.descendant(of: find.byType(Dialog), matching: find.text('main')),
      findsNothing,
    );

    await tester.tap(find.text('feature/x'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();

    final Project demo = app.projects.projectsFor('fake').single;
    final Session created = app.sessions
        .sessionsFor(demo.id)
        .lastWhere((Session s) => s.id != 'sess-1' && s.id != 'sess-2');
    expect(created.baseBranch, 'feature/x');
    expect(created.cwd, contains('.speeddial-worktrees'));
  });

  testWidgets('deleting the selected session clears the selection', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();

    // Select the first session row.
    await tester.tap(find.text('Build the feature'));
    await tester.pumpAndSettle();
    expect(app.selection.selectedSessionId, 'sess-1');

    // Delete it via the row menu and confirm.
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Build the feature'),
        matching: find.byIcon(Icons.more_vert),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('session-delete-confirm')));
    await tester.pumpAndSettle();

    // The chat pane must unpin from the dead session; the project stays.
    expect(app.selection.selectedSessionId, isNull);
    expect(app.selection.selectedProjectId, 'proj-demo');
    expect(find.text('Build the feature'), findsNothing);
    expect(find.text('Plan the refactor'), findsOneWidget);
  });

  testWidgets('archiving a session removes it from the default list', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Build the feature'),
        matching: find.byIcon(Icons.more_vert),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Archive'));
    await tester.pumpAndSettle();

    expect(find.text('Build the feature'), findsNothing);
    expect(find.text('Plan the refactor'), findsOneWidget);

    final Project demo = app.projects.projectsFor('fake').single;
    expect(app.sessions.sessionsFor(demo.id), hasLength(1));
    expect(app.sessions.sessionsFor(demo.id).single.title, 'Plan the refactor');
  });

  testWidgets('renaming via the session menu updates the row', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Build the feature'),
        matching: find.byIcon(Icons.more_vert),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();

    // The dialog opens prefilled with the current title.
    final TextField field = tester.widget<TextField>(
      find.byKey(const Key('session-rename-field')),
    );
    expect(field.controller!.text, 'Build the feature');

    await tester.enterText(
      find.byKey(const Key('session-rename-field')),
      'Ship it',
    );
    await tester.tap(find.byKey(const Key('session-rename-submit')));
    await tester.pumpAndSettle();

    expect(find.text('Ship it'), findsOneWidget);
    expect(find.text('Build the feature'), findsNothing);
    expect(app.sessions.byId('sess-1')!.title, 'Ship it');
  });

  testWidgets('a renamed session backspaces and retypes its title', (
    WidgetTester tester,
  ) async {
    final FakeDaemonClient client = FakeDaemonClient(
      eventDelay: const Duration(milliseconds: 1),
    );
    final AppData app = await pumpRail(tester, client: client);
    await selectFakeDaemon(tester, app);
    await tester.tap(find.text('Demo Project'));
    await tester.pumpAndSettle();

    final Finder row = find.byKey(const ValueKey<String>('session-sess-1'));
    String shown() => tester
        .widget<Text>(
          find.descendant(of: row, matching: find.byType(Text)).first,
        )
        .data!;
    expect(shown(), 'Build the feature');

    await client.renameSession('sess-1', 'Build the oven');
    final List<String> frames = <String>[];
    for (int i = 0; i < 200 && shown() != 'Build the oven'; i++) {
      await tester.pump(const Duration(milliseconds: 8));
      frames.add(shown());
    }

    // It erases only what differs, then types the rest, never jumping.
    expect(frames, contains('Build the '));
    expect(frames, isNot(contains('Build')));
    for (final String frame in frames) {
      expect(
        'Build the feature'.startsWith(frame) ||
            'Build the oven'.startsWith(frame),
        isTrue,
        reason: frame,
      );
    }
    expect(frames.last, 'Build the oven');
    await tester.pumpAndSettle();
  });

  testWidgets('add daemon dialog still adds an endpoint to the rail', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);

    await tester.tap(find.byTooltip('Add daemon'));
    await tester.pumpAndSettle();
    expect(find.text('Add daemon'), findsOneWidget); // Dialog title.

    await tester.enterText(find.byKey(const Key('add-daemon-name')), 'Local');
    await tester.enterText(
      find.byKey(const Key('add-daemon-url')),
      'localhost:7331',
    );
    await tester.enterText(find.byKey(const Key('add-daemon-token')), 'secret');
    await tester.tap(find.byKey(const Key('add-daemon-submit')));
    await tester.pumpAndSettle();

    expect(find.text('Add daemon'), findsNothing);
    expect(find.text('Local'), findsOneWidget);
    expect(app.connections.endpoints, hasLength(2));
    // The endpoint is wired to a WsDaemonClient whose attempt to reach the
    // dead normalized URL cannot complete under the widget-test binding
    // (mocked HttpClient swallows the handshake — see shell_test); it is
    // never `connected`, only failed/hanging in the real app.
    expect(
      app.connections.statusOf(
        app.connections.endpoints
            .lastWhere((DaemonEndpoint e) => e.id != 'fake')
            .id,
      ),
      isNot(ConnectionStatus.connected),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
    await tester.pump();
  });

  testWidgets('endpoint menu edits a daemon in place', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);

    await tester.tap(find.byKey(const Key('endpoint-actions-fake')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();

    // Prefilled with the stored (normalized) values.
    expect(find.text('Edit daemon'), findsOneWidget);
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('add-daemon-name')))
          .controller!
          .text,
      'Fake daemon',
    );
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('add-daemon-url')))
          .controller!
          .text,
      'fake://local/ws',
    );

    await tester.enterText(
      find.byKey(const Key('add-daemon-name')),
      'Renamed daemon',
    );
    await tester.tap(find.byKey(const Key('add-daemon-submit')));
    await tester.pumpAndSettle();

    // Same endpoint, new name — the id is stable so the registered client
    // and the selection survive the edit.
    expect(app.connections.endpoints.single.id, 'fake');
    expect(app.connections.endpoints.single.name, 'Renamed daemon');
    expect(find.text('Renamed daemon'), findsOneWidget);
    expect(app.selection.selectedDaemonId, 'fake');
  });

  testWidgets('endpoint menu removes a daemon after confirmation', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await selectFakeDaemon(tester, app);
    expect(app.selection.selectedDaemonId, 'fake');

    await tester.tap(find.byKey(const Key('endpoint-actions-fake')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();

    // Confirmation names the endpoint; cancelling keeps it.
    expect(find.text('Remove daemon'), findsOneWidget);
    expect(
      find.textContaining('Its sessions and projects stay on the daemon'),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(app.connections.endpoints, hasLength(1));

    await tester.tap(find.byKey(const Key('endpoint-actions-fake')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('daemon-remove-confirm')));
    await tester.pumpAndSettle();

    expect(app.connections.endpoints, isEmpty);
    expect(find.text('Fake daemon'), findsNothing);
    expect(find.text('No daemons yet'), findsOneWidget);
    // The selected daemon vanished: selection is cleared with it.
    expect(app.selection.selectedDaemonId, isNull);
    expect(app.selection.selectedProjectId, isNull);
    expect(app.selection.selectedSessionId, isNull);
  });

  testWidgets('Inbox searches messages on every daemon in parallel', (
    WidgetTester tester,
  ) async {
    final _GatedSearchDaemon slow = _GatedSearchDaemon()
      ..gate = Completer<void>();
    final AppData app = await pumpRail(tester, client: slow);
    final _GatedSearchDaemon other = _GatedSearchDaemon()
      ..hits = <String, String>{'sess-2': 'wired up the flux capacitor today'};
    app.registerClient('other', other);
    await app.connections.addEndpoint(
      id: 'other',
      name: 'Other daemon',
      url: 'fake://other',
      token: '',
    );
    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('inbox-search-field')),
      'capacitor',
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 200));
    // Both daemons were asked while the first is still answering, and the
    // second's hit shows without waiting for it.
    expect(slow.archivedFlags, <bool>[false]);
    expect(other.archivedFlags, <bool>[false]);
    expect(find.text('Plan the refactor'), findsOneWidget);
    expect(find.text('Build the feature'), findsNothing);
    expect(find.byKey(const Key('session-search-excerpt')), findsOneWidget);
    expect(find.text('Searching…'), findsOneWidget);

    slow.failure = DaemonError(-32603, 'index locked');
    slow.gate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Could not search Fake daemon'), findsOneWidget);
    expect(find.text('Plan the refactor'), findsOneWidget);

    slow
      ..failure = null
      ..gate = null
      ..hits = <String, String>{'sess-1': 'capacitor notes'};
    await tester.tap(find.byKey(const Key('inbox-search-retry')));
    await tester.pumpAndSettle();
    expect(find.text('Could not search Fake daemon'), findsNothing);
    expect(find.byType(SessionRow), findsNWidgets(2));

    await tester.tap(find.byKey(const Key('inbox-include-archived')));
    await tester.pumpAndSettle();
    expect(slow.archivedFlags.last, isTrue);
    expect(other.archivedFlags.last, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Inbox archived checkbox lists and restores archived sessions', (
    WidgetTester tester,
  ) async {
    final AppData app = await pumpRail(tester);
    await tester.tap(find.byKey(const Key('rail-tab-inbox')));
    await tester.pumpAndSettle();
    expect(find.text('Plan the refactor'), findsOneWidget);

    await app.sessions.archive('fake', 'sess-2', true);
    await tester.pumpAndSettle();
    expect(find.text('Plan the refactor'), findsNothing);

    await tester.tap(find.byKey(const Key('inbox-include-archived')));
    await tester.pumpAndSettle();
    expect(find.text('Plan the refactor'), findsOneWidget);
    expect(find.byTooltip('Archived'), findsOneWidget);

    final Finder row = find.ancestor(
      of: find.text('Plan the refactor'),
      matching: find.byType(SessionRow),
    );
    await tester.tap(
      find.descendant(of: row, matching: find.byTooltip('Session actions')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Unarchive'));
    await tester.pumpAndSettle();
    expect(app.sessions.sessionOnDaemon('fake', 'sess-2')!.archived, isFalse);
    expect(find.byTooltip('Archived'), findsNothing);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });
}
