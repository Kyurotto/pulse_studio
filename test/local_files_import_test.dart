import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:music/controllers/music_player_controller.dart';
import 'package:music/data/local_database.dart';
import 'package:music/services/local_files_import_service.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late Directory tempRoot;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    LocalDatabase.setDatabaseForTesting(db);
    await LocalDatabase.instance.createAllTables(db);
    await LocalDatabase.instance.initialize();
    await LocalDatabase.instance.saveSetting('songs_table_cleared_v1', 'done');
    tempRoot = await Directory.systemTemp.createTemp('local_files_test_');
  });

  tearDown(() async {
    await db.close();
    LocalDatabase.setDatabaseForTesting(null);
    if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
  });

  group('LocalFilesImportService helpers', () {
    test('parseFileName splits "Artist - Title" and cleans underscores', () {
      expect(LocalFilesImportService.parseFileName('The_Beatles - Hey_Jude'), (
        title: 'Hey Jude',
        artist: 'The Beatles',
      ));
      expect(LocalFilesImportService.parseFileName('Just a title'), (
        title: 'Just a title',
        artist: 'Unknown Artist',
      ));
      expect(LocalFilesImportService.parseFileName(''), (
        title: 'Unknown Title',
        artist: 'Unknown Artist',
      ));
    });

    test('audioExtensions filters audio files only', () {
      expect(LocalFilesImportService.audioExtensions, contains('.mp3'));
      expect(LocalFilesImportService.audioExtensions, contains('.flac'));
      expect(LocalFilesImportService.audioExtensions, contains('.m4a'));
      expect(LocalFilesImportService.audioExtensions, contains('.wav'));
      expect(LocalFilesImportService.audioExtensions, isNot(contains('.txt')));
      expect(LocalFilesImportService.audioExtensions, isNot(contains('.jpg')));
    });

    test(
      'fingerprint is stable across rename and changes with content',
      () async {
        final a = File(p.join(tempRoot.path, 'a.mp3'));
        await a.writeAsBytes(List<int>.generate(4096, (i) => i % 251));
        final b = File(p.join(tempRoot.path, 'b.mp3'));
        await a.copy(b.path);
        final c = File(p.join(tempRoot.path, 'c.mp3'));
        await c.writeAsBytes(List<int>.generate(4096, (i) => (i + 1) % 251));

        final first = await LocalFilesImportService.fingerprint(a);
        final renamed = await LocalFilesImportService.fingerprint(b);
        final changed = await LocalFilesImportService.fingerprint(c);

        expect(first, startsWith('local-'));
        expect(renamed, first);
        expect(changed, isNot(first));
      },
    );
  });

  group('LocalFilesImportService.scan', () {
    test(
      'imports audio recursively, copies into offline dir, skips junk',
      () async {
        final inbox = Directory(p.join(tempRoot.path, 'inbox'));
        final offline = Directory(p.join(tempRoot.path, 'offline_downloads'));
        await Directory(p.join(inbox.path, 'nested')).create(recursive: true);

        final songFile = File(
          p.join(inbox.path, 'Artist Name - Song Title.mp3'),
        );
        await songFile.writeAsBytes(List<int>.generate(6000, (i) => i % 200));
        final nestedFile = File(
          p.join(inbox.path, 'nested', 'Nested Track.flac'),
        );
        await nestedFile.writeAsBytes(List<int>.generate(3000, (i) => i % 199));
        await File(p.join(inbox.path, 'notes.txt')).writeAsString('ignore');
        await File(p.join(inbox.path, '.hidden.mp3')).writeAsBytes([1, 2, 3]);
        await File(p.join(inbox.path, 'empty.mp3')).writeAsBytes([]);

        final service = LocalFilesImportService.instance;
        final result = await service.scan(inboxDir: inbox, offlineDir: offline);

        expect(result.folderPath, inbox.path);
        expect(result.foundFiles, 3); // mp3 + flac + empty.mp3
        expect(result.importedTracks, hasLength(2));

        final byTitle = {for (final t in result.importedTracks) t.title: t};
        final main = byTitle['Song Title']!;
        expect(main.artist, 'Artist Name');
        expect(main.genre, 'Local Files');
        expect(p.basename(main.audioPath), '${main.id}.mp3');
        expect(File(main.audioPath).existsSync(), isTrue);
        expect(await File(main.audioPath).length(), await songFile.length());

        final nested = byTitle['Nested Track']!;
        expect(nested.artist, 'Unknown Artist');
        expect(p.basename(nested.audioPath), '${nested.id}.flac');

        // The controller saves a row per imported track; once saved, rescans skip.
        for (final t in result.importedTracks) {
          await LocalDatabase.instance.ensureImportedSong(
            id: t.id,
            title: t.title,
            artist: t.artist,
            audioUrl: t.audioPath,
          );
        }

        // Rescan skips already imported files.
        final again = await service.scan(inboxDir: inbox, offlineDir: offline);
        expect(again.importedTracks, isEmpty);

        // Renaming the source file does not import a duplicate.
        final renamed = File(p.join(inbox.path, 'renamed.mp3'));
        await songFile.rename(renamed.path);
        final afterRename = await service.scan(
          inboxDir: inbox,
          offlineDir: offline,
        );
        expect(afterRename.importedTracks, isEmpty);

        // Deleting the app copy lets a rescan restore it.
        await File(main.audioPath).delete();
        final restored = await service.scan(
          inboxDir: inbox,
          offlineDir: offline,
        );
        expect(restored.importedTracks.map((t) => t.id), contains(main.id));
        expect(File(main.audioPath).existsSync(), isTrue);

        // A deleted row is never resurrected.
        await LocalDatabase.instance.markImportedSongDeleted(main.id);
        await File(main.audioPath).delete();
        final afterDelete = await service.scan(
          inboxDir: inbox,
          offlineDir: offline,
        );
        expect(
          afterDelete.importedTracks.map((t) => t.id),
          isNot(contains(main.id)),
        );
      },
    );
  });

  group('MusicPlayerController.scanLocalMusicFolder', () {
    test(
      'local music folder toggle defaults on and respects saved setting',
      () async {
        final controller = MusicPlayerController();
        addTearDown(controller.dispose);

        expect(await controller.isLocalMusicFolderEnabled(), isTrue);

        await LocalDatabase.instance.saveSetting(
          MusicPlayerController.localMusicFolderSettingKey,
          'false',
        );
        expect(await controller.isLocalMusicFolderEnabled(), isFalse);

        await LocalDatabase.instance.saveSetting(
          MusicPlayerController.localMusicFolderSettingKey,
          'true',
        );
        expect(await controller.isLocalMusicFolderEnabled(), isTrue);
      },
    );

    test(
      'Local Files playlist shows in library only while local music is enabled',
      () async {
        final controller = MusicPlayerController();
        addTearDown(controller.dispose);
        bool hasLocalFiles() => controller.libraryPlaylists.any(
          (p) => p.id == MusicPlayerController.localFilesPlaylistId,
        );

        // Enabling shows the Local Files playlist even before files exist.
        await controller.scanLocalMusicFolder(
          scanResult: const LocalFilesScanResult(
            folderPath: '',
            importedTracks: [],
            foundFiles: 0,
          ),
        );
        expect(hasLocalFiles(), isTrue);

        await controller.setLocalMusicFolderEnabled(false);
        expect(hasLocalFiles(), isFalse);
        expect(controller.localMusicFolderEnabled, isFalse);

        await controller.setLocalMusicFolderEnabled(true);
        expect(hasLocalFiles(), isTrue);
        expect(controller.localMusicFolderEnabled, isTrue);
        expect(
          await LocalDatabase.instance.getSetting(
            MusicPlayerController.localMusicFolderSettingKey,
          ),
          'true',
        );
      },
    );

    test(
      'adds imported tracks to the Local Files playlist and database',
      () async {
        final offline = Directory(p.join(tempRoot.path, 'offline_downloads'));
        await offline.create(recursive: true);
        final audioPath = p.join(offline.path, 'local-abc.mp3');
        final artPath = p.join(offline.path, 'local-abc.jpg');
        await File(audioPath).writeAsBytes(List<int>.filled(2048, 7));
        await File(artPath).writeAsBytes(List<int>.filled(256, 3));

        final result = LocalFilesScanResult(
          folderPath: p.join(tempRoot.path, 'Music'),
          foundFiles: 1,
          importedTracks: [
            LocalImportedTrack(
              id: 'local-abc',
              title: 'Imported Song',
              artist: 'Imported Artist',
              album: 'Imported Album',
              genre: 'Rock',
              duration: const Duration(minutes: 3, seconds: 12),
              audioPath: audioPath,
              imagePath: artPath,
            ),
          ],
        );

        final controller = MusicPlayerController();
        addTearDown(controller.dispose);

        final outcome = await controller.scanLocalMusicFolder(
          scanResult: result,
        );

        expect(outcome.importedCount, 1);
        expect(outcome.folderPath, result.folderPath);

        final playlist = controller.libraryPlaylists
            .where((pl) => pl.id == MusicPlayerController.localFilesPlaylistId)
            .firstOrNull;
        expect(playlist, isNotNull);
        expect(playlist!.title, 'Local Files');
        expect(playlist.songIds, ['local-abc']);

        final song = controller.songById('local-abc');
        expect(song, isNotNull);
        expect(song!.title, 'Imported Song');
        expect(song.artist, 'Imported Artist');
        expect(song.album, 'Imported Album');
        expect(song.audioUrl, audioPath);
        expect(song.imageUrl, artPath);
        expect(song.isPreview, isFalse);
        expect(song.isYouTubeAudio, isFalse);
        expect(controller.isSongDownloaded('local-abc'), isTrue);

        final saved = await LocalDatabase.instance.getImportedPlaylistsForUser(
          'default_user',
        );
        final savedPlaylist = saved
            .where(
              (row) => row['id'] == MusicPlayerController.localFilesPlaylistId,
            )
            .firstOrNull;
        expect(savedPlaylist, isNotNull);
        final savedSongs = savedPlaylist!['songs'] as List<dynamic>;
        expect(savedSongs, hasLength(1));
        final row = savedSongs.first as Map<String, dynamic>;
        expect(row['id'], 'local-abc');
        expect(row['audio_url'], audioPath);
        expect(row['image_url'], artPath);
        expect(row['is_preview'], isFalse);
        expect(row['is_youtube_audio'], isFalse);
        expect(row['duration_ms'], 192000);
      },
    );
  });
}
