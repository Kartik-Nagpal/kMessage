// Forwarding a message and sharing into kMessage: the chat picker, and what
// lands in the picked chat. Nothing is sent until the user presses Send.
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/conversation_view.dart';
import 'package:kmessage/ui/classic/scope.dart' show ScopeHost;
import 'package:kmessage/ui/classic/share_picker.dart';

import 'support/harness.dart' hide ChatList;

void main() {
  World world() => World(chats: [
        chat('c', name: 'Alex Example', minutesAgo: 1),
        chat('d', name: 'Dana Other', minutesAgo: 2),
        chat('arch', name: 'Old Thread', minutesAgo: 90, archived: true),
      ], messages: {
        'c': [msg('m1', 'c', text: 'the address is 1 Main St')],
      });

  testWidgets('the picker lists inbox chats, and finds an archived one by searching', (t) async {
    final w = world();
    w.app.nav.setPendingShare(const ShareDraft(text: 'hello', title: 'Forward to…'));
    await pumpClassic(t, w, const SharePicker());
    await soon(t);
    expect(find.text('Forward to…'), findsOneWidget);
    expect(find.byKey(const ValueKey('share-to-d')), findsOneWidget);
    expect(find.text('Old Thread'), findsNothing);
    await t.enterText(find.byKey(const ValueKey('share-search')), 'old');
    await t.pump(const Duration(milliseconds: 400));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('share-to-arch')), findsOneWidget);
  });

  testWidgets('Forward… in a message\'s menu opens the picker; the text lands in the picked chat, unsent', (t) async {
    final w = world();
    w.app.nav.select('c');
    await pumpClassic(t, w, const ConversationView(convId: 'c'));
    await t.pump();
    await t.tap(find.text('the address is 1 Main St'), buttons: kSecondaryMouseButton);
    await t.pumpAndSettle();
    await t.tap(find.text('Forward…'));
    await t.pumpAndSettle();
    expect(w.app.nav.pendingShare?.forwardMessageId, 'm1');

    await w.app.shareTo('d');
    await soon(t);
    expect(w.f.callsTo('forward').single, containsPair('toConvId', 'd'));
    expect(w.app.nav.selectedId, 'd');
    expect(w.drafts['d']?.text, 'the address is 1 Main St');
    expect(w.sent, isEmpty, reason: 'nothing is sent until Send');
    expect(w.app.nav.pendingShare, isNull);
  });

  testWidgets('sharing text into a chat that has a draft adds to it', (t) async {
    final w = world();
    w.drafts['d'] = Draft(convId: 'd', text: 'already typed');
    w.app.nav.setPendingShare(const ShareDraft(text: 'shared words'));
    await pumpClassic(t, w, const SharePicker());
    await soon(t);
    await t.tap(find.byKey(const ValueKey('share-to-d')));
    await t.pumpAndSettle();
    expect(w.app.nav.selectedId, 'd');
    expect(w.f.callsTo('setDraft').last['text'], 'already typed\nshared words');
    expect(w.sent, isEmpty);
  });

  testWidgets('shared text shows once in the chat\'s message box, after what was typed there', (t) async {
    for (final had in ['', 'already typed']) {
      final w = world();
      if (had.isNotEmpty) w.drafts['d'] = Draft(convId: 'd', text: had);
      w.app.start();
      addTearDown(w.app.dispose);
      w.app.nav.setPendingShare(const ShareDraft(text: 'shared words'));
      await w.app.shareTo('d');
      await t.pumpWidget(ScopeHost(
        app: w.app,
        child: const CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(convId: 'd'))),
      ));
      await soon(t);
      final box = t.widget<CupertinoTextField>(find.byType(CupertinoTextField));
      expect(box.controller!.text, had.isEmpty ? 'shared words' : 'already typed\nshared words');
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 2));
    }
  });
}
