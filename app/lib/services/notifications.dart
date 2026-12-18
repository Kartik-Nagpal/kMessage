import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show DartPluginRegistrant, IsolateNameServer;

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Where the main isolate listens for notification actions.
const actionPortName = 'kmessage/notification-actions';

/// Actions tapped while the app wasn't running, replayed on the next start.
Future<File> pendingActionsFile() async =>
    File(p.join((await getApplicationSupportDirectory()).path, 'kmessage', 'pending-actions.json'));

/// Android runs notification buttons that don't open the app (Reply, Mark as
/// Read) here, in a separate background engine. Only the main isolate may use
/// the Go core, so this hands the action over: straight to the main isolate
/// if it's running, else into a file the next start replays.
@pragma('vm:entry-point')
Future<void> notificationActionBackground(NotificationResponse r) async {
  final action = {'action': r.actionId ?? '', 'convId': r.payload ?? '', 'text': r.input ?? ''};
  final port = IsolateNameServer.lookupPortByName(actionPortName);
  if (port != null) {
    port.send(jsonEncode(action));
    return;
  }
  try {
    DartPluginRegistrant.ensureInitialized();
    final f = await pendingActionsFile();
    await f.parent.create(recursive: true);
    final list = f.existsSync() ? (jsonDecode(await f.readAsString()) as List) : [];
    await f.writeAsString(jsonEncode([...list, action]));
  } catch (e) {
    debugPrint('notification action lost: $e');
  }
}

/// Native notifications: DBus on Linux, toast on Windows, and on Android a
/// "Messages" channel with inline Reply and Mark as Read.
class Notifier {
  Notifier._();
  static final Notifier instance = Notifier._();

  final _plugin = FlutterLocalNotificationsPlugin();
  bool _ready = false;

  static const _replyAction = 'reply';
  static const _readAction = 'read';

  void Function(String convId)? _onOpen;
  void Function(String convId, String text)? _onReply;
  void Function(String convId)? _onMarkRead;
  ReceivePort? _port;

  /// [onOpen] receives the conversation id when a notification is clicked;
  /// [onReply] and [onMarkRead] handle the Android notification actions.
  Future<void> init({
    required void Function(String convId) onOpen,
    void Function(String convId, String text)? onReply,
    void Function(String convId)? onMarkRead,
  }) async {
    _onOpen = onOpen;
    _onReply = onReply;
    _onMarkRead = onMarkRead;
    if (Platform.isAndroid) listenForBackgroundActions();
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
        onDidReceiveNotificationResponse: (r) => dispatch(r.actionId, r.payload, r.input),
        onDidReceiveBackgroundNotificationResponse: notificationActionBackground,
      );
      _ready = true;
    } catch (e) {
      debugPrint('notifications unavailable: $e');
    }
  }

  /// Runs a notification click or action for [convId].
  @visibleForTesting
  void dispatch(String? actionId, String? convId, String? input) {
    if (convId == null || convId.isEmpty) return;
    switch (actionId) {
      case _replyAction:
        final text = input?.trim() ?? '';
        if (text.isNotEmpty) _onReply?.call(convId, text);
      case _readAction:
        _onMarkRead?.call(convId);
      default:
        _onOpen?.call(convId);
    }
  }

  void _dispatchJson(Object? msg) {
    try {
      final a = jsonDecode(msg as String) as Map<String, dynamic>;
      dispatch(a['action'] as String?, a['convId'] as String?, a['text'] as String?);
    } catch (e) {
      debugPrint('bad notification action: $e');
    }
  }

  @visibleForTesting
  void listenForBackgroundActions() {
    _port?.close();
    final port = _port = ReceivePort();
    IsolateNameServer.removePortNameMapping(actionPortName); // left over from a hot restart
    IsolateNameServer.registerPortWithName(port.sendPort, actionPortName);
    port.listen(_dispatchJson);
  }

  /// Replays actions tapped while the app wasn't running.
  Future<void> drainPending([Future<File> Function() file = pendingActionsFile]) async {
    try {
      final f = await file();
      if (!f.existsSync()) return;
      final list = jsonDecode(await f.readAsString()) as List;
      await f.delete();
      for (final a in list) {
        _dispatchJson(jsonEncode(a));
      }
    } catch (e) {
      debugPrint('pending notification actions: $e');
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

  /// A stable id per chat (String.hashCode may differ between runs, and a
  /// notification outlives the run that posted it).
  @visibleForTesting
  static int idFor(String convId) {
    var h = 0x811c9dc5; // FNV-1a
    for (final c in utf8.encode(convId)) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    return h & 0x7fffffff;
  }

  /// Unread messages shown per chat, oldest first.
  final Map<String, List<ChatNotice>> _stacks = {};
  static const _maxStack = 8;

  /// Adds [n] to its chat's messages, in message-time order. Returns the
  /// chat's messages, or null if this one is already there.
  @visibleForTesting
  List<ChatNotice>? stack(ChatNotice n) {
    final list = _stacks.putIfAbsent(n.convId, () => []);
    if (n.messageId.isNotEmpty && list.any((x) => x.messageId == n.messageId)) return null;
    list
      ..add(n)
      ..sort((a, b) => a.at.compareTo(b.at));
    if (list.length > _maxStack) list.removeRange(0, list.length - _maxStack);
    return list;
  }

  /// What a click on the "signed out" notification hands to [init]'s onOpen
  /// in place of a conversation id.
  static const signedOutPayload = '!signed-out';
  static const _signedOutId = 0x7ffffff0;

  /// Google ended this device's session: say so once, since nothing else
  /// would (kMessage may be in the tray, or closed on the phone).
  Future<void> showSignedOut() async {
    if (!_ready) return;
    try {
      await _plugin.show(
        id: _signedOutId,
        title: 'kMessage was signed out',
        body: 'Google signed this device out. ${Platform.isAndroid ? 'Tap' : 'Click'} to sign in again; '
            'your chats are kept.',
        payload: signedOutPayload,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails('account', 'Account',
              importance: Importance.high, priority: Priority.high, category: AndroidNotificationCategory.error),
          linux: LinuxNotificationDetails(urgency: LinuxNotificationUrgency.critical),
          windows: WindowsNotificationDetails(),
        ),
      );
    } catch (e) {
      debugPrint('notification failed: $e');
    }
  }

  Future<void> dismissSignedOut() async {
    if (!_ready) return;
    try {
      await _plugin.cancel(id: _signedOutId);
    } catch (e) {
      debugPrint('notification cancel failed: $e');
    }
  }

  /// Removes a chat's notification (it was opened or read).
  Future<void> dismiss(String convId) async {
    _stacks.remove(convId);
    if (!_ready) return;
    try {
      await _plugin.cancel(id: idFor(convId));
    } catch (e) {
      debugPrint('notification cancel failed: $e');
    }
  }

  /// One notification per chat. On Android it lists the chat's unread
  /// messages in the order they were sent, whatever order they reached us
  /// in, and carries the newest message's time. A message older than one
  /// already shown (it arrived late) is added without alerting again.
  Future<void> show(ChatNotice n) async {
    final list = stack(n);
    if (list == null || !_ready) return;
    final newest = list.last;
    final late = !identical(newest, n);
    try {
      await _plugin.show(
        id: idFor(n.convId),
        title: newest.title,
        body: newest.body,
        payload: n.convId,
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            'messages',
            'Messages',
            importance: Importance.high,
            priority: Priority.high,
            category: AndroidNotificationCategory.message,
            playSound: n.sound,
            silent: late,
            when: newest.at.millisecondsSinceEpoch,
            styleInformation: MessagingStyleInformation(
              const Person(name: 'You'),
              conversationTitle: n.isGroup ? n.chatName : null,
              groupConversation: n.isGroup,
              messages: [
                for (final m in list)
                  Message(m.body, m.at, Person(name: m.sender.isNotEmpty ? m.sender : m.chatName)),
              ],
            ),
            actions: const [
              AndroidNotificationAction(_replyAction, 'Reply',
                  inputs: [AndroidNotificationActionInput(label: 'Message')], semanticAction: SemanticAction.reply),
              AndroidNotificationAction(_readAction, 'Mark as Read', semanticAction: SemanticAction.markAsRead),
            ],
          ),
          linux: LinuxNotificationDetails(suppressSound: !n.sound, category: LinuxNotificationCategory.imReceived),
          windows: WindowsNotificationDetails(audio: n.sound ? null : WindowsNotificationAudio.silent()),
        ),
      );
    } catch (e) {
      debugPrint('notification failed: $e');
    }
  }
}

/// One received message, as a notification shows it.
class ChatNotice {
  const ChatNotice({
    required this.convId,
    required this.chatName,
    required this.body,
    required this.at,
    this.messageId = '',
    this.sender = '',
    this.isGroup = false,
    this.sound = true,
  });
  final String convId, chatName, body, messageId;

  /// Who sent it (shown per message in a group).
  final String sender;
  final bool isGroup, sound;

  /// When the message was sent (orders messages, and chats in the shade).
  final DateTime at;

  /// The heading where only one line is shown (desktop).
  String get title => isGroup && sender.isNotEmpty ? '$sender · $chatName' : chatName;
}
