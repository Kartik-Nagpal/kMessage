// Attachments waiting above the message box.
part of '../conversation_view.dart';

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
