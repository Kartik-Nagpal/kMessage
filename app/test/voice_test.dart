// Recording a voice message: tap to record and stop, hold to record and
// send on release, and the ways out that must never send.
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/conversation_view.dart';
import 'package:kmessage/ui/classic/scope.dart' show ScopeHost;

import 'support/harness.dart' hide ChatList;

void main() {
  World world() => World(chats: [chat('c', name: 'Chat'), chat('sms', name: 'Texts', rcs: false)]);

  Future<World> open(WidgetTester t, {String id = 'c', World? w}) async {
    w ??= world();
    w.app.nav.select(id);
    await pumpClassic(t, w, ConversationView(key: ValueKey(id), convId: id));
    await t.pump();
    return w;
  }

  /// Goes to another chat in the same app.
  Future<void> switchTo(WidgetTester t, World w, String id) async {
    w.app.nav.select(id);
    await t.pumpWidget(ScopeHost(
      app: w.app,
      child: CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(key: ValueKey(id), convId: id))),
    ));
    await t.pump();
  }

  final mic = find.byKey(const ValueKey('mic-button'));
  final bar = find.byKey(const ValueKey('recording-bar'));
  List<String> sentFiles(World w) => [for (final m in w.sent) for (final a in m.attachments) a.name];
  List<String> tray(World w) => w.drafts['c']?.attachments ?? const [];

  testWidgets('the microphone shows in an empty RCS composer only', (t) async {
    final w = await open(t);
    expect(mic, findsOneWidget);
    expect(find.byKey(const ValueKey('send-button')), findsNothing);
    await t.enterText(find.byType(CupertinoTextField), 'hi');
    await t.pump();
    expect(mic, findsNothing);
    expect(find.byKey(const ValueKey('send-button')), findsOneWidget);
    await t.pump(const Duration(seconds: 5));

    await switchTo(t, w, 'sms');
    expect(mic, findsNothing, reason: 'a clip in an SMS chat would go as an MMS');
  });

  testWidgets('tap: records until Stop, then the clip waits in the tray for Send', (t) async {
    final w = await open(t);
    await t.tap(mic);
    await t.pump();
    await t.pump();
    expect(w.recorder.log, ['start']);
    expect(bar, findsOneWidget);
    expect(find.byType(CupertinoTextField), findsNothing);
    await t.pump(const Duration(seconds: 3));
    expect(find.text('0:03'), findsOneWidget);

    await t.tap(mic); // now Stop
    await soon(t);
    expect(w.recorder.log, ['start', 'stop']);
    expect(bar, findsNothing);
    expect(tray(w).single, endsWith('Voice message.m4a'));
    expect(find.byKey(const ValueKey('attachment-play')), findsOneWidget);
    expect(w.sent, isEmpty, reason: 'nothing is sent until Send');

    await t.tap(find.byKey(const ValueKey('send-button')));
    await soon(t);
    expect(sentFiles(w), ['Voice message.m4a']);
  });

  testWidgets('tap, then Cancel: nothing is kept', (t) async {
    final w = await open(t);
    await t.tap(mic);
    await t.pump(const Duration(seconds: 1));
    await t.tap(find.byKey(const ValueKey('record-cancel')));
    await soon(t);
    expect(w.recorder.log, ['start', 'cancel']);
    expect(tray(w), isEmpty);
    expect(w.sent, isEmpty);
    expect(mic, findsOneWidget);
  });

  testWidgets('hold: records while held and sends on release', (t) async {
    final w = await open(t);
    final g = await t.startGesture(t.getCenter(mic));
    await t.pump();
    await t.pump();
    expect(w.recorder.log, ['start'], reason: 'recording starts with the press');
    await t.pump(const Duration(seconds: 2));
    expect(find.text('Release to send · slide away to cancel'), findsOneWidget);
    await g.up();
    await soon(t);
    await soon(t);
    expect(w.recorder.log, ['start', 'stop']);
    expect(sentFiles(w), ['Voice message.m4a']);
    expect(tray(w), isEmpty);
    expect(bar, findsNothing);
  });

  testWidgets('hold, slide away, release: cancelled; sliding back re-arms', (t) async {
    final w = await open(t);
    final start = t.getCenter(mic);
    final g = await t.startGesture(start);
    await t.pump(const Duration(seconds: 1));
    await g.moveTo(start + const Offset(-120, 0));
    await t.pump();
    expect(find.text('Release to cancel'), findsOneWidget);
    await g.moveTo(start + const Offset(-10, 0));
    await t.pump();
    expect(find.text('Release to send · slide away to cancel'), findsOneWidget);
    await g.moveTo(start + const Offset(0, -150));
    await t.pump();
    await g.up();
    await soon(t);
    expect(w.recorder.log, ['start', 'cancel']);
    expect(w.sent, isEmpty);
    expect(tray(w), isEmpty);
  });

  testWidgets('hold, then the system takes the gesture: cancelled, never sent', (t) async {
    final w = await open(t);
    final g = await t.startGesture(t.getCenter(mic));
    await t.pump(const Duration(seconds: 1));
    await g.cancel();
    await soon(t);
    expect(w.recorder.log, ['start', 'cancel']);
    expect(w.sent, isEmpty);
    expect(tray(w), isEmpty);
    expect(bar, findsNothing);
  });

  testWidgets('slid away before the hold, released after it without moving: cancelled', (t) async {
    final w = await open(t);
    final start = t.getCenter(mic);
    final g = await t.startGesture(start);
    await t.pump(const Duration(milliseconds: 200));
    await g.moveTo(start + const Offset(-120, 0));
    await t.pump(const Duration(seconds: 1));
    expect(find.text('Release to cancel'), findsOneWidget);
    await g.up();
    await soon(t);
    expect(w.recorder.log, ['start', 'cancel']);
    expect(w.sent, isEmpty);
    expect(tray(w), isEmpty);
  });

  testWidgets('a tap recording survives a cancelled Stop press', (t) async {
    final w = await open(t);
    await t.tap(mic);
    await t.pump(const Duration(seconds: 1));
    final g = await t.startGesture(t.getCenter(mic));
    await t.pump(const Duration(seconds: 1));
    await g.cancel();
    await soon(t);
    expect(w.recorder.log, ['start']);
    expect(w.sent, isEmpty);
    expect(bar, findsOneWidget);
    await t.tap(find.byKey(const ValueKey('record-cancel')));
    await soon(t);
  });

  testWidgets('a quick press never sends: it becomes a tap recording', (t) async {
    final w = await open(t);
    final g = await t.startGesture(t.getCenter(mic));
    await t.pump(const Duration(milliseconds: 300));
    await g.up();
    await t.pump(const Duration(seconds: 2));
    expect(w.recorder.log, ['start']);
    expect(w.sent, isEmpty);
    expect(bar, findsOneWidget);
    await t.tap(find.byKey(const ValueKey('record-cancel')));
    await soon(t);
  });

  testWidgets('recording stops at the longest length and waits in the tray, even while held', (t) async {
    final w = await open(t);
    final g = await t.startGesture(t.getCenter(mic));
    await t.pump();
    await t.pump(App.maxVoiceMessage + const Duration(seconds: 1));
    await soon(t);
    expect(w.recorder.log, ['start', 'stop']);
    expect(tray(w), hasLength(1));
    await g.up();
    await soon(t);
    expect(w.sent, isEmpty);
  });

  testWidgets('no microphone, or an empty recording: a message, and nothing attached', (t) async {
    final w = await open(t);
    w.recorder.unavailableBecause = 'Recording needs pulseaudio-utils and ffmpeg';
    await t.tap(mic);
    await soon(t);
    expect(w.app.connection.lastError, contains('pulseaudio-utils'));
    expect(w.recorder.log, isEmpty);
    expect(bar, findsNothing);

    w.recorder.unavailableBecause = null;
    w.recorder.result = false;
    await t.tap(mic);
    await t.pump(const Duration(seconds: 1));
    await t.tap(mic);
    await soon(t);
    expect(w.app.connection.lastError, 'Nothing was recorded.');
    expect(tray(w), isEmpty);
    expect(w.sent, isEmpty);
  });

  testWidgets('leaving the chat mid-recording drops it', (t) async {
    final w = await open(t);
    await t.tap(mic);
    await t.pump(const Duration(seconds: 1));
    await switchTo(t, w, 'sms');
    await soon(t);
    expect(w.recorder.log, ['start', 'cancel']);
    expect(tray(w), isEmpty);
    expect(w.sent, isEmpty);
  });
}
