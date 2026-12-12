// The one fake every Dart test uses in place of the Go engine.
//
// A test says what each call should answer with [on], then drives the app
// and checks [calls]. It speaks the same wire protocol as the real
// transport (JSON, error codes, events through the same router), so the
// generated Engine class and the stores are tested as they really run.
import 'dart:async';
import 'dart:convert';

import 'package:kmessage/core_bridge/engine.dart';

typedef FakeHandler = Object? Function(Map<String, dynamic> params);

class FakeCall {
  FakeCall(this.method, this.params);
  final String method;
  final Map<String, dynamic> params;
  @override
  String toString() => '$method$params';
}

class FakeTransport implements EngineTransport {
  final _router = EventRouter();
  final _handlers = <String, FakeHandler>{};

  /// Every call made, in order.
  final calls = <FakeCall>[];

  /// The engine built on this fake.
  late final engine = Engine(this);

  /// Sets what [method] answers: a generated value (anything with toJson),
  /// plain JSON, null, a Future of those (to answer later), or a thrown
  /// [EngineException].
  void on(String method, FakeHandler handler) => _handlers[method] = handler;

  /// Calls to [method], oldest first.
  List<Map<String, dynamic>> callsTo(String method) =>
      [for (final c in calls) if (c.method == method) c.params];

  /// The engine reports that these scopes changed.
  void markDirty(List<String> scopes, {int rev = 0}) =>
      _router.add({'dirty': Dirty(scopes: scopes, rev: rev).toJson()});

  /// The engine asks the app to do something.
  void effect(Effect e) => _router.add({'effect': e.toJson()});

  @override
  Stream<Dirty> get dirty => _router.dirty;
  @override
  Stream<Effect> get effects => _router.effects;

  Object? _run(String method, Map<String, dynamic> params) {
    // Through JSON and back, as across the real boundary: a value that
    // can't be encoded fails here, not in the app.
    final sent = jsonDecode(jsonEncode(params)) as Map<String, dynamic>;
    calls.add(FakeCall(method, sent));
    final h = _handlers[method];
    return h == null ? null : h(sent);
  }

  static Object? _wire(Object? v) => jsonDecode(jsonEncode(v, toEncodable: (o) => (o as dynamic).toJson()));

  @override
  Future<Object?> call(String method, Map<String, dynamic> params) async {
    final v = _run(method, params);
    return _wire(v is Future ? await v : v);
  }

  @override
  Object? callSync(String method, Map<String, dynamic> params) {
    final v = _run(method, params);
    if (v is Future) throw StateError('$method was called sync but the fake answers it later');
    return _wire(v);
  }
}
