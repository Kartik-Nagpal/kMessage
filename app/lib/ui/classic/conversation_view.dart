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

// The conversation view is one library in several files:
part 'conversation/header.dart';
part 'conversation/bubble.dart';
part 'conversation/media_tiles.dart';
part 'conversation/status.dart';
part 'composer/composer.dart';
part 'composer/recording_bar.dart';
part 'composer/attachment_tray.dart';
part 'composer/send_later.dart';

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
