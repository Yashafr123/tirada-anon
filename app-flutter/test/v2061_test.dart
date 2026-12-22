import 'package:flutter_test/flutter_test.dart';
import 'package:tirada_anon/main.dart';

void main() {
  test('version is 2.0.61', () {
    expect(kAppVersion, '2.0.61');
  });

  test('42501 is a server denial, never legacy fallback', () {
    expect(legacyFallbackCode('42501'), isFalse);
    expect(legacyFallbackCode('PGRST205'), isTrue);
  });

  test('state ping kinds survive 24h cleanup set', () {
    for (final k in ['follow','unfollow','invite_friend','invite_accepted','invite_declined','report']) {
      expect(isStatePingKind(k), isTrue, reason: k);
    }
    expect(isStatePingKind('hi'), isFalse);
    expect(isStatePingKind('chat'), isFalse);
  });

  test('greeting after follow does not erase follower', () {
    final rows = [
      {'from_id': 'a', 'kind': 'hi', 'sticker': null},
      {'from_id': 'a', 'kind': 'follow', 'sticker': null},
      {'from_id': 'b', 'kind': 'unfollow', 'sticker': null},
      {'from_id': 'b', 'kind': 'follow', 'sticker': null},
    ];
    expect(latestFollowKindBySender(rows), {'a': 'follow', 'b': 'unfollow'});
    expect(followSetFromRows(rows, 'from_id'), {'a'});
  });

  test('friend button states from newest invite ping', () {
    Map<String, Object?> row(String from, String kind) => {
          'from_id': from, 'kind': kind, 'sticker': null,
          'created_at': '2026-12-22T10:00:00Z', 'id': 'p1',
        };
    expect(friendStateFromRows([row('me','invite_friend')], 'me').state,
        FriendState.pendingOut);
    expect(friendStateFromRows([row('other','invite_friend')], 'me').state,
        FriendState.pendingIn);
    expect(friendStateFromRows([row('other','invite_accepted')], 'me').state,
        FriendState.friends);
    expect(friendStateFromRows([row('other','invite_declined')], 'me').state,
        FriendState.declined);
    expect(friendStateFromRows([row('me','invite_declined')], 'me').state,
        FriendState.none);
    expect(friendStateFromRows([], 'me').state, FriendState.none);
    // greeting on top does not reset friendship state
    expect(friendStateFromRows([row('other','hi'), row('me','invite_friend')], 'me').state,
        FriendState.pendingOut);
  });

  test('decline cooldown 3 days', () {
    final at = DateTime(2026, 12, 20);
    expect(friendDeclineCooldownOver(at, now: DateTime(2026, 12, 22)), isFalse);
    expect(friendDeclineCooldownOver(at, now: DateTime(2026, 12, 23)), isTrue);
    expect(friendDeclineCooldownOver(null), isTrue);
  });

  test('follow cache keys are account-scoped', () {
    expect(followCacheKey('uid1', 't'), isNot(followCacheKey('uid2', 't')));
    expect(followingPrefsKey('uid1', 't'), contains('uid1'));
    expect(followingPrefsKey('uid1', 't'), isNot(followingPrefsKey('uid2', 't')));
  });
}
