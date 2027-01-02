import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:web/web.dart' as web;

/// Web legacy migration: older builds mirrored SQLite tables into browser
/// `localStorage`, which duplicated large playlists/history and stored account
/// password hashes and sessions there. SQLite on web is already persisted in
/// IndexedDB by `sqflite_common_ffi_web`, so this file now only imports data
/// from those legacy keys when the SQLite table has no rows yet, then removes
/// the legacy key. New writes never mirror to `localStorage`.
const _legacyTables = [
  'app_settings',
  'users',
  'user_sessions',
  'remembered_accounts',
  'employees',
  'tracks',
  'playlists',
  'playlist_tracks',
  'imported_playlists',
  'imported_songs',
  'imported_playlist_songs',
  'listening_history',
  'sync_outbox',
];

String _storageKeyFor(String table) => 'pulse_web_${table}_v1';

/// Imports legacy `localStorage` rows into an empty SQLite web database.
Future<void> restoreWebDatabase(Database db) async {
  try {
    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS app_settings (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      ''');
    } catch (_) {}

    try {
      await db.execute('PRAGMA foreign_keys = OFF');
    } catch (_) {}

    final storage = web.window.localStorage;
    // The in-memory fallback database still relies on localStorage as its
    // only persistence, so its mirrored keys must stay in place.
    final ephemeral = db.path == inMemoryDatabasePath;
    for (final table in _legacyTables) {
      final key = _storageKeyFor(table);
      final jsonStr = storage.getItem(key);
      if (jsonStr == null || jsonStr.trim().isEmpty) continue;

      try {
        final decoded = jsonDecode(jsonStr);
        if (decoded is! List) {
          if (!ephemeral) storage.removeItem(key);
          continue;
        }

        if (table == 'app_settings') {
          // Keep settings already stored in SQLite; import only missing keys.
          final existing = await db.query('app_settings', columns: ['key']);
          final existingKeys = {
            for (final row in existing)
              if (row['key'] is String) row['key'] as String,
          };
          await db.transaction((txn) async {
            for (final item in decoded) {
              if (item is! Map) continue;
              final map = Map<String, dynamic>.from(item);
              final mapKey = map['key'];
              if (mapKey is! String || existingKeys.contains(mapKey)) continue;
              await txn.insert(
                'app_settings',
                map,
                conflictAlgorithm: ConflictAlgorithm.ignore,
              );
            }
          });
        } else {
          // SQLite (IndexedDB) is the source of truth once it has rows.
          final countRows = await db.rawQuery(
            'SELECT COUNT(*) AS c FROM $table',
          );
          final count = (countRows.first['c'] as num?)?.toInt() ?? 0;
          if (count > 0) {
            if (!ephemeral) storage.removeItem(key);
            continue;
          }
          // One transaction: a failed row rolls the table back so a later run
          // cannot mistake a partially imported table for a completed one.
          await db.transaction((txn) async {
            for (final item in decoded) {
              if (item is Map) {
                await txn.insert(
                  table,
                  Map<String, dynamic>.from(item),
                  conflictAlgorithm: ConflictAlgorithm.replace,
                );
              }
            }
          });
        }
        if (!ephemeral) storage.removeItem(key);
      } catch (e) {
        debugPrint('[WebDatabaseSync] restore table $table error: $e');
      }
    }

    try {
      await db.execute('PRAGMA foreign_keys = ON');
    } catch (_) {}
  } catch (e) {
    debugPrint('[WebDatabaseSync] restoreWebDatabase error: $e');
  }
}

/// Persists tables to `localStorage` only for the in-memory fallback database,
/// which has no IndexedDB backing. The persistent web SQLite database already
/// lives in IndexedDB, so it is never mirrored.
Future<void> syncWebDatabase(Database db, {String? table}) async {
  if (db.path != inMemoryDatabasePath) return;
  try {
    final storage = web.window.localStorage;
    final targets = table != null ? [table] : _legacyTables;
    for (final tbl in targets) {
      if (!_legacyTables.contains(tbl)) continue;
      try {
        final rows = await db.query(tbl);
        storage.setItem(_storageKeyFor(tbl), jsonEncode(rows));
      } catch (e) {
        debugPrint('[WebDatabaseSync] sync table $tbl error: $e');
      }
    }
  } catch (e) {
    debugPrint('[WebDatabaseSync] syncWebDatabase error: $e');
  }
}
