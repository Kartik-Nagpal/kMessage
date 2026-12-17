import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../core_bridge/kcore.dart';
import '../data/db.dart';
import '../data/models.dart';
import '../services/audio_playback.dart';
import '../services/avatars.dart';
import '../services/backfill.dart';
import '../services/device_conditions.dart';
import '../services/notifications.dart';
import '../services/session_policy.dart';
import '../services/timing.dart';
import '../services/video_frame.dart';
import '../services/voice_recorder.dart';
import 'settings.dart';

enum ConnState {
  disconnected,
  connecting,
  connected,
  phoneOffline,
  browserInactive,
  transientError,
  reauthRequired;

  static ConnState parse(String? s) => switch (s) {
        'connecting' => connecting,
        'connected' => connected,
        'phone_offline' => phoneOffline,
        'browser_inactive' => browserInactive,
        'transient_error' => transientError,
        'reauth_required' => reauthRequired,
        _ => disconnected,
      };
}

/// Per-conversation message window held in memory while a chat is open.
class Thread {
  Thread(this.convId);
  final String convId;

  /// Newest first.
  final List<Message> messages = [];
  Map<String, dynamic>? cursor;
  bool loadingMore = false;
  bool reachedStart = false;

  void upsert(Message m) {
    // Replace an optimistic bubble once the phone echoes the real message.
    if (m.tmpId.isNotEmpty) {
      final local = messages.where((x) => x.isLocal && x.tmpId == m.tmpId).firstOrNull;
      if (local != null) {
        messages.remove(local);
        m = Message.keepLocalFiles(m, local);
      }
    }
    final i = messages.indexWhere((x) => x.id == m.id);
    if (i >= 0) {
      messages[i] = Message.keepMedia(m, messages[i]);
    } else {
      messages.add(m);
    }
    messages.sort((a, b) => b.timestamp.compareTo(a.timestamp));
  }

  /// Bulk insert (e.g. thousands of cached rows) with a single sort.
  void addAll(Iterable<Message> msgs) {
    final byId = {for (final m in messages) m.id: m};
    for (final m in msgs) {
      byId[m.id] = m;
    }
    messages
      ..clear()
      ..addAll(byId.values)
      ..sort((a, b) => b.timestamp.compareTo(a.timestamp));
  }
}

class AppState extends ChangeNotifier {
  AppState(this.core, this.db, {required this.hasSession, required this.dataDir}) {
    _sub = core.events.listen(_onEvent);
    final cached = db.conversations();
    for (final c in cached) {
      _convs[c.id] = c;
    }
    _pins.addAll(_loadList('pins'));
    if (db.getKv('local_pins') == null) {
      // Migration: pins made before Google sync existed are kMessage-only
      // unless the cached conversation is pinned on Google's side.
      _localOnlyPins.addAll(_pins.where((id) => !(_convs[id]?.pinned ?? false)));
      _saveList('local_pins', _localOnlyPins);
    } else {
      _localOnlyPins.addAll(_loadList('local_pins'));
    }
    _localUnpins.addAll(_loadList('local_unpins'));
    _localUnread.addAll(_loadList('local_unread'));
    _muted.addAll(_loadList('muted'));
    settings = Settings.fromJson(db.getKv('settings'));
    _loadDrafts();
    _cleanDrafts();
    if (db.getKv('phone_rcs') case final saved?) {
      applyPhoneSettings(jsonDecode(saved) as Map<String, dynamic>, save: false);
    }
    avatars = AvatarCache(
      core: core,
      db: db,
      dir: p.join(dataDir, 'avatars'),
      isConnected: () => conn == ConnState.connected,
      groupUrl: (id) => _convs[id]?.groupAvatarUrl,
    );
    backfill = BackfillWorker(
      core: core,
      db: db,
      dataDir: dataDir,
      isConnected: () => conn == ConnState.connected,
      onConversations: _mergeListed,
    );
  }

  /// Contact and group photos.
  late final AvatarCache avatars;

  /// The in-chat audio player (voice messages, audio files).
  final audio = AudioPlayback();

  /// Records voice messages; swapped out in tests.
  VoiceRecorder recorder = SystemVoiceRecorder();

  /// Longest voice message; recording stops there.
  static const maxVoiceMessage = Duration(minutes: 5);

  /// Where the next voice message is recorded: its own folder under
  /// [draftsDir], like other content that isn't a file yet.
  String newVoicePath() {
    final dir = Directory(p.join(draftsDir, '${DateTime.now().microsecondsSinceEpoch}-${_draftSeq++}'))
      ..createSync(recursive: true);
    return p.join(dir.path, 'Voice message.m4a');
  }

  /// A recording that was cancelled or came out empty.
  void discardVoice(String path) => _deleteDraftFile(path);

  /// Background history download for search (Phase 3).
  late final BackfillWorker backfill;

  void _maybeStartBackfill() {
    if (settings.backfill && hasSession && conn == ConnState.connected && conditions.backfillAllowed) {
      unawaited(backfill.start());
    }
  }

  /// Android: history downloads only on Wi-Fi while charging.
  late final DeviceConditions conditions = DeviceConditions()..addListener(_onConditions);

  void _onConditions() {
    conditions.backfillAllowed ? _maybeStartBackfill() : backfill.stop();
    notifyListeners();
  }

  /// Conversations listed by the backfill (all inbox + archive pages).
  void _mergeListed(List<Conversation> convs) {
    for (final c in convs) {
      _convs[c.id] = c;
    }
    db.upsertConversations(convs);
    mergeGooglePins(convs);
    notifyListeners();
  }

  // ----------------------------------------------------------------- settings

  late Settings settings;

  void updateSettings(Settings next) {
    final toggledBackfill = next.backfill != settings.backfill;
    settings = next;
    if (toggledBackfill) next.backfill ? _maybeStartBackfill() : backfill.stop();
    db.setKv('settings', jsonEncode(next.toJson()));
    notifyListeners();
  }

  /// Whether the window has focus (drives notification suppression).
  bool focused = true;

  final Kcore core;
  final LocalDb db;
  final String dataDir;
  late final StreamSubscription<Map<String, dynamic>> _sub;

  // ------------------------------------------------- local-only state (Phase 2)
  // Google's protocol can't set pins or mark unread, so these live locally.

  static const maxPins = 9; // three rows of the pinned grid
  final List<String> _pins = []; // display order (device-local)
  /// Pins made in kMessage that Google doesn't know about (pin can't be
  /// written to the phone yet), so a Google sync must not remove them.
  final Set<String> _localOnlyPins = {};

  /// Chats pinned on Google but unpinned in kMessage (can't write the unpin
  /// to the phone yet), so a sync must not re-pin them.
  final Set<String> _localUnpins = {};
  final Set<String> _localUnread = {};
  final Set<String> _muted = {}; // the protocol can mute but doesn't report mute state
  final Map<String, Message> _replyTo = {}; // convId -> message being replied to
  final Map<String, Future<String?>> _mediaFiles = {};
  final Map<String, Future<String?>> _videoThumbs = {};
  Future<void> _thumbQueue = Future.value();

  /// Takes a still from a video file; swapped out in tests.
  @visibleForTesting
  Future<bool> Function(String src, String dst) grabFrame = grabVideoFrame;

  /// Videos up to this size download on sight to make their still; bigger
  /// ones wait for a tap. Google Messages sends no thumbnail for videos.
  static const videoAutoDownloadBytes = 25 << 20;

  List<String> _loadList(String key) {
    final raw = db.getKv(key);
    if (raw == null) return const [];
    return [for (final v in jsonDecode(raw) as List) v as String];
  }

  void _saveList(String key, Iterable<String> v) => db.setKv(key, jsonEncode(v.toList()));

  List<Conversation> get pinnedConversations =>
      [for (final id in _pins) if (_convs[id] case final c? when !c.deleted) c];

  bool isPinned(String id) => _pins.contains(id);
  bool isMuted(String id) => _muted.contains(id);
  bool isUnread(Conversation c) => c.unread || _localUnread.contains(c.id);
  Message? replyTo(String convId) => _replyTo[convId];

  void togglePin(String id) {
    if (_pins.remove(id)) {
      _localOnlyPins.remove(id);
      if (_convs[id]?.pinned ?? false) _localUnpins.add(id);
    } else {
      _localUnpins.remove(id);
      if (_pins.length >= maxPins) {
        _error('You can pin up to $maxPins conversations');
        return;
      }
      _pins.add(id);
      // TODO(pin-write): call core 'setPinned' once the protocol field is known;
      // until then the pin lives only in kMessage.
      if (!(_convs[id]?.pinned ?? false)) _localOnlyPins.add(id);
    }
    _saveList('pins', _pins);
    _saveList('local_pins', _localOnlyPins);
    _saveList('local_unpins', _localUnpins);
    notifyListeners();
  }

  /// Applies Google's pinned flags: Google decides *which* chats are pinned,
  /// local storage keeps the *order*, newly pinned chats go to the end.
  /// A pin is only removed when the conversation is actually seen with
  /// pinned=false (absence from a capped/inbox-only list proves nothing),
  /// and never for kMessage-only pins.
  @visibleForTesting
  void mergeGooglePins(Iterable<Conversation> seen) {
    var changed = false;
    for (final c in seen) {
      if (c.pinned) {
        _localOnlyPins.remove(c.id);
        if (_localUnpins.contains(c.id)) continue; // user unpinned it here
        if (!_pins.contains(c.id) && !c.deleted) {
          _pins.add(c.id);
          changed = true;
        }
      } else {
        // Google agrees it's unpinned now; the local override is no longer needed.
        if (_localUnpins.remove(c.id)) changed = true;
        if (_pins.contains(c.id) && !_localOnlyPins.contains(c.id)) {
          _pins.remove(c.id);
          changed = true;
        }
      }
    }
    if (changed) {
      _saveList('pins', _pins);
      _saveList('local_pins', _localOnlyPins);
      _saveList('local_unpins', _localUnpins);
    }
  }

  void movePin(String id, int toIndex) {
    if (!_pins.remove(id)) return;
    _pins.insert(toIndex.clamp(0, _pins.length), id);
    _saveList('pins', _pins);
    notifyListeners();
  }

  // Notification actions that arrived before the connection was up (e.g. the
  // tap started the app); run once it connects.
  final Set<String> _deferredReads = {};
  final List<(String, String)> _deferredReplies = [];
  Timer? _deferredTimer;

  /// Marks a chat read up to its latest message (the notification's Mark as
  /// Read). Waits for the connection, and for the chat to be known, if needed.
  void markRead(String id) {
    final c = _convs[id];
    if (c == null || conn != ConnState.connected) {
      _deferredReads.add(id);
      return;
    }
    _deferredReads.remove(id);
    dismissNotification(id);
    if (_localUnread.remove(id)) _saveList('local_unread', _localUnread);
    final t = _threads[id];
    final latest = t?.messages.where((m) => !m.isLocal).firstOrNull;
    final msgId = latest?.id ?? c.lastMessageId;
    if (msgId.isNotEmpty) {
      core.call('markRead', {'convId': id, 'msgId': msgId}).catchError((Object e) {
        _error(e);
        return null;
      });
    }
    if (c.unread) _convs[id] = Conversation({...c.json, 'unread': false});
    notifyListeners();
  }

  /// Sends a notification's inline reply, once connected.
  void replyFromNotification(String convId, String text) {
    if (conn == ConnState.connected) {
      sendText(convId, text);
    } else {
      _deferredReplies.add((convId, text));
    }
  }

  void _runDeferred() {
    for (final (convId, text) in List.of(_deferredReplies)) {
      sendText(convId, text);
    }
    _deferredReplies.clear();
    // The phone replays what we missed just after connecting; give the chats'
    // latest messages a moment to arrive so "read" covers them.
    _deferredTimer?.cancel();
    if (_deferredReads.isEmpty) return;
    _deferredTimer = Timer(const Duration(seconds: 3), () {
      if (conn != ConnState.connected) return;
      for (final id in List.of(_deferredReads)) {
        if (_convs.containsKey(id)) markRead(id);
      }
    });
  }

  /// Swipe right on a row: toggles read/unread. "Unread" is local-only.
  void toggleRead(String id) {
    final c = _convs[id];
    if (c == null) return;
    if (isUnread(c)) {
      dismissNotification(id);
      _localUnread.remove(id);
      _saveList('local_unread', _localUnread);
      if (c.unread) {
        final t = _threads[id];
        final msgId = (t != null && t.messages.isNotEmpty) ? t.messages.first.id : c.lastMessageId;
        if (msgId.isNotEmpty) {
          core.call('markRead', {'convId': id, 'msgId': msgId}).catchError((Object e) {
            _error(e);
            return null;
          });
        }
        _convs[id] = Conversation({...c.json, 'unread': false});
      }
    } else {
      _localUnread.add(id);
      _saveList('local_unread', _localUnread);
    }
    notifyListeners();
  }

  Future<void> toggleMute(String id) async {
    final mute = !_muted.contains(id);
    try {
      await core.call('setMuted', {'convId': id, 'muted': mute});
      mute ? _muted.add(id) : _muted.remove(id);
      _saveList('muted', _muted);
      notifyListeners();
    } on KcoreException catch (e) {
      _error(e);
    }
  }

  Future<void> deleteConversation(String id) async {
    try {
      await core.call('deleteConversation', {'convId': id});
      final c = _convs[id];
      if (c != null) _convs[id] = Conversation({...c.json, 'deleted': true});
      if (_pins.remove(id)) _saveList('pins', _pins);
      if (selectedId == id) selectedId = null;
      notifyListeners();
    } on KcoreException catch (e) {
      _error(e);
    }
  }

  /// Replies only exist on RCS: the phone drops reply metadata for SMS/MMS,
  /// even for an SMS message inside an RCS chat.
  bool canReply(Message m) {
    final c = _convs[m.conversationId];
    return c != null && c.isRcs && !m.isSms && !m.isLocal && !m.isPending && !m.isDeleted && !m.isTombstone;
  }

  void setReplyTo(String convId, Message? m) {
    if (m != null && !canReply(m)) return;
    m == null ? _replyTo.remove(convId) : _replyTo[convId] = m;
    notifyListeners();
  }

  Future<void> setArchived(String id, bool archived) async {
    try {
      await core.call('setArchived', {'convId': id, 'archived': archived});
      final c = _convs[id];
      if (c != null) {
        // Saved here, not left to the phone's update: if that is missed, the
        // chat would be back in its old folder after a restart.
        final moved = _convs[id] = Conversation({...c.json, 'archived': archived});
        db.upsertConversations([moved]);
      }
      if (archived && selectedId == id && !showArchived) selectedId = null;
      notifyListeners();
    } on KcoreException catch (e) {
      _error(e);
    }
  }

  /// My participant id in a conversation (to know which reactions are mine).
  String myParticipantId(String convId) {
    final c = _convs[convId];
    if (c == null) return '';
    for (final p in c.participants) {
      if (p.isMe) return p.id;
    }
    return c.json['outgoingId'] as String? ?? '';
  }

  /// Tapback: toggles my reaction with this emoji (replaces a different one).
  Future<void> react(Message m, String emoji) async {
    final me = myParticipantId(m.conversationId);
    final mine = m.reactions.where((r) => r.participantIds.contains(me)).map((r) => r.emoji).toSet();
    final remove = mine.contains(emoji);
    // Optimistic update.
    final reactions = [
      for (final r in m.reactions)
        if (!r.participantIds.contains(me))
          {'emoji': r.emoji, 'participantIds': r.participantIds}
        else if (r.participantIds.length > 1)
          {'emoji': r.emoji, 'participantIds': [...r.participantIds]..remove(me)},
      if (!remove) {'emoji': emoji, 'participantIds': [me]},
    ];
    _threads[m.conversationId]?.upsert(Message({...m.json, 'reactions': reactions}));
    notifyListeners();
    try {
      await core.call('react', {'convId': m.conversationId, 'msgId': m.id, 'emoji': emoji, 'remove': remove});
    } on KcoreException catch (e) {
      _threads[m.conversationId]?.upsert(m); // roll back
      _error(e);
    }
  }

  Future<void> deleteMessage(Message m) async {
    try {
      await core.call('deleteMessage', {'msgId': m.id});
      _threads[m.conversationId]?.messages.removeWhere((x) => x.id == m.id);
      notifyListeners();
    } on KcoreException catch (e) {
      _error(e);
    }
  }

  /// Sends a file. A "Sending…" bubble with the picture (or file) shows
  /// right away and is replaced when the phone echoes the real message.
  Future<bool> sendFile(String convId, String path) => _sendFile(convId, _pendingFile(convId, path));

  Message _pendingFile(String convId, String path, {String replyToId = ''}) {
    final t = _threadFor(convId);
    final tmpId = newTmpId();
    final m = Message.pending(
        tmpId: tmpId, convId: convId, text: '', media: [Media.local(tmpId, path)], replyToId: replyToId);
    t.upsert(m);
    notifyListeners();
    return m;
  }

  Future<bool> _sendFile(String convId, Message pending) => _deliver(pending);

  /// Hands a "Sending…" bubble to the phone. The bubble already carries the
  /// tmpId the phone will echo, so the echo replaces it whenever it arrives
  /// (before or after this call returns). On failure the bubble turns "Not
  /// Delivered" and is kept (also across restarts) for Try Again.
  Future<bool> _deliver(Message pending) async {
    final convId = pending.conversationId;
    final file = pending.media.firstOrNull?.localPath ?? '';
    try {
      if (!await ensureActive()) throw KcoreException('send', 'kMessage is active on another device');
      await core.call(file.isEmpty ? 'sendText' : 'sendFile', {
        'convId': convId,
        if (file.isEmpty) 'text': pending.text else 'path': file,
        // The type the bubble shows, so the core doesn't guess another.
        if (pending.media.firstOrNull?.mimeType case final mime? when file.isNotEmpty) 'mime': mime,
        'replyToId': pending.replyToId,
        'tmpId': pending.tmpId,
      });
      unawaited(_followUpSend(convId, pending.tmpId));
      return true;
    } on KcoreException catch (e) {
      final t = _threadFor(convId);
      // No bubble left: the echo already replaced it, so it did go out
      // (the phone answered late).
      final i = t.messages.indexWhere((m) => m.isLocal && m.tmpId == pending.tmpId);
      if (i < 0) return true;
      final failed = Message({...pending.json, 'status': 'failed'});
      t.messages[i] = failed;
      db.saveOutbox(failed);
      _error(e);
      notifyListeners();
      return false;
    }
  }

  /// Try Again on a "Not Delivered" bubble: sends it anew (as a new message
  /// at the bottom of the chat).
  Future<bool> resend(Message m) async {
    if (m.status != 'failed' || !m.fromMe) return false;
    final t = _threadFor(m.conversationId);
    var file = m.media.firstOrNull?.localPath ?? '';
    if (!m.isLocal && m.media.isNotEmpty) {
      // A failure the phone reported: the file has to come back from it.
      file = await mediaFile(m.media.first) ?? '';
    }
    if (m.media.isNotEmpty && (file.isEmpty || !File(file).existsSync())) {
      _error('The file is no longer available. Attach it again to resend.');
      return false;
    }
    await discardFailed(m);
    final next = file.isEmpty
        ? Message.pending(tmpId: newTmpId(), convId: m.conversationId, text: m.text, replyToId: m.replyToId)
        : _pendingFile(m.conversationId, file, replyToId: m.replyToId);
    t.upsert(next);
    notifyListeners();
    return _deliver(next);
  }

  /// Delete on a "Not Delivered" bubble.
  Future<void> discardFailed(Message m) async {
    if (!m.isLocal) return deleteMessage(m);
    _threads[m.conversationId]?.messages.removeWhere((x) => x.isLocal && x.tmpId == m.tmpId);
    db.deleteOutbox(m.tmpId);
    notifyListeners();
  }

  // Attachments picked in the composer, per chat, waiting for Send.
  final Map<String, List<String>> _attachments = {};

  List<String> attachments(String convId) => List.unmodifiable(_attachments[convId] ?? const <String>[]);

  void addAttachments(String convId, Iterable<String> paths) {
    final list = _attachments.putIfAbsent(convId, () => []);
    for (final p in paths) {
      if (!list.contains(p)) list.add(p);
    }
    _saveDrafts();
    notifyListeners();
  }

  void removeAttachment(String convId, String path) {
    _attachments[convId]?.remove(path);
    if (_attachments[convId]?.isEmpty ?? false) _attachments.remove(convId);
    audio.stop(draftMediaId(path)); // a clip being previewed
    _deleteDraftFile(path);
    _saveDrafts();
    notifyListeners();
  }

  /// The ID a queued attachment's tile (and the player) knows it by.
  static String draftMediaId(String path) => 'draft-${path.hashCode}';

  // Text typed in a chat's composer but not sent. With [_attachments] it is
  // the chat's draft, kept (kv 'drafts') across chat switches and restarts.
  final Map<String, String> _draftText = {};

  String draftText(String convId) => _draftText[convId] ?? '';

  /// Whether [convId] has unsent text or attachments waiting.
  bool hasDraft(String convId) => _draftText.containsKey(convId) || _attachments.containsKey(convId);

  /// The chat row's preview for a draft, or null without one.
  String? draftPreview(String convId) {
    final text = _draftText[convId]?.trim().replaceAll(RegExp(r'\s+'), ' ') ?? '';
    if (text.isNotEmpty) return text;
    final n = _attachments[convId]?.length ?? 0;
    if (n == 0) return null;
    return n == 1 ? '1 attachment' : '$n attachments';
  }

  /// The composer reports its text (a moment after typing stops, and when it
  /// goes away). [notify] is off while the composer is being disposed.
  void setDraftText(String convId, String text, {bool notify = true}) {
    if (text.trim().isEmpty) text = '';
    if (draftText(convId) == text) return;
    text.isEmpty ? _draftText.remove(convId) : _draftText[convId] = text;
    _saveDrafts();
    if (notify) {
      notifyListeners();
    } else {
      // The chat list still needs to show it, once the tree is unlocked.
      scheduleMicrotask(() {
        if (!_disposed) notifyListeners();
      });
    }
  }

  bool _disposed = false;

  void _saveDrafts() {
    final ids = {..._draftText.keys, ..._attachments.keys};
    db.setKv(
        'drafts',
        jsonEncode({
          for (final id in ids)
            id: {
              'text': ?_draftText[id],
              if (_attachments[id] case final f? when f.isNotEmpty) 'files': f,
            }
        }));
  }

  void _loadDrafts() {
    final raw = db.getKv('drafts');
    if (raw == null) return;
    try {
      for (final e in (jsonDecode(raw) as Map<String, dynamic>).entries) {
        final d = e.value as Map<String, dynamic>;
        final text = d['text'] as String? ?? '';
        if (text.isNotEmpty) _draftText[e.key] = text;
        // A file deleted or moved since then is dropped from the draft.
        final files = [
          for (final f in d['files'] as List? ?? const [])
            if (File(f as String).existsSync()) f
        ];
        if (files.isNotEmpty) _attachments[e.key] = files;
      }
    } on Object catch (e) {
      debugPrint('drafts unreadable: $e');
    }
  }

  /// Where content that isn't a file yet (pasted, dropped from a browser,
  /// inserted by the keyboard, shared from another app) waits to be sent.
  String get draftsDir => p.join(dataDir, 'drafts');

  /// Largest attachment accepted (Google Messages rejects larger uploads).
  static const maxAttachmentBytes = 100 * 1024 * 1024;
  var _draftSeq = 0;

  /// Attaches content given as bytes: saved under [draftsDir] (each in its
  /// own folder, so the name is kept and two "image.png" don't collide),
  /// then added like a picked file. Returns the path, or null if refused.
  Future<String?> addAttachmentBytes(String convId, List<int> bytes, {String name = '', String mime = ''}) async {
    if (bytes.isEmpty) {
      _error('That item is empty, so there is nothing to attach.');
      return null;
    }
    if (bytes.length > maxAttachmentBytes) {
      _error('That file is too large to send (over 100 MB).');
      return null;
    }
    if (mime.isEmpty) mime = sniffImageMime(bytes);
    name = name.split(RegExp(r'[/\\]')).last.trim();
    if (name.isEmpty) name = mime.startsWith('image/') ? 'Pasted image' : 'Attachment';
    if (!name.contains('.') && mime.isNotEmpty) name = '$name.${extensionForMime(mime)}';
    try {
      final dir = Directory(p.join(draftsDir, '${DateTime.now().microsecondsSinceEpoch}-${_draftSeq++}'));
      // Synchronous on purpose: these are pictures of a few MB, and the
      // tray should show the item in the same frame as the paste.
      dir.createSync(recursive: true);
      final f = File(p.join(dir.path, name))..writeAsBytesSync(bytes, flush: true);
      addAttachments(convId, [f.path]);
      return f.path;
    } on FileSystemException catch (e) {
      _error('Couldn’t save the attachment: ${e.message}');
      return null;
    }
  }

  /// Attaches files by path, skipping (with a message) what can't be sent.
  void addAttachmentFiles(String convId, Iterable<String> paths) {
    final ok = <String>[];
    for (final path in paths) {
      final f = File(path);
      if (FileSystemEntity.isDirectorySync(path)) {
        _error('Folders can’t be attached.');
      } else if (!f.existsSync()) {
        _error('Couldn’t read ${p.basename(path)}.');
      } else if (f.lengthSync() == 0) {
        _error('${p.basename(path)} is empty.');
      } else if (f.lengthSync() > maxAttachmentBytes) {
        _error('${p.basename(path)} is too large to send (over 100 MB).');
      } else {
        ok.add(path);
      }
    }
    if (ok.isNotEmpty) addAttachments(convId, ok);
  }

  /// Attaches an image dragged from a web page (the drop carries its URL).
  Future<void> addAttachmentUrl(String convId, Uri url, {HttpClient? client}) async {
    final http = client ?? HttpClient();
    try {
      final res = await (await http.getUrl(url)).close().timeout(const Duration(seconds: 20));
      final type = res.headers.contentType?.mimeType ?? '';
      if (res.statusCode != 200 || !(type.startsWith('image/') || type.startsWith('video/'))) {
        await res.drain<void>();
        _error('That link isn’t a picture or video, so it wasn’t attached.');
        return;
      }
      final bytes = <int>[];
      await for (final chunk in res.timeout(const Duration(seconds: 30))) {
        bytes.addAll(chunk);
        if (bytes.length > maxAttachmentBytes) break;
      }
      final last = url.pathSegments.isEmpty ? '' : url.pathSegments.last;
      await addAttachmentBytes(convId, bytes, name: last.contains('.') ? last : '', mime: type);
    } on Exception catch (e) {
      _error('Couldn’t fetch the dropped picture ($e).');
    } finally {
      if (client == null) http.close();
    }
  }

  void _deleteDraftFile(String path) {
    if (!p.isWithin(draftsDir, path)) return;
    // Still needed by a bubble that is sending or awaiting Try Again.
    final inUse = _threads.values.any((t) => t.messages.any((m) => m.isLocal && m.media.any((x) => x.localPath == path)));
    if (inUse) return;
    try {
      File(path).parent.deleteSync(recursive: true);
    } on FileSystemException catch (_) {}
  }

  /// Startup: drafts left by earlier runs go, except files a failed send
  /// still needs for Try Again.
  void _cleanDrafts() {
    final keep = {
      for (final m in db.outbox())
        for (final x in m.media) x.localPath,
      for (final files in _attachments.values) ...files,
    };
    final dir = Directory(draftsDir);
    if (!dir.existsSync()) return;
    for (final d in dir.listSync()) {
      if (keep.any((k) => p.isWithin(d.path, k))) continue;
      try {
        d.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    }
  }

  /// Text and files handed over by another app (Android's share sheet),
  /// waiting for the user to pick a chat.
  ShareDraft? pendingShare;

  void setPendingShare(ShareDraft? share) {
    pendingShare = (share == null || share.isEmpty) ? null : share;
    notifyListeners();
  }

  /// Forward: fetches the message's files and offers the chat picker, as for
  /// content shared from another app. False (with a message) if a file
  /// couldn't be fetched.
  Future<bool> prepareForward(Message m) async {
    final paths = <String>[];
    for (final media in m.media) {
      final cached = await mediaFile(media);
      if (cached == null || !File(cached).existsSync()) {
        _error('Couldn’t download the attachment to forward it.');
        return false;
      }
      paths.add(_namedCopy(media, cached));
    }
    setPendingShare(ShareDraft(paths: paths, text: m.text, title: 'Forward to…'));
    return pendingShare != null;
  }

  /// The cache names files by ID; a forwarded file goes out under its own
  /// name, with an extension that says what it is.
  String _namedCopy(Media media, String cached) {
    var name = media.name.split(RegExp(r'[/\\]')).last.trim();
    if (name.isEmpty) return cached;
    final kind = media.mimeType.split('/').first;
    if (mimeForName(name).split('/').first != kind && extensionForMime(media.mimeType) != 'bin') {
      name = '$name.${extensionForMime(media.mimeType)}';
    }
    try {
      final dir = Directory(p.join(draftsDir, '${DateTime.now().microsecondsSinceEpoch}-${_draftSeq++}'))
        ..createSync(recursive: true);
      return File(cached).copySync(p.join(dir.path, name)).path;
    } on FileSystemException catch (_) {
      return cached;
    }
  }

  /// Puts the shared content into [convId]'s composer and opens the chat.
  Future<void> shareTo(String convId) async {
    final share = pendingShare;
    pendingShare = null;
    if (share != null) {
      addAttachmentFiles(convId, share.paths);
      if (share.text.isNotEmpty) _composerPrefill[convId] = share.text;
    }
    await select(convId);
  }

  /// The composer's Send: the attachments (in order), then the text. Every
  /// bubble shows at once; files upload one at a time so they arrive in order.
  Future<void> sendDraft(String convId, String text) async {
    final files = _attachments.remove(convId) ?? const <String>[];
    _draftText.remove(convId);
    _saveDrafts();
    // A reply quotes with the first thing sent.
    final reply = files.isEmpty ? '' : (_replyTo.remove(convId)?.id ?? '');
    final pending = [
      for (final (i, f) in files.indexed) _pendingFile(convId, f, replyToId: i == 0 ? reply : '')
    ];
    if (pending.isEmpty) {
      await sendText(convId, text);
      return;
    }
    final caption = text.trim();
    for (final m in pending) {
      await _sendFile(convId, m);
    }
    if (caption.isNotEmpty) await sendText(convId, caption);
  }

  final Set<String> _fullRequested = {};
  Future<void> _fullQueue = Future.value();

  /// Asks the phone (once per session) to upload the full-size file for a
  /// picture it only sent a thumbnail or nothing for. The result arrives as
  /// a message update, which replaces the bubble's media. Requests go out
  /// one at a time so scrolling an old chat doesn't flood the phone.
  void requestFullMedia(String messageId, Media media, {bool retry = false}) {
    final key = '$messageId/${media.actionMessageId}';
    if (media.hasFull || media.actionMessageId.isEmpty || messageId.isEmpty) return;
    if (retry) _fullRequested.remove(key);
    if (conn != ConnState.connected || !_fullRequested.add(key)) return;
    _fullQueue = _fullQueue.then((_) async {
      try {
        await core.call('requestFullMedia', {'msgId': messageId, 'media': media.json});
      } on KcoreException catch (e) {
        _fullRequested.remove(key); // try again on a later rebuild
        debugPrint('full media request failed: $e');
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
  }

  /// Downloads (once) and returns a local path for a media attachment.
  Future<String?> mediaFile(Media media) {
    if (media.localPath.isNotEmpty) return Future.value(media.localPath);
    if (media.id.isEmpty) return Future.value(null);
    return _mediaFiles.putIfAbsent(media.id, () async {
      var ext = media.mimeType.split('/').last.split(';').first.replaceAll(RegExp(r'[^a-z0-9]'), '');
      // Audio is named for what it is: "audio/mp4" saved as .mp4 would be
      // taken for a video when it is played or sent on.
      if (media.isAudio && extensionForMime(media.mimeType) != 'bin') ext = extensionForMime(media.mimeType);
      final safeId = media.id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
      final path = '$dataDir/media/$safeId.${ext.isEmpty ? 'bin' : ext}';
      if (File(path).existsSync()) return path;
      try {
        await core.call('downloadMedia', {'media': media.json, 'path': path});
        return path;
      } on KcoreException catch (e) {
        _mediaFiles.remove(media.id); // allow retry
        debugPrint('media download failed: $e');
        return null;
      }
    });
  }

  /// A still for a video bubble: the phone's thumbnail if it sent one,
  /// otherwise a frame from the video, which this downloads (if it isn't too
  /// big). Stills are made one at a time and kept next to the media.
  Future<String?> videoThumb(Media media) {
    final sent = media.thumbnail;
    if (sent != null) return mediaFile(sent);
    if (!media.hasFull || media.size > videoAutoDownloadBytes) return Future.value(null);
    return _videoThumbs.putIfAbsent(media.id, () {
      final safeId = media.id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
      final path = '$dataDir/media/$safeId.still.jpg';
      if (File(path).existsSync()) return Future.value(path);
      final done = Completer<String?>();
      _thumbQueue = _thumbQueue.then((_) async {
        String? out;
        try {
          final video = await mediaFile(media);
          if (video == null) {
            _videoThumbs.remove(media.id); // download failed: try again on a later rebuild
          } else {
            final tmp = '$path.tmp';
            Directory(p.dirname(path)).createSync(recursive: true);
            if (await grabFrame(video, tmp) && File(tmp).existsSync()) {
              File(tmp).renameSync(path);
              out = path;
            }
          }
        } catch (e) {
          debugPrint('video still failed: $e');
        }
        done.complete(out);
      });
      return done.future;
    });
  }

  bool hasSession;
  ConnState conn = ConnState.disconnected;
  String connDetail = '';
  String? pairEmoji;
  String? lastError;

  final Map<String, Conversation> _convs = {};
  final Map<String, Thread> _threads = {};
  final Map<String, DateTime> _typing = {}; // convId -> typing expiry
  String? selectedId;

  /// Main list: everything not archived, blocked, deleted, or pinned (pins show in the grid).
  List<Conversation> get conversations {
    final list = _convs.values
        .where((c) => !c.archived && !c.blocked && !c.deleted && !_pins.contains(c.id))
        .toList()
      ..sort((a, b) => b.lastMessageAt.compareTo(a.lastMessageAt));
    return list;
  }

  /// Archived chats, newest first (shown in the sidebar's Archived view).
  List<Conversation> get archivedConversations => _sorted((c) => c.archived && !c.blocked && !c.deleted);

  /// Spam and blocked chats (the phone's spam/blocked folder).
  List<Conversation> get blockedConversations => _sorted((c) => c.blocked && !c.deleted);

  List<Conversation> _sorted(bool Function(Conversation) test) =>
      _convs.values.where(test).toList()..sort((a, b) => b.lastMessageAt.compareTo(a.lastMessageAt));

  /// Which list the sidebar shows.
  SidebarFolder folder = SidebarFolder.inbox;
  bool get showArchived => folder == SidebarFolder.archive;
  set showArchived(bool v) => folder = v ? SidebarFolder.archive : SidebarFolder.inbox;

  /// Conversations for the current non-inbox folder view.
  List<Conversation> get folderConversations => folderConversationsOf(folder);

  /// Conversations for a non-inbox folder (the phone layout renders Archived
  /// under Spam, so each pane asks for its own).
  List<Conversation> folderConversationsOf(SidebarFolder f) =>
      f == SidebarFolder.spam ? blockedConversations : archivedConversations;

  final Set<SidebarFolder> _loading = {};
  bool get archiveLoading => _loading.contains(folder);
  bool isLoading(SidebarFolder f) => _loading.contains(f);

  /// Phone navigation: true when the back gesture should leave the app.
  bool get atRoot => !composing && selectedId == null && folder == SidebarFolder.inbox;

  /// Phone navigation as a stack of panes, root first. [goBack] pops them
  /// in this order.
  List<String> get paneIds => [
        'list:inbox',
        if (folder != SidebarFolder.inbox) 'list:archive',
        if (folder == SidebarFolder.spam) 'list:spam',
        if (selectedId != null) 'chat:$selectedId',
        if (detailsOpen) 'details:$selectedId',
        if (composing) 'compose',
      ];

  /// The open chat's details page (people, settings, photos, files, links)
  /// is showing: over the chat on a phone, in its place on desktop.
  bool get detailsOpen => selectedId != null && _detailsId == selectedId && !composing;
  String? _detailsId;

  void openDetails(String convId) {
    if (selectedId != convId) return;
    _detailsId = convId;
    notifyListeners();
  }

  void closeDetails() {
    if (_detailsId == null) return;
    _detailsId = null;
    notifyListeners();
  }

  /// One step back on the phone layout: compose → details → chat → folder → inbox.
  void goBack() {
    if (composing) {
      setComposing(false);
    } else if (detailsOpen) {
      closeDetails();
    } else if (selectedId != null) {
      selectedId = null;
      notifyListeners();
    } else if (folder != SidebarFolder.inbox) {
      setFolder(folder == SidebarFolder.spam ? SidebarFolder.archive : SidebarFolder.inbox);
    }
  }

  void setShowArchived(bool v) => setFolder(v ? SidebarFolder.archive : SidebarFolder.inbox);

  void setFolder(SidebarFolder f) {
    if (folder == f) return;
    folder = f;
    notifyListeners();
    if (f != SidebarFolder.inbox) unawaited(refreshFolder(f));
  }

  Future<void> refreshArchive({int pageSize = 100, int maxChats = 3000}) =>
      refreshFolder(SidebarFolder.archive, pageSize: pageSize, maxChats: maxChats);

  /// Pages through a phone folder (the archive can hold hundreds of chats).
  Future<void> refreshFolder(SidebarFolder f, {int pageSize = 100, int maxChats = 3000}) async {
    if (!_loading.add(f)) return;
    notifyListeners();
    try {
      Object? cursor;
      var total = 0;
      do {
        final res = await core.call('listConversationsPage',
            {'folder': f == SidebarFolder.spam ? 'spam' : 'archive', 'count': pageSize, 'cursor': ?cursor});
        if (res is! Map<String, dynamic>) break;
        final convs = [
          for (final c in (res['conversations'] as List?) ?? const []) Conversation(c as Map<String, dynamic>)
        ];
        for (final c in convs) {
          _convs[c.id] = c;
        }
        db.upsertConversations(convs);
        mergeGooglePins(convs);
        total += convs.length;
        cursor = res['next'];
        notifyListeners();
      } while (cursor != null && total < maxChats);
    } on KcoreException catch (e) {
      _error(e);
    } finally {
      _loading.remove(f);
      notifyListeners();
    }
  }

  /// Renames an RCS group. The phone confirms with a conversation update.
  Future<void> renameGroup(String id, String name) async {
    name = name.trim();
    final c = _convs[id];
    if (name.isEmpty || c == null || name == c.name) return;
    try {
      await core.call('renameGroup', {'convId': id, 'name': name});
      _convs[id] = Conversation({...c.json, 'name': name});
      db.upsertConversations([_convs[id]!]);
      notifyListeners();
    } on KcoreException catch (e) {
      _error(e);
    }
  }

  /// Blocks (optionally reporting spam) or unblocks a conversation.
  Future<void> setBlocked(String id, bool blocked, {bool report = false}) async {
    try {
      await core.call('setBlocked', {'convId': id, 'blocked': blocked, 'report': report});
      final c = _convs[id];
      if (c != null) _convs[id] = Conversation({...c.json, 'blocked': blocked});
      if (blocked && _pins.remove(id)) _saveList('pins', _pins);
      if (blocked && selectedId == id && folder != SidebarFolder.spam) selectedId = null;
      notifyListeners();
    } on KcoreException catch (e) {
      _error(e);
    }
  }

  /// On-screen order of the current sidebar view (for keyboard navigation).
  List<String> get navigationOrder => folder != SidebarFolder.inbox
      ? [for (final c in folderConversations) c.id]
      : [for (final c in pinnedConversations) c.id, for (final c in conversations) c.id];

  Conversation? conversation(String id) => _convs[id];
  Thread? thread(String id) => _threads[id];
  bool isTyping(String convId) => (_typing[convId]?.isAfter(DateTime.now())) ?? false;

  // ---------------------------------------------------------------- lifecycle

  Future<void> connect() async {
    _startScheduler();
    if (!hasSession) return;
    conn = ConnState.connecting;
    notifyListeners();
    try {
      await core.call('connect');
    } on KcoreException catch (e) {
      _error(e);
      return;
    }
    unawaited(_checkSessionStorage());
    // Refresh the conversation list once the session is active.
    unawaited(_refreshWhenConnected());
  }

  /// How the session (the Google sign-in) is kept on this device: 'keyring'
  /// (encrypted with a key held by the system keyring or Android Keystore),
  /// 'file' (a plain file only this user can read), or '' if not known yet.
  String sessionStorage = '';

  static final plainSessionWarning = Platform.isAndroid
      ? 'The Android Keystore couldn’t be used, so your Google sign-in is kept in a plain file in '
          'kMessage’s private storage.'
      : 'This computer has no keyring, so your Google sign-in is kept in a plain file that only your '
          'user account can read. Install a keyring (GNOME Keyring or KWallet) to have it encrypted.';

  Future<void> _checkSessionStorage() async {
    try {
      final st = await core.call('state');
      if (st is! Map) return;
      sessionStorage = st['sessionStorage'] as String? ?? '';
    } on KcoreException catch (_) {
      return;
    }
    // Said once: there is nothing to do about it inside kMessage.
    if (sessionStorage == 'file' && db.getKv('plain_session_warned') == null) {
      db.setKv('plain_session_warned', '1');
      _error(plainSessionWarning);
    }
    notifyListeners();
  }

  Future<void> _refreshWhenConnected() async {
    for (var i = 0; i < 450 && conn != ConnState.connected && !_disposed; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (conn == ConnState.connected && !_disposed) {
      // The newest chats too: the phone answers a short list in about a
      // second, the full one in about three. Both are asked for at once.
      final recent = refreshConversations(count: recentChats);
      final all = refreshConversations();
      await recent;
      timingMark('recent chats refreshed');
      await all;
      timingMark('chats refreshed');
      _maybeStartBackfill();
      unawaited(refreshContacts());
    }
  }

  /// How many of the newest chats the quick refresh asks for.
  static const recentChats = 25;

  final Map<int, Future<bool>> _listing = {};

  /// Reloads the newest [count] inbox chats from the phone; false if it
  /// couldn't (the error is shown). Callers asking for the same list while
  /// one is on its way share it (a background start asks from both the
  /// connect and the catch-up).
  Future<bool> refreshConversations({int count = 150}) =>
      _listing[count] ??= _refreshConversations(count).whenComplete(() {
        _listing.remove(count); // (not returned: whenComplete would wait on it)
      });

  Future<bool> _refreshConversations(int count) async {
    try {
      final res = await core.call('listConversations', {'count': count}) as List?;
      if (_disposed) return false;
      final convs = [for (final c in res ?? const []) Conversation(c as Map<String, dynamic>)];
      for (final c in convs) {
        _dismissIfRead(c, wasUnread: _convs[c.id]?.unread ?? false);
        _convs[c.id] = c;
      }
      db.upsertConversations(convs);
      mergeGooglePins(convs);
      _checkLeftInbox(convs);
      notifyListeners();
      return true;
    } on KcoreException catch (e) {
      _error(e);
      return false;
    }
  }

  final Set<String> _leftInboxChecked = {};

  /// A chat the cache has in the inbox, recent enough to be in the list the
  /// phone just sent, but missing from it: it was archived somewhere else
  /// (Google Messages, another kMessage) and the update never got here.
  /// Reading the archive puts it where it belongs.
  void _checkLeftInbox(List<Conversation> listed) {
    if (listed.length < 2) return;
    final ids = {for (final c in listed) c.id};
    final oldest = listed.map((c) => c.lastMessageAt).reduce((a, b) => a.isBefore(b) ? a : b);
    final gone = [
      for (final c in _convs.values)
        if (!c.archived && !c.blocked && !c.deleted && !ids.contains(c.id) && c.lastMessageAt.isAfter(oldest)) c.id
    ];
    // Once per chat and run: one that was deleted on the phone stays missing.
    if (gone.every(_leftInboxChecked.contains)) return;
    _leftInboxChecked.addAll(gone);
    unawaited(refreshArchive());
  }

  Future<void> pair(String cookiesJson) => _pair(_decodeJson(cookiesJson));

  /// Pairs with cookies captured by the built-in sign-in window. They are
  /// passed straight to the core and not kept here.
  Future<void> pairWithCookies(Map<String, String> cookies) => _pair(cookies);

  /// Google ended this device's session (signed out, cookies expired, the
  /// pairing removed on the phone), as opposed to never having paired. The
  /// pairing screen then says so. Everything local is kept: chats, drafts,
  /// unsent and scheduled messages.
  bool signedOut = false;

  /// Tells the user once per sign-out; swapped out in tests.
  @visibleForTesting
  Future<void> Function() notifySignedOut = Notifier.instance.showSignedOut;
  @visibleForTesting
  Future<void> Function() dismissSignedOut = Notifier.instance.dismissSignedOut;

  /// Present while signed out. Android's notification listener reads it too
  /// (GmListener.paired), so it stops waking kMessage for every message and
  /// leaves Google Messages' own notifications alone until you sign in again.
  File get _signedOutMarker => File(p.join(dataDir, 'needs_reauth'));

  void _onSignedOut() {
    signedOut = true;
    if (_signedOutMarker.existsSync()) return; // already told (an earlier run)
    try {
      _signedOutMarker.createSync(recursive: true);
    } on FileSystemException catch (e) {
      debugPrint('sign-out marker: $e');
    }
    notifySignedOut();
  }

  void _clearSignedOut() {
    final wasOut = signedOut || _signedOutMarker.existsSync();
    signedOut = false;
    if (!wasOut) return;
    try {
      if (_signedOutMarker.existsSync()) _signedOutMarker.deleteSync();
    } on FileSystemException catch (e) {
      debugPrint('sign-out marker: $e');
    }
    dismissSignedOut();
  }

  /// Debug builds only (Settings → Account): acts as if Google had just
  /// signed this device out, to try the recovery without losing the session.
  void simulateSignOut() =>
      _onEvent({'kind': 'state', 'state': 'reauth_required', 'detail': 'simulated sign-out'});

  Future<void> _pair(Object? cookies) async {
    pairEmoji = null;
    lastError = null;
    notifyListeners();
    try {
      await core.call('pair', {'cookies': cookies});
      final again = signedOut;
      hasSession = true;
      unawaited(_checkSessionStorage());
      pairEmoji = null;
      _clearSignedOut();
      notifyListeners();
      // Signed in again: also notify for what arrived while signed out.
      unawaited(_refreshWhenConnected().then((_) => again ? catchUp() : null));
    } on KcoreException catch (e) {
      pairEmoji = null;
      _error(e);
    }
  }

  /// Called when the window regains focus (or the phone app comes back).
  Future<void> onFocus() async {
    session.foreground = true;
    // Back to a window or screen showing a chat: its notification is seen.
    final open = selectedId;
    if (open != null) dismissNotification(open);
    // Coming back to the phone app takes the active session back; a desktop
    // leaves it with the phone until something is sent (session_policy.dart).
    session.touch();
    if (open == null || !hasSession) return;
    if (session.desktop ? conn == ConnState.browserInactive : !await ensureActive()) return;
    // Statuses and messages missed while away (a dozing phone, a bumped
    // session) show up without leaving and re-entering the chat.
    final t = _threads[open];
    if (t != null && selectedId == open) await _fetchLatest(t);
    _markRead(open);
  }

  // ------------------------------------------------------------------ session

  /// Decides when this device takes Google's one active web session.
  late final SessionPolicy session = SessionPolicy(desktop: !Platform.isAndroid, reclaim: reclaimSession);

  /// The user did something (pointer, key): this device should be the live one.
  void userActivity() => session.touch();

  /// Takes the active session. Errors only log: the banner already says
  /// we're inactive, and the next interaction tries again.
  /// One request at a time: every pointer move over a bumped window asks.
  Future<void> reclaimSession() => _reclaiming ??= _reclaim().whenComplete(() => _reclaiming = null);
  Future<void>? _reclaiming;

  Future<void> _reclaim() async {
    if (conn != ConnState.browserInactive) return;
    session.noteReclaim();
    try {
      await core.call('reactivate');
    } on KcoreException catch (e) {
      debugPrint('reclaim failed: $e');
    }
  }

  /// Before anything that needs the phone (send, open a chat): if another
  /// device holds the session, take it and wait until we're live.
  Future<bool> ensureActive({Duration timeout = const Duration(seconds: 8)}) async {
    if (conn != ConnState.browserInactive) return true;
    await reclaimSession();
    final until = DateTime.now().add(timeout);
    while (conn == ConnState.browserInactive && DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return conn != ConnState.browserInactive;
  }

  Future<bool>? _catchingUp;

  /// After a gap (the session was elsewhere, a wake-up): reload the chat
  /// list and the open chat, and notify for messages that arrived meanwhile.
  /// The server replays some of what was missed, but not reliably.
  /// True when everything that arrived was fetched (and notified), so
  /// Google Messages' own notifications for it may go.
  Future<bool> catchUp() => _catchingUp ??= _catchUp().whenComplete(() => _catchingUp = null);

  Future<bool> _catchUp() async {
    if (!hasSession || conn != ConnState.connected) return false;
    final mark = _notifyMark;
    // What arrived is at the top of the list: the short list is enough to
    // notify from, and comes back sooner. The full one follows.
    if (!await refreshConversations(count: recentChats)) return false;
    unawaited(refreshConversations());
    var complete = true;
    final open = selectedId;
    final missed = <Message>[];
    final behind = [
      for (final c in _convs.values)
        if (c.unread && c.lastMessageAt.isAfter(mark) && !c.archived && !c.blocked) c
    ]..sort((a, b) => b.lastMessageAt.compareTo(a.lastMessageAt));
    // Chats past the first 8 aren't fetched: their notifications stay.
    if (behind.length > 8) complete = false;
    // All at once: each is its own round trip to the phone.
    await Future.wait([
      for (final c in behind.take(8))
        if (c.id != open) // fetched below
          () async {
            try {
              final page =
                  await core.call('fetchMessages', {'convId': c.id, 'count': 10}) as Map<String, dynamic>;
              missed.addAll(
                  [for (final m in (page['messages'] as List? ?? const [])) Message(m as Map<String, dynamic>)]);
            } on KcoreException catch (e) {
              debugPrint('catch-up fetch failed: $e');
              complete = false;
            }
          }()
    ]);
    final t = open == null ? null : _threads[open];
    if (t != null) {
      if (!await _fetchLatest(t)) complete = false;
      missed.addAll(t.messages.take(10));
      if (focused) _markRead(t.convId);
    }
    // Oldest first, so each is newer than the mark the one before it left.
    missed.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    for (final m in missed) {
      if (!m.timestamp.isAfter(mark) || m.isLocal) continue;
      _onMessage(m);
      _maybeNotify(m, old: true);
    }
    notifyListeners();
    return complete;
  }

  // ------------------------------------------------------------------ threads

  Future<void> select(String convId) async {
    selectedId = convId;
    composing = false;
    _detailsId = null;
    dismissNotification(convId);
    if (_localUnread.remove(convId)) _saveList('local_unread', _localUnread);
    final draft = _replyTo[convId];
    if (draft != null && !canReply(draft)) _replyTo.remove(convId);
    final t = _threadFor(convId);
    notifyListeners();
    // A desktop without the session shows what it has; the next check (or
    // sending) brings the chat up to date.
    if (session.desktop ? conn == ConnState.browserInactive : !await ensureActive()) return;
    await _fetchLatest(t);
    _markRead(convId);
    // Anything notified while it was opening (a cold start from a tap).
    if (selectedId == convId && focused) {
      _notifiedAt.remove(convId);
      dismissNotification(convId);
    }
  }

  Thread _threadFor(String convId) => _threads.putIfAbsent(convId, () {
        return Thread(convId)
          ..addAll(db.messages(convId)) // instant from cache
          ..addAll(db.outbox(convId)); // sends that failed, awaiting Try Again
      });

  /// Message to scroll to and flash in the open conversation (from search).
  String? highlightMessageId;
  Timer? _highlightTimer;

  /// Opens a chat scrolled to [msgId], loading the history around it from
  /// the local cache.
  Future<void> openMessage(String convId, String msgId, DateTime ts) async {
    final t = _threadFor(convId);
    if (!t.messages.any((m) => m.id == msgId)) {
      final us = ts.microsecondsSinceEpoch;
      t.addAll([...db.messagesSince(convId, us), ...db.messagesBefore(convId, us, limit: 30)]);
      final oldest = t.messages.lastWhere((m) => !m.isLocal, orElse: () => t.messages.last);
      t.cursor = {'lastItemId': oldest.id, 'lastItemTimestamp': oldest.timestamp.microsecondsSinceEpoch};
      t.reachedStart = false;
    }
    highlightMessageId = msgId;
    _highlightTimer?.cancel();
    _highlightTimer = Timer(const Duration(seconds: 3), () {
      highlightMessageId = null;
      notifyListeners();
    });
    await select(convId);
  }

  // ---------------------------------------------------------------- scheduled
  // The protocol can't schedule, so kMessage sends these itself, only while
  // running and connected. Anything that came due long ago (app closed or
  // offline) is never sent silently: it waits in [overdueScheduled] for the
  // user to choose "send now" or "discard".

  /// How late a message may still go out automatically.
  static const scheduleGrace = Duration(minutes: 10);

  late final List<ScheduledMessage> _scheduled = db.scheduled();

  /// When this process started: anything due before it came due while
  /// kMessage wasn't running, so it always waits for review.
  @visibleForTesting
  DateTime startedAt = DateTime.now();
  final Set<int> _overdue = {};
  Timer? _schedTimer;

  List<ScheduledMessage> scheduledFor(String convId) =>
      [for (final m in _scheduled) if (m.convId == convId && !_overdue.contains(m.id)) m];

  List<ScheduledMessage> get overdueScheduled => [for (final m in _scheduled) if (_overdue.contains(m.id)) m];

  void scheduleText(String convId, String text, DateTime at) {
    text = text.trim();
    if (text.isEmpty) return;
    _scheduled
      ..add(db.addScheduled(convId, text, at))
      ..sort((a, b) => a.sendAt.compareTo(b.sendAt));
    notifyListeners();
  }

  final Map<String, String> _composerPrefill = {};

  /// Text to put back in a chat's composer (Edit on a scheduled message).
  String? takeComposerPrefill(String convId) => _composerPrefill.remove(convId);

  void editScheduled(int id) {
    final m = _scheduled.where((m) => m.id == id).firstOrNull;
    if (m == null) return;
    _composerPrefill[m.convId] = m.text;
    cancelScheduled(id);
  }

  /// Sends or discards every overdue scheduled message.
  Future<void> resolveOverdue({required bool send}) async {
    for (final m in overdueScheduled) {
      send ? await sendScheduledNow(m.id) : cancelScheduled(m.id);
    }
  }

  void cancelScheduled(int id) {
    _scheduled.removeWhere((m) => m.id == id);
    _overdue.remove(id);
    db.deleteScheduled(id);
    notifyListeners();
  }

  Future<void> sendScheduledNow(int id) async {
    final m = _scheduled.where((m) => m.id == id).firstOrNull;
    if (m == null) return;
    _scheduled.removeWhere((x) => x.id == id);
    _overdue.remove(id);
    // Another kMessage process may have claimed it already.
    if (!db.claimScheduled(id)) {
      notifyListeners();
      return;
    }
    notifyListeners();
    // A failure leaves a "Not Delivered" bubble in the chat (kept across
    // restarts, see _deliver): its Try Again is the only retry, so the
    // message can't go out twice.
    await sendText(m.convId, m.text);
  }

  /// Sends what is due (within the grace period); flags older items overdue.
  @visibleForTesting
  Future<void> runScheduler({DateTime? now}) async {
    final t = now ?? DateTime.now();
    var changed = false;
    for (final m in List.of(_scheduled)) {
      if (_overdue.contains(m.id) || m.sendAt.isAfter(t)) continue;
      if (m.sendAt.isBefore(startedAt) || t.difference(m.sendAt) > scheduleGrace) {
        _overdue.add(m.id);
        changed = true;
      } else if (conn == ConnState.connected || (conn == ConnState.browserInactive && await ensureActive())) {
        // A due message takes the session even from a passive desktop.
        await sendScheduledNow(m.id);
      }
    }
    if (changed) notifyListeners();
  }

  void _startScheduler() {
    _schedTimer ??= Timer.periodic(const Duration(seconds: 30), (_) {
      runScheduler();
      refreshUnconfirmed();
    });
    unawaited(runScheduler());
  }

  // A send's "Sending…" is cleared by the phone's update ("sent",
  // "delivered"). Those updates are pushed, and the push can be minutes late
  // (measured: sent and answered within 2 s, update 2 min 44 s later, while
  // requests in between were answered at once) or not come at all on a
  // device that lost Google's active slot. A request is always answered. So
  // kMessage asks: a few times right after a send, then every 30 s.

  /// When to ask after a send the phone has accepted, while its bubble still
  /// says "Sending…".
  @visibleForTesting
  List<Duration> sendFollowUps = const [
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 10),
    Duration(seconds: 20),
  ];

  bool _unconfirmed(String convId, String tmpId) =>
      _threads[convId]?.messages.any((m) => m.tmpId == tmpId && (m.isLocal || m.isPending)) ?? false;

  Future<void> _followUpSend(String convId, String tmpId) async {
    // Runs with the scheduler: the app proper, connected at start.
    if (_schedTimer == null) return;
    var waited = Duration.zero;
    for (final at in sendFollowUps) {
      await Future<void>.delayed(at - waited);
      waited = at;
      if (_disposed || !_unconfirmed(convId, tmpId)) return;
      final t = _threads[convId];
      if (t != null) await _refetch(t);
    }
  }

  Future<void> _refetch(Thread thread) async {
    try {
      final page = await core.call('fetchMessages', {'convId': thread.convId, 'count': 20});
      if (page is! Map<String, dynamic> || _disposed) return;
      _applyPage(thread, page, older: false);
    } on KcoreException catch (e) {
      debugPrint('unconfirmed-send refresh failed: $e');
    }
  }

  /// The slower net under [_followUpSend]: every chat with a message of ours
  /// still unconfirmed is fetched again (every 30 s, for up to 10 minutes
  /// after the send).
  Future<void> refreshUnconfirmed({DateTime? now}) async {
    if (conn != ConnState.connected && conn != ConnState.browserInactive) return;
    final t = now ?? DateTime.now();
    for (final thread in _threads.values.toList()) {
      final waiting = thread.messages.any((m) {
        if (!m.fromMe || !m.isPending) return false;
        final age = t.difference(m.timestamp);
        return age > const Duration(seconds: 8) && age < const Duration(minutes: 10);
      });
      if (waiting) await _refetch(thread);
    }
  }

  // ------------------------------------------------------------------ compose

  /// Whether the right pane shows the New Message composer.
  bool composing = false;

  void setComposing(bool v) {
    if (composing == v) return;
    composing = v;
    if (v) unawaited(refreshContacts());
    notifyListeners();
  }

  List<Contact> _phoneContacts = [];
  List<Contact> _topContacts = [];

  /// Phone contacts plus everyone from existing chats, de-duplicated by
  /// number, most recently messaged first.
  List<Contact> get contacts {
    final seen = <String>{};
    final out = <Contact>[];
    void add(Contact c) {
      if (c.number.isEmpty || c.key.isEmpty || !seen.add(c.key)) return;
      out.add(c);
    }

    final convs = _convs.values.where((c) => !c.deleted && !c.blocked).toList()
      ..sort((a, b) => b.lastMessageAt.compareTo(a.lastMessageAt));
    for (final c in convs) {
      for (final p in c.participants) {
        if (!p.isMe && p.number.isNotEmpty) {
          add(Contact(name: p.fullName.isNotEmpty ? p.fullName : p.number, number: p.number, participantId: p.id));
        }
      }
    }
    _phoneContacts.forEach(add);
    return out;
  }

  /// Frequent contacts shown before you type.
  List<Contact> get topContacts => _topContacts.isNotEmpty ? _topContacts : contacts.take(8).toList();

  /// Contacts whose name or number matches [query].
  List<Contact> matchContacts(String query, {int limit = 30}) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return topContacts;
    final digits = q.replaceAll(RegExp(r'[^0-9]'), '');
    return contacts
        .where((c) => c.name.toLowerCase().contains(q) || (digits.length >= 3 && c.key.contains(digits)))
        .take(limit)
        .toList();
  }

  /// Refreshes phone contacts at most daily (cached in kv).
  Future<void> refreshContacts({bool force = false}) async {
    if (_phoneContacts.isEmpty) {
      final raw = db.getKv('contacts');
      if (raw != null) {
        final j = jsonDecode(raw) as Map<String, dynamic>;
        _phoneContacts = [for (final c in j['all'] as List) Contact.fromJson(c as Map<String, dynamic>)];
        _topContacts = [for (final c in j['top'] as List) Contact.fromJson(c as Map<String, dynamic>)];
        final at = DateTime.tryParse(j['at'] as String? ?? '');
        if (!force && at != null && DateTime.now().difference(at) < const Duration(days: 1)) return;
      }
    }
    if (conn != ConnState.connected) return;
    try {
      // Both at once. Future.wait rethrows the first failure as it is (a
      // record's .wait would wrap it in a ParallelWaitError, past the
      // handler below) and keeps the other's from going unhandled.
      final [allRes, topRes] = await Future.wait([core.call('listContacts'), core.call('listTopContacts')]);
      final all = allRes as List? ?? const [];
      final top = topRes as List? ?? const [];
      _phoneContacts = [for (final c in all) Contact.fromJson(c as Map<String, dynamic>)];
      _topContacts = [for (final c in top) Contact.fromJson(c as Map<String, dynamic>)];
      db.setKv(
          'contacts',
          jsonEncode({
            'at': DateTime.now().toIso8601String(),
            'all': [for (final c in _phoneContacts) c.toJson()],
            'top': [for (final c in _topContacts) c.toJson()],
          }));
      notifyListeners();
    } on KcoreException catch (e) {
      debugPrint('contacts refresh failed: ${e.message}');
    }
  }

  /// Opens (or creates) the conversation with [numbers] and selects it.
  /// Two or more numbers create an RCS group named [groupName].
  Future<Conversation?> startConversation(List<String> numbers, {String groupName = '', String? text}) async {
    try {
      final res = await core.call('getOrCreateConversation', {'numbers': numbers, 'name': groupName})
          as Map<String, dynamic>;
      final c = Conversation(res);
      _convs[c.id] = c;
      db.upsertConversations([c]);
      composing = false;
      await select(c.id);
      if (text != null && text.trim().isNotEmpty) await sendText(c.id, text);
      return c;
    } on KcoreException catch (e) {
      _error(e);
      return null;
    }
  }

  // ------------------------------------------------------------------- search

  String _searchKey = '';
  int _searchWrites = -1;
  SearchResults _searchResults = SearchResults.empty;

  /// Chats whose name or participants match, plus full-text message hits
  /// (newest first) from the local index. Cached until the query or the
  /// message table changes.
  SearchResults search(String query) {
    final q = query.trim();
    if (q.isEmpty) return SearchResults.empty;
    if (q == _searchKey && db.messageWrites == _searchWrites) return _searchResults;
    final lower = q.toLowerCase();
    final digits = q.replaceAll(RegExp(r'\D'), '');
    bool matches(Conversation c) =>
        c.name.toLowerCase().contains(lower) ||
        c.participants.any((p) =>
            p.fullName.toLowerCase().contains(lower) ||
            (digits.length >= 3 && p.number.replaceAll(RegExp(r'\D'), '').contains(digits)));
    final convs = _convs.values.where((c) => !c.deleted && matches(c)).toList()
      ..sort((a, b) => b.lastMessageAt.compareTo(a.lastMessageAt));
    // One character matches nearly everything; wait for a second.
    final hits = (q.length < 2 ? const <SearchHit>[] : db.searchMessages(q)).where((h) => !(_convs[h.message.conversationId]?.deleted ?? false)).toList();
    _searchKey = q;
    _searchWrites = db.messageWrites;
    return _searchResults = SearchResults(convs.take(20).toList(), hits);
  }

  Future<bool> _fetchLatest(Thread t) async {
    try {
      final page = await core.call('fetchMessages', {'convId': t.convId, 'count': 50}) as Map<String, dynamic>;
      _applyPage(t, page, older: false);
      return true;
    } on KcoreException catch (e) {
      _error(e);
      return false;
    }
  }

  Future<void> loadOlder(String convId) async {
    final t = _threads[convId];
    if (t == null || t.loadingMore || t.reachedStart) return;
    // Fully downloaded chats page from the local cache (no phone round trip).
    if ((db.backfillRow(convId)?.done ?? false) && t.messages.isNotEmpty) {
      final oldest = t.messages.lastWhere((m) => !m.isLocal, orElse: () => t.messages.last);
      final older = db.messagesBefore(convId, oldest.timestamp.microsecondsSinceEpoch, limit: 100);
      if (older.isNotEmpty) {
        t.addAll(older);
        notifyListeners();
        return;
      }
      t.reachedStart = true;
      notifyListeners();
      return;
    }
    if (t.cursor == null && t.messages.isNotEmpty) {
      // No cursor yet (only cache loaded): build one from the oldest message.
      final oldest = t.messages.lastWhere((m) => !m.isLocal, orElse: () => t.messages.last);
      t.cursor = {'lastItemId': oldest.id, 'lastItemTimestamp': oldest.timestamp.microsecondsSinceEpoch};
    }
    t.loadingMore = true;
    notifyListeners();
    try {
      final page = await core.call('fetchMessages', {'convId': convId, 'count': 50, 'cursor': t.cursor})
          as Map<String, dynamic>;
      _applyPage(t, page, older: true);
    } on KcoreException catch (e) {
      _error(e);
    } finally {
      t.loadingMore = false;
      notifyListeners();
    }
  }

  void _applyPage(Thread t, Map<String, dynamic> page, {required bool older}) {
    final msgs = [for (final m in (page['messages'] as List? ?? const [])) Message(m as Map<String, dynamic>)];
    msgs.forEach(t.upsert);
    db.upsertMessages(msgs);
    final next = page['next'] as Map<String, dynamic>?;
    if (older || t.cursor == null) {
      t.cursor = next;
      t.reachedStart = next == null;
    }
    notifyListeners();
  }

  void _markRead(String convId) {
    final c = _convs[convId];
    final t = _threads[convId];
    if (c == null || t == null || t.messages.isEmpty) return;
    final latest = t.messages.firstWhere((m) => !m.isLocal, orElse: () => t.messages.first);
    if (!c.unread) return;
    core.call('markRead', {'convId': convId, 'msgId': latest.id}).catchError((Object e) {
      _error(e);
      return null;
    });
    _convs[convId] = Conversation({...c.json, 'unread': false});
    notifyListeners();
  }

  /// Sends a message; returns whether the phone accepted it.
  Future<bool> sendText(String convId, String text) async {
    text = text.trim();
    if (text.isEmpty) return false;
    final t = _threads.putIfAbsent(convId, () => Thread(convId));
    final pending = Message.pending(
        tmpId: newTmpId(), convId: convId, text: text, replyToId: _replyTo.remove(convId)?.id ?? '');
    t.upsert(pending);
    notifyListeners();
    return _deliver(pending);
  }

  /// The phone's own RCS settings (Google Messages → RCS chats), as last
  /// reported; null until it has reported them. They can't be changed from
  /// here, so kMessage shows them and goes along with them.
  bool? phoneReadReceipts;
  bool? phoneTypingIndicators;

  /// Takes the core's `settings` event (and the copy saved from last time).
  void applyPhoneSettings(Map<String, dynamic> s, {bool save = true}) {
    if (s['hasRcs'] != true) return;
    final receipts = s['sendReadReceipts'] == true;
    final typing = s['showTypingIndicators'] == true;
    if (receipts == phoneReadReceipts && typing == phoneTypingIndicators) return;
    phoneReadReceipts = receipts;
    phoneTypingIndicators = typing;
    if (save) {
      db.setKv('phone_rcs',
          jsonEncode({'hasRcs': true, 'sendReadReceipts': receipts, 'showTypingIndicators': typing}));
    }
    notifyListeners();
  }

  void setTyping(String convId, bool typing) {
    // Off here, or off on the phone (which then wouldn't show theirs either).
    if (typing && (!settings.sendTypingIndicators || phoneTypingIndicators == false)) return;
    core.call('setTyping', {'convId': convId, 'typing': typing}).catchError((_) => null);
  }

  // ------------------------------------------------------------------- events

  /// When the core last delivered anything (Android wake-ups skip the
  /// reconnect when the connection is evidently alive).
  DateTime lastEventAt = DateTime.fromMillisecondsSinceEpoch(0);

  void _onEvent(Map<String, dynamic> e) {
    lastEventAt = DateTime.now();
    switch (e['kind']) {
      case 'state':
        final was = conn;
        conn = ConnState.parse(e['state'] as String?);
        if (conn == ConnState.browserInactive) {
          // Plain BROWSER_INACTIVE: another client took the session. The
          // _FROM_TIMEOUT / _FROM_INACTIVITY forms: Google retired ours.
          if (was != conn) session.onBumped(byOther: e['detail'] == 'BROWSER_INACTIVE');
        } else {
          session.onActive();
          if (was == ConnState.browserInactive && conn == ConnState.connected) unawaited(catchUp());
        }
        // Reconnects (e.g. after the phone was offline) resume the backfill.
        if (was != ConnState.connected && conn == ConnState.connected) {
          timingMark('connected');
          if (_convs.isNotEmpty) _maybeStartBackfill();
          avatars.resume();
          _runDeferred();
        }
        connDetail = e['detail'] as String? ?? '';
        if (conn == ConnState.reauthRequired) {
          hasSession = false;
          _onSignedOut();
        } else if (conn == ConnState.connected) {
          _clearSignedOut(); // also when it was re-paired some other way (kcli)
        }
      case 'pair_emoji':
        pairEmoji = e['detail'] as String?;
      case 'conversation':
        final c = Conversation(e['conversation'] as Map<String, dynamic>);
        // Read on the phone or another device: drop our notification too.
        _dismissIfRead(c, wasUnread: _convs[c.id]?.unread ?? false);
        _convs[c.id] = c;
        // A chat we were asked to mark read before we knew it.
        if (_deferredReads.contains(c.id) && conn == ConnState.connected && !(_deferredTimer?.isActive ?? false)) {
          scheduleMicrotask(() => markRead(c.id));
        }
        if (c.deleted && _pins.remove(c.id)) {
          _saveList('pins', _pins);
        } else {
          mergeGooglePins([c]);
        }
        db.upsertConversations([c]);
      case 'message':
        final m = Message(e['message'] as Map<String, dynamic>);
        _onMessage(m);
        _maybeNotify(m, old: e['isOld'] == true);
      case 'settings':
        applyPhoneSettings(e['settings'] as Map<String, dynamic>? ?? const {});
        return;
      case 'typing':
        final t = e['typing'] as Map<String, dynamic>;
        final id = t['conversationId'] as String;
        if (t['typing'] == true) {
          _typing[id] = DateTime.now().add(const Duration(seconds: 15));
          Timer(const Duration(seconds: 15, milliseconds: 100), notifyListeners);
        } else {
          _typing.remove(id);
        }
      default:
        return;
    }
    notifyListeners();
  }

  void _onMessage(Message m) {
    // Also clears the outbox row of a send we gave up on (timed out) that
    // went through after all.
    db.upsertMessages([m]);
    final t = _threads[m.conversationId];
    if (t != null) {
      if (m.tmpId.isEmpty && m.fromMe) {
        // Fallback echo match if the phone didn't carry the tmpId through:
        // the oldest sending bubble of the same kind.
        final i = t.messages.lastIndexWhere(
          (x) => x.isLocal && x.isPending && (m.media.isNotEmpty ? x.media.isNotEmpty : x.media.isEmpty && x.text == m.text),
        );
        if (i >= 0) t.messages.removeAt(i);
      }
      t.upsert(m);
    }
    if (!m.fromMe) _typing.remove(m.conversationId);
    final c = _convs[m.conversationId];
    if (c != null && !m.isTombstone && !m.timestamp.isBefore(c.lastMessageAt)) {
      // Only a chat on screen counts as read: one left open in a closed or
      // backgrounded app waits (no read receipt) until you come back to it.
      final open = focused && selectedId == m.conversationId;
      _convs[c.id] = Conversation({
        ...c.json,
        'preview': m.text.isNotEmpty ? m.text : (m.media.isNotEmpty ? m.mediaLabel : c.preview),
        'previewFromMe': m.fromMe,
        'lastMessageAt': m.timestamp.toUtc().toIso8601String(),
        'lastMessageId': m.id,
        'unread': !m.fromMe && !open ? true : c.unread,
      });
      if (open && !m.fromMe) {
        core.call('markRead', {'convId': c.id, 'msgId': m.id}).catchError((_) => null);
      }
    }
  }

  final Set<String> _notified = {};

  /// Shows a notification (replaceable in tests).
  @visibleForTesting
  Future<void> Function(ChatNotice n) notify = Notifier.instance.show;

  /// Removes a chat's notification (replaceable in tests).
  @visibleForTesting
  Future<void> Function(String convId) dismissNotification = Notifier.instance.dismiss;

  /// Newest received-message time already handled (persisted). Messages the
  /// server replays on reconnect come flagged "old"; any of those newer than
  /// this mark arrived while we were offline (e.g. an Android app woken from
  /// the background) and still deserve a notification.
  late DateTime _notifyMark = DateTime.tryParse(db.getKv('notify_mark') ?? '') ?? _initMark();

  DateTime _initMark() {
    final now = DateTime.now().toUtc();
    db.setKv('notify_mark', now.toIso8601String());
    return now;
  }

  /// How long replayed messages are gathered before notifying, so a burst
  /// (after a reconnect or taking the session back) goes out in the order
  /// the messages were sent.
  static const replayWindow = Duration(milliseconds: 400);
  final List<Message> _replayed = [];
  Timer? _replayTimer;

  void _maybeNotify(Message m, {bool old = false}) {
    if (m.fromMe || m.status != 'received') return;
    if (old) {
      _replayed.add(m);
      _replayTimer ??= Timer(replayWindow, _flushReplayed);
      return;
    }
    final unseen = m.timestamp.isAfter(_notifyMark);
    if (unseen) _setNotifyMark(m.timestamp);
    // Not new: a live update to an older message (e.g. a full-size picture
    // the phone uploaded on request). A just-arrived message that raced an
    // even newer one still notifies.
    if (!unseen && DateTime.now().difference(m.timestamp) > const Duration(minutes: 2)) return;
    _notifyFor(m);
  }

  /// Replayed messages newer than the mark arrived while we weren't
  /// listening and still deserve a notification. Each is judged against the
  /// mark as it was before the burst (the server may replay newest first),
  /// and they go out oldest first.
  void _flushReplayed() {
    _replayTimer = null;
    final mark = _notifyMark;
    final batch = List.of(_replayed)..sort((a, b) => a.timestamp.compareTo(b.timestamp));
    _replayed.clear();
    for (final m in batch) {
      if (!m.timestamp.isAfter(mark)) continue;
      if (m.timestamp.isAfter(_notifyMark)) _setNotifyMark(m.timestamp);
      _notifyFor(m);
    }
  }

  void _setNotifyMark(DateTime t) {
    _notifyMark = t.toUtc();
    db.setKv('notify_mark', _notifyMark.toIso8601String());
  }

  /// Newest notified message per chat (this run), to clear the notification
  /// once the chat is reported read.
  final Map<String, DateTime> _notifiedAt = {};

  void _notifyFor(Message m) {
    if (!settings.notifications || m.isTombstone || m.isDeleted) return;
    if (!_notified.add(m.id)) return; // once per message
    if (_muted.contains(m.conversationId)) return;
    if (focused && selectedId == m.conversationId && !settings.notifyWhenFocused) return;
    final c = _convs[m.conversationId];
    final sender = m.senderName.isNotEmpty ? m.senderName : (c?.participantName(m.senderId) ?? '');
    final body = !settings.notificationPreview
        ? 'New message'
        : (m.text.isNotEmpty ? m.text : (m.media.isNotEmpty ? m.mediaLabel : 'New message'));
    final last = _notifiedAt[m.conversationId];
    if (last == null || m.timestamp.isAfter(last)) _notifiedAt[m.conversationId] = m.timestamp;
    notify(ChatNotice(
      convId: m.conversationId,
      messageId: m.id,
      chatName: c?.name ?? (sender.isNotEmpty ? sender : 'New message'),
      sender: sender,
      isGroup: c?.isGroup ?? false,
      body: body,
      at: m.timestamp,
      sound: settings.notificationSound,
    ));
  }

  /// A chat reported read (here, on the phone, on another device): its
  /// notification goes, unless a newer message was notified since.
  void _dismissIfRead(Conversation c, {bool wasUnread = false}) {
    if (c.unread) return;
    final last = _notifiedAt[c.id];
    // Notified this run: only a report that covers that message counts.
    // Otherwise (a notification left by an earlier run): unread → read.
    if (last == null ? wasUnread : !c.lastMessageAt.isBefore(last)) {
      _notifiedAt.remove(c.id);
      dismissNotification(c.id);
    }
  }

  void _error(Object e) {
    var text = e is KcoreException ? e.message : e.toString();
    // Go's wording for a request the phone never answered.
    if (text.contains('context deadline exceeded')) {
      text = conn == ConnState.browserInactive
          ? 'kMessage is active on another device, so that didn’t go through.'
          : 'The phone didn’t answer in time. Check that it’s online and try again.';
    }
    lastError = text;
    debugPrint('kmessage error: $e');
    notifyListeners();
  }

  void showError(String message) => _error(message);

  void clearError() {
    lastError = null;
    notifyListeners();
  }

  Object? _decodeJson(String s) {
    try {
      return jsonDecode(s); // Go side accepts a flat object or a Cookie-Editor array
    } on FormatException {
      throw KcoreException('pair', 'cookies are not valid JSON');
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _sub.cancel();
    audio.dispose();
    recorder.dispose();
    backfill.stop();
    avatars.dispose();
    _deferredTimer?.cancel();
    _highlightTimer?.cancel();
    _schedTimer?.cancel();
    _replayTimer?.cancel();
    session.dispose();
    super.dispose();
  }
}

/// Content shared into kMessage from another app.
class ShareDraft {
  const ShareDraft({this.paths = const [], this.text = '', this.title = 'Send to…'});
  final List<String> paths;
  final String text;

  /// The chat picker's heading ("Forward to…" for a forwarded message).
  final String title;
  bool get isEmpty => paths.isEmpty && text.trim().isEmpty;
}

class SearchResults {
  const SearchResults(this.conversations, this.messages);
  static const empty = SearchResults([], []);
  final List<Conversation> conversations;
  final List<SearchHit> messages;
}

enum SidebarFolder { inbox, archive, spam }
