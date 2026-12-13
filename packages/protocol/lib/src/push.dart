/// Wire models for mobile push notification device registration (PROTOCOL.md).
library;

/// Default centralized push relay endpoint hosted by speeddial.sh.
const String kDefaultPushRelayUrl = 'https://speeddial.sh/api/push/send';

/// Supported mobile push delivery transports.
enum PushPlatform {
  fcm;

  String get wire => name;

  static PushPlatform parse(String value) => switch (value) {
    'fcm' => PushPlatform.fcm,
    _ => throw FormatException('Unknown PushPlatform: "$value"'),
  };
}

/// A registered mobile push target on a daemon (tokens are write-only and
/// never appear in wire responses).
class PushDevice {
  const PushDevice({
    required this.id,
    required this.platform,
    required this.updatedAt,
    this.name,
  });

  final String id;
  final PushPlatform platform;
  final String? name;
  final DateTime updatedAt;

  factory PushDevice.fromJson(Map<String, Object?> json) => PushDevice(
    id: json['id']! as String,
    platform: PushPlatform.parse(json['platform']! as String),
    name: json['name'] as String?,
    updatedAt: DateTime.parse(json['updatedAt']! as String).toUtc(),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'platform': platform.wire,
    'name': name,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

/// Delivery counts returned by `push.test`.
class PushTestResult {
  const PushTestResult({
    required this.sent,
    required this.failed,
    required this.removed,
  });

  final int sent;
  final int failed;
  final int removed;

  factory PushTestResult.fromJson(Map<String, Object?> json) => PushTestResult(
    sent: json['sent']! as int,
    failed: json['failed']! as int,
    removed: json['removed']! as int,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'sent': sent,
    'failed': failed,
    'removed': removed,
  };
}
