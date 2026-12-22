import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tirada_anon/main.dart';

/* v2.0.56 (report 9): the in-flight heartbeat race at
   sign-out/delete/detach/mode-change, the halved stamp cadence
   vs the server's 5 min freshness, and ghost never stamping.
   The gate's write is faked with Completers so the exact
   interleavings that used to resurrect online=true are
   reproduced deterministically. */

Future<void> flush() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.value();
  }
}

void main() {
  group('presenceStampAllowed (ghost never stamps)', () {
    test('only signed-in visible, not stopped', () {
      expect(
          presenceStampAllowed(mode: 'visible', signedIn: true, stopped: false),
          isTrue);
      for (final mode in ['ghost', 'offline']) {
        expect(presenceStampAllowed(mode: mode, signedIn: true, stopped: false),
            isFalse,
            reason: mode);
      }
      expect(
          presenceStampAllowed(
              mode: 'visible', signedIn: false, stopped: false),
          isFalse,
          reason: 'guest');
      expect(
          presenceStampAllowed(mode: 'visible', signedIn: true, stopped: true),
          isFalse,
          reason: 'stopped');
    });

    test('gate refuses ghost/offline/guest without writing', () async {
      final gate = PresenceStampGate();
      var writes = 0;
      Future<bool> write() async {
        writes++;
        return true;
      }

      for (final mode in ['ghost', 'offline']) {
        expect(
            await gate.stamp(
                modeOf: () => mode, signedInOf: () => true, write: write),
            isFalse,
            reason: mode);
      }
      expect(
          await gate.stamp(
              modeOf: () => 'visible', signedInOf: () => false, write: write),
          isFalse);
      expect(writes, 0);
      expect(gate.lastStampAt, isNull);
      // Visible stamps again at once (returning from ghost).
      expect(
          await gate.stamp(
              modeOf: () => 'visible', signedInOf: () => true, write: write),
          isTrue);
      expect(writes, 1);
      expect(gate.lastStampAt, isNotNull);
    });
  });

  group('cadence contract (report 9 load)', () {
    test('jittered tick delay stays in [interval-jitter, +jitter]', () {
      Duration d(double u) => presenceTickDelay(
          kPresenceHeartbeatInterval, kPresenceHeartbeatJitter, u);
      expect(d(0), const Duration(seconds: 50));
      expect(d(0.5), const Duration(seconds: 60));
      expect(d(1), const Duration(seconds: 70));
      expect(d(-1), const Duration(seconds: 50), reason: 'clamped');
      expect(d(2), const Duration(seconds: 70), reason: 'clamped');
    });

    test('stamp writes at most every min-age, well under 1/min', () {
      // The old contract stamped every 60 s; the min-age alone
      // caps every path (heartbeat/map/stream) below that.
      expect(kPresenceStampMinAge, greaterThan(const Duration(seconds: 60)));
      // Worst gap with one failed due tick keeps a minute of
      // margin inside the server's 5 min freshness window.
      // This sum is the supremum (240 s); the actual gap is
      // strictly below it — a skipping tick's stamp age is
      // strictly under the min-age — as the offset simulation
      // in v2055_test.dart verifies (< 240 s at every offset).
      final worstWithOneFailure = kPresenceStampMinAge +
          (kPresenceHeartbeatInterval + kPresenceHeartbeatJitter) * 2;
      expect(
          worstWithOneFailure,
          lessThanOrEqualTo(
              kServerOnlineFreshness - const Duration(minutes: 1)));
    });
  });

  group('PresenceStampGate race (report 9 critical)', () {
    test('success moves lastStampAt, failure/throw does not', () async {
      final gate = PresenceStampGate();
      final t = DateTime(2026, 12, 20, 12);
      expect(
          await gate.stamp(
              modeOf: () => 'visible',
              signedInOf: () => true,
              write: () async => false,
              clock: () => t),
          isFalse);
      expect(gate.lastStampAt, isNull);
      expect(
          await gate.stamp(
              modeOf: () => 'visible',
              signedInOf: () => true,
              write: () async => throw StateError('boom'),
              clock: () => t),
          isFalse);
      expect(gate.lastStampAt, isNull);
      expect(
          await gate.stamp(
              modeOf: () => 'visible',
              signedInOf: () => true,
              write: () async => true,
              clock: () => t),
          isTrue);
      expect(gate.lastStampAt, t);
    });

    test('concurrent stamps in one epoch dedupe to one write', () async {
      final gate = PresenceStampGate();
      final completer = Completer<bool>();
      var writes = 0;
      Future<bool> write() {
        writes++;
        return completer.future;
      }

      final a = gate.stamp(
          modeOf: () => 'visible', signedInOf: () => true, write: write);
      final b = gate.stamp(
          modeOf: () => 'visible', signedInOf: () => true, write: write);
      await flush();
      expect(writes, 1);
      completer.complete(true);
      expect(await a, isTrue);
      expect(await b, isTrue);
      expect(writes, 1);
    });

    test(
        'beginStop: awaitIdle waits out the in-flight stamp, '
        'which cannot revive lastStampAt or stamp again', () async {
      final gate = PresenceStampGate();
      final completer = Completer<bool>();
      var writes = 0;
      final stamp = gate.stamp(
        modeOf: () => 'visible',
        signedInOf: () => true,
        write: () {
          writes++;
          return completer.future;
        },
      );
      await flush();
      expect(writes, 1);

      // Sign-out begins while the stamp is on the wire.
      gate.beginStop();
      var idle = false;
      final idleFuture = gate.awaitIdle().then((_) => idle = true);
      await flush();
      expect(idle, isFalse,
          reason: 'offline write must wait for the stamp to land');

      // No new stamp can start while stopped.
      expect(
          await gate.stamp(
              modeOf: () => 'visible',
              signedInOf: () => true,
              write: () async {
                writes++;
                return true;
              }),
          isFalse);
      expect(writes, 1);

      completer.complete(true); // the old stamp lands (online=true)
      expect(await stamp, isTrue);
      await idleFuture;
      expect(idle, isTrue);
      // ...but it did not revive the cleared min-age state, and
      // the caller's offline write now lands after it for good.
      expect(gate.lastStampAt, isNull);

      // Only an explicit resume re-arms stamping.
      gate.resume();
      expect(
          await gate.stamp(
              modeOf: () => 'visible',
              signedInOf: () => true,
              write: () async => true),
          isTrue);
      expect(gate.lastStampAt, isNotNull);
    });

    test(
        'invalidate (mode -> ghost/offline): in-flight stamp '
        'lands but counts for nothing', () async {
      final gate = PresenceStampGate();
      final completer = Completer<bool>();
      final stamp = gate.stamp(
        modeOf: () => 'visible',
        signedInOf: () => true,
        write: () => completer.future,
      );
      await flush();
      gate.invalidate();
      var idle = false;
      final idleFuture = gate.awaitIdle().then((_) => idle = true);
      await flush();
      expect(idle, isFalse);
      completer.complete(true);
      expect(await stamp, isTrue);
      await idleFuture;
      expect(gate.lastStampAt, isNull);
      expect(gate.stopped, isFalse,
          reason: 'mode change is not a stop: visible re-arms itself');
    });

    test(
        'newer-epoch stamp chains behind the old write and '
        'awaitIdle covers both', () async {
      final gate = PresenceStampGate();
      final first = Completer<bool>();
      final second = Completer<bool>();
      final order = <String>[];
      final a = gate.stamp(
        modeOf: () => 'visible',
        signedInOf: () => true,
        write: () {
          order.add('first');
          return first.future;
        },
      );
      await flush();
      gate.invalidate(); // mode flipped away and back
      final b = gate.stamp(
        modeOf: () => 'visible',
        signedInOf: () => true,
        write: () {
          order.add('second');
          return second.future;
        },
      );
      await flush();
      expect(order, ['first'], reason: 'second must not overtake');

      var idle = false;
      final idleFuture = gate.awaitIdle().then((_) => idle = true);
      first.complete(true);
      expect(await a, isTrue);
      await flush();
      expect(order, ['first', 'second']);
      expect(idle, isFalse,
          reason: 'awaitIdle must cover the chained stamp too');
      expect(gate.lastStampAt, isNull,
          reason: 'old-epoch stamp does not count');

      second.complete(true);
      expect(await b, isTrue);
      await idleFuture;
      expect(idle, isTrue);
      expect(gate.lastStampAt, isNotNull);
    });

    test('chained stamp re-checks guards at write time', () async {
      final gate = PresenceStampGate();
      var mode = 'visible';
      final first = Completer<bool>();
      var writes = 0;
      final a = gate.stamp(
        modeOf: () => mode,
        signedInOf: () => true,
        write: () {
          writes++;
          return first.future;
        },
      );
      await flush();
      gate.beginStop();
      gate.resume(); // e.g. fast re-login while old stamp flies
      final b = gate.stamp(
        modeOf: () => mode,
        signedInOf: () => true,
        write: () async {
          writes++;
          return true;
        },
      );
      await flush();
      mode = 'ghost'; // mode changed before the chain could write
      first.complete(true);
      expect(await a, isTrue);
      expect(await b, isFalse, reason: 'ghost must not stamp');
      expect(writes, 1);
      await gate.awaitIdle();
      expect(gate.hasPending, isFalse);
    });

    test('awaitIdle with nothing in flight completes', () async {
      final gate = PresenceStampGate();
      await gate.awaitIdle();
      expect(gate.hasPending, isFalse);
    });
  });
}
