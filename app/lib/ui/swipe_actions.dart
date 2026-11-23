import 'package:cupertino_ui/cupertino_ui.dart';

import 'motion.dart';

/// One button revealed behind a swiped row (iMessage style: icon over label,
/// solid color).
class SwipeAction {
  const SwipeAction({required this.label, required this.icon, required this.color, required this.onTap});
  final String label;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;
}

/// iMessage-style swipeable row.
///
/// * Swipe left reveals [trailing] actions; a full swipe fires the first one.
/// * Swipe right reveals [leading] actions; a full swipe fires the first one.
///
/// Works with touch, mouse drag and two-finger trackpad swipes (Flutter maps
/// trackpad pans to drag gestures). Only one row stays open at a time.
class SwipeActions extends StatefulWidget {
  const SwipeActions({
    super.key,
    required this.child,
    this.leading = const [],
    this.trailing = const [],
    this.actionWidth = 74,
    this.fullSwipe = true,
  });

  final Widget child;
  final List<SwipeAction> leading;
  final List<SwipeAction> trailing;
  final double actionWidth;

  /// Whether swiping past ~55% of the width fires the primary action.
  final bool fullSwipe;

  /// The currently open row, so opening another closes it.
  static final ValueNotifier<Object?> openRow = ValueNotifier(null);

  @override
  State<SwipeActions> createState() => _SwipeActionsState();
}

class _SwipeActionsState extends State<SwipeActions> with TickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController.unbounded(vsync: this)..addListener(() => setState(() {}));
  // 0 → 1 as the primary button grows to fill the row once a full swipe arms.
  late final AnimationController _fill = AnimationController.unbounded(vsync: this)..addListener(() => setState(() {}));
  double _width = 0;
  double _raw = 0; // finger position before rubber-banding
  bool _armed = false;
  final _token = Object();

  double get _offset => _ctrl.value;
  double get _maxLeading => widget.leading.length * widget.actionWidth;
  double get _maxTrailing => widget.trailing.length * widget.actionWidth;
  double get _fullThreshold => _width * 0.55;

  // Where the row stops giving way freely; past this it rubber-bands.
  double get _min => widget.trailing.isEmpty ? 0 : (widget.fullSwipe ? -_width : -_maxTrailing);
  double get _max => widget.leading.isEmpty ? 0 : (widget.fullSwipe ? _width : _maxLeading);

  @override
  void initState() {
    super.initState();
    SwipeActions.openRow.addListener(_onOtherOpened);
  }

  @override
  void dispose() {
    SwipeActions.openRow.removeListener(_onOtherOpened);
    _ctrl.dispose();
    _fill.dispose();
    super.dispose();
  }

  void _onOtherOpened() {
    if (SwipeActions.openRow.value != _token && _offset != 0) _springTo(0);
  }

  void _springTo(double target, {double velocity = 0}) {
    springTo(_ctrl, target, velocity: velocity);
    if (target != 0) SwipeActions.openRow.value = _token;
    _setArmed(false, haptic: false);
  }

  void _setArmed(bool armed, {bool haptic = true}) {
    if (armed == _armed) return;
    _armed = armed;
    if (haptic) armed ? Haptics.arm() : Haptics.tick();
    springTo(_fill, armed ? 1 : 0, tolerance: kUnitTolerance);
  }

  void _onStart(DragStartDetails d) {
    _ctrl.stop();
    _raw = unRubber(_offset, _min, _max, _width);
  }

  void _onUpdate(DragUpdateDetails d) {
    _raw += d.delta.dx;
    // No actions on a side: the row doesn't move that way at all.
    if (widget.leading.isEmpty && _raw > 0) _raw = 0;
    if (widget.trailing.isEmpty && _raw < 0) _raw = 0;
    _ctrl.value = rubberClamp(_raw, _min, _max, _width);
    if (widget.fullSwipe) {
      _setArmed((_offset < -_fullThreshold && widget.trailing.isNotEmpty) ||
          (_offset > _fullThreshold && widget.leading.isNotEmpty));
    }
  }

  void _onEnd(DragEndDetails d) {
    final v = d.primaryVelocity ?? 0;
    if (_armed && _offset < 0) {
      _fireFull(widget.trailing.first, -_width);
    } else if (_armed && _offset > 0) {
      _fireFull(widget.leading.first, _width);
    } else if (_offset < 0) {
      _springTo((_offset < -_maxTrailing / 2 || v < -600) && v < 300 ? -_maxTrailing : 0, velocity: v);
    } else if (_offset > 0) {
      _springTo((_offset > _maxLeading / 2 || v > 600) && v > -300 ? _maxLeading : 0, velocity: v);
    }
  }

  /// Full swipe: the row slides all the way out, the action fires, and the
  /// row springs back (or disappears, if the action removed it).
  Future<void> _fireFull(SwipeAction a, double edge) async {
    // Fire even if another row interrupts the slide-out.
    await _ctrl
        .animateTo(edge, duration: const Duration(milliseconds: 160), curve: Curves.easeOut)
        .orCancel
        .catchError((_) {});
    a.onTap();
    if (mounted) _springTo(0);
  }

  void _fire(SwipeAction a) {
    _springTo(0);
    a.onTap();
  }

  Widget _buttons(List<SwipeAction> actions, {required bool leading}) {
    final revealed = leading ? _offset.clamp(0.0, _width) : (-_offset).clamp(0.0, _width);
    final n = actions.length;
    // Once armed, the primary button springs out to take the whole revealed
    // area, as in iMessage; the others shrink away.
    final fill = n == 1 ? 0.0 : _fill.value.clamp(0.0, 1.0);
    final primary = revealed / n + (revealed - revealed / n) * fill;
    final other = n == 1 ? 0.0 : (revealed - primary) / (n - 1);
    return Row(
      mainAxisAlignment: leading ? MainAxisAlignment.start : MainAxisAlignment.end,
      children: [
        for (var i = 0; i < n; i++)
          if (i == 0 || other > 0.5)
            GestureDetector(
              onTap: () => _fire(actions[i]),
              child: Container(
                width: i == 0 ? (n == 1 ? revealed : primary) : other,
                color: actions[i].color,
                alignment: Alignment.center,
                child: ClipRect(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(actions[i].icon, color: const Color(0xFFFFFFFF), size: 20),
                      const SizedBox(height: 3),
                      Text(actions[i].label,
                          maxLines: 1,
                          overflow: TextOverflow.clip,
                          style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 12, fontWeight: FontWeight.w500)),
                    ],
                  ),
                ),
              ),
            ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      _width = constraints.maxWidth;
      return GestureDetector(
        onHorizontalDragStart: _onStart,
        onHorizontalDragUpdate: _onUpdate,
        onHorizontalDragEnd: _onEnd,
        child: ClipRect(
          child: Stack(
            children: [
              if (_offset > 0) Positioned.fill(child: _buttons(widget.leading, leading: true)),
              if (_offset < 0) Positioned.fill(child: _buttons(widget.trailing, leading: false)),
              Transform.translate(
                offset: Offset(_offset, 0),
                child: GestureDetector(
                  // Tapping an open row closes it instead of opening the chat.
                  onTap: _offset != 0 ? () => _springTo(0) : null,
                  behavior: HitTestBehavior.deferToChild,
                  child: AbsorbPointer(absorbing: _offset != 0, child: widget.child),
                ),
              ),
            ],
          ),
        ),
      );
    });
  }
}
