import 'package:flutter_test/flutter_test.dart';
import 'package:music/data/local_database.dart';
import 'package:music/services/cloud_playlist_sync_service.dart';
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

  test('saveImportedPlaylist reports localOnly and persists without Firebase', () async {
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
  });

  test('upsertImportedPlaylistFromCloud inserts remote playlist and order', () async {
    final created = await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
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
  });

  test('newest-wins: older cloud copy does not overwrite newer local', () async {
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
  });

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

  test('stale cloud tombstone does not hide a newer local radio re-import', () async {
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
  });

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

    test('legacy unscoped marker blocks restoring a scoped radio playlist', () async {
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
      final loaded = await LocalDatabase.instance
          .getImportedPlaylistsForUser(userId);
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
    });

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
          CloudPlaylistSyncService.debugFetchRemoteDocsOverride =
              (_) async => logicalFirst ? [newer, older] : [older, newer];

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

      test(
        'equal-timestamp tombstone wins regardless of order '
        '(tombstone first: $logicalFirst)',
        () async {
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
            data: docData(
              title: 'Live Copy',
              updatedAt: 5000,
              isDeleted: true,
            ),
          );
          CloudPlaylistSyncService.debugFetchRemoteDocsOverride =
              (_) async => logicalFirst
              ? [tombstone, live]
              : [live, tombstone];

          final outcome = await CloudPlaylistSyncService.instance
              .restoreForUser(userId, pushLocal: false);

          expect(outcome.isSynced, isTrue);
          final loaded = await LocalDatabase.instance
              .getImportedPlaylistsForUser(userId);
          expect(loaded.map((p) => p['id']), isNot(contains(logicalId)));
        },
      );
    }
  });
}
