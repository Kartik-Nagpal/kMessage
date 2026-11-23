import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoScrollBehavior;
import 'package:flutter/foundation.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Shared iOS-style motion: springs, rubber-banding and haptics.

/// Close to iOS's default "smooth" spring: quick, with a hint of settle.
final SpringDescription kSpring = SpringDescription.withDampingRatio(mass: 1, stiffness: 520, ratio: 0.86);

/// Settle within half a pixel instead of chasing 1e-3 (for pixel values).
const kPixelTolerance = Tolerance(distance: 0.5, velocity: 5);

/// For 0…1 fractions.
const kUnitTolerance = Tolerance(distance: 0.001, velocity: 0.01);

/// Springs [c] to [target], carrying the fling [velocity] (units per second).
TickerFuture springTo(AnimationController c, double target,
    {double velocity = 0, Tolerance tolerance = kPixelTolerance}) {
  return c.animateWith(SpringSimulation(kSpring, c.value, target, velocity, tolerance: tolerance));
}

/// iOS rubber-band: how far content moves when dragged [overshoot] past its
/// limit, for a view of size [dimension]. Grows ever slower, never past it.
double rubberBand(double overshoot, double dimension) {
  if (overshoot <= 0 || dimension <= 0) return 0;
  return (1 - 1 / (overshoot * 0.55 / dimension + 1)) * dimension;
}

/// Applies [rubberBand] to [value] outside [min]..[max].
double rubberClamp(double value, double min, double max, double dimension) {
  if (value > max) return max + rubberBand(value - max, dimension);
  if (value < min) return min - rubberBand(min - value, dimension);
  return value;
}

/// The inverse of [rubberClamp]: the raw finger position for a displayed
/// [shown] value, so drags can keep accumulating in display space.
double unRubber(double shown, double min, double max, double dimension) {
  double inv(double y) => y >= dimension ? double.infinity : (dimension / (1 - y / dimension) - dimension) / 0.55;
  if (shown > max) return max + inv(shown - max);
  if (shown < min) return min - inv(min - shown);
  return shown;
}

enum HapticKind { tick, arm, lift }

/// Haptic feedback, only on phones (desktop has no motor; the calls would be
/// no-ops anyway but this keeps platform traffic quiet).
abstract final class Haptics {
  /// Replaceable in tests to count haptics.
  @visibleForTesting
  static void Function(HapticKind kind) play = _play;

  static void _play(HapticKind kind) {
    if (kIsWeb || !(Platform.isAndroid || Platform.isIOS)) return;
    switch (kind) {
      case HapticKind.tick:
        HapticFeedback.selectionClick();
      case HapticKind.arm:
        HapticFeedback.mediumImpact();
      case HapticKind.lift:
        HapticFeedback.heavyImpact();
    }
  }

  /// A detent: crossing back over a threshold, a pin entering a new slot.
  static void tick() => play(HapticKind.tick);

  /// A threshold is armed (full swipe, reply).
  static void arm() => play(HapticKind.arm);

  /// Something lifts off the page (long-press menu, dragging a pin).
  static void lift() => play(HapticKind.lift);
}

/// iOS scrolling everywhere: lists bounce at both ends, even when their
/// content is shorter than the screen.
class KScrollBehavior extends CupertinoScrollBehavior {
  const KScrollBehavior();

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics());
}
