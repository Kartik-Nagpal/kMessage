// Files the widgets show: attachments, their previews, video stills, and
// contact and group pictures. The engine downloads and keeps them; this
// hands out paths, remembers what is already being fetched, and says when a
// picture changed.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../core_bridge/engine.dart';
import 'models.dart';

/// Videos larger than this are downloaded only when tapped.
const videoAutoDownloadBytes = 25 * 1024 * 1024;

class MediaStore extends ChangeNotifier {
  MediaStore(this.engine, {this.grabFrame});

  final Engine engine;

  /// Takes a still from a video file into [dst] (a platform service).
  final Future<bool> Function(String src, String dst)? grabFrame;

  final _files = <String, Future<String?>>{};
  final _stills = <String, Future<String?>>{};
  Future<void> _stillQueue = Future.value();

  /// The local file of a message's attachment (or of its preview picture),
  /// downloading it once if it isn't here. Null if it can't be had.
  Future<String?> file(Message m, int index, {bool thumbnail = false}) {
    final a = m.attachments[index];
    if (!thumbnail && a.localPath.isNotEmpty) return Future.value(a.localPath);
    if (thumbnail ? !a.hasThumbnail : !a.hasFull) return Future.value(null);
    final key = '${m.id}/$index/$thumbnail';
    return _files.putIfAbsent(key, () async {
      try {
        final path = (await engine.mediaFile(messageId: m.id, index: index, thumbnail: thumbnail)).path;
        return path.isEmpty ? null : path;
      } on EngineException catch (e) {
        _files.remove(key); // may be tried again
        debugPrint('media download failed: $e');
        return null;
      }
    });
  }

  /// A still for a video bubble: the phone's preview if it sent one,
  /// otherwise a frame from the video, which this downloads if it isn't too
  /// big. Stills are made one at a time and kept beside the video.
  Future<String?> videoThumb(Message m, int index) {
    final a = m.attachments[index];
    if (a.hasThumbnail) return file(m, index, thumbnail: true);
    final grab = grabFrame;
    if (grab == null || !a.hasFull || a.size > videoAutoDownloadBytes) return Future.value(null);
    final key = '${m.id}/$index';
    return _stills.putIfAbsent(key, () {
      final done = Completer<String?>();
      _stillQueue = _stillQueue.then((_) async {
        String? out;
        try {
          final video = await file(m, index);
          if (video == null) {
            _stills.remove(key); // the download failed: try again later
          } else {
            final still = p.join(p.dirname(video), '${p.basenameWithoutExtension(video)}.still.jpg');
            if (File(still).existsSync()) {
              out = still;
            } else {
              final tmp = '$still.tmp';
              if (await grab(video, tmp) && File(tmp).existsSync()) {
                File(tmp).renameSync(still);
                out = still;
              }
            }
          }
        } catch (e) {
          debugPrint('video still failed: $e');
        }
        done.complete(out);
      });
      return done.future;
    });
  }

  /// Asks the phone to upload the full file of an attachment it only sent a
  /// preview (or nothing) for. Safe to call whenever such a tile is shown.
  void requestFull(Message m, int index, {bool retry = false}) {
    final a = m.attachments[index];
    if (a.hasFull || m.local) return;
    engine.requestFullMedia(messageId: m.id, index: index, retry: retry).catchError((Object _) {});
  }

  /// A message's attachments changed (a full file arrived): forget what was
  /// worked out for it.
  void changed(String messageId) {
    _files.removeWhere((k, _) => k.startsWith('$messageId/'));
    _stills.removeWhere((k, _) => k.startsWith('$messageId/'));
    notifyListeners();
  }

  // ---- contact and group pictures ----

  final _avatars = <String, String?>{};

  /// The picture file for a chat or person, or null (initials are shown).
  /// Asking is what gets a missing or old picture fetched.
  String? avatar(String key) {
    if (key.isEmpty) return null;
    if (_avatars.containsKey(key)) return _avatars[key];
    try {
      final path = engine.avatarFileSync(photoKey: key).path;
      return _avatars[key] = path.isEmpty ? null : path;
    } on EngineException {
      return null;
    }
  }

  /// Bumped whenever a picture changes, so image caches can be keyed on it.
  int avatarRev = 0;

  void avatarChanged(String key) {
    _avatars.remove(key);
    avatarRev++;
    notifyListeners();
  }
}

/// Whether [a] is a video the app shouldn't download by itself.
bool waitsForTap(Attachment a) => a.isVideo && a.size > videoAutoDownloadBytes && a.localPath.isEmpty;
