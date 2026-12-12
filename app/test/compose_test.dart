// New message: picking people, a group name for two or more, and sending.
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/compose_view.dart';

import 'support/harness.dart' hide ChatList;

void main() {
  World world() => World(chats: [chat('5550009', name: 'Bob Existing')])
    ..contacts.addAll([
      Contact(name: 'Alice Smith', number: '+1 555-111-0001'),
      Contact(name: 'Carol Jones', number: '+1 555-222-0002'),
    ]);

  for (final scale in [1.0, 1.4]) {
    testWidgets('pick a contact, type a number, name the group, send (text ${scale}x)', (t) async {
      final w = world();
      w.app.nav.setComposing(true);
      await pumpClassic(t, w, const ComposeView(), size: const Size(900, 700), textScale: scale);
      await soon(t);

      await t.enterText(find.byKey(const ValueKey('compose-to')), 'ali');
      await t.pump(const Duration(milliseconds: 300));
      await t.pump();
      await t.tap(find.text('Alice Smith'));
      await t.pump();
      await t.enterText(find.byKey(const ValueKey('compose-to')), '555 333 0003');
      await t.pump(const Duration(milliseconds: 300));
      await t.pump();
      expect(find.text('Send to 555 333 0003'), findsOneWidget);
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pump();
      expect(find.byKey(const ValueKey('compose-group')), findsOneWidget, reason: 'two recipients: a group name');

      await t.enterText(find.byKey(const ValueKey('compose-message')), 'hello');
      await t.pump();
      await t.tap(find.byKey(const ValueKey('compose-send')));
      for (var i = 0; i < 5; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      expect(w.f.callsTo('startChat').single['numbers'], ['+1 555-111-0001', '555 333 0003']);
      expect(w.app.nav.selectedId, startsWith('new'));
      expect(w.app.nav.composing, isFalse);
      expect(w.sent.map((m) => m.text), ['hello']);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('one person you already have a chat with opens that chat', (t) async {
    final w = world();
    w.app.nav.setComposing(true);
    await pumpClassic(t, w, const ComposeView(), size: const Size(900, 700));
    await soon(t);
    await t.enterText(find.byKey(const ValueKey('compose-to')), '+15555550009');
    await t.pump(const Duration(milliseconds: 300));
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pump();
    await t.enterText(find.byKey(const ValueKey('compose-message')), 'hi again');
    await t.pump();
    await t.tap(find.byKey(const ValueKey('compose-send')));
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(w.app.nav.selectedId, '5550009');
    expect(w.chats.length, 1, reason: 'no second chat was made');
  });
}
