import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart' show PredictiveBackEvent;

import 'motion.dart';

/// iOS-style navigation stack for the phone layout.
///
/// [ids] lists the panes from root to top (e.g. `list:inbox`, `chat:42`);
/// [builder] makes each. Every pane stays mounted while it's in the stack,
/// so the chat list keeps its scroll position under an open chat.
///
/// * A pane added on top slides in from the right over the one beneath,
///   which drifts left by a third (parallax) and dims.
/// * A pane removed from the top slides back out.
/// * Android's predictive back gesture drags the top pane with the finger;
///   letting go far enough finishes the slide and calls [onBack].
///
/// Other changes (e.g. switching straight to a different chat) swap with no
/// animation.
class PaneStack extends StatefulWidget {
  const PaneStack({super.key, required this.ids, required this.builder, required this.onBack});

  final List<String> ids;
  final Widget Function(BuildContext context, String id) builder;

  /// Called once an interactive back gesture commits (after the slide).
  final VoidCallback onBack;

  static const pushDuration = Duration(milliseconds: 500);
  static const popDuration = Duration(milliseconds: 400);

  @override
  State<PaneStack> createState() => PaneStackState();
}

@visibleForTesting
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

  // ---- Android predictive back ----

  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    // Leave it to the Navigator when something is pushed over us (Settings).
    if (widget.ids.length < 2 || _committing || !(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    ++_anim;
    _t.stop();
    _shown = List.of(widget.ids);
    _t.value = 1 - backEvent.progress;
    setState(() => _gesture = true);
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) {
    if (_gesture) _t.value = 1 - backEvent.progress;
  }

  @override
  void handleCommitBackGesture() {
    if (!_gesture) return;
    _committing = true;
    final run = ++_anim;
    springTo(_t, 0, velocity: -2, tolerance: kUnitTolerance).whenCompleteOrCancel(() {
      if (!mounted || run != _anim) return;
      _t.value = 0;
      widget.onBack(); // the parent rebuilds us with the shorter stack
    });
  }

  @override
  void handleCancelBackGesture() {
    if (!_gesture) return;
    ++_anim;
    _gesture = false;
    springTo(_t, 1, tolerance: kUnitTolerance);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final width = constraints.maxWidth;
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
                  // iOS dims the page underneath slightly while it's covered.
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
