import 'package:flutter_test/flutter_test.dart';
import 'package:tirada_anon/main.dart';

/* v2.0.54 (report 7 + one-shot package): server last_seen_bucket
   presence, neutral registration errors (no account-existence
   disclosure), nickname error mapping. */
void main() {
  group('seen bucket', () {
    test('whitelist only', () {
      for (final b in ['now', 'hour', 'today', 'recent']) {
        expect(normalizeSeenBucket(b), b);
      }
      expect(normalizeSeenBucket(null), isNull);
      expect(normalizeSeenBucket('2026-12-20T10:00:00Z'), isNull);
      expect(normalizeSeenBucket(42), isNull);
      expect(normalizeSeenBucket('NOW'), isNull);
    });
    test('bucket wording keys, unknown is honestly recently', () {
      expect(seenBucketKey('now'), 'seen_just_now');
      expect(seenBucketKey('hour'), 'seen_last_hour');
      expect(seenBucketKey('today'), 'seen_today');
      expect(seenBucketKey('recent'), 'seen_recently');
      expect(seenBucketKey(null), 'seen_recently');
      expect(seenBucketKey('bogus'), 'seen_recently');
      for (final k in [
        'seen_just_now',
        'seen_last_hour',
        'seen_today',
        'seen_recently',
      ]) {
        expect(kStr.containsKey(k), isTrue, reason: k);
      }
    });
    test('friendFromProfile carries bucket, ghost masked', () {
      final f = friendFromProfile({
        'id': 'a',
        'name': 'N',
        'mode': 'visible',
        'online': false,
        'last_seen_bucket': 'hour',
      });
      expect(f.lastSeenBucket, 'hour');
      expect(f.online, isFalse);
      final g = friendFromProfile({
        'id': 'b',
        'name': 'N',
        'mode': 'ghost',
        'online': true,
        'last_seen_bucket': 'now',
      });
      expect(g.lastSeenBucket, isNull);
      // Exact last_seen in a row is never parsed into the Friend.
      final old = friendFromProfile({
        'id': 'c',
        'name': 'N',
        'last_seen': '2026-12-20T10:00:00Z',
      });
      expect(old.lastSeenBucket, isNull);
    });
    test('presenceLine: online wins, bucket otherwise, ghost/offline rules',
        () {
      const on =
          Friend(id: '1', name: 'a', online: true, lastSeenBucket: 'today');
      expect(presenceLine(on), (tr('online_now'), true));
      const hour = Friend(id: '2', name: 'b', lastSeenBucket: 'hour');
      expect(presenceLine(hour), (tr('seen_last_hour'), false));
      const none = Friend(id: '3', name: 'c');
      expect(presenceLine(none), (tr('seen_recently'), false));
      const ghost =
          Friend(id: '4', name: 'd', mode: 'ghost', lastSeenBucket: 'now');
      expect(presenceLine(ghost), (tr('seen_recently'), false));
      const off = Friend(id: '5', name: 'e', mode: 'offline');
      expect(presenceLine(off), isNull);
    });
    test('withLocation keeps bucket, stale row drops online', () {
      const f = Friend(id: '1', name: 'a', online: true, lastSeenBucket: 'now');
      final fresh = f.withLocation(1, 2, DateTime.now());
      expect(fresh.online, isTrue);
      expect(fresh.lastSeenBucket, 'now');
      final stale = f.withLocation(
          1, 2, DateTime.now().subtract(const Duration(hours: 2)));
      expect(stale.online, isFalse);
      expect(stale.lastSeenBucket, 'now');
    });
  });

  group('neutral registration errors', () {
    test('exists codes never disclose the account', () {
      for (final code in [
        'user_already_exists',
        'email_exists',
        'phone_exists',
        'identity_already_exists',
      ]) {
        expect(loginErrorKey(code, '422', signUp: true), 'auth_signup_neutral',
            reason: code);
        expect(loginErrorKey(code, '422'), 'auth_signup_neutral', reason: code);
      }
      expect(kStr.containsKey('auth_email_exists'), isFalse);
      expect(kStr.containsKey('auth_signup_neutral'), isTrue);
    });
    test('bare 400/422: neutral on sign-up, credentials on login', () {
      expect(loginErrorKey(null, '400', signUp: true), 'auth_signup_neutral');
      expect(loginErrorKey(null, '422', signUp: true), 'auth_signup_neutral');
      expect(loginErrorKey(null, '400'), 'auth_invalid_credentials');
      expect(loginErrorKey('invalid_credentials', '400'),
          'auth_invalid_credentials');
    });
  });

  group('nickErrorKey', () {
    test('23505 is taken, everything else generic', () {
      expect(nickErrorKey('23505'), 'nick_taken');
      expect(nickErrorKey('42501'), 'nick_save_fail');
      expect(nickErrorKey('no_session'), 'nick_save_fail');
      expect(nickErrorKey(null), 'nick_save_fail');
    });
  });
}
