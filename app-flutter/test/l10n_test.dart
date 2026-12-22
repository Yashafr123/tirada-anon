import 'package:flutter_test/flutter_test.dart';
import 'package:tirada_anon/main.dart';

void main() {
  group('localization completeness (v2.0.49)', () {
    test('every key has non-empty ru/he/en', () {
      for (final e in kStr.entries) {
        expect(e.value.$1.trim(), isNotEmpty, reason: '${e.key} ru');
        expect(e.value.$2.trim(), isNotEmpty, reason: '${e.key} he');
        expect(e.value.$3.trim(), isNotEmpty, reason: '${e.key} en');
      }
    });
    test('unit_sec exists (was missing in 2.0.48)', () {
      expect(kStr.containsKey('unit_sec'), isTrue);
    });
    test('placeholders match across languages', () {
      final re = RegExp(r'\{(\w+)\}');
      Set<String> ph(String s) =>
          re.allMatches(s).map((m) => m.group(1)!).toSet();
      for (final e in kStr.entries) {
        // Hebrew singular/dual forms intentionally omit {n}.
        if (e.key.startsWith('ping_n_')) continue;
        expect(ph(e.value.$2), ph(e.value.$1), reason: '${e.key} he');
        expect(ph(e.value.$3), ph(e.value.$1), reason: '${e.key} en');
      }
    });
  });
}
