import 'package:flutter_test/flutter_test.dart';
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
}
