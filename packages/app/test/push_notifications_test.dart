import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speeddial_app/main.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/push/push_platform.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/state/session_link_store.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/settings/push_settings_page.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

class _FakePushBridge implements PushPlatformBridge {
  _FakePushBridge({
    this.configured = true,
    this.permission = PushPermissionStatus.granted,
    this.token = 'fcm_token_fake_0123456789abcdefghijklmnopqrstuvwxyz',
  });

  final bool supported = true;
  bool configured;
  PushPermissionStatus permission;
  String? token;
  final String deviceName = 'Google Pixel 9';
  final PushPermissionStatus permissionAfterRequest =
      PushPermissionStatus.granted;
  String? initialLink;

  final List<({String? sessionId, String? buddyId})> activeTargets =
      <({String? sessionId, String? buddyId})>[];
  List<Map<String, String>> syncedEndpoints = <Map<String, String>>[];
  final StreamController<String> _tokenRefreshes =
      StreamController<String>.broadcast();
  final StreamController<String> _notificationLinks =
      StreamController<String>.broadcast();

  @override
  bool get isSupported => supported;

  @override
  Stream<String> get tokenRefreshes => _tokenRefreshes.stream;

  @override
  Stream<String> get notificationLinks => _notificationLinks.stream;

  void emitTokenRefresh(String newToken) {
    token = newToken;
    _tokenRefreshes.add(newToken);
  }

  @override
  Future<PushPlatformStatus> getStatus() async => PushPlatformStatus(
    supported: supported,
    configured: configured,
    permission: permission,
    token: token,
    deviceName: deviceName,
  );

  @override
  Future<PushPermissionStatus> requestPermission() async {
    permission = permissionAfterRequest;
    return permission;
  }

  @override
  Future<void> setActiveTarget({String? sessionId, String? buddyId}) async {
    activeTargets.add((sessionId: sessionId, buddyId: buddyId));
  }

  @override
  Future<void> syncEndpoints(List<Map<String, String>> endpoints) async {
    syncedEndpoints = endpoints;
  }

  @override
  Future<String?> takeInitialLink() async => initialLink;

  @override
  void dispose() {
    unawaited(_tokenRefreshes.close());
    unawaited(_notificationLinks.close());
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('PushStore', () {
    test('auto-registers connected daemons and re-registers on token refresh', () async {
      final FakeDaemonClient client = FakeDaemonClient();
      final _FakePushBridge bridge = _FakePushBridge();
      final AppData data = AppData(pushBridge: bridge)
        ..registerClient('d1', client);
      addTearDown(() async {
        data.dispose();
        await client.dispose();
      });

      await data.push.init();
      await data.push.syncConnectedDaemons();

      final List<PushDevice> devices = await client.listPushDevices();
      expect(devices, hasLength(1));
      expect(devices.single.name, 'Google Pixel 9');
      expect(
        client.registeredPushToken(devices.single.id),
        'fcm_token_fake_0123456789abcdefghijklmnopqrstuvwxyz',
      );

      bridge.emitTokenRefresh(
        'fcm_token_refreshed_999999999999999999999999999999',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        client.registeredPushToken(devices.single.id),
        'fcm_token_refreshed_999999999999999999999999999999',
      );
    });

    test('forwards selection changes to native active target hint', () async {
      final _FakePushBridge bridge = _FakePushBridge();
      final AppData data = AppData(pushBridge: bridge);
      addTearDown(data.dispose);

      await data.push.init();
      data.selection.selectSession(
        daemonId: 'd1',
        projectId: 'p1',
        sessionId: 's1',
      );
      data.selection.selectBuddy(daemonId: 'd1', buddyId: 'b1');

      expect(bridge.activeTargets, hasLength(2));
      expect(bridge.activeTargets[0], (sessionId: 's1', buddyId: null));
      expect(bridge.activeTargets[1], (sessionId: null, buddyId: 'b1'));
    });

    test('syncs active daemon endpoints to native storage for inline replies', () async {
      final _FakePushBridge bridge = _FakePushBridge();
      final ConnectionsStore connections = ConnectionsStore();
      await connections.addEndpoint(
        id: 'd1',
        name: 'Workstation',
        url: 'ws://100.64.0.2:7331/ws',
        token: 'secret-tok',
        persist: false,
      );
      final NoiseKeyPair relayKey = NoiseKeyPair.generate();
      final String relayUrl = RelayAddress(
        publicKey: relayKey.publicKey,
      ).toEndpointUri().toString();
      await connections.addEndpoint(
        id: 'd2',
        name: 'Relayed',
        url: relayUrl,
        token: 'relay-tok',
        persist: false,
      );
      final AppData data = AppData(
        connections: connections,
        pushBridge: bridge,
      );
      addTearDown(data.dispose);

      // Simulate startup connection status updates firing before push.init().
      // This must not poison the dedup cache before the native bridge attaches.
      connections.setStatus('d1', ConnectionStatus.connecting);
      expect(bridge.syncedEndpoints, isEmpty);

      await data.push.init();
      expect(bridge.syncedEndpoints, hasLength(2));
      expect(bridge.syncedEndpoints[0]['url'], 'ws://100.64.0.2:7331/ws');
      expect(bridge.syncedEndpoints[0]['token'], 'secret-tok');
      expect(bridge.syncedEndpoints[1]['url'], relayUrl);
      expect(bridge.syncedEndpoints[1]['token'], 'relay-tok');
    });

    testWidgets(
      'PushStore syncs relayed endpoints over MethodChannelPushBridge after startup connection updates',
      (WidgetTester tester) async {
        const MethodChannel channel = MethodChannel('sh.speeddial/push_test');
        final List<MethodCall> calls = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (MethodCall call) async {
            calls.add(call);
            if (call.method == 'getStatus') {
              return <String, Object?>{
                'configured': true,
                'permission': 'granted',
                'token': 'tok-123',
                'deviceName': 'Pixel',
              };
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          );
        });

        final FakeDaemonClient client = FakeDaemonClient();
        final ConnectionsStore connections = ConnectionsStore();
        await connections.addEndpoint(
          id: 'd1',
          name: 'Relayed',
          url: 'speeddial+relay://v1/MeAwP9ZBjS8MDni5HyLoyq7Q-0hmbc9HZuSDRPcbj2I',
          token: 'tok',
          persist: false,
        );
        final MethodChannelPushBridge bridge = MethodChannelPushBridge(
          channel: channel,
        );
        final AppData data = AppData(
          connections: connections,
          pushBridge: bridge,
        )..registerClient('d1', client);
        addTearDown(() async {
          data.dispose();
          await client.dispose();
        });

        // Mirrors main.dart where connectAll() notifies before push.init().
        connections.setStatus('d1', ConnectionStatus.connecting);
        expect(calls, isEmpty);

        await data.push.init();
        expect(
          calls.map((MethodCall c) => c.method),
          containsAllInOrder(<String>['getStatus', 'syncEndpoints']),
        );
        final MethodCall syncCall = calls.firstWhere(
          (MethodCall c) => c.method == 'syncEndpoints',
        );
        final List<Object?> synced =
            (syncCall.arguments as Map<Object?, Object?>)['endpoints']
                as List<Object?>;
        expect(synced, hasLength(1));
        expect(
          (synced.single as Map<Object?, Object?>)['url'],
          'speeddial+relay://v1/MeAwP9ZBjS8MDni5HyLoyq7Q-0hmbc9HZuSDRPcbj2I',
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  });

  group('PushSettingsPage mobile push UI', () {
    testWidgets('toggles per-daemon mobile push, allows permission, sends test, removes device', (
      WidgetTester tester,
    ) async {
      final FakeDaemonClient client = FakeDaemonClient();
      final _FakePushBridge bridge = _FakePushBridge(
        permission: PushPermissionStatus.notDetermined,
      );
      final AppData data = AppData(pushBridge: bridge)
        ..registerClient('d1', client);
      addTearDown(() async {
        data.dispose();
        await client.dispose();
      });
      await data.push.init();

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: const PushSettingsPage(
              daemonId: 'd1',
              daemonName: 'Workstation',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final Finder scrollable = find.byType(Scrollable).first;

      // Per-daemon push toggle starts enabled.
      final Finder pushSwitch = find.byKey(
        const ValueKey<String>('mobile-push-switch'),
      );
      await tester.scrollUntilVisible(pushSwitch, 200, scrollable: scrollable);
      expect(tester.widget<SwitchListTile>(pushSwitch).value, isTrue);

      await tester.tap(pushSwitch);
      await tester.pumpAndSettle();
      expect((await client.daemonSettings()).mobilePushEnabled, isFalse);

      // Permission prompt registers this phone.
      final Finder allowBtn = find.byKey(
        const ValueKey<String>('push-request-permission'),
      );
      await tester.scrollUntilVisible(allowBtn, 200, scrollable: scrollable);
      await tester.tap(allowBtn);
      await tester.pumpAndSettle();
      expect(find.text('Google Pixel 9'), findsOneWidget);
      expect(find.text('This phone'), findsOneWidget);

      // Send test push notification.
      final Finder testBtn = find.byKey(
        const ValueKey<String>('push-send-test'),
      );
      await tester.scrollUntilVisible(testBtn, 200, scrollable: scrollable);
      await tester.tap(testBtn);
      await tester.pumpAndSettle();
      expect(client.testPushCalls, 1);

      // Remove the registered device.
      final String deviceId = data.push.deviceId!;
      final Finder removeBtn = find.byKey(
        ValueKey<String>('push-device-remove-$deviceId'),
      );
      await tester.scrollUntilVisible(removeBtn, 200, scrollable: scrollable);
      await tester.tap(removeBtn);
      await tester.pumpAndSettle();
      expect(await client.listPushDevices(), isEmpty);
    });

    testWidgets('shows unconfigured hint when google-services.json is absent', (
      WidgetTester tester,
    ) async {
      final FakeDaemonClient client = FakeDaemonClient();
      final _FakePushBridge bridge = _FakePushBridge(
        configured: false,
        token: null,
      );
      final AppData data = AppData(pushBridge: bridge)
        ..registerClient('d1', client);
      addTearDown(() async {
        data.dispose();
        await client.dispose();
      });
      await data.push.init();

      await tester.pumpWidget(
        AppScope(
          data: data,
          child: MaterialApp(
            theme: buildSpeedDialTheme(),
            home: const PushSettingsPage(
              daemonId: 'd1',
              daemonName: 'Workstation',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.textContaining('Firebase is not configured'),
        200,
      );
      expect(
        find.textContaining('Firebase is not configured'),
        findsOneWidget,
      );
    });
  });

  group('SessionLinkStore.openBuddy', () {
    test('resolves a BuddyLink across active daemons and selects the Buddy', () async {
      final FakeDaemonClient client = FakeDaemonClient();
      final Buddy created = await client.createBuddy(
        name: 'Chef',
        providerId: 'fake',
      );
      final ConnectionsStore connections = ConnectionsStore();
      await connections.addEndpoint(
        id: 'd1',
        name: 'Demo',
        url: 'ws://127.0.0.1:1/ws',
        token: '',
        persist: false,
      );
      final AppData data = AppData(connections: connections)
        ..registerClient('d1', client);
      final SessionLinkStore links = SessionLinkStore(data);
      addTearDown(() async {
        links.dispose();
        data.dispose();
        await client.dispose();
      });

      final bool opened = await links.openBuddy(BuddyLink(buddyId: created.id));
      expect(opened, isTrue);
      expect(data.selection.selectedDaemonId, 'd1');
      expect(data.selection.selectedBuddyId, created.id);
      expect(data.buddies.buddyById('d1', created.id)?.name, 'Chef');
    });

    testWidgets('notification tap opens BuddyChatPane even on cold start', (
      WidgetTester tester,
    ) async {
      final FakeDaemonClient client = FakeDaemonClient();
      final Buddy created = await client.createBuddy(
        name: 'Chef',
        providerId: 'fake',
      );
      final _FakePushBridge bridge = _FakePushBridge()
        ..initialLink = BuddyLink(buddyId: created.id).toUri().toString();
      final ConnectionsStore connections = ConnectionsStore();
      await connections.addEndpoint(
        id: 'd1',
        name: 'Demo',
        url: 'ws://127.0.0.1:1/ws',
        token: '',
        persist: false,
      );
      final AppData data = AppData(
        connections: connections,
        pushBridge: bridge,
      )..registerClient('d1', client);
      addTearDown(() async {
        data.dispose();
        await client.dispose();
      });

      await tester.pumpWidget(SpeedDialApp(data: data));
      await tester.pumpAndSettle();

      expect(data.selection.selectedDaemonId, 'd1');
      expect(data.selection.selectedBuddyId, created.id);
      expect(find.text('Select a Buddy to start chatting.'), findsNothing);
      expect(find.text('Chef'), findsWidgets);
    });
  });
}
