// What the clipboard holds besides text: copied files and image data
// (Flutter's own Clipboard only does text). Swappable in tests.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:pasteboard/pasteboard.dart';

class ClipboardContent {
  /// Paths of files copied in a file manager (desktop). Android reports
  /// content URIs, which aren't paths, so it returns none there.
  static Future<List<String>> Function() files = _files;

  /// A copied image (a screenshot, "Copy image" in a browser), as PNG,
  /// JPEG, ... bytes.
  static Future<Uint8List?> Function() image = _image;

  static Future<String> Function() text = _text;

  static Future<List<String>> _files() async {
    if (Platform.isAndroid) return const [];
    try {
      return [
        for (final f in await Pasteboard.files())
          if (f.startsWith('file://')) Uri.parse(f).toFilePath() else f
      ];
    } catch (_) {
      return const [];
    }
  }

  static Future<Uint8List?> _image() async {
    try {
      return await Pasteboard.image;
    } catch (_) {
      return null;
    }
  }

  static Future<String> _text() async {
    try {
      return (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
    } catch (_) {
      return '';
    }
  }
}
