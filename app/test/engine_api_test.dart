import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/engine.dart';

import 'support/fake_engine.dart';

void main() {
  test('a typed call sends its parameters and decodes the typed answer', () async {
    final f = FakeTransport();
    f.on('chatList', (p) => ChatList(folder: Folder.parse(p['folder']), chats: [Chat(id: 'c1', name: 'Ada', unread: true)], rev: 4));
    final list = await f.engine.chatList(folder: Folder.archive);
    expect(f.calls.single.toString(), 'chatList{folder: archive}');
    expect(list.folder, Folder.archive);
    expect(list.chats.single.name, 'Ada');
    expect(list.chats.single.unread, isTrue);
    expect(list.pinned, isEmpty);
    expect(list.rev, 4);
  });

  test('sync reads work on the calling thread', () {
    final f = FakeTransport();
    f.on('status', (_) => Status(conn: ConnState.connected, hasSession: true));
    final s = f.engine.statusSync();
    expect(s.conn, ConnState.connected);
    expect(s.phone, isNull);
    expect(s.held, isEmpty);
  });

  test('times, nested values and missing fields survive the boundary', () async {
    final f = FakeTransport();
    final at = DateTime.utc(2026, 12, 11, 8, 30);
    f.on('threadWindow', (_) => {
          'convId': 'c1',
          'messages': [
            {
              'id': 'm1',
              'at': at.toIso8601String(),
              'status': 'delivered',
              'transport': 'rcs',
              'attachments': [
                {'index': 0, 'mimeType': 'image/jpeg', 'hasFull': true}
              ],
              'sendAt': null,
            },
            {'id': 'm2', 'status': 'something_new'},
          ],
        });
    final w = await f.engine.threadWindow(convId: 'c1', limit: 50);
    expect(f.callsTo('threadWindow').single, {'convId': 'c1', 'around': '', 'before': '', 'after': '', 'limit': 50});
    final m = w.messages.first;
    expect(m.at.toUtc(), at);
    expect(m.status, MessageStatus.delivered);
    expect(m.transport, Transport.rcs);
    expect(m.attachments.single.hasFull, isTrue);
    expect(m.sendAt, isNull);
    // A value from a newer core doesn't crash an older app.
    expect(w.messages[1].status, MessageStatus.unknown);
    expect(w.messages[1].text, '');
    expect(w.pending, isEmpty);
  });

  test('a refused call throws with its code and a message for the user', () async {
    final f = FakeTransport();
    f.on('setPinned', (_) => throw EngineException('setPinned', ErrorCode.limit, 'You can pin up to 9 chats.'));
    await expectLater(
      f.engine.setPinned(convId: 'c1', on: true),
      throwsA(isA<EngineException>().having((e) => e.code, 'code', ErrorCode.limit).having((e) => '$e', 'text', 'You can pin up to 9 chats.')),
    );
  });

  test('changes and effects reach listeners', () async {
    final f = FakeTransport();
    final dirty = <List<String>>[];
    final effects = <EffectType>[];
    f.engine.dirty.listen((d) => dirty.add(d.scopes));
    f.engine.effects.listen((e) => effects.add(e.type));
    f.markDirty(['chats', 'thread:c1']);
    f.effect(Effect(seq: 1, type: EffectType.notify, notify: Notice(convId: 'c1', body: 'hi')));
    expect(dirty, [
      ['chats', 'thread:c1']
    ]);
    expect(effects, [EffectType.notify]);
  });

  test('a long call completes when its result event arrives, in either order', () async {
    final r = EventRouter();
    // Result first (it can beat the "pending" answer), then the question.
    r.add({'op': OpDone(id: 7, ok: true, result: {'path': '/tmp/a.jpg'}).toJson()});
    expect(await r.opResult('mediaFile', 7), {'path': '/tmp/a.jpg'});
    // Question first.
    final later = r.opResult('pair', 8);
    r.add({'op': OpDone(id: 8, ok: false, code: ErrorCode.refused, error: 'wrong emoji').toJson()});
    await expectLater(later, throwsA(isA<EngineException>().having((e) => e.message, 'message', 'wrong emoji')));
  });

  test('decodeResponse reads results, pending ids and errors', () {
    expect(decodeResponse('x', '{"ok":true,"result":{"a":1}}').result, {'a': 1});
    expect(decodeResponse('x', '{"ok":true,"pending":3}').pending, 3);
    expect(() => decodeResponse('x', '{"ok":false,"code":"not_found","error":"no such chat"}'),
        throwsA(isA<EngineException>().having((e) => e.code, 'code', ErrorCode.notFound)));
  });

  test('a fake answer can come later', () async {
    final f = FakeTransport();
    final gate = Completer<Object?>();
    f.on('search', (_) => gate.future);
    final pending = f.engine.search(query: 'ada');
    gate.complete(SearchResults(chats: [Chat(id: 'c9')]));
    expect((await pending).chats.single.id, 'c9');
  });
}
