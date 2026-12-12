// The four C functions of libkcore (see core/ffi/main.go), and where the
// library is found. Everything above this file speaks JSON strings.
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

typedef _InitC = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _CallC = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _NextC = Pointer<Utf8> Function(Int32);
typedef _NextDart = Pointer<Utf8> Function(int);
typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

/// Resolves the shared library: $KCORE_LIB, then next to the executable
/// (bundle/lib/libkcore.so on Linux, kcore.dll on Windows).
String kcoreLibraryPath() {
  final env = Platform.environment['KCORE_LIB'];
  if (env != null && env.isNotEmpty) return env;
  final exeDir = File(Platform.resolvedExecutable).parent.path;
  if (Platform.isWindows) return p.join(exeDir, 'kcore.dll');
  if (Platform.isLinux) return p.join(exeDir, 'lib', 'libkcore.so');
  return 'libkcore.so'; // Android: loaded from the APK's jniLibs by name
}

/// The library's functions. Each isolate looks the symbols up itself; the
/// operating system hands every isolate the same loaded library.
class KcoreLibrary {
  KcoreLibrary._(DynamicLibrary lib)
      : _init = lib.lookupFunction<_InitC, _InitC>('kcore_init'),
        _call = lib.lookupFunction<_CallC, _CallC>('kcore_call'),
        _next = lib.lookupFunction<_NextC, _NextDart>('kcore_next_event'),
        _free = lib.lookupFunction<_FreeC, _FreeDart>('kcore_free');

  static KcoreLibrary? _instance;
  static KcoreLibrary get instance => _instance ??= KcoreLibrary._(DynamicLibrary.open(kcoreLibraryPath()));

  final _InitC _init;
  final _CallC _call;
  final _NextDart _next;
  final _FreeDart _free;

  String _take(Pointer<Utf8> ptr) {
    try {
      return ptr.toDartString();
    } finally {
      _free(ptr);
    }
  }

  /// Starts the core's log and remembers the data folder. Returns JSON.
  String init(String dataDir, String logLevel) {
    final d = dataDir.toNativeUtf8();
    final l = logLevel.toNativeUtf8();
    try {
      return _take(_init(d, l));
    } finally {
      malloc.free(d);
      malloc.free(l);
    }
  }

  /// Makes one call. Returns the response JSON.
  String call(String request) {
    final req = request.toNativeUtf8();
    try {
      return _take(_call(req));
    } finally {
      malloc.free(req);
    }
  }

  /// Waits up to [timeoutMs] for the next event; null if none came.
  String? nextEvent(int timeoutMs) {
    final ptr = _next(timeoutMs);
    return ptr == nullptr ? null : _take(ptr);
  }
}
