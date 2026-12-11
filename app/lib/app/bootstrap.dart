// Everything that happens before the first widget, shared by every UI
// variant: load the Go core, find the data folder, then hand the variant's
// root widget what it needs.
import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core_bridge/engine.dart';
import '../services/android_bridge.dart';
import '../services/effects.dart';
import '../services/notifications.dart';
import '../services/timing.dart';

/// The UI variant this binary was built as (see docs/adding-a-ui.md).
const variant = String.fromEnvironment('KM_VARIANT', defaultValue: 'classic');

/// What bootstrap learned, for the variant's root widget.
class Boot {
  const Boot({required this.variant, this.dataDir = '', this.selfCheck, this.status, this.error, this.fake = false});

  /// This is the test build: a fake phone is built into the core, and
  /// nothing it does can reach a person.
  final bool fake;

  /// The engine's state right after it opened; null if it didn't.
  final Status? status;
  final String variant;
  final String dataDir;

  /// What the core says it is made of; null if it didn't start.
  final BuildInfo? selfCheck;
  final String? error;
}

Future<void> bootstrap(List<String> args, {required Widget Function(Boot) root}) async {
  WidgetsFlutterBinding.ensureInitialized();
  timingMark('start');
  Boot boot;
  try {
    // Android has no XDG/AppData folder: use the app's private storage.
    final dir = Platform.isAndroid ? p.join((await getApplicationSupportDirectory()).path, 'kmessage') : '';
    final (transport, init) = await FfiTransport.start(dataDir: dir);
    final engine = Engine(transport);
    // Listening before the engine opens, so no effect is missed; nothing is
    // carried out until the notifier is up.
    final pump = EffectsPump(engine, handle: _carryOut)..start();
    final check = await engine.selfCheck();
    // Takes the data folder, imports the previous version's cache the first
    // time, opens the database and starts the connection.
    final key = Platform.isAndroid ? await AndroidBridge.sessionKey() : '';
    final status = await engine.open(sessionKey: key);
    timingMark('engine open');
    boot = Boot(variant: variant, dataDir: init['dataDir'] as String? ?? '', selfCheck: check, status: status, fake: init['fake'] == true);
    debugPrint('kmessage-open: ok conn=${status.conn.wire} session=${status.hasSession} imported=${status.import.total}');
    // One line in logcat / the terminal, so a build can be checked without looking at the screen.
    debugPrint('kmessage-selfcheck: ok variant=$variant sqlite=${check.sqlite} ${check.os}/${check.arch}');

    await Notifier.instance.init(
      onOpen: (_) {},
      onReply: (convId, text) => unawaited(engine.notificationReply(convId: convId, text: text)),
      onMarkRead: (convId) => unawaited(engine.notificationMarkRead(convId: convId)),
    );
    pump.ready();
    if (Platform.isAndroid) {
      final bridge = AndroidBridge(engine, pump)..init();
      unawaited(Notifier.instance.drainPending());
      // Started by Google Messages' notification, with no screen: this is
      // the wake-up (its "wake" message came before Dart was listening).
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        unawaited(bridge.onWake(fresh: true));
      }
    }
  } catch (e) {
    debugPrint('kmessage-selfcheck: FAILED $e');
    boot = Boot(variant: variant, error: '$e');
  }
  runApp(root(boot));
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
