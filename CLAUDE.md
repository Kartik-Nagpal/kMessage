# CLAUDE.md

Guidance for Claude Code (claude.ai/code) working in this repository.

kMessage is a client for Google Messages (Linux, Windows, Android). A Go core holds a sync
engine and a SQLite database on top of
[libgm](https://github.com/mautrix/gmessages/tree/main/pkg/libgm) (the Messages-for-Web
protocol); a Flutter app loads it through dart:ffi and shows what is in the database.

Docs, kept in sync when behaviour changes: `docs/manual.md` (user-facing), `docs/development.md`
(build, test, release), `docs/architecture.md` (design), `docs/adding-a-ui.md` (UI variants),
`docs/protocol-notes.md` (what the phone does, measurements). `README.md` is a short overview.

## Toolchains

Under `~/.local` (no root): Go at `~/.local/go/bin`, Flutter at `~/.local/flutter/bin`, Android
SDK at `~/.local/android`, JDK at `~/.local/jdk`. Add them to PATH if commands aren't found.

## Commands

```sh
# Go core (always through build.sh: it holds the build tags, e.g. sqlite_fts5)
core/build.sh test                                   # all; one: core/build.sh test ./engine -run TestName
core/build.sh vet
core/build.sh kcli                                   # dev CLI → core/bin/kcli
cd core && go run ./cmd/gendart                      # after changing core/api: regenerate api.g.dart
cd core && go test -tags "$(./build.sh tags)" -race ./engine ./db ./gm/...

# Flutter app (there is no lib/main.dart: each UI variant has its own entry point)
cd app && flutter analyze
cd app && flutter test                               # one: flutter test test/x_test.dart --plain-name '<name>'
cd app && flutter run -d linux -t lib/main_classic.dart --dart-define=KM_VARIANT=classic
cd app && flutter build apk --debug -t lib/main_classic.dart --dart-define=KM_VARIANT=classic

# Test build: a fake phone inside the core, nothing can reach a person
KCORE_TAGS=kcoretest core/build.sh lib /tmp/libkcore_fake.so
cd app && KCORE_LIB=/tmp/libkcore_fake.so flutter test test/integration
cd app && KCORE_TAGS=kcoretest flutter run -d linux -t lib/main_classic.dart --dart-define=KM_VARIANT=classic

# Build + install everywhere (this machine and every adb-attached phone), then (re)launch
./install.sh [--desktop|--phones] [--release] [--no-launch] [--variant=classic]

# Release (APK + Linux tarball + CI's Windows zip + signed update manifest)
./release.sh --dry-run
```

- After changing anything in `core/`, rebuild and commit the Windows DLL:
  `core/build-windows-dll.sh` → `core/bin/kcore.dll`.
- After changing `core/api`, run gendart and commit `app/lib/core_bridge/api.g.dart` (a Go test
  fails while it is stale; never `dart format` it).
- Releases: bump `version:` in `app/pubspec.yaml` (build number after `+` must increase),
  commit, push, wait for CI, then `./release.sh`. Only when the owner asks for a release.
- `KMESSAGE_DATA_DIR=/some/dir` runs the app or kcli on separate, unpaired state. Default data
  dir `~/.local/share/kmessage`: `kmessage.db`, `session.json`, `kcore.log`, `media/`,
  `avatars/`, `drafts/`, `updates/`.
- Never commit `cookies*.json`, `session.json`, `app/android/key.properties`, or anything from
  `~/.local/share/kmessage-signing/` (Android keystore and the update signing key).

## Rules for a real account

The development account has real people in it.

- Never send anything from a real pairing while testing: no messages, files, reactions, typing
  indicators or notification replies. Use engine tests or the test build (`kcoretest`).
- Mute / unread / archive changes only on the conversation named with `kcli probe set-test-chat`,
  and put back.
- Reading is fine. `kcli -session ~/.local/share/kmessage -data /tmp/x …` reads through the
  desktop's sign-in without rewriting it.

## Architecture

**Go core (`core/`, module `kmessage/core`)**

- `api`: every type and call that crosses to Dart (`Methods` table with a mode per method:
  `sync` read-only and callable on the UI thread, `async`, or `op` for slow calls that answer
  `{"pending": id}` and finish as an event). `cmd/gendart` generates the Dart side.
- `gm`: `Client` interface over libgm, the real adapter (pairing, encrypted session file,
  conversions), and `gmfake`, a scriptable fake phone.
- `db`: schema, migrations, all SQL. One writer, a read-only pool, WAL, FTS5.
- `engine`: the reconciler (lists, left-inbox check, catch-up, local changes with read-back),
  the durable outbox, session-slot policy, notification decisions, history download, people,
  files, update checks.
- `importer` (0.2 `cache.db` → `kmessage.db`), `lock` (data-folder lock), `update` (signed
  manifest, download, in-place swap), `ffi` (four C functions), `cmd/kcli`.

Principles: the phone is the truth and the engine pulls it (pushes are hints); a query reads the
database and a command is written to it first, so the app never waits for the phone; nothing is
ever resent silently.

**Boundary**: `kcore_init`, `kcore_call(requestJSON)`, `kcore_next_event(timeoutMs)`,
`kcore_free`. Events are `Dirty` (merged scopes such as `chats`, `thread:<id>`, `status`; read
again) and `Effect` (numbered, exactly once: notify, dismiss, signed out, pairing emoji, error).
**Adding an operation**: add the method and its types in `core/api/methods.go`, implement it on
the engine, run gendart, call it from a store.

**Flutter app (`app/lib/`)**

- `core_bridge/`: `api.g.dart` (generated), `engine.dart` (worker isolate, event pump), `ffi.dart`.
- `stores/`: plain `ChangeNotifier`s (`connection`, `chat_list`, `thread`, `composer`, `nav`,
  `settings`, `media`, `search`, `contacts`), tied together by `App` in `stores/app.dart`.
- `services/`: notifications, effects pump, Android bridge, desktop shell, single instance,
  sign-in, audio, voice recorder, updater.
- `app/bootstrap.dart`: everything before the first widget; takes the variant's root widget.
- `ui/shared/` (behaviour), `ui/classic/` (the one UI variant), `main_classic.dart`.

Three rules, enforced by `app/test/architecture_test.dart`: stores import no `ui/` and no widget
library; `ui/shared` imports no variant and variants don't import each other; services import no
variant. Don't describe the app or a variant by another product's name.

**Android native (`app/android/app/src/main/kotlin/com/knagpal/kmessage/`)**: `Engines.kt`
(one Flutter engine per process, method channels), `GmListener.kt` (notification listener: keeps
the process alive, wakes on Google Messages notifications), `SyncService.kt`, `SignInActivity.kt`,
`SessionKey.kt`, `Updater.kt`, `ImeContent.kt`, `ShareActivity.kt`.

**Platform builds**: `app/linux/CMakeLists.txt` and Gradle call `core/build.sh` on every build;
`app/windows/CMakeLists.txt` uses `core/bin/kcore.dll` (CI builds its own); Android is
arm64-v8a only.

## Testing

- **Go**: engine tests run the real engine and database against `gmfake.Phone` under
  `testing/synctest` (deterministic time). A behaviour bug becomes an engine test first.
- **Dart**: `test/support/harness.dart` gives a `World` (a fake engine answering calls the way
  the real one does) and `pumpClassic`. `test/support/variant_contract.dart` is what every UI
  variant must do. `test/integration/` runs through the real library (test build) when
  `KCORE_LIB` is set.
- Anything touching the live protocol is checked by hand with `kcli` (reads only) or measured
  and recorded in `docs/protocol-notes.md`.
