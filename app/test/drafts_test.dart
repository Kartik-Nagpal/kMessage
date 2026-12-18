import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/chat_list.dart';
import 'package:kmessage/ui/conversation_view.dart';
import 'package:path/path.dart' as p;

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final ctrl = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add((method, params));
    return method == 'fetchMessages' ? {'messages': []} : null;
  }

  List<String> sent(String method) => [
        for (final (m, a) in calls)
          if (m == method) (a['text'] ?? a['path']) as String
      ];
}

void main() {
  late Directory dir;
  late LocalDb db;
  late FakeCore core;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_drafts');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({'id': 'c', 'name': 'Chat', 'isRcs': true, 'preview': 'last one', 'lastMessageAt': '2026-01-02T00:00:00Z'}),
      Conversation({'id': 'd', 'name': 'Dana', 'preview': 'hello', 'lastMessageAt': '2026-01-01T00:00:00Z'}),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState make() => AppState(core = FakeCore(), db, hasSession: true, dataDir: dir.path)
    ..grabFrame = ((_, _) async => false)
    ..dismissNotification = (id) async {};

  Future<void> pumpChat(WidgetTester t, AppState s, String id) async {
    await t.runAsync(() => s.select(id));
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(
          home: CupertinoPageScaffold(child: ConversationView(key: ValueKey(id), convId: id))),
    ));
    await t.pump();
  }

  String composerText(WidgetTester t) =>
      t.widget<CupertinoTextField>(find.byType(CupertinoTextField)).controller!.text;

  testWidgets('typed text waits in its chat while another chat is open', (t) async {
    final s = make();
    await pumpChat(t, s, 'c');
    await t.enterText(find.byType(CupertinoTextField), 'half a thought');
    // Switched away before the save delay ran out: nothing is lost.
    await pumpChat(t, s, 'd');
    expect(composerText(t), '');
    expect(s.draftText('c'), 'half a thought');
    await t.enterText(find.byType(CupertinoTextField), 'for Dana');
    await t.pump(const Duration(milliseconds: 600));
    await pumpChat(t, s, 'c');
    expect(composerText(t), 'half a thought');
    await pumpChat(t, s, 'd');
    expect(composerText(t), 'for Dana');
    // Restoring a draft is not typing.
    expect(core.calls.where((c) => c.$1 == 'setTyping' && c.$2['typing'] == true), hasLength(1));
  });

  testWidgets('drafts, with their attachments, survive a restart', (t) async {
    final picked = File(p.join(dir.path, 'picked.jpg'))..writeAsBytesSync([1, 2, 3]);
    final gone = File(p.join(dir.path, 'gone.jpg'))..writeAsBytesSync([1]);
    var s = make();
    s.setDraftText('c', 'see you at 8');
    s.addAttachments('c', [picked.path, gone.path]);
    final pasted = (await s.addAttachmentBytes('d', [9, 9, 9], name: 'shot.png'))!;
    gone.deleteSync();

    s = make(); // the next run, on the same database and folder
    expect(s.draftText('c'), 'see you at 8');
    expect(s.attachments('c'), [picked.path], reason: 'a file deleted meanwhile is dropped');
    expect(s.attachments('d'), [pasted]);
    expect(File(pasted).existsSync(), isTrue, reason: 'startup cleaning keeps files a draft needs');
    await pumpChat(t, s, 'c');
    expect(composerText(t), 'see you at 8');
    expect(find.byKey(const ValueKey('attachment-tray')), findsOneWidget);
  });

  testWidgets('sending clears the draft', (t) async {
    var s = make();
    await pumpChat(t, s, 'c');
    await t.enterText(find.byType(CupertinoTextField), 'on my way');
    await t.pump(const Duration(milliseconds: 600));
    expect(s.draftPreview('c'), 'on my way');
    await t.tap(find.byKey(const ValueKey('send-button')));
    await t.pump(const Duration(milliseconds: 600));
    expect(core.sent('sendText'), ['on my way']);
    expect(s.draftPreview('c'), isNull);
    expect(make().draftPreview('c'), isNull);
    await t.pump(const Duration(seconds: 5)); // the typing timer
  });

  testWidgets('text put into a chat is added after its draft, not over it', (t) async {
    final s = make();
    s.setDraftText('d', 'my note');
    s.setPendingShare(ShareDraft(paths: const [], text: 'https://example.com'));
    await t.runAsync(() => s.shareTo('d'));
    await pumpChat(t, s, 'd');
    expect(composerText(t), 'my note\nhttps://example.com');
  });

  testWidgets('the chat list shows a draft in place of the last message', (t) async {
    final s = make();
    s.setDraftText('d', 'not  sent\nyet');
    s.addAttachments('c', [(File(p.join(dir.path, 'a.jpg'))..writeAsBytesSync([1])).path]);
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(home: CupertinoPageScaffold(child: ChatList(onOpen: (_) {}))),
    ));
    await t.pump();
    expect(find.text('Draft: not sent yet'), findsOneWidget);
    expect(find.text('Draft: 1 attachment'), findsOneWidget);
    expect(find.text('hello'), findsNothing);
    s.setDraftText('d', '');
    await t.pump();
    expect(find.text('hello'), findsOneWidget);
  });
}
