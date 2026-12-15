// Everything the widgets work with, in one place: the engine and the stores
// built on it. The stores know nothing of layout; a UI variant (see
// docs/adding-a-ui.md) reads them and calls them, and that is all it needs.
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core_bridge/engine.dart';
import 'chat_list.dart';
import '../services/audio_playback.dart';
import '../services/device_conditions.dart';
import '../services/updater.dart';
import '../services/voice_recorder.dart';
import 'composer.dart';
import 'connection.dart';
import 'contacts.dart';
import 'media.dart';
import 'nav.dart';
import 'search.dart';
import 'settings.dart';
import 'thread.dart';

export '../core_bridge/engine.dart';
export 'chat_list.dart';
export 'composer.dart';
export 'connection.dart';
export 'contacts.dart';
export 'media.dart';
export 'models.dart';
export 'nav.dart';
export 'search.dart';
export 'settings.dart';
export 'thread.dart';

class App {
  App(this.engine, {Status? status, Future<bool> Function(String src, String dst)? grabFrame})
      : connection = ConnectionStore(engine, initial: status),
        settings = SettingsStore(engine),
        nav = NavStore(),
        threads = ThreadStores(engine),
        media = MediaStore(engine, grabFrame: grabFrame),
        search = SearchStore(engine),
        contacts = ContactsStore(engine) {
    chats = ChatListStore(engine, onError: connection.showError);
    composers = ComposerStores(engine, onError: connection.showError);
  }

  final Engine engine;
  final ConnectionStore connection;
  final SettingsStore settings;
  final NavStore nav;
  final ThreadStores threads;
  final MediaStore media;
  final SearchStore search;
  final ContactsStore contacts;
  late final ChatListStore chats;
  late final ComposerStores composers;

  /// The in-chat audio player (voice messages, audio files).
  late final AudioPlayback audio = AudioPlayback();

  /// Installs a downloaded update (set at startup; null in tests that
  /// don't need it).
  Updater? updater;

  /// Installs the update the engine has ready. Returns a message for the
  /// user if it couldn't be done.
  Future<String?> installUpdate() async {
    final why = await (updater?.install(connection.status.update) ?? Future.value('Updates aren’t available in this build.'));
    if (why != null) connection.showError(why);
    return why;
  }

  /// Looks for a newer version now.
  Future<void> checkForUpdate() async {
    try {
      await engine.checkForUpdate();
    } on EngineException catch (e) {
      connection.showError(e);
    }
    connection.refresh();
  }

  /// Records voice messages; swapped out in tests.
  VoiceRecorder recorder = SystemVoiceRecorder();

  /// Longest voice message; recording stops there.
  static const maxVoiceMessage = Duration(minutes: 5);

  /// Whether the device is in a state to download history (Android: on
  /// Wi-Fi and charging). The engine is told whenever it changes.
  late final DeviceConditions conditions = DeviceConditions()..addListener(_onConditions);

  void _onConditions() {
    engine
        .setConditions(historyAllowed: conditions.backfillAllowed, reason: conditions.reason)
        .catchError((Object _) {});
  }

  StreamSubscription<Dirty>? _dirty;
  StreamSubscription<Effect>? _effects;

  /// Reads everything once and starts following the engine's changes.
  void start() {
    settings.refresh();
    connection.refresh();
    chats.refresh();
    _dirty = engine.dirty.listen(_onDirty);
    _effects = engine.effects.listen(connection.onEffect);
    nav.addListener(_report);
    _report();
    conditions.start(); // (does nothing on a computer: history may always download)
  }

  void _onDirty(Dirty d) {
    for (final scope in d.scopes) {
      final colon = scope.indexOf(':');
      final kind = colon < 0 ? scope : scope.substring(0, colon);
      final id = colon < 0 ? '' : scope.substring(colon + 1);
      switch (kind) {
        case 'chats':
          chats.changed();
        case 'status' || 'progress':
          connection.refresh();
        case 'settings':
          settings.refresh();
        case 'thread':
          threads.changed(id);
          if (search.active) unawaited(search.run());
        case 'draft':
          composers.changed(id);
        case 'media':
          media.changed(id);
        case 'avatar':
          media.avatarChanged(id);
        case 'contacts':
          contacts.changed();
      }
    }
  }

  // ---- telling the engine what the user is looking at ----

  bool? _foreground;
  String? _visible;

  /// The engine marks a chat read (and sends a read receipt) only while it
  /// is on screen, so it is told, in order and at once, whenever that
  /// changes.
  void _report() {
    final visible = nav.composing ? '' : (nav.selectedId ?? '');
    if (_foreground == nav.focused && _visible == visible) return;
    _foreground = nav.focused;
    _visible = visible;
    try {
      engine.setPresenceSync(foreground: nav.focused, visibleConvId: visible);
    } on EngineException catch (e) {
      debugPrint('presence: $e');
    }
    threads.closeOthers({if (nav.selectedId != null) nav.selectedId!});
  }

  DateTime _lastActivity = DateTime.fromMillisecondsSinceEpoch(0);

  /// The user touched the app. Only matters while another device has the
  /// phone's attention, and then at most once a second.
  void userActivity() {
    if (connection.conn != ConnState.inactive) return;
    final now = DateTime.now();
    if (now.difference(_lastActivity) < const Duration(seconds: 1)) return;
    _lastActivity = now;
    engine.userActivity().catchError((Object _) {});
  }

  // ---- actions that span stores ----

  /// Opens a chat.
  void select(String convId) => nav.select(convId);

  /// Opens a chat at a message (a search hit), scrolled to it.
  void openMessage(String convId, String messageId) {
    threads.openAt(convId, messageId);
    nav.select(convId, highlight: messageId);
  }

  Future<void> setArchived(String id, bool archived) async {
    if (archived && !nav.showArchived) nav.deselect(id);
    await chats.setArchived(id, archived);
  }

  Future<void> setBlocked(String id, bool blocked, {bool report = false}) async {
    if (blocked && nav.folder != Folder.spam) nav.deselect(id);
    await chats.setBlocked(id, blocked, report: report);
  }

  Future<void> deleteConversation(String id) async {
    nav.deselect(id);
    await chats.deleteConversation(id);
  }

  void setFolder(Folder f) {
    nav.setFolder(f);
    chats.openFolder(f);
  }

  /// Finds or creates the chat with these numbers, opens it, and sends
  /// [text] if given. Null if the phone refused.
  Future<Chat?> startConversation(List<String> numbers, {String groupName = '', String? text}) async {
    try {
      final c = (await engine.startChat(numbers: numbers, groupName: groupName)).chat;
      if (c == null) return null;
      nav.select(c.id);
      if (text != null && text.trim().isNotEmpty) await engine.sendText(convId: c.id, text: text);
      return c;
    } on EngineException catch (e) {
      connection.showError(e);
      return null;
    }
  }

  /// Puts what is waiting to be shared (or the message being forwarded)
  /// into a chat's composer and opens the chat.
  Future<void> shareTo(String convId) async {
    final share = nav.pendingShare;
    nav.setPendingShare(null);
    if (share != null) {
      final composer = composers.of(convId);
      try {
        if (share.forwardMessageId.isNotEmpty) {
          await engine.forward(messageId: share.forwardMessageId, toConvId: convId);
        } else {
          await composer.addFiles(share.paths);
          if (share.text.isNotEmpty) {
            await composer.flush();
            final had = composer.text;
            await engine.setDraft(
                convId: convId, text: had.trim().isEmpty ? share.text : '$had\n${share.text}', replyToId: composer.replyToId);
          }
        }
      } on EngineException catch (e) {
        connection.showError(e);
      }
      composer.refresh(prefill: true);
    }
    nav.select(convId);
  }

  void dispose() {
    _dirty?.cancel();
    _effects?.cancel();
    nav.removeListener(_report);
    conditions.dispose();
  }
}
