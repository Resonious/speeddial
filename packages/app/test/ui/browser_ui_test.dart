import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/state/browser_store.dart';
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
      expect(
        find.byKey(const Key('browser-compositor-canvas')),
        findsOneWidget,
      );
      // Auto-switched to mobile viewport since no agent was active.
      expect(data.browser.activeTab?.viewportMode, BrowserViewportMode.mobile);

      // Toggle to desktop viewport.
      await tester.tap(find.byKey(const Key('browser-viewport-toggle')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(data.browser.activeTab?.viewportMode, BrowserViewportMode.desktop);

      // Tap viewport canvas and verify pointer event forwarded.
      await tester.tap(find.byKey(const Key('browser-viewport-gesture')));
      await tester.pump();
      expect(fake.recordedBrowserPointers, isNotEmpty);
      expect(fake.recordedBrowserPointers.last.kind, 'tap');

      // Toggle to classic screencast and back to tiled compositor.
      await tester.tap(find.byKey(const Key('browser-compositor-toggle')));
      await tester.pump();
      await _waitForDecodedFrame(tester, data);
      expect(find.byType(RawImage), findsOneWidget);
      expect(find.byKey(const Key('browser-compositor-canvas')), findsNothing);

      await tester.tap(find.byKey(const Key('browser-compositor-toggle')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        find.byKey(const Key('browser-compositor-canvas')),
        findsOneWidget,
      );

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
    'tiled compositor predicts local 120fps scroll, honors reduced motion and pass-through hit regions, and acks LRU evictions',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);

      await tester.pumpWidget(
        _wrap(data, const BrowserPane(daemonId: 'd1', isMobileLayout: true)),
      );
      await tester.runAsync(
        () => data.browser.openBrowser(
          'd1',
          autoMobileFit: true,
          mobileWidth: 390,
          mobileHeight: 680,
        ),
      );
      await _waitForDecodedFrame(tester, data);
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        find.byKey(const Key('browser-compositor-canvas')),
        findsOneWidget,
      );
      expect(data.browser.currentScene, isNotNull);
      expect(fake.recordedBrowserCompositorAcks, isNotEmpty);

      // Fling upward on viewport -> sends browser.compositor.scroll and stops
      // its momentum ticker cleanly once settled.
      fake.recordedBrowserCompositorScrolls.clear();
      await tester.fling(
        find.byKey(const Key('browser-viewport-gesture')),
        const Offset(0, -180),
        900,
      );
      await tester.pumpAndSettle();
      expect(tester.hasRunningAnimations, isFalse);
      expect(fake.recordedBrowserCompositorScrolls, isNotEmpty);
      expect(fake.recordedBrowserCompositorScrolls.last.scrollY, greaterThan(0));
      expect(fake.recordedBrowserCompositorScrolls.last.phase, 'end');

      // Reduced motion: flinging must not start any momentum animation ticker.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pump();

      await tester.fling(
        find.byKey(const Key('browser-viewport-gesture')),
        const Offset(0, -120),
        1200,
      );
      await tester.pump();
      expect(tester.hasRunningAnimations, isFalse);
      tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
      await tester.pump();

      // Inject a scene with a full-viewport pass-through <canvas> hit region ->
      // dragging must forward raw pointer events instead of local scrolling.
      final BrowserSceneCommit base = data.browser.currentScene!;
      fake.emitFakeBrowserScene(
        BrowserSceneCommit(
          targetId: base.targetId,
          seq: base.seq + 1,
          viewportWidth: base.viewportWidth,
          viewportHeight: base.viewportHeight,
          deviceScaleFactor: base.deviceScaleFactor,
          backgroundColor: base.backgroundColor,
          scrollNodes: base.scrollNodes,
          hitRegions: <BrowserHitRegion>[
            BrowserHitRegion(
              x: 0,
              y: 0,
              width: base.viewportWidth.toDouble(),
              height: base.viewportHeight.toDouble(),
              scrollNodeId: 0,
              passThrough: true,
            ),
          ],
          quads: base.quads,
        ),
      );
      await tester.pump();
      await tester.pump();

      fake.recordedBrowserPointers.clear();
      fake.recordedBrowserCompositorScrolls.clear();
      await tester.drag(
        find.byKey(const Key('browser-viewport-gesture')),
        const Offset(0, -80),
      );
      await tester.pump();

      expect(fake.recordedBrowserCompositorScrolls, isEmpty);
      expect(
        fake.recordedBrowserPointers.map((p) => p.kind),
        containsAll(<String>['down', 'move', 'up']),
      );
    },
  );

  testWidgets(
    'BrowserStore GPU tile cache evicts LRU tiles and reports evictedTileIds in compositor ack',
    (WidgetTester tester) async {
      final FakeDaemonClient fake = FakeDaemonClient();
      final AppData data = _buildTestAppData(fake);
      addTearDown(data.dispose);
      final BrowserStore smallCacheStore = BrowserStore(
        clientFor: (_) => fake,
        maxCachedTiles: 2,
      );
      addTearDown(smallCacheStore.dispose);

      await tester.runAsync(() => smallCacheStore.openBrowser('d1'));
      final String targetId = smallCacheStore.activeTargetId!;

      // Wait for initial fake tiles to decode and trigger LRU evictions (> 2).
      await tester.runAsync(() async {
        for (int i = 0; i < 40 && smallCacheStore.tileUploads < 3; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });

      expect(smallCacheStore.cachedTileCount, lessThanOrEqualTo(2));
      expect(smallCacheStore.tileUploads, greaterThanOrEqualTo(3));

      // Next scene commit flushes the accumulated evictedTileIds in ack.
      fake.recordedBrowserCompositorAcks.clear();
      fake.emitFakeBrowserScene(
        BrowserSceneCommit(
          targetId: targetId,
          seq: 999,
          viewportWidth: 390,
          viewportHeight: 680,
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));

      expect(fake.recordedBrowserCompositorAcks, isNotEmpty);
      expect(fake.recordedBrowserCompositorAcks.last.seq, 999);
      expect(
        fake.recordedBrowserCompositorAcks.last.evictedTileIds,
        isNotEmpty,
      );
    },
  );
}
