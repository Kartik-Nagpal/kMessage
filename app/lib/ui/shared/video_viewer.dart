// Full-screen video player for message attachments (media_kit: libmpv on
// desktop, the platform decoder on Android).

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart';

/// Opens [path] in a full-screen player over the chat.
void openVideoViewer(BuildContext context, String path) {
  Navigator.of(context).push(
    PageRouteBuilder<void>(
      opaque: false,
      barrierDismissible: true,
      transitionDuration: const Duration(milliseconds: 180),
      reverseTransitionDuration: const Duration(milliseconds: 150),
      transitionsBuilder: (_, anim, _, child) => FadeTransition(opacity: anim, child: child),
      pageBuilder: (_, _, _) => VideoViewer(path: path),
    ),
  );
}

class VideoViewer extends StatefulWidget {
  const VideoViewer({super.key, required this.path});
  final String path;

  @override
  State<VideoViewer> createState() => _VideoViewerState();
}

class _VideoViewerState extends State<VideoViewer> {
  late final mk.Player _player = mk.Player();
  late final VideoController _controller = VideoController(_player);
  double _dragY = 0;

  @override
  void initState() {
    super.initState();
    _player.open(mk.Media(widget.path));
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  void _close() => Navigator.of(context).maybePop();

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): _close,
        const SingleActivator(LogicalKeyboardKey.space): _player.playOrPause,
      },
      child: Focus(
        autofocus: true,
        child: Theme(
          data: ThemeData(brightness: Brightness.dark, useMaterial3: true),
          child: Material(
            color: Color.fromRGBO(0, 0, 0, (0.93 * (1 - (_dragY.abs() / 400))).clamp(0.3, 0.93)),
            child: GestureDetector(
              // Swipe down (or up) to close, like the photo viewer's tap-out.
              onVerticalDragUpdate: (d) => setState(() => _dragY += d.delta.dy),
              onVerticalDragEnd: (d) {
                if (_dragY.abs() > 120 || (d.primaryVelocity ?? 0).abs() > 900) {
                  _close();
                } else {
                  setState(() => _dragY = 0);
                }
              },
              child: SafeArea(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: Transform.translate(
                        offset: Offset(0, _dragY),
                        child: Video(
                          controller: _controller,
                          controls: AdaptiveVideoControls,
                          fill: Colors.transparent,
                        ),
                      ),
                    ),
                    Positioned(
                      top: 8,
                      left: 8,
                      child: IconButton(
                        key: const ValueKey('video-close'),
                        tooltip: 'Close',
                        color: Colors.white,
                        icon: const Icon(Icons.close),
                        onPressed: _close,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
