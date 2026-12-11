import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/app/bootstrap.dart';
import 'package:kmessage/main_classic.dart';

void main() {
  testWidgets('shows what the core reported', (t) async {
    await t.pumpWidget(const ClassicApp(Boot(
      variant: 'classic',
      dataDir: '/tmp/x',
      selfCheck: {'sqlite': '3.54.1', 'go': 'go1.27', 'os': 'linux', 'arch': 'amd64'},
    )));
    expect(find.text('SQLite 3.54.1 with full-text search'), findsOneWidget);
    expect(find.text('Variant: classic'), findsOneWidget);
  });

  testWidgets('shows a core failure instead of a blank screen', (t) async {
    await t.pumpWidget(const ClassicApp(Boot(variant: 'classic', error: 'no library')));
    expect(find.textContaining('Core failed to start: no library'), findsOneWidget);
  });
}
