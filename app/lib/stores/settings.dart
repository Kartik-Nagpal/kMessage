// The user's preferences. The widgets see one Settings object, as before.
// Underneath, what the engine acts on (notifications, typing indicators,
// history download, updates) is stored as the engine's own settings, and
// the rest (theme, fonts, swipes, …) as the UI's preferences, which the
// engine keeps as a document it never looks inside.
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core_bridge/engine.dart';
import 'settings_model.dart';

export 'settings_model.dart';

class SettingsStore extends ChangeNotifier {
  SettingsStore(this.engine);

  final Engine engine;
  Settings value = const Settings();
  EngineSettings _engine = EngineSettings();

  /// What only the engine's settings hold (updates), for the Settings page.
  EngineSettings get engineSettings => _engine;

  void refresh() {
    try {
      _engine = engine.settingsSync();
      final ui = engine.uiPrefsSync().json;
      value = Settings.fromJson(ui.isEmpty ? null : ui).copyWith(
        notifications: _engine.notifications,
        notificationPreview: _engine.notificationPreview,
        notificationSound: _engine.notificationSound,
        notifyWhenFocused: _engine.notifyWhenFocused,
        sendTypingIndicators: _engine.sendTypingIndicators,
        backfill: _engine.downloadHistory,
      );
      notifyListeners();
    } on EngineException catch (e) {
      debugPrint('settings: $e');
    }
  }

  void update(Settings next, {bool? checkForUpdates, bool? includePrereleases}) {
    value = next;
    _engine = EngineSettings(
      notifications: next.notifications,
      notificationPreview: next.notificationPreview,
      notificationSound: next.notificationSound,
      notifyWhenFocused: next.notifyWhenFocused,
      sendTypingIndicators: next.sendTypingIndicators,
      downloadHistory: next.backfill,
      checkForUpdates: checkForUpdates ?? _engine.checkForUpdates,
      includePrereleases: includePrereleases ?? _engine.includePrereleases,
    );
    notifyListeners();
    final ui = next.toJson()
      ..removeWhere((k, _) => const {
            'notifications',
            'notificationPreview',
            'notificationSound',
            'notifyWhenFocused',
            'sendTypingIndicators',
            'backfill',
          }.contains(k));
    engine.setSettings(_engine).catchError((Object e) => debugPrint('settings: \$e'));
    engine.setUIPrefs(UIPrefs(json: jsonEncode(ui))).catchError((Object e) => debugPrint('settings: $e'));
  }
}
