import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import 'core_bridge/kcore.dart';
import 'data/db.dart';
import 'state/app_state.dart';
import 'ui/app_scope.dart';
import 'ui/chat_list.dart';
import 'ui/conn_banner.dart';
import 'ui/conversation_view.dart';
import 'ui/pairing_screen.dart';
import 'ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final core = Kcore.instance;
  final init = await core.init(logLevel: 'debug');
  final db = LocalDb.open(init['dataDir'] as String);
  final state = AppState(core, db,
      hasSession: init['hasSession'] as bool? ?? false, dataDir: init['dataDir'] as String);
  runApp(AppScope(state: state, child: const KMessageApp()));
  state.connect();
}

class KMessageApp extends StatelessWidget {
  const KMessageApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const CupertinoApp(
      title: 'kMessage',
      debugShowCheckedModeBanner: false,
      // brightness unset → follows the system light/dark setting
      theme: CupertinoThemeData(primaryColor: KColors.rcsBlue),
      home: _Root(),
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
    // Desktop reports `resumed` when the window regains focus.
    if (state == AppLifecycleState.resumed) AppScope.read(context).onFocus();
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
          child: selected == null
              ? Center(child: Text('Select a conversation', style: KText.secondary(context, size: 15)))
              : ConversationView(key: ValueKey(selected), convId: selected),
        ),
      ],
    );
  }
}
