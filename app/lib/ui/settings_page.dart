import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';

import '../services/desktop_shell.dart';
import '../state/settings.dart';
import 'app_scope.dart';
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
    final s = AppScope.of(context);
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
                      title: const Text('Send typing indicators'),
                      subtitle: const Text('RCS chats only'),
                      trailing: sw(st.sendTypingIndicators, (v) => set(st.copyWith(sendTypingIndicators: v))),
                    ),
                  ],
                ),
                CupertinoListSection.insetGrouped(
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
                    ListenableBuilder(
                      listenable: Listenable.merge([s.backfill, s.conditions]),
                      builder: (context, _) {
                        final b = s.backfill;
                        final status = b.running
                            ? '${b.phase[0].toUpperCase()}${b.phase.substring(1)} · ${b.chatsDone}/${b.chatsTotal} chats'
                            : b.lastCompleted != null
                                ? 'Up to date'
                                : !st.backfill
                                    ? 'Off'
                                    : s.conditions.reason.isNotEmpty
                                        ? s.conditions.reason
                                        : 'Waiting for connection';
                        return CupertinoListTile(
                          key: const ValueKey('backfill-status'),
                          title: Text('${_count(b.messagesStored > 0 ? b.messagesStored : s.db.messageCount())} messages on this ${Platform.isAndroid ? 'phone' : 'computer'}'),
                          subtitle: Text(status),
                          trailing: b.running ? const CupertinoActivityIndicator() : null,
                        );
                      },
                    ),
                  ],
                ),
                CupertinoListSection.insetGrouped(
                  header: const Text('ACCOUNT'),
                  children: [
                    CupertinoListTile(
                      title: const Text('Connection'),
                      additionalInfo: Text(s.conn.name),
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
