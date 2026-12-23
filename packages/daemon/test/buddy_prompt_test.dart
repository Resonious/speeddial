import 'dart:io';

import 'package:speeddial_daemon/src/buddy/buddy_prompt.dart';
import 'package:speeddial_daemon/src/buddy/buddy_store.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

BuddyMessageRecord _msg({
  required int id,
  required String role,
  required String content,
  String source = 'user',
  List<Attachment> attachments = const <Attachment>[],
  DateTime? createdAt,
}) {
  return BuddyMessageRecord(
    id: id,
    role: role,
    content: content,
    source: source,
    turnId: 'turn-$id',
    attachments: attachments,
    createdAt: createdAt ?? DateTime.utc(2026, 12, 23, 12, id % 60),
  );
}

void main() {
  group('buildFreshSessionContextPrefix', () {
    final DateTime now = DateTime.utc(2026, 12, 24, 5, 6);

    test('renders chronological recent index before capped latest buddy message', () {
      final BuddyMessageRecord lastBuddy = _msg(
        id: 41,
        role: 'buddy',
        source: 'heartbeat',
        content: 'Daily security audit: all clear.',
      );
      final List<BuddyMessageRecord> recent = <BuddyMessageRecord>[
        _msg(id: 38, role: 'user', content: 'Ahh I need a PR to review'),
        _msg(
          id: 39,
          role: 'buddy',
          source: 'user',
          content: 'PR is up for review: PR #1716 on staging.',
        ),
        _msg(
          id: 40,
          role: 'buddy',
          source: 'heartbeat',
          content: 'Morning check completed with no new alerts.',
        ),
      ];

      final String prefix = buildFreshSessionContextPrefix(
        lastBuddyMessage: lastBuddy,
        recentMessages: recent,
        priorUnseenUserMessages: const <BuddyMessageRecord>[],
        now: now,
      );

      expect(prefix, contains('Recent messages before #41'));
      expect(
        prefix,
        contains('[#38, user, 2026-12-23T12:38:00Z] Ahh I need a PR to review'),
      );
      expect(
        prefix,
        contains(
          '[#39, buddy, 2026-12-23T12:39:00Z] PR is up for review: PR #1716 on staging.',
        ),
      );
      expect(
        prefix,
        contains(
          '[#40, buddy/heartbeat, 2026-12-23T12:40:00Z] Morning check completed with no new alerts.',
        ),
      );
      expect(
        prefix,
        contains('WHERE id < 38 ORDER BY id DESC LIMIT 10'),
      );
      expect(
        prefix,
        contains('Latest message from you (#41, heartbeat, 2026-12-23T12:41:00Z):'),
      );
      expect(prefix, contains('Daily security audit: all clear.'));

      // Chronological order: #38 -> #39 -> #40 -> #41.
      final int pos38 = prefix.indexOf('#38');
      final int pos39 = prefix.indexOf('#39');
      final int pos40 = prefix.indexOf('#40');
      final int pos41 = prefix.indexOf('Latest message from you (#41');
      expect(pos38, lessThan(pos39));
      expect(pos39, lessThan(pos40));
      expect(pos40, lessThan(pos41));
    });

    test('truncates long latestBuddyMessage using head + tail with SQL hint', () {
      final String headMarker = 'HEAD_START_${'a' * 2000}';
      final String middle = 'MIDDLE_OMITTED_${'m' * 6000}';
      final String tailMarker = '${'z' * 1500}_TAIL_END';
      final String longBody = '$headMarker$middle$tailMarker';
      final BuddyMessageRecord lastBuddy = _msg(
        id: 41,
        role: 'buddy',
        source: 'heartbeat',
        content: longBody,
      );

      final String prefix = buildFreshSessionContextPrefix(
        lastBuddyMessage: lastBuddy,
        priorUnseenUserMessages: const <BuddyMessageRecord>[],
        now: now,
      );

      expect(prefix, contains('HEAD_START_'));
      expect(prefix, contains('_TAIL_END'));
      expect(prefix, isNot(contains('MIDDLE_OMITTED_')));
      expect(
        prefix,
        contains('SELECT content FROM messages WHERE id = 41'),
      );
      expect(prefix, contains('of ${longBody.length}'));
      expect(prefix.length, lessThan(4000));
    });

    test('does not truncate latestBuddyMessage at or under the max threshold', () {
      final String exact = 'x' * kFreshSessionLatestMessageMaxChars;
      final String prefix = buildFreshSessionContextPrefix(
        lastBuddyMessage: _msg(id: 5, role: 'buddy', content: exact),
        priorUnseenUserMessages: const <BuddyMessageRecord>[],
        now: now,
      );

      expect(prefix, contains(exact));
      expect(prefix, isNot(contains('…[truncated')));
    });

    test('collapses whitespace and uses head + tail for long index snippets', () {
      final String longReply =
          "I'll check Wise's wording and the IRS guidance first.\n\n"
          '${'middle filler text ' * 40}'
          'Bottom line: no W-8BEN is needed for a US LLC.';
      final String prefix = buildFreshSessionContextPrefix(
        lastBuddyMessage: _msg(id: 10, role: 'buddy', content: 'Latest'),
        recentMessages: <BuddyMessageRecord>[
          _msg(id: 9, role: 'buddy', content: longReply),
        ],
        priorUnseenUserMessages: const <BuddyMessageRecord>[],
        now: now,
      );

      expect(prefix, contains("I'll check Wise's wording"));
      expect(prefix, contains('Bottom line: no W-8BEN is needed for a US LLC.'));
      expect(prefix, contains(' … '));
      expect(prefix, contains('chars]'));
    });

    test('handles surrogate pairs (emoji) cleanly without unpaired UTF-16 code units', () {
      // Place emojis right across head and tail slice boundaries.
      final String emojiTail = '🔥' * 900;
      final String emojiHead = '✅' * 1200;
      final String longEmojiMsg = '$emojiHead MIDDLE $emojiTail';
      final String longEmojiSnippet = '${'🚀' * 60} MIDDLE ${'🎯' * 60}';

      final String prefix = buildFreshSessionContextPrefix(
        lastBuddyMessage: _msg(id: 20, role: 'buddy', content: longEmojiMsg),
        recentMessages: <BuddyMessageRecord>[
          _msg(id: 19, role: 'user', content: longEmojiSnippet),
        ],
        priorUnseenUserMessages: const <BuddyMessageRecord>[],
        now: now,
      );

      // Verify no unpaired UTF-16 surrogates remain in the rendered string.
      for (int i = 0; i < prefix.length; i++) {
        final int unit = prefix.codeUnitAt(i);
        if (unit >= 0xD800 && unit <= 0xDBFF) {
          expect(i + 1, lessThan(prefix.length));
          final int next = prefix.codeUnitAt(i + 1);
          expect(next, inInclusiveRange(0xDC00, 0xDFFF));
          i++;
        } else {
          expect(unit < 0xDC00 || unit > 0xDFFF, isTrue);
        }
      }
    });

    test('renders attachment-only messages cleanly in index', () {
      final Attachment att = const Attachment(
        id: 'att-1',
        name: 'Screenshot.jpg',
        mimeType: 'image/jpeg',
        size: 12345,
      );
      final String prefix = buildFreshSessionContextPrefix(
        lastBuddyMessage: _msg(id: 12, role: 'buddy', content: 'Saw it.'),
        recentMessages: <BuddyMessageRecord>[
          _msg(
            id: 11,
            role: 'user',
            content: '   ',
            attachments: <Attachment>[att],
          ),
        ],
        priorUnseenUserMessages: const <BuddyMessageRecord>[],
        now: now,
      );

      expect(prefix, contains('[#11, user,'));
      expect(prefix, contains('[Attachment: Screenshot.jpg]'));
    });
  });

  group('BuddyStore.recentMessagesBefore', () {
    late Directory tmpDir;
    late BuddyStore store;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('buddy_prompt_test_');
      store = BuddyStore('${tmpDir.path}/buddy.db');
    });

    tearDown(() {
      store.dispose();
      tmpDir.deleteSync(recursive: true);
    });

    test('returns up to limit messages strictly before beforeId in oldest-first order', () {
      final List<BuddyMessageRecord> inserted = <BuddyMessageRecord>[];
      for (int i = 1; i <= 10; i++) {
        inserted.add(
          store.insertMessage(
            role: i.isOdd ? 'user' : 'buddy',
            content: 'Message #$i',
            source: 'user',
            turnId: 'turn-$i',
          ),
        );
      }

      final List<BuddyMessageRecord> recent = store.recentMessagesBefore(
        inserted.last.id, // id = 10
        limit: 4,
      );

      expect(
        recent.map((BuddyMessageRecord m) => m.id).toList(),
        equals(<int>[6, 7, 8, 9]),
      );
      expect(store.recentMessagesBefore(1, limit: 4), isEmpty);
      expect(store.recentMessagesBefore(10, limit: 0), isEmpty);
    });
  });
}
