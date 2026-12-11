import 'package:cupertino_ui/cupertino_ui.dart';

import 'motion.dart';
import 'theme.dart';

class MenuItem {
  const MenuItem(this.label, this.icon, this.onTap, {this.destructive = false});
  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final bool destructive;
}

const _menuSurface = CupertinoDynamicColor.withBrightness(
  color: Color(0xF2F6F6F6),
  darkColor: Color(0xF22C2C2E),
);

/// Shows a macOS/iOS-style context menu at [position] (global coordinates).
/// An optional [header] (e.g. the tapback bar) is drawn above the items.
Future<void> showContextMenu(
  BuildContext context, {
  required Offset position,
  required List<MenuItem> items,
  Widget? header,
}) async {
  Haptics.lift(); // no-op on desktop
  final overlay = Overlay.of(context);
  late OverlayEntry entry;
  void close() => entry.remove();
  entry = OverlayEntry(
    builder: (ctx) {
      final screen = MediaQuery.sizeOf(ctx);
      final rowH = 36.0 * MediaQuery.textScalerOf(ctx).scale(1);
      const width = 240.0;
      final headerH = header != null ? 56.0 : 0.0;
      // The room left by the status bar and the on-screen keyboard: the menu
      // moves up to stay clear of the keyboard, and scrolls if still too tall.
      final minTop = MediaQuery.paddingOf(ctx).top + 8;
      final maxBottom = screen.height - MediaQuery.viewInsetsOf(ctx).bottom - 8;
      final maxItemsH = (maxBottom - minTop - headerH - 12).clamp(rowH, double.infinity);
      final height = (items.length * rowH).clamp(0.0, maxItemsH) + 12 + headerH;
      final left = position.dx.clamp(8.0, screen.width - width - 8);
      final top = position.dy.clamp(minTop, (maxBottom - height).clamp(minTop, double.infinity));
      return Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: close,
              onSecondaryTap: close,
            ),
          ),
          Positioned(
            left: left,
            top: top,
            width: width,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (header != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _CloseScope(close: close, child: header),
                  ),
                if (items.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  decoration: BoxDecoration(
                    color: _menuSurface.resolveFrom(ctx),
                    borderRadius: BorderRadius.circular(12),
                    boxShadow: const [BoxShadow(color: Color(0x40000000), blurRadius: 24, offset: Offset(0, 8))],
                  ),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: maxItemsH),
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final item in items) _MenuRow(item: item, onDone: close, height: rowH),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    },
  );
  overlay.insert(entry);
}

/// Lets header widgets (tapback bar) close the menu after acting.
class _CloseScope extends InheritedWidget {
  const _CloseScope({required this.close, required super.child});
  final VoidCallback close;
  @override
  bool updateShouldNotify(_CloseScope old) => false;
}

void closeContextMenu(BuildContext context) =>
    context.getInheritedWidgetOfExactType<_CloseScope>()?.close();

class _MenuRow extends StatefulWidget {
  const _MenuRow({required this.item, required this.onDone, required this.height});
  final MenuItem item;
  final VoidCallback onDone;
  final double height;

  @override
  State<_MenuRow> createState() => _MenuRowState();
}

class _MenuRowState extends State<_MenuRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final color = widget.item.destructive
        ? const Color(0xFFFF453A)
        : (_hover ? const Color(0xFFFFFFFF) : KColors.primaryText.resolveFrom(context));
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          widget.onDone();
          widget.item.onTap();
        },
        child: Container(
          height: widget.height,
          margin: const EdgeInsets.symmetric(horizontal: 6),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: _hover && !widget.item.destructive ? KColors.rcsBlue : null,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              Expanded(child: Text(widget.item.label, style: TextStyle(fontSize: 14, color: color))),
              Icon(widget.item.icon, size: 17, color: color),
            ],
          ),
        ),
      ),
    );
  }
}
