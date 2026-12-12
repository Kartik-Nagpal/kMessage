// Pictures and videos inside a bubble.
part of '../conversation_view.dart';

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
