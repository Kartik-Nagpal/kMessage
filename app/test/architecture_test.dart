// The three rules that keep the UI replaceable (docs/adding-a-ui.md),
// checked against every file's imports:
//
//  1. Stores are layout-free: lib/stores imports no ui/ and no widget library.
//  2. ui/shared holds behaviour, a variant folder holds look: shared code
//     imports no variant, and variants never import each other.
//  3. Services never touch a variant's widgets: lib/services imports no
//     ui/<variant>/.
//
// And one about the boundary: every call the engine offers is made from
// somewhere in the app.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

final _import = RegExp(r'''^\s*(?:import|export|part)\s+['"]([^'"]+)['"]''', multiLine: true);

/// Every Dart file under lib/[dir] with what it imports, resolved to paths
/// under lib/ (package imports stay as they are).
Map<String, List<String>> imports(String dir) {
  final out = <String, List<String>>{};
  final root = Directory(p.join('lib', dir));
  if (!root.existsSync()) return out;
  for (final f in root.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
    final from = p.relative(f.path, from: 'lib');
    out[from] = [
      for (final m in _import.allMatches(f.readAsStringSync()))
        m[1]!.startsWith('package:kmessage/')
            ? m[1]!.substring('package:kmessage/'.length)
            : m[1]!.contains(':')
                ? m[1]!
                : p.normalize(p.join(p.dirname(from), m[1]!)),
    ];
  }
  return out;
}

List<String> variants() => [
      for (final d in Directory('lib/ui').listSync().whereType<Directory>())
        if (p.basename(d.path) != 'shared') p.basename(d.path),
    ];

const _widgetLibraries = [
  'package:flutter/widgets.dart',
  'package:flutter/material.dart',
  'package:flutter/cupertino.dart',
  'package:flutter/rendering.dart',
  'package:cupertino_ui/',
  'package:material_ui/',
];

void main() {
  List<String> offences(String dir, bool Function(String import) forbidden) => [
        for (final e in imports(dir).entries)
          for (final i in e.value)
            if (forbidden(i)) '${e.key} imports $i',
      ];

  test('rule 1: stores import no ui/ and no widget library', () {
    expect(offences('stores', (i) => i.startsWith('ui/') || _widgetLibraries.any(i.startsWith)), isEmpty);
    expect(imports('stores'), isNotEmpty);
  });

  test('rule 2: ui/shared imports no variant, and variants never import each other', () {
    final all = variants();
    expect(all, contains('classic'));
    expect(offences('ui/shared', (i) => all.any((v) => i.startsWith('ui/$v/'))), isEmpty);
    for (final v in all) {
      expect(offences('ui/$v', (i) => all.any((o) => o != v && i.startsWith('ui/$o/'))), isEmpty, reason: v);
    }
  });

  test('rule 3: services import no variant\'s widgets', () {
    final all = variants();
    expect(offences('services', (i) => all.any((v) => i.startsWith('ui/$v/'))), isEmpty);
  });

  test('the engine\'s bridge and the bootstrap know no variant either', () {
    final all = variants();
    for (final dir in ['core_bridge', 'app']) {
      expect(offences(dir, (i) => all.any((v) => i.startsWith('ui/$v/'))), isEmpty, reason: dir);
    }
  });

  test('every variant has an entry point, and there is no entry point without one', () {
    final entries = [
      for (final f in Directory('lib').listSync().whereType<File>())
        if (RegExp(r'^main_(\w+)\.dart$').firstMatch(p.basename(f.path)) case final m?) m[1]!,
    ]..sort();
    expect(entries, variants()..sort());
    expect(File('lib/main.dart').existsSync(), isFalse, reason: 'a build names its variant: -t lib/main_<variant>.dart');
  });

  test('every call the engine offers is made from somewhere in the app', () {
    final api = File('lib/core_bridge/api.g.dart').readAsStringSync();
    // The generated Engine class: one method per call (and a Sync twin for
    // the calls that may run on the UI thread).
    final engine = api.substring(api.indexOf('class Engine {'));
    final calls = {
      for (final m in RegExp(r"transport\.call(?:Sync)?\('(\w+)'").allMatches(engine)) m[1]!,
    };
    expect(calls.length, greaterThan(40));
    final app = StringBuffer();
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (f.path.endsWith('.dart') && !f.path.endsWith('api.g.dart')) app.write(f.readAsStringSync());
    }
    final source = app.toString();
    final unused = [
      for (final c in calls)
        if (!RegExp('\\.$c(?:Sync)?\\(').hasMatch(source)) c,
    ]..sort();
    expect(unused, isEmpty, reason: 'calls nothing in the app makes');
  });
}
