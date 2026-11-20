import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/services/backfill.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/chat_list.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

final _t0 = DateTime.utc(2026, 1, 1);

Map<String, dynamic> msgJson(String conv, int n, {String? text, String status = 'received'}) => {
      'id': '$conv-m$n',
      'conversationId': conv,
      'timestamp': _t0.add(Duration(minutes: n)).toIso8601String(),
      'text': text ?? 'message $n in $conv',
      'status': status,
      'transport': 'rcs',
    };

Map<String, dynamic> convJson(String id, int lastN) => {
      'id': id,
      'name': 'Chat $id',
      'lastMessageAt': _t0.add(Duration(minutes: lastN)).toIso8601String(),
    };

/// A phone with [history] per chat (oldest first). Pages newest first;
/// cursors are the index of the next-older message.
class FakePhone extends Kcore {
  FakePhone(this.history) : super.forTesting();
  final Map<String, List<Map<String, dynamic>>> history;
  int fetches = 0;
  void Function()? onFetch;

  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    switch (method) {
      case 'listConversationsPage':
        if (params['folder'] != 'inbox') return {'conversations': []};
        return {
          'conversations': [for (final e in history.entries) convJson(e.key, e.value.length - 1)],
        };
      case 'fetchMessages':
        fetches++;
        onFetch?.call();
        final all = history[params['convId']]!;
        final cursor = params['cursor'] as Map?;
        final end = cursor == null ? all.length : int.parse(cursor['lastItemId'] as String);
        final start = (end - (params['count'] as int)).clamp(0, end);
        return {
          'messages': all.sublist(start, end).reversed.toList(),
          'total': all.length,
          if (start > 0) 'next': {'lastItemId': '$start', 'lastItemTimestamp': 0},
        };
    }
    throw KcoreException(method, 'unexpected');
  }
}

void main() {
  late Directory dir;
  late LocalDb db;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_search');
    db = LocalDb.open(dir.path);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  group('search index', () {
    test('a v1 cache upgrades and its existing messages become searchable', () {
      final d = Directory.systemTemp.createTempSync('kmessage_v1');
      addTearDown(() => d.deleteSync(recursive: true));
      final raw = sqlite3.open(p.join(d.path, 'cache.db'));
      raw.execute('''
        CREATE TABLE conversations (id TEXT PRIMARY KEY, last_ts INTEGER NOT NULL, json TEXT NOT NULL);
        CREATE TABLE messages (id TEXT PRIMARY KEY, conv_id TEXT NOT NULL, ts INTEGER NOT NULL, tmp_id TEXT, json TEXT NOT NULL);
        CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        PRAGMA user_version = 1;
      ''');
      raw.execute("INSERT INTO messages VALUES ('a', 'c', 1, '', '{\"id\":\"a\",\"conversationId\":\"c\",\"text\":\"Dinner at Café Rio?\",\"status\":\"received\"}')");
      raw.execute("INSERT INTO messages VALUES ('b', 'c', 2, '', '{\"id\":\"b\",\"conversationId\":\"c\",\"text\":\"dinner gone\",\"status\":\"tombstone\"}')");
      raw.close();

      final upgraded = LocalDb.open(d.path);
      addTearDown(upgraded.close);
      expect([for (final h in upgraded.searchMessages('dinner')) h.message.id], ['a']);
      expect(upgraded.searchMessages('cafe').length, 1, reason: 'diacritics are folded');
      expect(upgraded.searchMessages('din').length, 1, reason: 'prefix match');
    });

    test('re-upserting a message replaces its index entry; deletions leave the index', () {
      db.upsertMessages([Message(msgJson('c', 1, text: 'pizza tonight'))]);
      db.upsertMessages([Message({...msgJson('c', 1, text: 'pizza tonight'), 'status': 'read'})]);
      expect(db.searchMessages('pizza').length, 1);
      db.upsertMessages([Message({...msgJson('c', 1, text: 'pizza tonight'), 'status': 'deleted'})]);
      expect(db.searchMessages('pizza'), isEmpty);
    });

    test('hostile query strings do not throw', () {
      db.upsertMessages([Message(msgJson('c', 1, text: "don't stop: \"quoted\" AND-NOT"))]);
      for (final q in ['"', "don't", 'a:b', '-x', 'AND', 'NEAR(', '*', '(', ')', '^', '"unterminated', '  ', 'stop:']) {
        expect(() => db.searchMessages(q), returnsNormally, reason: q);
      }
      expect(db.searchMessages("don't").length, 1);
      expect(db.searchMessages('"quoted"').length, 1);
      expect(LocalDb.ftsQuery('  !! '), isNull);
    });
  });

  group('backfill', () {
    test('downloads everything, resumes after interruption, then catches up the head', () async {
      final phone = FakePhone({
        'big': [for (var i = 0; i < 230; i++) msgJson('big', i)],
        'small': [for (var i = 0; i < 30; i++) msgJson('small', i)],
      });
      BackfillWorker worker() => BackfillWorker(
            core: phone,
            db: db,
            isConnected: () => true,
            onConversations: (_) {},
            delay: Duration.zero,
            shallowPages: 1,
          );

      // Interrupt partway through the deep pass.
      final w1 = worker();
      phone.onFetch = () {
        if (phone.fetches == 4) w1.stop();
      };
      await w1.start();
      expect(db.backfillRow('big')!.done, isFalse);
      expect(db.backfillRow('small')!.done, isTrue);

      phone.onFetch = null;
      final w2 = worker();
      await w2.start();
      expect(db.backfillRow('big')!.done, isTrue);
      expect(db.messageCount(), 260);
      expect(w2.chatsDone, 2);

      // New messages arrive while kMessage is closed: more than one page.
      phone.history['small']!.addAll([for (var i = 30; i < 100; i++) msgJson('small', i, text: 'late news $i')]);
      final before = phone.fetches;
      await worker().start();
      expect(db.messageCount(), 330);
      expect(db.searchMessages('late news').length, 70);
      expect(phone.fetches - before, 2, reason: 'only the new head pages are fetched');
      expect(db.backfillRow('small')!.headTs, _t0.add(const Duration(minutes: 99)).microsecondsSinceEpoch);
    });

    test('waits while disconnected and retries failures quietly', () async {
      var connected = false;
      var failOnce = true;
      final phone = FakePhone({'c': [for (var i = 0; i < 10; i++) msgJson('c', i)]});
      phone.onFetch = () {
        if (failOnce) {
          failOnce = false;
          throw KcoreException('fetchMessages', 'phone not responding');
        }
      };
      final w = BackfillWorker(
        core: phone,
        db: db,
        isConnected: () => connected,
        onConversations: (_) {},
        delay: Duration.zero,
        retryDelays: const [Duration.zero],
      );
      final run = w.start();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(db.messageCount(), 0);
      connected = true;
      await run;
      expect(db.backfillRow('c')!.done, isTrue);
      expect(db.messageCount(), 10);
    });
  });

  group('app search', () {
    test('finds chats by name and messages by text; openMessage loads history around the hit', () async {
      final phone = FakePhone({'x': [for (var i = 0; i < 500; i++) msgJson('x', i, text: i == 42 ? 'the secret word' : null)]});
      db.upsertConversations([Conversation(convJson('x', 499))]);
      db.upsertMessages([for (final m in phone.history['x']!) Message(m)]);
      final s = AppState(phone, db, hasSession: false, dataDir: dir.path);

      final r = s.search('secret');
      expect(r.messages.single.message.id, 'x-m42');
      expect(s.search('Chat x').conversations.single.id, 'x');

      await s.openMessage('x', 'x-m42', r.messages.single.message.timestamp);
      final t = s.thread('x')!;
      expect(t.messages.any((m) => m.id == 'x-m42'), isTrue);
      expect(t.messages.length, greaterThanOrEqualTo(458), reason: 'everything newer plus some older');
      expect(s.highlightMessageId, 'x-m42');
      s.dispose();
    });

    testWidgets('typing in the search field shows results and Esc clears them', (t) async {
      db.upsertConversations([Conversation(convJson('x', 2))]);
      db.upsertMessages([Message(msgJson('x', 1, text: 'meet at the harbor'))]);
      final s = AppState(FakePhone({}), db, hasSession: false, dataDir: dir.path);
      t.view.physicalSize = const Size(360, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(AppScope(
        state: s,
        child: CupertinoApp(home: CupertinoPageScaffold(child: ChatList(onOpen: s.select))),
      ));
      await t.enterText(find.byType(CupertinoSearchTextField), 'harb');
      await t.pump();
      expect(find.text('MESSAGES (1)'), findsOneWidget);
      expect(find.textContaining('harbor', findRichText: true), findsOneWidget);
      await t.tap(find.byIcon(CupertinoIcons.xmark_circle_fill));
      await t.pump();
      expect(find.text('MESSAGES (1)'), findsNothing);
      expect(t.takeException(), isNull);
    });
  });
}
