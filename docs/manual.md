# kMessage manual

How to use kMessage. Building it, releasing it and how it works inside are in
[development.md](development.md) and [architecture.md](architecture.md).

- [Signing in](#signing-in)
- [Devices](#devices)
- [Controls](#controls)
- [Sending](#sending)
- [Search](#search)
- [Chats: archive, block, pins, details](#chats)
- [Desktop: tray and start on login](#desktop)
- [Android](#android)
- [Updates](#updates)
- [Signed out by Google](#signed-out-by-google)
- [Where your data is](#where-your-data-is)
- [Known limits](#known-limits)

## Signing in

On the phone, sign Google Messages into your Google account and turn on
**Settings → Device pairing → pair with Google account**.

In kMessage, choose **Sign in with Google**. A browser window (a native screen on Android) opens
on Google's sign-in page. Once it reaches messages.google.com, kMessage reads the cookies from
that window, closes it and shows an emoji; tap the same emoji in Google Messages on the phone.
The window's profile is wiped before and after, so the sign-in is stored only in kMessage's own
`session.json`.

**Advanced: paste cookies** is the fallback if Google refuses to sign in inside an embedded
window. [development.md](development.md#getting-cookies-by-hand) says how to export them.

Each device (each computer, each phone) pairs separately.

## Devices

Google Messages keeps **two** paired devices live at once. With kMessage on one computer and one
phone, both receive every message as it arrives and nothing needs doing.

A third device (a second computer, or messages.google.com open in a browser) makes them take
turns: whichever connected last pushes one of the others out, and that one hears nothing until
it takes its place back. kMessage handles this by itself and doesn't show it:

- The phone app, while it is on screen, takes its place back 4 seconds after losing it.
- A phone in the background doesn't. Each Google Messages notification wakes kMessage, which
  connects for a few seconds, fetches what arrived and notifies.
- A computer takes its place back once, 15 seconds after losing it. If it loses it again within
  20 seconds, another device is in use, and the computer then checks in every 5 minutes; its
  chats and notifications can be up to 5 minutes behind meanwhile.
- Sending a message, or a scheduled message coming due, takes the place back first.

You see cached chats meanwhile, with no notice. The only time kMessage mentions any of this is
when something you asked for fails because of it: the message becomes **Not Delivered** and says
why. Settings → Account → **Connection** shows the current state in one line.

## Controls

| Where | Gesture (touch / mouse drag / two-finger trackpad) | Action |
| --- | --- | --- |
| Chat row | swipe left | Delete (red) · Hide Alerts (purple) by default; a full swipe fires the first |
| Chat row | swipe right | Read / Unread (blue) by default |
| Chat row or pin | right-click / long-press | Pin/Unpin · Mark Read/Unread · Hide Alerts · Archive/Unarchive · Block/Unblock · Delete |
| Pin | long-press and drag onto another pin | reorder |
| Message | swipe right | reply (RCS chats only; SMS/MMS can't carry replies) |
| Thread | swipe left | reveal timestamps |
| Message | double-click, or hover → 🙂 | reaction (❤️ 👍 👎 😂 😮 🤔) |
| Message | right-click / long-press | reactions · Reply (RCS) · Copy · Open/Copy Link · Forward… · Delete for Me |
| Message | right-click / long-press → **Forward…** | "Forward to…": pick a chat; the message's text goes to its message box and its pictures, videos and files to its thumbnails (after any draft already there). Nothing is sent until you press Send |
| Message marked **Not Delivered** | click / tap it | Try Again · Copy · Delete. It stays (also after a restart) until you pick one; Try Again sends it as a new message |
| Video in a message | click / tap ▶ | downloads it and plays full screen (Space play/pause · Esc or swipe down closes). Videos above 25 MB wait for the tap before downloading |
| Audio in a message | click / tap ▶ | downloads it and plays in the bubble; click or drag along the bar to jump. One clip plays at a time. A format kMessage can't play shows **Open in another app** |
| Composer, RCS chat, nothing typed or attached | click / tap the microphone | records a voice message: ✕ cancels, ■ stops and puts the clip with the thumbnails (▶ there plays it back), and it goes with Send |
| Composer, RCS chat, nothing typed or attached | hold the microphone | records while held and **sends when you let go**; slide away from the button (it turns grey) and let go to cancel; where you let go decides. If the system takes the touch (a call, the notification shade) the recording is dropped. A press shorter than half a second counts as a tap, so it never sends by itself |
| Link in a message | click / tap | opens in your browser (email addresses open your mail app) |
| Composer | `+` | attach photos, videos or files (up to 100 MB each): they wait as thumbnails above the text box (scroll sideways, ✕ removes one) and go with Send |
| Open chat (desktop) | drag files, or a picture from a web page, onto it | "Drop to attach": they join the thumbnails |
| Composer | `Ctrl+V` (desktop), or **Paste** in the text menu | copied files or a copied picture join the thumbnails; text pastes as text |
| Composer (Android) | pick a picture, GIF or sticker in the keyboard | joins the thumbnails |
| Composer | type or attach, then leave the chat or close kMessage | the draft waits in that chat (text and thumbnails, also after a restart) and its row shows **Draft: …** until you send or clear it. Drafts stay on this device |
| Send button | right-click / long-press | **Send Later…** (see [Sending](#sending)) |
| Another Android app | **Share** → kMessage | "Send to…": pick a chat; files go to its thumbnails and text to its message box. Nothing is sent until you press Send. Archived chats aren't listed but are found by typing in the search box (the same in "Forward to…") |
| Chat, compose, Archived (phone layout) | swipe in from the left edge, or right anywhere in a thread except on an RCS bubble (that replies), or Android's back gesture | the page slides away with your finger over the one beneath (let go early to stay) |
| Chat list (phone layout) | pull down | reveal the search field |
| Name at the top of a chat | click / tap | chat details, with **Search this conversation** |

Keyboard: `Enter` send · `Shift+Enter` newline · `Esc` cancel reply · `Alt+↑/↓` previous/next chat ·
`Ctrl+Shift+P` pin/unpin · `Ctrl+Shift+U` toggle unread · `Ctrl+F` search · `Esc` (in search) clear ·
`Ctrl+N` new message.

Links: `https://…`, `www.…`, bare domains like `example.com` or `bit.ly/x`, and email addresses
are underlined and clickable. A single click waits a moment, since a double-click on the bubble
opens the reactions.

Capitalization: each sentence starts with a capital letter (Settings → Capitalize sentences). On
Android the keyboard starts in Shift. On desktop the first letter is capitalized as you type it;
to keep it lowercase, press Backspace and type it again.

Voice messages are AAC (`.m4a`), mono, about 360 KB a minute, and stop at 5 minutes (the clip
then waits with the thumbnails). The microphone only shows in RCS chats: in an SMS chat a clip
would go as an MMS, which carriers cap at about 1 MB; an audio file can still be attached there
with `+`. On Linux recording needs `parecord`, `pactl` and `ffmpeg`
(`sudo apt install pulseaudio-utils ffmpeg`); without them the button says so. Android asks for
the microphone the first time. Leaving the chat while recording drops the recording.

Rows and bubbles settle with a spring, resist past their limits, and give a haptic tick (on
phones) when a full swipe or a reply arms and again if you back off. Lists bounce at both ends.
Below 700 px wide the app shows one pane at a time (list → chat or compose, Archived, Spam) and
slides between them.

**New message**: the pencil button (or `Ctrl+N`) opens the composer. Type a name or number in
"To:"; suggestions come from your phone contacts plus everyone in your existing chats (the phone
only hands over about 50 contacts). Enter takes the first suggestion or the typed number;
Backspace removes the last recipient. Two or more recipients create an RCS group with an
optional name. Sending opens the chat (or your existing chat with that person).

**Settings** (gear icon): theme (system/light/dark), text size, swipe actions (Read/Unread, Pin,
Hide Alerts, Archive, Delete or None for each side), notifications, Enter-to-send,
capitalization, typing indicators, tray and start on login, history download, updates, and the
account.

**RCS chats** (Settings) shows the phone's own "Send read receipts" and "Show typing indicators"
settings. They belong to Google Messages and kMessage can only read them, so it goes along with
them: with typing indicators off on the phone, kMessage sends none either and its own switch is
greyed out. Read receipts are sent by the phone when a chat is read, here or there, according to
its setting. kMessage marks a chat read only while the chat is open and the window is in front.

## Sending

A message you send is saved on this device before anything goes to the phone, so it survives
kMessage being closed or killed at any moment.

- **Sending…** shows until the phone reports the message sent. kMessage doesn't wait for the
  phone to announce it (that announcement can be minutes late): it asks 2, 5, 10 and 20 seconds
  after the phone accepts the message, then every 30 seconds for up to 10 minutes.
- **Offline**: a message sent while kMessage is disconnected waits as "Sending…" and goes out
  when the connection is back. If it is still waiting after 10 minutes it becomes
  **Not Delivered**.
- **Not Delivered** stays until you choose Try Again, Copy or Delete. kMessage never sends a
  message a second time by itself: if it was closed in the middle of a send, at the next start
  it looks in the chat for the message and marks it sent or Not Delivered accordingly.
- Messages to one chat go out in the order you sent them: attached files first, in order, then
  the text.

**Send Later**: right-click (or long-press) the send button → **Send Later…** and pick a time.
Text and attachments both work. The message shows as a dimmed bubble; click it to Send Now, Edit
or Delete. Google Messages has no scheduling of its own, so kMessage sends the message itself,
which it can only do **while it is running and connected**. A scheduled message more than 10
minutes overdue (kMessage was closed or offline) is never sent silently: a banner asks you to
**Send Now** or **Discard**. If a scheduled send fails, the bubble becomes Not Delivered like
any other.

## Search

Google Messages can't search on kMessage's behalf, so kMessage downloads your history from the
phone in the background and indexes it on this device. Progress and an on/off switch are in
**Settings → Search**; on Android the download runs only on Wi-Fi while charging, and Settings
says why it is waiting.

- The search box above the chat list matches chat names, people and message text (from two
  characters; prefixes and accents are handled), newest first. Clicking a message opens the chat
  scrolled to it.
- **Search this conversation**, in chat details, searches one chat only.
- The first full download took about 50 minutes for 150,000 messages. It resumes where it
  stopped, pauses while the phone is unreachable, and later runs only fetch what is new.

## Chats

**Archived chats**: the archive-box button next to the gear opens the Archived view, which pages
through the phone's whole archive (kept on this device, so it opens at once next time).
Archiving is checked against the phone, and kMessage says so if the phone didn't do it. A chat
archived or deleted somewhere else leaves the inbox here, at the latest on the next refresh.
Right-click or swipe a chat there to **Unarchive** it. `‹` returns to Messages.

**Block / Spam**: right-click a chat → **Block…** (optionally "Block and Report Spam"); the chat
moves to **Spam & Blocked**, reached from the top of the Archived view, where right-click or
swipe offers **Unblock**.

**Hide Alerts** and **Mark as Unread** are the phone's own mute and unread flags: set here, they
show in Google Messages and on your other devices, and the other way round.

**Pins**: chats pinned in Google Messages are pinned here (new ones go at the end; the order is
kept on this device, up to 9). Pinning *from* kMessage stays on this device, because Google
Messages offers no way to set a pin from outside the phone.

**Chat details**: click the name at the top of a conversation. The page shows who is in the chat
with their numbers (click a person to open your chat with them), switches for **Hide Alerts**
and **Pin**, **Rename Group…** (RCS groups), Archive, Block and Delete, the search field, and
three lists of everything shared in the chat: **Photos & Videos**, **Files** and **Links**.
Click an item to open it; right-click or long-press → **Show in Chat** jumps to its message. The
lists are built from the messages already downloaded, so for a chat whose history isn't complete
yet they say so and fill in as the download goes.

**Contact photos** come from the phone and are refreshed at most once a day; otherwise a chat
shows initials tinted with the phone's contact colour.

## Desktop

Settings → Desktop. With **Keep running in tray** on (default), closing the window hides it to
the tray so notifications keep arriving; the tray icon shows a red dot when there are unread
chats that aren't muted, and its right-click menu has Show kMessage / Quit. **Start on login**
launches kMessage hidden in the tray.

Stock GNOME has no tray: on Ubuntu, turn on "Ubuntu AppIndicators" in the Extensions app.
Without a tray, closing the window quits as usual, so kMessage never ends up running with no way
back. Only one copy runs per data folder; launching it again brings back the running window.

## Android

kMessage has no push service of its own. Settings → **Background notifications** sets up the
three things it needs:

1. **Notification access** for kMessage. Android then keeps kMessage running in the background
   with its connection up (also after a reboot or an update), and messages arrive live with the
   app closed and the phone locked.
2. If that connection has dropped, each Google Messages notification wakes kMessage: a short
   service ("Checking for new messages") runs while it reconnects, fetches what arrived and
   notifies, about a second in all. Google's own notification is dismissed only after kMessage
   has posted its own, so a failed fetch never hides a message. kMessage only looks at which app
   the notification is from and its category, never at its content.
3. Set Google Messages' message notifications to **Silent** (not Off, or kMessage can't see
   them), and kMessage's battery use to **Unrestricted**.

Each chat has one notification listing its unread messages in the order they were sent, with
inline **Reply** and **Mark as Read**. A reply or mark-read made before kMessage has connected is
kept and carried out once it has. The notification is removed when you open the chat or read it
on another device.

## Updates

kMessage updates itself from its GitHub releases.

- It checks at start and once a day, downloads a newer version in the background, checks the
  download against the release's signature, and then shows **kMessage x.y.z is ready**. One tap
  restarts into the new version; nothing is installed until you tap.
- Settings → **Updates** shows the version, **Check Now**, and switches for automatic checks and
  for including pre-releases (alpha and beta versions). A copy that is itself a pre-release
  always follows them.
- **Android**: the first time, Android asks you to allow kMessage to install apps; tap the
  update again afterwards. Android closes kMessage to replace it; with Notification access on,
  a "kMessage was updated" notification opens the new version, otherwise open it from the app
  list. Obtainium keeps working alongside.
- **Linux and Windows**: only a copy installed from a release (the Linux tarball's `install.sh`,
  the Windows zip's `install.ps1`) updates itself. A copy built from the source shows its
  version but offers no update.
- A failed check or download changes nothing and shows no error. kMessage never installs an
  older version than the one running.

## Signed out by Google

When the Google sign-in expires, or the pairing is removed in Google Messages, kMessage shows
one notification ("kMessage was signed out") and the window shows **Signed out of Google
Messages** with the Sign in button. Signing in again with the same account reconnects without
the emoji step. Chats, drafts, and unsent and scheduled messages are kept, and anything that
arrived meanwhile is fetched and notified.

While signed out on Android, kMessage stops waking for Google Messages' notifications and leaves
them alone, so you still see new messages there.

## Where your data is

| Platform | Folder |
| --- | --- |
| Linux | `~/.local/share/kmessage` |
| Windows | `%APPDATA%\kMessage` |
| Android | the app's private storage |

It holds `kmessage.db` (chats, messages, the search index, drafts, messages waiting to be sent),
`session.json` (the sign-in), `media/`, `avatars/`, `drafts/` and `kcore.log`.

**The sign-in file.** `session.json` holds the pairing keys and your Google cookies, so whoever
can read it can read and send your messages. It is encrypted (AES-256-GCM) with a key the
operating system keeps: the desktop keyring on Linux (GNOME Keyring, KWallet), Credential
Manager on Windows, and the Android Keystore on phones. Settings → Account → **Sign-in storage**
shows which applies.

- **No keyring on the computer** (a bare window manager, a server): the session stays a plain
  file only your user can read, and kMessage says so once.
- **Keyring locked or not running**: kMessage reports a connection problem and leaves the file
  alone. Unlock the keyring and restart.
- **Key gone** (keyring wiped, app data restored to another phone): the session can't be read,
  and kMessage asks you to sign in again.
- **File damaged** (cut short, or not a session at all): the same, kMessage asks you to sign in
  again.

**Coming from 0.2.** The first start of 0.3 moves everything from the old `cache.db` into
`kmessage.db` (a progress screen shows; 3 to 5 seconds for 150,000 messages), checks the counts,
and only then removes the old file. If anything goes wrong the old file is left untouched and
kMessage offers to try again. Chats you had muted or marked unread in 0.2, which were kept on the
device only, are sent to the phone once after the first connection.

## Known limits

- **Pinning in kMessage doesn't pin in Google Messages.** See [Pins](#chats).
- **Scheduled messages need kMessage running.** See [Sending](#sending).
- **Google can change things.** kMessage talks to the phone the way messages.google.com does. A
  change on Google's side can break it until it is updated.
- **Desktop memory** is around 330 MB on Linux with an NVIDIA GPU, most of it graphics drivers
  and libraries; kMessage's own share is about 90 MB.
