import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/main.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/chat_list.dart';
import 'package:kmessage/ui/conversation_view.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async => switch (method) {
        'fetchMessages' => {'messages': []},
        'listConversationsPage' => {'conversations': []},
        _ => null,
      };
}

/// Sends an Android predictive-back event the way the engine does.
Future<void> backGesture(WidgetTester t, String method, [double? progress]) async {
  final args = progress == null
      ? null
      : {
          'touchOffset': [5.0, 400.0],
          'progress': progress,
          'swipeEdge': 0,
        };
  await t.binding.defaultBinaryMessenger.handlePlatformMessage(
    SystemChannels.backGesture.name,
    SystemChannels.backGesture.codec.encodeMethodCall(MethodCall(method, args)),
    (_) {},
  );
  await t.pump();
}

void main() {
  late Directory dir;
  late LocalDb db;
  const width = 390.0;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_panes');
    db = LocalDb.open(dir.path);
    final now = DateTime.now().toUtc();
    db.upsertConversations([
      for (var i = 0; i < 30; i++)
        Conversation({'id': 'c$i', 'name': 'Person $i', 'lastMessageAt': now.subtract(Duration(minutes: i)).toIso8601String()}),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  Future<AppState> pumpPhone(WidgetTester t) async {
    final s = AppState(FakeCore(), db, hasSession: true, dataDir: dir.path);
    t.view.physicalSize = const Size(width, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      state: s,
      child: const CupertinoApp(home: CupertinoPageScaffold(child: PhoneView())),
    ));
    await t.pumpAndSettle();
    return s;
  }

  double chatX(WidgetTester t) => t.getTopLeft(find.byType(ConversationView)).dx;

  testWidgets('opening a chat slides it in over the list', (t) async {
    final s = await pumpPhone(t);
    s.select('c0');
    await t.pump();
    await t.pump(const Duration(milliseconds: 150));
    final mid = chatX(t);
    expect(mid, greaterThan(0));
    expect(mid, lessThan(width));
    expect(find.text('Person 5'), findsOneWidget); // list still visible beneath
    await t.pumpAndSettle();
    expect(chatX(t), 0);
    expect(find.text('Person 5'), findsNothing); // list is offstage once covered
    s.dispose();
  });

  testWidgets('predictive back drags the chat; cancel puts it back', (t) async {
    final s = await pumpPhone(t);
    s.select('c0');
    await t.pumpAndSettle();
    await backGesture(t, 'startBackGesture', 0);
    await backGesture(t, 'updateBackGestureProgress', 0.5);
    expect(chatX(t), closeTo(width / 2, 1));
    expect(find.text('Person 5'), findsOneWidget);
    await backGesture(t, 'cancelBackGesture');
    await t.pumpAndSettle();
    expect(chatX(t), closeTo(0, 0.6));
    expect(s.selectedId, 'c0');
    s.dispose();
  });

  testWidgets('predictive back commit finishes the slide and leaves the chat', (t) async {
    final s = await pumpPhone(t);
    s.select('c0');
    await t.pumpAndSettle();
    await backGesture(t, 'startBackGesture', 0);
    await backGesture(t, 'updateBackGestureProgress', 0.6);
    await backGesture(t, 'commitBackGesture');
    expect(s.selectedId, 'c0'); // state changes only once the slide ends
    await t.pumpAndSettle();
    expect(s.selectedId, isNull);
    expect(find.byType(ConversationView), findsNothing);
    expect(find.text('Person 5'), findsOneWidget);
    s.dispose();
  });

  testWidgets('edge swipe (button navigation): past halfway goes back, a short one springs back', (t) async {
    final s = await pumpPhone(t);
    s.select('c0');
    await t.pumpAndSettle();

    var g = await t.startGesture(const Offset(5, 400));
    for (var i = 0; i < 10; i++) {
      await g.moveBy(const Offset(10, 0));
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(chatX(t), greaterThan(50)); // follows the finger
    await g.up();
    await t.pumpAndSettle();
    expect(chatX(t), closeTo(0, 0.6));
    expect(s.selectedId, 'c0');

    g = await t.startGesture(const Offset(5, 400));
    for (var i = 0; i < 25; i++) {
      await g.moveBy(const Offset(10, 0));
      await t.pump(const Duration(milliseconds: 50));
    }
    await g.up();
    await t.pumpAndSettle();
    expect(s.selectedId, isNull);
    expect(find.byType(ConversationView), findsNothing);
    s.dispose();
  });

  testWidgets('swiping right anywhere in the thread goes back too', (t) async {
    final s = await pumpPhone(t);
    s.select('c0');
    await t.pumpAndSettle();
    final g = await t.startGesture(const Offset(150, 500)); // mid-thread, not the edge
    for (var i = 0; i < 25; i++) {
      await g.moveBy(const Offset(10, 0));
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(chatX(t), greaterThan(100));
    await g.up();
    await t.pumpAndSettle();
    expect(s.selectedId, isNull);
    s.dispose();
  });

  testWidgets('a quick flick from the edge goes back', (t) async {
    final s = await pumpPhone(t);
    s.select('c0');
    await t.pumpAndSettle();
    await t.flingFrom(const Offset(5, 400), const Offset(80, 0), 1500);
    await t.pumpAndSettle();
    expect(s.selectedId, isNull);
    s.dispose();
  });

  testWidgets('at the root the gesture is left to the system', (t) async {
    final s = await pumpPhone(t);
    await backGesture(t, 'startBackGesture', 0);
    await backGesture(t, 'updateBackGestureProgress', 0.5);
    expect(t.getTopLeft(find.byType(ChatList)).dx, 0);
    s.dispose();
  });

  testWidgets('the list keeps its scroll position under an open chat', (t) async {
    final s = await pumpPhone(t);
    await t.drag(find.text('Person 3'), const Offset(0, -500));
    await t.pumpAndSettle();
    final y = t.getTopLeft(find.text('Person 12')).dy;
    await t.tap(find.text('Person 12'));
    await t.pumpAndSettle();
    expect(s.selectedId, 'c12');
    await t.tap(find.byKey(const ValueKey('conv-back')));
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.text('Person 12')).dy, y);
    s.dispose();
  });

  testWidgets('each folder pane keeps its own rows while Spam slides off Archived', (t) async {
    db.upsertConversations([
      Conversation({'id': 'a1', 'name': 'Old Archived', 'archived': true, 'lastMessageAt': DateTime.now().toUtc().toIso8601String()}),
      Conversation({'id': 'b1', 'name': 'Blocked Spammer', 'blocked': true, 'lastMessageAt': DateTime.now().toUtc().toIso8601String()}),
    ]);
    final s = await pumpPhone(t);
    s.setFolder(SidebarFolder.spam);
    await t.pumpAndSettle();
    await backGesture(t, 'startBackGesture', 0);
    await backGesture(t, 'updateBackGestureProgress', 0.5);
    // Spam (sliding) shows the blocked chat; Archived beneath shows its own.
    expect(find.text('Blocked Spammer'), findsOneWidget);
    expect(find.text('Old Archived'), findsOneWidget);
    await backGesture(t, 'commitBackGesture');
    await t.pumpAndSettle();
    expect(s.folder, SidebarFolder.archive);
    expect(find.text('Old Archived'), findsOneWidget);
    expect(find.text('Blocked Spammer'), findsNothing);
    s.dispose();
  });

  testWidgets('Archived slides in over the inbox and back out', (t) async {
    final s = await pumpPhone(t);
    s.setShowArchived(true);
    await t.pump();
    await t.pump(const Duration(milliseconds: 150));
    expect(find.text('Messages'), findsOneWidget); // inbox beneath
    expect(find.text('Archived'), findsOneWidget);
    await t.pumpAndSettle();
    expect(find.text('Messages'), findsNothing);
    await backGesture(t, 'startBackGesture', 0);
    await backGesture(t, 'updateBackGestureProgress', 0.7);
    await backGesture(t, 'commitBackGesture');
    await t.pumpAndSettle();
    expect(s.folder, SidebarFolder.inbox);
    expect(find.text('Archived'), findsNothing);
    s.dispose();
  });
}
