import 'package:cupertino_ui/cupertino_ui.dart';

import '../state/app_state.dart';
import 'app_scope.dart';

/// Thin status strip shown whenever we're not fully connected.
class ConnBanner extends StatelessWidget {
  const ConnBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final (String? text, Color color) = switch (s.conn) {
      ConnState.connected => (null, const Color(0x00000000)),
      ConnState.connecting => ('Connecting…', const Color(0xFF8E8E93)),
      ConnState.disconnected => (s.hasSession ? 'Disconnected' : null, const Color(0xFF8E8E93)),
      ConnState.phoneOffline => ('Phone not responding — check that it’s online', const Color(0xFFFF9F0A)),
      ConnState.browserInactive => ('Active on another device — tap to use here', const Color(0xFFFF9F0A)),
      ConnState.transientError => ('Connection problem, retrying…', const Color(0xFFFF9F0A)),
      ConnState.reauthRequired => ('Signed out — sign in again', const Color(0xFFFF453A)),
    };
    final error = s.lastError;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (text != null)
          GestureDetector(
            onTap: s.conn == ConnState.browserInactive ? s.reclaimSession : null,
            child: Container(
              width: double.infinity,
              color: color,
              padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 12),
              child: Text(text,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 12, fontWeight: FontWeight.w600)),
            ),
          ),
        if (s.overdueScheduled.isNotEmpty)
          GestureDetector(
            key: const ValueKey('overdue-banner'),
            onTap: () => reviewOverdue(context),
            child: Container(
              width: double.infinity,
              color: const Color(0xFF5E5CE6),
              padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 12),
              child: Text(
                  '${s.overdueScheduled.length} scheduled message${s.overdueScheduled.length == 1 ? '' : 's'} '
                  'weren’t sent while kMessage was closed — click to review',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 12, fontWeight: FontWeight.w600)),
            ),
          ),
        if (error != null)
          GestureDetector(
            onTap: s.clearError,
            child: Container(
              width: double.infinity,
              color: const Color(0xFFFF453A),
              padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 12),
              child: Text('$error  (click to dismiss)',
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 12)),
            ),
          ),
      ],
    );
  }
}

/// Lists overdue scheduled messages and asks: send now, or discard.
Future<void> reviewOverdue(BuildContext context) async {
  final s = AppScope.read(context);
  final items = s.overdueScheduled;
  final send = await showCupertinoDialog<bool>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => CupertinoAlertDialog(
      title: const Text('Scheduled messages not sent'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        const Text('These came due while kMessage wasn’t running.'),
        const SizedBox(height: 8),
        for (final m in items)
          Text('${s.conversation(m.convId)?.name ?? 'Unknown chat'}: “${m.text}”',
              maxLines: 2, overflow: TextOverflow.ellipsis, textAlign: TextAlign.left),
      ]),
      actions: [
        CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(ctx, false), child: const Text('Discard')),
        CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(ctx, true), child: const Text('Send Now')),
      ],
    ),
  );
  if (send != null) await s.resolveOverdue(send: send);
}
