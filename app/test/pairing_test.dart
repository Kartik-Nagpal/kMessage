// The sign-in screen: Sign in with Google, the paste-cookies fallback, and
// what it says after Google signed the device out.
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/pairing_screen.dart';

import 'support/harness.dart' hide ChatList;

void main() {
  tearDown(PairingScreenTesting.reset);

  Future<World> pump(WidgetTester t, {bool signedOut = false}) async {
    final w = World(hasSession: false)..signedOut = signedOut;
    w.f.on('pair', (p) {
      w.hasSession = true;
      w.signedOut = false;
      w.f.markDirty(['status']);
      return null;
    });
    await pumpClassic(t, w, const PairingScreen());
    return w;
  }

  testWidgets('Sign in with Google pairs with the cookies from the sign-in window', (t) async {
    PairingScreenTesting.signIn = ({required dataDir}) async => {'SID': 'a', 'HSID': 'b', 'SSID': 'c', 'APISID': 'd', 'SAPISID': 'e'};
    final w = await pump(t);
    expect(find.text('Pair with Google Messages'), findsOneWidget);
    expect(find.text('Advanced: paste cookies'), findsOneWidget);
    expect(find.byType(CupertinoTextField), findsNothing, reason: 'the paste box is hidden until asked for');
    await t.tap(find.byKey(const ValueKey('google-signin')));
    await t.pump();
    await t.pump();
    final cookies = jsonDecode(w.f.callsTo('pair').single['cookies'] as String) as Map;
    expect(cookies['SAPISID'], 'e');
    await soon(t);
    expect(w.app.connection.hasSession, isTrue);
  });

  testWidgets('closing the sign-in window does nothing; a failure points to the fallback', (t) async {
    PairingScreenTesting.signIn = ({required dataDir}) async => null;
    final w = await pump(t);
    await t.tap(find.byKey(const ValueKey('google-signin')));
    await t.pump();
    expect(w.f.callsTo('pair'), isEmpty);

    PairingScreenTesting.signIn = ({required dataDir}) async => throw StateError('no webkit');
    await t.tap(find.byKey(const ValueKey('google-signin')));
    await t.pump();
    expect(w.app.connection.lastError, contains('paste cookies'));
    await t.tap(find.text('Advanced: paste cookies'));
    await t.pump();
    expect(find.byType(CupertinoTextField), findsOneWidget);
  });

  testWidgets('after a sign-out it says so, and says nothing was lost', (t) async {
    await pump(t, signedOut: true);
    expect(find.text('Signed out of Google Messages'), findsOneWidget);
    expect(find.text('Pair with Google Messages'), findsNothing);
    expect(find.byKey(const ValueKey('google-signin')), findsOneWidget);
  });
}
