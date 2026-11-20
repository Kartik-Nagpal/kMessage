import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core_bridge/kcore.dart';
import '../data/db.dart';
import '../data/models.dart';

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
    if (m.tmpId.isNotEmpty) messages.removeWhere((x) => x.isPending && x.tmpId == m.tmpId);
    final i = messages.indexWhere((x) => x.id == m.id);
    if (i >= 0) {
      messages[i] = m;
    } else {
      messages.add(m);
    }
    messages.sort((a, b) => b.timestamp.compareTo(a.timestamp));
  }
}

class AppState extends ChangeNotifier {
  AppState(this.core, this.db, {required this.hasSession}) {
    _sub = core.events.listen(_onEvent);
    final cached = db.conversations();
    for (final c in cached) {
      _convs[c.id] = c;
    }
  }

  final Kcore core;
  final LocalDb db;
  late final StreamSubscription<Map<String, dynamic>> _sub;

  bool hasSession;
  ConnState conn = ConnState.disconnected;
  String connDetail = '';
  String? pairEmoji;
  String? lastError;

  final Map<String, Conversation> _convs = {};
  final Map<String, Thread> _threads = {};
  final Map<String, DateTime> _typing = {}; // convId -> typing expiry
  String? selectedId;

  List<Conversation> get conversations {
    final list = _convs.values.where((c) => !c.archived).toList()
      ..sort((a, b) => b.lastMessageAt.compareTo(a.lastMessageAt));
    return list;
  }

  Conversation? conversation(String id) => _convs[id];
  Thread? thread(String id) => _threads[id];
  bool isTyping(String convId) => (_typing[convId]?.isAfter(DateTime.now())) ?? false;

  // ---------------------------------------------------------------- lifecycle

  Future<void> connect() async {
    if (!hasSession) return;
    conn = ConnState.connecting;
    notifyListeners();
    try {
      await core.call('connect');
    } on KcoreException catch (e) {
      _error(e);
      return;
    }
    // Refresh the conversation list once the session is active.
    unawaited(_refreshWhenConnected());
  }

  Future<void> _refreshWhenConnected() async {
    for (var i = 0; i < 90 && conn != ConnState.connected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (conn == ConnState.connected) await refreshConversations();
  }

  Future<void> refreshConversations() async {
    try {
      final res = await core.call('listConversations', {'count': 150}) as List?;
      final convs = [for (final c in res ?? const []) Conversation(c as Map<String, dynamic>)];
      for (final c in convs) {
        _convs[c.id] = c;
      }
      db.upsertConversations(convs);
      notifyListeners();
    } on KcoreException catch (e) {
      _error(e);
    }
  }

  Future<void> pair(String cookiesJson) async {
    pairEmoji = null;
    lastError = null;
    notifyListeners();
    try {
      await core.call('pair', {'cookies': _decodeJson(cookiesJson)});
      hasSession = true;
      pairEmoji = null;
      notifyListeners();
      unawaited(_refreshWhenConnected());
    } on KcoreException catch (e) {
      pairEmoji = null;
      _error(e);
    }
  }

  /// Called when the window regains focus: take back the active web session
  /// if another client (messages.google.com, the phone build) grabbed it.
  Future<void> onFocus() async {
    if (conn == ConnState.browserInactive) {
      try {
        await core.call('reactivate');
      } on KcoreException catch (e) {
        _error(e);
      }
    }
  }

  // ------------------------------------------------------------------ threads

  Future<void> select(String convId) async {
    selectedId = convId;
    final t = _threads.putIfAbsent(convId, () {
      final t = Thread(convId);
      db.messages(convId).forEach(t.upsert); // instant from cache
      return t;
    });
    notifyListeners();
    await _fetchLatest(t);
    _markRead(convId);
  }

  Future<void> _fetchLatest(Thread t) async {
    try {
      final page = await core.call('fetchMessages', {'convId': t.convId, 'count': 50}) as Map<String, dynamic>;
      _applyPage(t, page, older: false);
    } on KcoreException catch (e) {
      _error(e);
    }
  }

  Future<void> loadOlder(String convId) async {
    final t = _threads[convId];
    if (t == null || t.loadingMore || t.reachedStart) return;
    if (t.cursor == null && t.messages.isNotEmpty) {
      // No cursor yet (only cache loaded): build one from the oldest message.
      final oldest = t.messages.lastWhere((m) => !m.isPending, orElse: () => t.messages.last);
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
    final latest = t.messages.firstWhere((m) => !m.isPending, orElse: () => t.messages.first);
    if (!c.unread) return;
    core.call('markRead', {'convId': convId, 'msgId': latest.id}).catchError((Object e) {
      _error(e);
      return null;
    });
    _convs[convId] = Conversation({...c.json, 'unread': false});
    notifyListeners();
  }

  Future<void> sendText(String convId, String text) async {
    text = text.trim();
    if (text.isEmpty) return;
    final t = _threads.putIfAbsent(convId, () => Thread(convId));
    // Temporary local id until kcore returns the real tmpId.
    final localId = 'local-${DateTime.now().microsecondsSinceEpoch}';
    t.upsert(Message.pending(tmpId: localId, convId: convId, text: text));
    notifyListeners();
    try {
      final res = await core.call('sendText', {'convId': convId, 'text': text}) as Map<String, dynamic>;
      final tmpId = res['tmpId'] as String;
      final i = t.messages.indexWhere((m) => m.id == localId);
      if (i >= 0) t.messages[i] = Message.pending(tmpId: tmpId, convId: convId, text: text);
    } on KcoreException catch (e) {
      final i = t.messages.indexWhere((m) => m.id == localId);
      if (i >= 0) t.messages[i] = Message({...t.messages[i].json, 'status': 'failed'});
      _error(e);
    }
    notifyListeners();
  }

  void setTyping(String convId, bool typing) {
    core.call('setTyping', {'convId': convId, 'typing': typing}).catchError((_) => null);
  }

  // ------------------------------------------------------------------- events

  void _onEvent(Map<String, dynamic> e) {
    switch (e['kind']) {
      case 'state':
        conn = ConnState.parse(e['state'] as String?);
        connDetail = e['detail'] as String? ?? '';
        if (conn == ConnState.reauthRequired) hasSession = false;
      case 'pair_emoji':
        pairEmoji = e['detail'] as String?;
      case 'conversation':
        final c = Conversation(e['conversation'] as Map<String, dynamic>);
        _convs[c.id] = c;
        db.upsertConversations([c]);
      case 'message':
        _onMessage(Message(e['message'] as Map<String, dynamic>));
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
    db.upsertMessages([m]);
    final t = _threads[m.conversationId];
    if (t != null) {
      if (m.tmpId.isEmpty && m.fromMe) {
        // Fallback echo match if the phone didn't carry the tmpId through.
        t.messages.removeWhere((x) => x.isPending && x.text == m.text);
      }
      t.upsert(m);
    }
    if (!m.fromMe) _typing.remove(m.conversationId);
    final c = _convs[m.conversationId];
    if (c != null && !m.isTombstone && !m.timestamp.isBefore(c.lastMessageAt)) {
      final open = selectedId == m.conversationId;
      _convs[c.id] = Conversation({
        ...c.json,
        'preview': m.text.isNotEmpty ? m.text : (m.media.isNotEmpty ? 'Attachment' : c.preview),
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

  void _error(Object e) {
    lastError = e is KcoreException ? e.message : e.toString();
    debugPrint('kmessage error: $e');
    notifyListeners();
  }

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
    _sub.cancel();
    super.dispose();
  }
}
