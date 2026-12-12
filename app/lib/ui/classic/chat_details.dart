import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'scope.dart';
import 'chat_list.dart' show SnippetText, confirmBlock, confirmDelete, promptRename;
import 'context_menu.dart';
import 'conversation_view.dart' show openImageViewer;
import 'pane_stack.dart';
import '../shared/text_tools.dart';
import 'theme.dart';
import '../shared/video_viewer.dart';

/// A chat's details: who is in it, its settings, and everything shared in
/// it (photos and videos, files, links). Opened from the chat's header.
///
/// The shared lists come from the messages cached on this device, so they
/// are complete only once the chat's history has been downloaded
/// (Settings → Search).
class ChatDetails extends StatefulWidget {
  const ChatDetails({super.key, required this.convId, required this.onBack});
  final String convId;
  final VoidCallback onBack;

  @override
  State<ChatDetails> createState() => _ChatDetailsState();
}

enum _Tab { media, files, links }

/// One attachment and the message it came in.
class _Item {
  const _Item(this.message, this.index);
  final Message message;
  final int index;
  Attachment get media => message.attachments[index];
}

class _Link {
  const _Link(this.message, this.link);
  final Message message;
  final FoundLink link;
}

class _ChatDetailsState extends State<ChatDetails> {
  _Tab _tab = _Tab.media;
  List<_Item> _media = const [], _files = const [];
  List<_Link> _links = const [];
  bool _complete = false;
  final _searchCtrl = TextEditingController();
  late final SearchStore _search;

  void _onSearch() {
    if (mounted) setState(() {});
  }
  StreamSubscription<Dirty>? _changes;
  int _generation = 0;

  /// Reads what was shared in the chat from the engine (again whenever the
  /// chat's messages change, e.g. a new photo arrives while the page is open).
  Future<void> _load() async {
    final engine = Scope.read(context).engine;
    final mine = ++_generation;
    try {
      final got = await Future.wait([
        for (final kind in const ['media', 'files', 'links']) engine.sharedItems(convId: widget.convId, kind: kind),
      ]);
      if (!mounted || mine != _generation) return;
      final links = <_Link>[];
      final seen = <String>{};
      for (final it in got[2].items) {
        for (final l in findLinks(it.message.text)) {
          if (seen.add(l.uri.toString())) links.add(_Link(it.message, l));
        }
      }
      setState(() {
        _media = [for (final it in got[0].items) _Item(it.message, it.attachment)];
        _files = [for (final it in got[1].items) _Item(it.message, it.attachment)];
        _links = links;
        _complete = got[0].complete;
      });
    } on EngineException catch (e) {
      debugPrint('shared items: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    final c = s.conversation(widget.convId);
    if (c == null) return const SizedBox.shrink();
    final others = c.members;
    final complete = _complete;
    final accent = c.isRcs ? KColors.rcsBlue : KColors.smsGreen;
    // Escape goes back, and so does a rightward swipe anywhere on the page
    // (phone layout), like in the chat itself.
    return Focus(
      focusNode: _focus,
      onKeyEvent: (_, e) {
        if (e is! KeyDownEvent || e.logicalKey != LogicalKeyboardKey.escape) return KeyEventResult.ignored;
        widget.onBack();
        return KeyEventResult.handled;
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragStart: (_) => _swipe = null,
        onHorizontalDragUpdate: (d) {
          // Decided by the first movement: only a rightward drag goes back.
          _swipe ??= d.delta.dx > 0 && (PaneStack.maybeOf(context)?.startBackDrag() ?? false);
          if (_swipe!) PaneStack.maybeOf(context)?.updateBackDrag(d.delta.dx);
        },
        onHorizontalDragEnd: (d) => _swipeEnd(d.primaryVelocity ?? 0),
        onHorizontalDragCancel: () => _swipeEnd(0),
        child: _page(context, s, c, others, complete, accent),
      ),
    );
  }

  final _focus = FocusNode(debugLabel: 'chat details');
  bool? _swipe;

  void _swipeEnd(double velocity) {
    final back = _swipe ?? false;
    _swipe = null;
    if (back) PaneStack.maybeOf(context)?.endBackDrag(velocity);
  }

  @override
  void initState() {
    super.initState();
    // Taking the focus from the message box also puts the keyboard away.
    _focus.requestFocus();
    final engine = Scope.read(context).engine;
    _search = SearchStore(engine, convId: widget.convId)..addListener(_onSearch);
    _changes = engine.dirty.listen((d) {
      if (d.scopes.contains('thread:${widget.convId}')) _load();
    });
    _load();
  }

  @override
  void dispose() {
    _changes?.cancel();
    _search
      ..removeListener(_onSearch)
      ..dispose();
    _searchCtrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  Widget _page(BuildContext context, Scope s, Chat c, List<Participant> others, bool complete, Color accent) {
    return Column(
      children: [
        _bar(context),
        Container(height: 0.5, color: KColors.separator.resolveFrom(context)),
        Expanded(
          child: CustomScrollView(
            key: const ValueKey('details-scroll'),
            slivers: [
              SliverToBoxAdapter(child: _summary(context, c, others)),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
                  child: CupertinoSearchTextField(
                    key: const ValueKey('details-search'),
                    controller: _searchCtrl,
                    placeholder: 'Search this conversation',
                    onChanged: _search.setQuery,
                    onSuffixTap: () {
                      _searchCtrl.clear();
                      _search.clear();
                    },
                  ),
                ),
              ),
              // While searching, the hits take the place of the rest.
              if (_search.active) ..._searchResults(context, s, c) else ...[
              SliverToBoxAdapter(child: _settings(context, s, c)),
              if (c.isGroup) SliverToBoxAdapter(child: _people(context, s, others)),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 18, 16, 8),
                  child: CupertinoSlidingSegmentedControl<_Tab>(
                    groupValue: _tab,
                    onValueChanged: (t) => setState(() => _tab = t ?? _tab),
                    children: {
                      _Tab.media: _tabLabel('Photos & Videos', _media.length),
                      _Tab.files: _tabLabel('Files', _files.length),
                      _Tab.links: _tabLabel('Links', _links.length),
                    },
                  ),
                ),
              ),
              if (!complete)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                    child: Text(
                      'Showing what has been downloaded to this device so far. Older items appear as '
                      'this chat’s history downloads (Settings → Search).',
                      key: const ValueKey('details-partial'),
                      textAlign: TextAlign.center,
                      style: KText.secondary(context, size: 12),
                    ),
                  ),
                ),
              ...switch (_tab) {
                _Tab.media => [_mediaGrid(context, s)],
                _Tab.files => [_fileList(context, s, accent)],
                _Tab.links => [_linkList(context, s, c, accent)],
              },
              ],
              const SliverToBoxAdapter(child: SizedBox(height: 24)),
            ],
          ),
        ),
      ],
    );
  }

  /// Messages of this chat that match what was typed, newest first. A tap
  /// opens the chat at that message.
  List<Widget> _searchResults(BuildContext context, Scope s, Chat c) {
    final hits = _search.results.messages;
    final secondary = KText.secondary(context);
    if (hits.isEmpty) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Text(_search.searching ? 'Searching…' : 'No messages found',
                key: const ValueKey('details-search-empty'), textAlign: TextAlign.center, style: secondary),
          ),
        ),
      ];
    }
    return [
      SliverList.builder(
        itemCount: hits.length,
        itemBuilder: (context, i) {
          final h = hits[i];
          final who = h.message.fromMe
              ? 'You'
              : (h.message.senderName.isNotEmpty ? h.message.senderName : c.participantName(h.message.senderId));
          return GestureDetector(
            key: ValueKey('details-hit-${h.message.id}'),
            behavior: HitTestBehavior.opaque,
            onTap: () => s.openMessage(c.id, h.message.id),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SnippetText(h.snippet, fromMe: false),
                const SizedBox(height: 2),
                Text([if (who.isNotEmpty) who, _date(h.message.at)].join(' · '), style: KText.secondary(context, size: 12)),
              ]),
            ),
          );
        },
      ),
    ];
  }

  Widget _tabLabel(String label, int n) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Text(n == 0 ? label : '$label ($n)', style: const TextStyle(fontSize: 13)),
      );

  Widget _bar(BuildContext context) => Container(
        color: KColors.background.resolveFrom(context),
        height: 44,
        // Full width, or the stack shrinks to the title and the back button
        // lands on top of it.
        width: double.infinity,
        child: Stack(alignment: Alignment.center, children: [
          Text('Details', style: KText.body(context).copyWith(fontWeight: FontWeight.w600)),
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            child: CupertinoButton(
              key: const ValueKey('details-back'),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              onPressed: widget.onBack,
              child: const Icon(CupertinoIcons.chevron_back, size: 28),
            ),
          ),
        ]),
      );

  Widget _summary(BuildContext context, Chat c, List<Participant> others) {
    final kind = c.isRcs ? 'RCS' : 'SMS/MMS';
    final sub = c.isGroup
        ? '$kind group · ${others.length + 1} people'
        : [kind, if (others.isNotEmpty && others.first.number.isNotEmpty) others.first.number].join(' · ');
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
      child: Column(children: [
        Avatar(name: c.name, isGroup: c.isGroup, size: 84, photoKey: c.photoKey, color: c.avatarColor),
        const SizedBox(height: 10),
        Text(c.name, textAlign: TextAlign.center, style: KText.title(context)),
        const SizedBox(height: 2),
        Text(sub, style: KText.secondary(context)),
      ]),
    );
  }

  Widget _settings(BuildContext context, Scope s, Chat c) {
    final rows = <Widget>[
      if (c.isGroup && c.isRcs && !c.blocked)
        _Row(icon: CupertinoIcons.pencil, label: 'Rename Group…', onTap: () => promptRename(context, c)),
      _Row(
        icon: CupertinoIcons.bell_slash,
        label: 'Hide Alerts',
        trailing: CupertinoSwitch(
          key: const ValueKey('details-mute'),
          value: s.isMuted(c.id),
          onChanged: (_) => s.toggleMute(c.id),
        ),
      ),
      _Row(
        icon: CupertinoIcons.pin,
        label: 'Pin',
        trailing: CupertinoSwitch(
          key: const ValueKey('details-pin'),
          value: s.isPinned(c.id),
          onChanged: (_) => s.togglePin(c.id),
        ),
      ),
      if (!c.blocked)
        _Row(
          icon: c.archived ? CupertinoIcons.tray_arrow_up : CupertinoIcons.archivebox,
          label: c.archived ? 'Unarchive' : 'Archive',
          onTap: () => s.setArchived(c.id, !c.archived),
        ),
      _Row(
        icon: c.blocked ? CupertinoIcons.hand_raised_slash : CupertinoIcons.hand_raised,
        label: c.blocked ? 'Unblock' : 'Block…',
        onTap: () => c.blocked ? s.setBlocked(c.id, false) : confirmBlock(context, c),
      ),
      _Row(
        icon: CupertinoIcons.trash,
        label: 'Delete Chat…',
        destructive: true,
        onTap: () => confirmDelete(context, c),
      ),
    ];
    return _Card(children: rows);
  }

  Widget _people(BuildContext context, Scope s, List<Participant> others) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 14, 16, 0),
            child: Text('${others.length + 1} PEOPLE', style: KText.secondary(context, size: 12)),
          ),
          _Card(children: [
            for (final p in others)
              _Row(
                leading: Avatar(name: p.fullName.isNotEmpty ? p.fullName : p.number, size: 30, photoKey: p.id),
                label: p.fullName.isNotEmpty ? p.fullName : p.number,
                detail: p.fullName.isNotEmpty && p.fullName != p.number ? p.number : null,
                // Opens (or starts) the chat with just this person.
                onTap: p.number.isEmpty ? null : () => s.startConversation([p.number]),
              ),
            const _Row(icon: CupertinoIcons.person, label: 'You'),
          ]),
        ],
      );

  void _itemMenu(BuildContext context, Scope s, Message m, Offset at, {List<MenuItem> more = const []}) {
    showContextMenu(context, position: at, items: [
      MenuItem('Show in Chat', CupertinoIcons.chat_bubble_text,
          () => s.openMessage(m.convId, m.id)),
      ...more,
    ]);
  }

  Widget _empty(String text) => SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(text, textAlign: TextAlign.center, style: KText.secondary(context)),
        ),
      );

  Widget _mediaGrid(BuildContext context, Scope s) {
    if (_media.isEmpty) return _empty('No photos or videos yet');
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      sliver: SliverGrid.builder(
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 150, mainAxisSpacing: 3, crossAxisSpacing: 3),
        itemCount: _media.length,
        itemBuilder: (context, i) => _MediaTile(
          key: ValueKey('details-media-${_media[i].message.id}-$i'),
          item: _media[i],
          onMenu: (at) => _itemMenu(context, s, _media[i].message, at),
        ),
      ),
    );
  }

  Widget _fileList(BuildContext context, Scope s, Color accent) {
    if (_files.isEmpty) return _empty('No files yet');
    return SliverList.builder(
      itemCount: _files.length,
      itemBuilder: (context, i) {
        final it = _files[i];
        final name = it.media.name.isNotEmpty ? it.media.name : it.message.mediaLabel;
        return _ListRow(
          key: ValueKey('details-file-${it.message.id}-$i'),
          icon: CupertinoIcons.doc,
          accent: accent,
          title: name,
          subtitle: [if (it.media.size > 0) _size(it.media.size), _date(it.message.at)].join(' · '),
          onTap: () async {
            final path = await s.media.file(it.message, it.index);
            if (path == null) return s.showError('Couldn’t download $name.');
            try {
              await launchUrl(Uri.file(path));
            } catch (_) {
              s.showError('No app could open $name.');
            }
          },
          onMenu: (at) => _itemMenu(context, s, it.message, at),
        );
      },
    );
  }

  Widget _linkList(BuildContext context, Scope s, Chat c, Color accent) {
    if (_links.isEmpty) return _empty('No links yet');
    return SliverList.builder(
      itemCount: _links.length,
      itemBuilder: (context, i) {
        final it = _links[i];
        final m = it.message;
        final who = m.fromMe ? 'You' : (m.senderName.isNotEmpty ? m.senderName : c.participantName(m.senderId));
        return _ListRow(
          key: ValueKey('details-link-$i'),
          icon: it.link.isEmail ? CupertinoIcons.mail : CupertinoIcons.link,
          accent: accent,
          title: it.link.isEmail ? it.link.uri.path : it.link.text,
          subtitle: [if (who.isNotEmpty) who, _date(m.at)].join(' · '),
          onTap: () => openLink(it.link),
          onMenu: (at) => _itemMenu(context, s, m, at, more: [
            MenuItem(it.link.isEmail ? 'Copy Address' : 'Copy Link', CupertinoIcons.doc_on_doc,
                () => Clipboard.setData(ClipboardData(text: it.link.copyText))),
          ]),
        );
      },
    );
  }

  static String _size(int bytes) => bytes >= 1 << 20
      ? '${(bytes / (1 << 20)).toStringAsFixed(1)} MB'
      : '${(bytes / 1024).clamp(1, double.infinity).round()} KB';

  static const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  static String _date(DateTime t) => '${_months[t.month - 1]} ${t.day}, ${t.year}';
}

/// A rounded group of rows, as in Settings.
class _Card extends StatelessWidget {
  const _Card({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
        decoration: BoxDecoration(
          color: KColors.incomingBubble.resolveFrom(context),
          borderRadius: BorderRadius.circular(12),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(children: [
          for (final (i, w) in children.indexed) ...[
            if (i > 0)
              Container(
                  height: 0.5, margin: const EdgeInsets.only(left: 48), color: KColors.separator.resolveFrom(context)),
            w,
          ],
        ]),
      );
}

class _Row extends StatelessWidget {
  const _Row({
    this.icon,
    this.leading,
    required this.label,
    this.detail,
    this.trailing,
    this.onTap,
    this.destructive = false,
  });
  final IconData? icon;
  final Widget? leading;
  final String label;
  final String? detail;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final color = destructive ? const Color(0xFFFF453A) : KColors.primaryText.resolveFrom(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(children: [
          SizedBox(width: 30, child: leading ?? Icon(icon, size: 20, color: color)),
          const SizedBox(width: 8),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: KText.body(context).copyWith(color: color)),
              if (detail != null) Text(detail!, style: KText.secondary(context, size: 12)),
            ]),
          ),
          SizedBox(height: 32, child: trailing),
        ]),
      ),
    );
  }
}

/// A file or link row: tap opens it, right-click / long-press shows the menu.
class _ListRow extends StatelessWidget {
  const _ListRow({
    super.key,
    required this.icon,
    required this.accent,
    required this.title,
    required this.subtitle,
    required this.onTap,
    required this.onMenu,
  });
  final IconData icon;
  final Color accent;
  final String title, subtitle;
  final VoidCallback onTap;
  final void Function(Offset at) onMenu;

  @override
  Widget build(BuildContext context) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        onSecondaryTapUp: (d) => onMenu(d.globalPosition),
        onLongPressStart: (d) => onMenu(d.globalPosition),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
          child: Row(children: [
            Icon(icon, size: 22, color: accent),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: KText.body(context)),
                Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: KText.secondary(context, size: 12)),
              ]),
            ),
          ]),
        ),
      );
}

/// A square thumbnail. Tap: the picture full screen, or the video playing.
class _MediaTile extends StatefulWidget {
  const _MediaTile({super.key, required this.item, required this.onMenu});
  final _Item item;
  final void Function(Offset at) onMenu;

  @override
  State<_MediaTile> createState() => _MediaTileState();
}

class _MediaTileState extends State<_MediaTile> {
  Future<String?>? _thumb;
  bool _opening = false;

  Attachment get media => widget.item.media;
  Message get _message => widget.item.message;
  int get _index => widget.item.index;

  @override
  void didUpdateWidget(_MediaTile old) {
    super.didUpdateWidget(old);
    // The phone delivered the full picture we asked for: load it.
    if (old.item.media.hasFull != media.hasFull || old.item.message.rev != _message.rev) _thumb = null;
  }

  /// The preview the phone sent; for a picture without one, the picture
  /// itself (requested from the phone if it only sent a stub).
  Future<String?> _thumbFor(Scope s) {
    if (media.isVideo) return s.media.videoThumb(_message, _index);
    if (media.hasThumbnail) return s.media.file(_message, _index, thumbnail: true);
    if (media.hasFull) return s.media.file(_message, _index);
    s.media.requestFull(_message, _index);
    return Future.value(null);
  }

  Future<void> _open(Scope s) async {
    if (_opening) return;
    setState(() => _opening = true);
    if (!media.hasFull) s.media.requestFull(_message, _index);
    final path = media.hasFull ? await s.media.file(_message, _index) : await _thumb;
    if (!mounted) return;
    setState(() => _opening = false);
    if (path == null) return s.showError('Couldn’t load this ${media.isVideo ? 'video' : 'picture'} yet.');
    media.isVideo ? openVideoViewer(context, path) : openImageViewer(context, path);
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    final thumb = _thumb ??= _thumbFor(s);
    return GestureDetector(
      onTap: () => _open(s),
      onSecondaryTapUp: (d) => widget.onMenu(d.globalPosition),
      onLongPressStart: (d) => widget.onMenu(d.globalPosition),
      child: Stack(fit: StackFit.expand, children: [
        ColoredBox(color: KColors.incomingBubble.resolveFrom(context)),
        FutureBuilder<String?>(
          future: thumb,
          builder: (context, snap) {
            final path = snap.data;
            if (path == null) {
              return Icon(media.isVideo ? CupertinoIcons.videocam : CupertinoIcons.photo,
                  color: KColors.secondaryText.resolveFrom(context));
            }
            return Image.file(File(path),
                fit: BoxFit.cover,
                cacheWidth: 300,
                errorBuilder: (_, _, _) =>
                    Icon(CupertinoIcons.photo, color: KColors.secondaryText.resolveFrom(context)));
          },
        ),
        if (media.isVideo)
          const Center(child: Icon(CupertinoIcons.play_circle_fill, size: 34, color: Color(0xDDFFFFFF))),
        if (_opening) const Center(child: CupertinoActivityIndicator()),
      ]),
    );
  }
}
