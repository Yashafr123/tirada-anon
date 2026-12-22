import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:tirada_anon/main.dart';

/* v2.0.53 (report 6): pure-logic coverage for the client fixes —
   reminder slots, PendingConsent TTL/binding, auth/reset error
   classification by code, missing-schema codes, push-tap dedupe,
   and the isolate media processors. */
void main() {
  group('nextDailyReminderSlot', () {
    test('today when the hour is still ahead', () {
      final now = DateTime(2026, 12, 21, 9, 30); // Monday
      expect(nextDailyReminderSlot(now, 12), DateTime(2026, 12, 21, 12));
    });
    test('tomorrow when the hour has passed', () {
      final now = DateTime(2026, 12, 21, 19, 0);
      expect(nextDailyReminderSlot(now, 12), DateTime(2026, 12, 22, 12));
    });
    test('exactly at the slot counts as passed', () {
      final now = DateTime(2026, 12, 21, 12, 0);
      expect(nextDailyReminderSlot(now, 12), DateTime(2026, 12, 22, 12));
    });
  });

  group('nextWeeklyReminderSlot', () {
    test('re-arming daily never postpones the Monday slot', () {
      // The report-6 bug: now+7d on every start. From any day of
      // the week, the next Monday 12:00 must be the same date.
      final monday = DateTime(2026, 12, 21, 12); // 2026-12-21 is Monday
      for (var d = 15; d <= 21; d++) {
        final now = DateTime(2026, 12, d, 9);
        if (now.isBefore(monday)) {
          expect(nextWeeklyReminderSlot(now, 12), monday,
              reason: 'from Dec $d');
        }
      }
    });
    test('Monday before noon fires today', () {
      expect(nextWeeklyReminderSlot(DateTime(2026, 12, 21, 8), 12),
          DateTime(2026, 12, 21, 12));
    });
    test('Monday after noon rolls a full week', () {
      expect(nextWeeklyReminderSlot(DateTime(2026, 12, 21, 13), 12),
          DateTime(2026, 12, 28, 12));
    });
    test('custom weekday (Sunday come-back)', () {
      // Wednesday 2026-12-23 -> Sunday 2026-12-27.
      expect(
          nextWeeklyReminderSlot(DateTime(2026, 12, 23, 18), 12,
              weekday: DateTime.sunday),
          DateTime(2026, 12, 27, 12));
      // Sunday after the slot -> next Sunday.
      expect(
          nextWeeklyReminderSlot(DateTime(2026, 12, 27, 13), 12,
              weekday: DateTime.sunday),
          DateTime(2027, 1, 3, 12));
    });
  });

  group('PendingConsent TTL/binding', () {
    final now = DateTime.utc(2026, 12, 20, 12);
    test('fresh record for the same email applies (case-insensitive)', () {
      expect(
          pendingConsentApplies(
              storedEmail: 'a@b.co',
              storedAt: now.subtract(const Duration(days: 6)),
              currentEmail: 'A@B.co',
              now: now),
          isTrue);
    });
    test('expired record never applies', () {
      expect(
          pendingConsentApplies(
              storedEmail: 'a@b.co',
              storedAt: now.subtract(const Duration(days: 7, minutes: 1)),
              currentEmail: 'a@b.co',
              now: now),
          isFalse);
      expect(pendingConsentExpired(null, now), isTrue);
      expect(
          pendingConsentExpired(now.subtract(pendingConsentTtl), now), isFalse);
    });
    test('foreign account never inherits the record', () {
      expect(
          pendingConsentApplies(
              storedEmail: 'a@b.co',
              storedAt: now,
              currentEmail: 'other@b.co',
              now: now),
          isFalse);
      expect(
          pendingConsentApplies(
              storedEmail: null,
              storedAt: now,
              currentEmail: 'a@b.co',
              now: now),
          isFalse);
    });
  });

  group('auth error classification by code', () {
    test('login codes', () {
      expect(loginErrorKey('invalid_credentials', '400'),
          'auth_invalid_credentials');
      expect(loginErrorKey('email_not_confirmed', '400'),
          'auth_email_not_confirmed');
      expect(loginErrorKey('user_already_exists', '422'),
          'auth_signup_neutral');
      expect(loginErrorKey('weak_password', '422'), 'password_too_short');
      expect(
          loginErrorKey('over_request_rate_limit', '429'), 'reset_rate_limit');
      expect(loginErrorKey(null, '429'), 'reset_rate_limit');
      expect(loginErrorKey(null, null), 'err_generic');
      expect(loginErrorKey('something_new', '500'), 'err_generic');
    });
    test('reset codes', () {
      expect(resetPasswordErrorKey('over_email_send_rate_limit', '429'),
          'reset_rate_limit');
      expect(resetPasswordErrorKey('unexpected_failure', '500'),
          'reset_send_failed');
      expect(
          resetPasswordErrorKey('validation_failed', '422'), 'reset_bad_email');
      expect(resetPasswordErrorKey('otp_expired', '403'), 'reset_bad_code');
      expect(resetPasswordErrorKey('weak_password', '422'),
          'reset_short_password');
      expect(resetPasswordErrorKey(null, '503'), 'reset_send_failed');
      expect(resetPasswordErrorKey(null, null), 'err_generic');
    });
    test('every classified key exists in all languages', () {
      for (final key in [
        'auth_invalid_credentials',
        'auth_email_not_confirmed',
        'auth_signup_neutral',
        'auth_signup_disabled',
        'reset_rate_limit',
        'reset_send_failed',
        'reset_bad_email',
        'reset_bad_code',
        'reset_short_password',
        'password_too_short',
        'err_generic',
        'maintenance_text',
      ]) {
        expect(kStr.containsKey(key), isTrue, reason: key);
      }
    });
  });

  group('isMissingSchemaCode', () {
    test('schema-cache / undefined-object codes', () {
      for (final c in [
        'PGRST202',
        'PGRST204',
        'PGRST205',
        '42883',
        '42P01',
        '42703'
      ]) {
        expect(isMissingSchemaCode(c), isTrue, reason: c);
      }
    });
    test('other failures are not missing schema', () {
      for (final c in ['23505', '42501', 'PGRST301', null, '']) {
        expect(isMissingSchemaCode(c), isFalse, reason: '$c');
      }
    });
  });

  group('push tap dedupe', () {
    test('same payload twice inside the window is a duplicate', () {
      final seen = <String, DateTime>{};
      final data = {'type': 'msg', 'from_id': 'peer-1'};
      final t0 = DateTime(2026, 12, 20, 12);
      expect(claimPushTap(seen, pushTapKey(data), t0), isTrue);
      expect(
          claimPushTap(
              seen, pushTapKey(data), t0.add(const Duration(seconds: 1))),
          isFalse);
      // After the window the same peer can be opened again.
      expect(
          claimPushTap(
              seen, pushTapKey(data), t0.add(const Duration(seconds: 6))),
          isTrue);
    });
    test('different peer/type/message id are distinct', () {
      expect(pushTapKey({'type': 'msg', 'from_id': 'a'}),
          isNot(pushTapKey({'type': 'msg', 'from_id': 'b'})));
      expect(pushTapKey({'type': 'msg', 'from_id': 'a', 'ping_id': '1'}),
          isNot(pushTapKey({'type': 'msg', 'from_id': 'a', 'ping_id': '2'})));
      expect(pushTapKey({'kind': 'chat'}), 'chat||');
    });
  });

  group('media processors (isolate payloads)', () {
    Uint8List tinyPng() {
      final image = img.Image(width: 4, height: 4);
      img.fill(image, color: img.ColorRgb8(200, 30, 30));
      return Uint8List.fromList(img.encodePng(image));
    }

    test('picked image re-encodes to JPEG', () {
      final out = processPickedImageBytes(tinyPng());
      expect(out.length, greaterThan(2));
      expect(out[0], 0xFF); // JPEG SOI
      expect(out[1], 0xD8);
    });
    test('sticker re-encodes to PNG capped at 512', () {
      final big = img.Image(width: 800, height: 400);
      img.fill(big, color: img.ColorRgb8(10, 10, 10));
      final out = processStickerBytes(Uint8List.fromList(img.encodePng(big)));
      final decoded = img.decodeImage(out);
      expect(decoded, isNotNull);
      expect(decoded!.width, 512);
      expect(decoded.height, 256);
    });
    test('garbage bytes are rejected, never passed through', () {
      expect(() => processPickedImageBytes(Uint8List.fromList([1, 2, 3])),
          throwsA('decode failed'));
      expect(() => processStickerBytes(Uint8List.fromList([1, 2, 3])),
          throwsA('decode failed'));
    });
  });
}
