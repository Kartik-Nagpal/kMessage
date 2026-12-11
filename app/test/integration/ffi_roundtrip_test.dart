// Runs against the real Go core. Skipped unless KCORE_LIB points at a
// libkcore built with core/build.sh (CI does this; locally:
//   core/build.sh lib /tmp/libkcore.so && KCORE_LIB=/tmp/libkcore.so flutter test test/integration).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/engine.dart';

void main() {
  final lib = Platform.environment['KCORE_LIB'] ?? '';
  final skip = lib.isEmpty ? 'set KCORE_LIB to a built libkcore to run' : false;

  test('calls go through the library and back, on the worker and on this thread', () async {
    final dir = Directory.systemTemp.createTempSync('kmessage_ffi');
    addTearDown(() => dir.deleteSync(recursive: true));
    final (transport, init) = await FfiTransport.start(dataDir: dir.path);
    expect(init['dataDir'], dir.path);
    final engine = Engine(transport);

    final info = await engine.selfCheck();
    expect(info.sqlite, isNotEmpty);
    expect(info.os, Platform.operatingSystem);

    // Several at once: answers must be matched to their callers.
    final many = await Future.wait([for (var i = 0; i < 20; i++) engine.selfCheck()]);
    expect(many.map((b) => b.sqlite).toSet(), {info.sqlite});

    // A long call (open) answers through the event stream; a sync read works after it.
    final status = await engine.open();
    expect(status.open, isTrue);
    expect(status.hasSession, isFalse);
    expect(status.conn, ConnState.disconnected);
    expect(engine.statusSync().dataDir, dir.path);
    expect(File('${dir.path}/kmessage.db').existsSync(), isTrue);
    addTearDown(engine.shutdown);

    // An unknown method is an error with a code, not a crash.
    await expectLater(
      transport.call('noSuchMethod', const {}),
      throwsA(isA<EngineException>()),
    );
  }, skip: skip);
}
