// Desktop integration: tray icon (with an unread dot), closing the window
// hides it to the tray so notifications keep arriving, and start-on-login
// (an XDG autostart entry on Linux, the Run key on Windows, via nativeapi).
// Everything here is best-effort: a desktop without a tray simply keeps the
// normal close behaviour.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:nativeapi/nativeapi.dart' show LaunchAtLogin;
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../stores/app.dart';

/// Launch argument used by the autostart entry: start hidden in the tray.
const hiddenArg = '--hidden';

class DesktopShell {
  DesktopShell._(this.app, this.installed);
  final App app;

  /// This copy is the user's kMessage, not the test build or a copy run on
  /// a data folder of its own (KMESSAGE_DATA_DIR): only then may it make
  /// itself the launcher's and the login item's kMessage.
  final bool installed;
  Window? _window;
  TrayIcon? _tray;
  Menu? _menu;
  bool _unreadShown = false;
  bool _quitting = false;

  static DesktopShell? instance;

  /// Sets up the tray and window handling. With [startHidden] (launched at
  /// login) the window is hidden right away, if the tray is available.
  static DesktopShell? init(App app, {bool startHidden = false, bool installed = true}) {
    if (!(Platform.isLinux || Platform.isWindows)) return null;
    final shell = DesktopShell._(app, installed);
    try {
      shell._setUpWindow();
      shell._setUpTray();
    } catch (e) {
      debugPrint('desktop shell unavailable: $e');
    }
    shell.applyStartOnLogin();
    if (Platform.isLinux && installed) installLinuxDesktopEntry();
    app.connection.addListener(shell._onState);
    shell._onState();
    if (startHidden && shell.trayShown && app.settings.value.keepInTray) shell.hide();
    return instance = shell;
  }

  void _setUpWindow() {
    _window = WindowManager.instance.getCurrent();
    _window?.addListener((event) {
      if (event is WindowCloseRequestedEvent && !_quitting && app.settings.value.keepInTray && trayShown) {
        event.request.cancel();
        hide();
      }
    });
  }

  void _setUpTray() {
    final tray = TrayIcon.create();
    if (tray == null) return;
    tray.icon = ImageAsset.fromAsset('assets/tray.png');
    tray.setTooltip('kMessage');
    final menu = Menu.create()!;
    MenuItem item(String label, VoidCallback onClick) {
      final i = MenuItem.createWithLabelAndType(label, MenuItemType.normal)!;
      i.addListener((e) {
        if (e is MenuItemClickedEvent) onClick();
      });
      menu.addItem(i);
      return i;
    }

    item('Show kMessage', show);
    menu.addSeparator();
    item('Quit', quit);
    tray.setContextMenu(menu);
    tray.setContextMenuTrigger(ContextMenuTrigger.rightClicked);
    tray.addListener((e) {
      if (e is TrayIconClickedEvent || e is TrayIconDoubleClickedEvent) show(); // not sent on Linux
    });
    tray.setVisible(true);
    _tray = tray;
    _menu = menu;
  }

  /// Whether the tray icon is actually on screen. On Linux the icon needs a
  /// StatusNotifier host: stock GNOME has none unless the AppIndicator
  /// extension is on. Without one, hiding the window would leave no way back,
  /// so closing quits as usual. Checked each time, so turning the extension
  /// on later works without a restart.
  bool get trayShown => _tray != null && (!Platform.isLinux || linuxTrayHostRunning());

  static (DateTime, bool)? _hostCheck;

  /// Cached for a few seconds: the settings page asks on every rebuild.
  static bool linuxTrayHostRunning() {
    final c = _hostCheck;
    if (c != null && DateTime.now().difference(c.$1) < const Duration(seconds: 5)) return c.$2;
    final r = _queryTrayHost();
    _hostCheck = (DateTime.now(), r);
    return r;
  }

  static bool _queryTrayHost() {
    try {
      final r = Process.runSync('gdbus', [
        'call', '--session', '--dest', 'org.freedesktop.DBus', '--object-path', '/org/freedesktop/DBus', //
        '--method', 'org.freedesktop.DBus.NameHasOwner', 'org.kde.StatusNotifierWatcher',
      ]);
      return r.exitCode == 0 && '${r.stdout}'.contains('true');
    } catch (_) {
      return false; // can't tell: don't risk an invisible app
    }
  }

  /// Unread chats that aren't muted (the engine counts them).
  int _unreadCount() => app.connection.unreadChats;

  void _onState() {
    final tray = _tray;
    if (tray == null) return;
    final n = _unreadCount();
    tray.setTooltip(n == 0 ? 'kMessage' : 'kMessage — $n unread');
    if ((n > 0) != _unreadShown) {
      _unreadShown = n > 0;
      tray.icon = ImageAsset.fromAsset(_unreadShown ? 'assets/tray_unread.png' : 'assets/tray.png');
    }
  }

  void show() {
    _window
      ?..show()
      ..focus();
    app.nav.setFocused(true);
  }

  void hide() {
    _window?.hide();
    app.nav.setFocused(false); // notify even for the open chat while hidden
  }

  Future<void> quit() async {
    _quitting = true;
    try {
      // Stops the engine cleanly: what is waiting to be sent is on disk.
      await app.engine.shutdown().timeout(const Duration(seconds: 5));
    } catch (_) {}
    _tray?.setVisible(false);
    _tray?.dispose();
    _menu?.dispose();
    exit(0);
  }

  /// Writes ~/.local/share/applications/com.knagpal.kmessage.desktop so the
  /// dock can match the window (WM_CLASS com.knagpal.kmessage) to an app:
  /// without it GNOME's dock shows nothing, and there is no launcher to pin or
  /// find in the app grid. Release builds only, so a `flutter run` session
  /// doesn't point the launcher at a debug bundle.
  static void installLinuxDesktopEntry() {
    if (!kReleaseMode) return;
    try {
      final home = Platform.environment['HOME'];
      if (home == null) return;
      final dataHome = Platform.environment['XDG_DATA_HOME'] ?? '$home/.local/share';
      final exe = Platform.resolvedExecutable;
      final icon = '${File(exe).parent.path}/data/flutter_assets/assets/tray.png';
      final entry = '[Desktop Entry]\n'
          'Type=Application\n'
          'Name=kMessage\n'
          'Comment=Google Messages on the desktop\n'
          'Exec="$exe"\n'
          'Icon=$icon\n'
          'StartupWMClass=com.knagpal.kmessage\n'
          'Categories=Network;Chat;InstantMessaging;\n'
          'Terminal=false\n';
      // The entry from before the app ID changed, which would list kMessage twice.
      final old = File('$dataHome/applications/dev.kmessage.kmessage.desktop');
      if (old.existsSync()) old.deleteSync();
      final f = File('$dataHome/applications/com.knagpal.kmessage.desktop');
      if (f.existsSync() && f.readAsStringSync() == entry) return;
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(entry);
    } catch (e) {
      debugPrint('desktop entry unavailable: $e');
    }
  }

  /// Adds or removes the login autostart entry to match the setting.
  void applyStartOnLogin() {
    if (!installed) return;
    try {
      if (!LaunchAtLogin.isSupported()) return;
      final l = LaunchAtLogin.createWithIdAndDisplayName('kmessage', 'kMessage');
      if (l == null) return;
      if (app.settings.value.startOnLogin) {
        l.setProgram(Platform.resolvedExecutable, const [hiddenArg]);
        if (!l.isEnabled || l.executablePath != Platform.resolvedExecutable) l.enable();
      } else if (l.isEnabled) {
        l.disable();
      }
      l.dispose();
    } catch (e) {
      debugPrint('start on login unavailable: $e');
    }
  }
}
