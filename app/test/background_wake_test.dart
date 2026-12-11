import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/services/android_bridge.dart';
import 'package:kmessage/state/app_state.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final ctrl = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final calls = <String>[];
  bool failReconnect = false;
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add(method);
    if (method == 'reconnect' && failReconnect) throw KcoreException(method, 'offline');
    // Taking the session back: Google answers with BROWSER_ACTIVE.
    if (method == 'reactivate') scheduleMicrotask(() => ctrl.add({'kind': 'state', 'state': 'connected'}));
    return method == 'fetchMessages' ? {'messages': []} : null;
  }
}

Map<String, dynamic> msg(String id, DateTime ts, {bool old = false}) => {
      'kind': 'message',
      'isOld': old,
      'message': {
        'id': id,
        'conversationId': 'c',
        'status': 'received',
        'fromMe': false,
        'text': 'hi',
        'senderName': 'Sam',
        'timestamp': ts.toUtc().toIso8601String(),
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_wake');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({'id': 'c', 'name': 'Chat', 'lastMessageAt': DateTime.now().toUtc().toIso8601String()})
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState make(FakeCore core, List<String> shown) {
    final s = AppState(core, db, hasSession: true, dataDir: dir.path)..focused = false;
    s.notify = ({required convId, required title, required body, required sound}) async => shown.add(body);
    return s;
  }

  test('replayed ("old") messages newer than the mark notify once; older ones do not', () async {
    final core = FakeCore();
    final shown = <String>[];
    final s = make(core, shown);
    final t0 = DateTime.now();
    core.ctrl.add(msg('m1', t0.add(const Duration(seconds: 1)))); // live
    core.ctrl.add(msg('m1', t0.add(const Duration(seconds: 1)), old: true)); // replay of it
    core.ctrl.add(msg('m0', t0.subtract(const Duration(hours: 1)), old: true)); // history
    core.ctrl.add(msg('m2', t0.add(const Duration(seconds: 2)), old: true)); // missed while asleep
    expect(shown.length, 2);

    // A restart keeps the mark: replays of m2 stay quiet.
    final shown2 = <String>[];
    final again = make(core, shown2);
    core.ctrl.add(msg('m2', t0.add(const Duration(seconds: 2)), old: true));
    expect(shown2, isEmpty);
    s.dispose();
    again.dispose();
  });

  group('wake', () {
    late List<String> native;
    late MethodChannel wake, android;
    setUp(() {
      native = [];
      wake = const MethodChannel('test/wake');
      android = const MethodChannel('test/android');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(wake, (c) async {
        native.add(c.method);
        return null;
      });
    });

    test('dead connection: reconnects, then lets Google\'s notification go', () async {
      final core = FakeCore();
      final s = make(core, []);
      final b = AndroidBridge(s, wake: wake, android: android, settle: Duration.zero);
      s.conn = ConnState.connected; // stale: no events for a long time
      await b.onWake();
      expect(core.calls, contains('reconnect'));
      expect(native, ['drained']);
    });

    test('session held by another device: takes it, catches up, no reconnect', () async {
      final core = FakeCore();
      final s = make(core, []);
      final b = AndroidBridge(s, wake: wake, android: android, settle: Duration.zero);
      core.ctrl.add({'kind': 'state', 'state': 'browser_inactive', 'detail': 'BROWSER_INACTIVE'});
      // Not taken straight back (see session_policy_test.dart for the rules)...
      expect(core.calls, isNot(contains('reactivate')));
      // ...but a wake-up from Google Messages' notification takes it.
      await b.onWake();
      expect(core.calls, contains('reactivate'));
      expect(core.calls, isNot(contains('reconnect')));
      expect(core.calls, contains('listConversations')); // the catch-up
      expect(native, ['drained']);
      s.dispose();
    });

    test('live connection: no reconnect; wakes during a catch-up run one more', () async {
      final core = FakeCore();
      final s = make(core, []);
      final b = AndroidBridge(s, wake: wake, android: android, settle: Duration.zero);
      s.conn = ConnState.connected;
      s.lastEventAt = DateTime.now();
      await Future.wait([b.onWake(), b.onWake(), b.onWake()]);
      expect(core.calls, isNot(contains('reconnect')));
      // The later wakes may be for messages the first fetch missed.
      expect(native, ['drained', 'drained']);
    });

    test('failed reconnect keeps Google\'s notification', () async {
      final core = FakeCore()..failReconnect = true;
      final s = make(core, []);
      final b = AndroidBridge(s, wake: wake, android: android, settle: Duration.zero);
      await b.onWake();
      expect(native, isEmpty);
    });
  });
}
