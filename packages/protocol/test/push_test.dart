import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

void main() {
  group('Push models', () {
    test('PushPlatform round-trips', () {
      expect(PushPlatform.fcm.wire, 'fcm');
      expect(PushPlatform.parse('fcm'), PushPlatform.fcm);
      expect(() => PushPlatform.parse('apns'), throwsFormatException);
    });

    test('PushDevice JSON round-trip', () {
      final DateTime now = DateTime.utc(2026, 12, 14, 1, 2, 3);
      final PushDevice device = PushDevice(
        id: 'dev-1',
        platform: PushPlatform.fcm,
        name: 'Google Pixel 9',
        updatedAt: now,
      );
      final Map<String, Object?> json = device.toJson();
      expect(json, <String, Object?>{
        'id': 'dev-1',
        'platform': 'fcm',
        'name': 'Google Pixel 9',
        'updatedAt': now.toIso8601String(),
      });
      final PushDevice parsed = PushDevice.fromJson(json);
      expect(parsed.id, device.id);
      expect(parsed.platform, PushPlatform.fcm);
      expect(parsed.name, 'Google Pixel 9');
      expect(parsed.updatedAt, now);
    });

    test('PushTestResult JSON round-trip', () {
      const PushTestResult result = PushTestResult(
        sent: 2,
        failed: 1,
        removed: 1,
      );
      final PushTestResult parsed = PushTestResult.fromJson(result.toJson());
      expect(parsed.sent, 2);
      expect(parsed.failed, 1);
      expect(parsed.removed, 1);
    });

    test('DaemonSettings mobilePushEnabled defaults true when omitted', () {
      final DaemonSettings legacy = DaemonSettings.fromJson(<String, Object?>{
        'autoSleepMinutes': 15,
      });
      expect(legacy.autoSleepMinutes, 15);
      expect(legacy.mobilePushEnabled, isTrue);

      final DaemonSettings disabled = DaemonSettings.fromJson(
        const DaemonSettings(
          autoSleepMinutes: 0,
          mobilePushEnabled: false,
        ).toJson(),
      );
      expect(disabled.autoSleepMinutes, 0);
      expect(disabled.mobilePushEnabled, isFalse);
    });
  });

  group('BuddyLink', () {
    test('builds and parses mobile speeddial://buddy URLs', () {
      const BuddyLink link = BuddyLink(buddyId: 'buddy_1');
      final Uri uri = link.toUri();
      expect(uri.toString(), 'speeddial://buddy?buddyId=buddy_1');
      expect(BuddyLink.fromUri(uri)?.buddyId, 'buddy_1');
    });

    test('parses hosted and route URLs and rejects invalid ones', () {
      final Uri hosted = const BuddyLink(
        buddyId: 'buddy-2',
      ).toUri(appUrl: Uri.parse('https://app.example/chat?tab=1'));
      expect(BuddyLink.fromUri(hosted)?.buddyId, 'buddy-2');
      expect(
        BuddyLink.fromUri(Uri.parse('/?buddyId=buddy-3'))?.buddyId,
        'buddy-3',
      );
      expect(BuddyLink.fromUri(Uri.parse('speeddial://session?buddyId=a')), isNull);
      expect(BuddyLink.fromUri(Uri.parse('speeddial://buddy?buddyId=../bad')), isNull);
    });
  });
}
