import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/models/song_model.dart';
import 'package:music/theme/app_theme.dart';
import 'package:music/views/playlist_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Auto-refresh and Full Track indicator tests', () {
    test('Song.isFullTrack properly reports true when hasAudio and not preview', () {
      final locatingSong = Song(
        id: 'spotify-1',
        title: 'Locating Song',
        artist: 'Artist A',
        album: 'Album A',
        duration: const Duration(minutes: 3),
        genre: 'Pop',
        imageUrl: '',
        gradientColors: const [],
        plays: '10K',
        lyrics: const [],
        audioUrl: '', // No audio yet
        isPreview: false,
      );
      expect(locatingSong.hasAudio, isFalse);
      expect(locatingSong.isFullTrack, isFalse);

      final previewSong = Song(
        id: 'spotify-2',
        title: 'Preview Song',
        artist: 'Artist B',
        album: 'Album B',
        duration: const Duration(minutes: 3),
        genre: 'Pop',
        imageUrl: '',
        gradientColors: const [],
        plays: '10K',
        lyrics: const [],
        audioUrl: 'https://cdn.example.com/audio.mp3',
        isPreview: true,
      );
      expect(previewSong.hasAudio, isTrue);
      expect(previewSong.isFullTrack, isFalse);

      final fullSong = Song(
        id: 'spotify-3',
        title: 'Full Track Song',
        artist: 'Artist C',
        album: 'Album C',
        duration: const Duration(minutes: 3),
        genre: 'Pop',
        imageUrl: '',
        gradientColors: const [],
        plays: '10K',
        lyrics: const [],
        audioUrl: 'https://cdn.example.com/audio.mp3',
        isPreview: false,
      );
      expect(fullSong.hasAudio, isTrue);
      expect(fullSong.isFullTrack, isTrue);
    });

    test('MusicPlayerController locatingStatusVersion increments on bump', () {
      final controller = MusicPlayerController();
      final initialVersion = controller.locatingStatusVersion;
      var notified = false;
      controller.addListener(() {
        notified = true;
      });

      controller.bumpLocatingVersion();
      expect(controller.locatingStatusVersion, equals(initialVersion + 1));
      expect(notified, isTrue);
      controller.dispose();
    });
  });

  group('YouTube Music PlaylistScreen Widget Tests', () {
    testWidgets('Renders YouTube Music playlist UI elements correctly', (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = MusicPlayerController();

      final testSongs = <Song>[
        Song(
          id: 'test-1',
          title: 'Acoustic Morning',
          artist: 'Acoustic Vibe',
          album: 'Sunrise',
          duration: const Duration(minutes: 3, seconds: 20),
          genre: 'Acoustic',
          imageUrl: '',
          gradientColors: const [Colors.orange, Colors.deepOrange],
          plays: '50K',
          lyrics: const ['Line 1'],
          audioUrl: 'assets/audio/acoustic.mp3',
          isPreview: false,
        ),
        Song(
          id: 'test-2',
          title: 'Locating Track',
          artist: 'Night Owl',
          album: 'Midnight',
          duration: const Duration(minutes: 2, seconds: 45),
          genre: 'Lo-Fi',
          imageUrl: '',
          gradientColors: const [Colors.indigo, Colors.blueGrey],
          plays: '12K',
          lyrics: const [],
          audioUrl: '', // locating
          isPreview: false,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: PlaylistScreen(
            title: 'Pang relax',
            subtitle: 'Curated relaxing tunes for chill vibes',
            creatorName: 'YouTube Music',
            songs: testSongs,
            controller: controller,
          ),
        ),
      );

      // Verify Title & Creator
      expect(find.text('Pang relax'), findsOneWidget);
      expect(find.text('YouTube Music'), findsOneWidget);
      expect(find.text('• Playlist'), findsOneWidget);

      // Verify Cast action in transparent Top App Bar
      expect(find.byIcon(Icons.cast), findsOneWidget);
      expect(find.byIcon(Icons.arrow_back), findsOneWidget);

      // Verify 2x2 Collage, circular Play button, and sticky mini-player play button exist
      expect(find.byIcon(Icons.play_arrow_rounded), findsAtLeastNWidgets(1));
      expect(find.byIcon(Icons.download_outlined), findsAtLeastNWidgets(1));
      expect(find.byIcon(Icons.share_outlined), findsOneWidget);
      expect(find.byIcon(Icons.bookmark_border_rounded), findsOneWidget);

      // Verify Songs list items
      expect(find.text('Acoustic Morning'), findsOneWidget);
      expect(find.text('Locating Track'), findsOneWidget);
      expect(find.text('FULL TRACK'), findsOneWidget);
      expect(find.text('LOCATING'), findsOneWidget);

      // Verify Bottom Navigation items: Home and Library
      expect(find.text('Home'), findsOneWidget);
      expect(find.text('Samples'), findsNothing);
      expect(find.text('Explore'), findsNothing);
      expect(find.text('Library'), findsOneWidget);

      controller.dispose();
    });

    testWidgets('Individual song tiles render download buttons and options in PlaylistScreen', (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = MusicPlayerController();
      final testSongs = <Song>[
        Song(
          id: 'song-dl-1',
          title: 'Downloadable Song 1',
          artist: 'Artist 1',
          album: 'Album 1',
          duration: const Duration(minutes: 3),
          genre: 'Pop',
          imageUrl: '',
          gradientColors: const [],
          plays: '10K',
          lyrics: const [],
          audioUrl: 'https://example.com/song1.mp3',
          isPreview: false,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: PlaylistScreen(
            title: 'Test Playlist',
            songs: testSongs,
            controller: controller,
          ),
        ),
      );

      // Verify download icon on individual tile and header
      expect(find.byTooltip('Download song'), findsOneWidget);
      expect(find.byTooltip('Download all'), findsOneWidget);

      controller.dispose();
    });

    testWidgets('Owned library playlist shows filled Saved in library bookmark', (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = MusicPlayerController();
      expect(controller.createPlaylist('Saved Mix'), isTrue);
      final savedPlaylist = controller.libraryPlaylists.firstWhere(
        (p) => p.title == 'Saved Mix',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: PlaylistScreen(
            playlist: savedPlaylist,
            controller: controller,
          ),
        ),
      );

      expect(find.byIcon(Icons.bookmark_rounded), findsOneWidget);
      expect(find.byTooltip('Saved in library'), findsOneWidget);
      expect(find.byIcon(Icons.bookmark_border_rounded), findsNothing);

      controller.dispose();
    });

    testWidgets('Saved in library SnackBar stays legible in dark and light themes', (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      for (final entry in [
        ('dark', AppTheme.darkTheme),
        ('light', AppTheme.lightTheme),
      ]) {
        final controller = MusicPlayerController();
        expect(controller.createPlaylist('Contrast Mix ${entry.$1}'), isTrue);
        final savedPlaylist = controller.libraryPlaylists.firstWhere(
          (p) => p.title == 'Contrast Mix ${entry.$1}',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: entry.$2,
            home: PlaylistScreen(
              playlist: savedPlaylist,
              controller: controller,
            ),
          ),
        );

        await tester.tap(find.byTooltip('Saved in library'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        final snackBarText = find.text('Already saved in your library');
        expect(snackBarText, findsOneWidget, reason: '${entry.$1} SnackBar text');

        final snackBar = tester.widget<SnackBar>(find.byType(SnackBar));
        final bg = snackBar.backgroundColor ?? entry.$2.colorScheme.inverseSurface;
        final textElement = tester.element(snackBarText);
        final fg = DefaultTextStyle.of(textElement).style.color!;
        final bgLum = bg.computeLuminance();
        final fgLum = fg.computeLuminance();
        final contrast =
            (bgLum > fgLum ? (bgLum + 0.05) / (fgLum + 0.05) : (fgLum + 0.05) / (bgLum + 0.05));
        expect(
          contrast,
          greaterThanOrEqualTo(4.5),
          reason: '${entry.$1} SnackBar contrast ($contrast) too low: fg=$fg bg=$bg',
        );

        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        controller.dispose();
      }
    });

    testWidgets('PlaylistScreen prefers fresh passed songs over a shorter stored snapshot', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = MusicPlayerController()..autoDownloadOnImport = false;
      expect(controller.createPlaylist('Radio Snapshot'), isTrue);
      final stored = controller.libraryPlaylists.firstWhere(
        (p) => p.title == 'Radio Snapshot',
      );

      Song makeSong(int i) => Song(
        id: 'fresh-song-$i',
        title: 'Fresh Song $i',
        artist: 'Artist $i',
        album: 'Album',
        duration: const Duration(minutes: 3),
        genre: 'OPM',
        imageUrl: '',
        gradientColors: const [],
        plays: '1K',
        lyrics: const [],
        audioUrl: 'assets/audio/acoustic.mp3',
        isPreview: false,
      );

      expect(controller.addSongToPlaylist(stored.id, makeSong(0)), isTrue);
      final freshSongs = List.generate(30, makeSong);
      expect(controller.songsForPlaylist(stored.id).length, 1);

      await tester.pumpWidget(
        MaterialApp(
          home: PlaylistScreen(
            playlist: stored,
            songs: freshSongs,
            controller: controller,
          ),
        ),
      );
      await tester.pump();

      expect(find.textContaining('30 songs •'), findsOneWidget);
      expect(find.textContaining('1 songs •'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
      controller.dispose();
    });
  });
}
