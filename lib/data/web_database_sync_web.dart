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
    for (final table in _legacyTables) {
      final key = _storageKeyFor(table);
      final jsonStr = storage.getItem(key);
      if (jsonStr == null || jsonStr.trim().isEmpty) continue;

      try {
        final decoded = jsonDecode(jsonStr);
        if (decoded is! List) {
          storage.removeItem(key);
          continue;
        }

        if (table == 'app_settings') {
          // Keep settings already stored in SQLite; import only missing keys.
          final existing = await db.query('app_settings', columns: ['key']);
          final existingKeys = {
            for (final row in existing)
              if (row['key'] is String) row['key'] as String,
          };
          for (final item in decoded) {
            if (item is! Map) continue;
            final map = Map<String, dynamic>.from(item);
            final mapKey = map['key'];
            if (mapKey is! String || existingKeys.contains(mapKey)) continue;
            await db.insert(
              'app_settings',
              map,
              conflictAlgorithm: ConflictAlgorithm.ignore,
            );
          }
        } else {
          // SQLite (IndexedDB) is the source of truth once it has rows.
          final countRows = await db.rawQuery(
            'SELECT COUNT(*) AS c FROM $table',
          );
          final count = (countRows.first['c'] as num?)?.toInt() ?? 0;
          if (count > 0) {
            storage.removeItem(key);
            continue;
          }
          for (final item in decoded) {
            if (item is Map) {
              await db.insert(
                table,
                Map<String, dynamic>.from(item),
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
            }
          }
        }
        storage.removeItem(key);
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

/// No-op. Web SQLite already persists in IndexedDB, so tables are no longer
/// mirrored into `localStorage`.
Future<void> syncWebDatabase(Database db, {String? table}) async {}
