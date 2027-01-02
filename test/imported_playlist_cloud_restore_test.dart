import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music/auth/auth_service.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
import 'package:music/models/cloud_sync_outcome.dart';
import 'package:music/services/cloud_playlist_sync_service.dart';
import 'package:music/services/session_identity.dart';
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
  });

  tearDown(() async {
    await db.close();
    LocalDatabase.setDatabaseForTesting(null);
  });

  List<Map<String, dynamic>> songsFor(int count) => List.generate(
    count,
    (i) => {
      'id': 'song-$i',
      'title': 'Track $i',
      'artist': 'Artist',
      'album': 'Album',
      'duration_ms': 180000,
      'image_url': '',
      'audio_url': '',
      'genre': 'Spotify',
      'is_preview': 0,
      'is_youtube_audio': 0,
      'is_explicit': 0,
    },
  );

  test(
    'saveImportedPlaylist reports localOnly and persists without Firebase',
    () async {
      final outcome = await LocalDatabase.instance.saveImportedPlaylist(
        id: 'p-local',
        userId: 'user-x',
        title: 'Local Only',
        songs: songsFor(2),
      );

      expect(outcome.isLocalOnly, isTrue);
      final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
        'user-x',
      );
      expect(loaded.map((p) => p['id']), contains('p-local'));
    },
  );

  test(
    'upsertImportedPlaylistFromCloud inserts remote playlist and order',
    () async {
      final created = await LocalDatabase.instance
          .upsertImportedPlaylistFromCloud(
            id: 'p-remote',
            userId: 'user-x',
            title: 'From Phone',
            updatedAtMillis: 1000,
            isDeleted: false,
            songs: songsFor(3),
          );

      expect(created, isTrue);
      final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
        'user-x',
      );
      final playlist = loaded.firstWhere((p) => p['id'] == 'p-remote');
      final tracks = playlist['songs'] as List;
      expect(tracks.length, 3);
      expect(tracks.first['title'], 'Track 0');
    },
  );

  test(
    'newest-wins: older cloud copy does not overwrite newer local',
    () async {
      await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
        id: 'p1',
        userId: 'user-x',
        title: 'Newer Local',
        updatedAtMillis: 5000,
        isDeleted: false,
        songs: songsFor(1),
      );

      final changed = await LocalDatabase.instance
          .upsertImportedPlaylistFromCloud(
            id: 'p1',
            userId: 'user-x',
            title: 'Stale Cloud',
            updatedAtMillis: 1000,
            isDeleted: false,
            songs: songsFor(2),
          );

      expect(changed, isFalse);
      final row = (await db.query(
        'imported_playlists',
        where: 'id = ?',
        whereArgs: ['p1'],
      )).first;
      expect(row['title'], 'Newer Local');
    },
  );

  test('newer cloud copy overwrites older local', () async {
    await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
      id: 'p1',
      userId: 'user-x',
      title: 'Old',
      updatedAtMillis: 1000,
      isDeleted: false,
      songs: songsFor(1),
    );

    final changed = await LocalDatabase.instance
        .upsertImportedPlaylistFromCloud(
          id: 'p1',
          userId: 'user-x',
          title: 'Fresh',
          updatedAtMillis: 9000,
          isDeleted: false,
          songs: songsFor(2),
        );

    expect(changed, isTrue);
    final row = (await db.query(
      'imported_playlists',
      where: 'id = ?',
      whereArgs: ['p1'],
    )).first;
    expect(row['title'], 'Fresh');
  });

  test('cloud tombstone hides a playlist locally', () async {
    await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
      id: 'p1',
      userId: 'user-x',
      title: 'Doomed',
      updatedAtMillis: 1000,
      isDeleted: false,
      songs: songsFor(1),
    );
    await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
      id: 'p1',
      userId: 'user-x',
      title: 'Doomed',
      updatedAtMillis: 2000,
      isDeleted: true,
      songs: const [],
    );

    final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
      'user-x',
    );
    expect(loaded.map((p) => p['id']), isNot(contains('p1')));
  });

  test('local delete marker blocks cloud resurrection', () async {
    await LocalDatabase.instance.setSetting('deleted_playlist_p1', 'true');
    final created = await LocalDatabase.instance
        .upsertImportedPlaylistFromCloud(
          id: 'p1',
          userId: 'user-x',
          title: 'Should Not Return',
          updatedAtMillis: 9999,
          isDeleted: false,
          songs: songsFor(1),
        );

    expect(created, isFalse);
    final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
      'user-x',
    );
    expect(loaded.map((p) => p['id']), isNot(contains('p1')));
  });

  test(
    'stale cloud tombstone does not hide a newer local radio re-import',
    () async {
      const userId = 'uid-reimport';
      const radioId = 'radio-dyn-reimport';
      final storedId = LocalDatabase.storedPlaylistId(radioId, userId);

      await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
        id: radioId,
        userId: userId,
        title: 'Reimported Radio',
        updatedAtMillis: 5000,
        isDeleted: false,
        songs: songsFor(1),
      );

      // Older tombstone from a prior delete (even under the legacy suffixed id).
      final applied = await LocalDatabase.instance
          .upsertImportedPlaylistFromCloud(
            id: storedId,
            userId: userId,
            title: 'Reimported Radio',
            updatedAtMillis: 2000,
            isDeleted: true,
            songs: const [],
          );

      expect(applied, isFalse);
      expect(
        await LocalDatabase.instance.getSetting('deleted_playlist_$storedId'),
        isNull,
      );
      final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
        userId,
      );
      expect(loaded.map((p) => p['id']), contains(radioId));
    },
  );

  test('newer cloud tombstone hides an older active radio copy', () async {
    const userId = 'uid-tombstone';
    const radioId = 'radio-dyn-tombstone';

    await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
      id: radioId,
      userId: userId,
      title: 'Deleted Radio',
      updatedAtMillis: 2000,
      isDeleted: false,
      songs: songsFor(1),
    );

    final applied = await LocalDatabase.instance
        .upsertImportedPlaylistFromCloud(
          id: radioId,
          userId: userId,
          title: 'Deleted Radio',
          updatedAtMillis: 5000,
          isDeleted: true,
          songs: const [],
        );

    expect(applied, isTrue);
    final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
      userId,
    );
    expect(loaded.map((p) => p['id']), isNot(contains(radioId)));
  });

  test(
    'localFirst shows cached playlist before delayed cloud restore completes',
    () async {
      const uid = 'uid-local-first';
      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: 'p-cached',
        userId: uid,
        title: 'Cached Playlist',
        songs: songsFor(1),
      );
      final remoteGate = Completer<void>();
      CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async {
        await remoteGate.future;
        return [
          (
            id: 'p-cloud',
            data: {
              'title': 'Cloud Playlist',
              'subtitle': 'Imported from Spotify',
              'is_deleted': false,
              'updated_at': 5000,
              'created_at': 5000,
              'tracks': songsFor(1),
            },
          ),
        ];
      };
      addTearDown(() {
        if (!remoteGate.isCompleted) remoteGate.complete();
        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = null;
      });

      final controller = MusicPlayerController()..autoDownloadOnImport = false;
      addTearDown(controller.dispose);

      // Let the constructor's initial guest load settle so it cannot overwrite
      // this explicit user's loaded playlists.
      for (
        var i = 0;
        i < 200 &&
            (controller.loadedUserId == null || controller.isLoadingPlaylists);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      await controller.loadSavedPlaylists(userId: uid, localFirst: true);

      expect(controller.playlistById('p-cached'), isNotNull);
      expect(controller.playlistById('p-cloud'), isNull);

      remoteGate.complete();
      for (
        var i = 0;
        i < 250 && controller.playlistById('p-cloud') == null;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(controller.playlistById('p-cloud'), isNotNull);
    },
  );

  group('sync change propagation', () {
    test(
      'image URL refresh keeps updated_at and skips unchanged URL',
      () async {
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-cover',
          userId: 'user-x',
          title: 'Cover Playlist',
          imageUrl: 'https://example.com/old.jpg',
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(1),
        );

        await LocalDatabase.instance.updateImportedPlaylistImageUrl(
          'p-cover',
          'https://example.com/new.jpg',
          userId: 'user-x',
        );
        var row = (await db.query(
          'imported_playlists',
          where: 'id = ?',
          whereArgs: ['p-cover'],
        )).first;
        expect(row['image_url'], 'https://example.com/new.jpg');
        expect(row['updated_at'], 1000);

        await LocalDatabase.instance.updateImportedPlaylistImageUrl(
          'p-cover',
          'https://example.com/new.jpg',
          userId: 'user-x',
        );
        row = (await db.query(
          'imported_playlists',
          where: 'id = ?',
          whereArgs: ['p-cover'],
        )).first;
        expect(row['updated_at'], 1000);
      },
    );

    test('newer cloud copy replaces old playlist track links', () async {
      await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
        id: 'p-tracks',
        userId: 'user-x',
        title: 'Tracks',
        updatedAtMillis: 1000,
        isDeleted: false,
        songs: songsFor(3),
      );
      final changed = await LocalDatabase.instance
          .upsertImportedPlaylistFromCloud(
            id: 'p-tracks',
            userId: 'user-x',
            title: 'Tracks',
            updatedAtMillis: 2000,
            isDeleted: false,
            songs: songsFor(1),
          );

      expect(changed, isTrue);
      final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
        'user-x',
      );
      final playlist = loaded.firstWhere((p) => p['id'] == 'p-tracks');
      expect((playlist['songs'] as List).map((s) => s['id']), ['song-0']);
    });

    test(
      'deleting a song bumps playlist updated_at and removes its link',
      () async {
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-remove-song',
          userId: 'user-x',
          title: 'Remove Song',
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(2),
        );

        await LocalDatabase.instance.deleteImportedSongFromPlaylist(
          playlistId: 'p-remove-song',
          songId: 'song-1',
          userId: 'user-x',
        );

        final row = (await db.query(
          'imported_playlists',
          where: 'id = ?',
          whereArgs: ['p-remove-song'],
        )).first;
        expect(row['updated_at'] as int, greaterThan(1000));
        final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
          'user-x',
        );
        final playlist = loaded.firstWhere((p) => p['id'] == 'p-remove-song');
        expect((playlist['songs'] as List).map((s) => s['id']), ['song-0']);
      },
    );
  });

  group('restoreForUser logical-id document selection', () {
    const userId = 'user-x';
    const logicalId = 'radio-dyn-cloud';
    final legacyId = LocalDatabase.storedPlaylistId(logicalId, 'other-account');

    Map<String, dynamic> docData({
      required String title,
      required int updatedAt,
      bool isDeleted = false,
    }) => {
      'title': title,
      'subtitle': 'Imported from Spotify',
      'is_deleted': isDeleted,
      'updated_at': updatedAt,
      'created_at': updatedAt,
      'tracks': isDeleted ? const <Map<String, dynamic>>[] : songsFor(1),
    };

    tearDown(() {
      CloudPlaylistSyncService.debugFetchRemoteDocsOverride = null;
    });

    test(
      'legacy unscoped marker blocks restoring a scoped radio playlist',
      () async {
        const radioId = 'radio-dyn-legacy-cloud';
        final storedId = LocalDatabase.storedPlaylistId(radioId, userId);
        await LocalDatabase.instance.setSetting(
          'deleted_playlist_$radioId',
          'true',
        );
        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async => [
          (
            id: radioId,
            data: docData(title: 'Legacy Deleted', updatedAt: 5000),
          ),
        ];

        final outcome = await CloudPlaylistSyncService.instance.restoreForUser(
          userId,
          pushLocal: false,
        );

        expect(outcome.isSynced, isTrue);
        final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
          userId,
        );
        expect(loaded.map((p) => p['id']), isNot(contains(radioId)));
        // The legacy marker must not be copied to this account's scoped key:
        // it does not record which account originally deleted the playlist.
        expect(
          await LocalDatabase.instance.getSetting('deleted_playlist_$storedId'),
          isNull,
        );

        // A deliberate local re-import clears the legacy marker and restores.
        await LocalDatabase.instance.unmarkPlaylistDeleted(
          radioId,
          userId: userId,
        );
        expect(
          await LocalDatabase.instance.getSetting('deleted_playlist_$radioId'),
          isNull,
        );
        await CloudPlaylistSyncService.instance.restoreForUser(
          userId,
          pushLocal: false,
        );
        final restored = await LocalDatabase.instance
            .getImportedPlaylistsForUser(userId);
        expect(restored.map((p) => p['id']), contains(radioId));
      },
    );

    for (final logicalFirst in [true, false]) {
      test(
        'newer document wins regardless of order (logical first: $logicalFirst)',
        () async {
          final newer = (
            id: logicalId,
            data: docData(title: 'Newer Logical', updatedAt: 5000),
          );
          final older = (
            id: legacyId,
            data: docData(title: 'Older Legacy', updatedAt: 1000),
          );
          CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async =>
              logicalFirst ? [newer, older] : [older, newer];

          final outcome = await CloudPlaylistSyncService.instance
              .restoreForUser(userId, pushLocal: false);

          expect(outcome.isSynced, isTrue);
          final row = (await db.query(
            'imported_playlists',
            where: 'id = ?',
            whereArgs: [LocalDatabase.storedPlaylistId(logicalId, userId)],
          )).first;
          expect(row['title'], 'Newer Logical');
          expect(row['updated_at'], 5000);
        },
      );

      test('equal-timestamp tombstone wins regardless of order '
          '(tombstone first: $logicalFirst)', () async {
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: logicalId,
          userId: userId,
          title: 'Live Copy',
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(1),
        );
        final live = (
          id: logicalId,
          data: docData(title: 'Live Copy', updatedAt: 5000),
        );
        final tombstone = (
          id: legacyId,
          data: docData(title: 'Live Copy', updatedAt: 5000, isDeleted: true),
        );
        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async =>
            logicalFirst ? [tombstone, live] : [live, tombstone];

        final outcome = await CloudPlaylistSyncService.instance.restoreForUser(
          userId,
          pushLocal: false,
        );

        expect(outcome.isSynced, isTrue);
        final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
          userId,
        );
        expect(loaded.map((p) => p['id']), isNot(contains(logicalId)));
      });
    }

    test(
      'remote-only rows keep cloud created_at order after restore',
      () async {
        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async => [
          (
            id: 'p-created-later',
            data: {
              ...docData(title: 'Created Later', updatedAt: 4000),
              'created_at': 2000,
            },
          ),
          (
            id: 'p-created-first',
            data: {
              ...docData(title: 'Created First', updatedAt: 6000),
              'created_at': 1000,
            },
          ),
        ];

        final outcome = await CloudPlaylistSyncService.instance.restoreForUser(
          userId,
          pushLocal: false,
        );

        expect(outcome.isSynced, isTrue);
        final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
          userId,
        );
        expect(loaded.map((p) => p['id']).toList(), [
          'p-created-first',
          'p-created-later',
        ]);
      },
    );

    test(
      'listener diff applies only newer remote docs and ignores own stale write',
      () async {
        const uid = 'user-x';
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-listener',
          userId: uid,
          title: 'Local Copy',
          updatedAtMillis: 5000,
          isDeleted: false,
          songs: songsFor(1),
        );

        final stale = await CloudPlaylistSyncService.instance
            .applyRemoteChanges(uid, [
              (
                id: 'p-listener',
                data: docData(title: 'Stale Remote', updatedAt: 4000),
              ),
            ]);
        expect(stale.changed, isFalse);
        var loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
          uid,
        );
        expect(
          loaded.firstWhere((p) => p['id'] == 'p-listener')['title'],
          'Local Copy',
        );

        final newer = await CloudPlaylistSyncService.instance
            .applyRemoteChanges(uid, [
              (
                id: 'p-listener',
                data: docData(title: 'New Remote', updatedAt: 6000),
              ),
            ]);
        expect(newer.changed, isTrue);
        loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(uid);
        expect(
          loaded.firstWhere((p) => p['id'] == 'p-listener')['title'],
          'New Remote',
        );
      },
    );

    test('listener diff applies a remote tombstone', () async {
      const uid = 'user-x';
      await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
        id: 'p-listener-delete',
        userId: uid,
        title: 'To Delete',
        updatedAtMillis: 1000,
        isDeleted: false,
        songs: songsFor(1),
      );

      final result = await CloudPlaylistSyncService.instance.applyRemoteChanges(
        uid,
        [
          (
            id: 'p-listener-delete',
            data: docData(title: 'To Delete', updatedAt: 7000, isDeleted: true),
          ),
        ],
      );
      expect(result.changed, isTrue);
      final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
        uid,
      );
      expect(loaded.map((p) => p['id']), isNot(contains('p-listener-delete')));
    });

    test('account switch does not expose previous account playlists', () async {
      await LocalDatabase.instance.saveImportedPlaylist(
        id: 'p-account-a',
        userId: 'account-a',
        title: 'Account A Only',
        songs: songsFor(1),
      );
      CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async => [
        (id: 'p-account-b', data: docData(title: 'Account B', updatedAt: 5000)),
      ];

      await CloudPlaylistSyncService.instance.restoreForUser(
        'account-b',
        pushLocal: false,
      );

      final loadedB = await LocalDatabase.instance.getImportedPlaylistsForUser(
        'account-b',
      );
      expect(loadedB.map((p) => p['id']), ['p-account-b']);
      final loadedA = await LocalDatabase.instance.getImportedPlaylistsForUser(
        'account-a',
      );
      expect(loadedA.map((p) => p['id']), ['p-account-a']);
    });
  });

  group('tombstone retry queue', () {
    const uid = 'uid-1';

    tearDown(() {
      LocalDatabase.debugCloudSessionOverride = null;
      LocalDatabase.debugWriteTombstoneOverride = null;
    });

    test('offline delete is queued per uid and cleared after retry', () async {
      LocalDatabase.debugCloudSessionOverride = (uid: uid, email: null);
      await LocalDatabase.instance.saveImportedPlaylist(
        id: 'p-delete',
        userId: 'user-x',
        title: 'To Delete',
        songs: songsFor(1),
      );
      LocalDatabase.debugWriteTombstoneOverride = (_, _, _) async =>
          throw StateError('offline');

      await LocalDatabase.instance.deleteImportedPlaylist(
        'p-delete',
        userId: 'user-x',
      );

      var queued = await LocalDatabase.instance.debugGetSyncOutboxRows(
        uid: uid,
      );
      expect(
        queued.map((r) => '${r['kind']}/${r['doc_id']}'),
        ['tombstone/p-delete'],
      );

      final writes = <(String, String, int)>[];
      LocalDatabase.debugWriteTombstoneOverride = (u, docId, updatedAt) async {
        writes.add((u, docId, updatedAt));
        return true;
      };
      await LocalDatabase.instance.retryPendingTombstones();

      expect(writes.map((w) => (w.$1, w.$2)), [(uid, 'p-delete')]);
      queued = await LocalDatabase.instance.debugGetSyncOutboxRows(uid: uid);
      expect(queued, isEmpty);
    });

    test('failed drain backs off instead of retrying on every restore', () async {
      LocalDatabase.debugCloudSessionOverride = (uid: uid, email: null);
      await LocalDatabase.instance.saveImportedPlaylist(
        id: 'p-retry',
        userId: 'user-x',
        title: 'Retry Me',
        songs: songsFor(1),
      );
      LocalDatabase.debugWriteTombstoneOverride = (_, _, _) async =>
          throw StateError('offline');
      await LocalDatabase.instance.deleteImportedPlaylist(
        'p-retry',
        userId: 'user-x',
      );
      final now = DateTime.now().millisecondsSinceEpoch;
      await LocalDatabase.instance.drainSyncOutbox(nowMillis: now);

      var rows = await LocalDatabase.instance.debugGetSyncOutboxRows(uid: uid);
      expect(rows.single['attempts'], 1);
      expect((rows.single['next_retry_at'] as int), greaterThan(now));

      var writes = 0;
      LocalDatabase.debugWriteTombstoneOverride = (_, _, _) async {
        writes++;
        return true;
      };
      await LocalDatabase.instance.drainSyncOutbox(nowMillis: now + 1000);
      expect(writes, 0);

      await LocalDatabase.instance.drainSyncOutbox(
        nowMillis: now + const Duration(minutes: 1).inMilliseconds,
      );
      expect(writes, 1);
      rows = await LocalDatabase.instance.debugGetSyncOutboxRows(uid: uid);
      expect(rows, isEmpty);
    });

    test('another uid never retries a queued tombstone', () async {
      LocalDatabase.debugCloudSessionOverride = (uid: uid, email: null);
      await LocalDatabase.instance.setSetting(
        LocalDatabase.pendingTombstoneKey(uid, 'p-delete'),
        '1234',
      );

      LocalDatabase.debugCloudSessionOverride = (uid: 'uid-2', email: null);
      final writes = <String>[];
      LocalDatabase.debugWriteTombstoneOverride = (u, docId, _) async {
        writes.add('$u/$docId');
        return true;
      };
      await LocalDatabase.instance.retryPendingTombstones();

      expect(writes, isEmpty);
      expect(
        await LocalDatabase.instance.getSetting(
          LocalDatabase.pendingTombstoneKey(uid, 'p-delete'),
        ),
        '1234',
      );
    });
  });

  group('session identity guard', () {
    test('matching emails (case-insensitive) are allowed', () {
      expect(
        firebaseSessionMatchesLocalEmail(
          'User@Example.com',
          'user@example.com',
        ),
        isTrue,
      );
    });

    test('mismatched emails are rejected', () {
      expect(
        firebaseSessionMatchesLocalEmail('a@example.com', 'b@example.com'),
        isFalse,
      );
    });

    test('empty emails cannot be compared; allowed', () {
      expect(firebaseSessionMatchesLocalEmail(null, 'b@example.com'), isTrue);
      expect(firebaseSessionMatchesLocalEmail('a@example.com', ''), isTrue);
    });
  });

  group('newest-wins over local delete marker', () {
    test('strictly newer cloud copy revives a deleted playlist', () async {
      await LocalDatabase.instance.saveImportedPlaylist(
        id: 'p-revive',
        userId: 'user-x',
        title: 'Revive Me',
        songs: songsFor(1),
      );
      await LocalDatabase.instance.deleteImportedPlaylist(
        'p-revive',
        userId: 'user-x',
      );
      final deletedAt = int.parse(
        (await LocalDatabase.instance.getSetting(
          LocalDatabase.playlistDeletedAtKey('p-revive'),
        ))!,
      );

      final older = await LocalDatabase.instance
          .upsertImportedPlaylistFromCloud(
            id: 'p-revive',
            userId: 'user-x',
            title: 'Revive Me',
            updatedAtMillis: deletedAt - 1000,
            isDeleted: false,
            songs: songsFor(1),
          );
      expect(older, isFalse);

      final newer = await LocalDatabase.instance
          .upsertImportedPlaylistFromCloud(
            id: 'p-revive',
            userId: 'user-x',
            title: 'Revive Me',
            updatedAtMillis: deletedAt + 1000,
            isDeleted: false,
            songs: songsFor(1),
          );
      expect(newer, isTrue);
      expect(
        await LocalDatabase.instance.getSetting(
          LocalDatabase.playlistDeletedAtKey('p-revive'),
        ),
        isNull,
      );
      final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
        'user-x',
      );
      expect(loaded.map((p) => p['id']), contains('p-revive'));
    });
  });

  group('cloud sync notice text', () {
    test(
      'cloud sync notice text maps outcomes to device-only / pending banners',
      () {
        expect(cloudSyncNoticeText(const CloudSyncOutcome.synced()), isNull);
        expect(
          cloudSyncNoticeText(const CloudSyncOutcome.localOnly()),
          'Saved on this device only. Sign in with a cloud account to sync.',
        );
        expect(
          cloudSyncNoticeText(const CloudSyncOutcome.pending()),
          'Imported on this device. Cloud sync pending - retrying when online.',
        );
      },
    );
  });

  group('empty playlist sync guards', () {
    test('empty cloud doc does not wipe locally-stored tracks', () async {
      await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
        id: 'p-nonempty',
        userId: 'user-x',
        title: 'Earl Agustin',
        updatedAtMillis: 1000,
        isDeleted: false,
        songs: songsFor(3),
      );

      final applied = await LocalDatabase.instance
          .upsertImportedPlaylistFromCloud(
            id: 'p-nonempty',
            userId: 'user-x',
            title: 'Earl Agustin',
            updatedAtMillis: 9000,
            isDeleted: false,
            songs: const [],
          );

      expect(applied, isFalse);
      final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
        'user-x',
      );
      final playlist = loaded.firstWhere((p) => p['id'] == 'p-nonempty');
      expect((playlist['songs'] as List).length, 3);
    });

    test(
      'resyncImportedPlaylistToCloud skips empty active playlists',
      () async {
        await LocalDatabase.instance.saveImportedPlaylistOffline(
          id: 'p-empty-resync',
          userId: 'user-x',
          title: 'Ed Sheeran',
          songs: const [],
        );

        final outcome = await LocalDatabase.instance
            .resyncImportedPlaylistToCloud(
              id: 'p-empty-resync',
              userId: 'user-x',
            );

        expect(outcome.isLocalOnly, isTrue);
      },
    );

    test('clearImportedSongs resets playlist updated_at to 0', () async {
      await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
        id: 'p-cleared',
        userId: 'user-x',
        title: 'Cleared Test',
        updatedAtMillis: 5000,
        isDeleted: false,
        songs: songsFor(2),
      );

      await LocalDatabase.instance.clearImportedSongs();

      final row = (await db.query(
        'imported_playlists',
        where: 'id = ?',
        whereArgs: ['p-cleared'],
      )).first;
      expect(row['updated_at'], 0);
    });
  });

  group('review regression guards', () {
    test('resyncImportedPlaylistToCloud skips local-files playlists', () async {
      final tombstoneCalls = <String>[];
      LocalDatabase.debugCloudSessionOverride = (uid: 'fb-uid', email: null);
      LocalDatabase.debugWriteTombstoneOverride =
          (uid, docId, updatedAt) async {
            tombstoneCalls.add('$uid/$docId');
            return true;
          };
      addTearDown(() {
        LocalDatabase.debugCloudSessionOverride = null;
        LocalDatabase.debugWriteTombstoneOverride = null;
      });

      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: MusicPlayerController.localFilesPlaylistId,
        userId: 'user-x',
        title: 'Local Files',
        songs: songsFor(1),
      );
      await db.update(
        'imported_playlists',
        {'is_deleted': 1},
        where: 'id = ?',
        whereArgs: [MusicPlayerController.localFilesPlaylistId],
      );

      final outcome = await LocalDatabase.instance
          .resyncImportedPlaylistToCloud(
            id: MusicPlayerController.localFilesPlaylistId,
            userId: 'user-x',
          );

      expect(outcome.isLocalOnly, isTrue);
      expect(tombstoneCalls, isEmpty);
    });

    test(
      'resyncImportedPlaylistToCloud skips rows owned by another user',
      () async {
        final tombstoneCalls = <String>[];
        LocalDatabase.debugCloudSessionOverride = (uid: 'fb-uid', email: null);
        LocalDatabase.debugWriteTombstoneOverride =
            (uid, docId, updatedAt) async {
              tombstoneCalls.add('$uid/$docId');
              return true;
            };
        addTearDown(() {
          LocalDatabase.debugCloudSessionOverride = null;
          LocalDatabase.debugWriteTombstoneOverride = null;
        });

        await LocalDatabase.instance.saveImportedPlaylistOffline(
          id: 'p-other-owner',
          userId: '3',
          title: 'Legacy Owner',
          songs: songsFor(1),
        );
        await db.update(
          'imported_playlists',
          {'is_deleted': 1},
          where: 'id = ?',
          whereArgs: ['p-other-owner'],
        );

        final outcome = await LocalDatabase.instance
            .resyncImportedPlaylistToCloud(id: 'p-other-owner', userId: '6');

        expect(outcome.isLocalOnly, isTrue);
        expect(tombstoneCalls, isEmpty);
      },
    );

    test('resyncImportedPlaylistToCloud tombstone honors expectedUid', () async {
      final tombstoneCalls = <String>[];
      LocalDatabase.debugCloudSessionOverride = (uid: 'fb-uid', email: null);
      LocalDatabase.debugWriteTombstoneOverride =
          (uid, docId, updatedAt) async {
            tombstoneCalls.add('$uid/$docId');
            return true;
          };
      addTearDown(() {
        LocalDatabase.debugCloudSessionOverride = null;
        LocalDatabase.debugWriteTombstoneOverride = null;
      });

      await LocalDatabase.instance.saveImportedPlaylistOffline(
        id: 'p-deleted-other-uid',
        userId: '6',
        title: 'Deleted',
        songs: songsFor(1),
      );
      await db.update(
        'imported_playlists',
        {'is_deleted': 1},
        where: 'id = ?',
        whereArgs: ['p-deleted-other-uid'],
      );

      final outcome = await LocalDatabase.instance
          .resyncImportedPlaylistToCloud(
            id: 'p-deleted-other-uid',
            userId: '6',
            expectedUid: 'other-fb-uid',
          );

      expect(outcome.isLocalOnly, isTrue);
      expect(tombstoneCalls, isEmpty);
    });

    test(
      'localFirst startup still restores cloud playlists when SQLite is empty',
      () async {
        const uid = 'empty-local-user';
        final remoteGate = Completer<void>();
        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (userId) async {
          await remoteGate.future;
          return [
            (
              id: 'p-cloud-only',
              data: {
                'title': 'Cloud Only',
                'subtitle': 'Imported from Spotify',
                'is_deleted': false,
                'updated_at': 2000,
                'created_at': 2000,
                'tracks': songsFor(1),
              },
            ),
          ];
        };
        addTearDown(
          () => CloudPlaylistSyncService.debugFetchRemoteDocsOverride = null,
        );

        final controller = MusicPlayerController()
          ..autoDownloadOnImport = false;
        addTearDown(controller.dispose);
        for (
          var i = 0;
          i < 200 &&
              (controller.loadedUserId == null ||
                  controller.isLoadingPlaylists);
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        await controller.loadSavedPlaylists(userId: uid, localFirst: true);
        expect(controller.playlistById('p-cloud-only'), isNull);

        remoteGate.complete();
        for (
          var i = 0;
          i < 250 && controller.playlistById('p-cloud-only') == null;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(controller.playlistById('p-cloud-only'), isNotNull);
      },
    );

    test('post-cloud reload prunes tracks removed on another device', () async {
      const uid = 'prune-user';
      await LocalDatabase.instance.saveSetting(
        'songs_table_cleared_v1',
        'done',
      );
      await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
        id: 'p-prune',
        userId: uid,
        title: 'Prune Test',
        updatedAtMillis: 1000,
        isDeleted: false,
        songs: songsFor(3),
      );

      final controller = MusicPlayerController()..autoDownloadOnImport = false;
      addTearDown(controller.dispose);
      for (
        var i = 0;
        i < 200 &&
            (controller.loadedUserId == null || controller.isLoadingPlaylists);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      await controller.loadSavedPlaylists(
        userId: uid,
        localFirst: true,
        syncCloud: false,
      );
      expect(controller.playlistById('p-prune')?.songIds, [
        'song-0',
        'song-1',
        'song-2',
      ]);

      await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
        id: 'p-prune',
        userId: uid,
        title: 'Prune Test',
        updatedAtMillis: 2000,
        isDeleted: false,
        songs: songsFor(1),
      );

      await controller.loadSavedPlaylists(userId: uid, syncCloud: false);
      expect(controller.playlistById('p-prune')?.songIds, ['song-0']);
    });

    test(
      'background refresh removes download snapshot with account-scoped tombstone',
      () async {
        const uid = 'snapshot-user';
        const logicalId = 'download-abc';
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: logicalId,
          userId: uid,
          title: 'Downloaded Mix',
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(1),
        );

        final controller = MusicPlayerController()
          ..autoDownloadOnImport = false;
        addTearDown(controller.dispose);
        for (
          var i = 0;
          i < 200 &&
              (controller.loadedUserId == null ||
                  controller.isLoadingPlaylists);
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        await controller.loadSavedPlaylists(
          userId: uid,
          localFirst: true,
          syncCloud: false,
        );
        expect(controller.playlistById(logicalId), isNotNull);

        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: logicalId,
          userId: uid,
          title: 'Downloaded Mix',
          updatedAtMillis: 2000,
          isDeleted: true,
          songs: const [],
        );

        await controller.loadSavedPlaylists(userId: uid, syncCloud: false);
        expect(controller.playlistById(logicalId), isNull);
      },
    );

    test(
      'offline tombstone does not overwrite a strictly newer remote re-import',
      () async {
        const uid = 'uid-tombstone';
        const localUserId = 'user-tombstone';
        const playlistId = 'p-reimport';
        final key = LocalDatabase.pendingTombstoneKey(uid, playlistId);

        LocalDatabase.debugCloudSessionOverride = (uid: uid, email: null);
        addTearDown(() => LocalDatabase.debugCloudSessionOverride = null);
        await LocalDatabase.instance.setSetting(
          'deleted_playlist_$playlistId',
          'true',
        );
        await LocalDatabase.instance.setSetting(
          LocalDatabase.playlistDeletedAtKey(playlistId),
          '2000',
        );
        await LocalDatabase.instance.setSetting(key, '2000');

        final tombstoneWrites = <(String, String, int)>[];
        LocalDatabase.debugWriteTombstoneOverride = (u, docId, at) async {
          tombstoneWrites.add((u, docId, at));
          return true;
        };
        addTearDown(() => LocalDatabase.debugWriteTombstoneOverride = null);

        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async => [
          (
            id: playlistId,
            data: {
              'title': 'Re-imported Elsewhere',
              'subtitle': 'Imported from Spotify',
              'is_deleted': false,
              'updated_at': 3000,
              'created_at': 3000,
              'tracks': songsFor(2),
            },
          ),
        ];
        addTearDown(
          () => CloudPlaylistSyncService.debugFetchRemoteDocsOverride = null,
        );

        final outcome = await CloudPlaylistSyncService.instance.restoreForUser(
          localUserId,
          pushLocal: false,
        );
        expect(outcome.isSynced, isTrue);
        expect(tombstoneWrites, isEmpty);
        expect(await LocalDatabase.instance.getSetting(key), isNull);

        final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
          localUserId,
        );
        expect(loaded.map((p) => p['id']), contains(playlistId));
      },
    );

    test(
      'offline tombstone replays when remote copy is older and stays deleted',
      () async {
        const uid = 'uid-tombstone-old';
        const localUserId = 'user-tombstone-old';
        const playlistId = 'p-deleted';
        final key = LocalDatabase.pendingTombstoneKey(uid, playlistId);

        LocalDatabase.debugCloudSessionOverride = (uid: uid, email: null);
        addTearDown(() => LocalDatabase.debugCloudSessionOverride = null);
        await LocalDatabase.instance.setSetting(
          'deleted_playlist_$playlistId',
          'true',
        );
        await LocalDatabase.instance.setSetting(
          LocalDatabase.playlistDeletedAtKey(playlistId),
          '2000',
        );
        await LocalDatabase.instance.setSetting(key, '2000');

        final tombstoneWrites = <(String, String, int)>[];
        LocalDatabase.debugWriteTombstoneOverride = (u, docId, at) async {
          tombstoneWrites.add((u, docId, at));
          return true;
        };
        addTearDown(() => LocalDatabase.debugWriteTombstoneOverride = null);

        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async => [
          (
            id: playlistId,
            data: {
              'title': 'Old Live Copy',
              'subtitle': 'Imported from Spotify',
              'is_deleted': false,
              'updated_at': 1000,
              'created_at': 1000,
              'tracks': songsFor(1),
            },
          ),
        ];
        addTearDown(
          () => CloudPlaylistSyncService.debugFetchRemoteDocsOverride = null,
        );

        final outcome = await CloudPlaylistSyncService.instance.restoreForUser(
          localUserId,
          pushLocal: false,
        );
        expect(outcome.isSynced, isTrue);
        expect(tombstoneWrites, [(uid, playlistId, 2000)]);
        expect(await LocalDatabase.instance.getSetting(key), isNull);

        final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
          localUserId,
        );
        expect(loaded.map((p) => p['id']), isNot(contains(playlistId)));
      },
    );

    test(
      'deleting a playlist song resyncs remaining tracks to cloud',
      () async {
        const uid = 'song-resync-user';
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-song-resync',
          userId: uid,
          title: 'Resync Playlist',
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(2),
        );

        final synced = <(String, List<String>)>[];
        LocalDatabase.debugWritePlaylistOverride = (playlistId, songs) async {
          synced.add((
            playlistId,
            songs.map((s) => s['id'] as String).toList(),
          ));
          return const CloudSyncOutcome.synced();
        };
        addTearDown(() => LocalDatabase.debugWritePlaylistOverride = null);

        await LocalDatabase.instance.deleteImportedSongFromPlaylist(
          playlistId: 'p-song-resync',
          songId: 'song-1',
          userId: uid,
        );

        expect(synced, hasLength(1));
        expect(synced.single.$1, 'p-song-resync');
        expect(synced.single.$2, ['song-0']);
      },
    );

    test(
      'localFirst skips Spotify recovery when cloud restore fails',
      () async {
        const uid = 'spotify-defer-user';
        const spotifyUrl =
            'https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M';
        await LocalDatabase.instance.saveSetting(
          'songs_table_cleared_v1',
          'done',
        );
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-spotify-defer',
          userId: uid,
          title: 'Partial Spotify',
          spotifyUrl: spotifyUrl,
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(1),
        );

        var importCalls = 0;
        MusicPlayerController.debugImportSpotifyLinkOverride = (url) async {
          importCalls++;
          return SpotifyImportResult(
            type: SpotifyLinkType.playlist,
            title: 'Partial Spotify',
            subtitle: 'Spotify playlist',
            tracks: [
              const SpotifyImportedTrack(
                spotifyId: 'sp1',
                title: 'Track A',
                artist: 'Artist',
                album: 'Album',
                duration: Duration(minutes: 3),
              ),
              const SpotifyImportedTrack(
                spotifyId: 'sp2',
                title: 'Track B',
                artist: 'Artist',
                album: 'Album',
                duration: Duration(minutes: 3),
              ),
            ],
          );
        };
        addTearDown(
          () => MusicPlayerController.debugImportSpotifyLinkOverride = null,
        );

        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async =>
            throw StateError('offline');
        addTearDown(
          () => CloudPlaylistSyncService.debugFetchRemoteDocsOverride = null,
        );

        final controller = MusicPlayerController()
          ..autoDownloadOnImport = false;
        addTearDown(controller.dispose);
        for (
          var i = 0;
          i < 200 &&
              (controller.loadedUserId == null ||
                  controller.isLoadingPlaylists);
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        await controller.loadSavedPlaylists(userId: uid, localFirst: true);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(importCalls, 0);

        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async => [];
        await controller.loadSavedPlaylists(userId: uid, localFirst: true);
        for (var i = 0; i < 100 && importCalls == 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(importCalls, 1);
        for (var i = 0; i < 100; i++) {
          final loaded = await LocalDatabase.instance
              .getImportedPlaylistsForUser(uid);
          final row = loaded.firstWhere((p) => p['id'] == 'p-spotify-defer');
          if ((row['songs'] as List).length >= 3) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
          uid,
        );
        final row = loaded.firstWhere((p) => p['id'] == 'p-spotify-defer');
        expect((row['songs'] as List).length, 3);
      },
    );

    test(
      'deferred Spotify repair ignores replacement playlist under same ID',
      () async {
        const uid = 'spotify-guard-user';
        const oldUrl =
            'https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M';
        const newUrl =
            'https://open.spotify.com/playlist/37i9dQZF1DX0XUs05TOQdW';
        await LocalDatabase.instance.saveSetting(
          'songs_table_cleared_v1',
          'done',
        );
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-spotify-guard',
          userId: uid,
          title: 'Original Playlist',
          spotifyUrl: oldUrl,
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(1),
        );

        final fetchGate = Completer<SpotifyImportResult>();
        var oldFetchStarted = false;
        MusicPlayerController.debugImportSpotifyLinkOverride = (url) async {
          if (url == oldUrl) {
            oldFetchStarted = true;
            return fetchGate.future;
          }
          return SpotifyImportResult(
            type: SpotifyLinkType.playlist,
            title: 'Replacement Playlist',
            subtitle: 'Spotify playlist',
            tracks: const [],
          );
        };
        addTearDown(
          () => MusicPlayerController.debugImportSpotifyLinkOverride = null,
        );

        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async => [];
        addTearDown(
          () => CloudPlaylistSyncService.debugFetchRemoteDocsOverride = null,
        );

        final controller = MusicPlayerController()
          ..autoDownloadOnImport = false;
        addTearDown(controller.dispose);
        for (
          var i = 0;
          i < 200 &&
              (controller.loadedUserId == null ||
                  controller.isLoadingPlaylists);
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        await controller.loadSavedPlaylists(userId: uid, localFirst: true);
        for (var i = 0; i < 100 && !oldFetchStarted; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(oldFetchStarted, isTrue);

        // Replace row under the exact same ID with a newer version and link.
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-spotify-guard',
          userId: uid,
          title: 'Replacement Playlist',
          spotifyUrl: newUrl,
          updatedAtMillis: 2000,
          isDeleted: false,
          songs: songsFor(1),
        );

        fetchGate.complete(
          SpotifyImportResult(
            type: SpotifyLinkType.playlist,
            title: 'Original Playlist',
            subtitle: 'Spotify playlist',
            tracks: [
              const SpotifyImportedTrack(
                spotifyId: 'old1',
                title: 'Old Track 1',
                artist: 'Artist',
                album: 'Album',
                duration: Duration(minutes: 3),
              ),
              const SpotifyImportedTrack(
                spotifyId: 'old2',
                title: 'Old Track 2',
                artist: 'Artist',
                album: 'Album',
                duration: Duration(minutes: 3),
              ),
            ],
          ),
        );
        await controller.waitForPendingSpotifyRepairs();

        final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
          uid,
        );
        final row = loaded.firstWhere((p) => p['id'] == 'p-spotify-guard');
        expect(row['title'], 'Replacement Playlist');
        expect(row['spotify_url'], newUrl);
        expect((row['songs'] as List).map((s) => s['id']), ['song-0']);
      },
    );

    test(
      'deferred Spotify repair skips stale persistence after guard passes',
      () async {
        const uid = 'spotify-guard-post-check-user';
        const oldUrl =
            'https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M';
        const newUrl =
            'https://open.spotify.com/playlist/37i9dQZF1DX0XUs05TOQdW';
        await LocalDatabase.instance.saveSetting(
          'songs_table_cleared_v1',
          'done',
        );
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-spotify-replace-late',
          userId: uid,
          title: 'Original Replace',
          spotifyUrl: oldUrl,
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(1),
        );

        final persistStarted = Completer<void>();
        final persistGate = Completer<void>();
        var pausedOnce = false;
        AuthService.instance.debugEnsureDesktopSessionOverride = () async {
          if (!pausedOnce) {
            pausedOnce = true;
            if (!persistStarted.isCompleted) persistStarted.complete();
            await persistGate.future;
          }
        };
        addTearDown(
          () => AuthService.instance.debugEnsureDesktopSessionOverride = null,
        );

        MusicPlayerController.debugImportSpotifyLinkOverride = (url) async =>
            SpotifyImportResult(
              type: SpotifyLinkType.playlist,
              title: 'Stale Repair',
              subtitle: 'Spotify playlist',
              tracks: const [
                SpotifyImportedTrack(
                  spotifyId: 'old1',
                  title: 'Old Track 1',
                  artist: 'Artist',
                  album: 'Album',
                  duration: Duration(minutes: 3),
                ),
                SpotifyImportedTrack(
                  spotifyId: 'old2',
                  title: 'Old Track 2',
                  artist: 'Artist',
                  album: 'Album',
                  duration: Duration(minutes: 3),
                ),
              ],
            );
        addTearDown(
          () => MusicPlayerController.debugImportSpotifyLinkOverride = null,
        );
        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = (_) async => [];
        addTearDown(
          () => CloudPlaylistSyncService.debugFetchRemoteDocsOverride = null,
        );

        final controller = MusicPlayerController()
          ..autoDownloadOnImport = false;
        addTearDown(controller.dispose);
        for (
          var i = 0;
          i < 200 &&
              (controller.loadedUserId == null ||
                  controller.isLoadingPlaylists);
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        // Case 1: replacement commits after guard check, before persistence.
        await controller.loadSavedPlaylists(userId: uid, localFirst: true);
        await persistStarted.future.timeout(const Duration(seconds: 5));

        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-spotify-replace-late',
          userId: uid,
          title: 'Replacement Late',
          spotifyUrl: newUrl,
          updatedAtMillis: 2000,
          isDeleted: false,
          songs: songsFor(1),
        );
        persistGate.complete();
        await controller
            .waitForPendingCloudRestores(userId: uid)
            .timeout(const Duration(seconds: 5));
        await controller.waitForPendingSpotifyRepairs();

        final afterReplace = await LocalDatabase.instance
            .getImportedPlaylistsForUser(uid);
        final replaced = afterReplace.firstWhere(
          (p) => p['id'] == 'p-spotify-replace-late',
        );
        expect(replaced['title'], 'Replacement Late');
        expect(replaced['spotify_url'], newUrl);
        expect((replaced['songs'] as List).map((s) => s['id']), ['song-0']);

        // Case 2: deletion commits after guard check, before persistence.
        await LocalDatabase.instance.saveUser(
          id: 'del-late-user',
          email: 'del-late@example.com',
          displayName: 'Del Late',
          authProvider: 'password',
          passwordHash: LocalDatabase.hashPassword('pw'),
        );
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-spotify-del-race',
          userId: 'del-late-user',
          title: 'Delete Race',
          spotifyUrl: oldUrl,
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(1),
        );
        final deletePersistStarted = Completer<void>();
        final deletePersistGate = Completer<void>();
        var pausedDelete = false;
        AuthService.instance.debugEnsureDesktopSessionOverride = () async {
          if (!pausedDelete) {
            pausedDelete = true;
            if (!deletePersistStarted.isCompleted) {
              deletePersistStarted.complete();
            }
            await deletePersistGate.future;
          }
        };

        await controller.loadSavedPlaylists(
          userId: 'del-late-user',
          localFirst: true,
        );
        await deletePersistStarted.future.timeout(const Duration(seconds: 5));

        await LocalDatabase.instance.deleteImportedPlaylist(
          'p-spotify-del-race',
          userId: 'del-late-user',
        );
        deletePersistGate.complete();
        await controller
            .waitForPendingCloudRestores(userId: 'del-late-user')
            .timeout(const Duration(seconds: 5));
        await controller.waitForPendingSpotifyRepairs();

        final afterDelete = await LocalDatabase.instance
            .getImportedPlaylistsForUser('del-late-user');
        expect(
          afterDelete.where((p) => p['id'] == 'p-spotify-del-race'),
          isEmpty,
        );
        final deletedGuard = await LocalDatabase.instance
            .getImportedPlaylistRepairGuard(
              'p-spotify-del-race',
              userId: 'del-late-user',
            );
        expect(deletedGuard, isNull);
        expect(
          await LocalDatabase.instance.getSetting(
            'deleted_playlist_${LocalDatabase.storedPlaylistId('p-spotify-del-race', 'del-late-user')}',
          ),
          'true',
        );
      },
    );

    test(
      'pending Firebase restore does not persist session over newer sign-in or sign-out',
      () async {
        await LocalDatabase.instance.saveUser(
          id: '2',
          email: 'a@example.com',
          displayName: 'Account A',
          authProvider: 'password',
          firebaseUid: 'fb-a',
        );
        await LocalDatabase.instance.saveUser(
          id: '3',
          email: 'b@example.com',
          displayName: 'Account B',
          authProvider: 'password',
        );
        addTearDown(() {
          AuthService.instance.debugMirrorFirebaseUserOverride = null;
          AuthService.instance.setCurrentUserForTesting(null);
        });

        // Pause A's mirror, sign in B, then release A.
        final mirrorStarted = Completer<void>();
        final mirrorGate = Completer<String?>();
        AuthService.instance.debugMirrorFirebaseUserOverride = (_) {
          if (!mirrorStarted.isCompleted) mirrorStarted.complete();
          return mirrorGate.future;
        };
        AuthService.instance.setCurrentUserForTesting(null);

        final restoreA = AuthService.instance.restoreAuthStateUserForTesting(
          _FakeFirebaseUser(
            uid: 'fb-a',
            email: 'a@example.com',
            emailVerified: true,
          ),
          currentFirebaseUid: () => 'fb-a',
        );
        await mirrorStarted.future.timeout(const Duration(seconds: 5));

        await LocalDatabase.instance.saveActiveSession('3');
        AuthService.instance.setCurrentUserForTesting(
          const LocalUser(
            id: '3',
            email: 'b@example.com',
            displayName: 'Account B',
            role: 'user',
          ),
        );

        mirrorGate.complete('2');
        await restoreA;

        expect(AuthService.instance.currentUserId, '3');
        expect(await LocalDatabase.instance.getActiveSessionUserId(), '3');

        // Pause A's mirror, sign out, then release A.
        final signOutMirrorStarted = Completer<void>();
        final signOutMirrorGate = Completer<String?>();
        AuthService.instance.debugMirrorFirebaseUserOverride = (_) {
          if (!signOutMirrorStarted.isCompleted) {
            signOutMirrorStarted.complete();
          }
          return signOutMirrorGate.future;
        };
        AuthService.instance.setCurrentUserForTesting(null);
        await LocalDatabase.instance.saveActiveSession('3');

        final restoreAfterSignOut = AuthService.instance
            .restoreAuthStateUserForTesting(
              _FakeFirebaseUser(
                uid: 'fb-a',
                email: 'a@example.com',
                emailVerified: true,
              ),
              currentFirebaseUid: () => 'fb-a',
            );
        await signOutMirrorStarted.future.timeout(const Duration(seconds: 5));

        await AuthService.instance.signOut();
        signOutMirrorGate.complete('2');
        await restoreAfterSignOut;

        expect(AuthService.instance.currentUserId, isEmpty);
        expect(await LocalDatabase.instance.getActiveSessionUserId(), isNull);
      },
    );

    test('pending email update marker matches only the initiating account', () {
      final marker = encodePendingEmailUpdate(
        fromEmail: 'Old@Example.com',
        toEmail: 'New@Example.com',
        localUserId: '2',
      );
      expect(
        matchesPendingEmailUpdate(
          rawMarker: marker,
          firebaseEmail: 'old@example.com',
          localEmail: 'new@example.com',
          localUserId: '2',
        ),
        isTrue,
      );
      expect(
        matchesPendingEmailUpdate(
          rawMarker: marker,
          firebaseEmail: 'old@example.com',
          localEmail: 'new@example.com',
          localUserId: '3',
        ),
        isFalse,
      );
      expect(
        matchesPendingEmailUpdate(
          rawMarker: marker,
          firebaseEmail: 'other@example.com',
          localEmail: 'new@example.com',
          localUserId: '2',
        ),
        isFalse,
      );
      expect(
        matchesPendingEmailUpdate(
          rawMarker: marker,
          firebaseEmail: 'old@example.com',
          localEmail: 'other@example.com',
          localUserId: '2',
        ),
        isFalse,
      );
      expect(
        matchesPendingEmailUpdate(
          rawMarker: 'malformed',
          firebaseEmail: 'old@example.com',
          localEmail: 'new@example.com',
          localUserId: '2',
        ),
        isFalse,
      );
    });

    test(
      'matchesCurrentFirebaseSession honors pending email marker for exact account',
      () async {
        AuthService.instance.setCurrentUserForTesting(
          const LocalUser(
            id: '2',
            email: 'new@example.com',
            displayName: 'User',
            role: 'user',
          ),
        );
        addTearDown(() => AuthService.instance.setCurrentUserForTesting(null));
        await LocalDatabase.instance.setSetting(
          'pending_email_update_fb-2',
          encodePendingEmailUpdate(
            fromEmail: 'old@example.com',
            toEmail: 'new@example.com',
            localUserId: '2',
          ),
        );

        expect(
          await AuthService.instance.matchesCurrentFirebaseSession(
            'fb-2',
            'old@example.com',
          ),
          isTrue,
        );
        expect(
          await AuthService.instance.matchesCurrentFirebaseSession(
            'fb-other',
            'old@example.com',
          ),
          isFalse,
        );
        expect(
          await AuthService.instance.matchesCurrentFirebaseSession(
            'fb-2',
            'stranger@example.com',
          ),
          isFalse,
        );
        AuthService.instance.setCurrentUserForTesting(
          const LocalUser(
            id: '3',
            email: 'new@example.com',
            displayName: 'Other',
            role: 'user',
          ),
        );
        expect(
          await AuthService.instance.matchesCurrentFirebaseSession(
            'fb-2',
            'old@example.com',
          ),
          isFalse,
        );
      },
    );

    test(
      'mirror preserves local id, records firebase_uid, and refuses unverified takeover',
      () async {
        final originalHash = LocalDatabase.hashPassword('owner-pass');
        await LocalDatabase.instance.saveUser(
          id: '2',
          email: 'owner@example.com',
          displayName: 'Owner',
          authProvider: 'password',
          passwordHash: originalHash,
        );
        await LocalDatabase.instance.saveActiveSession('2');

        final unlinkedRow = (await LocalDatabase.instance.getUserById('2'))!;
        expect(
          AuthService.instance.isLocalOnlyAccountForTesting(unlinkedRow),
          isTrue,
        );

        // Unverified Firebase user without matching local password must fail.
        await expectLater(
          AuthService.instance.mirrorFirebaseUserForTesting(
            _FakeFirebaseUser(
              uid: 'fb-attacker',
              email: 'owner@example.com',
              emailVerified: false,
            ),
            passwordHash: LocalDatabase.hashPassword('attacker-pass'),
            localPasswordToVerify: 'attacker-pass',
            throwOnError: true,
          ),
          throwsA(
            isA<FirebaseAuthException>().having(
              (e) => e.code,
              'code',
              'account-exists-with-different-credential',
            ),
          ),
        );
        final afterRefusal = (await LocalDatabase.instance.getUserById('2'))!;
        expect(afterRefusal['password_hash'], originalHash);
        expect(afterRefusal['firebase_uid'], isNull);
        expect(await LocalDatabase.instance.getActiveSessionUserId(), '2');

        // Unverified Firebase user with matching local password links cleanly.
        final linkedId = await AuthService.instance
            .mirrorFirebaseUserForTesting(
              _FakeFirebaseUser(
                uid: 'fb-owner',
                email: 'owner@example.com',
                emailVerified: false,
              ),
              passwordHash: LocalDatabase.hashPassword('new-fb-pass'),
              localPasswordToVerify: 'owner-pass',
              throwOnError: true,
            );
        expect(linkedId, '2');
        final linkedRow = (await LocalDatabase.instance.getUserById('2'))!;
        expect(linkedRow['firebase_uid'], 'fb-owner');
        expect(
          AuthService.instance.isLocalOnlyAccountForTesting(linkedRow),
          isFalse,
        );

        // saveUser with null firebaseUid preserves the recorded link.
        await LocalDatabase.instance.saveUser(
          id: '2',
          email: 'owner@example.com',
          displayName: 'Owner Updated',
          authProvider: 'password',
        );
        final preserved = (await LocalDatabase.instance.getUserById('2'))!;
        expect(preserved['firebase_uid'], 'fb-owner');

        // A different Firebase UID cannot overwrite an already-linked row.
        await expectLater(
          AuthService.instance.mirrorFirebaseUserForTesting(
            _FakeFirebaseUser(
              uid: 'fb-other',
              email: 'owner@example.com',
              emailVerified: true,
            ),
            passwordHash: LocalDatabase.hashPassword('other-pass'),
            throwOnError: true,
          ),
          throwsA(
            isA<FirebaseAuthException>().having(
              (e) => e.code,
              'code',
              'account-exists-with-different-credential',
            ),
          ),
        );
      },
    );

    test(
      'local-only account allows Spotify recovery while linked cloud account stays gated',
      () async {
        const spotifyUrl =
            'https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M';
        await LocalDatabase.instance.saveSetting(
          'songs_table_cleared_v1',
          'done',
        );
        await LocalDatabase.instance.saveUser(
          id: '2',
          email: 'local@example.com',
          displayName: 'Local Only',
          authProvider: 'password',
          passwordHash: LocalDatabase.hashPassword('pw'),
        );
        await LocalDatabase.instance.saveUser(
          id: '3',
          email: 'cloud@example.com',
          displayName: 'Cloud Linked',
          authProvider: 'password',
          passwordHash: LocalDatabase.hashPassword('pw'),
          firebaseUid: 'fb-3',
        );
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-local-recover',
          userId: '2',
          title: 'Local Recover',
          spotifyUrl: spotifyUrl,
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(1),
        );
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-cloud-gated',
          userId: '3',
          title: 'Cloud Gated',
          spotifyUrl: spotifyUrl,
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(1),
        );

        var importCalls = 0;
        MusicPlayerController.debugImportSpotifyLinkOverride = (_) async {
          importCalls++;
          return SpotifyImportResult(
            type: SpotifyLinkType.playlist,
            title: 'Recovered',
            subtitle: 'Spotify playlist',
            tracks: const [
              SpotifyImportedTrack(
                spotifyId: 't1',
                title: 'Track 1',
                artist: 'Artist',
                album: 'Album',
                duration: Duration(minutes: 3),
              ),
              SpotifyImportedTrack(
                spotifyId: 't2',
                title: 'Track 2',
                artist: 'Artist',
                album: 'Album',
                duration: Duration(minutes: 3),
              ),
            ],
          );
        };
        addTearDown(
          () => MusicPlayerController.debugImportSpotifyLinkOverride = null,
        );
        CloudPlaylistSyncService.debugFetchRemoteDocsOverride = null;

        final controller = MusicPlayerController()
          ..autoDownloadOnImport = false;
        addTearDown(controller.dispose);
        for (
          var i = 0;
          i < 200 &&
              (controller.loadedUserId == null ||
                  controller.isLoadingPlaylists);
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        // Cloud-linked numeric account with localOnly outcome must not recover
        // on either foreground or background restore.
        await controller.loadSavedPlaylists(userId: '3', localFirst: false);
        await controller.waitForPendingSpotifyRepairs();
        expect(importCalls, 0);
        await controller.loadSavedPlaylists(userId: '3', localFirst: true);
        await controller
            .waitForPendingCloudRestores(userId: '3')
            .timeout(const Duration(seconds: 5));
        await controller.waitForPendingSpotifyRepairs();
        expect(importCalls, 0);

        // Established local-only account recovers on background restore.
        await controller.loadSavedPlaylists(userId: '2', localFirst: true);
        for (var i = 0; i < 100 && importCalls == 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await controller.waitForPendingSpotifyRepairs();
        expect(importCalls, 1);

        final loaded = await LocalDatabase.instance.getImportedPlaylistsForUser(
          '2',
        );
        final row = loaded.firstWhere((p) => p['id'] == 'p-local-recover');
        expect((row['songs'] as List).length, 3);

        // Established local-only account also recovers on foreground restore.
        await LocalDatabase.instance.saveUser(
          id: '4',
          email: 'local-fg@example.com',
          displayName: 'Local FG',
          authProvider: 'password',
          passwordHash: LocalDatabase.hashPassword('pw'),
        );
        await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
          id: 'p-local-fg',
          userId: '4',
          title: 'Local Foreground',
          spotifyUrl: spotifyUrl,
          updatedAtMillis: 1000,
          isDeleted: false,
          songs: songsFor(1),
        );
        await controller.loadSavedPlaylists(userId: '4', localFirst: false);
        await controller.waitForPendingSpotifyRepairs();
        expect(importCalls, 2);
        final fgLoaded = await LocalDatabase.instance
            .getImportedPlaylistsForUser('4');
        final fgRow = fgLoaded.firstWhere((p) => p['id'] == 'p-local-fg');
        expect((fgRow['songs'] as List).length, 3);
      },
    );
  });
}

class _FakeFirebaseUser extends Fake implements User {
  _FakeFirebaseUser({
    required this.uid,
    required this.email,
    required this.emailVerified,
  });

  @override
  final String uid;

  @override
  final String? email;

  @override
  final bool emailVerified;

  @override
  String? get displayName => null;

  @override
  String? get photoURL => null;

  @override
  List<UserInfo> get providerData => const [];
}
