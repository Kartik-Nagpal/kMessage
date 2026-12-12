// What every UI variant must do, whatever it looks like. A variant runs
// this suite against its own root widget (see test/variant_classic_test.dart
// and docs/adding-a-ui.md):
//
//   void main() => variantContract('classic', ClassicApp.new);
//
// The checks only look for things any layout has to show (a chat's name, a
// message's text, somewhere to type) and for what reaches the engine, never
// for a particular widget, so they hold for a layout nobody has drawn yet.
// test/architecture_test.dart checks the other half: that every call the
// engine offers is made from somewhere in the app.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/app/bootstrap.dart';

import 'harness.dart';

/// A wide window and a phone.
const contractSizes = {'desktop': Size(1200, 800), 'phone': Size(390, 800)};

World _world() => World(chats: [
      chat('a', name: 'Alex Example', minutesAgo: 1, preview: 'See you at 7'),
      chat('b', name: 'Book Club', minutesAgo: 9, group: true, unread: true),
      chat('z', name: 'Old Friend', minutesAgo: 60, archived: true),
    ], messages: {
      'a': [
        msg('m1', 'a', minutesAgo: 5, text: 'Are we still on?'),
        msg('m2', 'a', minutesAgo: 1, text: 'See you at 7', fromMe: true),
      ],
    });

/// Text drawn on screen as text, not what a text field holds.
Finder _shown(String text) => find.byWidgetPredicate(
    (w) => (w is Text && (w.data == text || w.textSpan?.toPlainText() == text)) || (w is RichText && w.text.toPlainText() == text));

void variantContract(String name, Widget Function(Startup) root) {
  Future<World> mount(WidgetTester t, Size size, {World? world, void Function(Startup)? before}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final w = world ?? _world();
    final startup = Startup(variant: name);
    before?.call(startup);
    if (before == null) {
      w.app.start();
      addTearDown(w.app.dispose);
      startup.app = w.app;
    }
    await t.pumpWidget(root(startup));
    await soon(t);
    await t.pump(const Duration(milliseconds: 500));
    return w;
  }

  group('variant "$name"', () {
    testWidgets('shows that it is starting, and why it could not', (t) async {
      late Startup s;
      await mount(t, contractSizes['desktop']!, before: (startup) => s = startup);
      expect(t.takeException(), isNull);
      s.update(() => s.error = 'The data folder is in use.');
      await t.pump();
      expect(find.textContaining('The data folder is in use.'), findsOneWidget);
    });

    for (final size in contractSizes.entries) {
      group(size.key, () {
        testWidgets('not signed in: offers to sign in with Google', (t) async {
          await mount(t, size.value, world: World(hasSession: false));
          expect(find.textContaining('Sign in with Google'), findsWidgets);
        });

        testWidgets('signed out by Google: says so and offers to sign in', (t) async {
          final w = _world()
            ..signedOut = true
            ..conn = ConnState.signedOut;
          await mount(t, size.value, world: w);
          expect(find.textContaining('Signed out'), findsWidgets);
          expect(find.textContaining('Sign in'), findsWidgets);
        });

        testWidgets('lists the inbox, and not what is archived', (t) async {
          await mount(t, size.value);
          expect(find.text('Alex Example'), findsWidgets);
          expect(find.text('Book Club'), findsWidgets);
          expect(find.text('Old Friend'), findsNothing);
        });

        testWidgets('a new chat appears without being asked for', (t) async {
          final w = await mount(t, size.value);
          w.chats.add(chat('n', name: 'New Person'));
          w.f.markDirty(['chats']);
          await soon(t);
          await t.pump(const Duration(milliseconds: 500));
          expect(find.text('New Person'), findsWidgets);
        });

        testWidgets('an open chat shows its messages and somewhere to type', (t) async {
          final w = await mount(t, size.value);
          w.app.select('a');
          await t.pumpAndSettle(const Duration(milliseconds: 100));
          expect(find.text('Are we still on?'), findsOneWidget);
          expect(find.byType(EditableText), findsWidgets);
          expect(w.app.nav.selectedId, 'a');
        });

        testWidgets('what is typed and sent reaches the engine, and shows as a message', (t) async {
          final w = await mount(t, size.value);
          w.app.select('a');
          await t.pumpAndSettle(const Duration(milliseconds: 100));
          // Typed into the variant's own message box (whichever text field
          // that is: the one whose text the engine is given as the draft);
          // sent through the store, since what the send control looks like
          // is the variant's business.
          final fields = find.byType(EditableText);
          for (var i = t.widgetList(fields).length - 1; i >= 0 && w.f.callsTo('setDraft').isEmpty; i--) {
            await t.enterText(fields.at(i), 'on my way');
            await t.pump(const Duration(seconds: 1));
          }
          expect(w.f.callsTo('setDraft').last['text'], 'on my way', reason: 'typing in the message box saves a draft');
          await w.app.composers.of('a').send();
          await t.pumpAndSettle(const Duration(milliseconds: 100));
          expect(w.sent.map((m) => m.text), ['on my way']);
          expect(_shown('on my way'), findsWidgets, reason: 'the message being sent is on screen (not only in the box it was typed in)');
        });

        testWidgets('a message that arrives shows in the open chat', (t) async {
          final w = await mount(t, size.value);
          w.app.select('a');
          await t.pumpAndSettle(const Duration(milliseconds: 100));
          w.receive(msg('m3', 'a', text: 'Running late'));
          await t.pumpAndSettle(const Duration(milliseconds: 100));
          expect(find.text('Running late'), findsWidgets);
        });
      });
    }
  });
}
