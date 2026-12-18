import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/conversation_view.dart';

/// Uploads finish only when the test completes them, so the "Sending…"
/// bubbles can be inspected.
class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final ctrl = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];
  final uploads = <Completer<Map<String, dynamic>>>[];
  var n = 0;
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add((method, params));
    switch (method) {
      case 'sendFile':
        final c = Completer<Map<String, dynamic>>();
        uploads.add(c);
        return c.future;
      case 'sendText':
        return {'tmpId': 'tt${n++}'};
      case 'fetchMessages':
        return {'messages': []};
    }
    return null;
  }

  List<String> sent() => [
    for (final (m, p) in calls)
      if (m == 'sendFile') 'file ${p['path'].toString().split('/').last}' else if (m == 'sendText') 'text ${p['text']}',
  ];
}

void main() {
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_attach');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({'id': 'c', 'name': 'Chat', 'unread': true, 'lastMessageId': 'm1'}),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState make(FakeCore core, List<String> dismissed) => AppState(core, db, hasSession: true, dataDir: dir.path)
    ..grabFrame = ((_, _) async => false)
    ..dismissNotification = (id) async => dismissed.add(id);

  test('opening a chat, coming back to it, or reading it elsewhere clears its notification', () async {
    final dismissed = <String>[];
    final core = FakeCore();
    final s = make(core, dismissed);
    await s.select('c');
    // On opening, and again once it has loaded (anything notified meanwhile).
    expect(dismissed, ['c', 'c']);
    dismissed.clear();
    await s.onFocus();
    expect(dismissed, ['c']);
    dismissed.clear();
    // Read on the phone: the conversation comes back no longer unread.
    core.ctrl.add({
      'kind': 'conversation',
      'conversation': {'id': 'd', 'name': 'D', 'unread': true},
    });
    core.ctrl.add({
      'kind': 'conversation',
      'conversation': {'id': 'd', 'name': 'D', 'unread': false},
    });
    expect(dismissed, ['d']);
    s.dispose();
  });

  testWidgets('attachments wait in a tray, can be removed, and go with Send', (t) async {
    final core = FakeCore();
    final s = make(core, []);
    final a = File('${dir.path}/a.png')..writeAsBytesSync(_png);
    final b = File('${dir.path}/b.pdf')..writeAsStringSync('pdf');
    final c = File('${dir.path}/c.png')..writeAsBytesSync(_png);
    await s.select('c');
    await t.pumpWidget(
      AppScope(
        state: s,
        child: const CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(convId: 'c'))),
      ),
    );
    await t.pump();
    s.addAttachments('c', [a.path, b.path, c.path]);
    await t.pump();
    // Nothing is sent until Send.
    expect(core.sent(), isEmpty);
    expect(find.byKey(const ValueKey('attachment-tray')), findsOneWidget);
    expect(find.byKey(const ValueKey('attachment-remove')), findsNWidgets(3));
    expect(find.text('b.pdf'), findsOneWidget);

    // ✕ takes one out.
    await t.tap(
      find.descendant(
        of: find.byKey(ValueKey('attachment-${b.path}')),
        matching: find.byKey(const ValueKey('attachment-remove')),
      ),
    );
    await t.pump();
    expect(s.attachments('c'), [a.path, c.path]);

    await t.enterText(find.byType(CupertinoTextField), 'look');
    await t.tap(find.byKey(const ValueKey('send-button')));
    await t.pump();
    // Both pictures show as sending bubbles at once and the tray empties;
    // they upload in order, then the text goes.
    expect(find.byKey(const ValueKey('attachment-tray')), findsNothing);
    expect(s.thread('c')!.messages.where((m) => m.isPending && m.media.isNotEmpty), hasLength(2));
    expect(core.sent(), ['file a.png']);
    core.uploads[0].complete({'tmpId': 'f0'});
    await t.pump();
    expect(core.sent(), ['file a.png', 'file c.png']);
    core.uploads[1].complete({'tmpId': 'f1'});
    await t.pump();
    expect(core.sent(), ['file a.png', 'file c.png', 'text look']);

    // The phone's echo replaces a sending bubble.
    core.ctrl.add({
      'kind': 'message',
      'message': {
        'id': 'real0',
        // The app chose the tmpId and passed it with the send.
        'tmpId': core.calls.firstWhere((c) => c.$1 == 'sendFile').$2['tmpId'],
        'conversationId': 'c',
        'fromMe': true,
        'status': 'sent',
        'timestamp': DateTime.now().toUtc().toIso8601String(),
        'media': [
          {'id': 'M0', 'key': 'a2V5', 'mimeType': 'image/png'},
        ],
      },
    });
    expect(s.thread('c')!.messages.where((m) => m.isPending && m.media.isNotEmpty), hasLength(1));
    await t.pumpWidget(const SizedBox());
    s.dispose();
  });
}

// 1×1 transparent PNG.
const _png = [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, //
  0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, //
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, //
  0x42, 0x60, 0x82,
];
