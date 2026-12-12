import 'package:cupertino_ui/cupertino_ui.dart';

import 'scope.dart';
import 'theme.dart';

/// Forward: offers the chat picker. The message's text and files are put
/// into the picked chat's composer (the engine fetches the files).
Future<void> forwardMessage(BuildContext context, Message m) async {
  final s = Scope.read(context);
  s.setPendingShare(ShareDraft(forwardMessageId: m.id, text: m.text, title: 'Forward to…'));
  Navigator.of(context).push(CupertinoPageRoute<void>(builder: (_) => const SharePicker()));
}

/// "Send to…" / "Forward to…": pick the chat that a forwarded message, or
/// content shared from another app, goes to.
/// The files land in that chat's attachment tray (and text in its message
/// box), so nothing is sent until you press Send there.
class SharePicker extends StatefulWidget {
  const SharePicker({super.key});

  @override
  State<SharePicker> createState() => _SharePickerState();
}

class _SharePickerState extends State<SharePicker> {
  String _query = '';

  @override
  void initState() {
    super.initState();
    // Archived chats can be searched for here even if the Archived view was
    // never opened. (After this frame: reading them tells the list's widgets.)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Scope.read(context).app.chats.loadStored(Folder.archive);
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    final share = s.pendingShare;
    final q = _query.trim().toLowerCase();
    final chats = [
      // Archived chats are found by searching; they aren't listed otherwise.
      for (final c in [...s.pinnedConversations, ...s.conversations, if (q.isNotEmpty) ...s.archivedConversations])
        if (!c.readOnly &&
            (q.isEmpty ||
                c.name.toLowerCase().contains(q) ||
                c.participants.any((p) => p.name.toLowerCase().contains(q) || p.number.contains(q))))
          c
    ];
    final n = share?.paths.length ?? 0;
    final what = n == 0 ? 'Text' : (n == 1 ? '1 attachment' : '$n attachments');
    return CupertinoPageScaffold(
      backgroundColor: KColors.background.resolveFrom(context),
      navigationBar: CupertinoNavigationBar(
        middle: Text(share?.title ?? 'Send to…'),
        leading: CupertinoButton(
          padding: EdgeInsets.zero,
          onPressed: () {
            s.setPendingShare(null);
            Navigator.of(context).pop();
          },
          child: const Text('Cancel'),
        ),
      ),
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: CupertinoSearchTextField(
                key: const ValueKey('share-search'),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('$what · nothing is sent until you press Send', style: KText.secondary(context, size: 12)),
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: chats.length,
                itemBuilder: (context, i) => _row(context, chats[i]),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(BuildContext context, Chat c) {
    return GestureDetector(
      key: ValueKey('share-to-${c.id}'),
      behavior: HitTestBehavior.opaque,
      onTap: () {
        final s = Scope.read(context);
        Navigator.of(context).pop();
        s.shareTo(c.id);
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(
          children: [
            Avatar(name: c.name, isGroup: c.isGroup, size: 40, photoKey: c.photoKey, color: c.avatarColor),
            const SizedBox(width: 12),
            Expanded(
              child: Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: KText.body(context)),
            ),
          ],
        ),
      ),
    );
  }
}
