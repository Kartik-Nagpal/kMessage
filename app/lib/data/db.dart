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
    return LocalDb._(db);
  }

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
    final stmt = _db.prepare(
        'INSERT INTO messages(id, conv_id, ts, tmp_id, json) VALUES (?, ?, ?, ?, ?) '
        'ON CONFLICT(id) DO UPDATE SET ts = excluded.ts, tmp_id = excluded.tmp_id, json = excluded.json');
    _db.execute('BEGIN');
    try {
      for (final m in msgs) {
        if (m.isPending) continue; // optimistic bubbles are memory-only
        stmt.execute([m.id, m.conversationId, m.timestamp.microsecondsSinceEpoch, m.tmpId, jsonEncode(m.json)]);
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    } finally {
      stmt.close();
    }
  }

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
