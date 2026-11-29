import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' show MediaKit;
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/services/video_frame.dart';
import 'package:kmessage/state/app_state.dart';
import 'package:kmessage/ui/app_scope.dart';
import 'package:kmessage/ui/conversation_view.dart';

class FakeCore extends Kcore {
  FakeCore() : super.forTesting();
  final calls = <String>[];
  @override
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add(method);
    return method == 'fetchMessages' ? {'messages': []} : null;
  }
}

Message msg(String id, List<Map<String, dynamic>> media) => Message({
  'id': id,
  'conversationId': 'c',
  'status': 'received',
  'fromMe': false,
  'text': '',
  'timestamp': DateTime.now().toUtc().toIso8601String(),
  'media': media,
});

const video = {
  'id': 'V1',
  'key': 'a2V5',
  'actionMessageId': 'a1',
  'mimeType': 'video/mp4',
  'width': 1920,
  'height': 1080,
};
const photo = {'id': 'P1', 'key': 'a2V5', 'mimeType': 'image/jpeg'};
const pdf = {'id': 'F1', 'key': 'a2V5', 'mimeType': 'application/pdf', 'name': 'doc.pdf'};

void main() {
  test('isVideo and the text-less preview label', () {
    expect(Media(Map.of(video)).isVideo, isTrue);
    expect(Media(Map.of(video)).isImage, isFalse);
    expect(msg('a', [video]).mediaLabel, 'Video');
    expect(msg('a', [video, video]).mediaLabel, '2 Videos');
    expect(msg('a', [photo]).mediaLabel, 'Photo');
    expect(msg('a', [photo, video]).mediaLabel, 'Attachment');
    expect(msg('a', [pdf]).mediaLabel, 'Attachment');
  });

  testWidgets('a video shows as a playable tile, not a file row', (t) async {
    final dir = Directory.systemTemp.createTempSync('kmessage_video');
    final db = LocalDb.open(dir.path);
    addTearDown(() {
      db.close();
      dir.deleteSync(recursive: true);
    });
    db.upsertConversations([
      Conversation({'id': 'c', 'name': 'Chat', 'lastMessageAt': DateTime.now().toUtc().toIso8601String()}),
    ]);
    db.upsertMessages([
      msg('m', [video, pdf]),
    ]);
    final s = AppState(FakeCore(), db, hasSession: true, dataDir: dir.path)
      ..grabFrame = ((_, _) async => false)
      ..select('c');
    await t.pumpWidget(
      AppScope(
        state: s,
        child: const CupertinoApp(
          home: CupertinoPageScaffold(child: ConversationView(convId: 'c')),
        ),
      ),
    );
    await t.pump();
    await t.pump();
    expect(find.byKey(const ValueKey('video-V1')), findsOneWidget);
    expect(find.byKey(const ValueKey('video-play')), findsOneWidget);
    // Only the PDF is listed as a file.
    expect(find.byIcon(CupertinoIcons.paperclip), findsOneWidget);
    expect(find.text('doc.pdf'), findsOneWidget);
  });

  group('video stills', () {
    late Directory dir;
    late LocalDb db;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('kmessage_still');
      Directory('${dir.path}/media').createSync();
      db = LocalDb.open(dir.path);
    });
    tearDown(() {
      db.close();
      dir.deleteSync(recursive: true);
    });

    test('Google sends none for videos: a frame from the download is kept', () async {
      final core = FakeCore();
      var grabs = 0;
      AppState make() => AppState(core, db, hasSession: true, dataDir: dir.path)
        ..grabFrame = (src, dst) async {
          grabs++;
          expect(src, endsWith('V1.mp4'));
          File(dst).writeAsStringSync('jpeg');
          return true;
        };
      final s = make();
      final path = await s.videoThumb(Media(Map.of(video)));
      expect(path, '${dir.path}/media/V1.still.jpg');
      expect(File(path!).existsSync(), isTrue);
      expect(core.calls, ['downloadMedia']);
      expect(await s.videoThumb(Media(Map.of(video))), path);
      // A later run reuses the saved still without downloading again.
      expect(await make().videoThumb(Media(Map.of(video))), path);
      expect(grabs, 1);
      expect(core.calls, ['downloadMedia']);
    });

    test('a big video waits for a tap; a sent thumbnail is used as is', () async {
      final core = FakeCore();
      final s = AppState(core, db, hasSession: true, dataDir: dir.path)..grabFrame = (_, _) async => fail('no grab');
      expect(await s.videoThumb(Media({...video, 'size': 60 << 20})), isNull);
      expect(core.calls, isEmpty);
      final withThumb = Media({...video, 'thumbnailId': 'T1', 'thumbnailKey': 'a2V5'});
      expect(await s.videoThumb(withThumb), endsWith('T1.jpeg'));
    });
  });

  test(
    'desktop: a frame from a real clip',
    () async {
      final dir = Directory.systemTemp.createTempSync('kmessage_frame');
      addTearDown(() => dir.deleteSync(recursive: true));
      final clip = '${dir.path}/clip.mp4';
      final made = await Process.run('ffmpeg', [
        '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc=duration=2:size=320x240:rate=10', //
        '-pix_fmt', 'yuv420p', clip,
      ]);
      expect(made.exitCode, 0, reason: '${made.stderr}');
      MediaKit.ensureInitialized();
      final out = '${dir.path}/still.jpg';
      expect(await grabVideoFrame(clip, out), isTrue);
      expect(File(out).readAsBytesSync().take(2), [0xFF, 0xD8]); // JPEG
    },
    skip: !Platform.isLinux || Process.runSync('which', ['ffmpeg']).exitCode != 0
        ? 'needs Linux, ffmpeg and libmpv'
        : false,
  );
}
