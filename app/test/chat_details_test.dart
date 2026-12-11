import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/pane_stack.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/chat_details.dart';
import 'package:kmessage/ui/conversation_view.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final ctrl = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final calls = <String>[];
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add(method);
    return method == 'fetchMessages' ? {'messages': []} : null;
  }
}

Message msg(String id, int day, {String text = '', List<Map<String, dynamic>> media = const [], String status = 'received'}) =>
    Message({
      'id': id,
      'conversationId': 'g',
      'status': status,
      'fromMe': false,
      'senderId': 'p1',
      'senderName': 'Sam',
      'text': text,
      // Midday UTC: the same calendar date in the Americas and Europe.
      'timestamp': DateTime.utc(2026, 3, day, 18).toIso8601String(),
      if (media.isNotEmpty) 'media': media,
    });

void main() {
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_details');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({
        'id': 'g',
        'name': 'Hiking',
        'isGroup': true,
        'isRcs': true,
        'participants': [
          {'id': 'me', 'isMe': true, 'name': 'Me'},
          {'id': 'p1', 'name': 'Sam', 'fullName': 'Sam Lee', 'number': '+15550001'},
          {'id': 'p2', 'name': 'Ana', 'fullName': 'Ana Diaz', 'number': '+15550002'},
        ],
      }),
    ]);
    db.upsertMessages([
      msg('m1', 1, text: 'no links here. just a sentence'),
      msg('m2', 2, text: 'see https://example.com/trail and example.com/trail2'),
      msg('m3', 3, media: [
        {'id': 'P1', 'key': 'a2V5', 'mimeType': 'image/jpeg', 'name': 'peak.jpg'}
      ]),
      msg('m4', 4, media: [
        {'id': 'F1', 'key': 'a2V5', 'mimeType': 'application/pdf', 'name': 'map.pdf', 'size': 2 * 1024 * 1024}
      ]),
      msg('m5', 5, text: 'again https://example.com/trail'),
      msg('m6', 6, text: 'gone.example.org', status: 'deleted'),
      msg('m7', 7, media: [
        {'id': 'V1', 'key': 'a2V5', 'mimeType': 'video/mp4', 'name': 'clip.mp4'}
      ]),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState make() => AppState(FakeCore(), db, hasSession: true, dataDir: dir.path)
    ..grabFrame = ((_, _) async => false)
    ..dismissNotification = (id) async {};

  test('the cache lists a chat\'s attachments and possible links, newest first, without deleted ones', () {
    expect([for (final m in db.mediaMessages('g')) m.id], ['m7', 'm4', 'm3']);
    expect([for (final m in db.maybeLinkMessages('g')) m.id], ['m5', 'm2']);
    expect(db.mediaMessages('other'), isEmpty);
  });

  test('details open over the selected chat and close one step at a time', () async {
    final s = make();
    s.openDetails('g'); // no chat open: nothing to show details for
    expect(s.detailsOpen, isFalse);
    await s.select('g');
    s.openDetails('g');
    expect(s.paneIds, ['list:inbox', 'chat:g', 'details:g']);
    s.goBack();
    expect(s.paneIds, ['list:inbox', 'chat:g']);
    s.openDetails('g');
    await s.select('g'); // e.g. Show in Chat
    expect(s.detailsOpen, isFalse);
    s.dispose();
  });

  testWidgets('clicking the chat header opens details', (t) async {
    final s = make();
    await t.runAsync(() => s.select('g'));
    await t.pumpWidget(AppScope(
      state: s,
      child: const CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(convId: 'g'))),
    ));
    await t.pump();
    await t.tap(find.byKey(const ValueKey('conv-header')));
    expect(s.detailsOpen, isTrue);
    await t.pumpWidget(const SizedBox());
    s.dispose();
  });

  testWidgets('the page shows people, settings, and photos / files / links', (t) async {
    await t.binding.setSurfaceSize(const Size(900, 1400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final s = make();
    await t.runAsync(() => s.select('g'));
    s.openDetails('g');
    var back = 0;
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(home: CupertinoPageScaffold(child: ChatDetails(convId: 'g', onBack: () => back++))),
    ));
    await t.pump();
    expect(find.text('Hiking'), findsOneWidget);
    expect(find.text('RCS group · 3 people'), findsOneWidget);
    expect(find.text('Sam Lee'), findsOneWidget);
    expect(find.text('+15550002'), findsOneWidget);
    expect(find.text('Rename Group…'), findsOneWidget);
    // Not downloaded in full: says the lists may be partial.
    expect(find.byKey(const ValueKey('details-partial')), findsOneWidget);

    // Settings act on the chat.
    await t.tap(find.byKey(const ValueKey('details-mute')));
    await t.pump();
    expect(s.isMuted('g'), isTrue);

    // Photos & Videos: the picture and the video.
    expect(find.text('Photos & Videos (2)'), findsOneWidget);
    expect(find.byKey(const ValueKey('details-media-m7-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('details-media-m3-1')), findsOneWidget);

    await t.tap(find.text('Files (1)'));
    await t.pumpAndSettle();
    expect(find.text('map.pdf'), findsOneWidget);
    expect(find.text('2.0 MB · Mar 4, 2026'), findsOneWidget);

    // Links: each once (the repeat in m5 is the newest sighting), none from deleted messages.
    await t.tap(find.text('Links (2)'));
    await t.pumpAndSettle();
    expect(find.text('https://example.com/trail'), findsOneWidget);
    expect(find.text('example.com/trail2'), findsOneWidget);
    expect(find.textContaining('gone.example.org'), findsNothing);

    // Right-click → Show in Chat goes back to the chat at that message.
    await t.tap(find.text('example.com/trail2'), buttons: kSecondaryButton);
    await t.pumpAndSettle();
    await t.runAsync(() async {
      await t.tap(find.text('Show in Chat'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    expect(s.detailsOpen, isFalse);
    expect(s.highlightMessageId, 'm2');

    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 4)); // the highlight timer
    s.dispose();
  });

  testWidgets('the back button sits at the left edge, clear of the title; Escape goes back too', (t) async {
    await t.binding.setSurfaceSize(const Size(900, 1400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final s = make();
    await t.runAsync(() => s.select('g'));
    s.openDetails('g');
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(home: CupertinoPageScaffold(child: ChatDetails(convId: 'g', onBack: s.closeDetails))),
    ));
    await t.pump();
    final back = t.getRect(find.byKey(const ValueKey('details-back')));
    final title = t.getRect(find.text('Details'));
    expect(back.left, 0);
    expect(back.right, lessThan(title.left));
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(s.detailsOpen, isFalse);
    s.dispose();
  });

  testWidgets('phone layout: a rightward swipe on the page goes back to the chat', (t) async {
    await t.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final s = make();
    await t.runAsync(() => s.select('g'));
    s.openDetails('g');
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(
        home: CupertinoPageScaffold(
          child: ListenableBuilder(
            listenable: s,
            builder: (context, _) => PaneStack(
              ids: s.paneIds,
              onBack: s.goBack,
              builder: (context, id) => id.startsWith('details:')
                  ? ChatDetails(convId: 'g', onBack: s.goBack)
                  : const SizedBox.expand(),
            ),
          ),
        ),
      ),
    ));
    await t.pumpAndSettle();
    // From the middle of the page, well away from the screen edge.
    await t.dragFrom(const Offset(200, 500), const Offset(260, 0));
    await t.pumpAndSettle();
    expect(s.detailsOpen, isFalse);
    expect(s.selectedId, 'g');
    s.dispose();
  });

  testWidgets('a fully downloaded chat shows no "partial" note; 1:1 chats show the number', (t) async {
    db.saveBackfill(BackfillRow(convId: 'one', done: true));
    db.upsertConversations([
      Conversation({
        'id': 'one',
        'name': 'Ana Diaz',
        'participants': [
          {'id': 'me', 'isMe': true},
          {'id': 'p2', 'name': 'Ana', 'number': '+15550002'},
        ],
      }),
    ]);
    final s = make();
    await t.runAsync(() => s.select('one'));
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(home: CupertinoPageScaffold(child: ChatDetails(convId: 'one', onBack: () {}))),
    ));
    await t.pump();
    expect(find.byKey(const ValueKey('details-partial')), findsNothing);
    expect(find.text('SMS/MMS · +15550002'), findsOneWidget);
    expect(find.text('Rename Group…'), findsNothing);
    expect(find.text('No photos or videos yet'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    s.dispose();
  });
}
