import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart' show PredictiveBackEvent;

import 'motion.dart';

/// The phone layout's navigation stack: pages slide, and a drag from the edge goes back.
///
/// [ids] lists the panes from root to top (e.g. `list:inbox`, `chat:42`);
/// [builder] makes each. Every pane stays mounted while it's in the stack,
/// so the chat list keeps its scroll position under an open chat.
///
/// * A pane added on top slides in from the right over the one beneath,
///   which drifts left by a third (parallax) and dims.
/// * A pane removed from the top slides back out.
/// * Swiping in from the left edge (or Android's predictive back gesture)
///   drags the top pane with the finger; letting go far enough finishes the
///   slide and calls [onBack].
///
/// Other changes (e.g. switching straight to a different chat) swap with no
/// animation.
class PaneStack extends StatefulWidget {
  const PaneStack({super.key, required this.ids, required this.builder, required this.onBack});

  final List<String> ids;
  final Widget Function(BuildContext context, String id) builder;

  /// Called once an interactive back gesture commits (after the slide).
  final VoidCallback onBack;

  /// The pane stack around [context], if this page is in one (phone layout).
  static PaneStackState? maybeOf(BuildContext context) => context.findAncestorStateOfType<PaneStackState>();

  static const pushDuration = Duration(milliseconds: 500);
  static const popDuration = Duration(milliseconds: 400);

  @override
  State<PaneStack> createState() => PaneStackState();
}

class PaneStackState extends State<PaneStack> with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  /// How much of the top pane is showing: 1 = fully in place, 0 = slid off
  /// to the right (revealing the pane beneath).
  late final AnimationController _t = AnimationController(vsync: this, value: 1);

  /// What's rendered: [widget.ids], plus a pane still sliding out on top.
  late List<String> _shown = List.of(widget.ids);
  bool _gesture = false; // predictive back in progress
  bool _committing = false; // gesture let go past the point of no return
  int _anim = 0; // bumps on each new transition so stale completions are ignored

  /// Visible for tests: the current slide position.
  double get position => _t.value;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _t.dispose();
    super.dispose();
  }

  static bool _isPrefix(List<String> a, List<String> b) {
    if (a.length >= b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  void didUpdateWidget(PaneStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.ids;
    final prev = _gesture || _committing ? _shown : oldWidget.ids;
    if (listEquals(next, prev)) return; // unrelated rebuild
    final run = ++_anim;

    if (_committing && _isPrefix(next, prev)) {
      // Our own committed gesture: the top pane is already off screen.
      _committing = false;
      _gesture = false;
      _shown = List.of(next);
      _t.value = 1;
    } else if (_isPrefix(prev, next)) {
      // Push: the new pane slides in from the right.
      _gesture = _committing = false;
      _shown = List.of(next);
      _t.value = 0;
      _t.animateTo(1, duration: PaneStack.pushDuration, curve: Curves.fastEaseInToSlowEaseOut);
    } else if (_isPrefix(next, prev)) {
      // Pop: keep the old top pane rendered while it slides out.
      _gesture = _committing = false;
      _shown = [...next, prev.last];
      _t.animateTo(0, duration: PaneStack.popDuration, curve: Curves.fastEaseInToSlowEaseOut).whenCompleteOrCancel(() {
        if (!mounted || run != _anim) return;
        setState(() => _shown = List.of(widget.ids));
        _t.value = 1;
      });
    } else {
      _gesture = _committing = false;
      _t.stop();
      _shown = List.of(next);
      _t.value = 1;
    }
  }

  // ---- Interactive back: Android predictive back, or our own edge swipe ----

  bool get _canGoBack =>
      // Leave it to the Navigator when something is pushed over us (Settings).
      widget.ids.length >= 2 && !_committing && (ModalRoute.of(context)?.isCurrent ?? true);

  void _beginDrag() {
    ++_anim;
    _t.stop();
    _shown = List.of(widget.ids);
    setState(() => _gesture = true);
  }

  /// Finishes the slide, then tells the parent to drop the top pane.
  void _commit({double velocity = 2}) {
    _committing = true;
    final run = ++_anim;
    springTo(_t, 0, velocity: -velocity.abs(), tolerance: kUnitTolerance).whenCompleteOrCancel(() {
      if (!mounted || run != _anim) return;
      _t.value = 0;
      widget.onBack(); // the parent rebuilds us with the shorter stack
    });
  }

  void _cancel({double velocity = 0}) {
    ++_anim;
    _gesture = false;
    springTo(_t, 1, velocity: velocity, tolerance: kUnitTolerance);
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    if (!_canGoBack || _gesture) return false;
    _beginDrag();
    _t.value = 1 - backEvent.progress;
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) {
    if (_gesture) _t.value = 1 - backEvent.progress;
  }

  @override
  void handleCommitBackGesture() {
    if (_gesture && !_committing) _commit();
  }

  @override
  void handleCancelBackGesture() {
    if (_gesture && !_committing) _cancel();
  }

  // Edge swipe: with button navigation, or Samsung's bottom-only
  // gestures, Android doesn't use the screen edge, so we do. With full
  // gesture navigation the system takes edge touches before we see them.
  double _width = 1;
  bool _edgeDrag = false;

  void _edgeStart(DragStartDetails d) {
    _edgeDrag = _canGoBack && !_gesture;
    if (_edgeDrag) _beginDrag();
  }

  void _edgeUpdate(DragUpdateDetails d) {
    if (_edgeDrag) _t.value = (_t.value - d.delta.dx / _width).clamp(0.0, 1.0);
  }

  void _edgeEnd(DragEndDetails d) {
    if (!_edgeDrag) return;
    _edgeDrag = false;
    final v = (d.primaryVelocity ?? 0) / _width; // widths per second, + = rightwards
    // A flick finishes it; otherwise past halfway (unless flung back).
    if (v > 1.0 || (_t.value < 0.5 && v > -1.0)) {
      _commit(velocity: v.clamp(1.0, 8.0));
    } else {
      _cancel(velocity: -v);
    }
  }

  void _edgeCancel() {
    if (!_edgeDrag) return;
    _edgeDrag = false;
    _cancel();
  }

  static const edgeWidth = 36.0;

  // The same drag, driven by a page (e.g. a rightward swipe anywhere in a
  // chat's thread that isn't a reply).

  /// Starts a back drag; false if there's nothing to go back to.
  bool startBackDrag() {
    _edgeStart(DragStartDetails());
    return _edgeDrag;
  }

  void updateBackDrag(double dx) => _edgeUpdate(DragUpdateDetails(globalPosition: Offset.zero, delta: Offset(dx, 0)));

  /// [velocity] in px/s, positive = rightwards.
  void endBackDrag(double velocity) => _edgeEnd(DragEndDetails(primaryVelocity: velocity, velocity: Velocity(pixelsPerSecond: Offset(velocity, 0))));

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final width = constraints.maxWidth;
      _width = width <= 0 ? 1 : width;
      return AnimatedBuilder(
        animation: _t,
        builder: (context, _) {
          final t = _t.value.clamp(0.0, 1.0);
          final moving = t < 1 || _gesture;
          final n = _shown.length;
          return Stack(
            fit: StackFit.expand,
            children: [
              for (var i = 0; i < n; i++)
                _pane(context, _shown[i],
                    role: i == n - 1
                        ? _Role.top
                        : (i == n - 2 && moving)
                            ? _Role.under
                            : _Role.hidden,
                    t: t,
                    width: width),
              if (widget.ids.length >= 2)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: edgeWidth,
                  // Translucent: taps (e.g. the back chevron) still reach the
                  // page; only a horizontal drag starting here is ours.
                  child: GestureDetector(
                    key: const ValueKey('pane-edge'),
                    behavior: HitTestBehavior.translucent,
                    onHorizontalDragStart: _edgeStart,
                    onHorizontalDragUpdate: _edgeUpdate,
                    onHorizontalDragEnd: _edgeEnd,
                    onHorizontalDragCancel: _edgeCancel,
                  ),
                ),
            ],
          );
        },
      );
    });
  }

  // The wrapper structure is the same for every role, so a pane keeps its
  // state (scroll position, drafts) as it moves between top, under and hidden.
  Widget _pane(BuildContext context, String id, {required _Role role, required double t, required double width}) {
    final hidden = role == _Role.hidden;
    final offset = switch (role) {
      _Role.top => width * (1 - t),
      _Role.under => -width / 3 * t,
      _Role.hidden => 0.0,
    };
    return KeyedSubtree(
      key: ValueKey('pane:$id'),
      child: Offstage(
        offstage: hidden,
        child: TickerMode(
          enabled: !hidden,
          child: IgnorePointer(
            ignoring: role == _Role.under,
            child: Transform.translate(
              offset: Offset(offset, 0),
              child: DecoratedBox(
                decoration: BoxDecoration(boxShadow: [
                  // The sliding page casts a soft shadow onto the one beneath.
                  if (role == _Role.top && t < 1) BoxShadow(color: Color.fromRGBO(0, 0, 0, 0.18 * t), blurRadius: 12),
                ]),
                child: Stack(fit: StackFit.expand, children: [
                  widget.builder(context, id),
                  // The page underneath dims slightly while it's covered.
                  if (role == _Role.under) IgnorePointer(child: ColoredBox(color: Color.fromRGBO(0, 0, 0, 0.12 * t))),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum _Role { top, under, hidden }
