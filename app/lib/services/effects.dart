// Carries out what the engine tells the app to do.
//
// The engine decides (which message gets a notification, when one goes
// away, that Google signed the user out); this does it, once each and in
// the order given. It also knows how far it has got, which the Android
// wake-up needs: Google Messages' own notification may only be taken down
// once kMessage's are on screen.
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core_bridge/engine.dart';

class EffectsPump {
  EffectsPump(this.engine, {required this.handle});

  final Engine engine;

  /// Does one effect (shows a notification, …). Errors are logged and the
  /// pump moves on: one failed notification must not hold up the rest.
  final Future<void> Function(Effect) handle;

  /// The number of the last effect carried out.
  int get handled => _handled;
  var _handled = 0;
  final _ready = Completer<void>();
  Future<void> _chain = Future.value();
  final _waiters = <(int, Completer<void>)>[];
  StreamSubscription<Effect>? _sub;

  /// Starts collecting effects. Call before the engine is opened, so none
  /// is missed; nothing is carried out until [ready].
  void start() {
    _sub ??= engine.effects.listen((e) => _chain = _chain.then((_) => _run(e)));
  }

  /// The services effects need (notifications) are up: carry them out.
  void ready() {
    if (!_ready.isCompleted) _ready.complete();
  }

  Future<void> _run(Effect e) async {
    await _ready.future;
    try {
      await handle(e);
    } catch (err) {
      debugPrint('effect ${e.type.wire} failed: $err');
    }
    _handled = e.seq;
    _waiters.removeWhere((w) {
      if (w.$1 > _handled) return false;
      w.$2.complete();
      return true;
    });
    unawaited(engine.effectsHandled(seq: e.seq).catchError((Object _) {}));
  }

  /// Completes when every effect up to [seq] has been carried out.
  Future<void> handledUpTo(int seq) {
    if (_handled >= seq) return Future.value();
    final c = Completer<void>();
    _waiters.add((seq, c));
    return c.future;
  }

  void dispose() => _sub?.cancel();
}
