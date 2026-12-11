// Records a voice message from the microphone to an .m4a (AAC) file.
// Android and Windows record with the system's own encoders; Linux needs
// parecord, pactl (pulseaudio-utils) and ffmpeg installed.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:record/record.dart';

/// What the composer needs from a recorder; faked in tests.
abstract class VoiceRecorder {
  /// Null when recording can start, else why it can't, in words for the user.
  /// Asks for the microphone permission the first time.
  Future<String?> unavailable();

  Future<void> start(String path);

  /// Loudness while recording, 0 (silent) to 1.
  Stream<double> get level;

  /// Ends the recording. False if nothing usable was written.
  Future<bool> stop();

  /// Ends the recording and deletes what was written.
  Future<void> cancel();

  Future<void> dispose();
}

class SystemVoiceRecorder implements VoiceRecorder {
  AudioRecorder? _rec;
  String? _path;

  AudioRecorder get _recorder => _rec ??= AudioRecorder();

  /// The Linux tools the recorder shells out to.
  static const linuxTools = ['parecord', 'pactl', 'ffmpeg'];
  static const linuxHelp = 'Recording needs pulseaudio-utils and ffmpeg:\nsudo apt install pulseaudio-utils ffmpeg';

  static Future<bool> _onPath(String tool) async {
    try {
      return (await Process.run('which', [tool])).exitCode == 0;
    } on ProcessException {
      return false;
    }
  }

  @override
  Future<String?> unavailable() async {
    if (Platform.isLinux) {
      for (final tool in linuxTools) {
        if (!await _onPath(tool)) return linuxHelp;
      }
    }
    try {
      if (!await _recorder.hasPermission()) {
        return 'kMessage isn’t allowed to use the microphone. Allow it in the system settings for kMessage.';
      }
    } on Object catch (e) {
      debugPrint('microphone check failed: $e');
      return 'The microphone isn’t available.';
    }
    return null;
  }

  @override
  Future<void> start(String path) async {
    _path = path;
    // Speech: mono AAC at 48 kbit/s is about 360 KB a minute.
    await _recorder.start(
      const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 48000, sampleRate: 44100, numChannels: 1),
      path: path,
    );
  }

  @override
  Stream<double> get level => _recorder
      .onAmplitudeChanged(const Duration(milliseconds: 120))
      // dBFS: 0 is full scale, about -50 a quiet room.
      .map((a) => ((a.current + 50) / 50).clamp(0.0, 1.0).toDouble());

  @override
  Future<bool> stop() async {
    await _recorder.stop();
    final path = _path;
    _path = null;
    if (path == null) return false;
    final f = File(path);
    return f.existsSync() && f.lengthSync() > 0;
  }

  @override
  Future<void> cancel() async {
    _path = null;
    await _recorder.cancel();
  }

  @override
  Future<void> dispose() async {
    await _rec?.dispose();
    _rec = null;
  }
}
