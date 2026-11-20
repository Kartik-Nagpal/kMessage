import 'package:cupertino_ui/cupertino_ui.dart';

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

class _SwipeActionsState extends State<SwipeActions> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController.unbounded(vsync: this)..addListener(() => setState(() {}));
  double _width = 0;
  final _token = Object();

  double get _offset => _ctrl.value;
  double get _maxLeading => widget.leading.length * widget.actionWidth;
  double get _maxTrailing => widget.trailing.length * widget.actionWidth;
  double get _fullThreshold => _width * 0.55;

  @override
  void initState() {
    super.initState();
    SwipeActions.openRow.addListener(_onOtherOpened);
  }

  @override
  void dispose() {
    SwipeActions.openRow.removeListener(_onOtherOpened);
    _ctrl.dispose();
    super.dispose();
  }

  void _onOtherOpened() {
    if (SwipeActions.openRow.value != _token && _offset != 0) _animateTo(0);
  }

  void _animateTo(double target) {
    _ctrl.animateTo(target, duration: const Duration(milliseconds: 220), curve: Curves.easeOutCubic);
    if (target != 0) SwipeActions.openRow.value = _token;
  }

  void _onUpdate(DragUpdateDetails d) {
    var next = _offset + d.delta.dx;
    if (widget.leading.isEmpty) next = next.clamp(-double.infinity, 0);
    if (widget.trailing.isEmpty) next = next.clamp(0, double.infinity);
    // Rubber-band past the full-swipe point.
    next = widget.fullSwipe
        ? next.clamp(-_width, _width)
        : next.clamp(-_maxTrailing - 24, _maxLeading + 24);
    _ctrl.value = next;
  }

  void _onEnd(DragEndDetails d) {
    final v = d.primaryVelocity ?? 0;
    if (widget.fullSwipe && _offset < -_fullThreshold && widget.trailing.isNotEmpty) {
      _fire(widget.trailing.first);
    } else if (widget.fullSwipe && _offset > _fullThreshold && widget.leading.isNotEmpty) {
      _fire(widget.leading.first);
    } else if (_offset < 0) {
      _animateTo((_offset < -_maxTrailing / 2 || v < -600) && v < 300 ? -_maxTrailing : 0);
    } else if (_offset > 0) {
      _animateTo((_offset > _maxLeading / 2 || v > 600) && v > -300 ? _maxLeading : 0);
    }
  }

  void _fire(SwipeAction a) {
    _animateTo(0);
    a.onTap();
  }

  Widget _buttons(List<SwipeAction> actions, {required bool leading}) {
    final revealed = leading ? _offset.clamp(0.0, _width) : (-_offset).clamp(0.0, _width);
    final full = widget.fullSwipe && revealed > _fullThreshold;
    final n = actions.length;
    return Row(
      mainAxisAlignment: leading ? MainAxisAlignment.start : MainAxisAlignment.end,
      children: [
        for (var i = 0; i < n; i++)
          // When past the full-swipe threshold the primary action takes the
          // whole revealed area, as in iMessage.
          if (!full || i == 0)
            GestureDetector(
              onTap: () => _fire(actions[i]),
              child: Container(
                width: full ? revealed : revealed / n,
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
                  onTap: _offset != 0 ? () => _animateTo(0) : null,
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
