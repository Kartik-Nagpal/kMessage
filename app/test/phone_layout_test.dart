// The phone layout as a whole: list, chat, compose and folders, and the
// back button and system back between them.
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/app.dart';
import 'package:kmessage/ui/classic/compose_view.dart';
import 'package:kmessage/ui/classic/conversation_view.dart';

import 'support/harness.dart' hide ChatList;

void main() {
  Future<App> pumpPhone(WidgetTester t, {double scale = 1}) async {
    final w = World(chats: [chat('c1', name: 'Alex Example')]);
    return pumpClassic(t, w, const PhoneView(), size: const Size(390, 844), textScale: scale);
  }

  testWidgets('list → chat → back button / system back → list', (t) async {
    final s = await pumpPhone(t);
    expect(find.byType(ConversationView), findsNothing);
    await t.tap(find.text('Alex Example'));
    await t.pumpAndSettle(); // the chat slides in
    expect(find.byType(ConversationView), findsOneWidget);
    expect(s.nav.atRoot, isFalse);

    await t.tap(find.byKey(const ValueKey('conv-back')));
    await t.pumpAndSettle(); // the chat slides out
    expect(find.byType(ConversationView), findsNothing);
    expect(find.text('Alex Example'), findsOneWidget);

    s.select('c1');
    await t.pump();
    await t.pumpAndSettle();
    await t.binding.handlePopRoute(); // Android back (3-button / non-predictive)
    await t.pumpAndSettle();
    expect(find.byType(ConversationView), findsNothing);
    expect(s.nav.atRoot, isTrue);
    expect(t.takeException(), isNull);
  });

  testWidgets('back steps out of compose and folders', (t) async {
    final s = await pumpPhone(t);
    s.setComposing(true);
    await t.pump();
    expect(find.byType(ComposeView), findsOneWidget);
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.byType(ComposeView), findsNothing);

    s.setFolder(Folder.archive);
    s.setFolder(Folder.spam);
    await t.pump();
    await t.binding.handlePopRoute();
    expect(s.folder, Folder.archive);
    await t.binding.handlePopRoute();
    expect(s.folder, Folder.inbox);
    expect(s.nav.atRoot, isTrue);
  });

  testWidgets('chat fits a phone at 140% text', (t) async {
    final s = await pumpPhone(t, scale: 1.4);
    s.select('c1');
    await t.pump();
    await t.pump();
    expect(find.byType(ConversationView), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('the engine is told which chat is on screen as the panes change', (t) async {
    final w = World(chats: [chat('c1', name: 'Alex Example')]);
    await pumpClassic(t, w, const PhoneView(), size: const Size(390, 844));
    await t.tap(find.text('Alex Example'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('setPresence').last, {'foreground': true, 'visibleConvId': 'c1'});
    await t.tap(find.byKey(const ValueKey('conv-back')));
    await t.pumpAndSettle();
    expect(w.f.callsTo('setPresence').last, {'foreground': true, 'visibleConvId': ''});
  });
}
