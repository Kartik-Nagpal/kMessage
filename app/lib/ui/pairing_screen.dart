import 'package:cupertino_ui/cupertino_ui.dart';

import '../services/google_signin.dart';
import 'app_scope.dart';
import 'theme.dart';

/// Pairing: "Sign in with Google" opens a built-in browser window and
/// captures the cookies; pasting a cookies JSON is the Advanced fallback.
/// Lets tests replace the native sign-in window.
abstract final class PairingScreenTesting {
  static Future<Map<String, String>?> Function({required String dataDir}) signIn = signInWithGoogle;
  static void reset() => signIn = signInWithGoogle;
}

class PairingScreen extends StatefulWidget {
  const PairingScreen({super.key});

  @override
  State<PairingScreen> createState() => _PairingScreenState();
}

class _PairingScreenState extends State<PairingScreen> {
  final _ctrl = TextEditingController();
  bool _busy = false;
  bool _advanced = false;

  Future<void> _signIn() async {
    final s = AppScope.read(context);
    setState(() => _busy = true);
    try {
      final cookies = await PairingScreenTesting.signIn(dataDir: s.dataDir);
      if (cookies != null) await s.pairWithCookies(cookies);
    } catch (e) {
      s.showError('Couldn’t open the sign-in window ($e). Use Advanced → paste cookies.');
    }
    if (mounted) setState(() => _busy = false);
  }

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
              Text(s.signedOut ? 'Signed out of Google Messages' : 'Pair with Google Messages',
                  textAlign: TextAlign.center, style: KText.title(context).copyWith(fontSize: 22)),
              const SizedBox(height: 8),
              Text(
                s.signedOut
                    ? 'Google signed this device out. Sign in again with the same Google account.\n'
                        'Your chats, drafts, and unsent and scheduled messages are kept.'
                    : 'On your phone: Google Messages → Device pairing → pair with Google account.\n'
                        'Then sign in here with the same Google account.',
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
                CupertinoButton.filled(
                  key: const ValueKey('google-signin'),
                  onPressed: _busy ? null : _signIn,
                  child: _busy
                      ? const CupertinoActivityIndicator(color: Color(0xFFFFFFFF))
                      : const Text('Sign in with Google'),
                ),
                const SizedBox(height: 8),
                CupertinoButton(
                  onPressed: () => setState(() => _advanced = !_advanced),
                  child: Text(_advanced ? 'Hide advanced' : 'Advanced: paste cookies'),
                ),
              ],
              if (emoji == null && _advanced) ...[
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
