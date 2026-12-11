package db

import "fmt"

func sprintf(f string, a ...any) string { return fmt.Sprintf(f, a...) }

// searchable is the text a message contributes to search: none for system
// lines and deleted messages. The same expression is used by the search
// view and by every trigger, so the index and the table cannot disagree.
const searchable = `CASE WHEN %[1]s.status IN ('tombstone','deleted') THEN '' ELSE %[1]s.text END`

func init() {
	migrations = []string{schemaV1}
}

// Times are microseconds since 1970 UTC (what the phone uses), flags are 0/1.
var schemaV1 = `
-- Chats, as the phone reports them.
CREATE TABLE conversations (
  id               TEXT PRIMARY KEY,
  name             TEXT NOT NULL DEFAULT '',
  is_group         INTEGER NOT NULL DEFAULT 0,
  is_rcs           INTEGER NOT NULL DEFAULT 0,
  unread           INTEGER NOT NULL DEFAULT 0,
  muted            INTEGER NOT NULL DEFAULT 0,
  google_pinned    INTEGER NOT NULL DEFAULT 0,
  archived         INTEGER NOT NULL DEFAULT 0,
  blocked          INTEGER NOT NULL DEFAULT 0,
  deleted          INTEGER NOT NULL DEFAULT 0,
  read_only        INTEGER NOT NULL DEFAULT 0,
  last_ts          INTEGER NOT NULL DEFAULT 0,
  last_msg_id      TEXT NOT NULL DEFAULT '',
  preview          TEXT NOT NULL DEFAULT '',
  preview_from_me  INTEGER NOT NULL DEFAULT 0,
  outgoing_id      TEXT NOT NULL DEFAULT '',
  avatar_color     TEXT NOT NULL DEFAULT '',
  group_avatar_url TEXT NOT NULL DEFAULT ''
);
CREATE INDEX conversations_last ON conversations(last_ts DESC);

CREATE TABLE participants (
  conv_id    TEXT NOT NULL,
  idx        INTEGER NOT NULL,
  id         TEXT NOT NULL DEFAULT '',
  name       TEXT NOT NULL DEFAULT '',
  full_name  TEXT NOT NULL DEFAULT '',
  number     TEXT NOT NULL DEFAULT '',
  is_me      INTEGER NOT NULL DEFAULT 0,
  is_visible INTEGER,            -- NULL: not known, treated as visible
  color      TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (conv_id, idx)
) WITHOUT ROWID;

-- Messages the phone has. rowid keys the search index, so rows are updated
-- in place (never INSERT OR REPLACE). rev is the engine-wide change counter
-- at the row's last change: "what changed in this chat since rev N" is an
-- index lookup.
CREATE TABLE messages (
  rowid       INTEGER PRIMARY KEY,
  id          TEXT NOT NULL UNIQUE,
  conv_id     TEXT NOT NULL,
  ts          INTEGER NOT NULL,
  sender_id   TEXT NOT NULL DEFAULT '',
  sender_name TEXT NOT NULL DEFAULT '',
  from_me     INTEGER NOT NULL DEFAULT 0,
  status      TEXT NOT NULL DEFAULT 'other',
  raw_status  TEXT NOT NULL DEFAULT '',
  transport   TEXT NOT NULL DEFAULT 'unknown',
  text        TEXT NOT NULL DEFAULT '',
  subject     TEXT NOT NULL DEFAULT '',
  reply_to_id TEXT NOT NULL DEFAULT '',
  tmp_id      TEXT NOT NULL DEFAULT '',
  e2ee        INTEGER NOT NULL DEFAULT 0,
  reactions   TEXT NOT NULL DEFAULT '',   -- JSON [{emoji, participantIds}], '' when none
  n_media     INTEGER NOT NULL DEFAULT 0,
  rev         INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX messages_conv_ts  ON messages(conv_id, ts DESC, id DESC);
CREATE INDEX messages_conv_rev ON messages(conv_id, rev);
CREATE INDEX messages_tmp      ON messages(tmp_id) WHERE tmp_id != '';

-- One row per picture, video, clip or file. conv_id and ts are copied from
-- the message so a chat's "Photos & Videos" list needs no join.
CREATE TABLE attachments (
  msg_id    TEXT NOT NULL,
  idx       INTEGER NOT NULL,
  conv_id   TEXT NOT NULL,
  ts        INTEGER NOT NULL,
  media_id  TEXT NOT NULL DEFAULT '',
  key       BLOB,
  name      TEXT NOT NULL DEFAULT '',
  mime      TEXT NOT NULL DEFAULT '',
  size      INTEGER NOT NULL DEFAULT 0,
  width     INTEGER NOT NULL DEFAULT 0,
  height    INTEGER NOT NULL DEFAULT 0,
  thumb_id  TEXT NOT NULL DEFAULT '',
  thumb_key BLOB,
  action_id TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (msg_id, idx)
) WITHOUT ROWID;
CREATE INDEX attachments_conv ON attachments(conv_id, ts DESC);

-- Full-text search over message text.
CREATE VIEW messages_search AS
  SELECT rowid, ` + searchableM + ` AS text FROM messages m;
CREATE VIRTUAL TABLE messages_fts USING fts5(
  text, content = 'messages_search', content_rowid = 'rowid',
  tokenize = 'unicode61 remove_diacritics 2', prefix = '2 3'
);
` + ftsTriggers + `

-- What only this device knows about a chat.
CREATE TABLE conv_local (
  conv_id        TEXT PRIMARY KEY,
  pin_order      INTEGER,                     -- NULL: not pinned
  pin_local      INTEGER NOT NULL DEFAULT 0,  -- pinned here, not on the phone
  unpin_local    INTEGER NOT NULL DEFAULT 0,  -- unpinned here though the phone has it pinned
  draft_text     TEXT NOT NULL DEFAULT '',
  draft_reply_to TEXT NOT NULL DEFAULT '',
  -- A change made here that the phone hasn't confirmed yet (NULL: none).
  -- While set, it wins over what an older list from the phone says.
  want_muted     INTEGER,
  want_unread    INTEGER,
  want_archived  INTEGER,
  want_blocked   INTEGER,
  want_deleted   INTEGER,
  want_since     INTEGER NOT NULL DEFAULT 0,
  want_sent      INTEGER NOT NULL DEFAULT 0   -- the request has gone to the phone
) WITHOUT ROWID;

CREATE TABLE draft_attachments (
  conv_id TEXT NOT NULL,
  idx     INTEGER NOT NULL,
  path    TEXT NOT NULL,
  PRIMARY KEY (conv_id, idx)
) WITHOUT ROWID;

-- Every message on its way out: waiting, scheduled, being sent, or failed.
-- A row leaves when the phone's copy of the message has arrived.
CREATE TABLE outbox (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,  -- also the order within a chat
  tmp_id      TEXT NOT NULL UNIQUE,
  conv_id     TEXT NOT NULL,
  text        TEXT NOT NULL DEFAULT '',
  file_path   TEXT NOT NULL DEFAULT '',
  file_name   TEXT NOT NULL DEFAULT '',
  mime        TEXT NOT NULL DEFAULT '',
  reply_to_id TEXT NOT NULL DEFAULT '',
  state       TEXT NOT NULL,              -- queued | sending | accepted | failed
  send_at     INTEGER,                    -- scheduled for this time
  held        INTEGER NOT NULL DEFAULT 0, -- overdue: waits for Send Now / Discard
  error       TEXT NOT NULL DEFAULT '',
  created_at  INTEGER NOT NULL,
  queued_at   INTEGER NOT NULL,           -- when it became due to go out
  accepted_at INTEGER,
  rev         INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX outbox_conv ON outbox(conv_id, id);

-- Files on this device that are the content of an attachment sent from
-- here, so its bubble keeps showing the file it was sent from.
CREATE TABLE local_files (
  msg_id TEXT NOT NULL,
  idx    INTEGER NOT NULL,
  path   TEXT NOT NULL,
  PRIMARY KEY (msg_id, idx)
) WITHOUT ROWID;

-- Mark-as-read asked for (from a notification) before it could be done.
CREATE TABLE pending_reads (
  conv_id    TEXT PRIMARY KEY,
  created_at INTEGER NOT NULL
) WITHOUT ROWID;

-- How much of each chat's history is here.
CREATE TABLE sync_state (
  conv_id TEXT PRIMARY KEY,
  tail_id TEXT NOT NULL DEFAULT '',     -- where to continue towards the start
  tail_ts INTEGER NOT NULL DEFAULT 0,
  done    INTEGER NOT NULL DEFAULT 0,   -- the start of the chat has been reached
  head_ts INTEGER NOT NULL DEFAULT 0,   -- newest message time fetched from the top
  fetched INTEGER NOT NULL DEFAULT 0
) WITHOUT ROWID;

CREATE TABLE contacts (
  idx            INTEGER PRIMARY KEY,
  top            INTEGER NOT NULL DEFAULT 0,
  name           TEXT NOT NULL DEFAULT '',
  number         TEXT NOT NULL DEFAULT '',
  participant_id TEXT NOT NULL DEFAULT '',
  color          TEXT NOT NULL DEFAULT ''
);

CREATE TABLE avatars (
  key        TEXT PRIMARY KEY,
  checked_ms INTEGER NOT NULL DEFAULT 0
) WITHOUT ROWID;

CREATE TABLE kv (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
) WITHOUT ROWID;
`

var (
	searchableM   = sprintf(searchable, "m")
	searchableNew = sprintf(searchable, "new")
	searchableOld = sprintf(searchable, "old")
)

// ftsTriggers keep messages_fts in step with messages. Every row has an
// entry (an empty one for system lines and deleted messages), which is what
// lets SQLite's integrity check compare the two. The update trigger fires
// only when the searchable text really changed, so a status-only update
// ("sent" to "delivered") never touches the index; and it removes the old
// entry before adding the new one, in that order, in one trigger.
var ftsTriggers = `
CREATE TRIGGER messages_fts_insert AFTER INSERT ON messages BEGIN
  INSERT INTO messages_fts(rowid, text) VALUES (new.rowid, ` + searchableNew + `);
END;
CREATE TRIGGER messages_fts_delete AFTER DELETE ON messages BEGIN
  INSERT INTO messages_fts(messages_fts, rowid, text) VALUES ('delete', old.rowid, ` + searchableOld + `);
END;
CREATE TRIGGER messages_fts_update AFTER UPDATE OF text, status ON messages
  WHEN ` + searchableOld + ` IS NOT ` + searchableNew + ` BEGIN
  INSERT INTO messages_fts(messages_fts, rowid, text) VALUES ('delete', old.rowid, ` + searchableOld + `);
  INSERT INTO messages_fts(rowid, text) VALUES (new.rowid, ` + searchableNew + `);
END;
`
