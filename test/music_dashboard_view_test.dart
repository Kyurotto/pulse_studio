import 'dart:async';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/models/song_model.dart';
import 'package:music/services/radio_discovery_service.dart';
import 'package:music/views/music_dashboard_view.dart';

Song _song(String id, String title) {
  return Song(
    id: id,
    title: title,
    artist: 'Hev Abi',
    album: title,
    duration: const Duration(minutes: 3),
    genre: 'Hip-Hop',
    imageUrl: '',
    gradientColors: const [Color(0xFFD6B4E8), Color(0xFF8B5CF6)],
    plays: '',
    lyrics: const [],
  );
}

RadioStation _station({String artist = 'Hev Abi'}) {
  return RadioStation(
    id: 'artist-hev-abi',
    title: '$artist Radio',
    artistName: artist,
    subtitle: 'With Kristina Dawn, Flow G and more',
    backgroundColor: const Color(0xFFD6B4E8),
    gradientColors: const [Color(0xFFD6B4E8), Color(0xFF8B5CF6)],
    songs: [_song('fake-1', 'Walang Alam'), _song('fake-2', 'Babaero')],
  );
}

DailyMix _mix() {
  return DailyMix(
    id: 'mix-2000s',
    title: '2000s Mix',
    number: '01',
    accentColor: const Color(0xFFF59E0B),
    gradientColors: const [Color(0xFFF59E0B), Color(0xFFD97706)],
    subtitle: 'Usher, Nelly and more',
    songs: [_song('mix-1', 'Yeah!')],
  );
}

class _FakeRadioService extends RadioDiscoveryService {
  _FakeRadioService() : super();

  @override
  String get lastPlayedArtist => 'Hev Abi';

  @override
  List<RadioStation> getPopularStations() => [_station()];

  @override
  List<RadioStation> getPopularRadios() => [_station()];

  @override
  List<RadioStation> getRecentStations() => [_station()];

  @override
  List<RadioStation> getRecommendedStations() => [_station(artist: 'Maki')];

  @override
  List<DailyMix> getTopMixes() => [_mix()];

  @override
  List<RadioStation> getMoreLikeStations(String artistName) => [_station()];

  @override
  List<String> getQuickFilterArtists() => const ['Flow G', 'Hev Abi'];

  @override
  Future<void> refreshRecentStations() async {}

  @override
  Future<void> recordStationPlayed(RadioStation station) async {}

  @override
  Future<RadioStation?> searchArtistRadio(String query) async {
    if (query.trim().isEmpty || query.contains('no-match')) return null;
    return _station();
  }

  RadioStation _newReleaseStation() => RadioStation(
    id: RadioDiscoveryService.newReleaseStationId,
    title: 'New Releases',
    artistName: '',
    subtitle: 'Fresh Tagalog and English drops this month',
    backgroundColor: const Color(0xFF7C3AED),
    gradientColors: const [Color(0xFF7C3AED), Color(0xFFEC4899)],
    songs: [_song('radio-newrelease-1', 'Fresh Song')],
  );

  @override
  RadioStation getNewReleaseStation() => _newReleaseStation();

  @override
  Future<RadioStation> fetchNewReleaseStation({bool force = false}) async =>
      _newReleaseStation();

}

Future<void> _pumpDashboard(
  WidgetTester tester, {
  required MusicPlayerController controller,
  required RadioDiscoveryService radioService,
  Size size = const Size(390, 844),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final errors = <Object>[];
  await runZonedGuarded(
    () async {
      await tester.pumpWidget(
        MaterialApp(
          home: MusicDashboardView(
            controller: controller,
            radioService: radioService,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    },
    (Object error, StackTrace stack) {
      if (error is MissingPluginException) return;
      errors.add(error);
    },
  );
  expect(errors, isEmpty);
}

void main() {
  testWidgets('Home renders the radio dashboard, not discovery rows', (
    tester,
  ) async {
    final controller = MusicPlayerController();
    final service = _FakeRadioService();

    await _pumpDashboard(tester, controller: controller, radioService: service);

    expect(find.text('All'), findsOneWidget);
    expect(find.text('Music'), findsOneWidget);
    // Podcasts/Audiobooks have no data source yet; keep them out of the UI.
    expect(find.text('Podcasts'), findsNothing);
    expect(find.text('Audiobooks'), findsNothing);
    expect(find.text('Recents'), findsOneWidget);
    expect(find.text('Popular Radio'), findsOneWidget);
    expect(find.text('Recommended Stations'), findsOneWidget);
    expect(find.text('Your Top Mixes'), findsOneWidget);
    expect(find.text('More like Hev Abi'), findsNothing);
    expect(find.text('2000s Mix'), findsOneWidget);

    final popularY = tester.getTopLeft(find.text('Popular Radio')).dy;
    final recommendedY = tester
        .getTopLeft(find.text('Recommended Stations'))
        .dy;
    expect(popularY, lessThan(recommendedY));

    // The old YouTube-style discovery feed is gone from Home.
    expect(find.text('Quick Picks'), findsNothing);
    expect(find.text('Covers & Remixes'), findsNothing);
    expect(find.text('Trending For You'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });

  testWidgets('Touch cards expose overflow and play actions', (tester) async {
    final controller = MusicPlayerController();
    final service = _FakeRadioService();

    await _pumpDashboard(tester, controller: controller, radioService: service);

    expect(find.byTooltip('More options'), findsWidgets);
    expect(find.byTooltip('Play station'), findsWidgets);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });

  testWidgets('Search shows the generated station above track results', (
    tester,
  ) async {
    final controller = MusicPlayerController();
    final service = _FakeRadioService();
    controller.setSearchQuery('Hev Abi');

    await _pumpDashboard(tester, controller: controller, radioService: service);
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('Hev Abi Radio'), findsOneWidget);
    expect(find.text('Play radio'), findsOneWidget);
    expect(find.text('View station'), findsOneWidget);
    expect(find.text('Tracks'), findsOneWidget);

    final radioY = tester.getTopLeft(find.text('Hev Abi Radio')).dy;
    final tracksY = tester.getTopLeft(find.text('Tracks')).dy;
    expect(radioY, lessThan(tracksY));

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });

  testWidgets('Search empty state renders when nothing matches', (
    tester,
  ) async {
    final controller = MusicPlayerController();
    final service = _FakeRadioService();
    controller.setSearchQuery('zzzz-no-match');

    await _pumpDashboard(tester, controller: controller, radioService: service);

    expect(find.text('No results for "zzzz-no-match"'), findsOneWidget);
    expect(find.text('Play radio'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });

  testWidgets(
    'Windows shows Home icon to the left of the search bar and clears search',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final controller = MusicPlayerController();
      final service = _FakeRadioService();

      await _pumpDashboard(
        tester,
        controller: controller,
        radioService: service,
        size: const Size(800, 844),
      );

      final menuFinder = find.byTooltip('Open menu');
      final homeFinder = find.byTooltip('Home');
      final searchFieldFinder = find.byType(TextField);
      expect(homeFinder, findsOneWidget);
      expect(
        tester.getTopLeft(homeFinder).dx,
        lessThan(tester.getTopLeft(searchFieldFinder).dx),
      );
      expect(
        tester.getTopLeft(homeFinder).dx,
        greaterThan(tester.getTopRight(menuFinder).dx + 40),
      );
      expect(tester.getSize(searchFieldFinder).width, lessThanOrEqualTo(426));

      await tester.enterText(searchFieldFinder, 'Hev Abi');
      await tester.pump();
      expect(controller.searchQuery, 'Hev Abi');

      await tester.tap(homeFinder);
      await tester.pump();
      expect(controller.currentNavIndex, 0);
      expect(controller.searchQuery, isEmpty);
      // Coming home re-renders the dashboard content, not just the tab index.
      expect(find.text('Popular Radio'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets('Phone does not show the top-header Home icon', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final controller = MusicPlayerController();
    final service = _FakeRadioService();

    await _pumpDashboard(
      tester,
      controller: controller,
      radioService: service,
      size: const Size(390, 844),
    );

    expect(find.byTooltip('Home'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });

  testWidgets('Radio card adds to library and can be undone from the card', (
    tester,
  ) async {
    final controller = MusicPlayerController();
    final service = _FakeRadioService();

    await _pumpDashboard(tester, controller: controller, radioService: service);

    Finder libraryButton(String tooltip) => find.byWidgetPredicate(
      (w) => w is IconButton && w.tooltip == tooltip,
    );

    final addButton = libraryButton('Add to your library').first;
    expect(addButton, findsOneWidget);
    expect(tester.widget<IconButton>(addButton).onPressed, isNotNull);

    await tester.ensureVisible(addButton);
    await tester.pump();
    await tester.tap(addButton);
    await tester.pump();

    expect(
      controller.libraryPlaylists
          .where((p) => p.title == 'Hev Abi Radio')
          .length,
      1,
    );
    final removeButton = libraryButton('Remove from your library').first;
    expect(removeButton, findsOneWidget);
    expect(tester.widget<IconButton>(removeButton).onPressed, isNotNull);

    await tester.tap(removeButton);
    await tester.pump();
    await tester.pump();

    expect(
      controller.libraryPlaylists
          .where((p) => p.title == 'Hev Abi Radio')
          .length,
      0,
    );
    expect(libraryButton('Remove from your library'), findsNothing);
    expect(libraryButton('Add to your library'), findsWidgets);

    // Re-running the import for the same title reuses the existing playlist.
    controller.fastImportRadioStation(service.getPopularStations().first);
    await tester.pump();
    controller.fastImportRadioStation(service.getPopularStations().first);
    await tester.pump();
    expect(
      controller.libraryPlaylists
          .where((p) => p.title == 'Hev Abi Radio')
          .length,
      1,
    );

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });

  testWidgets('Saved radio station starts in added state and can be undone', (
    tester,
  ) async {
    final controller = MusicPlayerController();
    final service = _FakeRadioService();
    controller.fastImportRadioStation(service.getPopularStations().first);

    await _pumpDashboard(tester, controller: controller, radioService: service);

    Finder libraryButton(String tooltip) => find.byWidgetPredicate(
      (w) => w is IconButton && w.tooltip == tooltip,
    );
    final removeButton = libraryButton('Remove from your library').first;
    expect(removeButton, findsOneWidget);
    expect(tester.widget<IconButton>(removeButton).onPressed, isNotNull);
    expect(libraryButton('Add to your library'), findsWidgets);

    await tester.tap(removeButton);
    await tester.pump();
    await tester.pump();
    expect(libraryButton('Remove from your library'), findsNothing);
    expect(libraryButton('Add to your library'), findsWidgets);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });

  testWidgets(
    'Opening New Releases radio does not auto-save it to the library',
    (tester) async {
      final controller = MusicPlayerController();
      final service = _FakeRadioService();

      await _pumpDashboard(
        tester,
        controller: controller,
        radioService: service,
        size: const Size(1280, 800),
      );

      final chip = find.widgetWithText(ActionChip, 'New Releases');
      expect(chip, findsOneWidget);
      await tester.ensureVisible(chip);
      await tester.pump();
      await tester.tap(chip);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(
        controller.libraryPlaylists.where((p) => p.title == 'New Releases'),
        isEmpty,
        reason: 'Opening a radio must not add it to the library',
      );
      expect(controller.isRadioStationInLibrary('New Releases'), isFalse);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'Searching for new releases does not auto-save the station to the library',
    (tester) async {
      final controller = MusicPlayerController();
      final service = _FakeRadioService();

      await _pumpDashboard(
        tester,
        controller: controller,
        radioService: service,
        size: const Size(1280, 800),
      );

      controller.setSearchQuery('new releases');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      expect(
        controller.libraryPlaylists.where((p) => p.title == 'New Releases'),
        isEmpty,
        reason: 'Searching a radio must not add it to the library',
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      controller.dispose();
    },
  );
}
