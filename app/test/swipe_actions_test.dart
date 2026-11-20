import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/swipe_actions.dart';

void main() {
  late List<String> fired;

  Widget host() => CupertinoApp(
        home: Center(
          child: SizedBox(
            width: 400,
            height: 76,
            child: SwipeActions(
              leading: [
                SwipeAction(label: 'Unread', icon: CupertinoIcons.mail, color: const Color(0xFF0000FF), onTap: () => fired.add('unread')),
              ],
              trailing: [
                SwipeAction(label: 'Delete', icon: CupertinoIcons.trash, color: const Color(0xFFFF0000), onTap: () => fired.add('delete')),
                SwipeAction(label: 'Hide Alerts', icon: CupertinoIcons.bell_slash, color: const Color(0xFF5E5CE6), onTap: () => fired.add('mute')),
              ],
              child: Container(key: const Key('row'), color: const Color(0xFFFFFFFF), child: const Text('Alex')),
            ),
          ),
        ),
      );

  setUp(() => fired = []);

  testWidgets('short left swipe snaps open and reveals both trailing actions', (t) async {
    await t.pumpWidget(host());
    await t.drag(find.byKey(const Key('row')), const Offset(-120, 0));
    await t.pumpAndSettle();
    expect(find.text('Delete'), findsOneWidget);
    expect(find.text('Hide Alerts'), findsOneWidget);
    expect(fired, isEmpty);
    await t.tap(find.text('Hide Alerts'));
    await t.pumpAndSettle();
    expect(fired, ['mute']);
  });

  testWidgets('full left swipe fires Delete', (t) async {
    await t.pumpWidget(host());
    await t.drag(find.byKey(const Key('row')), const Offset(-300, 0));
    await t.pumpAndSettle();
    expect(fired, ['delete']);
  });

  testWidgets('full right swipe toggles unread', (t) async {
    await t.pumpWidget(host());
    await t.drag(find.byKey(const Key('row')), const Offset(300, 0));
    await t.pumpAndSettle();
    expect(fired, ['unread']);
  });

  testWidgets('tiny swipe springs back closed', (t) async {
    await t.pumpWidget(host());
    await t.drag(find.byKey(const Key('row')), const Offset(-20, 0));
    await t.pumpAndSettle();
    expect(find.text('Delete'), findsNothing);
    expect(fired, isEmpty);
  });
}
