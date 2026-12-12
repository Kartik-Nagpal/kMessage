import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/audio_playback.dart';
import 'scope.dart';

/// An audio attachment (a voice message, a song) as a small player: play /
/// pause, a bar you can tap or drag to seek, and the time. The file is
/// downloaded on the first tap. A format the player can't decode opens in
/// another app instead.
class AudioTile extends StatefulWidget {
  const AudioTile({super.key, required this.message, this.index = 0, required this.color, this.width = 220});

  /// The message the clip is in, and which of its attachments it is.
  final Message message;
  final int index;
  Attachment get media => message.attachments[index];

  /// Text and control colour (the bubble's foreground).
  final Color color;
  final double width;

  @override
  State<AudioTile> createState() => _AudioTileState();
}

class _AudioTileState extends State<AudioTile> {
  bool _loading = false;
  bool _failed = false;
  String? _path;

  String get _id => '${widget.message.key}/${widget.index}';

  Future<void> _tap() async {
    if (_loading) return;
    final s = Scope.read(context);
    final media = widget.media;
    if (!media.hasFull) {
      // The phone hasn't uploaded the file yet: ask for it.
      s.media.requestFull(widget.message, widget.index, retry: true);
      setState(() => _failed = true);
      return;
    }
    var path = _path;
    if (path == null) {
      setState(() {
        _loading = true;
        _failed = false;
      });
      path = await s.media.file(widget.message, widget.index);
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = path == null;
        _path = path;
      });
      if (path == null) return;
    }
    if (s.audio.isUnplayable(_id)) {
      try {
        await launchUrl(Uri.file(path));
      } catch (_) {
        s.showError('No app could open this audio file.');
      }
      return;
    }
    await s.audio.toggle(_id, path);
  }

  void _seek(double dx, double width) {
    if (width <= 0) return;
    Scope.read(context).audio.seek(_id, dx / width);
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    final fg = widget.color;
    return ListenableBuilder(
      listenable: s.audio,
      builder: (context, _) {
        final a = s.audio;
        final current = a.isCurrent(_id);
        final playing = current && a.playing;
        final total = a.durationOf(_id);
        final pos = current ? a.position : Duration.zero;
        final unplayable = a.isUnplayable(_id);
        final fraction =
            (total == null || total.inMilliseconds == 0) ? 0.0 : (pos.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0);
        final label = unplayable
            ? 'Open in another app'
            : total == null
                // A real file name is shown; the phone's part numbers ("40243") aren't.
                ? (widget.media.name.contains('.') ? widget.media.name : 'Audio message')
                : (current ? '${clipTime(pos)} / ${clipTime(total)}' : clipTime(total));
        return SizedBox(
          width: widget.width,
          child: Row(
            children: [
              GestureDetector(
                key: ValueKey('audio-$_id'),
                behavior: HitTestBehavior.opaque,
                onTap: _tap,
                child: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(color: fg.withValues(alpha: 0.18), shape: BoxShape.circle),
                  child: _loading
                      ? CupertinoActivityIndicator(color: fg, radius: 8)
                      : Icon(
                          _failed
                              ? CupertinoIcons.arrow_clockwise
                              : unplayable
                                  ? CupertinoIcons.square_arrow_up
                                  : (playing ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill),
                          key: ValueKey(playing ? 'audio-pause' : 'audio-play'),
                          color: fg,
                          size: 17,
                        ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    LayoutBuilder(
                      builder: (context, box) => GestureDetector(
                        key: ValueKey('audio-bar-$_id'),
                        behavior: HitTestBehavior.opaque,
                        onTapDown: (d) => _seek(d.localPosition.dx, box.maxWidth),
                        onHorizontalDragUpdate: (d) => _seek(d.localPosition.dx, box.maxWidth),
                        child: SizedBox(
                          height: 18,
                          child: Center(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(2),
                              child: Stack(children: [
                                Container(height: 4, color: fg.withValues(alpha: 0.25)),
                                FractionallySizedBox(widthFactor: fraction, child: Container(height: 4, color: fg)),
                              ]),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Text(label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: fg.withValues(alpha: 0.85), fontSize: 11)),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
