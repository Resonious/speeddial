import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/state/settings_store.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/left/left_rail.dart';
import 'package:speeddial_app/src/ui/left/new_session_sheet.dart';

/// Pumps a host scaffold that opens [NewSessionSheet] as a real modal
/// bottom-sheet route (mirroring the left rail: scroll-controlled,
/// safe-area) against a fake daemon (either [fake] or a fresh scripted one).
/// The sheet is already open when this returns. Pass [settle] false to stop
/// on the sheet's first frame, before its in-flight fetches complete.
Future<({AppData app, String projectId})> pumpSheet(
  WidgetTester tester, {
  FakeDaemonClient? fake,
  bool settle = true,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final FakeDaemonClient fakeClient =
      fake ?? FakeDaemonClient(eventDelay: const Duration(milliseconds: 1));
  final AppData app = AppData()..registerClient('fake', fakeClient);
  addTearDown(app.dispose);
  final String projectId = (await fakeClient.listProjects()).single.id;
  // Mirror what the rail does on load: seed the store caches so tests can
  // read them back without going through a create.
  await app.projects.refresh('fake');
  await app.sessions.refresh('fake');

  await tester.pumpWidget(
    MaterialApp(
      theme: buildSpeedDialTheme(),
      home: Scaffold(
        body: AppScope(
          data: app,
          child: Builder(
            builder: (BuildContext context) => Center(
              child: ElevatedButton(
                onPressed: () {
                  showModalBottomSheet<void>(
                    context: context,
                    isScrollControlled: true,
                    useSafeArea: true,
                    builder: (BuildContext context) => Padding(
                      padding: EdgeInsets.only(
                        bottom: MediaQuery.viewInsetsOf(context).bottom,
                      ),
                      child: NewSessionSheet(
                        data: app,
                        daemonId: 'fake',
                        projectId: projectId,
                      ),
                    ),
                  );
                },
                child: const Text('open-sheet'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open-sheet'));
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
  return (app: app, projectId: projectId);
}

/// The session most recently created through the fake, found by exclusion:
/// the two seeded sessions are 'sess-1' and 'sess-2'.
Session createdSession(AppData app, String projectId) {
  final List<Session> sessions = app.sessions.sessionsFor(projectId);
  return sessions.singleWhere(
    (Session s) => s.id != 'sess-1' && s.id != 'sess-2',
  );
}

/// A [FakeDaemonClient] that counts `daemon.info` calls and can gate the
/// provider catalog behind a slow reply.
class CountingInfoDaemon extends FakeDaemonClient {
  CountingInfoDaemon({this.infoDelay = Duration.zero})
    : super(eventDelay: const Duration(milliseconds: 1));

  final Duration infoDelay;
  int infoCalls = 0;

  @override
  Future<DaemonInfo> info() async {
    infoCalls++;
    if (infoDelay > Duration.zero) await Future<void>.delayed(infoDelay);
    return super.info();
  }
}

class DelayedBranchesDaemon extends FakeDaemonClient {
  final Completer<List<Branch>> branches = Completer<List<Branch>>();

  @override
  Future<List<Branch>> gitBranches(String projectId, {String? sessionId}) =>
      branches.future;
}

class WarmingDaemon extends FakeDaemonClient {
  final Completer<void> warmup = Completer<void>();
  final List<String> fetchedBranches = [];

  @override
  Future<void> gitPrefetch(String projectId, String branch) {
    fetchedBranches.add(branch);
    return warmup.future;
  }
}

void main() {
  testWidgets('opening the card warms Git without blocking create', (
    tester,
  ) async {
    final fake = WarmingDaemon();
    final result = await pumpSheet(tester, fake: fake);
    expect(fake.fetchedBranches, ['main']);
    expect(fake.warmup.isCompleted, isFalse);
    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();
    expect(
      result.app.selection.selectedSessionId,
      createdSession(result.app, result.projectId).id,
    );
    expect(find.byType(NewSessionSheet), findsNothing);
    fake.warmup.complete();
    await tester.pump();
  });

  for (final bool hasBranches in <bool>[true, false]) {
    testWidgets('slow worktree options show progress until loaded '
        '(has branches: $hasBranches)', (WidgetTester tester) async {
      final DelayedBranchesDaemon fake = DelayedBranchesDaemon();
      await pumpSheet(tester, fake: fake, settle: false);
      await tester.pump(const Duration(seconds: 3));

      expect(find.byKey(const Key('new-session-provider')), findsOneWidget);
      expect(find.text('Loading session options…'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.byKey(const Key('new-session-worktree')), findsNothing);
      final Finder submit = find.byKey(const Key('new-session-submit'));
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);

      // Already available controls remain usable while branches load.
      await tester.tap(find.byKey(const Key('new-session-yolo')));
      await tester.pump();
      fake.branches.complete(<Branch>[
        if (hasBranches) const Branch(name: 'main', isCurrent: true),
      ]);
      await tester.pumpAndSettle();

      expect(find.text('Loading session options…'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
      expect(
        find.byKey(const Key('new-session-worktree')),
        hasBranches ? findsOneWidget : findsNothing,
      );
      expect(
        tester
            .widget<CheckboxListTile>(find.byKey(const Key('new-session-yolo')))
            .value,
        isTrue,
      );
    });
  }

  testWidgets('a cold catalog blocks the form until the first fetch lands', (
    WidgetTester tester,
  ) async {
    final CountingInfoDaemon fake = CountingInfoDaemon(
      infoDelay: const Duration(milliseconds: 50),
    );
    await pumpSheet(tester, fake: fake, settle: false);

    // Nothing cached yet: the first open waits on the round-trip.
    expect(fake.infoCalls, 1);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new-session-provider')), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('reopening paints the cached catalog at once and refreshes '
      'behind it', (WidgetTester tester) async {
    final CountingInfoDaemon fake = CountingInfoDaemon(
      infoDelay: const Duration(milliseconds: 50),
    );
    await pumpSheet(tester, fake: fake);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('open-sheet'));
    await tester.pump();

    // First frame of the reopened sheet: the form is already there from the
    // cache, with the 50ms refetch still in flight.
    expect(find.byKey(const Key('new-session-provider')), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('OMP Agent'), findsOneWidget);

    // The refresh still runs on every open, cached or not.
    await tester.pumpAndSettle();
    expect(fake.infoCalls, 2);
  });

  testWidgets('the form asks for provider, safety settings and worktree; a '
      'model picker appears for providers that advertise models', (
    WidgetTester tester,
  ) async {
    await pumpSheet(tester);

    expect(find.byKey(const Key('new-session-provider')), findsOneWidget);
    expect(find.byKey(const Key('new-session-yolo')), findsOneWidget);
    // Short Prompt is Ante-only, and the default provider here is omp.
    expect(find.byKey(const Key('new-session-short-prompt')), findsNothing);
    expect(find.byKey(const Key('new-session-no-sandbox')), findsNothing);
    expect(find.byKey(const Key('new-session-worktree')), findsOneWidget);
    expect(find.byKey(const Key('new-session-base-branch')), findsOneWidget);
    expect(find.byKey(const Key('new-session-prompt')), findsNothing);
    expect(find.byKey(const Key('new-session-mode')), findsNothing);
    // The model picker is Ante-only: omp advertises its models as ACP
    // config options on the live session, so the composer owns that pick —
    // offering it here too would duplicate the control.
    expect(find.byKey(const Key('new-session-model')), findsNothing);
    // The provider defaults to the daemon's first available provider.
    expect(find.text('OMP Agent'), findsOneWidget);
  });

  testWidgets('submit creates the session, selects it and pops — no turn '
      'starts', (WidgetTester tester) async {
    final (:app, :projectId) = await pumpSheet(tester);

    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();

    // Sheet closed and the new session selected in the rail's selection.
    expect(find.byKey(const Key('new-session-submit')), findsNothing);
    final Session created = createdSession(app, projectId);
    expect(app.selection.selectedProjectId, projectId);
    expect(app.selection.selectedSessionId, created.id);

    // Provider/baseBranch defaults honored; model was NOT passed, so the
    // daemon's default applies (agent-side adoption happens later from the
    // composer).
    expect(created.providerId, 'omp');
    expect(created.baseBranch, 'main');
    expect(created.cwd, contains('.speeddial-worktrees'));
    expect(created.model, 'omp-default');

    // Nothing was sent: the new session's history and event stream are
    // empty and no turn was ever started.
    final FakeDaemonClient fake = app.clientFor('fake') as FakeDaemonClient;
    expect((await fake.history(created.id)).events, isEmpty);
    expect(app.chat.statusOf(created.id), SessionStatus.idle);
    expect(
      app.chat.eventsFor(created.id).whereType<UserMessageEvent>(),
      isEmpty,
    );
  });

  testWidgets('picking an Ante provider pins it and uses its default model', (
    WidgetTester tester,
  ) async {
    final (:app, :projectId) = await pumpSheet(tester);

    await tester.tap(find.byKey(const Key('new-session-provider')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ante').last);
    await tester.pumpAndSettle();

    // One entry per upstream provider; the label shows the provider and its
    // default model (the daemon orders the settings-chosen model first).
    await tester.tap(find.byKey(const Key('new-session-model')));
    await tester.pumpAndSettle();
    expect(find.text('Default'), findsWidgets);
    expect(find.text('cerebras — gemma-4-31b'), findsOneWidget);
    expect(find.text('openai-subscription — gpt-5.6-sol'), findsOneWidget);
    expect(find.text('zai — glm-5.2'), findsOneWidget);
    await tester.tap(find.text('cerebras — gemma-4-31b').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();

    // The qualified choice pins the upstream and stays qualified in the session.
    final Session created = createdSession(app, projectId);
    expect(created.providerId, 'ante');
    expect(created.model, 'cerebras/gemma-4-31b');
    expect(
      created.models,
      containsAll(<String>['cerebras/gemma-4-31b', 'zai/glm-5.2']),
    );
  });

  testWidgets('a custom model id reaches the Ante provider provider-pinned', (
    WidgetTester tester,
  ) async {
    final (:app, :projectId) = await pumpSheet(tester);

    await tester.tap(find.byKey(const Key('new-session-provider')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ante').last);
    await tester.pumpAndSettle();

    // Catalog providers with no preferred models (e.g. a custom
    // OpenAI-compatible upstream) cannot be enumerated, so the sheet
    // offers a free-form `provider/model` entry.
    await tester.tap(find.byKey(const Key('new-session-model')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Custom model…').last);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('new-session-custom-model')),
      'openai-compatible/my-custom-model',
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();

    final Session created = createdSession(app, projectId);
    expect(created.providerId, 'ante');
    expect(created.model, 'openai-compatible/my-custom-model');
    expect(created.models, contains('openai-compatible/my-custom-model'));
  });

  testWidgets('picking a Freehand provider pins its connection-qualified model', (
    WidgetTester tester,
  ) async {
    final (:app, :projectId) = await pumpSheet(tester);

    await tester.tap(find.byKey(const Key('new-session-provider')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Freehand').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('new-session-model')));
    await tester.pumpAndSettle();
    expect(find.text('Google Gemini — models/gemini-4-neon'), findsOneWidget);
    expect(find.text('OpenRouter — openai/gpt-6.3-astra'), findsOneWidget);
    expect(find.text('xAI — grok-4.7'), findsOneWidget);
    await tester.tap(find.text('OpenRouter — openai/gpt-6.3-astra').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();

    final Session created = createdSession(app, projectId);
    expect(created.providerId, 'freehand');
    expect(created.model, 'OpenRouter/openai/gpt-6.3-astra');
    expect(
      created.models,
      containsAll(<String>[
        'Google Gemini/models/gemini-4-neon',
        'OpenRouter/openai/gpt-6.3-astra',
        'xAI/grok-4.7',
      ]),
    );
  });

  testWidgets('yolo mode is off by default and sent when checked', (
    WidgetTester tester,
  ) async {
    final (:app, :projectId) = await pumpSheet(tester);

    // Default: no yolo.
    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();
    expect(createdSession(app, projectId).yolo, isFalse);

    // Reopen and check the toggle.
    await tester.tap(find.text('open-sheet'));
    await tester.pumpAndSettle();
    final Finder toggle = find.byKey(const Key('new-session-yolo'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();

    final List<Session> sessions = app.sessions.sessionsFor(projectId);
    final Session second = sessions.singleWhere(
      (Session s) => s.id != 'sess-1' && s.id != 'sess-2' && s.yolo,
    );
    expect(second.yolo, isTrue);
  });

  testWidgets('yolo mode checkbox is sticky across sheet opens', (
    WidgetTester tester,
  ) async {
    await pumpSheet(tester);

    CheckboxListTile yoloTile() => tester.widget<CheckboxListTile>(
      find.byKey(const Key('new-session-yolo')),
    );

    // Check it, then cancel without submitting.
    final Finder toggle = find.byKey(const Key('new-session-yolo'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Reopen: still checked.
    await tester.tap(find.text('open-sheet'));
    await tester.pumpAndSettle();
    expect(yoloTile().value, isTrue);

    // Unchecking sticks the same way.
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('open-sheet'));
    await tester.pumpAndSettle();
    expect(yoloTile().value, isFalse);
  });

  testWidgets('short prompt is off by default, sent when checked, and sticky '
      'across sheet opens', (WidgetTester tester) async {
    final (:app, :projectId) = await pumpSheet(tester);

    CheckboxListTile promptTile() => tester.widget<CheckboxListTile>(
      find.byKey(const Key('new-session-short-prompt')),
    );

    Future<void> pickAnte() async {
      await tester.tap(find.byKey(const Key('new-session-provider')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Ante').last);
      await tester.pumpAndSettle();
    }

    // Default: unchecked. Pick Ante first — the checkbox only exists there.
    await pickAnte();
    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();
    final Session defaultSession = createdSession(app, projectId);
    expect(defaultSession.shortPrompt, isFalse);

    // Check it, then cancel without submitting.
    await tester.tap(find.text('open-sheet'));
    await tester.pumpAndSettle();
    await pickAnte();
    final Finder toggle = find.byKey(const Key('new-session-short-prompt'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Reopen: still checked.
    await tester.tap(find.text('open-sheet'));
    await tester.pumpAndSettle();
    await pickAnte();
    expect(promptTile().value, isTrue);

    // Submitting sends the flag.
    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();
    final Session created = app.sessions
        .sessionsFor(projectId)
        .singleWhere(
          (Session s) => s.id != 'sess-1' && s.id != 'sess-2' && s.shortPrompt,
        );
    expect(created.shortPrompt, isTrue);

    // Unchecking sticks the same way.
    await tester.tap(find.text('open-sheet'));
    await tester.pumpAndSettle();
    await pickAnte();
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('open-sheet'));
    await tester.pumpAndSettle();
    await pickAnte();
    expect(promptTile().value, isFalse);
  });

  testWidgets('Codex always disables its sandbox without showing a choice', (
    WidgetTester tester,
  ) async {
    final (:app, :projectId) = await pumpSheet(tester);

    await tester.tap(find.byKey(const Key('new-session-provider')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Codex').last);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('new-session-no-sandbox')), findsNothing);

    await tester.ensureVisible(find.byKey(const Key('new-session-submit')));
    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();
    final Session created = createdSession(app, projectId);
    expect(created.providerId, 'codex');
    expect(created.sandboxMode, SessionSandboxMode.unrestricted);
  });

  testWidgets('provider selection is sticky across app instances', (
    WidgetTester tester,
  ) async {
    await pumpSheet(tester);

    await tester.tap(find.byKey(const Key('new-session-provider')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Claude').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('open-sheet'));
    await tester.pumpAndSettle();
    DropdownButtonFormField<String> picker = tester.widget(
      find.byKey(const Key('new-session-provider')),
    );
    expect(picker.initialValue, 'claude');

    await tester.pumpWidget(const SizedBox.shrink());
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(SettingsStore.providerStorageKey), 'claude');

    final FakeDaemonClient fake = FakeDaemonClient(
      eventDelay: const Duration(milliseconds: 1),
    );
    final AppData app = AppData()..registerClient('fake', fake);
    addTearDown(app.dispose);
    await app.settings.init();
    expect(app.settings.providerId, 'claude');
  });

  testWidgets('a project reopens with its own choices, not the last used', (
    WidgetTester tester,
  ) async {
    final AppData app = (await pumpSheet(tester)).app;

    // Pick Ante with Short Prompt here, then use something else elsewhere.
    await tester.tap(find.byKey(const Key('new-session-provider')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ante').last);
    await tester.pumpAndSettle();
    final Finder toggle = find.byKey(const Key('new-session-short-prompt'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await app.settings.rememberNewSessionDefaults(
      'other-project',
      providerId: 'claude',
      yolo: false,
      shortPrompt: false,
    );

    await tester.tap(find.text('open-sheet'));
    await tester.pumpAndSettle();

    final DropdownButtonFormField<String> picker = tester.widget(
      find.byKey(const Key('new-session-provider')),
    );
    expect(picker.initialValue, 'ante');
    expect(tester.widget<CheckboxListTile>(toggle).value, isTrue);
    expect(
      app.settings.newSessionDefaultsFor('third-project').providerId,
      'claude',
    );
  });

  testWidgets('a project with no memory opens with the last used choices', (
    WidgetTester tester,
  ) async {
    final AppData app = (await pumpSheet(tester)).app;
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await app.settings.rememberNewSessionDefaults(
      'other-project',
      providerId: 'ante',
      yolo: true,
      shortPrompt: true,
    );

    await tester.tap(find.text('open-sheet'));
    await tester.pumpAndSettle();

    final DropdownButtonFormField<String> picker = tester.widget(
      find.byKey(const Key('new-session-provider')),
    );
    expect(picker.initialValue, 'ante');
    expect(
      tester
          .widget<CheckboxListTile>(find.byKey(const Key('new-session-yolo')))
          .value,
      isTrue,
    );
    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(const Key('new-session-short-prompt')),
          )
          .value,
      isTrue,
    );
  });

  testWidgets('creating with untouched defaults pins them to the project', (
    WidgetTester tester,
  ) async {
    final (:app, :projectId) = await pumpSheet(tester);
    final String used = tester
        .widget<DropdownButtonFormField<String>>(
          find.byKey(const Key('new-session-provider')),
        )
        .initialValue!;

    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();
    final String other = used == 'claude' ? 'codex' : 'claude';
    await app.settings.rememberNewSessionDefaults(
      'other-project',
      providerId: other,
      yolo: false,
      shortPrompt: false,
    );

    expect(app.settings.newSessionDefaultsFor(projectId).providerId, used);
  });

  testWidgets('unchecking the worktree box hides the base branch and keeps '
      'the project cwd', (WidgetTester tester) async {
    final (:app, :projectId) = await pumpSheet(tester);

    await tester.tap(find.byKey(const Key('new-session-worktree')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new-session-base-branch')), findsNothing);

    await tester.tap(find.byKey(const Key('new-session-submit')));
    await tester.pumpAndSettle();
    final Session created = createdSession(app, projectId);
    expect(created.baseBranch, isNull);
    expect(created.cwd, app.projects.projectsFor('fake').single.path);
  });

  testWidgets('Cancel closes the sheet without creating a session', (
    WidgetTester tester,
  ) async {
    final (:app, :projectId) = await pumpSheet(tester);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('new-session-submit')), findsNothing);
    expect(app.sessions.sessionsFor(projectId), hasLength(2));
  });

  testWidgets('the action row stays clear of the system navigation bar', (
    WidgetTester tester,
  ) async {
    // Phone viewport with Android-15-style edge-to-edge bars: status bar on
    // top, gesture/navigation bar at the bottom (see safe_area_test.dart).
    const Size phone = Size(390, 844);
    const double statusBar = 24;
    const double navBar = 48;

    SharedPreferences.setMockInitialValues(<String, Object>{});
    final FakeDaemonClient fake = FakeDaemonClient(
      eventDelay: const Duration(milliseconds: 1),
    );
    final AppData app = AppData()..registerClient('fake', fake);
    addTearDown(app.dispose);
    await app.connections.addEndpoint(
      id: 'fake',
      name: 'Fake daemon',
      url: 'fake://local',
      token: '',
    );

    tester.view.physicalSize = phone;
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: statusBar, bottom: navBar);
    tester.view.viewPadding = const FakeViewPadding(
      top: statusBar,
      bottom: navBar,
    );
    addTearDown(tester.view.reset);

    // The rail hosts the real showModalBottomSheet route under test.
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: AppScope(data: app, child: const LeftRail()),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Fake daemon'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('New session'));
    await tester.pumpAndSettle();

    // The action row must stay tappable above the gesture/navigation area.
    expect(
      tester.getBottomLeft(find.byKey(const Key('new-session-submit'))).dy,
      lessThanOrEqualTo(phone.height - navBar),
    );
    expect(
      tester.getBottomLeft(find.text('Cancel')).dy,
      lessThanOrEqualTo(phone.height - navBar),
    );
  });
}
