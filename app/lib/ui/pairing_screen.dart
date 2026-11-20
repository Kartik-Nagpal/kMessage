import 'package:cupertino_ui/cupertino_ui.dart';

import 'app_scope.dart';
import 'theme.dart';

/// Phase 1 pairing: paste the Google cookies JSON (see README). Phase 1b
/// replaces this with an embedded sign-in webview that captures them.
class PairingScreen extends StatefulWidget {
  const PairingScreen({super.key});

  @override
  State<PairingScreen> createState() => _PairingScreenState();
}

class _PairingScreenState extends State<PairingScreen> {
  final _ctrl = TextEditingController();
  bool _busy = false;

  Future<void> _pair() async {
    setState(() => _busy = true);
    await AppScope.read(context).pair(_ctrl.text);
    if (mounted) setState(() => _busy = false);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final emoji = s.pairEmoji;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Icon(CupertinoIcons.chat_bubble_2_fill, size: 64, color: KColors.rcsBlue),
              const SizedBox(height: 12),
              Text('Pair with Google Messages',
                  textAlign: TextAlign.center, style: KText.title(context).copyWith(fontSize: 22)),
              const SizedBox(height: 8),
              Text(
                'On your phone: Google Messages → Device pairing → pair with Google account.\n'
                'Then paste your Google cookies JSON below (see README).',
                textAlign: TextAlign.center,
                style: KText.secondary(context),
              ),
              const SizedBox(height: 16),
              if (emoji != null) ...[
                Text('Tap this emoji on your phone', textAlign: TextAlign.center, style: KText.body(context)),
                const SizedBox(height: 8),
                Text(emoji, textAlign: TextAlign.center, style: const TextStyle(fontSize: 96)),
                const SizedBox(height: 8),
                const CupertinoActivityIndicator(),
              ] else ...[
                CupertinoTextField(
                  controller: _ctrl,
                  minLines: 6,
                  maxLines: 10,
                  enabled: !_busy,
                  placeholder: '{"SID": "…", "HSID": "…", "SSID": "…", "APISID": "…", "SAPISID": "…", "OSID": "…"}',
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                ),
                const SizedBox(height: 12),
                CupertinoButton.filled(
                  onPressed: _busy ? null : _pair,
                  child: _busy ? const CupertinoActivityIndicator(color: Color(0xFFFFFFFF)) : const Text('Pair'),
                ),
              ],
              if (s.lastError != null) ...[
                const SizedBox(height: 12),
                Text(s.lastError!, textAlign: TextAlign.center, style: const TextStyle(color: Color(0xFFFF453A))),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
