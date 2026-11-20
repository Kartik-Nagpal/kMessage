// Dart side of libkcore (see core/ffi/main.go). The ABI is four C functions
// that exchange JSON strings. Blocking calls run on short-lived background
// isolates; a dedicated isolate long-polls kcore_next_event and forwards
// events to the UI isolate.

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

typedef _InitC = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _CallC = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _NextC = Pointer<Utf8> Function(Int32);
typedef _NextDart = Pointer<Utf8> Function(int);
typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

class KcoreException implements Exception {
  KcoreException(this.method, this.message);
  final String method;
  final String message;
  @override
  String toString() => 'kcore.$method: $message';
}

/// Resolves the shared library: $KCORE_LIB, then next to the executable
/// (bundle/lib/libkcore.so on Linux, kcore.dll on Windows).
String _libPath() {
  final env = Platform.environment['KCORE_LIB'];
  if (env != null && env.isNotEmpty) return env;
  final exeDir = File(Platform.resolvedExecutable).parent.path;
  if (Platform.isWindows) return p.join(exeDir, 'kcore.dll');
  if (Platform.isLinux) return p.join(exeDir, 'lib', 'libkcore.so');
  return 'libkcore.so'; // Android: loaded from the APK's jniLibs by name
}

/// Per-isolate bindings (each isolate must look up symbols itself; the OS
/// returns the same already-loaded library).
class _Bindings {
  _Bindings._(DynamicLibrary lib)
      : init = lib.lookupFunction<_InitC, _InitC>('kcore_init'),
        call = lib.lookupFunction<_CallC, _CallC>('kcore_call'),
        next = lib.lookupFunction<_NextC, _NextDart>('kcore_next_event'),
        free = lib.lookupFunction<_FreeC, _FreeDart>('kcore_free');

  static _Bindings? _instance;
  static _Bindings get I => _instance ??= _Bindings._(DynamicLibrary.open(_libPath()));

  final _InitC init;
  final _CallC call;
  final _NextDart next;
  final _FreeDart free;

  String take(Pointer<Utf8> ptr) {
    try {
      return ptr.toDartString();
    } finally {
      free(ptr);
    }
  }
}

String _callSync(String request) {
  final b = _Bindings.I;
  final req = request.toNativeUtf8();
  try {
    return b.take(b.call(req));
  } finally {
    malloc.free(req);
  }
}

void _eventLoop(SendPort out) {
  final b = _Bindings.I;
  while (true) {
    final ptr = b.next(1000);
    if (ptr == nullptr) continue;
    out.send(b.take(ptr));
  }
}

class Kcore {
  Kcore._();
  static final Kcore instance = Kcore._();

  /// For test fakes that override [call]; never loads the native library.
  @visibleForTesting
  Kcore.forTesting();

  final _events = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get events => _events.stream;
  bool _started = false;

  /// Loads the library, initialises the Go core and starts the event pump.
  /// Returns the init result ({hasSession, dataDir}).
  Future<Map<String, dynamic>> init({String dataDir = '', String logLevel = 'info'}) async {
    final b = _Bindings.I;
    final d = dataDir.toNativeUtf8();
    final l = logLevel.toNativeUtf8();
    final String raw;
    try {
      raw = b.take(b.init(d, l));
    } finally {
      malloc.free(d);
      malloc.free(l);
    }
    final res = _unwrap('init', raw) as Map<String, dynamic>;
    if (!_started) {
      _started = true;
      final port = ReceivePort();
      port.listen((msg) => _events.add(jsonDecode(msg as String) as Map<String, dynamic>));
      await Isolate.spawn(_eventLoop, port.sendPort, debugName: 'kcore-events');
    }
    return res;
  }

  /// Calls a kcore method on a background isolate and returns its result.
  Future<dynamic> call(String method, [Map<String, dynamic> params = const {}]) async {
    final request = jsonEncode({'method': method, 'params': params});
    final raw = await Isolate.run(() => _callSync(request), debugName: 'kcore:$method');
    return _unwrap(method, raw);
  }

  dynamic _unwrap(String method, String raw) {
    final res = jsonDecode(raw) as Map<String, dynamic>;
    if (res['ok'] != true) throw KcoreException(method, res['error'] as String? ?? 'unknown error');
    return res['result'];
  }
}
