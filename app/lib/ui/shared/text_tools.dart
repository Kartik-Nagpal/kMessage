// Message text helpers: finding links in message text (and opening them), and
// capitalizing the first letter of each sentence in the composers.

import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

// ---------------------------------------------------------------------------
// Links

/// A link found in message text: [start]..[end] in the text, and where it goes.
class FoundLink {
  const FoundLink(this.start, this.end, this.text, this.uri);
  final int start, end;
  final String text;
  final Uri uri;

  bool get isEmail => uri.scheme == 'mailto';

  /// What "Copy" puts on the clipboard: the address for an email, the link
  /// as written otherwise (with a scheme added to bare domains).
  String get copyText => isEmail ? uri.path : uri.toString();
}

// Domain endings recognized without "http://" or "www." in front ("google.com",
// "bit.ly/x"). Kept to common ones so "e.g." or "file.txt" don't turn into links.
const _tlds =
    'com|org|net|edu|gov|mil|int|io|co|ai|app|dev|ly|gg|tv|fm|xyz|info|biz|'
    'uk|ca|au|de|fr|jp|cn|ru|br|es|nl|se|ch|eu|dk|fi|pl|nz|ie|mx|kr|'
    'blog|store|site|online|tech|club|design';

// Endings that are also English words: with no space after a period
// ("yeah.so anyway", "tell.me") they'd look like domains, so they only count
// with a path after them ("youtu.be/x", "t.me/x", "amzn.to/x").
const _wordTlds = 'so|to|in|it|no|at|be|me|us|sh|is|live|art|page|link|news|shop';

// 1. With a scheme or "www.": take everything up to whitespace.
const _schemeUrl = r'((?:https?://|www\.)[^\s<>"]+)';
// 2. Email addresses.
const _email = r'([A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})';
// 3. Bare domains with a known ending, plus an optional port and path.
const _label = r'(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+';
const _bareDomain =
    r'((?<![\w@.-])'
    '$_label'
    r'(?:(?:'
    '$_tlds'
    r')(?![\w-])(?::\d{1,5})?(?:[/?#][^\s<>"]*)?|(?:'
    '$_wordTlds'
    r')(?::\d{1,5})?[/?#][^\s<>"]*))';

final _linkRe = RegExp('$_schemeUrl|$_email|$_bareDomain', caseSensitive: false);

/// Finds web links and email addresses in [text].
List<FoundLink> findLinks(String text) {
  final out = <FoundLink>[];
  for (final m in _linkRe.allMatches(text)) {
    var raw = m[0]!;
    if (m[2] == null) raw = _trimTrailing(raw);
    if (raw.isEmpty) continue;
    final Uri? uri;
    if (m[2] != null) {
      uri = Uri(scheme: 'mailto', path: raw);
    } else {
      final lower = raw.toLowerCase();
      final withScheme = lower.startsWith('http://') || lower.startsWith('https://') ? raw : 'https://$raw';
      uri = Uri.tryParse(withScheme);
    }
    if (uri == null || uri.host.isEmpty && !uri.isScheme('mailto')) continue;
    // A bare "https://" with nothing after it.
    if (uri.isScheme('http') || uri.isScheme('https')) {
      if (!uri.host.contains('.') && uri.host != 'localhost') continue;
    }
    out.add(FoundLink(m.start, m.start + raw.length, raw, uri));
  }
  return out;
}

/// Drops sentence punctuation stuck to the end of a link ("see x.com/a." or
/// "(at x.com)"), keeping closing brackets that belong to the link itself
/// (Wikipedia's "Foo_(bar)").
String _trimTrailing(String s) {
  const pairs = {')': '(', ']': '[', '}': '{'};
  while (s.isNotEmpty) {
    final c = s[s.length - 1];
    if ('.,;:!?\'"*'.contains(c)) {
      s = s.substring(0, s.length - 1);
    } else if (pairs.containsKey(c)) {
      final open = pairs[c]!;
      final opens = open.allMatches(s).length, closes = c.allMatches(s).length;
      if (closes <= opens) break;
      s = s.substring(0, s.length - 1);
    } else {
      break;
    }
  }
  return s;
}

/// Opens [link] in the default browser / mail app.
Future<void> openLink(FoundLink link) async {
  try {
    await launchUrl(link.uri, mode: LaunchMode.externalApplication);
  } catch (e) {
    debugPrint('openLink: could not open ${link.uri.scheme} link');
  }
}

/// Message text with its links underlined and clickable. Long-press and
/// right-click still go to the bubble's menu (which offers Copy Link).
class LinkText extends StatefulWidget {
  const LinkText(this.text, {super.key, required this.style, this.onOpen = openLink});
  final String text;
  final TextStyle style;
  final Future<void> Function(FoundLink) onOpen;

  @override
  State<LinkText> createState() => _LinkTextState();
}

class _LinkTextState extends State<LinkText> {
  List<FoundLink> _links = const [];
  List<TapGestureRecognizer> _taps = const [];

  @override
  void initState() {
    super.initState();
    _parse();
  }

  @override
  void didUpdateWidget(LinkText old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text || old.onOpen != widget.onOpen) _parse();
  }

  void _parse() {
    for (final t in _taps) {
      t.dispose();
    }
    _links = findLinks(widget.text);
    _taps = [for (final l in _links) TapGestureRecognizer()..onTap = () => widget.onOpen(l)];
  }

  @override
  void dispose() {
    for (final t in _taps) {
      t.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_links.isEmpty) return Text(widget.text, style: widget.style);
    final linkStyle = widget.style.copyWith(decoration: TextDecoration.underline, decorationColor: widget.style.color);
    final spans = <InlineSpan>[];
    var at = 0;
    for (var i = 0; i < _links.length; i++) {
      final l = _links[i];
      if (l.start > at) spans.add(TextSpan(text: widget.text.substring(at, l.start)));
      spans.add(TextSpan(text: l.text, style: linkStyle, recognizer: _taps[i]));
      at = l.end;
    }
    if (at < widget.text.length) spans.add(TextSpan(text: widget.text.substring(at)));
    return Text.rich(TextSpan(style: widget.style, children: spans));
  }
}

// ---------------------------------------------------------------------------
// Sentence capitalization

/// Keyboard setting for the message boxes. On Android the on-screen keyboard
/// starts each sentence with Shift on (and the user can turn it off); on
/// desktop, where hardware keyboards ignore this, [SentenceCapitalizer] does it.
TextCapitalization composerCapitalization(bool enabled) =>
    enabled ? TextCapitalization.sentences : TextCapitalization.none;

/// Formatters for a message box: on desktop, a [SentenceCapitalizer].
List<TextInputFormatter> composerFormatters(bool enabled, SentenceCapitalizer capitalizer) =>
    enabled && !Platform.isAndroid ? [capitalizer] : const [];

/// Capitalizes a lowercase letter typed at the start of a sentence: at the
/// start of the message or a line, or after ". ", "! " or "? ".
///
/// It only touches a single typed letter, so pasted text stays as it was. To
/// keep a lowercase letter, delete the capital and type it again: the same
/// spot isn't capitalized twice in a row (like tapping Shift off on a phone).
class SentenceCapitalizer extends TextInputFormatter {
  int? _capitalizedAt; // offset of the letter we just capitalized
  int? _declinedAt; // the user deleted that capital: leave this spot alone
  int? _wordAt; // start of the word we capitalized, until a space is typed

  /// Forgets per-message state; call when the box is cleared in code.
  void reset() => _capitalizedAt = _declinedAt = _wordAt = null;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final old = oldValue.text, now = newValue.text;

    // A fast typist's next key can reach the platform's text field before
    // our capital does: its update then still has the lowercase letter
    // ("de" where we hold "D"). Taken as is, the capital is lost, and when
    // the platform catches up, so is the new letter. Put the capital back
    // into that update instead.
    final cap = _capitalizedAt;
    if (cap != null &&
        now.length > old.length &&
        cap < old.length &&
        now[cap] != old[cap] &&
        now[cap].toUpperCase() == old[cap] &&
        now.substring(0, cap) == old.substring(0, cap) &&
        now.substring(cap + 1).startsWith(old.substring(cap + 1))) {
      return newValue.copyWith(text: now.substring(0, cap) + old[cap] + now.substring(cap + 1));
    }

    // Backspace right after we capitalized: remember they didn't want it.
    if (_capitalizedAt != null && now.length == old.length - 1) {
      final at = _capitalizedAt!;
      _capitalizedAt = null;
      if (at < old.length && now == old.substring(0, at) + old.substring(at + 1)) _declinedAt = at;
      return newValue;
    }
    _capitalizedAt = null;

    if (now.isEmpty) _declinedAt = null;
    // Leave input-method composition (accents, CJK) alone.
    if (newValue.composing.isValid && !newValue.composing.isCollapsed) return newValue;
    final sel = newValue.selection;
    if (now.length != old.length + 1 || !sel.isValid || !sel.isCollapsed) return newValue;
    final i = sel.baseOffset - 1;
    if (i < 0 || now.substring(0, i) + now.substring(i + 1) != old) return newValue;

    final declined = _declinedAt == i;
    _declinedAt = null;
    if (declined) return newValue;

    final ch = now[i];
    if (ch.trim().isEmpty) _wordAt = null;
    // "Http://" or "Www." at a sentence start: it was a link, not a word.
    final w = _wordAt;
    if (w != null && (ch == ':' || ch == '.') && i > w) {
      final word = now.substring(w, i + 1).toLowerCase();
      if (word == 'http:' || word == 'https:' || word == 'www.') {
        _wordAt = null;
        return newValue.copyWith(text: now.substring(0, w) + now[w].toLowerCase() + now.substring(w + 1));
      }
    }

    final upper = ch.toUpperCase();
    if (upper == ch || upper.length != 1 || ch.toLowerCase() != ch) return newValue; // not a lowercase letter
    if (i + 1 < now.length && _isWordChar(now[i + 1])) return newValue; // typing inside a word
    if (!startsSentence(now, i)) return newValue;

    _capitalizedAt = _wordAt = i;
    return newValue.copyWith(text: now.substring(0, i) + upper + now.substring(i + 1));
  }

  static bool _isWordChar(String c) => RegExp(r'[\p{L}\p{N}_]', unicode: true).hasMatch(c);

  /// Whether a letter typed at [i] in [text] begins a sentence.
  static bool startsSentence(String text, int i) {
    final before = text.substring(0, i);
    if (before.trim().isEmpty) return true;
    final trimmed = before.trimRight();
    if (trimmed.length == before.length) return false; // no space before it
    if (before.substring(trimmed.length).contains('\n')) return true;
    final last = trimmed[trimmed.length - 1];
    if (!'.!?'.contains(last)) return false;
    // "wait... and" reads as one sentence.
    return !trimmed.endsWith('..');
  }
}
