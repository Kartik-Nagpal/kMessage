import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/conversation_view.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final calls = <Map<String, dynamic>>[];

  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add({'method': method, ...params});
    return switch (method) {
      'fetchMessages' => {'messages': []},
      _ => null,
    };
  }
}

Map<String, dynamic> conv(String id, {required bool group, required bool rcs}) => {
      'id': id,
      'name': 'Chat $id',
      'isGroup': group,
      'isRcs': rcs,
      'lastMessageAt': DateTime.now().toUtc().toIso8601String(),
    };

void main() {
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_rename');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation(conv('g', group: true, rcs: true)),
      Conversation(conv('one', group: false, rcs: true)),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('renameGroup calls the phone and updates the name; blank names are ignored', () async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: false, dataDir: dir.path);
    await s.renameGroup('g', '   ');
    expect(core.calls, isEmpty);
    await s.renameGroup('g', ' Ski Trip ');
    expect(core.calls.single, {'method': 'renameGroup', 'convId': 'g', 'name': 'Ski Trip'});
    expect(s.conversation('g')!.name, 'Ski Trip');
    expect(AppState(core, db, hasSession: false, dataDir: dir.path).conversation('g')!.name, 'Ski Trip',
        reason: 'cached');
  });

  Future<AppState> pumpConv(WidgetTester t, String id) async {
    final s = AppState(FakeCore(), db, hasSession: false, dataDir: dir.path);
    await s.select(id);
    t.view.physicalSize = const Size(900, 700);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(convId: id))),
    ));
    await t.pump();
    return s;
  }

  testWidgets('right-clicking the header of an RCS group offers Rename Group', (t) async {
    final s = await pumpConv(t, 'g');
    // Right-click: the quick menu (a plain click opens the details page).
    await t.tap(find.byKey(const ValueKey('conv-header')), buttons: kSecondaryButton);
    await t.pumpAndSettle();
    await t.tap(find.text('Rename Group…'));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('rename-field')), 'Book Club');
    await t.tap(find.text('Rename'));
    await t.pumpAndSettle();
    expect(s.conversation('g')!.name, 'Book Club');
    expect(find.text('Book Club'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('1:1 chats have no Rename option', (t) async {
    await pumpConv(t, 'one');
    await t.tap(find.byKey(const ValueKey('conv-header')), buttons: kSecondaryButton);
    await t.pumpAndSettle();
    expect(find.text('Rename Group…'), findsNothing);
    expect(find.text('Block…'), findsOneWidget);
  });
}
