// The app's state apart from chats: the connection, the sign-in, what the
// engine is busy with, and the last thing that went wrong.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core_bridge/engine.dart';

class ConnectionStore extends ChangeNotifier {
  ConnectionStore(this.engine, {Status? initial}) : status = initial ?? Status();

  final Engine engine;
  Status status;

  ConnState get conn => status.conn;
  bool get hasSession => status.hasSession;
  bool get signedOut => status.signedOut;

  /// There is nothing to show chats from the phone with until the user
  /// signs in: never paired, or signed out by Google (the saved sign-in is
  /// kept then, so signing in again with the same account needs no emoji).
  bool get needsSignIn => !hasSession || signedOut;

  /// How the sign-in is kept: 'keyring', 'file' or ''.
  String get sessionStorage => status.sessionStorage;
  String get dataDir => status.dataDir;

  /// The phone's own RCS switches, once it has reported them.
  bool? get phoneReadReceipts => status.phone?.sendReadReceipts;
  bool? get phoneTypingIndicators => status.phone?.showTypingIndicators;

  /// Scheduled messages that came due while kMessage wasn't running (or
  /// more than a few minutes ago): they wait for Send Now or Discard.
  List<Message> get held => status.held;
  int get unreadChats => status.unreadChats;
  HistoryProgress get history => status.history;
  ImportProgress get import => status.import;

  /// The emoji to confirm on the phone while pairing.
  String? pairEmoji;

  /// The last thing that went wrong, for the banner; null when dismissed.
  String? lastError;

  /// Reads the status again (the engine said "status" or "progress" changed).
  void refresh() {
    try {
      status = engine.statusSync();
      if (hasSession && conn == ConnState.connected) pairEmoji = null;
      notifyListeners();
    } on EngineException catch (e) {
      debugPrint('status: $e');
    }
  }

  /// An effect the UI shows itself.
  void onEffect(Effect e) {
    switch (e.type) {
      case EffectType.pairEmoji:
        pairEmoji = e.text;
      case EffectType.error:
        lastError = e.text;
      default:
        return;
    }
    notifyListeners();
  }

  void showError(Object e) {
    lastError = e is EngineException ? e.message : '$e';
    debugPrint('kmessage error: $e');
    notifyListeners();
  }

  void clearError() {
    if (lastError == null) return;
    lastError = null;
    notifyListeners();
  }

  /// Signs in with Google cookies (a JSON object of name to value, or a
  /// browser extension's export) and pairs with the phone.
  Future<void> pair(String cookies) async {
    try {
      await engine.pair(cookies: cookies);
      pairEmoji = null;
      refresh();
    } on EngineException catch (e) {
      pairEmoji = null;
      showError(e);
    }
  }

  Future<void> pairWithCookies(Map<String, String> cookies) => pair(jsonEncode(cookies));

  Future<void> unpair() async {
    try {
      await engine.unpair();
    } on EngineException catch (e) {
      showError(e);
    }
    refresh();
  }
}
