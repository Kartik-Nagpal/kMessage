// One kMessage per data folder. Two copies would both run the scheduler
// (sending messages twice), both download history, and fight over the web
// session. The first copy holds an exclusive lock on <data>/kmessage.lock; a
// second launch writes <data>/show-request (which the first copy watches to
// bring its window back) and exits.

import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

abstract final class SingleInstance {
  // Must stay reachable for the life of the process: if the file object is
  // collected, Dart's finalizer closes it and the lock silently goes away.
  // The pragma stops the release (AOT) compiler from dropping this field,
  // which it otherwise does because nothing reads it.
  @pragma('vm:entry-point')
  static RandomAccessFile? _lock;

  /// Takes the lock for [dataDir]; false if another kMessage holds it.
  static bool acquire(String dataDir) {
    final f = File(p.join(dataDir, 'kmessage.lock')).openSync(mode: FileMode.append);
    try {
      f.lockSync(FileLock.exclusive); // non-blocking: throws if held elsewhere
      _lock = f; // held (open) for the life of the process
      return true;
    } on FileSystemException {
      f.closeSync();
      return false;
    }
  }

  /// Asks the running copy to show its window.
  static void requestShow(String dataDir) =>
      File(p.join(dataDir, 'show-request')).writeAsStringSync(DateTime.now().toIso8601String());

  /// Calls [onShow] whenever another launch asks this copy to show itself.
  ///
  /// If the folder can't be watched (the system is out of file watchers),
  /// a second launch still exits; it just can't bring this window back.
  static StreamSubscription<FileSystemEvent> listenForShow(String dataDir, void Function() onShow) =>
      Directory(dataDir)
          .watch(events: FileSystemEvent.create | FileSystemEvent.modify)
          .where((e) => p.basename(e.path) == 'show-request')
          .listen((_) => onShow(), onError: (Object _) {}, cancelOnError: true);

  static bool get held => _lock != null;
}
