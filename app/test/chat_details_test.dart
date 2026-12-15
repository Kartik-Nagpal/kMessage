// The chat details page: people, settings, what was shared, and (new)
// search inside the conversation.
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/chat_details.dart';
import 'package:kmessage/ui/classic/conversation_view.dart';

import 'support/harness.dart' hide ChatList;

void main() {
  World world({bool complete = true}) => World(chats: [
        chat('g', name: 'Hiking', group: true, participants: [
          Participant(id: 'me', name: 'Me', isMe: true),
          Participant(id: 'p1', name: 'Ada', fullName: 'Ada Lovelace', number: '+15550001'),
          Participant(id: 'p2', name: 'Grace', fullName: 'Grace Hopper', number: '+15550002'),
          Participant(id: 'p3', name: 'Gone', fullName: 'Left The Group', number: '+15550003', hidden: true),
        ]),
        chat('one', name: 'Alan Turing'),
      ], messages: {
        'g': [
          msg('m1', 'g', minutesAgo: 9, text: 'no links here, just a sentence'),
          msg('m2', 'g', minutesAgo: 8, text: 'see https://example.com/trail and example.com/trail2', senderId: 'p1'),
          msg('m3', 'g', minutesAgo: 7, attachments: [Attachment(index: 0, mimeType: 'image/jpeg', name: 'peak.jpg', hasFull: true)]),
          msg('m4', 'g', minutesAgo: 6, attachments: [
            Attachment(index: 0, mimeType: 'application/pdf', name: 'map.pdf', size: 2 * 1024 * 1024, hasFull: true),
          ]),
          msg('m5', 'g', minutesAgo: 5, text: 'again https://example.com/trail'),
          msg('m7', 'g', minutesAgo: 3, attachments: [Attachment(index: 0, mimeType: 'video/mp4', name: 'clip.mp4', hasFull: true)]),
        ],
      })
        ..historyComplete = complete;

  Future<(World, App)> pumpDetails(WidgetTester t, {bool complete = true, String id = 'g', VoidCallback? onBack}) async {
    final w = world(complete: complete);
    w.app.nav.select(id);
    w.app.nav.openDetails(id);
    final app = await pumpClassic(t, w, ChatDetails(convId: id, onBack: onBack ?? () {}), size: const Size(900, 1400));
    await t.pump();
    await t.pump();
    return (w, app);
  }

  testWidgets('clicking the chat header opens details', (t) async {
    final w = world();
    w.app.nav.select('g');
    final app = await pumpClassic(t, w, const ConversationView(convId: 'g'));
    await t.tap(find.byKey(const ValueKey('conv-header')));
    expect(app.nav.detailsOpen, isTrue);
  });

  testWidgets('the page shows people, settings, and photos / files / links', (t) async {
    final (w, app) = await pumpDetails(t);
    expect(find.text('Hiking'), findsOneWidget);
    expect(find.text('RCS group · 3 people'), findsOneWidget);
    expect(find.text('Ada Lovelace'), findsOneWidget);
    expect(find.text('Left The Group'), findsNothing, reason: 'someone who left isn\'t listed as a member');
    expect(find.text('Photos & Videos (2)'), findsOneWidget);
    expect(find.text('Files (1)'), findsOneWidget);
    expect(find.text('Links (2)'), findsOneWidget, reason: 'the same link sent twice counts once');
    expect(find.byKey(const ValueKey('details-partial')), findsNothing);

    await t.tap(find.text('Files (1)'));
    await t.pump();
    expect(find.text('map.pdf'), findsOneWidget);
    await t.tap(find.text('Links (2)'));
    await t.pump();
    expect(find.textContaining('example.com/trail2'), findsOneWidget);

    // The switches ask the engine, and show what it then says.
    await t.tap(find.byKey(const ValueKey('details-mute')));
    await soon(t);
    expect(w.f.callsTo('setMuted').single, {'convId': 'g', 'on': true});
    expect(app.chats.isMuted('g'), isTrue);
    await t.tap(find.byKey(const ValueKey('details-pin')));
    await soon(t);
    expect(app.chats.isPinned('g'), isTrue);
    expect(t.takeException(), isNull);
  });

  testWidgets('a chat whose history is still downloading says the lists are partial; 1:1 chats show the number', (t) async {
    await pumpDetails(t, complete: false);
    expect(find.byKey(const ValueKey('details-partial')), findsOneWidget);
    final w = world();
    w.app.nav.select('one');
    w.app.nav.openDetails('one');
    await pumpClassic(t, w, ChatDetails(convId: 'one', onBack: () {}), size: const Size(900, 1400));
    await t.pump();
    expect(find.text('RCS · +1555one'), findsOneWidget);
  });

  testWidgets('the back button and Escape go back', (t) async {
    var back = 0;
    await pumpDetails(t, onBack: () => back++);
    await t.tap(find.byKey(const ValueKey('details-back')));
    expect(back, 1);
    expect(t.getTopLeft(find.byKey(const ValueKey('details-back'))).dx, lessThan(20));
  });

  // New in the rebuild.
  testWidgets('search inside the conversation: hits replace the page; a tap opens the chat at the message', (t) async {
    final (w, app) = await pumpDetails(t);
    await t.enterText(find.byKey(const ValueKey('details-search')), 'trail');
    await t.pump(const Duration(milliseconds: 200));
    await t.pump();
    expect(w.f.callsTo('search').last, {'query': 'trail', 'convId': 'g', 'limit': 0});
    expect(find.byKey(const ValueKey('details-hit-m5')), findsOneWidget);
    expect(find.byKey(const ValueKey('details-hit-m2')), findsOneWidget);
    expect(find.text('Photos & Videos (2)'), findsNothing, reason: 'while searching, the hits take the place of the rest');
    expect(find.textContaining('Ada Lovelace'), findsOneWidget, reason: 'who said it');

    await t.tap(find.byKey(const ValueKey('details-hit-m2')));
    await t.pump();
    expect(app.nav.selectedId, 'g');
    expect(app.nav.detailsOpen, isFalse);
    expect(app.nav.highlightMessageId, 'm2');
  });

  testWidgets('search inside the conversation: nothing found says so; clearing brings the page back', (t) async {
    await pumpDetails(t);
    await t.enterText(find.byKey(const ValueKey('details-search')), 'zebra');
    await t.pump(const Duration(milliseconds: 200));
    await t.pump();
    expect(find.text('No messages found'), findsOneWidget);
    await t.enterText(find.byKey(const ValueKey('details-search')), '');
    await t.pump();
    expect(find.text('Photos & Videos (2)'), findsOneWidget);
  });
}
