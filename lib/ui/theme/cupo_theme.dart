import 'package:material_ui/material_ui.dart';

import '../widgets/cupo_motion.dart';

/// Unified CupO-X Obsidian Cinema design tokens and Material theme.
abstract final class CupoColors {
  static const Color canvas = Color(0xFF0A0B0E);
  static const Color surface = Color(0xFF14171F);
  static const Color surfaceElevated = Color(0xFF1C202B);
  static const Color surfaceGlass = Color(0xCC14171F);
  static const Color hairline = Color(0x17FFFFFF); // rgba(255,255,255,0.09)
  static const Color hairlineStrong = Color(0x33FFFFFF);
  static const Color red = Color(0xFFE50914);
  static const Color redHover = Color(0xFFFF1F2C);
  static const Color gold = Color(0xFFF5C518);
  static const Color textPrimary = Color(0xFFF5F6FA);
  static const Color textSecondary = Color(0xFFA0A6B5);
  static const Color textMuted = Color(0xFF6B7280);
  static const Color success = Color(0xFF22C55E);
  static const Color warning = Color(0xFFF59E0B);
}

abstract final class CupoBreakpoints {
  static const double wide = 840;

  static bool isWide(BuildContext context) =>
      MediaQuery.sizeOf(context).width >= wide;
}

abstract final class CupoTheme {
  static ThemeData build() {
    const colorScheme = ColorScheme.dark(
      primary: CupoColors.red,
      onPrimary: Colors.white,
      secondary: CupoColors.gold,
      onSecondary: Color(0xFF0A0B0E),
      surface: CupoColors.surface,
      onSurface: CupoColors.textPrimary,
      surfaceContainerHighest: CupoColors.surfaceElevated,
      outline: CupoColors.hairline,
      error: Color(0xFFEF4444),
      onError: Colors.white,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: CupoColors.canvas,
      canvasColor: CupoColors.canvas,
      cardColor: CupoColors.surface,
      dividerColor: CupoColors.hairline,
      // v1.2.7: every route animates (desktop used to hard-cut).
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: CupoPageTransitionsBuilder(),
          TargetPlatform.iOS: CupoPageTransitionsBuilder(),
          TargetPlatform.macOS: CupoPageTransitionsBuilder(),
          TargetPlatform.windows: CupoPageTransitionsBuilder(),
          TargetPlatform.linux: CupoPageTransitionsBuilder(),
          TargetPlatform.fuchsia: CupoPageTransitionsBuilder(),
        },
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: CupoColors.red,
        linearTrackColor: CupoColors.surfaceElevated,
        circularTrackColor: CupoColors.surfaceElevated,
      ),
      splashColor: Colors.white.withValues(alpha: 0.06),
      highlightColor: Colors.white.withValues(alpha: 0.04),
      focusColor: Colors.white.withValues(alpha: 0.09),
      hoverColor: Colors.white.withValues(alpha: 0.05),
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.transparent,
        foregroundColor: CupoColors.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      // v1.2.8: every dialog/sheet in the app inherits this
      // obsidian + red-accent glass style (full audit in
      // docs/DIALOG-AUDIT-v1.2.8.md); no bare Material dialogs.
      dialogTheme: DialogThemeData(
        // v1.3.3: dialogs narrow (max 360), fully opaque (no 透字).
        insetPadding: const EdgeInsets.symmetric(horizontal: 40, vertical: 32),
        constraints: const BoxConstraints(maxWidth: 360),
        backgroundColor: const Color(0xFF14171F),
        surfaceTintColor: Colors.transparent,
        barrierColor: Colors.black.withValues(alpha: 0.55),
        elevation: 24,
        shadowColor: Colors.black.withValues(alpha: 0.5),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(color: Colors.white.withValues(alpha: 0.12)),
        ),
        titleTextStyle: const TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w700,
        ),
        contentTextStyle: const TextStyle(
          color: CupoColors.textSecondary,
          fontSize: 14,
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: const Color(0xFF14171F),
        surfaceTintColor: Colors.transparent,
        elevation: 24,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: Colors.white.withValues(alpha: 0.12)),
        ),
        textStyle: const TextStyle(color: CupoColors.textPrimary, fontSize: 14),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: const Color(0xFF14171F),
        surfaceTintColor: Colors.transparent,
        modalBarrierColor: Colors.black.withValues(alpha: 0.55),
        elevation: 24,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          side: BorderSide(color: Colors.white.withValues(alpha: 0.12)),
        ),
        dragHandleColor: CupoColors.red,
        showDragHandle: true,
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: CupoColors.surfaceElevated,
        contentTextStyle: const TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 13.5,
        ),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: CupoColors.hairline),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: CupoColors.surfaceElevated,
        hintStyle: const TextStyle(color: CupoColors.textMuted, fontSize: 14),
        labelStyle: const TextStyle(
          color: CupoColors.textSecondary,
          fontSize: 13,
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: CupoColors.hairline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: CupoColors.hairline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(
            color: Colors.white.withValues(alpha: 0.92),
            width: 1.8,
          ),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style:
            FilledButton.styleFrom(
              backgroundColor: CupoColors.red,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              textStyle: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ).copyWith(
              side: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.focused)) {
                  return const BorderSide(color: Colors.white, width: 2.0);
                }
                return BorderSide.none;
              }),
              overlayColor: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.focused)) {
                  return Colors.white.withValues(alpha: 0.16);
                }
                return null;
              }),
            ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style:
            OutlinedButton.styleFrom(
              foregroundColor: CupoColors.textPrimary,
              side: const BorderSide(color: CupoColors.hairlineStrong),
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              textStyle: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ).copyWith(
              side: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.focused)) {
                  return const BorderSide(color: Colors.white, width: 2.0);
                }
                return const BorderSide(color: CupoColors.hairlineStrong);
              }),
              backgroundColor: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.focused)) {
                  return Colors.white.withValues(alpha: 0.12);
                }
                return null;
              }),
            ),
      ),
      textButtonTheme: TextButtonThemeData(
        style:
            TextButton.styleFrom(
              foregroundColor: CupoColors.textPrimary,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ).copyWith(
              side: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.focused)) {
                  return const BorderSide(color: Colors.white, width: 1.8);
                }
                return BorderSide.none;
              }),
              backgroundColor: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.focused)) {
                  return Colors.white.withValues(alpha: 0.10);
                }
                return null;
              }),
            ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return const BorderSide(color: Colors.white, width: 1.8);
            }
            return BorderSide.none;
          }),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return Colors.white.withValues(alpha: 0.12);
            }
            return null;
          }),
        ),
      ),
      // v1.3.2: selected chips red, never the gold secondary default.
      chipTheme: ChipThemeData(
        backgroundColor: CupoColors.surfaceElevated,
        selectedColor: CupoColors.red,
        checkmarkColor: Colors.white,
        labelStyle: const TextStyle(color: CupoColors.textPrimary),
        secondaryLabelStyle: const TextStyle(color: Colors.white),
        side: const BorderSide(color: CupoColors.hairlineStrong),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return Colors.white;
          return CupoColors.textSecondary;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return CupoColors.red;
          return CupoColors.surfaceElevated;
        }),
        trackOutlineColor: WidgetStateProperty.all(CupoColors.hairline),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: CupoColors.red,
        inactiveTrackColor: Colors.white.withValues(alpha: 0.22),
        thumbColor: CupoColors.red,
        overlayColor: CupoColors.red.withValues(alpha: 0.24),
        trackHeight: 3.2,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thumbColor: WidgetStateProperty.all(
          Colors.white.withValues(alpha: 0.18),
        ),
        radius: const Radius.circular(6),
        thickness: WidgetStateProperty.all(5),
      ),
      textTheme: const TextTheme(
        headlineMedium: TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 28,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.3,
        ),
        headlineSmall: TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 22,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.2,
        ),
        titleLarge: TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w700,
        ),
        titleMedium: TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
        bodyMedium: TextStyle(
          color: CupoColors.textSecondary,
          fontSize: 14,
          height: 1.5,
        ),
        bodySmall: TextStyle(color: CupoColors.textSecondary, fontSize: 12),
      ),
    );
  }
}

/// Only影视 brand mark + wordmark (`Only` + red `影视`).
class OnlyBrandMark extends StatelessWidget {
  const OnlyBrandMark({
    super.key,
    this.logoSize = 30,
    this.showWordmark = true,
    this.showLogo = true,
    this.fontSize = 18,
  });

  final double logoSize;
  final bool showWordmark;
  final bool showLogo;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showLogo)
          ClipRRect(
            borderRadius: BorderRadius.circular(logoSize * 0.24),
            child: Image.asset(
              'assets/icon-src/icon-512.png',
              width: logoSize,
              height: logoSize,
              fit: BoxFit.cover,
            ),
          ),
        if (showWordmark) ...[
          if (showLogo) const SizedBox(width: 10),
          RichText(
            text: TextSpan(
              style: TextStyle(
                fontSize: fontSize,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.4,
                color: CupoColors.textPrimary,
              ),
              children: const [
                TextSpan(
                  text: 'O',
                  style: TextStyle(color: CupoColors.red),
                ),
                TextSpan(text: 'nly'),
                TextSpan(
                  text: '影视',
                  style: TextStyle(color: CupoColors.red),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

String formatPlaybackTime(int milliseconds) {
  if (milliseconds <= 0) return '00:00';
  final totalSeconds = milliseconds ~/ 1000;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:${two(minutes)}:${two(seconds)}';
  }
  return '${two(minutes)}:${two(seconds)}';
}

String formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var val = bytes.toDouble();
  var idx = 0;
  while (val >= 1024 && idx < units.length - 1) {
    val /= 1024;
    idx++;
  }
  return '${val.toStringAsFixed(val >= 100 ? 0 : 1)} ${units[idx]}';
}
