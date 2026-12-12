// What the message box shows while a voice message is being recorded.
part of '../conversation_view.dart';

enum _Rec { idle, starting, recording }

/// What the message box shows while a voice message is being recorded: a
/// red dot that follows the loudness, the time, and what letting go will do.
class _RecordingBar extends StatelessWidget {
  const _RecordingBar({required this.elapsed, required this.level, required this.hint});
  final Duration elapsed;
  final double level;
  final String hint;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('recording-bar'),
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: KColors.composerFill.resolveFrom(context),
        border: Border.all(color: KColors.separator.resolveFrom(context)),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 16,
            child: Center(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                width: 8 + 8 * level,
                height: 8 + 8 * level,
                decoration: const BoxDecoration(color: Color(0xFFFF453A), shape: BoxShape.circle),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(clipTime(elapsed),
              style: KText.body(context).copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
          const SizedBox(width: 10),
          Expanded(
            child: Text(hint, maxLines: 1, overflow: TextOverflow.ellipsis, style: KText.secondary(context, size: 12)),
          ),
        ],
      ),
    );
  }
}
