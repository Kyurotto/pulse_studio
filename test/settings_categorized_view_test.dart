import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
import 'package:music/services/audio_capabilities.dart';
import 'package:music/services/custom_background_service.dart';
import 'package:music/theme/app_theme.dart';
import 'package:music/views/settings_view.dart';

void main() {
  testWidgets(
    'SettingsView renders 6 Spotify-style categories and excludes unwanted sections',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(380, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      final controller = MusicPlayerController();

      await tester.pumpWidget(
        MaterialApp(home: SettingsView(controller: controller)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // 1. Verify Top Bar
      expect(find.text('Settings'), findsOneWidget);
      expect(find.byIcon(Icons.search_rounded), findsOneWidget);

      // 2. Verify the 6 Included Categories exist
      expect(find.text('Account'), findsOneWidget);
      expect(find.text('Content and display'), findsOneWidget);
      expect(find.text('Playback'), findsOneWidget);
      expect(find.text('Data-saving and offline'), findsOneWidget);
      expect(find.text('Apps and devices'), findsOneWidget);
      expect(find.text('Media quality'), findsOneWidget);

      // 3. Verify Subtitles
      expect(find.text('Username • Close account'), findsOneWidget);
      expect(
        find.text('Reduce animations • Canvas • Allow explicit content'),
        findsOneWidget,
      );
      expect(
        find.text('Gapless playback • Autoplay • Equalizer'),
        findsOneWidget,
      );
      expect(find.text('Data saver mode • Download network'), findsOneWidget);
      expect(
        find.text('Device management • Local audio files'),
        findsOneWidget,
      );
      expect(
        find.text('Wi-Fi streaming quality • Audio download quality'),
        findsOneWidget,
      );

      // 4. Verify Excluded Categories are NOT present
      expect(find.text('Advertising'), findsNothing);
      expect(find.text('About and support'), findsNothing);
      expect(find.text('Notifications'), findsNothing);
      expect(find.text('Privacy and social'), findsNothing);
      expect(find.text('Go Premium'), findsNothing);
      expect(find.text('Free account'), findsNothing);

      // 5. Open Content and display category
      await tester.tap(find.text('Content and display'));
      await tester.pumpAndSettle();

      // Verify Reduce animations switch is present
      expect(find.text('Reduce animations'), findsOneWidget);
      expect(find.text('Canvas'), findsOneWidget);
      expect(find.text('Allow explicit content'), findsOneWidget);
      expect(find.text('Show lyrics automatically'), findsOneWidget);

      // Verify toggling Reduce animations
      expect(controller.reduceAnimations, isFalse);
      final reduceAnimSwitch = find.ancestor(
        of: find.text('Reduce animations'),
        matching: find.byType(SwitchListTile),
      );
      expect(reduceAnimSwitch, findsOneWidget);
      await tester.tap(reduceAnimSwitch);
      await tester.pumpAndSettle();

      expect(controller.reduceAnimations, isTrue);

      // Pop subpage back to main settings
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();

      // 6. Test Search Bar
      final searchIcon = find.byIcon(Icons.search_rounded);
      expect(searchIcon, findsOneWidget);
      await tester.tap(searchIcon);
      await tester.pumpAndSettle();

      // Enter search query "animations"
      await tester.enterText(find.byType(TextField), 'animations');
      await tester.pumpAndSettle();

      // Verify that Reduce animations appears in search results
      expect(find.text('Reduce animations'), findsOneWidget);

      // Clean up controller
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets(
        'Settings category surfaces stay readable over uploaded images on ${platform.name} in ${brightness.name} mode',
        (WidgetTester tester) async {
          debugDefaultTargetPlatformOverride = platform;
          final isPhone = platform == TargetPlatform.android;
          tester.view.physicalSize = isPhone
              ? const Size(390, 844)
              : const Size(1200, 900);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            debugDefaultTargetPlatformOverride = null;
            tester.view.resetPhysicalSize();
            CustomBackgroundService.instance.imageBytesNotifier.value = null;
          });

          final backgroundNotifier =
              CustomBackgroundService.instance.imageBytesNotifier;
          backgroundNotifier.value = null;
          final controller = MusicPlayerController();

          await tester.pumpWidget(
            MaterialApp(
              theme: brightness == Brightness.light
                  ? ThemeData.light()
                  : ThemeData.dark(),
              home: SettingsView(controller: controller),
            ),
          );
          await tester.pumpAndSettle();

          final initialScaffold = tester.widget<Scaffold>(
            find.byType(Scaffold).first,
          );
          expect(
            initialScaffold.backgroundColor,
            brightness == Brightness.light
                ? AppTheme.lightBackground
                : AppTheme.background,
          );

          backgroundNotifier.value = Uint8List.fromList([0]);
          await tester.pumpAndSettle();

          final settingsScaffold = tester.widget<Scaffold>(
            find.byType(Scaffold).first,
          );
          final expectedSurface =
              (brightness == Brightness.light
                      ? AppTheme.lightSurface
                      : AppTheme.surface)
                  .withValues(alpha: AppTheme.glassPanelOpacity);
          expect(settingsScaffold.backgroundColor, expectedSurface);
          expect(
            tester.widget<AppBar>(find.byType(AppBar).first).backgroundColor,
            expectedSurface,
          );

          final imageOverlay = brightness == Brightness.light
              ? Color.alphaBlend(
                  Colors.white.withValues(alpha: 0.55),
                  Colors.black,
                )
              : Color.alphaBlend(
                  Colors.black.withValues(alpha: 0.55),
                  Colors.white,
                );
          final visibleSurface = Color.alphaBlend(
            expectedSurface,
            imageOverlay,
          );
          for (final title in [
            'Account',
            'Content and display',
            'Playback',
            'Data-saving and offline',
            'Apps and devices',
            'Media quality',
          ]) {
            final titleWidget = tester.widget<Text>(find.text(title));
            final foreground = titleWidget.style!.color!;
            final lighter =
                foreground.computeLuminance() >
                    visibleSurface.computeLuminance()
                ? foreground.computeLuminance()
                : visibleSurface.computeLuminance();
            final darker =
                foreground.computeLuminance() >
                    visibleSurface.computeLuminance()
                ? visibleSurface.computeLuminance()
                : foreground.computeLuminance();
            expect(
              (lighter + 0.05) / (darker + 0.05),
              greaterThanOrEqualTo(4.5),
              reason: '$title should remain readable over the uploaded image.',
            );
          }

          await tester.tap(find.text('Content and display'));
          await tester.pumpAndSettle();
          expect(find.text('Display & Animations'), findsOneWidget);
          expect(
            tester.widget<Scaffold>(find.byType(Scaffold).last).backgroundColor,
            expectedSurface,
          );

          await tester.pumpWidget(const SizedBox());
          await tester.pump();
          controller.dispose();
        },
      );
    }
  }

  testWidgets(
    'Settings keep the existing transparent background on unsupported platforms',
    (WidgetTester tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        CustomBackgroundService.instance.imageBytesNotifier.value = null;
      });

      CustomBackgroundService.instance.imageBytesNotifier.value =
          Uint8List.fromList([0]);
      final controller = MusicPlayerController();

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(),
          home: SettingsView(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        tester.widget<Scaffold>(find.byType(Scaffold).first).backgroundColor,
        Colors.transparent,
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'SettingsView navigates to Account, Playback, Data-saving, and Media quality subpages',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(380, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      LocalDatabase.debugGetAllSettingsOverride = () async => {};
      LocalDatabase.debugSaveSettingOverride = (key, value) async {};
      addTearDown(() {
        LocalDatabase.debugGetAllSettingsOverride = null;
        LocalDatabase.debugSaveSettingOverride = null;
      });

      final controller = MusicPlayerController();

      await tester.pumpWidget(
        MaterialApp(home: SettingsView(controller: controller)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Test Account subpage
      await tester.tap(find.text('Account'));
      await tester.pumpAndSettle();
      expect(find.text('Log out'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();

      // Test Playback subpage
      await tester.tap(find.text('Playback'));
      await tester.pumpAndSettle();
      expect(find.text('Crossfade'), findsOneWidget);
      expect(find.text('Gapless Playback'), findsOneWidget);
      expect(find.text('Equalizer'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();

      // Test Data-saving subpage
      await tester.tap(find.text('Data-saving and offline'));
      await tester.pumpAndSettle();
      expect(find.text('Data Saver Mode'), findsOneWidget);
      expect(find.text('Download network'), findsOneWidget);
      expect(find.text('Local audio files'), findsNothing);
      expect(find.text('Storage breakdown'), findsOneWidget);
      expect(find.text('Cache limit'), findsOneWidget);
      expect(find.text('Clear cache'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();

      // Test Apps and devices subpage
      await tester.tap(find.text('Apps and devices'));
      await tester.pumpAndSettle();
      expect(find.text('Device management'), findsOneWidget);
      expect(find.text('Spotify Connect control'), findsOneWidget);
      expect(
        find.text(
          'Lets nearby devices on your local Wi-Fi or ethernet control playback here, and lets this device control them.',
        ),
        findsOneWidget,
      );
      expect(find.text('Local device visibility'), findsOneWidget);
      expect(
        find.text(
          'Advertises this device on your local Wi-Fi or ethernet so nearby devices can find it.',
        ),
        findsOneWidget,
      );
      expect(find.text('Local audio files'), findsOneWidget);
      expect(
        find.text('Lets you add tracks from this device to Your Library.'),
        findsOneWidget,
      );
      final spotifyConnectSwitch = tester.widget<SwitchListTile>(
        find.ancestor(
          of: find.text('Spotify Connect control'),
          matching: find.byType(SwitchListTile),
        ),
      );
      expect(spotifyConnectSwitch.value, isTrue);
      final localDeviceSwitch = tester.widget<SwitchListTile>(
        find.ancestor(
          of: find.text('Local device visibility'),
          matching: find.byType(SwitchListTile),
        ),
      );
      expect(localDeviceSwitch.value, isFalse);
      final localAudioSwitch = tester.widget<SwitchListTile>(
        find.ancestor(
          of: find.text('Local audio files'),
          matching: find.byType(SwitchListTile),
        ),
      );
      expect(localAudioSwitch.value, isTrue);
      await tester.tap(find.text('Local device visibility'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<SwitchListTile>(
              find.ancestor(
                of: find.text('Local device visibility'),
                matching: find.byType(SwitchListTile),
              ),
            )
            .value,
        isTrue,
      );
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();

      // Test Media quality subpage
      await tester.tap(find.text('Media quality'));
      await tester.pumpAndSettle();
      expect(find.text('Wi-Fi streaming quality'), findsOneWidget);
      expect(find.text('Audio download quality'), findsOneWidget);

      // Clean up
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'Settings subviews use black text, subtle borders, and black sliders in Light Mode',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      final controller = MusicPlayerController();

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(),
          home: SettingsView(controller: controller),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // 1. Account category in light mode
      await tester.tap(find.text('Account'));
      await tester.pumpAndSettle();

      if (kIsWeb || AudioCapabilities.isWindows || AudioCapabilities.isMobile) {
        final logoutLabel = tester.widget<Text>(find.text('Log out'));
        final logoutButton = tester.widget<OutlinedButton>(
          find.ancestor(
            of: find.text('Log out'),
            matching: find.byType(OutlinedButton),
          ),
        );
        final backgroundColor = logoutButton.style?.backgroundColor?.resolve(
          {},
        );
        expect(backgroundColor, AppTheme.lightCardSurface);

        final background = backgroundColor!.computeLuminance();
        final foreground = logoutLabel.style!.color!.computeLuminance();
        final lighter = foreground > background ? foreground : background;
        final darker = foreground > background ? background : foreground;

        expect((lighter + 0.05) / (darker + 0.05), greaterThanOrEqualTo(4.5));
      }

      // Verify "Edit" button pill has black text and black icon
      final editText = tester.widget<Text>(find.text('Edit'));
      expect(editText.style?.color, AppTheme.lightTextPrimary);

      expect(find.byIcon(Icons.edit_rounded), findsWidgets);

      // Verify profile card text has dark/black text
      final profileName = tester.widget<Text>(find.text('Guest'));
      expect(profileName.style?.color, AppTheme.lightTextPrimary);

      // Back to main settings
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();

      // 2. Playback category in light mode
      await tester.tap(find.text('Playback'));
      await tester.pumpAndSettle();

      // Verify Crossfade label is dark
      final crossfadeLabel = tester.widget<Text>(find.text('Crossfade'));
      expect(crossfadeLabel.style?.color, AppTheme.lightTextPrimary);

      // Verify Slider activeTrackColor and thumbColor are black/dark in light mode
      final sliderThemeFinder = find.byType(SliderTheme).first;
      final sliderTheme = tester.widget<SliderTheme>(sliderThemeFinder);
      expect(sliderTheme.data.activeTrackColor, AppTheme.lightPrimary);
      expect(sliderTheme.data.thumbColor, AppTheme.lightPrimary);

      // Verify Equalizer row reflects what the current platform can actually do.
      final eqSupported = AudioCapabilities.supportsEqualizer;
      final eqRowTile = tester.widget<ListTile>(
        find.widgetWithText(ListTile, 'Equalizer'),
      );
      if (eqSupported) {
        expect(eqRowTile.trailing, isA<Switch>());
      } else {
        final eqIcon = eqRowTile.trailing! as Icon;
        expect(eqIcon.icon, Icons.lock_outline_rounded);
        expect(eqIcon.color, AppTheme.lightTextMuted);
      }

      final eqTitle = tester.widget<Text>(find.text('Equalizer'));
      expect(
        eqTitle.style?.color,
        eqSupported ? AppTheme.lightTextPrimary : AppTheme.lightTextMuted,
      );

      // Back to main settings
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();

      // 3. Data-saving category in light mode
      await tester.tap(find.text('Data-saving and offline'));
      await tester.pumpAndSettle();

      final cacheTitle = tester.widget<Text>(find.text('Storage breakdown'));
      expect(cacheTitle.style?.color, AppTheme.lightTextPrimary);

      // Back to main settings
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();

      // 4. Media quality category in light mode
      await tester.tap(find.text('Media quality'));
      await tester.pumpAndSettle();

      final wifiTitle = tester.widget<Text>(
        find.text('Wi-Fi streaming quality'),
      );
      expect(wifiTitle.style?.color, AppTheme.lightTextPrimary);

      final dlTitle = tester.widget<Text>(find.text('Audio download quality'));
      expect(dlTitle.style?.color, AppTheme.lightTextPrimary);

      // Clean up
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'SettingsView marks controls the current audio engine cannot honour',
    (WidgetTester tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      final controller = MusicPlayerController();

      await tester.pumpWidget(
        MaterialApp(home: SettingsView(controller: controller)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.text('Playback'));
      await tester.pumpAndSettle();

      if (AudioCapabilities.supportsEqualizer) {
        final eqTile = tester.widget<ListTile>(
          find.widgetWithText(ListTile, 'Equalizer'),
        );
        // The row no longer opens a page: presets are picked from the inline
        // dropdown on the graph card that sits right below it.
        expect(eqTile.onTap, isNull);
        expect(eqTile.trailing, isA<Switch>());
        expect(find.byTooltip('Choose an equalizer preset'), findsOneWidget);
      } else {
        final eqTile = tester.widget<ListTile>(
          find.widgetWithText(ListTile, 'Equalizer'),
        );
        expect(eqTile.onTap, isNull);
        expect(find.byIcon(Icons.lock_outline_rounded), findsOneWidget);
      }

      if (AudioCapabilities.supportsLoudnessNormalization) {
        final normalize = tester.widget<SwitchListTile>(
          find.widgetWithText(SwitchListTile, 'Normalize Volume'),
        );
        expect(normalize.onChanged, isNotNull);
      } else {
        final normalize = tester.widget<SwitchListTile>(
          find.widgetWithText(SwitchListTile, 'Normalize Volume'),
        );
        expect(normalize.onChanged, isNull);
        expect(normalize.value, isFalse);
      }

      if (AudioCapabilities.supportsMonoAudio) {
        final mono = tester.widget<SwitchListTile>(
          find.widgetWithText(SwitchListTile, 'Mono Audio'),
        );
        expect(mono.onChanged, isNotNull);
      } else {
        final mono = tester.widget<SwitchListTile>(
          find.widgetWithText(SwitchListTile, 'Mono Audio'),
        );
        expect(mono.onChanged, isNull);
      }

      // The crossfade slider only works while Automix is enabled; turning
      // Automix off must visibly disable it instead of silently ignoring it.
      await tester.tap(find.widgetWithText(SwitchListTile, 'Automix'));
      await tester.pumpAndSettle();

      final slider = tester.widget<Slider>(find.byType(Slider).first);
      expect(slider.onChanged, isNull);
      expect(find.text('Turn on Automix to use crossfade'), findsOneWidget);

      // Data-saving page: cellular-only controls are disabled on desktop.
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Data-saving and offline'));
      await tester.pumpAndSettle();

      final downloadTile = tester.widget<ListTile>(
        find.widgetWithText(ListTile, 'Download network'),
      );
      if (!AudioCapabilities.supportsCellularDataPolicy) {
        expect(downloadTile.onTap, isNull);
        expect(
          find.textContaining('Only applies where a cellular connection'),
          findsOneWidget,
        );
      } else {
        expect(downloadTile.onTap, isNotNull);
        expect(
          find.textContaining('Network only · Wi-Fi and ethernet'),
          findsOneWidget,
        );
      }

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets('SettingsView keeps playback caching automatic on Windows', (
    WidgetTester tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final controller = MusicPlayerController();

    await tester.pumpWidget(
      MaterialApp(home: SettingsView(controller: controller)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Data-saving and offline'));
    await tester.pumpAndSettle();

    expect(find.text('Cache played songs'), findsNothing);
    expect(controller.autoCachePlayedSongs, isTrue);
    expect(find.text('Storage breakdown'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });

  testWidgets('SettingsView hides the playback-cache switch on Android', (
    WidgetTester tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final controller = MusicPlayerController();

    await tester.pumpWidget(
      MaterialApp(home: SettingsView(controller: controller)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Data-saving and offline'));
    await tester.pumpAndSettle();

    expect(find.text('Cache played songs'), findsNothing);
    expect(controller.autoCachePlayedSongs, isTrue);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });

  testWidgets('Storage breakdown lists downloads and cache apart', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    LocalDatabase.debugStorageUsageOverride = () async =>
        const LocalAudioStorageUsage(
          downloadBytes: 2 * 1024 * 1024 * 1024,
          cacheBytes: 3 * 1024 * 1024,
        );
    addTearDown(() => LocalDatabase.debugStorageUsageOverride = null);

    final controller = MusicPlayerController();

    await tester.pumpWidget(
      MaterialApp(home: SettingsView(controller: controller)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.text('Data-saving and offline'));
    await tester.pumpAndSettle();

    // Downloads and cache get their own breakdown rows instead of inflating
    // the playback-cache number.
    expect(find.text('Downloads'), findsOneWidget);
    expect(find.text('Cache'), findsOneWidget);
    expect(find.text('3.0 MB'), findsOneWidget);
    expect(find.text('2.0 GB'), findsOneWidget);
    expect(find.text('Recommended: 8.0 GB'), findsOneWidget);
    expect(find.text('50 GB'), findsOneWidget);
    expect(find.text('Clear'), findsOneWidget);
    expect(
      find.text(
        "Free up space by clearing your data. (Your downloads won't be removed.)",
      ),
      findsOneWidget,
    );

    // The cache limit row shows the chosen step and the slider changes it.
    expect(find.text('8.0 GB'), findsOneWidget);
    await tester.drag(find.byType(Slider), const Offset(-400, 0));
    await tester.pumpAndSettle();
    expect(find.text('8.0 GB'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });

  testWidgets(
    'Desktop two-pane layout renders nav + embedded panes on Windows >= 750px',
    (WidgetTester tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      tester.view.physicalSize = const Size(1000, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      final controller = MusicPlayerController();

      await tester.pumpWidget(
        MaterialApp(home: SettingsView(controller: controller)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Two-pane layout has a VerticalDivider and defaults to Account pane.
      expect(find.byType(VerticalDivider), findsOneWidget);
      expect(find.text('Account'), findsOneWidget);
      expect(find.text('Content and display'), findsOneWidget);
      expect(find.text('Playback'), findsOneWidget);
      expect(find.text('Data-saving and offline'), findsOneWidget);
      expect(find.text('Apps and devices'), findsOneWidget);
      expect(find.text('Media quality'), findsOneWidget);
      expect(find.text('Log out'), findsOneWidget);

      // Switching categories updates the right pane inline without pushing.
      await tester.tap(find.text('Content and display'));
      await tester.pumpAndSettle();
      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Reduce animations'), findsOneWidget);
      expect(find.text('Log out'), findsNothing);

      final reduceAnimSwitch = find.ancestor(
        of: find.text('Reduce animations'),
        matching: find.byType(SwitchListTile),
      );
      await tester.tap(reduceAnimSwitch);
      await tester.pumpAndSettle();
      expect(controller.reduceAnimations, isTrue);

      await tester.tap(find.text('Playback'));
      await tester.pumpAndSettle();
      expect(find.text('Crossfade'), findsOneWidget);
      expect(find.text('Equalizer'), findsOneWidget);

      await tester.tap(find.text('Data-saving and offline'));
      await tester.pumpAndSettle();
      expect(find.text('Data Saver Mode'), findsOneWidget);

      await tester.tap(find.text('Apps and devices'));
      await tester.pumpAndSettle();
      expect(find.text('Device management'), findsOneWidget);
      expect(find.text('Spotify Connect control'), findsOneWidget);
      expect(find.text('Local device visibility'), findsOneWidget);
      expect(find.text('Local audio files'), findsOneWidget);

      await tester.tap(find.text('Media quality'));
      await tester.pumpAndSettle();
      expect(find.text('Wi-Fi streaming quality'), findsOneWidget);
      expect(find.text('Audio download quality'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'Desktop search selects target category and scrolls to the tapped item',
    (WidgetTester tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      tester.view.physicalSize = const Size(1000, 480);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      final controller = MusicPlayerController();

      await tester.pumpWidget(
        MaterialApp(home: SettingsView(controller: controller)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Open search and look up Equalizer (near the bottom of Playback pane).
      await tester.tap(find.byIcon(Icons.search_rounded));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'equalizer');
      await tester.pumpAndSettle();

      expect(find.text('Equalizer'), findsOneWidget);
      await tester.tap(find.text('Equalizer'));
      await tester.pumpAndSettle();

      // Search closes, Playback pane is shown, and Equalizer is scrolled into view.
      expect(find.byType(TextField), findsNothing);
      expect(find.text('Crossfade'), findsOneWidget);
      expect(find.text('Equalizer'), findsOneWidget);
      final eqBox = tester.getRect(find.text('Equalizer'));
      expect(eqBox.bottom, lessThanOrEqualTo(480));

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'Two-pane layout stays disabled on narrow Windows, mobile, and non-Windows desktop',
    (WidgetTester tester) async {
      final controller = MusicPlayerController();

      // 1. Narrow Windows (< 750px) keeps stacked layout.
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      tester.view.physicalSize = const Size(700, 800);
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(
        MaterialApp(home: SettingsView(controller: controller)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(VerticalDivider), findsNothing);
      expect(find.text('Log out'), findsNothing);

      // 2. Wide Android keeps stacked layout.
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      tester.view.physicalSize = const Size(1000, 800);
      await tester.pumpWidget(
        MaterialApp(home: SettingsView(controller: controller)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(VerticalDivider), findsNothing);
      expect(find.text('Log out'), findsNothing);

      // 3. Wide Linux stays untouched (stacked layout).
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      await tester.pumpWidget(
        MaterialApp(home: SettingsView(controller: controller)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(VerticalDivider), findsNothing);
      expect(find.text('Log out'), findsNothing);

      debugDefaultTargetPlatformOverride = null;
      tester.view.resetPhysicalSize();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'Desktop guest mode defaults to Content and display and gates Account tab',
    (WidgetTester tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      tester.view.physicalSize = const Size(1000, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      final controller = MusicPlayerController();

      await tester.pumpWidget(
        MaterialApp(
          home: SettingsView(controller: controller, guestMode: true),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byType(VerticalDivider), findsOneWidget);
      expect(find.text('Theme'), findsOneWidget);
      expect(find.text('Sign in to manage your account'), findsOneWidget);

      await tester.tap(find.text('Account'));
      await tester.pumpAndSettle();
      expect(find.text('Sign in required'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'Two-pane desktop places Settings in left sidebar and removes it from AppBar',
    (WidgetTester tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      tester.view.physicalSize = const Size(1000, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      final controller = MusicPlayerController();

      await tester.pumpWidget(
        MaterialApp(home: SettingsView(controller: controller)),
      );
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Settings'),
        ),
        findsNothing,
      );
      final settingsFinder = find.text('Settings');
      expect(settingsFinder, findsOneWidget);
      final dividerRect = tester.getRect(find.byType(VerticalDivider));
      final settingsRect = tester.getRect(settingsFinder);
      expect(settingsRect.right, lessThan(dividerRect.left));

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets('Phone single-pane keeps Settings left-aligned in AppBar', (
    WidgetTester tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    final controller = MusicPlayerController();

    await tester.pumpWidget(
      MaterialApp(home: SettingsView(controller: controller)),
    );
    await tester.pumpAndSettle();

    final appBar = tester.widget<AppBar>(find.byType(AppBar));
    expect(appBar.centerTitle, isFalse);
    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text('Settings')),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });

  testWidgets(
    'Settings surfaces show the custom wallpaper on phone and desktop',
    (WidgetTester tester) async {
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        CustomBackgroundService.instance.imageBytesNotifier.value = null;
      });

      final controller = MusicPlayerController();
      CustomBackgroundService.instance.imageBytesNotifier.value =
          Uint8List.fromList([0]);
      final expectedSurface = AppTheme.surface.withValues(
        alpha: AppTheme.glassPanelOpacity,
      );

      // Phone single-pane: page + app bar are translucent over the wallpaper.
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: SettingsView(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        tester.widget<Scaffold>(find.byType(Scaffold).first).backgroundColor,
        expectedSurface,
      );
      expect(
        tester.widget<AppBar>(find.byType(AppBar).first).backgroundColor,
        expectedSurface,
      );

      await tester.tap(find.text('Content and display'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Scaffold>(find.byType(Scaffold).last).backgroundColor,
        expectedSurface,
      );

      // Windows two-pane: the right content pane sits on the same surface.
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      tester.view.physicalSize = const Size(1000, 800);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: SettingsView(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Content and display'), findsWidgets);
      expect(
        tester.widget<Scaffold>(find.byType(Scaffold).first).backgroundColor,
        expectedSurface,
      );

      debugDefaultTargetPlatformOverride = null;
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );
}
