import 'package:material_ui/material_ui.dart';
import '../data/local_database.dart';
import '../services/custom_background_service.dart';

/// App theme constants and styles for the Music Player Dashboard.
/// Designed with the Hallmark 'Atmospheric' (dark) & 'Modern Minimal' (light)
/// palette: deep obsidian / warm paper canvases, elevated tonal surfaces,
/// subtle borders, high-contrast typography, and one cohesive warm studio
/// amber signature accent.
class AppTheme {
  // ThemeMode notifier & persistence
  static final ValueNotifier<ThemeMode> themeModeNotifier =
      ValueNotifier<ThemeMode>(ThemeMode.dark);

  static ThemeMode get themeMode => themeModeNotifier.value;

  static bool isDark([BuildContext? context]) {
    if (context != null) {
      return Theme.of(context).brightness == Brightness.dark;
    }
    if (themeModeNotifier.value == ThemeMode.dark) return true;
    if (themeModeNotifier.value == ThemeMode.light) return false;
    try {
      return WidgetsBinding.instance.platformDispatcher.platformBrightness ==
          Brightness.dark;
    } catch (_) {
      return true;
    }
  }

  static Future<void> setThemeMode(ThemeMode mode, {bool save = true}) async {
    themeModeNotifier.value = mode;
    if (!save) return;
    String val = 'system';
    if (mode == ThemeMode.dark) val = 'dark';
    if (mode == ThemeMode.light) val = 'light';
    try {
      await LocalDatabase.instance.saveSetting('theme_mode', val);
    } catch (_) {}
  }

  static Future<void> init() async {
    try {
      final saved = await LocalDatabase.instance.getSetting('theme_mode');
      if (saved == 'dark') {
        themeModeNotifier.value = ThemeMode.dark;
      } else if (saved == 'light') {
        themeModeNotifier.value = ThemeMode.light;
      } else if (saved == 'system') {
        themeModeNotifier.value = ThemeMode.system;
      }
    } catch (_) {}
  }

  // Dark Palette Constants (Atmospheric — Obsidian & Warm Studio Amber)
  static const Color background = Color(0xFF0B0B0D);
  static const Color surface = Color(0xFF121216);
  static const Color cardSurface = Color(0xFF18181D);
  static const Color cardSurfaceHover = Color(0xFF202027);
  static const Color border = Color(0xFF26262E);
  static const Color borderActive = Color(0xFF383844);

  static const Color primary = Color(0xFFE6A957);
  static const Color accentSoft = Color(0xFF2B2216);
  static const Color secondary = Color(0xFF8F8F9D);
  static const Color accentPink = Color(0xFFD98C99);
  static const Color accentAmber = Color(0xFFE6A957);
  static const Color accentGreen = Color(0xFF79B892);

  static const Color textPrimary = Color(0xFFF2F1EE);
  static const Color textSecondary = Color(0xFFA3A3AF);
  static const Color textMuted = Color(0xFF6E6E7A);

  // Light Palette Constants (Modern Minimal — Warm Paper & Burnished Amber)
  static const Color lightBackground = Color(0xFFF7F6F3);
  static const Color lightSurface = Color(0xFFFFFFFF);
  static const Color lightCardSurface = Color(0xFFEFECE6);
  static const Color lightCardSurfaceHover = Color(0xFFE6E2DA);
  static const Color lightBorder = Color(0xFFDFDCD4);
  static const Color lightBorderActive = Color(0xFFC9C4B8);

  static const Color lightPrimary = Color(0xFF9A5D12);
  static const Color lightAccentSoft = Color(0xFFF5EADB);
  static const Color lightSecondary = Color(0xFF64615A);
  static const Color lightAccentPink = Color(0xFFB4435C);
  static const Color lightAccentAmber = Color(0xFF9A5D12);
  static const Color lightAccentGreen = Color(0xFF266D4A);

  static const Color lightTextPrimary = Color(0xFF171614);
  static const Color lightTextSecondary = Color(0xFF524E47);
  static const Color lightTextMuted = Color(0xFF8A857C);

  // Context-aware color resolvers
  static Color backgroundOf(BuildContext context) =>
      isDark(context) ? background : lightBackground;

  /// Page background used by top-level screens. When the user has uploaded a
  /// custom background image/animation it returns transparent so the app-wide
  /// wallpaper rendered in `main.dart` is visible behind every screen.
  static Color pageBackgroundOf(BuildContext context) {
    final base = backgroundOf(context); // registers a Theme dependency
    return CustomBackgroundService.instance.hasBackground
        ? Colors.transparent
        : base;
  }

  /// Same as [pageBackgroundOf] but for screens that use a fixed background
  /// color instead of the theme-aware one.
  static Color pageBackground(BuildContext context, Color fallback) {
    backgroundOf(context); // registers a Theme dependency
    return CustomBackgroundService.instance.hasBackground
        ? Colors.transparent
        : fallback;
  }

  /// Opacity used for the "glass" panels (sidebar, header, right panel, nav)
  /// when a custom background is active. Low enough to let the wallpaper show
  /// through, high enough to keep labels readable.
  static const double glassPanelOpacity = 0.72;

  /// Panel surface for navigation chrome (sidebar, header, bottom nav, right
  /// panel). Becomes translucent when a custom background is active so the
  /// uploaded image/animation is visible behind the whole app; otherwise it
  /// stays exactly as before.
  static Color panelSurfaceOf(BuildContext context) =>
      glassOf(context, surfaceOf(context));

  /// Wraps any solid panel/app-bar color with [glassPanelOpacity] while a
  /// custom background is active. With no background it returns [solid]
  /// unchanged, preserving the original look.
  static Color glassOf(
    BuildContext context,
    Color solid, {
    double opacity = glassPanelOpacity,
  }) {
    // Register a Theme dependency so panels repaint on theme switches.
    isDark(context);
    return CustomBackgroundService.instance.hasBackground
        ? solid.withValues(alpha: opacity)
        : solid;
  }
  static Color surfaceOf(BuildContext context) =>
      isDark(context) ? surface : lightSurface;
  static Color cardSurfaceOf(BuildContext context) =>
      isDark(context) ? cardSurface : lightCardSurface;
  static Color cardSurfaceHoverOf(BuildContext context) =>
      isDark(context) ? cardSurfaceHover : lightCardSurfaceHover;
  static Color borderOf(BuildContext context) =>
      isDark(context) ? border : lightBorder;
  static Color borderActiveOf(BuildContext context) =>
      isDark(context) ? borderActive : lightBorderActive;
  static Color textPrimaryOf(BuildContext context) =>
      isDark(context) ? textPrimary : lightTextPrimary;
  static Color textSecondaryOf(BuildContext context) =>
      isDark(context) ? textSecondary : lightTextSecondary;
  static Color textMutedOf(BuildContext context) =>
      isDark(context) ? textMuted : lightTextMuted;
  static Color primaryOf(BuildContext context) =>
      isDark(context) ? primary : lightPrimary;
  static Color onPrimaryOf(BuildContext context) =>
      isDark(context) ? background : Colors.white;
  static Color accentSoftOf(BuildContext context) =>
      isDark(context) ? accentSoft : lightAccentSoft;
  static Color accentPinkOf(BuildContext context) =>
      isDark(context) ? accentPink : lightAccentPink;
  static Color accentAmberOf(BuildContext context) =>
      isDark(context) ? accentAmber : lightAccentAmber;
  static Color accentGreenOf(BuildContext context) =>
      isDark(context) ? accentGreen : lightAccentGreen;
  static Color secondaryOf(BuildContext context) =>
      isDark(context) ? secondary : lightSecondary;

  // Skeleton / Shimmer colors
  static const Color skeletonBaseDark = Color(0xFF1C1C22);
  static const Color skeletonHighlightDark = Color(0xFF282830);
  static const Color skeletonBaseLight = Color(0xFFE6E2DA);
  static const Color skeletonHighlightLight = Color(0xFFF2EFE9);

  static Color skeletonBaseOf(BuildContext context) =>
      isDark(context) ? skeletonBaseDark : skeletonBaseLight;
  static Color skeletonHighlightOf(BuildContext context) =>
      isDark(context) ? skeletonHighlightDark : skeletonHighlightLight;

  // Gradients
  static const LinearGradient primaryGradient = LinearGradient(
    colors: [Color(0xFFE6A957), Color(0xFFC98734)],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  static const LinearGradient heroGradient = LinearGradient(
    colors: [
      Color(0xFF241B12),
      Color(0xFF151316),
      Color(0xFF0B0B0D),
    ],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  static const LinearGradient cardGlowGradient = LinearGradient(
    colors: [Color(0xFF1C1B20), Color(0xFF121216)],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  static ThemeData get darkTheme {
    return ThemeData(
      brightness: Brightness.dark,
      scaffoldBackgroundColor: background,
      primaryColor: primary,
      colorScheme: const ColorScheme.dark(
        primary: primary,
        onPrimary: background,
        secondary: secondary,
        onSecondary: textPrimary,
        surface: surface,
        onSurface: textPrimary,
      ),
      fontFamily: 'Inter',
      textTheme: const TextTheme(
        displayLarge: TextStyle(fontWeight: FontWeight.w400, letterSpacing: -1.5, color: textPrimary),
        displayMedium: TextStyle(fontWeight: FontWeight.w400, letterSpacing: -1.0, color: textPrimary),
        displaySmall: TextStyle(fontWeight: FontWeight.w500, letterSpacing: -0.5, color: textPrimary),
        headlineMedium: TextStyle(fontWeight: FontWeight.w500, letterSpacing: -0.5, color: textPrimary),
        titleLarge: TextStyle(fontWeight: FontWeight.w600, letterSpacing: -0.2, color: textPrimary),
        bodyLarge: TextStyle(fontWeight: FontWeight.w400, letterSpacing: 0, color: textPrimary),
        bodyMedium: TextStyle(fontWeight: FontWeight.w400, letterSpacing: 0, color: textSecondary),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: primary,
          foregroundColor: background,
          elevation: 0,
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
          textStyle: const TextStyle(fontWeight: FontWeight.w500, letterSpacing: -0.2),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(6),
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: textSecondary,
          textStyle: const TextStyle(fontWeight: FontWeight.w500),
        ),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.transparent,
        elevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
          color: textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.5,
        ),
      ),
      sliderTheme: const SliderThemeData(
        activeTrackColor: primary,
        inactiveTrackColor: border,
        thumbColor: primary,
        overlayColor: Color(0x26E6A957),
        trackHeight: 2,
        thumbShape: RoundSliderThumbShape(enabledThumbRadius: 5),
      ),
      cardTheme: CardThemeData(
        color: cardSurface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: border, width: 1),
        ),
      ),
      snackBarTheme: const SnackBarThemeData(
        backgroundColor: cardSurfaceHover,
        contentTextStyle: TextStyle(color: textPrimary, fontSize: 13),
        actionTextColor: primary,
      ),
      dividerColor: border,
    );
  }

  static ThemeData get lightTheme {
    return ThemeData(
      brightness: Brightness.light,
      scaffoldBackgroundColor: lightBackground,
      primaryColor: lightPrimary,
      colorScheme: const ColorScheme.light(
        primary: lightPrimary,
        onPrimary: Colors.white,
        secondary: lightSecondary,
        onSecondary: Colors.black,
        surface: lightSurface,
        onSurface: lightTextPrimary,
      ),
      fontFamily: 'Inter',
      textTheme: const TextTheme(
        displayLarge: TextStyle(fontWeight: FontWeight.w400, letterSpacing: -1.5, color: lightTextPrimary),
        displayMedium: TextStyle(fontWeight: FontWeight.w400, letterSpacing: -1.0, color: lightTextPrimary),
        displaySmall: TextStyle(fontWeight: FontWeight.w500, letterSpacing: -0.5, color: lightTextPrimary),
        headlineMedium: TextStyle(fontWeight: FontWeight.w500, letterSpacing: -0.5, color: lightTextPrimary),
        titleLarge: TextStyle(fontWeight: FontWeight.w600, letterSpacing: -0.2, color: lightTextPrimary),
        bodyLarge: TextStyle(fontWeight: FontWeight.w400, letterSpacing: 0, color: lightTextPrimary),
        bodyMedium: TextStyle(fontWeight: FontWeight.w400, letterSpacing: 0, color: lightTextSecondary),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: lightPrimary,
          foregroundColor: Colors.white,
          elevation: 0,
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
          textStyle: const TextStyle(fontWeight: FontWeight.w500, letterSpacing: -0.2),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(6),
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: lightTextSecondary,
          textStyle: const TextStyle(fontWeight: FontWeight.w500),
        ),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.transparent,
        elevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
          color: lightTextPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.5,
        ),
      ),
      sliderTheme: const SliderThemeData(
        activeTrackColor: lightPrimary,
        inactiveTrackColor: lightBorder,
        thumbColor: lightPrimary,
        overlayColor: Color(0x1F9A5D12),
        trackHeight: 2,
        thumbShape: RoundSliderThumbShape(enabledThumbRadius: 5),
      ),
      cardTheme: CardThemeData(
        color: lightCardSurface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: lightBorder, width: 1),
        ),
      ),
      dividerColor: lightBorder,
    );
  }
}
