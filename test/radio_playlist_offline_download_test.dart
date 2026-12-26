import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music/auth/auth_service.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
import 'package:music/models/song_model.dart';
import 'package:music/services/radio_discovery_service.dart';
import 'package:music/services/spotify_import_service.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late Directory cacheDir;
  final createdFiles = <File>[];

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    LocalDatabase.setDatabaseForTesting(db);
    await LocalDatabase.instance.createAllTables(db);
    await LocalDatabase.instance.initialize();
    await LocalDatabase.instance.saveSetting('songs_table_cleared_v1', 'done');
    await LocalDatabase.instance.saveSetting('original_refilter_v5', 'done');

    // path_provider is unavailable in widget tests, so the controller falls
    // back to this directory for permanent downloads. Keeping test files here
    // exercises the same fallback lookup path used on a device without
    // app-support access. The legacy `pulse_music_offline` directory is
    // temporary cache and is intentionally not used for downloads anymore.
    cacheDir = Directory(
      p.join(Directory.systemTemp.path, 'pulse_music_downloads'),
    );
    await cacheDir.create(recursive: true);
  });

  tearDown(() async {
    for (final file in createdFiles) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    await db.close();
    LocalDatabase.setDatabaseForTesting(null);
  });

  Song radioSong(
    String id,
    String title, {
    String audioUrl = '',
    bool isPreview = false,
  }) {
    return Song(
      id: id,
      title: title,
      artist: 'Test Artist',
      album: 'Test Album',
      duration: const Duration(minutes: 3),
      genre: 'Radio',
      imageUrl: 'https://example.com/art.jpg',
      gradientColors: const [],
      plays: '1.2M',
      lyrics: const [],
      audioUrl: audioUrl,
      isPreview: isPreview,
    );
  }

  test(
    'radio playlist download persists its songs and relinks audio offline',
    () async {
      const stationId = 'radio-test-artist';
      final downloaded = radioSong('radio-dyn-downloaded', 'Downloaded Track');
      final pending = radioSong(
        'radio-dyn-pending',
        'Pending Track',
        audioUrl: 'https://example.com/pending.mp3',
      );

      // A short full track (below the legacy 1.6MB preview cutoff) stored with
      // a WebM container, matching what YouTube usually returns.
      final audioFile = File(p.join(cacheDir.path, '${downloaded.id}.webm'));
      createdFiles.add(audioFile);
      await audioFile.writeAsBytes(List<int>.filled(60000, 7), flush: true);

      await LocalDatabase.instance.ensureImportedSong(
        id: downloaded.id,
        title: downloaded.title,
        artist: downloaded.artist,
        album: downloaded.album,
        durationMs: downloaded.duration.inMilliseconds,
        imageUrl: downloaded.imageUrl,
      );
      await LocalDatabase.instance.updateImportedSong(
        id: downloaded.id,
        audioUrl: audioFile.path,
        isPreview: false,
        isYouTubeAudio: false,
        durationMs: downloaded.duration.inMilliseconds,
        imageUrl: downloaded.imageUrl,
        lyrics: downloaded.lyrics,
      );

      final userId = AuthService.instance.currentUserId.isEmpty
          ? 'default_user'
          : AuthService.instance.currentUserId;

      final controller = MusicPlayerController();
      final playlist = MusicPlaylist(
        id: stationId,
        title: 'Test Artist Radio',
        subtitle: 'Popular tracks and recommendations',
        gradient: const [],
        songIds: [downloaded.id, pending.id],
      );

      final available = await controller.downloadPlaylistSong(
        downloaded,
        playlist: playlist,
        songs: [downloaded, pending],
      );

      expect(available, isTrue);
      expect(controller.isSongDownloaded(downloaded.id), isTrue);

      // saveImportedPlaylistOffline uses INSERT OR REPLACE, so the persisted
      // row must keep pointing at the downloaded file rather than the network
      // URL held by the in-memory song.
      final row = await LocalDatabase.instance.getImportedSong(downloaded.id);
      expect(row, isNotNull);
      expect(row!['audio_url'], audioFile.path);
      expect(row['is_preview'], 0);

      final savedPlaylists = await LocalDatabase.instance
          .getImportedPlaylistsForUser(userId);
      final saved = savedPlaylists.firstWhere((p) => p['id'] == stationId);
      final savedSongs = (saved['songs'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      expect(
        savedSongs.map((s) => s['id']).toSet(),
        containsAll(<String>[downloaded.id, pending.id]),
      );
      final savedDownloaded = savedSongs.firstWhere(
        (s) => s['id'] == downloaded.id,
      );
      expect(savedDownloaded['audio_url'], audioFile.path);
      expect(savedDownloaded['is_preview'], isFalse);

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Simulate an app restart: a fresh controller restores the ephemeral
      // radio playlist from SQLite and finds the downloaded file on disk.
      final restarted = MusicPlayerController();
      await restarted.loadSavedPlaylists(userId: userId);

      final restored = restarted.playlistById(stationId);
      expect(restored, isNotNull);
      expect(
        restored!.songIds.toSet(),
        containsAll(<String>[downloaded.id, pending.id]),
      );

      final restoredSong = restarted.songById(downloaded.id);
      expect(restoredSong, isNotNull);
      expect(restoredSong!.audioUrl, audioFile.path);
      expect(restoredSong.isPreview, isFalse);
      expect(restarted.isSongDownloaded(downloaded.id), isTrue);

      restarted.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'startup purges stale New Releases rows and filters restored queue',
    () async {
      final userId = AuthService.instance.currentUserId.isEmpty
          ? 'default_user'
          : AuthService.instance.currentUserId;
      Map<String, dynamic> row(
        String id,
        String title,
        String artist,
        int durationMs,
      ) => {
        'id': id,
        'title': title,
        'artist': artist,
        'duration_ms': durationMs,
      };
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: 'download-new-releases',
        userId: userId,
        title: 'New Releases',
        songs: [
          row(
            'radio-newrelease-opm',
            'OPM Hits 2026 🇵🇭 Trending Filipino Songs & Popular Music Mix',
            'Sunset OPM Hits',
            3299000,
          ),
          row('radio-newrelease-zulu', 'Elinye Ithuba', 'Khuzani', 310000),
          row('radio-newrelease-keep', 'Bagong Kanta', 'Artist A', 240000),
          row(
            'recent-1',
            'Makasarili Malambing',
            'Kristina Dawn, Hev Abi',
            224000,
          ),
        ],
      );
      Map<String, dynamic> queueItem(
        String id,
        String title,
        String artist,
        int durationMs,
      ) => {
        'id': id,
        'title': title,
        'artist': artist,
        'durationMs': durationMs,
        'genre': '',
        'audioUrl': '',
      };
      await LocalDatabase.instance.saveSetting(
        'last_playback_state_v1',
        jsonEncode({
          'currentIndex': 1,
          'positionMs': 0,
          'queue': [
            queueItem(
              'radio-newrelease-opm',
              'OPM Hits 2026 🇵🇭 Trending Filipino Songs & Popular Music Mix',
              'Sunset OPM Hits',
              3299000,
            ),
            queueItem(
              'radio-newrelease-keep',
              'Bagong Kanta',
              'Artist A',
              240000,
            ),
            queueItem(
              'radio-newrelease-zulu',
              'Elinye Ithuba',
              'Khuzani',
              310000,
            ),
            queueItem(
              'recent-1',
              'Makasarili Malambing',
              'Kristina Dawn, Hev Abi',
              224000,
            ),
          ],
        }),
      );

      final controller = MusicPlayerController();
      await controller.loadSavedPlaylists(userId: userId);
      await controller.restorePlaybackStateForTesting();

      expect(controller.songById('radio-newrelease-opm'), isNull);
      expect(controller.songById('radio-newrelease-zulu'), isNull);
      expect(controller.songById('radio-newrelease-keep'), isNotNull);
      expect(
        controller.playlistById('download-new-releases')?.songIds,
        ['radio-newrelease-keep', 'recent-1'],
      );
      expect(
        controller.queue.map((s) => s.id).toSet(),
        {'radio-newrelease-keep', 'recent-1'},
      );
      expect(controller.currentSong?.id, 'radio-newrelease-keep');

      final saved =
          jsonDecode(
                (await LocalDatabase.instance.getSetting(
                  'last_playback_state_v1',
                ))!,
              )
              as Map<String, dynamic>;
      expect(
        (saved['queue'] as List).map((s) => (s as Map)['id']).toSet(),
        {'radio-newrelease-keep', 'recent-1'},
      );
      expect(saved['currentIndex'], 0);

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'downloaded New Releases playlist restores under a stable library id',
    () async {
      final downloaded = radioSong(
        'radio-newrelease-testvideo',
        'Fresh Track',
      );
      final audioFile = File(p.join(cacheDir.path, '${downloaded.id}.webm'));
      createdFiles.add(audioFile);
      await audioFile.writeAsBytes(List<int>.filled(60000, 5), flush: true);

      final station = RadioStation(
        id: RadioDiscoveryService.newReleaseStationId,
        title: 'New Releases',
        artistName: '',
        subtitle: 'Fresh Tagalog and English drops this month',
        backgroundColor: const Color(0xFF7C3AED),
        gradientColors: const [Color(0xFF7C3AED), Color(0xFFEC4899)],
        songs: [downloaded],
      );
      // The station playlist id is `radio-new-releases`, which saved-playlist
      // loading skips because the live station changes over time.
      final playlist = station.toPlaylist();
      expect(playlist.id, 'radio-new-releases');

      final controller = MusicPlayerController();
      final available = await controller.downloadPlaylistSong(
        downloaded,
        playlist: playlist,
        songs: station.songs,
      );
      expect(available, isTrue);
      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final userId = AuthService.instance.currentUserId.isEmpty
          ? 'default_user'
          : AuthService.instance.currentUserId;
      final restarted = MusicPlayerController();
      await restarted.loadSavedPlaylists(userId: userId);

      expect(restarted.playlistById('radio-new-releases'), isNull);
      final restored = restarted.playlistById('download-new-releases');
      expect(restored, isNotNull);
      expect(restored!.title, 'New Releases');
      expect(restored.songIds, contains(downloaded.id));
      expect(restarted.songById(downloaded.id)?.audioUrl, audioFile.path);

      restarted.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'artist radio playlist download persists artist- prefixed playlist and songs',
    () async {
      const stationId = 'artist-sugarfree';
      final song1 = Song(
        id: 'artist-sugarfree-1',
        title: 'Hari ng Sablay',
        artist: 'Sugarfree',
        album: 'Sa Wakas',
        duration: const Duration(minutes: 4, seconds: 32),
        genre: 'OPM',
        imageUrl: 'https://example.com/art.jpg',
        gradientColors: const [],
        plays: '42.3M',
        lyrics: const [],
        isPreview: false,
      );
      final song2 = Song(
        id: 'artist-sugarfree-2',
        title: 'Burnout',
        artist: 'Sugarfree',
        album: 'Sa Wakas',
        duration: const Duration(minutes: 4, seconds: 15),
        genre: 'OPM',
        imageUrl: 'https://example.com/art.jpg',
        gradientColors: const [],
        plays: '78.5M',
        lyrics: const [],
        isPreview: false,
      );

      final audioFile1 = File(p.join(cacheDir.path, '${song1.id}.webm'));
      createdFiles.add(audioFile1);
      await audioFile1.writeAsBytes(List<int>.filled(50000, 1), flush: true);

      final audioFile2 = File(p.join(cacheDir.path, '${song2.id}.webm'));
      createdFiles.add(audioFile2);
      await audioFile2.writeAsBytes(List<int>.filled(55000, 2), flush: true);

      final userId = AuthService.instance.currentUserId.isEmpty
          ? 'default_user'
          : AuthService.instance.currentUserId;

      final controller = MusicPlayerController();
      final playlist = MusicPlaylist(
        id: stationId,
        title: 'Sugarfree Radio',
        subtitle: 'Popular tracks and recommendations',
        gradient: const [],
        songIds: [song1.id, song2.id],
      );

      await controller.downloadPlaylistSongs(
        [song1, song2],
        playlist: playlist,
        title: 'Sugarfree Radio',
        subtitle: 'Popular tracks and recommendations',
      );

      // Verify playlist was saved to local SQLite
      final savedPlaylists = await LocalDatabase.instance
          .getImportedPlaylistsForUser(userId);
      final saved = savedPlaylists.firstWhere(
        (p) => p['id'] == stationId,
        orElse: () => <String, dynamic>{},
      );
      expect(saved.isNotEmpty, isTrue);
      expect(saved['title'], 'Sugarfree Radio');

      final savedSongs = (saved['songs'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      expect(savedSongs.length, 2);
      expect(savedSongs.map((s) => s['id']), containsAll([song1.id, song2.id]));

      // Both songs should be recognized as downloaded
      expect(controller.isSongDownloaded(song1.id), isTrue);
      expect(controller.isSongDownloaded(song2.id), isTrue);

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'downloadPlaylistWithWorkers downloads songs using 3 workers and progressively saves to SQLite',
    () async {
      const stationId = 'worker-test-playlist';
      final songs = List.generate(
        6,
        (i) => Song(
          id: 'spotify-worker-track-$i',
          title: 'Worker Track $i',
          artist: 'Worker Artist',
          album: 'Worker Album',
          duration: const Duration(minutes: 3, seconds: 10),
          genre: 'Pop',
          imageUrl: 'https://example.com/art$i.jpg',
          gradientColors: const [],
          plays: '1.0M',
          lyrics: const [],
          isPreview: false,
        ),
      );

      // Pre-create the offline cached audio files for these tracks so downloadSong succeeds immediately
      for (final s in songs) {
        final audioFile = File(p.join(cacheDir.path, '${s.id}.webm'));
        createdFiles.add(audioFile);
        await audioFile.writeAsBytes(List<int>.filled(55000, 3), flush: true);

        await LocalDatabase.instance.ensureImportedSong(
          id: s.id,
          title: s.title,
          artist: s.artist,
          album: s.album,
          durationMs: s.duration.inMilliseconds,
          imageUrl: s.imageUrl,
        );
      }

      final controller = MusicPlayerController();
      final playlist = MusicPlaylist(
        id: stationId,
        title: '3-Worker Playlist',
        subtitle: 'Concurrent download test',
        gradient: const [],
        songIds: songs.map((s) => s.id).toList(),
      );

      final available = await controller.downloadPlaylistWithWorkers(
        songs,
        playlist: playlist,
        title: '3-Worker Playlist',
        subtitle: 'Concurrent download test',
        workerCount: 3,
      );

      expect(available, 6);
      for (final s in songs) {
        expect(controller.isSongDownloaded(s.id), isTrue);
      }

      // Verify that all songs and playlist are stored in SQLite
      final userId = AuthService.instance.currentUserId.isEmpty
          ? 'default_user'
          : AuthService.instance.currentUserId;
      final savedPlaylists = await LocalDatabase.instance
          .getImportedPlaylistsForUser(userId);
      final saved = savedPlaylists.firstWhere((p) => p['id'] == stationId);
      expect(saved, isNotNull);
      final savedSongs = (saved['songs'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      expect(savedSongs.length, 6);
      for (final s in savedSongs) {
        expect(s['audio_url'], contains('.webm'));
        expect(s['is_preview'], isFalse);
      }

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'fastImportRadioStation triggers auto-download and persists radio playlist for offline mode',
    () async {
      final radioSongs = [
        Song(
          id: 'radio-import-1',
          title: 'Import Song 1',
          artist: 'Radio Artist',
          album: 'Radio Album',
          duration: const Duration(minutes: 3),
          genre: 'Rock',
          imageUrl: '',
          gradientColors: const [],
          plays: '500K',
          lyrics: const [],
          isPreview: false,
        ),
        Song(
          id: 'radio-import-2',
          title: 'Import Song 2',
          artist: 'Radio Artist',
          album: 'Radio Album',
          duration: const Duration(minutes: 4),
          genre: 'Rock',
          imageUrl: '',
          gradientColors: const [],
          plays: '600K',
          lyrics: const [],
          isPreview: false,
        ),
      ];

      for (final s in radioSongs) {
        final audioFile = File(p.join(cacheDir.path, '${s.id}.webm'));
        createdFiles.add(audioFile);
        await audioFile.writeAsBytes(List<int>.filled(60000, 4), flush: true);
      }

      final station = RadioStation(
        id: 'station-fast-import',
        title: 'Fast Import Station',
        artistName: 'Radio Artist',
        subtitle: 'Station for import testing',
        backgroundColor: const Color(0xFF1E3A8A),
        gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
        songs: radioSongs,
      );

      final controller = MusicPlayerController();
      expect(controller.autoDownloadOnImport, isTrue);

      final importedPl = controller.fastImportRadioStation(station);
      expect(importedPl.title, 'Fast Import Station');

      // Wait a short moment for 3-worker download and SQLite persistence to complete
      await Future<void>.delayed(const Duration(milliseconds: 400));

      final userId = AuthService.instance.currentUserId.isEmpty
          ? 'default_user'
          : AuthService.instance.currentUserId;
      final savedPlaylists = await LocalDatabase.instance
          .getImportedPlaylistsForUser(userId);
      final saved = savedPlaylists.firstWhere(
        (p) => p['title'] == 'Fast Import Station',
        orElse: () => <String, dynamic>{},
      );
      expect(saved.isNotEmpty, isTrue);

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'autoDownloadExploreRadios automatically queues and downloads Explore stations with 3 workers',
    () async {
      final songs1 = [
        Song(
          id: 'radio-explore-auto-1',
          title: 'Explore Song 1',
          artist: 'Explore Artist 1',
          album: 'Explore Album 1',
          duration: const Duration(minutes: 3),
          genre: 'Pop',
          imageUrl: '',
          gradientColors: const [],
          plays: '1M',
          lyrics: const [],
          isPreview: false,
        ),
      ];
      final songs2 = [
        Song(
          id: 'radio-explore-auto-2',
          title: 'Explore Song 2',
          artist: 'Explore Artist 2',
          album: 'Explore Album 2',
          duration: const Duration(minutes: 3),
          genre: 'Pop',
          imageUrl: '',
          gradientColors: const [],
          plays: '2M',
          lyrics: const [],
          isPreview: false,
        ),
      ];

      for (final s in [...songs1, ...songs2]) {
        final audioFile = File(p.join(cacheDir.path, '${s.id}.webm'));
        createdFiles.add(audioFile);
        await audioFile.writeAsBytes(List<int>.filled(52000, 5), flush: true);
      }

      final station1 = RadioStation(
        id: 'station-explore-1',
        title: 'Explore Station 1',
        artistName: 'Explore Artist 1',
        subtitle: 'Auto download test station 1',
        backgroundColor: const Color(0xFF1E3A8A),
        gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
        songs: songs1,
      );
      final station2 = RadioStation(
        id: 'station-explore-2',
        title: 'Explore Station 2',
        artistName: 'Explore Artist 2',
        subtitle: 'Auto download test station 2',
        backgroundColor: const Color(0xFF0F766E),
        gradientColors: const [Color(0xFF0F766E), Color(0xFF14B8A6)],
        songs: songs2,
      );

      final controller = MusicPlayerController();
      controller.autoDownloadExploreRadios([station1, station2]);

      // Give 3 workers a brief moment to process the downloads and persist SQLite
      await Future<void>.delayed(const Duration(milliseconds: 350));

      final userId = AuthService.instance.currentUserId.isEmpty
          ? 'default_user'
          : AuthService.instance.currentUserId;
      final savedPlaylists = await LocalDatabase.instance
          .getImportedPlaylistsForUser(userId);

      final saved1 = savedPlaylists.firstWhere(
        (p) => p['id'] == 'radio-station-explore-1',
        orElse: () => <String, dynamic>{},
      );
      final saved2 = savedPlaylists.firstWhere(
        (p) => p['id'] == 'radio-station-explore-2',
        orElse: () => <String, dynamic>{},
      );

      expect(saved1.isNotEmpty, isTrue);
      expect(saved2.isNotEmpty, isTrue);
      expect(controller.isSongDownloaded('radio-explore-auto-1'), isTrue);
      expect(controller.isSongDownloaded('radio-explore-auto-2'), isTrue);

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test('RadioDiscoveryService fallback stations provide non-empty downloadable songs', () {
    final service = RadioDiscoveryService();
    final opmRadios = service.getOpmRadios();
    expect(opmRadios.isNotEmpty, isTrue);
    for (final radio in opmRadios) {
      expect(radio.songs.isNotEmpty, isTrue, reason: 'Station ${radio.id} should have fallback songs');
      for (final s in radio.songs) {
        expect(s.id.startsWith('radio-'), isTrue);
        expect(s.title.isNotEmpty, isTrue);
        expect(s.artist.isNotEmpty, isTrue);
      }
    }

    final globalRadios = service.getGlobalRadios();
    expect(globalRadios.isNotEmpty, isTrue);
    for (final radio in globalRadios) {
      expect(radio.songs.isNotEmpty, isTrue, reason: 'Station ${radio.id} should have fallback songs');
      for (final s in radio.songs) {
        expect(s.id.startsWith('radio-'), isTrue);
        expect(s.title.isNotEmpty, isTrue);
        expect(s.artist.isNotEmpty, isTrue);
      }
    }
  });

  test(
    'Explore radio stations stay strictly in Explored and do not display in Library',
    () async {
      final controller = MusicPlayerController();
      final initialLibraryCount = controller.libraryPlaylists.length;

      final radioStation = RadioDiscoveryService.instance.getPopularRadios().first;
      final radioPlaylist = radioStation.toPlaylist();
      expect(radioPlaylist.id.startsWith('radio-'), isTrue);

      // Pre-create offline cached files so download completes instantly in unit tests
      for (final s in radioStation.songs) {
        final audioFile = File(p.join(cacheDir.path, '${s.id}.webm'));
        createdFiles.add(audioFile);
        await audioFile.writeAsBytes(List<int>.filled(55000, 3), flush: true);

        await LocalDatabase.instance.ensureImportedSong(
          id: s.id,
          title: s.title,
          artist: s.artist,
          album: s.album,
          durationMs: s.duration.inMilliseconds,
          imageUrl: s.imageUrl,
        );
      }

      // Download songs for the Explore radio station
      await controller.downloadPlaylistSongs(
        radioStation.songs,
        playlist: radioPlaylist,
        title: radioStation.title,
        subtitle: radioStation.subtitle,
      );

      // Verify radio playlist is NOT in libraryPlaylists or controller.playlists
      expect(
        controller.libraryPlaylists.any((p) => p.id == radioPlaylist.id),
        isFalse,
      );
      expect(
        controller.playlists.any((p) => p.id == radioPlaylist.id),
        isFalse,
      );
      expect(controller.libraryPlaylists.length, initialLibraryCount);

      // Verify it is accessible via playlistById or exploreRadioPlaylists
      expect(controller.playlistById(radioPlaylist.id), isNotNull);
      expect(
        controller.exploreRadioPlaylists.any((p) => p.id == radioPlaylist.id),
        isTrue,
      );

      // Songs should still be added to allSongs and playable offline
      for (final s in radioStation.songs) {
        expect(controller.songById(s.id), isNotNull);
      }

      // Simulate restart
      final userId = AuthService.instance.currentUserId.isEmpty
          ? 'default_user'
          : AuthService.instance.currentUserId;
      final restarted = MusicPlayerController();
      await restarted.loadSavedPlaylists(userId: userId);

      expect(
        restarted.libraryPlaylists.any((p) => p.id == radioPlaylist.id),
        isFalse,
      );
      expect(
        restarted.playlists.any((p) => p.id == radioPlaylist.id),
        isFalse,
      );
      expect(restarted.playlistById(radioPlaylist.id), isNotNull);

      controller.dispose();
      restarted.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'Explore radio download stays out of a same-titled Spotify import',
    () async {
      final controller = MusicPlayerController()..autoDownloadOnImport = false;
      final imported = controller.importSpotifyTracks(
        playlistName: 'Maroon 5 Radio',
        tracks: const [
          SpotifyImportedTrack(
            spotifyId: 'mapsSpotifyId123456',
            title: 'Maps',
            artist: 'Maroon 5',
            album: 'V',
            duration: Duration(minutes: 3, seconds: 10),
          ),
        ],
      );

      final radioTrack = Song(
        id: 'radio-dyn-999999',
        title: 'Maps',
        artist: 'Maroon 5',
        album: 'V',
        duration: const Duration(minutes: 3, seconds: 10),
        genre: 'Pop',
        imageUrl: '',
        gradientColors: const [],
        plays: '',
        lyrics: const [],
        isPreview: false,
      );
      final audioFile = File(p.join(cacheDir.path, '${radioTrack.id}.webm'));
      createdFiles.add(audioFile);
      await audioFile.writeAsBytes(List<int>.filled(60000, 8), flush: true);

      final station = RadioStation(
        id: 'station-maroon-5',
        title: 'Maroon 5 Radio',
        artistName: 'Maroon 5',
        subtitle: 'Popular tracks',
        backgroundColor: const Color(0xFF1E3A8A),
        gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
        songs: [radioTrack],
      );
      final radioPlaylist = station.toPlaylist();

      await controller.downloadPlaylistSongs(
        [radioTrack],
        playlist: radioPlaylist,
        title: station.title,
        subtitle: station.subtitle,
      );

      final libraryPlaylist = controller.playlistById(imported.playlistId)!;
      expect(
        libraryPlaylist.songIds,
        isNot(contains(radioTrack.id)),
        reason: 'Explore radio tracks must not be merged into a library import',
      );
      expect(controller.songsForPlaylist(imported.playlistId), hasLength(1));
      expect(
        controller.exploreRadioPlaylists.any((p) => p.id == radioPlaylist.id),
        isTrue,
      );

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'original_refilter_v8 clears stale cache, keeps downloads, and purges orphans',
    () async {
      final tempCacheDir = Directory(
        p.join(Directory.systemTemp.path, 'pulse_streaming_cache'),
      );
      await tempCacheDir.create(recursive: true);
      final staleRadioFile = File(
        p.join(tempCacheDir.path, 'radio-bnb-1.webm'),
      );
      final staleDynFile = File(
        p.join(tempCacheDir.path, 'radio-dyn-stale.webm'),
      );
      final staleImportFile = File(
        p.join(tempCacheDir.path, 'spotify-imported-1.webm'),
      );
      final downloadedFile = File(
        p.join(cacheDir.path, 'radio-downloaded-1.webm'),
      );
      final localFile = File(p.join(cacheDir.path, 'local-keep.webm'));
      for (final f in [
        staleRadioFile,
        staleDynFile,
        staleImportFile,
        downloadedFile,
        localFile,
      ]) {
        createdFiles.add(f);
        await f.writeAsBytes(List<int>.filled(60000, 9), flush: true);
      }

      await LocalDatabase.instance.ensureImportedSong(
        id: 'spotify-imported-1',
        title: 'Imported Track',
        artist: 'Artist',
        audioUrl: staleImportFile.path,
        isPreview: true,
        isYouTubeAudio: true,
        youtubeVideoId: 'stale-video-id',
      );
      await LocalDatabase.instance.ensureImportedSong(
        id: 'radio-downloaded-1',
        title: 'Downloaded Track',
        artist: 'Artist',
        audioUrl: downloadedFile.path,
        isYouTubeAudio: true,
        youtubeVideoId: 'downloaded-video-id',
      );
      await LocalDatabase.instance.ensureImportedSong(
        id: 'local-keep',
        title: 'Local Track',
        artist: 'Local Artist',
        audioUrl: localFile.path,
      );
      await LocalDatabase.instance.saveSetting(
        'cached_trending_radios',
        jsonEncode([
          {
            'id': 'station-stale',
            'title': 'Stale Station',
            'artistName': 'Ben&Ben',
            'subtitle': '',
            'backgroundColor': 0xFF1E3A8A,
            'gradientColors': [0xFF1E3A8A, 0xFF3B82F6],
            'songs': [
              {
                'id': 'radio-dyn-stale',
                'title': 'Stale',
                'artist': 'Ben&Ben',
              },
            ],
          },
        ]),
      );

      final controller = MusicPlayerController();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await controller.runOriginalRefilterV8ForTesting();

      final importedRow = await LocalDatabase.instance.getImportedSong(
        'spotify-imported-1',
      );
      expect(importedRow!['audio_url'], '');
      expect(importedRow['is_preview'], 0);
      expect(importedRow['is_youtube_audio'], 0);
      expect(importedRow['youtube_video_id'], '');
      final downloadedRow = await LocalDatabase.instance.getImportedSong(
        'radio-downloaded-1',
      );
      expect(downloadedRow!['audio_url'], downloadedFile.path);
      expect(downloadedRow['youtube_video_id'], 'downloaded-video-id');
      final localRow = await LocalDatabase.instance.getImportedSong(
        'local-keep',
      );
      expect(localRow!['audio_url'], localFile.path);

      expect(await staleRadioFile.exists(), isFalse);
      expect(await staleDynFile.exists(), isFalse);
      expect(await staleImportFile.exists(), isFalse);
      expect(await downloadedFile.exists(), isTrue);
      expect(await localFile.exists(), isTrue);
      expect(
        await LocalDatabase.instance.getSetting('original_refilter_v8'),
        'done',
      );

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'original_refilter_v8 discards an HLS download that started before cleanup',
    () async {
      const songId = 'radio-hls-race';
      final streamingDir = Directory(
        p.join(Directory.systemTemp.path, 'pulse_streaming_cache'),
      );
      await streamingDir.create(recursive: true);
      final target = File(p.join(streamingDir.path, '$songId.m4a'));
      final temp = File(p.join(streamingDir.path, '$songId.hls.tmp'));
      createdFiles.addAll([target, temp]);
      await LocalDatabase.instance.ensureImportedSong(
        id: songId,
        title: 'Race Track',
        artist: 'Artist',
      );

      final started = Completer<void>();
      final release = Completer<void>();
      MusicPlayerController.debugHlsDownloadOverride = ({
        required playlistUrl,
        required target,
      }) async {
        await target.writeAsBytes(List<int>.filled(60000, 7), flush: true);
        started.complete();
        await release.future;
        return 60000;
      };

      final controller = MusicPlayerController()..autoDownloadOnImport = false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final song = radioSong(
        songId,
        'Race Track',
        audioUrl: 'https://playback.media-streaming.soundcloud.cloud/a.m3u8',
      );
      final materializing = controller.materializeHlsAudioForTesting(song);
      await started.future;
      await controller.runOriginalRefilterV8ForTesting();
      release.complete();

      expect(await materializing, isFalse);
      expect(await target.exists(), isFalse);
      expect(await temp.exists(), isFalse);
      expect(song.audioUrl, isNot(target.path));
      final row = await LocalDatabase.instance.getImportedSong(songId);
      expect(row?['audio_url'] ?? '', isNot(target.path));

      MusicPlayerController.debugHlsDownloadOverride = null;
      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'original_refilter_v8 gates a new HLS materialisation until cleanup finishes',
    () async {
      const songId = 'radio-hls-gated';
      final streamingDir = Directory(
        p.join(Directory.systemTemp.path, 'pulse_streaming_cache'),
      );
      await streamingDir.create(recursive: true);
      final target = File(p.join(streamingDir.path, '$songId.m4a'));
      createdFiles.add(target);
      await LocalDatabase.instance.ensureImportedSong(
        id: songId,
        title: 'Gated Track',
        artist: 'Artist',
      );

      MusicPlayerController.debugHlsDownloadOverride = ({
        required playlistUrl,
        required target,
      }) async {
        await target.writeAsBytes(List<int>.filled(60000, 7), flush: true);
        return 60000;
      };

      final controller = MusicPlayerController()..autoDownloadOnImport = false;
      // Let controller startup finish so _loadPersistedRetryState cannot
      // consume the one-shot settings override below.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final cleanupEntered = Completer<void>();
      final releaseSettings = Completer<void>();
      LocalDatabase.debugGetAllSettingsOverride = () async {
        LocalDatabase.debugGetAllSettingsOverride = null;
        if (!cleanupEntered.isCompleted) cleanupEntered.complete();
        await releaseSettings.future;
        return <String, String>{};
      };
      final cleanup = controller.runOriginalRefilterV8ForTesting();
      await cleanupEntered.future;
      final song = radioSong(
        songId,
        'Gated Track',
        audioUrl: 'https://playback.media-streaming.soundcloud.cloud/b.m3u8',
      );
      final materializing = controller.materializeHlsAudioForTesting(song);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await target.exists(), isFalse);

      releaseSettings.complete();
      await cleanup;
      expect(await materializing, isTrue);
      expect(await target.exists(), isTrue);
      expect(song.audioUrl, target.path);
      final row = await LocalDatabase.instance.getImportedSong(songId);
      expect(row!['audio_url'], target.path);

      MusicPlayerController.debugHlsDownloadOverride = null;
      LocalDatabase.debugGetAllSettingsOverride = null;
      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'fastImportRadioStation does not add a duplicate song to a same-titled playlist',
    () async {
      final controller = MusicPlayerController()..autoDownloadOnImport = false;
      final imported = controller.importSpotifyTracks(
        playlistName: 'Hev Abi Radio',
        tracks: const [
          SpotifyImportedTrack(
            spotifyId: 'makasarili1234567890',
            title: 'Makasarili Malambing',
            artist: 'Hev Abi',
            album: 'Makasarili Malambing',
            duration: Duration(minutes: 3, seconds: 20),
          ),
        ],
      );

      final station = RadioStation(
        id: 'station-hev-abi',
        title: 'Hev Abi Radio',
        artistName: 'Hev Abi',
        subtitle: 'Popular tracks',
        backgroundColor: const Color(0xFF1E3A8A),
        gradientColors: const [Color(0xFF1E3A8A), Color(0xFF3B82F6)],
        songs: [
          Song(
            id: 'radio-hev-dup-1',
            title: 'Makasarili Malambing',
            artist: 'Hev Abi',
            album: 'Makasarili Malambing',
            duration: const Duration(minutes: 3, seconds: 20),
            genre: 'Hip-Hop',
            imageUrl: '',
            gradientColors: const [],
            plays: '',
            lyrics: const [],
            isPreview: false,
          ),
        ],
      );

      final playlist = controller.fastImportRadioStation(station);
      expect(playlist.id, imported.playlistId);
      expect(playlist.songIds, hasLength(1));
      expect(playlist.songIds, isNot(contains('radio-hev-dup-1')));
      expect(controller.songsForPlaylist(playlist.id), hasLength(1));

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );
}
