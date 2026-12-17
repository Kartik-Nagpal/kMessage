// Android background delivery (see android/.../GmListener.kt): Google
// Messages' notification wakes us. In the background kMessage doesn't hold
// Google's active web session (session_policy.dart), so each wake-up takes
// it (or reconnects a dead socket), fetches what arrived, which notifies as
// usual, then tells the listener it may dismiss Google's notification.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core_bridge/kcore.dart';
import '../state/app_state.dart';
import 'timing.dart';

class AndroidBridge {
  /// Gives the core the key its session file is encrypted with. The key is
  /// kept wrapped by the Android Keystore (SessionKey.kt). If the Keystore
  /// can't be used, the core gets none: a session saved in the clear still
  /// loads, and an encrypted one is left untouched until it can.
  static Future<void> handOverSessionKey(Kcore core,
      {MethodChannel channel = const MethodChannel('kmessage/android')}) async {
    try {
      final key = await channel.invokeMethod<String>('sessionKey');
      if (key != null) await core.call('sessionKey', {'key': key});
    } catch (e) {
      debugPrint('session key unavailable: $e');
    }
  }

  AndroidBridge(this.state, {MethodChannel? wake, MethodChannel? android, this.settle = const Duration(seconds: 2)})
      : _wake = wake ?? const MethodChannel('kmessage/wake'),
        _android = android ?? const MethodChannel('kmessage/android');

  final AppState state;
  final MethodChannel _wake, _android;
  final Duration settle;
  Future<void>? _running;
  bool _again = false;
  final List<void Function()> _actions = [];
  DateTime _lastReconnect = DateTime.fromMillisecondsSinceEpoch(0);

  static AndroidBridge? instance;

  void init() {
    instance = this;
    _wake.setMethodCallHandler((call) async {
      if (call.method == 'wake') unawaited(onWake());
    });
    _android.setMethodCallHandler((call) async {
      if (call.method == 'contentInserted') onContentInserted((call.arguments as Map?)?['path'] as String?);
    });
  }

  /// A picture chosen on the keyboard (its clipboard, a GIF, a sticker),
  /// already copied to [path] by MainActivity; null if it couldn't be read.
  /// It goes to the open chat, whose message box the keyboard was typing in.
  void onContentInserted(String? path) {
    if (path == null) {
      state.showError('Couldn’t read that picture from the keyboard.');
      return;
    }
    final open = state.selectedId;
    if (open == null || state.composing) return;
    state.addAttachmentFiles(open, [path]);
  }

  /// One catch-up at a time. A wake-up that arrives during one (a message
  /// that came after its fetch) runs one more afterwards. [fresh]: the app
  /// was just started by the wake-up and is already connecting, so no
  /// reconnect (the "wake" message itself arrived before Dart was listening).
  Future<void> onWake({bool fresh = false}) {
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    return _running = _run(fresh).whenComplete(() => _running = null);
  }

  Future<void> _run(bool fresh) async {
    try {
      await _catchUp(fresh);
      while (_again || _actions.isNotEmpty) {
        if (_again) {
          _again = false;
          await _catchUp(false);
        }
        if (_actions.isNotEmpty) {
          // Notification actions run on the fresh connection, and the sync
          // service stays up a moment longer so their request gets out.
          final run = List.of(_actions);
          _actions.clear();
          for (final a in run) {
            a();
          }
          await Future<void>.delayed(settle);
        }
      }
    } finally {
      _again = false;
      // Done, or failed: either way the "Checking for new messages"
      // service has nothing left to wait for.
      try {
        await _wake.invokeMethod('syncDone');
      } catch (e) {
        debugPrint('syncDone failed');
      }
    }
  }

  Future<void> _catchUp(bool fresh) async {
    if (!state.hasSession) return;
    final timing = WakeTiming();
    final now = DateTime.now();
    if (state.conn == ConnState.browserInactive) {
      // The usual case with kMessage also running on a computer.
      await state.reclaimSession();
    } else {
      // Connected on paper, but a dozing phone's socket may be dead.
      final alive =
          state.conn == ConnState.connected && now.difference(state.lastEventAt) < const Duration(seconds: 60);
      if (!fresh && !alive && now.difference(_lastReconnect) > const Duration(seconds: 5)) {
        _lastReconnect = now;
        try {
          await state.core.call('reconnect');
        } catch (e) {
          debugPrint('wake: reconnect failed');
          return; // keep Google's notification
        }
      }
    }
    for (var i = 0; i < 200 && state.conn != ConnState.connected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (state.conn != ConnState.connected) return;
    timing.mark('connected');
    // Google's notifications posted so far: what this catch-up covers. One
    // posted during the fetch waits for the next catch-up (its wake-up).
    final int? mark;
    try {
      mark = await _wake.invokeMethod<int>('pendingMark');
    } catch (e) {
      debugPrint('wake: pendingMark failed');
      return; // keep Google's notifications
    }
    // Fetch what arrived (notifies), then leave a moment for stragglers.
    // Anything not fetched (offline, a failed request) keeps Google's
    // notification: it is the only sign of that message.
    final complete = await state.catchUp();
    timing.mark('caught up');
    if (!complete) {
      debugPrint('wake: catch-up incomplete, keeping Google\'s notifications');
      return;
    }
    await Future<void>.delayed(settle);
    if (mark != null) await _wake.invokeMethod('drained', {'upTo': mark});
  }

  /// Runs a notification action (Reply, Mark as Read) once the connection is
  /// fresh: the tap may come long after the message, with the socket dead and
  /// the phone dozing. Starts the sync service for network access, then the
  /// usual catch-up (reconnect if stale, wait for the replay).
  Future<void> runAction(void Function() action) async {
    try {
      await _android.invokeMethod('startSync');
    } catch (e) {
      debugPrint('startSync failed');
    }
    _actions.add(action);
    await onWake();
  }

  /// The chat of a notification tapped while the app was closed, once.
  Future<String?> takeTappedChat() async {
    try {
      final id = await _android.invokeMethod<String>('takeTappedChat');
      return (id == null || id.isEmpty) ? null : id;
    } catch (e) {
      return null;
    }
  }

  /// What another app shared into kMessage (Android's share sheet), once.
  Future<ShareDraft?> takeShared() async {
    try {
      final m = await _android.invokeMapMethod<String, dynamic>('takeShared');
      if (m == null) return null;
      final share = ShareDraft(
        paths: [for (final p in (m['paths'] as List? ?? const [])) p as String],
        text: m['text'] as String? ?? '',
      );
      return share.isEmpty ? null : share;
    } catch (e) {
      return null;
    }
  }

  // Settings page helpers.
  Future<bool> listenerEnabled() async => await _android.invokeMethod<bool>('listenerEnabled') ?? false;
  Future<void> openListenerSettings() => _android.invokeMethod('openListenerSettings');
  Future<void> openGoogleMessagesNotifications() => _android.invokeMethod('openGoogleMessagesNotifications');
  Future<void> openBatterySettings() => _android.invokeMethod('openBatterySettings');
  Future<bool> hideGoogle() async => await _android.invokeMethod<bool>('getHideGoogle') ?? true;
  Future<void> setHideGoogle(bool v) => _android.invokeMethod('setHideGoogle', v);
}
