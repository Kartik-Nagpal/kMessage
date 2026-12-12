// The one harness widget tests use: a small world (chats, messages, drafts)
// behind the fake engine, answering the calls the way the real engine does,
// and a way to put a UI variant's widgets on screen above it.
//
// It is deliberately simple: what a call changes here is what the widgets
// need to see change. How the real engine decides things is tested in Go
// (core/engine); the calls themselves are checked end to end in
// test/integration.
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/services/voice_recorder.dart';
import 'package:kmessage/stores/app.dart';
import 'package:kmessage/ui/classic/scope.dart' show ScopeHost;

import 'fake_engine.dart';

export 'package:kmessage/stores/app.dart';

export 'fake_engine.dart';

/// A chat for tests, [minutesAgo] old.
Chat chat(
  String id, {
  String? name,
  int minutesAgo = 0,
  bool unread = false,
  bool pinned = false,
  bool muted = false,
  bool archived = false,
  bool blocked = false,
  bool group = false,
  bool rcs = true,
  bool readOnly = false,
  String preview = '',
  List<Participant>? participants,
}) =>
    Chat(
      id: id,
      name: name ?? 'Person $id',
      isGroup: group,
      isRcs: rcs,
      unread: unread,
      pinned: pinned,
      muted: muted,
      archived: archived,
      blocked: blocked,
      readOnly: readOnly,
      preview: preview,
      lastMessageAt: DateTime.now().subtract(Duration(minutes: minutesAgo)),
      participants: participants ??
          [
            Participant(id: 'me', name: 'Me', isMe: true),
            Participant(id: 'p-$id', name: name ?? 'Person $id', fullName: name ?? 'Person $id', number: '+1555$id'),
          ],
    );

/// A message for tests, [minutesAgo] old.
Message msg(
  String id,
  String convId, {
  String text = '',
  int minutesAgo = 0,
  bool fromMe = false,
  MessageStatus? status,
  List<Attachment> attachments = const [],
  List<Reaction> reactions = const [],
  String replyToId = '',
  Transport transport = Transport.rcs,
  bool canReply = true,
  String senderId = '',
  String senderName = '',
}) =>
    Message(
      id: id,
      convId: convId,
      key: id,
      text: text,
      at: DateTime.now().subtract(Duration(minutes: minutesAgo)),
      fromMe: fromMe,
      senderId: senderId.isEmpty ? (fromMe ? 'me' : 'p-$convId') : senderId,
      senderName: senderName,
      status: status ?? (fromMe ? MessageStatus.delivered : MessageStatus.received),
      attachments: attachments,
      reactions: reactions,
      replyToId: replyToId,
      transport: transport,
      canReply: canReply,
      rev: 1,
    );

/// A recorder that records nothing, for tests of the message box.
class FakeRecorder implements VoiceRecorder {
  String? unavailableBecause;
  bool recording = false;
  bool result = true;
  String? path;

  /// What was asked of it, in order: start, stop, cancel.
  final log = <String>[];

  @override
  Future<String?> unavailable() async => unavailableBecause;
  @override
  Future<void> start(String path) async {
    log.add('start');
    this.path = path;
    recording = true;
  }

  @override
  Stream<double> get level => const Stream.empty();
  @override
  Future<bool> stop() async {
    log.add('stop');
    recording = false;
    return result;
  }

  @override
  Future<void> cancel() async {
    log.add('cancel');
    recording = false;
  }
  @override
  Future<void> dispose() async {}
}

class World {
  World({List<Chat> chats = const [], Map<String, List<Message>> messages = const {}, this.hasSession = true}) {
    this.chats.addAll(chats);
    for (final e in messages.entries) {
      this.messages[e.key] = [...e.value]..sort((a, b) => b.at.compareTo(a.at));
    }
    _wire();
    app = App(f.engine)..recorder = recorder;
  }

  final f = FakeTransport();
  late final App app;
  final recorder = FakeRecorder();

  final chats = <Chat>[];

  /// Per chat, newest first.
  final messages = <String, List<Message>>{};
  final pending = <String, List<Message>>{};
  final scheduled = <String, List<Message>>{};
  final drafts = <String, Draft>{};
  final pins = <String>[];
  var settings = EngineSettings(
      notifications: true, notificationPreview: true, notificationSound: true, sendTypingIndicators: true, downloadHistory: true);
  var uiPrefs = '{}';
  var conn = ConnState.connected;
  bool hasSession;
  bool signedOut = false;
  var history = HistoryProgress(phase: HistoryPhase.idle);
  final held = <Message>[];
  PhoneSettings? phone;
  var _rev = 10;
  var _seq = 0;

  Chat? chatOf(String id) => chats.where((c) => c.id == id).firstOrNull;

  /// Replaces a chat with a changed copy and tells the app.
  void update(String id, Chat Function(Chat) change) {
    final i = chats.indexWhere((c) => c.id == id);
    chats[i] = change(chats[i]);
    f.markDirty(['chats']);
  }

  static Chat _copy(Chat c,
          {bool? unread, bool? pinned, bool? muted, bool? archived, bool? blocked, String? name, bool? typing, String? draftPreview}) =>
      Chat(
        id: c.id,
        name: name ?? c.name,
        isGroup: c.isGroup,
        isRcs: c.isRcs,
        unread: unread ?? c.unread,
        muted: muted ?? c.muted,
        pinned: pinned ?? c.pinned,
        archived: archived ?? c.archived,
        blocked: blocked ?? c.blocked,
        readOnly: c.readOnly,
        lastMessageAt: c.lastMessageAt,
        lastMessageId: c.lastMessageId,
        preview: c.preview,
        previewFromMe: c.previewFromMe,
        draftPreview: draftPreview ?? c.draftPreview,
        typing: typing ?? c.typing,
        avatarColor: c.avatarColor,
        photoKey: c.photoKey,
        participants: c.participants,
      );

  void set(String id,
          {bool? unread, bool? pinned, bool? muted, bool? archived, bool? blocked, String? name, bool? typing, String? draftPreview}) =>
      update(
          id,
          (c) => _copy(c,
              unread: unread,
              pinned: pinned,
              muted: muted,
              archived: archived,
              blocked: blocked,
              name: name,
              typing: typing,
              draftPreview: draftPreview));

  /// A message arrives (or changes), as the engine would report it.
  void receive(Message m) {
    final list = messages.putIfAbsent(m.convId, () => []);
    list.removeWhere((x) => x.id == m.id);
    final stamped = _stamp(m);
    list
      ..add(stamped)
      ..sort((a, b) => b.at.compareTo(a.at));
    f.markDirty(['thread:${m.convId}', 'chats']);
  }

  Message _stamp(Message m) => Message(
        id: m.id,
        convId: m.convId,
        key: m.key,
        senderId: m.senderId,
        senderName: m.senderName,
        fromMe: m.fromMe,
        at: m.at,
        text: m.text,
        subject: m.subject,
        attachments: m.attachments,
        reactions: m.reactions,
        replyToId: m.replyToId,
        status: m.status,
        transport: m.transport,
        e2ee: m.e2ee,
        local: m.local,
        sendAt: m.sendAt,
        error: m.error,
        canReply: m.canReply,
        rev: ++_rev,
      );

  Status get status => Status(
        conn: conn,
        hasSession: hasSession,
        signedOut: signedOut,
        sessionStorage: 'keyring',
        dataDir: '/data',
        open: true,
        history: history,
        phone: phone,
        held: held,
        unreadChats: chats.where((c) => c.unread && !c.muted && !c.archived && !c.blocked).length,
      );

  void setConn(ConnState c) {
    conn = c;
    f.markDirty(['status']);
  }

  Draft _draft(String id) => drafts[id] ?? Draft(convId: id);

  void _wire() {
    f.on('status', (_) => status);
    f.on('settings', (_) => settings);
    f.on('uiPrefs', (_) => UIPrefs(json: uiPrefs));
    f.on('setSettings', (p) {
      settings = EngineSettings.fromJson(p);
      return null;
    });
    f.on('setUIPrefs', (p) {
      uiPrefs = p['json'] as String;
      return null;
    });
    f.on('chatList', (p) {
      final folder = Folder.parse(p['folder']);
      bool inFolder(Chat c) => switch (folder) {
            Folder.archive => c.archived && !c.blocked,
            Folder.spam => c.blocked,
            _ => !c.archived && !c.blocked,
          };
      final all = chats.where(inFolder).toList()..sort((a, b) => b.lastMessageAt.compareTo(a.lastMessageAt));
      if (folder != Folder.inbox) return ChatList(folder: folder, chats: all);
      final pinnedIds = [...pins, for (final c in all) if (c.pinned && !pins.contains(c.id)) c.id];
      return ChatList(
        folder: folder,
        pinned: [for (final id in pinnedIds) if (chats.where((c) => c.id == id).firstOrNull case final c?) _copy(c, pinned: true)],
        chats: [for (final c in all) if (!pinnedIds.contains(c.id)) c],
      );
    });
    f.on('chat', (p) => ChatResult(chat: chatOf(p['convId'] as String)));
    f.on('setPinned', (p) {
      final id = p['convId'] as String;
      if (p['on'] == true) {
        if (pins.length >= 9) throw EngineException('setPinned', ErrorCode.limit, 'You can pin up to 9 conversations.');
        pins.add(id);
      } else {
        pins.remove(id);
        final i = chats.indexWhere((c) => c.id == id);
        if (i >= 0) chats[i] = _copy(chats[i], pinned: false);
      }
      f.markDirty(['chats']);
      return null;
    });
    f.on('movePin', (p) {
      final id = p['convId'] as String;
      if (pins.remove(id)) pins.insert((p['toIndex'] as int).clamp(0, pins.length), id);
      f.markDirty(['chats']);
      return null;
    });
    f.on('setRead', (p) {
      set(p['convId'] as String, unread: p['on'] != true);
      return null;
    });
    f.on('setMuted', (p) {
      set(p['convId'] as String, muted: p['on'] == true);
      return null;
    });
    f.on('setArchived', (p) {
      set(p['convId'] as String, archived: p['on'] == true);
      return null;
    });
    f.on('setBlocked', (p) {
      pins.remove(p['convId']);
      set(p['convId'] as String, blocked: p['blocked'] == true);
      return null;
    });
    f.on('deleteChat', (p) {
      chats.removeWhere((c) => c.id == p['convId']);
      pins.remove(p['convId']);
      f.markDirty(['chats']);
      return null;
    });
    f.on('renameGroup', (p) {
      set(p['convId'] as String, name: (p['name'] as String).trim());
      return null;
    });
    f.on('threadWindow', (p) {
      final id = p['convId'] as String;
      final all = messages[id] ?? const <Message>[];
      final limit = (p['limit'] as int?) == 0 ? 100 : p['limit'] as int;
      var from = 0;
      final before = p['before'] as String? ?? '';
      if (before.isNotEmpty) from = all.indexWhere((m) => m.id == before) + 1;
      final page = all.skip(from).take(limit).toList();
      return ThreadWindow(
        convId: id,
        messages: page,
        pending: pending[id] ?? const [],
        scheduled: scheduled[id] ?? const [],
        reachedStart: from + page.length >= all.length,
        reachedEnd: true,
        rev: _rev,
      );
    });
    f.on('threadChanges', (p) {
      final id = p['convId'] as String;
      final since = p['sinceRev'] as int;
      return ThreadChanges(
        convId: id,
        changed: [for (final m in messages[id] ?? const <Message>[]) if (m.rev > since) m],
        pending: pending[id] ?? const [],
        scheduled: scheduled[id] ?? const [],
        rev: _rev,
      );
    });
    f.on('draft', (p) => _draft(p['convId'] as String));
    f.on('setDraft', (p) {
      final id = p['convId'] as String;
      drafts[id] = Draft(convId: id, text: p['text'] as String, attachments: _draft(id).attachments, replyToId: p['replyToId'] as String);
      final text = (p['text'] as String).trim();
      set(id, draftPreview: text);
      return null;
    });
    Draft files(String id, List<String> paths) {
      final d = drafts[id] = Draft(convId: id, text: _draft(id).text, attachments: paths, replyToId: _draft(id).replyToId);
      set(id, draftPreview: d.text.trim().isNotEmpty ? d.text.trim() : (paths.isEmpty ? '' : (paths.length == 1 ? '1 attachment' : '${paths.length} attachments')));
      return d;
    }

    f.on('addDraftFiles', (p) {
      final id = p['convId'] as String;
      return files(id, [..._draft(id).attachments, for (final x in p['paths'] as List) x as String]);
    });
    f.on('addDraftBytes', (p) {
      final id = p['convId'] as String;
      final bytes = base64Decode(p['base64'] as String);
      var name = p['name'] as String;
      final mime = p['mime'] as String;
      if (name.isEmpty) name = mime.startsWith('image/') || mime.isEmpty ? 'Pasted image' : 'Attachment';
      if (!name.contains('.')) name = '$name.${extensionForMime(mime.isEmpty ? 'image/png' : mime)}';
      addedBytes.add((name: name, mime: mime, length: bytes.length));
      return files(id, [..._draft(id).attachments, '/drafts/${++_seq}/$name']);
    });
    f.on('removeDraftFiles', (p) {
      final id = p['convId'] as String;
      final gone = [for (final x in p['paths'] as List) x as String];
      return files(id, [for (final a in _draft(id).attachments) if (!gone.contains(a)) a]);
    });
    f.on('newVoicePath', (p) => PathResult(path: '/drafts/${++_seq}/Voice message.m4a'));
    f.on('sendDraft', (p) {
      final id = p['convId'] as String;
      final d = _draft(id);
      final at = p['sendAt'] == null ? null : DateTime.parse(p['sendAt'] as String);
      final out = [
        for (final path in d.attachments)
          Message(
            id: 'tmp${++_seq}',
            convId: id,
            key: 'tmp$_seq',
            fromMe: true,
            local: true,
            at: DateTime.now(),
            sendAt: at,
            status: at == null ? MessageStatus.sending : MessageStatus.scheduled,
            attachments: [Attachment(name: path.split('/').last, mimeType: mimeForName(path), localPath: path, hasFull: true)],
          ),
        if (d.text.trim().isNotEmpty)
          Message(
            id: 'tmp${++_seq}',
            convId: id,
            key: 'tmp$_seq',
            fromMe: true,
            local: true,
            at: DateTime.now(),
            sendAt: at,
            text: d.text.trim(),
            replyToId: d.replyToId,
            status: at == null ? MessageStatus.sending : MessageStatus.scheduled,
          ),
      ];
      (at == null ? pending : scheduled).putIfAbsent(id, () => []).addAll(out);
      sent.addAll(out);
      drafts.remove(id);
      set(id, draftPreview: '');
      f.markDirty(['thread:$id', 'draft:$id']);
      return null;
    });
    f.on('sendText', (p) {
      final id = p['convId'] as String;
      final m = Message(
          id: 'tmp${++_seq}', convId: id, key: 'tmp$_seq', fromMe: true, local: true, at: DateTime.now(), text: p['text'] as String, status: MessageStatus.sending);
      pending.putIfAbsent(id, () => []).add(m);
      sent.add(m);
      f.markDirty(['thread:$id']);
      return null;
    });
    Message? takeLocal(String id) {
      for (final lists in [pending, scheduled]) {
        for (final e in lists.entries) {
          final i = e.value.indexWhere((m) => m.id == id);
          if (i >= 0) {
            final m = e.value.removeAt(i);
            f.markDirty(['thread:${e.key}']);
            return m;
          }
        }
      }
      final i = held.indexWhere((m) => m.id == id);
      if (i >= 0) {
        f.markDirty(['status']);
        return held.removeAt(i);
      }
      return null;
    }

    f.on('discardSend', (p) {
      takeLocal(p['messageId'] as String);
      return null;
    });
    f.on('retrySend', (p) {
      final m = takeLocal(p['messageId'] as String);
      if (m != null) f.engine.sendText(convId: m.convId, text: m.text);
      return null;
    });
    f.on('sendNow', (p) {
      final m = takeLocal(p['messageId'] as String);
      if (m != null) f.engine.sendText(convId: m.convId, text: m.text);
      return null;
    });
    f.on('editScheduled', (p) {
      final m = takeLocal(p['messageId'] as String);
      if (m == null) return Draft();
      final had = _draft(m.convId);
      final d = drafts[m.convId] = Draft(convId: m.convId, text: had.text.trim().isEmpty ? m.text : '${had.text}\n${m.text}', attachments: had.attachments);
      f.markDirty(['draft:${m.convId}']);
      return d;
    });
    f.on('forward', (p) {
      final to = p['toConvId'] as String;
      final m = messages.values.expand((l) => l).firstWhere((m) => m.id == p['messageId']);
      final had = _draft(to);
      drafts[to] = Draft(
        convId: to,
        text: had.text.trim().isEmpty ? m.text : '${had.text}\n${m.text}',
        attachments: [...had.attachments, for (final a in m.attachments) '/drafts/${++_seq}/${a.name}'],
      );
      return drafts[to];
    });
    f.on('search', (p) {
      final q = (p['query'] as String).toLowerCase();
      final conv = p['convId'] as String;
      return SearchResults(
        chats: conv.isNotEmpty ? const [] : [for (final c in chats) if (c.name.toLowerCase().contains(q)) c],
        messages: [
          for (final e in messages.entries)
            if (conv.isEmpty || conv == e.key)
              for (final m in e.value)
                if (m.text.toLowerCase().contains(q)) SearchHit(message: m, snippet: m.text),
        ],
      );
    });
    f.on('sharedItems', (p) {
      final id = p['convId'] as String;
      final kind = p['kind'] as String;
      final items = <SharedItem>[];
      for (final m in messages[id] ?? const <Message>[]) {
        if (kind == 'links') {
          if (m.text.contains('.') || m.text.contains('@')) items.add(SharedItem(message: m, attachment: -1));
          continue;
        }
        for (final a in m.attachments) {
          final isMedia = a.mimeType.startsWith('image/') || a.mimeType.startsWith('video/');
          if (isMedia == (kind == 'media')) items.add(SharedItem(message: m, attachment: a.index));
        }
      }
      return SharedItems(items: items, complete: historyComplete);
    });
    f.on('contacts', (p) {
      final q = (p['query'] as String).toLowerCase();
      return ContactsResult(contacts: [for (final c in contacts) if (q.isEmpty || c.name.toLowerCase().contains(q) || c.number.contains(q)) c]);
    });
    f.on('startChat', (p) {
      final numbers = [for (final n in p['numbers'] as List) n as String];
      final existing = numbers.length == 1 ? chats.where((c) => c.participants.any((x) => x.number == numbers.first)).firstOrNull : null;
      if (existing != null) return ChatResult(chat: existing);
      final c = chat('new${++_seq}', name: (p['groupName'] as String).isNotEmpty ? p['groupName'] as String : numbers.join(', '), group: numbers.length > 1);
      chats.add(c);
      f.markDirty(['chats']);
      return ChatResult(chat: c);
    });
    f.on('mediaFile', (p) => PathResult(path: mediaPaths['${p['messageId']}/${p['index']}/${p['thumbnail']}'] ?? ''));
    f.on('avatarFile', (p) => PathResult());
    f.on('react', (p) {
      reactions.add((p['messageId'] as String, p['emoji'] as String));
      return null;
    });
    f.on('deleteMessage', (p) {
      for (final e in messages.entries) {
        if (e.value.any((m) => m.id == p['messageId'])) {
          e.value.removeWhere((m) => m.id == p['messageId']);
          f.markDirty(['thread:${e.key}']);
        }
      }
      return null;
    });
  }

  /// Everything handed to the engine to send, in order.
  final sent = <Message>[];
  final addedBytes = <({String name, String mime, int length})>[];
  final reactions = <(String, String)>[];
  final contacts = <Contact>[];

  /// Files "downloaded" for attachments, by 'messageId/index/thumbnail'.
  final mediaPaths = <String, String>{};
  bool historyComplete = true;
}

/// Puts [child] on screen above the stores, in the classic UI's shell.
Future<App> pumpClassic(WidgetTester t, World w, Widget child, {Size size = const Size(1100, 800), double textScale = 1}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  w.app.start();
  addTearDown(w.app.dispose);
  await t.pumpWidget(ScopeHost(
    app: w.app,
    child: CupertinoApp(
      builder: (context, c) => MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)), child: c!),
      home: CupertinoPageScaffold(child: child),
    ),
  ));
  await t.pump();
  return w.app;
}

/// The members the tests use most, straight on the app.
extension TestApp on App {
  String? get selectedId => nav.selectedId;
  bool get composing => nav.composing;
  bool get detailsOpen => nav.detailsOpen;
  Folder get folder => nav.folder;
  void goBack() => nav.goBack();
  void setComposing(bool v) => nav.setComposing(v);
  void openDetails(String id) => nav.openDetails(id);
}

/// Lets the stores take in what the engine just reported (the chat list
/// reads a moment later, so a burst of changes is one read) and redraws.
Future<void> soon(WidgetTester t) async {
  await t.pump();
  await t.pump();
}
