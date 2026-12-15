// The chat list: folders (Archived, Spam & Blocked), the row menu, pins and
// renaming a group.
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/chat_list.dart';

import 'support/harness.dart' hide ChatList;

void main() {
  World world() => World(chats: [
        chat('i1', name: 'Inbox One', minutesAgo: 1, preview: 'hello'),
        chat('i2', name: 'Inbox Two', minutesAgo: 2, unread: true),
        chat('g', name: 'Hiking', minutesAgo: 3, group: true),
        chat('a0', name: 'Archived Zero', minutesAgo: 30, archived: true),
        chat('s1', name: 'Spam One', minutesAgo: 40, blocked: true),
      ]);

  Future<(World, App)> pump(WidgetTester t, {Size size = const Size(360, 900)}) async {
    final w = world();
    final app = await pumpClassic(t, w, ChatList(onOpen: w.app.select), size: size);
    await soon(t);
    return (w, app);
  }

  Future<void> menu(WidgetTester t, String row) async {
    await t.tap(find.text(row), buttons: kSecondaryMouseButton);
    await t.pumpAndSettle();
  }

  testWidgets('the inbox lists its chats; tapping one opens it', (t) async {
    final (_, app) = await pump(t);
    expect(find.text('Inbox One'), findsOneWidget);
    expect(find.text('Archived Zero'), findsNothing);
    expect(find.text('Spam One'), findsNothing);
    await t.tap(find.text('Inbox One'));
    await t.pump();
    expect(app.nav.selectedId, 'i1');
  });

  testWidgets('Archived opens, offers Unarchive, and goes back', (t) async {
    final (w, _) = await pump(t);
    await t.tap(find.byKey(const ValueKey('archived-button')));
    await t.pumpAndSettle();
    expect(find.text('Archived'), findsOneWidget);
    expect(find.text('Archived Zero'), findsOneWidget);
    expect(find.text('Inbox One'), findsNothing);

    await menu(t, 'Archived Zero');
    await t.tap(find.text('Unarchive'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('setArchived').single, containsPair('on', false));
    expect(find.text('Archived Zero'), findsNothing);

    await t.tap(find.byIcon(CupertinoIcons.chevron_back));
    await t.pumpAndSettle();
    expect(find.text('Messages'), findsOneWidget);
    expect(find.text('Archived Zero'), findsOneWidget, reason: 'back in the inbox');
    expect(t.takeException(), isNull);
  });

  testWidgets('Archived links to Spam & Blocked, which offers Unblock', (t) async {
    final (w, _) = await pump(t);
    await t.tap(find.byKey(const ValueKey('archived-button')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('spam-entry')));
    await t.pumpAndSettle();
    expect(find.text('Spam & Blocked'), findsOneWidget);
    await menu(t, 'Spam One');
    expect(find.text('Archive'), findsNothing);
    await t.tap(find.text('Unblock'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('setBlocked').single, containsPair('blocked', false));
    expect(find.text('Spam One'), findsNothing);
    await t.tap(find.byIcon(CupertinoIcons.chevron_back));
    await t.pumpAndSettle();
    expect(find.text('Archived'), findsOneWidget, reason: 'back from spam goes to Archived');
  });

  testWidgets('the row menu: archive, hide alerts, mark unread and pin each reach the engine', (t) async {
    final (w, _) = await pump(t);
    await menu(t, 'Inbox One');
    await t.tap(find.text('Archive'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('setArchived').single, {'convId': 'i1', 'on': true});
    expect(find.text('Inbox One'), findsNothing);

    await menu(t, 'Inbox Two');
    await t.tap(find.text('Hide Alerts'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('setMuted').single, {'convId': 'i2', 'on': true});

    await menu(t, 'Inbox Two');
    await t.tap(find.text('Mark as Read'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('setRead').single, {'convId': 'i2', 'on': true});

    await menu(t, 'Hiking');
    await t.tap(find.text('Pin'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('setPinned').single, {'convId': 'g', 'on': true});
    expect(w.pins, ['g']);
  });

  testWidgets('deleting asks first', (t) async {
    final (w, _) = await pump(t);
    await menu(t, 'Inbox One');
    await t.tap(find.text('Delete'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('deleteChat'), isEmpty, reason: 'not before the question is answered');
    await t.tap(find.text('Delete').last);
    await t.pumpAndSettle();
    expect(w.f.callsTo('deleteChat').single, containsPair('convId', 'i1'));
    expect(find.text('Inbox One'), findsNothing);
  });

  testWidgets('searching shows chats and messages that match', (t) async {
    final w = world()..messages['i1'] = [msg('m1', 'i1', text: 'the quick brown fox')];
    await pumpClassic(t, w, ChatList(onOpen: w.app.select), size: const Size(360, 900));
    await soon(t);
    await t.enterText(find.byType(CupertinoSearchTextField), 'quick');
    await t.pump(const Duration(milliseconds: 400));
    await t.pumpAndSettle();
    expect(w.f.callsTo('search').last, containsPair('query', 'quick'));
    expect(find.byKey(const ValueKey('m-m1')), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('m-m1')));
    await t.pump();
    expect(w.app.nav.selectedId, 'i1');
  });
}
