// Entry point of the "classic" UI variant.
//
// Build with: flutter build <target> -t lib/main_classic.dart --dart-define=KM_VARIANT=classic
// (install.sh and release.sh do this). There is no lib/main.dart: every
// variant has its own entry point and shares everything outside ui/<variant>/.
import 'app/bootstrap.dart';
import 'ui/classic/app.dart';

Future<void> main(List<String> args) => bootstrap(args, root: ClassicApp.new);
