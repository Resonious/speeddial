import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Platform bridge for native screen-off Buddy WebRTC voice calls.
///
/// On Android, backed by `BuddyCallBridge` + `BuddyCallService`
/// (`foregroundServiceType="microphone"` + `io.github.webrtc-sdk:android`).
/// Other targets currently report `isSupported == false`, and widget tests
/// inject an in-memory implementation.
abstract class BuddyVoiceTransport {
  bool get isSupported;

  Stream<Map<String, Object?>> get events;

  Future<bool> requestPermissions();

  Future<void> startCall({
    required String buddyId,
    required String buddyName,
    required String callId,
    required String webrtcUrl,
    required String authToken,
  });

  Future<void> reconnect({
    required String webrtcUrl,
    required String authToken,
  });

  Future<bool> sendEvent(String json);

  Future<void> setMuted(bool muted);

  Future<void> setSpeakerphone(bool enabled);

  Future<void> playCue(String cue);

  Future<void> endCall();

  void dispose();
}

/// Default MethodChannel/EventChannel transport backed by Android's
/// `BuddyCallBridge` + `BuddyCallService`.
class MethodChannelBuddyVoiceTransport implements BuddyVoiceTransport {
  MethodChannelBuddyVoiceTransport()
    : _isAndroid = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static const MethodChannel _method = MethodChannel('sh.speeddial/buddy_voice');
  static const EventChannel _event = EventChannel(
    'sh.speeddial/buddy_voice_events',
  );

  final bool _isAndroid;
  Stream<Map<String, Object?>>? _eventsStream;

  @override
  bool get isSupported => _isAndroid;

  @override
  Stream<Map<String, Object?>> get events {
    if (!_isAndroid) return const Stream<Map<String, Object?>>.empty();
    return _eventsStream ??= _event.receiveBroadcastStream().map((Object? raw) {
      if (raw is Map) {
        return <String, Object?>{
          for (final MapEntry<Object?, Object?> e in raw.entries)
            if (e.key is String) e.key! as String: e.value,
        };
      }
      return const <String, Object?>{};
    });
  }

  @override
  Future<bool> requestPermissions() async {
    if (!_isAndroid) return false;
    try {
      return await _method.invokeMethod<bool>('requestPermissions') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<void> startCall({
    required String buddyId,
    required String buddyName,
    required String callId,
    required String webrtcUrl,
    required String authToken,
  }) async {
    await _method.invokeMethod<void>('startCall', <String, Object?>{
      'buddyId': buddyId,
      'buddyName': buddyName,
      'callId': callId,
      'webrtcUrl': webrtcUrl,
      'authToken': authToken,
    });
  }

  @override
  Future<void> reconnect({
    required String webrtcUrl,
    required String authToken,
  }) async {
    await _method.invokeMethod<void>('reconnect', <String, Object?>{
      'webrtcUrl': webrtcUrl,
      'authToken': authToken,
    });
  }

  @override
  Future<bool> sendEvent(String json) async {
    if (!_isAndroid) return false;
    try {
      return await _method.invokeMethod<bool>('sendEvent', <String, Object?>{
            'json': json,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<void> setMuted(bool muted) async {
    if (!_isAndroid) return;
    try {
      await _method.invokeMethod<void>('setMuted', <String, Object?>{
        'muted': muted,
      });
    } on MissingPluginException {
      // Ignore on unsupported targets.
    }
  }

  @override
  Future<void> setSpeakerphone(bool enabled) async {
    if (!_isAndroid) return;
    try {
      await _method.invokeMethod<void>('setSpeakerphone', <String, Object?>{
        'enabled': enabled,
      });
    } on MissingPluginException {
      // Ignore on unsupported targets.
    }
  }

  @override
  Future<void> playCue(String cue) async {
    if (!_isAndroid) return;
    try {
      await _method.invokeMethod<void>('playCue', <String, Object?>{
        'cue': cue,
      });
    } on MissingPluginException {
      // Ignore on unsupported targets.
    }
  }

  @override
  Future<void> endCall() async {
    if (!_isAndroid) return;
    try {
      await _method.invokeMethod<void>('endCall');
    } on MissingPluginException {
      // Ignore on unsupported targets.
    }
  }

  @override
  void dispose() {}
}
