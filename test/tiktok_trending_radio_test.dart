import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
import 'package:music/services/radio_discovery_service.dart';
import 'package:music/views/music_dashboard_view.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('2026 shows the 2026 station with curated global tracks', () {
    final service = RadioDiscoveryService(clock: () => DateTime(2026, 12, 15));

    final stations = service.getTikTokTrendingStations();

    expect(stations.map((s) => s.id), ['tiktok-trending-2026']);
    final station = stations.single;
    expect(station.title, 'TikTok Trending Sounds 2026');
    expect(station.artistName, 'TikTok 2026');
    expect(station.songs, isNotEmpty);
    expect(
      station.songs.map((song) => song.title),
      contains('The Fate of Ophelia'),
    );
    expect(
      service.findStationById('radio-tiktok-trending-2026')?.id,
      'tiktok-trending-2026',
    );
  });

  test('current year updates monthly while keeping a stable station id', () {
    var now = DateTime(2026, 9, 10);
    final service = RadioDiscoveryService(clock: () => now);

    final september = service.getTikTokTrendingStations().single;
    expect(september.id, 'tiktok-trending-2026');
    expect(september.songs.map((s) => s.title), contains('Espresso'));

    now = DateTime(2026, 10, 10);
    final october = service.getTikTokTrendingStations().single;
    expect(october.id, september.id);
    expect(october.songs, isNotEmpty);
    // No October list exists yet, so the latest available September songs stay.
    expect(october.songs.map((s) => s.title), contains('Espresso'));

    now = DateTime(2026, 12, 1);
    final december = service.getTikTokTrendingStations().single;
    expect(december.id, september.id);
    expect(december.title, 'TikTok Trending Sounds 2026');
    expect(december.songs.map((s) => s.title), contains('The Fate of Ophelia'));
    expect(december.songs.map((s) => s.title), isNot(contains('Espresso')));
  });

  test(
    'new year without curated lists stays populated and prior years hide safely',
    () {
      final service2027 = RadioDiscoveryService(
        clock: () => DateTime(2027, 2, 1),
      );
      final stations = service2027.getTikTokTrendingStations();
      expect(stations.map((s) => s.id), [
        'tiktok-trending-2027',
        'tiktok-trending-2026',
      ]);
      expect(stations.first.title, 'TikTok Trending Sounds 2027');
      expect(stations.first.songs, isNotEmpty);

      final service2025 = RadioDiscoveryService(
        clock: () => DateTime(2025, 5, 1),
      );
      expect(service2025.getTikTokTrendingStations(), isEmpty);
    },
  );

  test(
    'year rollover creates one 2027 station and freezes the 2026 archive',
    () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('''
      CREATE TABLE IF NOT EXISTS app_settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
      LocalDatabase.setDatabaseForTesting(db);
      addTearDown(() async {
        LocalDatabase.setDatabaseForTesting(null);
        await db.close();
      });

      var now = DateTime(2026, 9, 20);
      final service2026 = RadioDiscoveryService(clock: () => now);
      await service2026.syncTikTokTrendingStations();
      final saved2026 = service2026.getTikTokTrendingStations().single;
      expect(saved2026.songs.map((s) => s.title), contains('Espresso'));

      now = DateTime(2027, 1, 5);
      // Fresh service simulates the next app launch after the year rolled over.
      final service2027 = RadioDiscoveryService(clock: () => now);
      await service2027.loadCachedRadios();
      await service2027.syncTikTokTrendingStations();
      final stations = service2027.getTikTokTrendingStations();

      expect(stations.map((s) => s.id), [
        'tiktok-trending-2027',
        'tiktok-trending-2026',
      ]);
      expect(stations.where((s) => s.id == 'tiktok-trending-2027').length, 1);
      expect(stations.first.title, 'TikTok Trending Sounds 2027');
      expect(stations.first.songs, isNotEmpty);

      final archive = stations.last;
      expect(archive.title, 'TikTok Trending Sounds 2026');
      expect(archive.songs.map((s) => s.title), contains('Espresso'));
      expect(
        archive.songs.map((s) => s.title),
        isNot(contains('The Fate of Ophelia')),
        reason: '2026 archive must keep its last saved content',
      );
      final resolvedArchive = service2027.findStationById(
        'radio-tiktok-trending-2026',
      );
      expect(resolvedArchive?.songs, isNotEmpty);
      expect(resolvedArchive?.songs.map((s) => s.title), contains('Espresso'));
    },
  );

  testWidgets('Explore shows the Trending Radio categories', (
    tester,
  ) async {
    RadioDiscoveryService.debugLiveTrendsFetcher = (_, _) async => const [];
    addTearDown(() => RadioDiscoveryService.debugLiveTrendsFetcher = null);
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    final controller = MusicPlayerController();
    controller.setNavIndex(1);
    final errors = <Object>[];

    await runZonedGuarded(
      () async {
        await tester.pumpWidget(
          MaterialApp(
            home: MusicDashboardView(
              controller: controller,
              radioService: RadioDiscoveryService(
                clock: () => DateTime(2027, 1, 5),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
      },
      (Object error, StackTrace stack) {
        if (error is! MissingPluginException) errors.add(error);
      },
    );

    expect(errors, isEmpty);
    expect(find.text('Trending Radio'), findsOneWidget);
    expect(find.text('TikTok Dance Music'), findsOneWidget);
    expect(find.text('Movie Music'), findsOneWidget);
    expect(find.text('Throwback Viral Music'), findsOneWidget);
    expect(find.text('Popular radio'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
  });
}
