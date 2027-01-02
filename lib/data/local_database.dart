import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crypto/crypto.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi_web/sqflite_ffi_web.dart';

import '../models/cloud_sync_outcome.dart';
import '../models/listening_history.dart';
import '../services/cloud_radio_collection_service.dart';
import '../services/web_offline_audio.dart';
import 'web_database_sync.dart';
import '../auth/auth_service.dart';

/// Expected row state required for a background Spotify repair write to commit.
typedef ImportedPlaylistRepairGuard = ({
  String userId,
  String spotifyUrl,
  int updatedAt,
});

/// Bytes of audio the app keeps on this device, split by ownership.
///
/// [downloadBytes] holds the permanent offline downloads the user asked for;
/// [cacheBytes] holds the temporary playback copies that "Clear Audio Cache"
/// removes. Settings headlines [cacheBytes] — the cache built up by playing
/// music — and lists [downloadBytes] separately so saved songs never inflate
/// the playback-cache number.
@immutable
class LocalAudioStorageUsage {
  const LocalAudioStorageUsage({
    required this.downloadBytes,
    required this.cacheBytes,
  });

  /// Permanent offline downloads: never removed by "Clear Audio Cache".
  final int downloadBytes;

  /// Temporary playback cache: safe to remove at any time.
  final int cacheBytes;

  int get totalBytes => downloadBytes + cacheBytes;

  @override
  bool operator ==(Object other) =>
      other is LocalAudioStorageUsage &&
      other.downloadBytes == downloadBytes &&
      other.cacheBytes == cacheBytes;

  @override
  int get hashCode => Object.hash(downloadBytes, cacheBytes);

  @override
  String toString() =>
      'LocalAudioStorageUsage(download: $downloadBytes, cache: $cacheBytes)';
}

/// Stores the music library, playlists, and user accounts on the device.
///
/// Audio files remain on disk; this database stores their metadata and paths.
class LocalDatabase {
  LocalDatabase._();

  static final LocalDatabase instance = LocalDatabase._();
  static const _databaseName = 'pulse_music.db';
  static const _databaseVersion = 11;

  static WebOfflineAudioStore? _webAudioStore;
  static WebOfflineAudioStore? _webStreamingAudioStore;

  /// Browser-only persistent audio store for cached/downloaded tracks.
  static WebOfflineAudioStore get webAudioStore =>
      _webAudioStore ??= createWebOfflineAudioStore();

  /// Browser-only temporary playback cache. It is intentionally separate from
  /// [webAudioStore], which holds user-requested offline downloads.
  static WebOfflineAudioStore get webStreamingAudioStore =>
      _webStreamingAudioStore ??= createWebOfflineAudioStore(
        cacheName: 'pulse_streaming_audio_v1',
      );

  static set webAudioStore(WebOfflineAudioStore? store) =>
      _webAudioStore = store;

  @visibleForTesting
  static set webStreamingAudioStoreForTesting(WebOfflineAudioStore? store) =>
      _webStreamingAudioStore = store;

  /// Sentinel user IDs that represent anonymous / guest ownership.
  /// Real user IDs must never collide with these values.
  static const guestUserIds = {'default_user', '1'};

  /// Playlist id prefixes used by the Explore radio stations.
  ///
  /// Explore radios only ever hold a single canonical row per station. A
  /// Spotify import with the same title (for example "Hev Abi Radio") is a
  /// separate *library* playlist, so the two must never be collapsed into
  /// one another: doing that on load hides the import inside Explore and the
  /// Library card vanishes after a restart.
  static bool isExploreRadioPlaylistId(String id) =>
      id.startsWith('radio-') ||
      id.startsWith('dailymix-') ||
      id.startsWith('artist-');

  /// Offline snapshot ids created from live stations or Discovery sections.
  static bool isDownloadSnapshotPlaylistId(String id) =>
      id.startsWith('download-');

  /// Shared playlist ids whose SQLite rows are scoped per signed-in account.
  static bool isUserScopedPlaylistId(String id) =>
      isExploreRadioPlaylistId(id) || isDownloadSnapshotPlaylistId(id);

  /// Stable logical id for an offline snapshot of a playlist titled [title].
  static String downloadSnapshotId(String title) {
    final slug = title
        .toLowerCase()
        .trim()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return 'download-${slug.isEmpty ? DateTime.now().microsecondsSinceEpoch : slug}';
  }

  /// Separator between a shared radio playlist id and the owning account id in
  /// SQLite. Radio station ids are identical for every account, so stored rows
  /// use a user-scoped key to keep accounts from colliding on the playlist id.
  static const String _radioScopeMarker = '__u_';

  /// Stored SQLite id for [playlistId] owned by [userId]. Radio/Explore and
  /// `download-*` snapshot playlists of signed-in accounts get a deterministic
  /// per-account suffix; guest playlists and ordinary library playlists keep
  /// their id.
  static String storedPlaylistId(String playlistId, String? userId) {
    final logicalId = logicalPlaylistId(playlistId);
    if (userId == null ||
        userId.isEmpty ||
        guestUserIds.contains(userId) ||
        !isUserScopedPlaylistId(logicalId)) {
      return logicalId;
    }
    return '$logicalId$_radioScopeMarker$userId';
  }

  /// Removes the per-account suffix added by [storedPlaylistId].
  static String logicalPlaylistId(String playlistId) {
    final index = playlistId.indexOf(_radioScopeMarker);
    if (index <= 0) return playlistId;
    final base = playlistId.substring(0, index);
    if (!isUserScopedPlaylistId(base)) return playlistId;
    return base;
  }

  Database? _database;
  String? _databaseFilePath;
  String? get databaseFilePath => _databaseFilePath;

  @visibleForTesting
  static void setDatabaseForTesting(Database? db) {
    instance._database = db;
  }

  /// Test hook for [clearActiveSession]. Lets auth tests simulate a database
  /// that cannot be repaired without touching real files.
  @visibleForTesting
  static Future<void> Function()? debugClearActiveSessionOverride;

  /// Test hooks for [getAllSettings] and [saveSetting].
  @visibleForTesting
  static Future<Map<String, String>> Function()? debugGetAllSettingsOverride;
  @visibleForTesting
  static Future<void> Function(String key, String value)?
  debugSaveSettingOverride;

  /// True when SQLite rejected a write because the connection or file is
  /// read-only (SQLITE_READONLY, error code 8).
  static bool _isReadOnlyDatabaseError(Object error) {
    final text = error.toString().toLowerCase();
    return text.contains('readonly') || text.contains('read-only');
  }

  /// Closes and reopens the database, then verifies that a write succeeds.
  ///
  /// On Windows a SQLite handle can stay read-only for the lifetime of the
  /// process when the file was temporarily read-only at open time (antivirus
  /// scan, sync client, restored backup). Reopening re-negotiates access.
  Future<bool> _reopenDatabaseForWrite() async {
    try {
      await _database?.close();
    } catch (_) {}
    _database = null;
    try {
      final db = await database;
      await db.execute('''
        CREATE TABLE IF NOT EXISTS app_settings (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      ''');
      const probeKey = '__write_probe__';
      await db.insert('app_settings', {
        'key': probeKey,
        'value': '1',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await db.delete('app_settings', where: 'key = ?', whereArgs: [probeKey]);
      return true;
    } catch (error) {
      debugPrint('[LocalDatabase] Reopen for writing failed: $error');
      return false;
    }
  }

  /// Runs [action], retrying once after reopening the connection when SQLite
  /// reports a read-only database.
  Future<void> _withReadOnlyRepair(
    Future<void> Function() action, {
    required String operation,
  }) async {
    try {
      await action();
    } catch (error) {
      if (!_isReadOnlyDatabaseError(error)) rethrow;
      debugPrint(
        '[LocalDatabase] $operation hit a read-only database; '
        'reopening and retrying once.',
      );
      final reopened = await _reopenDatabaseForWrite();
      if (!reopened) rethrow;
      await action();
    }
  }

  Future<void> _syncToWorkspace() async {
    if (kIsWeb) {
      final db = _database;
      if (db != null) {
        await syncWebDatabase(db);
      }
    }
    // Desktop SQLite lives in the app support directory only. Do not copy it
    // into the working directory or a developer-specific folder.
  }

  Future<void> syncToWorkspace() => _syncToWorkspace();

  FirebaseAuth? get _auth {
    try {
      if (Firebase.apps.isEmpty) return null;
      return FirebaseAuth.instance;
    } catch (_) {
      return null;
    }
  }

  FirebaseFirestore? get _firestore {
    try {
      if (Firebase.apps.isEmpty) return null;
      return FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  /// Opens the database and makes sure the schema exists.
  ///
  /// When [deferMaintenance] is true the slow cleanup and migration steps are
  /// skipped here; the caller must run [runMaintenance] after the first frame.
  /// The default keeps the full startup behavior for tests and other callers.
  Future<void> initialize({bool deferMaintenance = false}) async {
    final db = await database;
    await db.execute('''
      CREATE TABLE IF NOT EXISTS app_settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    await _createImportedPlaylistTables(db);
    await _ensureColumnsExist(db, 'users', const {
      'backup_email': 'TEXT',
      'phone_number': 'TEXT',
      'firebase_uid': 'TEXT',
    });
    // Remove legacy seeded admin and generic placeholder accounts before auth
    // restores so they are never published as the current user.
    await removeDefaultAdminIfSeeded();
    await removeGenericPlaceholderUsers();
    if (deferMaintenance) return;
    await runMaintenance();
  }

  /// Adds any missing columns from [columns] (`name -> SQL definition`) to
  /// [table], checking `PRAGMA table_info` once per table so cold starts do not
  /// trigger failing `ALTER TABLE ... duplicate column name` errors.
  Future<void> _ensureColumnsExist(
    Database db,
    String table,
    Map<String, String> columns,
  ) async {
    try {
      final info = await db.rawQuery('PRAGMA table_info($table)');
      final existing = {
        for (final row in info)
          if (row['name'] is String) (row['name'] as String).toLowerCase(),
      };
      for (final entry in columns.entries) {
        if (!existing.contains(entry.key.toLowerCase())) {
          await db.execute(
            'ALTER TABLE $table ADD COLUMN ${entry.key} ${entry.value}',
          );
        }
      }
    } catch (_) {}
  }

  /// Slow cleanup and migration steps. Safe to run after the first frame.
  Future<void> runMaintenance() async {
    final db = await database;
    await seedEmployeeIfNeeded();
    await _cleanImportedPlaylistsAndPreviews(db);
    await _purgeRemovedNewReleaseData(db);
    await _migrateRadioPlaylistIds(db);
    _syncToWorkspace();
  }

  static const Set<String> _removedNewReleasePlaylistIds = {
    'new-releases',
    'radio-new-releases',
  };
  static const Set<String> _removedNewReleaseCuratedSongIds = {
    'recent-1',
    'recent-2',
    'recent-3',
    'recent-4',
    'recent-5',
  };

  static bool _isRemovedNewReleaseSongId(String id) =>
      id.startsWith('radio-newrelease-') ||
      _removedNewReleaseCuratedSongIds.contains(id);

  /// Drops rows and caches left by the removed New Releases Radio station.
  /// Generic `download-*` snapshot playlists with the same title stay intact.
  Future<void> _purgeRemovedNewReleaseData(Database db) async {
    final removedSongIds = <String>{};
    try {
      final playlistRows = await db.query(
        'imported_playlists',
        columns: ['id'],
      );
      final legacyPlaylistIds = playlistRows
          .map((r) => r['id'] as String? ?? '')
          .where(
            (id) =>
                id.isNotEmpty &&
                _removedNewReleasePlaylistIds.contains(logicalPlaylistId(id)),
          )
          .toList();
      final songRows = await db.query('imported_songs', columns: ['id']);
      final legacySongIds = songRows
          .map((r) => r['id'] as String? ?? '')
          .where((id) => id.isNotEmpty && _isRemovedNewReleaseSongId(id))
          .toList();
      await db.transaction((txn) async {
        for (final id in legacyPlaylistIds) {
          await txn.delete(
            'imported_playlist_songs',
            where: 'playlist_id = ?',
            whereArgs: [id],
          );
          await txn.delete(
            'imported_playlists',
            where: 'id = ?',
            whereArgs: [id],
          );
        }
        for (final id in legacySongIds) {
          final links = await txn.query(
            'imported_playlist_songs',
            columns: ['song_id'],
            where: 'song_id = ?',
            whereArgs: [id],
            limit: 1,
          );
          if (links.isNotEmpty) continue;
          await txn.delete('imported_songs', where: 'id = ?', whereArgs: [id]);
          removedSongIds.add(id);
        }
      });
      for (final id in removedSongIds) {
        await _deleteCachedAudioFile(id);
      }

      await db.delete(
        'app_settings',
        where: "key LIKE 'cached_new_release_radio_%'",
      );

      final recentRows = await db.query(
        'app_settings',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['cached_recent_stations'],
        limit: 1,
      );
      if (recentRows.isNotEmpty) {
        try {
          final decoded = jsonDecode(
            recentRows.first['value'] as String? ?? '',
          );
          if (decoded is List) {
            final filtered = decoded
                .where(
                  (e) => !(e is Map && e['id']?.toString() == 'new-releases'),
                )
                .toList();
            if (filtered.length != decoded.length) {
              await db.update(
                'app_settings',
                {'value': jsonEncode(filtered)},
                where: 'key = ?',
                whereArgs: ['cached_recent_stations'],
              );
            }
          }
        } catch (_) {}
      }

      final stateRows = await db.query(
        'app_settings',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['last_playback_state_v1'],
        limit: 1,
      );
      if (stateRows.isNotEmpty) {
        try {
          final decoded = jsonDecode(stateRows.first['value'] as String? ?? '');
          if (decoded is Map<String, dynamic> && decoded['queue'] is List) {
            final queue = decoded['queue'] as List;
            final currentIndex =
                (decoded['currentIndex'] as num?)?.toInt() ?? 0;
            var skippedBeforeIndex = 0;
            final kept = <dynamic>[];
            for (var i = 0; i < queue.length; i++) {
              final item = queue[i];
              final id = item is Map ? item['id']?.toString() ?? '' : '';
              if (_isRemovedNewReleaseSongId(id)) {
                if (i < currentIndex) skippedBeforeIndex++;
                continue;
              }
              kept.add(item);
            }
            if (kept.length != queue.length) {
              if (kept.isEmpty) {
                await db.delete(
                  'app_settings',
                  where: 'key = ?',
                  whereArgs: ['last_playback_state_v1'],
                );
              } else {
                decoded['queue'] = kept;
                decoded['currentIndex'] = (currentIndex - skippedBeforeIndex)
                    .clamp(0, kept.length - 1);
                await db.update(
                  'app_settings',
                  {'value': jsonEncode(decoded)},
                  where: 'key = ?',
                  whereArgs: ['last_playback_state_v1'],
                );
              }
            }
          }
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('[LocalDatabase] removed New Releases purge error: $e');
    }
  }

  @visibleForTesting
  Future<void> purgeRemovedNewReleaseDataForTesting() async {
    await _purgeRemovedNewReleaseData(await database);
  }

  /// Moves legacy radio/Explore and `download-*` snapshot rows to owner-scoped
  /// stored ids. Safe to run on every startup.
  Future<void> _migrateRadioPlaylistIds(Database db) async {
    try {
      final rows = await db.query(
        'imported_playlists',
        columns: ['id', 'user_id'],
      );
      for (final row in rows) {
        final storedId = row['id'] as String? ?? '';
        final owner = row['user_id'] as String? ?? '';
        if (storedId.isEmpty || owner.isEmpty) continue;
        final logicalId = logicalPlaylistId(storedId);
        if (guestUserIds.contains(owner)) continue;
        if (!isUserScopedPlaylistId(logicalId)) continue;
        final scopedId = storedPlaylistId(logicalId, owner);
        if (scopedId == storedId) continue;
        await db.transaction((txn) async {
          final source = await txn.query(
            'imported_playlists',
            where: 'id = ?',
            whereArgs: [storedId],
            limit: 1,
          );
          if (source.isEmpty) return;
          final existing = await txn.query(
            'imported_playlists',
            columns: ['id'],
            where: 'id = ?',
            whereArgs: [scopedId],
            limit: 1,
          );
          if (existing.isEmpty) {
            final copy = Map<String, dynamic>.from(source.first);
            copy['id'] = scopedId;
            await txn.insert('imported_playlists', copy);
          }
          final links = await txn.query(
            'imported_playlist_songs',
            where: 'playlist_id = ?',
            whereArgs: [storedId],
            orderBy: 'position ASC',
          );
          for (final link in links) {
            await txn.insert('imported_playlist_songs', {
              'playlist_id': scopedId,
              'song_id': link['song_id'],
              'position': link['position'],
            }, conflictAlgorithm: ConflictAlgorithm.replace);
          }
          await txn.delete(
            'imported_playlist_songs',
            where: 'playlist_id = ?',
            whereArgs: [storedId],
          );
          await txn.delete(
            'imported_playlists',
            where: 'id = ?',
            whereArgs: [storedId],
          );
        });
      }
    } catch (e) {
      debugPrint('[LocalDatabase] radio playlist id migration error: $e');
    }
  }

  @visibleForTesting
  Future<void> migrateRadioPlaylistIdsForTesting() async {
    await _migrateRadioPlaylistIds(await database);
  }

  @visibleForTesting
  Future<void> cleanImportedPlaylistsAndPreviewsForTesting() async {
    await _cleanImportedPlaylistsAndPreviews(await database);
  }

  Future<void> _cleanImportedPlaylistsAndPreviews(Database db) async {
    if (kIsWeb) return;
    try {
      // 1. Delete preview audio files (< 1.6MB) from all offline_audio directories
      const previewSongIds = [
        'spotify-2Zi27tBhXnDQTz3porgaiw',
        'spotify-76isMmZJIukbhkoCGtej1F',
        'spotify-7EGhmltmWJHCHobd3g8Hnw',
        'spotify-5V7mTIcXVU9k2JNu0mE6vy',
        'spotify-2bWy4LdYwgsFHxbqb5GzD1',
        'spotify-itunes-1011384691',
        'spotify-4356Typ82hUiFAynbLYbPn',
        'spotify-61dCUoMCg28qEBzrW6htYM',
      ];
      try {
        final dirs = <Directory>[];
        try {
          final supp = await getApplicationSupportDirectory();
          dirs.add(Directory(path.join(supp.path, 'offline_audio')));
        } catch (_) {}
        try {
          final docs = await getApplicationDocumentsDirectory();
          dirs.add(Directory(path.join(docs.path, 'offline_audio')));
        } catch (_) {}
        try {
          final temp = await getTemporaryDirectory();
          dirs.add(Directory(path.join(temp.path, 'offline_audio')));
        } catch (_) {}

        for (final offlineDir in dirs) {
          if (await offlineDir.exists()) {
            final files = (await offlineDir.list().toList()).whereType<File>();
            for (final f in files) {
              final name = path.basenameWithoutExtension(f.path);
              final length = await f.length();
              if (previewSongIds.contains(name) || length <= 1024) {
                try {
                  await f.delete();
                } catch (_) {}
              }
            }
          }
        }
      } catch (_) {}

      // 2. Clear preview flags, preview URLs, and any offline paths pointing to deleted/preview clips.
      // Live googlevideo streams are kept: expiry checks in the player refresh
      // them only when stale, and wiping them per launch broke offline download
      // taps until a fresh lookup succeeded.
      await db.rawUpdate('''
        UPDATE imported_songs
        SET audio_url = '', is_preview = 0, is_youtube_audio = 1
        WHERE is_preview = 1
           OR audio_url LIKE '%apple.com%'
           OR audio_url LIKE '%itunes%'
           OR audio_url LIKE '%deezer%'
           OR audio_url LIKE '%dzcdn.net%'
      ''');

      for (final sid in previewSongIds) {
        await db.rawUpdate(
          "UPDATE imported_songs SET audio_url = '', is_preview = 0, is_youtube_audio = 1 WHERE id = ?",
          [sid],
        );
      }

      final offlineRows = await db.rawQuery(
        "SELECT id, audio_url, is_preview FROM imported_songs "
        "WHERE audio_url LIKE '%offline_audio%' "
        "OR audio_url LIKE '%pulse_music_offline%'",
      );
      for (final row in offlineRows) {
        final sid = row['id'] as String;
        final aurl = row['audio_url'] as String;
        final isPreview = (row['is_preview'] as int? ?? 0) == 1;
        final f = File(aurl);
        final exists = await f.exists();
        final length = exists ? await f.length() : 0;
        // Only purge preview clips. A full download may legitimately be
        // smaller than the old 1.6MB preview cutoff (short or low-bitrate
        // tracks), and deleting it here made those downloads vanish offline.
        final shouldPurge =
            !exists || length <= 1024 || (isPreview && length < 1600000);
        if (shouldPurge) {
          try {
            if (exists) await f.delete();
          } catch (_) {}
          await db.rawUpdate(
            "UPDATE imported_songs SET audio_url = '', is_preview = 0, is_youtube_audio = 1 WHERE id = ?",
            [sid],
          );
        }
      }

      // 3–5. One-time link repairs for 2000's, Maroon 5 Radio, and Bruno Mars Mix.
      // Guarded by an app_settings flag so deferred maintenance never reverts
      // a track removal made by the user later in the same session or across restarts.
      const linkRepairFlagKey = 'migration_playlist_link_repairs_v1';
      final flagRows = await db.query(
        'app_settings',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [linkRepairFlagKey],
        limit: 1,
      );
      final linkRepairsDone =
          flagRows.isNotEmpty && flagRows.first['value'] == '1';
      if (!linkRepairsDone) {
        // 3. Fix 2000's playlist (remove Ed Sheeran 'perfect' hijack, insert Simple Plan 'Perfect')
        const simplePlanId = 'spotify-4j3X4KX8rURekAVIFUhI23';
        await db.rawInsert(
          '''
        INSERT OR REPLACE INTO imported_songs (id, title, artist, album, duration_ms, image_url, audio_url, lyrics, genre, is_preview, is_youtube_audio, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, '', '[]', 'Rock', 0, 1, ?)
      ''',
          [
            simplePlanId,
            'Perfect',
            'Simple Plan',
            'No Pads, No Helmets...Just Balls',
            277560,
            'https://i.scdn.co/image/ab67616d0000b2732a3fcce8877bc9eb8903cb64',
            DateTime.now().millisecondsSinceEpoch,
          ],
        );

        const hinderId = 'spotify-40LQiUUUKXVGyNs09lHVjW';
        final year2000Playlists = await db.rawQuery(
          "SELECT id FROM imported_playlists WHERE title LIKE '%2000%'",
        );
        for (final row in year2000Playlists) {
          final pid = row['id'] as String;
          await db.delete(
            'imported_playlist_songs',
            where: 'playlist_id = ? AND song_id = ?',
            whereArgs: [pid, 'perfect'],
          );
          await db.update(
            'imported_playlist_songs',
            {'position': 0},
            where: 'playlist_id = ? AND song_id = ?',
            whereArgs: [pid, hinderId],
          );
          await db.rawInsert(
            'INSERT OR REPLACE INTO imported_playlist_songs (playlist_id, song_id, position) VALUES (?, ?, 1)',
            [pid, simplePlanId],
          );
        }

        // 4. Fix Maroon 5 Radio (remove 'just-the-way-you-are' at pos 0, set 'Maps' at pos 0)
        const mapsId = 'spotify-4gbVRS8gloEluzf0GzDOFc';
        await db.rawInsert(
          '''
        INSERT OR REPLACE INTO imported_songs (id, title, artist, album, duration_ms, image_url, audio_url, lyrics, genre, is_preview, is_youtube_audio, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, '', '[]', 'Pop', 0, 1, ?)
      ''',
          [
            mapsId,
            'Maps',
            'Maroon 5',
            'V',
            189960,
            'https://i.scdn.co/image/ab67616d0000b27393437d7a74ee21e05d045d47',
            DateTime.now().millisecondsSinceEpoch,
          ],
        );

        final maroonPlaylists = await db.rawQuery(
          "SELECT id FROM imported_playlists WHERE title LIKE '%Maroon%'",
        );
        for (final row in maroonPlaylists) {
          final pid = row['id'] as String;
          await db.delete(
            'imported_playlist_songs',
            where: 'playlist_id = ? AND song_id = ? AND position = 0',
            whereArgs: [pid, 'just-the-way-you-are'],
          );
          await db.rawInsert(
            'INSERT OR REPLACE INTO imported_playlist_songs (playlist_id, song_id, position) VALUES (?, ?, 0)',
            [pid, mapsId],
          );
        }

        // 5. Fix Bruno Mars Mix (remove 'just-the-way-you-are' at pos 0, set 'Locked out of Heaven' at pos 0)
        const lockedId = 'spotify-5g7sDjBhZ4I3gcFIpkrLuI';
        await db.rawInsert(
          '''
        INSERT OR REPLACE INTO imported_songs (id, title, artist, album, duration_ms, image_url, audio_url, lyrics, genre, is_preview, is_youtube_audio, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, '', '[]', 'Pop', 0, 1, ?)
      ''',
          [
            lockedId,
            'Locked out of Heaven',
            'Bruno Mars',
            'Unorthodox Jukebox',
            233480,
            'https://i.scdn.co/image/ab67616d0000b2739e495fb707973f3390850eea',
            DateTime.now().millisecondsSinceEpoch,
          ],
        );

        final brunoPlaylists = await db.rawQuery(
          "SELECT id FROM imported_playlists WHERE title LIKE '%Bruno Mars%'",
        );
        for (final row in brunoPlaylists) {
          final pid = row['id'] as String;
          await db.delete(
            'imported_playlist_songs',
            where: 'playlist_id = ? AND song_id = ? AND position = 0',
            whereArgs: [pid, 'just-the-way-you-are'],
          );
          await db.rawInsert(
            'INSERT OR REPLACE INTO imported_playlist_songs (playlist_id, song_id, position) VALUES (?, ?, 0)',
            [pid, lockedId],
          );
        }

        await db.insert('app_settings', {
          'key': linkRepairFlagKey,
          'value': '1',
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }

      // 6. Ensure john1@example.com (user 6), novi@example.com (user 5), and john@example.com (user 3) have all imported playlists
      final allUserPlaylists = await db.rawQuery(
        "SELECT * FROM imported_playlists WHERE user_id IN ('3', '5', '6') AND (is_deleted IS NULL OR is_deleted = 0)",
      );
      for (final uid in const ['3', '5', '6']) {
        final existingRows = await db.query(
          'imported_playlists',
          where: 'user_id = ? AND (is_deleted IS NULL OR is_deleted = 0)',
          whereArgs: [uid],
        );
        final existingTitles = existingRows
            .map((r) => (r['title'] as String).toLowerCase().trim())
            .toSet();

        for (final donor in allUserPlaylists) {
          final donorIsDeleted = (donor['is_deleted'] as int? ?? 0) == 1;
          if (donorIsDeleted) continue;

          final rawTitle = donor['title'] as String;
          final titleKey = rawTitle.toLowerCase().trim();
          if (existingTitles.contains(titleKey)) continue;

          final donorId = donor['id'] as String;
          final cleanId = donorId.replaceAll(RegExp(r'-[356]$'), '');

          if (await isPlaylistDeleted(donorId, title: rawTitle, userId: uid)) {
            continue;
          }
          if (await isPlaylistDeleted(cleanId, title: rawTitle, userId: uid)) {
            continue;
          }

          existingTitles.add(titleKey);
          final newId = '$cleanId-$uid';

          final map = Map<String, dynamic>.from(donor);
          map['id'] = newId;
          map['user_id'] = uid;
          map['is_deleted'] = 0;
          await db.insert(
            'imported_playlists',
            map,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );

          final songs = await db.query(
            'imported_playlist_songs',
            where: 'playlist_id = ?',
            whereArgs: [donorId],
          );
          for (final s in songs) {
            final songId = s['song_id'] as String;
            if (await isSongDeleted(songId)) continue;
            await db.insert('imported_playlist_songs', {
              'playlist_id': newId,
              'song_id': songId,
              'position': s['position'],
            }, conflictAlgorithm: ConflictAlgorithm.replace);
          }
        }
      }
    } catch (e) {
      debugPrint(
        '[LocalDatabase] _cleanImportedPlaylistsAndPreviews error: $e',
      );
    }
  }

  /// Removes any fake auto-generated placeholder rows like 'google.user...' or 'facebook.user...'
  /// so that only purely real accounts exist in SQLite.
  Future<void> removeGenericPlaceholderUsers() async {
    try {
      final db = await database;
      final placeholders = await db.query(
        'users',
        columns: ['id'],
        where:
            "LOWER(email) LIKE 'google.user%' OR LOWER(email) LIKE 'facebook.user%' OR LOWER(display_name) LIKE 'google.user%' OR LOWER(display_name) LIKE 'facebook.user%'",
      );
      for (final row in placeholders) {
        final id = row['id'] as String?;
        if (id != null) {
          await db.delete(
            'user_sessions',
            where: 'user_id = ?',
            whereArgs: [id],
          );
          await db.delete('users', where: 'id = ?', whereArgs: [id]);
        }
      }
    } catch (_) {}
  }

  /// Deletes the legacy seeded default admin from users and sessions so the
  /// users table only shows real created accounts, but preserves the employees table.
  Future<void> removeDefaultAdminIfSeeded() async {
    try {
      final db = await database;
      // Only delete by email — id '1' is now a valid sequential user ID.
      final adminRows = await db.query(
        'users',
        where: 'LOWER(email) = ?',
        whereArgs: ['admin@pulsemusic.app'],
      );
      for (final row in adminRows) {
        final adminId = row['id'] as String;
        await db.delete(
          'user_sessions',
          where: 'user_id = ?',
          whereArgs: [adminId],
        );
        await db.delete('users', where: 'id = ?', whereArgs: [adminId]);
      }
    } catch (_) {}
  }

  Future<Database> get database async {
    final existingDatabase = _database;
    if (existingDatabase != null) return existingDatabase;

    if (kIsWeb) {
      try {
        final factory = databaseFactoryFfiWeb;
        final openedDatabase = await factory.openDatabase(
          _databaseName,
          options: OpenDatabaseOptions(
            version: _databaseVersion,
            onCreate: _createDatabase,
            onUpgrade: _upgradeDatabase,
          ),
        );
        _database = openedDatabase;
        await restoreWebDatabase(openedDatabase);
        return openedDatabase;
      } catch (e) {
        debugPrint(
          '[LocalDatabase] Web persistent DB failed, falling back to in-memory: $e',
        );
        final factory = databaseFactoryFfiWeb;
        final openedDatabase = await factory.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            version: _databaseVersion,
            onCreate: _createDatabase,
            onUpgrade: _upgradeDatabase,
          ),
        );
        _database = openedDatabase;
        await restoreWebDatabase(openedDatabase);
        return openedDatabase;
      }
    }

    try {
      final directory = await getApplicationSupportDirectory();
      await directory.create(recursive: true);

      final dbPath = path.join(directory.path, _databaseName);
      _databaseFilePath = dbPath;
      debugPrint('[LocalDatabase] SQLite file: $dbPath');

      final factory = _databaseFactoryForPlatform();
      final openedDatabase = await factory.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: _databaseVersion,
          onCreate: _createDatabase,
          onUpgrade: _upgradeDatabase,
        ),
      );
      _database = openedDatabase;
      _syncToWorkspace();
      return openedDatabase;
    } catch (e) {
      // In unit test environments without platform channels (e.g. MissingPluginException),
      // fall back gracefully to an in-memory database instance.
      debugPrint(
        '[LocalDatabase] Headless test fallback to in-memory database: $e',
      );
      sqfliteFfiInit();
      final openedDatabase = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: _databaseVersion,
          onCreate: _createDatabase,
          onUpgrade: _upgradeDatabase,
        ),
      );
      _database = openedDatabase;
      return openedDatabase;
    }
  }

  DatabaseFactory _databaseFactoryForPlatform() {
    if (kIsWeb) {
      return databaseFactoryFfiWeb;
    }
    if (!kIsWeb &&
        (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      return databaseFactoryFfi;
    }
    return databaseFactory;
  }

  @visibleForTesting
  Future<void> createAllTables(Database db) =>
      _createDatabase(db, _databaseVersion);

  Future<void> _createDatabase(Database database, int version) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS tracks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        artist TEXT,
        album TEXT,
        duration_ms INTEGER,
        file_path TEXT NOT NULL UNIQUE,
        artwork_path TEXT,
        added_at INTEGER NOT NULL
      )
    ''');
    await database.execute('''
      CREATE TABLE IF NOT EXISTS playlists (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL UNIQUE,
        created_at INTEGER NOT NULL
      )
    ''');
    await database.execute('''
      CREATE TABLE IF NOT EXISTS playlist_tracks (
        playlist_id INTEGER NOT NULL,
        track_id INTEGER NOT NULL,
        position INTEGER NOT NULL,
        PRIMARY KEY (playlist_id, track_id),
        FOREIGN KEY (playlist_id) REFERENCES playlists(id) ON DELETE CASCADE,
        FOREIGN KEY (track_id) REFERENCES tracks(id) ON DELETE CASCADE
      )
    ''');
    await _createAccountTables(database);
    await _createImportedPlaylistTables(database);
    await _createSyncOutboxTable(database);
  }

  Future<void> _upgradeDatabase(
    Database database,
    int oldVersion,
    int newVersion,
  ) async {
    if (oldVersion < 2) {
      await _createAccountTables(database);
    }
    if (oldVersion < 3) {
      await _createEmployeeTable(database);
    }
    if (oldVersion < 4) {
      await _createImportedPlaylistTables(database);
    }
    if (oldVersion < 5) {
      // Password hashes: never store plaintext passwords in SQLite.
      try {
        await database.execute(
          'ALTER TABLE users ADD COLUMN password_hash TEXT',
        );
      } catch (_) {}
    }
    if (oldVersion < 6) {
      await _createRememberedAccountsTable(database);
    }
    if (oldVersion < 7) {
      // Explicit-content rating captured from iTunes / Spotify metadata.
      try {
        await database.execute(
          'ALTER TABLE imported_songs ADD COLUMN is_explicit INTEGER NOT NULL DEFAULT 0',
        );
      } catch (_) {}
    }
    if (oldVersion < 8) {
      await _createListeningHistoryTable(database);
    }
    if (oldVersion < 9) {
      try {
        await database.execute(
          'ALTER TABLE users ADD COLUMN firebase_uid TEXT',
        );
      } catch (_) {}
    }
    if (oldVersion < 10) {
      await _createSyncOutboxTable(database);
    }
    if (oldVersion < 11) {
      await _ensureColumnsExist(database, 'sync_outbox', const {
        'generation': 'INTEGER NOT NULL DEFAULT 0',
      });
    }
  }

  /// Durable queue for cloud writes that failed (offline, timeout, error).
  /// One row per account + kind + document; a newer edit replaces the row and
  /// bumps [generation] so an older in-flight attempt cannot clear it.
  Future<void> _createSyncOutboxTable(Database database) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS sync_outbox (
        uid TEXT NOT NULL,
        kind TEXT NOT NULL,
        doc_id TEXT NOT NULL,
        payload TEXT,
        updated_at INTEGER NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0,
        next_retry_at INTEGER NOT NULL DEFAULT 0,
        generation INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (uid, kind, doc_id)
      )
    ''');
  }

  Future<void> _createImportedPlaylistTables(Database database) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS imported_playlists (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        title TEXT NOT NULL,
        subtitle TEXT,
        spotify_url TEXT,
        image_url TEXT,
        gradient_colors TEXT,
        is_deleted INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await _ensureColumnsExist(database, 'imported_playlists', const {
      'image_url': 'TEXT',
      'is_deleted': 'INTEGER NOT NULL DEFAULT 0',
    });
    await database.execute('''
      CREATE TABLE IF NOT EXISTS imported_songs (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        artist TEXT NOT NULL,
        album TEXT,
        duration_ms INTEGER NOT NULL,
        image_url TEXT,
        audio_url TEXT,
        lyrics TEXT,
        genre TEXT,
        is_preview INTEGER NOT NULL DEFAULT 0,
        is_youtube_audio INTEGER NOT NULL DEFAULT 0,
        youtube_video_id TEXT,
        is_deleted INTEGER NOT NULL DEFAULT 0,
        is_explicit INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
      )
    ''');
    await _ensureColumnsExist(database, 'imported_songs', const {
      'youtube_video_id': 'TEXT',
      'is_deleted': 'INTEGER NOT NULL DEFAULT 0',
      'is_explicit': 'INTEGER NOT NULL DEFAULT 0',
    });
    await database.execute('''
      CREATE TABLE IF NOT EXISTS imported_playlist_songs (
        playlist_id TEXT NOT NULL,
        song_id TEXT NOT NULL,
        position INTEGER NOT NULL,
        PRIMARY KEY (playlist_id, song_id),
        FOREIGN KEY (playlist_id) REFERENCES imported_playlists(id) ON DELETE CASCADE,
        FOREIGN KEY (song_id) REFERENCES imported_songs(id) ON DELETE CASCADE
      )
    ''');
    try {
      await database.execute(
        'CREATE INDEX IF NOT EXISTS idx_imported_playlists_user ON imported_playlists(user_id, is_deleted)',
      );
    } catch (_) {}
    try {
      await database.execute(
        'CREATE INDEX IF NOT EXISTS idx_imported_playlist_songs_playlist ON imported_playlist_songs(playlist_id, position)',
      );
    } catch (_) {}
    try {
      await database.execute(
        'CREATE INDEX IF NOT EXISTS idx_imported_songs_id_deleted ON imported_songs(id, is_deleted)',
      );
    } catch (_) {}
  }

  Future<void> _createAccountTables(Database database) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS users (
        id TEXT PRIMARY KEY,
        email TEXT NOT NULL UNIQUE,
        display_name TEXT NOT NULL,
        photo_url TEXT,
        role TEXT NOT NULL DEFAULT 'user',
        auth_provider TEXT NOT NULL,
        password_hash TEXT,
        backup_email TEXT,
        phone_number TEXT,
        firebase_uid TEXT,
        created_at INTEGER NOT NULL,
        last_login_at INTEGER NOT NULL
      )
    ''');
    await database.execute('''
      CREATE TABLE IF NOT EXISTS user_sessions (
        user_id TEXT PRIMARY KEY,
        saved_at INTEGER NOT NULL,
        FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
      )
    ''');
    await database.execute('''
      CREATE TABLE IF NOT EXISTS user_activity (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        user_id TEXT NOT NULL,
        screen TEXT NOT NULL,
        track_title TEXT,
        updated_at INTEGER NOT NULL,
        FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
      )
    ''');
    await _createEmployeeTable(database);
    await _createRememberedAccountsTable(database);
    await _createListeningHistoryTable(database);
  }

  /// Every real play (audio actually started) for Listening Stats and Recents.
  Future<void> _createListeningHistoryTable(Database database) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS listening_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        user_id TEXT NOT NULL,
        song_id TEXT NOT NULL,
        title TEXT NOT NULL,
        artist TEXT NOT NULL,
        album TEXT,
        image_url TEXT,
        started_at INTEGER NOT NULL,
        listened_seconds INTEGER NOT NULL DEFAULT 0,
        completed INTEGER NOT NULL DEFAULT 0
      )
    ''');
    try {
      await database.execute(
        'CREATE INDEX IF NOT EXISTS idx_listening_history_user_started '
        'ON listening_history(user_id, started_at DESC)',
      );
    } catch (_) {}
    try {
      await database.execute(
        'CREATE INDEX IF NOT EXISTS idx_listening_history_user_song '
        'ON listening_history(user_id, song_id)',
      );
    } catch (_) {}
  }

  /// Emails the user asked to remember on the sign-in screen.
  /// Only email + display name are stored — never passwords.
  Future<void> _createRememberedAccountsTable(Database database) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS remembered_accounts (
        email TEXT PRIMARY KEY,
        display_name TEXT NOT NULL,
        saved_at INTEGER NOT NULL
      )
    ''');
  }

  Future<void> _createEmployeeTable(Database database) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS employees (
        id TEXT PRIMARY KEY,
        user_id TEXT UNIQUE,
        employee_code TEXT NOT NULL UNIQUE,
        display_name TEXT NOT NULL,
        email TEXT NOT NULL UNIQUE,
        status TEXT NOT NULL DEFAULT 'active',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE SET NULL
      )
    ''');
  }

  Future<void> seedAdminUserIfNeeded() async {
    await seedDefaultUserIfNeeded();
    await seedEmployeeIfNeeded();
  }

  Future<void> seedEmployeeIfNeeded() async {
    final db = await database;
    final existing = await db.query(
      'employees',
      where: 'id = ? OR employee_code = ?',
      whereArgs: ['1', 'EMP-001'],
    );
    if (existing.isEmpty) {
      final now = DateTime.now().millisecondsSinceEpoch;
      await db.insert('employees', {
        'id': '1',
        'user_id': '1',
        'employee_code': 'EMP-001',
        'display_name': 'System Administrator',
        'email': 'admin@pulsemusic.app',
        'status': 'active',
        'created_at': now,
        'updated_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    _syncToWorkspace();
  }

  Future<void> seedDefaultUserIfNeeded() async {
    final db = await database;
    await removeDefaultAdminIfSeeded();

    final existing = await db.query(
      'users',
      where: 'LOWER(email) = ?',
      whereArgs: ['johnlaurencenovicio@gmail.com'],
    );
    if (existing.isEmpty) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final nextId = await getNextUserId();
      await db.insert('users', {
        'id': nextId,
        'email': 'johnlaurencenovicio@gmail.com',
        'display_name': 'John Laurence',
        'photo_url': null,
        'role': 'user',
        'auth_provider': 'password',
        'created_at': now,
        'last_login_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    _syncToWorkspace();
  }

  /// Replaces only the password hash for [id].
  ///
  /// Unlike [updateUserProfile] this never clears `backup_email`/`phone_number`,
  /// so a password reset cannot silently wipe recovery details.
  Future<void> updatePasswordHash({
    required String id,
    required String newPassword,
  }) async {
    final cleanPassword = newPassword.trim();
    if (cleanPassword.length < 6) {
      throw ArgumentError('Use a password with at least 6 characters.');
    }
    final db = await database;
    final updated = await db.update(
      'users',
      {'password_hash': hashPassword(cleanPassword)},
      where: 'id = ?',
      whereArgs: [id],
    );
    if (updated == 0) {
      throw StateError('Account not found.');
    }
    try {
      await db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (_) {}
    await _syncToWorkspace();
  }

  Future<Map<String, Object?>?> getUserByEmail(String email) async {
    final db = await database;
    final results = await db.query(
      'users',
      where: 'LOWER(email) = ?',
      whereArgs: [email.trim().toLowerCase()],
      limit: 1,
    );
    return results.isNotEmpty ? results.first : null;
  }

  Future<Map<String, Object?>?> getUserById(String id) async {
    final db = await database;
    final results = await db.query(
      'users',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return results.isNotEmpty ? results.first : null;
  }

  /// Returns the next sequential integer user ID as a String (e.g. '2', '3', '4').
  /// Starts at 2 so that '1' is never assigned — '1' is reserved as a guest
  /// sentinel alongside 'default_user' (see [guestUserIds]).
  Future<String> getNextUserId() async {
    final db = await database;
    final result = await db.rawQuery(
      "SELECT MAX(CAST(id AS INTEGER)) AS max_id FROM users WHERE id GLOB '[0-9]*'",
    );
    final maxId = result.first['max_id'];
    if (maxId == null) return '2';
    final next = (maxId as int) + 1;
    return '${next < 2 ? 2 : next}';
  }

  // ---------------------------------------------------------------------------
  // Password hashing (salted SHA-256). Plaintext passwords are NEVER stored.
  // Format: "saltHex$hashHex" where hash = SHA256(salt + password).
  // Every query in this file uses bound parameters (whereArgs / insert maps),
  // never string-interpolated SQL, so user input cannot break out into
  // SQL injection.
  // ---------------------------------------------------------------------------

  /// Creates a salted hash for [password]. Returns e.g. "a1b2...$c3d4...".
  static String hashPassword(String password, {String? saltHex}) {
    final salt = saltHex ?? _randomSaltHex();
    final digest = sha256.convert(utf8.encode('$salt:$password'));
    return '$salt:$digest';
  }

  static String _randomSaltHex() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Verifies [password] against a stored "salt:hash" value.
  static bool verifyPasswordHash(String password, String? stored) {
    if (stored == null || stored.isEmpty) return false;
    final sep = stored.indexOf(':');
    if (sep <= 0) return false;
    final salt = stored.substring(0, sep);
    final expected = hashPassword(password, saltHex: salt);
    return _constantTimeEquals(expected, stored);
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  /// Checks [password] for the user with [email]. Returns the user row on
  /// success, null when the account or password is wrong. Social accounts
  /// (google/facebook, null hash) always return null — they have no password.
  Future<Map<String, Object?>?> verifyLocalPassword(
    String email,
    String password,
  ) async {
    final user = await getUserByEmail(email);
    if (user == null) return null;
    if (!verifyPasswordHash(password, user['password_hash'] as String?)) {
      return null;
    }
    return user;
  }

  Future<void> saveUser({
    required String id,
    required String email,
    required String displayName,
    String? photoUrl,
    String role = 'user',
    String authProvider = 'password',
    String? passwordHash,
    String? backupEmail,
    String? phoneNumber,
    String? firebaseUid,
  }) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final cleanEmail = email.trim().toLowerCase();
    var resolvedDisplayName = displayName.trim();

    // Storage-layer guard: refuse placeholder/invalid emails instead of
    // silently mapping them onto a different real account. Every caller
    // validates first; this is defense in depth.
    if (cleanEmail.isEmpty ||
        !cleanEmail.contains('@') ||
        cleanEmail.startsWith('google.user') ||
        cleanEmail.startsWith('facebook.user') ||
        cleanEmail.startsWith('fb-')) {
      throw ArgumentError('saveUser requires a real email address');
    }
    if (resolvedDisplayName.isEmpty) {
      resolvedDisplayName = cleanEmail.split('@').first;
    }

    // Preserve original created_at AND existing password hash on updates so
    // SQLite viewer history stays stable; only bump last_login_at.
    // A null [passwordHash] never wipes a stored hash (social sign-ins).
    int createdAt = now;
    String? resolvedHash = passwordHash;
    String? resolvedBackupEmail = backupEmail?.trim();
    String? resolvedPhone = phoneNumber?.trim();
    String? resolvedFirebaseUid = firebaseUid?.trim();
    if (resolvedFirebaseUid != null && resolvedFirebaseUid.isEmpty) {
      resolvedFirebaseUid = null;
    }
    try {
      final byId = await db.query(
        'users',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      final existing = byId.isNotEmpty
          ? byId.first
          : await _rowByEmail(db, cleanEmail);
      if (existing != null) {
        if (existing['created_at'] is int) {
          createdAt = existing['created_at'] as int;
        }
        resolvedHash ??= existing['password_hash'] as String?;
        resolvedBackupEmail ??= existing['backup_email'] as String?;
        resolvedPhone ??= existing['phone_number'] as String?;
        resolvedFirebaseUid ??= existing['firebase_uid'] as String?;
      } else if (resolvedHash == null) {
        final byEmail = await _rowByEmail(db, cleanEmail);
        if (byEmail != null) {
          if (byEmail['created_at'] is int) {
            createdAt = byEmail['created_at'] as int;
          }
          resolvedHash ??= byEmail['password_hash'] as String?;
          resolvedBackupEmail ??= byEmail['backup_email'] as String?;
          resolvedPhone ??= byEmail['phone_number'] as String?;
          resolvedFirebaseUid ??= byEmail['firebase_uid'] as String?;
        }
      }
    } catch (_) {}
    await db.insert('users', {
      'id': id,
      'email': cleanEmail,
      'display_name': resolvedDisplayName,
      'photo_url': photoUrl,
      'role': role,
      'auth_provider': authProvider,
      'password_hash': resolvedHash,
      'backup_email': resolvedBackupEmail,
      'phone_number': resolvedPhone,
      'firebase_uid': resolvedFirebaseUid,
      'created_at': createdAt,
      'last_login_at': now,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    try {
      await db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (_) {}
    try {
      final count = await db.rawQuery('SELECT COUNT(*) AS c FROM users');
      debugPrint(
        '[LocalDatabase] saveUser $cleanEmail ($authProvider) -> total users: ${count.first['c']}',
      );
    } catch (_) {}
    await _syncToWorkspace();
  }

  /// Updates an existing account's profile credentials and recovery information.
  /// If [newPassword] is provided, it is securely hashed with salted SHA-256 before saving.
  Future<void> updateUserProfile({
    required String id,
    required String email,
    String? backupEmail,
    String? phoneNumber,
    String? newPassword,
    String? displayName,
  }) async {
    final db = await database;
    final cleanEmail = email.trim().toLowerCase();
    if (cleanEmail.isEmpty || !cleanEmail.contains('@')) {
      throw ArgumentError('A valid primary email is required.');
    }
    final cleanBackup = backupEmail?.trim();
    final cleanPhone = phoneNumber?.trim();
    final cleanDisplayName = displayName?.trim();

    final updates = <String, Object?>{
      'email': cleanEmail,
      'backup_email': cleanBackup != null && cleanBackup.isNotEmpty
          ? cleanBackup
          : null,
      'phone_number': cleanPhone != null && cleanPhone.isNotEmpty
          ? cleanPhone
          : null,
      'last_login_at': DateTime.now().millisecondsSinceEpoch,
    };

    if (cleanDisplayName != null && cleanDisplayName.isNotEmpty) {
      updates['display_name'] = cleanDisplayName;
    }

    if (newPassword != null && newPassword.trim().isNotEmpty) {
      updates['password_hash'] = hashPassword(newPassword.trim());
    }

    await db.update('users', updates, where: 'id = ?', whereArgs: [id]);

    // Keep remembered account synchronized
    try {
      await db.execute(
        'INSERT OR REPLACE INTO remembered_accounts (email, display_name, saved_at) VALUES (?, ?, ?)',
        [
          cleanEmail,
          cleanDisplayName ?? cleanEmail.split('@').first,
          DateTime.now().millisecondsSinceEpoch,
        ],
      );
    } catch (_) {}

    try {
      await db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (_) {}
    await _syncToWorkspace();
  }

  Future<Map<String, Object?>?> _rowByEmail(
    Database db,
    String cleanEmail,
  ) async {
    final rows = await db.query(
      'users',
      where: 'LOWER(email) = ?',
      whereArgs: [cleanEmail],
      limit: 1,
    );
    return rows.isNotEmpty ? rows.first : null;
  }

  /// Returns every local user — handy to verify SQLite viewer contents.
  Future<List<Map<String, Object?>>> getAllUsers() async {
    final db = await database;
    return db.query('users', orderBy: 'created_at ASC');
  }

  Future<List<Map<String, Object?>>> getUsersByProvider(String provider) async {
    final db = await database;
    return db.query(
      'users',
      where: 'auth_provider = ?',
      whereArgs: [provider],
      orderBy: 'last_login_at DESC',
    );
  }

  /// Deletes one user row plus any session pointing at it. Best-effort.
  Future<void> deleteUser(String id) async {
    final db = await database;
    await db.delete('user_sessions', where: 'user_id = ?', whereArgs: [id]);
    await db.delete('users', where: 'id = ?', whereArgs: [id]);
    try {
      await db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (_) {}
    await _syncToWorkspace();
  }

  Future<void> saveActiveSession(String userId) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _withReadOnlyRepair(() async {
      final db = await database;
      await db.insert('user_sessions', {
        'user_id': userId,
        'saved_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }, operation: 'saveActiveSession');
    try {
      final db = await database;
      await db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (_) {}
    await _syncToWorkspace();
  }

  Future<String?> getActiveSessionUserId() async {
    final db = await database;
    final results = await db.query(
      'user_sessions',
      orderBy: 'saved_at DESC',
      limit: 1,
    );
    if (results.isNotEmpty) {
      return results.first['user_id'] as String?;
    }
    return null;
  }

  Future<void> clearActiveSession() async {
    final override = debugClearActiveSessionOverride;
    if (override != null) return override();
    await _withReadOnlyRepair(() async {
      final db = await database;
      await db.delete('user_sessions');
    }, operation: 'clearActiveSession');
    try {
      final db = await database;
      await db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (_) {}
    await _syncToWorkspace();
  }

  /// Whether the last sign-in asked to persist across restarts
  /// ("Remember me"). Stored in app_settings so it survives restarts.
  /// Defaults to true for installs that signed in before the flag existed.
  static const _persistSessionKey = 'auth_persist_session';

  Future<void> setPersistSession(bool persist) =>
      saveSetting(_persistSessionKey, persist ? '1' : '0');

  Future<bool> getPersistSession() async {
    try {
      final v = await getSetting(_persistSessionKey);
      return v != '0';
    } catch (_) {
      return true;
    }
  }

  /// Remembers an account for the sign-in "Remember me" popup.
  /// Stores email + display name only — never a password.
  Future<void> saveRememberedAccount({
    required String email,
    required String displayName,
  }) async {
    final cleanEmail = email.trim().toLowerCase();
    if (cleanEmail.isEmpty || !cleanEmail.contains('@')) return;
    final cleanName = displayName.trim().isNotEmpty
        ? displayName.trim()
        : cleanEmail.split('@').first;
    final db = await database;
    await db.execute('''
      CREATE TABLE IF NOT EXISTS remembered_accounts (
        email TEXT PRIMARY KEY,
        display_name TEXT NOT NULL,
        saved_at INTEGER NOT NULL
      )
    ''');
    await db.insert('remembered_accounts', {
      'email': cleanEmail,
      'display_name': cleanName,
      'saved_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await _syncToWorkspace();
  }

  /// Saved accounts for the sign-in popup, most recent first.
  Future<List<Map<String, Object?>>> getRememberedAccounts() async {
    try {
      final db = await database;
      await db.execute('''
        CREATE TABLE IF NOT EXISTS remembered_accounts (
          email TEXT PRIMARY KEY,
          display_name TEXT NOT NULL,
          saved_at INTEGER NOT NULL
        )
      ''');
      return await db.query('remembered_accounts', orderBy: 'saved_at DESC');
    } catch (_) {
      return [];
    }
  }

  Future<void> removeRememberedAccount(String email) async {
    try {
      final db = await database;
      await db.delete(
        'remembered_accounts',
        where: 'LOWER(email) = ?',
        whereArgs: [email.trim().toLowerCase()],
      );
      await _syncToWorkspace();
    } catch (_) {}
  }

  /// Starts a listening-history row when audio actually begins playing.
  /// Returns the row id so the controller can finalise the listened time.
  Future<int> recordListeningStart({
    required String userId,
    required String songId,
    required String title,
    required String artist,
    String album = '',
    String imageUrl = '',
    DateTime? startedAt,
  }) async {
    final db = await database;
    await _createListeningHistoryTable(db);
    final id = await db.insert('listening_history', {
      'user_id': userId,
      'song_id': songId,
      'title': title,
      'artist': artist,
      'album': album,
      'image_url': imageUrl,
      'started_at': (startedAt ?? DateTime.now()).millisecondsSinceEpoch,
      'listened_seconds': 0,
      'completed': 0,
    });
    return id;
  }

  /// Finalises a row started by [recordListeningStart].
  Future<void> finishListeningEntry({
    required int id,
    required int listenedSeconds,
    required bool completed,
  }) async {
    try {
      final db = await database;
      await db.update(
        'listening_history',
        {
          'listened_seconds': listenedSeconds < 0 ? 0 : listenedSeconds,
          'completed': completed ? 1 : 0,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
    } catch (_) {}
  }

  /// Newest play sessions for Recents, one row per song.
  Future<List<ListeningHistoryEntry>> getRecentListening({
    required String userId,
    int limit = 50,
  }) async {
    try {
      final db = await database;
      await _createListeningHistoryTable(db);
      final rows = await db.rawQuery(
        '''
        SELECT h.* FROM listening_history h
        INNER JOIN (
          SELECT song_id, MAX(id) AS max_id
          FROM listening_history
          WHERE user_id = ?
          GROUP BY song_id
        ) latest ON h.id = latest.max_id
        ORDER BY h.started_at DESC
        LIMIT ?
        ''',
        [userId, limit],
      );
      return rows.map(ListeningHistoryEntry.fromMap).toList();
    } catch (_) {
      return [];
    }
  }

  /// Aggregated plays/time for the Listening Stats screen.
  Future<ListeningStats> getListeningStats({
    required String userId,
    DateTime? now,
  }) async {
    try {
      final db = await database;
      await _createListeningHistoryTable(db);
      final rows = await db.query(
        'listening_history',
        where: 'user_id = ?',
        whereArgs: [userId],
        orderBy: 'started_at DESC',
      );
      if (rows.isEmpty) return ListeningStats.empty;

      final entries = rows
          .map((row) => ListeningHistoryEntry.fromMap(row))
          .toList(growable: false);
      final overall = WeeklyListeningSummary.aggregateEntries(entries);
      final weekly = WeeklyListeningSummary.buildWeeklySummaries(
        entries,
        now: now,
      );

      return ListeningStats(
        totalPlays: entries.length,
        totalListenedSeconds: overall.totalListenedSeconds,
        uniqueSongs: overall.uniqueSongs,
        uniqueArtists: overall.uniqueArtists,
        completedPlays: overall.completedPlays,
        topSongs: overall.topSongs,
        topArtists: overall.topArtists,
        thisWeek: weekly.thisWeek,
        pastWeeks: weekly.pastWeeks,
      );
    } catch (e) {
      debugPrint('[LocalDatabase] getListeningStats error: $e');
      return ListeningStats.empty;
    }
  }

  /// Deletes every play that belongs to [userId]. Returns false when the
  /// delete fails so the caller can show an error and let the user retry.
  Future<bool> clearListeningHistory({required String userId}) async {
    try {
      final db = await database;
      await _createListeningHistoryTable(db);
      await db.delete(
        'listening_history',
        where: 'user_id = ?',
        whereArgs: [userId],
      );
      return true;
    } catch (e) {
      debugPrint('[LocalDatabase] clearListeningHistory error: $e');
      return false;
    }
  }

  Future<int> saveTrack({
    required String title,
    required String filePath,
    String? artist,
    String? album,
    int? durationMs,
    String? artworkPath,
  }) async {
    final db = await database;
    return db.insert('tracks', {
      'title': title,
      'artist': artist,
      'album': album,
      'duration_ms': durationMs,
      'file_path': filePath,
      'artwork_path': artworkPath,
      'added_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<Map<String, Object?>>> getTracks() async {
    final db = await database;
    return db.query('tracks', orderBy: 'title COLLATE NOCASE ASC');
  }

  Future<int> createPlaylist(String name) async {
    final db = await database;
    return db.insert('playlists', {
      'name': name,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> addTrackToPlaylist({
    required int playlistId,
    required int trackId,
  }) async {
    final db = await database;
    final result = await db.rawQuery(
      'SELECT COALESCE(MAX(position), -1) + 1 AS next_position '
      'FROM playlist_tracks WHERE playlist_id = ?',
      [playlistId],
    );
    await db.insert('playlist_tracks', {
      'playlist_id': playlistId,
      'track_id': trackId,
      'position': result.first['next_position'] as int,
    });
  }

  Future<void> saveEmployee({
    required String employeeCode,
    required String displayName,
    required String email,
    String? userId,
  }) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.insert('employees', {
      'id': userId ?? 'employee-$now',
      'user_id': userId,
      'employee_code': employeeCode.trim(),
      'display_name': displayName.trim(),
      'email': email.trim().toLowerCase(),
      'updated_at': now,
      'created_at': now,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<Map<String, Object?>>> getEmployees() async {
    final db = await database;
    return db.query('employees', orderBy: 'employee_code COLLATE NOCASE ASC');
  }

  Future<Map<String, Object?>?> getEmployeeByUserId(String userId) async {
    final db = await database;
    final results = await db.query(
      'employees',
      where: 'user_id = ?',
      whereArgs: [userId],
      limit: 1,
    );
    return results.isNotEmpty ? results.first : null;
  }

  Future<Map<String, Object?>?> getEmployeeByEmail(String email) async {
    final db = await database;
    final results = await db.query(
      'employees',
      where: 'LOWER(email) = ?',
      whereArgs: [email.trim().toLowerCase()],
      limit: 1,
    );
    return results.isNotEmpty ? results.first : null;
  }

  /// Source of truth for admin access: the `employees` table.
  ///
  /// To make a user an admin/employee, set the `user_id` column of the
  /// matching `employees` row to that user's id (e.g. in a SQLite viewer),
  /// and keep its status as active. No in-app switch exists.
  ///
  /// Returns 'admin' when the linked employee row looks like an admin
  /// (code starts with EMP-ADM, or legacy id '1' / code 'EMP-001'),
  /// 'employee' for any other active linked row, else 'user'.
  Future<String> resolveUserRole(String userId) async {
    if (userId.isEmpty) return 'user';
    try {
      final db = await database;
      final rows = await db.query(
        'employees',
        where: 'user_id = ?',
        whereArgs: [userId],
        limit: 1,
      );
      if (rows.isEmpty) return 'user';
      final row = rows.first;
      if ((row['status'] as String? ?? 'active').toLowerCase() != 'active') {
        return 'user';
      }
      final code = (row['employee_code'] as String? ?? '').toUpperCase();
      final empId = (row['id'] as String? ?? '');
      if (code.startsWith('EMP-ADM') || empId == '1' || code == 'EMP-001') {
        return 'admin';
      }
      return 'employee';
    } catch (_) {
      return 'user';
    }
  }

  /// True when [userId] has an active admin link in `employees`.
  Future<bool> isAdmin(String userId) async {
    return await resolveUserRole(userId) == 'admin';
  }

  /// Re-syncs `users.role` to match the `employees` table so the cached
  /// column never drifts from the source of truth. Returns the resolved role.
  Future<String> refreshUserRoleFromEmployees(String userId) async {
    final resolved = await resolveUserRole(userId);
    try {
      final db = await database;
      await db.update(
        'users',
        {'role': resolved},
        where: 'id = ?',
        whereArgs: [userId],
      );
      try {
        await db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
      } catch (_) {}
      await _syncToWorkspace();
    } catch (_) {}
    return resolved;
  }

  /// Updates user role and synchronizes it with the employees table.
  ///
  /// - 'admin': sets users.role='admin' and ensures an active employee row with admin code.
  /// - 'employee': sets users.role='employee' and ensures an active employee row.
  /// - 'user': sets users.role='user' and sets any linked employee row to 'inactive'.
  Future<void> updateUserRole({
    required String userId,
    required String role,
    String? email,
    String? displayName,
  }) async {
    if (userId.isEmpty) return;
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final normalizedRole = role.toLowerCase().trim();

    // 1. Update users table
    await db.update(
      'users',
      {'role': normalizedRole},
      where: 'id = ?',
      whereArgs: [userId],
    );

    // 2. Sync with employees table
    final empRows = await db.query(
      'employees',
      where: 'user_id = ?',
      whereArgs: [userId],
      limit: 1,
    );

    if (normalizedRole == 'admin' || normalizedRole == 'employee') {
      final isAdminRole = normalizedRole == 'admin';
      final cleanEmail = (email ?? '').trim().toLowerCase();
      final cleanName = (displayName ?? '').trim().isNotEmpty
          ? displayName!.trim()
          : (isAdminRole ? 'Administrator' : 'Employee');

      if (empRows.isNotEmpty) {
        final existingEmp = empRows.first;
        final currentCode = (existingEmp['employee_code'] as String? ?? '')
            .toUpperCase();
        String targetCode = currentCode;
        if (isAdminRole &&
            !currentCode.startsWith('EMP-ADM') &&
            currentCode != 'EMP-001') {
          final suffix = userId.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '');
          final codeSuffix = suffix.length >= 6
              ? suffix.substring(0, 6).toUpperCase()
              : (suffix.isNotEmpty ? suffix.toUpperCase() : '001');
          targetCode = 'EMP-ADM-$codeSuffix';
        } else if (!isAdminRole && currentCode.startsWith('EMP-ADM')) {
          final suffix = userId.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '');
          final codeSuffix = suffix.length >= 6
              ? suffix.substring(0, 6).toUpperCase()
              : (suffix.isNotEmpty ? suffix.toUpperCase() : '001');
          targetCode = 'EMP-$codeSuffix';
        }

        await db.update(
          'employees',
          {'status': 'active', 'employee_code': targetCode, 'updated_at': now},
          where: 'user_id = ?',
          whereArgs: [userId],
        );
      } else {
        // Check if an employee exists by email to link
        List<Map<String, Object?>> emailMatch = [];
        if (cleanEmail.isNotEmpty) {
          emailMatch = await db.query(
            'employees',
            where: 'LOWER(email) = ?',
            whereArgs: [cleanEmail],
            limit: 1,
          );
        }

        if (emailMatch.isNotEmpty) {
          final matched = emailMatch.first;
          final currentCode = (matched['employee_code'] as String? ?? '')
              .toUpperCase();
          String targetCode = currentCode;
          if (isAdminRole &&
              !currentCode.startsWith('EMP-ADM') &&
              currentCode != 'EMP-001') {
            final suffix = userId.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '');
            final codeSuffix = suffix.length >= 6
                ? suffix.substring(0, 6).toUpperCase()
                : (suffix.isNotEmpty ? suffix.toUpperCase() : '001');
            targetCode = 'EMP-ADM-$codeSuffix';
          }
          await db.update(
            'employees',
            {
              'user_id': userId,
              'status': 'active',
              'employee_code': targetCode,
              'updated_at': now,
            },
            where: 'id = ?',
            whereArgs: [matched['id']],
          );
        } else {
          final suffix = userId.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '');
          final codeSuffix = suffix.length >= 6
              ? suffix.substring(0, 6).toUpperCase()
              : (suffix.isNotEmpty ? suffix.toUpperCase() : '001');
          final targetCode = isAdminRole
              ? 'EMP-ADM-$codeSuffix'
              : 'EMP-$codeSuffix';
          final effectiveEmail = cleanEmail.isNotEmpty
              ? cleanEmail
              : '$userId@pulsemusic.app';

          await db.insert('employees', {
            'id': 'emp-$userId',
            'user_id': userId,
            'employee_code': targetCode,
            'display_name': cleanName,
            'email': effectiveEmail,
            'status': 'active',
            'created_at': now,
            'updated_at': now,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
    } else {
      // Role is 'user': deactivate linked employee row if any
      if (empRows.isNotEmpty) {
        await db.update(
          'employees',
          {'status': 'inactive', 'updated_at': now},
          where: 'user_id = ?',
          whereArgs: [userId],
        );
      }
    }

    try {
      await db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (_) {}
    await _syncToWorkspace();
  }

  Future<void> saveSetting(String key, String value) async {
    final override = debugSaveSettingOverride;
    if (override != null) {
      await override(key, value);
      return;
    }
    final db = await database;
    try {
      await db.insert('app_settings', {
        'key': key,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    } catch (_) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS app_settings (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      ''');
      await db.insert('app_settings', {
        'key': key,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await _syncToWorkspace();
  }

  Future<void> setSetting(String key, String value) => saveSetting(key, value);

  /// Playback/media defaults written when a new account is created.
  ///
  /// Keys mirror the `*SettingKey` constants in `MusicPlayerController` and the
  /// literals read by `SettingsView`.
  static const Map<String, String> newAccountPlaybackDefaults = {
    'streaming_quality': 'Automatic',
    'download_quality': 'Automatic',
    'gapless_playback': 'false',
    'normalize_volume': 'false',
    'mono_audio': 'false',
    'equalizer_enabled': 'false',
    'equalizer_preset': 'Flat',
  };

  /// Resets the playback/media settings to the family defaults on a fresh
  /// account so a new user never inherits the previous account's audio setup.
  Future<void> seedNewAccountPlaybackDefaults() async {
    for (final entry in newAccountPlaybackDefaults.entries) {
      await saveSetting(entry.key, entry.value);
    }
  }

  Future<String?> getSetting(String key) async {
    final db = await database;
    final results = await db.query(
      'app_settings',
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (results.isNotEmpty) {
      return results.first['value'] as String?;
    }
    return null;
  }

  Future<Map<String, String>> getAllSettings() async {
    final override = debugGetAllSettingsOverride;
    if (override != null) return override();
    final db = await database;
    await db.execute('''
      CREATE TABLE IF NOT EXISTS app_settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    final results = await db.query('app_settings');
    final map = <String, String>{};
    for (final row in results) {
      map[row['key'] as String] = row['value'] as String;
    }
    return map;
  }

  Future<void> removeSetting(String key) async {
    final db = await database;
    await db.delete('app_settings', where: 'key = ?', whereArgs: [key]);
  }

  /// Extracts the base artist name from an artist-based playlist title.
  static String extractArtistNameFromPlaylist(String title) {
    var res = title.toLowerCase().trim();
    res = res.replaceAll(
      RegExp(r'^(this is|best of|top songs of|top tracks of)\s+'),
      '',
    );
    res = res.replaceAll(
      RegExp(r'\s*-\s*(top songs|top tracks|essentials|greatest hits)'),
      '',
    );
    res = res.replaceAll(
      RegExp(r'\s+(top songs|top tracks|essentials|greatest hits)$'),
      '',
    );
    return res.trim();
  }

  /// Epoch-ms timestamp of the last deletion for [playlistId].
  ///
  /// Older builds stored only `deleted_playlist_<id> = true` with no time, so
  /// a re-imported copy from another device could never be restored. Newer
  /// markers keep the legacy boolean for compatibility and record the time
  /// here so a strictly newer cloud copy can win (newest-wins).
  static String playlistDeletedAtKey(String playlistId) =>
      'deleted_playlist_at_$playlistId';

  /// Checks whether a playlist has been deleted or marked as deleted in settings.
  Future<bool> isPlaylistDeleted(
    String playlistId, {
    String? title,
    String? userId,
  }) async {
    final logicalId = logicalPlaylistId(playlistId);
    final isScoped = isUserScopedPlaylistId(logicalId);
    // Radio and download snapshot rows are stored per account, so their
    // tombstones are scoped too. Title/artist markers are shared by every
    // same-titled playlist and must not hide another account's copy.
    final targetId = isScoped
        ? storedPlaylistId(logicalId, userId)
        : playlistId;
    final db = await database;
    try {
      final rows = await db.query(
        'imported_playlists',
        columns: ['is_deleted'],
        where: 'id = ?',
        whereArgs: [targetId],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final isDel = rows.first['is_deleted'] as int? ?? 0;
        if (isDel == 1) return true;
        // If explicitly active in DB, only an exact playlistId deleted setting can mark it deleted.
        if (await getSetting('deleted_playlist_$targetId') == 'true') {
          return true;
        }
        final cleanId = targetId.replaceAll(RegExp(r'-[356]$'), '');
        if (cleanId != targetId &&
            await getSetting('deleted_playlist_$cleanId') == 'true') {
          return true;
        }
        if (isScoped && targetId != logicalId) {
          if (await getSetting('deleted_playlist_$logicalId') == 'true') {
            return true;
          }
          final cleanLogicalId = logicalId.replaceAll(RegExp(r'-[356]$'), '');
          if (cleanLogicalId != logicalId &&
              await getSetting('deleted_playlist_$cleanLogicalId') == 'true') {
            return true;
          }
        }
        return false;
      }
    } catch (_) {}

    // Fallback for non-table or virtual playlists
    if (await getSetting('deleted_playlist_$targetId') == 'true') return true;
    if (isScoped) {
      // Legacy builds wrote the marker under the unscoped logical id.
      if (targetId != logicalId &&
          await getSetting('deleted_playlist_$logicalId') == 'true') {
        return true;
      }
      final cleanLogicalId = logicalId.replaceAll(RegExp(r'-[356]$'), '');
      if (cleanLogicalId != logicalId &&
          await getSetting('deleted_playlist_$cleanLogicalId') == 'true') {
        return true;
      }
      return false;
    }
    final cleanId = playlistId.replaceAll(RegExp(r'-[356]$'), '');
    if (cleanId != playlistId &&
        await getSetting('deleted_playlist_$cleanId') == 'true') {
      return true;
    }
    if (title != null && title.isNotEmpty) {
      final titleKey = title.toLowerCase().trim();
      if (await getSetting('deleted_playlist_$titleKey') == 'true') return true;
      if (userId != null &&
          await getSetting('deleted_playlist_${titleKey}_$userId') == 'true') {
        return true;
      }
      for (final uid in const ['default_user', '1', '3', '5', '6']) {
        if (await getSetting('deleted_playlist_${titleKey}_$uid') == 'true') {
          return true;
        }
      }
      final artistName = extractArtistNameFromPlaylist(title);
      if (artistName.isNotEmpty) {
        final artistKey = artistName.toLowerCase().trim();
        if (await getSetting('deleted_artist_playlist_$artistKey') == 'true') {
          return true;
        }
        for (final uid in const ['default_user', '1', '3', '5', '6']) {
          if (await getSetting('deleted_artist_playlist_${artistKey}_$uid') ==
              'true') {
            return true;
          }
        }
      }
    }
    return false;
  }

  /// Checks whether a song has been soft-deleted or marked as deleted in settings.
  Future<bool> isSongDeleted(
    String songId, {
    String? title,
    String? artist,
  }) async {
    if (await getSetting('deleted_song_$songId') == 'true') return true;
    if (title != null && artist != null) {
      final key =
          '${title.toLowerCase().trim()}_${artist.toLowerCase().trim()}';
      if (await getSetting('deleted_song_$key') == 'true') return true;
    }
    final db = await database;
    try {
      final rows = await db.query(
        'imported_songs',
        columns: ['is_deleted'],
        where: 'id = ?',
        whereArgs: [songId],
        limit: 1,
      );
      if (rows.isNotEmpty && (rows.first['is_deleted'] as int? ?? 0) == 1) {
        return true;
      }
    } catch (_) {}
    return false;
  }

  /// Restores a soft-deleted playlist and clears its deleted markers (e.g. on deliberate re-import).
  Future<void> unmarkPlaylistDeleted(
    String playlistId, {
    String? title,
    String? userId,
  }) async {
    final logicalId = logicalPlaylistId(playlistId);
    final isScoped = isUserScopedPlaylistId(logicalId);
    final targetId = isScoped
        ? storedPlaylistId(logicalId, userId)
        : playlistId;
    final db = await database;
    try {
      await db.update(
        'imported_playlists',
        {'is_deleted': 0, 'updated_at': DateTime.now().millisecondsSinceEpoch},
        where: 'id = ?',
        whereArgs: [targetId],
      );
    } catch (_) {}

    final cleanLogicalId = logicalId.replaceAll(RegExp(r'-[356]$'), '');
    final keysToRemove = <String>{
      'deleted_playlist_$targetId',
      playlistDeletedAtKey(targetId),
      // Also clear any legacy unscoped marker so a deliberate re-import is
      // not blocked by a deletion recorded before account-scoped ids.
      'deleted_playlist_$logicalId',
      playlistDeletedAtKey(logicalId),
      if (cleanLogicalId != logicalId) 'deleted_playlist_$cleanLogicalId',
      if (cleanLogicalId != logicalId) playlistDeletedAtKey(cleanLogicalId),
    };

    if (!isScoped && title != null && title.isNotEmpty) {
      final titleKey = title.toLowerCase().trim();
      keysToRemove.add('deleted_playlist_$titleKey');
      for (final uid in const ['default_user', '1', '3', '5', '6']) {
        keysToRemove.add('deleted_playlist_${titleKey}_$uid');
      }
      if (userId != null && userId.isNotEmpty) {
        keysToRemove.add('deleted_playlist_${titleKey}_$userId');
      }
      final artistName = extractArtistNameFromPlaylist(title);
      if (artistName.isNotEmpty) {
        final artistKey = artistName.toLowerCase().trim();
        keysToRemove.add('deleted_artist_playlist_$artistKey');
        for (final uid in const ['default_user', '1', '3', '5', '6']) {
          keysToRemove.add('deleted_artist_playlist_${artistKey}_$uid');
        }
        if (userId != null && userId.isNotEmpty) {
          keysToRemove.add('deleted_artist_playlist_${artistKey}_$userId');
        }
      }
    }

    try {
      final placeholders = List.filled(keysToRemove.length, '?').join(',');
      await db.delete(
        'app_settings',
        where: 'key IN ($placeholders)',
        whereArgs: keysToRemove.toList(),
      );
    } catch (_) {}
  }

  /// Persists an imported Spotify playlist and its songs associated with [userId].
  ///
  /// Writes to local SQLite, then awaits the Firestore copy so callers can see
  /// the real outcome ([CloudSyncOutcome]) instead of a silent best-effort write.
  Future<CloudSyncOutcome> saveImportedPlaylist({
    required String id,
    required String userId,
    required String title,
    String? subtitle,
    String? spotifyUrl,
    String? imageUrl,
    List<int>? gradientColors,
    required List<Map<String, dynamic>> songs,
    ImportedPlaylistRepairGuard? repairGuard,
  }) async {
    final wrote = await _writeImportedPlaylist(
      id: id,
      userId: userId,
      title: title,
      subtitle: subtitle,
      spotifyUrl: spotifyUrl,
      imageUrl: imageUrl,
      gradientColors: gradientColors,
      songs: songs,
      repairGuard: repairGuard,
    );
    if (!wrote) return const CloudSyncOutcome.localOnly();
    final outcome = await _writeImportedPlaylistToFirestore(
      playlistId: id,
      title: title,
      subtitle: subtitle,
      spotifyUrl: spotifyUrl,
      imageUrl: imageUrl,
      gradientColors: gradientColors,
      songs: songs,
    );
    await _syncToWorkspace();
    return outcome;
  }

  /// Offline variant of [saveImportedPlaylist]: persists an imported Spotify
  /// playlist and its songs for [userId] to local SQLite only, never
  /// touching Firebase/Firestore. Every user — including local-only
  /// accounts with no Firebase UID — can save their Spotify imports with
  /// no connectivity. The same per-user ownership rules apply.
  Future<void> saveImportedPlaylistOffline({
    required String id,
    required String userId,
    required String title,
    String? subtitle,
    String? spotifyUrl,
    String? imageUrl,
    List<int>? gradientColors,
    required List<Map<String, dynamic>> songs,
  }) async {
    await _writeImportedPlaylist(
      id: id,
      userId: userId,
      title: title,
      subtitle: subtitle,
      spotifyUrl: spotifyUrl,
      imageUrl: imageUrl,
      gradientColors: gradientColors,
      songs: songs,
    );
    await _syncToWorkspace();
  }

  /// Updates only the image_url of an imported playlist.
  ///
  /// Cover art is derived metadata: refreshing it must not bump `updated_at`,
  /// or every app launch would make stale local playlists outrank the cloud.
  Future<void> updateImportedPlaylistImageUrl(
    String playlistId,
    String imageUrl, {
    String? userId,
  }) async {
    try {
      final db = await database;
      final updated = await db.update(
        'imported_playlists',
        {'image_url': imageUrl},
        where: 'id = ? AND (image_url IS NULL OR image_url != ?)',
        whereArgs: [storedPlaylistId(playlistId, userId), imageUrl],
      );
      if (updated > 0) await _syncToWorkspace();
    } catch (_) {}
  }

  /// Shared SQLite write for [saveImportedPlaylist] and
  /// [saveImportedPlaylistOffline]: ownership check + transaction.
  ///
  /// [createdAtOverride]/[updatedAtOverride] are used by cloud restore so a
  /// pull keeps the original cloud timestamps instead of "now".
  Future<bool> _writeImportedPlaylist({
    required String id,
    required String userId,
    required String title,
    String? subtitle,
    String? spotifyUrl,
    String? imageUrl,
    List<int>? gradientColors,
    required List<Map<String, dynamic>> songs,
    int? createdAtOverride,
    int? updatedAtOverride,
    ImportedPlaylistRepairGuard? repairGuard,
  }) async {
    final db = await database;
    final storedId = storedPlaylistId(id, userId);
    final now = updatedAtOverride ?? DateTime.now().millisecondsSinceEpoch;
    final createdAt = createdAtOverride ?? now;

    if (repairGuard != null) {
      // Repair path: compare version, check deletion markers, and write
      // atomically in one transaction so a newer replace/delete always wins.
      return db.transaction<bool>((txn) async {
        final rows = await txn.query(
          'imported_playlists',
          columns: [
            'id',
            'user_id',
            'spotify_url',
            'image_url',
            'updated_at',
            'is_deleted',
          ],
          where: 'id = ?',
          whereArgs: [storedId],
          limit: 1,
        );
        if (rows.isEmpty) return false;
        final row = rows.first;
        final existingOwner = (row['user_id'] as String? ?? '').trim();
        final existingSpotifyUrl = (row['spotify_url'] as String? ?? '').trim();
        final existingImageUrl = row['image_url'] as String?;
        final existingUpdatedAt = row['updated_at'] as int? ?? 0;
        final existingIsDeleted = (row['is_deleted'] as int? ?? 0) == 1;
        if (existingIsDeleted ||
            existingOwner != repairGuard.userId.trim() ||
            existingSpotifyUrl != repairGuard.spotifyUrl.trim() ||
            existingUpdatedAt != repairGuard.updatedAt) {
          return false;
        }

        final logicalId = logicalPlaylistId(id);
        final cleanLogicalId = logicalId.replaceAll(RegExp(r'-[356]$'), '');
        final deletionKeys = <String>{
          'deleted_playlist_$storedId',
          'deleted_playlist_$logicalId',
          if (cleanLogicalId != logicalId) 'deleted_playlist_$cleanLogicalId',
        };
        final placeholders = List.filled(deletionKeys.length, '?').join(',');
        final deletedRows = await txn.query(
          'app_settings',
          columns: ['key'],
          where: "key IN ($placeholders) AND value = 'true'",
          whereArgs: deletionKeys.toList(),
          limit: 1,
        );
        if (deletedRows.isNotEmpty) return false;

        final effectiveSpotifyUrl =
            (spotifyUrl != null && spotifyUrl.isNotEmpty)
            ? spotifyUrl
            : existingSpotifyUrl;
        final effectiveImageUrl =
            (imageUrl != null && imageUrl.trim().isNotEmpty)
            ? imageUrl.trim()
            : (existingImageUrl ?? '');

        await _writeImportedPlaylistRows(
          txn,
          storedId: storedId,
          userId: userId,
          title: title,
          subtitle: subtitle,
          spotifyUrl: effectiveSpotifyUrl,
          imageUrl: effectiveImageUrl,
          gradientColors: gradientColors,
          songs: songs,
          createdAt: createdAt,
          now: now,
        );
        return true;
      });
    }

    // Verify existing playlist ownership before modifying
    final existingPlaylists = await db.query(
      'imported_playlists',
      columns: ['id', 'user_id', 'spotify_url', 'image_url'],
      where: 'id = ?',
      whereArgs: [storedId],
      limit: 1,
    );
    String? existingSpotifyUrl;
    String? existingImageUrl;
    if (existingPlaylists.isNotEmpty) {
      final existingOwner = existingPlaylists.first['user_id'] as String;
      final isGuestOwner = guestUserIds.contains(existingOwner);
      if (!isGuestOwner && existingOwner != userId) {
        throw StateError('Cannot modify playlist owned by another user');
      }
      existingSpotifyUrl = existingPlaylists.first['spotify_url'] as String?;
      existingImageUrl = existingPlaylists.first['image_url'] as String?;
    }

    final effectiveSpotifyUrl = (spotifyUrl != null && spotifyUrl.isNotEmpty)
        ? spotifyUrl
        : existingSpotifyUrl;
    final effectiveImageUrl = (imageUrl != null && imageUrl.trim().isNotEmpty)
        ? imageUrl.trim()
        : (existingImageUrl ?? '');

    // Clear any deletion markers so the newly saved/imported playlist is active and displays across restarts
    await unmarkPlaylistDeleted(id, title: title, userId: userId);

    await db.transaction((txn) async {
      await _writeImportedPlaylistRows(
        txn,
        storedId: storedId,
        userId: userId,
        title: title,
        subtitle: subtitle,
        spotifyUrl: effectiveSpotifyUrl,
        imageUrl: effectiveImageUrl,
        gradientColors: gradientColors,
        songs: songs,
        createdAt: createdAt,
        now: now,
      );
    });
    return true;
  }

  Future<void> _writeImportedPlaylistRows(
    DatabaseExecutor txn, {
    required String storedId,
    required String userId,
    required String title,
    String? subtitle,
    String? spotifyUrl,
    required String imageUrl,
    List<int>? gradientColors,
    required List<Map<String, dynamic>> songs,
    required int createdAt,
    required int now,
  }) async {
    await txn.insert('imported_playlists', {
      'id': storedId,
      'user_id': userId,
      'title': title,
      'subtitle': subtitle ?? 'Imported from Spotify',
      'spotify_url': spotifyUrl,
      'image_url': imageUrl,
      'gradient_colors': gradientColors != null
          ? jsonEncode(gradientColors)
          : null,
      'is_deleted': 0,
      'created_at': createdAt,
      'updated_at': now,
    }, conflictAlgorithm: ConflictAlgorithm.replace);

    // Replace old links so songs removed from the playlist (or dropped by a
    // newer cloud copy) do not linger.
    await txn.delete(
      'imported_playlist_songs',
      where: 'playlist_id = ?',
      whereArgs: [storedId],
    );

    for (var i = 0; i < songs.length; i++) {
      final song = songs[i];
      final songId = song['id'] as String;
      final lyrics = song['lyrics'];
      final String lyricsJson;
      if (lyrics is List) {
        lyricsJson = jsonEncode(lyrics);
      } else if (lyrics is String) {
        lyricsJson = lyrics;
      } else {
        lyricsJson = jsonEncode(<String>[]);
      }

      await txn.insert('imported_songs', {
        'id': songId,
        'title': song['title'] as String? ?? 'Unknown Title',
        'artist': song['artist'] as String? ?? 'Unknown Artist',
        'album': song['album'] as String? ?? '',
        'duration_ms': song['duration_ms'] as int? ?? 180000,
        'image_url': song['image_url'] as String? ?? '',
        'audio_url': song['audio_url'] as String? ?? '',
        'lyrics': lyricsJson,
        'genre': song['genre'] as String? ?? 'Spotify',
        'is_preview': (song['is_preview'] == true || song['is_preview'] == 1)
            ? 1
            : 0,
        'is_youtube_audio':
            (song['is_youtube_audio'] == true || song['is_youtube_audio'] == 1)
            ? 1
            : 0,
        if (song['youtube_video_id'] != null)
          'youtube_video_id': song['youtube_video_id'] as String,
        'is_explicit': (song['is_explicit'] == true || song['is_explicit'] == 1)
            ? 1
            : 0,
        'updated_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

      await txn.insert('imported_playlist_songs', {
        'playlist_id': storedId,
        'song_id': songId,
        'position': i,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
  }

  /// Inserts a song row if [id] does not exist yet, without overwriting any
  /// metadata or enrichment already stored. Explicit downloads use this so
  /// radio/discovery tracks get a persistent row before their audio is saved,
  /// which makes the later [updateImportedSong] call reliable.
  Future<void> ensureImportedSong({
    required String id,
    required String title,
    required String artist,
    String album = '',
    int durationMs = 180000,
    String imageUrl = '',
    String audioUrl = '',
    List<String>? lyrics,
    String genre = 'Radio',
    bool isPreview = false,
    bool isYouTubeAudio = false,
    String youtubeVideoId = '',
    bool isExplicit = false,
  }) async {
    final db = await database;
    await db.insert('imported_songs', {
      'id': id,
      'title': title,
      'artist': artist,
      'album': album,
      'duration_ms': durationMs,
      'image_url': imageUrl,
      'audio_url': audioUrl,
      'lyrics': jsonEncode(lyrics ?? const <String>[]),
      'genre': genre,
      'is_preview': isPreview ? 1 : 0,
      'is_youtube_audio': isYouTubeAudio ? 1 : 0,
      'youtube_video_id': youtubeVideoId,
      'is_explicit': isExplicit ? 1 : 0,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  /// Updates an imported song when audio or lyrics enrichment finishes.
  Future<void> updateImportedSong({
    required String id,
    String? audioUrl,
    bool? isPreview,
    bool? isYouTubeAudio,
    String? youtubeVideoId,
    int? durationMs,
    String? imageUrl,
    List<String>? lyrics,
    bool? isExplicit,
  }) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final values = <String, Object?>{'updated_at': now};
    if (audioUrl != null) values['audio_url'] = audioUrl;
    if (isPreview != null) values['is_preview'] = isPreview ? 1 : 0;
    if (isYouTubeAudio != null) {
      values['is_youtube_audio'] = isYouTubeAudio ? 1 : 0;
    }
    if (youtubeVideoId != null) {
      values['youtube_video_id'] = youtubeVideoId;
    }
    if (durationMs != null) values['duration_ms'] = durationMs;
    if (imageUrl != null) values['image_url'] = imageUrl;
    if (lyrics != null) values['lyrics'] = jsonEncode(lyrics);
    if (isExplicit != null) values['is_explicit'] = isExplicit ? 1 : 0;

    await db.update('imported_songs', values, where: 'id = ?', whereArgs: [id]);
  }

  /// Clears stored audio metadata for imported rows whose id starts with any
  /// of [prefixes] and returns every cleared row id so cached files can be
  /// removed too. Returns `null` if the database operation fails so callers
  /// know to retry on the next startup.
  ///
  /// Rows whose stored audio is a user download are left untouched: ids in
  /// [preserveIds] and rows whose `audio_url` passes [preserveAudioUrl]. Each
  /// update re-checks the original `audio_url` inside a transaction so a
  /// download committed concurrently is never clobbered.
  Future<List<String>?> clearImportedSongAudioForPrefixes(
    List<String> prefixes, {
    bool Function(String audioUrl)? preserveAudioUrl,
    Set<String> preserveIds = const {},
  }) async {
    if (prefixes.isEmpty) return const [];
    final db = await database;
    try {
      final prefixClause = prefixes.map((_) => 'id LIKE ?').join(' OR ');
      final args = prefixes.map((p) => '$p%').toList();
      final clearedIds = <String>[];
      await db.transaction((txn) async {
        final rows = await txn.query(
          'imported_songs',
          columns: ['id', 'audio_url'],
          where: '($prefixClause)',
          whereArgs: args,
        );
        final now = DateTime.now().millisecondsSinceEpoch;
        for (final row in rows) {
          final id = row['id'] as String;
          final rawAudioUrl = row['audio_url'] as String? ?? '';
          final audioUrl = rawAudioUrl.trim();
          if (preserveIds.contains(id)) continue;
          if (audioUrl.isNotEmpty &&
              preserveAudioUrl != null &&
              preserveAudioUrl(audioUrl)) {
            continue;
          }
          final updated = await txn.update(
            'imported_songs',
            {
              'audio_url': '',
              'is_preview': 0,
              'is_youtube_audio': 0,
              'youtube_video_id': '',
              'updated_at': now,
            },
            where: "id = ? AND COALESCE(audio_url, '') = ?",
            whereArgs: [id, rawAudioUrl],
          );
          if (updated > 0) {
            clearedIds.add(id);
          }
        }
      });
      return clearedIds;
    } catch (e) {
      debugPrint('[LocalDatabase] clearImportedSongAudioForPrefixes error: $e');
      return null;
    }
  }

  /// Every imported song across ALL users and playlists that still needs
  /// a full track: silent rows plus 30s previews. Used by the one-by-one
  /// background backfill so no artist playlist or radio stays muted on
  /// LOCATING. Ordered oldest-playlist first for stable resume.
  ///
  /// Spotify/iTunes rows are returned from any playlist. Catalog rows that
  /// belong to a user's imported playlist (`playlist-*`) are returned too:
  /// those rows are visible in the user's own library, so a YouTube bot-check
  /// must not leave them on LOCATING forever. Seeded `radio-*` stations are
  /// skipped here because their songs are resolved by the screens that show
  /// them; including all of them would queue hundreds of lookups at launch.
  ///
  /// Optional columns are detected at runtime: a database created by an older
  /// build may not have `youtube_video_id`/`is_explicit`/`is_deleted` yet, and
  /// the previous unconditional SELECT made this whole backfill return an
  /// empty list (silently leaving every imported track on LOCATING).
  Future<List<Map<String, Object?>>> getUnresolvedImportedSongs({
    int limit = 200,
  }) async {
    final db = await database;
    try {
      final columns = <String>{
        for (final row in await db.rawQuery(
          'PRAGMA table_info(imported_songs)',
        ))
          row['name']?.toString() ?? '',
      };
      final youtubeVideoId = columns.contains('youtube_video_id')
          ? 's.youtube_video_id AS youtube_video_id'
          : 'NULL AS youtube_video_id';
      final isExplicit = columns.contains('is_explicit')
          ? 's.is_explicit AS is_explicit'
          : '0 AS is_explicit';
      final notDeleted = columns.contains('is_deleted')
          ? 'AND (s.is_deleted IS NULL OR s.is_deleted = 0)'
          : '';
      return await db.rawQuery(
        '''
        SELECT DISTINCT s.id AS id, s.title AS title, s.artist AS artist,
               s.album AS album, s.duration_ms AS duration_ms,
               s.audio_url AS audio_url, s.is_preview AS is_preview,
               s.is_youtube_audio AS is_youtube_audio,
               $youtubeVideoId,
               $isExplicit,
               s.lyrics AS lyrics
        FROM imported_songs s
        INNER JOIN imported_playlist_songs ps ON ps.song_id = s.id
        INNER JOIN imported_playlists p ON p.id = ps.playlist_id
        WHERE (s.audio_url IS NULL OR s.audio_url = '' OR s.is_preview = 1)
          AND (
            s.id LIKE 'spotify-%' OR s.id LIKE 'itunes-%'
            OR (
              p.id LIKE 'playlist-%'
              AND (
                s.id LIKE 'radio-%' OR s.id LIKE 'artist-%'
                OR s.id LIKE 'dm-%' OR s.id LIKE 'dyn-%'
                OR s.id LIKE 'discovery-%' OR s.id LIKE 'recent-%'
              )
            )
          )
          $notDeleted
        ORDER BY p.created_at ASC, ps.position ASC
        LIMIT ?
        ''',
        [limit],
      );
    } catch (_) {
      return const [];
    }
  }

  /// Retrieves all imported playlists and their tracks belonging to [userId].
  Future<List<Map<String, dynamic>>> getImportedPlaylistsForUser(
    String userId, {
    Map<String, String>? allSettings,
  }) async {
    final db = await database;
    final effectiveId = userId.isEmpty ? 'default_user' : userId;
    final isGuest = guestUserIds.contains(effectiveId);

    // Map known account emails or IDs to their effective user ID
    String targetId = effectiveId;
    if (effectiveId == 'john@example.com') targetId = '3';
    if (effectiveId == 'novi@example.com') targetId = '5';
    if (effectiveId == 'john1@example.com') targetId = '6';

    const notDel = '(is_deleted IS NULL OR is_deleted = 0)';
    var playlists = await db.query(
      'imported_playlists',
      where: isGuest
          ? '(user_id = ? OR user_id = ?) AND $notDel'
          : '(user_id = ? OR user_id = ? OR user_id = ?) AND $notDel',
      whereArgs: isGuest
          ? ['default_user', '1']
          : [targetId, 'default_user', '1'],
      orderBy: 'created_at ASC',
    );

    if (playlists.isEmpty && targetId != effectiveId) {
      playlists = await db.query(
        'imported_playlists',
        where: '(user_id = ? OR user_id = ? OR user_id = ?) AND $notDel',
        whereArgs: [effectiveId, 'default_user', '1'],
        orderBy: 'created_at ASC',
      );
    }

    if (playlists.isEmpty &&
        (targetId == '3' || targetId == '5' || targetId == '6')) {
      playlists = await db.query(
        'imported_playlists',
        where:
            '(user_id = ? OR user_id = ? OR user_id = ? OR user_id = ? OR user_id = ?) AND $notDel',
        whereArgs: ['3', '5', '6', 'default_user', '1'],
        orderBy: 'created_at ASC',
      );
    }
    if (playlists.isEmpty && isGuest) {
      playlists = await db.query(
        'imported_playlists',
        where: notDel,
        orderBy: 'created_at ASC',
      );
    }

    final settings = allSettings ?? await getAllSettings();
    final results = <Map<String, dynamic>>[];
    final titleIndexMap = <String, int>{};

    // Filter active playlists without individual DB queries
    final activePlaylists = <Map<String, dynamic>>[];
    for (final playlist in playlists) {
      final storedId = playlist['id'] as String;
      final isDel = (playlist['is_deleted'] as int? ?? 0) == 1;
      if (isDel) continue;

      if (_isPlaylistDeletedFast(storedId, settings)) {
        continue;
      }
      activePlaylists.add(playlist);
    }

    if (activePlaylists.isEmpty) {
      return results;
    }

    final activePlaylistIds = activePlaylists
        .map((p) => p['id'] as String)
        .toList();
    final placeholders = List.filled(activePlaylistIds.length, '?').join(',');

    final songRows = await db.rawQuery('''
      SELECT s.*, ps.playlist_id, ps.position
      FROM imported_songs s
      INNER JOIN imported_playlist_songs ps ON s.id = ps.song_id
      WHERE ps.playlist_id IN ($placeholders) AND (s.is_deleted IS NULL OR s.is_deleted = 0)
      ORDER BY ps.playlist_id, ps.position ASC
    ''', activePlaylistIds);

    final cachedAudioIndex = await getOfflineAudioFileIndex();

    // Group songs by playlist_id
    final songsByPlaylist = <String, List<Map<String, dynamic>>>{};
    for (final row in songRows) {
      final songId = row['id'] as String;
      final songTitle = row['title'] as String? ?? '';
      final songArtist = row['artist'] as String? ?? '';
      final playlistId = row['playlist_id'] as String;

      if (_isSongDeletedFast(songId, songTitle, songArtist, settings)) {
        continue;
      }

      List<String> lyricsList = [];
      final rawLyrics = row['lyrics'] as String?;
      if (rawLyrics != null && rawLyrics.isNotEmpty) {
        if (rawLyrics.trimLeft().startsWith('[')) {
          try {
            final decoded = jsonDecode(rawLyrics);
            if (decoded is List) {
              lyricsList = decoded.map((e) => e.toString()).toList();
            }
          } catch (_) {
            lyricsList = rawLyrics.split('\n');
          }
        } else {
          lyricsList = rawLyrics.split('\n');
        }
      }

      var resolvedAudio = row['audio_url'] as String? ?? '';
      var isPreview = (row['is_preview'] as int? ?? 0) == 1;
      var isYouTubeAudio = (row['is_youtube_audio'] as int? ?? 0) == 1;

      // Auto-heal cached offline audio files if audio_url is empty in the database
      if (resolvedAudio.isEmpty ||
          (!resolvedAudio.startsWith('http') &&
              !resolvedAudio.startsWith('asset') &&
              (!kIsWeb && !File(resolvedAudio).existsSync()))) {
        final cached = cachedAudioIndex[songId];
        if (cached != null) {
          resolvedAudio = cached.path;
          isPreview = false;
          isYouTubeAudio = false;
          unawaited(
            db.update(
              'imported_songs',
              {
                'audio_url': cached.path,
                'is_preview': 0,
                'is_youtube_audio': 0,
              },
              where: 'id = ?',
              whereArgs: [songId],
            ),
          );
        }
      }

      songsByPlaylist.putIfAbsent(playlistId, () => []).add(<String, dynamic>{
        'id': songId,
        'title': songTitle,
        'artist': songArtist,
        'album': row['album'] as String? ?? '',
        'duration_ms': row['duration_ms'] as int? ?? 180000,
        'image_url': row['image_url'] as String? ?? '',
        'audio_url': resolvedAudio,
        'lyrics': lyricsList,
        'genre': row['genre'] as String? ?? 'Spotify',
        'is_preview': isPreview,
        'is_youtube_audio': isYouTubeAudio,
        'youtube_video_id': row['youtube_video_id'] as String? ?? '',
      });
    }

    for (final playlist in activePlaylists) {
      final storedId = playlist['id'] as String;
      final playlistId = logicalPlaylistId(storedId);
      final rawTitle = playlist['title'] as String? ?? '';
      final titleKey = rawTitle.toLowerCase().trim();
      // Only collapse duplicate rows of the same kind. A library import titled
      // "X Radio" is not the Explore radio station "X Radio" even though the
      // titles match, and an offline download snapshot titled like an older
      // library import must stay independently reopenable. Keeping the keys
      // apart prevents the older row from swallowing the other on every reload.
      final kind = isExploreRadioPlaylistId(playlistId)
          ? 'radio'
          : isDownloadSnapshotPlaylistId(playlistId)
          ? 'snapshot'
          : 'library';
      final mergeKey = '$kind|$titleKey';
      final songs = songsByPlaylist[storedId] ?? <Map<String, dynamic>>[];

      List<int>? gradientColors;
      final rawColors = playlist['gradient_colors'] as String?;
      if (rawColors != null && rawColors.isNotEmpty) {
        try {
          final decoded = jsonDecode(rawColors);
          if (decoded is List) {
            gradientColors = decoded.map((e) => (e as num).toInt()).toList();
          }
        } catch (_) {}
      }

      if (titleKey.isNotEmpty && titleIndexMap.containsKey(mergeKey)) {
        final existingIdx = titleIndexMap[mergeKey]!;
        final existingPlaylist = results[existingIdx];
        final existingSongs =
            existingPlaylist['songs'] as List<Map<String, dynamic>>;
        final existingSongIds = existingSongs
            .map((s) => s['id'] as String)
            .toSet();
        for (final s in songs) {
          if (!existingSongIds.contains(s['id'])) {
            existingSongs.add(s);
            existingSongIds.add(s['id'] as String);
          }
        }
        continue;
      }

      final resMap = <String, dynamic>{
        'id': playlistId,
        'user_id': playlist['user_id'] as String,
        'title': rawTitle,
        'subtitle': playlist['subtitle'] as String? ?? 'Imported from Spotify',
        'spotify_url': playlist['spotify_url'] as String?,
        'image_url': playlist['image_url'] as String? ?? '',
        'gradient_colors': gradientColors,
        'created_at': playlist['created_at'] as int,
        'updated_at': playlist['updated_at'] as int? ?? 0,
        'songs': songs,
      };
      if (titleKey.isNotEmpty) {
        titleIndexMap[mergeKey] = results.length;
      }
      results.add(resMap);
    }

    return results;
  }

  /// Fast deletion check for playlists that are already active in the
  /// database (the query has filtered out `is_deleted = 1` rows).
  ///
  /// Mirrors [isPlaylistDeleted]: an explicitly active row can only be hidden
  /// by an ID-based tombstone. Title/artist tombstones must NOT hide it,
  /// otherwise a stale marker from an old deletion (for example
  /// `deleted_playlist_flow g radio_2`) keeps sweeping away playlists that
  /// were deliberately re-imported afterwards, on every app launch.
  static bool _isPlaylistDeletedFast(
    String playlistId,
    Map<String, String> allSettings,
  ) {
    if (allSettings['deleted_playlist_$playlistId'] == 'true') return true;
    final cleanId = playlistId.replaceAll(RegExp(r'-[356]$'), '');
    if (cleanId != playlistId &&
        allSettings['deleted_playlist_$cleanId'] == 'true') {
      return true;
    }
    // Legacy builds stored radio/snapshot delete markers under the unscoped
    // logical id; keep honouring them after the account-scoped id migration.
    final unscopedId = logicalPlaylistId(playlistId);
    if (unscopedId != playlistId) {
      if (allSettings['deleted_playlist_$unscopedId'] == 'true') return true;
      final unscopedClean = unscopedId.replaceAll(RegExp(r'-[356]$'), '');
      if (unscopedClean != unscopedId &&
          allSettings['deleted_playlist_$unscopedClean'] == 'true') {
        return true;
      }
    }
    return false;
  }

  static bool _isSongDeletedFast(
    String songId,
    String title,
    String artist,
    Map<String, String> allSettings,
  ) {
    if (allSettings['deleted_song_$songId'] == 'true') return true;
    if (title.isNotEmpty && artist.isNotEmpty) {
      final key =
          '${title.toLowerCase().trim()}_${artist.toLowerCase().trim()}';
      if (allSettings['deleted_song_$key'] == 'true') return true;
    }
    return false;
  }

  /// Deletes an imported playlist and its track associations.
  /// Preserves all full tracks and audio in SQLite ("sa database hindi ma bubura").
  /// Marks deletion persistently across all user copies so it never resurrects.
  Future<void> deleteImportedPlaylist(
    String playlistId, {
    String? userId,
  }) async {
    final db = await database;
    final callerId = (userId ?? '').isEmpty ? 'default_user' : userId!;
    final callerIsGuest = guestUserIds.contains(callerId);

    final logicalId = logicalPlaylistId(playlistId);
    if (isUserScopedPlaylistId(logicalId)) {
      final storedId = storedPlaylistId(logicalId, callerId);
      final deleted = await _deleteRadioPlaylist(
        db,
        storedId,
        callerId,
        callerIsGuest,
      );
      if (!deleted) return;
      await _markPlaylistTombstoneInCloud(logicalId);
      _syncToWorkspace();
      return;
    }

    final rows = await db.query(
      'imported_playlists',
      columns: ['id', 'user_id', 'title'],
      where: 'id = ?',
      whereArgs: [playlistId],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final owner = rows.first['user_id'] as String;
      final rawTitle = rows.first['title'] as String? ?? '';
      final titleKey = rawTitle.toLowerCase().trim();
      final ownerIsGuest = guestUserIds.contains(owner);
      const allowedSystemAccounts = {
        '3',
        '5',
        '6',
        'john@example.com',
        'novi@example.com',
        'john1@example.com',
      };
      final isCallerAllowed =
          owner == callerId ||
          ownerIsGuest ||
          callerIsGuest ||
          allowedSystemAccounts.contains(callerId) ||
          (allowedSystemAccounts.contains(owner) && callerId.isNotEmpty);

      if (!isCallerAllowed) {
        debugPrint(
          '[LocalDatabase] Refusing to delete playlist owned by $owner',
        );
        return;
      }

      final cleanId = playlistId.replaceAll(RegExp(r'-[356]$'), '');

      // 1. Mark is_deleted = 1 across matching records owned by this user or guest donors.
      // Title matches skip download snapshots so a library import never erases a
      // separate same-titled snapshot.
      await db.update(
        'imported_playlists',
        {'is_deleted': 1, 'updated_at': DateTime.now().millisecondsSinceEpoch},
        where:
            '(id = ? OR id LIKE ? OR (? != \'\' AND LOWER(TRIM(title)) = ? AND id NOT LIKE \'download-%\')) '
            'AND (user_id = ? OR user_id IN (\'default_user\', \'1\'))',
        whereArgs: [playlistId, '$cleanId-%', titleKey, titleKey, owner],
      );

      // 2. Persist deleted settings so that this playlist NEVER resurrects across app restarts
      final deletedAt = DateTime.now().millisecondsSinceEpoch;
      await setSetting('deleted_playlist_$playlistId', 'true');
      await setSetting(playlistDeletedAtKey(playlistId), '$deletedAt');
      await setSetting('deleted_playlist_$cleanId', 'true');
      if (cleanId != playlistId) {
        await setSetting(playlistDeletedAtKey(cleanId), '$deletedAt');
      }
      if (titleKey.isNotEmpty) {
        await setSetting('deleted_playlist_$titleKey', 'true');
        for (final uid in [
          'default_user',
          '1',
          '3',
          '5',
          '6',
          callerId,
          owner,
        ]) {
          if (uid.isNotEmpty) {
            await setSetting('deleted_playlist_${titleKey}_$uid', 'true');
          }
        }

        final artistName = extractArtistNameFromPlaylist(rawTitle);
        if (artistName.isNotEmpty) {
          final artistKey = artistName.toLowerCase().trim();
          await setSetting('deleted_artist_playlist_$artistKey', 'true');
          for (final uid in [
            'default_user',
            '1',
            '3',
            '5',
            '6',
            callerId,
            owner,
          ]) {
            if (uid.isNotEmpty) {
              await setSetting(
                'deleted_artist_playlist_${artistKey}_$uid',
                'true',
              );
            }
          }
        }
      }

      // 3. Delete from active imported_playlists owned by this user or guest donors
      final matchingIds = await db.query(
        'imported_playlists',
        columns: ['id'],
        where:
            '(id = ? OR id LIKE ? OR (? != \'\' AND LOWER(TRIM(title)) = ? AND id NOT LIKE \'download-%\')) '
            'AND (user_id = ? OR user_id IN (\'default_user\', \'1\'))',
        whereArgs: [playlistId, '$cleanId-%', titleKey, titleKey, owner],
      );
      await db.delete(
        'imported_playlists',
        where:
            '(id = ? OR id LIKE ? OR (? != \'\' AND LOWER(TRIM(title)) = ? AND id NOT LIKE \'download-%\')) '
            'AND (user_id = ? OR user_id IN (\'default_user\', \'1\'))',
        whereArgs: [playlistId, '$cleanId-%', titleKey, titleKey, owner],
      );

      final idsToClear = <String>{
        playlistId,
        for (final r in matchingIds)
          if ((r['id'] as String?)?.isNotEmpty == true) r['id'] as String,
      };
      for (final targetId in idsToClear) {
        await db.delete(
          'imported_playlist_songs',
          where: 'playlist_id = ?',
          whereArgs: [targetId],
        );
      }
    } else {
      final cleanId = playlistId.replaceAll(RegExp(r'-[356]$'), '');
      final deletedAt = DateTime.now().millisecondsSinceEpoch;
      await setSetting('deleted_playlist_$playlistId', 'true');
      await setSetting(playlistDeletedAtKey(playlistId), '$deletedAt');
      await setSetting('deleted_playlist_$cleanId', 'true');
      if (cleanId != playlistId) {
        await setSetting(playlistDeletedAtKey(cleanId), '$deletedAt');
      }
      await db.delete(
        'imported_playlists',
        where: 'id = ? OR id LIKE ?',
        whereArgs: [playlistId, '$cleanId-%'],
      );
      await db.delete(
        'imported_playlist_songs',
        where: 'playlist_id = ? OR playlist_id LIKE ?',
        whereArgs: [playlistId, '$cleanId-%'],
      );
    }

    await _markPlaylistTombstoneInCloud(playlistId);
    _syncToWorkspace();
  }

  /// Deletes one account's stored copy of a shared radio playlist. Other
  /// accounts on the same device keep their own copy and markers.
  Future<bool> _deleteRadioPlaylist(
    Database db,
    String storedId,
    String callerId,
    bool callerIsGuest,
  ) async {
    final rows = await db.query(
      'imported_playlists',
      columns: ['id', 'user_id'],
      where: 'id = ?',
      whereArgs: [storedId],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final owner = rows.first['user_id'] as String? ?? '';
      final ownerIsGuest = guestUserIds.contains(owner);
      if (owner != callerId && !ownerIsGuest && !callerIsGuest) {
        debugPrint(
          '[LocalDatabase] Refusing to delete playlist owned by $owner',
        );
        return false;
      }
    }
    await setSetting('deleted_playlist_$storedId', 'true');
    await setSetting(
      playlistDeletedAtKey(storedId),
      '${DateTime.now().millisecondsSinceEpoch}',
    );
    await db.delete(
      'imported_playlists',
      where: 'id = ?',
      whereArgs: [storedId],
    );
    await db.delete(
      'imported_playlist_songs',
      where: 'playlist_id = ?',
      whereArgs: [storedId],
    );
    return true;
  }

  /// Soft-deletes a playlist so it is hidden from the dashboard and library.
  Future<void> markImportedPlaylistDeleted(
    String playlistId, {
    String? userId,
  }) => deleteImportedPlaylist(playlistId, userId: userId);

  /// Deletes an imported song association from a playlist.
  Future<void> deleteImportedSongFromPlaylist({
    required String playlistId,
    required String songId,
    String? userId,
  }) async {
    final db = await database;
    final storedId = storedPlaylistId(playlistId, userId);
    await db.delete(
      'imported_playlist_songs',
      where: 'playlist_id = ? AND song_id = ?',
      whereArgs: [storedId, songId],
    );
    final updated = await db.update(
      'imported_playlists',
      {'updated_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [storedId],
    );
    await _syncToWorkspace();
    if (updated > 0 && (userId ?? '').isNotEmpty) {
      await resyncImportedPlaylistToCloud(id: storedId, userId: userId!);
    }
  }

  /// Soft-deletes an imported song so that it never appears on the dashboard or library,
  /// while keeping the song row and downloaded full tracks safe in the database ("sa database hindi ma bubura").
  Future<void> markImportedSongDeleted(String songId) async {
    final db = await database;
    try {
      final rows = await db.query(
        'imported_songs',
        columns: ['id', 'title', 'artist'],
        where: 'id = ?',
        whereArgs: [songId],
        limit: 1,
      );
      String? title;
      String? artist;
      if (rows.isNotEmpty) {
        title = rows.first['title'] as String?;
        artist = rows.first['artist'] as String?;
      }

      await db.update(
        'imported_songs',
        {'is_deleted': 1, 'updated_at': DateTime.now().millisecondsSinceEpoch},
        where: 'id = ?',
        whereArgs: [songId],
      );

      await db.delete(
        'imported_playlist_songs',
        where: 'song_id = ?',
        whereArgs: [songId],
      );

      await setSetting('deleted_song_$songId', 'true');
      if (title != null && artist != null) {
        final key =
            '${title.toLowerCase().trim()}_${artist.toLowerCase().trim()}';
        await setSetting('deleted_song_$key', 'true');
      }
      _syncToWorkspace();
    } catch (e) {
      debugPrint('[LocalDatabase] markImportedSongDeleted error: $e');
    }
  }

  /// Backward-compatible alias for [markImportedSongDeleted].
  Future<void> deleteImportedSongCompletely(String songId) async {
    await markImportedSongDeleted(songId);
  }

  /// Deletes every row in the songs tables (`imported_songs` and the
  /// `imported_playlist_songs` links) and their cached audio files, leaving
  /// accounts, playlists and settings untouched. Returns the removed song ids.
  Future<List<String>> clearImportedSongs() async {
    final db = await database;
    final ids = <String>{};
    for (final entry in const [
      ('imported_playlist_songs', 'song_id'),
      ('imported_songs', 'id'),
    ]) {
      final rows = await db.query(entry.$1, columns: [entry.$2]);
      for (final row in rows) {
        final id = (row[entry.$2] as String? ?? '').trim();
        if (id.isNotEmpty) ids.add(id);
      }
      await db.delete(entry.$1);
    }
    // Reset playlist timestamps so a subsequent cloud reconcile cannot treat
    // these newly-emptied local rows as newer than Firestore and push tracks:[].
    await db.update('imported_playlists', {'updated_at': 0});
    for (final id in ids) {
      await _deleteCachedAudioFile(id);
    }
    _syncToWorkspace();
    return ids.toList();
  }

  /// Retrieves a single imported song from SQLite by [id].
  Future<Map<String, dynamic>?> getImportedSong(String id) async {
    final db = await database;
    try {
      final rows = await db.query(
        'imported_songs',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      return Map<String, dynamic>.from(rows.first);
    } catch (_) {
      return null;
    }
  }

  /// Returns all imported songs that have been located as full tracks.
  /// Preserves user tracks even if their parent playlist was deleted.
  Future<List<Map<String, dynamic>>> getSavedFullTrackSongs() async {
    final db = await database;
    try {
      final rows = await db.query(
        'imported_songs',
        where:
            "is_preview = 0 AND audio_url IS NOT NULL AND audio_url != '' AND audio_url NOT LIKE '%apple.com%' AND audio_url NOT LIKE '%itunes%'",
        orderBy: 'updated_at DESC',
      );
      return rows.map((r) => Map<String, dynamic>.from(r)).toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> cleanOrphanImportedSongs([Database? databaseInstance]) async {
    try {
      final db = databaseInstance ?? await database;
      final orphanRows = await db.rawQuery('''
        SELECT id, audio_url, is_preview FROM imported_songs
        WHERE id NOT IN (SELECT DISTINCT song_id FROM imported_playlist_songs)
      ''');
      for (final row in orphanRows) {
        final sid = row['id'] as String?;
        if (sid == null) continue;
        final isPreview = (row['is_preview'] as int? ?? 0) == 1;
        final audioUrl = (row['audio_url'] as String? ?? '').trim();
        // NEVER delete songs that were located as full tracks:
        final isLocatedFullTrack =
            !isPreview &&
            audioUrl.isNotEmpty &&
            !audioUrl.contains('apple.com') &&
            !audioUrl.contains('itunes');
        if (!isLocatedFullTrack) {
          await db.delete('imported_songs', where: 'id = ?', whereArgs: [sid]);
          await _deleteCachedAudioFile(sid);
        }
      }
    } catch (_) {}
  }

  /// Bumped whenever files in the offline audio cache are added or removed.
  ///
  /// The Settings screen listens to this so its cache counter updates after an
  /// import finishes or a track is downloaded for offline playback.
  static final ValueNotifier<int> audioCacheRevision = ValueNotifier<int>(0);

  static void notifyAudioCacheChanged() {
    audioCacheRevision.value++;
  }

  static List<Directory>? _offlineDirsMemo;

  static Future<List<Directory>> getOfflineCandidateDirs() async {
    if (kIsWeb) return const [];
    if (_offlineDirsMemo != null) return _offlineDirsMemo!;
    final dirs = <Directory>[];
    if (!kIsWeb && Platform.isAndroid) {
      dirs.add(
        Directory(
          '/data/user/0/com.example.music/app_flutter/offline_downloads',
        ),
      );
      dirs.add(
        Directory('/data/user/0/com.example.music/files/offline_downloads'),
      );
      dirs.add(
        Directory('/data/data/com.example.music/files/offline_downloads'),
      );
      dirs.add(
        Directory('/data/user/0/com.example.music/cache/streaming_cache'),
      );
      dirs.add(Directory('/data/user/0/com.example.music/files/offline_audio'));
      dirs.add(Directory('/data/user/0/com.example.music/files'));
      dirs.add(
        Directory('/data/user/0/com.example.music/app_flutter/offline_audio'),
      );
      dirs.add(Directory('/data/user/0/com.example.music/app_flutter'));
      dirs.add(Directory('/data/data/com.example.music/files/offline_audio'));
      dirs.add(Directory('/data/data/com.example.music/files'));
    }
    try {
      final docs = await getApplicationDocumentsDirectory();
      dirs.add(Directory(path.join(docs.path, 'offline_downloads')));
      dirs.add(Directory(path.join(docs.path, 'offline_audio')));
      dirs.add(docs);
    } catch (_) {}
    try {
      final supp = await getApplicationSupportDirectory();
      dirs.add(Directory(path.join(supp.path, 'offline_downloads')));
      dirs.add(Directory(path.join(supp.path, 'offline_audio')));
      dirs.add(supp);
    } catch (_) {}
    try {
      final temp = await getTemporaryDirectory();
      dirs.add(Directory(path.join(temp.path, 'streaming_cache')));
      dirs.add(Directory(path.join(temp.path, 'offline_audio')));
      dirs.add(temp);
    } catch (_) {}
    dirs.add(
      Directory(path.join(Directory.systemTemp.path, 'pulse_streaming_cache')),
    );
    dirs.add(
      Directory(path.join(Directory.systemTemp.path, 'pulse_music_offline')),
    );
    dirs.add(
      Directory(path.join(Directory.systemTemp.path, 'pulse_music_downloads')),
    );
    _offlineDirsMemo = dirs;
    return dirs;
  }

  /// Directories that contain *only* temporary cached streaming audio/artwork files.
  ///
  /// Permanent offline downloads (`offline_downloads`) are intentionally excluded
  /// so that clearing cache will NEVER delete songs the user downloaded for offline use.
  static Future<List<Directory>> getLocalAudioCacheDirs() async {
    final dirs = await getOfflineCandidateDirs();
    final byPath = <String, Directory>{};
    for (final dir in dirs) {
      final normalized = path.normalize(path.absolute(dir.path));
      final name = path.basename(normalized);
      final isTempOrCache =
          normalized.contains('${path.separator}cache${path.separator}') ||
          normalized.contains('${path.separator}temp${path.separator}') ||
          normalized.toLowerCase().contains('temp');
      if (name != 'streaming_cache' &&
          name != 'pulse_streaming_cache' &&
          name != 'pulse_music_offline' &&
          !(name == 'offline_audio' && isTempOrCache)) {
        continue;
      }
      var cacheKey = normalized;
      try {
        if (await dir.exists()) {
          cacheKey = path.normalize(await dir.resolveSymbolicLinks());
        }
      } catch (_) {}
      byPath.putIfAbsent(cacheKey, () => dir);
    }
    if (!kIsWeb) {
      final legacy = Directory(
        path.join(Directory.systemTemp.path, 'pulse_streaming_cache'),
      );
      var cacheKey = path.normalize(path.absolute(legacy.path));
      try {
        if (await legacy.exists()) {
          cacheKey = path.normalize(await legacy.resolveSymbolicLinks());
        }
      } catch (_) {}
      byPath.putIfAbsent(cacheKey, () => legacy);
    }
    return byPath.values.toList(growable: false);
  }

  /// Directories that hold permanent offline downloads.
  ///
  /// These are the songs the user saved for offline use: they must survive
  /// "Clear Audio Cache" and OS cache sweeps, so only persistent app storage is
  /// listed here. Temporary `offline_audio` copies are deliberately excluded —
  /// [getLocalAudioCacheDirs] owns those.
  static List<Directory>? _downloadDirsMemo;

  static Future<List<Directory>> getLocalAudioDownloadDirs() async {
    if (kIsWeb) return const [];
    final memo = _downloadDirsMemo;
    if (memo != null) return memo;
    final dirs = <Directory>[];
    final seen = <String>{};
    void add(Directory dir) {
      final key = path.normalize(path.absolute(dir.path)).toLowerCase();
      if (seen.add(key)) dirs.add(dir);
    }

    if (!kIsWeb && Platform.isAndroid) {
      add(
        Directory(
          '/data/user/0/com.example.music/app_flutter/offline_downloads',
        ),
      );
      add(Directory('/data/user/0/com.example.music/files/offline_downloads'));
      add(Directory('/data/data/com.example.music/files/offline_downloads'));
      add(Directory('/data/user/0/com.example.music/files/offline_audio'));
      add(Directory('/data/data/com.example.music/files/offline_audio'));
      add(
        Directory('/data/user/0/com.example.music/app_flutter/offline_audio'),
      );
    }
    try {
      final docs = await getApplicationDocumentsDirectory();
      add(Directory(path.join(docs.path, 'offline_downloads')));
      add(Directory(path.join(docs.path, 'offline_audio')));
    } catch (_) {}
    try {
      final supp = await getApplicationSupportDirectory();
      add(Directory(path.join(supp.path, 'offline_downloads')));
      add(Directory(path.join(supp.path, 'offline_audio')));
    } catch (_) {}
    add(
      Directory(path.join(Directory.systemTemp.path, 'pulse_music_downloads')),
    );
    _downloadDirsMemo = dirs;
    return dirs;
  }

  /// Total bytes currently used by the temporary playback cache and its cached
  /// artwork.
  ///
  /// This is what "Clear Playback Cache" frees; it deliberately excludes
  /// permanent downloads. Use [getLocalAudioStorageUsage] for the full local
  /// footprint. [dirs] is injectable for tests; production callers use the
  /// resolved offline cache directories.
  static Future<int> getLocalAudioCacheSizeBytes({
    List<Directory>? dirs,
  }) async {
    if (kIsWeb) {
      try {
        return await webStreamingAudioStore.sizeBytes();
      } catch (_) {
        return 0;
      }
    }
    return _sumDirectoryBytes(dirs ?? await getLocalAudioCacheDirs());
  }

  /// Test hook that makes the Settings storage card deterministic in widget
  /// tests. Production builds never set it.
  @visibleForTesting
  static Future<LocalAudioStorageUsage> Function()? debugStorageUsageOverride;

  /// Total bytes of audio kept on this device, split into permanent downloads
  /// and the temporary playback cache.
  ///
  /// Settings headlines [LocalAudioStorageUsage.cacheBytes] — the cache built
  /// up by playing music — and lists the downloads on their own line, so
  /// downloaded songs are never counted as playback cache. [downloadDirs] and
  /// [cacheDirs] are injectable for tests.
  static Future<LocalAudioStorageUsage> getLocalAudioStorageUsage({
    List<Directory>? downloadDirs,
    List<Directory>? cacheDirs,
  }) async {
    final override = debugStorageUsageOverride;
    if (override != null) return override();
    if (kIsWeb) {
      var downloads = 0;
      var cache = 0;
      try {
        downloads = await webAudioStore.sizeBytes();
      } catch (_) {}
      try {
        cache = await webStreamingAudioStore.sizeBytes();
      } catch (_) {}
      return LocalAudioStorageUsage(
        downloadBytes: downloads,
        cacheBytes: cache,
      );
    }
    // One shared `seen` set keeps a path that appears in both lists from being
    // counted twice.
    final seen = <String>{};
    final downloadBytes = await _sumDirectoryBytes(
      downloadDirs ?? await getLocalAudioDownloadDirs(),
      seen: seen,
    );
    final cacheBytes = await _sumDirectoryBytes(
      cacheDirs ?? await getLocalAudioCacheDirs(),
      seen: seen,
    );
    return LocalAudioStorageUsage(
      downloadBytes: downloadBytes,
      cacheBytes: cacheBytes,
    );
  }

  static Future<int> _sumDirectoryBytes(
    Iterable<Directory> dirs, {
    Set<String>? seen,
  }) async {
    var total = 0;
    final visited = seen ?? <String>{};
    for (final dir in dirs) {
      try {
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is! File) continue;
          final normalized = path.normalize(path.absolute(entity.path));
          if (!visited.add(normalized)) continue;
          try {
            total += await entity.length();
          } catch (_) {}
        }
      } catch (_) {}
    }
    return total;
  }

  /// Deletes every cached audio/artwork file and returns the freed byte count.
  ///
  /// Permanent offline downloads (`offline_downloads`) are untouched: only temporary
  /// streaming cache is removed. [dirs] is injectable for tests.
  static Future<int> clearLocalAudioCache({List<Directory>? dirs}) async {
    if (kIsWeb) {
      try {
        final store = webStreamingAudioStore;
        final size = await store.sizeBytes();
        await store.clear();
        notifyAudioCacheChanged();
        return size;
      } catch (_) {
        notifyAudioCacheChanged();
        return 0;
      }
    }
    var freedBytes = 0;
    final seen = <String>{};
    final toDelete = <File>[];
    for (final dir in dirs ?? await getLocalAudioCacheDirs()) {
      try {
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is! File) continue;
          final normalized = path.normalize(path.absolute(entity.path));
          if (seen.add(normalized)) toDelete.add(entity);
        }
      } catch (_) {}
    }
    for (final file in toDelete) {
      try {
        final length = await file.length();
        await file.delete();
        freedBytes += length;
      } catch (_) {}
    }
    if (dirs == null) {
      // Keep permanent offline downloads intact, only reset references that
      // pointed to deleted temporary streaming cache files.
      try {
        final db = await LocalDatabase.instance.database;
        await db.update(
          'imported_songs',
          {'audio_url': ''},
          where: 'audio_url LIKE ? OR audio_url LIKE ? OR audio_url LIKE ?',
          whereArgs: [
            '%streaming_cache%',
            '%pulse_streaming_cache%',
            '%pulse_music_offline%',
          ],
        );
      } catch (_) {}
    }
    notifyAudioCacheChanged();
    return freedBytes;
  }

  /// Deletes the oldest temporary playback cache files until the cache fits
  /// inside [limitBytes].
  ///
  /// Files are evicted by last-modified time (least recently cached first) and
  /// [protectedSongIds] is checked again before each deletion.
  /// Permanent offline downloads are untouched. Returns the freed bytes.
  static Future<int> enforceLocalAudioCacheLimit({
    required int limitBytes,
    String? protectSongId,
    Iterable<String?> Function()? protectedSongIds,
    List<Directory>? dirs,
  }) async {
    if (kIsWeb || limitBytes <= 0) return 0;
    final protected = (protectSongId ?? '').trim();
    final files = <({File file, int size, DateTime modified})>[];
    var total = 0;
    final seen = <String>{};
    for (final dir in dirs ?? await getLocalAudioCacheDirs()) {
      try {
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is! File) continue;
          final normalized = path.normalize(path.absolute(entity.path));
          if (!seen.add(normalized)) continue;
          final name = path.basename(normalized);
          // Skip files mid-download. Count protected files toward the cache
          // limit, but exclude them from eviction below.
          if (name.endsWith('.tmp')) continue;
          try {
            final stat = await entity.stat();
            total += stat.size;
            files.add((
              file: entity,
              size: stat.size,
              modified: stat.modified,
            ));
          } catch (_) {}
        }
      } catch (_) {}
    }
    if (total <= limitBytes) return 0;
    files.sort((a, b) => a.modified.compareTo(b.modified));
    var freedBytes = 0;
    final deletedPaths = <String>[];
    for (final entry in files) {
      if (total - freedBytes <= limitBytes) break;
      final name = path.basename(entry.file.path);
      if (protected.isNotEmpty && name.startsWith('$protected.')) continue;
      if (protectedSongIds?.call().any(
            (id) => id != null && id.isNotEmpty && name.startsWith('$id.'),
          ) ??
          false) {
        continue;
      }
      try {
        await entry.file.delete();
        freedBytes += entry.size;
        deletedPaths.add(entry.file.path);
      } catch (_) {}
    }
    if (freedBytes > 0) {
      if (dirs == null) {
        // Drop database references that pointed at evicted cache audio.
        try {
          final db = await LocalDatabase.instance.database;
          for (final deletedPath in deletedPaths) {
            await db.update(
              'imported_songs',
              {'audio_url': ''},
              where: 'audio_url = ?',
              whereArgs: [deletedPath],
            );
          }
        } catch (_) {}
      }
      notifyAudioCacheChanged();
    }
    return freedBytes;
  }

  /// Automatically inspects unlinked imported songs and links any full-length
  /// audio files already cached on disk (>= 1.6MB).
  Future<void> autoHealCachedImportedSongs() async {
    if (kIsWeb) return;
    try {
      final db = _database;
      if (db == null) return;
      final rows = await db.query(
        'imported_songs',
        columns: ['id', 'audio_url', 'is_preview'],
        where: "audio_url IS NULL OR audio_url = '' OR is_preview = 1",
      );
      for (final r in rows) {
        final songId = r['id']?.toString() ?? '';
        if (songId.isEmpty) continue;
        final cached = await findCachedAudioFile(songId);
        if (cached != null &&
            await cached.exists() &&
            await cached.length() >= 1600000) {
          await db.update(
            'imported_songs',
            {'audio_url': cached.path, 'is_preview': 0, 'is_youtube_audio': 0},
            where: 'id = ?',
            whereArgs: [songId],
          );
        }
      }
    } catch (_) {}
  }

  static final Map<String, File?> _cachedAudioFileMemo = {};
  static Map<String, File>? _cachedAudioIndex;
  static DateTime? _lastIndexScan;

  static void invalidateCachedAudioFileMemo([String? songId]) {
    if (songId != null) {
      _cachedAudioFileMemo.remove(songId);
      _cachedAudioIndex?.remove(songId);
    } else {
      _cachedAudioFileMemo.clear();
      _cachedAudioIndex = null;
    }
  }

  static Future<Map<String, File>> getOfflineAudioFileIndex({
    bool forceRefresh = false,
  }) async {
    if (kIsWeb) return {};
    final now = DateTime.now();
    if (!forceRefresh &&
        _cachedAudioIndex != null &&
        _lastIndexScan != null &&
        now.difference(_lastIndexScan!).inSeconds < 15) {
      return _cachedAudioIndex!;
    }
    final index = <String, File>{};
    final dirs = await getOfflineCandidateDirs();
    for (final dir in dirs) {
      try {
        if (!await dir.exists()) continue;
        final entities = dir.listSync();
        for (final entity in entities) {
          if (entity is File) {
            final name = path.basenameWithoutExtension(entity.path);
            final ext = path.extension(entity.path).toLowerCase();
            if (const [
              '.m4a',
              '.mp3',
              '.mp4',
              '.aac',
              '.wav',
              '.ogg',
              '.webm',
              '.opus',
              '.flac',
            ].contains(ext)) {
              if (entity.lengthSync() >= 1600000) {
                index[name] = entity;
                _cachedAudioFileMemo[name] = entity;
              }
            }
          }
        }
      } catch (_) {}
    }
    _cachedAudioIndex = index;
    _lastIndexScan = now;
    return index;
  }

  static Future<File?> findCachedAudioFile(String songId) async {
    if (kIsWeb) return null;
    if (_cachedAudioFileMemo.containsKey(songId)) {
      final f = _cachedAudioFileMemo[songId];
      if (f == null) return null;
      if (await f.exists() && await f.length() >= 1600000) return f;
      _cachedAudioFileMemo.remove(songId);
    }
    final index = await getOfflineAudioFileIndex();
    final f = index[songId];
    _cachedAudioFileMemo[songId] = f;
    return f;
  }

  Future<void> _deleteCachedAudioFile(String songId) async {
    if (kIsWeb) return;
    invalidateCachedAudioFileMemo(songId);
    var deleted = false;
    try {
      final dirs = await getOfflineCandidateDirs();
      for (final dir in dirs) {
        if (await dir.exists()) {
          for (final ext in const [
            '.mp3',
            '.m4a',
            '.mp4',
            '.aac',
            '.wav',
            '.ogg',
            '.webm',
            '.opus',
            '.flac',
            '',
          ]) {
            final f = File(path.join(dir.path, '$songId$ext'));
            if (await f.exists()) {
              try {
                await f.delete();
                deleted = true;
              } catch (_) {}
            }
          }
        }
      }
    } catch (_) {}
    if (deleted) notifyAudioCacheChanged();
  }

  /// Reassigns anonymous playlists created during the anonymous session
  /// to the newly signed-in user so that all imported Spotify playlists
  /// appear under their account immediately and survive restarts.
  Future<void> claimAnonymousPlaylists(String newUserId) async {
    if (newUserId.isEmpty || guestUserIds.contains(newUserId)) return;
    final db = await database;

    await db.update(
      'imported_playlists',
      {'user_id': newUserId},
      where: 'user_id = ? OR user_id = ?',
      whereArgs: ['1', 'default_user'],
    );
    await _syncToWorkspace();
  }

  /// Writes one playlist document to Firestore's account-scoped collection and
  /// awaits it, returning a [CloudSyncOutcome] the UI can act on.
  ///
  /// The document is keyed by the signed-in Firebase UID (desktop keeps a
  /// device-local SQLite account, so the local id may differ). Returns
  /// [CloudSyncOutcome.localOnly] (no write) when Firebase is missing or no one
  /// is signed in — local-only accounts never appear cloud-saved.
  /// Test seam: replaces the Firestore playlist write so song-removal resync
  /// can be verified without Firebase.
  @visibleForTesting
  static Future<CloudSyncOutcome> Function(
    String playlistId,
    List<Map<String, dynamic>> songs,
  )?
  debugWritePlaylistOverride;

  Future<CloudSyncOutcome> _writeImportedPlaylistToFirestore({
    required String playlistId,
    required String title,
    String? subtitle,
    String? spotifyUrl,
    String? imageUrl,
    List<int>? gradientColors,
    required List<Map<String, dynamic>> songs,
    int? createdAt,
    int? updatedAt,
    bool isDeleted = false,
    String? expectedUid,
    int? expectedSessionEpoch,
    int? outboxGeneration,
  }) async {
    final override = debugWritePlaylistOverride;
    if (override != null) {
      return override(logicalPlaylistId(playlistId), songs);
    }
    final firestore = _firestore;
    final auth = _auth;
    if (firestore == null || auth == null) {
      return const CloudSyncOutcome.localOnly();
    }
    final user = auth.currentUser;
    if (user == null) return const CloudSyncOutcome.localOnly();
    bool sessionStillMatches() {
      final live = auth.currentUser;
      if (live == null || live.uid != user.uid) return false;
      if (expectedUid != null && live.uid != expectedUid) return false;
      if (expectedSessionEpoch != null &&
          AuthService.instance.sessionEpoch != expectedSessionEpoch) {
        return false;
      }
      return true;
    }
    if (!sessionStillMatches()) {
      return const CloudSyncOutcome.localOnly();
    }
    if (!await AuthService.instance.matchesCurrentFirebaseSession(
      user.uid,
      user.email,
    )) {
      debugPrint(
        '[LocalDatabase] Firebase session email does not match the signed-in '
        'account; skipping playlist cloud write.',
      );
      return const CloudSyncOutcome.localOnly();
    }
    if (!sessionStillMatches()) {
      return const CloudSyncOutcome.localOnly();
    }

    final now = updatedAt ?? DateTime.now().millisecondsSinceEpoch;
    final docId = logicalPlaylistId(playlistId);
    try {
      final ref = firestore
          .collection('users')
          .doc(user.uid)
          .collection('imported_playlists')
          .doc(docId);
      final payload = {
        'id': docId,
        'title': title,
        'subtitle': subtitle ?? 'Imported from Spotify',
        'spotify_url': spotifyUrl,
        'image_url': imageUrl ?? '',
        'gradient_colors': gradientColors ?? const <int>[],
        'is_deleted': isDeleted,
        'created_at': createdAt ?? now,
        'updated_at': now,
        'tracks': songs
            .map(
              (s) => {
                'id': s['id'],
                'title': s['title'],
                'artist': s['artist'],
                'album': s['album'],
                'duration_ms': s['duration_ms'],
                'image_url': s['image_url'],
                'audio_url': s['audio_url'],
                'lyrics': s['lyrics'],
                'genre': s['genre'],
                'is_preview': s['is_preview'],
                'is_youtube_audio': s['is_youtube_audio'],
                'youtube_video_id': s['youtube_video_id'],
                'is_explicit': s['is_explicit'],
              },
            )
            .toList(),
      };
      if (isPlaylistPayloadOversized(payload)) {
        debugPrint(
          '[LocalDatabase] skipping oversized playlist $docId '
          '(exceeds safe Firestore document size)',
        );
        return const CloudSyncOutcome.localOnly();
      }
      // Newest wins: a queued offline write must not overwrite a newer cloud
      // copy (or cloud tombstone) written by another device.
      final outcome = await firestore
          .runTransaction<String>((tx) async {
            if (!sessionStillMatches()) {
              return 'account_changed';
            }
            final snap = await tx.get(ref);
            if (snap.exists) {
              final data = snap.data();
              final remoteUpdated = _timestampMillis(data?['updated_at']);
              final remoteDeleted = data?['is_deleted'] == true;
              if ((!remoteDeleted && remoteUpdated > now) ||
                  (remoteDeleted && remoteUpdated >= now)) {
                return 'superseded';
              }
            }
            tx.set(ref, payload, SetOptions(merge: true));
            return 'written';
          })
          .timeout(const Duration(seconds: 20));
      if (outcome == 'account_changed') {
        return const CloudSyncOutcome.localOnly();
      }
      try {
        await removeSyncOutboxEntry(
          uid: user.uid,
          kind: syncOutboxKindPlaylist,
          docId: docId,
          updatedAt: outboxGeneration == null ? now : null,
          generation: outboxGeneration,
        );
      } catch (_) {}
      if (outcome == 'superseded') {
        debugPrint(
          '[LocalDatabase] cloud copy of $docId is newer; skipped stale write',
        );
      }
      return const CloudSyncOutcome.synced();
    } catch (e) {
      debugPrint('[LocalDatabase] Firestore playlist sync failed: $e');
      if (outboxGeneration == null && sessionStillMatches()) {
        try {
          await enqueueSyncOutbox(
            uid: user.uid,
            kind: syncOutboxKindPlaylist,
            docId: docId,
            updatedAt: now,
          );
        } catch (_) {}
      }
      return CloudSyncOutcome.pending(e);
    }
  }

  static const _pendingTombstonePrefix = 'pending_tombstone_';

  static const syncOutboxKindPlaylist = 'playlist';
  static const syncOutboxKindTombstone = 'tombstone';
  static const syncOutboxKindRadio = 'radio';
  static const _outboxBaseDelaySeconds = 30;
  static const _outboxMaxDelaySeconds = 300;
  static const int _maxPlaylistDocBytes = 950 * 1024;

  @visibleForTesting
  static bool isPlaylistPayloadOversized(Map<String, dynamic> payload) =>
      utf8.encode(jsonEncode(payload)).length > _maxPlaylistDocBytes;

  @visibleForTesting
  static String pendingTombstoneKey(String uid, String docId) =>
      '$_pendingTombstonePrefix${uid}_$docId';

  /// Test seam: replaces the Firestore tombstone write so offline/retry logic
  /// can be exercised without Firebase.
  @visibleForTesting
  static Future<bool> Function(String uid, String docId, int updatedAt)?
  debugWriteTombstoneOverride;

  /// Test seam: stands in for `FirebaseAuth.currentUser` in tombstone tests.
  @visibleForTesting
  static ({String uid, String? email})? debugCloudSessionOverride;

  ({String uid, String? email})? _currentCloudIdentity() {
    final override = debugCloudSessionOverride;
    if (override != null) return override;
    final user = _auth?.currentUser;
    if (user == null) return null;
    return (uid: user.uid, email: user.email);
  }

  static int _timestampMillis(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is Timestamp) return value.millisecondsSinceEpoch;
    return 0;
  }

  Future<bool> _writeTombstoneToCloud(
    String uid,
    String docId,
    int updatedAt,
  ) async {
    final override = debugWriteTombstoneOverride;
    if (override != null) return override(uid, docId, updatedAt);
    final firestore = _firestore;
    final auth = _auth;
    if (firestore == null || auth == null) return false;
    final user = auth.currentUser;
    if (user == null || user.uid != uid) return false;
    final ref = firestore
        .collection('users')
        .doc(uid)
        .collection('imported_playlists')
        .doc(docId);
    return firestore
        .runTransaction<bool>((tx) async {
          final snap = await tx.get(ref);
          if (snap.exists) {
            final data = snap.data();
            final remoteUpdated = _timestampMillis(data?['updated_at']);
            final remoteDeleted = data?['is_deleted'] == true;
            // Never overwrite a strictly newer live re-import or regress a newer
            // (or equal) tombstone. Returning true lets the caller clear the
            // superseded pending queue entry.
            if ((!remoteDeleted && remoteUpdated > updatedAt) ||
                (remoteDeleted && remoteUpdated >= updatedAt)) {
              return true;
            }
          }
          tx.set(ref, {
            'id': docId,
            'is_deleted': true,
            'updated_at': updatedAt,
          }, SetOptions(merge: true));
          return true;
        })
        .timeout(const Duration(seconds: 20));
  }

  /// Queues a cloud write that failed so it is retried with backoff.
  /// Returns the immutable generation assigned to the queued revision.
  Future<int> enqueueSyncOutbox({
    required String uid,
    required String kind,
    required String docId,
    String? payload,
    required int updatedAt,
  }) async {
    final db = await database;
    final generation = await db.transaction<int>((txn) async {
      final existing = await txn.query(
        'sync_outbox',
        columns: ['updated_at', 'generation'],
        where: 'uid = ? AND kind = ? AND doc_id = ?',
        whereArgs: [uid, kind, docId],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        final queuedUpdatedAt = existing.first['updated_at'] as int? ?? 0;
        final queuedGeneration = existing.first['generation'] as int? ?? 0;
        // An older failure must never replace a newer queued payload.
        if (updatedAt < queuedUpdatedAt) return queuedGeneration;
        final nextGeneration = queuedGeneration + 1;
        await txn.update(
          'sync_outbox',
          {
            'payload': payload,
            'updated_at': updatedAt,
            'attempts': 0,
            'next_retry_at': 0,
            'generation': nextGeneration,
          },
          where: 'uid = ? AND kind = ? AND doc_id = ?',
          whereArgs: [uid, kind, docId],
        );
        return nextGeneration;
      }
      await txn.insert('sync_outbox', {
        'uid': uid,
        'kind': kind,
        'doc_id': docId,
        'payload': payload,
        'updated_at': updatedAt,
        'attempts': 0,
        'next_retry_at': 0,
        'generation': 1,
      });
      return 1;
    });
    await syncWebDatabase(db, table: 'sync_outbox');
    return generation;
  }

  /// Removes a queued outbox row. Prefer [generation] (or [updatedAt] for
  /// direct writes) so an older in-flight attempt cannot clear a newer row.
  Future<void> removeSyncOutboxEntry({
    required String uid,
    required String kind,
    required String docId,
    int? updatedAt,
    int? generation,
  }) async {
    final db = await database;
    final String where;
    final List<Object?> whereArgs;
    if (generation != null) {
      where = 'uid = ? AND kind = ? AND doc_id = ? AND generation = ?';
      whereArgs = [uid, kind, docId, generation];
    } else if (updatedAt != null) {
      where = 'uid = ? AND kind = ? AND doc_id = ? AND updated_at = ?';
      whereArgs = [uid, kind, docId, updatedAt];
    } else {
      where = 'uid = ? AND kind = ? AND doc_id = ?';
      whereArgs = [uid, kind, docId];
    }
    await db.delete('sync_outbox', where: where, whereArgs: whereArgs);
    await syncWebDatabase(db, table: 'sync_outbox');
  }

  @visibleForTesting
  Future<List<Map<String, Object?>>> debugGetSyncOutboxRows({
    String? uid,
  }) async {
    final db = await database;
    return db.query(
      'sync_outbox',
      where: uid == null ? null : 'uid = ?',
      whereArgs: uid == null ? null : [uid],
      orderBy: 'updated_at ASC',
    );
  }

  static int _outboxDelaySeconds(int attempts) {
    // 30 s, 60 s, 120 s, 240 s, then 5 min cap.
    final exponent = attempts <= 1 ? 0 : (attempts > 5 ? 4 : attempts - 1);
    final delay = _outboxBaseDelaySeconds * (1 << exponent);
    return delay > _outboxMaxDelaySeconds ? _outboxMaxDelaySeconds : delay;
  }

  /// Retries queued cloud writes whose backoff has elapsed, oldest first.
  ///
  /// Stops at the first failure so an offline device does not hammer
  /// Firestore. A failed row gets exponential backoff (30 s, up to 5 min).
  /// Returns milliseconds until the next eligible retry for this account, or
  /// null when no queued work remains.
  Future<int?> drainSyncOutbox({
    Map<String, ({int updatedAt, bool isDeleted})>? remoteDocs,
    Set<String>? kinds,
    int? nowMillis,
  }) async {
    final identity = _currentCloudIdentity();
    if (identity == null) return null;
    final sessionEpoch = AuthService.instance.sessionEpoch;
    if (!await AuthService.instance.matchesCurrentFirebaseSession(
      identity.uid,
      identity.email,
    )) {
      return null;
    }
    bool sameAccount() {
      final live = _currentCloudIdentity();
      return live != null &&
          live.uid == identity.uid &&
          AuthService.instance.sessionEpoch == sessionEpoch;
    }
    if (!sameAccount()) return null;
    await _migrateLegacyPendingTombstones(identity.uid);
    final now = nowMillis ?? DateTime.now().millisecondsSinceEpoch;
    final db = await database;
    final rows = await db.query(
      'sync_outbox',
      where: 'uid = ? AND next_retry_at <= ?',
      whereArgs: [identity.uid, now],
      orderBy: 'updated_at ASC',
    );
    for (final row in rows) {
      if (!sameAccount()) return null;
      final kind = row['kind'] as String? ?? '';
      if (kinds != null && !kinds.contains(kind)) continue;
      final docId = row['doc_id'] as String? ?? '';
      if (docId.isEmpty) continue;
      final updatedAt = row['updated_at'] as int? ?? now;
      final generation = row['generation'] as int? ?? 0;
      final attempts = (row['attempts'] as int? ?? 0) + 1;
      bool done;
      try {
        done = await _dispatchOutboxRow(
          uid: identity.uid,
          sessionEpoch: sessionEpoch,
          kind: kind,
          docId: docId,
          payload: row['payload'] as String?,
          updatedAt: updatedAt,
          generation: generation,
          remoteDocs: remoteDocs,
        );
      } catch (e) {
        debugPrint('[LocalDatabase] outbox retry failed: $e');
        done = false;
      }
      // If the active account changed mid-write, leave the queued row intact
      // for the original account instead of acknowledging or backing it off.
      if (!sameAccount()) return null;
      if (done) {
        await removeSyncOutboxEntry(
          uid: identity.uid,
          kind: kind,
          docId: docId,
          generation: generation,
        );
        continue;
      }
      final retryAt = now + _outboxDelaySeconds(attempts) * 1000;
      // Only back off the exact generation that failed; a newer queued write
      // keeps its own attempts and immediate retry time.
      await db.update(
        'sync_outbox',
        {'attempts': attempts, 'next_retry_at': retryAt},
        where: 'uid = ? AND kind = ? AND doc_id = ? AND generation = ?',
        whereArgs: [identity.uid, kind, docId, generation],
      );
      await syncWebDatabase(db, table: 'sync_outbox');
      break;
    }
    if (!sameAccount()) return null;
    final nextRows = await db.query(
      'sync_outbox',
      columns: ['next_retry_at'],
      where: 'uid = ?',
      whereArgs: [identity.uid],
      orderBy: 'next_retry_at ASC',
      limit: 1,
    );
    if (nextRows.isEmpty) return null;
    final nextRetryAt = nextRows.first['next_retry_at'] as int? ?? 0;
    final delayMs = nextRetryAt - now;
    if (delayMs <= 0) return 0;
    const maxDelayMs = _outboxMaxDelaySeconds * 1000;
    return delayMs > maxDelayMs ? maxDelayMs : delayMs;
  }

  /// Moves pre-outbox `pending_tombstone_*` settings into `sync_outbox` once.
  Future<void> _migrateLegacyPendingTombstones(String uid) async {
    final settings = await getAllSettings();
    final prefix = '$_pendingTombstonePrefix${uid}_';
    for (final entry in settings.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      final docId = entry.key.substring(prefix.length);
      if (docId.isEmpty) continue;
      final updatedAt =
          int.tryParse(entry.value) ?? DateTime.now().millisecondsSinceEpoch;
      await enqueueSyncOutbox(
        uid: uid,
        kind: syncOutboxKindTombstone,
        docId: docId,
        updatedAt: updatedAt,
      );
      await removeSetting(entry.key);
    }
  }

  Future<bool> _dispatchOutboxRow({
    required String uid,
    required int sessionEpoch,
    required String kind,
    required String docId,
    required String? payload,
    required int updatedAt,
    required int generation,
    Map<String, ({int updatedAt, bool isDeleted})>? remoteDocs,
  }) async {
    if (kind == syncOutboxKindTombstone) {
      final remote = remoteDocs?[docId];
      // Superseded by a newer live copy or matching cloud tombstone.
      if (remote != null &&
          ((!remote.isDeleted && remote.updatedAt > updatedAt) ||
              (remote.isDeleted && remote.updatedAt >= updatedAt))) {
        return true;
      }
      return _writeTombstoneToCloud(uid, docId, updatedAt);
    }
    if (kind == syncOutboxKindPlaylist) {
      // A newer cloud version (live copy or tombstone) supersedes this queued
      // write, so an older offline edit cannot overwrite it.
      final logicalId = logicalPlaylistId(docId);
      final remote = remoteDocs?[logicalId];
      if (remote != null &&
          ((!remote.isDeleted && remote.updatedAt > updatedAt) ||
              (remote.isDeleted && remote.updatedAt >= updatedAt))) {
        return true;
      }
      final db = await database;
      // Bind the retry to the account that queued it: match only the
      // explicit firebase_uid column, never a local SQLite account id.
      final accountRows = await db.query(
        'users',
        columns: ['id'],
        where: 'firebase_uid = ?',
        whereArgs: [uid],
        limit: 1,
      );
      final linkedLocalId = accountRows.isEmpty
          ? null
          : (accountRows.first['id'] as String? ?? '').trim();
      if (linkedLocalId == null || linkedLocalId.isEmpty) return true;
      // Resolve both unscoped and account-suffixed radio/download rows.
      final scopedId = '$logicalId$_radioScopeMarker$linkedLocalId';
      final rows = await db.query(
        'imported_playlists',
        columns: ['id', 'user_id'],
        where: 'id IN (?, ?) AND user_id = ?',
        whereArgs: [docId, scopedId, linkedLocalId],
        limit: 1,
      );
      if (rows.isEmpty) return true;
      final storedId = (rows.first['id'] as String? ?? '').trim();
      final ownerId = (rows.first['user_id'] as String? ?? '').trim();
      if (storedId.isEmpty || ownerId != linkedLocalId) return true;
      final outcome = await resyncImportedPlaylistToCloud(
        id: storedId,
        userId: linkedLocalId,
        expectedUid: uid,
        expectedSessionEpoch: sessionEpoch,
        outboxGeneration: generation,
      );
      return !outcome.needsRetry;
    }
    if (kind == syncOutboxKindRadio) {
      if (payload == null || payload.isEmpty) return true;
      final decoded = jsonDecode(payload);
      if (decoded is! Map) return true;
      return CloudRadioCollectionService.instance.pushCollections(
        {docId: Map<String, dynamic>.from(decoded)},
        expectedUid: uid,
        expectedSessionEpoch: sessionEpoch,
        outboxGeneration: generation,
      );
    }
    return true;
  }

  /// Soft-deletes a playlist across devices by writing a tombstone to Firestore.
  /// Kept separate from [_writeImportedPlaylistToFirestore] because a deleted
  /// playlist no longer has local track rows to send.
  ///
  /// The tombstone is queued in SQLite first and cleared only after Firestore
  /// accepts it, so an offline delete is retried by [retryPendingTombstones].
  Future<bool> _markPlaylistTombstoneInCloud(
    String playlistId, {
    String? expectedUid,
    int? expectedSessionEpoch,
  }) async {
    final identity = _currentCloudIdentity();
    if (identity == null) return false;
    if (expectedUid != null && identity.uid != expectedUid) return false;
    if (expectedSessionEpoch != null &&
        AuthService.instance.sessionEpoch != expectedSessionEpoch) {
      return false;
    }
    if (!await AuthService.instance.matchesCurrentFirebaseSession(
      identity.uid,
      identity.email,
    )) {
      debugPrint(
        '[LocalDatabase] Firebase session email does not match the signed-in '
        'account; skipping tombstone write.',
      );
      return false;
    }
    final docId = logicalPlaylistId(playlistId);
    final updatedAt = DateTime.now().millisecondsSinceEpoch;
    final generation = await enqueueSyncOutbox(
      uid: identity.uid,
      kind: syncOutboxKindTombstone,
      docId: docId,
      updatedAt: updatedAt,
    );
    try {
      if (await _writeTombstoneToCloud(identity.uid, docId, updatedAt)) {
        await removeSyncOutboxEntry(
          uid: identity.uid,
          kind: syncOutboxKindTombstone,
          docId: docId,
          generation: generation,
        );
      }
    } catch (e) {
      debugPrint('[LocalDatabase] Firestore tombstone failed: $e');
    }
    return true;
  }

  /// Retries tombstones queued while offline for the live Firebase account.
  /// Never touches production Firestore in tests (uses the debug override).
  ///
  /// When [remoteDocs] is supplied from the snapshot already read during
  /// restore, tombstones superseded by a strictly newer live copy (or already
  /// matched by an equal/newer cloud tombstone) are cleared without writing.
  Future<void> retryPendingTombstones({
    Map<String, ({int updatedAt, bool isDeleted})>? remoteDocs,
  }) => drainSyncOutbox(
    remoteDocs: remoteDocs,
    kinds: const {syncOutboxKindTombstone},
  );

  /// Reads the remote copy of a playlist into SQLite ("newest wins").
  ///
  /// Returns true when the local row was created or updated. A cloud tombstone
  /// marks the local row deleted; a local delete marker always wins over a
  /// stale cloud copy so a deleted playlist is never resurrected.
  Future<bool> upsertImportedPlaylistFromCloud({
    required String id,
    required String userId,
    required String title,
    String? subtitle,
    String? spotifyUrl,
    String? imageUrl,
    List<int>? gradientColors,
    required int updatedAtMillis,
    int? createdAtMillis,
    required bool isDeleted,
    required List<Map<String, dynamic>> songs,
  }) async {
    final db = await database;
    final storedId = storedPlaylistId(id, userId);

    if (isDeleted) {
      final existing = await db.query(
        'imported_playlists',
        columns: ['is_deleted', 'updated_at'],
        where: 'id = ?',
        whereArgs: [storedId],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        final localDeleted = (existing.first['is_deleted'] as int? ?? 0) == 1;
        final localUpdated = existing.first['updated_at'] as int? ?? 0;
        // Ignore a stale cloud tombstone when a newer local re-import exists.
        if (!localDeleted && localUpdated > updatedAtMillis) {
          return false;
        }
      }
      await setSetting('deleted_playlist_$storedId', 'true');
      await setSetting(playlistDeletedAtKey(storedId), '$updatedAtMillis');
      await db.update(
        'imported_playlists',
        {'is_deleted': 1, 'updated_at': updatedAtMillis},
        where: 'id = ?',
        whereArgs: [storedId],
      );
      await _syncToWorkspace();
      return true;
    }

    // A local deletion blocks older cloud copies. A strictly newer cloud copy
    // (re-imported on another device) wins, matching the newest-wins contract.
    if (await getSetting('deleted_playlist_$storedId') == 'true') {
      final deletedAt = int.tryParse(
        await getSetting(playlistDeletedAtKey(storedId)) ?? '',
      );
      if (deletedAt == null || updatedAtMillis <= deletedAt) return false;
    }
    // Legacy builds wrote radio/snapshot delete markers under the unscoped
    // logical id without recording which account deleted them. Honour the
    // shared marker so an old local delete cannot revive a surviving live
    // cloud copy, but do not copy it to a scoped key for the current account.
    final logicalId = logicalPlaylistId(id);
    if (storedId != logicalId) {
      final cleanLogicalId = logicalId.replaceAll(RegExp(r'-[356]$'), '');
      final legacyDeleted =
          await getSetting('deleted_playlist_$logicalId') == 'true' ||
          (cleanLogicalId != logicalId &&
              await getSetting('deleted_playlist_$cleanLogicalId') == 'true');
      if (legacyDeleted) {
        return false;
      }
    }

    final existing = await db.query(
      'imported_playlists',
      columns: ['created_at', 'updated_at'],
      where: 'id = ?',
      whereArgs: [storedId],
      limit: 1,
    );
    var createdAt = createdAtMillis ?? updatedAtMillis;
    if (existing.isNotEmpty) {
      final localUpdated = existing.first['updated_at'] as int? ?? 0;
      if (localUpdated >= updatedAtMillis) return false;
      // Guard against an empty cloud doc wiping locally-stored tracks (e.g.
      // after a device pushed a playlist whose songs table had been cleared).
      if (songs.isEmpty) {
        final countRow = await db.rawQuery(
          'SELECT COUNT(*) AS c FROM imported_playlist_songs WHERE playlist_id = ?',
          [storedId],
        );
        final localSongCount = (countRow.first['c'] as num?)?.toInt() ?? 0;
        if (localSongCount > 0) {
          debugPrint(
            '[LocalDatabase] ignoring empty cloud overwrite for $storedId '
            '(local has $localSongCount songs)',
          );
          return false;
        }
      }
      createdAt = existing.first['created_at'] as int? ?? createdAt;
    }

    await _writeImportedPlaylist(
      id: id,
      userId: userId,
      title: title,
      subtitle: subtitle,
      spotifyUrl: spotifyUrl,
      imageUrl: imageUrl,
      gradientColors: gradientColors,
      songs: songs,
      createdAtOverride: createdAt,
      updatedAtOverride: updatedAtMillis,
    );
    await _syncToWorkspace();
    return true;
  }

  /// Returns the current SQLite ownership and version snapshot for [playlistId],
  /// used to guard deferred background repairs against stale overwrites.
  Future<({String userId, String spotifyUrl, int updatedAt, bool isDeleted})?>
  getImportedPlaylistRepairGuard(
    String playlistId, {
    required String userId,
  }) async {
    final db = await database;
    final storedId = storedPlaylistId(playlistId, userId);
    final rows = await db.query(
      'imported_playlists',
      columns: ['user_id', 'spotify_url', 'updated_at', 'is_deleted'],
      where: 'id = ?',
      whereArgs: [storedId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return (
      userId: (row['user_id'] as String? ?? '').trim(),
      spotifyUrl: (row['spotify_url'] as String? ?? '').trim(),
      updatedAt: row['updated_at'] as int? ?? 0,
      isDeleted: (row['is_deleted'] as int? ?? 0) == 1,
    );
  }

  /// Lightweight per-playlist sync metadata used to reconcile local -> cloud.
  Future<List<Map<String, Object?>>> getImportedPlaylistSyncMeta(
    String userId,
  ) async {
    final db = await database;
    final effectiveId = userId.isEmpty ? 'default_user' : userId;
    return db.query(
      'imported_playlists',
      columns: ['id', 'updated_at', 'is_deleted'],
      where: 'user_id = ?',
      whereArgs: [effectiveId],
    );
  }

  /// Re-reads a locally-owned playlist from SQLite and pushes it to Firestore.
  /// Used to sync imports created while offline once connectivity returns.
  Future<CloudSyncOutcome> resyncImportedPlaylistToCloud({
    required String id,
    required String userId,
    String? expectedUid,
    int? expectedSessionEpoch,
    int? outboxGeneration,
  }) async {
    // Local files point at device-only paths; keep them off Firestore.
    if (logicalPlaylistId(id) == 'local-files') {
      return const CloudSyncOutcome.localOnly();
    }
    final db = await database;
    final effectiveUserId = userId.isEmpty ? 'default_user' : userId;
    // Read playlist metadata and tracks in one transaction so a concurrent
    // delete or clear cannot produce a torn snapshot.
    final snapshot = await db
        .transaction<({Map<String, Object?> row, List<Map<String, Object?>> songs})?>(
          (txn) async {
            final rows = await txn.query(
              'imported_playlists',
              where: 'id = ?',
              whereArgs: [id],
              limit: 1,
            );
            if (rows.isEmpty) return null;
            final row = rows.first;
            final rowUserId = (row['user_id'] as String? ?? '').trim();
            if (rowUserId != effectiveUserId) return null;
            final songRows = (row['is_deleted'] as int? ?? 0) == 1
                ? const <Map<String, Object?>>[]
                : await txn.rawQuery(
                    '''
                    SELECT s.*, ps.position
                    FROM imported_songs s
                    INNER JOIN imported_playlist_songs ps ON s.id = ps.song_id
                    WHERE ps.playlist_id = ?
                    ORDER BY ps.position ASC
                    ''',
                    [id],
                  );
            return (row: row, songs: songRows);
          },
        );
    if (snapshot == null) return const CloudSyncOutcome.localOnly();
    final row = snapshot.row;
    if ((row['is_deleted'] as int? ?? 0) == 1) {
      final handled = await _markPlaylistTombstoneInCloud(
        id,
        expectedUid: expectedUid,
        expectedSessionEpoch: expectedSessionEpoch,
      );
      return handled
          ? const CloudSyncOutcome.synced()
          : const CloudSyncOutcome.localOnly();
    }

    final songRows = snapshot.songs;
    final songs = songRows
        .map(
          (r) => <String, dynamic>{
            'id': r['id'],
            'title': r['title'],
            'artist': r['artist'],
            'album': r['album'],
            'duration_ms': r['duration_ms'],
            'image_url': r['image_url'],
            'audio_url': r['audio_url'],
            'lyrics': r['lyrics'],
            'genre': r['genre'],
            'is_preview': r['is_preview'],
            'is_youtube_audio': r['is_youtube_audio'],
            'youtube_video_id': r['youtube_video_id'],
            'is_explicit': r['is_explicit'],
          },
        )
        .toList();

    // Never push an empty active playlist over Firestore during background
    // reconciliation: an empty local row (e.g. after clearImportedSongs or a
    // partial sync) would wipe valid tracks across every signed-in device.
    if (songs.isEmpty) {
      debugPrint('[LocalDatabase] skipping empty cloud resync for $id');
      return const CloudSyncOutcome.localOnly();
    }

    List<int>? gradient;
    final rawGradient = row['gradient_colors'] as String?;
    if (rawGradient != null && rawGradient.isNotEmpty) {
      try {
        gradient = (jsonDecode(rawGradient) as List).cast<int>();
      } catch (_) {}
    }

    return _writeImportedPlaylistToFirestore(
      playlistId: id,
      title: row['title'] as String? ?? '',
      subtitle: row['subtitle'] as String?,
      spotifyUrl: row['spotify_url'] as String?,
      imageUrl: row['image_url'] as String?,
      gradientColors: gradient,
      songs: songs,
      createdAt: row['created_at'] as int?,
      updatedAt: row['updated_at'] as int?,
      expectedUid: expectedUid,
      expectedSessionEpoch: expectedSessionEpoch,
      outboxGeneration: outboxGeneration,
    );
  }

  Future<void> close() async {
    await _database?.close();
    _database = null;
  }
}
