# Adding a UI

kMessage's UI is a replaceable layer. A **variant** is one way the app looks and is laid out;
`classic` is the only one today. A variant is chosen when the app is built, and code of other
variants isn't in the binary. This file says what a variant is, the rules that keep variants
possible, and how to add one.

## What a variant is, and isn't

A variant decides layout, look and feel: which panes exist, how you move between them, what a
bubble looks like, gestures, animation, theme.

A variant doesn't decide what the app can do. Every variant has the same features, talks to the
same engine through the same stores, and uses the same data folder and application id. Someone
who switches variant (by installing the other build over the first) keeps their pairing,
history, drafts and settings.

```text
app/lib/
  core_bridge/   the engine's API (generated) and its transport   ┐
  stores/        what is on show: chats, threads, composers, …    │ shared by
  services/      notifications, tray, sign-in, Android, updater   │ every variant
  app/           bootstrap: everything before the first widget    │
  ui/shared/     behaviour any layout can reuse                   ┘
  ui/classic/    one variant
  main_classic.dart   its entry point
```

## The three rules

`app/test/architecture_test.dart` checks them on every test run by reading imports.

1. **Stores are layout-free.** `lib/stores` imports nothing from `ui/` and no widget library.
   A store knows *what* is selected and open (a chat, a folder, compose, details); it never
   knows about panes, routes, transitions, gestures or widget types.
2. **`ui/shared` holds behaviour, a variant folder holds look.** `ui/shared` imports no variant,
   and variants never import each other. If two variants want the same widget, it moves to
   `ui/shared` (if it is behaviour: link detection, the video viewer) or is written twice (if it
   is look).
3. **Services never touch a variant's widgets.** Notifications, the tray, share, sign-in, the
   Android bridge and the updater call stores and the engine only.

## What you build on

**`App`** (`stores/app.dart`) holds everything; a root widget gets it from `Startup.app`.

| Store | Holds | Changes when |
| --- | --- | --- |
| `app.connection` | connection state, signed in or not (`needsSignIn`), pairing emoji, history progress, held scheduled messages, the available update, the last error | scope `status` |
| `app.chats` | inbox (pinned and rest), archive, spam; unread count | scope `chats` |
| `app.nav` | which folder, which chat is selected, whether compose or details is open, a message to jump to | the user navigates |
| `app.threads.of(id)` | a window of one chat's messages, pending and scheduled ones; load older, jump to a message | scope `thread:<id>` |
| `app.composers.of(id)` | one chat's draft: text, attachments, reply; send, schedule, record | scope `draft:<id>` |
| `app.settings` | engine settings and the UI's own preferences | scope `settings` |
| `app.media`, `app.search`, `app.contacts` | downloaded files, search results, people | on demand |

They are plain `ChangeNotifier`s. Listen to the narrowest one that has what a widget shows. The
classic UI's `ui/classic/scope.dart` is one way to do that (`Scope.of(context)` records which
stores a widget read and rebuilds it only for those); a variant may copy it or use the stores
directly.

Commands live on the stores and on `App` (`app.setArchived`, `app.startConversation`,
`composer.send`, …). For anything they don't wrap, `app.engine` is the generated API.

**Presence.** The engine sends read receipts only for the chat that is on screen while the app
is in front. `nav.selectedId` is the chat on screen; the root widget reports whether the window
has the user's attention with `nav.setFocused` (see the lifecycle handling in
`ui/classic/app.dart`). A variant that shows a chat without
selecting it, or selects one without showing it, breaks read receipts.

**`ui/shared`** currently offers link finding and sentence capitalization (`text_tools.dart`)
and the full-screen video viewer.

**`Startup`** (`app/bootstrap.dart`) is what the root widget is given: `app` is null until the
engine is open; meanwhile `import` reports the one-time import's progress, `error` says why
starting failed and `retry` tries again; `fake` is true in the test build, which must say so on
screen.

## Adding a variant, step by step

Say it is called `compact`.

1. **Create `app/lib/ui/compact/`** with a root widget that takes a `Startup`:

   ```dart
   class CompactApp extends StatelessWidget {
     const CompactApp(this.startup, {super.key});
     final Startup startup;
     // Show progress or the error while startup.app is null; then the app.
   }
   ```

2. **Create `app/lib/main_compact.dart`**:

   ```dart
   import 'app/bootstrap.dart';
   import 'ui/compact/app.dart';

   Future<void> main(List<String> args) => bootstrap(args, root: CompactApp.new);
   ```

3. **Run the contract suite against it.** `app/test/support/variant_contract.dart` is what every
   variant must do, written without reference to any layout. Add
   `app/test/variant_compact_test.dart`:

   ```dart
   import 'package:kmessage/ui/compact/app.dart';
   import 'support/variant_contract.dart';

   void main() => variantContract('compact', CompactApp.new);
   ```

   `flutter test test/variant_compact_test.dart test/architecture_test.dart` must pass. The
   architecture test picks the new folder up by itself.

4. **Build and run it**:

   ```sh
   cd app
   flutter run -d linux -t lib/main_compact.dart --dart-define=KM_VARIANT=compact
   ./install.sh --variant=compact          # from the repo root; install.ps1 -Variant compact
   ```

   Use the test build (`KCORE_TAGS=kcoretest`, see
   [development.md](development.md#the-test-build)) while developing: it has a fake phone
   inside, so nothing typed into a half-finished UI reaches anyone.

5. **Write its own widget tests** on `test/support/harness.dart` (`World` and the fake engine
   are variant-neutral; `pumpClassic` is the classic UI's mount helper, so add your own).

6. **Release it**: `release.sh` and `.github/workflows/ci.yml` build `classic` only today (the
   `variant=` line near the top of `release.sh`; the build steps in the workflow). Make both
   loop over the variants, and give the second variant's files its name
   (`kMessage-<version>-linux-x64-compact.tar.gz`). The update manifest already lists a file
   per platform *and variant*.

## How updates keep someone on their variant

The app tells the engine which variant it is (`KM_VARIANT`, passed to `open`). The updater picks
the manifest entry for this platform and this variant, so a `compact` install is only ever
offered `compact` builds. A release that lacks a build for some variant simply isn't offered to
installs of that variant.

## What not to do

- Don't put a feature in a variant. If `compact` can do something `classic` can't, it belongs
  in a store or the engine, and then both can.
- Don't read the database or call the phone from a widget. Everything goes through the stores.
- Don't branch on the variant's name inside `stores/` or `services/`.
