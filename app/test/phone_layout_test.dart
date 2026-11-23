import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/main.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/compose_view.dart';
import 'package:kmessage/ui/conversation_view.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async => switch (method) {
        'fetchMessages' => {'messages': []},
        'listConversationsPage' => {'conversations': []},
        _ => null,
      };
}

void main() {
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_phone');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({'id': 'c1', 'name': 'Alex Example', 'lastMessageAt': DateTime.now().toUtc().toIso8601String()}),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  Future<AppState> pumpPhone(WidgetTester t, {double scale = 1}) async {
    final s = AppState(FakeCore(), db, hasSession: true, dataDir: dir.path);
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(
        theme: const CupertinoThemeData(brightness: Brightness.dark),
        builder: (c, child) =>
            MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
        home: const CupertinoPageScaffold(child: PhoneView()),
      ),
    ));
    await t.pump();
    return s;
  }

  testWidgets('list → chat → back button / system back → list', (t) async {
    final s = await pumpPhone(t);
    expect(find.byType(ConversationView), findsNothing);
    await t.tap(find.text('Alex Example'));
    await t.pumpAndSettle(); // the chat slides in
    expect(find.byType(ConversationView), findsOneWidget);
    expect(s.atRoot, isFalse);

    await t.tap(find.byKey(const ValueKey('conv-back')));
    await t.pumpAndSettle(); // the chat slides out
    expect(find.byType(ConversationView), findsNothing);
    expect(find.text('Alex Example'), findsOneWidget);

    await s.select('c1');
    await t.pump();
    await t.pumpAndSettle();
    await t.binding.handlePopRoute(); // Android back (3-button / non-predictive)
    await t.pumpAndSettle();
    expect(find.byType(ConversationView), findsNothing);
    expect(s.atRoot, isTrue);
    expect(t.takeException(), isNull);
  });

  testWidgets('back steps out of compose and folders', (t) async {
    final s = await pumpPhone(t);
    s.setComposing(true);
    await t.pump();
    expect(find.byType(ComposeView), findsOneWidget);
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.byType(ComposeView), findsNothing);

    s.setFolder(SidebarFolder.spam);
    await t.pump();
    await t.binding.handlePopRoute();
    expect(s.folder, SidebarFolder.archive);
    await t.binding.handlePopRoute();
    expect(s.folder, SidebarFolder.inbox);
    expect(s.atRoot, isTrue);
  });

  testWidgets('chat fits a phone at 140% text', (t) async {
    final s = await pumpPhone(t, scale: 1.4);
    await s.select('c1');
    await t.pump();
    await t.pump();
    expect(find.byType(ConversationView), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
