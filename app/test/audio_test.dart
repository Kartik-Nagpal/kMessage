import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart' show PointerUpEvent;
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/services/audio_playback.dart';
import 'package:kmessage/services/voice_recorder.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/conversation_view.dart';
import 'package:kmessage/ui/motion.dart';
import 'package:path/path.dart' as p;

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final ctrl = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];
  @override
  Stream<Map<String, dynamic>> get events => ctrl.stream;
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add((method, params));
    if (method == 'downloadMedia') {
      File(params['path'] as String)
        ..createSync(recursive: true)
        ..writeAsBytesSync([1, 2, 3]);
    }
    return method == 'fetchMessages' ? {'messages': []} : null;
  }
}

/// A player that does what it is told and reports it, like media_kit's.
class FakeEngine implements AudioEngine {
  final log = <String>[];
  final _position = StreamController<Duration>.broadcast(sync: true);
  final _duration = StreamController<Duration>.broadcast(sync: true);
  final _playing = StreamController<bool>.broadcast(sync: true);
  final _completed = StreamController<bool>.broadcast(sync: true);
  final _error = StreamController<String>.broadcast(sync: true);
  Duration length = const Duration(seconds: 23);
  bool undecodable = false;

  @override
  Future<void> open(String path) async {
    log.add('open ${p.basename(path)}');
    if (undecodable) {
      _error.add('no decoder');
    } else {
      _duration.add(length);
    }
  }

  @override
  Future<void> play() async {
    log.add('play');
    if (!undecodable) _playing.add(true);
  }

  @override
  Future<void> pause() async {
    log.add('pause');
    _playing.add(false);
  }

  @override
  Future<void> seek(Duration to) async {
    log.add('seek ${to.inSeconds}');
    _position.add(to);
  }

  void at(Duration d) => _position.add(d);
  void finish() {
    _playing.add(false);
    _completed.add(true);
  }

  @override
  Stream<Duration> get position => _position.stream;
  @override
  Stream<Duration> get duration => _duration.stream;
  @override
  Stream<bool> get playing => _playing.stream;
  @override
  Stream<bool> get completed => _completed.stream;
  @override
  Stream<String> get error => _error.stream;
  @override
  Future<void> dispose() async {}
}

Message msg(String id, List<Map<String, dynamic>> media) => Message({
      'id': id,
      'conversationId': 'c',
      'status': 'received',
      'fromMe': false,
      'text': '',
      'timestamp': '2026-01-02T00:00:00Z',
      'media': media,
    });

const voice = {'id': 'A1', 'key': 'a2V5', 'mimeType': 'audio/mp4', 'name': 'Voice 001.m4a'};
const song = {'id': 'A2', 'key': 'a2V5', 'mimeType': 'audio/mpeg'};
const pdf = {'id': 'F1', 'key': 'a2V5', 'mimeType': 'application/pdf', 'name': 'doc.pdf'};

void main() {
  group('recording', recordingTests);
  late Directory dir;
  late LocalDb db;
  late FakeCore core;
  late FakeEngine engine;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_audio');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({'id': 'c', 'name': 'Chat', 'isRcs': true, 'lastMessageAt': '2026-01-02T00:00:00Z'}),
      Conversation({'id': 'sms', 'name': 'Texts', 'lastMessageAt': '2026-01-01T00:00:00Z'}),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState make() {
    engine = FakeEngine();
    return AppState(core = FakeCore(), db, hasSession: true, dataDir: dir.path)
      ..grabFrame = ((_, _) async => false)
      ..dismissNotification = (id) async {}
      ..audio.makeEngine = () => engine;
  }

  Future<void> pumpChat(WidgetTester t, AppState s, [String id = 'c']) async {
    await t.runAsync(() => s.select(id));
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(key: ValueKey(id), convId: id))),
    ));
    await t.pump();
  }

  Future<void> tapAsync(WidgetTester t, Finder f) async {
    await t.tap(f);
    // A bubble waits out the double-tap window (tapbacks) before a tap counts.
    await t.pump(const Duration(milliseconds: 400));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump();
  }

  test('audio is its own kind of attachment', () {
    expect(Media(Map.of(voice)).isAudio, isTrue);
    expect(msg('a', [voice]).mediaLabel, 'Audio message');
    expect(msg('a', [voice, song]).mediaLabel, '2 Audio messages');
    expect(msg('a', [voice, pdf]).mediaLabel, 'Attachment');
    expect(Media.local('x', '/tmp/clip.m4a').isAudio, isTrue);
    expect(Media.local('x', '/tmp/clip.opus').isAudio, isTrue);
    expect(extensionForMime('audio/mp4'), 'm4a');
  });

  testWidgets('an audio attachment is a player, not a file row', (t) async {
    final s = make();
    db.upsertMessages([msg('m1', [voice, pdf])]);
    await pumpChat(t, s);
    expect(find.byKey(const ValueKey('audio-A1')), findsOneWidget);
    expect(find.text('Voice 001.m4a'), findsOneWidget, reason: 'its length isn\'t known until it is opened');
    expect(find.byIcon(CupertinoIcons.paperclip), findsOneWidget);
    expect(find.text('doc.pdf'), findsOneWidget);

    // First tap downloads it (as .m4a, not .mp4) and plays.
    await tapAsync(t, find.byKey(const ValueKey('audio-A1')));
    expect(core.calls.where((c) => c.$1 == 'downloadMedia').single.$2['path'], endsWith('A1.m4a'));
    expect(engine.log, ['open A1.m4a', 'play']);
    expect(find.byKey(const ValueKey('audio-pause')), findsOneWidget);
    engine.at(const Duration(seconds: 7));
    await t.pump();
    expect(find.text('0:07 / 0:23'), findsOneWidget);

    // Tapping the bar seeks; tapping the button pauses, then resumes.
    final bar = t.getRect(find.byKey(const ValueKey('audio-bar-A1')));
    await t.tapAt(Offset(bar.left + bar.width / 2, bar.center.dy));
    await t.pump(const Duration(milliseconds: 400));
    expect(engine.log.last, 'seek 11');
    // So does dragging along it (not taken for the bubble's reply swipe).
    await t.dragFrom(Offset(bar.left + 4, bar.center.dy), Offset(bar.width - 8, 0));
    await t.pump(const Duration(milliseconds: 400));
    expect(engine.log.last, 'seek 22');
    expect(s.replyTo('c'), isNull);
    await tapAsync(t, find.byKey(const ValueKey('audio-A1')));
    expect(engine.log.last, 'pause');
    expect(find.byKey(const ValueKey('audio-play')), findsOneWidget);
    await tapAsync(t, find.byKey(const ValueKey('audio-A1')));
    expect(engine.log.last, 'play');
    expect(core.calls.where((c) => c.$1 == 'downloadMedia'), hasLength(1));

    // At the end it resets and shows its length.
    engine.finish();
    await t.pump();
    expect(find.byKey(const ValueKey('audio-play')), findsOneWidget);
    expect(find.text('0:23'), findsOneWidget);
  });

  testWidgets('starting a second clip takes over from the first', (t) async {
    final s = make();
    db.upsertMessages([
      msg('m1', [voice]),
      msg('m2', [song])
    ]);
    await pumpChat(t, s);
    await tapAsync(t, find.byKey(const ValueKey('audio-A1')));
    await tapAsync(t, find.byKey(const ValueKey('audio-A2')));
    expect(engine.log, ['open A1.m4a', 'play', 'open A2.mp3', 'play']);
    expect(s.audio.currentId, 'A2');
    expect(find.byKey(const ValueKey('audio-pause')), findsOneWidget);
    expect(find.byKey(const ValueKey('audio-play')), findsOneWidget);
  });

  testWidgets('a clip the player can\'t decode is offered to another app', (t) async {
    final s = make();
    db.upsertMessages([
      msg('m1', [
        {'id': 'A3', 'key': 'a2V5', 'mimeType': 'audio/amr'}
      ])
    ]);
    await pumpChat(t, s);
    engine.undecodable = true;
    await tapAsync(t, find.byKey(const ValueKey('audio-A3')));
    expect(s.audio.isUnplayable('A3'), isTrue);
    expect(find.text('Open in another app'), findsOneWidget);
    expect(find.byIcon(CupertinoIcons.square_arrow_up), findsOneWidget);
  });

  testWidgets('an audio file waiting in the tray can be played before sending', (t) async {
    final s = make();
    final clip = File(p.join(dir.path, 'memo.m4a'))..writeAsBytesSync([1, 2, 3]);
    s.addAttachments('c', [clip.path]);
    await pumpChat(t, s);
    await tapAsync(t, find.byKey(const ValueKey('attachment-play')));
    expect(engine.log, ['open memo.m4a', 'play']);
    expect(find.byIcon(CupertinoIcons.pause_fill), findsOneWidget);
    // Removing it stops it.
    await t.tap(find.byKey(const ValueKey('attachment-remove')));
    await t.pump();
    expect(engine.log.last, 'pause');
    expect(s.audio.currentId, isNull);
  });
}

/// Writes a file when started, as a real recorder does.
class FakeRecorder implements VoiceRecorder {
  final log = <String>[];
  String? unavailableBecause;
  bool empty = false;
  final levels = StreamController<double>.broadcast(sync: true);
  String? path;

  @override
  Future<String?> unavailable() async => unavailableBecause;
  @override
  Future<void> start(String path) async {
    log.add('start');
    this.path = path;
    File(path).writeAsBytesSync(empty ? [] : [1, 2, 3]);
  }

  @override
  Stream<double> get level => levels.stream;
  @override
  Future<bool> stop() async {
    log.add('stop');
    return !empty;
  }

  @override
  Future<void> cancel() async => log.add('cancel');
  @override
  Future<void> dispose() async {}
}

void recordingTests() {
  late Directory dir;
  late LocalDb db;
  late FakeCore core;
  late FakeRecorder rec;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_voice');
    db = LocalDb.open(dir.path);
    db.upsertConversations([
      Conversation({'id': 'c', 'name': 'Chat', 'isRcs': true, 'lastMessageAt': '2026-01-02T00:00:00Z'}),
      Conversation({'id': 'sms', 'name': 'Texts', 'lastMessageAt': '2026-01-01T00:00:00Z'}),
    ]);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState make() => AppState(core = FakeCore(), db, hasSession: true, dataDir: dir.path)
    ..grabFrame = ((_, _) async => false)
    ..dismissNotification = (id) async {}
    ..recorder = rec = FakeRecorder();

  Future<void> pumpChat(WidgetTester t, AppState s, [String id = 'c']) async {
    await t.runAsync(() => s.select(id));
    await t.pumpWidget(AppScope(
      state: s,
      child: CupertinoApp(home: CupertinoPageScaffold(child: ConversationView(key: ValueKey(id), convId: id))),
    ));
    await t.pump();
  }

  final mic = find.byKey(const ValueKey('mic-button'));
  List<String> sentFiles() => [
        for (final (m, a) in core.calls)
          if (m == 'sendFile') p.basename(a['path'] as String)
      ];

  testWidgets('the microphone shows in an empty RCS composer only', (t) async {
    final s = make();
    await pumpChat(t, s);
    expect(mic, findsOneWidget);
    expect(find.byKey(const ValueKey('send-button')), findsNothing);
    await t.enterText(find.byType(CupertinoTextField), 'hi');
    await t.pump();
    expect(mic, findsNothing);
    expect(find.byKey(const ValueKey('send-button')), findsOneWidget);
    await t.pump(const Duration(seconds: 5));

    await pumpChat(t, s, 'sms');
    expect(mic, findsNothing, reason: 'a clip in an SMS chat would go as an MMS');
    expect(find.byKey(const ValueKey('send-button')), findsOneWidget);
  });

  testWidgets('tap: records until Stop, then the clip waits in the tray for Send', (t) async {
    final s = make();
    await pumpChat(t, s);
    await t.tap(mic);
    await t.pump();
    expect(rec.log, ['start']);
    expect(find.byKey(const ValueKey('recording-bar')), findsOneWidget);
    expect(find.byType(CupertinoTextField), findsNothing);
    await t.pump(const Duration(seconds: 3));
    expect(find.text('0:03'), findsOneWidget);
    expect(sentFiles(), isEmpty);

    await t.tap(mic); // now Stop
    await t.pump();
    expect(rec.log, ['start', 'stop']);
    expect(find.byKey(const ValueKey('recording-bar')), findsNothing);
    expect(s.attachments('c').single, endsWith('Voice message.m4a'));
    expect(find.byKey(const ValueKey('attachment-play')), findsOneWidget);
    expect(sentFiles(), isEmpty, reason: 'nothing is sent until Send');

    await t.tap(find.byKey(const ValueKey('send-button')));
    await t.pump();
    expect(sentFiles(), ['Voice message.m4a']);
    expect(core.calls.last.$2['mime'], 'audio/mp4');
  });

  testWidgets('tap, then Cancel: nothing is kept', (t) async {
    final s = make();
    await pumpChat(t, s);
    await t.tap(mic);
    await t.pump(const Duration(seconds: 1));
    final file = rec.path!;
    await t.tap(find.byKey(const ValueKey('record-cancel')));
    await t.pump();
    expect(rec.log, ['start', 'cancel']);
    expect(s.attachments('c'), isEmpty);
    expect(File(file).existsSync(), isFalse);
    expect(sentFiles(), isEmpty);
    expect(mic, findsOneWidget);
  });

  testWidgets('hold: records while held and sends on release', (t) async {
    final s = make();
    await pumpChat(t, s);
    final g = await t.startGesture(t.getCenter(mic));
    await t.pump();
    expect(rec.log, ['start'], reason: 'recording starts with the press');
    await t.pump(const Duration(seconds: 2));
    expect(find.text('Release to send · slide away to cancel'), findsOneWidget);
    await g.up();
    await t.pump();
    expect(rec.log, ['start', 'stop']);
    expect(sentFiles(), ['Voice message.m4a']);
    expect(s.attachments('c'), isEmpty);
    expect(find.byKey(const ValueKey('recording-bar')), findsNothing);
  });

  testWidgets('hold, slide away, release: cancelled; sliding back re-arms', (t) async {
    final ticks = <HapticKind>[];
    Haptics.play = ticks.add;
    addTearDown(() => Haptics.play = (_) {});
    final s = make();
    await pumpChat(t, s);
    final start = t.getCenter(mic);
    final g = await t.startGesture(start);
    await t.pump(const Duration(seconds: 1));
    await g.moveTo(start + const Offset(-120, 0));
    await t.pump();
    expect(find.text('Release to cancel'), findsOneWidget);
    await g.moveTo(start + const Offset(-10, 0));
    await t.pump();
    expect(find.text('Release to send · slide away to cancel'), findsOneWidget);
    expect(ticks, [HapticKind.arm, HapticKind.arm, HapticKind.tick]); // started, armed, backed off
    await g.moveTo(start + const Offset(0, -150));
    await t.pump();
    await g.up();
    await t.pump();
    expect(rec.log, ['start', 'cancel']);
    expect(sentFiles(), isEmpty);
    expect(s.attachments('c'), isEmpty);
  });

  testWidgets('slide away before the press is a hold, release after: cancelled', (t) async {
    final s = make();
    await pumpChat(t, s);
    final start = t.getCenter(mic);
    final g = await t.startGesture(start);
    await t.pump(const Duration(milliseconds: 100));
    await g.moveTo(start + const Offset(-120, 0)); // before 500 ms
    await t.pump(const Duration(seconds: 1)); // no move since
    expect(find.text('Release to cancel'), findsOneWidget);
    await g.up();
    await t.pump();
    expect(rec.log, ['start', 'cancel']);
    expect(sentFiles(), isEmpty);
  });

  testWidgets('a hold released away from the button, with no move reported first: cancelled', (t) async {
    final s = make();
    await pumpChat(t, s);
    final start = t.getCenter(mic);
    final ptr = TestPointer(7);
    await t.sendEventToBinding(ptr.down(start));
    await t.pump(const Duration(seconds: 1));
    // The release is the first report of the pointer's new place.
    await t.sendEventToBinding(PointerUpEvent(pointer: 7, position: start + const Offset(-150, 0)));
    await t.pump();
    expect(rec.log, ['start', 'cancel']);
    expect(sentFiles(), isEmpty);
  });

  testWidgets('the system cancelling a held press never sends it', (t) async {
    final s = make();
    await pumpChat(t, s);
    final g = await t.startGesture(t.getCenter(mic));
    await t.pump(const Duration(seconds: 2));
    await g.cancel();
    await t.pump();
    expect(rec.log, ['start', 'cancel']);
    expect(sentFiles(), isEmpty);
    expect(s.attachments('c'), isEmpty);
    expect(find.byKey(const ValueKey('recording-bar')), findsNothing);
  });

  testWidgets('the system cancelling a quick press drops its recording', (t) async {
    final s = make();
    await pumpChat(t, s);
    final g = await t.startGesture(t.getCenter(mic));
    await t.pump(const Duration(milliseconds: 100));
    await g.cancel();
    await t.pump(const Duration(seconds: 1));
    expect(rec.log, ['start', 'cancel']);
    expect(sentFiles(), isEmpty);
    expect(find.byKey(const ValueKey('recording-bar')), findsNothing);
  });

  testWidgets('the system cancelling the Stop press keeps the tap recording going', (t) async {
    final s = make();
    await pumpChat(t, s);
    await t.tap(mic);
    await t.pump(const Duration(seconds: 1));
    final g = await t.startGesture(t.getCenter(mic));
    await t.pump();
    await g.cancel();
    await t.pump();
    expect(rec.log, ['start']);
    expect(sentFiles(), isEmpty);
    expect(find.byKey(const ValueKey('recording-bar')), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('record-cancel')));
    await t.pump();
  });

  testWidgets('a quick press never sends: it becomes a tap recording', (t) async {
    final s = make();
    await pumpChat(t, s);
    final g = await t.startGesture(t.getCenter(mic));
    await t.pump(const Duration(milliseconds: 300));
    await g.up();
    await t.pump(const Duration(seconds: 2));
    expect(rec.log, ['start']);
    expect(sentFiles(), isEmpty);
    expect(find.byKey(const ValueKey('recording-bar')), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('record-cancel')));
    await t.pump();
  });

  testWidgets('recording stops at the longest length and waits in the tray, even while held', (t) async {
    final s = make();
    await pumpChat(t, s);
    final g = await t.startGesture(t.getCenter(mic));
    await t.pump(AppState.maxVoiceMessage + const Duration(seconds: 1));
    expect(rec.log, ['start', 'stop']);
    expect(s.attachments('c'), hasLength(1));
    await g.up();
    await t.pump();
    expect(sentFiles(), isEmpty);
  });

  testWidgets('no microphone, or an empty recording: a message, and nothing attached', (t) async {
    final s = make();
    await pumpChat(t, s);
    rec.unavailableBecause = 'Recording needs pulseaudio-utils and ffmpeg';
    await t.tap(mic);
    await t.pump();
    expect(s.lastError, contains('pulseaudio-utils'));
    expect(rec.log, isEmpty);
    expect(find.byKey(const ValueKey('recording-bar')), findsNothing);

    rec.unavailableBecause = null;
    rec.empty = true;
    await t.tap(mic);
    await t.pump(const Duration(seconds: 1));
    await t.tap(mic);
    await t.pump();
    expect(s.lastError, 'Nothing was recorded.');
    expect(s.attachments('c'), isEmpty);
  });

  testWidgets('leaving the chat mid-recording drops it', (t) async {
    final s = make();
    await pumpChat(t, s);
    await t.tap(mic);
    await t.pump(const Duration(seconds: 1));
    await pumpChat(t, s, 'sms');
    await t.pump();
    expect(rec.log, ['start', 'cancel']);
    expect(s.attachments('c'), isEmpty);
  });
}
