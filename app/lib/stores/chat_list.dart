// The lists of chats: the inbox with its pins, the archive, spam.
//
// Everything shown is read from the engine's database (a synchronous read,
// so a list can be drawn in the frame it is asked for) and read again when
// the engine says "chats" changed. Nothing is kept here that the engine
// doesn't have: an action is a request to the engine, and the list changes
// when the engine has stored it, which is at once.
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core_bridge/engine.dart';

class ChatListStore extends ChangeNotifier {
  ChatListStore(this.engine, {required this.onError});

  final Engine engine;
  final void Function(Object) onError;

  static const maxPins = 9;

  final _lists = <Folder, ChatList>{};
  final _byId = <String, Chat>{};

  /// Folders other than the inbox that have been opened (and so are read).
  final _open = <Folder>{};

  ChatList _list(Folder f) => _lists[f] ?? ChatList(folder: f);

  /// The inbox without its pinned chats, newest first.
  List<Chat> get conversations => _list(Folder.inbox).chats;

  /// The pinned chats, in this device's order.
  List<Chat> get pinnedConversations => _list(Folder.inbox).pinned;
  List<Chat> get archivedConversations => _list(Folder.archive).chats;
  List<Chat> get blockedConversations => _list(Folder.spam).chats;

  /// A folder's chats other than the inbox's.
  List<Chat> folderConversationsOf(Folder f) => f == Folder.spam ? blockedConversations : archivedConversations;

  bool isLoading(Folder f) => _list(f).loading;

  /// A chat by id: from a list if it is in one that is loaded, else asked for.
  Chat? conversation(String id) {
    final known = _byId[id];
    if (known != null) return known;
    try {
      final c = engine.chatSync(convId: id).chat;
      if (c != null) _byId[id] = c;
      return c;
    } on EngineException {
      return null;
    }
  }

  bool isPinned(String id) => _byId[id]?.pinned ?? false;
  bool isMuted(String id) => _byId[id]?.muted ?? false;
  bool isUnread(Chat c) => c.unread;
  bool isTyping(String id) => _byId[id]?.typing ?? false;

  /// What the chat's row shows in place of its last message, or null.
  String? draftPreview(String id) {
    final p = _byId[id]?.draftPreview ?? '';
    return p.isEmpty ? null : p;
  }

  /// The on-screen order of a folder's chats (for keyboard navigation).
  List<String> navigationOrder(Folder f) => f != Folder.inbox
      ? [for (final c in folderConversationsOf(f)) c.id]
      : [for (final c in pinnedConversations) c.id, for (final c in conversations) c.id];

  var _scheduled = false;

  /// Reads the lists again, once for everything that changed in this turn
  /// (the engine already merges what changes while the app is busy).
  void changed() {
    if (_scheduled) return;
    _scheduled = true;
    scheduleMicrotask(() {
      if (_scheduled) refresh();
    });
  }

  /// Reads the lists now.
  void refresh() {
    _scheduled = false;
    try {
      _byId.clear();
      for (final f in [Folder.inbox, ..._open]) {
        final l = _lists[f] = engine.chatListSync(folder: f);
        for (final c in l.pinned) {
          _byId[c.id] = c;
        }
        for (final c in l.chats) {
          _byId[c.id] = c;
        }
      }
      notifyListeners();
    } on EngineException catch (e) {
      debugPrint('chat list: $e');
    }
  }

  /// A folder other than the inbox was opened: show what is stored and read
  /// it from the phone again.
  void openFolder(Folder f) {
    if (f == Folder.inbox) return;
    _open.add(f);
    refresh();
    _run(engine.refreshFolder(on: f == Folder.spam));
  }

  /// Makes a folder's stored chats available without asking the phone
  /// (the chat picker searches the archive whether or not it was opened).
  void loadStored(Folder f) {
    if (f == Folder.inbox || !_open.add(f)) return;
    refresh();
  }

  void _run(Future<void> call) {
    call.catchError((Object e) => onError(e));
  }

  void togglePin(String id) => _run(engine.setPinned(convId: id, on: !isPinned(id)));
  void movePin(String id, int toIndex) => _run(engine.movePin(convId: id, toIndex: toIndex));

  /// Read becomes unread and the other way round, here and on the phone.
  void toggleRead(String id) {
    final c = conversation(id);
    if (c != null) _run(engine.setRead(convId: id, on: c.unread));
  }

  void markRead(String id) => _run(engine.setRead(convId: id, on: true));
  void toggleMute(String id) => _run(engine.setMuted(convId: id, on: !isMuted(id)));
  Future<void> setArchived(String id, bool archived) => _try(engine.setArchived(convId: id, on: archived));
  Future<void> setBlocked(String id, bool blocked, {bool report = false}) =>
      _try(engine.setBlocked(convId: id, blocked: blocked, report: report));
  Future<void> deleteConversation(String id) => _try(engine.deleteChat(convId: id));
  Future<void> renameGroup(String id, String name) => _try(engine.renameGroup(convId: id, name: name));

  Future<void> _try(Future<void> call) async {
    try {
      await call;
    } on EngineException catch (e) {
      onError(e);
    }
  }

  @override
  void dispose() {
    _scheduled = false;
    super.dispose();
  }
}
