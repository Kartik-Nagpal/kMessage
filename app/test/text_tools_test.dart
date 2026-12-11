import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/ui/shared/text_tools.dart';

List<String> links(String s) => [for (final l in findLinks(s)) l.text];
List<String> uris(String s) => [for (final l in findLinks(s)) l.uri.toString()];

void main() {
  group('findLinks', () {
    test('scheme, www and bare domains', () {
      expect(links('go to https://example.com/a?b=1#c now'), ['https://example.com/a?b=1#c']);
      expect(uris('www.google.com'), ['https://www.google.com']);
      expect(uris('try bit.ly/abc or foo.co.uk'), ['https://bit.ly/abc', 'https://foo.co.uk']);
      expect(links('HTTP://Example.COM'), ['HTTP://Example.COM']);
    });

    test('trailing punctuation is not part of the link', () {
      expect(links('see example.com.'), ['example.com']);
      expect(links('(at https://x.com/y)'), ['https://x.com/y']);
      expect(links('https://en.wikipedia.org/wiki/Foo_(bar)!'), ['https://en.wikipedia.org/wiki/Foo_(bar)']);
      expect(links('"https://a.io/b",'), ['https://a.io/b']);
    });

    test('emails become mailto', () {
      final l = findLinks('mail john.smith@gmail.com today').single;
      expect(l.text, 'john.smith@gmail.com');
      expect(l.uri.toString(), 'mailto:john.smith@gmail.com');
      expect(l.copyText, 'john.smith@gmail.com');
    });

    test('ordinary text is left alone', () {
      expect(links('e.g. this, i.e. that, file.txt, node.js, 3.14, a.m.'), isEmpty);
      expect(links('wait...ok'), isEmpty);
      expect(links('https://'), isEmpty);
      expect(links('sounds good.no worries, yeah.so anyway, tell.me, ok.it works'), isEmpty);
    });

    test('word-like endings count with a path', () {
      expect(uris('youtu.be/dQw4 and t.me/foo'), ['https://youtu.be/dQw4', 'https://t.me/foo']);
    });
  });

  group('SentenceCapitalizer', () {
    // Types [chars] one at a time at the end, as a keyboard would.
    String type(SentenceCapitalizer c, String start, String chars) {
      var v = TextEditingValue(text: start, selection: TextSelection.collapsed(offset: start.length));
      for (final ch in chars.split('')) {
        final t = v.text + ch;
        v = c.formatEditUpdate(v, TextEditingValue(text: t, selection: TextSelection.collapsed(offset: t.length)));
      }
      return v.text;
    }

    test('capitalizes sentence starts only', () {
      final c = SentenceCapitalizer();
      expect(type(c, '', 'hi there. how are you? good!\nyes'), 'Hi there. How are you? Good!\nYes');
      expect(type(SentenceCapitalizer(), '', 'wait... ok'), 'Wait... ok');
      expect(type(SentenceCapitalizer(), '', 'see x.com now'), 'See x.com now');
      expect(type(SentenceCapitalizer(), '', '3 apples'), '3 apples');
    });

    test('fast typing: an update from before the capital reached the text field keeps both letters', () {
      TextEditingValue at(String t) => TextEditingValue(text: t, selection: TextSelection.collapsed(offset: t.length));
      final c = SentenceCapitalizer();
      var v = c.formatEditUpdate(at(''), at('d'));
      expect(v.text, 'D');
      // The next keys arrive while the platform still shows "d".
      v = c.formatEditUpdate(v, at('de'));
      expect(v.text, 'De');
      v = c.formatEditUpdate(v, at('des'));
      expect(v.text, 'Des');
      // Caught up: typing goes on as usual, and later sentences capitalize.
      expect(type(c, v.text, 'k. ok'), 'Desk. Ok');
      // The same at a later sentence start.
      v = c.formatEditUpdate(at('Hi. '), at('Hi. y'));
      expect(v.text, 'Hi. Y');
      expect(c.formatEditUpdate(v, at('Hi. yo')).text, 'Hi. Yo');
    });

    test('backspacing the capital and retyping keeps it lowercase', () {
      final c = SentenceCapitalizer();
      var v = const TextEditingValue(text: '');
      v = c.formatEditUpdate(v, const TextEditingValue(text: 'i', selection: TextSelection.collapsed(offset: 1)));
      expect(v.text, 'I');
      v = c.formatEditUpdate(v, const TextEditingValue(text: '', selection: TextSelection.collapsed(offset: 0)));
      v = c.formatEditUpdate(v, const TextEditingValue(text: 'i', selection: TextSelection.collapsed(offset: 1)));
      expect(v.text, 'i');
      // Later sentence starts still capitalize.
      expect(type(c, v.text, 'phone. ok'), 'iphone. Ok');
    });

    test('a link typed at the start stays lowercase', () {
      expect(type(SentenceCapitalizer(), '', 'https://x.com'), 'https://x.com');
      expect(type(SentenceCapitalizer(), '', 'www.x.com'), 'www.x.com');
      expect(type(SentenceCapitalizer(), '', 'hi: there'), 'Hi: there');
    });

    test('reset forgets a declined capital', () {
      final c = SentenceCapitalizer();
      var v = c.formatEditUpdate(
          const TextEditingValue(text: ''), const TextEditingValue(text: 'i', selection: TextSelection.collapsed(offset: 1)));
      v = c.formatEditUpdate(v, const TextEditingValue(text: '', selection: TextSelection.collapsed(offset: 0)));
      c.reset(); // message sent / box cleared in code
      expect(type(c, '', 'i'), 'I');
    });

    test('pastes and edits mid-word are untouched', () {
      final c = SentenceCapitalizer();
      final v = c.formatEditUpdate(const TextEditingValue(text: ''),
          const TextEditingValue(text: 'pasted text', selection: TextSelection.collapsed(offset: 11)));
      expect(v.text, 'pasted text');
      final mid = c.formatEditUpdate(const TextEditingValue(text: 'ello', selection: TextSelection.collapsed(offset: 0)),
          const TextEditingValue(text: 'hello', selection: TextSelection.collapsed(offset: 1)));
      expect(mid.text, 'hello');
    });
  });

  testWidgets('LinkText opens the tapped link', (tester) async {
    final opened = <Uri>[];
    await tester.pumpWidget(CupertinoApp(
      home: Center(
        child: LinkText('visit example.com', style: const TextStyle(fontSize: 14), onOpen: (l) async => opened.add(l.uri)),
      ),
    ));
    final rich = tester.widget<RichText>(find.byType(RichText));
    final spans = <TextSpan>[];
    rich.text.visitChildren((s) {
      if (s is TextSpan && s.recognizer != null) spans.add(s);
      return true;
    });
    expect(spans.single.text, 'example.com');
    (spans.single.recognizer! as TapGestureRecognizer).onTap!();
    expect(opened.single.toString(), 'https://example.com');
  });

  testWidgets('a real tap on a link inside a bubble opens it once; long-press still reaches the bubble', (tester) async {
    final opened = <Uri>[];
    var doubleTaps = 0, longPresses = 0;
    await tester.pumpWidget(CupertinoApp(
      home: Center(
        child: GestureDetector(
          onDoubleTap: () => doubleTaps++,
          onLongPressStart: (_) => longPresses++,
          onHorizontalDragUpdate: (_) {},
          child: LinkText('example.com', style: const TextStyle(fontSize: 14), onOpen: (l) async => opened.add(l.uri)),
        ),
      ),
    ));
    await tester.tap(find.byType(LinkText));
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    expect(opened, hasLength(1));
    expect(doubleTaps, 0);

    await tester.longPress(find.byType(LinkText));
    await tester.pumpAndSettle();
    expect(longPresses, 1);
    expect(opened, hasLength(1));

    await tester.tap(find.byType(LinkText));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.byType(LinkText));
    await tester.pumpAndSettle();
    expect(doubleTaps, 1);
    expect(opened, hasLength(1));
  });
}
