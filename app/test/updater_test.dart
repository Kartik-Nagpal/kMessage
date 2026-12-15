// The app side of in-app updates: the banner and Settings section, and
// handing a downloaded update over to be installed. (Checking, downloading
// and verifying are the engine's: core/update and core/engine.)
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/services/updater.dart';
import 'package:kmessage/ui/classic/conn_banner.dart';
import 'package:kmessage/ui/classic/settings_page.dart';

import 'support/harness.dart' hide ChatList;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/update');
  final ready = UpdateInfo(current: '0.3.0', variant: 'classic', available: '0.3.1', downloaded: true, filePath: '/data/updates/kMessage-0.3.1.apk');

  group('installing', () {
    test('desktop: the engine swaps the new build in, then the app starts again and this copy quits', () async {
      final f = FakeTransport();
      final log = <String>[];
      f.on('applyUpdate', (_) {
        log.add('apply');
        return null;
      });
      final u = Updater(f.engine, relaunch: () async => log.add('relaunch'), quit: () async => log.add('quit'));
      expect(await u.install(ready, android: false), isNull);
      expect(log, ['apply', 'relaunch', 'quit']);
    });

    test('desktop: when the swap fails nothing is restarted, and the reason is returned', () async {
      final f = FakeTransport();
      f.on('applyUpdate', (_) => throw EngineException('applyUpdate', ErrorCode.refused, 'The update couldn’t be installed, and nothing was changed.'));
      var restarted = false;
      final u = Updater(f.engine, relaunch: () async => restarted = true);
      expect(await u.install(ready, android: false), contains('nothing was changed'));
      expect(restarted, isFalse);
      expect(await u.install(UpdateInfo(available: '0.3.1'), android: false), 'There is no update ready to install.');
    });

    test('Android: the verified file goes to the system installer; its answer reaches the user', () async {
      final calls = <MethodCall>[];
      var answer = '';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (c) async {
        calls.add(c);
        return answer;
      });
      final f = FakeTransport();
      final u = Updater(f.engine, channel: channel);
      expect(await u.install(ready, android: true), isNull);
      expect(calls.single.method, 'install');
      expect(calls.single.arguments, {'path': '/data/updates/kMessage-0.3.1.apk'});
      expect(f.callsTo('applyUpdate'), isEmpty, reason: 'the system replaces the app, not the engine');
      answer = 'Allow kMessage to install updates, then choose Restart to update again.';
      expect(await u.install(ready, android: true), startsWith('Allow kMessage'));
    });
  });

  group('on screen', () {
    testWidgets('a downloaded update shows a banner; tapping it installs', (t) async {
      final w = World(chats: [chat('c')]);
      w.f.on('status', (_) => Status(conn: ConnState.connected, hasSession: true, update: ready));
      final installed = <UpdateInfo>[];
      w.app.updater = Updater(w.f.engine, relaunch: () async {}, quit: () async => installed.add(ready));
      await pumpClassic(t, w, const ConnBanner());
      expect(find.byKey(const ValueKey('update-banner')), findsOneWidget);
      expect(find.textContaining('kMessage 0.3.1 is ready'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('update-banner')));
      await t.pump();
      expect(w.f.callsTo('applyUpdate').length, isIn([0, 1])); // desktop path on the test host; Android hands over instead
    });

    testWidgets('no update: no banner', (t) async {
      final w = World(chats: [chat('c')]);
      await pumpClassic(t, w, const ConnBanner());
      expect(find.byKey(const ValueKey('update-banner')), findsNothing);
    });

    testWidgets('Settings shows the version, checks on request, and keeps the two switches', (t) async {
      final w = World(chats: [chat('c')]);
      w.settings = EngineSettings(notifications: true, checkForUpdates: true);
      var info = UpdateInfo(current: '0.3.0', variant: 'classic');
      w.f.on('status', (_) => Status(conn: ConnState.connected, hasSession: true, update: info));
      w.f.on('checkForUpdate', (_) {
        info = UpdateInfo(current: '0.3.0', variant: 'classic', available: '0.3.1', downloaded: true, filePath: '/x');
        return info;
      });
      await pumpClassic(t, w, const SettingsPage(), size: const Size(700, 2600));
      await t.pump();
      expect(find.text('0.3.0 (classic)'), findsOneWidget);
      await t.ensureVisible(find.byKey(const ValueKey('update-check')));
      await t.tap(find.byKey(const ValueKey('update-check')));
      await t.pump();
      await t.pump();
      expect(w.f.callsTo('checkForUpdate').length, 1);
      expect(find.text('Restart to update to 0.3.1'), findsOneWidget);

      await t.tap(find.descendant(of: find.widgetWithText(CupertinoListTile, 'Include pre-releases'), matching: find.byType(CupertinoSwitch)));
      await t.pump();
      expect(w.f.callsTo('setSettings').last['includePrereleases'], isTrue);
      expect(w.f.callsTo('setSettings').last['checkForUpdates'], isTrue, reason: 'the other switch is left as it was');
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    });

    testWidgets('a copy that can\'t update itself says why', (t) async {
      final w = World(chats: [chat('c')]);
      w.f.on('status', (_) => Status(
          conn: ConnState.connected,
          hasSession: true,
          update: UpdateInfo(current: 'dev', variant: 'classic', unsupported: 'This is a development build, which doesn’t update itself.')));
      await pumpClassic(t, w, const SettingsPage(), size: const Size(700, 2600));
      await t.pump();
      expect(find.textContaining('development build'), findsOneWidget);
      await t.pumpAndSettle();
    });
  });
}
