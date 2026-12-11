import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/services/session_policy.dart';

void main() {
  /// Runs [body] with a policy whose clock is the fake one; `reclaims`
  /// counts how often it took the session.
  void run(bool desktop, void Function(FakeAsync a, SessionPolicy p, int Function() reclaims) body) {
    fakeAsync((a) {
      var n = 0;
      final p = SessionPolicy(
        desktop: desktop,
        now: () => a.getClock(DateTime(2026)).now(),
        reclaim: () async => n++,
      );
      body(a, p, () => n);
      p.dispose();
    });
  }

  test('desktop: bumped, reclaims once after the delay', () {
    run(true, (a, p, reclaims) {
      p.onBumped(byOther: true);
      a.elapse(SessionPolicy.reclaimDelay - const Duration(seconds: 1));
      expect(reclaims(), 0);
      a.elapse(const Duration(seconds: 1));
      expect(reclaims(), 1);
      p.onActive();
      a.elapse(const Duration(hours: 1));
      expect(reclaims(), 1);
    });
  });

  test('desktop: a reclaim that doesn\'t take (offline) is retried every 5 minutes', () {
    run(true, (a, p, reclaims) {
      p.onBumped(byOther: true);
      a.elapse(SessionPolicy.reclaimDelay);
      expect(reclaims(), 1);
      // No onActive: still bumped.
      a.elapse(SessionPolicy.passiveCheck);
      expect(reclaims(), 2);
      a.elapse(SessionPolicy.passiveCheck);
      expect(reclaims(), 3);
      p.onActive();
      a.elapse(const Duration(hours: 1));
      expect(reclaims(), 3);
    });
  });

  test('a touch while bumped reclaims at once and cancels the timer', () {
    run(true, (a, p, reclaims) {
      p.onBumped(byOther: true);
      p.touch();
      expect(reclaims(), 1);
      p.onActive();
      a.elapse(const Duration(minutes: 10));
      expect(reclaims(), 1);
    });
  });

  test('a touch while active does not reclaim', () {
    run(true, (a, p, reclaims) {
      p.touch();
      expect(reclaims(), 0);
    });
  });

  test('desktop in recent use keeps reclaiming after the short delay', () {
    run(true, (a, p, reclaims) {
      for (var i = 0; i < 3; i++) {
        p.onBumped(byOther: true);
        expect(p.passive, isFalse);
        a.elapse(SessionPolicy.reclaimDelay);
        p.onActive();
        a.elapse(const Duration(seconds: 20));
      }
      expect(reclaims(), 3);
    });
  });

  test('unattended desktop bumped again soon goes passive: one check per 5 minutes', () {
    run(true, (a, p, reclaims) {
      a.elapse(SessionPolicy.idleAfter + const Duration(minutes: 1)); // nobody here
      p.onBumped(byOther: true);
      expect(p.passive, isFalse); // first bump: maybe just a phone catching up
      a.elapse(SessionPolicy.reclaimDelay);
      expect(reclaims(), 1);
      p.onActive();
      a.elapse(const Duration(seconds: 30));
      p.onBumped(byOther: true); // taken straight back: someone is using it
      expect(p.passive, isTrue);
      a.elapse(SessionPolicy.passiveCheck - const Duration(seconds: 1));
      expect(reclaims(), 1);
      a.elapse(const Duration(seconds: 1));
      expect(reclaims(), 2);
      p.onActive();
      // Left alone for longer than the contend window: back to normal.
      a.elapse(SessionPolicy.contendWindow + const Duration(seconds: 1));
      p.onBumped(byOther: true);
      expect(p.passive, isFalse);
    });
  });

  test('touching a passive desktop reclaims and leaves passive mode', () {
    run(true, (a, p, reclaims) {
      a.elapse(SessionPolicy.idleAfter + const Duration(minutes: 1));
      p.onBumped(byOther: true);
      a.elapse(SessionPolicy.reclaimDelay);
      p.onActive();
      p.onBumped(byOther: true);
      expect(p.passive, isTrue);
      p.touch();
      expect(reclaims(), 2);
      expect(p.passive, isFalse);
      p.onActive();
      p.onBumped(byOther: true);
      expect(p.passive, isFalse);
    });
  });

  test('phone never reclaims by itself when another device takes the session', () {
    run(false, (a, p, reclaims) {
      p.onBumped(byOther: true);
      a.elapse(const Duration(hours: 2));
      expect(reclaims(), 0);
      p.touch();
      expect(reclaims(), 1);
    });
  });

  test('a session Google retired is reclaimed at once, except by a backgrounded phone', () {
    run(true, (a, p, reclaims) {
      p.onBumped(byOther: false);
      expect(reclaims(), 1);
    });
    run(false, (a, p, reclaims) {
      p.foreground = true;
      p.onBumped(byOther: false);
      expect(reclaims(), 1);
    });
    run(false, (a, p, reclaims) {
      p.foreground = false;
      p.onBumped(byOther: false);
      a.elapse(const Duration(hours: 1));
      expect(reclaims(), 0);
    });
  });
}
