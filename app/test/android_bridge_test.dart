// The Android wake-up, from the Dart side: Google Messages' notification
// may only be taken down ("drained") once kMessage's own are on screen.
// (What the engine does on a wake-up is tested in core/engine.)
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/engine.dart';
import 'package:kmessage/services/android_bridge.dart';
import 'package:kmessage/services/effects.dart';

import 'support/fake_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const wake = MethodChannel('test/wake');
  late List<String> log; // what happened, in order
  late FakeTransport f;
  late EffectsPump pump;
  late AndroidBridge bridge;
  Completer<void>? showing; // set: a notification takes this long to post

  setUp(() {
    log = [];
    showing = null;
    f = FakeTransport();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(wake, (c) async {
      log.add(c.method);
      return null;
    });
    pump = EffectsPump(f.engine, handle: (e) async {
      await showing?.future;
      log.add('shown ${e.notify?.messageId ?? e.type.wire}');
    })
      ..start()
      ..ready();
    bridge = AndroidBridge(f.engine, pump, wake: wake, shown: const Duration(milliseconds: 200));
  });

  Effect notify(int seq, String id) =>
      Effect(seq: seq, type: EffectType.notify, notify: Notice(convId: 'c', messageId: id, chatName: 'Chat', body: 'hi'));

  test('Google\'s notification goes only after ours are shown', () async {
    showing = Completer();
    f.on('wake', (p) {
      f.effect(notify(1, 'm1'));
      f.effect(notify(2, 'm2'));
      return WakeResult(caughtUp: true, effectSeq: 2);
    });
    final done = bridge.onWake();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(log, isEmpty, reason: 'the engine is done, but nothing is on screen yet');
    showing!.complete();
    await done;
    expect(log, ['shown m1', 'shown m2', 'drained', 'syncDone']);
    expect(f.callsTo('wake').single, {'fresh': false});
    expect(f.callsTo('effectsHandled').last, {'seq': 2});
  });

  test('nothing new: drained at once', () async {
    f.on('wake', (p) => WakeResult(caughtUp: true, effectSeq: 0));
    await bridge.onWake(fresh: true);
    expect(log, ['drained', 'syncDone']);
    expect(f.callsTo('wake').single, {'fresh': true});
  });

  test('a wake-up that could not catch up keeps Google\'s notification', () async {
    f.on('wake', (p) => WakeResult(caughtUp: false, effectSeq: 0));
    await bridge.onWake();
    expect(log, ['syncDone']);
    // So does one that failed outright,
    log.clear();
    f.on('wake', (p) => throw EngineException('wake', ErrorCode.internal, 'boom'));
    await bridge.onWake();
    expect(log, ['syncDone']);
    // and one whose notifications never made it to the screen.
    log.clear();
    showing = Completer();
    f.on('wake', (p) {
      f.effect(notify(1, 'm1'));
      return WakeResult(caughtUp: true, effectSeq: 1);
    });
    await bridge.onWake();
    expect(log, ['syncDone']);
  });

  test('overlapping wake-ups: each drains, the sync service is released once', () async {
    final answers = <Completer<WakeResult>>[];
    f.on('wake', (p) {
      answers.add(Completer());
      return answers.last.future;
    });
    final all = [bridge.onWake(), bridge.onWake()];
    await Future<void>.delayed(Duration.zero);
    answers[0].complete(WakeResult(caughtUp: true, effectSeq: 0));
    await all[0];
    expect(log, ['drained']);
    answers[1].complete(WakeResult(caughtUp: true, effectSeq: 0));
    await all[1];
    expect(log, ['drained', 'drained', 'syncDone']);
  });

  test('effects are carried out in order, and one that fails does not hold up the rest', () async {
    final seen = <int>[];
    final p = EffectsPump(f.engine, handle: (e) async {
      if (e.seq == 2) throw StateError('no notification service');
      seen.add(e.seq);
    })
      ..start();
    for (var i = 1; i <= 3; i++) {
      f.effect(Effect(seq: i, type: EffectType.dismiss, convId: 'c'));
    }
    await Future<void>.delayed(Duration.zero);
    expect(seen, isEmpty, reason: 'collected, not carried out, until the notifier is up');
    p.ready();
    await p.handledUpTo(3);
    expect(seen, [1, 3]);
    expect(p.handled, 3);
    p.dispose();
  });
}
