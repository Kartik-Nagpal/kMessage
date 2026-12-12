// How the classic UI's widgets reach the stores.
//
// A widget writes `final s = Scope.of(context);` and reads what it shows:
// `s.conversations`, `s.settings.theme`, `s.conn`. Each read notes which
// store it came from, and the widget is rebuilt when that store changes and
// only then: a row of the chat list isn't rebuilt because the connection
// state changed, and nothing is rebuilt for a store the widget never read.
// (`Scope.read(context)` is the same without the noting, for callbacks.)
//
// This is the classic UI's own convenience. The stores (lib/stores) are
// plain listenables and can be used directly.
import 'package:cupertino_ui/cupertino_ui.dart';

import '../../services/audio_playback.dart';
import '../../services/device_conditions.dart';
import '../../services/voice_recorder.dart';
import '../../app/app_scope.dart';
import '../../stores/app.dart';

// (ChatList is also the name of this UI's chat list widget.)
export '../../stores/app.dart' hide ChatList;

class _Conn extends InheritedNotifier<ConnectionStore> {
  const _Conn({required super.notifier, required super.child});
}

class _Chats extends InheritedNotifier<ChatListStore> {
  const _Chats({required super.notifier, required super.child});
}

class _Nav extends InheritedNotifier<NavStore> {
  const _Nav({required super.notifier, required super.child});
}

class _Settings extends InheritedNotifier<SettingsStore> {
  const _Settings({required super.notifier, required super.child});
}

class _Cond extends InheritedNotifier<DeviceConditions> {
  const _Cond({required super.notifier, required super.child});
}

/// Puts the stores above the classic UI's widgets.
class ScopeHost extends StatelessWidget {
  const ScopeHost({super.key, required this.app, required this.child});
  final App app;
  final Widget child;

  @override
  Widget build(BuildContext context) => AppScope(
        app: app,
        child: _Conn(
          notifier: app.connection,
          child: _Chats(
            notifier: app.chats,
            child: _Nav(
              notifier: app.nav,
              child: _Settings(notifier: app.settings, child: _Cond(notifier: app.conditions, child: child)),
            ),
          ),
        ),
      );
}

class Scope {
  Scope._(this._context, this.app, this._listen);

  final BuildContext _context;
  final App app;
  final bool _listen;

  /// For a build method: what is read is watched.
  static Scope of(BuildContext context) => Scope._(context, AppScope.of(context), true);

  /// For a callback: nothing is watched.
  static Scope read(BuildContext context) => Scope._(context, AppScope.of(context), false);

  void _watch<T extends InheritedWidget>() {
    if (_listen) _context.dependOnInheritedWidgetOfExactType<T>();
  }

  ConnectionStore get _conn {
    _watch<_Conn>();
    return app.connection;
  }

  ChatListStore get _chats {
    _watch<_Chats>();
    return app.chats;
  }

  NavStore get _nav {
    _watch<_Nav>();
    return app.nav;
  }

  Engine get engine => app.engine;

  // ---- connection ----
  ConnState get conn => _conn.conn;
  bool get hasSession => _conn.hasSession;
  bool get signedOut => _conn.signedOut;
  bool get needsSignIn => _conn.needsSignIn;
  String get sessionStorage => _conn.sessionStorage;
  String get dataDir => _conn.dataDir;
  String? get pairEmoji => _conn.pairEmoji;
  String? get lastError => _conn.lastError;
  bool? get phoneReadReceipts => _conn.phoneReadReceipts;
  bool? get phoneTypingIndicators => _conn.phoneTypingIndicators;
  HistoryProgress get history => _conn.history;
  ImportProgress get import => _conn.import;
  UpdateInfo get update => _conn.status.update;

  /// Scheduled messages waiting for Send Now or Discard.
  List<Message> get overdueScheduled => _conn.held;
  void showError(Object e) => app.connection.showError(e);
  void clearError() => app.connection.clearError();
  Future<void> pair(String cookies) => app.connection.pair(cookies);
  Future<void> pairWithCookies(Map<String, String> cookies) => app.connection.pairWithCookies(cookies);
  Future<void> unpair() => app.connection.unpair();

  /// Sends or discards every scheduled message that is waiting for review.
  Future<void> resolveOverdue({required bool send}) async {
    for (final m in List.of(app.connection.held)) {
      try {
        send ? await engine.sendNow(messageId: m.id) : await engine.discardSend(messageId: m.id);
      } on EngineException catch (e) {
        showError(e);
      }
    }
  }

  // ---- settings and the device ----
  Settings get settings {
    _watch<_Settings>();
    return app.settings.value;
  }

  EngineSettings get engineSettings {
    _watch<_Settings>();
    return app.settings.engineSettings;
  }

  void updateSettings(Settings next) => app.settings.update(next);

  DeviceConditions get conditions {
    _watch<_Cond>();
    return app.conditions;
  }

  AudioPlayback get audio => app.audio;
  VoiceRecorder get recorder => app.recorder;
  MediaStore get media => app.media;
  SearchStore get search => app.search;
  ContactsStore get contacts => app.contacts;

  // ---- chats ----
  List<Chat> get conversations => _chats.conversations;
  List<Chat> get pinnedConversations => _chats.pinnedConversations;
  List<Chat> get archivedConversations => _chats.archivedConversations;
  List<Chat> folderConversationsOf(Folder f) => _chats.folderConversationsOf(f);
  bool isLoading(Folder f) => _chats.isLoading(f);
  Chat? conversation(String id) => _chats.conversation(id);
  bool isPinned(String id) => _chats.isPinned(id);
  bool isMuted(String id) => _chats.isMuted(id);
  bool isUnread(Chat c) => c.unread;
  bool isTyping(String id) => _chats.isTyping(id);
  String? draftPreview(String id) => _chats.draftPreview(id);
  void togglePin(String id) => app.chats.togglePin(id);
  void movePin(String id, int toIndex) => app.chats.movePin(id, toIndex);
  void toggleRead(String id) => app.chats.toggleRead(id);
  void toggleMute(String id) => app.chats.toggleMute(id);
  void markRead(String id) => app.chats.markRead(id);
  Future<void> renameGroup(String id, String name) => app.chats.renameGroup(id, name);
  Future<void> setArchived(String id, bool archived) => app.setArchived(id, archived);
  Future<void> setBlocked(String id, bool blocked, {bool report = false}) => app.setBlocked(id, blocked, report: report);
  Future<void> deleteConversation(String id) => app.deleteConversation(id);
  Future<Chat?> startConversation(List<String> numbers, {String groupName = '', String? text}) =>
      app.startConversation(numbers, groupName: groupName, text: text);

  // ---- navigation ----
  String? get selectedId => _nav.selectedId;
  Folder get folder => _nav.folder;
  bool get showArchived => _nav.showArchived;
  bool get composing => _nav.composing;
  bool get detailsOpen => _nav.detailsOpen;
  bool get atRoot => _nav.atRoot;
  bool get focused => _nav.focused;
  String? get highlightMessageId => _nav.highlightMessageId;
  ShareDraft? get pendingShare => _nav.pendingShare;
  void select(String convId) => app.select(convId);
  void openMessage(String convId, String messageId) => app.openMessage(convId, messageId);
  void setFolder(Folder f) => app.setFolder(f);
  void setShowArchived(bool v) => app.setFolder(v ? Folder.archive : Folder.inbox);
  void setComposing(bool v) => app.nav.setComposing(v);
  void openDetails(String convId) => app.nav.openDetails(convId);
  void closeDetails() => app.nav.closeDetails();
  void goBack() => app.nav.goBack();
  void setPendingShare(ShareDraft? share) => app.nav.setPendingShare(share);
  Future<void> shareTo(String convId) => app.shareTo(convId);

  /// The on-screen order of the current list (for keyboard navigation).
  List<String> get navigationOrder => _chats.navigationOrder(_nav.folder);

  /// The classic phone layout as a stack of panes, root first. Going back
  /// pops them in this order.
  List<String> get paneIds {
    final n = _nav;
    return [
      'list:inbox',
      if (n.folder != Folder.inbox) 'list:archive',
      if (n.folder == Folder.spam) 'list:spam',
      if (n.selectedId != null) 'chat:${n.selectedId}',
      if (n.detailsOpen) 'details:${n.selectedId}',
      if (n.composing) 'compose',
    ];
  }

  // ---- one chat ----
  ThreadStore thread(String convId) => app.threads.of(convId);
  ComposerStore composer(String convId) => app.composers.of(convId);

  /// My participant id in a chat (to tell which reactions are mine).
  String myParticipantId(String convId) {
    for (final p in app.chats.conversation(convId)?.participants ?? const <Participant>[]) {
      if (p.isMe) return p.id;
    }
    return '';
  }

  // ---- the message box ----
  bool canReply(Message m) => m.canReply;
  void setReplyTo(String convId, Message? m) => app.composers.of(convId).setReplyTo(m?.id ?? '');

  /// The message being replied to in a chat's composer, if any.
  Message? replyTo(String convId) {
    final id = app.composers.of(convId).replyToId;
    return id.isEmpty ? null : app.threads.of(convId).message(id);
  }

  List<String> attachments(String convId) => app.composers.of(convId).attachments;
  String draftText(String convId) => app.composers.of(convId).text;
  /// The message box reports its text (it waits for typing to pause itself).
  void setDraftText(String convId, String text) => app.composers.of(convId)
    ..setText(text)
    ..flush();

  /// Sends one file now, without touching what is typed (a voice message
  /// recorded by holding the button).
  Future<void> sendFile(String convId, String path) async {
    final c = app.composers.of(convId);
    await c.addFiles([path]);
    await c.send();
  }
  String? takeComposerPrefill(String convId) => app.composers.of(convId).takePrefill();
  void addAttachmentFiles(String convId, Iterable<String> paths) => app.composers.of(convId).addFiles(paths);
  Future<bool> addAttachmentBytes(String convId, List<int> bytes, {String name = '', String mime = ''}) =>
      app.composers.of(convId).addBytes(bytes, name: name, mime: mime);
  void addAttachmentUrl(String convId, Uri url) => app.composers.of(convId).addUrl(url);

  void removeAttachment(String convId, String path) {
    app.audio.stop(draftAttachment(path).key); // a clip being previewed
    app.composers.of(convId).removeFile(path);
  }

  Future<void> sendDraft(String convId, String text) => app.composers.of(convId).send(text: text);
  Future<void> scheduleDraft(String convId, String text, DateTime at) => app.composers.of(convId).send(text: text, at: at);
  Future<String?> newVoicePath(String convId) => app.composers.of(convId).newVoicePath();
  void discardVoice(String convId, String path) => app.composers.of(convId).discardVoice(path);

  void _run(Future<void> call) => call.catchError((Object e) => showError(e));

  void react(Message m, String emoji) => _run(engine.react(messageId: m.id, emoji: emoji));
  void deleteMessage(Message m) => _run(engine.deleteMessage(messageId: m.id));

  /// Try Again on a message that wasn't delivered.
  void resend(Message m) => _run(engine.retrySend(messageId: m.id));

  /// Delete on a message that is waiting, scheduled or wasn't delivered.
  void discardFailed(Message m) => _run(engine.discardSend(messageId: m.id));
  void sendScheduledNow(Message m) => _run(engine.sendNow(messageId: m.id));
  void cancelScheduled(Message m) => _run(engine.discardSend(messageId: m.id));
  /// Back into the message box, after anything typed there (saved first, so
  /// the engine adds to it instead of losing it).
  void editScheduled(Message m) =>
      _run(app.composers.of(m.convId).flush().then((_) => engine.editScheduled(messageId: m.id)));
  void setTyping(String convId, bool typing) => engine.setTyping(convId: convId, typing: typing).catchError((Object _) {});
}
