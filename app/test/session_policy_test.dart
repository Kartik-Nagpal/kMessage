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

  const soon = Duration(seconds: 5);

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
      p.onActive();
      a.elapse(const Duration(hours: 1));
      expect(reclaims(), 2);
    });
  });

  test('desktop: using the window does not take the session from the phone', () {
    run(true, (a, p, reclaims) {
      p.onBumped(byOther: true);
      p.touch();
      p.touch();
      expect(reclaims(), 0);
      // The delayed reclaim still happens.
      a.elapse(SessionPolicy.reclaimDelay);
      expect(reclaims(), 1);
    });
  });

  test('a touch while active does not reclaim', () {
    run(true, (a, p, reclaims) {
      p.touch();
      expect(reclaims(), 0);
    });
    run(false, (a, p, reclaims) {
      p.touch();
      expect(reclaims(), 0);
    });
  });

  test('desktop: bumped right after taking the session (phone in use) goes passive', () {
    run(true, (a, p, reclaims) {
      p.onBumped(byOther: true);
      a.elapse(SessionPolicy.reclaimDelay);
      p.onActive();
      expect(reclaims(), 1);
      // The phone app takes it straight back.
      a.elapse(soon);
      p.onBumped(byOther: true);
      expect(p.passive, isTrue);
      p.touch(); // using the desktop changes nothing
      a.elapse(SessionPolicy.passiveCheck - const Duration(seconds: 1));
      expect(reclaims(), 1);
      a.elapse(const Duration(seconds: 1));
      expect(reclaims(), 2);
      // The check: active for a moment, then the phone takes it back again.
      p.onActive();
      a.elapse(soon);
      p.onBumped(byOther: true);
      expect(p.passive, isTrue);
      a.elapse(SessionPolicy.passiveCheck);
      expect(reclaims(), 3);
      // The phone was put away: the check's reclaim sticks.
      p.onActive();
      expect(p.passive, isFalse);
      a.elapse(const Duration(hours: 1));
      expect(reclaims(), 3);
    });
  });

  test('desktop: bumped after sending (a reclaim it was told about) goes passive', () {
    run(true, (a, p, reclaims) {
      p.onBumped(byOther: true);
      p.noteReclaim(); // AppState took the session to send
      p.onActive();
      a.elapse(soon);
      p.onBumped(byOther: true);
      expect(p.passive, isTrue);
      a.elapse(SessionPolicy.reclaimDelay * 2);
      expect(reclaims(), 0);
    });
  });

  test('desktop: bumped long after its last reclaim (a background wake-up) is not passive', () {
    run(true, (a, p, reclaims) {
      for (var i = 0; i < 3; i++) {
        p.onBumped(byOther: true);
        expect(p.passive, isFalse);
        a.elapse(SessionPolicy.reclaimDelay);
        p.onActive();
        a.elapse(const Duration(minutes: 1));
      }
      expect(reclaims(), 3);
    });
  });

  test('phone on screen: takes the session back after a short pause', () {
    run(false, (a, p, reclaims) {
      p.onBumped(byOther: true);
      expect(reclaims(), 0);
      a.elapse(SessionPolicy.phoneReclaimDelay);
      expect(reclaims(), 1);
      p.onActive();
      // Every time, however often the desktop checks.
      p.onBumped(byOther: true);
      a.elapse(SessionPolicy.phoneReclaimDelay);
      expect(reclaims(), 2);
    });
  });

  test('phone on screen: a touch reclaims at once, and only once', () {
    run(false, (a, p, reclaims) {
      p.onBumped(byOther: true);
      p.touch();
      expect(reclaims(), 1);
      p.onActive();
      a.elapse(const Duration(minutes: 10));
      expect(reclaims(), 1);
    });
  });

  test('phone in the background never reclaims by itself', () {
    run(false, (a, p, reclaims) {
      p.foreground = false;
      p.onBumped(byOther: true);
      a.elapse(const Duration(hours: 2));
      expect(reclaims(), 0);
    });
  });

  test('phone sent to the background before its pause ends does not reclaim', () {
    run(false, (a, p, reclaims) {
      p.onBumped(byOther: true);
      p.foreground = false;
      a.elapse(const Duration(minutes: 1));
      expect(reclaims(), 0);
    });
  });

  test('a session Google retired is reclaimed at once, except on a backgrounded phone', () {
    run(true, (a, p, reclaims) {
      p.onBumped(byOther: false);
      expect(reclaims(), 1);
    });
    run(false, (a, p, reclaims) {
      p.onBumped(byOther: false);
      expect(reclaims(), 1);
    });
    run(false, (a, p, reclaims) {
      p.foreground = false;
      p.onBumped(byOther: false);
      expect(reclaims(), 0);
    });
  });

  test('desktop: a retired session whose reclaim failed is retried on a touch', () {
    run(true, (a, p, reclaims) {
      p.onBumped(byOther: false);
      p.touch();
      expect(reclaims(), 2);
    });
  });
}
