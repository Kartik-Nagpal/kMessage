// Who holds Google's one "active" web session.
//
// Google Messages delivers updates to a single active web client. When
// another one (kMessage on a second device, messages.google.com) takes the
// slot, we get BROWSER_INACTIVE and hear nothing until we take it back. Two
// devices that both take it back at once steal it from each other every few
// seconds and each misses updates meanwhile, so reclaiming follows rules:
//
//  * Using this device (a tap, a key, focusing the window) reclaims at once:
//    the last device touched wins.
//  * Phone: never reclaims by itself. In the background each Google Messages
//    notification wakes kMessage, which reclaims, catches up and notifies
//    (android_bridge.dart).
//  * Desktop: reclaims a little after being bumped, which leaves a phone
//    time for that catch-up. If it is bumped again soon after and nobody has
//    touched it for a while, another device is in use: it stays passive and
//    only checks in every few minutes.
//  * Google also retires idle sessions by itself; that isn't a contest, so
//    it is reclaimed at once (unless a backgrounded phone, which waits for
//    its next wake-up).

import 'dart:async';

class SessionPolicy {
  SessionPolicy({required this.desktop, required this.reclaim, DateTime Function()? now})
      : _now = now ?? DateTime.now {
    _lastTouch = _now();
  }

  /// Delay before the desktop takes the session back after being bumped.
  static const reclaimDelay = Duration(seconds: 15);

  /// Without interaction for this long, the desktop counts as unattended.
  static const idleAfter = Duration(minutes: 5);

  /// Bumped again this soon after an automatic reclaim: someone else is active.
  static const contendWindow = Duration(minutes: 2);

  /// How often an unattended, contended desktop checks in.
  static const passiveCheck = Duration(minutes: 5);

  final bool desktop;

  /// Takes the active session (the core's `reactivate`). Must not throw.
  final Future<void> Function() reclaim;
  final DateTime Function() _now;

  /// App on screen: window focused (desktop) or activity resumed (phone).
  bool foreground = true;

  late DateTime _lastTouch;
  DateTime? _lastAutoReclaim;
  Timer? _timer;
  bool _inactive = false;
  bool _passive = false;

  /// Bumped and waiting for the periodic check (desktop only).
  bool get passive => _inactive && _passive;

  /// The user did something here (pointer, key, focus).
  void touch() {
    _lastTouch = _now();
    _lastAutoReclaim = null;
    _passive = false;
    if (_inactive) {
      _timer?.cancel();
      _timer = null;
      unawaited(reclaim());
    }
  }

  /// The session went inactive. [byOther]: another client took it (as
  /// opposed to Google retiring an idle session).
  void onBumped({required bool byOther}) {
    _inactive = true;
    _timer?.cancel();
    _timer = null;
    if (!byOther) {
      if (desktop || foreground) unawaited(reclaim());
      return;
    }
    if (!desktop) return; // phone: the next touch or wake-up reclaims
    final now = _now();
    final attended = now.difference(_lastTouch) < idleAfter;
    final last = _lastAutoReclaim;
    final contended = last != null && now.difference(last) < contendWindow;
    _passive = !attended && contended;
    _timer = Timer(_passive ? passiveCheck : reclaimDelay, _autoReclaim);
  }

  void _autoReclaim() {
    _lastAutoReclaim = _now();
    unawaited(reclaim());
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
