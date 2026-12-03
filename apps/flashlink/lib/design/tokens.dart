import 'package:flutter/material.dart';

/// Pink-blue palette shared by the Android client and the Windows host.
/// Text pairs keep a WCAG AA contrast ratio of at least 4.5:1.
@immutable
class FlPalette extends ThemeExtension<FlPalette> {
  const FlPalette({
    required this.ink,
    required this.muted,
    required this.paper,
    required this.surface,
    required this.outline,
    required this.blue,
    required this.onBlue,
    required this.blueSoft,
    required this.pink,
    required this.onPink,
    required this.pinkSoft,
    required this.online,
    required this.offline,
    required this.danger,
    required this.cover,
  });

  final Color ink, muted, paper, surface, outline;
  final Color blue, onBlue, blueSoft, pink, onPink, pinkSoft;
  final Color online, offline, danger;

  /// Top-left to bottom-right gradient used by banners and covers.
  final List<Color> cover;

  static const light = FlPalette(
    ink: Color(0xff1c2033),
    muted: Color(0xff5b6178),
    paper: Color(0xfff7f8fd),
    surface: Color(0xffffffff),
    outline: Color(0x1f2f3a66),
    blue: Color(0xff2f6cf2),
    onBlue: Color(0xffffffff),
    blueSoft: Color(0xffe6eeff),
    pink: Color(0xffc93a78),
    onPink: Color(0xffffffff),
    pinkSoft: Color(0xffffe6f0),
    online: Color(0xff2fbf71),
    offline: Color(0xffb9bfd0),
    danger: Color(0xffc62f45),
    cover: [Color(0xffffd3e6), Color(0xffb9c8ff), Color(0xff6f8ff5)],
  );

  static const dark = FlPalette(
    ink: Color(0xffeef0f8),
    muted: Color(0xffa6acc2),
    paper: Color(0xff11131b),
    surface: Color(0xff1b1e2a),
    outline: Color(0x29c8d0ff),
    blue: Color(0xff8fb0ff),
    onBlue: Color(0xff0b1a3f),
    blueSoft: Color(0xff23315a),
    pink: Color(0xffff9fc7),
    onPink: Color(0xff3d0a22),
    pinkSoft: Color(0xff4a2236),
    online: Color(0xff5ad694),
    offline: Color(0xff6c7287),
    danger: Color(0xffff8a9a),
    cover: [Color(0xff6b3f74), Color(0xff3d4f95), Color(0xff22336f)],
  );

  static FlPalette of(BuildContext context) =>
      Theme.of(context).extension<FlPalette>() ?? light;

  @override
  FlPalette copyWith() => this;

  @override
  FlPalette lerp(FlPalette? other, double t) {
    if (other == null) return this;
    Color c(Color a, Color b) => Color.lerp(a, b, t)!;
    return FlPalette(
      ink: c(ink, other.ink),
      muted: c(muted, other.muted),
      paper: c(paper, other.paper),
      surface: c(surface, other.surface),
      outline: c(outline, other.outline),
      blue: c(blue, other.blue),
      onBlue: c(onBlue, other.onBlue),
      blueSoft: c(blueSoft, other.blueSoft),
      pink: c(pink, other.pink),
      onPink: c(onPink, other.onPink),
      pinkSoft: c(pinkSoft, other.pinkSoft),
      online: c(online, other.online),
      offline: c(offline, other.offline),
      danger: c(danger, other.danger),
      cover: [
        for (var i = 0; i < cover.length; i++) c(cover[i], other.cover[i])
      ],
    );
  }
}

abstract final class FlSpace {
  static const xs = 4.0, sm = 8.0, md = 12.0, lg = 16.0, xl = 24.0, xxl = 32.0;
}

abstract final class FlRadius {
  static const sm = 10.0, md = 16.0, lg = 22.0, pill = 999.0;
  static final card = BorderRadius.circular(md);
}

/// Width classes: phone single column, tablet two panes, desktop window.
enum FlLayout {
  compact,
  medium,
  expanded;

  static FlLayout forWidth(double width) => width >= 1100
      ? expanded
      : width >= 800
          ? medium
          : compact;

  bool get twoPane => this != compact;

  EdgeInsets get pagePadding => switch (this) {
        compact => const EdgeInsets.fromLTRB(16, 18, 16, 24),
        medium => const EdgeInsets.fromLTRB(32, 28, 32, 24),
        expanded => const EdgeInsets.fromLTRB(40, 32, 40, 28),
      };
}
