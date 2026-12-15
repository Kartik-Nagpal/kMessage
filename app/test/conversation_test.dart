// One chat on screen: bubbles and their status, sending, what happens when
// a message isn't delivered, scheduled messages, attachments and drafts.
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/conversation_view.dart';

import 'support/harness.dart' hide ChatList;

void main() {
  World world() => World(chats: [
        chat('c', name: 'Alex Example'),
        chat('sms', name: 'Short Code', rcs: false),
        chat('ro', name: 'Left Group', readOnly: true),
      ], messages: {
        'c': [
          msg('m1', 'c', minutesAgo: 5, text: 'Are we still on?'),
          msg('m2', 'c', minutesAgo: 4, text: 'Yes! 7 at the usual place', fromMe: true, status: MessageStatus.delivered),
        ],
      });

  Future<(World, App)> open(WidgetTester t, {String id = 'c', World? w}) async {
    w ??= world();
    w.app.nav.select(id);
    final app = await pumpClassic(t, w, ConversationView(convId: id));
    await t.pump();
    return (w, app);
  }

  Future<void> rightClick(WidgetTester t, Finder f) async {
    final g = await t.startGesture(t.getCenter(f), kind: PointerDeviceKind.mouse, buttons: kSecondaryButton);
    await g.up();
    await t.pumpAndSettle();
  }

  testWidgets('messages show newest at the bottom, with the status of my last one', (t) async {
    await open(t);
    expect(find.text('Are we still on?'), findsOneWidget);
    expect(find.text('Delivered'), findsOneWidget);
    expect(t.getTopLeft(find.text('Are we still on?')).dy, lessThan(t.getTopLeft(find.text('Yes! 7 at the usual place')).dy));
  });

  testWidgets('sending: the text goes to the engine, and its bubble says Sending… until the phone has it', (t) async {
    final (w, _) = await open(t);
    await t.enterText(find.byType(CupertinoTextField), 'on my way');
    await t.pump();
    await t.tap(find.byKey(const ValueKey('send-button')));
    await t.pump();
    await t.pump();
    expect(w.f.calls.map((c) => c.method).where((m) => m == 'setDraft' || m == 'sendDraft').toList(), ['setDraft', 'sendDraft']);
    expect(w.f.callsTo('setDraft').last['text'], 'on my way');
    expect(find.text('on my way'), findsOneWidget);
    expect(find.text('Sending…'), findsOneWidget);
    expect(find.widgetWithText(CupertinoTextField, 'on my way'), findsNothing, reason: 'the box is cleared');

    // The phone's copy arrives: same bubble, now Sent.
    final tmp = w.pending['c']!.single;
    w.pending['c']!.clear();
    w.receive(Message(id: 'real', convId: 'c', key: tmp.key, fromMe: true, text: 'on my way', at: DateTime.now(), status: MessageStatus.sent));
    await t.pump();
    expect(find.text('on my way'), findsOneWidget);
    expect(find.text('Sent'), findsOneWidget);
    expect(find.text('Sending…'), findsNothing);
  });

  testWidgets('a message waiting for the connection reads Sending… too', (t) async {
    final w = world();
    w.pending['c'] = [Message(id: 'q1', convId: 'c', key: 'q1', fromMe: true, local: true, text: 'sent offline', at: DateTime.now(), status: MessageStatus.queued)];
    await open(t, w: w);
    expect(find.text('sent offline'), findsOneWidget);
    expect(find.text('Sending…'), findsOneWidget);
  });

  testWidgets('"Not Delivered" says why and offers Try Again and Delete', (t) async {
    final w = world();
    w.pending['c'] = [
      Message(id: 'f1', convId: 'c', key: 'f1', fromMe: true, local: true, text: 'did this go?', at: DateTime.now(), status: MessageStatus.failed,
          error: 'The phone didn’t answer in time. Check that it’s online and try again.'),
    ];
    await open(t, w: w);
    expect(find.text('Not Delivered · Try Again'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('failed-f1')));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('failed-reason')), findsOneWidget);
    expect(find.textContaining('didn’t answer in time'), findsOneWidget);
    await t.tap(find.text('Try Again'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('retrySend').single, {'messageId': 'f1'});
    expect(find.text('Not Delivered · Try Again'), findsNothing);
    expect(find.text('Sending…'), findsOneWidget);

    // Delete drops it for good.
    w.pending['c'] = [Message(id: 'f2', convId: 'c', key: 'f2', fromMe: true, local: true, text: 'never mind', at: DateTime.now(), status: MessageStatus.failed)];
    w.f.markDirty(['thread:c']);
    await t.pump();
    await t.tap(find.byKey(const ValueKey('failed-f2')));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('failed-reason')), findsNothing, reason: 'no reason known: none shown');
    await t.tap(find.text('Delete'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('discardSend').single, {'messageId': 'f2'});
    expect(find.text('never mind'), findsNothing);
  });

  testWidgets('attachments wait in a tray, can be removed, and go with Send', (t) async {
    final (w, app) = await open(t);
    await app.composers.of('c').addFiles(['/pics/a.jpg', '/docs/b.pdf']);
    await t.pump();
    expect(find.byKey(const ValueKey('attachment-tray')), findsOneWidget);
    expect(find.byKey(const ValueKey('attachment-/docs/b.pdf')), findsOneWidget);
    expect(find.byKey(const ValueKey('mic-button')), findsNothing, reason: 'something to send: the button sends');
    await t.tap(find.descendant(of: find.byKey(const ValueKey('attachment-/pics/a.jpg')), matching: find.byKey(const ValueKey('attachment-remove'))));
    await t.pump();
    await t.pump();
    expect(w.f.callsTo('removeDraftFiles').single, {'convId': 'c', 'paths': ['/pics/a.jpg']});
    expect(find.byKey(const ValueKey('attachment-/pics/a.jpg')), findsNothing);
    await t.tap(find.byKey(const ValueKey('send-button')));
    await t.pump();
    await t.pump();
    expect(w.sent.single.attachments.single.name, 'b.pdf');
    expect(find.byKey(const ValueKey('attachment-tray')), findsNothing);
  });

  // New in the rebuild: Send Later takes the attachments in the tray too.
  testWidgets('Send Later schedules the text and the attachments; the scheduled bubbles offer Send Now, Edit and Delete', (t) async {
    final (w, app) = await open(t);
    await app.composers.of('c').addFiles(['/pics/cake.jpg']);
    await t.enterText(find.byType(CupertinoTextField), 'happy birthday!');
    await t.pump();
    await rightClick(t, find.byKey(const ValueKey('send-button')));
    await t.tap(find.text('Send Later…'));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('send-later-picker')), findsOneWidget);
    await t.tap(find.text('Schedule'));
    await t.pumpAndSettle();
    final call = w.f.callsTo('sendDraft').single;
    expect(call['sendAt'], isNotNull);
    expect(DateTime.parse(call['sendAt'] as String).isAfter(DateTime.now()), isTrue);
    expect(w.scheduled['c']!.map((m) => m.text.isNotEmpty ? m.text : m.attachments.single.name), ['cake.jpg', 'happy birthday!']);
    expect(find.textContaining('Sends '), findsNWidgets(2));
    expect(find.text('Sending…'), findsNothing);
    expect(find.byKey(const ValueKey('attachment-tray')), findsNothing);

    final text = w.scheduled['c']!.last;
    expect(find.byKey(ValueKey('scheduled-${text.id}')), findsOneWidget);
    await t.tap(find.text('happy birthday!'));
    await t.pumpAndSettle();
    await t.tap(find.text('Edit'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('editScheduled').single, {'messageId': text.id});
    // Back in the message box.
    expect(find.widgetWithText(CupertinoTextField, 'happy birthday!'), findsOneWidget);

    final file = w.scheduled['c']!.single;
    await t.tap(find.text('📎 cake.jpg'));
    await t.pumpAndSettle();
    await t.tap(find.text('Send Now'));
    await t.pumpAndSettle();
    expect(w.f.callsTo('sendNow').single, {'messageId': file.id});
  });

  testWidgets('typing shows a bubble; the composer says what kind of chat this is', (t) async {
    final (w, _) = await open(t);
    expect(find.text('RCS Message'), findsOneWidget);
    w.set('c', typing: true);
    await soon(t);
    final before = t.getTopLeft(find.text('Yes! 7 at the usual place')).dy;
    w.set('c', typing: false);
    await soon(t);
    expect(t.getTopLeft(find.text('Yes! 7 at the usual place')).dy, greaterThan(before), reason: 'the typing bubble took room below');
  });

  testWidgets('an SMS chat has no microphone; a chat I left can\'t be written in', (t) async {
    await open(t, id: 'sms');
    expect(find.byKey(const ValueKey('mic-button')), findsNothing);
    expect(find.text('Text Message'), findsOneWidget);
    final w = world();
    w.app.nav.select('ro');
    await pumpClassic(t, w, const ConversationView(convId: 'ro'));
    await t.pump();
    expect(t.widget<CupertinoTextField>(find.byType(CupertinoTextField)).enabled, isFalse);
  });

  testWidgets('a draft comes back when the chat is opened again, and typing saves it', (t) async {
    final w = world();
    w.drafts['c'] = Draft(convId: 'c', text: 'half a thought');
    await open(t, w: w);
    expect(find.widgetWithText(CupertinoTextField, 'half a thought'), findsOneWidget);
    await t.enterText(find.byType(CupertinoTextField), 'half a thought, finished');
    await t.pump(const Duration(seconds: 1));
    expect(w.f.callsTo('setDraft').last['text'], 'half a thought, finished');
  });

  testWidgets('scrolling to the top asks for older messages', (t) async {
    final w = World(chats: [chat('c')], messages: {
      'c': [for (var i = 0; i < 250; i++) msg('m$i', 'c', minutesAgo: i, text: 'message number $i')],
    });
    await open(t, w: w);
    expect(find.text('message number 0'), findsOneWidget);
    for (var i = 0; i < 12; i++) {
      await t.drag(find.byType(ConversationView), const Offset(0, 600));
      await t.pump(const Duration(milliseconds: 300));
    }
    await t.pumpAndSettle();
    final pages = w.f.callsTo('threadWindow').where((p) => (p['before'] as String).isNotEmpty).length;
    expect(pages, greaterThan(0));
    expect(w.app.threads.of('c').messages.length, greaterThan(100));
  });
}
