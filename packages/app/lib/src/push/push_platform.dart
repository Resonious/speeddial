import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Platform notification permission state.
enum PushPermissionStatus {
  unknown,
  notDetermined,
  granted,
  denied;

  static PushPermissionStatus parse(String? value) => switch (value) {
    'granted' => PushPermissionStatus.granted,
    'denied' => PushPermissionStatus.denied,
    'notDetermined' => PushPermissionStatus.notDetermined,
    _ => PushPermissionStatus.unknown,
  };
}

/// Snapshot of local platform push capabilities and FCM token state.
@immutable
class PushPlatformStatus {
  const PushPlatformStatus({
    required this.supported,
    required this.configured,
    required this.permission,
    this.token,
    this.deviceName,
  });

  const PushPlatformStatus.unsupported()
    : supported = false,
      configured = false,
      permission = PushPermissionStatus.unknown,
      token = null,
      deviceName = null;

  final bool supported;
  final bool configured;
  final PushPermissionStatus permission;
  final String? token;
  final String? deviceName;
}

/// Platform boundary for native push notifications (FCM on Android).
abstract class PushPlatformBridge {
  bool get isSupported;

  Future<PushPlatformStatus> getStatus();

  Future<PushPermissionStatus> requestPermission();

  Future<void> setActiveTarget({String? sessionId, String? buddyId});

  Future<void> syncEndpoints(List<Map<String, String>> endpoints);

  Future<String?> takeInitialLink();

  Stream<String> get tokenRefreshes;

  Stream<String> get notificationLinks;

  void dispose();
}

/// Default platform implementation backed by `sh.speeddial/push` on Android
/// and a no-op stub on other platforms.
class MethodChannelPushBridge implements PushPlatformBridge {
  MethodChannelPushBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('sh.speeddial/push');

  final MethodChannel _channel;
  final StreamController<String> _tokenRefreshes =
      StreamController<String>.broadcast();
  final StreamController<String> _notificationLinks =
      StreamController<String>.broadcast();
  bool _attached = false;
  bool _disposed = false;

  void _ensureAttached() {
    if (_attached || _disposed || !isSupported) return;
    _attached = true;
    _channel.setMethodCallHandler(_handleCall);
  }

  @override
  bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  Stream<String> get tokenRefreshes => _tokenRefreshes.stream;

  @override
  Stream<String> get notificationLinks => _notificationLinks.stream;

  Future<Object?> _handleCall(MethodCall call) async {
    if (_disposed) return null;
    switch (call.method) {
      case 'onTokenRefresh':
        final Object? token = call.arguments;
        if (token is String && token.trim().isNotEmpty) {
          _tokenRefreshes.add(token.trim());
        }
      case 'onNotificationLink':
        final Object? link = call.arguments;
        if (link is String && link.trim().isNotEmpty) {
          _notificationLinks.add(link.trim());
        }
    }
    return null;
  }

  @override
  Future<PushPlatformStatus> getStatus() async {
    if (!isSupported) return const PushPlatformStatus.unsupported();
    _ensureAttached();
    try {
      final Map<Object?, Object?>? raw = await _channel
          .invokeMapMethod<Object?, Object?>('getStatus');
      if (raw == null) return const PushPlatformStatus.unsupported();
      final String? token = raw['token'] as String?;
      final String? deviceName = raw['deviceName'] as String?;
      return PushPlatformStatus(
        supported: true,
        configured: raw['configured'] == true,
        permission: PushPermissionStatus.parse(raw['permission'] as String?),
        token: token == null || token.trim().isEmpty ? null : token.trim(),
        deviceName: deviceName == null || deviceName.trim().isEmpty
            ? null
            : deviceName.trim(),
      );
    } on MissingPluginException {
      return const PushPlatformStatus.unsupported();
    } on PlatformException {
      return const PushPlatformStatus(
        supported: true,
        configured: false,
        permission: PushPermissionStatus.unknown,
      );
    }
  }

  @override
  Future<PushPermissionStatus> requestPermission() async {
    if (!isSupported) return PushPermissionStatus.unknown;
    _ensureAttached();
    try {
      final String? raw = await _channel.invokeMethod<String>(
        'requestPermission',
      );
      return PushPermissionStatus.parse(raw);
    } on MissingPluginException {
      return PushPermissionStatus.unknown;
    }
  }

  @override
  Future<void> setActiveTarget({String? sessionId, String? buddyId}) async {
    if (!isSupported || !_attached) return;
    try {
      await _channel.invokeMethod<void>('setActiveTarget', <String, Object?>{
        'sessionId': sessionId,
        'buddyId': buddyId,
      });
    } on MissingPluginException {
      // Ignore in widget tests without Android platform channels.
    } on PlatformException {
      // Best-effort foreground suppression hint.
    }
  }

  @override
  Future<void> syncEndpoints(List<Map<String, String>> endpoints) async {
    if (!isSupported || !_attached) return;
    try {
      await _channel.invokeMethod<void>('syncEndpoints', <String, Object?>{
        'endpoints': endpoints,
      });
    } on MissingPluginException {
      // Ignore in widget tests without Android platform channels.
    } on PlatformException {
      // Best-effort sync for background notification actions.
    }
  }

  @override
  Future<String?> takeInitialLink() async {
    if (!isSupported) return null;
    _ensureAttached();
    try {
      return await _channel.invokeMethod<String>('takeInitialLink');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_attached) {
      _attached = false;
      _channel.setMethodCallHandler(null);
    }
    unawaited(_tokenRefreshes.close());
    unawaited(_notificationLinks.close());
  }
}
