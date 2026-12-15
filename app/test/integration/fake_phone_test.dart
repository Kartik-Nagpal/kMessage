// The whole stack end to end, with nothing leaving the machine: Dart ->
// dart:ffi -> the real engine and database -> a fake phone built into the
// library (core/ffi/phone_fake.go). Skipped unless KCORE_LIB points at a
// library built with the fake phone:
//   KCORE_TAGS=kcoretest core/build.sh lib /tmp/libkcore_fake.so
//   KCORE_LIB=/tmp/libkcore_fake.so flutter test test/integration/fake_phone_test.dart
// (One engine per process, so this is one test.)
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/engine.dart';

void main() {
  final lib = Platform.environment['KCORE_LIB'] ?? '';
  final skip = lib.isEmpty ? 'set KCORE_LIB to a libkcore built with KCORE_TAGS=kcoretest' : false;

  test('open, list, read, send, fail, retry, receive, download and search through the real library', () async {
    final dir = Directory.systemTemp.createTempSync('kmessage_fake');
    addTearDown(() {
      for (final d in [dir, Directory('${dir.path}-fake')]) {
        if (d.existsSync()) d.deleteSync(recursive: true);
      }
    });
    final (transport, init) = await FfiTransport.start(dataDir: dir.path);
    if (init['fake'] != true) {
      markTestSkipped('this libkcore has no fake phone inside (build it with KCORE_TAGS=kcoretest)');
      return;
    }
    // The test build can never open real data.
    expect(init['dataDir'], '${dir.path}-fake');
    final engine = Engine(transport);
    Future<void> fake(Map<String, dynamic> op) => transport.call('_fake', op);

    final effects = <Effect>[];
    engine.effects.listen(effects.add);
    final dirty = <String>{};
    engine.dirty.listen((d) => dirty.addAll(d.scopes));

    /// Waits until [check] holds, looking again whenever the engine says
    /// something changed (and on a slow timer, in case nothing does).
    Future<void> until(String what, bool Function() check) async {
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (!check()) {
        if (DateTime.now().isAfter(deadline)) fail('timed out waiting for: $what');
        await Future.any<void>([engine.dirty.first, Future<void>.delayed(const Duration(milliseconds: 100))]);
      }
    }

    final status = await engine.open();
    addTearDown(engine.shutdown);
    expect(status.open, isTrue);
    expect(status.hasSession, isTrue);

    // Chats arrive from the phone and are read synchronously from the database.
    await until('the chat list', () => engine.chatListSync().chats.length >= 3);
    final inbox = engine.chatListSync();
    expect(inbox.pinned.map((c) => c.id), ['c1'], reason: 'pinned on the phone');
    expect(inbox.chats.map((c) => c.id), ['c2', 'c5', 'c3'], reason: 'newest first');
    expect(inbox.chats.firstWhere((c) => c.id == 'c5').muted, isTrue);
    await engine.refreshFolder();
    await until('the archive', () => engine.chatListSync(folder: Folder.archive).chats.isNotEmpty);
    expect(engine.chatListSync(folder: Folder.archive).chats.single.name, 'Old landlord');
    expect(engine.statusSync().conn, ConnState.connected);

    // Opening a chat fetches it and marks it read.
    expect(inbox.pinned.single.unread, isTrue);
    engine.setPresenceSync(foreground: true, visibleConvId: 'c1');
    await until('the opened chat', () => engine.threadWindowSync(convId: 'c1').messages.length == 3);
    await until('read', () => !engine.chatListSync().pinned.single.unread);
    final opened = engine.threadWindowSync(convId: 'c1');
    expect(opened.messages.last.text, 'Are we still on for Thursday?');
    expect(opened.messages.first.attachments.single.mimeType, 'image/png');

    // Sending: the bubble is there at once, then becomes the phone's copy.
    await engine.sendText(convId: 'c1', text: 'hello from the test');
    final waiting = engine.threadWindowSync(convId: 'c1').pending;
    expect(waiting.single.text, 'hello from the test');
    expect(waiting.single.local, isTrue);
    final key = waiting.single.key;
    await until('the echo', () => engine.threadWindowSync(convId: 'c1').pending.isEmpty);
    final sent = engine.threadWindowSync(convId: 'c1').messages.first;
    expect((sent.text, sent.status, sent.local, sent.key), ('hello from the test', MessageStatus.sent, false, key));
    expect(dirty, contains('thread:c1'));

    // Offline: it waits as "Sending…", and goes out when the connection is back.
    await fake({'op': 'state', 'state': 'disconnected'});
    await until('disconnected', () => engine.statusSync().conn == ConnState.disconnected);
    await engine.sendText(convId: 'c1', text: 'sent while offline');
    expect(engine.threadWindowSync(convId: 'c1').pending.single.status, MessageStatus.queued);
    await fake({'op': 'state', 'state': 'connected'});
    await until('the queued message', () => engine.threadWindowSync(convId: 'c1').messages.first.text == 'sent while offline');

    // A send the phone refuses stays as Not Delivered; Try Again sends it anew.
    await fake({'op': 'failNext', 'method': 'SendText', 'error': 'no service'});
    await engine.sendText(convId: 'c1', text: 'third time lucky');
    await until('the failure', () => engine.threadWindowSync(convId: 'c1').pending.any((m) => m.status == MessageStatus.failed));
    final failed = engine.threadWindowSync(convId: 'c1').pending.single;
    expect(failed.error, 'no service');
    await until('the error effect', () => effects.any((e) => e.type == EffectType.error));
    await engine.retrySend(messageId: failed.id);
    await until('the retry', () => engine.threadWindowSync(convId: 'c1').messages.first.text == 'third time lucky');
    expect(engine.threadWindowSync(convId: 'c1').pending, isEmpty);

    // A message arriving in another chat is announced, with its place in the queue.
    effects.clear();
    await fake({'op': 'receive', 'convId': 'c2', 'text': 'who is bringing snacks?'});
    await until('the notification', () => effects.any((e) => e.type == EffectType.notify));
    final notice = effects.firstWhere((e) => e.type == EffectType.notify);
    expect(notice.seq, greaterThan(0));
    expect(notice.notify!.chatName, 'Book club');
    expect(notice.notify!.body, 'who is bringing snacks?');
    expect(engine.chatListSync().chats.first.id, 'c2');
    expect(engine.chatListSync().chats.first.unread, isTrue);
    expect(engine.statusSync().unreadChats, 1);

    // A picture downloads into the media folder.
    final picture = opened.messages.first;
    final file = await engine.mediaFile(messageId: picture.id);
    expect(File(file.path).lengthSync(), picture.attachments.single.size);
    expect(file.path, startsWith('${dir.path}-fake${Platform.pathSeparator}media'));

    // Search finds what was fetched.
    final found = await engine.search(query: 'thursday');
    expect(found.messages.single.message.convId, 'c1');
    expect(found.messages.single.snippet, contains('\u0001Thursday\u0002'));

    // Nothing in this build can reach Google: every request went to the fake.
    final calls = (await transport.call('_fake', {'op': 'calls'}) as Map)['calls'] as List;
    expect(calls, containsAll(['Connect', 'ListConversations', 'FetchMessages', 'SendText', 'MarkRead', 'DownloadMedia']));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));
}
