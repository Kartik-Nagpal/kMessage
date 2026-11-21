// Contact and group photos, fetched lazily from the phone and cached on disk.
//
// Keys: a participant id for people, `g:<conversationId>` for group pictures.
// Widgets ask for a key while building; unknown or stale keys (checked more
// than a day ago) are batched and fetched in the background. An empty
// thumbnail means "no photo" and removes any cached file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../core_bridge/kcore.dart';
import '../data/db.dart';

class AvatarCache extends ChangeNotifier {
  AvatarCache({
    required this.core,
    required this.db,
    required this.dir,
    required this.isConnected,
    required this.groupUrl,
    this.debounce = const Duration(milliseconds: 300),
    this.maxAge = const Duration(hours: 24),
    this.backoff = const Duration(minutes: 10),
  }) {
    final raw = db.getKv('avatar_checked');
    if (raw != null) {
      (jsonDecode(raw) as Map<String, dynamic>).forEach((k, v) => _checked[k] = v as int);
    }
  }

  final Kcore core;
  final LocalDb db;
  final String dir;
  final bool Function() isConnected;

  /// Resolves the picture URL for a `g:<conversationId>` key.
  final String? Function(String convId) groupUrl;
  final Duration debounce;
  final Duration maxAge;
  final Duration backoff;

  final Map<String, Uint8List?> _bytes = {};
  final Map<String, int> _checked = {}; // key -> last fetch (ms since epoch)
  final Set<String> _pending = {};
  DateTime? _backoffUntil;
  Timer? _timer;
  bool _inFlight = false;

  String _file(String key) => p.join(dir, '${key.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_')}.img');

  /// The cached photo for [key], or null (initials are shown). Schedules a
  /// fetch when the key is unknown or stale.
  Uint8List? photo(String key) {
    if (key.isEmpty) return null;
    if (!_bytes.containsKey(key)) {
      final f = File(_file(key));
      _bytes[key] = f.existsSync() ? f.readAsBytesSync() : null;
    }
    final last = _checked[key];
    if (last == null || DateTime.now().millisecondsSinceEpoch - last > maxAge.inMilliseconds) {
      _pending.add(key);
      _timer ??= Timer(debounce, _flush);
    }
    return _bytes[key];
  }

  Future<void> _flush() async {
    _timer = null;
    if (_inFlight || _pending.isEmpty) return;
    if (!isConnected()) return; // kept pending; resume() runs on reconnect
    final until = _backoffUntil;
    if (until != null && DateTime.now().isBefore(until)) {
      _timer = Timer(until.difference(DateTime.now()), _flush);
      return;
    }
    _inFlight = true;
    final keys = _pending.toList();
    _pending.clear();
    var changed = false;
    try {
      final people = keys.where((k) => !k.startsWith('g:')).toList();
      for (var i = 0; i < people.length; i += 50) {
        final batch = people.sublist(i, (i + 50).clamp(0, people.length));
        final res = await core.call('thumbnails', {'ids': batch}) as Map<String, dynamic>;
        for (final id in batch) {
          final b64 = res[id] as String?;
          changed |= _store(id, b64 == null || b64.isEmpty ? null : base64Decode(b64));
        }
      }
      for (final k in keys.where((k) => k.startsWith('g:'))) {
        final url = groupUrl(k.substring(2));
        Uint8List? bytes;
        if (url != null && url.isNotEmpty) {
          final b64 = await core.call('groupAvatar', {'url': url}) as String?;
          bytes = b64 == null || b64.isEmpty ? null : base64Decode(b64);
        }
        changed |= _store(k, bytes);
      }
      db.setKv('avatar_checked', jsonEncode(_checked));
    } on KcoreException catch (e) {
      // Usually the phone not responding; leave the rest for later.
      debugPrint('avatar fetch failed (${e.method}); backing off');
      _backoffUntil = DateTime.now().add(backoff);
      _pending.addAll(keys.where((k) => !_checked.containsKey(k) || _isStale(k)));
    } finally {
      _inFlight = false;
    }
    if (changed) notifyListeners();
    if (_pending.isNotEmpty) _timer ??= Timer(debounce, _flush);
  }

  /// Called when the connection comes back.
  void resume() {
    if (_pending.isNotEmpty) _timer ??= Timer(debounce, _flush);
  }

  bool _isStale(String k) => DateTime.now().millisecondsSinceEpoch - (_checked[k] ?? 0) > maxAge.inMilliseconds;

  /// Saves (or removes) a photo; returns whether what's shown changed.
  bool _store(String key, Uint8List? bytes) {
    _checked[key] = DateTime.now().millisecondsSinceEpoch;
    final f = File(_file(key));
    final before = _bytes[key];
    if (bytes == null) {
      if (f.existsSync()) f.deleteSync();
      _bytes[key] = null;
      return before != null;
    }
    Directory(dir).createSync(recursive: true);
    f.writeAsBytesSync(bytes, flush: true);
    _bytes[key] = bytes;
    return before == null || !listEquals(before, bytes);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
