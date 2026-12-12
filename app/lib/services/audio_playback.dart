// Plays audio attachments (voice messages, music files) inside the chat.
// One clip at a time: starting another pauses the one playing.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart' as mk;

/// What [AudioPlayback] needs from a player; faked in tests.
abstract class AudioEngine {
  Future<void> open(String path);
  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration to);
  Stream<Duration> get position;
  Stream<Duration> get duration;
  Stream<bool> get playing;
  Stream<bool> get completed;
  Stream<String> get error;
  Future<void> dispose();
}

/// media_kit (libmpv on desktop, the platform decoders on Android), which the
/// video viewer already uses.
class MediaKitAudioEngine implements AudioEngine {
  final _player = mk.Player();
  @override
  Future<void> open(String path) => _player.open(mk.Media(path));
  @override
  Future<void> play() => _player.play();
  @override
  Future<void> pause() => _player.pause();
  @override
  Future<void> seek(Duration to) => _player.seek(to);
  @override
  Stream<Duration> get position => _player.stream.position;
  @override
  Stream<Duration> get duration => _player.stream.duration;
  @override
  Stream<bool> get playing => _player.stream.playing;
  @override
  Stream<bool> get completed => _player.stream.completed;
  @override
  Stream<String> get error => _player.stream.error;
  @override
  Future<void> dispose() => _player.dispose();
}

class AudioPlayback extends ChangeNotifier {
  /// Makes the player on first use, so nothing is loaded until a clip plays.
  @visibleForTesting
  AudioEngine Function() makeEngine = MediaKitAudioEngine.new;

  AudioEngine? _engine;
  final _subs = <StreamSubscription<dynamic>>[];

  /// The clip that is loaded (playing or paused), by media ID.
  String? currentId;
  bool playing = false;
  Duration position = Duration.zero;

  /// Lengths learned by opening a clip (messages don't carry one).
  final Map<String, Duration> _durations = {};

  /// Clips the player couldn't decode: their tile offers another app instead.
  final Set<String> _unplayable = {};

  Duration? durationOf(String id) => _durations[id];
  bool isUnplayable(String id) => _unplayable.contains(id);
  bool isCurrent(String id) => currentId == id;

  AudioEngine _ensure() {
    final existing = _engine;
    if (existing != null) return existing;
    final e = _engine = makeEngine();
    _subs.addAll([
      e.position.listen((p) {
        // The player reports 0 while it loads the next clip.
        if (currentId == null) return;
        position = p;
        notifyListeners();
      }),
      e.duration.listen((d) {
        final id = currentId;
        if (id == null || d <= Duration.zero) return;
        _durations[id] = d;
        notifyListeners();
      }),
      e.playing.listen((v) {
        playing = v;
        notifyListeners();
      }),
      e.completed.listen((done) {
        if (!done) return;
        // Back to the start, ready to play again.
        playing = false;
        position = Duration.zero;
        currentId = null;
        notifyListeners();
      }),
      e.error.listen((msg) {
        debugPrint('audio playback failed: $msg');
        final id = currentId;
        if (id != null) _unplayable.add(id);
        playing = false;
        currentId = null;
        notifyListeners();
      }),
    ]);
    return e;
  }

  /// Play/pause for the clip [id] stored at [path].
  Future<void> toggle(String id, String path) async {
    final e = _ensure();
    try {
      if (currentId == id) {
        playing ? await e.pause() : await e.play();
        return;
      }
      currentId = id;
      position = Duration.zero;
      notifyListeners();
      await e.open(path);
      await e.play();
    } on Object catch (err) {
      debugPrint('audio playback failed: $err');
      _unplayable.add(id);
      if (currentId == id) currentId = null;
      playing = false;
      notifyListeners();
    }
  }

  /// Moves the loaded clip to [fraction] (0–1) of its length.
  Future<void> seek(String id, double fraction) async {
    final d = _durations[id];
    if (currentId != id || d == null) return;
    position = d * fraction.clamp(0.0, 1.0);
    notifyListeners();
    await _engine?.seek(position);
  }

  /// Stops whatever is playing (the clip was removed, or its chat deleted).
  Future<void> stop([String? id]) async {
    if (currentId == null || (id != null && currentId != id)) return;
    currentId = null;
    playing = false;
    position = Duration.zero;
    notifyListeners();
    await _engine?.pause();
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _engine?.dispose();
    super.dispose();
  }
}

/// "0:07", "12:40".
String clipTime(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
