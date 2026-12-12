import 'package:cupertino_ui/cupertino_ui.dart';

import 'scope.dart';

/// Thin status strip shown whenever we're not fully connected.
class ConnBanner extends StatelessWidget {
  const ConnBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    final (String? text, Color color) = switch (s.conn) {
      ConnState.connected => (null, const Color(0x00000000)),
      ConnState.connecting => ('Connecting…', const Color(0xFF8E8E93)),
      ConnState.disconnected => (s.hasSession ? 'Disconnected' : null, const Color(0xFF8E8E93)),
      ConnState.phoneOffline => ('Phone not responding — check that it’s online', const Color(0xFFFF9F0A)),
      // Another device has the phone's attention: recovered by the engine,
      // silently. The user has no control over it, so isn't told.
      ConnState.inactive => (null, const Color(0x00000000)),
      ConnState.error => ('Connection problem, retrying…', const Color(0xFFFF9F0A)),
      ConnState.signedOut => ('Signed out — sign in again', const Color(0xFFFF453A)),
      ConnState.sessionLocked => ('The saved sign-in is locked — unlock your keyring and reopen kMessage', const Color(0xFFFF9F0A)),
      ConnState.unknown => (null, const Color(0x00000000)),
    };
    final error = s.lastError;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (text != null)
          Container(
            width: double.infinity,
            color: color,
            padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 12),
            child: Text(text,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 12, fontWeight: FontWeight.w600)),
          ),
        if (s.update.downloaded)
          GestureDetector(
            key: const ValueKey('update-banner'),
            onTap: () => s.app.installUpdate(),
            child: Container(
              width: double.infinity,
              color: const Color(0xFF34C759),
              padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 12),
              child: Text('kMessage ${s.update.available} is ready — click to restart and update',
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
  final s = Scope.read(context);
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
