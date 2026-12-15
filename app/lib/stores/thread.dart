// One open chat's messages.
//
// A window of the chat is read from the engine's database when the chat is
// opened. From then on, each time the engine says the chat changed, only
// what changed since the last look is asked for and merged in. Scrolling up
// reads older messages from the database, and asks the engine to fetch them
// from the phone when the database has no more.
import 'package:flutter/foundation.dart';

import '../core_bridge/engine.dart';

class ThreadStore extends ChangeNotifier {
  ThreadStore(this.engine, this.convId, {this.window = 100});

  final Engine engine;
  final String convId;
  final int window;

  /// Messages the phone has, newest first.
  List<Message> get messages => _messages;
  List<Message> _messages = const [];

  /// Waiting here or not delivered, oldest first.
  List<Message> pending = const [];

  /// Scheduled for later, soonest first.
  List<Message> scheduled = const [];

  /// Everything a chat shows as bubbles, newest first: what is still on its
  /// way, above what the phone has. (Only when the window reaches the
  /// chat's newest message; above a search hit from long ago there is more
  /// to load first.)
  List<Message> get all => reachedEnd ? [...pending.reversed, ..._messages] : _messages;

  bool reachedStart = false;
  bool reachedEnd = true;
  bool loadingOlder = false;
  bool _wantOlder = false;
  int _rev = 0;
  bool _loaded = false;
  bool get loaded => _loaded;

  /// Reads the newest messages, or (around a search hit) those around one.
  void load({String around = ''}) {
    try {
      _apply(engine.threadWindowSync(convId: convId, around: around, limit: window));
      _loaded = true;
      notifyListeners();
    } on EngineException catch (e) {
      debugPrint('thread $convId: $e');
    }
  }

  void _apply(ThreadWindow w) {
    _messages = w.messages;
    pending = w.pending;
    scheduled = w.scheduled;
    reachedStart = w.reachedStart;
    reachedEnd = w.reachedEnd;
    loadingOlder = w.loadingOlder;
    _rev = w.rev;
  }

  static int _newestFirst(Message a, Message b) {
    final t = b.at.compareTo(a.at);
    return t != 0 ? t : b.id.compareTo(a.id);
  }

  /// The engine said this chat changed.
  void changed() {
    if (!_loaded) return;
    try {
      final c = engine.threadChangesSync(
        convId: convId,
        sinceRev: _rev,
        oldestId: _messages.isEmpty || reachedStart ? '' : _messages.last.id,
        newestId: reachedEnd || _messages.isEmpty ? '' : _messages.first.id,
      );
      if (c.changed.isNotEmpty) {
        final byId = {for (final m in _messages) m.id: m};
        for (final m in c.changed) {
          byId[m.id] = m;
        }
        _messages = byId.values.toList()..sort(_newestFirst);
      }
      pending = c.pending;
      scheduled = c.scheduled;
      _rev = c.rev;
      if (_wantOlder || loadingOlder) _readOlder();
      notifyListeners();
    } on EngineException catch (e) {
      debugPrint('thread $convId: $e');
    }
  }

  /// Reads the page before the oldest message shown from the database.
  /// Returns whether anything was added.
  bool _readOlder() {
    if (_messages.isEmpty) return false;
    final w = engine.threadWindowSync(convId: convId, before: _messages.last.id, limit: window);
    loadingOlder = w.loadingOlder;
    if (w.messages.isEmpty) {
      reachedStart = w.reachedStart;
      if (reachedStart || !loadingOlder) _wantOlder = false;
      return false;
    }
    _messages = [..._messages, ...w.messages];
    reachedStart = w.reachedStart;
    _wantOlder = false;
    return true;
  }

  /// The user scrolled to the top of what is shown.
  Future<void> loadOlder() async {
    if (!_loaded || reachedStart || _wantOlder || _messages.isEmpty) return;
    try {
      if (_readOlder()) {
        notifyListeners();
        return;
      }
      if (reachedStart) {
        notifyListeners();
        return;
      }
      // Nothing older is stored: the engine fetches it from the phone, and
      // says so when it has (changed() then reads it).
      _wantOlder = true;
      loadingOlder = true;
      notifyListeners();
      await engine.loadOlder(convId: convId);
      final w = engine.threadWindowSync(convId: convId, before: _messages.last.id, limit: 1);
      if (!w.loadingOlder && w.messages.isEmpty) {
        // Nothing is being fetched (offline, or the start was reached).
        _wantOlder = false;
        loadingOlder = false;
        reachedStart = w.reachedStart;
        notifyListeners();
      }
    } on EngineException catch (e) {
      _wantOlder = false;
      loadingOlder = false;
      debugPrint('thread $convId: $e');
      notifyListeners();
    }
  }

  /// The user scrolled to the bottom of a window that doesn't reach the
  /// chat's newest message.
  void loadNewer() {
    if (!_loaded || reachedEnd || _messages.isEmpty) return;
    try {
      final w = engine.threadWindowSync(convId: convId, after: _messages.first.id, limit: window);
      _messages = [...w.messages, ..._messages];
      reachedEnd = w.reachedEnd;
      pending = w.pending;
      scheduled = w.scheduled;
      notifyListeners();
    } on EngineException catch (e) {
      debugPrint('thread $convId: $e');
    }
  }

  /// A message by the id its bubble carries.
  Message? message(String id) {
    for (final m in _messages) {
      if (m.id == id) return m;
    }
    for (final m in pending) {
      if (m.id == id) return m;
    }
    return null;
  }
}

/// The threads that are open, by chat.
class ThreadStores {
  ThreadStores(this.engine);

  final Engine engine;
  final _open = <String, ThreadStore>{};

  /// The chat's thread, loading it the first time.
  ThreadStore of(String convId) => _open.putIfAbsent(convId, () => ThreadStore(engine, convId)..load());

  ThreadStore? peek(String convId) => _open[convId];

  /// Opens a chat at a message (a search hit), with the messages around it.
  ThreadStore openAt(String convId, String messageId) {
    final t = _open.putIfAbsent(convId, () => ThreadStore(engine, convId));
    if (t.message(messageId) == null) t.load(around: messageId);
    return t;
  }

  void changed(String convId) => _open[convId]?.changed();

  /// Forgets every thread but [keep], so memory doesn't grow with each chat
  /// that was ever opened. (Reopening one reads it from the database again.)
  void closeOthers(Set<String> keep) {
    _open.removeWhere((id, t) {
      if (keep.contains(id)) return false;
      t.dispose();
      return true;
    });
  }
}
