# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

kMessage is a Google Messages client (Cupertino-style UI) for Linux, Windows and Android. A Go core
speaks the Messages-for-Web protocol through mautrix's `libgm`. A Flutter app loads that core as a
shared library through `dart:ffi`. README.md is the user and feature reference: gestures, settings,
the release process and known issues.

## Commands

Toolchains live under `~/.local` (`go`, `flutter`, `android`, `jdk`). Add `~/.local/go/bin` and
`~/.local/flutter/bin` to PATH. The scripts look there on their own.

```sh
# Go core
cd core && go test ./...                        # single test: go test -run TestParseCookiesFlat .
go build -o bin/kcli ./cmd/kcli                 # dev CLI: pair/list/history/send/react/backfill/tail
                                                # (-loglevel debug, -json)

# Flutter app
cd app && flutter test                          # single file: flutter test test/archive_test.dart
flutter test test/archive_test.dart --plain-name '<test name>'
flutter analyze                                 # lints: flutter_lints (analysis_options.yaml)
flutter run -d linux                            # CMake also builds libkcore.so from core/
flutter build apk --debug                       # Gradle cross-compiles core/ffi with the NDK (arm64-v8a only)

# Build, install and (re)start on this machine and on plugged-in phones
./install.sh [--desktop|--phones|--release|--no-launch]
./release.sh [--dry-run]                        # GitHub Release: signed APK + Linux tarball
```

`KMESSAGE_DATA_DIR=/some/dir` runs with separate, unpaired state. The default is `~/.local/share/kmessage`, which kcli shares.
Logs go to `<data dir>/kcore.log` and `<data dir>/backfill.log`. `KCORE_LIB` overrides the shared library path.

## Architecture

**Go core (`core/`, module `kmessage/core`, package `kcore`)**: a stable wrapper around libgm. Both
kcli and the app use it. `client.go` covers connection, pairing and the `ConnState` values.
`messaging.go` covers conversations, messages, media and folders. `people.go` covers contacts and avatars.
`store.go` covers the data dir and `session.json`. `backfill.go` pages back through a chat's history.

**FFI (`core/ffi/main.go`)**: a deliberately tiny JSON ABI with four C functions: `kcore_init`,
`kcore_call({"method","params"})`, a blocking `kcore_next_event(timeoutMs)` and `kcore_free`. Every app
operation is a `case "<method>"` in the dispatch switch. To add a core feature, add a `Core` method,
add a case here, and call it from Dart as `core.call('<method>', {...})`. Events are pushed into a buffered
channel. If Dart isn't draining it, they are dropped rather than blocking libgm.

**Dart bridge (`app/lib/core_bridge/kcore.dart`)**: blocking calls run on short-lived background
isolates. One isolate long-polls `kcore_next_event` and forwards the events as `Kcore.events`.

**App state (`app/lib/state/app_state.dart`)**: a single `AppState` (ChangeNotifier) owns connection
state, conversations, open `Thread` windows, pins, unread and mute state, settings and scheduled sends. It also
starts the `AvatarCache` and the `BackfillWorker` (`services/`). The `ConnState` strings must match
the Go `ConnState` constants. Pins pulled from Google, local-only pins, unread and mute are tracked separately,
because the protocol can't write pins or unread state and doesn't report mute (see README "Known issues").

**Local cache (`app/lib/data/db.dart`)**: SQLite `cache.db` in the data dir. Rows keep the core's JSON
verbatim plus indexed columns, and an FTS5 index powers search. The schema is versioned through `PRAGMA user_version`.
Google has no server-side search, so `BackfillWorker` downloads the full history in the background.
The phone reports no message totals, so an empty page that follows a full page is re-requested before
the chat is marked complete.

**UI (`app/lib/ui/`)**: Cupertino-style widgets. Below 700 px wide the app shows one pane at a time,
with iOS-style slide navigation (`pane_stack.dart`). Wider layouts show both panes.

**Android (`app/android/.../kotlin`)**: `Engines.kt` keeps a single cached FlutterEngine per process,
so that only one Dart consumer ever reads the core's event queue. The activity and the background
wake-up path both reuse it. `GmListener.kt` (a notification listener) and `SyncService.kt` (a foreground service)
reconnect when a Google Messages notification arrives. `SignInActivity.kt` is a WebView that collects
Google cookies. Dart talks to them through the MethodChannels `kmessage/signin`, `kmessage/wake`,
`kmessage/android` and `kmessage/device` (`services/android_bridge.dart` and others).

## Conventions and gotchas

- **Tests fake the core**: Flutter tests subclass `Kcore` through `Kcore.forTesting()` and override
  `call(...)`. They don't need the native library. Go tests are unit tests and need no pairing.
- **Windows DLL is committed**: after any change in `core/`, run `core/build-windows-dll.sh` (needs
  `gcc-mingw-w64-x86-64`) and commit `core/bin/kcore.dll`. `install.sh` warns when the DLL is stale.
- **Releases**: bump `version:` in `app/pubspec.yaml`. The build number after `+` must go up, or
  phones refuse the update. Release signing uses `app/android/key.properties` (gitignored).
- Never commit `cookies*.json`, `session.json` or `key.properties`.
