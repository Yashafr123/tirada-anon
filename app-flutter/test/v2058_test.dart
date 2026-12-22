import 'package:flutter_test/flutter_test.dart';
import 'package:tirada_anon/main.dart';

void main() {
  test('image pixel cap rejects bombs', () {
    expect(imagePixelsOk(20000, 20000), isFalse);
    expect(imagePixelsOk(4000, 3000), isTrue);
    expect(imagePixelsOk(0, 100), isFalse);
  });
  test('streak start clamped to 400 days', () {
    final today = DateTime(2026, 12, 21);
    expect(streakStartClamped(DateTime(2000, 1, 1), today),
        today.subtract(const Duration(days: 400)));
    expect(streakStartClamped(DateTime(2026, 12, 1), today),
        DateTime(2026, 12, 1));
  });
  test('quest steps survive hostile prefs shape', () {
    expect(questStepsOf(null), isEmpty);
    expect(questStepsOf('junk'), isEmpty);
    expect(questStepsOf([42, {'kind': 'checkin', 'done': true}]),
        hasLength(1));
  });
  test('avatar url cleaned', () {
    expect(cleanAvatarUrl(''), isNull);
    expect(cleanAvatarUrl('  '), isNull);
    expect(cleanAvatarUrl(null), isNull);
    expect(cleanAvatarUrl(' https://x/y.png '), 'https://x/y.png');
  });
}
