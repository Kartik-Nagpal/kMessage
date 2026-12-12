# kMessage

![kMessage on Linux: chat list with pinned conversations, and an open group chat](docs/screenshot.png)

*Screenshot with made-up demo data.*

A desktop and phone client for Google Messages on Linux, Windows and Android. It talks to your
phone the way messages.google.com does, through
[libgm](https://github.com/mautrix/gmessages/tree/main/pkg/libgm), and keeps a full, searchable
copy of your messages on each device.

**Unofficial.** kMessage is not made by, affiliated with or endorsed by Google. It signs in with
your Google account the way messages.google.com does; Google can change the protocol or the
sign-in at any time, which can break kMessage until it is updated. Use it at your own risk.

## What it does

- SMS, MMS and RCS: text, pictures, videos, files, voice messages, reactions, replies, groups.
- Search across your whole history, or inside one chat. History is downloaded from the phone in
  the background and indexed on the device.
- Works on a computer and a phone at the same time; both get messages as they arrive.
- Messages are saved before they are sent: one written while offline goes out when the
  connection is back, and nothing is lost if the app is closed mid-send.
- Send Later, drafts with attachments, pins, archive, Hide Alerts and Mark as Unread (the last
  two sync with Google Messages).
- Notifications with Reply and Mark as Read; on Android also with the app closed.
- Updates itself from the releases here, after one tap.

## Install

Download from [Releases](https://github.com/Kartik-Nagpal/kMessage/releases):

| | |
| --- | --- |
| **Android** | `kMessage-<version>.apk` (64-bit ARM phones). Install it directly, or track the repository in [Obtainium](https://github.com/ImranR98/Obtainium) |
| **Linux** | `kMessage-<version>-linux-x64.tar.gz`: `tar xzf` it and run `./install.sh` in the extracted folder. No sudo; needs Ubuntu 24.04 or newer (glibc 2.38+) with GTK 3, WebKitGTK 4.1 and libmpv |
| **Windows** | `kMessage-<version>-windows-x64.zip`: unzip and run `install.ps1` |

Then, on the phone, turn on **Google Messages → Settings → Device pairing → pair with Google
account**, start kMessage, choose **Sign in with Google**, and tap the emoji it shows in Google
Messages. After that kMessage keeps itself up to date.

Coming from 0.2: install 0.3 over it. Your chats, drafts and settings are carried over on the
first start.

## Documentation

| | |
| --- | --- |
| [Manual](docs/manual.md) | every control and feature, devices, Android background notifications, updates, where data is kept |
| [Development](docs/development.md) | toolchains, building, tests, kcli, Windows and Android notes, CI, releases |
| [Architecture](docs/architecture.md) | how the engine, the database and the app fit together |
| [Adding a UI](docs/adding-a-ui.md) | the UI is a replaceable layer; how to write another |
| [Protocol notes](docs/protocol-notes.md) | what was learned about the phone's protocol, with measurements |

## Build from source

```sh
./install.sh        # Linux: builds, installs on this computer and plugged-in phones, starts it
.\install.ps1       # Windows
```

Needs Go, a C compiler and Flutter (and the Android SDK for phones); see
[Development](docs/development.md).

## License

kMessage is licensed under the [GNU Affero General Public License v3.0](LICENSE) (AGPL-3.0).

It builds on [libgm](https://github.com/mautrix/gmessages/tree/main/pkg/libgm) from
[mautrix-gmessages](https://github.com/mautrix/gmessages) by Tulir Asokan and contributors, also
AGPL-3.0. The released APK, Linux tarball and `kcore.dll` include that code, so anyone who
redistributes them, changed or not, must offer the corresponding source under the same license.

"Google Messages" is a trademark of Google LLC; it is used here only to say what kMessage works with.
