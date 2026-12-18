// Local cache so the UI renders instantly on cold start, before the phone
// answers. Rows keep the core's JSON verbatim plus a few indexed columns.

import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'models.dart';

class LocalDb {
  LocalDb._(this._db);
  final Database _db;

  static LocalDb open(String dataDir) {
    final db = sqlite3.open(p.join(dataDir, 'cache.db'));
    db.execute('PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;');
    final version = db.select('PRAGMA user_version').first.columnAt(0) as int;
    if (version < 1) {
      db.execute('''
        CREATE TABLE conversations (
          id      TEXT PRIMARY KEY,
          last_ts INTEGER NOT NULL,
          json    TEXT NOT NULL
        );
        CREATE TABLE messages (
          id      TEXT PRIMARY KEY,
          conv_id TEXT NOT NULL,
          ts      INTEGER NOT NULL,
          tmp_id  TEXT,
          json    TEXT NOT NULL
        );
        CREATE INDEX messages_conv_ts ON messages(conv_id, ts DESC);
        -- Local-only state: pins, local unread flags, backfill cursors (Phase 2/3).
        CREATE TABLE kv (
          key   TEXT PRIMARY KEY,
          value TEXT NOT NULL
        );
        PRAGMA user_version = 1;
      ''');
    }
    if (version < 2) {
      // Phase 3: full-text search over message text, plus per-chat history
      // backfill progress. The FTS rowid is the messages rowid.
      db.execute('''
        BEGIN;
        CREATE VIRTUAL TABLE messages_fts USING fts5(
          text, tokenize = 'unicode61 remove_diacritics 2', prefix = '2 3'
        );
        INSERT INTO messages_fts(rowid, text)
          SELECT rowid, json_extract(json, '\$.text') FROM messages
          WHERE coalesce(json_extract(json, '\$.text'), '') != ''
            AND coalesce(json_extract(json, '\$.status'), '') NOT IN ('tombstone', 'deleted');
        CREATE TABLE backfill (
          conv_id     TEXT PRIMARY KEY,
          tail_cursor TEXT,               -- JSON cursor to continue older; NULL once done
          done        INTEGER NOT NULL DEFAULT 0,
          head_ts     INTEGER NOT NULL DEFAULT 0, -- newest message ts (µs) fetched from the head
          fetched     INTEGER NOT NULL DEFAULT 0,
          total       INTEGER             -- phone-reported message count, if known
        );
        PRAGMA user_version = 2;
        COMMIT;
      ''');
    }
    if (version < 3) {
      // Local scheduled send (the protocol can't schedule).
      db.execute('''
        CREATE TABLE scheduled (
          id         INTEGER PRIMARY KEY AUTOINCREMENT,
          conv_id    TEXT NOT NULL,
          text       TEXT NOT NULL,
          media_path TEXT,
          send_at    INTEGER NOT NULL, -- ms since epoch
          created_at INTEGER NOT NULL
        );
        PRAGMA user_version = 3;
      ''');
    }
    if (version < 4) {
      // Messages that failed to send, kept until Try Again or Delete (the
      // phone never saw them, so they exist nowhere else).
      db.execute('''
        CREATE TABLE outbox (
          tmp_id  TEXT PRIMARY KEY,
          conv_id TEXT NOT NULL,
          json    TEXT NOT NULL
        );
        PRAGMA user_version = 4;
      ''');
    }
    return LocalDb._(db);
  }

  // --------------------------------------------------------------- outbox

  void saveOutbox(Message m) => _db.execute(
      'INSERT OR REPLACE INTO outbox(tmp_id, conv_id, json) VALUES (?, ?, ?)',
      [m.tmpId, m.conversationId, jsonEncode(m.json)]);

  void deleteOutbox(String tmpId) => _db.execute('DELETE FROM outbox WHERE tmp_id = ?', [tmpId]);

  /// Failed sends, for one chat or (null) all of them. Rows the phone has
  /// since shown as sent (left by older versions) are skipped.
  List<Message> outbox([String? convId]) => _msgs(
      'SELECT json FROM outbox o WHERE NOT EXISTS (SELECT 1 FROM messages m WHERE m.conv_id = o.conv_id AND m.tmp_id = o.tmp_id)'
      '${convId == null ? '' : ' AND conv_id = ?'}',
      [?convId]);

  // ------------------------------------------------------------ scheduled

  ScheduledMessage addScheduled(String convId, String text, DateTime sendAt) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _db.execute('INSERT INTO scheduled(conv_id, text, send_at, created_at) VALUES (?, ?, ?, ?)',
        [convId, text, sendAt.millisecondsSinceEpoch, now]);
    return ScheduledMessage(id: _db.lastInsertRowId, convId: convId, text: text, sendAt: sendAt);
  }

  List<ScheduledMessage> scheduled() => [
        for (final r in _db.select('SELECT id, conv_id, text, send_at FROM scheduled ORDER BY send_at'))
          ScheduledMessage(
            id: r['id'] as int,
            convId: r['conv_id'] as String,
            text: r['text'] as String,
            sendAt: DateTime.fromMillisecondsSinceEpoch(r['send_at'] as int),
          )
      ];

  void deleteScheduled(int id) => _db.execute('DELETE FROM scheduled WHERE id = ?', [id]);

  /// Atomically takes a scheduled message for sending: true only for the one
  /// caller (process) that actually removed the row.
  bool claimScheduled(int id) {
    _db.execute('DELETE FROM scheduled WHERE id = ?', [id]);
    return _db.updatedRows == 1;
  }

  /// Bumped on every message write, so callers can cache query results.
  int messageWrites = 0;

  /// Whether a message's text belongs in the search index.
  static bool _indexable(Message m) => m.text.isNotEmpty && !m.isTombstone && !m.isDeleted;

  void upsertConversations(Iterable<Conversation> convs) {
    final stmt = _db.prepare(
        'INSERT INTO conversations(id, last_ts, json) VALUES (?, ?, ?) '
        'ON CONFLICT(id) DO UPDATE SET last_ts = excluded.last_ts, json = excluded.json');
    _db.execute('BEGIN');
    try {
      for (final c in convs) {
        stmt.execute([c.id, c.lastMessageAt.microsecondsSinceEpoch, jsonEncode(c.json)]);
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    } finally {
      stmt.close();
    }
  }

  List<Conversation> conversations() => [
        for (final row in _db.select('SELECT json FROM conversations ORDER BY last_ts DESC'))
          Conversation(jsonDecode(row['json'] as String) as Map<String, dynamic>)
      ];

  void upsertMessages(Iterable<Message> msgs) {
    // ON CONFLICT DO UPDATE keeps the rowid, which keys the FTS row. Messages
    // are re-upserted on status/reaction changes, so the FTS row is replaced.
    final stmt = _db.prepare(
        'INSERT INTO messages(id, conv_id, ts, tmp_id, json) VALUES (?, ?, ?, ?, ?) '
        'ON CONFLICT(id) DO UPDATE SET ts = excluded.ts, tmp_id = excluded.tmp_id, json = excluded.json '
        'RETURNING rowid');
    final ftsDel = _db.prepare('DELETE FROM messages_fts WHERE rowid = ?');
    final ftsIns = _db.prepare('INSERT INTO messages_fts(rowid, text) VALUES (?, ?)');
    final prev = _db.prepare('SELECT json FROM messages WHERE id = ?');
    // A failed send the phone has since shown as sent (it went through
    // after the request timed out): its Try Again copy goes, whichever
    // path brought the message (live echo, history page, backfill).
    final sent = _db.prepare('DELETE FROM outbox WHERE tmp_id = ?');
    _db.execute('BEGIN');
    try {
      for (var m in msgs) {
        if (m.isLocal) continue; // bubbles the phone hasn't echoed aren't messages yet
        if (m.media.any((x) => !x.hasFull)) {
          final row = prev.select([m.id]);
          if (row.isNotEmpty) {
            m = Message.keepMedia(m, Message(jsonDecode(row.first.columnAt(0) as String) as Map<String, dynamic>));
          }
        }
        final rowid = stmt.select(
            [m.id, m.conversationId, m.timestamp.microsecondsSinceEpoch, m.tmpId, jsonEncode(m.json)]).first.columnAt(0);
        ftsDel.execute([rowid]);
        if (_indexable(m)) ftsIns.execute([rowid, m.text]);
        if (m.tmpId.isNotEmpty) sent.execute([m.tmpId]);
      }
      _db.execute('COMMIT');
      messageWrites++;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    } finally {
      stmt.close();
      ftsDel.close();
      ftsIns.close();
      prev.close();
      sent.close();
    }
  }

  /// Cached messages in a chat that carry attachments, newest first (the
  /// chat details page). The LIKE narrows the scan before JSON is parsed.
  List<Message> mediaMessages(String convId, {int limit = 500, int offset = 0}) => _msgs(
      'SELECT json FROM messages WHERE conv_id = ? AND json LIKE \'%"media":[{%\' '
      "AND coalesce(json_extract(json, '\$.status'), '') NOT IN ('tombstone', 'deleted') "
      'ORDER BY ts DESC LIMIT ? OFFSET ?',
      [convId, limit, offset]);

  /// Cached messages in a chat whose text may hold a link or an email
  /// address (a dot or an @ between non-spaces), newest first. The caller
  /// runs the real link finder over them.
  List<Message> maybeLinkMessages(String convId, {int limit = 20000}) => _msgs(
      "SELECT json FROM messages WHERE conv_id = ? AND (json_extract(json, '\$.text') GLOB '*[^ ].[^ ]*' "
      "OR json_extract(json, '\$.text') GLOB '*[^ ]@[^ ]*') "
      "AND coalesce(json_extract(json, '\$.status'), '') NOT IN ('tombstone', 'deleted') "
      'ORDER BY ts DESC LIMIT ?',
      [convId, limit]);

  /// Every cached message in a chat at or newer than [ts] (µs), newest first.
  List<Message> messagesSince(String convId, int ts) => _msgs(
      'SELECT json FROM messages WHERE conv_id = ? AND ts >= ? ORDER BY ts DESC', [convId, ts]);

  /// Up to [limit] cached messages older than [ts] (µs), newest first.
  List<Message> messagesBefore(String convId, int ts, {int limit = 50}) => _msgs(
      'SELECT json FROM messages WHERE conv_id = ? AND ts < ? ORDER BY ts DESC LIMIT ?', [convId, ts, limit]);

  List<Message> _msgs(String sql, List<Object?> args) => [
        for (final row in _db.select(sql, args)) Message(jsonDecode(row['json'] as String) as Map<String, dynamic>)
      ];

  int messageCount() => _db.select('SELECT count(*) FROM messages').first.columnAt(0) as int;

  /// Turns free text into a safe FTS5 query: each word becomes a quoted
  /// prefix term (so `"`, `-`, `:` and `'` can't break the syntax). Returns
  /// null when there is nothing searchable.
  static String? ftsQuery(String input) {
    final word = RegExp(r'[\p{L}\p{N}]', unicode: true);
    final terms = [
      for (final t in input.split(RegExp(r'\s+')))
        if (word.hasMatch(t)) '"${t.replaceAll('"', '""')}"*'
    ];
    return terms.isEmpty ? null : terms.join(' ');
  }

  /// Full-text search, newest first. [snippet] marks hits with \u0001…\u0002.
  List<SearchHit> searchMessages(String input, {int limit = 200}) {
    final q = ftsQuery(input);
    if (q == null) return const [];
    final rows = _db.select(
        "SELECT m.json, snippet(messages_fts, 0, '\u0001', '\u0002', '…', 12) AS snip "
        'FROM messages_fts JOIN messages m ON m.rowid = messages_fts.rowid '
        'WHERE messages_fts MATCH ? ORDER BY m.ts DESC LIMIT ?',
        [q, limit]);
    return [
      for (final r in rows)
        SearchHit(Message(jsonDecode(r['json'] as String) as Map<String, dynamic>), r['snip'] as String)
    ];
  }

  // ------------------------------------------------------------- backfill

  BackfillRow? backfillRow(String convId) {
    final rows = _db.select('SELECT * FROM backfill WHERE conv_id = ?', [convId]);
    return rows.isEmpty ? null : BackfillRow._(rows.first);
  }

  List<BackfillRow> backfillRows() => [for (final r in _db.select('SELECT * FROM backfill')) BackfillRow._(r)];

  void saveBackfill(BackfillRow b) => _db.execute(
      'INSERT INTO backfill(conv_id, tail_cursor, done, head_ts, fetched, total) VALUES (?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(conv_id) DO UPDATE SET tail_cursor = excluded.tail_cursor, done = excluded.done, '
      'head_ts = excluded.head_ts, fetched = excluded.fetched, total = excluded.total',
      [b.convId, b.tailCursor == null ? null : jsonEncode(b.tailCursor), b.done ? 1 : 0, b.headTs, b.fetched, b.total]);

  /// Newest-first page of cached messages.
  List<Message> messages(String convId, {int limit = 200}) => [
        for (final row in _db.select(
            'SELECT json FROM messages WHERE conv_id = ? ORDER BY ts DESC LIMIT ?', [convId, limit]))
          Message(jsonDecode(row['json'] as String) as Map<String, dynamic>)
      ];

  String? getKv(String key) {
    final rows = _db.select('SELECT value FROM kv WHERE key = ?', [key]);
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  void setKv(String key, String value) =>
      _db.execute('INSERT INTO kv(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value',
          [key, value]);

  void close() => _db.close();
}

class SearchHit {
  SearchHit(this.message, this.snippet);
  final Message message;
  final String snippet;
}

/// Backfill progress for one conversation.
class BackfillRow {
  BackfillRow({required this.convId, this.tailCursor, this.done = false, this.headTs = 0, this.fetched = 0, this.total});
  BackfillRow._(Row r)
      : convId = r['conv_id'] as String,
        tailCursor = r['tail_cursor'] == null
            ? null
            : jsonDecode(r['tail_cursor'] as String) as Map<String, dynamic>,
        done = (r['done'] as int) != 0,
        headTs = r['head_ts'] as int,
        fetched = r['fetched'] as int,
        total = r['total'] as int?;

  final String convId;
  Map<String, dynamic>? tailCursor;
  bool done;
  int headTs;
  int fetched;
  int? total;
}
