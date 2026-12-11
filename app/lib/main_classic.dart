// Entry point of the "classic" UI variant.
//
// Build with: flutter build <target> -t lib/main_classic.dart --dart-define=KM_VARIANT=classic
// (install.sh and release.sh do this). There is no lib/main.dart: every
// variant has its own entry point and shares everything outside ui/<variant>/.
import 'package:cupertino_ui/cupertino_ui.dart';

import 'app/bootstrap.dart';

Future<void> main(List<String> args) => bootstrap(args, root: (boot) => ClassicApp(boot));

/// Placeholder root while the rebuild's engine is being written: shows that
/// the Go core loaded and what it was built with.
class ClassicApp extends StatelessWidget {
  const ClassicApp(this.boot, {super.key});
  final Boot boot;

  @override
  Widget build(BuildContext context) {
    final check = boot.selfCheck;
    final lines = [
      'Variant: ${boot.variant}',
      if (boot.error != null) 'Core failed to start: ${boot.error}',
      if (check != null) ...[
        'SQLite ${check.sqlite} with full-text search',
        'Core: ${check.go} on ${check.os}/${check.arch}',
      ],
      if (boot.status case final st?) ...[
        'Engine: open, ${st.hasSession ? 'paired' : 'not paired'}, connection ${st.conn.wire}',
        if (st.import.total > 0) 'Brought over ${st.import.total} messages from the previous version',
      ],
      if (boot.dataDir.isNotEmpty) 'Data folder: ${boot.dataDir}',
    ];
    return CupertinoApp(
      title: 'kMessage',
      debugShowCheckedModeBanner: false,
      home: CupertinoPageScaffold(
        child: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('kMessage', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  const Text('Rebuild in progress: this build only checks that the core loads.'),
                  const SizedBox(height: 16),
                  for (final l in lines) Padding(padding: const EdgeInsets.only(top: 4), child: Text(l)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
