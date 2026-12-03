import 'package:flutter/material.dart';

import 'motion.dart';
import 'tokens.dart';

/// Rounded surface with a hairline border; clips ink splashes.
class FlCard extends StatelessWidget {
  const FlCard({super.key, required this.child, this.color, this.padding});
  final Widget child;
  final Color? color;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final p = FlPalette.of(context);
    return Material(
      color: color ?? p.surface,
      shape: RoundedRectangleBorder(
          borderRadius: FlRadius.card, side: BorderSide(color: p.outline)),
      clipBehavior: Clip.antiAlias,
      child: padding == null ? child : Padding(padding: padding!, child: child),
    );
  }
}

/// Page heading with an optional pink-blue accent bar and trailing actions.
class FlHeading extends StatelessWidget {
  const FlHeading(this.text, {super.key, this.trailing = const []});
  final String text;
  final List<Widget> trailing;

  @override
  Widget build(BuildContext context) {
    final p = FlPalette.of(context);
    return Row(children: [
      Container(
        width: 5,
        height: 24,
        margin: const EdgeInsets.only(right: 10),
        decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(3),
            gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [p.pink, p.blue])),
      ),
      Expanded(
          child: Semantics(
              header: true,
              child: Text(text,
                  style: Theme.of(context).textTheme.headlineSmall))),
      ...trailing,
    ]);
  }
}

enum FlStatus { online, uncertain, offline }

/// Compact status pill for use on top of cover art.
class FlStatusPill extends StatelessWidget {
  const FlStatusPill(this.status, {super.key});
  final FlStatus status;

  @override
  Widget build(BuildContext context) {
    final p = FlPalette.of(context);
    final online = status == FlStatus.online;
    return DecoratedBox(
      decoration: BoxDecoration(
          color: const Color(0xd81c2033),
          borderRadius: BorderRadius.circular(FlRadius.pill)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          AnimatedContainer(
            duration: FlMotion.of(context, FlMotion.medium),
            width: 7,
            height: 7,
            decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: online ? p.online : const Color(0xffc5cad8)),
          ),
          const SizedBox(width: 4),
          Text(
              switch (status) {
                FlStatus.online => '在线',
                FlStatus.uncertain => '待确认',
                FlStatus.offline => '未发现',
              },
              style: const TextStyle(
                  color: Colors.white, fontSize: 11, height: 1.2)),
        ]),
      ),
    );
  }
}

/// Small tinted chip, e.g. for filters or version labels.
class FlChip extends StatelessWidget {
  const FlChip({super.key, required this.label, this.icon, this.pink = false});
  final String label;
  final IconData? icon;
  final bool pink;

  @override
  Widget build(BuildContext context) {
    final p = FlPalette.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
          color: pink ? p.pinkSoft : p.blueSoft,
          borderRadius: BorderRadius.circular(FlRadius.pill)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) ...[
            Icon(icon, size: 15, color: pink ? p.pink : p.blue),
            const SizedBox(width: 4),
          ],
          Text(label, style: TextStyle(fontSize: 13, color: p.ink)),
        ]),
      ),
    );
  }
}

/// Soft circular badge holding an icon.
class FlIconBadge extends StatelessWidget {
  const FlIconBadge(this.icon, {super.key, this.size = 40, this.pink = false});
  final IconData icon;
  final double size;
  final bool pink;

  @override
  Widget build(BuildContext context) {
    final p = FlPalette.of(context);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
          shape: BoxShape.circle, color: pink ? p.pinkSoft : p.blueSoft),
      child: Icon(icon, size: size * .52, color: pink ? p.pink : p.blue),
    );
  }
}

/// Brand mark: a rounded square with the pink-blue gradient and a bolt.
class FlBrandMark extends StatelessWidget {
  const FlBrandMark({super.key, this.size = 36});
  final double size;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(size * .3),
            gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xffff7eb3), Color(0xff2f6cf2)]),
          ),
          child: Icon(Icons.bolt_rounded,
              color: Colors.white, size: size * .66),
        ),
      );
}

/// Centered message for empty, loading or failed states.
class FlEmptyState extends StatelessWidget {
  const FlEmptyState(
      {super.key,
      required this.icon,
      required this.title,
      required this.message,
      this.busy = false,
      this.action});
  final IconData icon;
  final String title, message;
  final bool busy;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final p = FlPalette.of(context);
    return FlCard(
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 26),
      child: Column(children: [
        AnimatedSwitcher(
          duration: FlMotion.of(context, FlMotion.medium),
          child: FlIconBadge(busy ? Icons.radar_rounded : icon,
              key: ValueKey(busy), size: 56, pink: busy),
        ),
        const SizedBox(height: 12),
        Text(title,
            textAlign: TextAlign.center,
            style: TextStyle(
                color: p.ink, fontSize: 18, fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        Text(message,
            textAlign: TextAlign.center,
            style: TextStyle(color: p.muted, height: 1.5)),
        if (action != null) ...[const SizedBox(height: 6), action!],
      ]),
    );
  }
}
