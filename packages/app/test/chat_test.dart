import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/chat/catching_up.dart';
import 'package:speeddial_app/src/ui/chat/chat_pane.dart';
import 'package:speeddial_app/src/ui/chat/composer.dart';
import 'package:speeddial_app/src/ui/chat/permission_banner.dart';
import 'package:speeddial_app/src/ui/chat/plan_panel.dart';
import 'package:speeddial_app/src/ui/chat/thought_line.dart';
import 'package:speeddial_app/src/ui/chat/tool_call_card.dart';
import 'package:speeddial_app/src/ui/chat/tool_call_heat.dart';
import 'package:speeddial_app/src/ui/chat/timeline.dart';
import 'package:speeddial_app/src/ui/daemon_error_text.dart';
import 'package:speeddial_app/src/ui/home/home_pane.dart';

import 'package:speeddial_protocol/speeddial_protocol.dart';

/// Fake whose `history()` can be held open (loading state) or failed
/// (error state) on demand, so the pane's history-loading surfaces are
/// testable.
class _GatedFake extends FakeDaemonClient {
  _GatedFake() : super(eventDelay: const Duration(milliseconds: 1));

  bool blockHistory = false;
  bool failHistory = false;
  final List<Completer<void>> _gates = <Completer<void>>[];

  @override
  Future<({List<SessionEvent> events, bool hasMore})> history(
    String sessionId, {
    int limit = 200,
    int? beforeSeq,
    int? afterSeq,
  }) async {
    if (failHistory) throw StateError('daemon unreachable');
    if (blockHistory) {
      final Completer<void> gate = Completer<void>();
      _gates.add(gate);
      await gate.future;
    }
    return super.history(
      sessionId,
      limit: limit,
      beforeSeq: beforeSeq,
      afterSeq: afterSeq,
    );
  }

  void releaseHistory() {
    for (final Completer<void> gate in _gates) {
      if (!gate.isCompleted) gate.complete();
    }
    _gates.clear();
  }
}

class _RestoreFake extends FakeDaemonClient {
  Object? restoreFailure;
  Completer<void>? restoreGate;
  int restoreCalls = 0;

  @override
  Future<Session> archiveSession(String sessionId, bool archived) async {
    if (!archived) {
      restoreCalls++;
      await restoreGate?.future;
      if (restoreFailure != null) throw restoreFailure!;
    }
    return super.archiveSession(sessionId, archived);
  }
}

void main() {
  /// Pumps the chat pane at 1200x800 with a fake daemon registered (either
  /// [fake] or a fresh scripted one), and (optionally) a session selected.
  Future<(AppData, FakeDaemonClient)> pumpChat(
    WidgetTester tester, {
    bool selectSession = true,
    Duration eventDelay = const Duration(milliseconds: 1),
    FakeDaemonClient? fake,
  }) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final FakeDaemonClient fakeClient =
        fake ?? FakeDaemonClient(eventDelay: eventDelay);
    final AppData app = AppData()..registerClient('fake', fakeClient);
    await app.sessions.refresh('fake');

    if (selectSession) {
      final Project project = (await fakeClient.listProjects()).first;
      final Session session = (await fakeClient.listSessions()).first;
      app.selection
        ..selectedDaemonId = 'fake'
        ..selectedProjectId = project.id
        ..selectedSessionId = session.id;
    }

    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      AppScope(
        data: app,
        child: MaterialApp(
          theme: buildSpeedDialTheme(),
          home: const Scaffold(body: ChatPane()),
        ),
      ),
    );
    await tester.pump();
    return (app, fakeClient);
  }

  testWidgets('Try again resends rejected input and preserves the draft', (
    tester,
  ) async {
    final fake = _ContinueFake();
    final (app, _) = await pumpChat(tester, fake: fake);
    addTearDown(app.dispose);
    fake.emitBackgroundEvent(
      'sess-1',
      const UserMessageEvent(text: 'Is backup replicating okay?'),
    );
    await tester.pumpAndSettle();
    final original = app.chat
        .eventsFor('sess-1')
        .whereType<UserMessageEvent>()
        .last;
    fake.emitBackgroundEvent(
      'sess-1',
      const AgentMessageChunkEvent(
        text: 'Failed to authenticate: sign in again.',
      ),
    );
    fake.emitBackgroundEvent(
      'sess-1',
      SessionErrorEvent(
        message: 'Authentication required',
        retryMessageSeq: original.seq,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsNothing);
    await tester.enterText(find.byType(TextField), 'My unfinished draft');
    await tester.tap(find.text('Try again'));
    await tester.tap(find.text('Try again'));
    await tester.pump();
    expect(fake.sends, <String>['Is backup replicating okay?']);
    expect(find.text('Try again'), findsNothing);
    expect(find.text('My unfinished draft'), findsOneWidget);
    fake.gate.complete();
    await tester.pumpAndSettle();
    expect(
      app.chat.eventsFor('sess-1').whereType<UserMessageEvent>().last.text,
      original.text,
    );
    expect(find.text('My unfinished draft'), findsOneWidget);
  });

  testWidgets('Try again failure is visible and remains retryable', (
    tester,
  ) async {
    final fake = _ContinueFake()..fail = true;
    final (app, _) = await pumpChat(tester, fake: fake);
    addTearDown(app.dispose);
    fake.emitBackgroundEvent(
      'sess-1',
      const UserMessageEvent(text: 'Original request'),
    );
    await tester.pumpAndSettle();
    final original = app.chat
        .eventsFor('sess-1')
        .whereType<UserMessageEvent>()
        .last;
    fake.emitBackgroundEvent(
      'sess-1',
      SessionErrorEvent(
        message: 'Authentication required',
        retryMessageSeq: original.seq,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Try again'));
    fake.gate.complete();
    await tester.pumpAndSettle();
    expect(
      find.text('Could not try again: Bad state: send failed'),
      findsOneWidget,
    );
    expect(app.chat.lastError, isA<StateError>());
    expect(find.text('Try again'), findsOneWidget);
    fake.fail = false;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(fake.sends, <String>['Original request', 'Original request']);
  });

  testWidgets('Continue resumes an error without changing the draft', (
    WidgetTester tester,
  ) async {
    final fake = _ContinueFake();
    final (AppData app, _) = await pumpChat(tester, fake: fake);
    addTearDown(app.dispose);
    fake.emitBackgroundEvent(
      'sess-1',
      const SessionErrorEvent(
        message: 'Daemon restarted before the turn completed',
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'My unfinished draft');
    await tester.tap(find.text('Continue'));
    await tester.tap(find.text('Continue'));
    await tester.pump();
    expect(fake.sends, <String>['Keep going']);
    expect(find.text('Continue'), findsNothing);
    expect(find.text('My unfinished draft'), findsOneWidget);
    fake.gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsNothing);
    expect(find.text('My unfinished draft'), findsOneWidget);
    expect(
      app.chat.eventsFor('sess-1').whereType<UserMessageEvent>().last.text,
      'Keep going',
    );
  });

  testWidgets('Continue is hidden offline and on historical errors', (
    WidgetTester tester,
  ) async {
    final (AppData app, FakeDaemonClient fake) = await pumpChat(tester);
    addTearDown(app.dispose);
    await app.connections.addEndpoint(
      id: 'fake',
      name: 'Fake daemon',
      url: 'fake://local',
      token: '',
    );
    app.connections.setStatus('fake', ConnectionStatus.connected);
    fake.emitBackgroundEvent(
      'sess-1',
      const SessionErrorEvent(message: 'Agent stopped'),
    );
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsOneWidget);
    app.connections.setStatus('fake', ConnectionStatus.reconnecting);
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsNothing);
    app.connections.setStatus('fake', ConnectionStatus.connected);
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsOneWidget);
    fake.emitBackgroundEvent(
      'sess-1',
      const UserMessageEvent(text: 'Already continued'),
    );
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsNothing);
  });

  testWidgets('Continue failure is visible and can be retried', (
    WidgetTester tester,
  ) async {
    final fake = _ContinueFake()..fail = true;
    final (AppData app, _) = await pumpChat(tester, fake: fake);
    addTearDown(app.dispose);
    fake.emitBackgroundEvent(
      'sess-1',
      const SessionErrorEvent(message: 'Agent stopped'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    fake.gate.complete();
    await tester.pumpAndSettle();
    expect(
      find.text('Could not continue: Bad state: send failed'),
      findsOneWidget,
    );
    expect(app.chat.lastError, isA<StateError>());
    expect(find.text('Continue'), findsOneWidget);
    fake.fail = false;
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(fake.sends, <String>['Keep going', 'Keep going']);
    expect(find.text('Continue'), findsNothing);
  });

  testWidgets('archived conversation restores to the session list', (
    WidgetTester tester,
  ) async {
    final (AppData app, _) = await pumpChat(tester);
    addTearDown(app.dispose);
    await app.sessions.archive('fake', 'sess-1', true);
    await tester.pumpAndSettle();
    expect(find.text('Archived session'), findsOneWidget);
    expect(
      app.sessions.recentSessions().any((s) => s.session.id == 'sess-1'),
      isFalse,
    );
    await tester.tap(find.byKey(const Key('restore-session')));
    await tester.pumpAndSettle();
    expect(app.sessions.byId('sess-1')!.archived, isFalse);
    expect(
      app.sessions.recentSessions().any((s) => s.session.id == 'sess-1'),
      isTrue,
    );
    expect(app.selection.selectedSessionId, 'sess-1');
    expect(find.text('Archived session'), findsNothing);
    expect(find.text('Session restored'), findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('restoring with reduced motion removes the banner immediately', (
    WidgetTester tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final (AppData app, _) = await pumpChat(tester);
    addTearDown(app.dispose);
    await app.sessions.archive('fake', 'sess-1', true);
    await tester.pumpAndSettle();
    final Finder restore = find.byKey(const Key('restore-session'));
    expect(
      find.ancestor(of: restore, matching: find.byType(AnimatedSize)),
      findsNothing,
    );
    await tester.tap(restore);
    await tester.pump();
    expect(find.text('Archived session'), findsNothing);
    await tester.pumpAndSettle();
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets(
    'restore failure is recorded and can be retried without duplicates',
    (WidgetTester tester) async {
      final _RestoreFake fake = _RestoreFake()
        ..restoreGate = Completer<void>()
        ..restoreFailure = DaemonError(-32003, 'Archive cleanup is running');
      final (AppData app, _) = await pumpChat(tester, fake: fake);
      addTearDown(app.dispose);
      await app.sessions.archive('fake', 'sess-1', true);
      await tester.pumpAndSettle();
      final Finder restore = find.byKey(const Key('restore-session'));
      await tester.tap(restore);
      await tester.pump();
      expect(find.text('Restoring…'), findsOneWidget);
      expect(tester.widget<TextButton>(restore).onPressed, isNull);
      await tester.tap(restore);
      expect(fake.restoreCalls, 1);
      fake.restoreGate!.complete();
      await tester.pumpAndSettle();
      expect(app.sessions.lastError, same(fake.restoreFailure));
      expect(app.sessions.byId('sess-1')!.archived, isTrue);
      expect(find.text('Archive cleanup is running'), findsOneWidget);
      fake.restoreFailure = null;
      await tester.tap(restore);
      await tester.pumpAndSettle();
      expect(app.sessions.lastError, isNull);
      expect(app.sessions.byId('sess-1')!.archived, isFalse);
      expect(fake.restoreCalls, 2);
    },
  );

  testWidgets('restore stays disabled while the daemon is unreachable', (
    WidgetTester tester,
  ) async {
    final (AppData app, _) = await pumpChat(tester);
    addTearDown(app.dispose);
    await app.connections.addEndpoint(
      id: 'fake',
      name: 'Fake',
      url: 'fake://local',
      token: '',
    );
    await app.sessions.archive('fake', 'sess-1', true);
    app.connections.setStatus('fake', ConnectionStatus.failed);
    await tester.pumpAndSettle();
    final Finder restore = find.byKey(const Key('restore-session'));
    expect(tester.widget<TextButton>(restore).onPressed, isNull);
    expect(tester.hasRunningAnimations, isFalse);
    app.connections.setStatus('fake', ConnectionStatus.connected);
    await tester.pump();
    expect(tester.widget<TextButton>(restore).onPressed, isNotNull);
  });

  /// Pumps frames until [condition] holds or [attempts] budget is spent.
  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() condition, {
    int attempts = 200,
    Duration step = const Duration(milliseconds: 10),
  }) async {
    for (int i = 0; i < attempts && !condition(); i++) {
      await tester.pump(step);
    }
  }

  /// The thinking-level selector: [DropdownButton] under the 'Thinking
  /// level' tooltip, scoped by tooltip so it never matches an unrelated
  /// dropdown.
  Finder thinkingDropdown() => find.descendant(
    of: find.byTooltip('Thinking level'),
    matching: find.byType(DropdownButton<String>),
  );

  /// The model selector: searchable picker trigger under the 'Model'
  /// tooltip.
  Finder modelPicker() => find.byKey(const Key('composer-model'));

  /// Pumps a bare [Composer] (no pane) with an injected [AttachmentPicker]
  /// and a recorded send callback, so attachment staging is testable without
  /// the real platform picker.
  Future<void> pumpComposer(
    WidgetTester tester, {
    required AttachmentPicker picker,
    bool preparing = false,
    String? preparationStep,
    SessionStatus status = SessionStatus.idle,
    List<NativeCommand> commands = const <NativeCommand>[],
    ClipboardImageReader? clipboardImageReader,
    Future<void> Function(String text, List<OutgoingAttachment> attachments)?
    onSend,
  }) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: Composer(
            status: status,
            preparing: preparing,
            preparationStep: preparationStep,
            commands: commands,
            attachmentPicker: picker,
            clipboardImageReader: clipboardImageReader,
            onSend:
                onSend ??
                (String text, List<OutgoingAttachment> attachments) async {},
            onStop: () {},
          ),
        ),
      ),
    );
  }

  testWidgets('preparation operation types over the last one', (tester) async {
    await pumpComposer(
      tester,
      picker: () async => [],
      preparing: true,
      preparationStep: 'Fetching origin/main',
    );
    expect(find.text('Fetching origin/main…'), findsOneWidget);
    expect(find.text('You can send a message now.'), findsOneWidget);
    await pumpComposer(
      tester,
      picker: () async => [],
      preparing: true,
      preparationStep: 'Fetching origin/feature',
      status: SessionStatus.running,
    );
    expect(find.text('Your message is queued.'), findsOneWidget);

    String shown() => tester
        .widgetList<Text>(find.byType(Text))
        .map((Text text) => text.data ?? '')
        .firstWhere((String data) => data.startsWith('Fetching'));
    final List<String> frames = <String>[];
    for (int i = 0; i < 100 && shown() != 'Fetching origin/feature…'; i++) {
      await tester.pump(const Duration(milliseconds: 8));
      frames.add(shown());
    }
    // It erases only what differs, then types the rest.
    expect(frames, contains('Fetching origin/'));
    expect(frames, isNot(contains('Fetching')));
    for (final String frame in frames) {
      expect(
        'Fetching origin/main…'.startsWith(frame) ||
            'Fetching origin/feature…'.startsWith(frame),
        isTrue,
        reason: frame,
      );
    }
    // Faster than a rename: 15 characters in well under 200ms.
    expect(frames.length, lessThan(25));
    expect(find.textContaining('origin/main'), findsNothing);

    await pumpComposer(
      tester,
      picker: () async => [],
      preparing: true,
      preparationStep: 'Creating worktree',
      status: SessionStatus.error,
    );
    expect(
      find.text('Preparation failed. Send a message to retry.'),
      findsOneWidget,
    );
    expect(find.textContaining('Creating worktree'), findsNothing);
    await pumpComposer(tester, picker: () async => []);
    expect(find.textContaining('Preparation failed'), findsNothing);
  });

  testWidgets(
    'preparing composer accepts a message and shows the queued state',
    (tester) async {
      final sent = <String>[];
      await pumpComposer(
        tester,
        picker: () async => [],
        preparing: true,
        onSend: (text, _) async {
          sent.add(text);
        },
      );
      expect(find.text('Preparing session…'), findsOneWidget);
      expect(find.text('You can send a message now.'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'Start when ready');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await tester.pump();
      expect(sent, ['Start when ready']);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      await pumpComposer(
        tester,
        picker: () async => [],
        preparing: true,
        status: SessionStatus.running,
      );
      expect(find.text('Preparing session…'), findsOneWidget);
      expect(find.text('Your message is queued.'), findsOneWidget);
      expect(find.byTooltip('Stop'), findsOneWidget);
      expect(find.byTooltip('Send'), findsNothing);
    },
  );

  testWidgets('slash menu filters native commands and keyboard selection', (
    WidgetTester tester,
  ) async {
    final List<String> sent = <String>[];
    await pumpComposer(
      tester,
      picker: () async => const <({String name, Uint8List bytes})>[],
      commands: const <NativeCommand>[
        NativeCommand(name: 'compact', description: 'Compact context'),
        NativeCommand(name: 'review', description: 'Review changes'),
      ],
      onSend: (String text, List<OutgoingAttachment> _) async => sent.add(text),
    );
    await tester.enterText(find.byType(TextField), '/');
    await tester.pump();
    expect(find.byKey(const Key('slash-command-menu')), findsOneWidget);
    expect(find.byKey(const Key('slash-command-/review')), findsOneWidget);
    await tester.enterText(find.byType(TextField), '/re');
    await tester.pump();
    expect(find.byKey(const Key('slash-command-/compact')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent, isEmpty);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '/review ',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent, <String>['/review']);
  });

  testWidgets('Codex review command uses native command API', (
    WidgetTester tester,
  ) async {
    final (AppData app, FakeDaemonClient fake) = await pumpChat(
      tester,
      selectSession: false,
    );
    final Project project = (await fake.listProjects()).first;
    final Session session = await fake.createSession(
      projectId: project.id,
      providerId: 'codex',
    );
    await app.sessions.refresh('fake');
    app.selection
      ..selectedDaemonId = 'fake'
      ..selectedProjectId = project.id
      ..selectedSessionId = session.id;
    await tester.pump();
    await tester.enterText(find.byType(TextField), '/review auth changes');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpUntil(
      tester,
      () => app.chat
          .eventsFor(session.id)
          .whereType<UserMessageEvent>()
          .isNotEmpty,
    );
    expect(
      app.chat.eventsFor(session.id).whereType<UserMessageEvent>().first.text,
      '/review auth changes',
    );
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('slash menu only opens for first token and supports Escape', (
    WidgetTester tester,
  ) async {
    await pumpComposer(
      tester,
      picker: () async => const <({String name, Uint8List bytes})>[],
      commands: const <NativeCommand>[
        NativeCommand(name: 'context', description: 'Context usage'),
      ],
    );
    await tester.enterText(find.byType(TextField), 'hello /');
    await tester.pump();
    expect(find.byKey(const Key('slash-command-menu')), findsNothing);
    await tester.enterText(find.byType(TextField), '/');
    await tester.pump();
    expect(find.byKey(const Key('slash-command-/context')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const Key('slash-command-menu')), findsNothing);
  });

  testWidgets('slash menu arrow keys choose the next native command', (
    WidgetTester tester,
  ) async {
    await pumpComposer(
      tester,
      picker: () async => const <({String name, Uint8List bytes})>[],
      commands: const <NativeCommand>[
        NativeCommand(name: 'compact', description: 'Compact context'),
        NativeCommand(name: 'review', description: 'Review changes'),
      ],
    );
    await tester.enterText(find.byType(TextField), '/');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '/review ',
    );
  });

  testWidgets(
    'session already selected when the pane first mounts still renders its history',
    (WidgetTester tester) async {
      // Seed a completed turn BEFORE the pane ever mounts, then select the
      // session; the pane must watch it on its initial build (not only on a
      // later selection change) and backfill the persisted history.
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final FakeDaemonClient fake = FakeDaemonClient(
        eventDelay: const Duration(milliseconds: 1),
      );
      final AppData app = AppData()..registerClient('fake', fake);
      await app.sessions.refresh('fake');
      final Project project = (await fake.listProjects()).first;
      final Session session = (await fake.listSessions()).first;

      await fake.sendMessage(session.id, 'hello seeded');
      await tester.pump(const Duration(seconds: 1)); // run the scripted turn

      app.selection
        ..selectedDaemonId = 'fake'
        ..selectedProjectId = project.id
        ..selectedSessionId = session.id;

      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        AppScope(
          data: app,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: const Scaffold(body: ChatPane()),
          ),
        ),
      );
      await tester.pump();
      await pumpUntil(
        tester,
        () => find.text('hello seeded').evaluate().isNotEmpty,
      );

      expect(find.text('hello seeded'), findsOneWidget);
      expect(
        find.textContaining('Working on it', findRichText: true),
        findsOneWidget,
      );
      // Drain stream + settle timers so the test ends clean.
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 350));
    },
  );

  testWidgets('keeps a separate composer draft for each session', (
    WidgetTester tester,
  ) async {
    final (AppData app, _) = await pumpChat(tester);
    final Finder composer = find.byType(TextField);

    await tester.enterText(composer, 'first session draft');
    await app.drafts.flush();

    app.selection.selectedSessionId = 'sess-2';
    await tester.pump();
    expect(tester.widget<TextField>(composer).controller!.text, isEmpty);

    await tester.enterText(composer, 'second session draft');
    await app.drafts.flush();

    app.selection.selectedSessionId = 'sess-1';
    await tester.pump();
    expect(
      tester.widget<TextField>(composer).controller!.text,
      'first session draft',
    );

    app.selection.selectedSessionId = 'sess-2';
    await tester.pump();
    expect(
      tester.widget<TextField>(composer).controller!.text,
      'second session draft',
    );
  });

  testWidgets('restores a persisted composer draft after app recreation', (
    WidgetTester tester,
  ) async {
    final FakeDaemonClient fake = FakeDaemonClient(
      eventDelay: const Duration(milliseconds: 1),
    );
    addTearDown(fake.dispose);
    final (AppData firstApp, _) = await pumpChat(tester, fake: fake);

    await tester.enterText(find.byType(TextField), 'survives app close');
    await firstApp.drafts.flush();
    await tester.pumpWidget(const SizedBox.shrink());
    firstApp.dispose();

    final AppData restoredApp = AppData()..registerClient('fake', fake);
    addTearDown(restoredApp.dispose);
    await restoredApp.drafts.init();
    await restoredApp.sessions.refresh('fake');
    final Project project = (await fake.listProjects()).first;
    final Session session = (await fake.listSessions()).first;
    restoredApp.selection
      ..selectedDaemonId = 'fake'
      ..selectedProjectId = project.id
      ..selectedSessionId = session.id;

    await tester.pumpWidget(
      AppScope(
        data: restoredApp,
        child: MaterialApp(
          theme: buildSpeedDialTheme(),
          home: const Scaffold(body: ChatPane()),
        ),
      ),
    );
    await tester.pump();

    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'survives app close',
    );

    await tester.tap(find.byTooltip('Send'));
    await tester.pump();
    await pumpUntil(
      tester,
      () => restoredApp.drafts.textFor('fake', session.id).isEmpty,
    );
    await restoredApp.drafts.flush();
    expect(restoredApp.drafts.textFor('fake', session.id), isEmpty);

    // Drain the fake daemon's scripted response timers.
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('fork action creates and selects history through that message', (
    WidgetTester tester,
  ) async {
    final FakeDaemonClient fake = FakeDaemonClient(
      eventDelay: const Duration(milliseconds: 1),
    );
    fake.seedHistory('sess-1', const <SessionEvent>[
      UserMessageEvent(text: 'Fork boundary'),
      AgentMessageChunkEvent(text: 'Excluded answer'),
      TurnCompleteEvent(stopReason: 'end_turn'),
    ]);
    final (AppData app, _) = await pumpChat(tester, fake: fake);
    await pumpUntil(
      tester,
      () => find.byKey(const ValueKey<String>('fork-message-1')).hasFound,
    );

    await tester.tap(find.byKey(const ValueKey<String>('fork-message-1')));
    await pumpUntil(tester, () => app.selection.selectedSessionId != 'sess-1');

    final String forkId = app.selection.selectedSessionId!;
    final Session? fork = app.sessions.byId(forkId);
    expect(fork, isNotNull);
    expect(fork!.title, 'Fork of Build the feature');
    final List<SessionEvent> history = (await fake.history(forkId)).events;
    expect(history, hasLength(1));
    expect((history.single as UserMessageEvent).text, 'Fork boundary');
    await pumpUntil(
      tester,
      () =>
          find.text('Fork boundary').evaluate().isNotEmpty &&
          find.text('Excluded answer').evaluate().isEmpty,
    );
    expect(find.text('Excluded answer'), findsNothing);
  });

  testWidgets('copy actions copy exact user and merged agent message text', (
    WidgetTester tester,
  ) async {
    final FakeDaemonClient fake = FakeDaemonClient(
      eventDelay: const Duration(milliseconds: 1),
    );
    fake.seedHistory('sess-1', const <SessionEvent>[
      UserMessageEvent(text: 'Copy this user message'),
      AgentMessageChunkEvent(text: 'Merged **agent** '),
      AgentMessageChunkEvent(text: 'message'),
      TurnCompleteEvent(stopReason: 'end_turn'),
    ]);
    await pumpChat(tester, fake: fake);
    await pumpUntil(
      tester,
      () =>
          find.byKey(const ValueKey<String>('copy-message-1')).hasFound &&
          find.byKey(const ValueKey<String>('copy-message-3')).hasFound,
    );

    final List<MethodCall> clipboardCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        clipboardCalls.add(call);
        return null;
      },
    );

    await tester.tap(find.byKey(const ValueKey<String>('copy-message-1')));
    await tester.pump();
    await tester.tap(find.text('Copy Markdown'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('copy-message-3')));
    await tester.pump();
    await tester.tap(find.text('Copy Markdown'));
    await tester.pump();

    final List<String> copied = clipboardCalls
        .where((MethodCall call) => call.method == 'Clipboard.setData')
        .map(
          (MethodCall call) =>
              (call.arguments! as Map<Object?, Object?>)['text']! as String,
        )
        .toList();
    expect(copied, <String>[
      'Copy this user message',
      'Merged **agent** message',
    ]);
    expect(find.byTooltip('Copied'), findsWidgets);
  });

  testWidgets('composer has no build or plan mode selector', (tester) async {
    await pumpChat(tester);
    expect(find.text('Build'), findsNothing);
    expect(find.text('Plan'), findsNothing);
    expect(find.byType(Composer), findsOneWidget);
  });

  testWidgets('with no session selected it shows the home pane', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester, selectSession: false);

    expect(find.byType(HomePane), findsOneWidget);
    expect(find.byType(ToolCallCard), findsNothing);
    expect(find.byType(PlanPanel), findsNothing);
  });

  testWidgets('history in flight shows a loading surface, never an empty '
      'session', (WidgetTester tester) async {
    final _GatedFake gated = _GatedFake();
    final String sessionId = (await gated.listSessions()).first.id;
    gated.seedHistory(sessionId, <SessionEvent>[
      UserMessageEvent(text: 'from disk'),
    ]);
    gated.blockHistory = true;

    await pumpChat(tester, fake: gated);
    await tester.pump();

    // While the fetch is held open the pane must not render as empty: a
    // placeholder conversation stands in, under its caption.
    final Finder skeleton = find.byKey(const Key('history-skeleton'));
    expect(skeleton, findsOneWidget);
    expect(find.text('Loading history…'), findsOneWidget);

    gated.blockHistory = false;
    gated.releaseHistory();
    await pumpUntil(tester, () => find.text('from disk').evaluate().isNotEmpty);
    expect(find.text('from disk'), findsOneWidget);
    // The conversation crossfades in over the placeholder, not cut to.
    expect(skeleton, findsOneWidget);
    await tester.pumpAndSettle();
    expect(skeleton, findsNothing);
    expect(find.text('Loading history…'), findsNothing);
  });

  testWidgets('a failed history load offers a retry that recovers', (
    WidgetTester tester,
  ) async {
    final _GatedFake gated = _GatedFake();
    final String sessionId = (await gated.listSessions()).first.id;
    gated.seedHistory(sessionId, <SessionEvent>[
      UserMessageEvent(text: 'from disk'),
    ]);
    gated.failHistory = true;

    await pumpChat(tester, fake: gated);
    await pumpUntil(
      tester,
      () => find.text('Could not load history').evaluate().isNotEmpty,
    );

    expect(find.text('Could not load history'), findsOneWidget);
    expect(find.byKey(const Key('history-retry')), findsOneWidget);
    expect(find.text('from disk'), findsNothing);

    // Daemon back: the retry button refetches and the content arrives.
    gated.failHistory = false;
    await tester.tap(find.byKey(const Key('history-retry')));
    await pumpUntil(tester, () => find.text('from disk').evaluate().isNotEmpty);
    expect(find.text('from disk'), findsOneWidget);
    // The conversation crossfades in over the cold placeholder.
    await tester.pumpAndSettle();
    expect(find.text('Could not load history'), findsNothing);
    expect(find.byKey(const Key('history-skeleton')), findsNothing);
  });

  testWidgets(
    'a resync after reconnect shows a catching-up strip until history '
    'lands',
    (WidgetTester tester) async {
      final _GatedFake gated = _GatedFake();
      final String sessionId = (await gated.listSessions()).first.id;
      gated.seedHistory(sessionId, <SessionEvent>[
        UserMessageEvent(text: 'from disk'),
      ]);
      await pumpChat(tester, fake: gated);
      await pumpUntil(
        tester,
        () => find.text('from disk').evaluate().isNotEmpty,
      );

      // Hold the resync's history refetch open: the pane must mark the
      // (stale) timeline as catching up instead of silently showing it.
      gated.blockHistory = true;
      gated.triggerResync();
      await pumpUntil(
        tester,
        () => find.text('Catching up…').evaluate().isNotEmpty,
      );
      expect(find.text('from disk'), findsOneWidget);
      // The agent carried on while this client was away.
      gated.seedHistory(sessionId, <SessionEvent>[
        const AgentMessageChunkEvent(text: 'missed while away'),
      ]);

      gated.blockHistory = false;
      gated.releaseHistory();
      final Finder missed = find.text('missed while away', findRichText: true);
      await pumpUntil(tester, () => missed.evaluate().isNotEmpty);
      // It rises into place; what showed before stays put.
      Finder riseOf(Finder content) => find.descendant(
        of: find.ancestor(of: content, matching: find.byType(ArrivalRise)),
        matching: find.byKey(const Key('arrival-rise')),
      );
      expect(riseOf(missed), findsOneWidget);
      expect(riseOf(find.text('from disk')), findsNothing);
      await pumpUntil(
        tester,
        () => find.text('Catching up…').evaluate().isEmpty,
      );
      expect(find.text('from disk'), findsOneWidget);
      await tester.pumpAndSettle();
    },
  );

  testWidgets('streaming fake events render markdown, tool card and plan', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester);

    // PROTOCOL.md: events only start flowing after `sessions.send` starts a
    // turn, so drive the composer (same path the other tests use).
    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await pumpUntil(
      tester,
      () => find
          .textContaining('Working on it', findRichText: true)
          .evaluate()
          .isNotEmpty,
    );

    // Drain the markdown settle/highlight timer so the test ends clean.
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 350));

    // Merged agent message chunks render as markdown body text.
    expect(
      find.textContaining('Working on it', findRichText: true),
      findsOneWidget,
    );
    // Tool call card (running -> completed via a second event) is a single card.
    expect(find.byType(ToolCallCard), findsOneWidget);
    // Plan event renders its checklist.
    expect(find.byType(PlanPanel), findsOneWidget);
    // Usage event surfaces in the composer footer.
    expect(find.text('Context 12k / 200k · 6.0%'), findsOneWidget);
    expect(find.text('≈ \$0.0021'), findsOneWidget);
  });

  testWidgets('live thinking streams on one line, then cools', (
    WidgetTester tester,
  ) async {
    // Slow script: the thought stays open long enough to inspect.
    final (AppData app, FakeDaemonClient _) = await pumpChat(
      tester,
      fake: FakeDaemonClient(eventDelay: const Duration(seconds: 30)),
    );
    final Finder hot = find.descendant(
      of: find.byType(ThoughtLine),
      matching: find.byType(HotToolIcon),
    );

    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    // The first thought delta lands after one eventDelay and runs on in the
    // line, its icon hot while the agent thinks.
    await pumpUntil(
      tester,
      () => find.textContaining('asked a question').evaluate().isNotEmpty,
      attempts: 5,
      step: const Duration(seconds: 31),
    );
    expect(find.byType(ThoughtLine), findsOneWidget);
    expect(hot, findsOneWidget);

    // Drain the rest of the scripted turn (~10 delays of 30 s).
    await pumpUntil(
      tester,
      () =>
          app.chat.statusOf(app.selection.selectedSessionId!) ==
          SessionStatus.idle,
      attempts: 20,
      step: const Duration(seconds: 31),
    );
    await tester.pump(const Duration(seconds: 1));

    // Settled: the line rests on how the thought ended, cooled.
    expect(find.textContaining('short demo response'), findsOneWidget);
    expect(hot, findsNothing);

    // Drain stream + settle timers so the test ends clean.
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('timeline text is selectable and copyable', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester);

    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await pumpUntil(
      tester,
      () => find
          .textContaining('Working on it', findRichText: true)
          .evaluate()
          .isNotEmpty,
    );
    // Let the markdown settle/highlight pass finish, then pump once more so
    // the re-parsed rows' selection containers have registered (selectAll in
    // the same frame as the rebuild would miss the code block's container).
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();

    final List<MethodCall> clipboardCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        clipboardCalls.add(call);
        return null;
      },
    );

    // The timeline wraps its ListView in one SelectionArea; the composer's
    // EditableText manages its own selection, so this is the only region.
    final SelectableRegionState region = tester.state<SelectableRegionState>(
      find.byType(SelectableRegion),
    );
    region.selectAll();
    // Copy the way SelectionArea's own Ctrl+C handling does: the region
    // registers a CopySelectionTextIntent action.
    final BuildContext textContext = tester.element(
      find.textContaining('Working on it', findRichText: true),
    );
    Actions.invoke(textContext, CopySelectionTextIntent.copy);

    final Iterable<MethodCall> writes = clipboardCalls.where(
      (MethodCall call) => call.method == 'Clipboard.setData',
    );
    expect(writes, hasLength(1));
    final String copied =
        (writes.single.arguments! as Map<Object?, Object?>)['text']! as String;
    expect(copied, contains('hello'));
    expect(copied, contains('Working on it'));
    expect(copied, contains('void main()'));
    expect(copied, contains('Done.'));
  });

  testWidgets('typing and Enter sends a message; user bubble appears', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester);

    await tester.enterText(find.byType(TextField), 'hello world');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    await pumpUntil(
      tester,
      () => find.text('hello world').evaluate().isNotEmpty,
    );
    expect(find.text('hello world'), findsOneWidget);

    // Drain stream + settle timers.
    await tester.pump(const Duration(seconds: 1));
  });

  for (final bool useButton in <bool>[false, true]) {
    testWidgets(
      'sending with ${useButton ? 'button' : 'Enter'} resumes following from history',
      (tester) async {
        final FakeDaemonClient fake = FakeDaemonClient(
          eventDelay: const Duration(milliseconds: 50),
        );
        final Session session = (await fake.listSessions()).first;
        fake.seedHistory(session.id, <SessionEvent>[
          for (int i = 0; i < 60; i++)
            UserMessageEvent(text: 'Earlier message $i'),
        ]);
        final (AppData app, _) = await pumpChat(tester, fake: fake);
        addTearDown(app.dispose);
        await tester.pumpAndSettle();
        final ScrollPosition position = tester
            .widget<CustomScrollView>(find.byKey(const Key('chat-timeline')))
            .controller!
            .position;
        await tester.drag(
          find.byKey(const Key('chat-timeline')),
          const Offset(0, 450),
        );
        await tester.pumpAndSettle();
        expect(position.pixels - position.minScrollExtent, greaterThan(100));
        await tester.enterText(find.byType(TextField), 'My new message');
        await tester.pump();
        if (useButton) {
          await tester.tap(find.byIcon(Icons.send));
        } else {
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        }
        await tester.pump();
        await pumpUntil(
          tester,
          () => find.text('My new message').hitTestable().evaluate().isNotEmpty,
        );
        expect(find.text('My new message').hitTestable(), findsOneWidget);
        expect(position.pixels, closeTo(position.minScrollExtent, 0.1));
        // The jump button sinks away instead of vanishing.
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byTooltip('Jump to latest event'), findsNothing);
        await tester.pump(const Duration(seconds: 1));
        expect(position.pixels, closeTo(position.minScrollExtent, 0.1));
      },
    );
  }

  testWidgets('a sent message bakes in place, then pops when echoed', (
    WidgetTester tester,
  ) async {
    final (AppData app, _) = await pumpChat(
      tester,
      fake: FakeDaemonClient(
        eventDelay: const Duration(milliseconds: 1),
        sendLatency: const Duration(seconds: 2),
      ),
    );
    final String sessionId = app.selection.selectedSessionId!;

    await tester.enterText(find.byType(TextField), 'bake me');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // In flight: shown at once under the oven glint while the flame
    // preheats.
    expect(find.byKey(const Key('baking-bubble')), findsOneWidget);
    expect(find.text('bake me'), findsOneWidget);
    expect(find.text('Preheating…'), findsOneWidget);
    expect(find.byKey(const Key('delivered-pop')), findsNothing);

    // A follow-up waits for the first message to land.
    await tester.enterText(find.byType(TextField), 'and another');
    await tester.pump();
    final IconButton send = tester.widget(
      find.widgetWithIcon(IconButton, Icons.send),
    );
    expect(send.onPressed, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'and another',
    );

    // The echo replaces the baking bubble in place with the persisted row.
    await pumpUntil(
      tester,
      () => find.byKey(const Key('delivered-pop')).evaluate().isNotEmpty,
      step: const Duration(milliseconds: 50),
    );
    expect(find.byKey(const Key('baking-bubble')), findsNothing);
    expect(find.text('bake me'), findsOneWidget);
    expect(app.chat.outgoingFor(sessionId), isEmpty);

    // The turn plays out and the flame goes out.
    await pumpUntil(
      tester,
      () => app.chat.statusOf(sessionId) == SessionStatus.idle,
    );
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const Key('turn-flame')), findsNothing);
  });

  testWidgets('new events below flare the jump button; older pages do not', (
    WidgetTester tester,
  ) async {
    final FakeDaemonClient fake = FakeDaemonClient(
      eventDelay: const Duration(milliseconds: 1),
    );
    final Session session = (await fake.listSessions()).first;
    fake.seedHistory(session.id, <SessionEvent>[
      for (int i = 0; i < 560; i++) UserMessageEvent(text: 'Earlier $i'),
    ]);
    final (AppData app, _) = await pumpChat(tester, fake: fake);
    addTearDown(app.dispose);
    await tester.pumpAndSettle();
    final Finder flames = find.byKey(const Key('latest-flames'));

    // Reading back far enough loads an older page at the top: no flare.
    final ScrollPosition position = tester
        .widget<CustomScrollView>(find.byKey(const Key('chat-timeline')))
        .controller!
        .position;
    position.jumpTo(position.maxScrollExtent);
    await pumpUntil(tester, () => !app.chat.hasOlderHistory(session.id));
    await tester.pumpAndSettle();
    expect(app.chat.eventsFor(session.id), hasLength(560));
    expect(find.byTooltip('Jump to latest event'), findsOneWidget);
    expect(flames, findsNothing);

    // Output arriving at the live end does.
    fake.emitBackgroundEvent(
      session.id,
      const AgentMessageChunkEvent(text: 'Meanwhile…', messageId: 'later'),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(flames, findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(flames, findsNothing);
  });

  testWidgets('a turn on a daemon out of reach shows still, not cooking', (
    WidgetTester tester,
  ) async {
    final (AppData app, _) = await pumpChat(
      tester,
      eventDelay: const Duration(seconds: 2),
    );
    final String sessionId = app.selection.selectedSessionId!;
    await app.connections.addEndpoint(
      id: 'fake',
      name: 'Fake daemon',
      url: 'fake://local',
      token: '',
    );
    app.connections.setStatus('fake', ConnectionStatus.connected);

    await tester.enterText(find.byType(TextField), 'start');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpUntil(
      tester,
      () => app.chat.statusOf(sessionId) == SessionStatus.running,
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('Preheating…'), findsOneWidget);

    // The daemon drops: the turn's real state is unknown, so nothing burns.
    app.connections.setStatus('fake', ConnectionStatus.reconnecting);
    await tester.pumpAndSettle();
    expect(find.text('Reconnecting…'), findsOneWidget);
    expect(find.text('Preheating…'), findsNothing);

    app.connections.setStatus('fake', ConnectionStatus.connected);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Preheating…'), findsOneWidget);
    expect(tester.hasRunningAnimations, isTrue);

    // Drain the scripted turn so no timers outlive the test.
    await pumpUntil(
      tester,
      () => app.chat.statusOf(sessionId) == SessionStatus.idle,
      attempts: 40,
      step: const Duration(seconds: 1),
    );
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a tool call cooks while it runs, cooling when out of reach', (
    WidgetTester tester,
  ) async {
    final (AppData app, _) = await pumpChat(
      tester,
      fake: FakeDaemonClient(
        eventDelay: const Duration(milliseconds: 1),
        toolDuration: const Duration(seconds: 6),
      ),
    );
    final String sessionId = app.selection.selectedSessionId!;
    await app.connections.addEndpoint(
      id: 'fake',
      name: 'Fake daemon',
      url: 'fake://local',
      token: '',
    );
    app.connections.setStatus('fake', ConnectionStatus.connected);
    final Finder heat = find.byKey(
      const ValueKey<String>('tool-heat-tc-exec-1'),
    );

    await tester.enterText(find.byType(TextField), 'run the tests');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpUntil(tester, () => heat.evaluate().isNotEmpty);
    expect(heat, findsOneWidget);
    // The call's description types itself out.
    expect(find.text('Run tests'), findsNothing);
    await pumpUntil(tester, () => find.text('Run tests').evaluate().isNotEmpty);
    expect(find.text('Run tests'), findsOneWidget);

    // Whether it is still going is unknown while the daemon is away.
    app.connections.setStatus('fake', ConnectionStatus.reconnecting);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(heat, findsNothing);
    app.connections.setStatus('fake', ConnectionStatus.connected);
    await tester.pump();
    expect(heat, findsOneWidget);

    // Done: it cools along with the turn.
    await pumpUntil(
      tester,
      () => app.chat.statusOf(sessionId) == SessionStatus.idle,
      attempts: 20,
      step: const Duration(seconds: 1),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(heat, findsNothing);
    expect(find.text('Run tests'), findsOneWidget);
  });

  testWidgets('reduced motion holds the oven still', (
    WidgetTester tester,
  ) async {
    final (AppData app, _) = await pumpChat(
      tester,
      eventDelay: const Duration(seconds: 2),
    );
    final String sessionId = app.selection.selectedSessionId!;
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'no motion');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpUntil(
      tester,
      () => app.chat.statusOf(sessionId) == SessionStatus.running,
    );

    // The turn is still running, yet nothing keeps scheduling frames.
    await tester.pumpAndSettle();
    expect(app.chat.statusOf(sessionId), SessionStatus.running);
    expect(find.byKey(const Key('turn-flame')), findsOneWidget);
    expect(find.text('Preheating…'), findsOneWidget);

    // Drain the scripted turn so no timers outlive the test.
    await pumpUntil(
      tester,
      () => app.chat.statusOf(sessionId) == SessionStatus.idle,
      attempts: 40,
      step: const Duration(seconds: 1),
    );
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('Shift+Enter inserts a newline instead of sending', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester);

    await tester.enterText(find.byType(TextField), 'line one');
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();

    final TextField field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, 'line one\n');
    // The newline landed in the field; nothing was sent — the exact text
    // appears only in the field itself, not as an extra user bubble.
    expect(find.text('line one\n'), findsOneWidget);

    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('stop button shows while running and cancels back to idle', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester, eventDelay: const Duration(milliseconds: 50));

    await tester.enterText(find.byType(TextField), 'run this');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    // Wait for the session to enter running (stop icon replaces send).
    await pumpUntil(
      tester,
      () => find.byIcon(Icons.stop_circle_outlined).evaluate().isNotEmpty,
      attempts: 50,
    );
    expect(find.byIcon(Icons.stop_circle_outlined), findsOneWidget);

    await tester.tap(find.byIcon(Icons.stop_circle_outlined));
    await tester.pump();

    await pumpUntil(
      tester,
      () => find.byIcon(Icons.stop_circle_outlined).evaluate().isEmpty,
    );
    expect(find.byIcon(Icons.stop_circle_outlined), findsNothing);
    expect(find.byIcon(Icons.send), findsOneWidget);

    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('permission script shows banner; allow resolves the request', (
    WidgetTester tester,
  ) async {
    final (AppData app, _) = await pumpChat(
      tester,
      eventDelay: const Duration(milliseconds: 10),
    );

    await tester.enterText(find.byType(TextField), 'permission please');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    await pumpUntil(
      tester,
      () => find.byType(PermissionBanner).evaluate().isNotEmpty,
    );
    expect(find.byType(PermissionBanner), findsOneWidget);

    // Allow options are the banner's FilledButtons (rejects are outlined).
    await tester.tap(find.byType(FilledButton).first, warnIfMissed: false);
    await tester.pump();

    await pumpUntil(
      tester,
      () => find.byType(PermissionBanner).evaluate().isEmpty,
    );
    expect(find.byType(PermissionBanner), findsNothing);

    // Turn completed: observed status back to idle (lands at turnComplete,
    // a beat after the banner hides on permissionResolved).
    final String sessionId =
        (await app.clientFor('fake').listSessions()).first.id;
    await pumpUntil(
      tester,
      () => app.chat.statusOf(sessionId) == SessionStatus.idle,
    );
    expect(app.chat.statusOf(sessionId), SessionStatus.idle);

    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('send failure shows a toast and restores the composer text', (
    WidgetTester tester,
  ) async {
    final FakeDaemonClient fake = _FailingSendFake();
    final Session session = (await fake.listSessions()).first;
    fake.seedHistory(session.id, <SessionEvent>[
      for (int i = 0; i < 60; i++) UserMessageEvent(text: 'Earlier message $i'),
    ]);
    await pumpChat(tester, fake: fake);
    await tester.pumpAndSettle();
    final ScrollPosition position = tester
        .widget<CustomScrollView>(find.byKey(const Key('chat-timeline')))
        .controller!
        .position;
    await tester.drag(
      find.byKey(const Key('chat-timeline')),
      const Offset(0, 450),
    );
    await tester.pumpAndSettle();
    final double readingOffset = position.pixels;

    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    await pumpUntil(
      tester,
      () => find.byKey(const Key('toast')).evaluate().isNotEmpty,
    );
    // DaemonError surfaced as a toast...
    expect(find.text('a turn is already running'), findsOneWidget);
    expect(position.pixels, closeTo(readingOffset, 0.1));
    // ...the optimistic bubble is gone and the flame is out again...
    expect(find.byKey(const Key('baking-bubble')), findsNothing);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const Key('turn-flame')), findsNothing);
    // ...and the draft was restored into the field.
    final TextField field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, 'hello');
    expect(find.byIcon(Icons.send), findsOneWidget); // send re-enabled

    // Let the toast auto-dismiss timer fire so the test ends clean.
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('a connection drop on send shows a reconnecting notice, not '
      'the raw socket error', (WidgetTester tester) async {
    await pumpChat(tester, fake: _DroppedConnectionFake());

    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    await pumpUntil(
      tester,
      () => find.byKey(const Key('toast')).evaluate().isNotEmpty,
    );
    // The drop self-heals (auto-reconnect + resync): transient copy only.
    expect(find.text(kConnectionLostMessage), findsOneWidget);
    expect(find.text('peer closed'), findsNothing);
    // The draft is still restored: the daemon may never have received it.
    final TextField field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, 'hello');

    // Let the toast auto-dismiss timer fire so the test ends clean.
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'connection drop after daemon accepted send clears restored draft on resync',
    (WidgetTester tester) async {
      final _AcceptedThenDroppedFake fake = _AcceptedThenDroppedFake();
      final (AppData app, _) = await pumpChat(tester, fake: fake);
      final Session session = (await fake.listSessions()).first;
      await tester.pumpAndSettle();

      const String text = '4.1 also needs a from tag';
      await tester.enterText(find.byType(TextField), text);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      await pumpUntil(
        tester,
        () => find.byKey(const Key('toast')).evaluate().isNotEmpty,
      );
      expect(find.text(kConnectionLostMessage), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        text,
      );

      // Reconnect + resync discovers the persisted userMessage on the daemon.
      fake.triggerResync();
      await tester.pumpAndSettle();
      await app.drafts.flush();

      // The message is in the timeline, the composer & draft are cleared, and
      // the stale connection-lost toast is dismissed.
      expect(find.text(text), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(app.drafts.textFor('fake', session.id), isEmpty);
      expect(find.text(kConnectionLostMessage), findsNothing);
    },
  );

  testWidgets(
    'slow-waking session clears restored draft when live userMessage arrives after resync',
    (WidgetTester tester) async {
      final _DelayedAcceptDroppedFake fake = _DelayedAcceptDroppedFake();
      final (AppData app, _) = await pumpChat(tester, fake: fake);
      final Session session = (await fake.listSessions()).first;
      await tester.pumpAndSettle();

      const String text = 'Wake up and check logomark';
      await tester.enterText(find.byType(TextField), text);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      await pumpUntil(
        tester,
        () => find.byKey(const Key('toast')).evaluate().isNotEmpty,
      );
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        text,
      );

      // Reconnect resync runs while the daemon is still waking the session:
      // history does not contain the message yet, so the draft stays safe.
      fake.triggerResync();
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        text,
      );

      // Daemon finishes waking and broadcasts the live userMessage.
      fake.deliverDelayedLive(session.id, text);
      await tester.pumpAndSettle();
      await app.drafts.flush();

      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(app.drafts.textFor('fake', session.id), isEmpty);
    },
  );

  testWidgets(
    'live echo before connection drop does not restore draft or show error toast',
    (WidgetTester tester) async {
      final _EchoBeforeDropFake fake = _EchoBeforeDropFake();
      final (AppData app, _) = await pumpChat(tester, fake: fake);
      final Session session = (await fake.listSessions()).first;
      await tester.pumpAndSettle();

      const String text = 'Echoed before close';
      await tester.enterText(find.byType(TextField), text);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      await app.drafts.flush();

      expect(find.byKey(const Key('toast')), findsNothing);
      expect(find.text(text), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(app.drafts.textFor('fake', session.id), isEmpty);
    },
  );

  testWidgets(
    'connection drop when daemon never received message keeps restored draft after resync',
    (WidgetTester tester) async {
      final _DroppedConnectionFake fake = _DroppedConnectionFake();
      final (AppData app, _) = await pumpChat(tester, fake: fake);
      final Session session = (await fake.listSessions()).first;
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'never arrived');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      await pumpUntil(
        tester,
        () => find.byKey(const Key('toast')).evaluate().isNotEmpty,
      );
      fake.triggerResync();
      await tester.pumpAndSettle();

      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'never arrived',
      );
      expect(app.drafts.textFor('fake', session.id), 'never arrived');

      await tester.pump(const Duration(seconds: 8));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'editing a restored draft before resync preserves the user edits',
    (WidgetTester tester) async {
      final _AcceptedThenDroppedFake fake = _AcceptedThenDroppedFake();
      final (AppData app, _) = await pumpChat(tester, fake: fake);
      final Session session = (await fake.listSessions()).first;
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'initial text');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      await pumpUntil(
        tester,
        () => find.byKey(const Key('toast')).evaluate().isNotEmpty,
      );
      // User edits the restored draft before resync lands.
      await tester.enterText(
        find.byType(TextField),
        'initial text with follow-up',
      );
      await tester.pump();

      fake.triggerResync();
      await tester.pumpAndSettle();
      await app.drafts.flush();

      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'initial text with follow-up',
      );
      expect(
        app.drafts.textFor('fake', session.id),
        'initial text with follow-up',
      );

      await tester.pump(const Duration(seconds: 8));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'app recreation after in-flight send accepted by daemon clears persisted draft '
    'but keeps ordinary unsent drafts',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final _HungAcceptedSendFake fake = _HungAcceptedSendFake();
      final Session session = (await fake.listSessions()).first;
      fake.seedHistory(session.id, const <SessionEvent>[
        UserMessageEvent(text: 'yes'),
      ]);

      final (AppData firstApp, _) = await pumpChat(tester, fake: fake);
      await tester.pumpAndSettle();

      const String sentText = 'sent right before app kill';
      await tester.enterText(find.byType(TextField), sentText);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await firstApp.drafts.flush();

      // App is killed before the RPC response arrives, while the daemon
      // persisted the userMessage.
      await tester.pumpWidget(const SizedBox.shrink());
      firstApp.dispose();

      final AppData restartedApp = AppData()..registerClient('fake', fake);
      addTearDown(restartedApp.dispose);
      await restartedApp.drafts.init();
      await restartedApp.sessions.refresh('fake');
      final List<Project> projects = await fake.listProjects();
      restartedApp.selection
        ..selectedDaemonId = 'fake'
        ..selectedProjectId = projects.first.id
        ..selectedSessionId = session.id;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          home: AppScope(
            data: restartedApp,
            child: const Scaffold(body: ChatPane()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await restartedApp.drafts.flush();

      expect(find.text(sentText), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(restartedApp.drafts.textFor('fake', session.id), isEmpty);

      // Typing a fresh draft matching an earlier message ("yes") must NOT be
      // cleared on resync because it was never sent.
      await tester.enterText(find.byType(TextField), 'yes');
      await tester.pump();
      await restartedApp.drafts.flush();
      fake.triggerResync();
      await tester.pumpAndSettle();

      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'yes',
      );
      expect(restartedApp.drafts.textFor('fake', session.id), 'yes');
    },
  );

  testWidgets(
    'connection drop on queued send clears restored draft when resync loads queue',
    (WidgetTester tester) async {
      final _QueuedThenDroppedFake fake = _QueuedThenDroppedFake();
      final (AppData app, _) = await pumpChat(tester, fake: fake);
      final Session session = (await fake.listSessions()).first;
      await tester.pumpAndSettle();

      // Put the session into running state so Composer queues the message.
      fake.markRunning(session.id);
      await tester.pump();

      const String queuedText = 'follow up after current turn';
      await tester.enterText(find.byType(TextField), queuedText);
      await tester.pump();
      await tester.tap(find.byKey(const Key('composer-queue')));
      await tester.pump();

      await pumpUntil(
        tester,
        () => find.byKey(const Key('toast')).evaluate().isNotEmpty,
      );
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        queuedText,
      );

      // Reconnect resync refreshes the queue and sees the newly queued item.
      // Session is running (continuous flame animation), so pump rather than
      // pumpAndSettle.
      fake.triggerResync();
      await pumpUntil(
        tester,
        () => tester
            .widget<TextField>(find.byType(TextField))
            .controller!
            .text
            .isEmpty,
      );
      await pumpUntil(
        tester,
        () => find.text(kConnectionLostMessage).evaluate().isEmpty,
      );
      await app.drafts.flush();

      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(app.drafts.textFor('fake', session.id), isEmpty);
      expect(find.text(kConnectionLostMessage), findsNothing);
    },
  );
  final Uint8List pngBytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhf'
    'DwAChwGA60e6kgAAAABJRU5ErkJggg==',
  );

  testWidgets('pasting an image stages and sends a PNG attachment', (
    WidgetTester tester,
  ) async {
    String? sentText;
    List<OutgoingAttachment>? sentAttachments;
    await pumpComposer(
      tester,
      picker: () async => const <({String name, Uint8List bytes})>[],
      clipboardImageReader: () async => pngBytes,
      onSend: (String text, List<OutgoingAttachment> attachments) async {
        sentText = text;
        sentAttachments = attachments;
      },
    );

    await tester.tap(find.byType(TextField));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    expect(find.byType(Image), findsOneWidget);
    expect(find.byTooltip('Remove'), findsOneWidget);
    expect(
      tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.send))
          .onPressed,
      isNotNull,
    );

    await tester.tap(find.byTooltip('Send'));
    await tester.pump();

    expect(sentText, isEmpty);
    expect(sentAttachments, hasLength(1));
    expect(sentAttachments!.single.name, 'pasted-image.png');
    expect(sentAttachments!.single.mimeType, 'image/png');
    expect(sentAttachments!.single.data, base64Encode(pngBytes));
    expect(find.byTooltip('Remove'), findsNothing);
  });

  /// A 2x2 24-bit BMP, the format Windows puts on the clipboard.
  Uint8List bmpBytes() {
    final ByteData data = ByteData(70);
    data
      ..setUint8(0, 0x42)
      ..setUint8(1, 0x4d)
      ..setUint32(2, 70, Endian.little) // file size
      ..setUint32(10, 54, Endian.little) // pixel data offset
      ..setUint32(14, 40, Endian.little) // BITMAPINFOHEADER
      ..setInt32(18, 2, Endian.little) // width
      ..setInt32(22, 2, Endian.little) // height
      ..setUint16(26, 1, Endian.little) // planes
      ..setUint16(28, 24, Endian.little) // bits per pixel
      ..setUint32(34, 16, Endian.little); // image size
    // Two rows of two BGR pixels, each padded to 8 bytes.
    for (int i = 54; i < 70; i++) {
      data.setUint8(i, 0x80);
    }
    return data.buffer.asUint8List();
  }

  Future<List<OutgoingAttachment>?> pasteAndSend(
    WidgetTester tester,
    Uint8List clipboard,
  ) async {
    List<OutgoingAttachment>? sent;
    await pumpComposer(
      tester,
      picker: () async => const <({String name, Uint8List bytes})>[],
      clipboardImageReader: () async => clipboard,
      onSend: (String text, List<OutgoingAttachment> attachments) async {
        sent = attachments;
      },
    );
    await tester.tap(find.byType(TextField));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    // Decoding and PNG encoding run on real engine threads.
    for (
      int i = 0;
      i < 20 && find.byTooltip('Remove').evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();
    return sent;
  }

  testWidgets('a pasted BMP is re-encoded as PNG', (WidgetTester tester) async {
    final List<OutgoingAttachment>? sent = await pasteAndSend(
      tester,
      bmpBytes(),
    );
    expect(sent, hasLength(1));
    expect(sent!.single.name, 'pasted-image.png');
    expect(sent.single.mimeType, 'image/png');
    final Uint8List png = base64Decode(sent.single.data!);
    expect(png.sublist(0, 4), <int>[0x89, 0x50, 0x4e, 0x47]);
  });

  testWidgets('an undecodable BMP is attached unchanged', (
    WidgetTester tester,
  ) async {
    final Uint8List broken = Uint8List.fromList(<int>[0x42, 0x4d, 1, 2, 3]);
    final List<OutgoingAttachment>? sent = await pasteAndSend(tester, broken);
    expect(sent, hasLength(1));
    expect(sent!.single.name, 'pasted-image.bmp');
    expect(sent.single.mimeType, 'image/bmp');
    expect(sent.single.data, base64Encode(broken));
  });

  testWidgets('text paste still uses the TextField default action', (
    WidgetTester tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.getData') {
          return <String, Object?>{'text': 'pasted text'};
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await pumpComposer(
      tester,
      picker: () async => const <({String name, Uint8List bytes})>[],
      clipboardImageReader: () async => null,
    );

    await tester.tap(find.byType(TextField));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.pump();

    final TextField field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, 'pasted text');
    expect(find.byTooltip('Remove'), findsNothing);
  });

  testWidgets('keyboard rich content stages an image attachment', (
    WidgetTester tester,
  ) async {
    List<OutgoingAttachment>? sentAttachments;
    await pumpComposer(
      tester,
      picker: () async => const <({String name, Uint8List bytes})>[],
      clipboardImageReader: () async => null,
      onSend: (String text, List<OutgoingAttachment> attachments) async {
        sentAttachments = attachments;
      },
    );

    final TextField field = tester.widget<TextField>(find.byType(TextField));
    field.contentInsertionConfiguration!.onContentInserted(
      KeyboardInsertedContent(
        mimeType: 'image/jpeg',
        uri: 'content://clipboard/image',
        data: pngBytes,
      ),
    );
    await tester.pump();
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();

    expect(sentAttachments, hasLength(1));
    expect(sentAttachments!.single.name, 'pasted-image.png');
    expect(sentAttachments!.single.mimeType, 'image/png');
  });

  testWidgets('attach button stages chips including an image thumbnail', (
    WidgetTester tester,
  ) async {
    await pumpComposer(
      tester,
      picker: () async => <({String name, Uint8List bytes})>[
        (name: 'shot.png', bytes: pngBytes),
        (name: 'notes.txt', bytes: Uint8List.fromList(<int>[104, 105])),
      ],
    );

    expect(find.byIcon(Icons.attach_file), findsOneWidget);
    // Send disabled with no draft (no text, no attachments).
    IconButton send = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.send),
    );
    expect(send.onPressed, isNull);

    await tester.tap(find.byIcon(Icons.attach_file));
    await tester.pump();

    // Image chip renders a decoded thumbnail; the text file renders a name
    // chip; each has a remove affordance.
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('notes.txt'), findsOneWidget);
    expect(find.byTooltip('Remove'), findsNWidgets(2));

    // Attachments alone (still no text) enable send.
    send = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.send),
    );
    expect(send.onPressed, isNotNull);
    final TextField field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, isEmpty);
  });

  testWidgets('removing a staged chip drops it and re-disables send', (
    WidgetTester tester,
  ) async {
    await pumpComposer(
      tester,
      picker: () async => <({String name, Uint8List bytes})>[
        (name: 'one.txt', bytes: Uint8List.fromList(<int>[1])),
        (name: 'two.txt', bytes: Uint8List.fromList(<int>[2])),
      ],
    );

    await tester.tap(find.byIcon(Icons.attach_file));
    await tester.pump();
    expect(find.byTooltip('Remove'), findsNWidgets(2));

    // Remove the second chip.
    await tester.tap(find.byTooltip('Remove').last);
    await tester.pump();
    expect(find.text('two.txt'), findsNothing);
    expect(find.text('one.txt'), findsOneWidget);
    expect(find.byTooltip('Remove'), findsOneWidget);

    // Remove the last one: no chips, send disabled again.
    await tester.tap(find.byTooltip('Remove'));
    await tester.pump();
    expect(find.byTooltip('Remove'), findsNothing);
    final IconButton send = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.send),
    );
    expect(send.onPressed, isNull);
  });

  testWidgets('send with empty text and an attachment delivers attachments and '
      'clears the chips', (WidgetTester tester) async {
    String? sentText;
    List<OutgoingAttachment>? sentAttachments;
    await pumpComposer(
      tester,
      picker: () async => <({String name, Uint8List bytes})>[
        (name: 'notes.txt', bytes: Uint8List.fromList(<int>[104, 105])),
      ],
      onSend: (String text, List<OutgoingAttachment> attachments) async {
        sentText = text;
        sentAttachments = attachments;
      },
    );

    await tester.tap(find.byIcon(Icons.attach_file));
    await tester.pump();

    await tester.tap(find.byTooltip('Send'));
    await tester.pump();

    // The daemon-facing payload: name, mime type, base64 data; empty text.
    expect(sentText, isEmpty);
    expect(sentAttachments, hasLength(1));
    final OutgoingAttachment sent = sentAttachments!.single;
    expect(sent.name, 'notes.txt');
    expect(sent.mimeType, 'text/plain');
    expect(sent.data, 'aGk='); // base64 of [104, 105]

    // Chips cleared, field still empty, send disabled again.
    expect(find.byTooltip('Remove'), findsNothing);
    expect(find.text('notes.txt'), findsNothing);
    final IconButton send = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.send),
    );
    expect(send.onPressed, isNull);
  });

  testWidgets('a failed send restores both the text and the attachments', (
    WidgetTester tester,
  ) async {
    await pumpComposer(
      tester,
      picker: () async => <({String name, Uint8List bytes})>[
        (name: 'notes.txt', bytes: Uint8List.fromList(<int>[104, 105])),
      ],
      onSend: (String text, List<OutgoingAttachment> attachments) async {
        throw const DaemonError(kErrConflict, 'a turn is already running');
      },
    );

    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.attach_file));
    await tester.pump();

    await tester.tap(find.byTooltip('Send'));
    await tester.pump();
    await tester.pump();

    // Both halves of the draft are back: text in the field, chip restored.
    final TextField field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, 'hello');
    expect(find.text('notes.txt'), findsOneWidget);
    expect(find.byTooltip('Remove'), findsOneWidget);
    // Send is re-enabled (text restored).
    expect(find.byIcon(Icons.send), findsOneWidget);
  });

  testWidgets('a user message with attachments renders file chips and an image '
      'thumbnail from readAttachment', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final FakeDaemonClient fake = FakeDaemonClient(
      eventDelay: const Duration(milliseconds: 1),
    );
    final Session session = (await fake.listSessions()).first;
    // Seed a completed turn whose user message carries both an image and a
    // text file; the fake stores the payloads for attachments.read.
    await fake.sendMessage(
      session.id,
      'look at these',
      attachments: <OutgoingAttachment>[
        OutgoingAttachment(
          name: 'shot.png',
          mimeType: 'image/png',
          data: base64Encode(pngBytes),
        ),
        OutgoingAttachment(
          name: 'notes.txt',
          mimeType: 'text/plain',
          data: base64Encode(Uint8List.fromList(<int>[104, 105])),
        ),
      ],
    );
    await tester.pump(const Duration(seconds: 1)); // run the scripted turn

    await pumpChat(tester, fake: fake);
    await pumpUntil(
      tester,
      () => find.text('look at these').evaluate().isNotEmpty,
    );
    expect(find.text('look at these'), findsOneWidget);

    // Non-image attachment renders its compact icon+name+size row.
    expect(find.text('notes.txt'), findsOneWidget);
    expect(find.text('2 B'), findsOneWidget);

    // Image thumbnail arrives once readAttachment resolves and decodes.
    await pumpUntil(tester, () => find.byType(Image).evaluate().isNotEmpty);
    expect(find.byType(Image), findsOneWidget);

    // Drain stream + settle timers so the test ends clean.
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 350));
  });

  testWidgets('an MCP image event renders its persisted attachment', (
    WidgetTester tester,
  ) async {
    const Attachment attachment = Attachment(
      id: 'mcp-image',
      name: 'analysis.png',
      mimeType: 'image/png',
      size: 70,
    );
    tester.view.physicalSize = const Size(800, 600);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: Timeline(
            items: deriveTimelineItems(<SessionEvent>[
              const ImageEvent(attachment: attachment, seq: 1),
            ]),
            attachmentLoader: (String attachmentId) async => AttachmentData(
              id: attachmentId,
              name: attachment.name,
              mimeType: attachment.mimeType,
              size: pngBytes.length,
              data: base64Encode(pngBytes),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(Image), findsOneWidget);
    expect(find.text('analysis.png'), findsOneWidget);
  });

  testWidgets('a session with thinking levels lists exactly the advertised '
      'options', (WidgetTester tester) async {
    // Default pumpChat selects sess-1, which advertises the five omp levels.
    await pumpChat(tester);

    // The selector starts showing the current level (max), capitalized.
    expect(thinkingDropdown(), findsOneWidget);
    expect(find.text('Max'), findsOneWidget);

    // Open the selector: every advertised level appears, and nothing else.
    await tester.tap(thinkingDropdown());
    await tester.pumpAndSettle();
    for (final String label in <String>['Off', 'Auto', 'Low', 'High', 'Max']) {
      expect(
        find.text(label).evaluate(),
        isNotEmpty,
        reason: 'expected "$label" in the thinking dropdown',
      );
    }
    expect(find.text('Thinking'), findsNothing);

    // Close the menu so the test ends clean.
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
  });

  testWidgets('selecting a thinking level calls through and updates the UI', (
    WidgetTester tester,
  ) async {
    final (AppData _, FakeDaemonClient fake) = await pumpChat(tester);

    await tester.tap(thinkingDropdown());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Low').last);
    await tester.pumpAndSettle();

    // The fake client's session reflects the choice…
    final Session updated = (await fake.listSessions()).firstWhere(
      (Session s) => s.id == 'sess-1',
    );
    expect(updated.thinkingLevel, 'low');
    expect(updated.thinkingLevels, const <String>[
      'off',
      'auto',
      'low',
      'high',
      'max',
    ]);

    // …and the closed dropdown button now shows the new level.
    expect(thinkingDropdown(), findsOneWidget);
    expect(find.text('Low'), findsOneWidget);
    expect(find.text('Max'), findsNothing);
  });

  testWidgets('a session without advertised options renders no selectors', (
    WidgetTester tester,
  ) async {
    final (AppData app, _) = await pumpChat(tester);

    // sess-2 keeps the defaults (no advertised thinking levels or models).
    app.selection
      ..selectedProjectId = 'proj-demo'
      ..selectedSessionId = 'sess-2';
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.byType(DropdownButton<String>), findsNothing);
    expect(find.byTooltip('Model'), findsNothing);
    expect(
      find.text('omp-default'),
      findsNothing,
      reason: 'no static model text either — model is null',
    );
  });

  testWidgets('a session with models lists exactly the advertised ids', (
    WidgetTester tester,
  ) async {
    // Default pumpChat selects sess-1, which advertises three omp models.
    await pumpChat(tester);

    // The selector starts showing the current id, raw (no capitalization).
    expect(modelPicker(), findsOneWidget);
    expect(find.text('omp-default'), findsOneWidget);

    // Open the picker: every advertised id appears, and nothing else.
    await tester.tap(modelPicker());
    await tester.pumpAndSettle();
    for (final String id in <String>['omp-default', 'kimi-k3', 'gpt-5.2']) {
      expect(
        find.text(id).evaluate(),
        isNotEmpty,
        reason: 'expected "$id" in the model picker',
      );
    }
    expect(
      find.text('omp-fast'),
      findsNothing,
      reason: 'only advertised ids, not the provider\'s full list',
    );
    expect(find.text('claude-sonnet'), findsNothing);

    // Close the picker so the test ends clean.
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
  });

  testWidgets('selecting a model calls through and updates the UI', (
    WidgetTester tester,
  ) async {
    final (AppData _, FakeDaemonClient fake) = await pumpChat(tester);

    await tester.tap(modelPicker());
    await tester.pumpAndSettle();
    await tester.tap(find.text('kimi-k3').last);
    await tester.pumpAndSettle();

    // The fake client's session reflects the choice…
    final Session updated = (await fake.listSessions()).firstWhere(
      (Session s) => s.id == 'sess-1',
    );
    expect(updated.model, 'kimi-k3');
    expect(updated.models, const <String>['omp-default', 'kimi-k3', 'gpt-5.2']);

    // …and the closed picker button now shows the new id.
    expect(modelPicker(), findsOneWidget);
    expect(find.text('kimi-k3'), findsOneWidget);
    expect(find.text('omp-default'), findsNothing);
  });

  testWidgets('the picker searches; Enter picks, Escape keeps the current', (
    WidgetTester tester,
  ) async {
    final (AppData _, FakeDaemonClient fake) = await pumpChat(tester);
    final Finder queryField = find.byKey(const Key('model-picker-query'));

    // Typing filters, case-insensitively.
    await tester.tap(modelPicker());
    await tester.pumpAndSettle();
    await tester.enterText(queryField, 'KIMI');
    await tester.pumpAndSettle();
    expect(find.text('kimi-k3'), findsOneWidget);
    expect(
      find.text('omp-default'),
      findsOneWidget,
      reason: 'filtered out of the list; only the trigger label remains',
    );
    expect(find.text('gpt-5.2'), findsNothing);

    // A query with no matches shows the empty state, and Enter is a no-op.
    await tester.enterText(queryField, 'zzz');
    await tester.pumpAndSettle();
    expect(find.text('No matching models'), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(queryField, findsOneWidget);

    // Escape closes without a pick: the session keeps its current model.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(queryField, findsNothing);
    expect(await _fakeSessionModel(fake), 'omp-default');

    // Arrow-down moves the active row and Enter selects it.
    await tester.tap(modelPicker());
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(await _fakeSessionModel(fake), 'kimi-k3');
  });
}

/// The fake daemon's sess-1 model, for picker assertions.
Future<String?> _fakeSessionModel(FakeDaemonClient fake) async =>
    (await fake.listSessions())
        .firstWhere((Session s) => s.id == 'sess-1')
        .model;

/// A fake whose sends always fail like a turn conflict, driving the
/// composer/pane failure path (toast + text restore).
class _FailingSendFake extends FakeDaemonClient {
  @override
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  }) async {
    throw const DaemonError(kErrConflict, 'a turn is already running');
  }
}

/// A fake whose sends fail like a dropped socket (device sleep), driving
/// the pane's softened connection-lost notice.
class _DroppedConnectionFake extends FakeDaemonClient {
  @override
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment>? attachments,
  }) async {
    throw const DaemonConnectionError('peer closed');
  }
}

/// Persists the userMessage on the daemon without emitting live (simulating a
/// socket that died after the request reached the daemon) and throws a
/// [DaemonConnectionError].
class _AcceptedThenDroppedFake extends FakeDaemonClient {
  @override
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  }) async {
    seedHistory(sessionId, <SessionEvent>[UserMessageEvent(text: text)]);
    throw const DaemonConnectionError('peer closed');
  }
}

/// Drops the socket before the daemon finishes waking; later emits the live
/// [UserMessageEvent] directly onto the session stream.
class _DelayedAcceptDroppedFake extends FakeDaemonClient {
  final StreamController<({String sessionId, SessionEvent event})> _extra =
      StreamController<({String sessionId, SessionEvent event})>.broadcast();

  @override
  Stream<SessionEvent> sessionEvents(String sessionId) {
    final StreamController<SessionEvent> merged =
        StreamController<SessionEvent>.broadcast();
    final StreamSubscription<SessionEvent> baseSub = super
        .sessionEvents(sessionId)
        .listen(merged.add);
    final StreamSubscription<SessionEvent> extraSub = _extra.stream
        .where((e) => e.sessionId == sessionId)
        .map((e) => e.event)
        .listen(merged.add);
    merged.onCancel = () {
      baseSub.cancel();
      extraSub.cancel();
    };
    return merged.stream;
  }

  @override
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  }) async {
    throw const DaemonConnectionError('peer closed');
  }

  void deliverDelayedLive(String sessionId, String text) {
    seedHistory(sessionId, <SessionEvent>[UserMessageEvent(text: text)]);
    unawaited(
      history(sessionId, limit: 1).then((page) {
        if (page.events.isNotEmpty) {
          _extra.add((sessionId: sessionId, event: page.events.last));
        }
      }),
    );
  }

  @override
  Future<void> dispose() async {
    await _extra.close();
    await super.dispose();
  }
}

/// Delivers the live `userMessage` echo over the stream first, then drops the
/// socket before the RPC acknowledgement returns.
class _EchoBeforeDropFake extends FakeDaemonClient {
  final StreamController<({String sessionId, SessionEvent event})> _extra =
      StreamController<({String sessionId, SessionEvent event})>.broadcast();

  @override
  Stream<SessionEvent> sessionEvents(String sessionId) {
    final StreamController<SessionEvent> merged =
        StreamController<SessionEvent>.broadcast();
    final StreamSubscription<SessionEvent> baseSub = super
        .sessionEvents(sessionId)
        .listen(merged.add);
    final StreamSubscription<SessionEvent> extraSub = _extra.stream
        .where((e) => e.sessionId == sessionId)
        .map((e) => e.event)
        .listen(merged.add);
    merged.onCancel = () {
      baseSub.cancel();
      extraSub.cancel();
    };
    return merged.stream;
  }

  @override
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  }) async {
    seedHistory(sessionId, <SessionEvent>[UserMessageEvent(text: text)]);
    final page = await history(sessionId, limit: 1);
    _extra.add((sessionId: sessionId, event: page.events.last));
    await Future<void>.delayed(Duration.zero);
    throw const DaemonConnectionError('peer closed');
  }

  @override
  Future<void> dispose() async {
    await _extra.close();
    await super.dispose();
  }
}

/// Persists the message on the daemon and never completes the RPC (simulating
/// an app killed while the send ack was still in flight).
class _HungAcceptedSendFake extends FakeDaemonClient {
  @override
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  }) async {
    seedHistory(sessionId, <SessionEvent>[UserMessageEvent(text: text)]);
    await Completer<void>().future;
  }
}

/// Adds a queued message on the daemon without broadcasting it live and throws
/// [DaemonConnectionError]; the subsequent resync discovers it via `sessionQueue`.
class _QueuedThenDroppedFake extends FakeDaemonClient {
  final StreamController<Session> _sessionUpdates =
      StreamController<Session>.broadcast();
  final Map<String, List<QueuedMessage>> _queuedBySession =
      <String, List<QueuedMessage>>{};

  @override
  Stream<Session> get sessionUpdates {
    final StreamController<Session> merged =
        StreamController<Session>.broadcast();
    final StreamSubscription<Session> baseSub = super.sessionUpdates.listen(
      merged.add,
    );
    final StreamSubscription<Session> extraSub = _sessionUpdates.stream.listen(
      merged.add,
    );
    merged.onCancel = () {
      baseSub.cancel();
      extraSub.cancel();
    };
    return merged.stream;
  }

  void markRunning(String sessionId) {
    unawaited(
      listSessions().then((List<Session> sessions) {
        final Session current = sessions.firstWhere((s) => s.id == sessionId);
        _sessionUpdates.add(
          Session(
            id: current.id,
            projectId: current.projectId,
            providerId: current.providerId,
            title: current.title,
            status: SessionStatus.running,
            model: current.model,
            models: current.models,
            cwd: current.cwd,
            baseBranch: current.baseBranch,
            thinkingLevel: current.thinkingLevel,
            thinkingLevels: current.thinkingLevels,
            sandboxMode: current.sandboxMode,
            yolo: current.yolo,
            shortPrompt: current.shortPrompt,
            completionRevision: current.completionRevision,
            done: current.done,
            pinned: current.pinned,
            archived: current.archived,
            createdAt: current.createdAt,
            lastActivityAt: current.lastActivityAt,
            updatedAt: current.updatedAt.add(const Duration(seconds: 1)),
          ),
        );
      }),
    );
  }

  @override
  Future<QueuedMessage?> queueMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  }) async {
    _queuedBySession
        .putIfAbsent(sessionId, () => <QueuedMessage>[])
        .add(
          QueuedMessage(
            id: 'q-dropped-1',
            text: text,
            createdAt: DateTime.now().toUtc(),
          ),
        );
    throw const DaemonConnectionError('peer closed');
  }

  @override
  Future<SessionQueue> sessionQueue(String sessionId) async => SessionQueue(
    sessionId: sessionId,
    messages: List<QueuedMessage>.of(
      _queuedBySession[sessionId] ?? const <QueuedMessage>[],
    ),
    canSteer: false,
    paused: false,
  );

  @override
  Future<void> dispose() async {
    await _sessionUpdates.close();
    await super.dispose();
  }
}

class _ContinueFake extends FakeDaemonClient {
  _ContinueFake() : super(eventDelay: const Duration(milliseconds: 1));
  final Completer<void> gate = Completer<void>();
  final List<String> sends = <String>[];
  bool fail = false;
  @override
  Future<void> sendMessage(
    String sessionId,
    String text, {
    List<OutgoingAttachment> attachments = const [],
  }) async {
    sends.add(text);
    await gate.future;
    if (fail) throw StateError('send failed');
    await super.sendMessage(sessionId, text, attachments: attachments);
  }
}
