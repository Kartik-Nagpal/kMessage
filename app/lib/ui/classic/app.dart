// The classic UI's root: the app shell, the window layout (a sidebar and a
// chat on a wide window; one pane at a time, sliding, on a narrow one) and
// what happens when the window gains or loses the user's attention.
import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import '../../app/bootstrap.dart';
import '../../services/android_bridge.dart';
import '../../services/notifications.dart';
import 'chat_details.dart';
import 'chat_list.dart';
import 'compose_view.dart';
import 'conn_banner.dart';
import 'conversation_view.dart';
import 'pairing_screen.dart';
import 'pane_stack.dart';
import 'scope.dart';
import 'share_picker.dart';
import 'theme.dart';

final _navigator = GlobalKey<NavigatorState>();

/// The classic UI. Until the engine is open it shows how starting up is
/// going (or why it failed); then the app.
class ClassicApp extends StatelessWidget {
  const ClassicApp(this.startup, {super.key});
  final Startup startup;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: startup,
        builder: (context, _) {
          final app = startup.app;
          if (app == null) return _StartingApp(startup);
          return ScopeHost(app: app, child: KMessageApp(fake: startup.fake));
        },
      );
}

/// Shown while the engine opens: a spinner, the progress of bringing the
/// previous version's messages over (first run after the update), or what
/// went wrong with a way to try again.
class _StartingApp extends StatelessWidget {
  const _StartingApp(this.startup);
  final Startup startup;

  @override
  Widget build(BuildContext context) {
    final imp = startup.import;
    final error = startup.error;
    return CupertinoApp(
      title: 'kMessage',
      debugShowCheckedModeBanner: false,
      home: CupertinoPageScaffold(
        child: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                if (error != null) ...[
                  const Text('kMessage couldn’t start', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  Text(error, key: const ValueKey('startup-error'), textAlign: TextAlign.center),
                  const SizedBox(height: 16),
                  if (startup.retry != null)
                    CupertinoButton.filled(onPressed: startup.retry, child: const Text('Try Again')),
                ] else if (imp.running) ...[
                  const Text('Updating your messages', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  const Text('This happens once, after updating kMessage. Nothing is sent or downloaded.',
                      textAlign: TextAlign.center),
                  const SizedBox(height: 16),
                  SizedBox(
                    width: 260,
                    child: _ProgressBar(imp.total > 0 ? imp.done / imp.total : null),
                  ),
                  const SizedBox(height: 8),
                  if (imp.total > 0) Text('${imp.done} of ${imp.total} messages', key: const ValueKey('import-progress')),
                ] else
                  const CupertinoActivityIndicator(radius: 12),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

class _ProgressBar extends StatelessWidget {
  const _ProgressBar(this.value);
  final double? value; // null: not known yet

  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: BorderRadius.circular(3),
        child: SizedBox(
          height: 6,
          child: Stack(children: [
            Positioned.fill(child: ColoredBox(color: KColors.separator.resolveFrom(context))),
            FractionallySizedBox(
              widthFactor: (value ?? 0).clamp(0.0, 1.0),
              child: const ColoredBox(color: KColors.rcsBlue, child: SizedBox.expand()),
            ),
          ]),
        ),
      );
}

class KMessageApp extends StatelessWidget {
  const KMessageApp({super.key, this.fake = false});

  /// The test build (a fake phone inside): said on screen, always.
  final bool fake;

  @override
  Widget build(BuildContext context) {
    final st = Scope.of(context).settings;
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
        // Any pointer activity, on any page, tells the engine this device is
        // in use (which matters only while another has the phone's attention).
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) => Scope.read(context).app.userActivity(),
          onPointerHover: (_) => Scope.read(context).app.userActivity(),
          onPointerSignal: (_) => Scope.read(context).app.userActivity(),
          child: DefaultTextStyle.merge(style: TextStyle(fontFamily: font), child: child!),
        ),
      ),
      home: _Root(fake: fake),
    );
  }
}

class _Root extends StatefulWidget {
  const _Root({this.fake = false});
  final bool fake;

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
    _nav = Scope.read(context).app.nav..addListener(_onNav);
    _outsideOpens = _nav.outsideOpens;
  }

  late final NavStore _nav;
  var _outsideOpens = 0;

  /// A chat opened from outside the window (a notification was clicked)
  /// comes to the front of any page left open.
  void _onNav() {
    if (_nav.outsideOpens == _outsideOpens) return;
    _outsideOpens = _nav.outsideOpens;
    _navigator.currentState?.popUntil((r) => r.isFirst);
  }

  /// Android: a notification tapped after the app was closed starts a new
  /// activity, which the notifications plugin doesn't report; MainActivity
  /// keeps the chat for us to collect here.
  Future<void> _openTappedChat() async {
    final convId = await AndroidBridge.instance?.takeTappedChat();
    if (convId != null && mounted && convId != Notifier.signedOutPayload) {
      Scope.read(context).app.nav.openFromOutside(convId);
    }
    // Shared from another app: ask which chat it goes to.
    final share = await AndroidBridge.instance?.takeShared();
    if (share != null && mounted) {
      final s = Scope.read(context);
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
    _nav.removeListener(_onNav);
    super.dispose();
  }

  /// Typing counts as using this device (see App.userActivity).
  bool _onKey(KeyEvent e) {
    if (mounted) Scope.read(context).app.userActivity();
    return false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Desktop reports `resumed`/`inactive` as the window gains/loses focus.
    final s = Scope.read(context);
    // The engine is told through the navigation store: a chat that comes
    // back on screen is brought up to date and marked read by it.
    s.app.nav.setFocused(state == AppLifecycleState.resumed);
    if (s.focused) {
      _askPermissionOnce();
      if (Platform.isAndroid) {
        // The engine outlives the activity: a reopened activity must hear
        // again that Flutter handles back (or the swipe exits from a chat).
        SystemNavigator.setFrameworkHandlesBack(!s.atRoot || Navigator.of(context).canPop());
      }
      // Back in the app: fetch what arrived, then Google Messages' own
      // notifications for it can go.
      if (Platform.isAndroid) unawaited(AndroidBridge.instance?.onWake());
      s.conditions.refresh();
      _openTappedChat();
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    return CupertinoPageScaffold(
      backgroundColor: KColors.background.resolveFrom(context),
      child: SafeArea(
        child: Column(
          children: [
            if (widget.fake)
              Container(
                key: const ValueKey('fake-banner'),
                width: double.infinity,
                color: const Color(0xFFBF5AF2),
                padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 12),
                child: const Text('Test build: a fake phone is inside. Nothing you do here reaches anyone.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFFFFFFFF), fontSize: 12, fontWeight: FontWeight.w600)),
              ),
            const ConnBanner(),
            Expanded(
              child: s.needsSignIn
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
/// slides between them. The system back gesture steps back
/// (compose → chat → folder → inbox); on Android its predictive form drags
/// the page with your finger.
class PhoneView extends StatelessWidget {
  const PhoneView({super.key});

  static const _folders = {
    'list:inbox': Folder.inbox,
    'list:archive': Folder.archive,
    'list:spam': Folder.spam,
  };

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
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
    final s = Scope.of(context);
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

  Widget _splitRow(BuildContext context, Scope s, String? selected) {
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
