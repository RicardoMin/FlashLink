import 'package:flutter/material.dart';

/// Short, finite motion. Every animation collapses to zero duration when the
/// platform asks for reduced motion (Android "Remove animations", Windows
/// "Animation effects" off).
abstract final class FlMotion {
  static const quick = Duration(milliseconds: 140);
  static const medium = Duration(milliseconds: 240);
  static const slow = Duration(milliseconds: 380);
  static const standard = Curves.easeOutCubic;
  static const emphasized = Curves.easeOutBack;

  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  static Duration of(BuildContext context, Duration duration) =>
      reduced(context) ? Duration.zero : duration;
}

/// Fades and lifts its child once when it first appears.
class FlEntrance extends StatefulWidget {
  const FlEntrance(
      {super.key, required this.child, this.index = 0, this.offset = 14});
  final Widget child;

  /// Staggers siblings; capped so long lists still settle quickly.
  final int index;
  final double offset;

  @override
  State<FlEntrance> createState() => _FlEntranceState();
}

class _FlEntranceState extends State<FlEntrance>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(vsync: this);
  late final _curve =
      CurvedAnimation(parent: _controller, curve: FlMotion.standard);
  var _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (FlMotion.reduced(context)) {
      _controller.value = 1;
      return;
    }
    final delay = Duration(milliseconds: 40 * widget.index.clamp(0, 6));
    _controller.duration = FlMotion.slow + delay;
    _curve.curve = Interval(
        delay.inMilliseconds / _controller.duration!.inMilliseconds, 1,
        curve: FlMotion.standard);
    _controller.forward();
  }

  @override
  void dispose() {
    _curve.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _curve,
        child: widget.child,
        builder: (context, child) => Opacity(
          opacity: _curve.value,
          child: Transform.translate(
              offset: Offset(0, widget.offset * (1 - _curve.value)),
              child: child),
        ),
      );
}

/// Gently shrinks while pressed, giving touch and mouse feedback.
class FlPressable extends StatefulWidget {
  const FlPressable({super.key, required this.child, this.enabled = true});
  final Widget child;
  final bool enabled;

  @override
  State<FlPressable> createState() => _FlPressableState();
}

class _FlPressableState extends State<FlPressable> {
  var _down = false;

  void _set(bool down) {
    if (_down != down && mounted) setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: widget.enabled ? (_) => _set(true) : null,
        onPointerUp: (_) => _set(false),
        onPointerCancel: (_) => _set(false),
        child: AnimatedScale(
          scale: _down ? .975 : 1,
          duration: FlMotion.of(context, FlMotion.quick),
          curve: FlMotion.standard,
          child: widget.child,
        ),
      );
}

/// Page transition that respects reduced motion.
class FlPageTransitions extends PageTransitionsBuilder {
  const FlPageTransitions();
  static const _motion = ZoomPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
      PageRoute<T> route,
      BuildContext context,
      Animation<double> animation,
      Animation<double> secondaryAnimation,
      Widget child) {
    if (FlMotion.reduced(context)) return child;
    return _motion.buildTransitions(
        route, context, animation, secondaryAnimation, child);
  }
}
