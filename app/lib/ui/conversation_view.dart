import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import '../data/models.dart';
import '../state/app_state.dart';
import 'app_scope.dart';
import 'theme.dart';

class ConversationView extends StatefulWidget {
  const ConversationView({super.key, required this.convId});
  final String convId;

  @override
  State<ConversationView> createState() => _ConversationViewState();
}

class _ConversationViewState extends State<ConversationView> {
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      // Reversed list: maxScrollExtent is the top (oldest messages).
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 400) {
        AppScope.read(context).loadOlder(widget.convId);
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final conv = s.conversation(widget.convId);
    final thread = s.thread(widget.convId);
    if (conv == null) return const SizedBox.shrink();
    final msgs = thread?.messages ?? const <Message>[];
    final typing = s.isTyping(widget.convId);
    final accent = conv.isRcs ? KColors.rcsBlue : KColors.smsGreen;
    // Index of newest outgoing, non-pending-failed message gets the status label.
    final statusIdx = msgs.indexWhere((m) => m.fromMe && !m.isTombstone);

    return Column(
      children: [
        _Header(conv: conv),
        Container(height: 0.5, color: KColors.separator.resolveFrom(context)),
        Expanded(
          child: ListView.builder(
            controller: _scroll,
            reverse: true,
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            itemCount: msgs.length + 1 + (typing ? 1 : 0),
            itemBuilder: (context, i) {
              if (typing) {
                if (i == 0) return const _TypingBubble();
                i -= 1;
              }
              if (i == msgs.length) {
                return _TopLoader(thread: thread);
              }
              final m = msgs[i];
              final older = i + 1 < msgs.length ? msgs[i + 1] : null;
              final newer = i > 0 ? msgs[i - 1] : null;
              final showHeader = older == null || m.timestamp.difference(older.timestamp).inMinutes >= 60;
              final sameAsNewer = newer != null &&
                  newer.fromMe == m.fromMe &&
                  newer.senderId == m.senderId &&
                  !newer.isTombstone &&
                  newer.timestamp.difference(m.timestamp).inMinutes < 60;
              final sameAsOlder = !showHeader &&
                  older.fromMe == m.fromMe &&
                  older.senderId == m.senderId &&
                  !older.isTombstone;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (showHeader)
                    Padding(
                      padding: const EdgeInsets.only(top: 14, bottom: 6),
                      child: Text(headerTime(m.timestamp),
                          textAlign: TextAlign.center, style: KText.secondary(context, size: 11)),
                    ),
                  if (m.isTombstone)
                    _Tombstone(m)
                  else
                    _Bubble(
                      message: m,
                      accent: m.isSms ? KColors.smsGreen : accent,
                      tail: !sameAsNewer,
                      senderName: conv.isGroup && !m.fromMe && !sameAsOlder
                          ? (m.senderName.isNotEmpty ? m.senderName : conv.participantName(m.senderId))
                          : null,
                    ),
                  if (i == statusIdx) _StatusLabel(m),
                ],
              );
            },
          ),
        ),
        _Composer(convId: widget.convId, rcs: conv.isRcs, readOnly: conv.readOnly),
      ],
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.conv});
  final Conversation conv;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: KColors.sidebar.resolveFrom(context),
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        children: [
          Avatar(name: conv.name, isGroup: conv.isGroup, size: 46),
          const SizedBox(height: 4),
          Text(conv.name, style: KText.secondary(context, size: 12).copyWith(
              color: KColors.primaryText.resolveFrom(context))),
        ],
      ),
    );
  }
}

class _TopLoader extends StatelessWidget {
  const _TopLoader({required this.thread});
  final Thread? thread;

  @override
  Widget build(BuildContext context) {
    if (thread == null || thread!.loadingMore) {
      return const Padding(padding: EdgeInsets.all(12), child: CupertinoActivityIndicator());
    }
    return const SizedBox(height: 12);
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({required this.message, required this.accent, required this.tail, this.senderName});
  final Message message;
  final Color accent;
  final bool tail;
  final String? senderName;

  @override
  Widget build(BuildContext context) {
    final m = message;
    final me = m.fromMe;
    final bg = me ? (m.status == 'failed' ? const Color(0xFFFF453A) : accent) : KColors.incomingBubble.resolveFrom(context);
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

    return Padding(
      padding: EdgeInsets.only(top: senderName != null ? 6 : 1, bottom: tail ? 6 : 1),
      child: Column(
        crossAxisAlignment: me ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          if (senderName != null && senderName!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 12, bottom: 2),
              child: Text(senderName!, style: KText.secondary(context, size: 11)),
            ),
          Stack(
            clipBehavior: Clip.none,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.45 + 120),
                child: Opacity(
                  opacity: m.isPending ? 0.6 : 1,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    decoration: BoxDecoration(color: bg, borderRadius: radius),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final md in m.media)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: Row(mainAxisSize: MainAxisSize.min, children: [
                              Icon(md.isImage ? CupertinoIcons.photo : CupertinoIcons.paperclip, color: fg, size: 16),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(md.name.isNotEmpty ? md.name : (md.isImage ? 'Photo' : 'Attachment'),
                                    style: TextStyle(color: fg, fontSize: 13)),
                              ),
                            ]),
                          ),
                        if (text.isNotEmpty)
                          Text(text,
                              style: KText.body(context).copyWith(
                                  color: fg, fontStyle: m.isDeleted ? FontStyle.italic : FontStyle.normal)),
                      ],
                    ),
                  ),
                ),
              ),
              if (reactions.isNotEmpty)
                Positioned(
                  top: -14,
                  left: me ? -10 : null,
                  right: me ? null : -10,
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
      'sending' => 'Sending…',
      'sent' => 'Sent',
      'delivered' => 'Delivered',
      'read' => 'Read',
      'failed' => 'Not Delivered',
      _ => null,
    };
    if (label == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(right: 4, bottom: 4),
      child: Text(label,
          textAlign: TextAlign.right,
          style: KText.secondary(context, size: 11).copyWith(
              color: m.status == 'failed' ? const Color(0xFFFF453A) : null, fontWeight: FontWeight.w500)),
    );
  }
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

class _Composer extends StatefulWidget {
  const _Composer({required this.convId, required this.rcs, required this.readOnly});
  final String convId;
  final bool rcs;
  final bool readOnly;

  @override
  State<_Composer> createState() => _ComposerState();
}

class _ComposerState extends State<_Composer> {
  final _ctrl = TextEditingController();
  final _focus = FocusNode();
  Timer? _typingTimer;
  bool _typingSent = false;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void didUpdateWidget(covariant _Composer old) {
    super.didUpdateWidget(old);
    if (old.convId != widget.convId) {
      _stopTyping(old.convId);
      _ctrl.clear();
      _focus.requestFocus();
    }
  }

  void _onChanged() {
    setState(() {}); // toggles send button
    if (!widget.rcs) return; // typing indicators are RCS-only
    if (_ctrl.text.isEmpty) {
      _stopTyping(widget.convId);
      return;
    }
    if (!_typingSent) {
      _typingSent = true;
      AppScope.read(context).setTyping(widget.convId, true);
    }
    _typingTimer?.cancel();
    _typingTimer = Timer(const Duration(seconds: 4), () => _stopTyping(widget.convId));
  }

  void _stopTyping(String convId) {
    _typingTimer?.cancel();
    if (_typingSent) {
      _typingSent = false;
      AppScope.read(context).setTyping(convId, false);
    }
  }

  void _send() {
    final text = _ctrl.text;
    if (text.trim().isEmpty) return;
    _ctrl.clear();
    _stopTyping(widget.convId);
    AppScope.read(context).sendText(widget.convId, text);
  }

  @override
  void dispose() {
    _typingTimer?.cancel();
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = widget.rcs ? KColors.rcsBlue : KColors.smsGreen;
    final canSend = _ctrl.text.trim().isNotEmpty && !widget.readOnly;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Focus(
              onKeyEvent: (node, event) {
                // Enter sends; Shift+Enter inserts a newline.
                if (event is KeyDownEvent &&
                    (event.logicalKey == LogicalKeyboardKey.enter ||
                        event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
                    !HardwareKeyboard.instance.isShiftPressed) {
                  _send();
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: CupertinoTextField(
                controller: _ctrl,
                focusNode: _focus,
                enabled: !widget.readOnly,
                minLines: 1,
                maxLines: 6,
                placeholder: widget.readOnly ? 'Can’t reply to this conversation' : (widget.rcs ? 'RCS Message' : 'Text Message'),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                style: KText.body(context),
                decoration: BoxDecoration(
                  color: KColors.composerFill.resolveFrom(context),
                  border: Border.all(color: KColors.separator.resolveFrom(context)),
                  borderRadius: BorderRadius.circular(18),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          GestureDetector(
            onTap: canSend ? _send : null,
            child: AnimatedOpacity(
              duration: const Duration(milliseconds: 120),
              opacity: canSend ? 1 : 0.35,
              child: Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
                child: const Icon(CupertinoIcons.arrow_up, color: Color(0xFFFFFFFF), size: 20),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
