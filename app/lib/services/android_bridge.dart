// Android background delivery (see android/.../GmListener.kt).
//
// There is no push for a web client of Google Messages. But Google Messages
// itself is woken by Google's push and posts a notification, and that
// notification wakes kMessage: the engine reconnects (or takes the phone's
// attention back), fetches what arrived and says which messages to announce.
// Only when those notifications are on screen is the listener told it may
// take Google's down ("drained"), so a failed fetch never loses a message.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core_bridge/engine.dart';
import '../stores/nav.dart' show ShareDraft;
import 'effects.dart';
import 'timing.dart';

class AndroidBridge {
  AndroidBridge(this.engine, this.pump,
      {MethodChannel? wake, MethodChannel? android, this.shown = const Duration(seconds: 15)})
      : _wake = wake ?? const MethodChannel('kmessage/wake'),
        _android = android ?? const MethodChannel('kmessage/android');

  final Engine engine;
  final EffectsPump pump;
  final MethodChannel _wake, _android;

  /// A picture chosen on the keyboard (its clipboard, a GIF, a sticker),
  /// already copied to a file by MainActivity; null if it couldn't be read.
  void Function(String? path)? onContentInserted;

  /// How long to wait for the notifications of one wake-up to be shown.
  final Duration shown;
  var _inFlight = 0;

  static AndroidBridge? instance;

  /// The key the saved sign-in is encrypted with, kept wrapped by the
  /// Android Keystore (SessionKey.kt). Empty if the Keystore can't be used:
  /// a sign-in saved in the clear still loads, and an encrypted one is left
  /// untouched until it can.
  static Future<String> sessionKey({MethodChannel channel = const MethodChannel('kmessage/android')}) async {
    try {
      return await channel.invokeMethod<String>('sessionKey') ?? '';
    } catch (e) {
      debugPrint('session key unavailable: $e');
      return '';
    }
  }

  void init() {
    instance = this;
    _wake.setMethodCallHandler((call) async {
      if (call.method == 'wake') unawaited(onWake());
    });
    _android.setMethodCallHandler((call) async {
      if (call.method == 'contentInserted') onContentInserted?.call((call.arguments as Map?)?['path'] as String?);
    });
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

  /// A notification action (Reply, Mark as Read) is about to run: keep the
  /// process online while it does. (The engine itself replaces a connection
  /// that has long been silent before acting.)
  Future<void> startSync() async {
    try {
      await _android.invokeMethod('startSync');
    } catch (e) {
      debugPrint('startSync failed');
    }
  }

  /// One wake-up. [fresh]: the app was just started by it and is already
  /// connecting (the "wake" message itself arrived before Dart was
  /// listening). Wake-ups may overlap; the engine gives a late one a
  /// catch-up of its own, and the sync service is released after the last.
  Future<void> onWake({bool fresh = false}) async {
    _inFlight++;
    final timing = WakeTiming()..mark('start${fresh ? ' (fresh process)' : ''}');
    try {
      final res = await engine.wake(fresh: fresh);
      timing.mark('engine done caughtUp=${res.caughtUp}');
      // Not caught up (offline, signed out): Google's notification stays.
      if (!res.caughtUp) return;
      await pump.handledUpTo(res.effectSeq).timeout(shown);
      timing.mark('notifications shown');
      await _wake.invokeMethod('drained');
      timing.mark('drained');
    } catch (e) {
      debugPrint('wake failed: $e');
    } finally {
      if (--_inFlight == 0) {
        // Done, or failed: either way the "Checking for new messages"
        // service has nothing left to wait for.
        try {
          await _wake.invokeMethod('syncDone');
        } catch (e) {
          debugPrint('syncDone failed');
        }
      }
    }
  }
}
