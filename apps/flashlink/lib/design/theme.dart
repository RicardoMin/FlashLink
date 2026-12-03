import 'package:flutter/material.dart';

import 'motion.dart';
import 'tokens.dart';

abstract final class FlTheme {
  static ThemeData light() => _build(FlPalette.light, Brightness.light);
  static ThemeData dark() => _build(FlPalette.dark, Brightness.dark);

  static ThemeData _build(FlPalette p, Brightness brightness) {
    final scheme = ColorScheme.fromSeed(
            seedColor: p.blue, brightness: brightness)
        .copyWith(
      primary: p.blue,
      onPrimary: p.onBlue,
      primaryContainer: p.blueSoft,
      secondary: p.pink,
      onSecondary: p.onPink,
      secondaryContainer: p.pinkSoft,
      surface: p.surface,
      onSurface: p.ink,
      onSurfaceVariant: p.muted,
      outline: p.outline,
      outlineVariant: p.outline,
      error: p.danger,
    );
    final text = (brightness == Brightness.light
            ? Typography.material2021().black
            : Typography.material2021().white)
        .apply(bodyColor: p.ink, displayColor: p.ink);
    final shape = RoundedRectangleBorder(borderRadius: FlRadius.card);
    const pageTransitions = PageTransitionsTheme(builders: {
      TargetPlatform.android: FlPageTransitions(),
      TargetPlatform.windows: FlPageTransitions(),
      TargetPlatform.linux: FlPageTransitions(),
      TargetPlatform.macOS: FlPageTransitions(),
      TargetPlatform.iOS: FlPageTransitions(),
    });
    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: p.paper,
      canvasColor: p.paper,
      splashFactory: InkRipple.splashFactory,
      textTheme: text.copyWith(
        headlineSmall: text.headlineSmall
            ?.copyWith(fontSize: 25, fontWeight: FontWeight.w700),
        titleLarge: text.titleLarge
            ?.copyWith(fontSize: 21, fontWeight: FontWeight.w700),
        titleMedium: text.titleMedium
            ?.copyWith(fontSize: 17, fontWeight: FontWeight.w600),
      ),
      extensions: [p],
      pageTransitionsTheme: pageTransitions,
      visualDensity: VisualDensity.standard,
      appBarTheme: AppBarTheme(
        backgroundColor: p.paper,
        foregroundColor: p.ink,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      cardTheme: CardThemeData(
          color: p.surface,
          elevation: 0,
          margin: EdgeInsets.zero,
          shape: shape.copyWith(side: BorderSide(color: p.outline))),
      listTileTheme: ListTileThemeData(
          iconColor: p.blue,
          textColor: p.ink,
          subtitleTextStyle: TextStyle(color: p.muted, height: 1.45),
          shape: shape),
      dividerTheme: DividerThemeData(color: p.outline, space: 1),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: p.surface,
        indicatorColor: p.pinkSoft,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        height: 68,
        labelTextStyle: WidgetStateProperty.resolveWith((states) => TextStyle(
            fontSize: 12,
            fontWeight: states.contains(WidgetState.selected)
                ? FontWeight.w700
                : FontWeight.w500,
            color: states.contains(WidgetState.selected) ? p.ink : p.muted)),
        iconTheme: WidgetStateProperty.resolveWith((states) => IconThemeData(
            color: states.contains(WidgetState.selected) ? p.pink : p.muted)),
      ),
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: p.surface,
        indicatorColor: p.pinkSoft,
        selectedIconTheme: IconThemeData(color: p.pink),
        unselectedIconTheme: IconThemeData(color: p.muted),
        selectedLabelTextStyle:
            TextStyle(color: p.ink, fontWeight: FontWeight.w700),
        unselectedLabelTextStyle: TextStyle(color: p.muted),
      ),
      filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
              minimumSize: const Size(64, 44),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(FlRadius.sm)))),
      outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
              minimumSize: const Size(64, 44),
              foregroundColor: p.blue,
              side: BorderSide(color: p.outline),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(FlRadius.sm)))),
      textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(
              foregroundColor: p.blue, minimumSize: const Size(48, 44))),
      snackBarTheme: SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          backgroundColor: p.ink,
          contentTextStyle: TextStyle(color: p.paper),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(FlRadius.sm))),
      dialogTheme: DialogThemeData(
          backgroundColor: p.surface,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(FlRadius.lg))),
      popupMenuTheme: PopupMenuThemeData(
          color: p.surface,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(FlRadius.sm))),
      switchTheme: SwitchThemeData(
          thumbColor: WidgetStateProperty.resolveWith((s) =>
              s.contains(WidgetState.selected) ? p.onPink : null),
          trackColor: WidgetStateProperty.resolveWith((s) =>
              s.contains(WidgetState.selected) ? p.pink : null)),
      focusColor: p.blue.withValues(alpha: .14),
      tooltipTheme: TooltipThemeData(
          waitDuration: const Duration(milliseconds: 500),
          decoration: BoxDecoration(
              color: p.ink, borderRadius: BorderRadius.circular(6)),
          textStyle: TextStyle(color: p.paper, fontSize: 12)),
    );
  }
}
