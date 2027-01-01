import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/browser/browser_attention_card.dart';
import 'package:speeddial_app/src/ui/browser/browser_pane.dart';
import 'package:speeddial_app/src/ui/settings/mcp_settings_page.dart';
import 'package:speeddial_app/src/ui/shell.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

AppData _buildTestAppData(FakeDaemonClient fake) {
  final AppData data = AppData();
  data.registerClient('d1', fake);
  data.connections.addEndpoint(
    id: 'd1',
    name: 'Test Daemon',
    url: 'fake://local',
    token: '',
    persist: false,
  );
  data.connections.setStatus('d1', ConnectionStatus.connected);
  data.selection.selectedDaemonId = 'd1';
  return data;
}

Widget _wrap(AppData data, Widget child) => AppScope(
  data: data,
  child: MaterialApp(
    theme: buildSpeedDialLightTheme(),
    darkTheme: buildSpeedDialTheme(),
    home: child,
  ),
);

Future<void> _waitForDecodedFrame(WidgetTester tester, AppData data) async {
  await tester.runAsync(() async {
    for (int i = 0; i < 40 && data.browser.currentImage == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  });
  await tester.pump();
}

void main() {
  testWidgets(
    'mobile shell opens browser with auto mobile-fit, viewport toggle, tap, and password IME bar',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(_wrap(data, const SpeedDialShell()));
      await tester.pump(const Duration(milliseconds: 100));

      // Tap top-bar browser button.
      await tester.tap(find.byKey(const Key('toggle-browser-button')));
      await tester.pump();
      await _waitForDecodedFrame(tester, data);

      expect(find.byType(BrowserPane), findsOneWidget);
      expect(find.byType(RawImage), findsOneWidget);
      // Auto-switched to mobile viewport since no agent was active.
      expect(data.browser.activeTab?.viewportMode, BrowserViewportMode.mobile);

      // Address bar stays vertically centered with the surrounding toolbar chrome.
      final double urlCenterY = tester
          .getCenter(find.byKey(const Key('browser-url-field')))
          .dy;
      for (final Key controlKey in const <Key>[
        Key('browser-back'),
        Key('browser-reload'),
        Key('browser-viewport-toggle'),
        Key('browser-keyboard-toggle'),
        Key('browser-tabs-button'),
        Key('browser-close'),
      ]) {
        expect(
          tester.getCenter(find.byKey(controlKey)).dy,
          closeTo(urlCenterY, 0.5),
          reason: '$controlKey should align vertically with browser-url-field',
        );
      }

      // Toggle to desktop viewport.
      await tester.tap(find.byKey(const Key('browser-viewport-toggle')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(data.browser.activeTab?.viewportMode, BrowserViewportMode.desktop);

      // Tap viewport canvas and verify pointer event forwarded.
      await tester.tap(find.byType(RawImage));
      await tester.pump();
      expect(fake.recordedBrowserPointers, isNotEmpty);
      expect(fake.recordedBrowserPointers.last.kind, 'tap');

      // Remote password focus opens native IME bar with obscureText + password hint.
      final String tabId = data.browser.activeTargetId!;
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'password',
          autocomplete: 'current-password',
          placeholder: 'Enter password',
          value: '',
          hasValue: false,
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      final Finder imeFinder = find.byKey(const Key('browser-ime-field'));
      expect(imeFinder, findsOneWidget);
      final TextField imeField = tester.widget<TextField>(imeFinder);
      expect(imeField.obscureText, isTrue);
      expect(imeField.autofillHints, contains(AutofillHints.password));

      await tester.enterText(imeFinder, 's3cr3t');
      await tester.pump();
      expect(fake.recordedBrowserText, contains('s3cr3t'));

      // Close browser cleanly.
      await tester.tap(find.byKey(const Key('browser-close')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(BrowserPane), findsNothing);
    },
  );

  testWidgets(
    'desktop shell docks browser side-by-side, expands, and plays finite agent click ripple',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(_wrap(data, const SpeedDialShell()));
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.byKey(const Key('toggle-browser-button')));
      await tester.pump();
      await _waitForDecodedFrame(tester, data);

      expect(find.byType(BrowserPane), findsOneWidget);
      expect(data.browser.expanded, isFalse);

      // Desktop stays in desktop viewport mode (no autoMobileFit).
      expect(data.browser.activeTab?.viewportMode, BrowserViewportMode.desktop);

      // Expand to full center width.
      await tester.tap(find.byKey(const Key('browser-expand-toggle')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(data.browser.expanded, isTrue);

      // Offline state dims viewport and stops live claims.
      data.connections.setStatus('d1', ConnectionStatus.reconnecting);
      await tester.pump();
      expect(find.textContaining('Daemon unreachable'), findsOneWidget);
    },
  );

  testWidgets(
    'agent click ripple finishes cleanly and holds still under reduced motion',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(
        _wrap(data, const BrowserPane(daemonId: 'd1', isMobileLayout: false)),
      );
      await tester.runAsync(() => data.browser.openBrowser('d1'));
      await _waitForDecodedFrame(tester, data);

      // Normal motion: ripple plays then stops (no lingering tickers).
      fake.emitFakeBrowserAgentActivity(
        BrowserAgentActivity(
          targetId: data.browser.activeTargetId!,
          action: 'click',
          x: 240,
          y: 180,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.hasRunningAnimations, isFalse);

      // Reduced motion: holds still immediately on click arrival.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pump();

      fake.emitFakeBrowserAgentActivity(
        BrowserAgentActivity(
          targetId: data.browser.activeTargetId!,
          action: 'click',
          x: 100,
          y: 100,
        ),
      );
      await tester.pump();
      expect(tester.hasRunningAnimations, isFalse);
    },
  );

  testWidgets('BrowserAttentionCard opens browser and resolves handoff', (
    WidgetTester tester,
  ) async {
    final FakeDaemonClient fake = FakeDaemonClient();
    final AppData data = _buildTestAppData(fake);
    addTearDown(data.dispose);

    final BrowserAttention attention = BrowserAttention(
      id: 'att-42',
      sessionId: 'sess-1',
      tabId: 'fake-tab-1',
      reason: 'Complete Cloudflare 2FA',
      url: 'https://dash.cloudflare.com',
      createdAt: DateTime.utc(2026, 12, 29, 8, 0),
    );
    fake.setFakeBrowserAttention(attention);
    await data.browser.refreshStatus('d1');

    String? openedTab;
    await tester.pumpWidget(
      _wrap(
        data,
        Scaffold(
          body: BrowserAttentionCard(
            daemonId: 'd1',
            event: BrowserAttentionEvent(attention: attention),
            onOpenBrowser: (String tabId) => openedTab = tabId,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Complete Cloudflare 2FA'), findsOneWidget);
    await tester.tap(find.byKey(const Key('open-browser-att-42')));
    expect(openedTab, 'fake-tab-1');

    await tester.tap(find.byKey(const Key('resolve-browser-att-42')));
    await tester.pumpAndSettle();
    expect(data.browser.hasAttentionFor('d1'), isFalse);
  });

  testWidgets(
    'MCP Settings shows Shared Browser preset with project & Buddy scope dialog',
    (WidgetTester tester) async {
      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(
        _wrap(
          data,
          const McpSettingsPage(daemonId: 'd1', daemonName: 'Test Daemon'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('shared-browser-mcp-card')), findsOneWidget);
      await tester.tap(find.byKey(const Key('configure-shared-browser-mcp')));
      await tester.pumpAndSettle();

      // Dialog pre-fills Shared Browser + chrome-devtools-mcp + $SPEEDDIAL_BROWSER_CDP_URL.
      expect(find.text(kSharedBrowserMcpName), findsOneWidget);
      expect(find.text(kSharedBrowserMcpCommand), findsOneWidget);
      expect(find.textContaining(kBrowserCdpUrlEnv), findsOneWidget);
    },
  );

  testWidgets(
    'pinch-to-zoom works in both mobile and desktop views and resets cleanly',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(_wrap(data, const SpeedDialShell()));
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.byKey(const Key('toggle-browser-button')));
      await tester.pump();
      await _waitForDecodedFrame(tester, data);

      expect(data.browser.activeTab?.viewportMode, BrowserViewportMode.mobile);
      final Offset center = tester.getCenter(
        find.byKey(const Key('browser-viewport-gesture')),
      );

      // Simulate a 2-finger pinch-out in mobile view.
      final TestGesture g1 = await tester.startGesture(
        center - const Offset(20, 0),
        pointer: 1,
      );
      final TestGesture g2 = await tester.startGesture(
        center + const Offset(20, 0),
        pointer: 2,
      );
      await tester.pump();
      await g1.moveBy(const Offset(-50, 0));
      await g2.moveBy(const Offset(50, 0));
      await tester.pump();
      await g1.up();
      await g2.up();
      await tester.pump();

      // Zoom pill appears in mobile view!
      expect(find.byKey(const Key('browser-reset-zoom')), findsOneWidget);

      // Tap reset pill -> returns to 1.0x.
      await tester.tap(find.byKey(const Key('browser-reset-zoom')));
      await tester.pump();
      expect(find.byKey(const Key('browser-reset-zoom')), findsNothing);

      // Switch to desktop view and verify pinch-to-zoom works there too.
      await tester.tap(find.byKey(const Key('browser-viewport-toggle')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(data.browser.activeTab?.viewportMode, BrowserViewportMode.desktop);

      final TestGesture g3 = await tester.startGesture(
        center - const Offset(20, 0),
        pointer: 3,
      );
      final TestGesture g4 = await tester.startGesture(
        center + const Offset(20, 0),
        pointer: 4,
      );
      await tester.pump();
      await g3.moveBy(const Offset(-60, 0));
      await g4.moveBy(const Offset(60, 0));
      await tester.pump();
      await g3.up();
      await g4.up();
      await tester.pump();

      expect(find.byKey(const Key('browser-reset-zoom')), findsOneWidget);
    },
  );

  testWidgets(
    'IME bar ignores stale remote echoes during rapid held-backspace deletes',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(_wrap(data, const SpeedDialShell()));
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.byKey(const Key('toggle-browser-button')));
      await tester.pump();
      await _waitForDecodedFrame(tester, data);

      final String tabId = data.browser.activeTargetId!;
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'text',
          value: 'hello world',
          hasValue: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      final Finder imeFinder = find.byKey(const Key('browser-ime-field'));
      expect(imeFinder, findsOneWidget);
      expect(tester.widget<TextField>(imeFinder).controller?.text, 'hello world');

      // Simulate rapid held-backspace shrinking the string while delayed stale
      // echoes from earlier edits arrive back from Chrome's focus hook.
      await tester.enterText(imeFinder, 'hello worl');
      await tester.pump(const Duration(milliseconds: 20));
      await tester.enterText(imeFinder, 'hello wor');
      await tester.pump(const Duration(milliseconds: 20));

      // Stale remote echo arrives with the older 'hello worl' value!
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'text',
          value: 'hello worl',
          hasValue: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));

      // Local IME field must keep 'hello wor', NOT revert to 'hello worl'.
      expect(tester.widget<TextField>(imeFinder).controller?.text, 'hello wor');

      // Delete all the way to empty and verify stale echo still does not undo it.
      await tester.enterText(imeFinder, '');
      await tester.pump(const Duration(milliseconds: 20));
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'text',
          value: 'hello wor',
          hasValue: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
      expect(tester.widget<TextField>(imeFinder).controller?.text, '');
      expect(fake.recordedBrowserText.last, '');
    },
  );

  testWidgets(
    'IME bar sends incremental OTP diffs and does not bounce keyboard back up after unfocus',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(_wrap(data, const SpeedDialShell()));
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.byKey(const Key('toggle-browser-button')));
      await tester.pump();
      await _waitForDecodedFrame(tester, data);

      final String tabId = data.browser.activeTargetId!;
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'one-time-code',
          placeholder: '0',
          value: '',
          hasValue: false,
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      final Finder imeFinder = find.byKey(const Key('browser-ime-field'));
      expect(imeFinder, findsOneWidget);
      expect(tester.widget<TextField>(imeFinder).focusNode?.hasFocus, isTrue);

      // Simulate typing '1', then '5' while box 2 reports value '' — each step
      // must send ONLY the newly typed digit (not '15').
      fake.recordedBrowserText.clear();
      await tester.enterText(imeFinder, '1');
      await tester.pump(const Duration(milliseconds: 20));
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'one-time-code',
          placeholder: '0',
          value: '',
          hasValue: false,
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
      await tester.enterText(imeFinder, '15');
      await tester.pump(const Duration(milliseconds: 20));
      expect(fake.recordedBrowserText, equals(<String>['1', '5']));

      // Dismissing keyboard (e.g. Done key) must NOT bounce back up on subsequent frames.
      tester.widget<TextField>(imeFinder).focusNode?.unfocus();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.widget<TextField>(imeFinder).focusNode?.hasFocus, isFalse);

      // Even after another remote focus/frame update, keyboard stays dismissed.
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'one-time-code',
          placeholder: '0',
          value: '',
          hasValue: false,
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.widget<TextField>(imeFinder).focusNode?.hasFocus, isFalse);
    },
  );

  testWidgets(
    'desktop trackpad two-finger scroll sends wheel events and mouse drag sends down/move/up',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(_wrap(data, const SpeedDialShell()));
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.byKey(const Key('toggle-browser-button')));
      await tester.pump();
      await _waitForDecodedFrame(tester, data);

      final Finder viewport = find.byKey(const Key('browser-viewport-gesture'));
      final Offset center = tester.getCenter(viewport);
      fake.recordedBrowserPointers.clear();

      // Simulate two-finger laptop trackpad scroll (PointerPanZoomStart/Update/End
      // with scale == 1.0): must forward wheel events instead of getting eaten
      // as a 2-pointer pinch gesture.
      tester.binding.handlePointerEvent(
        PointerPanZoomStartEvent(position: center, pointer: 10),
      );
      tester.binding.handlePointerEvent(
        PointerPanZoomUpdateEvent(
          position: center,
          pan: const Offset(0, -40),
          panDelta: const Offset(0, -40),
          scale: 1.0,
          pointer: 10,
        ),
      );
      tester.binding.handlePointerEvent(
        PointerPanZoomEndEvent(position: center, pointer: 10),
      );
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        fake.recordedBrowserPointers.any((p) => p.kind == 'wheel'),
        isTrue,
      );
      expect(find.byKey(const Key('browser-reset-zoom')), findsNothing);

      // Mouse left-click-and-drag at 1.0x sends down -> move -> up (not scroll).
      fake.recordedBrowserPointers.clear();
      final TestGesture mouse = await tester.startGesture(
        center,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await mouse.moveBy(const Offset(60, 0));
      await tester.pump(const Duration(milliseconds: 50));
      await mouse.up();
      await tester.pump(const Duration(milliseconds: 50));

      final List<String> kinds = fake.recordedBrowserPointers
          .map((p) => p.kind)
          .toList();
      expect(kinds.first, 'down');
      expect(kinds, contains('move'));
      expect(kinds.last, 'up');
      expect(kinds, isNot(contains('wheel')));

      // Desktop clicking viewport + typing hardware keys forwards keyDown with
      // printable text directly (without popping the mobile IME bar).
      final String tabId = data.browser.activeTargetId!;
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'text',
          value: '',
          hasValue: false,
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('browser-ime-field')), findsNothing);

      fake.recordedBrowserKeys.clear();
      await tester.tapAt(center);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      expect(
        fake.recordedBrowserKeys.any(
          (k) => k.type == 'keyDown' && k.text == 'a',
        ),
        isTrue,
      );
      expect(
        fake.recordedBrowserKeys.any(
          (k) => k.type == 'keyDown' && k.key == 'Enter' && k.text == '\r',
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'viz compositor renders cached GPU tiles and syncs 120fps touch scroll',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient()..fakeVizCompositor = true;
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(_wrap(data, const SpeedDialShell()));
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.byKey(const Key('toggle-browser-button')));
      await tester.pump();
      await tester.runAsync(() async {
        for (int i = 0; i < 40; i++) {
          if (data.browser.compositorActive &&
              data.browser.currentScene != null &&
              data.browser.cachedTileCount > 0) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pump();

      expect(data.browser.compositorActive, isTrue);
      expect(data.browser.cachedTileCount, 1);
      expect(find.byKey(const Key('browser-compositor-canvas')), findsOneWidget);

      final Offset center = tester.getCenter(
        find.byKey(const Key('browser-viewport-gesture')),
      );
      await tester.dragFrom(center, const Offset(0, -120));
      await tester.pump(const Duration(milliseconds: 80));

      expect(fake.recordedBrowserScrolls, isNotEmpty);
      expect(fake.recordedBrowserScrolls.last.scrollY, greaterThan(0));

      // Pinch-to-zoom scales locally in Impeller without double-scaling on
      // Chromium or emitting spurious scroll jumps on finger lift.
      fake.recordedBrowserScrolls.clear();
      final TestGesture g1 = await tester.startGesture(
        center - const Offset(20, 0),
        pointer: 10,
      );
      final TestGesture g2 = await tester.startGesture(
        center + const Offset(20, 0),
        pointer: 11,
      );
      await tester.pump();
      await g1.moveBy(const Offset(-50, 0));
      await g2.moveBy(const Offset(50, 0));
      await tester.pump();
      await g1.up();
      await g2.up();
      await tester.pump();

      expect(find.byKey(const Key('browser-reset-zoom')), findsOneWidget);
      expect(fake.recordedBrowserScrolls, isEmpty);

      await tester.tap(find.byKey(const Key('browser-reset-zoom')));
      await tester.pump();
      expect(find.byKey(const Key('browser-reset-zoom')), findsNothing);

      // When a non-responsive desktop page is auto-scaled inside a mobile
      // viewport (pageScale = 0.5), taps divide visual coordinates by
      // pageScale so CDP hits the exact layout button coordinates.
      final String tabId = data.browser.activeTargetId!;
      fake.emitBrowserScene(
        BrowserSceneCommit(
          targetId: tabId,
          seq: 99,
          viewportWidth: 400,
          viewportHeight: 700,
          deviceScaleFactor: 2.0,
          pageScale: 0.5,
          scrollNodes: const <BrowserScrollNode>[
            BrowserScrollNode(
              id: 0,
              x: 0,
              y: 0,
              width: 800,
              height: 1400,
              maxScrollY: 0,
              contentWidth: 800,
              contentHeight: 1400,
            ),
          ],
          quads: const <BrowserSceneQuad>[
            BrowserSceneQuad(
              kind: 'tile',
              tileId: 'fake_tile_0',
              scrollNodeId: 0,
              x: 0,
              y: 0,
              width: 400,
              height: 700,
            ),
          ],
        ),
      );
      await tester.pump();

      fake.recordedBrowserPointers.clear();
      await tester.tapAt(center);
      await tester.pump();

      final ({String kind, double x, double y}) tap =
          fake.recordedBrowserPointers.firstWhere((p) => p.kind == 'tap');
      // Center of a 400x700 visual viewport is (200, 350); divided by
      // pageScale 0.5 -> (400, 700) in CDP layout coordinates.
      expect(tap.x, closeTo(400, 20));
      expect(tap.y, closeTo(700, 30));

      // Horizontal-only nested scroller (maxScrollX > 0, maxScrollY == 0)
      // covering the viewport (like speeddial.sh) must NOT hijack vertical
      // root document scrolling into mouseWheel pass-through.
      fake.emitBrowserScene(
        BrowserSceneCommit(
          targetId: tabId,
          seq: 100,
          viewportWidth: 411,
          viewportHeight: 701,
          deviceScaleFactor: 2.0,
          pageScale: 1.0,
          scrollNodes: const <BrowserScrollNode>[
            BrowserScrollNode(
              id: 0,
              x: 0,
              y: 0,
              width: 411,
              height: 701,
              maxScrollX: 0,
              maxScrollY: 7500,
              contentWidth: 411,
              contentHeight: 8201,
            ),
            BrowserScrollNode(
              id: 4,
              parentId: 0,
              x: 0,
              y: 0,
              width: 720,
              height: 673,
              maxScrollX: 320,
              maxScrollY: 0,
              contentWidth: 1040,
              contentHeight: 673,
            ),
          ],
          quads: const <BrowserSceneQuad>[
            BrowserSceneQuad(
              kind: 'tile',
              tileId: 'fake_tile_0',
              scrollNodeId: 0,
              x: 0,
              y: 0,
              width: 411,
              height: 701,
            ),
          ],
        ),
      );
      await tester.pump();

      fake.recordedBrowserScrolls.clear();
      fake.recordedBrowserPointers.clear();
      await tester.dragFrom(center, const Offset(0, -140));
      await tester.pump(const Duration(milliseconds: 80));

      expect(fake.recordedBrowserScrolls, isNotEmpty);
      expect(fake.recordedBrowserScrolls.last.scrollY, greaterThan(0));
      expect(
        fake.recordedBrowserPointers.where((p) => p.kind == 'wheel'),
        isEmpty,
      );

      // Horizontal drag inside that same nested scroller passes wheel events
      // without emitting a stale root scroll reset on finger lift.
      fake.recordedBrowserScrolls.clear();
      fake.recordedBrowserPointers.clear();
      await tester.dragFrom(center, const Offset(-100, 0));
      await tester.pump(const Duration(milliseconds: 80));

      expect(
        fake.recordedBrowserPointers.where((p) => p.kind == 'wheel'),
        isNotEmpty,
      );
      expect(fake.recordedBrowserScrolls, isEmpty);
    },
  );

  testWidgets(
    'IME bar reconciles remote value drift and parses multi-token autocomplete',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(_wrap(data, const SpeedDialShell()));
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.byKey(const Key('toggle-browser-button')));
      await tester.pump();
      await _waitForDecodedFrame(tester, data);

      final String tabId = data.browser.activeTargetId!;
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'text',
          autocomplete: 'username webauthn',
          value: '',
          hasValue: false,
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      final Finder imeFinder = find.byKey(const Key('browser-ime-field'));
      expect(imeFinder, findsOneWidget);
      final TextField field = tester.widget<TextField>(imeFinder);
      expect(field.autocorrect, isFalse);
      expect(field.autofillHints, contains(AutofillHints.username));

      // User types 'm', then taps an email autocomplete suggestion while remote
      // only reflects 'm'.
      fake.recordedBrowserText.clear();
      await tester.enterText(imeFinder, 'm');
      await tester.pump(const Duration(milliseconds: 20));
      await tester.enterText(imeFinder, 'metreckk@gmail.com');
      await tester.pump(const Duration(milliseconds: 20));

      // Bulk suggestion (>4 chars) sends the full email atomically.
      expect(fake.recordedBrowserText.last, 'metreckk@gmail.com');

      // Now simulate remote still lagging/stuck at 'm' after edits settle:
      // self-healing reconciliation pushes the full local value once.
      fake.recordedBrowserText.clear();
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'text',
          autocomplete: 'username webauthn',
          value: 'm',
          hasValue: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 650));

      expect(fake.recordedBrowserText, equals(<String>['metreckk@gmail.com']));
      expect(
        tester.widget<TextField>(imeFinder).controller?.text,
        'metreckk@gmail.com',
      );
    },
  );

  testWidgets(
    'intercepted HTML <select> opens native bottom sheet with groups, filtering, and multi-select',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(_wrap(data, const SpeedDialShell()));
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.byKey(const Key('toggle-browser-button')));
      await tester.pump();
      await _waitForDecodedFrame(tester, data);

      final String tabId = data.browser.activeTargetId!;

      // 1. Single-select with optgroup headers & disabled option.
      fake.emitBrowserSelectMenu(
        BrowserSelectMenu(
          targetId: tabId,
          selectId: 1,
          label: 'Country',
          multiple: false,
          options: const <BrowserSelectOption>[
            BrowserSelectOption(
              index: 0,
              label: 'Japan',
              value: 'JP',
              group: 'Asia',
              selected: true,
            ),
            BrowserSelectOption(
              index: 1,
              label: 'Unavailable',
              value: 'XX',
              group: 'Asia',
              disabled: true,
            ),
            BrowserSelectOption(
              index: 2,
              label: 'Canada',
              value: 'CA',
              group: 'Americas',
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Country'), findsOneWidget);
      expect(find.text('Asia'), findsOneWidget);
      expect(find.text('Americas'), findsOneWidget);
      // Tapping disabled option does not close the sheet.
      await tester.tap(find.text('Unavailable'));
      await tester.pumpAndSettle();
      expect(find.text('Country'), findsOneWidget);
      // Tapping enabled option selects it and closes the sheet.
      await tester.tap(find.text('Canada'));
      await tester.pumpAndSettle();
      expect(find.text('Country'), findsNothing);
      expect(fake.recordedBrowserSelectResponses, hasLength(1));
      expect(fake.recordedBrowserSelectResponses.last.selectId, 1);
      expect(
        fake.recordedBrowserSelectResponses.last.selectedIndices,
        equals(<int>[2]),
      );

      // 2. Multi-select with >=12 options shows live search filter & Apply.
      fake.recordedBrowserSelectResponses.clear();
      fake.emitBrowserSelectMenu(
        BrowserSelectMenu(
          targetId: tabId,
          selectId: 2,
          label: 'Tags',
          multiple: true,
          options: <BrowserSelectOption>[
            for (int i = 0; i < 14; i++)
              BrowserSelectOption(
                index: i,
                label: 'Tag $i',
                value: 'tag-$i',
                selected: i == 0,
              ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      final Finder filterField = find.byKey(const Key('browser-select-filter'));
      expect(filterField, findsOneWidget);
      await tester.enterText(filterField, '12');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tag 12'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Apply (2)'));
      await tester.pumpAndSettle();

      expect(fake.recordedBrowserSelectResponses, hasLength(1));
      expect(fake.recordedBrowserSelectResponses.last.selectId, 2);
      expect(
        fake.recordedBrowserSelectResponses.last.selectedIndices,
        equals(<int>[0, 12]),
      );

      // 3. Dismissing sends null selectedIndices cleanly.
      fake.recordedBrowserSelectResponses.clear();
      fake.emitBrowserSelectMenu(
        BrowserSelectMenu(
          targetId: tabId,
          selectId: 3,
          label: 'Theme',
          multiple: false,
          options: const <BrowserSelectOption>[
            BrowserSelectOption(index: 0, label: 'Light', value: 'light'),
            BrowserSelectOption(index: 1, label: 'Dark', value: 'dark'),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(fake.recordedBrowserSelectResponses, hasLength(1));
      expect(fake.recordedBrowserSelectResponses.last.selectId, 3);
      expect(fake.recordedBrowserSelectResponses.last.selectedIndices, isNull);
    },
  );

  testWidgets(
    'IME queue never wedges after idle Submit/Tab or no-op edit before pasting OTP code',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(_wrap(data, const SpeedDialShell()));
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.byKey(const Key('toggle-browser-button')));
      await tester.pump();
      await _waitForDecodedFrame(tester, data);

      final String tabId = data.browser.activeTargetId!;

      // 1. Enter email and submit via Enter/Done while the IME queue is idle
      // (previously `_flushImeQueue` completed synchronously before assigning
      // `_imeFlushFuture = run`, permanently wedging all later IME edits!).
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'email',
          autocomplete: 'email',
          value: '',
          hasValue: false,
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      final Finder imeFinder = find.byKey(const Key('browser-ime-field'));
      expect(imeFinder, findsOneWidget);

      await tester.enterText(imeFinder, 'nigel@baillie.dev');
      await tester.pump(const Duration(milliseconds: 30));
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'email',
          autocomplete: 'email',
          value: 'nigel@baillie.dev',
          hasValue: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 30));

      // Tap Submit (Enter) and Tab while `_pendingImeText == null`.
      await tester.tap(find.byTooltip('Submit (Enter)'));
      await tester.pump(const Duration(milliseconds: 30));
      await tester.tap(find.byTooltip('Tab'));
      await tester.pump(const Duration(milliseconds: 30));

      // 2. Navigate to Email OTP screen: blur then focus one-time-code input.
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(targetId: tabId, focused: false),
      );
      await tester.pump(const Duration(milliseconds: 30));
      fake.emitFakeBrowserFocus(
        BrowserInputFocus(
          targetId: tabId,
          focused: true,
          inputType: 'one-time-code',
          autocomplete: 'one-time-code',
          placeholder: '0',
          value: '',
          hasValue: false,
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      // Paste the 6-digit OTP code: MUST deliver `620313` immediately.
      fake.recordedBrowserText.clear();
      await tester.enterText(imeFinder, '620313');
      await tester.pump(const Duration(milliseconds: 50));
      expect(fake.recordedBrowserText, equals(<String>['620313']));

      // Wait past the reconcile window while remote box reports empty (as on a
      // 6-box OTP where box 6 cleared or moved): must NOT duplicate `620313`.
      fake.recordedBrowserText.clear();
      await tester.pump(const Duration(milliseconds: 700));
      expect(fake.recordedBrowserText, isEmpty);
    },
  );
}
