import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import '../data/models.dart';
import '../state/app_state.dart';
import '../state/settings.dart';
import 'app_scope.dart';
import 'context_menu.dart';
import 'motion.dart';
import 'settings_page.dart';
import 'swipe_actions.dart';
import 'theme.dart';

/// Sidebar: iMessage pinned-bubble grid above the swipeable conversation list.
class ChatList extends StatefulWidget {
  const ChatList({super.key, required this.onOpen, this.folder, this.compact = false});
  final ValueChanged<String> onOpen;

  /// Which folder this list shows; defaults to the app's current folder.
  /// The phone layout passes it so the inbox can sit under Archived.
  final SidebarFolder? folder;

  /// Phone layout: the search field hides above the list until pulled down,
  /// and dragging the list hides the keyboard (Android).
  final bool compact;

  /// Focused by Ctrl+F.
  static final searchFocus = FocusNode(debugLabel: 'search');

  @override
  State<ChatList> createState() => _ChatListState();
}

class _ChatListState extends State<ChatList> {
  final _search = TextEditingController();
  final _scroll = ScrollController();
  final _searchKey = GlobalKey();

  double get _searchHeight => _searchKey.currentContext?.size?.height ?? 0;
  bool get _searchInUse => _search.text.isNotEmpty || ChatList.searchFocus.hasFocus;

  @override
  void initState() {
    super.initState();
    // iOS Messages: the list opens with the search field tucked away above it.
    if (widget.compact) {
      ChatList.searchFocus.addListener(_onSearchFocus);
      // Reopening the app (the engine outlives the window on Android) starts
      // with search tucked away again, as a fresh launch would.
      _lifecycle = AppLifecycleListener(onShow: () {
        _tucked = false;
        if (mounted) setState(() {});
      });
    }
  }

  AppLifecycleListener? _lifecycle;

  // Set once the search field has been tucked away. The engine can start
  // headless (Android notification listener) long before a window exists,
  // and chats may load after the first frame, so this retries after every
  // build until there's a laid-out list long enough to scroll it away.
  bool _tucked = false;

  void _tuckSearchSoon() {
    if (!widget.compact || _tucked) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _tucked || !_scroll.hasClients || _searchInUse) return;
      final h = _searchHeight;
      final pos = _scroll.position;
      if (h <= 0 || pos.viewportDimension <= 0 || pos.maxScrollExtent < h) return;
      _tucked = true;
      if (pos.pixels < h) _scroll.jumpTo(h);
    });
  }

  // Focusing search (e.g. Ctrl+F) while it's tucked away brings it back.
  void _onSearchFocus() {
    if (ChatList.searchFocus.hasFocus && _scroll.hasClients && _scroll.position.pixels > 0) {
      _scroll.animateTo(0, duration: const Duration(milliseconds: 280), curve: Curves.easeOutCubic);
    }
  }

  /// When a scroll stops with the search field half showing, finish the
  /// motion: reveal it fully or tuck it away, whichever is nearer.
  bool _snapSearch(ScrollEndNotification n) {
    final h = _searchHeight;
    if (!widget.compact || n.depth != 0 || h == 0 || !_scroll.hasClients) return false;
    final px = _scroll.position.pixels;
    if (px > 0.5 && px < h - 0.5) {
      final target = px < h / 2 || _searchInUse ? 0.0 : h;
      Future.microtask(() {
        if (mounted && _scroll.hasClients) {
          _scroll.animateTo(target, duration: const Duration(milliseconds: 280), curve: Curves.easeOutCubic);
        }
      });
    }
    return false;
  }

  @override
  void dispose() {
    _search.dispose();
    ChatList.searchFocus.removeListener(_onSearchFocus);
    _lifecycle?.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _clearSearch() {
    _search.clear();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final onOpen = widget.onOpen;
    final s = AppScope.of(context);
    _tuckSearchSoon();
    final folder = widget.folder ?? s.folder;
    final archive = folder != SidebarFolder.inbox;
    final query = archive ? '' : _search.text.trim();
    final convs = archive ? s.folderConversationsOf(folder) : s.conversations;
    final pins = archive ? const <Conversation>[] : s.pinnedConversations;
    final titleStyle = KText.title(context).copyWith(fontSize: 26, fontWeight: FontWeight.w700);
    final iconColor = KColors.secondaryText.resolveFrom(context);
    final header = Padding(
      padding: EdgeInsets.fromLTRB(archive ? 4 : 16, 14, 12, 8),
      child: Row(children: [
        if (archive)
          CupertinoButton(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(32, 32),
            onPressed: () =>
                s.setFolder(folder == SidebarFolder.spam ? SidebarFolder.archive : SidebarFolder.inbox),
            child: const Icon(CupertinoIcons.chevron_back, size: 24),
          ),
        Expanded(
          child: Text(
              switch (folder) {
                SidebarFolder.inbox => 'Messages',
                SidebarFolder.archive => 'Archived',
                SidebarFolder.spam => 'Spam & Blocked',
              },
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: titleStyle),
        ),
        if (archive && s.isLoading(folder)) const CupertinoActivityIndicator(),
        if (!archive) ...[
          GestureDetector(
            key: const ValueKey('compose-button'),
            onTap: () => s.setComposing(true),
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(CupertinoIcons.square_pencil, size: 22, color: iconColor),
            ),
          ),
          const SizedBox(width: 4),
          GestureDetector(
            key: const ValueKey('archived-button'),
            onTap: () => s.setShowArchived(true),
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(CupertinoIcons.archivebox, size: 22, color: iconColor),
            ),
          ),
          const SizedBox(width: 4),
          const SettingsButton(),
        ],
      ]),
    );
    return Column(
      children: [
        header,
        Expanded(
          child: NotificationListener<ScrollEndNotification>(
            onNotification: _snapSearch,
            child: CustomScrollView(
              controller: _scroll,
              physics: kListPhysics,
              keyboardDismissBehavior: widget.compact && Platform.isAndroid
                  ? ScrollViewKeyboardDismissBehavior.onDrag
                  : ScrollViewKeyboardDismissBehavior.manual,
              slivers: [
                if (!archive)
                  SliverToBoxAdapter(
                    child: Padding(
                      key: _searchKey,
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                      child: CallbackShortcuts(
                        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _clearSearch},
                        child: CupertinoSearchTextField(
                          controller: _search,
                          focusNode: ChatList.searchFocus,
                          placeholder: 'Search',
                          onChanged: (_) => setState(() {}),
                          onSuffixTap: _clearSearch,
                        ),
                      ),
                    ),
                  ),
                if (query.isNotEmpty)
                  ...SearchResultsSlivers.build(context, s, query, onOpen)
                else ...[
                if (folder == SidebarFolder.archive)
                  SliverToBoxAdapter(
                    child: GestureDetector(
                      key: const ValueKey('spam-entry'),
                      behavior: HitTestBehavior.opaque,
                      onTap: () => s.setFolder(SidebarFolder.spam),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 6, 16, 10),
                        child: Row(children: [
                          Icon(CupertinoIcons.hand_raised, size: 18, color: iconColor),
                          const SizedBox(width: 10),
                          Expanded(child: Text('Spam & Blocked', style: KText.title(context).copyWith(fontSize: 15))),
                          Icon(CupertinoIcons.chevron_forward, size: 16, color: iconColor),
                        ]),
                      ),
                    ),
                  ),
                if (pins.isNotEmpty) SliverToBoxAdapter(child: PinnedGrid(pins: pins, onOpen: onOpen)),
                const SliverToBoxAdapter(child: SizedBox(height: 6)),
                if (convs.isEmpty && pins.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Text(
                        switch (folder) {
                          SidebarFolder.inbox => 'No conversations yet',
                          SidebarFolder.archive => s.isLoading(folder) ? 'Loading archived chats…' : 'No archived chats',
                          SidebarFolder.spam => s.isLoading(folder) ? 'Loading…' : 'No spam or blocked chats',
                        },
                        style: KText.secondary(context),
                      ),
                    ),
                  )
                else
                  SliverFixedExtentList(
                    itemExtent: 76 * MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 2.0),
                    delegate: SliverChildBuilderDelegate(
                      childCount: convs.length,
                      (context, i) => _ChatRow(
                        key: ValueKey(convs[i].id),
                        conv: convs[i],
                        selected: convs[i].id == s.selectedId,
                        onTap: () => onOpen(convs[i].id),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Search results: matching chats, then message hits (newest first) from
/// the local index, then backfill progress while history is still loading.
class SearchResultsSlivers {
  static List<Widget> build(BuildContext context, AppState s, String query, ValueChanged<String> onOpen) {
    final r = s.search(query);
    final secondary = KText.secondary(context);
    Widget header(String t) => SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
            child: Text(t, style: KText.secondary(context, size: 12).copyWith(fontWeight: FontWeight.w600)),
          ),
        );
    final b = s.backfill;
    return [
      if (r.conversations.isNotEmpty) ...[
        header('CONVERSATIONS'),
        SliverList.builder(
          itemCount: r.conversations.length,
          itemBuilder: (context, i) {
            final c = r.conversations[i];
            return _ResultRow(
              key: ValueKey('c-${c.id}'),
              conv: c,
              title: c.name,
              subtitle: Text(c.archived ? 'Archived' : shortTime(c.lastMessageAt), style: secondary, maxLines: 1),
              onTap: () => onOpen(c.id),
            );
          },
        ),
      ],
      header(r.messages.isEmpty ? 'MESSAGES' : 'MESSAGES (${r.messages.length}${r.messages.length >= 200 ? '+' : ''})'),
      if (r.messages.isEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Text('No messages found', style: secondary),
          ),
        )
      else
        SliverList.builder(
          itemCount: r.messages.length,
          itemBuilder: (context, i) {
            final h = r.messages[i];
            final c = s.conversation(h.message.conversationId);
            return _ResultRow(
              key: ValueKey('m-${h.message.id}'),
              conv: c,
              title: c?.name ?? 'Unknown chat',
              trailing: shortTime(h.message.timestamp),
              subtitle: _Snippet(h.snippet, fromMe: h.message.fromMe),
              selectable: false,
              onTap: () => s.openMessage(h.message.conversationId, h.message.id, h.message.timestamp),
            );
          },
        ),
      SliverToBoxAdapter(
        child: ListenableBuilder(
          listenable: b,
          builder: (context, _) => !b.running && !s.settings.backfill
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text('Only messages already on this computer are searched. '
                      'Turn on history download in Settings to search everything.', style: secondary),
                )
              : b.running
                  ? Padding(
                      padding: const EdgeInsets.all(16),
                      child: Row(children: [
                        const CupertinoActivityIndicator(radius: 7),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text('Still downloading history (${b.chatsDone} of ${b.chatsTotal} chats)…',
                              style: secondary),
                        ),
                      ]),
                    )
                  : const SizedBox(height: 16),
        ),
      ),
    ];
  }
}

class _ResultRow extends StatelessWidget {
  const _ResultRow(
      {super.key,
      required this.conv,
      required this.title,
      required this.subtitle,
      required this.onTap,
      this.trailing,
      this.selectable = true});
  final bool selectable;
  final Conversation? conv;
  final String title;
  final Widget subtitle;
  final String? trailing;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final selected = selectable && conv != null && s.selectedId == conv!.id;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 8),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? KColors.selectedRow.resolveFrom(context) : null,
          borderRadius: BorderRadius.circular(10),
        ),
        child: DefaultTextStyle.merge(
          style: selected ? const TextStyle(color: Color(0xFFFFFFFF)) : null,
          child: Row(children: [
            Avatar(name: conv?.name ?? '?', isGroup: conv?.isGroup ?? false, size: 36, photoKey: conv?.photoKey ?? '', color: conv?.avatarColor ?? ''),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(
                    child: Text(title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: KText.title(context).copyWith(color: selected ? const Color(0xFFFFFFFF) : null)),
                  ),
                  if (trailing != null) Text(trailing!, style: KText.secondary(context, size: 12)),
                ]),
                const SizedBox(height: 2),
                subtitle,
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Renders an FTS snippet, bolding the \u0001…\u0002 marked matches.
class _Snippet extends StatelessWidget {
  const _Snippet(this.snippet, {required this.fromMe});
  final String snippet;
  final bool fromMe;

  @override
  Widget build(BuildContext context) {
    final base = KText.secondary(context);
    final strong = base.copyWith(fontWeight: FontWeight.w700, color: KColors.primaryText.resolveFrom(context));
    final spans = <TextSpan>[if (fromMe) TextSpan(text: 'You: ', style: base)];
    var bold = false;
    for (final part in snippet.replaceAll('\n', ' ').split(RegExp('[\u0001\u0002]'))) {
      if (part.isNotEmpty) spans.add(TextSpan(text: part, style: bold ? strong : base));
      bold = !bold;
    }
    return Text.rich(TextSpan(children: spans), maxLines: 2, overflow: TextOverflow.ellipsis);
  }
}

/// Shared actions for a conversation (row swipes and right-click menus).
List<MenuItem> conversationMenu(BuildContext context, Conversation c) {
  final s = AppScope.read(context);
  return [
    MenuItem(s.isPinned(c.id) ? 'Unpin' : 'Pin', s.isPinned(c.id) ? CupertinoIcons.pin_slash : CupertinoIcons.pin,
        () => s.togglePin(c.id)),
    MenuItem(s.isUnread(c) ? 'Mark as Read' : 'Mark as Unread',
        s.isUnread(c) ? CupertinoIcons.envelope_open : CupertinoIcons.envelope_badge, () => s.toggleRead(c.id)),
    if (c.isGroup && c.isRcs && !c.blocked)
      MenuItem('Rename Group…', CupertinoIcons.pencil, () => promptRename(context, c)),
    MenuItem(s.isMuted(c.id) ? 'Show Alerts' : 'Hide Alerts',
        s.isMuted(c.id) ? CupertinoIcons.bell : CupertinoIcons.bell_slash, () => s.toggleMute(c.id)),
    if (!c.blocked)
      c.archived
          ? MenuItem('Unarchive', CupertinoIcons.tray_arrow_up, () => s.setArchived(c.id, false))
          : MenuItem('Archive', CupertinoIcons.archivebox, () => s.setArchived(c.id, true)),
    c.blocked
        ? MenuItem('Unblock', CupertinoIcons.hand_raised_slash, () => s.setBlocked(c.id, false))
        : MenuItem('Block…', CupertinoIcons.hand_raised, () => confirmBlock(context, c)),
    MenuItem('Delete', CupertinoIcons.trash, () => confirmDelete(context, c), destructive: true),
  ];
}

/// Builds the swipe button for a configured [SwipeKind] (null for none).
SwipeAction? swipeAction(BuildContext context, SwipeKind kind, Conversation c) {
  final s = AppScope.read(context);
  return switch (kind) {
    SwipeKind.none => null,
    SwipeKind.read => SwipeAction(
        label: s.isUnread(c) ? 'Read' : 'Unread',
        icon: s.isUnread(c) ? CupertinoIcons.chat_bubble_fill : CupertinoIcons.chat_bubble_text_fill,
        color: KColors.rcsBlue,
        onTap: () => s.toggleRead(c.id)),
    SwipeKind.pin => SwipeAction(
        label: s.isPinned(c.id) ? 'Unpin' : 'Pin',
        icon: s.isPinned(c.id) ? CupertinoIcons.pin_slash_fill : CupertinoIcons.pin_fill,
        color: const Color(0xFFFF9F0A),
        onTap: () => s.togglePin(c.id)),
    SwipeKind.mute => SwipeAction(
        label: s.isMuted(c.id) ? 'Show Alerts' : 'Hide Alerts',
        icon: s.isMuted(c.id) ? CupertinoIcons.bell_fill : CupertinoIcons.bell_slash_fill,
        color: const Color(0xFF5E5CE6),
        onTap: () => s.toggleMute(c.id)),
    SwipeKind.archive => SwipeAction(
        label: c.archived ? 'Unarchive' : 'Archive',
        icon: c.archived ? CupertinoIcons.tray_arrow_up_fill : CupertinoIcons.archivebox_fill,
        color: const Color(0xFF8E8E93),
        onTap: () => s.setArchived(c.id, !c.archived)),
    SwipeKind.delete => SwipeAction(
        label: 'Delete',
        icon: CupertinoIcons.trash_fill,
        color: const Color(0xFFFF3B30),
        onTap: () => confirmDelete(context, c)),
  };
}

Future<void> promptRename(BuildContext context, Conversation c) async {
  final s = AppScope.read(context);
  final ctrl = TextEditingController(text: c.name);
  final name = await showCupertinoDialog<String>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => CupertinoAlertDialog(
      title: const Text('Rename Group'),
      content: Padding(
        padding: const EdgeInsets.only(top: 10),
        child: CupertinoTextField(
          key: const ValueKey('rename-field'),
          controller: ctrl,
          autofocus: true,
          placeholder: 'Group name',
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
      ),
      actions: [
        CupertinoDialogAction(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Rename')),
      ],
    ),
  );
  ctrl.dispose();
  if (name != null && name.trim().isNotEmpty) await s.renameGroup(c.id, name);
}

Future<void> confirmBlock(BuildContext context, Conversation c) async {
  final s = AppScope.read(context);
  final choice = await showCupertinoDialog<String>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => CupertinoAlertDialog(
      title: Text('Block ${c.name}?'),
      content: const Text('You won’t get messages or calls from them on your phone. '
          'The chat moves to Spam & Blocked.'),
      actions: [
        CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(ctx, 'block'), child: const Text('Block')),
        CupertinoDialogAction(
            isDestructiveAction: true, onPressed: () => Navigator.pop(ctx, 'report'), child: const Text('Block and Report Spam')),
        CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
      ],
    ),
  );
  if (choice != null) await s.setBlocked(c.id, true, report: choice == 'report');
}

Future<void> confirmDelete(BuildContext context, Conversation c) async {
  final s = AppScope.read(context);
  final ok = await showCupertinoDialog<bool>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => CupertinoAlertDialog(
      title: Text('Delete conversation with ${c.name}?'),
      content: const Text('This deletes it from your phone too. This can’t be undone.'),
      actions: [
        CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete')),
      ],
    ),
  );
  if (ok == true) await s.deleteConversation(c.id);
}

class _ChatRow extends StatelessWidget {
  const _ChatRow({super.key, required this.conv, required this.selected, required this.onTap});
  final Conversation conv;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final unread = s.isUnread(conv);
    final muted = s.isMuted(conv.id);
    final typing = s.isTyping(conv.id);
    final fg = selected ? const Color(0xFFFFFFFF) : null;
    final secondary = selected ? const Color(0xDDFFFFFF) : KColors.secondaryText.resolveFrom(context);
    // Unsent text or attachments show in place of the last message, except
    // in the open chat, where the composer shows them.
    final draft = selected ? null : s.draftPreview(conv.id);
    final preview = typing
        ? 'typing…'
        : draft != null
            ? 'Draft: $draft'
            : (conv.previewFromMe ? 'You: ${conv.preview}' : conv.preview);
    final bg = KColors.sidebar.resolveFrom(context);

    final st = s.settings;
    return SwipeActions(
      fullSwipe: st.fullSwipe,
      leading: [?swipeAction(context, st.swipeRight, conv)],
      trailing: [
        ?swipeAction(context, st.swipeLeftPrimary, conv),
        if (st.swipeLeftSecondary != st.swipeLeftPrimary) ?swipeAction(context, st.swipeLeftSecondary, conv),
        // Archived chats always offer Unarchive, whatever the swipe settings.
        if (conv.archived &&
            !conv.blocked &&
            !{st.swipeRight, st.swipeLeftPrimary, st.swipeLeftSecondary}.contains(SwipeKind.archive))
          ?swipeAction(context, SwipeKind.archive, conv),
        if (conv.blocked)
          SwipeAction(
              label: 'Unblock',
              icon: CupertinoIcons.hand_raised_slash_fill,
              color: const Color(0xFF34C759),
              onTap: () => s.setBlocked(conv.id, false)),
      ],
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        onSecondaryTapUp: (d) =>
            showContextMenu(context, position: d.globalPosition, items: conversationMenu(context, conv)),
        onLongPressStart: (d) =>
            showContextMenu(context, position: d.globalPosition, items: conversationMenu(context, conv)),
        child: Container(
          color: bg, // opaque so swipe buttons don't show through
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Container(
            padding: const EdgeInsets.only(left: 4, right: 10),
            decoration: BoxDecoration(
              color: selected ? KColors.selectedRow.resolveFrom(context) : null,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 14,
                  child: unread && !selected
                      ? Center(
                          child: Container(
                            width: 9,
                            height: 9,
                            decoration: const BoxDecoration(color: KColors.unreadDot, shape: BoxShape.circle),
                          ),
                        )
                      : null,
                ),
                Avatar(name: conv.name, isGroup: conv.isGroup, size: 44, photoKey: conv.photoKey, color: conv.avatarColor),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(conv.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: KText.title(context).copyWith(color: fg)),
                          ),
                          if (muted)
                            Padding(
                              padding: const EdgeInsets.only(right: 4),
                              child: Icon(CupertinoIcons.bell_slash_fill, size: 12, color: secondary),
                            ),
                          Text(shortTime(conv.lastMessageAt),
                              style: KText.secondary(context, size: 12).copyWith(color: secondary)),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(preview,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: KText.secondary(context).copyWith(
                              color: secondary, fontStyle: typing ? FontStyle.italic : FontStyle.normal)),
                    ],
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

/// iMessage pinned conversations: large avatar bubbles in a 3-column grid.
/// Drag a pin onto another to reorder; right-click for the menu.
class PinnedGrid extends StatelessWidget {
  const PinnedGrid({super.key, required this.pins, required this.onOpen});
  final List<Conversation> pins;
  final ValueChanged<String> onOpen;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 12, 8, 4),
      child: LayoutBuilder(builder: (context, constraints) {
        final cell = constraints.maxWidth / 3;
        return Wrap(
          children: [
            for (var i = 0; i < pins.length; i++)
              SizedBox(width: cell, child: _PinSlot(conv: pins[i], index: i, onOpen: onOpen)),
          ],
        );
      }),
    );
  }
}

class _PinSlot extends StatelessWidget {
  const _PinSlot({required this.conv, required this.index, required this.onOpen});
  final Conversation conv;
  final int index;
  final ValueChanged<String> onOpen;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    return DragTarget<String>(
      onWillAcceptWithDetails: (d) {
        if (d.data == conv.id) return false;
        Haptics.tick(); // the dragged pin moved over a new slot
        return true;
      },
      onAcceptWithDetails: (d) => s.movePin(d.data, index),
      builder: (context, candidates, _) {
        final pin = _PinBubble(conv: conv, state: s, highlight: candidates.isNotEmpty);
        return LongPressDraggable<String>(
          data: conv.id,
          delay: const Duration(milliseconds: 250),
          hapticFeedbackOnStart: false,
          onDragStarted: Haptics.lift,
          feedback: Opacity(opacity: 0.85, child: SizedBox(width: 90, child: pin)),
          childWhenDragging: Opacity(opacity: 0.3, child: pin),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => onOpen(conv.id),
            onSecondaryTapUp: (d) =>
                showContextMenu(context, position: d.globalPosition, items: conversationMenu(context, conv)),
            onLongPressStart: (d) =>
                showContextMenu(context, position: d.globalPosition, items: conversationMenu(context, conv)),
            child: pin,
          ),
        );
      },
    );
  }
}

class _PinBubble extends StatelessWidget {
  const _PinBubble({required this.conv, required this.state, this.highlight = false});
  final Conversation conv;
  final AppState state;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final selected = state.selectedId == conv.id;
    final unread = state.isUnread(conv);
    final typing = state.isTyping(conv.id);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 72,
            height: 72,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: selected || highlight ? KColors.rcsBlue : const Color(0x00000000),
                      width: 2.5,
                    ),
                  ),
                  child: Avatar(name: conv.name, isGroup: conv.isGroup, size: 62, photoKey: conv.photoKey, color: conv.avatarColor),
                ),
                if (unread)
                  Positioned(
                    left: -2,
                    top: 30,
                    child: Container(
                      width: 11,
                      height: 11,
                      decoration: BoxDecoration(
                        color: KColors.unreadDot,
                        shape: BoxShape.circle,
                        border: Border.all(color: KColors.sidebar.resolveFrom(context), width: 2),
                      ),
                    ),
                  ),
                // iMessage shows the latest unread/typing as a small bubble over the pin.
                if (typing || unread)
                  Positioned(
                    top: -8,
                    right: -6,
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 84),
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                      decoration: BoxDecoration(
                        color: KColors.composerFill.resolveFrom(context),
                        borderRadius: BorderRadius.circular(10),
                        boxShadow: const [BoxShadow(color: Color(0x30000000), blurRadius: 4)],
                      ),
                      child: Text(typing ? '•••' : conv.preview,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: KText.secondary(context, size: 10)
                              .copyWith(color: KColors.primaryText.resolveFrom(context))),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Text(conv.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: KText.secondary(context, size: 12).copyWith(
                  color: KColors.primaryText.resolveFrom(context),
                  fontWeight: unread ? FontWeight.w600 : FontWeight.normal)),
        ],
      ),
    );
  }
}
