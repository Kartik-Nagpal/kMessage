import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/services/android_bridge.dart';
import 'package:kmessage/services/clipboard_content.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/conversation_view.dart';
import 'package:kmessage/ui/share_picker.dart';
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
}

void main() {
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_photo');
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

  AppState make() => AppState(FakeCore(), db, hasSession: true, dataDir: dir.path)
    ..grabFrame = ((_, _) async => false)
    ..dismissNotification = (id) async {};

  Future<void> pumpChat(WidgetTester t, AppState s) async {
    await t.runAsync(() => s.select('c'));
    await t.pumpWidget(AppScope(
      state: s,
      child: const CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(convId: 'c'))),
    ));
    await t.pump();
  }

  test('a keyboard picture copied by the Android side goes to the open chat', () async {
    final s = make();
    final b = AndroidBridge(s);
    final file = File(p.join(dir.path, 'pizza.jpeg'))..writeAsBytesSync([1, 2, 3]);
    // No chat open: nowhere to put it.
    b.onContentInserted(file.path);
    expect(s.attachments('c'), isEmpty);
    await s.select('c');
    b.onContentInserted(file.path);
    expect(s.attachments('c'), [file.path]);
    // The Android side couldn't read it.
    b.onContentInserted(null);
    expect(s.lastError, contains('keyboard'));
    expect(s.attachments('c'), hasLength(1));
    s.dispose();
  });

  test('bytes become a named draft file; two with the same name don\'t collide', () async {
    final s = make();
    final a = await s.addAttachmentBytes('c', _png);
    final b = await s.addAttachmentBytes('c', _png);
    final g = await s.addAttachmentBytes('c', [1, 2, 3], name: 'funny.gif', mime: 'image/gif');
    expect(p.basename(a!), 'Pasted image.png'); // type found from the bytes
    expect(p.basename(b!), 'Pasted image.png');
    expect(a, isNot(b));
    expect(p.basename(g!), 'funny.gif');
    expect(p.isWithin(s.draftsDir, a), isTrue);
    expect(s.attachments('c'), [a, b, g]);
    expect(File(a).readAsBytesSync(), _png);
    // Removing one from the tray deletes its file.
    s.removeAttachment('c', a);
    expect(File(a).existsSync(), isFalse);
    expect(File(b).existsSync(), isTrue);
    s.dispose();
  });

  test('empty content and folders are refused with a message', () async {
    final s = make();
    expect(await s.addAttachmentBytes('c', const []), isNull);
    expect(s.lastError, contains('empty'));
    s.clearError();
    final empty = File(p.join(dir.path, 'e.txt'))..writeAsStringSync('');
    final ok = File(p.join(dir.path, 'ok.txt'))..writeAsStringSync('x');
    s.addAttachmentFiles('c', [dir.path, empty.path, p.join(dir.path, 'missing.png'), ok.path]);
    expect(s.attachments('c'), [ok.path]);
    expect(s.lastError, isNotNull);
    s.dispose();
  });

  test('leftover draft files are cleared at startup, except a draft\'s or a failed send\'s', () async {
    final s = make();
    // Sent (so in no draft) before the earlier run ended.
    final gone = await s.addAttachmentBytes('c', _png);
    unawaited(s.sendDraft('c', ''));
    final kept = await s.addAttachmentBytes('c', _png, name: 'keep.png');
    unawaited(s.sendDraft('c', ''));
    final draft = await s.addAttachmentBytes('d', _png, name: 'draft.png');
    db.saveOutbox(Message({
      ...Message.pending(tmpId: 't1', convId: 'c', text: '', media: [Media.local('t1', kept!)]).json,
      'status': 'failed',
    }));
    s.dispose();
    final s2 = make();
    expect(File(gone!).existsSync(), isFalse);
    expect(File(kept).existsSync(), isTrue);
    expect(File(draft!).existsSync(), isTrue);
    expect(s2.attachments('d'), [draft]);
    s2.dispose();
  });

  test('dropped files are attached; a dropped folder is not', () async {
    final s = make();
    final f = File(p.join(dir.path, 'a.png'))..writeAsBytesSync(_png);
    dropAttachments(s, 'c', [f.path, dir.path]);
    expect(s.attachments('c'), [f.path]);
    s.dispose();
  });

  group('paste', () {
    late Future<List<String>> Function() files;
    late Future<Uint8List?> Function() image;
    late Future<String> Function() text;
    setUp(() {
      files = ClipboardContent.files;
      image = ClipboardContent.image;
      text = ClipboardContent.text;
    });
    tearDown(() {
      ClipboardContent.files = files;
      ClipboardContent.image = image;
      ClipboardContent.text = text;
    });

    Future<void> ctrlV(WidgetTester t) async {
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyV);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      // The paste reads the clipboard and writes a file: real I/O, a few hops.
      for (var i = 0; i < 5; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump();
      }
    }

    testWidgets('Ctrl+V with a copied picture adds it to the tray', (t) async {
      ClipboardContent.files = () async => const [];
      ClipboardContent.text = () async => '';
      ClipboardContent.image = () async => Uint8List.fromList(_png);
      final s = make();
      await pumpChat(t, s);
      await ctrlV(t);
      expect(s.attachments('c'), hasLength(1));
      expect(p.basename(s.attachments('c').single), 'Pasted image.png');
      expect(find.byKey(const ValueKey('attachment-tray')), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      s.dispose();
    });

    testWidgets('Ctrl+V with copied files attaches them, not their paths as text', (t) async {
      final f = File(p.join(dir.path, 'doc.pdf'))..writeAsStringSync('pdf');
      ClipboardContent.files = () async => [f.path];
      ClipboardContent.text = () async => f.path;
      ClipboardContent.image = () async => null;
      final s = make();
      await pumpChat(t, s);
      await ctrlV(t);
      expect(s.attachments('c'), [f.path]);
      expect(t.widget<CupertinoTextField>(find.byType(CupertinoTextField)).controller!.text, isEmpty);
      await t.pumpWidget(const SizedBox());
      s.dispose();
    });

    testWidgets('Ctrl+V with text still pastes text, at the cursor', (t) async {
      ClipboardContent.files = () async => const [];
      ClipboardContent.text = () async => 'big ';
      ClipboardContent.image = () async => Uint8List.fromList(_png); // e.g. a spreadsheet cell
      final s = make();
      await pumpChat(t, s);
      final ctrl = t.widget<CupertinoTextField>(find.byType(CupertinoTextField)).controller!;
      ctrl.value = const TextEditingValue(text: 'a dog', selection: TextSelection.collapsed(offset: 2));
      await ctrlV(t);
      expect(ctrl.text, 'a big dog');
      expect(s.attachments('c'), isEmpty);
      await t.pumpWidget(const SizedBox());
      s.dispose();
    });
  });

  testWidgets('shared content: pick a chat, it lands in that chat\'s tray and message box', (t) async {
    final s = make();
    final f = File(p.join(dir.path, 'pic.png'))..writeAsBytesSync(_png);
    s.setPendingShare(ShareDraft(paths: [f.path], text: 'look'));
    await t.pumpWidget(AppScope(state: s, child: const CupertinoApp(home: SharePicker())));
    await t.pump();
    expect(find.text('Chat'), findsOneWidget);
    await t.enterText(find.byKey(const ValueKey('share-search')), 'dan');
    await t.pump();
    expect(find.text('Chat'), findsNothing);
    await t.runAsync(() async {
      await t.tap(find.byKey(const ValueKey('share-to-d')));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    expect(s.selectedId, 'd');
    expect(s.attachments('d'), [f.path]);
    expect(s.takeComposerPrefill('d'), 'look');
    expect(s.pendingShare, isNull);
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
