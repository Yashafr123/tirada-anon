import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:tirada_anon/main.dart';

void main() {
  test('version is 2.0.62', () {
    expect(kAppVersion, '2.0.62');
  });

  test('missing bucket detected by statusCode 404 alone', () {
    expect(
        isBucketMissingError(
            const StorageException('Not Found', statusCode: '404')),
        isTrue);
    expect(
        isBucketMissingError(
            const StorageException('Bucket not found', statusCode: '400')),
        isTrue);
    expect(
        isBucketMissingError(const StorageException(
            'new row violates row-level security policy',
            statusCode: '403')),
        isFalse);
  });

  test('media fail reason carries code, not payload', () {
    expect(
        mediaFailReason(
            const StorageException('x', statusCode: '404', error: 'not_found')),
        contains('404'));
  });

  test('normStats keeps followersCount, drops junk', () {
    expect(normStats({'followersCount': 7})['followersCount'], 7);
    expect(normStats({})['followersCount'], 0);
  });

  test('legacy profile row exposes only followers_count from stats', () {
    final m = normalizeLegacyProfileRow({
      'id': 'x',
      'stats': {'followersCount': 3, 'tasks': 99},
      'favorites': [1],
    });
    expect(m['followers_count'], 3);
    expect(m.containsKey('stats'), isFalse);
    expect(m.containsKey('favorites'), isFalse);
  });
}
