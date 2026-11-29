// Stills for video bubbles: Google Messages sends a thumbnail for photos but
// never for videos, so kMessage takes a frame from the downloaded file.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

/// Writes a JPEG of a frame near the start of the video at [src] to [dst].
/// Android uses the platform's frame extractor; desktop decodes one frame
/// with libmpv (no window, no sound). Returns false if it couldn't.
Future<bool> grabVideoFrame(String src, String dst) async {
  try {
    if (Platform.isAndroid) {
      return await const MethodChannel('kmessage/android').invokeMethod<bool>('videoFrame', {'src': src, 'dst': dst}) ??
          false;
    }
    return await _desktopFrame(src, dst);
  } catch (e) {
    debugPrint('video frame failed: $e');
    return false;
  }
}

Future<bool> _desktopFrame(String src, String dst) async {
  final player = Player(configuration: const PlayerConfiguration(vo: 'null', muted: true));
  try {
    // media_kit turns video decoding off until a VideoController attaches;
    // a screenshot needs decoded frames but no output.
    final native = player.platform as NativePlayer;
    await native.setProperty('vid', 'auto');
    await native.setProperty('vo', 'null');
    await player.open(Media(src), play: false);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      if ((player.state.width ?? 0) > 0) {
        final jpeg = await player.screenshot(format: 'image/jpeg');
        if (jpeg != null && jpeg.isNotEmpty) {
          await File(dst).writeAsBytes(jpeg, flush: true);
          return true;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return false;
  } finally {
    await player.dispose();
  }
}
