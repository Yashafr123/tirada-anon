import 'package:flutter_test/flutter_test.dart';
import 'package:tirada_anon/main.dart';

/* v2.0.57: full-audit fixes — stats type normalization must
   never throw on hostile stored data. */
void main() {
  group('normStats hostile input', () {
    test('non-numeric fields become 0, places normalized', () {
      final s = normStats({
        'nights': 'abc',
        'tasks': 3.7,
        'places': [1, 'karmiel-1', null],
        'lastDealDay': 20261221,
        'aiXp': '50',
        'streak': null,
      });
      expect(s['nights'], 0);
      expect(s['tasks'], 3);
      expect(s['places'], ['1', 'karmiel-1', 'null']);
      expect(s['lastDealDay'], '20261221');
      expect(s['aiXp'], 50);
      expect(s['streak'], 0);
    });
    test('places non-list becomes empty list', () {
      expect(normStats({'places': 'x'})['places'], isEmpty);
      expect(normStats('junk')['places'], isEmpty);
      expect(normStats(null)['nights'], 0);
    });
    test('statInt never throws', () {
      expect(statInt({'a': 'x'}, 'a'), 0);
      expect(statInt({'a': 2.9}, 'a'), 2);
      expect(statInt({}, 'missing'), 0);
    });
    test('xp/badges/titles survive hostile stats', () {
      final bad = {'places': 42, 'nights': 'x', 'streak': 'y'};
      expect(xpOfStats(bad), isA<int>());
      expect(badgesOf(bad), isNotEmpty);
      expect(titlesOf(bad), isNotEmpty);
    });
  });
}
