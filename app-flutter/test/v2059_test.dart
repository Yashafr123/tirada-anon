import 'package:flutter_test/flutter_test.dart';
import 'package:tirada_anon/main.dart';

void main() {
  final now = DateTime(2026, 12, 21, 12);
  test('legacy bucket from last_seen freshness', () {
    expect(seenBucketFromLastSeen(now.subtract(const Duration(minutes: 2)).toIso8601String(), now: now), 'now');
    expect(seenBucketFromLastSeen(now.subtract(const Duration(minutes: 30)).toIso8601String(), now: now), 'hour');
    expect(seenBucketFromLastSeen(now.subtract(const Duration(hours: 5)).toIso8601String(), now: now), 'today');
    expect(seenBucketFromLastSeen(now.subtract(const Duration(days: 9)).toIso8601String(), now: now), 'recent');
    expect(seenBucketFromLastSeen(null, now: now), isNull);
    expect(seenBucketFromLastSeen('junk', now: now), isNull);
  });
  test('legacy row: avatar kept, stale online masked, secrets stripped', () {
    final fresh = normalizeLegacyProfileRow({
      'id': 'u1', 'name': 'yasha', 'avatar': '👻',
      'avatar_url': 'https://x/a.png', 'online': true,
      'last_seen': now.subtract(const Duration(minutes: 1)).toIso8601String(),
      'mode': 'visible', 'city': 'karmiel', 'is_admin': true,
      'stats': {'tasks': 5}, 'favorites': ['p1'],
    }, now: now);
    expect(fresh['avatar_url'], 'https://x/a.png');
    expect(fresh['online'], isTrue);
    expect(fresh['last_seen_bucket'], 'now');
    expect(fresh.containsKey('stats'), isFalse);
    expect(fresh.containsKey('favorites'), isFalse);
    expect(fresh.containsKey('last_seen'), isFalse);

    final stale = normalizeLegacyProfileRow({
      'id': 'u2', 'name': 'old', 'online': true,
      'last_seen': now.subtract(const Duration(days: 30)).toIso8601String(),
    }, now: now);
    expect(stale['online'], isFalse);
    expect(stale['is_admin'], isFalse);
  });
  test('legacy leaderboard computes xp and sorts', () {
    final board = leaderboardFromLegacyProfiles([
      {'id': 'a', 'name': 'A', 'stats': {'tasks': 1}},
      {'id': 'b', 'name': 'B', 'stats': {'quests': 2}},
      {'id': 'c', 'name': 'C'},
      {'name': 'no-id', 'stats': {'quests': 99}},
    ], 10);
    expect(board.map((r) => r['id']).toList(), ['b', 'a', 'c']);
    expect(board.first['xp'], greaterThan(board[1]['xp'] as int));
  });
  test('legacy fallback codes', () {
    expect(legacyFallbackCode('PGRST205'), isTrue);
    expect(legacyFallbackCode('PGRST202'), isTrue);
    expect(legacyFallbackCode('42501'), isFalse); // v2.0.61: server denial, not legacy
    expect(legacyFallbackCode('23505'), isFalse);
    expect(legacyFallbackCode(null), isFalse);
  });
}
