import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show kDebugMode;

import '../../services/android_bridge.dart';
import '../../services/desktop_shell.dart';
import 'scope.dart';
import 'context_menu.dart';
import 'theme.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  List<String> _fonts = const [];

  @override
  void initState() {
    super.initState();
    availableFonts().then((f) {
      if (mounted) setState(() => _fonts = f);
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    final st = s.settings;
    void set(Settings next) => s.updateSettings(next);

    Widget sw(bool v, ValueChanged<bool> f) => CupertinoSwitch(value: v, onChanged: f);

    return CupertinoPageScaffold(
      backgroundColor: CupertinoColors.systemGroupedBackground.resolveFrom(context),
      navigationBar: const CupertinoNavigationBar(middle: Text('Settings')),
      child: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              children: [
                CupertinoListSection.insetGrouped(
                  header: const Text('APPEARANCE'),
                  children: [
                    CupertinoListTile(
                      title: const Text('Theme'),
                      trailing: CupertinoSlidingSegmentedControl<ThemePref>(
                        groupValue: st.theme,
                        onValueChanged: (v) => set(st.copyWith(theme: v)),
                        children: const {
                          ThemePref.system: Text('System'),
                          ThemePref.light: Text('Light'),
                          ThemePref.dark: Text('Dark'),
                        },
                      ),
                    ),
                    _DropdownTile<String?>(
                      title: 'Font',
                      value: st.fontFamily,
                      label: (f) => f ?? 'System default',
                      options: [null, ..._fonts],
                      itemStyle: (f) => TextStyle(fontFamily: f),
                      onChanged: (f) => set(st.copyWith(fontFamily: () => f)),
                    ),
                    CupertinoListTile(
                      title: const Text('Text size'),
                      additionalInfo: Text('${(st.fontScale * 100).round()}%'),
                      trailing: SizedBox(
                        width: 200,
                        child: CupertinoSlider(
                          value: st.fontScale,
                          min: Settings.minScale,
                          max: Settings.maxScale,
                          divisions: 11,
                          onChanged: (v) => set(st.copyWith(fontScale: v)),
                        ),
                      ),
                    ),
                  ],
                ),
                CupertinoListSection.insetGrouped(
                  header: const Text('SWIPE ACTIONS'),
                  footer: const Text('The first left-swipe action fires on a full swipe. '
                      'Archived chats are under the archive button next to Settings.'),
                  children: [
                    _DropdownTile<SwipeKind>(
                      title: 'Swipe right',
                      value: st.swipeRight,
                      label: (k) => k.label,
                      options: SwipeKind.values,
                      onChanged: (k) => set(st.copyWith(swipeRight: k)),
                    ),
                    _DropdownTile<SwipeKind>(
                      title: 'Swipe left (primary)',
                      value: st.swipeLeftPrimary,
                      label: (k) => k.label,
                      options: SwipeKind.values,
                      onChanged: (k) => set(st.copyWith(swipeLeftPrimary: k)),
                    ),
                    _DropdownTile<SwipeKind>(
                      title: 'Swipe left (secondary)',
                      value: st.swipeLeftSecondary,
                      label: (k) => k.label,
                      options: SwipeKind.values,
                      onChanged: (k) => set(st.copyWith(swipeLeftSecondary: k)),
                    ),
                    CupertinoListTile(
                      title: const Text('Full swipe triggers action'),
                      trailing: sw(st.fullSwipe, (v) => set(st.copyWith(fullSwipe: v))),
                    ),
                  ],
                ),
                CupertinoListSection.insetGrouped(
                  header: const Text('NOTIFICATIONS'),
                  footer: const Text('Muted (Hide Alerts) chats never notify.'),
                  children: [
                    CupertinoListTile(
                      title: const Text('Notifications'),
                      trailing: sw(st.notifications, (v) => set(st.copyWith(notifications: v))),
                    ),
                    CupertinoListTile(
                      title: const Text('Show message preview'),
                      trailing: sw(st.notificationPreview,
                          st.notifications ? (v) => set(st.copyWith(notificationPreview: v)) : (_) {}),
                    ),
                    CupertinoListTile(
                      title: const Text('Sound'),
                      trailing: sw(st.notificationSound,
                          st.notifications ? (v) => set(st.copyWith(notificationSound: v)) : (_) {}),
                    ),
                    CupertinoListTile(
                      title: const Text('Notify for the open chat'),
                      subtitle: const Text('Even while the window is focused'),
                      trailing: sw(st.notifyWhenFocused,
                          st.notifications ? (v) => set(st.copyWith(notifyWhenFocused: v)) : (_) {}),
                    ),
                  ],
                ),
                CupertinoListSection.insetGrouped(
                  header: const Text('MESSAGES'),
                  children: [
                    CupertinoListTile(
                      title: const Text('Enter sends message'),
                      subtitle: Text(st.enterToSend ? 'Shift+Enter for a new line' : 'Ctrl+Enter sends'),
                      trailing: sw(st.enterToSend, (v) => set(st.copyWith(enterToSend: v))),
                    ),
                    CupertinoListTile(
                      title: const Text('Capitalize sentences'),
                      subtitle: const Text('Start each sentence with a capital letter'),
                      trailing: sw(st.autoCapitalize, (v) => set(st.copyWith(autoCapitalize: v))),
                    ),
                    CupertinoListTile(
                      title: const Text('Send typing indicators'),
                      subtitle: Text(s.phoneTypingIndicators == false
                          ? 'Off in Google Messages on your phone'
                          : 'RCS chats only'),
                      trailing: s.phoneTypingIndicators == false
                          ? const CupertinoSwitch(key: ValueKey('typing-switch'), value: false, onChanged: null)
                          : CupertinoSwitch(
                              key: const ValueKey('typing-switch'),
                              value: st.sendTypingIndicators,
                              onChanged: (v) => set(st.copyWith(sendTypingIndicators: v))),
                    ),
                  ],
                ),
                if (s.phoneReadReceipts != null)
                  CupertinoListSection.insetGrouped(
                    header: const Text('RCS CHATS'),
                    footer: const Text('Set in Google Messages on your phone (Settings → RCS chats). '
                        'kMessage follows them and can’t change them.'),
                    children: [
                      CupertinoListTile(
                        title: const Text('Send read receipts'),
                        additionalInfo: Text(s.phoneReadReceipts! ? 'On' : 'Off'),
                      ),
                      CupertinoListTile(
                        title: const Text('Show typing indicators'),
                        additionalInfo: Text(s.phoneTypingIndicators! ? 'On' : 'Off'),
                      ),
                    ],
                  ),
                if (Platform.isAndroid) const AndroidSection() else CupertinoListSection.insetGrouped(
                  header: const Text('DESKTOP'),
                  footer: DesktopShell.instance == null || DesktopShell.instance!.trayShown
                      ? null
                      : const Text('No tray found, so closing the window quits kMessage. On Ubuntu, turn on '
                          '"Ubuntu AppIndicators" in the Extensions app to get the tray icon.'),
                  children: [
                    CupertinoListTile(
                      title: const Text('Keep running in tray'),
                      subtitle: const Text('Closing the window hides it; notifications keep coming'),
                      trailing: sw(st.keepInTray, (v) => set(st.copyWith(keepInTray: v))),
                    ),
                    CupertinoListTile(
                      title: const Text('Start on login'),
                      subtitle: const Text('Opens hidden in the tray'),
                      trailing: sw(st.startOnLogin, (v) {
                        set(st.copyWith(startOnLogin: v));
                        DesktopShell.instance?.applyStartOnLogin();
                      }),
                    ),
                  ],
                ),
                CupertinoListSection.insetGrouped(
                  header: const Text('SEARCH'),
                  footer: const Text('Google Messages has no server-side search, so kMessage downloads your '
                      'history from your phone in the background and searches it locally. '
                      'It pauses while your phone is offline and resumes where it left off.'),
                  children: [
                    CupertinoListTile(
                      title: const Text('Download message history'),
                      trailing: sw(st.backfill, (v) => set(st.copyWith(backfill: v))),
                    ),
                    Builder(builder: (context) {
                      final h = s.history;
                      final running = switch (h.phase) {
                        HistoryPhase.listing || HistoryPhase.catchingUp || HistoryPhase.recent || HistoryPhase.full => true,
                        _ => false,
                      };
                      final phase = switch (h.phase) {
                        HistoryPhase.listing => 'Listing chats',
                        HistoryPhase.catchingUp => 'Catching up',
                        HistoryPhase.recent => 'Recent history',
                        HistoryPhase.full => 'Full history',
                        _ => '',
                      };
                      final status = running
                          ? '$phase · ${h.chatsDone}/${h.chatsTotal} chats'
                          : !st.backfill
                              ? 'Off'
                              : h.waitingFor.isNotEmpty
                                  ? h.waitingFor
                                  : h.lastCompleted != null
                                      ? 'Up to date'
                                      : 'Waiting for connection';
                      return CupertinoListTile(
                        key: const ValueKey('backfill-status'),
                        title: Text('${_count(h.messagesStored)} messages on this ${Platform.isAndroid ? 'phone' : 'computer'}'),
                        subtitle: Text(status),
                        trailing: running ? const CupertinoActivityIndicator() : null,
                      );
                    }),
                  ],
                ),
                CupertinoListSection.insetGrouped(
                  header: const Text('UPDATES'),
                  footer: Text(s.update.unsupported.isNotEmpty
                      ? s.update.unsupported
                      : 'kMessage checks its GitHub releases once a day and downloads a newer version in the '
                          'background. Nothing is installed until you choose to restart.'),
                  children: [
                    CupertinoListTile(
                      key: const ValueKey('update-version'),
                      title: const Text('Version'),
                      additionalInfo: Text('${s.update.current.isEmpty ? 'dev' : s.update.current} (${s.update.variant.isEmpty ? 'classic' : s.update.variant})'),
                    ),
                    if (s.update.downloaded)
                      CupertinoListTile(
                        key: const ValueKey('update-install'),
                        title: Text('Restart to update to ${s.update.available}'),
                        trailing: const Icon(CupertinoIcons.arrow_down_circle, size: 20),
                        onTap: () => s.app.installUpdate(),
                      )
                    else
                      CupertinoListTile(
                        key: const ValueKey('update-check'),
                        title: const Text('Check Now'),
                        subtitle: s.update.available.isNotEmpty ? Text('${s.update.available} is available') : null,
                        trailing: const Icon(CupertinoIcons.chevron_forward, size: 16),
                        onTap: () => s.app.checkForUpdate(),
                      ),
                    CupertinoListTile(
                      title: const Text('Check for updates automatically'),
                      trailing: sw(s.engineSettings.checkForUpdates,
                          (v) => s.app.settings.update(st, checkForUpdates: v)),
                    ),
                    // A copy that is itself a pre-release follows them anyway.
                    if (s.update.current.contains('-'))
                      const CupertinoListTile(
                        title: Text('Include pre-releases'),
                        subtitle: Text('On: this version is a pre-release'),
                        trailing: CupertinoSwitch(value: true, onChanged: null),
                      )
                    else
                      CupertinoListTile(
                        title: const Text('Include pre-releases'),
                        trailing: sw(s.engineSettings.includePrereleases,
                            (v) => s.app.settings.update(st, includePrereleases: v)),
                      ),
                  ],
                ),
                CupertinoListSection.insetGrouped(
                  header: const Text('ACCOUNT'),
                  children: [
                    CupertinoListTile(
                      title: const Text('Connection'),
                      // One plain line. Which device has the phone's attention
                      // isn't something the user controls, so it isn't shown.
                      additionalInfo: Text(switch (s.conn) {
                        ConnState.connected || ConnState.inactive => 'Connected',
                        ConnState.connecting => 'Connecting…',
                        ConnState.phoneOffline => 'Phone not responding',
                        ConnState.error => 'Connection problem',
                        ConnState.signedOut => 'Signed out',
                        ConnState.sessionLocked => 'Sign-in locked',
                        _ => 'Disconnected',
                      }),
                    ),
                    if (s.sessionStorage.isNotEmpty)
                      CupertinoListTile(
                        key: const ValueKey('session-storage'),
                        title: const Text('Sign-in storage'),
                        subtitle: Text(s.sessionStorage == 'keyring'
                            ? (Platform.isAndroid ? 'Encrypted, key in the Android Keystore' : 'Encrypted, key in the system keyring')
                            : 'Plain file only your user can read (no keyring found)'),
                      ),
                    if (kDebugMode)
                      CupertinoListTile(
                        key: const ValueKey('simulate-sign-out'),
                        title: const Text('Simulate sign-out'),
                        subtitle: const Text('Debug builds only. Restart kMessage to undo.'),
                        trailing: const Icon(CupertinoIcons.chevron_forward, size: 16),
                        onTap: () {
                          Navigator.of(context).maybePop();
                          s.engine.simulateSignOut();
                        },
                      ),
                    CupertinoListTile(
                      title: const Text('Pins'),
                      additionalInfo: Text('${s.pinnedConversations.length} / 9'),
                    ),
                  ],
                ),
                const SizedBox(height: 24),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

String _count(int n) {
  final s = n.toString();
  final b = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) b.write(',');
    b.write(s[i]);
  }
  return b.toString();
}

/// A list row that opens a dropdown menu of options at the row.
class _DropdownTile<T> extends StatelessWidget {
  const _DropdownTile({
    required this.title,
    required this.value,
    required this.label,
    required this.options,
    required this.onChanged,
    this.itemStyle,
  });
  final String title;
  final T value;
  final String Function(T) label;
  final List<T> options;
  final ValueChanged<T> onChanged;
  final TextStyle Function(T)? itemStyle;

  @override
  Widget build(BuildContext context) {
    return Builder(builder: (tileContext) {
      return CupertinoListTile(
        title: Text(title),
        additionalInfo: Text(label(value), style: itemStyle?.call(value)),
        trailing: const Icon(CupertinoIcons.chevron_up_chevron_down, size: 16),
        onTap: () {
          final box = tileContext.findRenderObject() as RenderBox;
          final pos = box.localToGlobal(Offset(box.size.width - 240, box.size.height));
          showContextMenu(
            tileContext,
            position: pos,
            items: [
              for (final o in options)
                MenuItem(label(o), o == value ? CupertinoIcons.checkmark : const IconData(0x20), () => onChanged(o)),
            ],
          );
        },
      );
    });
  }
}

/// Small gear button for the sidebar header.
class SettingsButton extends StatelessWidget {
  const SettingsButton({super.key});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => Navigator.of(context).push(CupertinoPageRoute<void>(builder: (_) => const SettingsPage())),
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: Icon(CupertinoIcons.gear_alt, size: 22, color: KColors.secondaryText.resolveFrom(context)),
      ),
    );
  }
}

/// Android setup for notifications while kMessage is closed: notification
/// access (to be woken by Google Messages), silencing Google Messages' own
/// channel, and unrestricted battery use.
class AndroidSection extends StatefulWidget {
  const AndroidSection({super.key});

  @override
  State<AndroidSection> createState() => _AndroidSectionState();
}

class _AndroidSectionState extends State<AndroidSection> {
  bool? _access;
  bool _hide = true;
  late final AppLifecycleListener _life = AppLifecycleListener(onResume: _load); // back from system settings

  AndroidBridge? get _b => AndroidBridge.instance;

  @override
  void initState() {
    super.initState();
    _life;
    _load();
  }

  @override
  void dispose() {
    _life.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final b = _b;
    if (b == null) return;
    final access = await b.listenerEnabled();
    final hide = await b.hideGoogle();
    if (mounted) {
      setState(() {
        _access = access;
        _hide = hide;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = _b;
    return CupertinoListSection.insetGrouped(
      header: const Text('BACKGROUND NOTIFICATIONS'),
      footer: const Text('kMessage has no push of its own: when Google Messages gets a message, kMessage wakes up, '
          'fetches it and shows its own notification. Set Google Messages\' notifications to Silent (not off), '
          'so you only hear kMessage.'),
      children: [
        CupertinoListTile(
          key: const ValueKey('android-access'),
          title: const Text('Notification access'),
          subtitle: Text(_access == null ? '…' : (_access! ? 'On' : 'Off: needed to wake kMessage')),
          trailing: const CupertinoListTileChevron(),
          onTap: b?.openListenerSettings,
        ),
        CupertinoListTile(
          title: const Text("Hide Google Messages' notifications"),
          subtitle: const Text('After kMessage has fetched the message'),
          trailing: CupertinoSwitch(
            value: _hide,
            onChanged: b == null
                ? null
                : (v) {
                    setState(() => _hide = v);
                    b.setHideGoogle(v);
                  },
          ),
        ),
        CupertinoListTile(
          title: const Text('Google Messages notification settings'),
          subtitle: const Text('Set its message notifications to Silent'),
          trailing: const CupertinoListTileChevron(),
          onTap: b?.openGoogleMessagesNotifications,
        ),
        CupertinoListTile(
          title: const Text('Battery'),
          subtitle: const Text('Set to Unrestricted so wake-ups are not delayed'),
          trailing: const CupertinoListTileChevron(),
          onTap: b?.openBatterySettings,
        ),
      ],
    );
  }
}
