import 'package:cupertino_ui/cupertino_ui.dart';

import '../data/models.dart';
import 'app_scope.dart';
import 'theme.dart';

/// Sidebar list of conversations. Phase 2 adds the pinned-bubble grid above
/// it and iMessage swipe actions on rows.
class ChatList extends StatelessWidget {
  const ChatList({super.key, required this.onOpen});
  final ValueChanged<String> onOpen;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final convs = s.conversations;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
          child: Text('Messages',
              style: KText.title(context).copyWith(fontSize: 26, fontWeight: FontWeight.w700)),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 12),
          child: CupertinoSearchTextField(placeholder: 'Search'), // wired up in Phase 3
        ),
        const SizedBox(height: 8),
        Expanded(
          child: convs.isEmpty
              ? Center(child: Text('No conversations yet', style: KText.secondary(context)))
              : ListView.builder(
                  itemCount: convs.length,
                  itemExtent: 76,
                  itemBuilder: (context, i) => _ChatRow(
                    conv: convs[i],
                    selected: convs[i].id == s.selectedId,
                    typing: s.isTyping(convs[i].id),
                    onTap: () => onOpen(convs[i].id),
                  ),
                ),
        ),
      ],
    );
  }
}

class _ChatRow extends StatelessWidget {
  const _ChatRow({required this.conv, required this.selected, required this.typing, required this.onTap});
  final Conversation conv;
  final bool selected;
  final bool typing;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final fg = selected ? const Color(0xFFFFFFFF) : null;
    final secondary = selected ? const Color(0xDDFFFFFF) : KColors.secondaryText.resolveFrom(context);
    final preview = typing ? 'typing…' : (conv.previewFromMe ? 'You: ${conv.preview}' : conv.preview);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 8),
        padding: const EdgeInsets.only(left: 4, right: 10),
        decoration: BoxDecoration(
          color: selected ? KColors.selectedRow.resolveFrom(context) : null,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 14,
              child: conv.unread && !selected
                  ? Center(
                      child: Container(
                        width: 9,
                        height: 9,
                        decoration: const BoxDecoration(color: KColors.unreadDot, shape: BoxShape.circle),
                      ),
                    )
                  : null,
            ),
            Avatar(name: conv.name, isGroup: conv.isGroup, size: 44),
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
    );
  }
}
