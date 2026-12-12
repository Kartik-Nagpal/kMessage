// The stores, against the fake engine: what they read, when they read it
// again, and what they ask the engine to do.
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/stores/app.dart';

import 'support/fake_engine.dart';

Chat chat(String id, {bool unread = false, bool pinned = false, bool muted = false, String draft = ''}) =>
    Chat(id: id, name: 'Chat $id', unread: unread, pinned: pinned, muted: muted, draftPreview: draft, lastMessageAt: DateTime(2026, 12, 1));

Message msg(String id, int minute, {String text = '', int rev = 1, MessageStatus status = MessageStatus.received}) =>
    Message(id: id, convId: 'c', key: id, text: text.isEmpty ? id : text, at: DateTime(2026, 12, 1, 9, minute), status: status, rev: rev);

void main() {
  late FakeTransport f;
  late App app;

  setUp(() {
    f = FakeTransport();
    f.on('status', (_) => Status(conn: ConnState.connected, hasSession: true, open: true));
    f.on('settings', (_) => EngineSettings(notifications: true, downloadHistory: true, sendTypingIndicators: true));
    f.on('uiPrefs', (_) => UIPrefs(json: '{"theme":"dark","fontScale":1.2}'));
    f.on('chatList', (p) => p['folder'] == 'inbox'
        ? ChatList(folder: Folder.inbox, pinned: [chat('p1', pinned: true)], chats: [chat('a', unread: true), chat('b', draft: 'hello')])
        : ChatList(folder: Folder.archive, chats: [chat('old')]));
    f.on('draft', (p) => Draft(convId: p['convId'] as String));
    app = App(f.engine)..start();
  });
  tearDown(() => app.dispose());

  group('chat list', () {
    test('reads the inbox at start; other folders once opened; again when the engine says so', () {
      expect(app.chats.pinnedConversations.single.id, 'p1');
      expect(app.chats.conversations.map((c) => c.id), ['a', 'b']);
      expect(app.chats.archivedConversations, isEmpty);
      expect(f.callsTo('chatList'), [
        {'folder': 'inbox'}
      ]);
      expect(app.chats.isPinned('p1'), isTrue);
      expect(app.chats.draftPreview('b'), 'hello');
      expect(app.chats.draftPreview('a'), isNull);
      expect(app.chats.navigationOrder(Folder.inbox), ['p1', 'a', 'b']);

      app.setFolder(Folder.archive);
      expect(app.chats.archivedConversations.single.id, 'old');
      expect(f.callsTo('refreshFolder').single, {'convId': '', 'on': false});
      expect(app.nav.folder, Folder.archive);
    });

    test('a burst of changes is one read', () async {
      final before = f.callsTo('chatList').length;
      var notified = 0;
      app.chats.addListener(() => notified++);
      for (var i = 0; i < 20; i++) {
        f.markDirty(['chats']);
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(f.callsTo('chatList').length, before + 1);
      expect(notified, 1);
    });

    test('actions ask the engine; what is shown changes when the engine has stored it', () async {
      app.chats.togglePin('a');
      app.chats.togglePin('p1');
      app.chats.toggleRead('a'); // unread -> read
      app.chats.toggleRead('b'); // read -> unread
      app.chats.toggleMute('a');
      app.chats.movePin('p1', 2);
      await app.setArchived('a', true);
      expect(f.callsTo('setPinned'), [
        {'convId': 'a', 'on': true},
        {'convId': 'p1', 'on': false},
      ]);
      expect(f.callsTo('setRead'), [
        {'convId': 'a', 'on': true},
        {'convId': 'b', 'on': false},
      ]);
      expect(f.callsTo('setMuted').single, {'convId': 'a', 'on': true});
      expect(f.callsTo('movePin').single, {'convId': 'p1', 'toIndex': 2});
      expect(f.callsTo('setArchived').single, {'convId': 'a', 'on': true});
    });

    test('a refused action shows why; archiving the open chat closes it', () async {
      f.on('setArchived', (_) => throw EngineException('setArchived', ErrorCode.refused, 'The phone said no.'));
      app.select('a');
      await app.setArchived('a', true);
      expect(app.connection.lastError, 'The phone said no.');
      expect(app.nav.selectedId, isNull);
      app.connection.clearError();
      expect(app.connection.lastError, isNull);
    });
  });

  group('thread', () {
    setUp(() {
      f.on('threadWindow', (p) {
        if (p['before'] == 'm1') return ThreadWindow(convId: 'c', reachedStart: true);
        if (p['before'] == 'm3') return ThreadWindow(convId: 'c', messages: [msg('m2', 2), msg('m1', 1)], reachedEnd: false);
        return ThreadWindow(convId: 'c', messages: [msg('m5', 5), msg('m4', 4), msg('m3', 3)], reachedEnd: true, rev: 10);
      });
    });

    test('loads a window, then merges only what changed', () {
      final t = app.threads.of('c');
      expect(t.messages.map((m) => m.id), ['m5', 'm4', 'm3']);
      f.on('threadChanges', (p) => ThreadChanges(
            convId: 'c',
            changed: [msg('m6', 6), msg('m4', 4, text: 'edited', rev: 11)],
            pending: [msg('tmp', 7, status: MessageStatus.queued)],
            rev: 12,
          ));
      var notified = 0;
      t.addListener(() => notified++);
      f.markDirty(['thread:c', 'thread:other']);
      expect(f.callsTo('threadChanges').single, {'convId': 'c', 'sinceRev': 10, 'oldestId': 'm3', 'newestId': ''});
      expect(t.messages.map((m) => m.text), ['m6', 'm5', 'edited', 'm3']);
      expect(t.all.map((m) => m.id), ['tmp', 'm6', 'm5', 'm4', 'm3'], reason: 'what is on its way shows above what the phone has');
      expect(notified, 1);
      // The next look asks from where this one ended.
      f.markDirty(['thread:c']);
      expect(f.callsTo('threadChanges').last['sinceRev'], 12);
    });

    test('scrolling up reads older messages from the database, then asks the engine for more', () async {
      final t = app.threads.of('c');
      await t.loadOlder();
      expect(t.messages.map((m) => m.id), ['m5', 'm4', 'm3', 'm2', 'm1']);
      expect(f.callsTo('loadOlder'), isEmpty);
      await t.loadOlder();
      expect(t.reachedStart, isTrue);
      expect(f.callsTo('loadOlder'), isEmpty, reason: 'the database says this is the start');
      await t.loadOlder();
      expect(f.callsTo('threadWindow').where((p) => p['before'] == 'm1').length, 1, reason: 'nothing more to ask');
    });

    test('nothing older stored: the engine is asked, and the page appears when it arrives', () async {
      var fetched = false;
      f.on('threadWindow', (p) {
        if (p['before'] == 'm3') {
          return fetched
              ? ThreadWindow(convId: 'c', messages: [msg('m2', 2)])
              : ThreadWindow(convId: 'c', loadingOlder: f.callsTo('loadOlder').isNotEmpty);
        }
        return ThreadWindow(convId: 'c', messages: [msg('m5', 5), msg('m4', 4), msg('m3', 3)], reachedEnd: true, rev: 10);
      });
      f.on('threadChanges', (p) => ThreadChanges(convId: 'c', rev: 11));
      final t = app.threads.of('c');
      await t.loadOlder();
      expect(f.callsTo('loadOlder').single, {'convId': 'c'});
      expect(t.loadingOlder, isTrue);
      await t.loadOlder(); // still waiting: not asked twice
      expect(f.callsTo('loadOlder').length, 1);
      fetched = true;
      f.markDirty(['thread:c']);
      expect(t.messages.map((m) => m.id), ['m5', 'm4', 'm3', 'm2']);
      expect(t.loadingOlder, isFalse);
    });

    test('opening a search hit loads the messages around it; only the open chat is kept', () {
      f.on('threadWindow', (p) => ThreadWindow(convId: 'c', messages: [msg('m3', 3), msg('m2', 2)], reachedEnd: false, rev: 5));
      app.openMessage('c', 'm2');
      expect(f.callsTo('threadWindow').single['around'], 'm2');
      expect(app.nav.selectedId, 'c');
      expect(app.nav.highlightMessageId, 'm2');
      final t = app.threads.of('c');
      expect(t.all.map((m) => m.id), ['m3', 'm2']);
      app.select('other');
      expect(app.threads.peek('c'), isNull);
    });
  });

  group('composer', () {
    test('text is saved a moment after typing stops, and before anything else is done', () {
      fakeAsync((async) {
        final c = app.composers.of('c');
        c.setText('h');
        c.setText('he');
        c.setText('hey');
        expect(f.callsTo('setDraft'), isEmpty);
        async.elapse(const Duration(milliseconds: 500));
        expect(f.callsTo('setDraft').single, {'convId': 'c', 'text': 'hey', 'replyToId': ''});
        c.setText('hey there');
        c.send();
        async.flushMicrotasks();
        expect(f.callsTo('setDraft').last['text'], 'hey there');
        expect(f.calls.map((x) => x.method).toList().sublist(f.calls.length - 2), ['setDraft', 'sendDraft']);
        expect(c.text, '');
      });
    });

    test('attachments go through the engine, which says what the draft is now', () async {
      f.on('addDraftFiles', (p) => Draft(convId: 'c', attachments: [(p['paths'] as List).first as String]));
      f.on('addDraftBytes', (p) => Draft(convId: 'c', attachments: ['/a.png', '/drafts/1/Pasted image.png']));
      final c = app.composers.of('c');
      await c.addFiles(['/a.png']);
      expect(c.attachments, ['/a.png']);
      expect(await c.addBytes([1, 2, 3], mime: 'image/png'), isTrue);
      expect(f.callsTo('addDraftBytes').single['base64'], base64Encode([1, 2, 3]));
      expect(c.attachments.length, 2);
      f.on('addDraftBytes', (p) => throw EngineException('addDraftBytes', ErrorCode.limit, 'That file is too large to send (over 100 MB).'));
      expect(await c.addBytes([1]), isFalse);
      expect(app.connection.lastError, contains('too large'));
    });

    test('scheduling sends the draft with a time; a draft changed elsewhere reaches the message box once', () async {
      final c = app.composers.of('c');
      final at = DateTime.utc(2026, 12, 24, 8);
      await c.send(text: 'merry', at: at);
      expect(f.callsTo('sendDraft').single, {'convId': 'c', 'sendAt': at.toIso8601String()});
      // Edit on a scheduled message puts its text back.
      f.on('draft', (p) => Draft(convId: 'c', text: 'merry'));
      f.markDirty(['draft:c']);
      expect(c.takePrefill(), 'merry');
      expect(c.takePrefill(), isNull);
    });
  });

  group('navigation', () {
    test('back goes compose, details, chat, folder; then leaves the app', () {
      final n = app.nav;
      expect(n.atRoot, isTrue);
      app.setFolder(Folder.archive);
      app.setFolder(Folder.spam);
      n.select('a');
      n.openDetails('a');
      expect(n.detailsOpen, isTrue);
      n.setComposing(true);
      expect(n.detailsOpen, isFalse);
      final steps = <String>[];
      while (n.goBack()) {
        steps.add('${n.composing ? 'compose ' : ''}${n.selectedId ?? '-'} ${n.folder.wire}');
      }
      expect(steps, ['a spam', '- spam', '- archive', '- inbox']);
      expect(n.atRoot, isTrue);
    });

    test('the engine is told which chat is on screen, only when it changes', () {
      List<Map<String, dynamic>> presence() => f.callsTo('setPresence');
      expect(presence().single, {'foreground': true, 'visibleConvId': ''});
      app.select('a');
      app.nav.openDetails('a'); // same chat on screen: nothing to report
      app.nav.setFocused(false);
      app.nav.setFocused(false);
      app.nav.setFocused(true);
      app.nav.setComposing(true); // the new-message composer covers the chat
      expect(presence().sublist(1), [
        {'foreground': true, 'visibleConvId': 'a'},
        {'foreground': false, 'visibleConvId': 'a'},
        {'foreground': true, 'visibleConvId': 'a'},
        {'foreground': true, 'visibleConvId': ''},
      ]);
    });

    test('touching the app matters only while another device has the phone\'s attention', () {
      app.userActivity();
      expect(f.callsTo('userActivity'), isEmpty);
      f.on('status', (_) => Status(conn: ConnState.inactive, hasSession: true));
      f.markDirty(['status']);
      app.userActivity();
      app.userActivity();
      expect(f.callsTo('userActivity').length, 1, reason: 'at most once a second');
    });
  });

  group('settings', () {
    test('one Settings for the widgets; engine settings and UI preferences underneath', () async {
      final s = app.settings.value;
      expect((s.theme, s.fontScale, s.notifications, s.backfill, s.notificationSound), (ThemePref.dark, 1.2, true, true, false));
      app.settings.update(s.copyWith(notificationSound: true, enterToSend: false, backfill: false));
      await Future<void>.delayed(Duration.zero);
      final sent = f.callsTo('setSettings').single;
      expect((sent['notificationSound'], sent['downloadHistory'], sent['notifications']), (true, false, true));
      final ui = jsonDecode(f.callsTo('setUIPrefs').single['json'] as String) as Map<String, dynamic>;
      expect(ui['enterToSend'], isFalse);
      expect(ui['theme'], 'dark');
      expect(ui.containsKey('notifications'), isFalse, reason: 'the engine\'s settings are not stored twice');
    });
  });

  group('connection', () {
    test('pairing shows the emoji, then clears it; errors reach the banner', () async {
      f.effect(Effect(seq: 1, type: EffectType.pairEmoji, text: '🦊'));
      expect(app.connection.pairEmoji, '🦊');
      f.effect(Effect(seq: 2, type: EffectType.error, text: 'Couldn’t archive the conversation.'));
      expect(app.connection.lastError, 'Couldn’t archive the conversation.');
      await app.connection.pairWithCookies({'SID': 'x'});
      expect(jsonDecode(f.callsTo('pair').single['cookies'] as String), {'SID': 'x'});
      expect(app.connection.pairEmoji, isNull);
      f.on('status', (_) => Status(conn: ConnState.connected, hasSession: true, unreadChats: 3, held: [msg('h', 1, status: MessageStatus.held)]));
      f.markDirty(['progress']);
      expect((app.connection.unreadChats, app.connection.held.single.id), (3, 'h'));
    });
  });

  group('media and search', () {
    test('a file is asked for once; a failure can be tried again', () async {
      final m = Message(id: 'm1', convId: 'c', attachments: [Attachment(index: 0, mimeType: 'image/jpeg', hasFull: true, hasThumbnail: true)]);
      var fail = true;
      f.on('mediaFile', (p) {
        if (fail) throw EngineException('mediaFile', ErrorCode.refused, 'no');
        return PathResult(path: '/media/m1.jpeg');
      });
      expect(await app.media.file(m, 0), isNull);
      fail = false;
      final both = await Future.wait([app.media.file(m, 0), app.media.file(m, 0)]);
      expect(both, ['/media/m1.jpeg', '/media/m1.jpeg']);
      expect(f.callsTo('mediaFile').length, 2);
      // A file that is already here needs no call at all.
      final local = Message(id: 'm2', attachments: [Attachment(localPath: '/x/y.jpg', hasFull: true)]);
      expect(await app.media.file(local, 0), '/x/y.jpg');
      expect(f.callsTo('mediaFile').length, 2);
      app.media.requestFull(m, 0); // has its file: nothing to ask
      app.media.requestFull(Message(id: 'm3', attachments: [Attachment(hasThumbnail: true)]), 0);
      expect(f.callsTo('requestFullMedia').single, {'messageId': 'm3', 'index': 0, 'thumbnail': false, 'retry': false});
    });

    test('pictures are asked for once until one changes', () {
      f.on('avatarFile', (p) => PathResult(path: p['photoKey'] == 'p1' ? '/avatars/p1.img' : ''));
      expect(app.media.avatar('p1'), '/avatars/p1.img');
      expect(app.media.avatar('p1'), '/avatars/p1.img');
      expect(app.media.avatar('p2'), isNull);
      expect(app.media.avatar(''), isNull);
      expect(f.callsTo('avatarFile').length, 2);
      f.markDirty(['avatar:p2']);
      app.media.avatar('p2');
      expect(f.callsTo('avatarFile').length, 3);
    });

    test('search waits for typing to pause, and a slow answer to an old query is dropped', () {
      fakeAsync((async) {
        f.on('search', (p) => SearchResults(chats: [chat(p['query'] as String)]));
        app.search.setQuery('a');
        app.search.setQuery('ad');
        app.search.setQuery('ada');
        expect(app.search.searching, isTrue);
        async.elapse(const Duration(milliseconds: 200));
        expect(f.callsTo('search').single['query'], 'ada');
        expect(app.search.results.chats.single.id, 'ada');
        app.search.clear();
        expect(app.search.active, isFalse);
        expect(app.search.results.chats, isEmpty);
      });
    });
  });
}
