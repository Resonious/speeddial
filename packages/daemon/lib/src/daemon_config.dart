import 'dart:convert';
import 'dart:io';

import 'package:speeddial_protocol/speeddial_protocol.dart';

import 'providers/provider_registry.dart';

/// Daemon settings shared by standalone and embedded startup.
class DaemonConfig {
  const DaemonConfig({
    this.autoArchiveHours = 72,
    this.autoArchiveKeep = 5,
    this.autoSleepMinutes = kDefaultAutoSleepMinutes,
    this.pushRelayUrl,
    this.relayEnabled = false,
    this.relayUrl,
  });

  /// Inactivity timeout in whole hours; zero disables automatic archival.
  final int autoArchiveHours;

  /// Minimum unarchived, non-pinned sessions to retain in each project.
  /// Zero removes the minimum; the inactivity timeout still applies.
  final int autoArchiveKeep;

  /// Inactivity timeout in whole minutes before putting an idle resumable
  /// session's agent process to sleep; zero disables automatic sleep.
  final int autoSleepMinutes;

  /// Optional override for the centralized mobile push relay URL.
  final Uri? pushRelayUrl;

  /// Whether to opt into the anonymous Noise relay by default.
  final bool relayEnabled;

  /// Optional override for the anonymous Noise relay WebSocket URL.
  final Uri? relayUrl;

  Uri get resolvedPushRelayUrl =>
      pushRelayUrl ?? Uri.parse(kDefaultPushRelayUrl);

  Uri get resolvedRelayUrl => relayUrl ?? Uri.parse(kDefaultRelayUrl);

  Duration get autoArchiveAfter => Duration(hours: autoArchiveHours);

  Duration get autoSleepAfter => Duration(minutes: autoSleepMinutes);

  static Uri parseRelayUrl(String raw) => RelayAddress.parseRelayBaseUrl(raw);

  static Uri parsePushRelayUrl(String raw) {
    final Uri? parsed = Uri.tryParse(raw.trim());
    if (parsed == null ||
        (parsed.scheme != 'https' && parsed.scheme != 'http') ||
        parsed.host.isEmpty ||
        parsed.userInfo.isNotEmpty) {
      throw const FormatException(
        'pushRelayUrl must be an absolute HTTP(S) URL without credentials.',
      );
    }
    return parsed;
  }

  factory DaemonConfig.fromJson(Map<String, Object?> json) {
    final Object? hours = json.containsKey('autoArchiveHours')
        ? json['autoArchiveHours']
        : 72;
    if (hours is! int || hours < 0 || Duration(hours: hours).inHours != hours) {
      throw const FormatException(
        'autoArchiveHours must be a non-negative whole number of hours '
        '(0 disables automatic archival).',
      );
    }
    final Object? keep = json.containsKey('autoArchiveKeep')
        ? json['autoArchiveKeep']
        : 5;
    if (keep is! int || keep < 0) {
      throw const FormatException(
        'autoArchiveKeep must be a non-negative whole number of sessions.',
      );
    }
    final Object? sleepMinutes = json.containsKey('autoSleepMinutes')
        ? json['autoSleepMinutes']
        : kDefaultAutoSleepMinutes;
    if (sleepMinutes is! int ||
        sleepMinutes < 0 ||
        Duration(minutes: sleepMinutes).inMinutes != sleepMinutes) {
      throw const FormatException(
        'autoSleepMinutes must be a non-negative whole number of minutes '
        '(0 disables automatic sleep).',
      );
    }
    Uri? pushRelayUrl;
    if (json.containsKey('pushRelayUrl') && json['pushRelayUrl'] != null) {
      final Object? rawUrl = json['pushRelayUrl'];
      if (rawUrl is! String || rawUrl.trim().isEmpty) {
        throw const FormatException(
          'pushRelayUrl must be an absolute HTTP(S) URL without credentials.',
        );
      }
      pushRelayUrl = parsePushRelayUrl(rawUrl);
    }
    final Object? relayRaw = json.containsKey('relay') ? json['relay'] : false;
    if (relayRaw is! bool) {
      throw const FormatException('relay must be a boolean.');
    }
    Uri? relayUrl;
    if (json.containsKey('relayUrl') && json['relayUrl'] != null) {
      final Object? rawUrl = json['relayUrl'];
      if (rawUrl is! String || rawUrl.trim().isEmpty) {
        throw const FormatException(
          'relayUrl must be an absolute ws:// or wss:// URL without '
          'credentials.',
        );
      }
      relayUrl = parseRelayUrl(rawUrl);
    }
    return DaemonConfig(
      autoArchiveHours: hours,
      autoArchiveKeep: keep,
      autoSleepMinutes: sleepMinutes,
      pushRelayUrl: pushRelayUrl,
      relayEnabled: relayRaw,
      relayUrl: relayUrl,
    );
  }

  /// Reads ~/.speeddial/config.json once at startup. Missing files use defaults;
  /// invalid settings fail startup before any sessions can be archived.
  static DaemonConfig load({
    String? path,
    int? autoArchiveHours,
    int? autoArchiveKeep,
    int? autoSleepMinutes,
    String? pushRelayUrl,
    bool? relayEnabled,
    String? relayUrl,
  }) {
    final File file = File(path ?? ProviderRegistry.configFilePath());
    Map<String, Object?> json = const <String, Object?>{};
    if (file.existsSync()) {
      final Object? decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map<String, Object?>) {
        throw const FormatException('Daemon config must be a JSON object.');
      }
      json = decoded;
    }
    return DaemonConfig.fromJson(<String, Object?>{
      ...json,
      'autoArchiveHours': ?autoArchiveHours,
      'autoArchiveKeep': ?autoArchiveKeep,
      'autoSleepMinutes': ?autoSleepMinutes,
      'pushRelayUrl': ?pushRelayUrl,
      'relay': ?relayEnabled,
      'relayUrl': ?relayUrl,
    });
  }
}
