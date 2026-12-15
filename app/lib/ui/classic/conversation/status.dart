// What sits around the bubbles: system lines, the status under my last message, the Not Delivered menu, the typing bubble.
part of '../conversation_view.dart';

class _Tombstone extends StatelessWidget {
  const _Tombstone(this.m);
  final Message m;

  @override
  Widget build(BuildContext context) {
    if (m.text.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Text(m.text, textAlign: TextAlign.center, style: KText.secondary(context, size: 11)),
    );
  }
}

class _StatusLabel extends StatelessWidget {
  const _StatusLabel(this.m);
  final Message m;

  @override
  Widget build(BuildContext context) {
    final label = switch (m.status) {
      // Waiting here (offline, or behind another message) reads the same
      // as on its way: the user has sent it either way.
      MessageStatus.sending || MessageStatus.queued => 'Sending…',
      MessageStatus.sent => 'Sent',
      MessageStatus.delivered => 'Delivered',
      MessageStatus.read => 'Read',
      MessageStatus.failed => 'Not Delivered',
      _ => null,
    };
    if (label == null) return const SizedBox.shrink();
    final failed = m.isFailed;
    final text = Padding(
      padding: const EdgeInsets.only(right: 4, bottom: 4),
      child: Text(failed ? '$label · Try Again' : label,
          key: failed ? ValueKey('failed-${m.id}') : null,
          textAlign: TextAlign.right,
          style: KText.secondary(context, size: 11)
              .copyWith(color: failed ? const Color(0xFFFF453A) : null, fontWeight: FontWeight.w500)),
    );
    if (!failed) return text;
    return Align(
      alignment: Alignment.centerRight,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapUp: (d) => showFailedMenu(context, m, d.globalPosition),
        child: text,
      ),
    );
  }
}

/// Try Again / Copy / Delete for a message that wasn't delivered.
void showFailedMenu(BuildContext context, Message m, Offset pos) {
  final s = Scope.read(context);
  showContextMenu(context,
      position: pos,
      // Why it wasn't delivered, when the engine knows.
      header: m.error.isEmpty
          ? null
          : Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
              child: Text(m.error, key: const ValueKey('failed-reason'), style: KText.secondary(context, size: 12)),
            ),
      items: [
    MenuItem('Try Again', CupertinoIcons.arrow_clockwise, () => s.resend(m)),
    if (m.text.isNotEmpty)
      MenuItem('Copy', CupertinoIcons.doc_on_doc, () => Clipboard.setData(ClipboardData(text: m.text))),
    MenuItem('Delete', CupertinoIcons.trash, () => s.discardFailed(m), destructive: true),
  ]);
}

class _TypingBubble extends StatefulWidget {
  const _TypingBubble();

  @override
  State<_TypingBubble> createState() => _TypingBubbleState();
}

class _TypingBubbleState extends State<_TypingBubble> with SingleTickerProviderStateMixin {
  late final _anim = AnimationController(vsync: this, duration: const Duration(milliseconds: 1200))..repeat();

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dot = KColors.secondaryText.resolveFrom(context);
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(top: 4, bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: KColors.incomingBubble.resolveFrom(context),
          borderRadius: BorderRadius.circular(18),
        ),
        child: AnimatedBuilder(
          animation: _anim,
          builder: (context, _) => Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < 3; i++)
                Container(
                  width: 8,
                  height: 8,
                  margin: const EdgeInsets.symmetric(horizontal: 2),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: dot.withValues(
                        alpha: 0.35 + 0.65 * (((_anim.value * 3 - i) % 3) < 1 ? 1 - ((_anim.value * 3 - i) % 1) : 0)),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
