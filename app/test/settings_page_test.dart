// The Settings page: every section draws, choices are saved, and the
// phone's own RCS switches are followed.
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/classic/settings_page.dart';

import 'support/harness.dart' hide ChatList;

void main() {
  Future<World> pump(WidgetTester t, {World? w, double scale = 1}) async {
    w ??= World();
    await pumpClassic(t, w, const SettingsPage(), size: const Size(1200, 3200), textScale: scale);
    await t.pumpAndSettle();
    return w;
  }

  /// The switch in the row titled [title].
  Finder switchOf(String title) => find.descendant(
      of: find.ancestor(of: find.text(title), matching: find.byType(CupertinoListTile)), matching: find.byType(CupertinoSwitch));

  testWidgets('every section draws without overflow, also at the largest text size', (t) async {
    await pump(t);
    for (final h in ['APPEARANCE', 'SWIPE ACTIONS', 'NOTIFICATIONS', 'MESSAGES', 'DESKTOP', 'SEARCH', 'UPDATES', 'ACCOUNT']) {
      expect(find.text(h), findsOneWidget, reason: h);
    }
    expect(t.takeException(), isNull);
    await pump(t, scale: Settings.maxScale);
    expect(t.takeException(), isNull);
  });

  testWidgets('the theme choice is saved with the UI\'s preferences', (t) async {
    final w = await pump(t);
    await t.tap(find.text('Dark'));
    await t.pumpAndSettle();
    expect(w.app.settings.value.theme, ThemePref.dark);
    expect(Settings.fromJson(w.uiPrefs).theme, ThemePref.dark);
    expect(jsonDecode(w.uiPrefs), isNot(contains('notifications')), reason: 'what the engine acts on is the engine\'s to keep');
  });

  testWidgets('a swipe action can be changed', (t) async {
    final w = await pump(t);
    await t.tap(find.text('Swipe left (primary)'));
    await t.pumpAndSettle();
    await t.tap(find.text('Archive').last);
    await t.pumpAndSettle();
    expect(w.app.settings.value.swipeLeftPrimary, SwipeKind.archive);
  });

  testWidgets('what the engine acts on goes to the engine', (t) async {
    final w = await pump(t);
    expect(w.settings.notifications, isTrue);
    await t.tap(switchOf('Notifications'));
    await t.pump();
    expect(w.settings.notifications, isFalse);
    await t.tap(switchOf('Download message history'));
    await t.pump();
    expect(w.settings.downloadHistory, isFalse);
  });

  testWidgets('desktop switches are saved', (t) async {
    final w = await pump(t);
    expect((w.app.settings.value.keepInTray, w.app.settings.value.startOnLogin), (true, false));
    await t.tap(switchOf('Start on login'));
    await t.pump();
    expect(Settings.fromJson(w.uiPrefs).startOnLogin, isTrue);
  });

  testWidgets('the phone\'s RCS settings are shown, and typing indicators follow them', (t) async {
    final w = await pump(t);
    expect(find.text('RCS CHATS'), findsNothing, reason: 'nothing to show until the phone reports them');

    w.phone = PhoneSettings(sendReadReceipts: true, showTypingIndicators: false);
    w.f.markDirty(['status']);
    await t.pumpAndSettle();
    expect(find.text('RCS CHATS'), findsOneWidget);
    expect(find.text('Off in Google Messages on your phone'), findsOneWidget);
    final sw = t.widget<CupertinoSwitch>(find.byKey(const ValueKey('typing-switch')));
    expect((sw.value, sw.onChanged), (false, null));

    // Turned back on in Google Messages: kMessage's own switch applies again.
    w.phone = PhoneSettings(sendReadReceipts: true, showTypingIndicators: true);
    w.f.markDirty(['status']);
    await t.pumpAndSettle();
    expect(t.widget<CupertinoSwitch>(find.byKey(const ValueKey('typing-switch'))).onChanged, isNotNull);
  });

  testWidgets('updates: the version shows, and automatic checks can be turned off', (t) async {
    final w = await pump(t);
    expect(find.byKey(const ValueKey('update-version')), findsOneWidget);
    expect(find.byKey(const ValueKey('update-check')), findsOneWidget);
    final before = w.settings.checkForUpdates;
    await t.tap(switchOf('Check for updates automatically'));
    await t.pump();
    expect(w.settings.checkForUpdates, !before);
  });
}
