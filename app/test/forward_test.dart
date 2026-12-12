import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/conversation_view.dart';
import 'package:kmessage/ui/share_picker.dart';
import 'package:path/path.dart' as p;

/// Downloads write a file, as the real core does.
class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final calls = <(String, Map<String, dynamic>)>[];
  bool failDownloads = false;
  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add((method, params));
    if (method == 'downloadMedia') {
      if (failDownloads) throw KcoreException(method, 'offline');
      File(params['path'] as String)
        ..createSync(recursive: true)
        ..writeAsBytesSync([1, 2, 3]);
    }
    return method == 'fetchMessages' ? {'messages': []} : null;
  }
}

Message msg(String id, {String text = '', List<Map<String, dynamic>> media = const []}) => Message({
      'id': id,
      'conversationId': 'c',
      'status': 'received',
      'fromMe': false,
      'text': text,
      'timestamp': '2026-01-02T00:00:00Z',
      'media': media,
    });

void main() {
  late Directory dir;
  late LocalDb db;
  late FakeCore core;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_forward');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({'id': 'c', 'name': 'Chat', 'isRcs': true, 'lastMessageAt': '2026-01-02T00:00:00Z'}),
      Conversation({'id': 'd', 'name': 'Dana', 'lastMessageAt': '2026-01-01T00:00:00Z'}),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState make() => AppState(core = FakeCore(), db, hasSession: true, dataDir: dir.path)
    ..grabFrame = ((_, _) async => false)
    ..dismissNotification = (id) async {};

  test('a forwarded voice clip keeps its name and stays audio', () async {
    final s = make();
    // The phone calls an AAC clip "audio/mp4"; it must not go on as a video.
    final clip = {'id': 'A1', 'key': 'a2V5', 'mimeType': 'audio/mp4', 'name': 'Voice 001'};
    expect(await s.prepareForward(msg('m1', text: 'listen', media: [clip])), isTrue);
    final share = s.pendingShare!;
    expect(share.title, 'Forward to…');
    expect(share.text, 'listen');
    expect(p.basename(share.paths.single), 'Voice 001.m4a');
    expect(Media.local('x', share.paths.single).isAudio, isTrue);

    await s.shareTo('d');
    expect(s.attachments('d'), share.paths);
    await s.sendDraft('d', '');
    final (_, sent) = core.calls.lastWhere((c) => c.$1 == 'sendFile');
    expect(sent['mime'], 'audio/mp4');
    expect(sent['convId'], 'd');
  });

  test('a file that can\'t be fetched isn\'t forwarded', () async {
    final s = make();
    core.failDownloads = true;
    final errors = <String>[];
    s.addListener(() {
      if (s.lastError case final e?) errors.add(e);
    });
    final photo = {'id': 'P1', 'key': 'a2V5', 'mimeType': 'image/jpeg'};
    expect(await s.prepareForward(msg('m1', media: [photo])), isFalse);
    expect(s.pendingShare, isNull);
    expect(errors.last, contains('forward'));
  });

  testWidgets('with the keyboard up, the whole menu stays above it', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(400, 800);
    t.view.viewInsets = const FakeViewPadding(bottom: 320); // the keyboard
    addTearDown(t.view.reset);
    final s = make();
    db.upsertMessages([msg('m1', text: 'see https://example.com')]);
    await t.runAsync(() => s.select('c'));
    await t.pumpWidget(AppScope(
      state: s,
      child: const CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(convId: 'c'))),
    ));
    await t.pump();
    // The bubble sits just above the keyboard; the menu opens at the press.
    await t.longPress(find.textContaining('example.com', findRichText: true));
    await t.pump();
    for (final label in ['Copy', 'Forward…', 'Delete for Me']) {
      expect(t.getRect(find.text(label)).bottom, lessThanOrEqualTo(800 - 320), reason: label);
    }
    expect(t.getRect(find.text('❤️')).top, greaterThanOrEqualTo(0));
    await t.tapAt(const Offset(5, 5));
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('the picker finds an archived chat by searching, but doesn\'t list it', (t) async {
    db.upsertConversations([
      Conversation({'id': 'arch', 'name': 'Old Thread', 'archived': true, 'lastMessageAt': '2025-01-01T00:00:00Z'}),
    ]);
    final s = make();
    s.setPendingShare(const ShareDraft(text: 'hello', title: 'Forward to…'));
    await t.pumpWidget(AppScope(state: s, child: const CupertinoApp(home: SharePicker())));
    await t.pump();
    expect(find.text('Old Thread'), findsNothing);
    await t.enterText(find.byKey(const ValueKey('share-search')), 'old');
    await t.pump();
    expect(find.byKey(const ValueKey('share-to-arch')), findsOneWidget);
  });

  testWidgets('Forward… in a message\'s menu opens the chat picker; the text lands in the picked chat', (t) async {
    final s = make();
    db.upsertMessages([msg('m1', text: 'the address is 1 Main St')]);
    await t.runAsync(() => s.select('c'));
    await t.pumpWidget(AppScope(
      state: s,
      child: const CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(convId: 'c'))),
    ));
    await t.pump();
    await t.tap(find.text('the address is 1 Main St'), buttons: kSecondaryMouseButton);
    await t.pump();
    await t.tap(find.text('Forward…'));
    await t.pumpAndSettle();
    expect(find.text('Forward to…'), findsOneWidget);
    await t.runAsync(() async {
      await t.tap(find.byKey(const ValueKey('share-to-d')));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    expect(s.selectedId, 'd');
    expect(s.takeComposerPrefill('d'), 'the address is 1 Main St');
    expect(core.calls.where((c) => c.$1.startsWith('send')), isEmpty, reason: 'nothing is sent until Send');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  });
}
