// The chat's header (name, picture, back button) and the loader at the top of the thread.
part of '../conversation_view.dart';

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
