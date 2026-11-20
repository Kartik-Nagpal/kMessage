# kMessage

iMessage-style client for Google Messages (Linux/Windows first, Android later).
It speaks the Messages-for-Web protocol directly via [libgm](https://github.com/mautrix/gmessages/tree/main/pkg/libgm).

```
core/            Go module "kcore": stable wrapper around libgm
core/cmd/kcli/   Phase 0 dev CLI
core/ffi/        C ABI (libkcore.so / kcore.dll) loaded by the Flutter app via dart:ffi
app/             Flutter desktop app (Linux now, Windows next, Android in Phase 4)
```

## Build

Requires Go ≥ 1.26 (installed at `~/.local/go`; add `export PATH=$HOME/.local/go/bin:$PATH`).

```sh
cd core
go test ./...
go build -o bin/kcli ./cmd/kcli
```

## Desktop app (Phase 1)

Requires Flutter (installed at `~/.local/flutter`; add `$HOME/.local/flutter/bin` to PATH) and
`libgtk-3-dev`. The Linux CMake build compiles the Go core automatically.

```sh
cd app
flutter run -d linux          # or: flutter build linux --release
```

The app uses the same data dir as kcli (`~/.local/share/kmessage`), so it reuses the kcli pairing.
Set `KMESSAGE_DATA_DIR=/some/dir` to run with a separate (unpaired) state.
Logs: `~/.local/share/kmessage/kcore.log`. Cache: `cache.db` in the same dir.

### Controls (Phase 2)

| Where | Gesture (touch / mouse drag / two-finger trackpad) | Action |
|---|---|---|
| Chat row | swipe left | Delete (red) · Hide Alerts (purple); full swipe deletes |
| Chat row | swipe right | Read / Unread (blue); full swipe toggles |
| Chat row or pin | right-click | Pin/Unpin · Mark Read/Unread · Hide Alerts · Delete |
| Pin | long-press and drag onto another pin | reorder |
| Message | swipe right | reply |
| Thread | swipe left | reveal timestamps |
| Message | double-click, or hover → 🙂 | tapback (❤️ 👍 👎 😂 😮 🤔) |
| Message | right-click / long-press | tapbacks · Reply · Copy · Delete for Me |
| Composer | `+` | attach a file |

Keyboard: `Enter` send · `Shift+Enter` newline · `Esc` cancel reply · `Alt+↑/↓` previous/next chat ·
`Ctrl+Shift+P` pin/unpin · `Ctrl+Shift+U` toggle unread.

Pins, "unread", and mute state are **local to kMessage**: the protocol can't set pins or mark
unread, and it doesn't report mute state. On first sync, pins start from your Google Messages pins.

## Phase 0 runbook

### 1. Phone setup
On the phone, sign Google Messages into your Google account, then turn on
**Settings → Device pairing → pair with Google account**.

### 2. Get Google cookies
QR pairing is gone, so pairing needs your Google session cookies.

1. Open a **private/incognito window**, go to <https://messages.google.com/web> and sign in.
2. Export the cookies, using either method:
   - **Cookie-Editor extension** (allowed in incognito): Export → JSON → save as `cookies.json`.
   - **DevTools → Application → Cookies → `https://messages.google.com`**: copy
     `SID HSID SSID APISID SAPISID OSID __Secure-1PSIDTS` into
     `{"SID": "…", "HSID": "…", …}`.
3. **Close the private window without signing out.** Signing out invalidates the cookies.

`cookies*.json` and `session.json` are gitignored. Never commit them.

### 3. Pair, then test
```sh
./bin/kcli pair -cookies cookies.json      # tap the shown emoji on your phone
./bin/kcli list
./bin/kcli history <convID> -n 30
./bin/kcli send <convID> "hello from kcli"  # waits for the phone to echo it back
./bin/kcli react <convID> <msgID> 👍
./bin/kcli sendfile <convID> ~/Pictures/test.jpg -caption "pic"
./bin/kcli backfill -conv <convID>          # or -all; resumable, writes JSONL to ~/.local/share/kmessage/backfill
./bin/kcli tail -log soak.log               # leave running 24–48h for the session-lifetime soak
```
Add `-loglevel debug` before the command to see libgm internals, or `-json` for raw output.

### Phase 0 checklist
- [ ] Pairing succeeds; `kcli status` reconnects later without pairing again
- [ ] RCS and SMS send/receive round-trip; reactions, replies, and media work
- [ ] `backfill -all` reaches the oldest messages; note the throughput (msg/s)
- [ ] 24–48 h `tail` soak: session survives token refreshes (`session saved` lines); no `reauth_required`
- [ ] Open messages.google.com during the soak; kcli reclaims the session (`browser_inactive` → `connected`)
- [ ] RSS baseline (printed by `tail` every 10 min)

## Known issues (postponed)

- **Discoloration around the contact info header** in the conversation view: the header strip
  (avatar and name above the messages) is drawn in a different shade from the message area,
  so it looks like a mismatched band. Likely `_Header` in `app/lib/ui/conversation_view.dart`
  using `KColors.sidebar` instead of a translucent/blurred bar like iMessage's. Postponed to UI polish.
