import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/services/single_instance.dart';

void main() {
  test('a second process cannot take the data-folder lock', () async {
    if (!Platform.isLinux) return;
    final dir = Directory.systemTemp.createTempSync('kmessage_lock');
    addTearDown(() => dir.deleteSync(recursive: true));
    // Another "kMessage" holding the lock (same POSIX fcntl lock Dart uses).
    final holder = await Process.start('python3', [
      '-I',
      '-c',
      'import fcntl,sys,time\n'
          'f=open(sys.argv[1],"a"); fcntl.lockf(f, fcntl.LOCK_EX|fcntl.LOCK_NB)\n'
          'print("locked", flush=True); time.sleep(30)',
      '${dir.path}/kmessage.lock',
    ]);
    await holder.stdout.first;
    expect(SingleInstance.acquire(dir.path), isFalse);
    holder.kill();
    await holder.exitCode;
    expect(SingleInstance.acquire(dir.path), isTrue);
  });
}
