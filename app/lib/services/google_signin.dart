// Built-in Google sign-in: opens a native browser window (WebKitGTK on
// Linux, WebView2 on Windows, Android's WebView) on Google's sign-in page, waits until the user
// reaches messages.google.com, then reads the Google cookies straight from
// the browser's cookie store (including HttpOnly ones) and hands them to
// pairing. The window's profile is wiped before and after, so the cookies are
// never left on disk by kMessage; session.json stays the only credential.

import 'dart:async';
import 'dart:io';

import 'package:desktop_webview_window/desktop_webview_window.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

const _signInUrl =
    'https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fmessages.google.com%2Fweb%2Fconfig';

/// Cookies the core needs to pair (see core/store.go ParseCookies).
const requiredCookies = {'SID', 'HSID', 'SSID', 'APISID', 'SAPISID'};

/// Picks the google.com cookies, or null until the required ones are present.
@visibleForTesting
Map<String, String>? googleCookies(Iterable<({String name, String value, String domain})> cookies) {
  final out = <String, String>{};
  for (final c in cookies) {
    final d = c.domain.startsWith('.') ? c.domain.substring(1) : c.domain;
    if (d == 'google.com' || d.endsWith('.google.com')) out[c.name] = c.value;
  }
  return requiredCookies.every(out.containsKey) ? out : null;
}

/// Parses a Cookie header ("a=1; b=2") from Android's cookie store, which
/// only returns cookies that apply to google.com hosts.
@visibleForTesting
Map<String, String>? cookiesFromHeader(String header) => googleCookies([
      for (final part in header.split(';'))
        if (part.contains('='))
          (
            name: part.substring(0, part.indexOf('=')).trim(),
            value: part.substring(part.indexOf('=') + 1).trim(),
            domain: 'google.com',
          ),
    ]);

/// Shows the sign-in window. Returns the cookies, or null if the user closed
/// the window first.
Future<Map<String, String>?> signInWithGoogle({required String dataDir}) async {
  if (Platform.isAndroid) {
    // Native screen (android/.../SignInActivity.kt); desktop_webview_window
    // has no Android implementation.
    final header = await const MethodChannel('kmessage/signin').invokeMethod<String>('signIn');
    return header == null ? null : cookiesFromHeader(header);
  }
  final windowsOpts = WindowsWebviewOptions(userDataFolder: p.join(dataDir, 'signin-webview'));
  await WebviewWindow.clearAll(windows: windowsOpts); // fresh, signed-out profile
  final webview = await WebviewWindow.create(
    configuration: CreateConfiguration(
      title: 'Sign in to Google',
      windowWidth: 480,
      windowHeight: 720,
      windows: windowsOpts,
    ),
  );
  final done = Completer<Map<String, String>?>();
  unawaited(webview.onClose.whenComplete(() {
    if (!done.isCompleted) done.complete(null);
  }));
  webview.launch(_signInUrl);

  var checking = false;
  final poll = Timer.periodic(const Duration(seconds: 1), (_) async {
    if (checking || done.isCompleted) return;
    checking = true;
    try {
      // Wait for messages.google.com so its own cookies (OSID) exist too.
      final host = await webview.evaluateJavaScript('location.host');
      if (host?.toString().replaceAll('"', '') != 'messages.google.com') return;
      final all = await webview.getAllCookies();
      final cookies = googleCookies([for (final c in all) (name: c.name, value: c.value, domain: c.domain)]);
      if (cookies != null && !done.isCompleted) done.complete(cookies);
    } catch (_) {
      // Page mid-navigation or window closing; try again next tick.
    } finally {
      checking = false;
    }
  });

  final result = await done.future;
  poll.cancel();
  try {
    webview.close();
  } catch (_) {}
  // Leave no Google session behind in the window's profile.
  await WebviewWindow.clearAll(windows: windowsOpts);
  return result;
}
