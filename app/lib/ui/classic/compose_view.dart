import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import 'scope.dart';
import '../shared/text_tools.dart';
import 'theme.dart';

/// The New Message pane: a "To:" field with recipient tokens and
/// contact suggestions, an optional group name, and a message box. Sending
/// creates (or reopens) the conversation on the phone.
class ComposeView extends StatefulWidget {
  const ComposeView({super.key});

  @override
  State<ComposeView> createState() => _ComposeViewState();
}

class _ComposeViewState extends State<ComposeView> {
  final _to = TextEditingController();
  final _toFocus = FocusNode();
  final _group = TextEditingController();
  final _msg = TextEditingController();
  final _capitalizer = SentenceCapitalizer();
  final List<Contact> _recipients = [];
  bool _sending = false;

  late final ContactsStore _contacts;
  void _onContacts() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _contacts = Scope.read(context).contacts..addListener(_onContacts);
    _contacts.setQuery('');
    _to.addListener(() {
      _contacts.setQuery(_to.text);
      setState(() {});
    });
    _msg.addListener(() => setState(() {}));
    WidgetsBinding.instance.addPostFrameCallback((_) => _toFocus.requestFocus());
  }

  @override
  void dispose() {
    _contacts.removeListener(_onContacts);
    _to.dispose();
    _toFocus.dispose();
    _group.dispose();
    _msg.dispose();
    super.dispose();
  }

  static bool _looksLikeNumber(String s) =>
      RegExp(r'^\+?[0-9 ()\-.]{3,}$').hasMatch(s.trim()) && s.replaceAll(RegExp(r'[^0-9]'), '').length >= 3;

  void _add(Contact c) {
    if (!_recipients.any((r) => r.key == c.key)) _recipients.add(c);
    _to.clear();
    _toFocus.requestFocus();
    setState(() {});
  }

  /// Enter in the To field: take the first suggestion, or the typed number.
  void _commitTyped(List<Contact> suggestions) {
    final t = _to.text.trim();
    if (t.isEmpty) return;
    if (suggestions.isNotEmpty) {
      _add(suggestions.first);
    } else if (_looksLikeNumber(t)) {
      _add(Contact(name: t, number: t));
    }
  }

  bool get _canSend => _recipients.isNotEmpty && _msg.text.trim().isNotEmpty && !_sending;

  Future<void> _send() async {
    if (!_canSend) return;
    setState(() => _sending = true);
    final s = Scope.read(context);
    final c = await s.startConversation(
      [for (final r in _recipients) r.number],
      groupName: _recipients.length > 1 ? _group.text.trim() : '',
      text: _msg.text,
    );
    if (mounted && c == null) setState(() => _sending = false);
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    final query = _to.text;
    final suggestions = _contacts.matches;
    final showSuggestions = _toFocus.hasFocus || query.isNotEmpty || _recipients.isEmpty;
    final secondary = KText.secondary(context);
    final sep = Container(height: 0.5, color: KColors.separator.resolveFrom(context));

    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => s.setComposing(false)},
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Header
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 8, 10),
            child: Row(children: [
              Expanded(child: Text('New Message', style: KText.title(context).copyWith(fontSize: 17))),
              CupertinoButton(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                onPressed: () => s.setComposing(false),
                child: const Text('Cancel'),
              ),
            ]),
          ),
          sep,
          // To: field with tokens
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
              Text('To:', style: secondary),
              const SizedBox(width: 8),
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    for (final r in _recipients) _Token(contact: r, onRemove: () => setState(() => _recipients.remove(r))),
                    ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 160, maxWidth: 400),
                      child: Focus(
                        onKeyEvent: (_, e) {
                          if (e is KeyDownEvent &&
                              e.logicalKey == LogicalKeyboardKey.backspace &&
                              _to.text.isEmpty &&
                              _recipients.isNotEmpty) {
                            setState(_recipients.removeLast);
                            return KeyEventResult.handled;
                          }
                          return KeyEventResult.ignored;
                        },
                        child: CupertinoTextField(
                          key: const ValueKey('compose-to'),
                          controller: _to,
                          focusNode: _toFocus,
                          placeholder: _recipients.isEmpty ? 'Name or phone number' : null,
                          decoration: null,
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          onSubmitted: (_) => _commitTyped(suggestions),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ]),
          ),
          sep,
          if (_recipients.length > 1) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: CupertinoTextField(
                key: const ValueKey('compose-group'),
                controller: _group,
                placeholder: 'Group name (optional)',
                textCapitalization: TextCapitalization.words,
                decoration: null,
                padding: const EdgeInsets.symmetric(vertical: 8),
              ),
            ),
            sep,
          ],
          Expanded(
            child: showSuggestions
                ? ListView.builder(
                    itemCount: suggestions.length + (suggestions.isEmpty && _looksLikeNumber(query) ? 1 : 0),
                    itemBuilder: (context, i) {
                      if (i == suggestions.length) {
                        return _SuggestionRow(
                          title: 'Send to ${query.trim()}',
                          subtitle: 'Phone number',
                          onTap: () => _add(Contact(name: query.trim(), number: query.trim())),
                        );
                      }
                      final c = suggestions[i];
                      return _SuggestionRow(
                        key: ValueKey('sugg-${c.key}'),
                        title: c.name,
                        subtitle: c.number,
                        photoKey: c.participantId,
                        onTap: () => _add(c),
                      );
                    },
                  )
                : Center(
                    child: Text(
                      _recipients.length > 1 ? 'New group: Google creates it as an RCS group' : '',
                      style: secondary,
                    ),
                  ),
          ),
          sep,
          // Message box
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
            child: Row(children: [
              Expanded(
                child: Focus(
                  // Same rules as the conversation composer: Enter sends
                  // (Shift+Enter newline), or Ctrl+Enter when "Enter sends" is off.
                  onKeyEvent: (_, e) {
                    if (e is! KeyDownEvent) return KeyEventResult.ignored;
                    final isEnter =
                        e.logicalKey == LogicalKeyboardKey.enter || e.logicalKey == LogicalKeyboardKey.numpadEnter;
                    final kb = HardwareKeyboard.instance;
                    if (isEnter && (s.settings.enterToSend ? !kb.isShiftPressed : kb.isControlPressed)) {
                      _send();
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: CupertinoTextField(
                    key: const ValueKey('compose-message'),
                    controller: _msg,
                    placeholder: 'Message',
                    textCapitalization: composerCapitalization(s.settings.autoCapitalize),
                    inputFormatters: composerFormatters(s.settings.autoCapitalize, _capitalizer),
                    minLines: 1,
                    maxLines: 6,
                    keyboardType: TextInputType.multiline,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: KColors.composerFill.resolveFrom(context),
                      borderRadius: BorderRadius.circular(18),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _sending
                  ? const CupertinoActivityIndicator()
                  : GestureDetector(
                      key: const ValueKey('compose-send'),
                      onTap: _canSend ? _send : null,
                      child: Icon(CupertinoIcons.arrow_up_circle_fill,
                          size: 30,
                          color: _canSend ? KColors.rcsBlue : KColors.secondaryText.resolveFrom(context)),
                    ),
            ]),
          ),
        ],
      ),
    );
  }
}

class _Token extends StatelessWidget {
  const _Token({required this.contact, required this.onRemove});
  final Contact contact;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onRemove,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: KColors.rcsBlue.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(6)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(contact.name, style: const TextStyle(color: KColors.rcsBlue, fontSize: 14)),
          const SizedBox(width: 4),
          const Icon(CupertinoIcons.xmark, size: 11, color: KColors.rcsBlue),
        ]),
      ),
    );
  }
}

class _SuggestionRow extends StatelessWidget {
  const _SuggestionRow(
      {super.key, required this.title, required this.subtitle, required this.onTap, this.photoKey = ''});
  final String photoKey;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
        child: Row(children: [
          Avatar(name: title, isGroup: false, size: 32, photoKey: photoKey),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: KText.title(context).copyWith(fontSize: 14)),
              Text(subtitle, maxLines: 1, style: KText.secondary(context, size: 12)),
            ]),
          ),
        ]),
      ),
    );
  }
}
