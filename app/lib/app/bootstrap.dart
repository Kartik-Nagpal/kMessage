// Everything that happens before the first widget, shared by every UI
// variant: load the Go core, find the data folder, then hand the variant's
// root widget what it needs.
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core_bridge/engine.dart';

/// The UI variant this binary was built as (see docs/adding-a-ui.md).
const variant = String.fromEnvironment('KM_VARIANT', defaultValue: 'classic');

/// What bootstrap learned, for the variant's root widget.
class Boot {
  const Boot({required this.variant, this.dataDir = '', this.selfCheck, this.status, this.error});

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
  Boot boot;
  try {
    // Android has no XDG/AppData folder: use the app's private storage.
    final dir = Platform.isAndroid ? p.join((await getApplicationSupportDirectory()).path, 'kmessage') : '';
    final (transport, init) = await FfiTransport.start(dataDir: dir);
    final engine = Engine(transport);
    final check = await engine.selfCheck();
    // Takes the data folder, imports the previous version's cache the first
    // time, opens the database and starts the connection.
    final status = await engine.open();
    boot = Boot(variant: variant, dataDir: init['dataDir'] as String? ?? '', selfCheck: check, status: status);
    debugPrint('kmessage-open: ok conn=${status.conn.wire} session=${status.hasSession} imported=${status.import.total}');
    // One line in logcat / the terminal, so a build can be checked without looking at the screen.
    debugPrint('kmessage-selfcheck: ok variant=$variant sqlite=${check.sqlite} ${check.os}/${check.arch}');
  } catch (e) {
    debugPrint('kmessage-selfcheck: FAILED $e');
    boot = Boot(variant: variant, error: '$e');
  }
  runApp(root(boot));
}
