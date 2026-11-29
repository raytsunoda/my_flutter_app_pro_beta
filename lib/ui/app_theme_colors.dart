import 'package:flutter/material.dart';

/// Preserve existing light colors and select readable colors in dark mode.
class AppThemeColors {
  AppThemeColors._();

  static bool isDark(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;

  static Color adaptive(BuildContext context, Color light, Color dark) =>
      isDark(context) ? dark : light;

  static Color primary(BuildContext context, Color light) =>
      adaptive(context, light, Theme.of(context).colorScheme.onSurface);

  static Color secondary(BuildContext context, Color light) =>
      adaptive(context, light, Theme.of(context).colorScheme.onSurfaceVariant);

  static Color surface(BuildContext context, Color light) =>
      adaptive(context, light, Theme.of(context).colorScheme.surfaceContainerLow);

  static Color border(BuildContext context, Color light) =>
      adaptive(context, light, Theme.of(context).colorScheme.outline);

  static Color tipCard(BuildContext context, int step) {
    final light = switch (step) {
      0 => Colors.red.shade100,
      1 => Colors.blue.shade100,
      2 => Colors.green.shade100,
      _ => Colors.grey.shade200,
    };
    final dark = switch (step) {
      0 => const Color(0xFF45262D),
      1 => const Color(0xFF22384D),
      2 => const Color(0xFF243E33),
      _ => Theme.of(context).colorScheme.surfaceContainerLow,
    };
    return adaptive(context, light, dark);
  }
}
