import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Native desktop notifications (DBus on Linux, toast on Windows).
class Notifier {
  Notifier._();
  static final Notifier instance = Notifier._();

  final _plugin = FlutterLocalNotificationsPlugin();
  bool _ready = false;

  /// [onOpen] receives the conversation id when a notification is clicked.
  Future<void> init({required void Function(String convId) onOpen}) async {
    try {
      await _plugin.initialize(
        settings: const InitializationSettings(
          linux: LinuxInitializationSettings(defaultActionName: 'Open'),
          windows: WindowsInitializationSettings(
            appName: 'kMessage',
            appUserModelId: 'Dev.KMessage.App',
            guid: '3f6b9a52-3c1e-4c7e-9d0a-6a2b8e1f4d17',
          ),
        ),
        onDidReceiveNotificationResponse: (r) {
          final id = r.payload;
          if (id != null && id.isNotEmpty) onOpen(id);
        },
      );
      _ready = true;
    } catch (e) {
      debugPrint('notifications unavailable: $e');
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
          linux: LinuxNotificationDetails(suppressSound: !sound, category: LinuxNotificationCategory.imReceived),
          windows: WindowsNotificationDetails(audio: sound ? null : WindowsNotificationAudio.silent()),
        ),
      );
    } catch (e) {
      debugPrint('notification failed: $e');
    }
  }
}
