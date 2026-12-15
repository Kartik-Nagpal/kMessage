// The people a new message can go to, as the "To:" field narrows them down.
import 'package:flutter/foundation.dart';

import '../core_bridge/engine.dart';

class ContactsStore extends ChangeNotifier {
  ContactsStore(this.engine);

  final Engine engine;
  String query = '';
  List<Contact> matches = const [];
  int _generation = 0;

  /// Sets what was typed; [matches] follows (the frequent contacts for
  /// nothing typed).
  Future<void> setQuery(String q) async {
    query = q;
    final mine = ++_generation;
    try {
      final res = await engine.contacts(query: q, limit: 30);
      if (mine != _generation) return;
      matches = res.contacts;
      notifyListeners();
    } on EngineException catch (e) {
      debugPrint('contacts: $e');
    }
  }

  /// The engine read the phone's contacts again.
  void changed() => setQuery(query);
}
