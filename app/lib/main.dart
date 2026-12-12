import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart' show MediaKit;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'core_bridge/kcore.dart';
import 'data/db.dart';
import 'services/android_bridge.dart';
import 'services/desktop_shell.dart';
import 'services/notifications.dart';
import 'services/single_instance.dart';
import 'services/timing.dart';
import 'state/app_state.dart';
import 'state/settings.dart';
import 'ui/app_scope.dart';
import 'ui/chat_details.dart';
import 'ui/chat_list.dart';
import 'ui/compose_view.dart';
import 'ui/conn_banner.dart';
import 'ui/conversation_view.dart';
import 'ui/pane_stack.dart';
import 'ui/pairing_screen.dart';
import 'ui/share_picker.dart';
import 'ui/theme.dart';

Future<void> main(List<String> args) async {
  timingMark('main');
  WidgetsFlutterBinding.ensureInitialized();
  try {
    MediaKit.ensureInitialized(); // video playback
  } catch (e) {
    debugPrint('video playback unavailable: $e');
  }
  final core = Kcore.instance;
  // Android has no XDG/AppData folder: use the app's private storage.
  final dir = Platform.isAndroid ? p.join((await getApplicationSupportDirectory()).path, 'kmessage') : '';
  final init = await core.init(dataDir: dir, logLevel: 'debug');
  timingMark('core ready');
  // The session file's key comes from the Android Keystore (on desktop the
  // core asks the system keyring itself).
  if (Platform.isAndroid) await AndroidBridge.handOverSessionKey(core);
  final dataDir = init['dataDir'] as String;
  // One copy per data folder (desktop only; Android runs one app process).
  if (!Platform.isAndroid && !SingleInstance.acquire(dataDir)) {
    // Already running (maybe hidden in the tray): bring that window back.
    SingleInstance.requestShow(dataDir);
    exit(0);
  }
  final db = LocalDb.open(dataDir);
  timingMark('cache open');
  final state = AppState(core, db,
      hasSession: init['hasSession'] as bool? ?? false, dataDir: init['dataDir'] as String);
  timingMark('state loaded');
  await Notifier.instance.init(
    onOpen: (convId) => _openChat(state, convId),
    // Android: reconnect first if needed (the tap may come long after the message).
    onReply: (convId, text) => _afterWake(() => state.replyFromNotification(convId, text)),
    onMarkRead: (convId) => _afterWake(() => state.markRead(convId)),
  );
  timingMark('notifications ready');
  runApp(AppScope(state: state, child: const KMessageApp()));
  WidgetsBinding.instance.addPostFrameCallback((_) => timingMark('first frame'));
  DesktopShell.init(state, startHidden: args.contains(hiddenArg));
  if (!Platform.isAndroid) SingleInstance.listenForShow(dataDir, () => DesktopShell.instance?.show());
  state.conditions.start();
  if (Platform.isAndroid) {
    // The engine may start with no window (a background wake-up).
    state.focused = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    state.session.foreground = state.focused;
    AndroidBridge(state).init();
  }
  state.connect();
  // Reply / Mark as Read tapped while kMessage wasn't running.
  if (Platform.isAndroid) unawaited(Notifier.instance.drainPending());
  // Started in the background by a Google Messages notification: catch up.
  if (Platform.isAndroid && !state.focused) AndroidBridge.instance?.onWake(fresh: true);
}

final _navigator = GlobalKey<NavigatorState>();

/// A notification was clicked: show its chat, above any page left open.
void _openChat(AppState state, String convId) {
  DesktopShell.instance?.show();
  _navigator.currentState?.popUntil((r) => r.isFirst);
  // "kMessage was signed out": the window now shows the sign-in screen.
  if (convId == Notifier.signedOutPayload) return;
  state.select(convId);
}

void _afterWake(void Function() action) {
  final b = AndroidBridge.instance;
  if (b == null) return action();
  unawaited(b.runAction(action));
}

class KMessageApp extends StatelessWidget {
  const KMessageApp({super.key});

  @override
  Widget build(BuildContext context) {
    final st = AppScope.of(context).settings;
    final font = st.fontFamily;
    return CupertinoApp(
      navigatorKey: _navigator,
      title: 'kMessage',
      debugShowCheckedModeBanner: false,
      theme: CupertinoThemeData(
        primaryColor: KColors.rcsBlue,
        brightness: switch (st.theme) {
          ThemePref.system => null, // follow the OS
          ThemePref.light => Brightness.light,
          ThemePref.dark => Brightness.dark,
        },
        textTheme: font == null ? null : CupertinoTextThemeData(textStyle: TextStyle(fontFamily: font)),
      ),
      // Font + text size apply to the whole app (KText styles inherit fontFamily).
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(st.fontScale)),
        // Any pointer activity, on any page, marks this device as the one in
        // use (it takes Google's active session back if another has it).
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) => AppScope.read(context).userActivity(),
          onPointerHover: (_) => AppScope.read(context).userActivity(),
          onPointerSignal: (_) => AppScope.read(context).userActivity(),
          child: DefaultTextStyle.merge(style: TextStyle(fontFamily: font), child: child!),
        ),
      ),
      home: const _Root(),
    );
  }
}

class _Root extends StatefulWidget {
  const _Root();

  @override
  State<_Root> createState() => _RootState();
}

class _RootState extends State<_Root> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_onKey);
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) _askPermissionOnce();
    WidgetsBinding.instance.addPostFrameCallback((_) => _openTappedChat());
  }

  /// Android: a notification tapped after the app was closed starts a new
  /// activity, which the notifications plugin doesn't report; MainActivity
  /// keeps the chat for us to collect here.
  Future<void> _openTappedChat() async {
    final convId = await AndroidBridge.instance?.takeTappedChat();
    if (convId != null && mounted) _openChat(AppScope.read(context), convId);
    // Shared from another app: ask which chat it goes to.
    final share = await AndroidBridge.instance?.takeShared();
    if (share != null && mounted) {
      final s = AppScope.read(context);
      s.setPendingShare(share);
      _navigator.currentState?.popUntil((r) => r.isFirst);
      unawaited(_navigator.currentState?.push(CupertinoPageRoute<void>(builder: (_) => const SharePicker())));
    }
  }

  static bool _askedPermission = false;

  /// Android 13+ notification permission: asked once a window is showing.
  void _askPermissionOnce() {
    if (_askedPermission || !Platform.isAndroid) return;
    _askedPermission = true;
    Notifier.instance.requestPermission();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  /// Typing counts as using this device (see AppState.userActivity).
  bool _onKey(KeyEvent e) {
    if (mounted) AppScope.read(context).userActivity();
    return false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Desktop reports `resumed`/`inactive` as the window gains/loses focus.
    final s = AppScope.read(context);
    s.focused = state == AppLifecycleState.resumed;
    s.session.foreground = s.focused;
    if (s.focused) {
      _askPermissionOnce();
      if (Platform.isAndroid) {
        // The engine outlives the activity: a reopened activity must hear
        // again that Flutter handles back (or the swipe exits from a chat).
        SystemNavigator.setFrameworkHandlesBack(!s.atRoot || Navigator.of(context).canPop());
      }
      s.onFocus();
      // Back in the app: fetch what arrived, then Google Messages' own
      // notifications for it can go.
      if (Platform.isAndroid) unawaited(AndroidBridge.instance?.onWake());
      s.conditions.refresh();
      _openTappedChat();
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    return CupertinoPageScaffold(
      backgroundColor: KColors.background.resolveFrom(context),
      child: SafeArea(
        child: Column(
          children: [
            const ConnBanner(),
            Expanded(
              child: !s.hasSession
                  ? const PairingScreen()
                  : LayoutBuilder(
                      builder: (c, box) => box.maxWidth < phoneLayoutWidth ? const PhoneView() : const _SplitView()),
            ),
          ],
        ),
      ),
    );
  }
}

/// Below this width (phones, narrow windows) one pane shows at a time.
const phoneLayoutWidth = 700.0;

/// Phone layout: chat list → conversation (or compose), one at a time, with
/// iOS-style slides between them. The system back gesture steps back
/// (compose → chat → folder → inbox); on Android its predictive form drags
/// the page with your finger.
class PhoneView extends StatelessWidget {
  const PhoneView({super.key});

  static const _folders = {
    'list:inbox': SidebarFolder.inbox,
    'list:archive': SidebarFolder.archive,
    'list:spam': SidebarFolder.spam,
  };

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    return PopScope(
      canPop: s.atRoot,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) s.goBack();
      },
      child: PaneStack(
        ids: s.paneIds,
        onBack: s.goBack,
        builder: (context, id) {
          final Widget page;
          if (id == 'compose') {
            page = const ComposeView();
          } else if (id.startsWith('details:')) {
            page = ChatDetails(convId: id.substring(8), onBack: s.goBack);
          } else if (id.startsWith('chat:')) {
            page = ConversationView(convId: id.substring(5), onBack: s.goBack);
          } else {
            page = ChatList(onOpen: s.select, folder: _folders[id], compact: true);
          }
          return ColoredBox(color: KColors.background.resolveFrom(context), child: page);
        },
      ),
    );
  }
}

/// Desktop layout: chat list sidebar + open conversation.
class _SplitView extends StatelessWidget {
  const _SplitView();

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final selected = s.selectedId;
    void step(int dir) {
      final order = s.navigationOrder;
      if (order.isEmpty) return;
      final i = selected == null ? -1 : order.indexOf(selected);
      s.select(order[(i + dir).clamp(0, order.length - 1)]);
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): () => step(1),
        const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () => step(-1),
        const SingleActivator(LogicalKeyboardKey.keyP, control: true, shift: true): () {
          if (selected != null) s.togglePin(selected);
        },
        const SingleActivator(LogicalKeyboardKey.keyN, control: true): () => s.setComposing(true),
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
          s.setShowArchived(false);
          ChatList.searchFocus.requestFocus();
        },
        const SingleActivator(LogicalKeyboardKey.keyU, control: true, shift: true): () {
          if (selected != null) s.toggleRead(selected);
        },
      },
      child: Focus(autofocus: true, child: _splitRow(context, s, selected)),
    );
  }

  Widget _splitRow(BuildContext context, AppState s, String? selected) {
    return Row(
      children: [
        Container(
          width: 330,
          color: KColors.sidebar.resolveFrom(context),
          child: ChatList(onOpen: s.select),
        ),
        Container(width: 0.5, color: KColors.separator.resolveFrom(context)),
        Expanded(
          child: s.composing
              ? const ComposeView()
              : selected == null
                  ? Center(child: Text('Select a conversation', style: KText.secondary(context, size: 15)))
                  : s.detailsOpen
                      ? ChatDetails(key: ValueKey('details:$selected'), convId: selected, onBack: s.closeDetails)
                      : ConversationView(key: ValueKey(selected), convId: selected),
        ),
      ],
    );
  }
}
