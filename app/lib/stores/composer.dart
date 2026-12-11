// What is waiting to be sent in each chat: text, attachments, the message
// being replied to. The engine keeps all of it (so it survives a restart and
// a crash); this is the view of it a message box works with.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core_bridge/engine.dart';

class ComposerStore extends ChangeNotifier {
  ComposerStore(this.engine, this.convId, {required this.onError}) {
    refresh();
  }

  final Engine engine;
  final String convId;
  final void Function(Object) onError;

  Draft _draft = Draft();
  String get text => _draft.text;
  List<String> get attachments => _draft.attachments;
  String get replyToId => _draft.replyToId;
  bool get isEmpty => _draft.text.trim().isEmpty && _draft.attachments.isEmpty;

  /// Text put into this chat from elsewhere (Edit on a scheduled message, a
  /// share, a forward) that the message box should pick up. Taking it
  /// clears it.
  String? takePrefill() {
    final p = _prefill;
    _prefill = null;
    return p;
  }

  String? _prefill;

  /// Reads the draft again (the engine said it changed).
  void refresh({bool prefill = false}) {
    try {
      final was = _draft.text;
      _draft = engine.draftSync(convId: convId);
      if (prefill && _draft.text != was) _prefill = _draft.text;
      notifyListeners();
    } on EngineException catch (e) {
      debugPrint('draft $convId: $e');
    }
  }

  Timer? _save;
  String? _unsaved;

  /// The message box reports its text. It is saved a moment after typing
  /// stops (and at once when the box goes away: see [flush]).
  void setText(String text) {
    if (text == (_unsaved ?? _draft.text)) return;
    _unsaved = text;
    _save?.cancel();
    _save = Timer(const Duration(milliseconds: 400), flush);
  }

  /// Saves text that is waiting to be saved.
  Future<void> flush() async {
    _save?.cancel();
    _save = null;
    final text = _unsaved;
    if (text == null) return;
    _unsaved = null;
    _draft = Draft(convId: convId, text: text, attachments: _draft.attachments, replyToId: _draft.replyToId);
    await _try(engine.setDraft(convId: convId, text: text, replyToId: _draft.replyToId));
  }

  Future<void> setReplyTo(String messageId) async {
    await flush();
    _draft = Draft(convId: convId, text: _draft.text, attachments: _draft.attachments, replyToId: messageId);
    notifyListeners();
    await _try(engine.setDraft(convId: convId, text: _draft.text, replyToId: messageId));
  }

  Future<void> addFiles(Iterable<String> paths) async {
    final list = paths.toList();
    if (list.isEmpty) return;
    await _update(() => engine.addDraftFiles(convId: convId, paths: list));
  }

  /// Attaches content that isn't a file yet (pasted, dropped, shared).
  /// Returns whether it was attached.
  Future<bool> addBytes(List<int> bytes, {String name = '', String mime = ''}) =>
      _update(() => engine.addDraftBytes(convId: convId, name: name, mime: mime, base64: base64Encode(bytes)));

  /// Attaches a picture or video dragged from a web page (the drop carries
  /// only its address).
  Future<void> addUrl(Uri url, {HttpClient? client}) async {
    final http = client ?? HttpClient();
    try {
      final res = await (await http.getUrl(url)).close().timeout(const Duration(seconds: 20));
      final type = res.headers.contentType?.mimeType ?? '';
      if (res.statusCode != 200 || !(type.startsWith('image/') || type.startsWith('video/'))) {
        await res.drain<void>();
        onError('That link isn’t a picture or video, so it wasn’t attached.');
        return;
      }
      final bytes = <int>[];
      await for (final chunk in res.timeout(const Duration(seconds: 30))) {
        bytes.addAll(chunk);
        if (bytes.length > 100 * 1024 * 1024) break;
      }
      final last = url.pathSegments.isEmpty ? '' : url.pathSegments.last;
      await addBytes(bytes, name: last.contains('.') ? last : '', mime: type);
    } on Exception catch (e) {
      onError('Couldn’t fetch the dropped picture ($e).');
    } finally {
      if (client == null) http.close();
    }
  }

  Future<void> removeFile(String path) => _update(() => engine.removeDraftFiles(convId: convId, paths: [path]));

  /// A place to record a voice message for this chat.
  Future<String?> newVoicePath() async {
    try {
      return (await engine.newVoicePath(convId: convId)).path;
    } on EngineException catch (e) {
      onError(e);
      return null;
    }
  }

  /// A recording that was cancelled or came out empty.
  Future<void> discardVoice(String path) => _update(() => engine.removeDraftFiles(convId: convId, paths: [path]));

  /// Sends (or, with [at], schedules) what is in the composer: the
  /// attachments in order, then the text.
  Future<void> send({String? text, DateTime? at}) async {
    if (text != null) _unsaved = text;
    await flush();
    _draft = Draft(convId: convId);
    notifyListeners();
    await _try(engine.sendDraft(convId: convId, sendAt: at));
  }

  // (The call is made here, after the text is saved, not by the caller:
  // a call that fails while nobody is waiting on it would go unreported.)
  Future<bool> _update(Future<Draft> Function() call) async {
    try {
      await flush();
      _draft = await call();
      notifyListeners();
      return true;
    } on EngineException catch (e) {
      onError(e);
      return false;
    }
  }

  Future<void> _try(Future<void> call) async {
    try {
      await call;
    } on EngineException catch (e) {
      onError(e);
    }
  }

  @override
  void dispose() {
    _save?.cancel();
    super.dispose();
  }
}

/// The composers that have been used, by chat.
class ComposerStores {
  ComposerStores(this.engine, {required this.onError});

  final Engine engine;
  final void Function(Object) onError;
  final _open = <String, ComposerStore>{};

  ComposerStore of(String convId) => _open.putIfAbsent(convId, () => ComposerStore(engine, convId, onError: onError));

  /// The engine said a chat's draft changed (it was sent, edited from a
  /// scheduled message, or forwarded into).
  void changed(String convId) => _open[convId]?.refresh(prefill: true);
}
