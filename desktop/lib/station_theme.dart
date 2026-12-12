import 'package:material_ui/material_ui.dart';

const stationBackground = Color(0xFF101820);
const stationSurface = Color(0xFF17232E);
const stationAccent = Color(0xFF82E9D8);
const stationMuted = Color(0xFFA4B6C7);
const stationDivider = Color(0xFF314351);

ThemeData stationTheme({bool highContrast = false}) {
  final outline = highContrast
      ? const Color(0xFFC5D4E0)
      : const Color(0xFF6B8194);
  final foreground = highContrast ? Colors.white : const Color(0xFFF1F6FA);
  final accent = highContrast ? const Color(0xFFAAFCEE) : stationAccent;
  final scheme =
      ColorScheme.fromSeed(
        seedColor: stationAccent,
        brightness: Brightness.dark,
        contrastLevel: highContrast ? 1 : 0,
      ).copyWith(
        primary: accent,
        onPrimary: stationBackground,
        surface: stationSurface,
        onSurface: foreground,
        onSurfaceVariant: highContrast ? foreground : stationMuted,
        outline: outline,
        outlineVariant: highContrast ? outline : stationDivider,
      );
  final theme = ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    fontFamily: 'Inter',
    scaffoldBackgroundColor: stationBackground,
    dividerColor: highContrast ? outline : stationDivider,
    focusColor: accent.withValues(alpha: highContrast ? .52 : .25),
    inputDecorationTheme: InputDecorationTheme(
      border: const OutlineInputBorder(),
      enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: outline)),
      focusedBorder: OutlineInputBorder(
        borderSide: BorderSide(color: accent, width: 2),
      ),
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    ),
  );
  final text = theme.textTheme;
  final focusBorder = WidgetStateBorderSide.resolveWith(
    (states) => states.contains(WidgetState.focused)
        ? BorderSide(color: accent, width: 2)
        : null,
  );
  return theme.copyWith(
    textTheme: text.copyWith(
      headlineSmall: text.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
      titleLarge: text.titleLarge?.copyWith(fontWeight: FontWeight.w700),
      titleMedium: text.titleMedium?.copyWith(fontWeight: FontWeight.w600),
      bodyMedium: text.bodyMedium?.copyWith(height: 1.38),
      bodySmall: text.bodySmall?.copyWith(fontSize: 12, height: 1.35),
      labelLarge: text.labelLarge?.copyWith(fontWeight: FontWeight.w600),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(side: focusBorder),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ButtonStyle(side: focusBorder),
    ),
    textButtonTheme: TextButtonThemeData(style: ButtonStyle(side: focusBorder)),
  );
}
