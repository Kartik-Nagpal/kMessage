// The phone layout's pages: how they slide, and every way of going back.
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/app.dart';
import 'package:kmessage/ui/classic/chat_list.dart';
import 'package:kmessage/ui/classic/conversation_view.dart';

import 'support/harness.dart' hide ChatList;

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
  const width = 390.0;

  Future<App> pumpPhone(WidgetTester t, {List<Chat> more = const []}) async {
    final w = World(chats: [for (var i = 0; i < 30; i++) chat('c$i', name: 'Person $i', minutesAgo: i), ...more]);
    final app = await pumpClassic(t, w, const PhoneView(), size: const Size(width, 844));
    await t.pumpAndSettle();
    return app;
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
  });

  testWidgets('a quick flick from the edge goes back', (t) async {
    final s = await pumpPhone(t);
    s.select('c0');
    await t.pumpAndSettle();
    await t.flingFrom(const Offset(5, 400), const Offset(80, 0), 1500);
    await t.pumpAndSettle();
    expect(s.selectedId, isNull);
  });

  testWidgets('at the root the gesture is left to the system', (t) async {
    await pumpPhone(t);
    await backGesture(t, 'startBackGesture', 0);
    await backGesture(t, 'updateBackGestureProgress', 0.5);
    expect(t.getTopLeft(find.byType(ChatList)).dx, 0);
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
  });

  testWidgets('each folder pane keeps its own rows while Spam slides off Archived', (t) async {
    final s = await pumpPhone(t, more: [
      chat('a1', name: 'Old Archived', archived: true),
      chat('b1', name: 'Blocked Spammer', blocked: true),
    ]);
    s.setFolder(Folder.archive);
    s.setFolder(Folder.spam);
    await t.pumpAndSettle();
    await backGesture(t, 'startBackGesture', 0);
    await backGesture(t, 'updateBackGestureProgress', 0.5);
    // Spam (sliding) shows the blocked chat; Archived beneath shows its own.
    expect(find.text('Blocked Spammer'), findsOneWidget);
    expect(find.text('Old Archived'), findsOneWidget);
    await backGesture(t, 'commitBackGesture');
    await t.pumpAndSettle();
    expect(s.folder, Folder.archive);
    expect(find.text('Old Archived'), findsOneWidget);
    expect(find.text('Blocked Spammer'), findsNothing);
  });

  testWidgets('Archived slides in over the inbox and back out', (t) async {
    final s = await pumpPhone(t);
    s.setFolder(Folder.archive);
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
    expect(s.folder, Folder.inbox);
    expect(find.text('Archived'), findsNothing);
  });
}
