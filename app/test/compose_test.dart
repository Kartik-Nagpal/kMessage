import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/compose_view.dart';

Map<String, dynamic> conv(String id, List<Map<String, dynamic>> people, {int minutesAgo = 0}) => {
      'id': id,
      'name': people.map((p) => p['fullName']).join(', '),
      'isRcs': true,
      'isGroup': people.length > 1,
      'lastMessageAt': DateTime.now().toUtc().subtract(Duration(minutes: minutesAgo)).toIso8601String(),
      'participants': [
        {'id': 'me', 'isMe': true, 'number': '+15550000000'},
        ...people,
      ],
    };

Map<String, dynamic> person(String id, String name, String number) =>
    {'id': id, 'fullName': name, 'number': number, 'isVisible': true};

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final calls = <Map<String, dynamic>>[];
  final offline = <String>{};

  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add({'method': method, ...params});
    if (offline.contains(method)) throw KcoreException(method, 'offline');
    switch (method) {
      case 'listContacts':
        return [
          {'name': 'Phone Only', 'number': '+1 (555) 777-1212', 'participantId': 'p9'},
          {'name': 'Alice Dup', 'number': '5551110001'}, // same person as a chat participant
        ];
      case 'listTopContacts':
        return [];
      case 'getOrCreateConversation':
        final numbers = (params['numbers'] as List).cast<String>();
        return conv('new1', [for (final n in numbers) person('x$n', n, n)]);
      case 'fetchMessages':
        return {'messages': []};
      case 'sendText':
        return {'tmpId': 'tmp-1'};
      case 'markRead':
        return null;
    }
    throw KcoreException(method, 'unexpected');
  }
}

void main() {
  late Directory dir;
  late LocalDb db;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_compose');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation(conv('c1', [person('a', 'Alice Smith', '+1 555-111-0001')], minutesAgo: 1)),
      Conversation(conv('c2', [person('b', 'Bob Jones', '+15552220002')], minutesAgo: 5)),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('contacts merge chat participants and phone contacts, de-duplicated by number', () async {
    final s = AppState(FakeCore(), db, hasSession: false, dataDir: dir.path)..conn = ConnState.connected;
    await s.refreshContacts(force: true);
    final names = [for (final c in s.contacts) c.name];
    expect(names, ['Alice Smith', 'Bob Jones', 'Phone Only']);
    expect(s.matchContacts('bob').single.name, 'Bob Jones');
    expect(s.matchContacts('7771').single.name, 'Phone Only', reason: 'matches digits ignoring formatting');
    expect(s.matchContacts('').length, 3, reason: 'falls back to recent people when no top contacts');

    // Cached for a day: a fresh AppState loads them without calling the phone.
    final core2 = FakeCore();
    final s2 = AppState(core2, db, hasSession: false, dataDir: dir.path)..conn = ConnState.connected;
    await s2.refreshContacts();
    expect(core2.calls.where((c) => c['method'] == 'listContacts'), isEmpty);
    expect(s2.contacts.map((c) => c.name), contains('Phone Only'));
  });

  for (final failing in [
    {'listContacts'},
    {'listTopContacts'},
    {'listContacts', 'listTopContacts'},
  ]) {
    test('contacts that fail to load ($failing) are a quiet retry later, not an uncaught error', () async {
      final core = FakeCore()..offline.addAll(failing);
      final s = AppState(core, db, hasSession: false, dataDir: dir.path)..conn = ConnState.connected;
      await expectLater(s.refreshContacts(force: true), completes);
      await pumpEventQueue(); // the other request's failure must not surface either
      expect(db.getKv('contacts'), isNull);
      expect([for (final c in s.contacts) c.name], ['Alice Smith', 'Bob Jones']);
    });
  }

  test('startConversation creates the chat, selects it and sends the first message', () async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: false, dataDir: dir.path)..setComposing(true);
    final c = await s.startConversation(['+15551110001', '+15553330003'], groupName: 'Trip', text: 'hi all');
    expect(c!.id, 'new1');
    expect(s.selectedId, 'new1');
    expect(s.composing, isFalse);
    final create = core.calls.firstWhere((x) => x['method'] == 'getOrCreateConversation');
    expect(create['numbers'], ['+15551110001', '+15553330003']);
    expect(create['name'], 'Trip');
    expect(core.calls.any((x) => x['method'] == 'sendText' && x['convId'] == 'new1' && x['text'] == 'hi all'), isTrue);
  });

  for (final scale in [1.0, 1.4]) {
    testWidgets('compose: pick a contact, type a number, send (text ${scale}x, dark)', (t) async {
      final core = FakeCore();
      final s = AppState(core, db, hasSession: false, dataDir: dir.path)..setComposing(true);
      t.view.physicalSize = const Size(900, 700);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(AppScope(
        state: s,
        child: CupertinoApp(
          theme: const CupertinoThemeData(brightness: Brightness.dark),
          builder: (c, child) =>
              MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
          home: const CupertinoPageScaffold(child: ComposeView()),
        ),
      ));
      await t.pump();

      await t.enterText(find.byKey(const ValueKey('compose-to')), 'ali');
      await t.pump();
      await t.tap(find.text('Alice Smith'));
      await t.pump();
      await t.enterText(find.byKey(const ValueKey('compose-to')), '555 333 0003');
      await t.pump();
      expect(find.text('Send to 555 333 0003'), findsOneWidget);
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pump();
      expect(find.byKey(const ValueKey('compose-group')), findsOneWidget, reason: 'two recipients → group name');

      await t.enterText(find.byKey(const ValueKey('compose-message')), 'hello');
      await t.pump();
      await t.tap(find.byKey(const ValueKey('compose-send')));
      for (var i = 0; i < 5; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      final create = core.calls.firstWhere((x) => x['method'] == 'getOrCreateConversation');
      expect(create['numbers'], ['+1 555-111-0001', '555 333 0003']);
      expect(s.selectedId, 'new1');
      await t.pump(const Duration(seconds: 1)); // let the avatar debounce run
      expect(t.takeException(), isNull);
    });
  }
}
