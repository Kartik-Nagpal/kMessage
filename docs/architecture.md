# kMessage architecture

kMessage is a local-first client: everything you see comes from a database on the device, and an
engine keeps that database in step with the phone over a connection that is slow, drops
messages and can be taken away by another device. This file says how that is built. For
building and testing see [development.md](development.md); for what the phone does and doesn't
do see [protocol-notes.md](protocol-notes.md).

```text
libgm ── gm.Client (interface) ── engine ── db (SQLite, full-text search)
                                     │
                         api (typed queries / commands / events)
                                     │
                  ffi (four C functions)          cmd/kcli
                                     │
            Dart: core_bridge (generated) ── stores ── ui/<variant>
```

Two ideas carry most of it:

1. **The phone is the truth, and the engine pulls it.** Pushed events are treated as hints that
   may be late or missing. Whatever a push says, the engine can always reach the right state by
   listing and fetching again, and it does so on every connect, wake-up and return to the app.
2. **The app never waits for the phone.** A query reads the database. A command is written to
   the database and returns; the engine then makes it happen, and the result shows up as data.

## The Go core (`core/`, module `kmessage/core`)

| Package | What it holds |
| --- | --- |
| `api` | Every type and call that crosses to Dart: `Methods` (name, mode, params, result), events, the JSON server and the event queue. The single definition of the boundary |
| `cmd/gendart` | Generates `app/lib/core_bridge/api.g.dart` from `api` by reflection |
| `gm` | `Client`, an interface over the libgm calls kMessage uses; the real adapter (pairing, session file and its encryption, conversion of libgm's types); `gmfake`, a scriptable fake phone |
| `gmraw`, `cmd/gmdecode` | Protocol survey tools: raw protobuf fields, including ones libgm doesn't know |
| `db` | Schema, migrations and every SQL statement. One writer connection, a read-only pool, WAL |
| `importer` | One-time import of the 0.2 `cache.db` |
| `lock` | Exclusive lock on the data folder |
| `engine` | Everything that decides: connection and session policy, lists, threads, the outbox, notifications, history download, people and pictures, files, update checks |
| `update` | Signed update manifest, download and verification, the Linux and Windows in-place swap |
| `ffi` | The C ABI: `kcore_init`, `kcore_call`, `kcore_next_event`, `kcore_free` |
| `cmd/kcli` | A command line over the same engine |

### The boundary

All traffic is JSON through the four C functions. `kcore_call` takes
`{"method": …, "params": {…}}` and answers `{"ok", "result", "error"}`.

- **Queries** read the database and return at once: `chatList`, `threadWindow`, `threadChanges`,
  `search`, `status`, `draft`, …
- **Commands** record an intent and return once it is safe on disk: `sendDraft`, `sendNow`,
  `setMuted`, `setArchived`, `setRead`, `setDraft`, …
- Each method has a **mode**. `sync` methods only read (or flip a flag) and may be called
  directly on the UI thread, which is how switching chats has no blank frame. `async` methods go
  through one long-lived worker isolate. `op` methods can take long (pairing, a download, a
  wake-up): they answer `{"pending": id}` at once and finish as an event.
- **Events** come out of `kcore_next_event`, long-polled by a dedicated isolate. There are two
  kinds:
  - `Dirty`: a set of scopes that changed (`chats`, `status`, `settings`, `contacts`,
    `progress`, `thread:<id>`, `draft:<id>`, `media:<id>`, `avatar:<key>`). Changes are merged
    into one pending set, so there is never a backlog and a slow UI loses nothing: it reads
    again and gets the current state.
  - `Effect`: something the app must do exactly once and in order (post a notification, dismiss
    one, show the pairing emoji, announce a sign-out, report an error). Effects are numbered and
    queued without dropping.

### The database (`<data dir>/kmessage.db`)

| Table | Purpose |
| --- | --- |
| `conversations`, `participants` | What the phone says about each chat, in real columns |
| `messages`, `attachments` | Messages and their parts. `rev` is an engine-wide counter bumped on every change, so a thread can ask "what changed since rev N" |
| `messages_fts` | Full-text index (FTS5) over message text, kept by triggers |
| `conv_local` | What only this device knows: pin order, local pins, draft text, and changes the user made that the phone hasn't confirmed yet |
| `draft_attachments`, `local_files` | Files waiting in a composer or belonging to an unsent message |
| `outbox` | Every outgoing message until the phone confirms it |
| `pending_reads` | "Mark as read" made before the connection was up |
| `sync_state` | Per chat: how far the history download has got |
| `contacts`, `avatars`, `kv` | People, picture check times, settings and marks |

Rules the schema layer enforces: a full picture is never replaced by a thumbnail-only copy of
the same message; deletions are soft; `db.Open` fails loudly if SQLite was built without FTS5.

### Keeping in step with the phone

- **Lists.** After connecting the engine asks for the newest 25 chats and the full 150 at once
  and shows the short list as soon as it is back (the phone takes about 1 s for 20 chats and 3 s
  for 150). Archive and spam page on demand.
- **Left the inbox.** A chat the database has in the inbox that is missing from a fresh list,
  though recent enough to be in it, was archived or deleted elsewhere: the engine re-reads the
  archive and asks the phone about chats still unaccounted for. Pushed deletions (status 8) are
  handled directly; this is the fallback for a missed push.
- **Catch-up.** Chats that are unread or newer than the last notified message get their newest
  messages fetched in parallel; the open chat gets more.
- **Local changes.** Mute, unread, archive, block and delete are written to `conv_local` first
  and shown at once, then sent to the phone and read back. Each carries a logical clock value:
  a list the engine asked for *before* the phone confirmed a change can't undo it when it
  arrives late. A change the phone answered "success" to but didn't carry out is reported.
- **Throttling.** The phone announces when it is holding pushes back; the engine then polls the
  open chat and the recent list instead of waiting.
- **History download** runs at the lowest priority in its own slot: list every chat, catch up
  the ones with new messages, a shallow pass over all, then each chat to its start. It is
  resumable, re-asks once when an empty page follows a full one, and skips a failing chat for
  the run.

### The outbox

`queued → sending → accepted → confirmed` (the row is removed; the message lives in `messages`)
or `failed`.

- The message is written to the outbox before anything is sent. The id that ties the phone's
  echo to it is chosen locally, and the echo may arrive before the send request returns.
- A row is claimed with a single-row `UPDATE`, so two processes can never both send it.
- A row found in `sending` at start (the app died mid-send) is **never resent**: the engine
  reads the chat's newest messages and matches it, or marks it Not Delivered.
- After the phone accepts a message the engine asks for its status at 2, 5, 10 and 20 s and
  then every 30 s for 10 minutes, because the pushed status can be minutes late.
- Offline, rows stay `queued` and go out on reconnect; after 10 minutes they fail.
- `send_at` makes a row a scheduled message. One that is more than 10 minutes overdue, or was
  due before this launch, is held for the user to Send Now or Discard.
- Per chat the queue is first in, first out: files in order, then the text.

### Notifications

The engine decides, Dart posts. A persisted mark records the newest message already announced.
Messages arriving in a burst (a replay after reconnecting) are collected for 400 ms and judged
against the mark from before the burst, oldest first, so each notifies once, in order, also
across restarts. Muted chats, the chat on screen, messages already read and old messages that
were merely updated don't notify. A chat read elsewhere dismisses its notification.

On Android a wake-up ends with the number of the last effect it produced; Dart posts everything
up to that number and only then lets the listener dismiss Google Messages' own notification.

### The session slot

Google keeps two paired devices live; a third makes them take turns
([manual](manual.md#devices)). The policy (`engine/policy.go`) does nothing until this device is
actually pushed out, then recovers on fixed timings (phone on screen 4 s; desktop 15 s, backing
off to a 5-minute check; a send takes the slot first). The UI is never told who holds the slot;
an action that fails because of it reports its own error.

### Two processes, one data folder

The engine takes the folder's lock before opening the database. A second process (kcli beside
the app) opens the database read-only and never writes it. The app's own second launch asks the
first to show its window.

## The Flutter app (`app/lib/`)

```text
core_bridge/   api.g.dart (generated), engine.dart (worker isolate, event pump), ffi.dart
stores/        connection, chat_list, thread, composer, nav, settings, media, search, contacts;
               app.dart ties them together
services/      notifications, effects pump, android_bridge, desktop_shell, single_instance,
               google_signin, audio, voice recorder, updater, …
app/           bootstrap.dart: everything before the first widget
ui/shared/     behaviour any layout can reuse
ui/classic/    the current look
main_classic.dart
```

- **Stores** are plain `ChangeNotifier`s. Each listens for the dirty scopes it shows and reads
  again. A thread store loads a window, then asks for `threadChanges(since rev)`; rows are keyed
  by the locally chosen id while a message is pending, so the swap to the real one doesn't
  flicker.
- **Widgets** listen to the narrowest thing: a row to its row, a bubble to its message.
- **Startup**: `kcore_init` → single-instance check → `open` (lock, database, import with
  progress) → session key (Android) → `start`. Cached chats are on screen before the phone
  answers.
- **UI variants.** The UI is a replaceable layer chosen at compile time
  ([adding-a-ui.md](adding-a-ui.md)). Three rules, enforced by `test/architecture_test.dart`:
  stores are layout-free; `ui/shared` holds behaviour and a variant folder holds look; services
  never touch widgets.

Still in Dart, on purpose: navigation, the composer's text behaviour, audio and video playback,
voice recording, the tray and window, the sign-in window, posting notifications, and the
notification-action isolate (it writes `pending-actions.json`; the main isolate hands those to
the engine, which keeps them until connected).

## Android

`Engines.kt` keeps one Flutter engine per process so the connection runs with no window.
`GmListener.kt`, a notification listener, keeps the process alive and wakes kMessage when Google
Messages posts a notification. See [development.md](development.md#android) for the files and
the wake-up sequence.

## Why it is built this way

- **The engine is in Go** because the protocol library is, and because sync logic that lived in
  the UI could only run while the UI was up. One engine now serves the app, the background
  wake-up and kcli.
- **SQLite is in the core** (cgo, `mattn/go-sqlite3` with FTS5) so the UI thread never runs SQL
  and a query is one FFI call. cgo was already required on every target.
- **Tests use a fake phone, not mocks of the engine.** `gmfake.Phone` implements `gm.Client`;
  the engine under test is the real one with a real database, run under `testing/synctest`.
- **The boundary is generated** because hand-kept copies of the message shapes had drifted three
  ways.
