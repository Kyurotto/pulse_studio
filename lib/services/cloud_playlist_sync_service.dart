import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

import '../data/local_database.dart';
import '../models/cloud_sync_outcome.dart';
import '../auth/auth_service.dart';
import 'session_identity.dart';

/// Cross-device playlist sync for Firebase-backed accounts.
///
/// SQLite stays the local/offline store; this service mirrors imported
/// playlists to `users/{uid}/imported_playlists` and pulls them back after
/// sign-in or startup. Local-only accounts are never touched here.
class CloudPlaylistSyncService {
  CloudPlaylistSyncService._();

  static final CloudPlaylistSyncService instance = CloudPlaylistSyncService._();

  bool get _available {
    try {
      return Firebase.apps.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Pulls the signed-in user's cloud playlists into SQLite, then pushes any
  /// local playlist that is missing from (or newer than) the cloud copy.
  ///
  /// [localUserId] keys the SQLite rows (it may be a device-local account id on
  /// Windows); the Firestore tree is always keyed by the live Firebase UID so
  /// desktop and mobile share one cloud copy.
  ///
  /// Safe to call repeatedly. Returns [CloudSyncOutcome.localOnly] when there
  /// is no Firebase session, so a local-only account is a cheap no-op.
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _watchSub;
  String? _watchUid;

  /// Test seam: returns raw remote documents instead of querying Firestore so
  /// [restoreForUser]'s logical-id selection can be tested without Firebase.
  @visibleForTesting
  static Future<List<({String id, Map<String, dynamic> data})>> Function(
    String uid,
  )?
  debugFetchRemoteDocsOverride;

  Future<(FirebaseFirestore, User)?> _session() async {
    if (!_available) return null;

    FirebaseAuth auth;
    FirebaseFirestore firestore;
    try {
      auth = FirebaseAuth.instance;
      firestore = FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }

    var user = auth.currentUser;
    if (user == null) {
      if (defaultTargetPlatform == TargetPlatform.windows) {
        // On desktop the Firebase session is rebuilt at startup from a stored
        // Google refresh token (the SDK persists nothing itself), so wait for
        // that attempt instead of silently treating the account as local-only.
        try {
          await AuthService.instance.ensureDesktopSession().timeout(
            const Duration(seconds: 8),
          );
        } catch (_) {}
        user = auth.currentUser;
      } else {
        // Web and mobile restore persisted Firebase sessions asynchronously.
        // The first event can be `null` while FirebaseAuth is still restoring,
        // so wait for a non-null user (or the timeout) instead of accepting
        // the first null and treating the account as local-only.
        try {
          user = await auth.authStateChanges()
              .where((candidate) => candidate != null)
              .first
              .timeout(const Duration(seconds: 15));
        } catch (_) {}
        user ??= auth.currentUser;
      }
    }
    if (user == null) {
      return null;
    }
    if (!firebaseSessionMatchesLocalEmail(
      user.email,
      AuthService.instance.userEmail,
    )) {
      debugPrint(
        '[CloudPlaylistSync] Firebase session email does not match the '
        'signed-in account; skipping cloud access.',
      );
      return null;
    }
    return (firestore, user);
  }

  Future<CloudSyncOutcome> restoreForUser(
    String localUserId, {
    bool pushLocal = true,
  }) async {
    if (localUserId.isEmpty) {
      return const CloudSyncOutcome.localOnly();
    }

    final fetchOverride = debugFetchRemoteDocsOverride;
    final List<({String id, Map<String, dynamic> data})> docs;
    if (fetchOverride != null) {
      try {
        docs = await fetchOverride(localUserId);
      } catch (e) {
        debugPrint('[CloudPlaylistSync] restore failed: $e');
        return CloudSyncOutcome.pending(e);
      }
    } else {
      if (!_available) return const CloudSyncOutcome.localOnly();
      final session = await _session();
      if (session == null) {
        return const CloudSyncOutcome.localOnly();
      }
      final (firestore, user) = session;

      final collection = firestore
          .collection('users')
          .doc(user.uid)
          .collection('imported_playlists');

      try {
        final snapshot = await collection.get();
        docs = snapshot.docs
            .map((doc) => (id: doc.id, data: doc.data()))
            .toList();
      } catch (e) {
        debugPrint('[CloudPlaylistSync] restore failed: $e');
        return CloudSyncOutcome.pending(e);
      }
    }

    try {
      final remoteIds = <String>{};
      final remoteUpdated = <String, int>{};

      // Older builds wrote radio tombstones under an account-suffixed doc id
      // while online saves used the logical id. Pick the newest doc per logical
      // id so a stale tombstone cannot hide a later re-import.
      final latestByLogicalId =
          <String, ({String id, Map<String, dynamic> data})>{};
      for (final doc in docs) {
        // Local files point at device-only paths; keep them off Firestore.
        if (doc.id == 'local-files') continue;
        final logicalId = LocalDatabase.logicalPlaylistId(doc.id);
        final updated = _millis(doc.data['updated_at']);
        final prev = latestByLogicalId[logicalId];
        if (prev == null) {
          latestByLogicalId[logicalId] = doc;
          continue;
        }
        final prevUpdated = _millis(prev.data['updated_at']);
        final isNewer = updated > prevUpdated;
        final sameTimeTombstone =
            updated == prevUpdated && doc.data['is_deleted'] == true;
        if (isNewer || sameTimeTombstone) {
          latestByLogicalId[logicalId] = doc;
        }
      }

      // Replay queued offline tombstones AFTER reading remote state so a stale
      // deletion never overwrites a strictly newer live re-import from another
      // device.
      final remoteVersions = <String, ({int updatedAt, bool isDeleted})>{
        for (final entry in latestByLogicalId.entries)
          entry.key: (
            updatedAt: _millis(entry.value.data['updated_at']),
            isDeleted: entry.value.data['is_deleted'] == true,
          ),
      };
      try {
        await LocalDatabase.instance.retryPendingTombstones(
          remoteDocs: remoteVersions,
        );
      } catch (e) {
        debugPrint('[CloudPlaylistSync] tombstone retry failed: $e');
      }

      for (final entry in latestByLogicalId.entries) {
        final logicalId = entry.key;
        final doc = entry.value;
        final data = doc.data;
        final updated = _millis(data['updated_at']);
        remoteIds.add(logicalId);
        remoteUpdated[logicalId] = updated;
        try {
          await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
            id: logicalId,
            userId: localUserId,
            title: (data['title'] as String?)?.trim().isNotEmpty == true
                ? data['title'] as String
                : logicalId,
            subtitle: data['subtitle'] as String?,
            spotifyUrl: data['spotify_url'] as String?,
            imageUrl: data['image_url'] as String?,
            gradientColors: _intList(data['gradient_colors']),
            updatedAtMillis: updated,
            createdAtMillis: _millis(data['created_at']),
            isDeleted: data['is_deleted'] == true,
            songs: _songs(data['tracks']),
          );
        } catch (e) {
          debugPrint('[CloudPlaylistSync] merge $logicalId failed: $e');
        }
      }

      if (pushLocal) {
        final metas = await LocalDatabase.instance.getImportedPlaylistSyncMeta(
          localUserId,
        );
        for (final meta in metas) {
          final id = meta['id'] as String?;
          if (id == null || id.isEmpty) continue;
          // Local files point at device-only paths; keep them off Firestore.
          if (id == 'local-files') continue;
          if ((meta['is_deleted'] as int? ?? 0) == 1) continue;
          final logicalId = LocalDatabase.logicalPlaylistId(id);
          final localUpdated = meta['updated_at'] as int? ?? 0;
          final missing = !remoteIds.contains(logicalId);
          final newer = localUpdated > (remoteUpdated[logicalId] ?? 0);
          if (missing || newer) {
            try {
              await LocalDatabase.instance.resyncImportedPlaylistToCloud(
                id: id,
                userId: localUserId,
              );
            } catch (e) {
              debugPrint('[CloudPlaylistSync] push $id failed: $e');
            }
          }
        }
      }

      debugPrint(
        '[CloudPlaylistSync] restore done: remote=${remoteIds.length}',
      );
      return const CloudSyncOutcome.synced();
    } catch (e) {
      debugPrint('[CloudPlaylistSync] restore failed: $e');
      return CloudSyncOutcome.pending(e);
    }
  }

  /// Subscribes to live changes on the signed-in user's cloud playlists so a
  /// playlist imported on another device shows up without an app restart.
  /// Safe to call repeatedly with the same account; switches on account change.
  Future<void> watchForUser(
    String localUserId, {
    required Future<void> Function() onRemoteChanged,
  }) async {
    if (localUserId.isEmpty) {
      await stopWatching();
      return;
    }
    final session = await _session();
    if (session == null) {
      await stopWatching();
      return;
    }
    final (firestore, user) = session;
    if (_watchUid == user.uid && _watchSub != null) return;
    await stopWatching();
    _watchUid = user.uid;
    _watchSub = firestore
        .collection('users')
        .doc(user.uid)
        .collection('imported_playlists')
        .snapshots()
        // First event is the current snapshot; loadSavedPlaylists already
        // ran restoreForUser before subscribing.
        .skip(1)
        .listen(
          (_) => onRemoteChanged(),
          onError: (Object e) =>
              debugPrint('[CloudPlaylistSync] watch failed: $e'),
        );
  }

  Future<void> stopWatching() async {
    final sub = _watchSub;
    _watchSub = null;
    _watchUid = null;
    await sub?.cancel();
  }

  static int _millis(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is Timestamp) return value.millisecondsSinceEpoch;
    return 0;
  }

  static List<int>? _intList(Object? value) {
    if (value is List) {
      final out = <int>[];
      for (final item in value) {
        if (item is int) {
          out.add(item);
        } else if (item is num) {
          out.add(item.toInt());
        }
      }
      return out.isEmpty ? null : out;
    }
    return null;
  }

  static List<Map<String, dynamic>> _songs(Object? tracks) {
    if (tracks is! List) return const [];
    return tracks
        .whereType<Map>()
        .map((raw) => Map<String, dynamic>.from(raw))
        .toList();
  }
}
