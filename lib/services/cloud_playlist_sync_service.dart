import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

import '../data/local_database.dart';
import '../models/cloud_sync_outcome.dart';
import '../auth/auth_service.dart';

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

  static const int _pageSize = 200;
  static const int _incrementalOverlapMs = 60 * 60 * 1000;
  // shortcut: periodic full scan catches offline edits uploaded with an
  // updated_at older than the 1 h incremental window without changing the
  // Firestore playlist schema; upgrade to a server synced_at cursor if rules
  // and clients are migrated together.
  static const int _fullSyncIntervalMs = 24 * 60 * 60 * 1000;
  // A hung Firestore call must not keep sync pending forever.
  static const Duration _requestTimeout = Duration(seconds: 20);

  static String _indexKey(String uid) => 'cloud_playlist_index_$uid';
  static String _watermarkKey(String uid) => 'cloud_playlist_watermark_$uid';
  static String _fullSyncKey(String uid) => 'cloud_playlist_full_sync_$uid';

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
          user = await auth
              .authStateChanges()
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
    if (!await AuthService.instance.matchesCurrentFirebaseSession(
      user.uid,
      user.email,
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
    var fullFetch = true;
    Map<String, int>? storedIndex;
    var previousWatermark = 0;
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

      storedIndex = await _loadRemoteIndex(localUserId);
      previousWatermark =
          int.tryParse(
            await LocalDatabase.instance.getSetting(
                  _watermarkKey(localUserId),
                ) ??
                '',
          ) ??
          0;
      final lastFullSync =
          int.tryParse(
            await LocalDatabase.instance.getSetting(
                  _fullSyncKey(localUserId),
                ) ??
                '',
          ) ??
          0;
      final fullSyncDue =
          DateTime.now().millisecondsSinceEpoch - lastFullSync >=
          _fullSyncIntervalMs;
      var sinceMillis = 0;
      if (storedIndex != null && previousWatermark > 0 && !fullSyncDue) {
        fullFetch = false;
        sinceMillis = previousWatermark - _incrementalOverlapMs;
        if (sinceMillis < 0) sinceMillis = 0;
      }

      try {
        docs = await _fetchRemoteDocs(
          collection,
          sinceMillis: fullFetch ? null : sinceMillis,
        );
      } catch (e) {
        debugPrint('[CloudPlaylistSync] restore failed: $e');
        return CloudSyncOutcome.pending(e);
      }
    }

    try {
      // Index of known remote documents (logical id -> updated_at). It starts
      // empty on a full fetch and from the stored copy on an incremental fetch,
      // so push decisions stay correct without re-reading old remote docs.
      final remoteIndex = <String, int>{
        if (!fullFetch && storedIndex != null) ...storedIndex,
      };
      final latestByLogicalId = _selectLatestByLogicalId(docs);
      for (final entry in latestByLogicalId.entries) {
        remoteIndex[entry.key] = _millis(entry.value.data['updated_at']);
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
                await LocalDatabase.instance.drainSyncOutbox(
          remoteDocs: remoteVersions,
        );
      } catch (e) {
        debugPrint('[CloudPlaylistSync] outbox drain failed: $e');
      }
      var mergeFailed = false;
      for (final entry in latestByLogicalId.entries) {
        final merged = await _upsertDoc(localUserId, entry.key, entry.value.data);
        if (merged == null) mergeFailed = true;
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
          final remoteUpdated = remoteIndex[logicalId];
          final missing = remoteUpdated == null;
          final newer = localUpdated > (remoteUpdated ?? 0);
          if (missing || newer) {
            try {
              final outcome = await LocalDatabase.instance
                  .resyncImportedPlaylistToCloud(id: id, userId: localUserId);
              if (outcome.isSynced) {
                remoteIndex[logicalId] = localUpdated;
              }
            } catch (e) {
              debugPrint('[CloudPlaylistSync] push $id failed: $e');
            }
          }
        }
      }

      if (fetchOverride == null) {
        await _saveRemoteIndex(localUserId, remoteIndex);
        var maxKnownUpdated = 0;
        for (final updated in remoteIndex.values) {
          if (updated > maxKnownUpdated) maxKnownUpdated = updated;
        }
        // A failed local merge must be re-fetched on the next restore, so the
        // watermark (and full-sync marker) cannot move past it.
        if (!mergeFailed) {
          final now = DateTime.now().millisecondsSinceEpoch;
          if (fullFetch) {
            await LocalDatabase.instance.setSetting(
              _fullSyncKey(localUserId),
              '$now',
            );
          }
          if (maxKnownUpdated > 0) {
            var nextWatermark = maxKnownUpdated > now ? now : maxKnownUpdated;
            if (nextWatermark < previousWatermark) {
              nextWatermark = previousWatermark;
            }
            await LocalDatabase.instance.setSetting(
              _watermarkKey(localUserId),
              '$nextWatermark',
            );
          }
        }
      }

      debugPrint(
        '[CloudPlaylistSync] restore done: remote=${remoteIndex.length} '
        'fetched=${latestByLogicalId.length} full=$fullFetch',
      );
      return const CloudSyncOutcome.synced();
    } catch (e) {
      debugPrint('[CloudPlaylistSync] restore failed: $e');
      return CloudSyncOutcome.pending(e);
    }
  }

  Future<List<({String id, Map<String, dynamic> data})>> _fetchRemoteDocs(
    CollectionReference<Map<String, dynamic>> collection, {
    int? sinceMillis,
  }) async {
    final docs = <({String id, Map<String, dynamic> data})>[];
    QueryDocumentSnapshot<Map<String, dynamic>>? lastDoc;
    while (true) {
      Query<Map<String, dynamic>> query = sinceMillis == null
          ? collection.orderBy(FieldPath.documentId)
          : collection
                .where('updated_at', isGreaterThan: sinceMillis)
                .orderBy('updated_at');
      if (lastDoc != null) {
        query = query.startAfterDocument(lastDoc);
      }
      final snapshot = await query.limit(_pageSize).get().timeout(_requestTimeout);
      docs.addAll(snapshot.docs.map((doc) => (id: doc.id, data: doc.data())));
      if (snapshot.docs.length < _pageSize) break;
      lastDoc = snapshot.docs.last;
    }
    return docs;
  }

  static Map<String, ({String id, Map<String, dynamic> data})>
  _selectLatestByLogicalId(
    List<({String id, Map<String, dynamic> data})> docs,
  ) {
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
    return latestByLogicalId;
  }

  /// Returns true when local rows changed, false when nothing changed, and
  /// null when the local merge failed (so callers keep the sync watermark).
  Future<bool?> _upsertDoc(
    String localUserId,
    String logicalId,
    Map<String, dynamic> data,
  ) async {
    try {
      return await LocalDatabase.instance.upsertImportedPlaylistFromCloud(
        id: logicalId,
        userId: localUserId,
        title: (data['title'] as String?)?.trim().isNotEmpty == true
            ? data['title'] as String
            : logicalId,
        subtitle: data['subtitle'] as String?,
        spotifyUrl: data['spotify_url'] as String?,
        imageUrl: data['image_url'] as String?,
        gradientColors: _intList(data['gradient_colors']),
        updatedAtMillis: _millis(data['updated_at']),
        createdAtMillis: _millis(data['created_at']),
        isDeleted: data['is_deleted'] == true,
        songs: _songs(data['tracks']),
      );
    } catch (e) {
      debugPrint('[CloudPlaylistSync] merge $logicalId failed: $e');
      return null;
    }
  }

  Future<Map<String, int>?> _loadRemoteIndex(String localUserId) async {
    try {
      final raw = await LocalDatabase.instance.getSetting(
        _indexKey(localUserId),
      );
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final index = <String, int>{};
      decoded.forEach((key, value) {
        if (key is String && value is num) {
          index[key] = value.toInt();
        }
      });
      return index;
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveRemoteIndex(
    String localUserId,
    Map<String, int> index,
  ) async {
    try {
      await LocalDatabase.instance.setSetting(
        _indexKey(localUserId),
        jsonEncode(index),
      );
    } catch (e) {
      debugPrint('[CloudPlaylistSync] index save failed: $e');
    }
  }

  Future<void> _mergeRemoteIndex(
    String localUserId,
    Map<String, ({String id, Map<String, dynamic> data})> latest,
  ) async {
    if (latest.isEmpty) return;
    final index = await _loadRemoteIndex(localUserId) ?? <String, int>{};
    for (final entry in latest.entries) {
      index[entry.key] = _millis(entry.value.data['updated_at']);
    }
    await _saveRemoteIndex(localUserId, index);
  }

  /// Subscribes to live changes on the signed-in user's cloud playlists so a
  /// playlist imported on another device shows up without an app restart.
  /// Only the changed documents are passed to [onRemoteChanged], so a change
  /// does not trigger a full collection read.
  /// Safe to call repeatedly with the same account; switches on account change.
  Future<void> watchForUser(
    String localUserId, {
    required Future<void> Function(
      List<({String id, Map<String, dynamic> data})> changedDocs,
    )
    onRemoteChanged,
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
          (snapshot) {
            final changes = <({String id, Map<String, dynamic> data})>[];
            for (final change in snapshot.docChanges) {
              final id = change.doc.id;
              if (id == 'local-files') continue;
              if (change.type == DocumentChangeType.removed) {
                changes.add((
                  id: id,
                  data: <String, dynamic>{
                    'is_deleted': true,
                    'updated_at': DateTime.now().millisecondsSinceEpoch,
                  },
                ));
              } else {
                changes.add((
                  id: id,
                  data: change.doc.data() ?? const <String, dynamic>{},
                ));
              }
            }
            if (changes.isEmpty) return;
            unawaited(onRemoteChanged(changes));
          },
          onError: (Object e) =>
              debugPrint('[CloudPlaylistSync] watch failed: $e'),
        );
  }

  /// Applies only the remote documents reported by the realtime listener.
  ///
  /// Returns whether any local row changed so the caller can skip a UI reload
  /// when the event came from this device's own write.
  Future<({CloudSyncOutcome outcome, bool changed})> applyRemoteChanges(
    String localUserId,
    List<({String id, Map<String, dynamic> data})> docs,
  ) async {
    if (localUserId.isEmpty) {
      return (outcome: const CloudSyncOutcome.localOnly(), changed: false);
    }
    try {
      final latestByLogicalId = _selectLatestByLogicalId(docs);
      if (latestByLogicalId.isEmpty) {
        return (outcome: const CloudSyncOutcome.synced(), changed: false);
      }
      final remoteVersions = <String, ({int updatedAt, bool isDeleted})>{
        for (final entry in latestByLogicalId.entries)
          entry.key: (
            updatedAt: _millis(entry.value.data['updated_at']),
            isDeleted: entry.value.data['is_deleted'] == true,
          ),
      };
      try {
        await LocalDatabase.instance.drainSyncOutbox(
          remoteDocs: remoteVersions,
        );
      } catch (e) {
        debugPrint('[CloudPlaylistSync] outbox drain failed: $e');
      }
      var changed = false;
      final applied = <String, ({String id, Map<String, dynamic> data})>{};
      final failedIds = <String>[];
      for (final entry in latestByLogicalId.entries) {
        final updated = await _upsertDoc(
          localUserId,
          entry.key,
          entry.value.data,
        );
        if (updated == null) {
          failedIds.add(entry.key);
          continue;
        }
        applied[entry.key] = entry.value;
        if (updated) changed = true;
      }
      await _mergeRemoteIndex(localUserId, applied);
      if (failedIds.isNotEmpty) {
        return (
          outcome: CloudSyncOutcome.pending(
            StateError('Failed to merge ${failedIds.length} playlist(s)'),
          ),
          changed: changed,
        );
      }
      return (outcome: const CloudSyncOutcome.synced(), changed: changed);
    } catch (e) {
      debugPrint('[CloudPlaylistSync] apply changes failed: $e');
      return (outcome: CloudSyncOutcome.pending(e), changed: false);
    }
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
