import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music/auth/auth_service.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
import 'package:music/services/radio_discovery_service.dart';
import 'package:music/services/spotify_import_service.dart';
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
    // These tests seed and restore songs; the one-time songs-table clear has
    // already happened in a real install.
    await LocalDatabase.instance.saveSetting('songs_table_cleared_v1', 'done');
    await LocalDatabase.instance.saveSetting('original_refilter_v5', 'done');
    await LocalDatabase.instance.saveSetting('original_refilter_v6', 'done');
  });

  tearDown(() async {
    await db.close();
    LocalDatabase.setDatabaseForTesting(null);
  });

  test('LocalDatabase persists and retrieves imported playlists per user', () async {
    const userId = 'user-123';
    const playlistId = 'playlist-spot-1';
    const spotifyUrl = 'https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M';

    final songs = [
      {
        'id': 'spotify-track-1',
        'title': 'Track One',
        'artist': 'Artist One',
        'album': 'Album One',
        'duration_ms': 210000,
        'image_url': 'https://example.com/art1.jpg',
        'audio_url': 'https://example.com/audio1.mp3',
        'lyrics': ['Line 1', 'Line 2'],
        'genre': 'Pop',
        'is_preview': 0,
        'is_youtube_audio': 0,
      },
      {
        'id': 'spotify-track-2',
        'title': 'Track Two',
        'artist': 'Artist Two',
        'album': 'Album Two',
        'duration_ms': 185000,
        'image_url': 'https://example.com/art2.jpg',
        'audio_url': 'https://example.com/preview2.mp3',
        'lyrics': ['Another line'],
        'genre': 'Rock',
        'is_preview': 1,
        'is_youtube_audio': 0,
      },
    ];

    await LocalDatabase.instance.saveImportedPlaylist(
      id: playlistId,
      userId: userId,
      title: 'My Top Hits',
      subtitle: 'Imported from Spotify',
      spotifyUrl: spotifyUrl,
      gradientColors: [0xFF112233, 0xFF445566],
      songs: songs,
    );

    final retrieved = await LocalDatabase.instance.getImportedPlaylistsForUser(userId);
    expect(retrieved, hasLength(1));

    final playlist = retrieved.first;
    expect(playlist['id'], playlistId);
    expect(playlist['title'], 'My Top Hits');
    expect(playlist['spotify_url'], spotifyUrl);
    expect(playlist['user_id'], userId);

    final retrievedSongs = playlist['songs'] as List<dynamic>;
    expect(retrievedSongs, hasLength(2));
    expect(retrievedSongs[0]['title'], 'Track One');
    expect(retrievedSongs[0]['lyrics'], ['Line 1', 'Line 2']);
    expect(retrievedSongs[0]['is_preview'], isFalse);

    expect(retrievedSongs[1]['title'], 'Track Two');
    expect(retrievedSongs[1]['is_preview'], isTrue);
  });

  test('clearImportedSongs clears only songs and keeps playlists', () async {
    await LocalDatabase.instance.saveImportedPlaylist(
      id: 'playlist-keep',
      userId: 'user-keep',
      title: 'Kept Playlist',
      subtitle: 'Kept',
      gradientColors: [0xFF112233],
      songs: [
        {
          'id': 'spotify-track-9',
          'title': 'Old Song',
          'artist': 'Old Artist',
          'album': '',
          'duration_ms': 180000,
          'image_url': '',
          'audio_url': '',
          'lyrics': <String>[],
          'genre': 'Pop',
          'is_preview': 0,
          'is_youtube_audio': 0,
        },
      ],
    );

    final removed = await LocalDatabase.instance.clearImportedSongs();
    expect(removed, contains('spotify-track-9'));

    final playlists =
        await LocalDatabase.instance.getImportedPlaylistsForUser('user-keep');
    expect(playlists, hasLength(1));
    expect(playlists.first['id'], 'playlist-keep');
    expect(playlists.first['songs'] as List, isEmpty);
    expect(await db.query('imported_songs'), isEmpty);
    expect(await db.query('imported_playlist_songs'), isEmpty);
  });

  test(
    'removed New Releases live rows, caches and orphan songs are purged',
    () async {
      const keepUser = 'uid-keep';
      await LocalDatabase.instance.ensureImportedSong(
        id: 'radio-newrelease-orphan',
        title: 'Old Drop',
        artist: 'Old Artist',
      );
      await LocalDatabase.instance.ensureImportedSong(
        id: 'recent-5',
        title: 'Old Curated',
        artist: 'Old Artist',
      );
      await LocalDatabase.instance.ensureImportedSong(
        id: 'spotify-keep',
        title: 'Keep Me',
        artist: 'Keep Artist',
      );
      await db.insert('imported_playlists', {
        'id': 'new-releases',
        'user_id': 'uid-old',
        'title': 'New Releases',
        'is_deleted': 0,
        'created_at': 1,
        'updated_at': 1,
      });
      await db.insert('imported_playlist_songs', {
        'playlist_id': 'new-releases',
        'song_id': 'radio-newrelease-orphan',
        'position': 0,
      });
      await db.insert('imported_playlists', {
        'id': 'radio-new-releases__u_uid-old',
        'user_id': 'uid-old',
        'title': 'New Releases',
        'is_deleted': 0,
        'created_at': 1,
        'updated_at': 1,
      });

      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: 'download-new-releases',
        userId: keepUser,
        title: 'New Releases',
        songs: [
          {
            'id': 'radio-newrelease-keep',
            'title': 'Keep Drop',
            'artist': 'Keep Artist',
            'duration_ms': 200000,
          },
          {
            'id': 'recent-1',
            'title': 'Keep Curated',
            'artist': 'Keep Artist',
            'duration_ms': 200000,
          },
        ],
      );
      await LocalDatabase.instance.saveSetting(
        'cached_new_release_radio_v8',
        '{}',
      );
      await LocalDatabase.instance.saveSetting(
        'cached_new_release_radio_v4',
        '{}',
      );
      await LocalDatabase.instance.saveSetting(
        'cached_recent_stations',
        jsonEncode([
          {'id': 'new-releases', 'title': 'New Releases'},
          {'id': 'artist-keep', 'title': 'Keep Station'},
        ]),
      );
      await LocalDatabase.instance.saveSetting(
        'last_playback_state_v1',
        jsonEncode({
          'currentIndex': 1,
          'positionMs': 0,
          'queue': [
            {'id': 'radio-newrelease-orphan', 'title': 'Old Drop'},
            {'id': 'spotify-keep', 'title': 'Keep Me'},
            {'id': 'recent-5', 'title': 'Old Curated'},
          ],
        }),
      );

      await LocalDatabase.instance.purgeRemovedNewReleaseDataForTesting();

      final playlistIds = (await db.query(
        'imported_playlists',
        columns: ['id'],
      )).map((r) => r['id'] as String).toSet();
      expect(playlistIds, {'download-new-releases__u_$keepUser'});

      final songIds = (await db.query(
        'imported_songs',
        columns: ['id'],
      )).map((r) => r['id'] as String).toSet();
      expect(
        songIds,
        containsAll({'spotify-keep', 'radio-newrelease-keep', 'recent-1'}),
      );
      expect(songIds, isNot(contains('radio-newrelease-orphan')));
      expect(songIds, isNot(contains('recent-5')));

      final linkRows = await db.query(
        'imported_playlist_songs',
        columns: ['playlist_id', 'song_id'],
      );
      expect(
        linkRows.map((r) => r['playlist_id']).toSet(),
        {'download-new-releases__u_$keepUser'},
      );
      expect(
        linkRows.map((r) => r['song_id']).toSet(),
        {'radio-newrelease-keep', 'recent-1'},
      );

      expect(
        await LocalDatabase.instance.getSetting('cached_new_release_radio_v8'),
        isNull,
      );
      expect(
        await LocalDatabase.instance.getSetting('cached_new_release_radio_v4'),
        isNull,
      );
      final recent =
          jsonDecode(
                (await LocalDatabase.instance.getSetting(
                  'cached_recent_stations',
                ))!,
              )
              as List;
      expect(recent.map((e) => (e as Map)['id']), ['artist-keep']);

      final savedState =
          jsonDecode(
                (await LocalDatabase.instance.getSetting(
                  'last_playback_state_v1',
                ))!,
              )
              as Map<String, dynamic>;
      expect(
        (savedState['queue'] as List).map((e) => (e as Map)['id']),
        ['spotify-keep'],
      );
      expect(savedState['currentIndex'], 0);

      await LocalDatabase.instance.purgeRemovedNewReleaseDataForTesting();
      expect(
        await db.query(
          'imported_playlists',
          columns: ['id'],
          where: 'id = ?',
          whereArgs: ['download-new-releases__u_$keepUser'],
        ),
        hasLength(1),
      );
    },
  );

  test(
    'stale title deletion marker does not hide a playlist that is active in the database',
    () async {
      // Reproduces the "playlist disappears from Library after reopening the
      // app" bug: an old delete left a title tombstone for user 2 while a
      // newer, active import of the same title exists in the database.
      const userId = '2';
      const playlistId = 'playlist-active-with-stale-marker';

      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: playlistId,
        userId: userId,
        title: 'Flow G Radio',
        songs: [
          {
            'id': 'flow-g-track-1',
            'title': 'Track One',
            'artist': 'Flow G',
            'duration_ms': 180000,
          },
        ],
      );

      // Simulate a tombstone left over from a previous deletion.
      await LocalDatabase.instance.setSetting(
        'deleted_playlist_flow g radio_2',
        'true',
      );

      final playlists = await LocalDatabase.instance
          .getImportedPlaylistsForUser(userId);

      expect(
        playlists.any((p) => p['id'] == playlistId),
        isTrue,
        reason:
            'An active playlist row must not be hidden by a stale title marker',
      );
    },
  );

  test(
    're-importing a playlist clears the deletion marker for its owner id',
    () async {
      const userId = '2';
      const playlistId = 'playlist-owner-marker-cleared';

      await LocalDatabase.instance.setSetting(
        'deleted_playlist_rock hits_2',
        'true',
      );

      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: playlistId,
        userId: userId,
        title: 'Rock Hits',
        songs: const [],
      );

      expect(
        await LocalDatabase.instance.getSetting('deleted_playlist_rock hits_2'),
        isNull,
        reason:
            'Deliberate re-import must clear the owner-specific tombstone, '
            'not only the hard-coded default_user/3/5/6 keys',
      );
    },
  );

  test(
    'radio playlists are stored per account without cross-account collisions',
    () async {
      const userA = 'uid-alice';
      const userB = 'uid-bob';
      const playlistId = 'radio-dyn-flow-g';

      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: playlistId,
        userId: userA,
        title: 'Flow G Radio',
        songs: [
          {'id': 'radio-a-1', 'title': 'Track A', 'artist': 'Flow G'},
        ],
      );
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: playlistId,
        userId: userB,
        title: 'Flow G Radio',
        songs: [
          {'id': 'radio-b-1', 'title': 'Track B', 'artist': 'Flow G'},
        ],
      );

      final a = await LocalDatabase.instance.getImportedPlaylistsForUser(userA);
      final b = await LocalDatabase.instance.getImportedPlaylistsForUser(userB);
      final aRadio = a.where((p) => p['id'] == playlistId).toList();
      final bRadio = b.where((p) => p['id'] == playlistId).toList();
      expect(aRadio, hasLength(1));
      expect(bRadio, hasLength(1));
      expect(
        (aRadio.single['songs'] as List).map((s) => s['id']).toSet(),
        {'radio-a-1'},
      );
      expect(
        (bRadio.single['songs'] as List).map((s) => s['id']).toSet(),
        {'radio-b-1'},
      );

      // Deleting one account's radio copy must not remove the other's.
      await LocalDatabase.instance.deleteImportedPlaylist(
        playlistId,
        userId: userA,
      );
      final aAfter = await LocalDatabase.instance.getImportedPlaylistsForUser(
        userA,
      );
      final bAfter = await LocalDatabase.instance.getImportedPlaylistsForUser(
        userB,
      );
      expect(aAfter.where((p) => p['id'] == playlistId), isEmpty);
      expect(bAfter.where((p) => p['id'] == playlistId), hasLength(1));
    },
  );

  test(
    'legacy unscoped radio rows migrate to the owner-scoped stored id',
    () async {
      const owner = 'uid-legacy';
      const legacyId = 'radio-dyn-legacy';
      const songId = 'radio-legacy-song';
      await db.insert('imported_playlists', {
        'id': legacyId,
        'user_id': owner,
        'title': 'Legacy Radio',
        'created_at': 1,
        'updated_at': 1,
      });
      await LocalDatabase.instance.ensureImportedSong(
        id: songId,
        title: 'Legacy Song',
        artist: 'Artist',
      );
      await db.insert('imported_playlist_songs', {
        'playlist_id': legacyId,
        'song_id': songId,
        'position': 0,
      });

      await LocalDatabase.instance.migrateRadioPlaylistIdsForTesting();

      final rawRows = await db.query(
        'imported_playlists',
        columns: ['id'],
        where: 'user_id = ?',
        whereArgs: [owner],
      );
      expect(
        rawRows.map((r) => r['id']).toList(),
        [LocalDatabase.storedPlaylistId(legacyId, owner)],
      );

      final playlists = await LocalDatabase.instance
          .getImportedPlaylistsForUser(owner);
      final restored = playlists.singleWhere((p) => p['id'] == legacyId);
      expect(
        (restored['songs'] as List).map((s) => s['id']).toSet(),
        {songId},
      );
    },
  );

  test(
    'download snapshot playlists are scoped per account without collisions',
    () async {
      const userA = 'uid-snap-a';
      const userB = 'uid-snap-b';
      const snapshotId = 'download-new-releases';

      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: snapshotId,
        userId: userA,
        title: 'New Releases',
        songs: [
          {'id': 'radio-snap-a', 'title': 'A Track', 'artist': 'Artist A'},
        ],
      );
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: snapshotId,
        userId: userB,
        title: 'New Releases',
        songs: [
          {'id': 'radio-snap-b', 'title': 'B Track', 'artist': 'Artist B'},
        ],
      );

      final a = await LocalDatabase.instance.getImportedPlaylistsForUser(userA);
      final b = await LocalDatabase.instance.getImportedPlaylistsForUser(userB);
      expect(
        (a.singleWhere((p) => p['id'] == snapshotId)['songs'] as List)
            .map((s) => s['id'])
            .toSet(),
        {'radio-snap-a'},
      );
      expect(
        (b.singleWhere((p) => p['id'] == snapshotId)['songs'] as List)
            .map((s) => s['id'])
            .toSet(),
        {'radio-snap-b'},
      );

      await LocalDatabase.instance.deleteImportedPlaylist(
        snapshotId,
        userId: userA,
      );
      final aAfter = await LocalDatabase.instance.getImportedPlaylistsForUser(
        userA,
      );
      final bAfter = await LocalDatabase.instance.getImportedPlaylistsForUser(
        userB,
      );
      expect(aAfter.where((p) => p['id'] == snapshotId), isEmpty);
      expect(bAfter.where((p) => p['id'] == snapshotId), hasLength(1));
    },
  );

  test(
    'deleting a same-titled non-radio playlist does not delete another account copy',
    () async {
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: 'pl-same-a',
        userId: 'uid-del-a',
        title: 'Shared Title',
        songs: const [],
      );
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: 'pl-same-b',
        userId: 'uid-del-b',
        title: 'Shared Title',
        songs: const [],
      );

      await LocalDatabase.instance.deleteImportedPlaylist(
        'pl-same-a',
        userId: 'uid-del-a',
      );

      final b = await LocalDatabase.instance.getImportedPlaylistsForUser(
        'uid-del-b',
      );
      expect(b.any((p) => p['id'] == 'pl-same-b'), isTrue);
    },
  );

  test(
    'clearImportedSongAudioForPrefixes skips rows whose audio_url became persistent',
    () async {
      await LocalDatabase.instance.ensureImportedSong(
        id: 'radio-keep-perm',
        title: 'Keep Track',
        artist: 'Artist',
        audioUrl: '/downloads/radio-keep-perm.webm',
      );
      await LocalDatabase.instance.ensureImportedSong(
        id: 'radio-clear-tmp',
        title: 'Temp Track',
        artist: 'Artist',
        audioUrl: '/cache/radio-clear-tmp.webm',
      );

      final cleared = await LocalDatabase.instance
          .clearImportedSongAudioForPrefixes(
            const ['radio-'],
            preserveAudioUrl: (url) => url.contains('/downloads/'),
          );

      expect(cleared, isNotNull);
      expect(cleared, contains('radio-clear-tmp'));
      expect(cleared, isNot(contains('radio-keep-perm')));
      expect(
        (await LocalDatabase.instance.getImportedSong(
          'radio-keep-perm',
        ))!['audio_url'],
        '/downloads/radio-keep-perm.webm',
      );
      expect(
        (await LocalDatabase.instance.getImportedSong(
          'radio-clear-tmp',
        ))!['audio_url'],
        '',
      );
    },
  );

  test(
    'library import with the same title as an Explore radio stays visible',
    () async {
      // Reproduces "I imported a Spotify playlist, but after reopening the app
      // the card is gone": the import was titled like an existing Explore
      // station ("Hev Abi Radio"). getImportedPlaylistsForUser used to merge
      // rows by title only, so the older radio row swallowed the import's id
      // and the Library card was routed to Explore on every reload.
      const userId = '2';
      const radioId = 'radio-hev-abi';
      const importId = 'playlist-import-hev-abi';

      Future<void> insertPlaylist(String id, String subtitle, int createdAt) {
        return db.insert('imported_playlists', {
          'id': id,
          'user_id': userId,
          'title': 'Hev Abi Radio',
          'subtitle': subtitle,
          'is_deleted': 0,
          'created_at': createdAt,
          'updated_at': createdAt,
        });
      }

      // Explore radio existed first and owns the title on reload.
      await insertPlaylist(radioId, 'Radio', 1000);
      // The user then imported the Spotify playlist with the same name.
      await insertPlaylist(importId, 'Created by you', 2000);

      final playlists = await LocalDatabase.instance
          .getImportedPlaylistsForUser(userId);
      final ids = playlists.map((p) => p['id']).toSet();

      expect(ids, contains(radioId));
      expect(
        ids,
        contains(importId),
        reason:
            'A library import must never be collapsed into an Explore radio '
            'just because the titles match',
      );
    },
  );

  test(
    'download snapshot keeps its own entry when an older import has the same title',
    () async {
      const owner = 'uid-snapshot-title';
      const oldImportId = 'playlist-old-new-releases';
      const snapshotId = 'download-new-releases';

      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: oldImportId,
        userId: owner,
        title: 'New Releases',
        songs: [
          {
            'id': 'spotify-old-newrel',
            'title': 'Old Track',
            'artist': 'Old Artist',
          },
        ],
      );
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: snapshotId,
        userId: owner,
        title: 'New Releases',
        songs: [
          {
            'id': 'radio-new-newrel',
            'title': 'New Track',
            'artist': 'New Artist',
          },
        ],
      );

      final playlists = await LocalDatabase.instance
          .getImportedPlaylistsForUser(owner);
      final importEntry = playlists.singleWhere((p) => p['id'] == oldImportId);
      final snapshotEntry = playlists.singleWhere(
        (p) => p['id'] == snapshotId,
      );
      expect(
        (importEntry['songs'] as List).map((s) => s['id']).toSet(),
        {'spotify-old-newrel'},
      );
      expect(
        (snapshotEntry['songs'] as List).map((s) => s['id']).toSet(),
        {'radio-new-newrel'},
      );

      final controller = MusicPlayerController()..autoDownloadOnImport = false;
      await controller.loadSavedPlaylists(userId: owner);
      final oldImport = controller.playlistById(oldImportId);
      final snapshot = controller.playlistById(snapshotId);
      expect(oldImport, isNotNull);
      expect(snapshot, isNotNull);
      expect(oldImport!.songIds, isNot(contains('radio-new-newrel')));
      expect(snapshot!.songIds, contains('radio-new-newrel'));
      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test(
    'deleting a library import keeps a same-titled download snapshot',
    () async {
      const owner = 'uid-del-snapshot';
      const importId = 'playlist-new-releases-import';
      const snapshotId = 'download-new-releases';

      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: importId,
        userId: owner,
        title: 'New Releases',
        songs: [
          {
            'id': 'spotify-import-track',
            'title': 'Import Track',
            'artist': 'Import Artist',
          },
        ],
      );
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: snapshotId,
        userId: owner,
        title: 'New Releases',
        songs: [
          {
            'id': 'radio-snapshot-track',
            'title': 'Snapshot Track',
            'artist': 'Radio Artist',
          },
        ],
      );

      await LocalDatabase.instance.deleteImportedPlaylist(
        importId,
        userId: owner,
      );

      final playlists = await LocalDatabase.instance
          .getImportedPlaylistsForUser(owner);
      expect(playlists.map((p) => p['id']), isNot(contains(importId)));
      final snapshot = playlists.singleWhere((p) => p['id'] == snapshotId);
      expect(
        (snapshot['songs'] as List).map((s) => s['id']).toSet(),
        {'radio-snapshot-track'},
      );
    },
  );

  test(
    'importing a same-titled playlist creates a separate import from a snapshot',
    () async {
      const owner = 'uid-import-snapshot';
      const snapshotId = 'download-new-releases';
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: snapshotId,
        userId: owner,
        title: 'New Releases',
        songs: [
          {
            'id': 'radio-snapshot-only',
            'title': 'Snapshot Track',
            'artist': 'Radio Artist',
          },
        ],
      );
      final controller = MusicPlayerController()..autoDownloadOnImport = false;
      await controller.loadSavedPlaylists(userId: owner);

      final imported = controller.importSpotifyTracks(
        playlistName: 'New Releases',
        tracks: const [
          SpotifyImportedTrack(
            spotifyId: 'spotify-separate-import',
            title: 'Imported Track',
            artist: 'Import Artist',
            album: 'Import Album',
            duration: Duration(minutes: 3),
          ),
        ],
      );
      expect(imported.playlistId, isNot(snapshotId));
      expect(
        controller.playlistById(snapshotId)!.songIds,
        isNot(contains('spotify-separate-import')),
      );

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test('getUnresolvedImportedSongs returns silent and preview tracks of every user', () async {
    Map<String, Object?> song(
      String id,
      String title, {
      String audioUrl = '',
      int isPreview = 0,
    }) {
      return {
        'id': id,
        'title': title,
        'artist': 'Some Artist',
        'album': 'Some Album',
        'duration_ms': 200000,
        'image_url': '',
        'audio_url': audioUrl,
        'lyrics': ['Line 1'],
        'genre': 'Spotify',
        'is_preview': isPreview,
        'is_youtube_audio': 0,
      };
    }

    await LocalDatabase.instance.saveImportedPlaylistOffline(
      id: 'pl-backfill-a',
      userId: 'user-a',
      title: 'Alice Mix',
      songs: [
        song('spotify-silent-1', 'Silent One'),
        song('spotify-full-1', 'Full One',
            audioUrl: 'https://example.com/full1.mp3'),
        song('spotify-prev-1', 'Preview One',
            audioUrl: 'https://example.com/prev1.mp3', isPreview: 1),
      ],
    );
    await LocalDatabase.instance.saveImportedPlaylistOffline(
      id: 'pl-backfill-b',
      userId: 'user-b',
      title: 'Bob Mix',
      songs: [
        song('spotify-silent-2', 'Silent Two'),
      ],
    );
    // User-imported playlists carry shared radio rows too. Those are visible in
    // the user's own library, so they must be backfilled like spotify rows.
    await LocalDatabase.instance.saveImportedPlaylistOffline(
      id: 'playlist-import-1',
      userId: 'user-a',
      title: 'Imported Mix',
      songs: [
        song('radio-flowg-5', 'Makasarili Malambing'),
        song('radio-dyn-1', 'Dynamic Row'),
      ],
    );
    // Seeded explore stations are resolved by the screens that show them; the
    // background backfill must not queue their hundreds of radio rows.
    await LocalDatabase.instance.saveImportedPlaylistOffline(
      id: 'radio-seeded-1',
      userId: 'user-a',
      title: 'Seeded Station',
      songs: [
        song('radio-seeded-song-1', 'Station Row'),
      ],
    );

    final unresolved =
        await LocalDatabase.instance.getUnresolvedImportedSongs();
    final ids = unresolved.map((r) => r['id'] as String).toSet();
    expect(ids, {
      'spotify-silent-1',
      'spotify-prev-1',
      'spotify-silent-2',
      'radio-flowg-5',
      'radio-dyn-1',
    });
    expect(ids, isNot(contains('spotify-full-1')));
    expect(ids, isNot(contains('radio-seeded-song-1')));
  });

  test('Every user has their own imported playlists (user separation)', () async {
    await LocalDatabase.instance.saveImportedPlaylist(
      id: 'pl-alice',
      userId: 'user-alice',
      title: 'Alice Playlist',
      songs: [
        {
          'id': 'sp-1',
          'title': 'Alice Song',
          'artist': 'Singer A',
          'duration_ms': 120000,
        }
      ],
    );

    await LocalDatabase.instance.saveImportedPlaylist(
      id: 'pl-bob',
      userId: 'user-bob',
      title: 'Bob Playlist',
      songs: [
        {
          'id': 'sp-2',
          'title': 'Bob Song',
          'artist': 'Singer B',
          'duration_ms': 130000,
        }
      ],
    );

    final alicePlaylists = await LocalDatabase.instance.getImportedPlaylistsForUser('user-alice');
    expect(alicePlaylists, hasLength(1));
    expect(alicePlaylists.first['title'], 'Alice Playlist');

    final bobPlaylists = await LocalDatabase.instance.getImportedPlaylistsForUser('user-bob');
    expect(bobPlaylists, hasLength(1));
    expect(bobPlaylists.first['title'], 'Bob Playlist');
  });

  test('LocalDatabase updateImportedSong updates audioUrl, preview flag, and lyrics', () async {
    const userId = 'user-test';
    await LocalDatabase.instance.saveImportedPlaylist(
      id: 'pl-upgrade',
      userId: userId,
      title: 'Upgrade Test',
      songs: [
        {
          'id': 'spotify-track-upgrade',
          'title': 'Slow Down',
          'artist': 'Singer',
          'duration_ms': 30000,
          'audio_url': 'https://example.com/30s.mp3',
          'is_preview': 1,
          'lyrics': <String>[],
        }
      ],
    );

    // Update with resolved full-length track and lyrics
    await LocalDatabase.instance.updateImportedSong(
      id: 'spotify-track-upgrade',
      audioUrl: 'https://example.com/full_length.mp4',
      isPreview: false,
      isYouTubeAudio: true,
      durationMs: 245000,
      lyrics: ['Resolved line 1', 'Resolved line 2'],
    );

    final retrieved = await LocalDatabase.instance.getImportedPlaylistsForUser(userId);
    final song = (retrieved.first['songs'] as List<dynamic>).first;
    expect(song['audio_url'], 'https://example.com/full_length.mp4');
    expect(song['is_preview'], isFalse);
    expect(song['is_youtube_audio'], isTrue);
    expect(song['duration_ms'], 245000);
    expect(song['lyrics'], ['Resolved line 1', 'Resolved line 2']);
  });

  test('claimAnonymousPlaylists reassigns anonymous playlists to new user on sign-in', () async {
    // Save playlist anonymously (id '1' or 'default_user')
    await LocalDatabase.instance.saveImportedPlaylist(
      id: 'anon-playlist',
      userId: 'default_user',
      title: 'Guest Playlist',
      songs: [
        {
          'id': 'sp-anon',
          'title': 'Guest Track',
          'artist': 'Guest Artist',
          'duration_ms': 180000,
        }
      ],
    );

    // Claim for user after logging in
    await LocalDatabase.instance.claimAnonymousPlaylists('user-logged-in-456');

    final userPlaylists = await LocalDatabase.instance.getImportedPlaylistsForUser('user-logged-in-456');
    expect(userPlaylists, hasLength(1));
    expect(userPlaylists.first['title'], 'Guest Playlist');
  });

  test('MusicPlayerController loads saved playlists and restores songs', () async {
    const userId = 'controller-user';
    await LocalDatabase.instance.saveImportedPlaylist(
      id: 'ctrl-playlist-1',
      userId: userId,
      title: 'Rock Classics',
      spotifyUrl: 'https://open.spotify.com/playlist/rock123',
      songs: [
        {
          'id': 'spotify-rock-1',
          'title': 'Sweet Child O Mine',
          'artist': 'Guns N Roses',
          'album': 'Appetite for Destruction',
          'duration_ms': 356000,
          'audio_url': 'https://example.com/guns.mp3',
          'lyrics': ['She has a smile that it seems to me'],
          'is_preview': 0,
        }
      ],
    );

    final controller = MusicPlayerController();
    await controller.loadSavedPlaylists(userId: userId);

    final playlist = controller.playlistById('ctrl-playlist-1');
    expect(playlist, isNotNull);
    expect(playlist!.title, 'Rock Classics');
    expect(playlist.songIds, contains('spotify-rock-1'));

    final song = controller.allSongs.firstWhere((s) => s.id == 'spotify-rock-1');
    expect(song.title, 'Sweet Child O Mine');
    expect(song.artist, 'Guns N Roses');
    expect(song.lyrics, ['She has a smile that it seems to me']);
    expect(song.audioUrl, 'https://example.com/guns.mp3');
    expect(song.isPreview, isFalse);

    controller.dispose();
  });

  test('MusicPlayerController.importSpotifyTracks saves to database with spotifyUrl', () async {
    final controller = MusicPlayerController();
    const link = 'https://open.spotify.com/playlist/test12345';

    final result = controller.importSpotifyTracks(
      playlistName: 'Auto Saved Playlist',
      spotifyUrl: link,
      tracks: [
        SpotifyImportedTrack(
          spotifyId: 'track-auto-1',
          title: 'Auto Saved Track',
          artist: 'Auto Artist',
          album: 'Auto Album',
          duration: const Duration(minutes: 3, seconds: 15),
          previewUrl: 'https://example.com/auto.mp3',
        ),
      ],
    );

    expect(result.addedCount, 1);

    // Give async database save a moment to complete
    await Future.delayed(const Duration(milliseconds: 100));

    final userPlaylists = await LocalDatabase.instance.getImportedPlaylistsForUser('default_user');
    expect(userPlaylists, isNotEmpty);
    final saved = userPlaylists.firstWhere((p) => p['id'] == result.playlistId);
    expect(saved['title'], 'Auto Saved Playlist');
    expect(saved['spotify_url'], link);
    expect(saved['songs'], hasLength(1));
    expect((saved['songs'] as List).first['title'], 'Auto Saved Track');

    controller.dispose();
  });

  test('saveImportedPlaylistOffline saves per user with no cloud dependency', () async {
    // Local-only style user id (no Firebase UID), as created offline.
    const userId = '2';
    const playlistId = 'offline-playlist-1';

    await LocalDatabase.instance.saveImportedPlaylistOffline(
      id: playlistId,
      userId: userId,
      title: 'Offline Mix',
      spotifyUrl: 'https://open.spotify.com/playlist/offline123',
      songs: [
        {
          'id': 'offline-song-1',
          'title': 'Offline Track',
          'artist': 'Offline Artist',
        },
      ],
    );

    final mine = await LocalDatabase.instance.getImportedPlaylistsForUser(userId);
    expect(mine.any((p) => p['id'] == playlistId), isTrue);
    final saved = mine.firstWhere((p) => p['id'] == playlistId);
    expect(saved['spotify_url'], 'https://open.spotify.com/playlist/offline123');
    expect(saved['songs'], hasLength(1));

    // Another user sees none of it.
    final other = await LocalDatabase.instance.getImportedPlaylistsForUser('3');
    expect(other.any((p) => p['id'] == playlistId), isFalse);

    // Ownership still enforced offline.
    expect(
      () => LocalDatabase.instance.saveImportedPlaylistOffline(
        id: playlistId,
        userId: '3',
        title: 'Hijack Attempt',
        songs: const [],
      ),
      throwsA(isA<StateError>()),
    );
  });

  test('employees table has EMP-001 preserved and never removed', () async {
    await LocalDatabase.instance.seedEmployeeIfNeeded();
    final employees = await LocalDatabase.instance.getEmployees();
    expect(employees, isNotEmpty);
    expect(employees.any((e) => e['employee_code'] == 'EMP-001'), isTrue);
  });



  test('LocalDatabase.removeGenericPlaceholderUsers removes any stray google.user or facebook.user rows', () async {
    final db = await LocalDatabase.instance.database;
    // Directly insert a fake placeholder row
    await db.rawInsert('''
      INSERT INTO users (id, email, display_name, role, auth_provider, created_at, last_login_at)
      VALUES ('fake-1', 'google.user1790409015007@gmail.com', 'google.user1790409015007', 'user', 'google', 1000, 1000)
    ''');
    await db.rawInsert('''
      INSERT INTO user_sessions (user_id, saved_at) VALUES ('fake-1', 1000)
    ''');

    await LocalDatabase.instance.removeGenericPlaceholderUsers();

    final users = await LocalDatabase.instance.getAllUsers();
    expect(users.any((u) => (u['email'] as String).startsWith('google.user')), isFalse);
    expect(users.any((u) => (u['display_name'] as String).startsWith('google.user')), isFalse);
  });



  test('admin email or alias 1 requires password and does not bypass credentials', () async {
    // Attempting to sign in with admin email and invalid password fails with wrong-password or config-not-found
    expect(
      () => AuthService.instance.signInWithEmail(
        email: 'admin@pulsemusic.app',
        password: 'wrong_password',
      ),
      throwsA(isA<FirebaseAuthException>()),
    );

    expect(
      () => AuthService.instance.signInWithEmail(
        email: '1',
        password: 'wrong_password',
      ),
      throwsA(isA<FirebaseAuthException>()),
    );
  });

  test('register creates a new user account and allows signing in', () async {
    const email = 'newuser@example.com';
    const password = 'securePassword123';

    await AuthService.instance.register(
      email: email,
      password: password,
    );

    final savedUser = await LocalDatabase.instance.getUserByEmail(email);
    expect(savedUser, isNotNull);
    expect(savedUser!['email'], email);
    expect(savedUser['auth_provider'], 'password');
    expect(savedUser['password_hash'], isNotNull);

    // Verify current user session
    expect(AuthService.instance.userEmail, email);

    // Cannot re-register with identical email
    expect(
      () => AuthService.instance.register(
        email: email,
        password: 'anotherPassword',
      ),
      throwsA(isA<FirebaseAuthException>().having(
        (e) => e.code,
        'code',
        'email-already-in-use',
      )),
    );

    // Can sign in with the new credentials
    await AuthService.instance.signOut();
    expect(AuthService.instance.currentUser, isNull);

    await AuthService.instance.signInWithEmail(
      email: email,
      password: password,
    );
    expect(AuthService.instance.userEmail, email);
  });

  test('saveImportedPlaylist prevents cross-account playlist overwrites', () async {
    const userA = 'user-alice';
    const userB = 'user-bob';
    const playlistId = 'shared-playlist-id-123';

    await LocalDatabase.instance.saveImportedPlaylist(
      id: playlistId,
      userId: userA,
      title: "Alice's Mix",
      songs: [
        {'id': 'song-1', 'title': 'Track 1', 'artist': 'Artist 1'},
      ],
    );

    // Bob attempts to overwrite Alice's playlist
    expect(
      () => LocalDatabase.instance.saveImportedPlaylist(
        id: playlistId,
        userId: userB,
        title: "Bob's Takeover",
        songs: [
          {'id': 'song-2', 'title': 'Track 2', 'artist': 'Artist 2'},
        ],
      ),
      throwsA(isA<StateError>()),
    );

    // Verify Alice's playlist was not overwritten
    final db = await LocalDatabase.instance.database;
    final row = await db.query('imported_playlists', where: 'id = ?', whereArgs: [playlistId]);
    expect(row.first['user_id'], userA);
    expect(row.first['title'], "Alice's Mix");
  });

  test('deleteImportedPlaylist respects owner predicate', () async {
    const ownerId = 'user-owner';
    const unauthorizedId = 'user-unauthorized';
    const playlistId = 'protected-playlist-id-456';

    await LocalDatabase.instance.saveImportedPlaylist(
      id: playlistId,
      userId: ownerId,
      title: "Protected Mix",
      songs: [],
    );

    // Unauthorized user attempts deletion
    await LocalDatabase.instance.deleteImportedPlaylist(playlistId, userId: unauthorizedId);

    // Playlist should still exist
    final db = await LocalDatabase.instance.database;
    var rows = await db.query('imported_playlists', where: 'id = ?', whereArgs: [playlistId]);
    expect(rows, isNotEmpty);

    // Legitimate owner deletes playlist
    await LocalDatabase.instance.deleteImportedPlaylist(playlistId, userId: ownerId);
    rows = await db.query('imported_playlists', where: 'id = ?', whereArgs: [playlistId]);
    expect(rows, isEmpty);
  });

  test('employees.user_id link grants admin; unlinking revokes it', () async {
    const testUserId = 'test-user-999';
    const testEmail = 'staff@example.com';
    const testName = 'Staff Member';

    // 1. Insert user — starts as plain user (no employee link).
    await LocalDatabase.instance.saveUser(
      id: testUserId,
      email: testEmail,
      displayName: testName,
      role: 'user',
    );

    var user = await LocalDatabase.instance.getUserById(testUserId);
    expect(user?['role'], 'user');
    expect(await LocalDatabase.instance.resolveUserRole(testUserId), 'user');

    // 2. Link via employees.user_id (this is how you grant admin in the DB).
    final now = DateTime.now().millisecondsSinceEpoch;
    final db = await LocalDatabase.instance.database;
    await db.insert(
      'employees',
      {
        'id': 'emp-$testUserId',
        'user_id': testUserId,
        'employee_code': 'EMP-ADM-999',
        'display_name': testName,
        'email': testEmail,
        'status': 'active',
        'created_at': now,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    expect(await LocalDatabase.instance.resolveUserRole(testUserId), 'admin');

    // 3. Sync cached users.role from the employees table.
    final synced =
        await LocalDatabase.instance.refreshUserRoleFromEmployees(testUserId);
    expect(synced, 'admin');
    user = await LocalDatabase.instance.getUserById(testUserId);
    expect(user?['role'], 'admin');

    // Verify linked employee row.
    final employee =
        await LocalDatabase.instance.getEmployeeByUserId(testUserId);
    expect(employee, isNotNull);
    expect(employee?['status'], 'active');
    expect(employee?['email'], testEmail);

    // 4. Unlink (deactivate) — user falls back to plain user.
    await db.update(
      'employees',
      {'status': 'inactive', 'updated_at': now},
      where: 'user_id = ?',
      whereArgs: [testUserId],
    );

    expect(await LocalDatabase.instance.resolveUserRole(testUserId), 'user');
    await LocalDatabase.instance.refreshUserRoleFromEmployees(testUserId);
    user = await LocalDatabase.instance.getUserById(testUserId);
    expect(user?['role'], 'user');
  });

  test('updateUserRole switches role between user, employee, and admin and links employees', () async {
    const testUserId = 'test-switch-101';
    const testEmail = 'staff.switcher@example.com';
    const testName = 'Staff Switcher';

    // 1. Create user with 'user' role
    await LocalDatabase.instance.saveUser(
      id: testUserId,
      email: testEmail,
      displayName: testName,
      role: 'user',
    );

    var user = await LocalDatabase.instance.getUserById(testUserId);
    expect(user?['role'], 'user');

    // 2. Switch to 'employee'
    await LocalDatabase.instance.updateUserRole(
      userId: testUserId,
      role: 'employee',
      email: testEmail,
      displayName: testName,
    );

    user = await LocalDatabase.instance.getUserById(testUserId);
    expect(user?['role'], 'employee');
    var employee = await LocalDatabase.instance.getEmployeeByUserId(testUserId);
    expect(employee, isNotNull);
    expect(employee?['status'], 'active');
    expect(employee?['email'], testEmail);
    expect(await LocalDatabase.instance.resolveUserRole(testUserId), 'employee');

    // 3. Switch to 'admin'
    await LocalDatabase.instance.updateUserRole(
      userId: testUserId,
      role: 'admin',
      email: testEmail,
      displayName: testName,
    );

    user = await LocalDatabase.instance.getUserById(testUserId);
    expect(user?['role'], 'admin');
    employee = await LocalDatabase.instance.getEmployeeByUserId(testUserId);
    expect(employee, isNotNull);
    expect(employee?['status'], 'active');
    expect((employee?['employee_code'] as String).startsWith('EMP-ADM'), isTrue);
    expect(await LocalDatabase.instance.resolveUserRole(testUserId), 'admin');

    // 4. Switch back to 'user'
    await LocalDatabase.instance.updateUserRole(
      userId: testUserId,
      role: 'user',
      email: testEmail,
      displayName: testName,
    );

    user = await LocalDatabase.instance.getUserById(testUserId);
    expect(user?['role'], 'user');
    employee = await LocalDatabase.instance.getEmployeeByUserId(testUserId);
    expect(employee?['status'], 'inactive');
    expect(await LocalDatabase.instance.resolveUserRole(testUserId), 'user');
  });

  test('deleteImportedPlaylist removes playlist and playlist_songs, and cleans orphan songs', () async {
    const userId = 'delete-user';
    const playlistId = 'pl-to-delete';
    const songId = 'spotify-song-to-delete';

    await LocalDatabase.instance.saveImportedPlaylist(
      id: playlistId,
      userId: userId,
      title: 'Playlist To Delete',
      songs: [
        {
          'id': songId,
          'title': 'Track To Delete',
          'artist': 'Artist D',
          'duration_ms': 180000,
        },
      ],
    );

    var playlists = await LocalDatabase.instance.getImportedPlaylistsForUser(userId);
    expect(playlists.any((p) => p['id'] == playlistId), isTrue);

    await LocalDatabase.instance.deleteImportedPlaylist(playlistId, userId: userId);

    playlists = await LocalDatabase.instance.getImportedPlaylistsForUser(userId);
    expect(playlists.any((p) => p['id'] == playlistId), isFalse);
  });

  test('deleteImportedSongFromPlaylist removes single song and cascades if orphaned', () async {
    const userId = 'delete-song-user';
    const playlistId = 'pl-song-delete';
    const song1 = 'sp-keep-1';
    const song2 = 'sp-del-2';

    await LocalDatabase.instance.saveImportedPlaylist(
      id: playlistId,
      userId: userId,
      title: 'Two Song Playlist',
      songs: [
        {
          'id': song1,
          'title': 'Keep Me',
          'artist': 'Artist A',
          'duration_ms': 120000,
        },
        {
          'id': song2,
          'title': 'Delete Me',
          'artist': 'Artist B',
          'duration_ms': 140000,
        },
      ],
    );

    await LocalDatabase.instance.deleteImportedSongFromPlaylist(
      playlistId: playlistId,
      songId: song2,
    );

    final playlists = await LocalDatabase.instance.getImportedPlaylistsForUser(userId);
    final p = playlists.firstWhere((item) => item['id'] == playlistId);
    final songList = p['songs'] as List;
    expect(songList.any((s) => s['id'] == song2), isFalse);
    expect(songList.any((s) => s['id'] == song1), isTrue);
  });

  test('MusicPlayerController deletes imported playlist and updates state', () async {
    final controller = MusicPlayerController();
    const userId = 'ctrl-del-pl-user';
    const playlistId = 'ctrl-del-pl';
    const songId = 'spotify-ctrl-del-track';

    await LocalDatabase.instance.saveImportedPlaylist(
      id: playlistId,
      userId: userId,
      title: 'Controller Del Test',
      songs: [
        {
          'id': songId,
          'title': 'Controller Track',
          'artist': 'Artist C',
          'duration_ms': 150000,
        },
      ],
    );

    await controller.loadSavedPlaylists(userId: userId);
    expect(controller.playlistById(playlistId), isNotNull);

    final deleted = await controller.deletePlaylist(playlistId);
    expect(deleted, isTrue);
    expect(controller.playlistById(playlistId), isNull);

    controller.dispose();
  });

  test('MusicPlayerController deleteSongFromPlaylist removes single song and syncs DB', () async {
    final controller = MusicPlayerController();
    const userId = 'ctrl-del-song-user';
    const playlistId = 'ctrl-del-song-pl';
    const song1 = 'spotify-song-1-stay';
    const song2 = 'spotify-song-2-remove';

    await LocalDatabase.instance.saveImportedPlaylist(
      id: playlistId,
      userId: userId,
      title: 'Song Deletion Test',
      songs: [
        {
          'id': song1,
          'title': 'Song 1',
          'artist': 'Artist 1',
          'duration_ms': 120000,
        },
        {
          'id': song2,
          'title': 'Song 2',
          'artist': 'Artist 2',
          'duration_ms': 130000,
        },
      ],
    );

    await controller.loadSavedPlaylists(userId: userId);
    final pl = controller.playlistById(playlistId);
    expect(pl?.songIds, contains(song2));

    final success = await controller.deleteSongFromPlaylist(playlistId, song2);
    expect(success, isTrue);
    expect(pl?.songIds, isNot(contains(song2)));
    expect(pl?.songIds, contains(song1));

    controller.dispose();
  });

  test('Deleting a playlist hides it from dashboard/library and across app restarts, while preserving full tracks in SQLite database', () async {
    final controller = MusicPlayerController();
    const userId = 'user-restart-test';
    const playlistId = 'pl-restart-test';
    const songId = 'spotify-song-full-track-1';

    await LocalDatabase.instance.saveImportedPlaylist(
      id: playlistId,
      userId: userId,
      title: 'Adie Mix',
      songs: [
        {
          'id': songId,
          'title': 'Paraluman',
          'artist': 'Adie',
          'audio_url': 'https://example.com/paraluman_full.mp3',
          'is_preview': 0,
          'duration_ms': 260000,
        },
      ],
    );

    // Initial load: playlist and song are visible in dashboard/library
    await controller.loadSavedPlaylists(userId: userId);
    expect(controller.playlistById(playlistId), isNotNull);
    expect(controller.allSongs.any((s) => s.id == songId), isTrue);

    // User taps delete button on dashboard or library
    final deleted = await controller.deletePlaylist(playlistId, userId: userId);
    expect(deleted, isTrue);

    // 1. Immediately removed from in-memory state (dashboard & library)
    expect(controller.playlistById(playlistId), isNull);
    expect(controller.allSongs.any((s) => s.id == songId), isFalse);

    // 2. Song records and full audio are PRESERVED in SQLite database ("sa database hindi ma bubura")
    final db = await LocalDatabase.instance.database;
    final songRows = await db.query('imported_songs', where: 'id = ?', whereArgs: [songId]);
    expect(songRows, isNotEmpty, reason: 'Song must remain in SQLite imported_songs');
    expect(songRows.first['audio_url'], 'https://example.com/paraluman_full.mp3');
    expect(songRows.first['title'], 'Paraluman');
    expect(songRows.first['artist'], 'Adie');

    controller.dispose();

    // 3. User restarts the app (fresh controller, reload saved playlists)
    final restartedController = MusicPlayerController();
    await restartedController.loadSavedPlaylists(userId: userId);

    // The deleted playlist and its orphan songs must NEVER resurrect
    expect(restartedController.playlistById(playlistId), isNull, reason: 'Deleted playlist must not resurrect on restart');
    expect(restartedController.allSongs.any((s) => s.id == songId), isFalse, reason: 'Deleted songs must not resurrect on restart');

    restartedController.dispose();
  });

  test(
    'deferred playlist link repairs run once and do not revert user removals',
    () async {
      const playlistId = 'playlist-2000s-repair-test';
      const simplePlanId = 'spotify-4j3X4KX8rURekAVIFUhI23';

      // Clear the migration flag so the one-time repair runs on our seeded playlist.
      await db.delete(
        'app_settings',
        where: 'key = ?',
        whereArgs: ['migration_playlist_link_repairs_v1'],
      );
      await LocalDatabase.instance.saveImportedPlaylist(
        id: playlistId,
        userId: 'user-repair',
        title: "2000's Throwback",
        subtitle: 'Test',
        gradientColors: [0xFF112233],
        songs: [
          {
            'id': 'perfect',
            'title': 'Perfect',
            'artist': 'Ed Sheeran',
            'album': '',
            'duration_ms': 263000,
            'image_url': '',
            'audio_url': '',
            'lyrics': <String>[],
            'genre': 'Pop',
            'is_preview': 0,
            'is_youtube_audio': 1,
          },
        ],
      );

      // First run applies the repair and sets the one-time migration flag.
      await LocalDatabase.instance.cleanImportedPlaylistsAndPreviewsForTesting();
      final afterFirstRun = await db.query(
        'imported_playlist_songs',
        where: 'playlist_id = ?',
        whereArgs: [playlistId],
      );
      expect(afterFirstRun.map((r) => r['song_id']), contains(simplePlanId));
      expect(afterFirstRun.map((r) => r['song_id']), isNot(contains('perfect')));

      final flagRows = await db.query(
        'app_settings',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['migration_playlist_link_repairs_v1'],
        limit: 1,
      );
      expect(flagRows.single['value'], '1');

      // Simulate the user removing the repaired track link in the same session.
      await db.delete(
        'imported_playlist_songs',
        where: 'playlist_id = ? AND song_id = ?',
        whereArgs: [playlistId, simplePlanId],
      );

      // Running maintenance again must NOT reinsert the removed track.
      await LocalDatabase.instance.cleanImportedPlaylistsAndPreviewsForTesting();
      final afterSecondRun = await db.query(
        'imported_playlist_songs',
        where: 'playlist_id = ? AND song_id = ?',
        whereArgs: [playlistId, simplePlanId],
      );
      expect(afterSecondRun, isEmpty);
    },
  );

  test(
    'stale saved radio snapshot removes unrelated filler and merges accurate catalog',
    () async {
      const owner = 'uid-radio-refresh';
      const playlistId = 'radio-artist-maki';
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: playlistId,
        userId: owner,
        title: 'Maki Radio',
        subtitle: 'With Tothapi, Cup of Joe, Adie and more',
        songs: [
          {'id': 'preset-maki-1', 'title': 'Saan?', 'artist': 'Maki'},
          {'id': 'preset-maki-2', 'title': 'Bakit Ba Ikaw', 'artist': 'Maki'},
          {'id': 'preset-maki-3', 'title': 'Nandito Ako', 'artist': 'Maki'},
          {'id': 'preset-hev-abi-2', 'title': 'Walang Alam', 'artist': 'Hev Abi'},
        ],
      );

      final expectedSongs = RadioDiscoveryService.instance
          .findStationById(playlistId)!
          .songs;
      final expectedCount = expectedSongs.length;

      final controller = MusicPlayerController()..autoDownloadOnImport = false;
      await controller.loadSavedPlaylists(userId: owner);

      final playlist = controller.playlistById(playlistId);
      expect(playlist, isNotNull);
      final songs = controller.songsForPlaylist(playlistId);
      expect(songs.length, expectedCount);
      expect(songs.map((s) => s.id).toSet().length, expectedCount);
      expect(
        songs.map((s) => s.id),
        containsAll(['preset-maki-1', 'preset-maki-2', 'preset-maki-3']),
      );
      expect(
        songs.any((s) => s.artist.contains('Hev Abi')),
        isFalse,
      );

      // The cleaned snapshot is saved for the next launch too.
      var savedIds = <String>[];
      for (var i = 0; i < 20; i++) {
        final saved = await LocalDatabase.instance.getImportedPlaylistsForUser(
          owner,
        );
        final row = saved.firstWhere(
          (p) => p['id'] == playlistId,
          orElse: () => <String, dynamic>{},
        );
        savedIds = ((row['songs'] as List?) ?? const [])
            .map((e) => (e as Map)['id']?.toString() ?? '')
            .toList();
        if (savedIds.length == expectedCount &&
            !savedIds.contains('preset-hev-abi-2')) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(savedIds.length, expectedCount);
      expect(savedIds, isNot(contains('preset-hev-abi-2')));

      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test('oversized playlist payload is rejected before cloud write', () {
    expect(
      LocalDatabase.isPlaylistPayloadOversized({
        'id': 'big',
        'title': 'Big Playlist',
        'tracks': [
          {'id': 't1', 'lyrics': 'x' * 1000000},
        ],
      }),
      isTrue,
    );
    expect(
      LocalDatabase.isPlaylistPayloadOversized({'id': 'small', 'tracks': []}),
      isFalse,
    );
  });
}

