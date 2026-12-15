// Choosing a time for Send Later, and the bubbles of messages scheduled for later.
part of '../conversation_view.dart';

/// Asks for a send time (default: an hour from now, on the quarter hour).
/// A custom dialog: the alert dialog is too narrow for the date+time wheels.
Future<DateTime?> pickSendTime(BuildContext context) {
  final now = DateTime.now();
  var picked = DateTime(now.year, now.month, now.day, now.hour + 1, (now.minute ~/ 15) * 15);
  return showCupertinoDialog<DateTime>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => Center(
      child: Container(
        width: 460,
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        decoration: BoxDecoration(
          color: CupertinoColors.systemBackground.resolveFrom(ctx),
          borderRadius: BorderRadius.circular(14),
          boxShadow: const [BoxShadow(color: Color(0x40000000), blurRadius: 24)],
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('Send Later', style: KText.title(ctx).copyWith(fontSize: 17)),
          const SizedBox(height: 4),
          Text('Sends only while kMessage is running and connected.',
              textAlign: TextAlign.center, style: KText.secondary(ctx)),
          SizedBox(
            height: 200,
            child: CupertinoDatePicker(
              key: const ValueKey('send-later-picker'),
              initialDateTime: picked,
              minimumDate: now,
              onDateTimeChanged: (d) => picked = d,
            ),
          ),
          Row(mainAxisAlignment: MainAxisAlignment.end, children: [
            CupertinoButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            CupertinoButton(
              onPressed: () => Navigator.pop(ctx, picked),
              child: const Text('Schedule', style: TextStyle(fontWeight: FontWeight.w600)),
            ),
          ]),
        ]),
      ),
    ),
  );
}

/// A scheduled (not yet sent) message: a dimmed outgoing bubble with its time.
class _ScheduledBubble extends StatelessWidget {
  const _ScheduledBubble(this.m);
  final Message m;

  @override
  Widget build(BuildContext context) {
    final s = Scope.read(context);
    void menu(Offset at) => showContextMenu(context, position: at, items: [
          MenuItem('Send Now', CupertinoIcons.arrow_up_circle, () => s.sendScheduledNow(m)),
          MenuItem('Edit', CupertinoIcons.pencil, () => s.editScheduled(m)),
          MenuItem('Delete', CupertinoIcons.trash, () => s.cancelScheduled(m), destructive: true),
        ]);
    return Padding(
      padding: const EdgeInsets.fromLTRB(80, 2, 16, 2),
      child: GestureDetector(
        key: ValueKey('scheduled-${m.id}'),
        onTapUp: (d) => menu(d.globalPosition),
        onSecondaryTapUp: (d) => menu(d.globalPosition),
        child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            decoration: BoxDecoration(
              color: KColors.rcsBlue.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(18),
            ),
            // An attachment scheduled with the message shows by its name.
            child: Text(m.text.isNotEmpty ? m.text : (m.attachments.isNotEmpty ? '📎 ${m.attachments.first.name}' : ''),
                style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 15)),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 2, right: 4),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(CupertinoIcons.clock, size: 11, color: KColors.secondaryText.resolveFrom(context)),
              const SizedBox(width: 3),
              Text('Sends ${headerTime(m.sendAt ?? m.at)} · only while kMessage is running',
                  style: KText.secondary(context, size: 11)),
            ]),
          ),
        ]),
      ),
    );
  }
}
