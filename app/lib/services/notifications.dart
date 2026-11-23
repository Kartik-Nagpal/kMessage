import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Native notifications: DBus on Linux, toast on Windows, and on Android a
/// "Messages" channel with inline Reply and Mark as Read.
class Notifier {
  Notifier._();
  static final Notifier instance = Notifier._();

  final _plugin = FlutterLocalNotificationsPlugin();
  bool _ready = false;

  static const _replyAction = 'reply';
  static const _readAction = 'read';

  /// [onOpen] receives the conversation id when a notification is clicked;
  /// [onReply] and [onMarkRead] handle the Android notification actions.
  Future<void> init({
    required void Function(String convId) onOpen,
    void Function(String convId, String text)? onReply,
    void Function(String convId)? onMarkRead,
  }) async {
    try {
      await _plugin.initialize(
        settings: const InitializationSettings(
          android: AndroidInitializationSettings('@mipmap/ic_launcher'),
          linux: LinuxInitializationSettings(defaultActionName: 'Open'),
          windows: WindowsInitializationSettings(
            appName: 'kMessage',
            appUserModelId: 'Dev.KMessage.App',
            guid: '3f6b9a52-3c1e-4c7e-9d0a-6a2b8e1f4d17',
          ),
        ),
        onDidReceiveNotificationResponse: (r) {
          final id = r.payload;
          if (id == null || id.isEmpty) return;
          switch (r.actionId) {
            case _replyAction:
              final text = r.input?.trim() ?? '';
              if (text.isNotEmpty) onReply?.call(id, text);
            case _readAction:
              onMarkRead?.call(id);
            default:
              onOpen(id);
          }
        },
      );
      _ready = true;
    } catch (e) {
      debugPrint('notifications unavailable: $e');
    }
  }

  /// Android 13+: asks for the notification permission (needs a window, so
  /// call it once the UI is up, not from a background wake-up).
  Future<void> requestPermission() async {
    if (!Platform.isAndroid) return;
    try {
      await _plugin
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.requestNotificationsPermission();
    } catch (e) {
      debugPrint('notification permission: $e');
    }
  }

  Future<void> show({
    required String convId,
    required String title,
    required String body,
    required bool sound,
  }) async {
    if (!_ready) return;
    try {
      await _plugin.show(
        // One notification per conversation; newer messages replace older.
        id: convId.hashCode & 0x7fffffff,
        title: title,
        body: body,
        payload: convId,
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            'messages',
            'Messages',
            importance: Importance.high,
            priority: Priority.high,
            category: AndroidNotificationCategory.message,
            playSound: sound,
            actions: const [
              AndroidNotificationAction(_replyAction, 'Reply',
                  inputs: [AndroidNotificationActionInput(label: 'Message')], semanticAction: SemanticAction.reply),
              AndroidNotificationAction(_readAction, 'Mark as Read', semanticAction: SemanticAction.markAsRead),
            ],
          ),
          linux: LinuxNotificationDetails(suppressSound: !sound, category: LinuxNotificationCategory.imReceived),
          windows: WindowsNotificationDetails(audio: sound ? null : WindowsNotificationAudio.silent()),
        ),
      );
    } catch (e) {
      debugPrint('notification failed: $e');
    }
  }
}
