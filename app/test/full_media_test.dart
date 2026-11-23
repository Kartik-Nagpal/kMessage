import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/state/app_state.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final ctrl = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final requests = <String>[];
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    if (method == 'requestFullMedia') {
      requests.add('${params['msgId']}/${(params['media'] as Map)['actionMessageId']}');
    }
    return method == 'fetchMessages' ? {'messages': []} : null;
  }
}

const full = {'id': 'M1', 'key': 'a2V5', 'actionMessageId': 'a1', 'mimeType': 'image/jpeg'};
const thumbOnly = {'id': '', 'thumbnailId': 'T1', 'thumbnailKey': 'dGs=', 'actionMessageId': 'a1', 'mimeType': 'image/jpeg'};

Map<String, dynamic> message(String id, DateTime ts, List<Map<String, dynamic>> media) => {
      'id': id,
      'conversationId': 'c',
      'status': 'received',
      'fromMe': false,
      'text': '',
      'timestamp': ts.toUtc().toIso8601String(),
      'media': media,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_media');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({'id': 'c', 'name': 'Chat', 'lastMessageAt': DateTime.now().toUtc().toIso8601String()})
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('Media: thumbnail-only parts expose the thumbnail and need a full request', () {
    final m = Media(Map.of(thumbOnly));
    expect(m.hasFull, isFalse);
    expect(m.thumbnail!.id, 'T1');
    expect(Media(Map.of(full)).hasFull, isTrue);
    expect(Media({'id': '', 'actionMessageId': 'a1'}).thumbnail, isNull);
  });

  test('a later thumbnail-only copy never replaces a known full picture', () {
    final t = DateTime.utc(2024);
    db.upsertMessages([Message(message('m', t, [Map.of(full)]))]);
    db.upsertMessages([Message(message('m', t, [Map.of(thumbOnly)]))]); // e.g. a re-fetched history page
    final stored = db.messagesSince('c', 0).single;
    expect(stored.media.single.id, 'M1');

    // And the other way round: a full copy replaces the thumbnail.
    db.upsertMessages([Message(message('n', t, [Map.of(thumbOnly)]))]);
    db.upsertMessages([Message(message('n', t, [Map.of(full)]))]);
    expect(db.messagesSince('c', 0).firstWhere((x) => x.id == 'n').media.single.id, 'M1');
  });

  test('full-size requests go out once per picture, only while connected', () async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: true, dataDir: dir.path);
    final media = Media(Map.of(thumbOnly));
    s.requestFullMedia('m', media); // offline: nothing
    await Future<void>.delayed(Duration.zero);
    expect(core.requests, isEmpty);
    s.conn = ConnState.connected;
    s.requestFullMedia('m', media);
    s.requestFullMedia('m', media); // rebuild: no repeat
    s.requestFullMedia('m', Media(Map.of(full))); // already full: nothing
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(core.requests, ['m/a1']);
    s.requestFullMedia('m', media, retry: true); // tap
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(core.requests, ['m/a1', 'm/a1']);
    s.dispose();
  });

  test('the phone\'s update for an old picture does not notify', () async {
    final core = FakeCore();
    final s = AppState(core, db, hasSession: true, dataDir: dir.path)..focused = false;
    final shown = <String>[];
    s.notify = ({required convId, required title, required body, required sound}) async => shown.add(body);
    final old = DateTime.now().subtract(const Duration(days: 30));
    core.ctrl.add({'kind': 'message', 'message': message('m', old, [Map.of(full)])}); // live update, not replay
    expect(shown, isEmpty);
    core.ctrl.add({'kind': 'message', 'message': message('new', DateTime.now(), [Map.of(full)])});
    expect(shown.length, 1);
    s.dispose();
  });
}
