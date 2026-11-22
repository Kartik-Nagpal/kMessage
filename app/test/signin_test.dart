import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/services/google_signin.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/pairing_screen.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final calls = <Map<String, dynamic>>[];
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add({'method': method, ...params});
    return null;
  }
}

({String name, String value, String domain}) c(String n, String d) => (name: n, value: 'v-$n', domain: d);

void main() {
  test('cookiesFromHeader parses an Android Cookie header', () {
    final c = cookiesFromHeader('SID=s1; HSID=h; SSID=ss; APISID=a; SAPISID=sa=x; OSID=o');
    expect(c, isNotNull);
    expect(c!['SAPISID'], 'sa=x', reason: 'values may contain =');
    expect(c['OSID'], 'o');
    expect(cookiesFromHeader('SID=s1; NID=n'), isNull, reason: 'required cookies missing');
  });

  test('googleCookies keeps google.com cookies and waits for the required set', () {
    final partial = [c('SID', '.google.com'), c('HSID', '.google.com')];
    expect(googleCookies(partial), isNull);
    final full = [
      for (final n in requiredCookies) c(n, '.google.com'),
      c('OSID', 'messages.google.com'),
      c('tracker', '.example.com'),
      c('evil', 'google.com.evil.net'),
    ];
    final got = googleCookies(full)!;
    expect(got.keys.toSet(), {...requiredCookies, 'OSID'});
    expect(got['SID'], 'v-SID');
  });

  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_signin');
    db = LocalDb.open(dir.path);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
    PairingScreenTesting.reset();
  });

  Future<(AppState, FakeCore)> pump(WidgetTester t) async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: false, dataDir: dir.path);
    await t.pumpWidget(AppScope(state: s, child: const CupertinoApp(home: CupertinoPageScaffold(child: PairingScreen()))));
    return (s, core);
  }

  testWidgets('Sign in with Google pairs with the captured cookies', (t) async {
    PairingScreenTesting.signIn = ({required dataDir}) async => {'SID': 'a', 'HSID': 'b', 'SSID': 'c', 'APISID': 'd', 'SAPISID': 'e'};
    final (s, core) = await pump(t);
    expect(find.text('Advanced: paste cookies'), findsOneWidget);
    expect(find.byType(CupertinoTextField), findsNothing, reason: 'paste box is hidden by default');
    await t.tap(find.byKey(const ValueKey('google-signin')));
    await t.pump();
    await t.pump();
    final pair = core.calls.firstWhere((x) => x['method'] == 'pair');
    expect((pair['cookies'] as Map)['SAPISID'], 'e');
    expect(s.hasSession, isTrue);
    // Let the post-pairing "wait for connection" loop finish.
    s.updateSettings(s.settings.copyWith(backfill: false));
    s.conn = ConnState.connected;
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('closing the sign-in window does nothing; failures point to the fallback', (t) async {
    PairingScreenTesting.signIn = ({required dataDir}) async => null;
    final (s, core) = await pump(t);
    await t.tap(find.byKey(const ValueKey('google-signin')));
    await t.pump();
    expect(core.calls, isEmpty);

    PairingScreenTesting.signIn = ({required dataDir}) async => throw StateError('no webkit');
    await t.tap(find.byKey(const ValueKey('google-signin')));
    await t.pump();
    expect(s.lastError, contains('paste cookies'));
    await t.tap(find.text('Advanced: paste cookies'));
    await t.pump();
    expect(find.byType(CupertinoTextField), findsOneWidget);
  });
}
