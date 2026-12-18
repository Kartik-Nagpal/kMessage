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
  bool failList = false;
  final failFetch = <String>{};
  List<Map<String, dynamic>>? listed;
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add(method);
    if (method == 'reconnect' && failReconnect) throw KcoreException(method, 'offline');
    if (method == 'listConversations' && failList) throw KcoreException(method, 'offline');
    if (method == 'listConversations') return listed;
    if (method == 'fetchMessages' && failFetch.contains(params['convId'])) throw KcoreException(method, 'offline');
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
    s.notify = (n) async => shown.add(n.body);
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
    expect(shown.length, 1); // replays are gathered for a moment first
    await Future<void>.delayed(AppState.replayWindow + const Duration(milliseconds: 50));
    expect(shown.length, 2);

    // A restart keeps the mark: replays of m2 stay quiet.
    final shown2 = <String>[];
    final again = make(core, shown2);
    core.ctrl.add(msg('m2', t0.add(const Duration(seconds: 2)), old: true));
    await Future<void>.delayed(AppState.replayWindow + const Duration(milliseconds: 50));
    expect(shown2, isEmpty);
    s.dispose();
    again.dispose();
  });

  test('a burst replayed newest first notifies every missed message, oldest first', () async {
    final core = FakeCore();
    final order = <String>[];
    final s = make(core, [])..notify = (n) async => order.add(n.messageId);
    final t0 = DateTime.now();
    core.ctrl.add(msg('m3', t0.add(const Duration(seconds: 3)), old: true));
    core.ctrl.add(msg('m1', t0.add(const Duration(seconds: 1)), old: true));
    core.ctrl.add(msg('m2', t0.add(const Duration(seconds: 2)), old: true));
    await Future<void>.delayed(AppState.replayWindow + const Duration(milliseconds: 50));
    expect(order, ['m1', 'm2', 'm3']);
    s.dispose();
  });

  test('a chat reported read clears its notification, unless a newer message came since', () async {
    final core = FakeCore();
    final dismissed = <String>[];
    final s = make(core, [])..dismissNotification = (id) async => dismissed.add(id);
    final t0 = DateTime.now();
    core.ctrl.add(msg('m1', t0.add(const Duration(seconds: 1))));
    // A list refresh that predates the message doesn't clear it...
    core.ctrl.add({
      'kind': 'conversation',
      'conversation': {'id': 'c', 'name': 'Chat', 'unread': false, 'lastMessageAt': t0.toUtc().toIso8601String()},
    });
    expect(dismissed, isEmpty);
    // ...one that includes it (read on the phone) does.
    core.ctrl.add({
      'kind': 'conversation',
      'conversation': {
        'id': 'c',
        'name': 'Chat',
        'unread': false,
        'lastMessageAt': t0.add(const Duration(seconds: 1)).toUtc().toIso8601String(),
      },
    });
    expect(dismissed, ['c']);
    s.dispose();
  });

  group('wake', () {
    late List<String> native;
    late List<Object?> drainedUpTo;
    late int pending; // the listener's newest notification number
    late MethodChannel wake, android;
    setUp(() {
      native = [];
      drainedUpTo = [];
      pending = 3;
      wake = const MethodChannel('test/wake');
      android = const MethodChannel('test/android');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(wake, (c) async {
        native.add(c.method);
        if (c.method == 'drained') drainedUpTo.add((c.arguments as Map)['upTo']);
        return c.method == 'pendingMark' ? pending : null;
      });
    });

    test('dead connection: reconnects, then lets Google\'s notification go', () async {
      final core = FakeCore();
      final s = make(core, []);
      final b = AndroidBridge(s, wake: wake, android: android, settle: Duration.zero);
      s.conn = ConnState.connected; // stale: no events for a long time
      await b.onWake();
      expect(core.calls, contains('reconnect'));
      expect(native, ['pendingMark', 'drained', 'syncDone']);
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
      expect(native, ['pendingMark', 'drained', 'syncDone']);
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
      expect(native, ['pendingMark', 'drained', 'pendingMark', 'drained', 'syncDone']);
    });

    test('failed reconnect keeps Google\'s notification', () async {
      final core = FakeCore()..failReconnect = true;
      final s = make(core, []);
      final b = AndroidBridge(s, wake: wake, android: android, settle: Duration.zero);
      await b.onWake();
      // Google's notification stays, but the sync service is told to stop.
      expect(native, ['syncDone']);
    });

    test('dismisses only the notifications posted before the fetch', () async {
      final core = FakeCore();
      final s = make(core, []);
      final b = AndroidBridge(s, wake: wake, android: android, settle: Duration.zero);
      s.conn = ConnState.connected;
      s.lastEventAt = DateTime.now();
      pending = 7;
      await b.onWake();
      expect(drainedUpTo, [7]);
      s.dispose();
    });

    test('chat list fetch fails: keeps Google\'s notifications', () async {
      final core = FakeCore()..failList = true;
      final s = make(core, []);
      final b = AndroidBridge(s, wake: wake, android: android, settle: Duration.zero);
      s.conn = ConnState.connected;
      s.lastEventAt = DateTime.now();
      await b.onWake();
      expect(core.calls, contains('listConversations'));
      expect(native, ['pendingMark', 'syncDone']);
      s.dispose();
    });

    test('an unread chat\'s messages fail to load: keeps Google\'s notifications', () async {
      final core = FakeCore()
        ..failFetch.add('c')
        ..listed = [
          {
            'id': 'c',
            'name': 'Chat',
            'unread': true,
            'lastMessageAt': DateTime.now().add(const Duration(seconds: 1)).toUtc().toIso8601String(),
          }
        ];
      final s = make(core, []);
      final b = AndroidBridge(s, wake: wake, android: android, settle: Duration.zero);
      s.conn = ConnState.connected;
      s.lastEventAt = DateTime.now();
      await b.onWake();
      expect(core.calls, contains('fetchMessages'));
      expect(native, ['pendingMark', 'syncDone']);
      s.dispose();
    });
  });
}
