import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/main.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/chat_list.dart';
import 'package:kmessage/ui/motion.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async => switch (method) {
        'fetchMessages' => {'messages': []},
        'listConversationsPage' => {'conversations': []},
        _ => null,
      };
}

void main() {
  late Directory dir;
  late LocalDb db;
  late List<HapticKind> haptics;
  setUp(() {
    haptics = [];
    Haptics.play = haptics.add;
    dir = Directory.systemTemp.createTempSync('kmessage_gestures');
    db = LocalDb.open(dir.path);
    final now = DateTime.now().toUtc();
    db.upsertConversations([
      Conversation({'id': 'c1', 'name': 'Alex Example', 'isRcs': true, 'lastMessageAt': now.toIso8601String()}),
    ]);
    db.upsertMessages([
      Message({
        'id': 'm1',
        'conversationId': 'c1',
        'status': 'received',
        'transport': 'rcs',
        'text': 'Swipe me',
        'timestamp': now.toIso8601String(),
      }),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  Future<AppState> pumpPhone(WidgetTester t) async {
    final s = AppState(FakeCore(), db, hasSession: true, dataDir: dir.path);
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      state: s,
      child: const CupertinoApp(home: CupertinoPageScaffold(child: PhoneView())),
    ));
    await t.pump();
    return s;
  }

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
    expect(s.replyTo('c1'), isNull);

    await dragBubble(t, 120);
    expect(haptics, [HapticKind.arm]);
    expect(s.replyTo('c1')?.id, 'm1');
    s.dispose();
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
    s.dispose();
  });

  group('search field', () {
    setUp(() {
      final now = DateTime.now().toUtc();
      db.upsertConversations([
        for (var i = 0; i < 30; i++)
          Conversation({'id': 'x$i', 'name': 'Person $i', 'lastMessageAt': now.subtract(Duration(minutes: i)).toIso8601String()}),
      ]);
    });

    double searchTop(WidgetTester t) => t.getTopLeft(find.byType(CupertinoSearchTextField, skipOffstage: false)).dy;
    double titleBottom(WidgetTester t) => t.getBottomLeft(find.text('Messages')).dy;

    testWidgets('phone: tucked away above the list until pulled down', (t) async {
      final s = await pumpPhone(t);
      await t.pumpAndSettle();
      expect(searchTop(t), lessThan(titleBottom(t))); // scrolled up under the header
      await t.drag(find.text('Person 3'), const Offset(0, 300));
      await t.pumpAndSettle();
      expect(searchTop(t), greaterThanOrEqualTo(titleBottom(t)));
      // Scrolling up past half its height leaves it partly shown; it snaps away.
      await t.drag(find.text('Person 3'), const Offset(0, -45)); // ~27px after drag slop
      await t.pumpAndSettle();
      expect(searchTop(t), lessThan(titleBottom(t)));
      s.dispose();
    });

    testWidgets('phone: tucked away again when the app comes back', (t) async {
      final s = await pumpPhone(t);
      await t.pumpAndSettle();
      await t.drag(find.text('Person 3'), const Offset(0, 300));
      await t.pumpAndSettle();
      expect(searchTop(t), greaterThanOrEqualTo(titleBottom(t)));
      for (final st in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        t.binding.handleAppLifecycleStateChanged(st);
      }
      await t.pumpAndSettle();
      expect(searchTop(t), lessThan(titleBottom(t)));
      s.dispose();
    });

    testWidgets('desktop: always visible', (t) async {
      final s = AppState(FakeCore(), db, hasSession: true, dataDir: dir.path);
      t.view.physicalSize = const Size(1200, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(AppScope(state: s, child: CupertinoApp(home: CupertinoPageScaffold(child: ChatList(onOpen: (_) {})))));
      await t.pumpAndSettle();
      expect(searchTop(t), greaterThanOrEqualTo(titleBottom(t)));
      s.dispose();
    });
  });
}
