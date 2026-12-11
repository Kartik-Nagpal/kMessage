import 'dart:async';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:super_sliver_list/super_sliver_list.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kPrimaryButton;
import 'package:flutter/services.dart';

import '../../services/audio_playback.dart' show clipTime;
import '../../services/clipboard_content.dart';
import 'scope.dart';
import 'audio_tile.dart';
import 'chat_list.dart' show conversationMenu;
import 'context_menu.dart';
import 'motion.dart';
import 'pane_stack.dart';
import 'share_picker.dart';
import '../shared/text_tools.dart';
import 'theme.dart';
import '../shared/video_viewer.dart';

/// The six tapbacks, mapped to Google's native reaction types so they
/// render as real reactions on Android (‼️ → 😮, ❓ → 🤔).
const tapbacks = ['❤️', '👍', '👎', '😂', '😮', '🤔'];

const _revealWidth = 72.0; // how far bubbles slide to reveal timestamps
const _replyTrigger = 64.0; // swipe-right distance that triggers reply

class ConversationView extends StatefulWidget {
  const ConversationView({super.key, required this.convId, this.onBack});
  final String convId;

  /// Phone layout: shows a back button in the header.
  final VoidCallback? onBack;

  @override
  State<ConversationView> createState() => _ConversationViewState();
}

class _ConversationViewState extends State<ConversationView> with SingleTickerProviderStateMixin {
  final _scroll = ScrollController();
  final _list = ListController();
  String? _jumpedTo;

  /// Scrolls to the search hit once it is in the thread.
  void _maybeJump(Scope s, List<Message> msgs, bool typing) {
    final target = s.highlightMessageId;
    if (target == null) _jumpedTo = null;
    if (target == null || target == _jumpedTo) return;
    final i = msgs.indexWhere((m) => m.id == target);
    if (i < 0) return;
    _jumpedTo = target;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_list.isAttached) return;
      _list.jumpToItem(index: i + (typing ? 1 : 0), scrollController: _scroll, alignment: 0.5);
    });
  }

  /// 0…_revealWidth: how far all bubbles are shifted left to show times.
  late final AnimationController _reveal = AnimationController.unbounded(vsync: this);
  double _revealRaw = 0; // finger travel before rubber-banding

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      // Reversed list: maxScrollExtent is the top (oldest messages).
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 400) {
        Scope.read(context).thread(widget.convId).loadOlder();
      }
      // A window opened at an old message (a search hit) has newer
      // messages below it still to load.
      if (_scroll.position.pixels < 400) Scope.read(context).thread(widget.convId).loadNewer();
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    _list.dispose();
    _reveal.dispose();
    super.dispose();
  }

  // A horizontal drag in the thread either reveals timestamps (leftwards) or,
  // on the phone layout, goes back to the list (rightwards), as decided by
  // its first movement. Replies claim rightward drags on RCS bubbles first.
  bool? _dragBack;
  PaneStackState? _pane;

  void _threadDrag(double dx) {
    if (_dragBack == null) {
      _pane = dx > 0 && _reveal.value <= 0.5 ? PaneStack.maybeOf(context) : null;
      _dragBack = _pane?.startBackDrag() ?? false;
    }
    if (_dragBack!) {
      _pane!.updateBackDrag(dx);
    } else {
      _revealBy(dx);
    }
  }

  void _threadDragEnd([double velocity = 0]) {
    final back = _dragBack ?? false;
    _dragBack = null;
    if (back) {
      _pane?.endBackDrag(velocity);
    } else {
      _revealEnd(velocity);
    }
  }

  void _revealBy(double dx) {
    if (_reveal.isAnimating) {
      // Caught mid spring-back: continue from where the bubbles are.
      _reveal.stop();
      _revealRaw = unRubber(_reveal.value.clamp(0, double.infinity), 0, _revealWidth, 240);
    }
    _revealRaw = (_revealRaw - dx).clamp(0, double.infinity);
    // Gives way freely up to the timestamp column, then rubber-bands.
    _reveal.value = rubberClamp(_revealRaw, 0, _revealWidth, 240);
  }

  void _revealEnd([double velocity = 0]) {
    _revealRaw = 0;
    springTo(_reveal, 0, velocity: -velocity);
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    final conv = s.conversation(widget.convId);
    if (conv == null) return const SizedBox.shrink();
    // The chat's messages are their own store: only this view follows it.
    return ListenableBuilder(listenable: s.thread(widget.convId), builder: (context, _) => _build(context, s, conv));
  }

  Widget _build(BuildContext context, Scope s, Chat conv) {
    final thread = s.thread(widget.convId);
    final msgs = thread.all;
    final typing = s.isTyping(widget.convId);
    final accent = conv.isRcs ? KColors.rcsBlue : KColors.smsGreen;
    final statusIdx = msgs.indexWhere((m) => m.fromMe && !m.isTombstone);
    final byId = {for (final m in msgs) m.id: m};
    _maybeJump(s, msgs, typing);

    final body = _thread(context, s, conv, msgs, typing, accent, statusIdx, byId);
    // Desktop: files, or a picture dragged from a web page, dropped anywhere
    // on the chat join the attachment tray.
    if (Platform.isAndroid || conv.readOnly) return body;
    return DropTarget(
      onDragEntered: (_) => setState(() => _dropping = true),
      onDragExited: (_) => setState(() => _dropping = false),
      onDragDone: (d) {
        setState(() => _dropping = false);
        dropAttachments(s, widget.convId, [for (final f in d.files) f.path]);
      },
      child: Stack(
        children: [
          body,
          if (_dropping)
            Positioned.fill(
              child: IgnorePointer(
                child: Container(
                  key: const ValueKey('drop-overlay'),
                  margin: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.12),
                    border: Border.all(color: accent, width: 2),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  alignment: Alignment.center,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Icon(CupertinoIcons.paperclip, size: 34, color: accent),
                    const SizedBox(height: 8),
                    Text('Drop to attach', style: KText.body(context).copyWith(fontWeight: FontWeight.w600)),
                  ]),
                ),
              ),
            ),
        ],
      ),
    );
  }

  bool _dropping = false;

  Widget _thread(BuildContext context, Scope s, Chat conv, List<Message> msgs, bool typing, Color accent,
      int statusIdx, Map<String, Message> byId) {
    final thread = s.thread(widget.convId);
    return Column(
      children: [
        _Header(conv: conv, onBack: widget.onBack),
        Container(height: 0.5, color: KColors.separator.resolveFrom(context)),
        Expanded(
          // Swiping left anywhere in the thread reveals timestamps.
          child: GestureDetector(
            onHorizontalDragUpdate: (d) => _threadDrag(d.delta.dx),
            onHorizontalDragEnd: (d) => _threadDragEnd(d.primaryVelocity ?? 0),
            onHorizontalDragCancel: _threadDragEnd,
            child: SuperListView.builder(
              controller: _scroll,
              listController: _list,
              reverse: true,
              physics: kListPhysics,
              // Phone: dragging the thread hides the keyboard (Flutter can't
              // make it follow the finger).
              keyboardDismissBehavior: widget.onBack != null && Platform.isAndroid
                  ? ScrollViewKeyboardDismissBehavior.onDrag
                  : ScrollViewKeyboardDismissBehavior.manual,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              itemCount: msgs.length + 1 + (typing ? 1 : 0),
              itemBuilder: (context, i) {
                if (typing) {
                  if (i == 0) return const _TypingBubble();
                  i -= 1;
                }
                if (i == msgs.length) return _TopLoader(thread: thread);
                final m = msgs[i];
                final older = i + 1 < msgs.length ? msgs[i + 1] : null;
                final newer = i > 0 ? msgs[i - 1] : null;
                final showHeader = older == null || m.at.difference(older.at).inMinutes >= 60;
                final sameAsNewer = newer != null &&
                    newer.fromMe == m.fromMe &&
                    newer.senderId == m.senderId &&
                    !newer.isTombstone &&
                    newer.at.difference(m.at).inMinutes < 60;
                final sameAsOlder =
                    !showHeader && older.fromMe == m.fromMe && older.senderId == m.senderId && !older.isTombstone;
                return AnimatedContainer(
                  duration: const Duration(milliseconds: 400),
                  decoration: BoxDecoration(
                    color: s.highlightMessageId == m.id ? KColors.searchHighlight.resolveFrom(context) : null,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (showHeader)
                      Padding(
                        padding: const EdgeInsets.only(top: 14, bottom: 6),
                        child: Text(headerTime(m.at),
                            textAlign: TextAlign.center, style: KText.secondary(context, size: 11)),
                      ),
                    if (m.isTombstone)
                      _Tombstone(m)
                    else
                      _RevealRow(
                        reveal: _reveal,
                        time: m.at,
                        fromMe: m.fromMe,
                        child: _MessageBubble(
                          message: m,
                          replyTo: m.replyToId.isNotEmpty ? (byId[m.replyToId] ?? _missingReply) : null,
                          accent: m.isSms ? KColors.smsGreen : accent,
                          tail: !sameAsNewer,
                          myId: s.myParticipantId(conv.id),
                          senderName: conv.isGroup && !m.fromMe && !sameAsOlder
                              ? (m.senderName.isNotEmpty ? m.senderName : conv.participantName(m.senderId))
                              : null,
                          onRevealDrag: _threadDrag,
                          onRevealEnd: _threadDragEnd,
                        ),
                      ),
                    if (i == statusIdx || (m.fromMe && m.isFailed)) _StatusLabel(m),
                  ],
                  ),
                );
              },
            ),
          ),
        ),
        for (final m in thread.scheduled) _ScheduledBubble(m),
        _Composer(convId: widget.convId, rcs: conv.isRcs, readOnly: conv.readOnly),
      ],
    );
  }
}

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

class _Header extends StatelessWidget {
  const _Header({required this.conv, this.onBack});
  final Chat conv;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    // Same background as the thread below (a different shade read as a
    // discoloured band); the hairline separator under it marks the edge.
    // Clicking the name opens the chat's details page (people, settings,
    // photos, files, links), right-click or
    // long-press gives the quick menu.
    void menu(Offset at) => showContextMenu(context, position: at, items: conversationMenu(context, conv));
    final header = GestureDetector(
        key: const ValueKey('conv-header'),
        behavior: HitTestBehavior.opaque,
        onTap: () {
          // Off the message box first, so the keyboard doesn't stay up
          // over the details page.
          FocusManager.instance.primaryFocus?.unfocus();
          Scope.read(context).openDetails(conv.id);
        },
        onSecondaryTapUp: (d) => menu(d.globalPosition),
        onLongPressStart: (d) => menu(d.globalPosition),
        child: Column(
          children: [
            Avatar(name: conv.name, isGroup: conv.isGroup, size: 46, photoKey: conv.photoKey, color: conv.avatarColor),
            const SizedBox(height: 4),
            Row(mainAxisSize: MainAxisSize.min, children: [
              Flexible(
                child: Text(conv.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: KText.secondary(context, size: 12).copyWith(color: KColors.primaryText.resolveFrom(context))),
              ),
              Icon(CupertinoIcons.chevron_forward, size: 10, color: KColors.secondaryText.resolveFrom(context)),
            ]),
          ],
        ),
      );
    return Container(
      color: KColors.background.resolveFrom(context),
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: onBack == null
          ? header
          : Stack(children: [
              Padding(padding: const EdgeInsets.symmetric(horizontal: 48), child: header),
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                child: CupertinoButton(
                  key: const ValueKey('conv-back'),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  onPressed: onBack,
                  child: const Icon(CupertinoIcons.chevron_back, size: 28),
                ),
              ),
            ]),
    );
  }
}

class _TopLoader extends StatelessWidget {
  const _TopLoader({required this.thread});
  final ThreadStore thread;

  @override
  Widget build(BuildContext context) {
    if (thread.loadingOlder) {
      return const Padding(padding: EdgeInsets.all(12), child: CupertinoActivityIndicator());
    }
    return const SizedBox(height: 12);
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

/// Inline image that downloads (once, cached on disk) and opens a viewer on tap.
class _MediaImage extends StatelessWidget {
  const _MediaImage({required this.message, required this.index});
  final Message message;
  final int index;

  @override
  Widget build(BuildContext context) {
    final s = Scope.read(context);
    final media = message.attachments[index];
    final aspect = media.width > 0 && media.height > 0 ? media.width / media.height : 4 / 3;
    // Older pictures often come with only a thumbnail (or nothing): show the
    // thumbnail and ask the phone for the full file, which replaces it when
    // the phone's update arrives.
    if (!media.hasFull) s.media.requestFull(message, index);
    // What can be shown now: the picture, else the phone's preview of it.
    final shown = media.hasFull || media.hasThumbnail;
    return FutureBuilder<String?>(
      key: ValueKey('${message.key}/$index/${media.hasFull}'),
      future: !shown ? Future.value(null) : s.media.file(message, index, thumbnail: !media.hasFull),
      builder: (context, snap) {
        final path = snap.data;
        final Widget placeholder;
        if (snap.connectionState != ConnectionState.done) {
          placeholder = const CupertinoActivityIndicator();
        } else if (!shown) {
          // Waiting on the phone; tap asks again.
          placeholder = GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => s.media.requestFull(message, index, retry: true),
            child: Center(child: Icon(CupertinoIcons.photo, color: KColors.secondaryText.resolveFrom(context))),
          );
        } else {
          placeholder = Icon(CupertinoIcons.exclamationmark_triangle, color: KColors.secondaryText.resolveFrom(context));
        }
        return ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: SizedBox(
            width: 260,
            child: AspectRatio(
              aspectRatio: aspect.clamp(0.4, 2.5),
              child: path == null
                  ? Container(
                      color: KColors.incomingBubble.resolveFrom(context),
                      alignment: Alignment.center,
                      child: placeholder,
                    )
                  : GestureDetector(
                      onTap: () => openImageViewer(context, path),
                      child: Image.file(File(path), fit: BoxFit.cover, cacheWidth: 520),
                    ),
            ),
          ),
        );
      },
    );
  }

}

/// A picture full screen (pinch or scroll to zoom, tap to close).
void openImageViewer(BuildContext context, String path) {
  Navigator.of(context).push(PageRouteBuilder<void>(
    opaque: false,
    barrierDismissible: true,
    pageBuilder: (ctx, _, _) => GestureDetector(
      onTap: () => Navigator.pop(ctx),
      child: Container(
        color: const Color(0xEE000000),
        child: InteractiveViewer(child: Center(child: Image.file(File(path)))),
      ),
    ),
  ));
}

/// A video in a bubble: its thumbnail with a play button. Tapping downloads
/// the full video (once) and plays it full screen.
class _MediaVideo extends StatefulWidget {
  const _MediaVideo({required this.message, required this.index});
  final Message message;
  final int index;
  Attachment get media => message.attachments[index];

  @override
  State<_MediaVideo> createState() => _MediaVideoState();
}

class _MediaVideoState extends State<_MediaVideo> {
  bool _loading = false;
  bool _failed = false;

  Future<void> _play() async {
    if (_loading) return;
    final s = Scope.read(context);
    final media = widget.media;
    if (!media.hasFull) {
      // Only the thumbnail so far: ask the phone for the video itself.
      s.media.requestFull(widget.message, widget.index, retry: true);
      setState(() => _failed = true);
      return;
    }
    setState(() {
      _loading = true;
      _failed = false;
    });
    final path = await s.media.file(widget.message, widget.index);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _failed = path == null;
    });
    if (path != null) openVideoViewer(context, path);
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.read(context);
    final media = widget.media;
    final id = '${widget.message.key}/${widget.index}';
    if (!media.hasFull) s.media.requestFull(widget.message, widget.index);
    final aspect = media.width > 0 && media.height > 0 ? media.width / media.height : 16 / 9;
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: SizedBox(
        width: 260,
        child: AspectRatio(
          aspectRatio: aspect.clamp(0.4, 2.5),
          child: GestureDetector(
            key: ValueKey('video-$id'),
            behavior: HitTestBehavior.opaque,
            onTap: _play,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Container(color: const Color(0xFF1C1C1E)),
                FutureBuilder<String?>(
                  key: ValueKey('still-$id/${media.hasFull}'),
                  future: s.media.videoThumb(widget.message, widget.index),
                  builder: (context, snap) => snap.data == null
                      ? const SizedBox.shrink()
                      : Image.file(File(snap.data!), fit: BoxFit.cover, cacheWidth: 520),
                ),
                Center(
                  child: Container(
                    width: 52,
                    height: 52,
                    decoration: const BoxDecoration(color: Color(0x99000000), shape: BoxShape.circle),
                    child: _loading
                        ? const CupertinoActivityIndicator(color: Color(0xFFFFFFFF))
                        : Icon(
                            _failed ? CupertinoIcons.arrow_clockwise : CupertinoIcons.play_fill,
                            key: const ValueKey('video-play'),
                            color: const Color(0xFFFFFFFF),
                            size: 26,
                          ),
                  ),
                ),
              ],
            ),
          ),
        ),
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

/// Things dropped on a chat: file paths, or the URL of a picture dragged
/// out of a web page (fetched, then attached).
void dropAttachments(Scope s, String convId, List<String> dropped) {
  final files = <String>[];
  for (final d in dropped) {
    final uri = Uri.tryParse(d);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      s.addAttachmentUrl(convId, uri);
    } else if (d.isNotEmpty) {
      files.add(d);
    }
  }
  if (files.isNotEmpty) s.addAttachmentFiles(convId, files);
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
  final _capitalizer = SentenceCapitalizer();
  final _focus = FocusNode();
  Timer? _typingTimer;
  Timer? _draftTimer;
  bool _typingSent = false;
  Scope? _state; // kept for dispose, where the tree can't be searched
  ComposerStore? _store;

  void _onStore() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_state != null) return;
    final s = _state = Scope.read(context);
    // Attachments and the reply target live in the chat's composer store.
    _store = s.composer(widget.convId)..addListener(_onStore);
    // The chat's unsent text comes back. Set before listening, so restoring
    // it doesn't tell the other side we are typing.
    final draft = s.draftText(widget.convId);
    if (draft.isNotEmpty) {
      _ctrl.text = draft;
      _ctrl.selection = TextSelection.collapsed(offset: draft.length);
    }
    _ctrl.addListener(_onChanged);
  }

  // --- Voice message -------------------------------------------------------
  // The microphone button (RCS chats, empty composer) records in two ways:
  // a tap starts a recording that Stop puts in the attachment tray; holding
  // it records while held and sends on release (slide away to cancel).
  // Recording starts on the press either way, so nothing said is lost; how
  // long the press lasts decides which it was.
  static const _holdAfter = Duration(milliseconds: 500);
  static const _cancelDistance = 80.0;

  _Rec _rec = _Rec.idle;
  String? _recPath;
  DateTime? _recStart;
  Duration _recElapsed = Duration.zero;
  double _recLevel = 0;
  Timer? _recTimer;
  StreamSubscription<double>? _recLevelSub;
  bool _micDown = false;
  bool _pressStartedRec = false;
  Offset _micOrigin = Offset.zero;
  DateTime _micDownAt = DateTime(0);
  bool _cancelArmed = false;

  bool get _recording => _rec != _Rec.idle;

  /// The press has lasted long enough to be a hold.
  bool get _holding => _micDown && _pressStartedRec && clock.now().difference(_micDownAt) >= _holdAfter;

  void _micPointerDown(PointerDownEvent e) {
    if (e.kind == PointerDeviceKind.mouse && e.buttons != kPrimaryButton) return;
    _micDown = true;
    _micOrigin = e.position;
    _micDownAt = clock.now();
    _cancelArmed = false;
    _pressStartedRec = _rec == _Rec.idle;
    if (_pressStartedRec) _beginRecording();
  }

  void _micPointerMove(PointerMoveEvent e) {
    if (!_holding || _rec != _Rec.recording) return;
    final armed = (e.position - _micOrigin).distance > _cancelDistance;
    if (armed == _cancelArmed) return;
    armed ? Haptics.arm() : Haptics.tick();
    setState(() => _cancelArmed = armed);
  }

  void _micPointerUp(PointerEvent e) {
    if (!_micDown) return;
    final held = _holding;
    _micDown = false;
    if (_rec != _Rec.recording) return; // still starting: it carries on as a tap
    if (!_pressStartedRec) {
      _finishRecording(send: false); // Stop: into the tray
    } else if (held) {
      _cancelArmed ? _cancelRecording() : _finishRecording(send: true);
    } else {
      setState(() {}); // a tap: keeps recording, now with Cancel and Stop
    }
  }

  Future<void> _beginRecording() async {
    final s = _state!;
    setState(() => _rec = _Rec.starting);
    String? path;
    try {
      final why = await s.recorder.unavailable();
      if (!mounted) return;
      if (why != null) {
        s.showError(why);
        setState(() => _rec = _Rec.idle);
        return;
      }
      path = await s.newVoicePath(widget.convId);
      if (path == null) {
        if (mounted) setState(() => _rec = _Rec.idle);
        return;
      }
      await s.recorder.start(path);
    } on Object catch (e) {
      debugPrint('recording failed to start: $e');
      if (path != null) s.discardVoice(widget.convId, path);
      if (!mounted) return;
      s.showError('Couldn’t start recording.');
      setState(() => _rec = _Rec.idle);
      return;
    }
    if (!mounted) {
      await s.recorder.cancel();
      s.discardVoice(widget.convId, path);
      return;
    }
    Haptics.arm();
    _recPath = path;
    _recStart = clock.now();
    _recLevelSub = s.recorder.level.listen((v) {
      if (mounted) setState(() => _recLevel = v);
    }, onError: (Object _) {});
    _recTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      final elapsed = clock.now().difference(_recStart!);
      if (elapsed >= App.maxVoiceMessage) {
        // As long as a voice message gets: it waits in the tray.
        _micDown = false;
        _finishRecording(send: false);
      } else {
        setState(() => _recElapsed = elapsed);
      }
    });
    setState(() {
      _rec = _Rec.recording;
      _recElapsed = Duration.zero;
      _recLevel = 0;
    });
  }

  String? _endRecording() {
    _recTimer?.cancel();
    _recLevelSub?.cancel();
    final path = _recPath;
    _recPath = null;
    _micDown = false;
    _cancelArmed = false;
    if (mounted) setState(() => _rec = _Rec.idle);
    return path;
  }

  Future<void> _finishRecording({required bool send}) async {
    if (_rec != _Rec.recording) return;
    final s = _state!;
    final path = _endRecording();
    if (path == null) return;
    var ok = false;
    try {
      ok = await s.recorder.stop();
    } on Object catch (e) {
      debugPrint('recording failed to stop: $e');
    }
    if (!ok) {
      s.discardVoice(widget.convId, path);
      s.showError('Nothing was recorded.');
    } else if (send) {
      unawaited(s.sendFile(widget.convId, path));
    } else {
      s.addAttachmentFiles(widget.convId, [path]);
    }
    if (mounted) _focus.requestFocus();
  }

  Future<void> _cancelRecording() async {
    if (_rec != _Rec.recording) return;
    final s = _state!;
    final path = _endRecording();
    try {
      await s.recorder.cancel();
    } on Object catch (e) {
      debugPrint('recording failed to cancel: $e');
    }
    if (path != null) s.discardVoice(widget.convId, path);
    if (mounted) _focus.requestFocus();
  }

  void _saveDraft() {
    _draftTimer?.cancel();
    _state?.setDraftText(widget.convId, _ctrl.text);
  }

  void _onChanged() {
    setState(() {}); // toggles send button
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 500), _saveDraft);
    if (!widget.rcs) return; // typing indicators are RCS-only
    if (_ctrl.text.isEmpty) {
      _stopTyping();
      return;
    }
    if (!_typingSent) {
      _typingSent = true;
      Scope.read(context).setTyping(widget.convId, true);
    }
    _typingTimer?.cancel();
    _typingTimer = Timer(const Duration(seconds: 4), _stopTyping);
  }

  void _stopTyping() {
    _typingTimer?.cancel();
    if (_typingSent) {
      _typingSent = false;
      Scope.read(context).setTyping(widget.convId, false);
    }
  }

  void _send() {
    final s = Scope.read(context);
    final text = _ctrl.text;
    if (text.trim().isEmpty && s.attachments(widget.convId).isEmpty) return;
    _ctrl.clear();
    _capitalizer.reset();
    _stopTyping();
    s.sendDraft(widget.convId, text);
  }

  void _sendLaterMenu(Offset at) {
    showContextMenu(context, position: at, items: [
      MenuItem('Send Later…', CupertinoIcons.clock, _sendLater),
    ]);
  }

  Future<void> _sendLater() async {
    final s = Scope.read(context);
    final at = await pickSendTime(context);
    if (at == null || !mounted) return;
    // The attachments in the tray go with it.
    s.scheduleDraft(widget.convId, _ctrl.text, at);
    _ctrl.clear();
    _capitalizer.reset();
    _stopTyping();
  }

  /// Paste: copied files or a copied picture join the attachment tray;
  /// anything else pastes as text. Files come first (a file manager also
  /// puts their paths on the clipboard as text), then text (apps that copy
  /// text often add a picture of it), then a picture.
  Future<void> _paste() async {
    final s = Scope.read(context);
    final files = [
      for (final f in await ClipboardContent.files())
        if (File(f).existsSync()) f
    ];
    if (files.isNotEmpty) {
      s.addAttachmentFiles(widget.convId, files);
      return;
    }
    final text = await ClipboardContent.text();
    if (text.isNotEmpty) {
      final v = _ctrl.value;
      final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
      _ctrl.value = TextEditingValue(
        text: sel.textBefore(v.text) + text + sel.textAfter(v.text),
        selection: TextSelection.collapsed(offset: sel.start + text.length),
      );
      return;
    }
    final image = await ClipboardContent.image();
    if (image != null && image.isNotEmpty) await s.addAttachmentBytes(widget.convId, image);
  }

  Future<void> _attach() async {
    final s = Scope.read(context);
    // Picked files wait in the tray above the text box until Send.
    final files = await openFiles(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Images & video', extensions: ['jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'mp4', 'mov']),
        XTypeGroup(label: 'All files'),
      ],
    );
    if (files.isEmpty) return;
    s.addAttachmentFiles(widget.convId, files.map((f) => f.path));
    _focus.requestFocus();
  }

  @override
  void dispose() {
    _typingTimer?.cancel();
    _saveDraft();
    _store?.removeListener(_onStore);
    if (_recPath case final path?) {
      // Left the chat mid-recording: it is dropped.
      _recTimer?.cancel();
      _recLevelSub?.cancel();
      final s = _state!;
      s.recorder.cancel().whenComplete(() => s.discardVoice(widget.convId, path)).ignore();
    }
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    final prefill = s.takeComposerPrefill(widget.convId);
    if (prefill != null) {
      // Added after what is already typed (a draft), never over it.
      final text = _ctrl.text.trim().isEmpty ? prefill : '${_ctrl.text.trimRight()}\n$prefill';
      _ctrl.text = text;
      _ctrl.selection = TextSelection.collapsed(offset: text.length);
    }
    final reply = s.replyTo(widget.convId);
    final accent = widget.rcs ? KColors.rcsBlue : KColors.smsGreen;
    final attached = s.attachments(widget.convId);
    final canSend = (_ctrl.text.trim().isNotEmpty || attached.isNotEmpty) && !widget.readOnly;
    // Send Later takes what Send would: the text and the attachments.
    final canSchedule = canSend;
    // Nothing to send yet: the button records a voice message instead.
    final showMic = _recording ||
        (widget.rcs && !widget.readOnly && _ctrl.text.trim().isEmpty && attached.isEmpty);
    final holding = _holding && _rec == _Rec.recording;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (reply != null)
            Container(
              margin: const EdgeInsets.only(bottom: 6, left: 40),
              padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
              decoration: BoxDecoration(
                color: KColors.incomingBubble.resolveFrom(context),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Icon(CupertinoIcons.reply, size: 14, color: KColors.secondaryText.resolveFrom(context)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(reply.text.isNotEmpty ? reply.text : 'Attachment',
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: KText.secondary(context)),
                  ),
                  GestureDetector(
                    onTap: () => s.setReplyTo(widget.convId, null),
                    child: Icon(CupertinoIcons.xmark_circle_fill,
                        size: 18, color: KColors.secondaryText.resolveFrom(context)),
                  ),
                ],
              ),
            ),
          if (attached.isNotEmpty)
            _AttachmentTray(paths: attached, onRemove: (path) => s.removeAttachment(widget.convId, path)),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              GestureDetector(
                key: ValueKey(_recording ? 'record-cancel' : 'attach-button'),
                onTap: _recording ? _cancelRecording : (widget.readOnly ? null : _attach),
                child: Container(
                  width: 32,
                  height: 32,
                  margin: const EdgeInsets.only(right: 8),
                  decoration: BoxDecoration(color: KColors.incomingBubble.resolveFrom(context), shape: BoxShape.circle),
                  child: Icon(_recording ? CupertinoIcons.xmark : CupertinoIcons.plus,
                      size: 18, color: KColors.secondaryText.resolveFrom(context)),
                ),
              ),
              if (_recording)
                Expanded(
                  child: _RecordingBar(
                    elapsed: _recElapsed,
                    level: _recLevel,
                    hint: _rec == _Rec.starting
                        ? 'Starting…'
                        : !holding
                            ? ''
                            : (_cancelArmed ? 'Release to cancel' : 'Release to send · slide away to cancel'),
                  ),
                )
              else
              Expanded(
                child: Focus(
                  onKeyEvent: (node, event) {
                    if (event is! KeyDownEvent) return KeyEventResult.ignored;
                    // Enter sends (Shift+Enter newline), or Ctrl+Enter sends when
                    // "Enter sends" is off. Esc cancels a reply.
                    final isEnter = event.logicalKey == LogicalKeyboardKey.enter ||
                        event.logicalKey == LogicalKeyboardKey.numpadEnter;
                    final kb = HardwareKeyboard.instance;
                    if (isEnter &&
                        (s.settings.enterToSend ? !kb.isShiftPressed : kb.isControlPressed)) {
                      _send();
                      return KeyEventResult.handled;
                    }
                    if (event.logicalKey == LogicalKeyboardKey.keyV &&
                        (kb.isControlPressed || kb.isMetaPressed) &&
                        !kb.isAltPressed &&
                        !widget.readOnly) {
                      _paste();
                      return KeyEventResult.handled;
                    }
                    if (event.logicalKey == LogicalKeyboardKey.escape && reply != null) {
                      s.setReplyTo(widget.convId, null);
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: CupertinoTextField(
                    controller: _ctrl,
                    focusNode: _focus,
                    textCapitalization: composerCapitalization(s.settings.autoCapitalize),
                    inputFormatters: composerFormatters(s.settings.autoCapitalize, _capitalizer),
                    enabled: !widget.readOnly,
                    // Pictures, GIFs and stickers from the Android keyboard.
                    contentInsertionConfiguration: ContentInsertionConfiguration(
                      allowedMimeTypes: const ['image/png', 'image/gif', 'image/jpeg', 'image/webp'],
                      onContentInserted: (c) {
                        final data = c.data;
                        if (data == null || data.isEmpty) return;
                        final last = Uri.tryParse(c.uri)?.pathSegments.lastOrNull ?? '';
                        s.addAttachmentBytes(widget.convId, data,
                            mime: c.mimeType, name: last.contains('.') ? last : '');
                      },
                    ),
                    // The toolbar's Paste also takes pictures. Android only
                    // offers Paste when the clipboard has text, so add it.
                    contextMenuBuilder: (context, editable) {
                      final items = editable.contextMenuButtonItems.toList();
                      void paste() {
                        editable.hideToolbar();
                        _paste();
                      }

                      final i = items.indexWhere((b) => b.type == ContextMenuButtonType.paste);
                      if (i >= 0) {
                        items[i] = items[i].copyWith(onPressed: paste);
                      } else if (Platform.isAndroid && !widget.readOnly) {
                        items.insert(0, ContextMenuButtonItem(type: ContextMenuButtonType.paste, onPressed: paste));
                      }
                      return CupertinoAdaptiveTextSelectionToolbar.buttonItems(
                          anchors: editable.contextMenuAnchors, buttonItems: items);
                    },
                    minLines: 1,
                    maxLines: 6,
                    placeholder: widget.readOnly
                        ? 'Can’t reply to this conversation'
                        : (widget.rcs ? 'RCS Message' : 'Text Message'),
                    // Text starts where the 18px corner radius ends (14px sat a
                    // hair too far left).
                    padding: const EdgeInsets.fromLTRB(16, 8, 14, 8),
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
              if (showMic)
                // A Listener, not a tap recognizer: the press, its length and
                // where it is let go all matter. It stays in place while
                // recording, so the press that started it is followed through.
                Listener(
                  key: const ValueKey('mic-button'),
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: _micPointerDown,
                  onPointerMove: _micPointerMove,
                  onPointerUp: _micPointerUp,
                  onPointerCancel: _micPointerUp,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 120),
                    width: 32,
                    height: 32,
                    transform: Matrix4.diagonal3Values(holding ? 1.25 : 1, holding ? 1.25 : 1, 1),
                    transformAlignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: !_recording
                          ? KColors.incomingBubble.resolveFrom(context)
                          : (_cancelArmed ? KColors.secondaryText.resolveFrom(context) : const Color(0xFFFF453A)),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      // Recording from a tap: this is Stop.
                      _rec == _Rec.recording && !_micDown ? CupertinoIcons.stop_fill : CupertinoIcons.mic_fill,
                      size: _rec == _Rec.recording && !_micDown ? 14 : 18,
                      color: _recording ? const Color(0xFFFFFFFF) : KColors.secondaryText.resolveFrom(context),
                    ),
                  ),
                )
              else
              GestureDetector(
                key: const ValueKey('send-button'),
                onTap: canSend ? _send : null,
                // Right-click / long-press: Send Later…
                onSecondaryTapUp: canSchedule ? (d) => _sendLaterMenu(d.globalPosition) : null,
                onLongPressStart: canSchedule ? (d) => _sendLaterMenu(d.globalPosition) : null,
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
        ],
      ),
    );
  }
}

enum _Rec { idle, starting, recording }

/// What the message box shows while a voice message is being recorded: a
/// red dot that follows the loudness, the time, and what letting go will do.
class _RecordingBar extends StatelessWidget {
  const _RecordingBar({required this.elapsed, required this.level, required this.hint});
  final Duration elapsed;
  final double level;
  final String hint;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('recording-bar'),
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: KColors.composerFill.resolveFrom(context),
        border: Border.all(color: KColors.separator.resolveFrom(context)),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 16,
            child: Center(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                width: 8 + 8 * level,
                height: 8 + 8 * level,
                decoration: const BoxDecoration(color: Color(0xFFFF453A), shape: BoxShape.circle),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(clipTime(elapsed),
              style: KText.body(context).copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
          const SizedBox(width: 10),
          Expanded(
            child: Text(hint, maxLines: 1, overflow: TextOverflow.ellipsis, style: KText.secondary(context, size: 12)),
          ),
        ],
      ),
    );
  }
}

/// Attachments waiting for Send: thumbnails in a row that scrolls sideways,
/// each with an ✕ to take it out of the message.
class _AttachmentTray extends StatelessWidget {
  const _AttachmentTray({required this.paths, required this.onRemove});
  final List<String> paths;
  final void Function(String path) onRemove;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 84,
      margin: const EdgeInsets.only(left: 40, bottom: 6),
      child: ListView.separated(
        key: const ValueKey('attachment-tray'),
        scrollDirection: Axis.horizontal,
        itemCount: paths.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, i) => _AttachmentChip(
          key: ValueKey('attachment-${paths[i]}'),
          path: paths[i],
          onRemove: () => onRemove(paths[i]),
        ),
      ),
    );
  }
}

class _AttachmentChip extends StatelessWidget {
  const _AttachmentChip({super.key, required this.path, required this.onRemove});
  final String path;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final s = Scope.read(context);
    // The file as a message with one attachment, so the tiles that show
    // attachments can show it before it is sent.
    final draft = draftAttachment(path);
    final media = draft.attachments.first;
    final secondary = KColors.secondaryText.resolveFrom(context);
    Widget fileTile(IconData icon) => Padding(
      padding: const EdgeInsets.all(6),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 22, color: secondary),
          const SizedBox(height: 4),
          Text(
            media.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: KText.secondary(context, size: 10),
          ),
        ],
      ),
    );
    final Widget body;
    if (media.isImage) {
      body = Image.file(
        File(path),
        fit: BoxFit.cover,
        cacheWidth: 200,
        errorBuilder: (_, _, _) => fileTile(CupertinoIcons.photo),
      );
    } else if (media.isVideo) {
      body = Stack(
        fit: StackFit.expand,
        children: [
          Container(color: const Color(0xFF1C1C1E)),
          FutureBuilder<String?>(
            future: s.media.videoThumb(draft, 0),
            builder: (_, snap) =>
                snap.data == null ? const SizedBox.shrink() : Image.file(File(snap.data!), fit: BoxFit.cover),
          ),
          const Center(child: Icon(CupertinoIcons.play_fill, color: Color(0xFFFFFFFF), size: 22)),
        ],
      );
    } else if (media.isAudio) {
      // Tap to hear it before sending.
      body = ListenableBuilder(
        listenable: s.audio,
        builder: (context, _) => GestureDetector(
          key: const ValueKey('attachment-play'),
          behavior: HitTestBehavior.opaque,
          onTap: () => s.audio.toggle(draft.key, path),
          child: fileTile(s.audio.isCurrent(draft.key) && s.audio.playing
              ? CupertinoIcons.pause_fill
              : CupertinoIcons.play_fill),
        ),
      );
    } else {
      body = fileTile(CupertinoIcons.doc);
    }
    return SizedBox(
      width: 84,
      child: Stack(
        children: [
          Positioned.fill(
            top: 6,
            right: 6,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: ColoredBox(color: KColors.incomingBubble.resolveFrom(context), child: body),
            ),
          ),
          Positioned(
            top: 0,
            right: 0,
            child: GestureDetector(
              key: const ValueKey('attachment-remove'),
              onTap: onRemove,
              child: Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  color: const Color(0xCC3A3A3C),
                  shape: BoxShape.circle,
                  border: Border.all(color: const Color(0xFFFFFFFF), width: 1.5),
                ),
                child: const Icon(CupertinoIcons.xmark, size: 11, color: Color(0xFFFFFFFF)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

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
