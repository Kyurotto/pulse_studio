import 'package:flutter_test/flutter_test.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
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
    await LocalDatabase.instance.saveSetting('songs_table_cleared_v1', 'done');
  });

  tearDown(() async {
    await db.close();
    LocalDatabase.setDatabaseForTesting(null);
  });

  group('Listening history', () {
    test('records plays, aggregates stats, and keeps Recents unique', () async {
      const userId = 'listener-1';
      final firstStart = DateTime(2026, 11, 10, 19, 30);
      final secondStart = DateTime(2026, 11, 11, 8, 15);

      final firstId = await LocalDatabase.instance.recordListeningStart(
        userId: userId,
        songId: 'song-a',
        title: 'First Song',
        artist: 'Artist One',
        album: 'Album One',
        imageUrl: 'https://example.com/a.jpg',
        startedAt: firstStart,
      );
      await LocalDatabase.instance.finishListeningEntry(
        id: firstId,
        listenedSeconds: 180,
        completed: true,
      );

      final secondId = await LocalDatabase.instance.recordListeningStart(
        userId: userId,
        songId: 'song-a',
        title: 'First Song',
        artist: 'Artist One',
        album: 'Album One',
        imageUrl: 'https://example.com/a.jpg',
        startedAt: secondStart,
      );
      await LocalDatabase.instance.finishListeningEntry(
        id: secondId,
        listenedSeconds: 60,
        completed: false,
      );

      final thirdId = await LocalDatabase.instance.recordListeningStart(
        userId: userId,
        songId: 'song-b',
        title: 'Second Song',
        artist: 'Artist Two',
        startedAt: secondStart.add(const Duration(hours: 1)),
      );
      await LocalDatabase.instance.finishListeningEntry(
        id: thirdId,
        listenedSeconds: 90,
        completed: true,
      );

      // Another account must never see these plays.
      final otherId = await LocalDatabase.instance.recordListeningStart(
        userId: 'listener-2',
        songId: 'song-c',
        title: 'Other Song',
        artist: 'Other Artist',
      );
      await LocalDatabase.instance.finishListeningEntry(
        id: otherId,
        listenedSeconds: 30,
        completed: true,
      );

      final stats = await LocalDatabase.instance.getListeningStats(
        userId: userId,
      );
      expect(stats.totalPlays, 3);
      expect(stats.uniqueSongs, 2);
      expect(stats.uniqueArtists, 2);
      expect(stats.completedPlays, 2);
      expect(stats.totalListenedSeconds, 330);
      expect(stats.topSongs.first.title, 'First Song');
      expect(stats.topSongs.first.plays, 2);
      expect(stats.topSongs.first.listenedSeconds, 240);
      expect(stats.topArtists.length, 2);

      final recents = await LocalDatabase.instance.getRecentListening(
        userId: userId,
      );
      expect(recents.length, 2, reason: 'Recents shows one row per song');
      expect(recents.first.songId, 'song-b');
      expect(recents.last.songId, 'song-a');
      expect(recents.last.startedAt, secondStart);
      expect(recents.last.imageUrl, 'https://example.com/a.jpg');

      await LocalDatabase.instance.clearListeningHistory(userId: userId);
      final cleared = await LocalDatabase.instance.getListeningStats(
        userId: userId,
      );
      expect(cleared.totalPlays, 0);
      final otherStats = await LocalDatabase.instance.getListeningStats(
        userId: 'listener-2',
      );
      expect(otherStats.totalPlays, 1);
    });

    test('limits and orders Recents newest first', () async {
      const userId = 'listener-1';
      for (var i = 0; i < 5; i++) {
        final id = await LocalDatabase.instance.recordListeningStart(
          userId: userId,
          songId: 'song-$i',
          title: 'Song $i',
          artist: 'Artist',
          startedAt: DateTime(2026, 11, 10 + i, 12),
        );
        await LocalDatabase.instance.finishListeningEntry(
          id: id,
          listenedSeconds: 30,
          completed: false,
        );
      }

      final recents = await LocalDatabase.instance.getRecentListening(
        userId: userId,
        limit: 3,
      );
      expect(recents.map((entry) => entry.songId).toList(), [
        'song-4',
        'song-3',
        'song-2',
      ]);
    });

    test('groups listening stats into this week and past weeks (Mon–Sun)', () async {
      const userId = 'listener-weekly';
      // Monday Dec 21, 2026 is the reference week.
      final now = DateTime(2026, 12, 23, 12, 0);

      Future<void> addPlay({
        required String songId,
        required String title,
        required String artist,
        required String imageUrl,
        required DateTime startedAt,
        required int seconds,
        bool completed = true,
      }) async {
        final id = await LocalDatabase.instance.recordListeningStart(
          userId: userId,
          songId: songId,
          title: title,
          artist: artist,
          imageUrl: imageUrl,
          startedAt: startedAt,
        );
        await LocalDatabase.instance.finishListeningEntry(
          id: id,
          listenedSeconds: seconds,
          completed: completed,
        );
      }

      // This week: Dec 21 – 27
      await addPlay(
        songId: 's1',
        title: 'Ikaw Kase',
        artist: 'Hev Abi',
        imageUrl: 'https://example.com/ikaw.jpg',
        startedAt: DateTime(2026, 12, 21, 9),
        seconds: 180,
      );
      await addPlay(
        songId: 's1',
        title: 'Ikaw Kase',
        artist: 'Hev Abi',
        imageUrl: 'https://example.com/ikaw.jpg',
        startedAt: DateTime(2026, 12, 22, 18),
        seconds: 120,
        completed: false,
      );
      // Last week: Dec 14 – 20
      await addPlay(
        songId: 's2',
        title: 'Anyone',
        artist: 'Justin Bieber',
        imageUrl: 'https://example.com/anyone.jpg',
        startedAt: DateTime(2026, 12, 16, 10),
        seconds: 210,
      );
      // Two weeks ago: Dec 7 – 13
      await addPlay(
        songId: 's3',
        title: 'Pagsamo',
        artist: 'Arthur Nery',
        imageUrl: 'https://example.com/pagsamo.jpg',
        startedAt: DateTime(2026, 12, 8, 20),
        seconds: 240,
      );

      final stats = await LocalDatabase.instance.getListeningStats(
        userId: userId,
        now: now,
      );

      expect(stats.thisWeek, isNotNull);
      expect(stats.thisWeek!.weekStart, DateTime(2026, 12, 21));
      expect(stats.thisWeek!.weekEnd, DateTime(2026, 12, 27));
      expect(stats.thisWeek!.totalPlays, 2);
      expect(stats.thisWeek!.minutesListened, 5);
      expect(stats.thisWeek!.completionPercent, 50);
      expect(stats.thisWeek!.topSongs.first.title, 'Ikaw Kase');
      expect(stats.thisWeek!.topArtists.first.title, 'Hev Abi');
      expect(
        stats.thisWeek!.topArtists.first.imageUrl,
        'https://example.com/ikaw.jpg',
      );

      expect(stats.pastWeeks.length, 2);
      expect(stats.pastWeeks[0].weekStart, DateTime(2026, 12, 14));
      expect(stats.pastWeeks[0].topSongs.first.title, 'Anyone');
      expect(stats.pastWeeks[1].weekStart, DateTime(2026, 12, 7));
      expect(stats.pastWeeks[1].topSongs.first.title, 'Pagsamo');
    });
  });

  group('Data Saver Mode', () {
    test(
      'loads from settings and caps effective bitrates at 96 kbps',
      () async {
        await LocalDatabase.instance.saveSetting(
          MusicPlayerController.dataSaverModeSettingKey,
          'true',
        );
        final controller = MusicPlayerController();
        addTearDown(controller.dispose);

        await controller.loadSavedPlaylists(userId: 'listener-1');

        expect(controller.dataSaverMode, isTrue);
        expect(controller.effectiveStreamingQualityKbps, 96);
        expect(controller.effectiveDownloadQualityKbps, 96);

        controller.setDataSaverMode(false, save: false);
        expect(controller.dataSaverMode, isFalse);
        expect(controller.effectiveStreamingQualityKbps, isNotNull);
        expect(controller.effectiveStreamingQualityKbps, isNot(96));
      },
    );

    test('persists toggles to app_settings', () async {
      final controller = MusicPlayerController();
      addTearDown(controller.dispose);

      controller.setDataSaverMode(true);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        await LocalDatabase.instance.getSetting(
          MusicPlayerController.dataSaverModeSettingKey,
        ),
        'true',
      );

      controller.setDataSaverMode(false);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        await LocalDatabase.instance.getSetting(
          MusicPlayerController.dataSaverModeSettingKey,
        ),
        'false',
      );
    });
  });
}
