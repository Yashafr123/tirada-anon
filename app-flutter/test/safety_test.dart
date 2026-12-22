import 'package:flutter_test/flutter_test.dart';
import 'package:tirada_anon/main.dart';

void main() {
  group('chatTextBlocked', () {
    test('normal text passes', () {
      expect(chatTextBlocked('привет, гуляем на Ирисиме?'), isFalse);
      expect(chatTextBlocked('img:cm:uid/chat-1.jpg'), isFalse);
    });
    test('slurs blocked incl. obfuscation', () {
      expect(chatTextBlocked('ты пидор'), isTrue);
      expect(chatTextBlocked('п и д о р'), isTrue);
      expect(chatTextBlocked('n1gger'), isTrue);
    });
  });
  group('BlockList/fileReport guards', () {
    test('fileReport rejects empty target without network', () async {
      expect(await fileReport(targetId: '', kind: 'chat'), ReportOutcome.failed);
    });
  });
  adminPinTests();
}

void adminPinTests() {
  group('admin pin', () {
    test('is_admin profile pinned, ghost stays masked', () {
      final f = friendFromProfile({
        'id': 'a1',
        'name': 'pelmeH',
        'mode': 'ghost',
        'is_admin': true,
      });
      expect(f.isAdmin, isTrue);
      expect(f.name, isNot('pelmeH'));
    });
    test('no admin by nickname', () {
      expect(
          friendFromProfile({'id': 'x', 'name': 'PelmeH'}).isAdmin,
          isFalse);
      expect(
          friendFromProfile(
                  {'id': 'y', 'name': 'pelmeH', 'is_admin': false})
              .isAdmin,
          isFalse);
    });
    test('adminFirst orders once, no duplicates', () {
      const a = Friend(id: '1', name: 'a');
      const adm = Friend(id: '2', name: 'adm', isAdmin: true);
      const b = Friend(id: '3', name: 'b');
      final out = adminFirst([a, adm, b, adm]);
      expect(out.map((f) => f.id).toList(), ['2', '1', '3']);
    });
    test('compareVersions', () {
      expect(compareVersions('2.0.46', '2.0.47'), lessThan(0));
      expect(compareVersions('2.0.46', '2.0.46'), 0);
      expect(compareVersions('2.1.0', '2.0.99'), greaterThan(0));
    });
  });
}
