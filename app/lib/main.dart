import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import 'core_bridge/kcore.dart';
import 'data/db.dart';
import 'services/desktop_shell.dart';
import 'services/notifications.dart';
import 'services/single_instance.dart';
import 'state/app_state.dart';
import 'state/settings.dart';
import 'ui/app_scope.dart';
import 'ui/chat_list.dart';
import 'ui/compose_view.dart';
import 'ui/conn_banner.dart';
import 'ui/conversation_view.dart';
import 'ui/pairing_screen.dart';
import 'ui/theme.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final core = Kcore.instance;
  final init = await core.init(logLevel: 'debug');
  final dataDir = init['dataDir'] as String;
  if (!SingleInstance.acquire(dataDir)) {
    // Already running (maybe hidden in the tray): bring that window back.
    SingleInstance.requestShow(dataDir);
    exit(0);
  }
  final db = LocalDb.open(dataDir);
  final state = AppState(core, db,
      hasSession: init['hasSession'] as bool? ?? false, dataDir: init['dataDir'] as String);
  await Notifier.instance.init(onOpen: (convId) {
    DesktopShell.instance?.show();
    state.select(convId);
  });
  runApp(AppScope(state: state, child: const KMessageApp()));
  DesktopShell.init(state, startHidden: args.contains(hiddenArg));
  SingleInstance.listenForShow(dataDir, () => DesktopShell.instance?.show());
  state.connect();
}

class KMessageApp extends StatelessWidget {
  const KMessageApp({super.key});

  @override
  Widget build(BuildContext context) {
    final st = AppScope.of(context).settings;
    final font = st.fontFamily;
    return CupertinoApp(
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
        child: DefaultTextStyle.merge(style: TextStyle(fontFamily: font), child: child!),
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
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Desktop reports `resumed`/`inactive` as the window gains/loses focus.
    final s = AppScope.read(context);
    s.focused = state == AppLifecycleState.resumed;
    if (s.focused) s.onFocus();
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
            Expanded(child: s.hasSession ? const _SplitView() : const PairingScreen()),
          ],
        ),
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
                  : ConversationView(key: ValueKey(selected), convId: selected),
        ),
      ],
    );
  }
}
