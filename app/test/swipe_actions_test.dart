import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/motion.dart';
import 'package:kmessage/ui/classic/swipe_actions.dart';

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

  late List<HapticKind> haptics;
  setUp(() {
    fired = [];
    haptics = [];
    Haptics.play = haptics.add;
  });

  double rowX(WidgetTester t) => t.getTopLeft(find.byKey(const Key('row'))).dx - t.getTopLeft(find.byType(SwipeActions)).dx;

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

  testWidgets('arming a full swipe ticks once; backing off ticks again; release then cancels', (t) async {
    await t.pumpWidget(host());
    final g = await t.startGesture(t.getCenter(find.byKey(const Key('row'))));
    for (var i = 0; i < 25; i++) {
      await g.moveBy(const Offset(-10, 0)); // to -250: past 55% of 400
      await t.pump();
    }
    expect(haptics, [HapticKind.arm]);
    for (var i = 0; i < 15; i++) {
      await g.moveBy(const Offset(10, 0)); // back to -100
      await t.pump();
    }
    expect(haptics, [HapticKind.arm, HapticKind.tick]);
    await g.up();
    await t.pumpAndSettle();
    expect(fired, isEmpty);
  });

  testWidgets('rubber-bands past the buttons when full swipe is off', (t) async {
    await t.pumpWidget(CupertinoApp(
      home: Center(
        child: SizedBox(
          width: 400,
          height: 76,
          child: SwipeActions(
            fullSwipe: false,
            trailing: [SwipeAction(label: 'Delete', icon: CupertinoIcons.trash, color: const Color(0xFFFF0000), onTap: () {})],
            child: Container(key: const Key('row'), color: const Color(0xFFFFFFFF), child: const Text('Alex')),
          ),
        ),
      ),
    ));
    final g = await t.startGesture(t.getCenter(find.byKey(const Key('row'))));
    for (var i = 0; i < 30; i++) {
      await g.moveBy(const Offset(-10, 0));
      await t.pump();
    }
    // Finger travelled ~300px (less drag slop); the row stops giving way
    // past the 74px button but keeps moving a little.
    final x = rowX(t);
    expect(x, lessThan(-74));
    expect(x, greaterThan(-74 - 150));
    await g.up();
    await t.pumpAndSettle();
    expect(rowX(t), closeTo(-74, 0.6));
  });

  testWidgets('a quick flick opens the row', (t) async {
    await t.pumpWidget(host());
    // 60px is short of half the buttons (74px): only the speed opens it.
    await t.fling(find.byKey(const Key('row')), const Offset(-60, 0), 1200,
        frameInterval: const Duration(milliseconds: 4));
    await t.pumpAndSettle();
    expect(find.text('Delete'), findsOneWidget);
    expect(fired, isEmpty);
  });
}
