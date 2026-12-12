import 'package:cupertino_ui/cupertino_ui.dart';

import 'dart:io';
import 'dart:typed_data';

import '../../app/app_scope.dart';

/// The classic look's design tokens. Dynamic colors resolve for light/dark.
abstract final class KColors {
  /// Flash behind a message opened from search.
  static const searchHighlight = CupertinoDynamicColor.withBrightness(
    color: Color(0x40FFD60A),
    darkColor: Color(0x50FFD60A),
  );

  static const rcsBlue = Color(0xFF0A84FF);
  static const smsGreen = Color(0xFF30D158);
  static const unreadDot = Color(0xFF0A84FF);

  static const incomingBubble = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFE9E9EB),
    darkColor: Color(0xFF262628),
  );
  static const background = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFFFFFFF),
    darkColor: Color(0xFF000000),
  );
  static const sidebar = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFF5F5F7),
    darkColor: Color(0xFF1C1C1E),
  );
  static const separator = CupertinoDynamicColor.withBrightness(
    color: Color(0x1F000000),
    darkColor: Color(0x2EFFFFFF),
  );
  static const selectedRow = CupertinoDynamicColor.withBrightness(
    color: Color(0xFF0A84FF),
    darkColor: Color(0xFF0A84FF),
  );
  static const secondaryText = CupertinoDynamicColor.withBrightness(
    color: Color(0xFF8E8E93),
    darkColor: Color(0xFF98989F),
  );
  static const primaryText = CupertinoDynamicColor.withBrightness(
    color: Color(0xFF000000),
    darkColor: Color(0xFFFFFFFF),
  );
  static const composerFill = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFFFFFFF),
    darkColor: Color(0xFF1C1C1E),
  );
  static const avatarTop = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFA5ABB8),
    darkColor: Color(0xFF6E7380),
  );
  static const avatarBottom = CupertinoDynamicColor.withBrightness(
    color: Color(0xFF858994),
    darkColor: Color(0xFF50545E),
  );
}

abstract final class KText {
  static const _family = null; // system font (Inter/Cantarell on Linux, Segoe on Windows)
  static TextStyle title(BuildContext c) => TextStyle(
      fontFamily: _family,
      fontSize: 15,
      fontWeight: FontWeight.w600,
      color: KColors.primaryText.resolveFrom(c));
  static TextStyle body(BuildContext c) =>
      TextStyle(fontFamily: _family, fontSize: 15, height: 1.3, color: KColors.primaryText.resolveFrom(c));
  static TextStyle secondary(BuildContext c, {double size = 13}) =>
      TextStyle(fontFamily: _family, fontSize: size, color: KColors.secondaryText.resolveFrom(c));
}

/// Initials avatar on a grey gradient.
class Avatar extends StatelessWidget {
  const Avatar({super.key, required this.name, this.size = 40, this.isGroup = false, this.photoKey = '', this.color = ''});
  final String name;
  final double size;
  final bool isGroup;

  /// Participant id or `g:<convId>`; shows the cached photo when there is one.
  final String photoKey;

  /// Phone-provided avatar colour (hex, e.g. `#ff8a65`) for the initials.
  final String color;

  static Color? _parseHex(String hex) {
    final h = hex.replaceFirst('#', '');
    final v = int.tryParse(h.length == 6 ? 'FF$h' : h, radix: 16);
    return h.length == 6 || h.length == 8 ? (v == null ? null : Color(v)) : null;
  }

  String get _initials {
    final parts = name.trim().split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty || !RegExp(r'[A-Za-z]').hasMatch(parts.first[0])) return '';
    final first = parts.first[0];
    final last = parts.length > 1 && RegExp(r'[A-Za-z]').hasMatch(parts.last[0]) ? parts.last[0] : '';
    return (first + last).toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final media = photoKey.isEmpty ? null : context.getInheritedWidgetOfExactType<AppScope>()?.app.media;
    if (media == null) return _initialsCircle(context);
    return ListenableBuilder(
      listenable: media,
      builder: (context, _) {
        final path = media.avatar(photoKey);
        final bytes = path == null ? null : _avatarBytes(path, media.avatarRev);
        if (bytes == null) return _initialsCircle(context);
        final dpr = MediaQuery.devicePixelRatioOf(context);
        return ClipOval(
          child: Image.memory(bytes,
              width: size,
              height: size,
              fit: BoxFit.cover,
              cacheWidth: (size * dpr).round(),
              gaplessPlayback: true,
              errorBuilder: (context, _, _) => _initialsCircle(context)),
        );
      },
    );
  }

  Widget _initialsCircle(BuildContext context) {
    final initials = isGroup ? '' : _initials;
    final tint = _parseHex(color);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: tint != null
              ? [Color.lerp(tint, const Color(0xFFFFFFFF), 0.15)!, tint]
              : [KColors.avatarTop.resolveFrom(context), KColors.avatarBottom.resolveFrom(context)],
        ),
      ),
      alignment: Alignment.center,
      child: initials.isEmpty
          ? Icon(isGroup ? CupertinoIcons.person_2_fill : CupertinoIcons.person_fill,
              color: const Color(0xFFFFFFFF), size: size * 0.55)
          : Text(initials,
              style: TextStyle(
                  color: const Color(0xFFFFFFFF), fontSize: size * 0.4, fontWeight: FontWeight.w600)),
    );
  }
}

String shortTime(DateTime t) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(t.year, t.month, t.day);
  final diff = today.difference(day).inDays;
  String two(int n) => n.toString().padLeft(2, '0');
  final h12 = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final clock = '$h12:${two(t.minute)} ${t.hour < 12 ? 'AM' : 'PM'}';
  if (diff == 0) return clock;
  if (diff == 1) return 'Yesterday';
  if (diff < 7) return const ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'][t.weekday - 1];
  return '${t.month}/${t.day}/${t.year % 100}';
}

/// "Today 3:41 PM" style header used between message groups.
String headerTime(DateTime t) {
  final s = shortTime(t);
  final h12 = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final clock = '$h12:${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'AM' : 'PM'}';
  if (s == clock) return 'Today $clock';
  return '$s $clock';
}

/// Pictures read from disk, kept while the picture's revision stands (a
/// changed photo is read again; Flutter's own cache would keep the old one
/// for the same file name).
final _avatarCache = <String, (int, Uint8List?)>{};

Uint8List? _avatarBytes(String path, int rev) {
  final hit = _avatarCache[path];
  if (hit != null && hit.$1 == rev) return hit.$2;
  Uint8List? bytes;
  try {
    bytes = File(path).readAsBytesSync();
  } on FileSystemException {
    bytes = null;
  }
  _avatarCache[path] = (rev, bytes);
  return bytes;
}
