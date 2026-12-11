import 'dart:convert';
import 'dart:io';

/// Actions that can be bound to chat-row swipes.
enum SwipeKind {
  none('None'),
  read('Read / Unread'),
  pin('Pin / Unpin'),
  mute('Hide Alerts'),
  archive('Archive'),
  delete('Delete');

  const SwipeKind(this.label);
  final String label;

  static SwipeKind parse(Object? s) => values.firstWhere((v) => v.name == s, orElse: () => none);
}

enum ThemePref { system, light, dark }

/// User preferences, persisted as JSON in the local kv table.
class Settings {
  const Settings({
    this.theme = ThemePref.system,
    this.fontFamily,
    this.fontScale = 1.0,
    this.swipeRight = SwipeKind.read,
    this.swipeLeftPrimary = SwipeKind.delete,
    this.swipeLeftSecondary = SwipeKind.mute,
    this.fullSwipe = true,
    this.enterToSend = true,
    this.autoCapitalize = true,
    this.sendTypingIndicators = true,
    this.backfill = true,
    this.keepInTray = true,
    this.startOnLogin = false,
    this.notifications = true,
    this.notificationPreview = true,
    this.notificationSound = true,
    this.notifyWhenFocused = false,
  });

  final ThemePref theme;
  final String? fontFamily; // null = system default
  final double fontScale;
  final SwipeKind swipeRight;
  final SwipeKind swipeLeftPrimary; // full-swipe action
  final SwipeKind swipeLeftSecondary;
  final bool fullSwipe;
  final bool enterToSend;

  /// Start each sentence with a capital letter in the message boxes.
  final bool autoCapitalize;
  final bool sendTypingIndicators;

  /// Download full message history in the background (powers search).
  final bool backfill;

  /// Closing the window hides it to the tray (keeps notifications coming).
  final bool keepInTray;

  /// Launch (hidden in the tray) when you log in.
  final bool startOnLogin;
  final bool notifications;
  final bool notificationPreview; // show message text in the notification
  final bool notificationSound;
  final bool notifyWhenFocused; // also notify for the chat you're looking at

  static const minScale = 0.85;
  static const maxScale = 1.4;

  Settings copyWith({
    ThemePref? theme,
    String? Function()? fontFamily,
    double? fontScale,
    SwipeKind? swipeRight,
    SwipeKind? swipeLeftPrimary,
    SwipeKind? swipeLeftSecondary,
    bool? fullSwipe,
    bool? enterToSend,
    bool? autoCapitalize,
    bool? sendTypingIndicators,
    bool? backfill,
    bool? keepInTray,
    bool? startOnLogin,
    bool? notifications,
    bool? notificationPreview,
    bool? notificationSound,
    bool? notifyWhenFocused,
  }) =>
      Settings(
        theme: theme ?? this.theme,
        fontFamily: fontFamily != null ? fontFamily() : this.fontFamily,
        fontScale: fontScale ?? this.fontScale,
        swipeRight: swipeRight ?? this.swipeRight,
        swipeLeftPrimary: swipeLeftPrimary ?? this.swipeLeftPrimary,
        swipeLeftSecondary: swipeLeftSecondary ?? this.swipeLeftSecondary,
        fullSwipe: fullSwipe ?? this.fullSwipe,
        enterToSend: enterToSend ?? this.enterToSend,
        autoCapitalize: autoCapitalize ?? this.autoCapitalize,
        sendTypingIndicators: sendTypingIndicators ?? this.sendTypingIndicators,
        backfill: backfill ?? this.backfill,
        keepInTray: keepInTray ?? this.keepInTray,
        startOnLogin: startOnLogin ?? this.startOnLogin,
        notifications: notifications ?? this.notifications,
        notificationPreview: notificationPreview ?? this.notificationPreview,
        notificationSound: notificationSound ?? this.notificationSound,
        notifyWhenFocused: notifyWhenFocused ?? this.notifyWhenFocused,
      );

  Map<String, dynamic> toJson() => {
        'theme': theme.name,
        'fontFamily': fontFamily,
        'fontScale': fontScale,
        'swipeRight': swipeRight.name,
        'swipeLeftPrimary': swipeLeftPrimary.name,
        'swipeLeftSecondary': swipeLeftSecondary.name,
        'fullSwipe': fullSwipe,
        'enterToSend': enterToSend,
        'autoCapitalize': autoCapitalize,
        'sendTypingIndicators': sendTypingIndicators,
        'backfill': backfill,
        'keepInTray': keepInTray,
        'startOnLogin': startOnLogin,
        'notifications': notifications,
        'notificationPreview': notificationPreview,
        'notificationSound': notificationSound,
        'notifyWhenFocused': notifyWhenFocused,
      };

  static Settings fromJson(String? raw) {
    if (raw == null) return const Settings();
    final j = jsonDecode(raw) as Map<String, dynamic>;
    const d = Settings();
    return Settings(
      theme: ThemePref.values.firstWhere((v) => v.name == j['theme'], orElse: () => d.theme),
      fontFamily: j['fontFamily'] as String?,
      fontScale: ((j['fontScale'] as num?)?.toDouble() ?? d.fontScale).clamp(minScale, maxScale),
      swipeRight: j.containsKey('swipeRight') ? SwipeKind.parse(j['swipeRight']) : d.swipeRight,
      swipeLeftPrimary: j.containsKey('swipeLeftPrimary') ? SwipeKind.parse(j['swipeLeftPrimary']) : d.swipeLeftPrimary,
      swipeLeftSecondary:
          j.containsKey('swipeLeftSecondary') ? SwipeKind.parse(j['swipeLeftSecondary']) : d.swipeLeftSecondary,
      fullSwipe: j['fullSwipe'] as bool? ?? d.fullSwipe,
      enterToSend: j['enterToSend'] as bool? ?? d.enterToSend,
      autoCapitalize: j['autoCapitalize'] as bool? ?? d.autoCapitalize,
      sendTypingIndicators: j['sendTypingIndicators'] as bool? ?? d.sendTypingIndicators,
      backfill: j['backfill'] as bool? ?? d.backfill,
      keepInTray: j['keepInTray'] as bool? ?? d.keepInTray,
      startOnLogin: j['startOnLogin'] as bool? ?? d.startOnLogin,
      notifications: j['notifications'] as bool? ?? d.notifications,
      notificationPreview: j['notificationPreview'] as bool? ?? d.notificationPreview,
      notificationSound: j['notificationSound'] as bool? ?? d.notificationSound,
      notifyWhenFocused: j['notifyWhenFocused'] as bool? ?? d.notifyWhenFocused,
    );
  }
}

/// Font families offered in Settings. Flutter silently falls back when a
/// family isn't installed, so on Linux the list is filtered with fc-list.
const _candidateFonts = [
  'Inter', 'Roboto', 'Noto Sans', 'Open Sans', 'Lato', 'Source Sans 3', 'Ubuntu', 'Cantarell',
  'DejaVu Sans', 'Fira Sans', 'IBM Plex Sans', 'Liberation Sans', 'Clear Sans', 'Comfortaa', 'Nunito',
  'SF Pro Text', 'Helvetica Neue', 'Arial', 'Verdana', 'Segoe UI', 'Calibri', 'Tahoma',
];
const _windowsFonts = ['Segoe UI', 'Arial', 'Calibri', 'Verdana', 'Tahoma', 'Georgia', 'Trebuchet MS'];

Future<List<String>> availableFonts() async {
  if (Platform.isWindows) return _windowsFonts;
  try {
    final res = await Process.run('fc-list', [':', 'family']);
    if (res.exitCode != 0) return const [];
    final installed = <String>{
      for (final line in (res.stdout as String).split('\n'))
        for (final name in line.split(',')) name.trim(),
    };
    return [for (final f in _candidateFonts) if (installed.contains(f)) f];
  } catch (_) {
    return const [];
  }
}
