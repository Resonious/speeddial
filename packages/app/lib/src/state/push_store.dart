import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../api/daemon_client.dart';
import '../push/push_platform.dart';
import 'store_base.dart';

/// Coordinates Android FCM device registration, daemon-side registered device
/// lists, and active conversation hints for foreground notification suppression.
class PushStore extends StoreBase {
  PushStore({
    required DaemonClient Function(String daemonId) clientFor,
    required Iterable<String> Function() connectedDaemonIds,
    List<Map<String, String>> Function()? activeEndpointConfigs,
    PushPlatformBridge? bridge,
  }) : _clientFor = clientFor, // ignore: prefer_initializing_formals
       _connectedDaemonIds = connectedDaemonIds, // ignore: prefer_initializing_formals
       _activeEndpointConfigs =
           activeEndpointConfigs, // ignore: prefer_initializing_formals
       _bridge = bridge ?? MethodChannelPushBridge();

  static const String deviceIdStorageKey = 'speeddial.push.deviceId.v1';

  final DaemonClient Function(String daemonId) _clientFor;
  final Iterable<String> Function() _connectedDaemonIds;
  final List<Map<String, String>> Function()? _activeEndpointConfigs;
  final PushPlatformBridge _bridge;
  String? _lastSyncedEndpointsJson;

  String? _deviceId;
  PushPlatformStatus _platform = const PushPlatformStatus.unsupported();
  final Map<String, List<PushDevice>> _devicesByDaemon =
      <String, List<PushDevice>>{};
  final Set<String> _loadingDaemons = <String>{};
  final Set<String> _testingDaemons = <String>{};
  final Map<String, String> _registeredTokensByDaemon = <String, String>{};
  final Map<String, Future<void>> _registrationInFlight =
      <String, Future<void>>{};
  final Map<String, StreamSubscription<List<PushDevice>>> _devicesSubs =
      <String, StreamSubscription<List<PushDevice>>>{};
  StreamSubscription<String>? _tokenSub;
  bool _initialized = false;
  bool _bridgeReady = false;
  Object? _lastError;

  String? get deviceId => _deviceId;
  PushPlatformStatus get platform => _platform;
  bool get isSupported => _platform.supported;
  bool get isConfigured => _platform.configured;
  PushPermissionStatus get permission => _platform.permission;
  String? get token => _platform.token;
  Object? get lastError => _lastError;

  Stream<String> get notificationLinks => _bridge.notificationLinks;

  List<PushDevice> devicesFor(String daemonId) =>
      List<PushDevice>.unmodifiable(
        _devicesByDaemon[daemonId] ?? const <PushDevice>[],
      );

  bool isLoadingDevices(String daemonId) => _loadingDaemons.contains(daemonId);

  bool isTesting(String daemonId) => _testingDaemons.contains(daemonId);

  bool isCurrentDeviceRegisteredOn(String daemonId) {
    final String? id = _deviceId;
    if (id == null) return false;
    final List<PushDevice>? devices = _devicesByDaemon[daemonId];
    if (devices != null) {
      return devices.any((PushDevice device) => device.id == id);
    }
    return _registeredTokensByDaemon.containsKey(daemonId);
  }

  /// Loads/generates the stable per-install device ID, queries platform push
  /// capabilities, and registers with already-connected daemons when ready.
  Future<void> init() async {
    if (_initialized || isDisposed) return;
    _initialized = true;
    if (!_bridge.isSupported) {
      _platform = const PushPlatformStatus.unsupported();
      notifyListeners();
      return;
    }
    _deviceId = await _loadOrCreateDeviceId();
    if (isDisposed) return;
    _tokenSub = _bridge.tokenRefreshes.listen(_onTokenRefreshed);
    _platform = await _bridge.getStatus();
    if (isDisposed) return;
    _bridgeReady = true;
    syncNativeEndpoints(force: true);
    notifyListeners();
    if (_canAutoRegister) {
      unawaited(syncConnectedDaemons());
    }
  }

  /// Syncs active daemon endpoint URLs/tokens to native Android storage so
  /// inline notification replies and permission actions can reach daemons even
  /// when the Flutter UI is closed.
  void syncNativeEndpoints({bool force = false}) {
    if (!_bridgeReady || !_bridge.isSupported || isDisposed) return;
    final List<Map<String, String>>? endpoints = _activeEndpointConfigs?.call();
    if (endpoints == null) return;
    final String encoded = jsonEncode(endpoints);
    if (!force && encoded == _lastSyncedEndpointsJson) return;
    _lastSyncedEndpointsJson = encoded;
    unawaited(_bridge.syncEndpoints(endpoints));
  }

  Future<String?> takeInitialNotificationLink() => _bridge.takeInitialLink();

  /// Updates the currently visible session/Buddy so native Android can
  /// suppress duplicate notifications while the user is actively viewing it.
  void updateActiveTarget({String? sessionId, String? buddyId}) {
    if (!_bridgeReady || !_bridge.isSupported || isDisposed) return;
    unawaited(
      _bridge.setActiveTarget(sessionId: sessionId, buddyId: buddyId),
    );
  }

  bool get _canAutoRegister =>
      _platform.supported &&
      _platform.configured &&
      _platform.permission == PushPermissionStatus.granted &&
      _platform.token != null &&
      _deviceId != null;

  void _onTokenRefreshed(String newToken) {
    if (isDisposed) return;
    _platform = PushPlatformStatus(
      supported: _platform.supported,
      configured: true,
      permission: _platform.permission,
      token: newToken,
      deviceName: _platform.deviceName,
    );
    notifyListeners();
    if (_canAutoRegister) {
      unawaited(syncConnectedDaemons());
    }
  }

  /// Re-checks platform status (for example after returning from Android
  /// system notification settings) and syncs with connected daemons.
  Future<void> refreshPlatformStatus() async {
    if (!_bridge.isSupported || isDisposed) return;
    _deviceId ??= await _loadOrCreateDeviceId();
    _platform = await _bridge.getStatus();
    if (isDisposed) return;
    notifyListeners();
    if (_canAutoRegister) {
      await syncConnectedDaemons();
    }
  }

  /// Prompts the user for Android notification permission, refreshes the FCM
  /// token, and registers this device with all connected daemons.
  Future<PushPermissionStatus> requestPermissionAndRegister() async {
    if (!_bridge.isSupported || isDisposed) {
      return PushPermissionStatus.unknown;
    }
    _deviceId ??= await _loadOrCreateDeviceId();
    final PushPermissionStatus permission = await _bridge.requestPermission();
    _platform = await _bridge.getStatus();
    if (_platform.permission != permission) {
      _platform = PushPlatformStatus(
        supported: _platform.supported,
        configured: _platform.configured,
        permission: permission,
        token: _platform.token,
        deviceName: _platform.deviceName,
      );
    }
    if (isDisposed) return permission;
    notifyListeners();
    if (_canAutoRegister) {
      await syncConnectedDaemons();
    }
    return permission;
  }

  /// Registers this device on every currently connected daemon whose token
  /// has not yet been synced.
  Future<void> syncConnectedDaemons() async {
    if (!_canAutoRegister || isDisposed) return;
    final List<String> daemons = _connectedDaemonIds().toList(growable: false);
    await Future.wait<void>(
      daemons.map((String daemonId) async {
        try {
          await _ensureRegistered(daemonId);
        } on Object catch (error) {
          // Best-effort background sync; explicit UI actions rethrow.
          debugPrint('Push registration skipped for $daemonId: $error');
        }
      }),
    );
  }

  /// Explicitly registers this device on [daemonId], throwing on failure.
  Future<PushDevice> registerCurrentDevice(String daemonId) async {
    if (!_bridge.isSupported) {
      throw StateError('Push notifications are not supported on this device.');
    }
    _deviceId ??= await _loadOrCreateDeviceId();
    _platform = await _bridge.getStatus();
    if (!_platform.configured) {
      throw StateError(
        'Firebase is not configured in this Android build (missing google-services.json).',
      );
    }
    if (_platform.permission != PushPermissionStatus.granted) {
      throw StateError('Notification permission has not been granted.');
    }
    final String? fcmToken = _platform.token;
    if (fcmToken == null || fcmToken.isEmpty) {
      throw StateError('Could not obtain an FCM token from Google Play services.');
    }
    _ensureDevicesSubscription(daemonId);
    try {
      final PushDevice device = await _clientFor(daemonId).registerPushDevice(
        deviceId: _deviceId!,
        platform: PushPlatform.fcm,
        token: fcmToken,
        name: _platform.deviceName,
      );
      _registeredTokensByDaemon[daemonId] = fcmToken;
      _upsertLocalDevice(daemonId, device);
      _lastError = null;
      notifyListeners();
      return device;
    } catch (error) {
      _lastError = error;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> _ensureRegistered(String daemonId) {
    final String? fcmToken = _platform.token;
    final String? id = _deviceId;
    if (fcmToken == null || id == null) return Future<void>.value();
    if (_registeredTokensByDaemon[daemonId] == fcmToken) {
      return Future<void>.value();
    }
    final Future<void>? existing = _registrationInFlight[daemonId];
    if (existing != null) return existing;
    _ensureDevicesSubscription(daemonId);
    final Future<void> task = _clientFor(daemonId)
        .registerPushDevice(
          deviceId: id,
          platform: PushPlatform.fcm,
          token: fcmToken,
          name: _platform.deviceName,
        )
        .then((PushDevice device) {
          if (isDisposed) return;
          _registeredTokensByDaemon[daemonId] = fcmToken;
          _upsertLocalDevice(daemonId, device);
          notifyListeners();
        })
        .whenComplete(() {
          _registrationInFlight.remove(daemonId);
        });
    _registrationInFlight[daemonId] = task;
    return task;
  }

  /// Drops cached registration state for [daemonId] when its connection resets
  /// or is removed so the next connect re-registers cleanly.
  void forgetDaemonRegistration(String daemonId) {
    _registeredTokensByDaemon.remove(daemonId);
  }

  void _ensureDevicesSubscription(String daemonId) {
    if (_devicesSubs.containsKey(daemonId)) return;
    _devicesSubs[daemonId] = _clientFor(daemonId).pushDevicesUpdates.listen((
      List<PushDevice> devices,
    ) {
      if (isDisposed) return;
      _devicesByDaemon[daemonId] = List<PushDevice>.of(devices);
      final String? id = _deviceId;
      if (id != null && !devices.any((PushDevice d) => d.id == id)) {
        _registeredTokensByDaemon.remove(daemonId);
      }
      notifyListeners();
    });
  }

  void _upsertLocalDevice(String daemonId, PushDevice device) {
    final List<PushDevice> list = List<PushDevice>.of(
      _devicesByDaemon[daemonId] ?? const <PushDevice>[],
    );
    list.removeWhere((PushDevice existing) => existing.id == device.id);
    list.insert(0, device);
    _devicesByDaemon[daemonId] = list;
  }

  Future<void> refreshDevices(String daemonId) async {
    _ensureDevicesSubscription(daemonId);
    _loadingDaemons.add(daemonId);
    notifyListeners();
    try {
      _devicesByDaemon[daemonId] = List<PushDevice>.of(
        await _clientFor(daemonId).listPushDevices(),
      );
      _lastError = null;
    } catch (error) {
      _lastError = error;
      rethrow;
    } finally {
      _loadingDaemons.remove(daemonId);
      notifyListeners();
    }
  }

  Future<void> removeDevice(String daemonId, String targetDeviceId) async {
    _ensureDevicesSubscription(daemonId);
    try {
      await _clientFor(daemonId).unregisterPushDevice(targetDeviceId);
      final List<PushDevice>? existing = _devicesByDaemon[daemonId];
      if (existing != null) {
        existing.removeWhere((PushDevice device) => device.id == targetDeviceId);
      }
      if (targetDeviceId == _deviceId) {
        _registeredTokensByDaemon.remove(daemonId);
      }
      _lastError = null;
      notifyListeners();
    } catch (error) {
      _lastError = error;
      notifyListeners();
      rethrow;
    }
  }

  Future<PushTestResult> sendTest(String daemonId, {String? deviceId}) async {
    _ensureDevicesSubscription(daemonId);
    _testingDaemons.add(daemonId);
    notifyListeners();
    try {
      final PushTestResult result = await _clientFor(
        daemonId,
      ).sendTestPush(deviceId: deviceId);
      _lastError = null;
      return result;
    } catch (error) {
      _lastError = error;
      rethrow;
    } finally {
      _testingDaemons.remove(daemonId);
      notifyListeners();
    }
  }

  static Future<String> _loadOrCreateDeviceId() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? saved = prefs.getString(deviceIdStorageKey);
    if (saved != null && saved.trim().isNotEmpty) return saved.trim();
    final String generated = _generateDeviceId();
    await prefs.setString(deviceIdStorageKey, generated);
    return generated;
  }

  static String _generateDeviceId() {
    final Random random = Random.secure();
    final StringBuffer buffer = StringBuffer('and-');
    for (int i = 0; i < 16; i += 1) {
      buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  @override
  void dispose() {
    unawaited(_tokenSub?.cancel());
    for (final StreamSubscription<List<PushDevice>> sub
        in _devicesSubs.values) {
      unawaited(sub.cancel());
    }
    _devicesSubs.clear();
    _bridge.dispose();
    super.dispose();
  }
}
