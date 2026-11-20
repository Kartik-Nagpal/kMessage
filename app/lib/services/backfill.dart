// Background history download that feeds the local search index.
//
// Google Messages has no server-side search, so every message has to come
// from the phone, one page at a time, through the same fetchMessages call the
// conversation view uses. Progress lives in the `backfill` table so a run
// resumes where the last one stopped.
//
// Each run:
//   1. enumerates every inbox and archive conversation (paged);
//   2. catches up the head of chats that got new messages since we last
//      looked (otherwise anything received while kMessage was closed would
//      be missing from search once a chat was "done");
//   3. shallow pass: the newest few pages of every chat, most recent chat
//      first, so search is useful early;
//   4. deep pass: the rest of each chat's history.
//
// One request at a time with a pause between pages; pauses while the
// connection is down; failures retry quietly with backoff.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../core_bridge/kcore.dart';
import '../data/db.dart';
import '../data/models.dart';

class BackfillWorker extends ChangeNotifier {
  BackfillWorker({
    required this.core,
    required this.db,
    required this.isConnected,
    required this.onConversations,
    this.dataDir,
    this.pageSize = 50,
    this.delay = const Duration(milliseconds: 300),
    this.shallowPages = 4,
    this.retryDelays = const [Duration(seconds: 5), Duration(seconds: 15), Duration(seconds: 60)],
    this.emptyRecheckDelay = const Duration(seconds: 3),
  });
  final Duration emptyRecheckDelay;

  final Kcore core;
  final LocalDb db;
  final bool Function() isConnected;

  /// Hands enumerated conversations to the app (to show/cache them).
  final void Function(List<Conversation>) onConversations;
  final String? dataDir;
  final int pageSize;
  final Duration delay;
  final int shallowPages;
  final List<Duration> retryDelays;

  bool get running => _running;
  bool _running = false;
  bool _stop = false;
  bool _restart = false;

  /// Progress for the settings page.
  int chatsTotal = 0;
  int chatsDone = 0;
  int messagesStored = 0;
  String phase = 'idle';
  DateTime? lastCompleted;

  // Throughput stats for the log (counts and timings only, never content).
  int _pages = 0;
  int _fetched = 0;
  final _clock = Stopwatch();

  /// Starts a run unless one is already going. Completes when it ends.
  Future<void> start() async {
    if (_running) {
      if (_stop) _restart = true; // toggled off then on before the run exited
      return;
    }
    _running = true;
    _stop = false;
    _pages = 0;
    _fetched = 0;
    _clock
      ..reset()
      ..start();
    notifyListeners();
    try {
      await _run();
      if (!_stop) lastCompleted = DateTime.now();
    } on _Stopped {
      // stop() was called.
    } catch (e) {
      _log('run failed: ${e.runtimeType}');
    } finally {
      _running = false;
      phase = _stop ? 'paused' : 'idle';
      _log('run end: pages=$_pages messages=$_fetched secs=${_clock.elapsed.inSeconds} '
          'chats=$chatsDone/$chatsTotal stored=$messagesStored');
      notifyListeners();
      if (_restart) {
        _restart = false;
        unawaited(start());
      }
    }
  }

  /// Stops after the in-flight request.
  void stop() {
    _stop = true;
    _restart = false;
  }

  Future<void> _run() async {
    phase = 'listing chats';
    notifyListeners();
    final convs = <Conversation>[
      ...await _listFolder('inbox'),
      ...await _listFolder('archive'),
    ].where((c) => !c.deleted).toList()
      ..sort((a, b) => b.lastMessageAt.compareTo(a.lastMessageAt));
    final rows = {for (final r in db.backfillRows()) r.convId: r};
    chatsTotal = convs.length;
    _refreshCounts(convs, rows);

    phase = 'catching up';
    for (final c in convs) {
      final r = rows[c.id];
      if (r != null && c.lastMessageAt.microsecondsSinceEpoch > r.headTs) await _perChat(() => _catchUpHead(r, c));
    }

    phase = 'recent history';
    for (final c in convs) {
      if (rows[c.id] == null) {
        final r = rows[c.id] = BackfillRow(convId: c.id);
        await _perChat(() => _pageTail(r, maxPages: shallowPages, conv: c));
        _refreshCounts(convs, rows);
      }
    }

    phase = 'full history';
    for (final c in convs) {
      final r = rows[c.id]!;
      if (!r.done) {
        await _perChat(() => _pageTail(r));
        _refreshCounts(convs, rows);
      }
    }
  }

  /// A chat that keeps failing is skipped for this run, not fatal.
  Future<void> _perChat(Future<void> Function() f) async {
    try {
      await f();
    } on KcoreException catch (e) {
      _log('skipping a chat this run: ${e.method}');
    }
  }

  Future<List<Conversation>> _listFolder(String folder) async {
    final out = <Conversation>[];
    Object? cursor;
    do {
      final res = await _call('listConversationsPage', {'folder': folder, 'count': 100, 'cursor': ?cursor})
          as Map<String, dynamic>;
      final page = [
        for (final c in (res['conversations'] as List?) ?? const []) Conversation(c as Map<String, dynamic>)
      ];
      out.addAll(page);
      onConversations(page);
      cursor = res['next'];
    } while (cursor != null && out.length < 5000);
    return out;
  }

  /// Pages older messages from the saved tail cursor (or the newest message
  /// for a chat we haven't touched) until done or [maxPages].
  Future<void> _pageTail(BackfillRow r, {int? maxPages, Conversation? conv}) async {
    var pages = 0;
    var lastPageFull = r.tailCursor != null; // resuming mid-history
    while (!r.done && (maxPages == null || pages < maxPages)) {
      final first = r.tailCursor == null;
      var page = await _fetch(r.convId, r.tailCursor);
      // The phone reports no message total, so an empty page right after a
      // full one is the only "end" signal; ask once more before trusting it
      // (a false end would permanently truncate search and scrollback).
      if (!first && page.messages.isEmpty && lastPageFull) {
        _log('empty page after a full one; re-checking');
        await Future<void>.delayed(emptyRecheckDelay);
        page = await _fetch(r.convId, r.tailCursor);
      }
      lastPageFull = page.messages.length >= pageSize;
      // The conversation's timestamp can be later than its newest message
      // (reactions, status changes, empty chats); counting it as seen keeps
      // the head catch-up from refetching the chat on every run.
      if (first) r.headTs = _max(_newest(page.messages), conv?.lastMessageAt.microsecondsSinceEpoch ?? 0);
      r.fetched += page.messages.length;
      r.total = page.total > 0 ? page.total : r.total;
      r.tailCursor = page.next;
      r.done = page.next == null;
      db.saveBackfill(r);
      pages++;
      if (r.done) _log('chat complete: fetched=${r.fetched} total=${r.total}');
    }
  }

  /// Pages from the newest message down to the last one we saw at the head.
  Future<void> _catchUpHead(BackfillRow r, Conversation conv) async {
    Map<String, dynamic>? cursor;
    var newest = _max(r.headTs, conv.lastMessageAt.microsecondsSinceEpoch);
    while (true) {
      final page = await _fetch(r.convId, cursor);
      if (page.messages.isEmpty) break;
      newest = _max(newest, _newest(page.messages));
      final oldest = page.messages.map((m) => m.timestamp.microsecondsSinceEpoch).reduce((a, b) => a < b ? a : b);
      if (oldest <= r.headTs || page.next == null) break;
      cursor = page.next;
    }
    r.headTs = newest;
    db.saveBackfill(r);
  }

  int _newest(List<Message> msgs) => msgs.fold(0, (a, m) => _max(a, m.timestamp.microsecondsSinceEpoch));
  static int _max(int a, int b) => a > b ? a : b;

  Future<_Page> _fetch(String convId, Map<String, dynamic>? cursor) async {
    final t = Stopwatch()..start();
    final res = await _call('fetchMessages', {'convId': convId, 'count': pageSize, 'cursor': ?cursor})
        as Map<String, dynamic>;
    final msgs = [for (final m in (res['messages'] as List?) ?? const []) Message(m as Map<String, dynamic>)];
    db.upsertMessages(msgs);
    _pages++;
    _fetched += msgs.length;
    if (_pages <= 20 || _pages % 50 == 0) {
      _log('page $_pages: requested=$pageSize got=${msgs.length} ms=${t.elapsedMilliseconds} '
          'total=${res['total']} more=${res['next'] != null}');
    }
    await Future<void>.delayed(delay);
    return _Page(msgs, res['next'] as Map<String, dynamic>?, (res['total'] as num?)?.toInt() ?? 0);
  }

  /// One core call, waiting for a connection and retrying with backoff.
  Future<dynamic> _call(String method, Map<String, dynamic> params) async {
    for (var attempt = 0;; attempt++) {
      if (_stop) throw _Stopped();
      while (!isConnected()) {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (_stop) throw _Stopped();
      }
      try {
        return await core.call(method, params);
      } on KcoreException catch (e) {
        if (attempt >= retryDelays.length) rethrow;
        _log('$method failed (attempt ${attempt + 1}): ${e.message.length > 80 ? e.message.substring(0, 80) : e.message}');
        await Future<void>.delayed(retryDelays[attempt]);
      }
    }
  }

  void _refreshCounts(List<Conversation> convs, Map<String, BackfillRow> rows) {
    chatsDone = convs.where((c) => rows[c.id]?.done ?? false).length;
    messagesStored = db.messageCount();
    notifyListeners();
  }

  void _log(String line) {
    final msg = '${DateTime.now().toIso8601String()} $line';
    debugPrint('backfill: $line');
    final dir = dataDir;
    if (dir == null) return;
    try {
      File(p.join(dir, 'backfill.log')).writeAsStringSync('$msg\n', mode: FileMode.append);
    } catch (_) {}
  }
}

class _Page {
  _Page(this.messages, this.next, this.total);
  final List<Message> messages;
  final Map<String, dynamic>? next;
  final int total;
}

class _Stopped implements Exception {}
