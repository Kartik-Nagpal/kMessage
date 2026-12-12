// A message bubble with its interactions: tapbacks, reply, the menu, timestamps on swipe.
part of '../conversation_view.dart';

/// Placeholder when a replied-to message isn't loaded locally.
final _missingReply = Message(text: 'Original message', status: MessageStatus.other);

/// Slides its bubble left by [reveal] and fades in the time on the right.
class _RevealRow extends AnimatedWidget {
  const _RevealRow({required Animation<double> reveal, required this.time, required this.fromMe, required this.child})
      : super(listenable: reveal);
  final DateTime time;
  final bool fromMe;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final v = (listenable as Animation<double>).value;
    final h12 = time.hour % 12 == 0 ? 12 : time.hour % 12;
    final label = '$h12:${time.minute.toString().padLeft(2, '0')} ${time.hour < 12 ? 'AM' : 'PM'}';
    return Stack(
      alignment: Alignment.centerRight,
      children: [
        // Outgoing bubbles slide fully; incoming ones stay put,
        // only shifting the time into view.
        Transform.translate(offset: Offset(fromMe ? -v : 0, 0), child: child),
        if (v > 0)
          Positioned(
            right: -_revealWidth + v,
            child: Opacity(
              opacity: (v / _revealWidth).clamp(0, 1),
              child: SizedBox(
                width: _revealWidth - 8,
                child: Text(label, textAlign: TextAlign.right, style: KText.secondary(context, size: 11)),
              ),
            ),
          ),
      ],
    );
  }
}

/// A message with all its interactions: hover actions, double-click and
/// right-click tapbacks, swipe-right to reply, swipe-left to reveal times.
class _MessageBubble extends StatefulWidget {
  const _MessageBubble({
    required this.message,
    required this.accent,
    required this.tail,
    required this.myId,
    required this.onRevealDrag,
    required this.onRevealEnd,
    this.replyTo,
    this.senderName,
  });
  final Message message;
  final Message? replyTo;
  final Color accent;
  final bool tail;
  final String myId;
  final String? senderName;
  final ValueChanged<double> onRevealDrag;
  final void Function([double velocity]) onRevealEnd;

  @override
  State<_MessageBubble> createState() => _MessageBubbleState();
}

class _MessageBubbleState extends State<_MessageBubble> with SingleTickerProviderStateMixin {
  bool _hover = false;
  // Swipe-to-reply offset; created on first use (most bubbles never swipe).
  AnimationController? _replyCtrl;
  AnimationController get _reply => _replyCtrl ??= AnimationController.unbounded(vsync: this)
    ..addListener(() => setState(() {}));
  double get _replyDrag => _replyCtrl?.value ?? 0;
  double _replyRaw = 0;
  bool _replyArmed = false;

  @override
  void dispose() {
    _replyCtrl?.dispose();
    super.dispose();
  }
  bool _draggingReply = false;
  bool _decided = false; // drag direction locked for this gesture

  Message get m => widget.message;

  void _openMenu(Offset pos) {
    final s = Scope.read(context);
    showContextMenu(
      context,
      position: pos,
      header: _TapbackBar(message: m, myId: widget.myId),
      items: [
        if (s.canReply(m)) MenuItem('Reply', CupertinoIcons.reply, () => s.setReplyTo(m.convId, m)),
        if (m.text.isNotEmpty)
          MenuItem('Copy', CupertinoIcons.doc_on_doc, () => Clipboard.setData(ClipboardData(text: m.text))),
        ..._linkItems(findLinks(m.text)),
        if (m.text.isNotEmpty || m.attachments.isNotEmpty)
          MenuItem('Forward…', CupertinoIcons.arrowshape_turn_up_right, () => forwardMessage(context, m)),
        MenuItem('Delete for Me', CupertinoIcons.trash, () => s.deleteMessage(m), destructive: true),
      ],
    );
  }

  /// A message that didn't go out: send it again or drop it.
  void _openFailedMenu(Offset pos) => showFailedMenu(context, m, pos);

  /// Open / Copy for the links in a message (named by domain when there are several).
  static List<MenuItem> _linkItems(List<FoundLink> links) {
    if (links.isEmpty) return const [];
    if (links.length == 1) {
      final l = links.first;
      return [
        MenuItem(l.isEmail ? 'Send Email' : 'Open Link', l.isEmail ? CupertinoIcons.mail : CupertinoIcons.compass,
            () => openLink(l)),
        MenuItem(l.isEmail ? 'Copy Address' : 'Copy Link', CupertinoIcons.link,
            () => Clipboard.setData(ClipboardData(text: l.copyText))),
      ];
    }
    return [
      for (final l in links.take(4))
        MenuItem('Copy ${l.isEmail ? l.uri.path : l.uri.host}', CupertinoIcons.link,
            () => Clipboard.setData(ClipboardData(text: l.copyText))),
    ];
  }

  void _openTapbacks() {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null) return;
    final pos = box.localToGlobal(Offset(m.fromMe ? box.size.width - 230 : 0, -60));
    showContextMenu(context, position: pos, header: _TapbackBar(message: m, myId: widget.myId), items: const []);
  }

  @override
  Widget build(BuildContext context) {
    final me = m.fromMe;
    final failed = m.fromMe && m.isFailed;
    // Nothing to react or reply to until the phone has the message.
    final canInteract = !m.local && !m.isPending && !m.isDeleted && !failed;
    final canReply = Scope.of(context).canReply(m); // RCS only
    final bubble = _BubbleBody(
      message: m,
      replyTo: widget.replyTo,
      accent: widget.accent,
      tail: widget.tail,
      senderName: widget.senderName,
    );
    final hoverBar = AnimatedOpacity(
      duration: const Duration(milliseconds: 100),
      opacity: _hover && canInteract ? 1 : 0,
      child: IgnorePointer(
        ignoring: !(_hover && canInteract),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          _HoverButton(icon: CupertinoIcons.smiley, tooltip: 'React', onTap: _openTapbacks),
          if (canReply)
            _HoverButton(
                icon: CupertinoIcons.reply,
                tooltip: 'Reply',
                onTap: () => Scope.read(context).setReplyTo(m.convId, m)),
        ]),
      ),
    );

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTapUp: failed ? (d) => _openFailedMenu(d.globalPosition) : null,
        onDoubleTap: canInteract ? _openTapbacks : null,
        onSecondaryTapUp: failed
            ? (d) => _openFailedMenu(d.globalPosition)
            : (canInteract ? (d) => _openMenu(d.globalPosition) : null),
        onLongPressStart: failed
            ? (d) => _openFailedMenu(d.globalPosition)
            : (canInteract ? (d) => _openMenu(d.globalPosition) : null),
        onHorizontalDragStart: (_) {
          _decided = false;
          _replyCtrl?.stop();
          _replyRaw = unRubber(_replyDrag.clamp(0, double.infinity), 0, _replyTrigger, 160);
        },
        onHorizontalDragUpdate: (d) {
          // Right → reply on this bubble; left → timestamp reveal for the thread.
          if (!_decided) {
            _draggingReply = d.delta.dx > 0 && canReply;
            _decided = true;
          }
          if (_draggingReply) {
            _replyRaw = (_replyRaw + d.delta.dx).clamp(0, double.infinity);
            _reply.value = rubberClamp(_replyRaw, 0, _replyTrigger, 160);
            // A tick the moment the reply arms, and again if you back off.
            final armed = _replyRaw >= _replyTrigger;
            if (armed != _replyArmed) {
              _replyArmed = armed;
              armed ? Haptics.arm() : Haptics.tick();
            }
          } else {
            widget.onRevealDrag(d.delta.dx);
          }
        },
        onHorizontalDragEnd: (d) {
          if (_draggingReply) {
            if (_replyArmed) Scope.read(context).setReplyTo(m.convId, m);
            _replyArmed = false;
            springTo(_reply, 0, velocity: d.primaryVelocity ?? 0);
          } else {
            widget.onRevealEnd(d.primaryVelocity ?? 0);
          }
        },
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            if (_replyDrag > 0.5)
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                child: Opacity(
                  opacity: (_replyDrag / _replyTrigger).clamp(0, 1),
                  child: Icon(CupertinoIcons.arrowshape_turn_up_left_fill,
                      size: 20,
                      color: _replyArmed
                          ? KColors.rcsBlue
                          : KColors.secondaryText.resolveFrom(context)),
                ),
              ),
            Container(
              transform: Matrix4.translationValues(_replyDrag, 0, 0),
              child: Row(
                mainAxisAlignment: me ? MainAxisAlignment.end : MainAxisAlignment.start,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (me) hoverBar,
                  Flexible(child: bubble),
                  if (!me) hoverBar,
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HoverButton extends StatelessWidget {
  const _HoverButton({required this.icon, required this.tooltip, required this.onTap});
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: tooltip,
      button: true,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 3),
          padding: const EdgeInsets.all(5),
          decoration: BoxDecoration(color: KColors.incomingBubble.resolveFrom(context), shape: BoxShape.circle),
          child: Icon(icon, size: 15, color: KColors.secondaryText.resolveFrom(context)),
        ),
      ),
    );
  }
}

/// The ❤️👍👎😂😮🤔 strip shown above a bubble's menu.
class _TapbackBar extends StatelessWidget {
  const _TapbackBar({required this.message, required this.myId});
  final Message message;
  final String myId;

  @override
  Widget build(BuildContext context) {
    final mine = message.reactions.where((r) => r.participantIds.contains(myId)).map((r) => r.emoji).toSet();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: KColors.composerFill.resolveFrom(context),
        borderRadius: BorderRadius.circular(24),
        boxShadow: const [BoxShadow(color: Color(0x40000000), blurRadius: 20, offset: Offset(0, 6))],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final e in tapbacks)
            GestureDetector(
              onTap: () {
                closeContextMenu(context);
                Scope.read(context).react(message, e);
              },
              child: Container(
                width: 36,
                height: 36,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: mine.contains(e) ? KColors.rcsBlue : null,
                ),
                child: Text(e, style: const TextStyle(fontSize: 20)),
              ),
            ),
        ],
      ),
    );
  }
}

class _BubbleBody extends StatelessWidget {
  const _BubbleBody({required this.message, required this.accent, required this.tail, this.replyTo, this.senderName});
  final Message message;
  final Message? replyTo;
  final Color accent;
  final bool tail;
  final String? senderName;

  @override
  Widget build(BuildContext context) {
    final m = message;
    final me = m.fromMe;
    final bg = me ? (m.isFailed ? const Color(0xFFFF453A) : accent) : KColors.incomingBubble.resolveFrom(context);
    final fg = me ? const Color(0xFFFFFFFF) : KColors.primaryText.resolveFrom(context);
    const r = Radius.circular(18);
    const small = Radius.circular(5);
    final radius = BorderRadius.only(
      topLeft: r,
      topRight: r,
      bottomLeft: !me && tail ? small : r,
      bottomRight: me && tail ? small : r,
    );
    final text = m.isDeleted ? 'Message deleted' : m.text;
    final reactions = m.reactions.where((x) => x.emoji.isNotEmpty).toList();
    final images = m.attachments.where((x) => x.isImage).toList();
    final videos = m.attachments.where((x) => x.isVideo).toList();
    final audios = m.attachments.where((x) => x.isAudio).toList();
    final files = m.attachments.where((x) => !x.isImage && !x.isVideo && !x.isAudio).toList();
    final maxW = MediaQuery.sizeOf(context).width * 0.4 + 120;

    return Padding(
      padding: EdgeInsets.only(top: (senderName != null ? 6 : 1) + (reactions.isNotEmpty ? 12 : 0), bottom: tail ? 6 : 1),
      child: Column(
        crossAxisAlignment: me ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (senderName != null && senderName!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 12, bottom: 2),
              child: Text(senderName!, style: KText.secondary(context, size: 11)),
            ),
          if (replyTo != null) _ReplyQuote(replyTo: replyTo!, me: me, maxWidth: maxW),
          Stack(
            clipBehavior: Clip.none,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxW),
                child: Opacity(
                  opacity: m.isPending ? 0.6 : 1,
                  child: Column(
                    crossAxisAlignment: me ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final img in images)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 2),
                          child: _MediaImage(message: m, index: img.index),
                        ),
                      for (final v in videos)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 2),
                          child: _MediaVideo(message: m, index: v.index),
                        ),
                      for (final a in audios)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 2),
                          child: Container(
                            padding: const EdgeInsets.fromLTRB(8, 7, 12, 7),
                            decoration: BoxDecoration(color: bg, borderRadius: radius),
                            child: AudioTile(message: m, index: a.index, color: fg),
                          ),
                        ),
                      if (text.isNotEmpty || files.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                          decoration: BoxDecoration(color: bg, borderRadius: radius),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final f in files)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 2),
                                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                                    Icon(CupertinoIcons.paperclip, color: fg, size: 16),
                                    const SizedBox(width: 6),
                                    Flexible(
                                        child: Text(f.name.isNotEmpty ? f.name : 'Attachment',
                                            style: TextStyle(color: fg, fontSize: 13))),
                                  ]),
                                ),
                              if (text.isNotEmpty)
                                if (m.isDeleted)
                                  Text(text, style: KText.body(context).copyWith(color: fg, fontStyle: FontStyle.italic))
                                else
                                  LinkText(text, style: KText.body(context).copyWith(color: fg)),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (reactions.isNotEmpty)
                Positioned(
                  top: -16,
                  left: me ? -12 : null,
                  right: me ? null : -12,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: KColors.incomingBubble.resolveFrom(context),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: KColors.background.resolveFrom(context), width: 2),
                    ),
                    child: Text(reactions.map((x) => x.emoji).join(), style: const TextStyle(fontSize: 13)),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ReplyQuote extends StatelessWidget {
  const _ReplyQuote({required this.replyTo, required this.me, required this.maxWidth});
  final Message replyTo;
  final bool me;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final text = replyTo.text.isNotEmpty ? replyTo.text : (replyTo.attachments.isNotEmpty ? 'Attachment' : 'Message');
    return Container(
      constraints: BoxConstraints(maxWidth: maxWidth * 0.85),
      margin: const EdgeInsets.only(bottom: 2),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        border: Border.all(color: KColors.separator.resolveFrom(context), width: 1.2),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Text(text, maxLines: 2, overflow: TextOverflow.ellipsis, style: KText.secondary(context, size: 12)),
    );
  }
}
