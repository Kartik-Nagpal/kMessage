// When the phone app may download history: on Android only while on Wi-Fi
// (an unmetered network) and charging, so the full download never costs data
// or battery. New messages always arrive live regardless. Desktop: always.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class DeviceConditions extends ChangeNotifier {
  DeviceConditions({Future<Map<String, dynamic>?> Function()? query, bool? android})
      : _query = query ?? _platformQuery,
        _android = android ?? Platform.isAndroid;

  final Future<Map<String, dynamic>?> Function() _query;
  final bool _android;
  Timer? _timer;

  /// True when history may download now.
  bool backfillAllowed = true;

  /// Why not, for the settings page ("" when allowed).
  String reason = '';

  static const _channel = MethodChannel('kmessage/device');
  static Future<Map<String, dynamic>?> _platformQuery() async =>
      (await _channel.invokeMethod<Map<Object?, Object?>>('state'))?.cast<String, dynamic>();

  /// Starts checking (every minute, plus [refresh] on app resume).
  void start() {
    if (!_android) return;
    backfillAllowed = false; // until the first check says otherwise
    reason = 'Checking Wi-Fi and charging';
    unawaited(refresh());
    _timer ??= Timer.periodic(const Duration(minutes: 1), (_) => refresh());
  }

  Future<void> refresh() async {
    if (!_android) return;
    Map<String, dynamic>? st;
    try {
      st = await _query();
    } catch (_) {}
    final wifi = st?['unmetered'] == true, charging = st?['charging'] == true;
    final ok = wifi && charging;
    final why = ok
        ? ''
        : !wifi && !charging
            ? 'Waiting for Wi-Fi and charging'
            : !wifi
                ? 'Waiting for Wi-Fi'
                : 'Waiting for charging';
    if (ok == backfillAllowed && why == reason) return;
    backfillAllowed = ok;
    reason = why;
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
