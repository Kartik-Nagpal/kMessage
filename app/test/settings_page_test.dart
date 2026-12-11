import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/state/settings.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/settings_page.dart';

void main() {
  late Directory dir;
  late LocalDb db;
  late AppState state;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_settings');
    db = LocalDb.open(dir.path);
    state = AppState(Kcore.instance, db, hasSession: false, dataDir: dir.path);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  Future<void> pump(WidgetTester t, {double scale = 1, Brightness b = Brightness.light}) async {
    t.view.physicalSize = const Size(1200, 2400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      state: state,
      child: CupertinoApp(
        theme: CupertinoThemeData(brightness: b),
        builder: (c, child) =>
            MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
        home: const SettingsPage(),
      ),
    ));
    await t.pumpAndSettle();
  }

  testWidgets('renders all sections without overflow at default size', (t) async {
    await pump(t);
    for (final h in ['APPEARANCE', 'SWIPE ACTIONS', 'NOTIFICATIONS', 'MESSAGES']) {
      expect(find.text(h), findsOneWidget);
    }
    expect(t.takeException(), isNull);
  });

  testWidgets('renders at 140% text size in dark mode without overflow', (t) async {
    await pump(t, scale: Settings.maxScale, b: Brightness.dark);
    expect(t.takeException(), isNull);
  });

  testWidgets('theme segmented control persists the choice', (t) async {
    await pump(t);
    await t.tap(find.text('Dark'));
    await t.pumpAndSettle();
    expect(state.settings.theme, ThemePref.dark);
    expect(Settings.fromJson(db.getKv('settings')).theme, ThemePref.dark);
  });

  testWidgets('swipe dropdown changes the primary left action', (t) async {
    await pump(t);
    await t.tap(find.text('Swipe left (primary)'));
    await t.pumpAndSettle();
    await t.tap(find.text('Archive').last);
    await t.pumpAndSettle();
    expect(state.settings.swipeLeftPrimary, SwipeKind.archive);
  });

  testWidgets('desktop section toggles persist', (t) async {
    await pump(t);
    expect(find.text('DESKTOP'), findsOneWidget);
    expect(state.settings.keepInTray, isTrue);
    expect(state.settings.startOnLogin, isFalse);
    await t.tap(find.byType(CupertinoSwitch).at(_switchIndex(t, 'Start on login')));
    await t.pump();
    expect(state.settings.startOnLogin, isTrue);
    expect(AppState(Kcore.instance, db, hasSession: false, dataDir: dir.path).settings.startOnLogin, isTrue);
  });

  testWidgets('the phone\'s RCS settings are shown, and typing indicators follow them', (t) async {
    final calls = <(String, Map<String, dynamic>)>[];
    final core = _RecordingCore(calls);
    state = AppState(core, db, hasSession: true, dataDir: dir.path);
    await pump(t);
    expect(find.text('RCS CHATS'), findsNothing, reason: 'nothing to show until the phone reports them');

    // The phone reports: read receipts on, typing indicators off.
    core.ctrl.add({
      'kind': 'settings',
      'settings': {'hasRcs': true, 'rcsEnabled': true, 'sendReadReceipts': true, 'showTypingIndicators': false},
    });
    await t.pumpAndSettle();
    expect(find.text('RCS CHATS'), findsOneWidget);
    expect(find.text('On'), findsOneWidget);
    expect(find.text('Off'), findsOneWidget);
    expect(find.text('Off in Google Messages on your phone'), findsOneWidget);
    final sw = t.widget<CupertinoSwitch>(find.byKey(const ValueKey('typing-switch')));
    expect((sw.value, sw.onChanged), (false, null));
    state.setTyping('c', true);
    expect(calls.where((c) => c.$1 == 'setTyping'), isEmpty, reason: 'the phone has typing indicators off');

    // Remembered for the next start, before the phone has reported again.
    final next = AppState(core, db, hasSession: true, dataDir: dir.path);
    expect((next.phoneReadReceipts, next.phoneTypingIndicators), (true, false));

    // Turned back on in Google Messages: kMessage's own switch applies again.
    core.ctrl.add({
      'kind': 'settings',
      'settings': {'hasRcs': true, 'sendReadReceipts': true, 'showTypingIndicators': true},
    });
    await t.pumpAndSettle();
    expect(t.widget<CupertinoSwitch>(find.byKey(const ValueKey('typing-switch'))).onChanged, isNotNull);
    state.setTyping('c', true);
    expect(calls.where((c) => c.$1 == 'setTyping'), hasLength(1));

    // A settings message without the RCS part changes nothing.
    core.ctrl.add({'kind': 'settings', 'settings': {'hasRcs': false}});
    await t.pumpAndSettle();
    expect(state.phoneTypingIndicators, isTrue);
  });
}

/// Index of the switch in the row titled [title].
int _switchIndex(WidgetTester t, String title) {
  final row = find.ancestor(of: find.text(title), matching: find.byType(CupertinoListTile));
  final target = find.descendant(of: row, matching: find.byType(CupertinoSwitch)).evaluate().single;
  return find.byType(CupertinoSwitch).evaluate().toList().indexOf(target);
}

class _RecordingCore extends Kcore {
  _RecordingCore(this.calls) : super.forTesting();
  final List<(String, Map<String, dynamic>)> calls;
  final ctrl = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add((method, params));
    return null;
  }
}
