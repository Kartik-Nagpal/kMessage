import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/conn_banner.dart';
import 'package:kmessage/ui/conversation_view.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final calls = <Map<String, dynamic>>[];
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add({'method': method, ...params});
    return switch (method) {
      'sendText' => {'tmpId': 't${calls.length}'},
      'fetchMessages' => {'messages': []},
      _ => null,
    };
  }

  List<String> get sent => [for (final c in calls) if (c['method'] == 'sendText') c['text'] as String];
}

void main() {
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_sched');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({'id': 'c', 'name': 'Chat c', 'isRcs': true, 'lastMessageAt': DateTime.now().toUtc().toIso8601String()})
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('sends when due (while connected), never early, and persists across restarts', () async {
    final core = FakeCore();
    final now = DateTime(2026, 11, 21, 9, 0);
    final s = AppState(core, db, hasSession: false, dataDir: dir.path)
      ..conn = ConnState.connected
      ..startedAt = now;
    s.scheduleText('c', 'good morning', now.add(const Duration(minutes: 5)));
    await s.runScheduler(now: now);
    expect(core.sent, isEmpty);

    final restarted = AppState(core, db, hasSession: false, dataDir: dir.path)
      ..conn = ConnState.connected
      ..startedAt = now.add(const Duration(minutes: 1)); // restarted before it came due
    expect(restarted.scheduledFor('c').single.text, 'good morning');
    await restarted.runScheduler(now: now.add(const Duration(minutes: 6)));
    expect(core.sent, ['good morning']);
    expect(restarted.scheduledFor('c'), isEmpty);
    expect(db.scheduled(), isEmpty);
  });

  test('waits while offline; long-overdue messages are held for review, not sent', () async {
    final core = FakeCore();
    final now = DateTime(2026, 11, 21, 9, 0);
    final s = AppState(core, db, hasSession: false, dataDir: dir.path)..startedAt = now;
    s.scheduleText('c', 'soon', now.add(const Duration(minutes: 1)));
    s.scheduleText('c', 'yesterday', now.subtract(const Duration(days: 1)));
    await s.runScheduler(now: now.add(const Duration(minutes: 2))); // disconnected
    expect(core.sent, isEmpty);
    expect(s.overdueScheduled.single.text, 'yesterday');
    expect(s.scheduledFor('c').single.text, 'soon', reason: 'overdue items leave the chat until resolved');

    s.conn = ConnState.connected;
    await s.runScheduler(now: now.add(const Duration(minutes: 3)));
    expect(core.sent, ['soon']);

    await s.resolveOverdue(send: false);
    expect(s.overdueScheduled, isEmpty);
    expect(core.sent, ['soon']);
  });

  test('edit puts the text back in the composer and removes the schedule', () {
    final s = AppState(FakeCore(), db, hasSession: false, dataDir: dir.path);
    s.scheduleText('c', 'draft', DateTime.now().add(const Duration(hours: 1)));
    s.editScheduled(s.scheduledFor('c').single.id);
    expect(s.scheduledFor('c'), isEmpty);
    expect(s.takeComposerPrefill('c'), 'draft');
    expect(s.takeComposerPrefill('c'), isNull);
  });

  testWidgets('scheduled bubble shows in the chat and Send Now sends it; overdue banner reviews', (t) async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: false, dataDir: dir.path)..conn = ConnState.connected;
    await s.select('c');
    s.scheduleText('c', 'later msg', DateTime.now().add(const Duration(hours: 2)));
    s.scheduleText('c', 'missed msg', DateTime.now().subtract(const Duration(days: 2)));
    await s.runScheduler();
    t.view.physicalSize = const Size(900, 700);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      state: s,
      child: const CupertinoApp(
        home: CupertinoPageScaffold(child: Column(children: [ConnBanner(), Expanded(child: ConversationView(convId: 'c'))])),
      ),
    ));
    await t.pump();
    expect(find.text('later msg'), findsOneWidget);
    expect(find.textContaining('only while kMessage is running'), findsOneWidget);

    await t.tap(find.text('later msg'), buttons: kSecondaryMouseButton);
    await t.pumpAndSettle();
    await t.tap(find.text('Send Now'));
    await t.pumpAndSettle();
    expect(core.sent, ['later msg']);

    await t.tap(find.byKey(const ValueKey('overdue-banner')));
    await t.pumpAndSettle();
    expect(find.textContaining('missed msg'), findsOneWidget);
    await t.tap(find.text('Discard'));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('overdue-banner')), findsNothing);
    expect(core.sent, ['later msg']);
    expect(t.takeException(), isNull);
  });

  testWidgets('right-click send → Send Later… schedules the composer text', (t) async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: false, dataDir: dir.path);
    await s.select('c');
    t.view.physicalSize = const Size(900, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      state: s,
      child: const CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(convId: 'c'))),
    ));
    await t.pump();
    await t.enterText(find.byType(CupertinoTextField).last, 'see you at 9');
    await t.pump();
    await t.tap(find.byKey(const ValueKey('send-button')), buttons: kSecondaryMouseButton);
    await t.pumpAndSettle();
    await t.tap(find.text('Send Later…'));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('send-later-picker')), findsOneWidget);
    await t.tap(find.text('Schedule'));
    await t.pumpAndSettle();
    final m = s.scheduledFor('c').single;
    expect(m.text, 'see you at 9');
    expect(m.sendAt.isAfter(DateTime.now()), isTrue);
    expect(core.sent, isEmpty);
    expect(find.text('see you at 9'), findsOneWidget, reason: 'shown as a scheduled bubble, composer cleared');
  });

  test('anything due before launch waits for review, even if only minutes late', () async {
    final core = FakeCore();
    final launch = DateTime(2026, 11, 21, 9, 0);
    db.addScheduled('c', 'while closed', launch.subtract(const Duration(minutes: 2)));
    final s = AppState(core, db, hasSession: false, dataDir: dir.path)
      ..conn = ConnState.connected
      ..startedAt = launch;
    await s.runScheduler(now: launch.add(const Duration(seconds: 5)));
    expect(core.sent, isEmpty);
    expect(s.overdueScheduled.single.text, 'while closed');
  });

  test('two kMessage processes on one database send a due message once', () async {
    final core1 = FakeCore(), core2 = FakeCore();
    final now = DateTime(2026, 11, 21, 9, 0);
    final a = AppState(core1, db, hasSession: false, dataDir: dir.path)
      ..conn = ConnState.connected
      ..startedAt = now;
    a.scheduleText('c', 'once', now.add(const Duration(minutes: 1)));
    final b = AppState(core2, db, hasSession: false, dataDir: dir.path)
      ..conn = ConnState.connected
      ..startedAt = now;
    final due = now.add(const Duration(minutes: 2));
    await Future.wait([a.runScheduler(now: due), b.runScheduler(now: due)]);
    expect([...core1.sent, ...core2.sent], ['once']);
  });

  test('a failed scheduled send waits for Try Again in the chat, once', () async {
    final core = FailingCore();
    final now = DateTime(2026, 11, 21, 9, 0);
    final s = AppState(core, db, hasSession: false, dataDir: dir.path)
      ..conn = ConnState.connected
      ..startedAt = now;
    s.scheduleText('c', 'important', now.add(const Duration(minutes: 1)));
    await s.runScheduler(now: now.add(const Duration(minutes: 2)));
    final failed = s.thread('c')!.messages.single;
    expect((failed.text, failed.status), ('important', 'failed'));
    expect(db.outbox('c').single.text, 'important', reason: 'kept on disk too');
    // Not also back in the schedule: one retry, not two.
    expect(s.overdueScheduled, isEmpty);
    expect(db.scheduled(), isEmpty);
  });

  test('Send Now on an overdue message that fails leaves one retry', () async {
    final core = FailingCore();
    final now = DateTime(2026, 11, 21, 9, 0);
    db.addScheduled('c', 'late', now.subtract(const Duration(hours: 1)));
    final s = AppState(core, db, hasSession: false, dataDir: dir.path)
      ..conn = ConnState.connected
      ..startedAt = now;
    await s.runScheduler(now: now);
    final overdue = s.overdueScheduled.single;
    await s.sendScheduledNow(overdue.id);
    expect(s.overdueScheduled, isEmpty);
    expect(db.scheduled(), isEmpty);
    expect(db.outbox('c').single.text, 'late');
  });

  testWidgets('Send Later dialog fits at 140% text', (t) async {
    final s = AppState(FakeCore(), db, hasSession: false, dataDir: dir.path);
    await s.select('c');
    t.view.physicalSize = const Size(900, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(
        builder: (c, child) =>
            MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: const TextScaler.linear(1.4)), child: child!),
        home: const CupertinoPageScaffold(child: ConversationView(convId: 'c')),
      ),
    ));
    await t.pump();
    await t.enterText(find.byType(CupertinoTextField).last, 'x');
    await t.pump();
    await t.tap(find.byKey(const ValueKey('send-button')), buttons: kSecondaryMouseButton);
    await t.pumpAndSettle();
    await t.tap(find.text('Send Later…'));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('send-later-picker')), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}

class FailingCore extends FakeCore {
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    if (method == 'sendText') throw KcoreException(method, 'phone not responding');
    return super.call(method, params);
  }
}
