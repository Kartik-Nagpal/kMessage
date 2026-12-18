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

/// Sends finish only when the test completes them.
class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final ctrl = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];
  final sends = <Completer<dynamic>>[];
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add((method, params));
    if (method == 'sendText' || method == 'sendFile') {
      final c = Completer<dynamic>();
      sends.add(c);
      return c.future;
    }
    if (method == 'reactivate') scheduleMicrotask(() => ctrl.add({'kind': 'state', 'state': 'connected'}));
    return method == 'fetchMessages' ? {'messages': fetched} : null;
  }

  /// What the phone answers a fetch of the chat with.
  List<Map<String, dynamic>> fetched = [];

  Map<String, dynamic> lastSend() => calls.lastWhere((c) => c.$1.startsWith('send')).$2;
  void echo(String tmpId, String status, {String id = 'real', String text = 'hi'}) =>
      ctrl.add({'kind': 'message', 'message': sentMessage(tmpId, status, id: id, text: text)});
}

Map<String, dynamic> sentMessage(String tmpId, String status, {String id = 'real', String text = 'hi'}) => {
      'id': id,
      'tmpId': tmpId,
      'conversationId': 'c',
      'fromMe': true,
      'status': status,
      'text': text,
      'transport': 'rcs',
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    };

Future<void> tick() => Future<void>.delayed(Duration.zero);

void main() {
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_send');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({'id': 'c', 'name': 'Chat', 'isRcs': true})
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState make(FakeCore core) => AppState(core, db, hasSession: true, dataDir: dir.path)
    ..grabFrame = ((_, _) async => false)
    ..dismissNotification = (id) async {};

  test('the app picks the tmpId: an echo that beats the send call leaves one bubble', () async {
    final core = FakeCore();
    final s = make(core);
    final sent = s.sendText('c', 'hi');
    await tick();
    final tmpId = core.lastSend()['tmpId'] as String;
    expect(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$').hasMatch(tmpId), isTrue);
    expect(s.thread('c')!.messages.single.isLocal, isTrue);
    // The phone echoes (already delivered) before the call returns.
    core.echo(tmpId, 'delivered');
    core.sends.single.complete({'tmpId': tmpId});
    expect(await sent, isTrue);
    final msgs = s.thread('c')!.messages;
    expect(msgs, hasLength(1));
    expect(msgs.single.id, 'real');
    expect(msgs.single.status, 'delivered');
    s.dispose();
  });

  test('a real message still "sending" is saved and updated, not treated as a placeholder', () async {
    final core = FakeCore();
    final s = make(core);
    final sent = s.sendText('c', 'hi');
    await tick();
    final tmpId = core.lastSend()['tmpId'] as String;
    core.sends.single.complete(null);
    await sent;
    core.echo(tmpId, 'sending');
    expect(s.thread('c')!.messages.single.id, 'real');
    expect(db.messages('c').single.status, 'sending'); // survives leaving the chat
    core.echo(tmpId, 'delivered');
    expect(s.thread('c')!.messages.single.status, 'delivered');
    expect(db.messages('c').single.status, 'delivered');
    s.dispose();
  });

  test('coming back to the app re-fetches the open chat (a status missed meanwhile)', () async {
    final core = FakeCore();
    final s = make(core);
    await s.select('c');
    final before = core.calls.where((c) => c.$1 == 'fetchMessages').length;
    await s.onFocus();
    expect(core.calls.where((c) => c.$1 == 'fetchMessages').length, before + 1);
    s.dispose();
  });

  test('a failed send stays, survives a restart, and Try Again sends it anew', () async {
    final core = FakeCore();
    final s = make(core);
    final sent = s.sendText('c', 'hello');
    await tick();
    core.sends.single.completeError(KcoreException('sendText', 'timeout'));
    expect(await sent, isFalse);
    final failed = s.thread('c')!.messages.single;
    expect(failed.status, 'failed');
    expect(db.outbox('c').single.text, 'hello');

    // Restart: the bubble is still there.
    s.dispose();
    final core2 = FakeCore();
    final s2 = make(core2);
    await s2.select('c');
    final back = s2.thread('c')!.messages.single;
    expect((back.status, back.text, back.isLocal), ('failed', 'hello', true));

    final again = s2.resend(back);
    await tick();
    expect(core2.lastSend()['text'], 'hello');
    expect(core2.lastSend()['tmpId'], isNot(back.tmpId));
    expect(db.outbox('c'), isEmpty);
    expect(s2.thread('c')!.messages.single.status, 'sending');
    core2.sends.single.complete(null);
    expect(await again, isTrue);
    s2.dispose();
  });

  test('a send that timed out but went through: the late echo replaces the failed bubble', () async {
    final core = FakeCore();
    final s = make(core);
    final sent = s.sendText('c', 'hi');
    await tick();
    final tmpId = core.lastSend()['tmpId'] as String;
    core.sends.single.completeError(KcoreException('sendText', 'timeout'));
    await sent;
    expect(s.thread('c')!.messages.single.status, 'failed');
    core.echo(tmpId, 'sent');
    expect(s.thread('c')!.messages.single.status, 'sent');
    expect(db.outbox('c'), isEmpty);
    s.dispose();
  });

  test('a send that timed out but history shows delivered: no Try Again copy, also after a restart', () async {
    final core = FakeCore();
    final s = make(core);
    final sent = s.sendText('c', 'hi');
    await tick();
    final tmpId = core.lastSend()['tmpId'] as String;
    core.sends.single.completeError(KcoreException('sendText', 'timeout'));
    await sent;
    expect(db.outbox('c'), hasLength(1));
    // No echo; the next history fetch has it.
    core.fetched = [sentMessage(tmpId, 'delivered')];
    await s.select('c');
    expect(s.thread('c')!.messages.single.status, 'delivered');
    expect(db.outbox('c'), isEmpty);
    s.dispose();

    // Restart (offline): only the delivered message.
    final s2 = make(FakeCore());
    await s2.select('c');
    expect([for (final m in s2.thread('c')!.messages) (m.id, m.status)], [('real', 'delivered')]);
    s2.dispose();
  });

  test('an outbox row left behind for a message that was sent is not shown', () {
    final failed = Message.pending(tmpId: 't1', convId: 'c', text: 'hi');
    db.saveOutbox(Message({...failed.json, 'status': 'failed'}));
    // Stored as sent by a version that didn't clear the outbox.
    db.upsertMessages([Message(sentMessage('t1', 'delivered'))]);
    db.saveOutbox(Message({...failed.json, 'status': 'failed'}));
    expect(db.outbox('c'), isEmpty);
    expect(db.outbox(), isEmpty);
  });

  test('Delete drops a failed message for good', () async {
    final core = FakeCore();
    final s = make(core);
    final sent = s.sendText('c', 'oops');
    await tick();
    core.sends.single.completeError(KcoreException('sendText', 'no'));
    await sent;
    await s.discardFailed(s.thread('c')!.messages.single);
    expect(s.thread('c')!.messages, isEmpty);
    expect(db.outbox(), isEmpty);
    s.dispose();
  });

  test('a failed file keeps its path for Try Again', () async {
    final core = FakeCore();
    final s = make(core);
    final f = File('${dir.path}/a.txt')..writeAsStringSync('x');
    final sent = s.sendFile('c', f.path);
    await tick();
    core.sends.single.completeError(KcoreException('sendFile', 'upload: offline'));
    expect(await sent, isFalse);
    final again = s.resend(s.thread('c')!.messages.single);
    await tick();
    expect(core.lastSend()['path'], f.path);
    core.sends.last.complete(null);
    expect(await again, isTrue);
    s.dispose();
  });

  test('sending while another device holds the session takes it first', () async {
    final core = FakeCore();
    final s = make(core);
    core.ctrl.add({'kind': 'state', 'state': 'browser_inactive', 'detail': 'BROWSER_INACTIVE'});
    final sent = s.sendText('c', 'hi');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final order = [for (final c in core.calls) c.$1];
    expect(order.indexOf('reactivate'), lessThan(order.indexOf('sendText')));
    core.sends.single.complete(null);
    await sent;
    s.dispose();
  });

  test('desktop without the session: using the window or opening a chat leaves it with the phone', () async {
    final core = FakeCore();
    final s = make(core);
    core.ctrl.add({'kind': 'state', 'state': 'browser_inactive', 'detail': 'BROWSER_INACTIVE'});
    core.calls.clear();
    for (var i = 0; i < 20; i++) {
      s.userActivity();
    }
    await s.select('c');
    await s.onFocus();
    await tick();
    expect(core.calls.map((c) => c.$1), isNot(contains('reactivate')));
    expect(core.calls.map((c) => c.$1), isNot(contains('fetchMessages')));
    // The banner's "tap to use here": one request, however often it is hit.
    for (var i = 0; i < 5; i++) {
      unawaited(s.reclaimSession());
    }
    await tick();
    expect(core.calls.where((c) => c.$1 == 'reactivate'), hasLength(1));
    s.dispose();
  });

  test('a request the phone never answered is reported in plain words', () {
    final s = make(FakeCore());
    s.showError('fetchMessages: context deadline exceeded');
    expect(s.lastError, contains('didn’t answer in time'));
    s.dispose();
  });

  testWidgets('"Not Delivered" offers Try Again and Delete', (t) async {
    final core = FakeCore();
    final s = make(core);
    await t.runAsync(() => s.select('c'));
    final sent = s.sendText('c', 'hello');
    await t.runAsync(tick);
    core.sends.single.completeError(KcoreException('sendText', 'no'));
    await t.runAsync(() => sent);
    s.clearError();
    await t.pumpWidget(AppScope(
      state: s,
      child: const CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(convId: 'c'))),
    ));
    await t.pump();
    expect(find.text('Not Delivered · Try Again'), findsOneWidget);
    await t.tap(find.text('Not Delivered · Try Again'));
    await t.pump();
    expect(find.text('Try Again'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
    await t.tap(find.text('Try Again'));
    await t.runAsync(tick);
    await t.pump();
    expect(core.calls.where((c) => c.$1 == 'sendText'), hasLength(2));
    expect(find.text('Sending…'), findsOneWidget);
    core.sends.last.complete(null);
    await t.pumpWidget(const SizedBox());
    s.dispose();
  });

  test('a send whose update never arrives is confirmed by fetching the chat again', () async {
    final core = FakeCore();
    final s = make(core);
    core.ctrl.add({'kind': 'state', 'state': 'connected'});
    await s.select('c');
    final sent = s.sendText('c', 'hi');
    await tick();
    final tmpId = core.lastSend()['tmpId'] as String;
    core.sends.single.complete({'tmpId': tmpId});
    await sent;
    // The phone took it, but this device lost Google's slot unannounced: no
    // update comes, and the bubble would say "Sending…" for good.
    expect(s.thread('c')!.messages.single.isPending, isTrue);

    int fetches() => core.calls.where((c) => c.$1 == 'fetchMessages').length;
    final before = fetches();
    await s.refreshUnconfirmed(); // too soon to worry
    expect(fetches(), before);

    core.fetched = [
      {
        'id': 'real', 'tmpId': tmpId, 'conversationId': 'c', 'fromMe': true, 'status': 'sent',
        'text': 'hi', 'transport': 'rcs', 'timestamp': DateTime.now().toUtc().toIso8601String(),
      }
    ];
    await s.refreshUnconfirmed(now: DateTime.now().add(const Duration(seconds: 30)));
    expect(fetches(), before + 1);
    final m = s.thread('c')!.messages.single;
    expect((m.id, m.status, m.isLocal), ('real', 'sent', false));

    // Nothing left waiting: no more fetching.
    await s.refreshUnconfirmed(now: DateTime.now().add(const Duration(seconds: 60)));
    expect(fetches(), before + 1);
    s.dispose();
  });

  test('the echo of a sent file keeps pointing at the file it was sent from', () async {
    final core = FakeCore();
    final s = make(core);
    final clip = File('${dir.path}/Voice message.m4a')..writeAsBytesSync([1, 2, 3]);
    final sent = s.sendFile('c', clip.path);
    await tick();
    final tmpId = core.lastSend()['tmpId'] as String;
    // While it is going out the phone's echo has no downloadable file yet.
    core.ctrl.add({
      'kind': 'message',
      'message': {
        'id': 'real', 'tmpId': tmpId, 'conversationId': 'c', 'fromMe': true, 'status': 'sending',
        'text': '', 'transport': 'mms', 'timestamp': DateTime.now().toUtc().toIso8601String(),
        'media': [
          {'id': '', 'mimeType': 'audio/mp4', 'name': 'Voice message.m4a', 'actionMessageId': 'a1'}
        ],
      },
    });
    core.sends.single.complete({'tmpId': tmpId});
    await sent;
    final media = s.thread('c')!.messages.single.media.single;
    expect(media.hasFull, isTrue);
    expect(await s.mediaFile(media), clip.path);
    expect(core.calls.where((c) => c.$1 == 'downloadMedia'), isEmpty);
    // The cache keeps the phone's version, not a path that won't outlive the draft.
    expect(db.messages('c').single.media.single.localPath, isEmpty);
    s.dispose();
  });

  test('after a send, its status is asked for instead of waiting for a late update', () async {
    final core = FakeCore();
    final s = make(core)
      ..sendFollowUps = const [Duration(milliseconds: 20), Duration(milliseconds: 40), Duration(milliseconds: 60)];
    await s.connect();
    core.ctrl.add({'kind': 'state', 'state': 'connected'});
    await s.select('c');
    int fetches() => core.calls.where((c) => c.$1 == 'fetchMessages').length;

    final sent = s.sendText('c', 'hi');
    await tick();
    final tmpId = core.lastSend()['tmpId'] as String;
    core.sends.single.complete({'tmpId': tmpId});
    await sent;
    final before = fetches();
    // First ask: the phone still has it as sending.
    core.fetched = [
      {
        'id': 'real', 'tmpId': tmpId, 'conversationId': 'c', 'fromMe': true, 'status': 'sending',
        'text': 'hi', 'transport': 'rcs', 'timestamp': DateTime.now().toUtc().toIso8601String(),
      }
    ];
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(fetches(), before + 1);
    expect(s.thread('c')!.messages.single.status, 'sending');
    // Second ask: sent. The pushed update never came.
    core.fetched = [
      {...core.fetched.single, 'status': 'sent'}
    ];
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(fetches(), before + 2);
    expect(s.thread('c')!.messages.single.status, 'sent');
    // Confirmed: the third ask doesn't happen.
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(fetches(), before + 2);
    s.dispose();
  });

  test('a send confirmed by its update right away is not asked about', () async {
    final core = FakeCore();
    final s = make(core)..sendFollowUps = const [Duration(milliseconds: 20)];
    await s.connect();
    core.ctrl.add({'kind': 'state', 'state': 'connected'});
    await s.select('c');
    final sent = s.sendText('c', 'hi');
    await tick();
    final tmpId = core.lastSend()['tmpId'] as String;
    core.sends.single.complete({'tmpId': tmpId});
    await sent;
    core.echo(tmpId, 'sent');
    final before = core.calls.where((c) => c.$1 == 'fetchMessages').length;
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(core.calls.where((c) => c.$1 == 'fetchMessages').length, before);
    s.dispose();
  });
}
