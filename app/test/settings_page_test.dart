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
}
