import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'package:speeddial_app/main.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/ui/chat/chat_pane.dart';
import 'package:speeddial_app/src/ui/chat/composer.dart';
import 'package:speeddial_app/src/ui/connection_status_indicator.dart';
import 'package:speeddial_app/src/ui/home/home_pane.dart';
import 'package:speeddial_app/src/ui/left/left_rail.dart';

void main() {
  /// Pumps the real app with real stores over an empty shared_preferences
  /// mock at the given logical viewport size.
  Future<AppData> pumpApp(
    WidgetTester tester, {
    Size size = const Size(1440, 900),
  }) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final AppData data = AppData();
    await data.connections.init();
    addTearDown(data.dispose);

    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(SpeedDialApp(data: data));
    await tester.pump();
    return data;
  }

  Future<AppData> pumpFakeShell(
    WidgetTester tester, {
    required Size size,
    void Function(FakeDaemonClient fake)? setup,
  }) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final FakeDaemonClient fake = FakeDaemonClient(
      eventDelay: const Duration(milliseconds: 1),
    );
    setup?.call(fake);
    final AppData data = AppData()..registerClient('fake', fake);
    await data.connections.addEndpoint(
      id: 'fake',
      name: 'Fake daemon',
      url: 'fake://local',
      token: '',
    );
    await data.projects.refresh('fake');
    await data.sessions.refresh('fake');
    data.selection
      ..selectedDaemonId = 'fake'
      ..selectedProjectId = 'proj-demo';
    addTearDown(data.dispose);

    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(SpeedDialApp(data: data));
    await tester.pump();
    await tester.pump();
    return data;
  }

  Finder messageInput() => find.byWidgetPredicate(
    (Widget widget) =>
        widget is TextField &&
        widget.decoration?.hintText == 'Message the agent…',
  );

  testWidgets('desktop: all three panes visible at 1440x900', (
    WidgetTester tester,
  ) async {
    await pumpApp(tester);

    // Top bar title.
    expect(find.text('SpeedDial'), findsOneWidget);
    // Left rail.
    expect(find.text('Daemons'), findsOneWidget);
    expect(find.byTooltip('Add daemon'), findsOneWidget);
    // Chat pane.
    expect(find.byType(HomePane), findsOneWidget);
    // Right panel.
    expect(find.text('Notes'), findsOneWidget);
  });

  testWidgets('connecting daemon uses spinners instead of connected dots', (
    WidgetTester tester,
  ) async {
    final AppData data = await pumpFakeShell(
      tester,
      size: const Size(1440, 900),
    );
    final Finder statusIndicators = find.byType(ConnectionStatusIndicator);
    final Finder statusSpinners = find.descendant(
      of: statusIndicators,
      matching: find.byType(CircularProgressIndicator),
    );

    data.connections.setStatus('fake', ConnectionStatus.connecting);
    await tester.pump();
    expect(statusIndicators, findsNWidgets(2));
    expect(statusSpinners, findsNWidgets(2));

    data.connections.setStatus('fake', ConnectionStatus.connected);
    await tester.pump();
    expect(statusIndicators, findsNWidgets(2));
    expect(statusSpinners, findsNothing);
  });

  testWidgets('desktop: right panel toggle hides and restores it', (
    WidgetTester tester,
  ) async {
    await pumpApp(tester);
    expect(find.text('Notes'), findsOneWidget);

    await tester.tap(find.byTooltip('Toggle notes'));
    await tester.pumpAndSettle();
    expect(find.text('Notes'), findsNothing);
    // Chat and left rail remain visible while the right panel is hidden.
    expect(find.byType(HomePane), findsOneWidget);
    expect(find.text('Daemons'), findsOneWidget);

    await tester.tap(find.byTooltip('Toggle notes'));
    await tester.pumpAndSettle();
    expect(find.text('Notes'), findsOneWidget);
  });

  testWidgets('desktop: dragging the rail divider resizes within limits', (
    WidgetTester tester,
  ) async {
    await pumpApp(tester);
    final Finder handle = find.byKey(const Key('left-rail-resize-handle'));
    final Finder rail = find.byType(LeftRail);

    expect(handle, findsOneWidget);
    expect(tester.getSize(rail).width, 280);

    await tester.drag(handle, const Offset(100, 0));
    await tester.pump();
    expect(tester.getSize(rail).width, greaterThan(320));

    await tester.drag(handle, const Offset(-1000, 0));
    await tester.pump();
    expect(tester.getSize(rail).width, 240);

    await tester.drag(handle, const Offset(1000, 0));
    await tester.pump();
    expect(tester.getSize(rail).width, 480);
  });

  testWidgets('desktop: rail width survives hiding and reopening', (
    WidgetTester tester,
  ) async {
    await pumpApp(tester);
    final Finder handle = find.byKey(const Key('left-rail-resize-handle'));
    final Finder rail = find.byType(LeftRail);

    await tester.drag(handle, const Offset(100, 0));
    await tester.pump();
    final double resizedWidth = tester.getSize(rail).width;
    expect(resizedWidth, greaterThan(280));

    await tester.tap(find.byTooltip('Toggle left rail'));
    await tester.pump();
    expect(rail, findsNothing);
    expect(handle, findsNothing);

    await tester.tap(find.byTooltip('Toggle left rail'));
    await tester.pump();
    expect(tester.getSize(rail).width, resizedWidth);
    expect(handle, findsOneWidget);
  });

  testWidgets('desktop: rail resizing leaves room for the chat at 1000px', (
    WidgetTester tester,
  ) async {
    await pumpApp(tester, size: const Size(1000, 900));
    final Finder handle = find.byKey(const Key('left-rail-resize-handle'));

    await tester.drag(handle, const Offset(1000, 0));
    await tester.pump();

    expect(tester.getSize(find.byType(LeftRail)).width, lessThanOrEqualTo(320));
    expect(
      tester.getSize(find.byType(ChatPane)).width,
      greaterThanOrEqualTo(320),
    );
  });

  testWidgets('theme button cycles mode and updates MaterialApp', (
    WidgetTester tester,
  ) async {
    final AppData data = await pumpApp(tester);

    expect(data.settings.themeMode, ThemeMode.system);
    expect(find.byTooltip('Theme: System'), findsOneWidget);
    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
      ThemeMode.system,
    );

    await tester.tap(find.byTooltip('Theme: System'));
    await tester.pumpAndSettle();

    expect(data.settings.themeMode, ThemeMode.light);
    expect(find.byTooltip('Theme: Light'), findsOneWidget);
    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
      ThemeMode.light,
    );
  });

  testWidgets('mobile: chat-only body, drawer reveals left rail', (
    WidgetTester tester,
  ) async {
    await pumpApp(tester, size: const Size(390, 844));

    expect(find.byKey(const Key('left-rail-resize-handle')), findsNothing);
    expect(find.byType(HomePane), findsOneWidget);
    expect(find.text('Daemons'), findsNothing);
    expect(find.text('Notes'), findsNothing);

    await tester.tap(find.byTooltip('Open navigation menu'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('left-rail-resize-handle')), findsNothing);
    expect(find.text('Daemons'), findsOneWidget);
    expect(find.byTooltip('Add daemon'), findsOneWidget);
  });

  testWidgets('mobile: right swipes across the session open navigation', (
    WidgetTester tester,
  ) async {
    final AppData data = await pumpFakeShell(
      tester,
      size: const Size(390, 844),
    );
    data.selection.selectedSessionId = data.sessions
        .sessionsFor('proj-demo', daemonId: 'fake')
        .first
        .id;
    await tester.pumpAndSettle();
    final ScaffoldState scaffold = tester.state<ScaffoldState>(
      find.byType(Scaffold).first,
    );

    // Vertical reading gestures and left swipes must leave navigation closed.
    await tester.dragFrom(const Offset(195, 400), const Offset(0, -200));
    await tester.pumpAndSettle();
    expect(scaffold.isDrawerOpen, isFalse);
    await tester.flingFrom(const Offset(195, 400), const Offset(-150, 0), 1000);
    await tester.pumpAndSettle();
    expect(scaffold.isDrawerOpen, isFalse);

    await tester.tap(messageInput());
    await tester.enterText(messageInput(), 'Draft stays editable');
    expect(find.text('Draft stays editable'), findsOneWidget);

    for (final double startX in <double>[195, 300]) {
      await tester.flingFrom(Offset(startX, 400), const Offset(80, 0), 1000);
      await tester.pumpAndSettle();
      expect(scaffold.isDrawerOpen, isTrue);
      expect(find.byType(LeftRail), findsOneWidget);
      scaffold.closeDrawer();
      await tester.pumpAndSettle();
    }
  });

  testWidgets(
    'mobile: wide tables scroll sideways instead of opening navigation',
    (WidgetTester tester) async {
      final AppData data = await pumpFakeShell(
        tester,
        size: const Size(390, 844),
        setup: (FakeDaemonClient fake) =>
            fake.seedHistory('sess-1', const <SessionEvent>[
              UserMessageEvent(text: 'Check the endpoints'),
              AgentMessageChunkEvent(
                text:
                    '| Endpoint | Requests | p95 latency |\n'
                    '| --- | ---: | ---: |\n'
                    '| `/connection-health/events` | 1234 | 250 ms |\n'
                    '| `/connection-health/calls` | 987 | 310 ms |\n',
              ),
              TurnCompleteEvent(stopReason: 'end_turn'),
            ]),
      );
      // Edge-to-edge Android: the navigation bar overlays the bottom.
      tester.view.padding = const FakeViewPadding(bottom: 96);
      data.selection.selectedSessionId = 'sess-1';
      await tester.pumpAndSettle();
      final ScaffoldState scaffold = tester.state<ScaffoldState>(
        find.byType(Scaffold).first,
      );
      final Finder table = find.byType(Table);
      expect(table, findsOneWidget);
      final Finder tableScroll = find
          .ancestor(of: table, matching: find.byType(Scrollable))
          .first;
      final ScrollPosition position = tester
          .state<ScrollableState>(tableScroll)
          .position;
      expect(position.maxScrollExtent, greaterThan(0));

      // The scrollbar hugs the table, not the screen's system-bar inset.
      final Finder scrollbar = find
          .ancestor(of: table, matching: find.byType(Scrollbar))
          .first;
      final MediaQueryData media = MediaQuery.of(tester.element(scrollbar));
      expect(media.padding, EdgeInsets.zero);
      expect(media.viewPadding, EdgeInsets.zero);

      // A finger moves in small steps, so the lower slop crosses first.
      final Offset start = tester.getTopLeft(table) + const Offset(60, 40);
      await tester.timedDragFrom(
        start,
        const Offset(-120, 0),
        const Duration(milliseconds: 300),
      );
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(0));
      expect(scaffold.isDrawerOpen, isFalse);

      await tester.timedDragFrom(
        start,
        const Offset(120, 0),
        const Duration(milliseconds: 300),
      );
      await tester.pumpAndSettle();
      expect(position.pixels, 0);
      expect(scaffold.isDrawerOpen, isFalse);

      // Away from the table, a right swipe still opens navigation.
      await tester.flingFrom(
        Offset(195, tester.getTopLeft(table).dy - 60),
        const Offset(80, 0),
        1000,
      );
      await tester.pumpAndSettle();
      expect(scaffold.isDrawerOpen, isTrue);
    },
  );

  testWidgets(
    'mobile: creating a session closes the drawer and focuses the message input',
    (WidgetTester tester) async {
      final AppData data = await pumpFakeShell(
        tester,
        size: const Size(390, 844),
      );

      await tester.tap(find.byTooltip('Open navigation menu'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('new-session-proj-demo')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('new-session-submit')));
      await tester.pumpAndSettle();

      expect(data.selection.selectedSessionId, isNotNull);
      expect(
        data.selection.selectedSessionId,
        isNot(anyOf('sess-1', 'sess-2')),
      );
      expect(find.text('Daemons'), findsNothing);
      expect(messageInput(), findsOneWidget);
      expect(
        tester.widget<TextField>(messageInput()).focusNode?.hasFocus,
        isTrue,
      );
    },
  );

  testWidgets(
    'desktop: creating a session keeps the rail open and focuses the message input',
    (WidgetTester tester) async {
      await pumpFakeShell(tester, size: const Size(1440, 900));

      await tester.tap(
        find.byKey(const ValueKey<String>('new-session-proj-demo')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('new-session-submit')));
      await tester.pumpAndSettle();

      expect(find.text('Daemons'), findsOneWidget);
      expect(messageInput(), findsOneWidget);
      expect(
        tester.widget<TextField>(messageInput()).focusNode?.hasFocus,
        isTrue,
      );
    },
  );

  testWidgets('add daemon dialog adds an endpoint visible in the rail', (
    WidgetTester tester,
  ) async {
    final AppData data = await pumpApp(tester);

    await tester.tap(find.byTooltip('Add daemon'));
    await tester.pumpAndSettle();
    // Dialog title.
    expect(find.text('Add daemon'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('add-daemon-name')), 'Local');
    await tester.enterText(
      find.byKey(const Key('add-daemon-url')),
      'localhost:7331',
    );
    await tester.enterText(find.byKey(const Key('add-daemon-token')), 'secret');
    await tester.tap(find.byKey(const Key('add-daemon-submit')));
    await tester.pumpAndSettle();

    // Dialog closed, endpoint materialized in the store and the rail. The
    // bare host was normalized into a connectable ws:// URL.
    expect(find.text('Add daemon'), findsNothing);
    expect(find.text('Local'), findsOneWidget);
    expect(data.connections.endpoints, hasLength(1));
    expect(data.connections.endpoints.single.url, 'ws://localhost:7331/ws');
    expect(data.connections.endpoints.single.token, 'secret');
    // Adding an endpoint triggers a connection attempt (AppData rewires the
    // endpoint to a WsDaemonClient). Nothing listens on localhost:7331, so
    // the attempt cannot succeed — but under the widget-test binding the
    // mocked HttpClient swallows the ws handshake, so the refusal never
    // resolves here (the real app lands `failed`; ws_daemon_client_test
    // pins that failure path against a real dead port). Never `connected`.
    expect(
      data.connections.statusOf(data.connections.endpoints.single.id),
      isNot(ConnectionStatus.connected),
    );
  });

  test('addEndpoint normalizes bare hosts into ws:// URLs', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final ConnectionsStore store = ConnectionsStore();
    await store.addEndpoint(name: 'a', url: 'localhost:7331', token: '');
    await store.addEndpoint(name: 'b', url: 'ws://host:9000/ws', token: '');
    await store.addEndpoint(name: 'c', url: 'wss://secure.example', token: '');
    await store.addEndpoint(
      name: 'd',
      url: 'wss://tunnel.example/proxy',
      token: '',
    );
    await store.addEndpoint(name: 'e', url: '  ws://host:1/  ', token: '');

    expect(store.endpoints[0].url, 'ws://localhost:7331/ws');
    expect(store.endpoints[1].url, 'ws://host:9000/ws'); // untouched
    expect(store.endpoints[2].url, 'wss://secure.example/ws');
    expect(store.endpoints[3].url, 'wss://tunnel.example/proxy'); // path kept
    expect(store.endpoints[4].url, 'ws://host:1/ws'); // trimmed
  });

  test(
    'updateEndpoint replaces fields in place, normalizes, and persists',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final ConnectionsStore store = ConnectionsStore();
      await store.addEndpoint(name: 'a', url: 'localhost:1', token: 't1');
      final String id = store.endpoints.single.id;

      await store.updateEndpoint(
        id: id,
        name: 'B',
        url: 'example:9000',
        token: 't2',
      );
      expect(store.endpoints.single.id, id);
      expect(store.endpoints.single.name, 'B');
      expect(store.endpoints.single.url, 'ws://example:9000/ws');
      expect(store.endpoints.single.token, 't2');

      // Persisted: a fresh store over the same prefs sees the edit.
      final ConnectionsStore reloaded = ConnectionsStore();
      await reloaded.init();
      expect(reloaded.endpoints.single.name, 'B');
      expect(reloaded.endpoints.single.url, 'ws://example:9000/ws');

      // Unknown ids are a no-op.
      await store.updateEndpoint(id: 'nope', name: 'x', url: 'y', token: '');
      expect(store.endpoints, hasLength(1));
      expect(store.endpoints.single.name, 'B');
    },
  );

  test(
    'replaceEndpoints applies an authoritative persistent snapshot',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final ConnectionsStore store = ConnectionsStore();
      await store.addEndpoint(
        id: 'embedded',
        name: 'This computer',
        url: 'ws://127.0.0.1:7331/ws',
        token: '',
        persist: false,
        embedded: true,
      );
      await store.addEndpoint(
        id: 'old',
        name: 'Old',
        url: 'old.example:7331',
        token: 'old',
      );

      await store.replaceEndpoints(const <DaemonEndpoint>[
        DaemonEndpoint(
          id: 'new',
          name: 'New',
          url: 'new.example:9000',
          token: 'new-token',
        ),
      ]);

      expect(
        store.endpoints.map((DaemonEndpoint endpoint) => endpoint.id),
        <String>['embedded', 'new'],
      );
      expect(store.endpoints.last.url, 'ws://new.example:9000/ws');
      final ConnectionsStore reloaded = ConnectionsStore();
      await reloaded.init();
      expect(reloaded.endpoints.single.id, 'new');
    },
  );

  testWidgets('demo mode: buildDemoAppData populates the tree without taps', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final AppData data = buildDemoAppData();
    addTearDown(data.dispose);

    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(SpeedDialApp(data: data));
    // Let the unawaited project/session refreshes land.
    await tester.pump();
    await tester.pump();

    // The rail shows the seeded project without any user interaction.
    expect(data.selection.selectedDaemonId, 'demo');
    expect(find.text('Local demo'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(LeftRail),
        matching: find.text('Demo Project'),
      ),
      findsOneWidget,
    );
    expect(find.text('No projects yet'), findsNothing);

    // The demo opens straight into a live session: project + session
    // selected, scripted turn streamed into the timeline.
    await tester.pump(const Duration(milliseconds: 100));
    expect(data.selection.selectedProjectId, isNotNull);
    expect(data.selection.selectedSessionId, isNotNull);
    // Drain the scripted turn (~9 events at the fake's 50ms event delay, and
    // its 2s tool call) so no timers outlive the test.
    await tester.pump(const Duration(seconds: 4));
    expect(
      find.textContaining('Working on it', findRichText: true),
      findsOneWidget,
    );
    expect(
      find.textContaining('Add retry logic', findRichText: true),
      findsOneWidget,
    );
  });

  testWidgets(
    'mobile: tapping a session in the drawer selects it and closes the drawer',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final FakeDaemonClient fake = FakeDaemonClient(
        eventDelay: const Duration(milliseconds: 1),
      );
      final AppData data = AppData()..registerClient('fake', fake);
      await data.connections.addEndpoint(
        id: 'fake',
        name: 'Fake daemon',
        url: 'fake://local',
        token: '',
      );
      await data.projects.refresh('fake');
      await data.sessions.refresh('fake');
      data.selection.selectedDaemonId = 'fake';
      addTearDown(data.dispose);

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(SpeedDialApp(data: data));
      await tester.pump();

      await tester.tap(find.byTooltip('Open navigation menu'));
      await tester.pumpAndSettle();
      expect(find.text('Demo Project'), findsOneWidget);

      await tester.tap(find.text('Demo Project'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Build the feature'));
      await tester.pumpAndSettle();

      // The session was selected and the drawer dismissed; the AppBar title
      // now shows the session title instead of the rail row.
      expect(data.selection.selectedSessionId, 'sess-1');
      expect(find.text('Daemons'), findsNothing);
      expect(find.text('Build the feature'), findsOneWidget);
    },
  );

  testWidgets('mobile title opens in a dismissible modal', (tester) async {
    final AppData data = await pumpFakeShell(
      tester,
      size: const Size(390, 844),
    );
    expect(find.byTooltip('Show full session title'), findsNothing);
    data.selection.selectedSessionId = 'sess-1';
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('top-bar-title')));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
    expect(
      find.widgetWithText(SelectableText, 'Build the feature'),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('Close session title'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('top bar shows the selected session title and follows renames', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final FakeDaemonClient fake = FakeDaemonClient(
      eventDelay: const Duration(milliseconds: 1),
    );
    final AppData data = AppData()..registerClient('fake', fake);
    await data.connections.addEndpoint(
      id: 'fake',
      name: 'Fake daemon',
      url: 'fake://local',
      token: '',
    );
    await data.projects.refresh('fake');
    await data.sessions.refresh('fake');
    data.selection
      ..selectedDaemonId = 'fake'
      ..selectedProjectId = 'proj-demo';
    addTearDown(data.dispose);

    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(SpeedDialApp(data: data));
    await tester.pump();

    Text topBarTitle() => tester.widget<Text>(
      find.descendant(
        of: find.byKey(const Key('top-bar-title')),
        matching: find.byType(Text),
      ),
    );

    // No session selected: the app name is the fallback.
    expect(topBarTitle().data, 'SpeedDial');

    data.selection.selectedSessionId = 'sess-1';
    await tester.pump();
    expect(topBarTitle().data, 'Build the feature');

    // A rename propagates through the store into the title, backspacing
    // the old name and typing the new one in.
    await data.sessions.rename('fake', 'sess-1', 'Build the docs');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    // Mid-backspace: "feature" is going, "docs" not yet in.
    expect(topBarTitle().data, startsWith('Build the '));
    expect(topBarTitle().data, isNot('Build the feature'));
    expect(topBarTitle().data, isNot('Build the docs'));
    await tester.pumpAndSettle();
    expect(topBarTitle().data, 'Build the docs');
    // Drain the fake's delayed sessionUpdates broadcast so no timer
    // outlives the test.
    await tester.pump(const Duration(milliseconds: 5));

    // Deselecting falls back to the app name.
    data.selection.selectedSessionId = null;
    await tester.pump();
    expect(topBarTitle().data, 'SpeedDial');
  });

  testWidgets(
    'narrow layout with a session already selected keeps the timeline',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final FakeDaemonClient fake = FakeDaemonClient(
        eventDelay: const Duration(milliseconds: 1),
      );
      final AppData data = AppData()..registerClient('fake', fake);
      await data.connections.addEndpoint(
        id: 'fake',
        name: 'Fake daemon',
        url: 'fake://local',
        token: '',
      );
      await data.projects.refresh('fake');
      await data.sessions.refresh('fake');
      final Project project = (await fake.listProjects()).first;
      final Session session = (await fake.listSessions()).first;
      await fake.sendMessage(session.id, 'hello seeded');
      await tester.pump(const Duration(seconds: 1)); // run the scripted turn
      data.selection
        ..selectedDaemonId = 'fake'
        ..selectedProjectId = project.id
        ..selectedSessionId = session.id;
      addTearDown(data.dispose);

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(SpeedDialApp(data: data));
      await tester.pump();

      // Switch to the narrow (mobile) layout: the chat pane must not lose its
      // session watch or its rendered timeline.
      tester.view.physicalSize = const Size(390, 844);
      await tester.pump();
      await tester.pump();

      expect(find.text('hello seeded'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 350));
    },
  );

  testWidgets(
    'desktop: Home button shows cross-daemon unread badge and returns to Home',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final DateTime now = DateTime.utc(2026, 12, 16, 12);
      final _HomeNavFake daemonA = _HomeNavFake(
        extraSessions: <Session>[
          _navSession('s-done', 'Done session', done: true, at: now),
          _navSession(
            's-buddy-done',
            'Buddy done session',
            done: true,
            buddyName: 'Ops Buddy',
            at: now,
          ),
        ],
        buddies: <Buddy>[_navBuddy('b-a', 'Ops Buddy', unread: 2, at: now)],
      );
      final _HomeNavFake daemonB = _HomeNavFake(
        extraSessions: <Session>[
          _navSession(
            's-wait',
            'Needs permission',
            status: SessionStatus.waitingPermission,
            at: now,
          ),
        ],
        buddies: <Buddy>[_navBuddy('b-b', 'Release Buddy', unread: 1, at: now)],
      );
      final AppData data = AppData()
        ..registerClient('a', daemonA)
        ..registerClient('b', daemonB);
      await data.connections.addEndpoint(
        id: 'a',
        name: 'Daemon A',
        url: 'fake://a',
        token: '',
      );
      await data.connections.addEndpoint(
        id: 'b',
        name: 'Daemon B',
        url: 'fake://b',
        token: '',
      );
      await data.projects.refresh('a');
      await data.sessions.refresh('a');
      await data.buddies.refresh('a');
      await data.projects.refresh('b');
      await data.sessions.refresh('b');
      await data.buddies.refresh('b');
      addTearDown(data.dispose);

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(SpeedDialApp(data: data));
      // A permission-waiting session on Home runs a repeating chime glyph, so
      // pump explicitly rather than waiting for settle.
      await tester.pump();
      await tester.pump();
      await tester.pump();

      final Finder homeButton = find.byKey(const Key('desktop-home-button'));
      final Finder homeBadge = find.byKey(
        const Key('desktop-home-unread-badge'),
      );
      expect(homeButton, findsOneWidget);
      expect(find.byKey(const Key('mobile-home-chip')), findsNothing);
      expect(tester.widget<IconButton>(homeButton).isSelected, isTrue);
      // 2 unread sessions on A + 2 Buddy messages on A + 1 waiting on B + 1
      // Buddy message on B = 6.
      expect(tester.widget<Badge>(homeBadge).isLabelVisible, isTrue);
      expect(
        find.descendant(of: homeBadge, matching: find.text('6')),
        findsOneWidget,
      );

      // Hiding Buddy sessions drops the Buddy-created session from the count.
      await data.settings.setHideBuddySessions(true);
      await tester.pump();
      expect(
        find.descendant(of: homeBadge, matching: find.text('5')),
        findsOneWidget,
      );

      // Opening a session clears the active state; tapping Home returns to Home
      // while preserving selectedDaemonId and selectedProjectId.
      data.selection.selectSession(
        daemonId: 'a',
        projectId: 'proj-demo',
        sessionId: 'sess-1',
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(HomePane), findsNothing);
      expect(tester.widget<IconButton>(homeButton).isSelected, isFalse);

      await tester.tap(homeButton);
      await tester.pump();
      await tester.pump();
      expect(find.byType(HomePane), findsOneWidget);
      expect(data.selection.selectedDaemonId, 'a');
      expect(data.selection.selectedProjectId, 'proj-demo');
      expect(data.selection.selectedSessionId, isNull);
      expect(tester.widget<IconButton>(homeButton).isSelected, isTrue);

      // Works from a Buddy conversation too.
      data.selection.selectBuddy(daemonId: 'b', buddyId: 'b-b');
      await tester.pump();
      await tester.pump();
      expect(find.byType(HomePane), findsNothing);

      await tester.tap(homeButton);
      await tester.pump();
      await tester.pump();
      expect(find.byType(HomePane), findsOneWidget);
      expect(data.selection.selectedBuddyId, isNull);
      expect(data.selection.selectedDaemonId, 'b');

      // Out-of-reach daemons cool the badge from ember to neutral.
      data.connections.setStatus('a', ConnectionStatus.reconnecting);
      data.connections.setStatus('b', ConnectionStatus.failed);
      await tester.pump();
      final ColorScheme scheme = Theme.of(
        tester.element(homeButton),
      ).colorScheme;
      expect(
        tester.widget<Badge>(homeBadge).backgroundColor,
        scheme.surfaceContainerHighest,
      );
    },
  );

  testWidgets(
    'mobile: bottom Home chip sits below composer, hides on Home/keyboard, and returns to Home',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final DateTime now = DateTime.utc(2026, 12, 16, 12);
      final _HomeNavFake fake = _HomeNavFake(
        extraSessions: <Session>[
          _navSession('s-done', 'Finished task', done: true, at: now),
        ],
        buddies: <Buddy>[_navBuddy('b-ops', 'Ops Buddy', unread: 2, at: now)],
      );
      final AppData data = AppData()..registerClient('fake', fake);
      await data.connections.addEndpoint(
        id: 'fake',
        name: 'Fake daemon',
        url: 'fake://local',
        token: '',
      );
      await data.projects.refresh('fake');
      await data.sessions.refresh('fake');
      await data.buddies.refresh('fake');
      data.selection.selectedDaemonId = 'fake';
      addTearDown(data.dispose);
      addTearDown(
        TestWidgetsFlutterBinding
            .instance
            .platformDispatcher
            .clearAccessibilityFeaturesTestValue,
      );

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(SpeedDialApp(data: data));
      await tester.pumpAndSettle();

      // Hidden while already on Home; desktop Home button is not shown.
      final Finder chip = find.byKey(const Key('mobile-home-chip'));
      final Finder badge = find.byKey(const Key('mobile-home-unread-badge'));
      expect(find.byKey(const Key('desktop-home-button')), findsNothing);
      expect(chip, findsNothing);

      // Opening a session reveals the chip inline inside the composer's usage
      // footer with the combined unread count (1 finished session + 2 Buddy
      // messages = 3) without inflating the composer's height.
      data.selection.selectSession(
        daemonId: 'fake',
        projectId: 'proj-demo',
        sessionId: 'sess-1',
      );
      await tester.pumpAndSettle();
      expect(chip, findsOneWidget);
      expect(
        find.descendant(of: badge, matching: find.text('3')),
        findsOneWidget,
      );
      expect(
        tester.getTopLeft(chip).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(messageInput()).dy),
      );
      final double composerHeightWithChip =
          tester.getSize(find.byType(Composer)).height;
      expect(tester.hasRunningAnimations, isFalse);

      // Opening the soft keyboard hides the chip immediately without changing
      // the composer's vertical height.
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pump();
      expect(chip, findsNothing);
      expect(
        tester.getSize(find.byType(Composer)).height,
        composerHeightWithChip,
      );

      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      expect(chip, findsOneWidget);

      // Tapping the chip returns to Home and hides the chip.
      await tester.tap(chip);
      await tester.pumpAndSettle();
      expect(find.byType(HomePane), findsOneWidget);
      expect(chip, findsNothing);
      expect(tester.hasRunningAnimations, isFalse);

      // Opening a Buddy also shows the chip tucked below the Buddy composer.
      data.selection.selectBuddy(daemonId: 'fake', buddyId: 'b-ops');
      await tester.pumpAndSettle();
      expect(chip, findsOneWidget);
      expect(
        tester.getTopLeft(chip).dy,
        greaterThanOrEqualTo(
          tester
              .getBottomLeft(find.byKey(const Key('buddy-composer-input')))
              .dy,
        ),
      );
      expect(tester.hasRunningAnimations, isFalse);
    },
  );
}

class _HomeNavFake extends FakeDaemonClient {
  _HomeNavFake({
    this.extraSessions = const <Session>[],
    this.buddies = const <Buddy>[],
  }) : super(eventDelay: const Duration(milliseconds: 1));

  final List<Session> extraSessions;
  final List<Buddy> buddies;

  @override
  Future<List<Session>> listSessions({
    String? projectId,
    bool includeArchived = false,
  }) async => <Session>[
    ...await super.listSessions(
      projectId: projectId,
      includeArchived: includeArchived,
    ),
    ...extraSessions,
  ];

  @override
  Future<List<Buddy>> listBuddies() async => buddies;
}

Session _navSession(
  String id,
  String title, {
  required DateTime at,
  bool done = false,
  SessionStatus status = SessionStatus.idle,
  String? buddyName,
}) => Session(
  id: id,
  projectId: 'proj-demo',
  providerId: 'claude',
  title: title,
  status: status,
  model: null,
  cwd: '/demo',
  baseBranch: null,
  yolo: false,
  archived: false,
  done: done,
  completionRevision: done ? 1 : 0,
  createdByBuddyId: buddyName == null ? null : 'buddy-x',
  createdByBuddyName: buddyName,
  createdAt: at,
  updatedAt: at,
);

Buddy _navBuddy(
  String id,
  String name, {
  required DateTime at,
  int unread = 0,
}) => Buddy(
  id: id,
  name: name,
  persona: '',
  providerId: 'claude',
  model: null,
  models: const <String>[],
  thinkingLevel: null,
  thinkingLevels: const <String>[],
  heartbeatMinutes: 60,
  sessionIdleMinutes: 30,
  maxContextTokens: 100000,
  maxSessionTurns: 20,
  quietHoursStart: null,
  quietHoursEnd: null,
  autoApproveWatchers: false,
  paused: false,
  status: BuddyStatus.idle,
  dbPath: '/demo/buddy.db',
  unreadCount: unread,
  pendingWatcherApprovals: 0,
  activeWatcherCount: 0,
  memoCount: 0,
  createdAt: at,
  updatedAt: at,
);
