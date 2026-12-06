import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform, Uint8List;
import 'package:flutter_test/flutter_test.dart';
import 'package:music/data/local_database.dart';
import 'package:music/models/listening_history.dart';
import 'package:music/models/song_model.dart';
import 'package:music/services/custom_background_service.dart';
import 'package:music/views/profile_view.dart';
import 'package:music/widgets/profile_activity_sections.dart';
import 'package:music/widgets/profile_library_section.dart';
import 'package:music/widgets/song_artwork_widget.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    LocalDatabase.setDatabaseForTesting(db);
    await LocalDatabase.instance.createAllTables(db);
    await LocalDatabase.instance.initialize();
  });

  tearDown(() async {
    await db.close();
    LocalDatabase.setDatabaseForTesting(null);
  });

  testWidgets('shows library and music activity without account controls', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(() => tester.view.resetPhysicalSize());

    await tester.pumpWidget(
      MaterialApp(
        home: ProfileView(
          libraryPlaylists: [
            MusicPlaylist(
              id: 'profile-library-playlist',
              title: 'Saved Mix',
              subtitle: '',
              gradient: const [Color(0xFF1DB954), Color(0xFF121212)],
              songIds: const ['track-1'],
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('PROFILE'), findsOneWidget);
    expect(find.text('Your Library'), findsOneWidget);
    expect(find.text('Saved Mix'), findsOneWidget);
    expect(find.text('Top artists'), findsOneWidget);
    expect(find.text('Recently played artists'), findsOneWidget);
    expect(find.text('Account details'), findsNothing);
    expect(find.text('Primary email'), findsNothing);
    expect(find.text('Backup email'), findsNothing);
    expect(find.text('Phone number'), findsNothing);
    expect(find.text('Account type'), findsNothing);
    expect(find.text('Edit profile'), findsNothing);
    expect(find.text('Manage accounts'), findsNothing);
    expect(find.byTooltip('Settings and privacy'), findsNothing);
  });

  testWidgets('uses the wide profile header on desktop-sized layouts', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(() => tester.view.resetPhysicalSize());

    await tester.pumpWidget(const MaterialApp(home: ProfileView()));
    await tester.pumpAndSettle();

    expect(find.text('Profile'), findsNothing);
    expect(find.text('Your Library'), findsOneWidget);
    expect(find.text('Top artists'), findsOneWidget);
    expect(find.text('Recently played artists'), findsOneWidget);
    expect(find.text('Account details'), findsNothing);
    expect(find.text('Edit profile'), findsNothing);
    expect(find.text('Manage accounts'), findsNothing);

    // The back arrow is pinned in the top bar, so it stays visible after the
    // page content scrolls away.
    expect(find.byTooltip('Back'), findsOneWidget);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Back'), findsOneWidget);
  });

  testWidgets('uses square playlist artwork on Windows', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      debugDefaultTargetPlatformOverride = null;
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProfileLibrarySection(
              playlists: const [
                ProfileLibraryPlaylist(
                  title: 'Saved Mix',
                  imageUrl: '',
                  trackCount: 1,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final artworkSize = tester.getSize(find.byType(SongArtworkWidget));
    expect(artworkSize.width, closeTo(artworkSize.height, 0.1));

    final artwork = tester.widget<SongArtworkWidget>(
      find.byType(SongArtworkWidget),
    );
    expect(artwork.width?.isFinite, isTrue);
    expect(artwork.width, artwork.height);
  });

  testWidgets('uses square playlist artwork on Android', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      debugDefaultTargetPlatformOverride = null;
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProfileLibrarySection(
              playlists: const [
                ProfileLibraryPlaylist(
                  title: 'Saved Mix',
                  imageUrl: '',
                  trackCount: 1,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final artworkSize = tester.getSize(find.byType(SongArtworkWidget));
    expect(artworkSize.width, closeTo(artworkSize.height, 0.1));

    final artwork = tester.widget<SongArtworkWidget>(
      find.byType(SongArtworkWidget),
    );
    expect(artwork.width?.isFinite, isTrue);
    expect(artwork.width, artwork.height);
  });

  testWidgets('keeps iOS playlist artwork dimensions unchanged', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      debugDefaultTargetPlatformOverride = null;
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProfileLibrarySection(
              playlists: const [
                ProfileLibraryPlaylist(
                  title: 'Saved Mix',
                  imageUrl: '',
                  trackCount: 1,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    expect(tester.getSize(find.byType(SongArtworkWidget)).height, 112);

    final artwork = tester.widget<SongArtworkWidget>(
      find.byType(SongArtworkWidget),
    );
    expect(artwork.width, double.infinity);
  });

  testWidgets('shows top artists and deduplicates recent artists', (
    tester,
  ) async {
    final stats = ListeningStats(
      totalPlays: 3,
      totalListenedSeconds: 240,
      uniqueSongs: 2,
      uniqueArtists: 1,
      completedPlays: 1,
      topSongs: const [],
      topArtists: const [
        ListeningRankedItem(
          key: 'artist-one',
          title: 'Artist One',
          subtitle: '',
          imageUrl: '',
          plays: 3,
          listenedSeconds: 240,
        ),
      ],
    );
    final recent = [
      ListeningHistoryEntry(
        songId: 'song-new',
        title: 'Track newer',
        artist: 'Artist One',
        album: '',
        imageUrl: '',
        startedAt: DateTime(2026, 12, 1),
        listenedSeconds: 120,
        completed: true,
      ),
      ListeningHistoryEntry(
        songId: 'song-old',
        title: 'Track older',
        artist: 'artist one',
        album: '',
        imageUrl: '',
        startedAt: DateTime(2026, 11, 30),
        listenedSeconds: 120,
        completed: false,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProfileActivitySections(
            stats: stats,
            recentEntries: recent,
            isLoading: false,
            hasError: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Artist One'), findsNWidgets(2));
    expect(find.text('3 plays'), findsOneWidget);
    expect(find.text('Latest: Track newer'), findsOneWidget);
    expect(find.text('Latest: Track older'), findsNothing);
  });

  testWidgets('hides green hero gradient when a custom background is active', (
    tester,
  ) async {
    CustomBackgroundService.instance.imageBytesNotifier.value =
        Uint8List.fromList([1, 2, 3, 4]);
    addTearDown(() {
      CustomBackgroundService.instance.imageBytesNotifier.value = null;
    });

    await tester.pumpWidget(const MaterialApp(home: ProfileView()));
    await tester.pumpAndSettle();

    final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
    expect(scaffold.backgroundColor, Colors.transparent);

    final heroContainers = tester.widgetList<Container>(find.byType(Container));
    final hasGreenHeroGradient = heroContainers.any((container) {
      final decoration = container.decoration;
      if (decoration is BoxDecoration && decoration.gradient is LinearGradient) {
        final gradient = decoration.gradient! as LinearGradient;
        return gradient.colors.contains(const Color(0xFF1DB954));
      }
      return false;
    });
    expect(hasGreenHeroGradient, isFalse);
  });
}
