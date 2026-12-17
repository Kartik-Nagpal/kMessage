# Developing kMessage

Building, testing, releasing. How the pieces fit together is in [architecture.md](architecture.md);
what was learned about the phone's protocol is in [protocol-notes.md](protocol-notes.md).

- [Toolchains](#toolchains)
- [Build and install](#build-and-install)
- [Tests](#tests)
- [The test build (a fake phone inside)](#the-test-build)
- [kcli](#kcli)
- [Windows](#windows)
- [Android](#android)
- [CI](#ci)
- [Releases](#releases)
- [Updates: the manifest and its key](#updates)
- [Rules for testing against a real account](#rules-for-testing-against-a-real-account)

## Toolchains

| What | Version | Needed for |
| --- | --- | --- |
| Go | 1.26 or newer (CI uses 1.27) | the core, on Linux and for phones |
| A C compiler | gcc; MinGW-w64 for the Windows core; the NDK for phones | the core bundles SQLite, so it is always built with cgo |
| Flutter | 3.50.1 | the app, everywhere |
| Android SDK | `platforms/android-36` and `android-37.0`, `build-tools/36.0.0`, `ndk/28.2.13676358`; JDK 21 | phones |
| Linux packages | `libgtk-3-dev libwebkit2gtk-4.1-dev libsoup-3.0-dev libmpv-dev`; at run time `pulseaudio-utils ffmpeg` for voice recording | the Linux app |

The scripts and build files look on `PATH` first, then in `~/.local/go`, `~/.local/flutter`,
`~/.local/android` and `~/.local/jdk`. For Android, point Flutter at the SDK and JDK once:
`flutter config --android-sdk ~/.local/android --jdk-dir ~/.local/jdk`.

## Build and install

One command builds kMessage, installs it on this computer and on every plugged-in Android phone,
and (re)starts it everywhere:

```sh
./install.sh                # Linux
.\install.ps1               # Windows (PowerShell)
```

| Linux | Windows | |
| --- | --- | --- |
| `--desktop` | `-Desktop` | this computer only |
| `--phones` | `-Phones` | phones only |
| `--release` | `-Release` | release APK instead of debug (signed with the release key if it is set up) |
| `--no-launch` | `-NoLaunch` | install without (re)starting the app |
| `--variant=NAME` | `-Variant NAME` | which UI to build (default `classic`; see [adding-a-ui.md](adding-a-ui.md)) |

- **Phones:** turn on USB debugging, plug in, unlock, and tap **Allow**. Phones that haven't
  been allowed are listed and skipped.
- **Linux:** the app runs from `app/build/linux/x64/release/bundle/`.
- **Windows:** the app runs from `app\build\windows\x64\runner\Release\`. If PowerShell blocks
  the script, run `powershell -ExecutionPolicy Bypass -File .\install.ps1`.

By hand:

```sh
core/build.sh test                      # Go tests
core/build.sh kcli                      # the dev CLI → core/bin/kcli
cd app
flutter run -d linux -t lib/main_classic.dart --dart-define=KM_VARIANT=classic
flutter build apk --debug -t lib/main_classic.dart --dart-define=KM_VARIANT=classic
```

`core/build.sh` is the one place that holds the core's build flags and tags (`BUILD_TAGS`:
`sqlite_fts5`). Gradle, both CMake files, `build-windows-dll.sh`, CI and the test commands all
call it, so a build can't miss the full-text-search tag. The Linux CMake build and Gradle
compile the core on every build of the app.

`KMESSAGE_DATA_DIR=/some/dir` runs the desktop app or kcli on a separate, unpaired data folder.
`KCORE_LIB=/path/libkcore.so` makes the app (and the Dart tests) load a particular core.

**The boundary is generated.** `core/api` defines every request, response and event. After
changing it, run `cd core && go run ./cmd/gendart`, which rewrites
`app/lib/core_bridge/api.g.dart`; a Go test fails while that file is stale. Don't format the
generated file.

## Tests

```sh
core/build.sh test                                  # everything
core/build.sh test ./engine -run TestOutbox         # one package, one test
cd core && go test -tags "$(./build.sh tags)" -race ./engine ./db ./gm/...
cd app && flutter analyze && flutter test
cd app && flutter test test/conversation_test.dart --plain-name '<name>'
```

- **Engine tests** (`core/engine/*_test.go`) run the real engine and a real database against
  `gmfake.Phone`, a scriptable fake phone (delays, lost echoes, failed requests, a lost slot),
  inside `testing/synctest`, so timers run instantly and every test is deterministic.
- **Dart tests** build stores and widgets on `test/support/harness.dart`: a `World` with a
  `FakeEngine` that records commands and serves canned queries. `pumpClassic` mounts the real UI.
- **Through the real library**: `test/integration/` runs Dart against the test build's
  `libkcore.so` (see below). They are skipped unless `KCORE_LIB` points at one:

  ```sh
  KCORE_TAGS=kcoretest core/build.sh lib /tmp/libkcore_fake.so
  cd app && KCORE_LIB=/tmp/libkcore_fake.so flutter test test/integration
  ```

- `test/architecture_test.dart` enforces the three layering rules in
  [adding-a-ui.md](adding-a-ui.md) by scanning imports.

A bug found in the app becomes a test first: an engine test if it is about what happens, a
widget test if it is about what shows.

## The test build

`KCORE_TAGS=kcoretest` builds a core with the fake phone inside instead of the connection to
Google. Nothing typed into such a build can reach anyone, so sending, killing the app in the
middle of a send, the offline queue, scheduled sends and Try Again can all be tried by hand.

```sh
cd app
KCORE_TAGS=kcoretest flutter run -d linux -t lib/main_classic.dart --dart-define=KM_VARIANT=classic
KCORE_TAGS=kcoretest flutter build apk --debug -t lib/main_classic.dart --dart-define=KM_VARIANT=classic
```

It shows a banner saying so, keeps its data in `<data dir>-fake`, and on Android installs as a
separate app, **kMessage Test** (`com.knagpal.kmessage.fake`), beside the real one. A debug test
build on Android also accepts a test wake-up, to exercise the background path without Google
Messages:

```sh
adb shell cmd notification post -t Test kmessage-test-wake hello
```

## kcli

`core/bin/kcli` is a thin command line over the same engine and data folder as the app.

```text
pair -cookies FILE      status      unpair
sync [-archive] [-history] [-tail]          connect and keep the database current
chats [-folder inbox|archive|spam] [-show]  thread CONV [-n N] [-show]
search TEXT... [-conv ID]                   export CONV [-out FILE]
send CONV TEXT... [-file PATH]              react MSGID EMOJI
diff OLD_CACHE.DB       import              dbcheck
raw conv CONV           raw list            sniff           probe …
```

- Names and message text are hidden unless you pass `-show`, so output can be pasted into an
  issue. `-json` prints raw results; `-loglevel debug` shows libgm's own log.
- **Beside the running app**, kcli is a guest: the app holds the data folder's lock, so kcli
  reads the database (`chats`, `thread`, `search`, `export`) without connecting, and refuses
  anything that would write, naming `-data` as the way to use another folder. The protocol tools
  (`raw`, `sniff`, `probe`) may connect, since two connections on one pairing don't push each
  other out.
- **With the app closed**, kcli hosts the engine: `sync -tail` is the app without a window.
- `-session DIR` borrows another folder's sign-in read-only (never rewrites its `session.json`)
  while keeping its own database in `-data`.
- `probe` changes one conversation, the one named with `probe set-test-chat`, and nothing else.

### Getting cookies by hand

The app's **Sign in with Google** does this for you; `kcli pair` and **Advanced: paste cookies**
need a cookie file.

1. Open a private window, go to <https://messages.google.com/web> and sign in.
2. Export the cookies: with the Cookie-Editor extension (Export → JSON), or from DevTools →
   Application → Cookies → `https://messages.google.com`, copying
   `SID HSID SSID APISID SAPISID OSID __Secure-1PSIDTS` into `{"SID": "…", "HSID": "…", …}`.
3. Close the private window **without signing out**; signing out invalidates the cookies.

`cookies*.json`, `session.json` and `app/android/key.properties` are gitignored. Never commit them.

## Windows

Flutter can't cross-compile a Windows app from Linux, so the app is built on Windows (by CI, or
on a PC with `install.ps1`).

1. Install [Flutter](https://docs.flutter.dev/get-started/install/windows/desktop) with Visual
   Studio 2022 ("Desktop development with C++"), and Git.
2. The core (`kcore.dll`) is committed at `core/bin/kcore.dll`, cross-compiled on Linux, so the
   PC needs neither Go nor a C compiler. **After changing anything in `core/`, rebuild and
   commit it**: `core/build-windows-dll.sh` (needs `sudo apt install gcc-mingw-w64-x86-64`).
   `install.sh` warns when the DLL is behind `core/`. CI never uses the committed copy: it
   builds its own from the commit, so a stale one can't hide a broken Windows build.
3. `cd app && flutter build windows --release -t lib/main_classic.dart --dart-define=KM_VARIANT=classic`
4. WebView2 Runtime is needed for the sign-in window (built into Windows 11).

Data lives in `%APPDATA%\kMessage`.

### Windows test checklist

Nobody can run Windows from the Linux machine, so these are checked by hand on a PC, with the
zip from a CI run or a release.

Install and start:

- [ ] Unzip, run `install.ps1`: kMessage appears in the Start menu and starts.
- [ ] **Coming from 0.2**: the first start shows the import, the chats are all there afterwards,
      and search finds an old message. `%APPDATA%\kMessage\cache.db` is gone,
      `kmessage.db` and `import-report.json` are there.
- [ ] Fresh: Sign in with Google pairs.
- [ ] Settings → Account → Sign-in storage says "Encrypted, key in the system keyring", and
      kMessage reconnects after a restart without pairing.

Everyday:

- [ ] A received message notifies; clicking the notification opens the chat.
- [ ] Sending text and a picture works; the bubble goes from Sending… to Sent/Delivered.
- [ ] Turn Wi-Fi off, send a message (it shows Sending…), turn Wi-Fi on: it goes out.
- [ ] Send Later with a picture, a minute ahead: it sends.
- [ ] Hide Alerts on a chat shows as muted in Google Messages on the phone, and the reverse.
- [ ] A voice message plays in its bubble; the microphone records one (tap, and hold).
- [ ] Two-finger trackpad swipes on chat rows; drag a file onto a chat; `Ctrl+V` a screenshot.
- [ ] Chat details → Search this conversation finds a message and jumps to it.
- [ ] Tray icon, close-to-tray, and Start on login (Task Manager → Startup apps).
- [ ] With kMessage running on the PC and on one phone, both get messages at once and neither
      shows anything about other devices.

Update (needs two releases, so from the second 0.3 release on):

- [ ] With an older installed copy running, the "is ready" banner appears within a minute of
      start; clicking it restarts into the new version (Settings → Updates shows it) with chats
      and pairing intact.
- [ ] `%LOCALAPPDATA%\Programs\kMessage` has no leftover `.old` files after the next start.

## Android

Gradle cross-compiles the core with the NDK into `libkcore.so` for arm64-v8a only (64-bit ARM
phones; not emulators or 32-bit phones), 16 KB page aligned.

```sh
cd app
flutter build apk --debug -t lib/main_classic.dart --dart-define=KM_VARIANT=classic
adb install -r --user 0 build/app/outputs/flutter-apk/app-debug.apk
```

`--user 0` matters on Samsung phones with Secure Folder (another Android user adb can't reach).

Native pieces (`app/android/app/src/main/kotlin/com/knagpal/kmessage/`):

| File | Does |
| --- | --- |
| `Engines.kt` | holds one Flutter engine for the process, so the connection runs without a window; the method channels |
| `GmListener.kt` | notification listener: keeps the process alive and wakes kMessage on a Google Messages notification. Reads only the notification's package and category. Does nothing while `<data dir>/needs_reauth` exists (signed out) |
| `SyncService.kt` | the short foreground service shown during a wake-up |
| `SignInActivity.kt` | the sign-in WebView; reads Google's cookies and wipes them before and after |
| `SessionKey.kt` | the session file's key, wrapped by the Android Keystore |
| `Updater.kt` | hands a verified update to the system installer |
| `ImeContent.kt` | takes pictures from the keyboard itself: Flutter's own path reads the whole picture on the main thread, which for a 5 MB photo outlasts the 2 seconds a keyboard waits. It replaces a private field of Flutter's view; if a Flutter upgrade breaks that it logs `kmessage-ime` and Flutter's handling stays |
| `ShareActivity.kt` | "Share → kMessage" from other apps |

A wake-up goes: listener → `startSync` → the engine's `wake` (reconnect, fetch, decide what to
notify) → Dart posts those notifications → `drained` (only on success, which needs the chat list and
every chat with something new fetched; the listener then dismisses Google's notification) → `syncDone` (always; ends the service).

Lines starting `kmessage-timing:` in logcat (tag `flutter`) give startup times on any build.
`kcore.log` is cut back to its last 2 MB when it passes 10 MB.

## CI

`.github/workflows/ci.yml` runs on every push and pull request, with no secrets.

| Job | Does | Artifact |
| --- | --- | --- |
| Go core | format check, vet, tests, race detector on the engine, generated-file check, cross-builds `kcore.dll` and `kcli.exe` | `core-windows` |
| Linux app | `flutter analyze`, `flutter test`, the integration tests against the test build's library, release bundle | Linux tarball |
| Android app | debug-signed APK (the release key never leaves the release machine) | APK |
| Windows app | runs the cross-built core's own checks on Windows, builds the app with it, packages | Windows zip with `install.ps1` |

Toolchain versions are pinned in the workflow to the ones used locally. `install.sh`,
`install.ps1`, `release.sh` and `core/build-windows-dll.sh` don't depend on CI, except that
`release.sh` takes the Windows zip from it.

## Releases

A release is a GitHub Release with an APK, a Linux tarball, a Windows zip, and the signed update
manifest. Run on an x86_64 Linux machine:

1. Bump `version:` in `app/pubspec.yaml`. The name (`0.3.0`) becomes the tag `v0.3.0`; the build
   number after `+` must be higher than the last release's, or phones and the updater refuse it.
2. Commit and push; wait for CI to pass on that commit.
3. `./release.sh`. It refuses uncommitted changes, an existing tag, an unpushed HEAD, a build
   number that didn't go up, or a debug-signed APK. It builds the APK (and verifies its
   signature) and the Linux tarball, downloads the Windows zip CI built for that exact commit,
   writes and signs `update.json` over all three, and publishes them with the commits since the
   previous tag as notes.

| Flag | |
| --- | --- |
| `--dry-run` | build and verify only |
| `--prerelease` | publish an alpha or beta (version like `0.3.0-alpha.1+7`) as a GitHub pre-release; "Latest" stays on the last full release, and only installs with "Include pre-releases" on are offered it |
| `--no-windows` | don't wait for CI: publish without a Windows build (Windows installs see no update for that release) |

**The Linux tarball** holds the release bundle plus `install.sh`, which installs for the current
user without sudo: the app to `~/.local/lib/kmessage`, the `kmessage` command to `~/.local/bin`,
a launcher to the app grid. `install.sh --uninstall` removes all three. It needs x86_64 and
glibc 2.38+ (Ubuntu 24.04 or newer), plus GTK 3, WebKitGTK 4.1 and libmpv from the system
(`sudo apt install libgtk-3-0t64 libwebkit2gtk-4.1-0 libmpv2`); the installer lists what is
missing. **The Windows zip** holds the Release folder plus `install.ps1`, which copies it to
`%LOCALAPPDATA%\Programs\kMessage` and adds a Start-menu shortcut.

**Android signing key**: `app/android/key.properties` (gitignored) points at the keystore, which
lives outside the repo in `~/.local/share/kmessage-signing/`. Without that file, release builds
fall back to the debug key. An APK signed with a different key can't update an installed one;
users then have to uninstall, which loses the pairing. The certificate's SHA-256, for
Obtainium's "expected signing certificate" option:
`aecfb8b343abd312ec235f41e09c75252878bcf9c19217d912039d6e8e9483d6`.

Installs made by `install.sh` without `--release` are debug-signed. Replacing one with a release
build (or the reverse) needs an uninstall first.

## Updates

Installed copies update themselves from the latest release (`core/update`, the Dart `Updater`
service, `Updater.kt`).

- **Manifest.** `update.json` lists the version, the build number and, per platform and UI
  variant, a file name, size and SHA-256. `update.json.sig` is its Ed25519 signature. The app
  fetches both from `releases/latest/download/` (or, with pre-releases on, from the newest
  release in the list), verifies the signature with the public key compiled into the core
  (`core/update/key.go`), refuses a build number that isn't higher than its own, downloads its
  file into `<data dir>/updates/` and checks size and hash. Only then is the update offered.
- **Applying.** Linux swaps the install folder the way the tarball's installer does and
  relaunches. Windows renames the running files aside, moves the new ones in, relaunches, and
  removes the leftovers at the next start. Android checks the APK is this app, newer and signed
  with the same certificate, then gives it to the system installer; on the Galaxy Fold5
  (Android 17) that replaced the app in about 2 seconds with no confirmation.
- **The update key.** `~/.local/share/kmessage-signing/update_ed25519` is the private key. It is
  never on GitHub and CI doesn't have it; `release.sh` signs with it locally. **Back it up
  together with the Android keystore.** If it is lost, installed copies can never be offered
  another update and everyone has to install the next version by hand.

  ```sh
  cd core
  go run ./cmd/updatesign sign -key KEYFILE -version 0.3.0 -build 12 -out DIR platform:variant:FILE...
  go run ./cmd/updatesign verify DIR      # signature, and the files beside the manifest
  ```

- **Trying an update without a release.** A build made with
  `--dart-define=KM_UPDATE_URL=http://127.0.0.1:8099` looks there instead of GitHub. Put a
  higher build's file and a manifest signed for it under `releases/latest/download/` of any
  static file server (`adb reverse tcp:8099 tcp:8099` for a phone). Test releases never go on
  the real release list.

## Rules for testing against a real account

The account kMessage is developed against has real people in it.

- Automated checks and exploratory testing **send nothing** from a real pairing: no messages,
  files, reactions, typing indicators or notification replies. The send path is covered by the
  engine tests and by the test build.
- Changes that aren't messages (mute, unread, archive) are made only on a conversation chosen
  for the purpose (`kcli probe set-test-chat`), and put back.
- Reading is fine: `kcli -session` reads through an existing sign-in without disturbing it.
- A third paired device makes the others take turns (see the manual's
  [Devices](manual.md#devices)); quit one of the daily ones before pairing a test copy.
