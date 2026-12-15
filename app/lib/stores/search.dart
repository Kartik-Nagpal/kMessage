// Search: chats by name, person or number and messages by text, in all
// chats or inside one.
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core_bridge/engine.dart';

class SearchStore extends ChangeNotifier {
  SearchStore(this.engine, {this.convId = '', this.debounce = const Duration(milliseconds: 120)});

  final Engine engine;

  /// Set: search only this chat.
  final String convId;
  final Duration debounce;

  String query = '';
  SearchResults results = SearchResults();
  bool searching = false;
  Timer? _timer;
  int _generation = 0;

  bool get active => query.trim().isNotEmpty;

  void setQuery(String q) {
    if (q == query) return;
    query = q;
    _timer?.cancel();
    if (q.trim().isEmpty) {
      _generation++;
      results = SearchResults();
      searching = false;
      notifyListeners();
      return;
    }
    searching = true;
    notifyListeners();
    _timer = Timer(debounce, run);
  }

  /// Runs the search now (also when the engine stored new messages).
  Future<void> run() async {
    _timer?.cancel();
    final q = query.trim();
    if (q.isEmpty) return;
    final mine = ++_generation;
    try {
      final res = await engine.search(query: q, convId: convId);
      if (mine != _generation) return; // the query changed meanwhile
      results = res;
    } on EngineException catch (e) {
      debugPrint('search: $e');
    }
    searching = false;
    notifyListeners();
  }

  void clear() => setQuery('');

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
