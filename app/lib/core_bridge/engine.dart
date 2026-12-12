// How the app reaches the engine in libkcore.
//
// Three paths, matching the three kinds of call (see core/api):
//  * sync calls run right here on the UI isolate: they only read the
//    database, so a chat can be drawn in the same frame it was opened;
//  * other calls go to one long-lived worker isolate, so the UI never waits
//    on a write;
//  * long calls answer "pending" and their result arrives with the events.
// A second isolate does nothing but wait for events and pass them on.
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'api.g.dart';
import 'ffi.dart';

export 'api.g.dart';

/// Decodes a response and returns its result, or the id of a pending call.
/// Shared with tests so a fake speaks exactly the same protocol.
({Object? result, int pending}) decodeResponse(String method, String raw) {
  final res = jsonDecode(raw) as Map<String, dynamic>;
  if (res['ok'] != true) {
    throw EngineException(method, ErrorCode.parse(res['code']), res['error'] as String? ?? 'unknown error');
  }
  return (result: res['result'], pending: (res['pending'] as num?)?.toInt() ?? 0);
}

/// Sorts incoming events into the three things the app listens for. Shared
/// by the FFI transport and the test fake.
class EventRouter {
  final _dirty = StreamController<Dirty>.broadcast(sync: true);
  final _effects = StreamController<Effect>.broadcast(sync: true);
  final _waiting = <int, Completer<Object?>>{};
  final _early = <int, OpDone>{};
  final _methods = <int, String>{};

  Stream<Dirty> get dirty => _dirty.stream;
  Stream<Effect> get effects => _effects.stream;

  /// Handles one event (a decoded api.Event).
  void add(Map<String, dynamic> e) {
    if (e['dirty'] case final Map d) {
      _dirty.add(Dirty.fromJson(d.cast()));
    } else if (e['effect'] case final Map f) {
      _effects.add(Effect.fromJson(f.cast()));
    } else if (e['op'] case final Map o) {
      final done = OpDone.fromJson(o.cast());
      final c = _waiting.remove(done.id);
      // The result can beat the "pending" answer here: keep it for whoever asks.
      c == null ? _early[done.id] = done : _finish(c, _methods.remove(done.id) ?? '', done);
    }
  }

  /// Completes when the long call [id] has finished.
  Future<Object?> opResult(String method, int id) {
    final c = Completer<Object?>();
    final done = _early.remove(id);
    if (done != null) {
      _finish(c, method, done);
    } else {
      _waiting[id] = c;
      _methods[id] = method;
    }
    return c.future;
  }

  void _finish(Completer<Object?> c, String method, OpDone done) {
    done.ok ? c.complete(done.result) : c.completeError(EngineException(method, done.code, done.error));
  }
}

/// The real transport: libkcore through dart:ffi.
class FfiTransport implements EngineTransport {
  FfiTransport._(this._worker);

  final SendPort _worker;
  final _router = EventRouter();
  final _replies = <int, Completer<String>>{};
  var _nextId = 0;

  /// Loads the library, starts the core's log and the two helper isolates.
  /// Returns the transport and what kcore_init reported ({hasSession, dataDir}).
  static Future<(FfiTransport, Map<String, dynamic>)> start({String dataDir = '', String logLevel = 'info'}) async {
    final raw = KcoreLibrary.instance.init(dataDir, logLevel);
    final init = decodeResponse('init', raw).result as Map<String, dynamic>;

    final replies = ReceivePort();
    final ready = Completer<SendPort>();
    late final FfiTransport t;
    replies.listen((msg) {
      if (msg is SendPort) return ready.complete(msg);
      final (int id, String res) = msg as (int, String);
      t._replies.remove(id)?.complete(res);
    });
    await Isolate.spawn(_workerLoop, replies.sendPort, debugName: 'kcore-calls');
    t = FfiTransport._(await ready.future);

    final events = ReceivePort();
    events.listen((msg) => t._router.add(jsonDecode(msg as String) as Map<String, dynamic>));
    await Isolate.spawn(_eventLoop, events.sendPort, debugName: 'kcore-events');
    return (t, init);
  }

  @override
  Stream<Dirty> get dirty => _router.dirty;
  @override
  Stream<Effect> get effects => _router.effects;

  @override
  Future<Object?> call(String method, Map<String, dynamic> params) async {
    final id = _nextId++;
    final reply = Completer<String>();
    _replies[id] = reply;
    _worker.send((id, jsonEncode({'method': method, 'params': params})));
    final res = decodeResponse(method, await reply.future);
    return res.pending == 0 ? res.result : _router.opResult(method, res.pending);
  }

  @override
  Object? callSync(String method, Map<String, dynamic> params) {
    final res = decodeResponse(method, KcoreLibrary.instance.call(jsonEncode({'method': method, 'params': params})));
    if (res.pending != 0) throw StateError('$method is a long call and has no sync form');
    return res.result;
  }
}

/// Worker isolate: makes the calls the UI isolate must not wait for.
void _workerLoop(SendPort out) {
  final lib = KcoreLibrary.instance;
  final inbox = ReceivePort();
  out.send(inbox.sendPort);
  inbox.listen((msg) {
    final (int id, String request) = msg as (int, String);
    out.send((id, lib.call(request)));
  });
}

/// Event isolate: waits for the engine's events and forwards them.
void _eventLoop(SendPort out) {
  final lib = KcoreLibrary.instance;
  while (true) {
    final e = lib.nextEvent(1000);
    if (e != null) out.send(e);
  }
}
