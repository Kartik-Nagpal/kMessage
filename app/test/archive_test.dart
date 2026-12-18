import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/chat_list.dart';

Map<String, dynamic> convJson(String id, {bool archived = false, int minutesAgo = 0}) => {
  'id': id,
  'name': 'Conv $id',
  'archived': archived,
  'lastMessageAt': DateTime.now().toUtc().subtract(Duration(minutes: minutesAgo)).toIso8601String(),
};

/// Serves a 5-chat archive in pages of 2 and records setArchived calls.
class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final calls = <Map<String, dynamic>>[];
  final archive = [for (var i = 0; i < 5; i++) convJson('a$i', archived: true, minutesAgo: i)];

  /// What the phone lists as the inbox.
  List<Map<String, dynamic>> inbox = [];

  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add({'method': method, ...params});
    switch (method) {
      case 'listConversationsPage':
        if (params['folder'] == 'spam') {
          return {
            'conversations': [
              {...convJson('s1', minutesAgo: 3), 'blocked': true},
            ],
          };
        }
        final start = params['cursor'] == null ? 0 : int.parse((params['cursor'] as Map)['lastItemId'] as String);
        final end = (start + (params['count'] as int)).clamp(0, archive.length);
        return {
          'conversations': archive.sublist(start, end),
          if (end < archive.length) 'next': {'lastItemId': '$end', 'lastItemTimestamp': 0},
        };
      case 'setArchived':
      case 'setBlocked':
        return null;
      case 'listConversations':
        return inbox;
    }
    throw KcoreException(method, 'unexpected');
  }
}

void main() {
  late Directory dir;
  late LocalDb db;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_archive');
    db = LocalDb.open(dir.path);
    db.upsertConversations([Conversation(convJson('inbox1'))]);
  });

  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('archive pages through every page and stays out of the inbox', () async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: false, dataDir: dir.path);
    await s.refreshArchive(pageSize: 2);
    expect(core.calls.where((c) => c['method'] == 'listConversationsPage').length, 3);
    expect([for (final c in s.archivedConversations) c.id], ['a0', 'a1', 'a2', 'a3', 'a4']);
    expect([for (final c in s.conversations) c.id], ['inbox1']);

    s.showArchived = true;
    expect(s.navigationOrder, ['a0', 'a1', 'a2', 'a3', 'a4']);

    // Cached for the next launch.
    final reloaded = AppState(core, db, hasSession: false, dataDir: dir.path);
    expect(reloaded.archivedConversations.length, 5);
  });

  test('unarchive moves a chat back to the inbox and keeps it open', () async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: false, dataDir: dir.path);
    await s.refreshArchive();
    s.showArchived = true;
    s.selectedId = 'a2';
    await s.setArchived('a2', false);
    expect(core.calls.last, {'method': 'setArchived', 'convId': 'a2', 'archived': false});
    expect(s.archivedConversations.map((c) => c.id), isNot(contains('a2')));
    expect(s.conversations.map((c) => c.id), contains('a2'));
    expect(s.selectedId, 'a2');
  });

  test('an archived chat stays archived after a restart, without the phone\'s update', () async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: false, dataDir: dir.path);
    await s.setArchived('inbox1', true);
    expect(s.conversations, isEmpty);
    // The phone's "conversation changed" update never came (another device
    // held Google's slot); the next run reads the cache.
    final reloaded = AppState(core, db, hasSession: false, dataDir: dir.path);
    expect(reloaded.conversations, isEmpty);
    expect(reloaded.archivedConversations.map((c) => c.id), ['inbox1']);
  });

  test('a chat archived elsewhere, whose update was missed, leaves the inbox on the next refresh', () async {
    final core = FakeCore();
    // The cache still has "gone" in the inbox; the phone has archived it.
    db.upsertConversations([Conversation(convJson('gone', minutesAgo: 5)), Conversation(convJson('old', minutesAgo: 600))]);
    core.archive.add(convJson('gone', archived: true, minutesAgo: 5));
    core.inbox = [convJson('x', minutesAgo: 1), convJson('y', minutesAgo: 60)];
    final s = AppState(core, db, hasSession: false, dataDir: dir.path);
    expect(s.conversations.map((c) => c.id), contains('gone'));

    await s.refreshConversations();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    // "gone" should have been between x and y in the phone's list and wasn't:
    // the archive was read, and it is where the phone has it.
    expect(core.calls.where((c) => c['method'] == 'listConversationsPage'), isNotEmpty);
    expect(s.conversations.map((c) => c.id), isNot(contains('gone')));
    expect(s.archivedConversations.map((c) => c.id), contains('gone'));
    // "old" is older than anything listed, so its absence says nothing; and
    // "inbox1" (not in the archive either: deleted on the phone) isn't
    // looked for again on every refresh.
    expect(s.conversations.map((c) => c.id), containsAll(['old', 'x', 'y']));
    final pages = core.calls.where((c) => c['method'] == 'listConversationsPage').length;
    await s.refreshConversations();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(core.calls.where((c) => c['method'] == 'listConversationsPage').length, pages);
  });

  testWidgets('sidebar opens the Archived view, offers Unarchive, and goes back', (t) async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: false, dataDir: dir.path);
    t.view.physicalSize = const Size(360, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(home: CupertinoPageScaffold(child: ChatList(onOpen: s.select))),
    ));
    expect(find.text('Conv inbox1'), findsOneWidget);

    await t.tap(find.byKey(const ValueKey('archived-button')));
    await t.pumpAndSettle();
    expect(find.text('Archived'), findsOneWidget);
    expect(find.text('Conv a0'), findsOneWidget);
    expect(find.text('Conv inbox1'), findsNothing);
    expect(find.byType(CupertinoSearchTextField), findsNothing);

    await t.tap(find.text('Conv a0'), buttons: kSecondaryMouseButton);
    await t.pumpAndSettle();
    expect(find.text('Unarchive'), findsOneWidget);
    await t.tap(find.text('Unarchive'));
    await t.pumpAndSettle();
    expect(find.text('Conv a0'), findsNothing);

    await t.tap(find.byIcon(CupertinoIcons.chevron_back));
    await t.pumpAndSettle();
    expect(find.text('Messages'), findsOneWidget);
    expect(find.text('Conv a0'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  test('blocking moves a chat out of the inbox into Spam & Blocked; unblocking returns it', () async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: false, dataDir: dir.path);
    s.togglePin('inbox1');
    s.selectedId = 'inbox1';
    await s.setBlocked('inbox1', true, report: true);
    expect(core.calls.last, {'method': 'setBlocked', 'convId': 'inbox1', 'blocked': true, 'report': true});
    expect(s.conversations, isEmpty);
    expect(s.pinnedConversations, isEmpty, reason: 'blocked chats lose their pin');
    expect(s.selectedId, isNull);
    expect(s.blockedConversations.single.id, 'inbox1');

    s.setFolder(SidebarFolder.spam);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(s.navigationOrder.toSet(), {'inbox1', 's1'});

    await s.setBlocked('inbox1', false);
    expect(s.conversations.single.id, 'inbox1');
  });

  testWidgets('Archived view links to Spam & Blocked, which offers Unblock', (t) async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: false, dataDir: dir.path);
    t.view.physicalSize = const Size(360, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(home: CupertinoPageScaffold(child: ChatList(onOpen: s.select))),
    ));
    await t.tap(find.byKey(const ValueKey('archived-button')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('spam-entry')));
    await t.pumpAndSettle();
    expect(find.text('Spam & Blocked'), findsOneWidget);
    expect(find.text('Conv s1'), findsOneWidget);
    await t.tap(find.text('Conv s1'), buttons: kSecondaryMouseButton);
    await t.pumpAndSettle();
    expect(find.text('Archive'), findsNothing);
    await t.tap(find.text('Unblock'));
    await t.pumpAndSettle();
    expect(find.text('Conv s1'), findsNothing);
    await t.tap(find.byIcon(CupertinoIcons.chevron_back));
    await t.pumpAndSettle();
    expect(find.text('Archived'), findsOneWidget, reason: 'back from spam goes to Archived');
    expect(t.takeException(), isNull);
  });
}
