// Android background delivery (see android/.../GmListener.kt): Google
// Messages' notification wakes us; we make sure the connection is fresh,
// give the server a moment to replay what we missed (which notifies as usual),
// then tell the listener it may dismiss Google's notification.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../state/app_state.dart';

class AndroidBridge {
  AndroidBridge(this.state, {MethodChannel? wake, MethodChannel? android, this.settle = const Duration(seconds: 5)})
      : _wake = wake ?? const MethodChannel('kmessage/wake'),
        _android = android ?? const MethodChannel('kmessage/android');

  final AppState state;
  final MethodChannel _wake, _android;
  final Duration settle;
  Future<void>? _running;
  DateTime _lastReconnect = DateTime.fromMillisecondsSinceEpoch(0);

  static AndroidBridge? instance;

  void init() {
    instance = this;
    _wake.setMethodCallHandler((call) async {
      if (call.method == 'wake') unawaited(onWake());
    });
  }

  /// Coalesces bursts of wake-ups into one catch-up. [fresh]: the app was
  /// just started by the wake-up and is already connecting, so no reconnect
  /// (the "wake" message itself arrived before Dart was listening).
  Future<void> onWake({bool fresh = false}) => _running ??= _catchUp(fresh).whenComplete(() => _running = null);

  Future<void> _catchUp(bool fresh) async {
    if (!state.hasSession) return;
    final now = DateTime.now();
    final alive = state.conn == ConnState.connected && now.difference(state.lastEventAt) < const Duration(seconds: 60);
    if (!fresh && !alive && now.difference(_lastReconnect) > const Duration(seconds: 15)) {
      _lastReconnect = now;
      try {
        await state.core.call('reconnect');
      } catch (e) {
        debugPrint('wake: reconnect failed');
        return; // keep Google's notification
      }
    }
    // Wait for the connection, then for the replay of missed updates.
    for (var i = 0; i < 40 && state.conn != ConnState.connected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (state.conn != ConnState.connected) return;
    await Future<void>.delayed(settle);
    await _wake.invokeMethod('drained');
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
    await onWake();
    action();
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

  // Settings page helpers.
  Future<bool> listenerEnabled() async => await _android.invokeMethod<bool>('listenerEnabled') ?? false;
  Future<void> openListenerSettings() => _android.invokeMethod('openListenerSettings');
  Future<void> openGoogleMessagesNotifications() => _android.invokeMethod('openGoogleMessagesNotifications');
  Future<void> openBatterySettings() => _android.invokeMethod('openBatterySettings');
  Future<bool> hideGoogle() async => await _android.invokeMethod<bool>('getHideGoogle') ?? true;
  Future<void> setHideGoogle(bool v) => _android.invokeMethod('setHideGoogle', v);
}
