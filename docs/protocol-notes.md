# Protocol notes

What kMessage knows about the Messages-for-Web protocol beyond what libgm implements, and how each
fact was learned. Structure only: no message text, names, numbers, ids, cookies or keys belong here.

Status words:

| Status | Meaning |
|---|---|
| **confirmed** | Seen from the web client, reproduced by our own request, and the change read back from the phone |
| **observed** | Seen in traffic recorded from the web client |
| **inferred** | Read from the web client's public JavaScript only |
| **measured** | Measured with kMessage or kcli against the real phone |
| **not possible** | The web client has no such request |

Survey state, 2026-12-11: script reading, a live capture from Chrome and reproduction through kcli
are done for archive, mute and unread. One test chat was used; everything was put back.

## How to look things up again

- **The web client's script.** `https://messages.google.com/web/authentication` loads one base
  bundle (`m=mw_b`) from `www.gstatic.com/_/messagesweb/_/js/...`; the other modules load from the
  same URL with `exm=mw_b/ed=1/.../m=<module>`. The module names are in the base bundle's
  `_ModuleManager_initialize` call. No sign-in is needed. Names are minified and change with each
  build, so search by string and by number, not by symbol.
- **Where the requests are built.** Class `BugleBackendService` in the base bundle. Every request
  goes through one function taking `{request, Qc: <request type number>, nd: READ|WRITE|ACK}`.
  Conversation actions go through a helper `(conversation, actionNumber)` that sets field 2 (action)
  and field 3 (conversation id) and nothing else. UI action names (`[Conversations] ARCHIVE_CONVERSATION`
  and so on) are plain strings and lead to the handler that calls the backend method.
- **Tools** (`core/`):
  - `kcli raw conv <id>` / `kcli raw list`: every field the phone sends, unknown ones marked `?`.
  - `kcli sniff`: pushed events, and replies to another web client's requests.
  - `kcli probe update -action N`: one identified action, to the named test chat only, with a
    before/after field diff.
  - `gmdecode -keys keys.json capture.jsonl`: decodes a browser recording (needs the page's
    `g_crypto_msg_enc_key` and `g_crypto_msg_hmac` from localStorage).
  - All print values as lengths unless `-show` is given.

## Conversation actions (`UPDATE_CONVERSATION`, request type 15)

Request: `action` = field 2, `conversationID` = field 3. Unless noted there is no other data.
libgm names 1, 2, 7, 8 and 17 only.

| Action | Meaning | Extra data | Status |
|---|---|---|---|
| 1 | Delete conversation (older phones) | delete data (field 6) | libgm |
| 2 | Unblock | reply field 3 holds an undo token | inferred (libgm: UNBLOCK) |
| 3 | Unarchive | none | **confirmed** (commit `afa3107`) |
| 4 | Archive | none | **confirmed** (commit `afa3107`) |
| 5 | **Mute** | none | **confirmed**: `Conversation` field 7 becomes 1 |
| 6 | **Unmute** | none | **confirmed**: field 7 is cleared |
| 7 | Block | participant data; fields 8, 9 on newer phones | inferred (libgm: BLOCK) |
| 8 | Block and report spam | as 7 | inferred (libgm: BLOCK_AND_REPORT) |
| 9 | Report spam without blocking | as 7 | inferred |
| 11 | Dismiss the spam banner | participant data | inferred |
| 12 | Report as not spam | participant data | inferred |
| 13 | Undo a block / unblock / report | the undo token from that action's reply | inferred |
| 14 | **Mark conversation as unread** | none | **confirmed**: fields 6 and 28 are set |
| 15 | Delete conversation on phones with a trash folder (the web client's menu says "Move to trash") | as 1 | inferred |
| 17 | Rename group | name (field 7) | libgm (RENAME_GROUP) |
| 18 | Dismiss the unknown-group banner | none | inferred |
| 20 | Unsubscribe from a business chat | reason (field 11) | inferred |
| 21 | Subscribe to a business chat | none | inferred |

Not used by the web client: 10, 16, 19.

Findings:
- **Mute is a real action (5 / 6), not the field kMessage sets today.** `SetMuted` in
  `core/messaging.go` sends `UpdateData{mute}` with action 0, the same shape the old, ineffective
  archive request had.
- **Mute state is reported** in `Conversation` field 7 (libgm doesn't define it): 1 while muted,
  absent otherwise. It arrives in the push that follows the action and in `GET_CONVERSATION`.
- **Mark-unread is action 14.** In the web client it is in the chat row's menu ("Mark as unread").
  Marking read again is an ordinary `MESSAGE_READ` of the newest message.
- **What the web client adds that we don't need.** Its requests also carry field 6 with the
  conversation id (6.1) and, for a 1:1 chat, the number (6.3). Our requests without field 6 have
  the same effect.
- **The phone pushes the changed conversation at once** (within 30 ms of its reply) to every
  connected client, so a read-back can also be done by waiting for the push.
- One unarchive from kcli got a reply without the success flag and the change showed only after
  the 3.3 s read-back window; a repeat behaved normally. Read-backs should allow for that.
- **Pinning is not possible from the web client.** There is no pin action, no "pin" wording and no
  write of field 26 anywhere in the script. `Conversation.pinned` (26) is read-only. **not possible**
- **The phone answers "success" to anything** (measured, commit `afa3107`), so every action needs a
  read-back.

## `Conversation` fields the web client reads

libgm's definition is in `gmproto/conversations.proto`. Differences:

| Field | libgm | Web client | Status |
|---|---|---|---|
| 6 | `bool unread` | read as a number, unread when `> 0`; 1 after mark-unread | **confirmed** as the unread flag; a count above 1 not seen |
| 7 | not defined | bool: muted | **confirmed** |
| 14 | not defined | bool: business (RBM) chat | inferred |
| 16 | not defined | string | inferred |
| 19 | not defined | message, used with 32 to pick the SIM | inferred |
| 25 | not defined | message, optional | inferred |
| 26 | `bool pinned` | bool, read only | inferred |
| 28 | `unknownTimestamp` | set when marked unread (last message time + 1 ms from the web client; the current time from kcli), cleared when read | **confirmed** |
| 30 | comment only | bool | inferred |
| 33 | "another latest message reference" | read marker: message id, time, and an optional count (field 3) | inferred |
| 38 | not defined | message: bool + string | inferred |
| 39 | not defined | message with two numbers (seen from the phone, 2026-12-11) | measured, meaning unknown |
| 40, 42 | not defined | bools | inferred |

## Request types

Numbers are libgm's `ActionType`. The web client sends these that libgm never does:

| Type | Name | What the web client uses it for | Status |
|---|---|---|---|
| 19 | LEAVE_RCS_GROUP | leave a group | inferred |
| 20 | ADD_PARTICIPANT_TO_RCS_GROUP | add a participant | inferred |
| 25 | RESEND_MESSAGE | retry a failed message: message id (2), two bools (3, 4) | inferred |
| 26 | GET_CONTACT_RCS_GROUP_STATUS | can this contact join an RCS group | inferred |
| 27 | DOWNLOAD_MESSAGE | fetch an MMS that needs downloading: message id (2) | inferred |
| 32, 33 | STICKER_USER_CONTEXT, FAVORITE_STICKER_PACKS | stickers | inferred |
| 48 | PREWARM | sent unencrypted before pairing completes | inferred |
| 49 | CONVERSATION_GROUP_NAME_SEARCH | search groups by name | inferred |
| 50 | LINK_RCS_IDENTITY | link RCS identity | inferred |
| 52 | PRE_FETCH_CONTACTS | contacts, paged | inferred |
| 53 | FETCH_BLOCKED_CONTACTS | the blocked list | inferred |
| 54 | REMOVE_PARTICIPANT_FROM_RCS_GROUP | remove a participant | inferred |
| 56 | FETCH_DESTINATIONS_TO_CONVERSATIONS | map contacts to existing chats, paged | inferred |

Other differences from libgm:
- `MESSAGE_READ` (10) has an optional field 4 (a count) besides conversation (2) and message (3).
- `NOTIFY_DITTO_ACTIVITY` (22) field 2 is 1 for user activity and 2 for "tab closing" (with a bool
  in field 3). libgm uses this request as its ping.
- No scheduled-send request exists in the web client. **not possible**

## Session, resync and timing

| Fact | Status |
|---|---|
| `GET_UPDATES` (16) carries field 2 = the client's current time (corrected with `/web/timesource`), not a "since" value. There is no request that returns what changed since a point in time | inferred |
| The first `GET_UPDATES` uses the session id as its request id; a reply to `BROWSER_ACTIVE` adopts the id the phone names | inferred |
| Every reply carries field 9 on `RPCMessageData` (libgm: `bool3`): true means "you are not the active client". The web client treats it exactly like a `BROWSER_INACTIVE` alert | inferred |
| Replies are delivered to every web client; each ignores ids it didn't send. This is why kMessage's log shows "Got unexpected response" while a browser is in use | inferred (matches kcore.log, 2026-12-10) |
| The web client never takes the slot back by itself. Preempted: a "Use here" dialog. Idle too long (alert 8): a "Continue" dialog, then a full page reload | inferred |
| `BROWSER_INACTIVE_FROM_TIMEOUT` (7) and `OBSERVER_REGISTERED` (10) are ignored within 30 s of starting a session | inferred |
| Activity is reported at most once a minute, and only while active | inferred |
| Updates are de-duplicated by time: an update for a chat or message older than one already applied is dropped | inferred |
| Connection display: no data 7 s after a request shows "connecting", 15 s shows "not connected" | inferred |
| A 3 s timer that fires late means the machine slept: the page reloads | inferred |
| Phone clock offset is measured from reply timestamps and applied to times shown | inferred |

Already known from kMessage itself (numbers are under "Measurements from 0.2" below):
- One web client receives pushes at a time; a push can be minutes late while requests are answered
  at once (measured 2026-12-10: 2 min 44 s).
- The phone reports no per-chat message total (`total=0`); an empty page after a full one can be a
  false end of history.
- The tmpId must be a UUID or the phone doesn't echo it; the echo can arrive before the send returns.
- A chat list of 20 is answered in about 1.1 s, of 150 in about 3.2 s; a 50-message page in about
  350 ms.
- Replayed events after a reconnect are flagged old, unreliable, and can arrive newest first.
- The phone answers a request over the long poll that is open when it answers, not the one that was
  open when it was asked. A request sent just before a reconnect is answered on the new long poll;
  libgm matches it only if the same client is still waiting for it (0.2's phone logs, 2026-12-12:
  37 answers dropped as "Got unexpected response" in 37 hours, each a 60 s timeout).

### Observed in the live capture (Chrome 158, 2026-12-11)

| Fact | Status |
|---|---|
| On connect the web client sends, in one burst: `IS_BUGLE_DEFAULT`, `GET_UPDATES` (id = session id), `FETCH_BLOCKED_CONTACTS`, `LIST_CONVERSATIONS` (on the annotation channel), two `PRE_FETCH_CONTACTS`, then `FETCH_DESTINATIONS_TO_CONVERSATIONS` and thumbnails | observed |
| Opening a chat sends `GET_CONVERSATION_TYPE` and `LIST_MESSAGES`, and `MESSAGE_READ` (conversation, newest message id) if it was unread | observed |
| Idle for 2 minutes: the web client sends nothing, no pings. The server sends a heartbeat every 10 s | observed |
| Each received message is acknowledged about 0.5 s later (libgm batches every 5 s) | observed |
| **Two clients were active at once.** kcli connected and received `BROWSER_ACTIVE`; the browser got no inactive alert, no reply flagged "not active", and no "Use here" dialog; both then received the pushes for changes the browser made | observed; explained under "How many devices can be active" |
| When its long poll drops, the web client opens a new one; the server answers "ack count 0" and "start read". The web client sends no `GET_UPDATES` or list request afterwards | observed (the outage test only blocked new requests; the open stream kept delivering) |
| **A chat deleted on the phone is pushed with status 8 (`TRASH_FOLDER`)**, not 3 (`DELETED`), to every connected client | observed |
| **Pushed conversation events can lack field 1 (the conversation id).** For the test chats (SMS short codes) the id was only in field 31.1, which is where the web client falls back to. `GET_CONVERSATION` replies do have field 1 | observed |
| Replies to the browser's requests did not show up in kcli. Replies are delivered per pairing: only connections on the same pairing see each other's replies | measured |

## How many devices can be active (measured 2026-12-11)

"One active device" is wrong. What was measured, with kcli on the desktop pairing, the kMessage
app on two phones (each its own pairing) and Chrome:

| Setup | Result |
|---|---|
| Two connections on **one pairing** (kcli twice; or kcli beside the desktop app) | Neither is bumped. The older connection gets a `BROWSER_ACTIVE` alert for the newer one's session and sees its replies. A pairing is one device |
| **Two pairings**, both libgm (desktop pairing + one phone) | Both stay active and both receive pushes, whichever takes the slot last. No inactive alert on either, checked in both orders |
| Two libgm pairings **+ a real browser** | All three active |
| **Three libgm pairings** (desktop pairing + two phones) | Bumping starts at once. The third to take the slot gets one of the other two told `BROWSER_INACTIVE` within a second; an on-screen phone reclaims a few seconds later, which bumps another; the one that doesn't reclaim stays out |

- libgm pairs as device type `TABLET` (`util.BrowserDetailsMessage`); the browser pairs as web.
  The web client's own text says a phone allows "up to 2 tablet devices at the same time". The
  measurements match: **two tablet-type devices may be active together, and a web-type one does
  not count against them.**
- The bumping kMessage's session policy was written for (66 inactive alerts on 2026-12-08 and
  2026-12-10) happened with three kMessage devices open. With two there is none.
- Which of the two active devices gets bumped by a third was not pinned down (it was not simply
  the one that had held the slot longest). In the three-device run each on-screen phone showed
  "Active on another device" only for a few seconds before taking the slot back; the client that
  never reclaims (kcli here) is the one that ends up out.
- Not tested: whether a libgm client that pairs as `WEB` gets its own slot beside two tablets (a
  real browser does), and whether two web-type clients bump each other (the web client's "open in
  more than one tab or browser" dialog suggests they do).

Also seen when a client connects: alerts 22 (`PUSH_THROTTLING`), 27
(`PUSH_THROTTLING_IN_DARK_LAUNCH`) and, 20 s later, 24 (`PUSH_THROTTLE_ENDED`). The phone
announces when it is holding pushes back, which may be the late pushes measured earlier. kMessage
currently ignores these alerts.

## Still to settle

1. A libgm client paired as `WEB`: does it get a third slot? If so, one kMessage device could
   register as web and three devices would stop competing.
2. What an inactive client still receives.
3. Whether kMessage drops pushed conversation updates that have no field 1. If it does, that
   would explain the "chat archived elsewhere whose update was missed" case. (0.3 takes the id
   from field 31.1 when field 1 is empty, and keeps the pull check as the fallback.)
4. A true network outage (connections killed), to see what the server replays.
5. Whether field 6 ever exceeds 1.
6. `RESEND_MESSAGE` (25) on a failed send.

## What this meant for the 0.3 engine

Written before the engine was rebuilt; all of it is now how `core/engine` works, except where
marked.

- **Mute becomes synced state**: actions 5/6 to write, field 7 to read. The current `setMuted`
  request has no effect on the phone and goes. Builders and the reader are in `core/gm/gm_actions.go`.
- **Unread becomes synced state**: action 14 to write, field 6 to read, `MESSAGE_READ` to clear.
  The device-only unread flag goes.
- **Pins** stay as planned: Google decides, the device keeps order and its own local pins.
- **Resync** stays pull-based: list and fetch again. There is no cheaper request to copy.
- **Slot loss can be detected on any reply** (field 9), without waiting for an alert that may be late.
- **An inactive device may still be able to follow other clients' replies**, to be measured.
- **Retry of a failed send** has its own request (25). *Not used*: it was only ever read from
  the script, and the engine sends only requests that are confirmed. Try Again sends a new message.
- **Deleted chats**: treat status 8 like deleted, and take a conversation's id from field 31.1
  when field 1 is empty. With that, "a chat deleted on the phone leaves the inbox" needs no extra
  request.
- **The slot rules only matter from the third kMessage device on.** With a computer and one
  phone, both are active and both get pushes, so there is nothing to reclaim, the "active on
  another device" banner never shows, and the phone's wake-up path is only needed for a dead
  connection. The policy should do nothing until an inactive alert actually arrives, and the docs
  should say "two devices at once, a third takes turns".
- **Show push throttling.** Alerts 22/24/27 could set a state the reconciler uses to poll while
  the phone is holding pushes back.
- **Acknowledge sooner.** The web client acks in 0.5 s; libgm's 5 s batches may be part of why
  pushes arrive late. *Not measured yet.*

## Rebuild measurements (2026-12-11)

Numbers taken while rebuilding the engine in Go, kept here so they aren't lost before the docs are
reorganised.

| What | Result |
|---|---|
| SQLite in the core | 3.54.1 with FTS5, through `mattn/go-sqlite3`; checked inside the app on Linux and on a Galaxy Z Fold5 (Android 17, 16 KB aligned) with `selfCheck` / `kcli dbcheck` |
| Core library size, stripped | Linux 11.3 → 13.2 MB; Windows 10.1 → 11.9 MB |
| Cold build of the core | about 30 s (the SQLite C source compiles once, then is cached) |
| Import of the old cache (a copy of the real desktop data) | 151,398 messages and 1,029 chats in 3.3 s; nothing skipped |
| Database size | 70 MB (JSON rows) → 43 MB (columns), search index included |
| Search parity, old cache vs imported | identical hit counts for six queries (39 to 30,673 hits) |
| Search, newest 200 hits of 2,012 | 3 ms |
| Newest 100 messages of a 69,934-message chat | under 0.1 ms |
| Windows (GitHub's Windows runner) | the cross-built core runs and has FTS5; a running `.exe` and a loaded DLL can both be renamed aside and replaced, which the in-place updater relies on (`core/update/swap_windows_test.go`) |
| CI | every push builds a Linux tarball (20 MB), a debug APK (112 MB) and a Windows zip (35 MB) |
| Asking for a chat that doesn't exist (`GET_CONVERSATION`, made-up id) | the phone answers success with an empty conversation, not an error (measured). The engine reads that as "the phone has no such chat", which is how a chat deleted on the phone while this device wasn't listening leaves the inbox |
| The engine's first sync on an empty database (`kcli sync -archive`, through the desktop's sign-in, reads only) | 12 s to connect and read the inbox (150 chats), the archive (253) and spam (196) |
| `kcli diff` of that against the old app's cache | 402 chats in both agree on folder, unread and name; 2 differ only in their newest message (it arrived after the old app was last open) |
| The engine on the imported cache (a copy), then a read-only sync on top | 774 inbox, 254 archived chats after import; chat-name and message search for a common word: 8 chats and the newest 200 messages in 36 ms; after syncing, 3 chats had left the inbox (found by the missing-from-the-list check) and the spam folder's 196 chats were known |
| The engine's history download into an empty folder (`kcli sync -history`, the desktop's sign-in, reads only), first 25 minutes | 1,024 chats listed; 967 downloaded to their start; 43,329 messages in about 1,750 pages (around 70 pages a minute, 265 to 375 ms a page); no failed request, no skipped chat; the search index matched the messages and SQLite's integrity check passed |
| Background wake-up on the Fold5 with the test app (fake phone inside), process freshly started with no screen | from the triggering notification to the Dart entry point 0.5 s; engine open 0.2 s; caught up, both missed messages announced and "drained" sent 0.55 s later: 1.3 s in all. The triggering notification was taken down only after kMessage's own was posted |
| In-app update on the Fold5 (test app, two debug builds, a local update server) | found, downloaded (130 MB) and verified within 20 s of start; after one tap the system replaced the app in about 2 s **with no confirmation** (`USER_ACTION_NOT_REQUIRED` was honoured). The one-time "allow installs from kMessage" screen came first. Android closed the app; in one of the three runs where this was watched it reopened it by itself. The "package replaced" broadcast was seen dropped (`onApplicationCleanupLocked`: the system stopped the app a second time while delivering it), so the "kMessage was updated" notification is also posted when the notification listener restarts |
| In-app update on Linux (test app installed to `~/.local/lib/kmessage` under a throwaway home, a local update server) | the 21 MB tarball was found, downloaded and verified within 20 s of start; one press of the banner swapped the install folder and the new version was running about 2 s later, with no leftover `.new`/`.old` folders and the download removed |
| Import through the app (Linux test build on a copy of the real 0.2 cache) | progress screen, then the chat list with the imported pins; 151,398 messages in 2.7 s; `cache.db` gone, `import-report.json` written, nothing skipped |
| Import on the Fold5 (test app, a copy of the real 0.2 cache: 74 MB) | 151,398 messages and 1,029 chats in 4.6 s; the app was usable 5.5 s after its start |
| A throwaway second UI variant (one column of plain text, about 80 lines) written from `docs/adding-a-ui.md` | passed the variant contract suite and the import rules, built with `-t lib/main_tiny.dart --dart-define=KM_VARIANT=tiny` and started (`variant=tiny`); then deleted. The suite caught one gap in it (a message being sent wasn't shown) |
| Share into kMessage and a simulated sign-out on the Fold5 (test app) | Android's Share opened "Send to…", the text landed in the picked chat's box unsent (twice, which was a bug and is fixed). Simulate sign-out showed the sign-in screen and one "kMessage was signed out" notification and wrote `needs_reauth`; a restart cleared all three |

## Measurements from 0.2

Taken on the previous version (Dart engine, JSON-row cache) and kept as the baseline. They are
about the phone and the network more than about kMessage, so they still hold.

**History download** (real account, 2026-11-20):

| | |
| --- | --- |
| First full download | 150,824 messages across 1,018 chats in 51 min (3,880 requests, no failures) |
| Per request | about 350 ms median (560 ms max) for 50 messages, plus a 300 ms pause: 50–75 messages a second |
| Restart catch-up | 25 s, 5 requests (only chats with new messages are fetched) |
| Search speed | 3–22 ms per query (2+ characters) over 150,845 messages |
| Open oldest hit | about 0.45 s for the oldest message in a 69,669-message chat |

The phone reports no per-chat message total, so progress is counted in chats, and an empty page
right after a full one is asked for once more before a chat is marked complete (a false "end of
history" would cut search and scrollback short).

**Startup** (Galaxy Z Fold5, profile build, Wi-Fi, 151k cached messages, 2026-12-10; four cold
starts; times from the start of the app's code):

| | |
| --- | --- |
| Tap to first frame (Android's own launch time) | 460–500 ms |
| Chats on screen (from the cache) | 110–130 ms |
| Connected | 340–430 ms |
| Newest chats current | 2.0–2.4 s |
| Whole chat list (150) current | 4.3–5.2 s |
| Background wake-up: connected → caught up and notified | 0.84 s (one sample) |

The phone answers a list of 20 chats in about 1.1 s and of 150 in about 3.2 s, and that round
trip is the whole wait; hence the short list first. libgm itself waits about 3 s after
connecting before it takes Google's active slot.

**A late push** (2026-12-10): a message was sent and answered within 2 seconds, and its status
update reached kMessage 2 minutes 44 seconds later, while every request in between was answered
at once. Hence the status follow-ups at 2, 5, 10, 20 s and then every 30 s.

**Desktop memory**: about 332 MB RSS (228 MB PSS) for a release build with the full cache, flat
while history downloads. From `/proc/<pid>/smaps` with an NVIDIA GPU: about 100 MB NVIDIA
driver, 46 MB Mesa/LLVM, 13 MB Flutter engine, 11 MB WebKitGTK (the sign-in plugin), 10 MB Go
core code; the Dart heap is about 25 MB. Roughly 90 MB is kMessage itself.

## Known gaps

- **No way to pin from outside the phone.** The web client has no pin request. A lead, not
  confirmed: in the update request the status field has the same number (12) as in the
  conversation itself, so the request may reuse the conversation's field numbers, which would
  make field 26 the pin flag. A capture of the phone's own traffic would settle it.
- **Conversation actions seen but not identified**: see the table under "Conversation actions".
- **Not yet confirmed on a real device**: whether Samsung's battery management closes the
  background connection overnight.
