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

  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add({'method': method, ...params});
    switch (method) {
      case 'listConversationsPage':
        final start = params['cursor'] == null ? 0 : int.parse((params['cursor'] as Map)['lastItemId'] as String);
        final end = (start + (params['count'] as int)).clamp(0, archive.length);
        return {
          'conversations': archive.sublist(start, end),
          if (end < archive.length) 'next': {'lastItemId': '$end', 'lastItemTimestamp': 0},
        };
      case 'setArchived':
        return null;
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
}
