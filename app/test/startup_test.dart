import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/state/app_state.dart';

/// Requests finish only when the test lets them, to see what is in flight.
class SlowCore extends Kcore {
  SlowCore() : super.forTesting();
  final ctrl = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final started = <(String, Map<String, dynamic>)>[];
  final _waiting = <(String, Completer<dynamic>)>[];
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) {
    started.add((method, params));
    if (method != 'listConversations' && method != 'fetchMessages') return Future.value(null);
    final c = Completer<dynamic>();
    _waiting.add((method, c));
    return c.future;
  }

  int inFlight(String method) => _waiting.where((w) => w.$1 == method).length;

  /// Answers the oldest waiting [method] request.
  void answer(String method, dynamic result) {
    final i = _waiting.indexWhere((w) => w.$1 == method);
    _waiting.removeAt(i).$2.complete(result);
  }

  List<int> listCounts() => [
        for (final (m, p) in started)
          if (m == 'listConversations') p['count'] as int
      ];
}

Map<String, dynamic> conv(String id, {bool unread = false}) => {
      'id': id,
      'name': id,
      'unread': unread,
      'lastMessageAt': DateTime.now().toUtc().toIso8601String(),
      'lastMessageId': 'm-$id',
    };

Future<void> tick() => Future<void>.delayed(const Duration(milliseconds: 5));

void main() {
  late Directory dir;
  late LocalDb db;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_startup');
    db = LocalDb.open(dir.path);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState make(SlowCore core) => AppState(core, db, hasSession: true, dataDir: dir.path)
    ..grabFrame = ((_, _) async => false)
    ..dismissNotification = (id) async {}
    ..notify = (n) async {};

  test('after connecting, the newest chats are asked for alongside the full list and shown first', () async {
    final core = SlowCore();
    final s = make(core);
    await s.connect();
    core.ctrl.add({'kind': 'state', 'state': 'connected'});
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(core.listCounts(), [AppState.recentChats, 150]);
    core.answer('listConversations', [conv('a')]);
    await tick();
    expect(s.conversations.map((c) => c.id), ['a'], reason: 'shown as soon as the short list is back');
    core.answer('listConversations', [conv('a'), conv('b')]);
    await tick();
    expect(s.conversations, hasLength(2));
    s.dispose();
  });

  test('two callers wanting the same list share one request', () async {
    final core = SlowCore();
    final s = make(core);
    final first = s.refreshConversations(), second = s.refreshConversations();
    expect(core.listCounts(), [150]);
    core.answer('listConversations', [conv('a')]);
    await Future.wait([first, second]);
    // Done: the next call asks again.
    unawaited(s.refreshConversations());
    expect(core.listCounts(), [150, 150]);
    s.dispose();
  });

  test('a catch-up notifies from the short list and fetches the unread chats together', () async {
    final core = SlowCore();
    final s = make(core);
    core.ctrl.add({'kind': 'state', 'state': 'connected'});
    final done = s.catchUp();
    await tick();
    expect(core.listCounts(), [AppState.recentChats]);
    core.answer('listConversations', [conv('a', unread: true), conv('b', unread: true), conv('c', unread: true)]);
    await tick();
    // All three chats' messages are requested before any has answered.
    expect(core.inFlight('fetchMessages'), 3);
    for (var i = 0; i < 3; i++) {
      core.answer('fetchMessages', {'messages': []});
    }
    await done;
    expect(core.listCounts(), [AppState.recentChats, 150], reason: 'the full list follows, unwaited');
    s.dispose();
  });
}
