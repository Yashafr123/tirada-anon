import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tirada_anon/main.dart';

/* v2.0.55 (report 8): presence heartbeat cadence vs the server's
   5 min online freshness, legacy-fallback online masking,
   localized notification channels, Crashlytics own-write noise
   suppression before the migrations. Cadence updated in
   v2.0.56 (report 9): jittered ~1 min tick, 100 s stamp
   min-age gating every path — the contract tested here is the
   new one (worst gap < 170 s, < 240 s with one failed tick),
   not the old every-minute stamp. */
void main() {
  group('presence heartbeat cadence', () {
    test('timer beats well inside the server freshness window', () {
      // Server flips offline after 5 min without a stamp; even
      // the slowest jittered tick is far inside that, and the
      // min-age + two slowest ticks (one failed) still fits.
      expect(kPresenceHeartbeatInterval + kPresenceHeartbeatJitter,
          lessThanOrEqualTo(const Duration(seconds: 70)));
      expect(
          kPresenceStampMinAge +
              (kPresenceHeartbeatInterval + kPresenceHeartbeatJitter) * 2,
          lessThan(kServerOnlineFreshness));
      // Location heartbeat also beats its 7 min row window.
      expect(kLocationHeartbeatInterval, lessThan(const Duration(minutes: 5)));
    });

    test('heartbeatDue boundaries', () {
      final now = DateTime(2026, 12, 20, 12);
      expect(heartbeatDue(null, now, kPresenceStampMinAge), isTrue);
      expect(
          heartbeatDue(now.subtract(const Duration(seconds: 99)), now,
              kPresenceStampMinAge),
          isFalse);
      expect(
          heartbeatDue(now.subtract(const Duration(seconds: 100)), now,
              kPresenceStampMinAge),
          isTrue);
      expect(
          heartbeatDue(now.subtract(const Duration(minutes: 10)), now,
              kPresenceStampMinAge),
          isTrue);
    });

    test(
        'worst-case stamp gap stays inside freshness, even '
        'with one failed tick', () {
      // Simulate the slowest jittered tick (interval+jitter)
      // plus a stamp from another path landing at every
      // possible offset. Without failures the gap between
      // successful stamps must stay < 170 s; failing the first
      // due tick of every cycle must still stay < 240 s, a
      // full minute inside the server's 5 min window.
      final period = kPresenceHeartbeatInterval + kPresenceHeartbeatJitter;
      final base = DateTime(2026, 12, 20, 12);
      for (final failFirstDue in [false, true]) {
        for (var offset = 0; offset < period.inSeconds; offset++) {
          // A stamp from another path lands `offset` seconds
          // after a tick; ticks keep their fixed slowest grid.
          var lastStamp = base.add(Duration(seconds: offset));
          var worstGap = Duration.zero;
          var failNext = failFirstDue;
          for (var tick = 1; tick <= 240; tick++) {
            final now = base.add(period * tick);
            if (!now.isAfter(lastStamp)) continue;
            if (heartbeatDue(lastStamp, now, kPresenceStampMinAge)) {
              if (failNext) {
                failNext = false; // this due tick's write fails
                continue;
              }
              final gap = now.difference(lastStamp);
              if (gap > worstGap) worstGap = gap;
              lastStamp = now;
              failNext = failFirstDue;
            }
          }
          expect(
              worstGap,
              lessThan(failFirstDue
                  ? const Duration(seconds: 240)
                  : const Duration(seconds: 170)),
              reason: 'offset $offset failFirstDue $failFirstDue');
        }
      }
    });
  });

  group('legacy online masking', () {
    test('serverOnline trusts online only with bucket=now', () {
      expect(serverOnline({'online': true, 'last_seen_bucket': 'now'}), isTrue);
      // Legacy fallback row: raw stored flag, no bucket at all.
      expect(serverOnline({'online': true}), isFalse);
      for (final b in ['hour', 'today', 'recent', null, 'bogus', 42]) {
        expect(serverOnline({'online': true, 'last_seen_bucket': b}), isFalse,
            reason: '$b');
      }
      expect(
          serverOnline({'online': false, 'last_seen_bucket': 'now'}), isFalse);
      expect(serverOnline({}), isFalse);
    });

    test('maskLegacyProfileRow masks online, keeps the rest', () {
      final row = <String, dynamic>{
        'id': 'a',
        'name': 'N',
        'online': true,
        'mode': 'visible',
      };
      final masked = maskLegacyProfileRow(row);
      expect(masked['online'], isFalse);
      expect(masked['last_seen_bucket'], isNull);
      expect(masked['name'], 'N');
      expect(row['online'], isTrue, reason: 'input not mutated');
    });

    test('friendFromProfile: legacy row never shows online', () {
      final legacy = friendFromProfile({
        'id': 'a',
        'name': 'N',
        'mode': 'visible',
        'online': true, // stuck raw flag from the old view
      });
      expect(legacy.online, isFalse);
      expect(presenceLine(legacy), (tr('seen_recently'), false));

      final migrated = friendFromProfile({
        'id': 'b',
        'name': 'N',
        'mode': 'visible',
        'online': true,
        'last_seen_bucket': 'now',
      });
      expect(migrated.online, isTrue);
      expect(presenceLine(migrated), (tr('online_now'), true));
    });
  });

  group('own-write Crashlytics noise', () {
    test('pre-migration codes are suppressed', () {
      for (final code in [
        'PGRST202',
        'PGRST204',
        'PGRST205',
        '42883',
        '42P01',
        '42703',
        '42501', // column grants arrive with the migrations
        '23505', // nick taken: a UI outcome, not a crash
        'no_session',
      ]) {
        expect(ownWriteReportable(code), isFalse, reason: code);
      }
    });

    test('genuine failures are still reported', () {
      for (final code in ['other', 'postgrest', 'PGRST000', '08006']) {
        expect(ownWriteReportable(code), isTrue, reason: code);
      }
    });
  });

  group('localized notification channels', () {
    test('ids and importance are identical in every language', () {
      final ru = LocalNotify.channelsFor('ru');
      for (final lang in ['he', 'en']) {
        final list = LocalNotify.channelsFor(lang);
        expect(list.map((c) => c.id), ru.map((c) => c.id), reason: lang);
        expect(list.map((c) => c.importance), ru.map((c) => c.importance),
            reason: lang);
        expect(list.every((c) => c.enableVibration), isTrue, reason: lang);
      }
      expect(ru.map((c) => c.id), [
        'tirada_messages',
        'tirada_social',
        'tirada_nearby',
        'tirada_quests',
        'tirada_general_v2',
      ]);
      expect(ru.first.importance, Importance.high);
      expect(ru.last.importance, Importance.high);
    });

    test('names/descriptions are localized, not English for all', () {
      final byLang = {
        for (final lang in ['ru', 'he', 'en'])
          lang: LocalNotify.channelsFor(lang),
      };
      for (var i = 0; i < byLang['ru']!.length; i++) {
        final names = [for (final l in byLang.values) l[i].name];
        final descs = [for (final l in byLang.values) l[i].description];
        expect(names.every((n) => n.isNotEmpty), isTrue);
        expect(descs.every((d) => d != null && d.isNotEmpty), isTrue);
        if (byLang['ru']![i].id != 'tirada_general_v2') {
          expect(names.toSet(), hasLength(3), reason: byLang['ru']![i].id);
          expect(descs.toSet(), hasLength(3), reason: byLang['ru']![i].id);
        }
      }
      expect(byLang['ru']!.first.name, 'Сообщения');
      expect(byLang['he']!.first.name, 'הודעות');
      expect(byLang['en']!.first.name, 'Messages');
    });

    test('channelById honors explicit language, falls back safely', () {
      expect(LocalNotify.channelById('tirada_quests', 'he').name, 'משימות');
      expect(LocalNotify.channelById('tirada_quests', 'ru').name, 'Квесты');
      expect(LocalNotify.channelById('nope', 'en').id, 'tirada_general_v2');
      // Unknown language reads as Russian, like tr().
      expect(trFor('chan_nearby', 'xx'), trFor('chan_nearby', 'ru'));
    });
  });
}
