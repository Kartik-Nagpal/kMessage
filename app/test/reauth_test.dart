import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/pairing_screen.dart';
import 'package:path/path.dart' as p;

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final ctrl = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final calls = <String>[];
  bool failSends = false;
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add(method);
    if (failSends && method.startsWith('send')) throw KcoreException(method, 'not connected');
    if (method == 'pair') scheduleMicrotask(() => ctrl.add({'kind': 'state', 'state': 'connected'}));
    return switch (method) {
      'fetchMessages' => {'messages': []},
      'listConversations' || 'listContacts' || 'listTopContacts' => <dynamic>[],
      _ => null,
    };
  }

  void signOut([String detail = 'Google account logged out']) =>
      ctrl.add({'kind': 'state', 'state': 'reauth_required', 'detail': detail});
}

void main() {
  group('session storage', sessionStorageTests);
  late Directory dir;
  late LocalDb db;
  late FakeCore core;
  var told = 0, untold = 0;
  setUp(() {
    told = untold = 0;
    dir = Directory.systemTemp.createTempSync('kmessage_reauth');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({'id': 'c', 'name': 'Chat', 'isRcs': true, 'lastMessageAt': '2026-01-02T00:00:00Z'}),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState make() => AppState(core = FakeCore(), db, hasSession: true, dataDir: dir.path)
    ..grabFrame = ((_, _) async => false)
    ..dismissNotification = (id) async {}
    ..notifySignedOut = (() async => told++)
    ..dismissSignedOut = (() async => untold++);

  File marker() => File(p.join(dir.path, 'needs_reauth'));

  test('a sign-out is announced once, and everything local is kept', () async {
    var s = make();
    core.ctrl.add({'kind': 'state', 'state': 'connected'});
    s.setDraftText('c', 'half written');
    core.failSends = true;
    await s.sendText('c', 'did not go out');
    final scheduled = DateTime.now().add(const Duration(hours: 1));
    s.scheduleText('c', 'for later', scheduled);

    core.signOut();
    expect((s.hasSession, s.signedOut, told), (false, true, 1));
    expect(marker().existsSync(), isTrue, reason: 'Android\'s listener stops waking kMessage');
    // Google repeats itself, and so does a restart while still signed out.
    core.signOut('401 on polling');
    s.dispose();
    s = make();
    core.signOut();
    expect(told, 1);

    expect(s.draftText('c'), 'half written');
    expect(db.outbox().single.text, 'did not go out');
    expect(s.scheduledFor('c').single.text, 'for later');
    expect(db.conversations().single.id, 'c');
    s.dispose();
  });

  test('signing in again clears it and catches up', () async {
    final s = make();
    core.signOut();
    core.calls.clear();
    await s.pairWithCookies({'SID': 'x'});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect((s.hasSession, s.signedOut, untold), (true, false, 1));
    expect(marker().existsSync(), isFalse);
    expect(core.calls.first, 'pair');
    expect(core.calls, contains('listConversations'));
    // A later sign-out is a new one.
    core.signOut();
    expect(told, 2);
    s.dispose();
  });

  test('a connection that comes back by itself clears the marker too', () async {
    final s = make();
    core.signOut();
    expect(marker().existsSync(), isTrue);
    core.ctrl.add({'kind': 'state', 'state': 'connected'}); // e.g. re-paired with kcli
    expect(marker().existsSync(), isFalse);
    expect(s.signedOut, isFalse);
    s.dispose();
  });

  testWidgets('the sign-in screen says what happened after a sign-out, not on first run', (t) async {
    final s = AppState(core = FakeCore(), db, hasSession: false, dataDir: dir.path)
      ..notifySignedOut = (() async {})
      ..dismissSignedOut = (() async {});
    Future<void> pump() async {
      await t.pumpWidget(AppScope(
          state: s, child: const CupertinoApp(home: CupertinoPageScaffold(child: PairingScreen()))));
      await t.pump();
    }

    await pump();
    expect(find.text('Pair with Google Messages'), findsOneWidget);
    core.signOut();
    await pump();
    expect(find.text('Signed out of Google Messages'), findsOneWidget);
    expect(find.textContaining('unsent and scheduled messages are kept'), findsOneWidget);
    expect(find.byKey(const ValueKey('google-signin')), findsOneWidget);
  });
}

/// Answers `state` with how the core says the session is stored.
class StorageCore extends Kcore {
  StorageCore(this.storage) : super.forTesting();
  final String storage;
  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async =>
      method == 'state' ? {'state': 'connecting', 'hasSession': true, 'sessionStorage': storage} : null;
}

void sessionStorageTests() {
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_storage');
    db = LocalDb.open(dir.path);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('no keyring: the plain-file warning is shown once, not on every start', () async {
    var s = AppState(StorageCore('file'), db, hasSession: true, dataDir: dir.path);
    await s.connect();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(s.sessionStorage, 'file');
    expect(s.lastError, AppState.plainSessionWarning);
    s.dispose();

    s = AppState(StorageCore('file'), db, hasSession: true, dataDir: dir.path);
    await s.connect();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(s.lastError, isNull);
    s.dispose();
  });

  test('a keyring: no warning', () async {
    final s = AppState(StorageCore('keyring'), db, hasSession: true, dataDir: dir.path);
    await s.connect();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect((s.sessionStorage, s.lastError), ('keyring', null));
    s.dispose();
  });
}
