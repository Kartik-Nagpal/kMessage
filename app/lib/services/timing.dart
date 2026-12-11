// Startup and wake-up timing marks, for measuring (README "Startup time").
// Each prints one line, e.g. "kmessage-timing: first frame 412 ms" (logcat
// tag "flutter" on Android), counted from the first mark of the run.

import 'package:flutter/foundation.dart';

final _sinceStart = Stopwatch();
final _seen = <String>{};

/// Marks [label] once per run (later calls with the same label are ignored).
void timingMark(String label) {
  if (!_sinceStart.isRunning) _sinceStart.start();
  if (!_seen.add(label)) return;
  debugPrint('kmessage-timing: $label ${_sinceStart.elapsedMilliseconds} ms');
}

/// Times one background wake-up from its start; marks may repeat per wake.
class WakeTiming {
  final _watch = Stopwatch()..start();
  void mark(String label) => debugPrint('kmessage-timing: wake: $label ${_watch.elapsedMilliseconds} ms');
}
