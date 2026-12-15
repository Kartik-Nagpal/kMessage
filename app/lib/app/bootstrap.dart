// Everything that happens before and around the widgets, shared by every UI
// variant: load the Go core, make sure this is the only copy, open the
// engine (bringing the previous version's data over the first time), build
// the stores, and start the platform services. A variant supplies one thing:
// its root widget.
import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart' show MediaKit;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../services/android_bridge.dart';
import '../services/desktop_shell.dart';
import '../services/effects.dart';
import '../services/notifications.dart';
import '../services/single_instance.dart';
import '../services/timing.dart';
import '../services/updater.dart';
import '../services/video_frame.dart';
import '../stores/app.dart';

/// The UI variant this binary was built as (see docs/adding-a-ui.md).
const variant = String.fromEnvironment('KM_VARIANT', defaultValue: 'classic');

/// This build's version and build number (install.sh, release.sh and CI
/// pass them from pubspec.yaml). A build without them is a development
/// build, which doesn't update itself.
const appVersion = String.fromEnvironment('KM_VERSION', defaultValue: 'dev');
const appBuild = int.fromEnvironment('KM_BUILD');

/// For trying the updater out: look for updates here in place of the
/// project's releases. (What is found must still be signed with the
/// release key.)
const updateUrl = String.fromEnvironment('KM_UPDATE_URL');

/// How starting up is going, for the variant's root widget: it shows
/// progress until [app] is there, or what went wrong.
class Startup extends ChangeNotifier {
  Startup({this.variant = 'classic'});

  final String variant;

  /// Everything the widgets work with; null until the engine is open.
  App? app;

  /// Why the engine couldn't start, if it couldn't.
  String? error;

  /// The one-time import of the previous version's data, while it runs.
  ImportProgress import = ImportProgress();

  /// What the core says it is made of.
  BuildInfo? selfCheck;

  /// This is the test build: a fake phone is built into the core, and
  /// nothing it does can reach a person.
  bool fake = false;

  /// Tries again after a failure.
  Future<void> Function()? retry;

  void update(void Function() change) {
    change();
    notifyListeners();
  }
}

/// Starts kMessage with the variant's [root] widget.
Future<void> bootstrap(List<String> args, {required Widget Function(Startup) root}) async {
  WidgetsFlutterBinding.ensureInitialized();
  timingMark('main');
  try {
    MediaKit.ensureInitialized(); // video playback
  } catch (e) {
    debugPrint('video playback unavailable: $e');
  }
  final startup = Startup(variant: variant);
  runApp(root(startup));
  WidgetsBinding.instance.addPostFrameCallback((_) => timingMark('first frame'));
  await _start(startup, args);
}

Future<void> _start(Startup startup, List<String> args) async {
  try {
    // Android has no XDG/AppData folder: use the app's private storage.
    final dir = Platform.isAndroid ? p.join((await getApplicationSupportDirectory()).path, 'kmessage') : '';
    final (transport, init) = await FfiTransport.start(dataDir: dir);
    final dataDir = init['dataDir'] as String? ?? '';
    timingMark('core ready');
    // One copy per data folder (desktop; Android runs one app process).
    if (!Platform.isAndroid && !SingleInstance.held && args.contains(afterUpdateArg)) {
      // Started by an update: the old copy is on its way out.
      for (var i = 0; i < 100 && !SingleInstance.acquire(dataDir); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    if (!Platform.isAndroid && !SingleInstance.held && !SingleInstance.acquire(dataDir)) {
      // Already running (maybe hidden in the tray): bring that window back.
      SingleInstance.requestShow(dataDir);
      exit(0);
    }
    final engine = Engine(transport);
    startup.update(() => startup.fake = init['fake'] == true);

    // Listening before the engine opens, so no effect is missed; nothing is
    // carried out until the notifier is up.
    final pump = EffectsPump(engine, handle: _carryOut)..start();
    final check = await engine.selfCheck();
    // One line in logcat / the terminal, so a build can be checked without looking at the screen.
    debugPrint('kmessage-selfcheck: ok variant=$variant sqlite=${check.sqlite} ${check.os}/${check.arch}');

    // Opening takes the data folder, brings the previous version's data
    // over the first time (with progress), opens the database and starts
    // the connection.
    final progress = engine.dirty.listen((d) {
      if (d.scopes.contains('status')) startup.update(() => startup.import = engine.statusSync().import);
    });
    final key = Platform.isAndroid ? await AndroidBridge.sessionKey() : '';
    final Status status;
    try {
      status = await engine.open(sessionKey: key, appVersion: appVersion, appBuild: appBuild, variant: variant, updateUrl: updateUrl);
    } finally {
      await progress.cancel();
    }
    timingMark('engine open');
    debugPrint('kmessage-open: ok conn=${status.conn.wire} session=${status.hasSession} imported=${status.import.total}');

    final app = App(engine, status: status, grabFrame: grabVideoFrame)..start();
    app.updater = Updater(engine, quit: () async => DesktopShell.instance?.quit());
    timingMark('stores loaded');
    await Notifier.instance.init(
      onOpen: (convId) => _openChat(app, convId),
      // The engine keeps both until they can be done, and on a phone first
      // replaces a connection that has long been silent. The sync service
      // keeps the process online meanwhile.
      onReply: (convId, text) {
        unawaited(AndroidBridge.instance?.startSync());
        engine.notificationReply(convId: convId, text: text).catchError(app.connection.showError);
      },
      onMarkRead: (convId) {
        unawaited(AndroidBridge.instance?.startSync());
        engine.notificationMarkRead(convId: convId).catchError(app.connection.showError);
      },
    );
    pump.ready();
    timingMark('notifications ready');

    DesktopShell.init(app,
        startHidden: args.contains(hiddenArg),
        installed: !startup.fake && !Platform.environment.containsKey('KMESSAGE_DATA_DIR'));
    if (!Platform.isAndroid) SingleInstance.listenForShow(dataDir, () => DesktopShell.instance?.show());
    if (Platform.isAndroid) {
      // The engine may start with no window (a background wake-up).
      final resumed = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      app.nav.setFocused(resumed);
      final bridge = AndroidBridge(engine, pump)
        ..onContentInserted = (path) {
          _keyboardPicture(app, path);
        }
        ..init();
      // Reply / Mark as Read tapped while kMessage wasn't running.
      unawaited(Notifier.instance.drainPending());
      // Started by Google Messages' notification, with no screen: this is
      // the wake-up (its "wake" message came before Dart was listening).
      if (!resumed) unawaited(bridge.onWake(fresh: true));
    }
    startup.update(() {
      startup.selfCheck = check;
      startup.error = null;
      startup.app = app;
    });
  } catch (e) {
    debugPrint('kmessage-selfcheck: FAILED $e');
    startup.update(() {
      startup.error = e is EngineException ? e.message : '$e';
      startup.retry = () {
        startup.update(() => startup.error = null);
        return _start(startup, args);
      };
    });
  }
}

/// A notification was clicked: show its chat, above any page left open.
void _openChat(App app, String convId) {
  DesktopShell.instance?.show();
  // "kMessage was signed out": the window now shows the sign-in screen.
  if (convId == Notifier.signedOutPayload) return;
  app.nav.openFromOutside(convId);
}

/// A picture chosen on the Android keyboard (its clipboard, a GIF, a
/// sticker) goes to the open chat, whose message box the keyboard was in.
void _keyboardPicture(App app, String? path) {
  if (path == null) {
    app.connection.showError('Couldn’t read that picture from the keyboard.');
    return;
  }
  final open = app.nav.selectedId;
  if (open == null || app.nav.composing) return;
  app.composers.of(open).addFiles([path]);
}

/// What each effect means on this device.
Future<void> _carryOut(Effect e) async {
  switch (e.type) {
    case EffectType.notify:
      final n = e.notify!;
      await Notifier.instance.show(ChatNotice(
        convId: n.convId,
        chatName: n.chatName,
        body: n.body,
        at: n.at,
        messageId: n.messageId,
        sender: n.sender,
        isGroup: n.isGroup,
        sound: n.sound,
      ));
    case EffectType.dismiss:
      await Notifier.instance.dismiss(e.convId);
    case EffectType.signedOut:
      await Notifier.instance.showSignedOut();
    case EffectType.signedIn:
      await Notifier.instance.dismissSignedOut();
    case EffectType.timing:
      timingMark(e.text);
    default:
      // pair_emoji and error are shown by the UI, which listens itself.
      break;
  }
}
