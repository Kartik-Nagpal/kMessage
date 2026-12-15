// Touch gestures in a chat and on the list.
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/app.dart';
import 'package:kmessage/ui/classic/chat_list.dart';
import 'package:kmessage/ui/classic/motion.dart';

import 'support/harness.dart' hide ChatList;

void main() {
  final haptics = <HapticKind>[];
  final realHaptics = Haptics.play;
  setUp(() {
    haptics.clear();
    Haptics.play = haptics.add;
  });
  tearDown(() => Haptics.play = realHaptics);

  World world({int extra = 0}) => World(chats: [
        chat('c1', name: 'Alex Example'),
        for (var i = 0; i < extra; i++) chat('x$i', name: 'Person $i', minutesAgo: i + 1),
      ], messages: {
        'c1': [msg('m1', 'c1', text: 'Swipe me')],
      });

  Future<App> pumpPhone(WidgetTester t, {int extra = 0}) =>
      pumpClassic(t, world(extra: extra), const PhoneView(), size: const Size(390, 844));

  Future<void> dragBubble(WidgetTester t, double dx) async {
    final g = await t.startGesture(t.getCenter(find.text('Swipe me')));
    final step = dx.sign * 8;
    for (var moved = 0.0; moved.abs() < dx.abs(); moved += step) {
      await g.moveBy(Offset(step, 0));
      await t.pump();
    }
    await g.up();
    await t.pumpAndSettle();
  }

  testWidgets('swipe right on a bubble arms reply with a haptic, then replies', (t) async {
    final s = await pumpPhone(t);
    s.select('c1');
    await t.pumpAndSettle();
    expect(find.text('Swipe me'), findsOneWidget);

    await dragBubble(t, 50); // short of the 64px trigger (after drag slop)
    expect(haptics, isEmpty);
    expect(s.composers.of('c1').replyToId, '');

    await dragBubble(t, 120);
    expect(haptics, [HapticKind.arm]);
    expect(s.composers.of('c1').replyToId, 'm1');
  });

  testWidgets('swipe left reveals timestamps and springs back on release', (t) async {
    final s = await pumpPhone(t);
    s.select('c1');
    await t.pumpAndSettle();
    final x0 = t.getTopLeft(find.text('Swipe me')).dx;
    final g = await t.startGesture(t.getCenter(find.text('Swipe me')));
    for (var i = 0; i < 40; i++) {
      await g.moveBy(const Offset(-8, 0));
      await t.pump();
    }
    // Received bubbles stay put; the time label slides in from the right.
    expect(find.textContaining(RegExp(r'\d:\d\d [AP]M')), findsWidgets);
    await g.up();
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.text('Swipe me')).dx, closeTo(x0, 0.6));
  });

  group('search field', () {
    double searchTop(WidgetTester t) => t.getTopLeft(find.byType(CupertinoSearchTextField, skipOffstage: false)).dy;
    double titleBottom(WidgetTester t) => t.getBottomLeft(find.text('Messages')).dy;

    testWidgets('phone: tucked away above the list until pulled down', (t) async {
      await pumpPhone(t, extra: 30);
      await t.pumpAndSettle();
      expect(searchTop(t), lessThan(titleBottom(t))); // scrolled up under the header
      await t.drag(find.text('Person 3'), const Offset(0, 300));
      await t.pumpAndSettle();
      expect(searchTop(t), greaterThanOrEqualTo(titleBottom(t)));
      // Scrolling up past half its height leaves it partly shown; it snaps away.
      await t.drag(find.text('Person 3'), const Offset(0, -45)); // ~27px after drag slop
      await t.pumpAndSettle();
      expect(searchTop(t), lessThan(titleBottom(t)));
    });

    testWidgets('phone: tucked away again when the app comes back', (t) async {
      await pumpPhone(t, extra: 30);
      await t.pumpAndSettle();
      await t.drag(find.text('Person 3'), const Offset(0, 300));
      await t.pumpAndSettle();
      expect(searchTop(t), greaterThanOrEqualTo(titleBottom(t)));
      for (final st in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        t.binding.handleAppLifecycleStateChanged(st);
      }
      await t.pumpAndSettle();
      expect(searchTop(t), lessThan(titleBottom(t)));
    });

    testWidgets('desktop: always visible', (t) async {
      await pumpClassic(t, world(extra: 30), ChatList(onOpen: (_) {}), size: const Size(1200, 800));
      await t.pumpAndSettle();
      expect(searchTop(t), greaterThanOrEqualTo(titleBottom(t)));
    });

    testWidgets('typing searches chats and messages; a hit opens its chat at the message', (t) async {
      final w = world(extra: 5);
      final s = await pumpClassic(t, w, ChatList(onOpen: (_) {}), size: const Size(1200, 800));
      await t.enterText(find.byType(CupertinoSearchTextField), 'swipe');
      await t.pump(const Duration(milliseconds: 200));
      await t.pump();
      expect(w.f.callsTo('search').last['query'], 'swipe');
      expect(find.text('MESSAGES (1)'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('m-m1')));
      await t.pump();
      expect(s.selectedId, 'c1');
      expect(s.nav.highlightMessageId, 'm1');
    });
  });
}
