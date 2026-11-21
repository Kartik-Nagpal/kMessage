import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/services/avatars.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final calls = <Map<String, dynamic>>[];
  Map<String, String?> photos = {};
  bool fail = false;

  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add({'method': method, ...params});
    if (fail) throw KcoreException(method, 'phone not responding');
    switch (method) {
      case 'thumbnails':
        return {for (final id in (params['ids'] as List).cast<String>()) id: photos[id]};
      case 'groupAvatar':
        return base64Encode([9, 9, 9]);
    }
    throw KcoreException(method, 'unexpected');
  }
}

void main() {
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_avatars');
    db = LocalDb.open(dir.path);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AvatarCache cache(FakeCore core, {bool connected = true}) => AvatarCache(
        core: core,
        db: db,
        dir: '${dir.path}/avatars',
        isConnected: () => connected,
        groupUrl: (id) => id == 'g1' ? 'https://example.invalid/g1' : null,
      );

  test('batches requests, caches on disk, and refreshes at most daily', () {
    fakeAsync((async) {
      final core = FakeCore()..photos = {'p1': base64Encode([1, 2, 3]), 'p2': null};
      final c = cache(core);
      var notified = 0;
      c.addListener(() => notified++);
      expect(c.photo('p1'), isNull);
      expect(c.photo('p2'), isNull);
      expect(c.photo('g:g1'), isNull);
      async.elapse(const Duration(seconds: 1));
      expect(core.calls.where((x) => x['method'] == 'thumbnails').length, 1, reason: 'one batch');
      expect(c.photo('p1'), Uint8List.fromList([1, 2, 3]));
      expect(c.photo('p2'), isNull);
      expect(c.photo('g:g1'), Uint8List.fromList([9, 9, 9]));
      expect(notified, 1);

      // A new cache (app restart) reads from disk and doesn't refetch within a day.
      final core2 = FakeCore();
      final c2 = cache(core2);
      expect(c2.photo('p1'), Uint8List.fromList([1, 2, 3]));
      async.elapse(const Duration(seconds: 1));
      expect(core2.calls, isEmpty);
    });
  });

  test('a removed photo deletes the cached file; failures back off', () {
    fakeAsync((async) {
      final core = FakeCore()..photos = {'p1': base64Encode([1])};
      final c = AvatarCache(
        core: core,
        db: db,
        dir: '${dir.path}/avatars',
        isConnected: () => true,
        groupUrl: (_) => null,
        maxAge: Duration.zero,
      );
      c.photo('p1');
      async.elapse(const Duration(seconds: 1));
      expect(c.photo('p1'), isNotNull);
      core.photos = {'p1': ''};
      async.elapse(const Duration(seconds: 1));
      expect(c.photo('p1'), isNull);
      expect(File('${dir.path}/avatars/p1.img').existsSync(), isFalse);

      core.fail = true;
      final before = core.calls.length;
      async.elapse(const Duration(minutes: 5));
      expect(core.calls.length - before, lessThanOrEqualTo(2), reason: 'backs off after a failure');
      c.dispose();
    });
  });

  test('waits while disconnected', () {
    fakeAsync((async) {
      final core = FakeCore();
      final c = cache(core, connected: false);
      c.photo('p1');
      async.elapse(const Duration(minutes: 2));
      expect(core.calls, isEmpty);
      c.dispose();
    });
  });

  test('resumes when the connection returns', () {
    fakeAsync((async) {
      var connected = false;
      final core = FakeCore()..photos = {'p1': base64Encode([5])};
      final c = AvatarCache(
          core: core, db: db, dir: '${dir.path}/avatars', isConnected: () => connected, groupUrl: (_) => null);
      c.photo('p1');
      async.elapse(const Duration(seconds: 2));
      connected = true;
      c.resume();
      async.elapse(const Duration(seconds: 1));
      expect(c.photo('p1'), Uint8List.fromList([5]));
      c.dispose();
    });
  });
}
