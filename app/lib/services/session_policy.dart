// Who holds Google's one "active" web session.
//
// Google Messages delivers updates to a single active web client. When
// another one (kMessage on a second device, messages.google.com) takes the
// slot, we get BROWSER_INACTIVE and hear nothing until we take it back. Two
// devices that both take it back at once steal it from each other every few
// seconds and each misses updates meanwhile, so reclaiming follows rules.
// The phone app, while it is on screen, is the one that keeps the session:
//
//  * Phone, on screen: takes the session back a few seconds after losing
//    it (at once on a touch). The pause lets a desktop finish a check.
//  * Phone, in the background: never reclaims by itself. Each Google
//    Messages notification wakes kMessage, which reclaims, catches up and
//    notifies (android_bridge.dart).
//  * Desktop: takes the session to send a message, or when the banner is
//    clicked; just using the window doesn't. After being bumped it reclaims
//    once, a little later (which leaves a background phone time for its
//    catch-up). If it is bumped again right after taking the session, the
//    phone app is in use: it then only checks in every few minutes.
//  * Google also retires idle sessions by itself; that isn't a contest, so
//    it is reclaimed at once (unless a backgrounded phone, which waits for
//    its next wake-up).

import 'dart:async';

class SessionPolicy {
  SessionPolicy({required this.desktop, required this.reclaim, DateTime Function()? now}) : _now = now ?? DateTime.now;

  /// Delay before the desktop takes the session back after being bumped.
  static const reclaimDelay = Duration(seconds: 15);

  /// Delay before an on-screen phone takes it back: long enough for a
  /// desktop's periodic check to fetch what it missed.
  static const phoneReclaimDelay = Duration(seconds: 4);

  /// Bumped this soon after taking the session: the other device is in use.
  static const contendWindow = Duration(seconds: 20);

  /// How often a desktop that keeps losing the session checks in.
  static const passiveCheck = Duration(minutes: 5);

  final bool desktop;

  /// Takes the active session (the core's `reactivate`). Must not throw.
  final Future<void> Function() reclaim;
  final DateTime Function() _now;

  /// App on screen: window focused (desktop) or activity resumed (phone).
  bool foreground = true;

  DateTime? _lastReclaim;
  Timer? _timer;
  bool _inactive = false;
  bool _byOther = false;
  bool _passive = false;

  /// Bumped and waiting for the periodic check (desktop only).
  bool get passive => _inactive && _passive;

  /// A reclaim was just requested (by these rules, a send, the banner).
  void noteReclaim() => _lastReclaim = _now();

  void _take() {
    noteReclaim();
    unawaited(reclaim());
  }

  /// The user did something here (pointer, key, focus).
  void touch() {
    if (!_inactive) return;
    // On a desktop, using the window doesn't take the session from the
    // phone; a retired session (or a reclaim that failed) is retried.
    if (desktop && _byOther) return;
    _timer?.cancel();
    _timer = null;
    _take();
  }

  /// The session went inactive. [byOther]: another client took it (as
  /// opposed to Google retiring an idle session).
  void onBumped({required bool byOther}) {
    _inactive = true;
    _byOther = byOther;
    _timer?.cancel();
    _timer = null;
    if (!byOther) {
      if (desktop || foreground) _take();
      return;
    }
    if (!desktop) {
      // In the background the next wake-up reclaims.
      if (foreground) _timer = Timer(phoneReclaimDelay, _phoneReclaim);
      return;
    }
    final last = _lastReclaim;
    _passive = last != null && _now().difference(last) < contendWindow;
    _timer = Timer(_passive ? passiveCheck : reclaimDelay, _autoReclaim);
  }

  void _phoneReclaim() {
    _timer = null;
    if (foreground) _take();
  }

  void _autoReclaim() {
    _take();
    // If that fails (offline, say) nothing reports back: try again at the
    // slow pace. Becoming active cancels this.
    _timer = Timer(passiveCheck, _autoReclaim);
  }

  /// The session is active again (or the connection changed state).
  void onActive() {
    _inactive = false;
    _timer?.cancel();
    _timer = null;
  }

  void dispose() => _timer?.cancel();
}
