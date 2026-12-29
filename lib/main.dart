import 'dart:io';
import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi_web/sqflite_ffi_web.dart';
import 'data/local_database.dart';
import 'firebase_web_options.dart';
import 'services/app_route_observer.dart';
import 'services/audio_capabilities.dart';
import 'services/app_volume_service.dart';
import 'services/custom_background_service.dart';
import 'widgets/click_feedback_overlay.dart';
import 'services/display_rate_service.dart';
import 'services/radio_discovery_service.dart';
import 'services/system_media_session_service.dart';
import 'services/system_tray_service.dart';
import 'theme/app_theme.dart';
import 'views/auth_gate.dart';
import 'views/music_dashboard_view.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemTrayService.instance.initialize();

  // Windows: initialize the libmpv-backed engine before the player controller
  // is built. Widget tests never run main(), so they keep using just_audio.
  if (!kIsWeb && Platform.isWindows) {
    try {
      MediaKit.ensureInitialized();
      AudioCapabilities.activateDesktopDsp();
    } catch (e) {
      debugPrint('[MusicApp] media_kit initialization failed: $e');
    }
  }

  // On desktop platforms, initialise the FFI-based SQLite implementation
  // before any database access so the native library is loaded in time.
  // On web, use sqflite_common_ffi_web with WebAssembly SQLite.
  if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  } else if (kIsWeb) {
    databaseFactory = databaseFactoryFfiWeb;
  }

  // Database/theme, audio, and Firebase setup are independent. Run them
  // together so the first frame is not held behind a long sequential chain.
  final dbAndThemeInit = () async {
    try {
      // Only open the database and create the schema before the first frame.
      // Cleanup and migrations run after launch (see _postLaunchInit).
      await LocalDatabase.instance.initialize(deferMaintenance: true);
    } catch (e) {
      debugPrint('[MusicApp] LocalDatabase initialization error: $e');
    }
    try {
      await RadioDiscoveryService.instance.loadCachedRadios();
    } catch (e) {
      debugPrint('[MusicApp] RadioDiscoveryService cache hydration error: $e');
    }
    await AppTheme.init();
  }();
  final audioInit = _initAudio();
  final firebaseInit = _initFirebase();
  await Future.wait([dbAndThemeInit, audioInit, firebaseInit]);

  runApp(const MusicApp(firebaseEnabled: true));
  WidgetsBinding.instance.addPostFrameCallback((_) {
    unawaited(_postLaunchInit());
  });
}

/// Configures the shared AudioSession BEFORE any AudioPlayer is constructed.
/// MusicPlayerController creates its AudioPlayer as a field initializer, which
/// runs ahead of the constructor body — so configuring the session inside the
/// controller left ExoPlayer without an activated session, and imported
/// Spotify tracks started muted on Android. Doing it here guarantees the
/// session is configured (and focus-requestable) before playback begins.
Future<void> _initAudio() async {
  try {
    final session = await AudioSession.instance;
    await session.configure(const AudioSessionConfiguration.music());
  } catch (e) {
    debugPrint('[MusicApp] AudioSession pre-configure failed: $e');
  }
  try {
    await JustAudioBackground.init(
      androidNotificationChannelId: 'com.music.app.channel.audio',
      androidNotificationChannelName: 'Audio Playback',
      androidNotificationOngoing: true,
    );
  } catch (e) {
    debugPrint('[MusicApp] JustAudioBackground init failed: $e');
  }
}

/// Initializes Firebase on every platform so Google OAuth can return the
/// authenticated profile. Web requires its Firebase app options at build time.
Future<void> _initFirebase() async {
  try {
    if (kIsWeb) {
      final options = firebaseWebOptionsFromEnvironment();
      if (options == null) {
        throw FirebaseException(
          plugin: 'firebase_core',
          code: 'web-config-missing',
          message:
              'Set FIREBASE_WEB_API_KEY, FIREBASE_WEB_APP_ID, '
              'FIREBASE_WEB_MESSAGING_SENDER_ID, and FIREBASE_WEB_PROJECT_ID.',
        );
      }
      await Firebase.initializeApp(options: options);
    } else if (Platform.isAndroid || Platform.isIOS) {
      await Firebase.initializeApp();
    } else if (Platform.isWindows ||
        Platform.isLinux ||
        Platform.isMacOS) {
      // Desktop has no google-services.json / plist, so options must be given
      // explicitly. Reuse the embedded web config; without this, Windows
      // Firebase stays uninitialized and playlist sync silently stays local.
      final options = firebaseWebOptionsFromEnvironment();
      if (options == null) {
        throw FirebaseException(
          plugin: 'firebase_core',
          code: 'desktop-config-missing',
          message: 'Firebase desktop options are not configured.',
        );
      }
      await Firebase.initializeApp(options: options);
    }
  } catch (e) {
    debugPrint('[MusicApp] Firebase not configured, using local auth: $e');
  }
  const emulatorHost = String.fromEnvironment('FIREBASE_EMULATOR_HOST');
  const emulatorFirestorePort = int.fromEnvironment(
    'FIREBASE_FIRESTORE_EMULATOR_PORT',
    defaultValue: 8080,
  );
  if (emulatorHost.isNotEmpty && Firebase.apps.isNotEmpty) {
    FirebaseAuth.instance.useAuthEmulator(emulatorHost, 9099);
    FirebaseFirestore.instance.useFirestoreEmulator(
      emulatorHost,
      emulatorFirestorePort,
    );
  }
}

/// Work that is not needed to show the first screen. It runs after a short
/// delay so it does not compete with the launch spinner / first dashboard
/// frame for the UI thread.
Future<void> _postLaunchInit() async {
  // Let the first screen settle before background I/O starts. Heavy work
  // here used to stutter the launch spinner animation.
  await Future<void>.delayed(const Duration(milliseconds: 1200));
  try {
    await CustomBackgroundService.instance.init();
  } catch (e) {
    debugPrint('[MusicApp] Custom background init failed: $e');
  }
  // Android: switch to the best display refresh rate only after launch.
  unawaited(DisplayRateService.instance.initialize());
  if (!kIsWeb && Platform.isWindows) {
    // Register the SMTC identity so the Windows media flyout shows
    // "Pulse Studio" (and its icon) instead of "Unknown Application".
    try {
      await SystemMediaSessionService.instance.initialize();
    } catch (e) {
      debugPrint('[MusicApp] SystemMediaSession init failed: $e');
    }
  }
  try {
    await LocalDatabase.instance.runMaintenance();
  } catch (e) {
    debugPrint('[MusicApp] LocalDatabase maintenance error: $e');
  }
}

class MusicApp extends StatelessWidget {
  const MusicApp({super.key, this.firebaseEnabled = false});

  final bool firebaseEnabled;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: AppTheme.themeModeNotifier,
      builder: (context, themeMode, _) {
        if (!kIsWeb && Platform.isWindows) {
          final dark = themeMode == ThemeMode.dark ||
              (themeMode == ThemeMode.system &&
                  WidgetsBinding.instance.platformDispatcher.platformBrightness ==
                      Brightness.dark);
          unawaited(AppVolumeService.instance.setWindowTheme(dark: dark));
        }
        return ValueListenableBuilder<Uint8List?>(
          valueListenable: CustomBackgroundService.instance.imageBytesNotifier,
          builder: (context, bgBytes, _) {
            final hasBg = bgBytes != null;
            final lightTheme = hasBg
                ? AppTheme.lightTheme.copyWith(
                    scaffoldBackgroundColor: Colors.transparent,
                  )
                : AppTheme.lightTheme;
            final darkTheme = hasBg
                ? AppTheme.darkTheme.copyWith(
                    scaffoldBackgroundColor: Colors.transparent,
                  )
                : AppTheme.darkTheme;

            return MaterialApp(
              title: 'Pulse Studio',
              debugShowCheckedModeBanner: false,
              navigatorObservers: [appRouteObserver],
              theme: lightTheme,
              darkTheme: darkTheme,
              themeMode: themeMode,
              builder: (context, child) {
                if (child == null) {
                  return const SizedBox.shrink();
                }
                return ValueListenableBuilder<bool>(
                  valueListenable: SystemTrayService.instance.windowVisible,
                  builder: (context, windowVisible, _) {
                    final interactiveChild =
                        ClickFeedbackOverlay(child: child);
                    Widget content;
                    if (bgBytes == null) {
                      content = interactiveChild;
                    } else {
                      final isDark =
                          Theme.of(context).brightness == Brightness.dark;
                      // Decode the background no larger than the viewport
                      // needs. An unbounded `Image.memory` decodes the full
                      // file resolution (and every GIF frame) into native
                      // memory.
                      final bgSize = MediaQuery.maybeSizeOf(context) ??
                          const Size(1920, 1080);
                      final bgDpr =
                          MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
                      final bgCacheWidth =
                          (bgSize.width * bgDpr).round().clamp(64, 2560);
                      final bgCacheHeight =
                          (bgSize.height * bgDpr).round().clamp(64, 2560);
                      content = Stack(
                        fit: StackFit.expand,
                        children: [
                          Image.memory(
                            bgBytes,
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                            cacheWidth: bgCacheWidth,
                            cacheHeight: bgCacheHeight,
                          ),
                          ColoredBox(
                            color: (isDark ? Colors.black : Colors.white)
                                .withValues(alpha: 0.55),
                          ),
                          interactiveChild,
                        ],
                      );
                    }
                    // While hidden to the tray, playback continues but no UI
                    // animation needs a frame.
                    return TickerMode(enabled: windowVisible, child: content);
                  },
                );
              },
              // Always go through AuthGate when enabled (local session works on every platform).
              // When disabled (e.g. in tests), mount MusicDashboardView directly.
              home: firebaseEnabled
                  ? const AuthGate()
                  : const MusicDashboardView(),
            );
          },
        );
      },
    );
  }
}
