import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show IsolateNameServer;

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/services/android_bridge.dart';
import 'package:kmessage/services/notifications.dart';
import 'package:kmessage/state/app_state.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final ctrl = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add((method, params));
    return switch (method) {
      'sendText' => {'tmpId': 'tmp1'},
      'fetchMessages' => {'messages': []},
      _ => null,
    };
  }

  List<Map<String, dynamic>> callsTo(String m) => [for (final (n, p) in calls) if (n == m) p];
}

Map<String, dynamic> state(String s) => {'kind': 'state', 'state': s};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_notif');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({
        'id': 'c',
        'name': 'Chat',
        'unread': true,
        'lastMessageId': 'm9',
        'lastMessageAt': DateTime.now().toUtc().toIso8601String(),
      })
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState make(FakeCore core) => AppState(core, db, hasSession: true, dataDir: dir.path)..focused = false;

  test('Mark as Read while connected marks the latest message read', () async {
    final core = FakeCore();
    final s = make(core);
    core.ctrl.add(state('connected'));
    s.markRead('c');
    expect(core.callsTo('markRead'), [
      {'convId': 'c', 'msgId': 'm9'}
    ]);
    expect(s.isUnread(s.conversation('c')!), isFalse);
    s.dispose();
  });

  test('a chat left open in a backgrounded app stays unread until you come back', () async {
    final core = FakeCore();
    final s = make(core)..focused = true;
    core.ctrl.add(state('connected'));
    await s.select('c');
    core.calls.clear();
    s.focused = false; // app closed with the chat still open
    core.ctrl.add({
      'kind': 'message',
      'message': {
        'id': 'm11',
        'conversationId': 'c',
        'fromMe': false,
        'status': 'received',
        'text': 'hey',
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      },
    });
    expect(core.callsTo('markRead'), isEmpty); // no read receipt
    expect(s.isUnread(s.conversation('c')!), isTrue);
    s.focused = true;
    await s.onFocus();
    expect(core.callsTo('markRead'), [
      {'convId': 'c', 'msgId': 'm11'}
    ]);
    expect(s.isUnread(s.conversation('c')!), isFalse);
    s.dispose();
  });

  test('actions before the connection is up run once it connects', () {
    fakeAsync((async) {
      final core = FakeCore();
      final s = make(core);
      s.markRead('c');
      s.replyFromNotification('c', 'on my way');
      async.flushMicrotasks();
      expect(core.callsTo('markRead'), isEmpty);
      expect(core.callsTo('sendText'), isEmpty);

      core.ctrl.add(state('connected'));
      async.flushMicrotasks();
      expect(core.callsTo('sendText').single['text'], 'on my way');
      // Read waits for the phone's replay, then covers the newest message.
      core.ctrl.add({
        'kind': 'conversation',
        'conversation': {'id': 'c', 'name': 'Chat', 'unread': true, 'lastMessageId': 'm10'},
      });
      async.elapse(const Duration(seconds: 3));
      expect(core.callsTo('markRead'), [
        {'convId': 'c', 'msgId': 'm10'}
      ]);
      s.dispose();
    });
  });

  test('an action long after the message reconnects a stale connection first', () async {
    final core = FakeCore();
    final s = make(core);
    final native = <String>[];
    const wake = MethodChannel('test/wake'), android = MethodChannel('test/android');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final ch in [wake, android]) {
      m.setMockMethodCallHandler(ch, (c) async {
        native.add(c.method);
        return c.method == 'pendingMark' ? 0 : null;
      });
    }
    core.ctrl.add(state('connected'));
    s.lastEventAt = DateTime.now().subtract(const Duration(minutes: 10)); // socket long silent
    final b = AndroidBridge(s, wake: wake, android: android, settle: Duration.zero);
    await b.runAction(() => s.markRead('c'));
    expect(native, ['startSync', 'pendingMark', 'drained', 'syncDone']);
    final order = [for (final (n, _) in core.calls) n];
    expect(order.indexOf('reconnect'), lessThan(order.indexOf('markRead')));
    s.dispose();
  });

  test('a notification tapped while the app was closed is collected once', () async {
    final s = make(FakeCore());
    const android = MethodChannel('test/android2');
    String? held = 'c';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(android, (call) async {
      if (call.method != 'takeTappedChat') return null;
      final id = held;
      held = null;
      return id;
    });
    final b = AndroidBridge(s, wake: const MethodChannel('test/wake2'), android: android);
    expect(await b.takeTappedChat(), 'c');
    expect(await b.takeTappedChat(), isNull);
    s.dispose();
  });

  group('Notifier', () {
    late List<String> got;
    setUp(() async {
      got = [];
      await Notifier.instance.init(
        onOpen: (c) => got.add('open $c'),
        onReply: (c, t) => got.add('reply $c $t'),
        onMarkRead: (c) => got.add('read $c'),
      );
    });

    test('background actions reach the main isolate through its port', () async {
      Notifier.instance.listenForBackgroundActions();
      await notificationActionBackground(const NotificationResponse(
          notificationResponseType: NotificationResponseType.selectedNotificationAction,
          actionId: 'read',
          payload: 'c'));
      await notificationActionBackground(const NotificationResponse(
          notificationResponseType: NotificationResponseType.selectedNotificationAction,
          actionId: 'reply',
          input: ' hi ',
          payload: 'c'));
      await pumpEventQueue();
      expect(got, ['read c', 'reply c hi']);
      IsolateNameServer.removePortNameMapping(actionPortName);
    });

    test('actions saved while the app was closed are replayed once', () async {
      final f = File('${dir.path}/pending-actions.json')
        ..writeAsStringSync(jsonEncode([
          {'action': 'read', 'convId': 'c', 'text': ''},
          {'action': 'reply', 'convId': 'd', 'text': 'yes'},
        ]));
      await Notifier.instance.drainPending(() async => f);
      expect(got, ['read c', 'reply d yes']);
      expect(f.existsSync(), isFalse);
      await Notifier.instance.drainPending(() async => f);
      expect(got, hasLength(2));
    });
  });
}
