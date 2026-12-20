# kMessage

![kMessage on Linux: chat list with pinned conversations, and an open group chat](docs/screenshot.png)

*Screenshot with made-up demo data.*

A desktop and phone client for Google Messages on Linux, Windows and Android.
It speaks the Messages-for-Web protocol directly via [libgm](https://github.com/mautrix/gmessages/tree/main/pkg/libgm).

**Unofficial.** kMessage is not made by, affiliated with or endorsed by Google. It signs in with
your Google account the way messages.google.com does; Google can change the protocol or the
sign-in at any time, which can break kMessage until it is updated. Use it at your own risk.

```
core/            Go module "kcore": stable wrapper around libgm
core/cmd/kcli/   Phase 0 dev CLI
core/ffi/        C ABI (libkcore.so / kcore.dll) loaded by the Flutter app via dart:ffi
app/             Flutter app (Linux, Windows, Android)
```

## Install

One command builds kMessage, installs it on this computer and on every plugged-in Android phone,
and (re)starts it everywhere:

```sh
./install.sh                # Linux
.\install.ps1               # Windows (PowerShell)
```

| Linux | Windows | |
|---|---|---|
| `--desktop` | `-Desktop` | this computer only |
| `--phones` | `-Phones` | phones only |
| `--release` | `-Release` | release APK instead of debug (release key if set up, see README "Releases") |
| `--no-launch` | `-NoLaunch` | install without (re)starting the app |

- **Phones:** turn on USB debugging (Settings → Developer options), plug in, unlock, and tap
  **Allow** on the "Allow USB debugging?" prompt. Phones that haven't been allowed are listed and
  skipped.
- **Linux:** the app runs from `app/build/linux/x64/release/bundle/` and adds itself to the app
  grid on first launch.
- **Windows:** the app runs from `app\build\windows\x64\runner\Release\`. If PowerShell blocks the
  script, run `powershell -ExecutionPolicy Bypass -File .\install.ps1`.
  Go isn't needed, since the repo carries the Go core prebuilt (`core/bin/kcore.dll`; see [Windows](#windows)).
- **Toolchains:** Flutter is needed everywhere, the Android SDK for phones, and Go for the core (on Linux and for phones). The
  scripts also look in `~/.local/flutter` and `~/.local/android`. Setup details are in
  [Desktop app](#desktop-app-phase-1), [Windows](#windows) and [Android](#android) below.

## Build

Requires Go ≥ 1.26 (installed at `~/.local/go`; add `export PATH=$HOME/.local/go/bin:$PATH`).

```sh
cd core
go test ./...
go build -o bin/kcli ./cmd/kcli
```

## Desktop app (Phase 1)

Requires Flutter (installed at `~/.local/flutter`; add `$HOME/.local/flutter/bin` to PATH) and
`libgtk-3-dev libwebkit2gtk-4.1-dev libsoup-3.0-dev` (WebKitGTK for the sign-in window) and
`libmpv-dev` (video and audio playback). Recording voice messages also needs `pulseaudio-utils`
and `ffmpeg` at run time. The
Linux CMake build compiles the Go core automatically.

**Signing in**: on first launch (or when Google signs you out) click **Sign in with Google**. A
browser window opens on Google's sign-in page; once you reach messages.google.com kMessage reads
the cookies from that window, closes it, and shows the pairing emoji. The window's profile is
wiped before and after, so only `session.json` is stored. **Advanced: paste cookies** keeps the
manual export (Phase 0 runbook) as a fallback, e.g. if Google refuses sign-in in an embedded
browser.

```sh
cd app
flutter run -d linux          # or: flutter build linux --release
```

**Where the sign-in is kept**: `session.json` in the data folder holds the pairing keys and your
Google cookies, so whoever can read it can read and send your messages. It is encrypted
(AES-256-GCM) with a key the operating system keeps: the desktop keyring on Linux (Secret
Service: GNOME Keyring, KWallet) and Windows (Credential Manager), and the Android Keystore on
phones (the key is in `session.key`, wrapped by a Keystore key that never leaves the device).
The file stays a file because it is rewritten on every connect and is bigger than some keyrings
take. An older plain `session.json` is encrypted the next time it is saved; kcli uses the same
key. Settings → Account → **Sign-in storage** shows which it is.
- **No keyring on the computer** (a bare window manager, a server): the session stays a plain
  file only your user can read (mode 0600), as before, and kMessage says so once.
- **Keyring locked or not running**, with an encrypted session: kMessage reports a connection
  problem and leaves the file alone; it never overwrites a session it can't read. Unlock the
  keyring and restart.
- **Key gone** (keyring wiped, app data restored to another phone): the session can't be read,
  and kMessage asks you to sign in again.
- **File damaged** (truncated, say by a crash or a full disk): kMessage asks you to sign in
  again, whether or not the keyring is available; signing in replaces the file.

The app uses the same data dir as kcli (`~/.local/share/kmessage`), so it reuses the kcli pairing.
Set `KMESSAGE_DATA_DIR=/some/dir` to run with a separate (unpaired) state.
Logs: `~/.local/share/kmessage/kcore.log`. Cache: `cache.db` in the same dir.

### Controls (Phase 2)

| Where | Gesture (touch / mouse drag / two-finger trackpad) | Action |
|---|---|---|
| Chat row | swipe left | Delete (red) · Hide Alerts (purple) by default; full swipe fires the first |
| Chat row | swipe right | Read / Unread (blue) by default |
| Chat row or pin | right-click | Pin/Unpin · Mark Read/Unread · Hide Alerts · Archive/Unarchive · Block/Unblock · Delete |
| Pin | long-press and drag onto another pin | reorder |
| Message | swipe right | reply (RCS chats only; SMS/MMS can't carry replies) |
| Thread | swipe left | reveal timestamps |
| Message | double-click, or hover → 🙂 | tapback (❤️ 👍 👎 😂 😮 🤔) |
| Message | right-click / long-press | tapbacks · Reply (RCS) · Copy · Open/Copy Link · Forward… · Delete for Me |
| Message | right-click / long-press → **Forward…** | "Forward to…": pick a chat; the message's text goes to its message box and its pictures, videos and files to its thumbnails (after any draft already there). Nothing is sent until you press Send, so you can add a comment first |
| Message marked **Not Delivered** | click / tap it | Try Again · Copy · Delete. It stays (also after a restart) until you pick one; Try Again sends it as a new message |
| Video in a message | click / tap ▶ | downloads it and plays full screen (Space play/pause · Esc or swipe down closes) |
| Audio in a message (a voice message, a song) | click / tap ▶ | downloads it and plays in the bubble; click or drag along the bar to jump. One clip plays at a time. A format kMessage can't play shows **Open in another app** |
| Composer, RCS chat, nothing typed or attached | click / tap the microphone | records a voice message: ✕ cancels, ■ stops and puts the clip with the thumbnails (▶ there plays it back), and it goes with Send |
| Composer, RCS chat, nothing typed or attached | hold the microphone | records while held and **sends when you let go**; slide away from the button (it turns grey) and let go to cancel; where you let go decides. A press shorter than half a second is a tap, so it never sends by itself, and a press the system interrupts (a scroll, a system gesture) never sends |
| Link in a message | click / tap | opens in your browser (emails open your mail app) |
| Composer | `+` | attach photos, videos or files: they wait as thumbnails above the text box (scroll sideways, ✕ removes one) and go with Send |
| Open chat (desktop) | drag files, or a picture from a web page, onto it | "Drop to attach": they join the thumbnails above the text box |
| Composer | `Ctrl+V` (desktop), or **Paste** in the text menu | copied files or a copied picture (a screenshot, "Copy image") join the thumbnails; text pastes as text |
| Composer (Android) | pick a picture, GIF or sticker in the keyboard, or a picture in its clipboard | joins the thumbnails |
| Composer | type or attach, then leave the chat or close kMessage | the draft waits in that chat (text and thumbnails, also after a restart) and its row in the list shows **Draft: …** until you send or clear it. Drafts stay on this device |
| Another Android app | **Share** → kMessage | "Send to…": pick a chat; the files go to its thumbnails and text to its message box. Nothing is sent until you press Send. Archived chats aren't listed but are found by typing in the search box (the same in "Forward to…") |
| Chat, compose, Archived (phone layout) | swipe in from the left edge, or right anywhere in a thread except on an RCS bubble (that replies), or Android's back gesture | the page slides away with your finger over the one beneath (let go early to stay) |
| Chat list (phone layout) | pull down | reveal the search field |

Links: `https://…`, `www.…`, bare domains like `example.com` or `bit.ly/x`, and email addresses are
underlined and clickable. A single click waits a moment, since a double-click on the bubble opens
tapbacks.

Capitalization: each sentence starts with a capital letter (Settings → Capitalize sentences). On
Android the keyboard starts in Shift, as other apps do. On desktop the first letter is capitalized as
you type it; to keep it lowercase, press Backspace and type it again.

Voice messages are AAC (`.m4a`), mono, about 360 KB a minute, and stop at 5 minutes (the clip
then waits with the thumbnails). The microphone only shows in RCS chats: in an SMS chat a clip
would go as an MMS, which carriers cap at about 1 MB; an audio file can still be attached there
with `+`. On Linux recording needs `parecord`, `pactl` and `ffmpeg`
(`sudo apt install pulseaudio-utils ffmpeg`); without them the button says so. Android asks for
the microphone the first time. Leaving the chat while recording drops the recording.

Swipes follow iOS: rows and bubbles settle with a spring, resist past their limits, and give a
haptic tick (on phones) when a full swipe or a reply arms and again if you back off. Lists bounce
at both ends.

Keyboard: `Enter` send · `Shift+Enter` newline · `Esc` cancel reply · `Alt+↑/↓` previous/next chat ·
`Ctrl+Shift+P` pin/unpin · `Ctrl+Shift+U` toggle unread · `Ctrl+F` search · `Esc` (in search) clear ·
`Ctrl+N` new message.

**New message**: the pencil button (or `Ctrl+N`) opens the composer. Type a name or number in
"To:"; suggestions come from your phone contacts plus everyone in your existing chats (the
protocol only returns ~50 phone contacts). Enter takes the first suggestion or the typed number;
Backspace removes the last recipient. Two or more recipients create an RCS group with an optional
name. Sending opens the chat (or your existing chat with that person).

Swipe actions are configurable in **Settings** (gear icon): Read/Unread, Pin, Hide Alerts, Archive,
Delete, or None. Settings also has theme (system/light/dark), font, text size, notifications,
Enter-to-send, capitalization, and typing-indicator options.

**RCS chats** (Settings): shows the phone's own "Send read receipts" and "Show typing indicators"
settings. They belong to Google Messages (Settings → RCS chats) and the protocol can only read
them, so kMessage shows them and goes along with them: with typing indicators off on the phone,
kMessage sends none either and its own switch is greyed out. Read receipts are sent by the phone
when a chat is read, here or there, according to its setting.

**Search** (Phase 3): Google Messages has no server-side search, so kMessage downloads your
history from the phone in the background and indexes it locally (SQLite FTS5, prefix and
accent-insensitive). The search box matches chat names/participants and message text, newest
first; clicking a message opens the chat scrolled to it. Download progress and an on/off switch
are in **Settings → Search**. Each run lists every inbox and archive chat, catches up chats that
got new messages since the last run, fetches the newest pages of every chat, then the rest of
each history. It resumes where it stopped and pauses while the phone is offline. Throughput
(counts and timings only) is logged to `<data dir>/backfill.log`.

Measured on the real account (2026-11-20):

| | |
|---|---|
| First full download | 150,824 messages across 1,018 chats in 51 min (3,880 requests, no failures) |
| Per request | ~350 ms median (560 ms max) for 50 messages, plus a 300 ms pause → ~50–75 msg/s |
| Restart catch-up | 25 s, 5 requests (only chats with new messages are fetched) |
| Local cache | ~71 MB SQLite including the search index |
| Search speed | 3–22 ms per query (2+ characters) over 150,845 messages |
| Open oldest hit | ~0.45 s for the oldest message in a 69,669-message chat |

The phone reports no per-chat message total (`total=0`), so progress is counted in chats, and
an empty page right after a full one is re-requested once before a chat is marked complete
(a false "end of history" would truncate search and scrollback).

**Contact photos**: chat rows, pins, the conversation header and suggestions show contact and
group photos from the phone, cached in `<data dir>/avatars` and refreshed at most daily (initials,
tinted with the phone's contact colour, otherwise).

**Tray & start on login** (Settings → Desktop): with "Keep running in tray" on (default), closing
the window hides it to the tray so notifications keep arriving; the tray icon shows a red dot when
there are unread chats, and its right-click menu has Show kMessage / Quit. "Start on login" adds an
autostart entry (`~/.config/autostart/kmessage.desktop` on Linux, the Run key on Windows) that
launches kMessage hidden (`--hidden`). Stock GNOME has no tray: on Ubuntu, turn on "Ubuntu
AppIndicators" in the Extensions app. Without a tray, closing the window quits as usual (and
`--hidden` starts visible) so kMessage never ends up running with no way back. Only one copy runs
per data folder; launching it again brings back the running window.

**Archived chats**: the archive-box button next to the gear opens the Archived view, which pages
through the phone's whole archive folder (cached locally, so it opens instantly next time).
Archiving is checked against the phone, and says so if the phone didn't do it. A chat archived
somewhere else (Google Messages, another kMessage) whose update was missed leaves the inbox on
the next refresh: when a chat the cache has in the inbox is missing from the phone's list
though it is recent enough to be in it, kMessage re-reads the archive.
Right-click or swipe a chat there to **Unarchive** it; archived rows always offer Unarchive on
swipe-left, whatever the swipe settings. `‹` returns to Messages.

**Send later**: right-click (or long-press) the send button → **Send Later…** and pick a time.
The message shows as a dimmed bubble ("only while kMessage is running"); click it to Send Now,
Edit or Delete. The protocol can't schedule, so kMessage sends it itself while running and
connected. Anything more than 10 minutes overdue (kMessage was closed or offline) is never sent
silently: a banner asks you to **Send Now** or **Discard**. A scheduled message that fails to
send becomes a **Not Delivered** bubble like any other failed send; Try Again there is its only
retry.

**Chat details**: click the name at the top of a conversation. The page (it slides in on the
phone layout and replaces the chat on desktop; `‹`, back, a swipe to the right or Esc returns) shows who is in the chat with
their numbers (click a person to open your chat with them), switches for **Hide Alerts** and
**Pin**, **Rename Group…** (RCS groups), Archive, Block and Delete, and three lists of everything
shared in the chat: **Photos & Videos**, **Files** and **Links**. Click an item to open it;
right-click or long-press → **Show in Chat** jumps to its message. The lists are built from the
messages already downloaded to this device, so for a chat whose history isn't complete yet
(Settings → Search) they say so and fill in as the download goes. Right-click or long-press the
name for the quick menu (same as right-clicking the chat's row).

**Block / Spam**: right-click a chat → **Block…** (optionally "Block and Report Spam"); the chat
moves to **Spam & Blocked**, reached from the top of the Archived view, where right-click or
swipe offers **Unblock**. From the CLI:
`./bin/kcli list -folder archive -all`.

**Pins** sync from Google Messages: on every connect, chats pinned on the phone are pinned here
(new ones go at the end; the order is kept on this device). A chat is unpinned only when Google
reports it as unpinned. Pinning *from* kMessage is local-only (see Known issues).
"Unread" and mute state are also local: the protocol can't mark unread and doesn't report mute.

## One active device

Google Messages sends updates to one web client at a time. When kMessage runs on a computer and a
phone (or messages.google.com is open), whichever took the slot last is live and the other hears
nothing until it takes it back. If both took it back right away they would steal it from each
other every few seconds, each missing updates in between (late notifications, a message stuck on
"Sending…"). So kMessage follows rules (`app/lib/services/session_policy.dart`):

- **The phone app, while it is on screen, keeps the slot.** If something takes it, the phone
  takes it back 4 seconds later (at once on a tap); the pause lets a computer finish a check.
- **Phone in the background** never takes the slot by itself. Each Google Messages notification
  wakes kMessage, which takes the slot for a few seconds, fetches what arrived and notifies
  (see [Android](#android)).
- **Computer** takes the slot when you send a message, or click the **Active on another device —
  tap to use here** banner; just using the window doesn't. After losing the slot it takes it back
  once, 15 seconds later, which leaves a background phone time for its fetch. If it loses the
  slot again within 20 seconds of taking it, the phone app is in use: the computer then only
  checks in every 5 minutes (it takes the slot, fetches and notifies, and keeps the slot if the
  phone doesn't take it back). So while you are using the phone, the computer shows the banner,
  its chats and notifications can be up to 5 minutes behind, and opening a chat there shows
  what it already has.
- After taking the slot, kMessage reloads the chat list and the open chat and notifies for
  anything that arrived meanwhile. A scheduled message that comes due takes the slot too.
- **"Sending…" doesn't wait for the phone's update.** The phone pushes "sent" and "delivered"
  as updates, and a push can be late: measured on 2026-12-10, a message was sent and answered
  within 2 seconds, and its update reached kMessage 2 minutes 44 seconds later, while every
  request in between was answered at once. (A device that lost the slot gets no updates at
  all.) So after the phone accepts a send, kMessage asks for the chat's newest messages 2, 5, 10
  and 20 seconds later while the bubble still says "Sending…", then every 30 seconds for up to
  10 minutes. Incoming messages still depend on the push.
- `kcli` still takes the slot back by itself, so running it next to the app makes the two trade it.

## Windows

Flutter can't cross-compile a Windows app from Linux, so the app is built on the Windows PC.

1. Install [Flutter](https://docs.flutter.dev/get-started/install/windows/desktop) with Visual
   Studio 2022 ("Desktop development with C++"), and Git.
2. The Go core (`kcore.dll`) is committed at `core/bin/kcore.dll`, cross-compiled on Linux, so the
   Windows PC needs neither Go nor a C compiler. After changing anything in `core/`, rebuild it on
   Linux (needs `sudo apt install gcc-mingw-w64-x86-64`) and commit it:
   `core/build-windows-dll.sh`. `install.sh` warns when the DLL is behind `core/`, and `install.ps1`
   warns when it builds with an old one.
   Without the DLL, the CMake build compiles the core itself. That needs Go and a MinGW-w64 gcc on
   PATH (e.g. MSYS2 `pacman -S mingw-w64-ucrt-x86_64-gcc`), and `install.ps1` stops early if either is missing.
3. `cd app && flutter build windows --release` → `build\windows\x64\runner\Release\kmessage.exe`.
   Data lives in `%APPDATA%\kmessage` (separate from the Linux pairing: sign in again).
4. WebView2 Runtime is needed for the sign-in window (built into Windows 11).

**Windows test checklist**: Sign in with Google pairs · notifications appear (and clicking opens
the chat) · a voice message plays in its bubble, and the microphone records one (tap and hold) ·
Settings → Account → Sign-in storage says "Encrypted, key in the system keyring" after the first
start, and kMessage reconnects after a restart without pairing · trackpad two-finger swipes on chat rows · tray icon + close-to-tray · Start on login
(check Task Manager → Startup apps) · search works after history download.

## Android

Same Flutter app and Go core: Gradle cross-compiles `core/ffi` into `libkcore.so` (arm64-v8a, which
covers 64-bit ARM phones but not emulators or 32-bit phones; 16 KB page aligned) with the NDK, and Dart loads it through the same dart:ffi bridge as
desktop. Below 700 px wide the app shows one pane at a time (list → chat or compose, Archived,
Spam), sliding between them as iOS does, and long-press opens the menus right-click opens on
desktop. Swiping in from the left edge (or right anywhere in a thread) drags the chat off the list, which keeps its scroll
position underneath. kMessage handles that swipe itself, since with button navigation (or
Samsung's bottom-only gestures) Android doesn't use the edge; with full gesture navigation the
system's predictive back gesture (`android:enableOnBackInvokedCallback`) drives the same slide. Dragging the chat list or a thread hides the keyboard.

**Toolchain** (all under `~/.local`, no root): Android SDK at `~/.local/android` (cmdline-tools,
`platform-tools`, `platforms/android-36` and `android-37.0` — flutter_local_notifications needs
compileSdk 37 — `build-tools/36.0.0`, `ndk/28.2.13676358`), and a JDK at `~/.local/jdk`
(Temurin 21; Gradle needs `javac`). Point Flutter at them once:

```sh
flutter config --android-sdk ~/.local/android --jdk-dir ~/.local/jdk
cd app
flutter build apk --debug                       # or --release (see "Releases" below)
adb install -r --user 0 build/app/outputs/flutter-apk/app-debug.apk
```

`--user 0` matters on Samsung phones with Secure Folder (another Android user adb can't reach).

**Signing in**: **Sign in with Google** opens a native WebView screen (`SignInActivity.kt`) that
presents a plain Chrome user agent, reads the Google cookies from Android's cookie store once
messages.google.com loads, and wipes them before and after. Then confirm the emoji in Google
Messages as on desktop. Each device pairs separately, but Google keeps only one web client
*active* (receiving updates) at a time; see [One active device](#one-active-device).

**Background notifications** (Settings → Background notifications). kMessage has no push
service of its own, so:
1. Turn on **Notification access** for kMessage. Android then keeps kMessage's process running,
   and kMessage starts its connection there (also after a reboot or update). While no other
   device has taken Google's active slot (see [One active device](#one-active-device)), messages
   arrive live even with the app closed and the phone locked.
2. Otherwise (kMessage is also running on a computer, or the connection dropped), each Google
   Messages message notification wakes kMessage (`GmListener.kt`): a short foreground service
   ("Checking for new messages") runs while kMessage takes the active slot or reconnects,
   fetches what arrived and notifies. kMessage ends the service as soon as that is done (30 s
   after the last wake-up at most). Google's notifications are dismissed only after the whole
   catch-up succeeds (the chat list and every unread chat's messages), so a failed fetch never
   hides a message, and only those posted before the fetch started: one that arrives during it
   waits for the next catch-up. The listener only looks at the
   notification's package and category, never its content.
3. Set Google Messages' message notifications to **Silent** (not Off, or the listener can't see
   them), and kMessage's battery use to **Unrestricted**.

Each chat has one notification listing its unread messages in the order they were sent, with the
newest message's time, even when they reach kMessage out of order (a burst after a catch-up is
sorted first). It is removed when you open the chat, when the chat is read on another kMessage
device, and when you read it in Google Messages on the phone (Google Messages taking its own
notification down makes kMessage refresh). Opening kMessage also runs a catch-up.

Pictures from the keyboard are taken by `ImeContent.kt`, not by Flutter: Flutter reads the whole
picture on the main thread and passes it to Dart as JSON, which for a 5 MB photo takes longer than
the 2 seconds a keyboard waits (Samsung's then says "Can't add images…" although the picture
arrives). The class replaces a private field of Flutter's view; if a Flutter upgrade breaks that,
it logs `kmessage-ime` and Flutter's own handling stays.

Notifications have inline **Reply** and **Mark as Read**. Replayed messages newer than the last
one seen notify once each, even across restarts. Data lives in the app's private storage.

**History download** runs only on Wi-Fi while charging; Settings shows why it is waiting.

**Signed out by Google** (the Google sign-in expired, or the pairing was removed in Google
Messages): kMessage shows one notification ("kMessage was signed out"), and the window shows
**Signed out of Google Messages** with the Sign in button. Signing in again with the same account
reconnects without the emoji step; chats, drafts, and unsent and scheduled messages are kept, and
anything that arrived meanwhile is fetched and notified. A message that didn't go out stays on
**Not Delivered** for Try Again (it isn't resent by itself), and scheduled messages more than
10 minutes overdue wait for Send Now / Discard. While signed out on Android, kMessage stops
waking for Google Messages' notifications and leaves them alone, so you still see new messages
there. The same applies on a computer, where the notification brings up the window; the sign-in
window never opens by itself. (Debug builds have Settings → Account → Simulate sign-out to try
this; restarting kMessage undoes it.)

**Startup time** (measured 2026-12-10 on a Galaxy Z Fold5, profile build, Wi-Fi, 151k cached
messages; four cold starts each; times from the start of the app's code):

| | Before | After |
|---|---|---|
| Tap to first frame (Android's own launch time) | 380–490 ms | 460–500 ms (unchanged) |
| Chats on screen (from the cache) | 110–130 ms | 110–130 ms |
| Connected | 310–430 ms | 340–430 ms |
| Newest chats current | 4.0–4.2 s | 2.0–2.4 s |
| Whole chat list (150) current | 4.0–4.2 s | 4.3–5.2 s |
| Background wake-up: connected → caught up and notified | not measured (it waited for one full list, about 3 s) | 0.84 s (one sample) |

The phone answers a list of 20 chats in about 1.1 s and of 150 in about 3.2 s, and that round
trip was the whole wait: the app's own start (cache, state, first frame) takes about 0.12 s. So
after connecting kMessage asks for the newest 25 chats alongside the full list and shows them as
soon as they are back; a catch-up (wake-up, or coming back to the app) notifies from the short
list, fetches the unread chats at the same time instead of one after another, and lets the full
list follow. Two callers wanting the same list share one request (a background start used to
ask twice). The full list now finishes a little later, since the phone answers the short one
first. libgm itself waits about 3 s after connecting before it takes Google's active slot; that
is unchanged. Lines starting `kmessage-timing:` in logcat (tag `flutter`) give these times on
any build. `kcore.log` is cut back to its last 2 MB when it passes 10 MB.

**Not yet confirmed on a real device**: the wake-up path (2) in practice — a test message sent to
yourself didn't produce a Google Messages notification, so it hasn't fired yet (logcat tag
`kmessage-listener` shows it) — and whether Samsung's battery management closes the live
connection overnight.

## Releases

Releases are GitHub Releases with two downloads:

- **Android:** one release-signed APK (64-bit ARM phones), which can be installed directly or
  tracked in [Obtainium](https://github.com/ImranR98/Obtainium).
- **Linux:** `kMessage-<version>-linux-x64.tar.gz`, the release bundle plus an installer
  (`app/linux/packaging/install.sh`). `tar xzf` it and run `install.sh` in the extracted folder.
  It installs for the current user without sudo: the app goes to `~/.local/lib/kmessage`, the
  `kmessage` command to `~/.local/bin`, and a launcher to the app grid. `install.sh --uninstall`
  removes all three. Neither touches the pairing in `~/.local/share/kmessage`. The bundle needs
  x86_64 and glibc 2.38+ (Ubuntu 24.04 or newer), plus GTK 3, WebKitGTK 4.1 and libmpv from the
  system (Ubuntu: `sudo apt install libgtk-3-0t64 libwebkit2gtk-4.1-0 libmpv2`). The installer
  lists any libraries that are missing. Since it's built against this machine's glibc, the
  tarball won't run on distros older than the one it was built on.

1. Bump `version:` in `app/pubspec.yaml`. The name (`0.2.0`) becomes the tag `v0.2.0`, and the
   build number after `+` must be higher than the last release's, or phones refuse the update.
2. Commit and push.
3. Run `./release.sh`. It refuses uncommitted changes, an existing tag, an unpushed HEAD, a build
   number that didn't go up, or a debug-signed APK. It then builds the APK (verifying its
   signature) and the Linux tarball, and publishes both with the commits since the previous tag
   as notes. Run it on an x86_64 Linux machine.
   `./release.sh --dry-run` builds and verifies only. `./release.sh --prerelease` publishes an alpha or beta (version like `0.2.0-alpha.1+5`) as a GitHub pre-release, so "Latest" stays on the last full release.

**Signing key**: `app/android/key.properties` (gitignored) points at the keystore, which lives
outside the repo (`~/.local/share/kmessage-signing/`, with a copy of `key.properties`). Without
that file, release builds fall back to the debug key. **Back the keystore up**: an APK signed
with a different key can't update an installed one. Users then have to uninstall, which loses
the pairing. The certificate's SHA-256 is printed in each release's notes, for Obtainium's
"expected signing certificate" option:
`aecfb8b343abd312ec235f41e09c75252878bcf9c19217d912039d6e8e9483d6`.

Installs made by `install.sh` without `--release` are debug-signed. Replacing one with a release
build (or the reverse) needs an uninstall first.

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
- [x] Pairing succeeds; `kcli status` reconnects later without pairing again (~200 ms)
- [x] RCS and SMS send/receive round-trip; reactions, replies, and media work
- [x] Full history reaches the oldest messages: ~50–75 msg/s (see Search above)
- [ ] 24–48 h `tail` soak: session survives token refreshes (`session saved` lines); no `reauth_required`
  — 22 h so far: no re-pair needed, 19 reconnects (mostly the app and kcli trading the session)
- [ ] Open messages.google.com during the soak; kcli reclaims the session (`browser_inactive` → `connected`)
- [x] RSS baseline: `kcli` ~21 MB

## Known issues (postponed)

- **Linux: Wayland + NVIDIA runs under XWayland** (issue #2). With the NVIDIA proprietary driver,
  Flutter's Wayland renderer deadlocks right after the first frame (main thread waits on the
  raster thread's lock while the raster thread waits in NVIDIA's `eglSwapBuffers`), so the window
  hangs while opening. When `WAYLAND_DISPLAY` and `DISPLAY` are set and
  `/proc/driver/nvidia/version` exists, the launcher sets `GDK_BACKEND=x11` before GTK starts.
  An explicit `GDK_BACKEND` wins; `KMESSAGE_WAYLAND=1` forces Wayland. Remove this once Flutter
  stops holding the frame lock across the buffer swap.

- **Pinning in kMessage doesn't pin in Google Messages** (postponed feature). libgm has no pin
  action, so pins/unpins made here stay on this device, and later Google syncs don't undo them.
  Google → kMessage pin sync works. To build it, capture the request messages.google.com sends
  when pinning (libgm's `manualdecrypt` tool), then add a `setPinned` call in `core/messaging.go`
  and replace the `TODO(pin-write)` in `AppState.togglePin`.
  A lead, not confirmed: in the update request the status field has the same number (12) as in
  the conversation itself, so the request may reuse the conversation's field numbers, which
  would make field 26 the pin flag. A capture would settle it.
- **Hide Alerts may not reach the phone.** Archive and Unarchive used to set the conversation's
  status field; the phone answered "success" and did nothing (it says "success" to anything).
  They now send what messages.google.com sends, read from its script: just the conversation and
  an action number (4 archive, 3 unarchive), and kMessage reads the conversation back to check.
  Mute (`SetMuted`) still sets a field the same old way and can't be checked, since the phone
  doesn't report mute state, so it probably has no effect on the phone; kMessage's own Hide
  Alerts (no notifications here) works regardless. The web client's other action numbers seen:
  2 unblock, 7 block, 8 block and report, 17 rename group; 9, 11–14, 18, 20 and 21 unidentified.
- **Desktop app memory is above the 150 MB target**: ~332 MB RSS (~228 MB PSS) for a release
  build with the full 150k-message cache, flat while history downloads. Measured breakdown
  (`/proc/<pid>/smaps`, NVIDIA GPU): ~100 MB NVIDIA driver, ~46 MB Mesa/LLVM, ~13 MB Flutter
  engine, ~11 MB WebKitGTK (sign-in plugin), ~10 MB Go core code; the Dart heap is only ~25 MB.
  So roughly 90 MB is kMessage itself and the rest is fixed graphics/library cost. Accepted.

## License

kMessage is licensed under the [GNU Affero General Public License v3.0](LICENSE) (AGPL-3.0).

It builds on [libgm](https://github.com/mautrix/gmessages/tree/main/pkg/libgm) from
[mautrix-gmessages](https://github.com/mautrix/gmessages) by Tulir Asokan and contributors, also
AGPL-3.0. The released APK, Linux tarball and `kcore.dll` include that code, so anyone who
redistributes them, changed or not, must offer the corresponding source under the same license.

"Google Messages" is a trademark of Google LLC; it is used here only to say what kMessage works with.
