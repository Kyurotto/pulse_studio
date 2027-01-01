import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

import '../auth/auth_service.dart';
import '../data/local_database.dart';

/// Syncs Trending Radio collections to the signed-in user's Firestore tree.
///
/// Documents live at `users/{uid}/radio_collections/{collectionId}` so the
/// existing account-scoped rules apply unchanged. SQLite stays the offline
/// source the UI reads; this service only pulls and pushes additive copies.
class CloudRadioCollectionService {
  CloudRadioCollectionService._();

  static final CloudRadioCollectionService instance =
      CloudRadioCollectionService._();

  /// Test seam: replaces Firestore reads so merge logic can run offline.
  @visibleForTesting
  static Future<List<Map<String, dynamic>>> Function()? debugPullOverride;

  /// Test seam: receives the pushed documents instead of writing Firestore.
  @visibleForTesting
  static Future<void> Function(Map<String, Map<String, dynamic>>)?
  debugPushOverride;

  bool get _available {
    try {
      return Firebase.apps.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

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
        try {
          await AuthService.instance.ensureDesktopSession().timeout(
            const Duration(seconds: 8),
          );
        } catch (_) {}
        user = auth.currentUser;
      } else {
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
    if (user == null) return null;
    if (!await AuthService.instance.matchesCurrentFirebaseSession(
      user.uid,
      user.email,
    )) {
      return null;
    }
    return (firestore, user);
  }

  CollectionReference<Map<String, dynamic>> _collection(
    FirebaseFirestore firestore,
    String uid,
  ) {
    return firestore
        .collection('users')
        .doc(uid)
        .collection('radio_collections');
  }

  static const int _pageSize = 200;
  // A hung Firestore call must not keep sync pending forever.
  static const Duration _requestTimeout = Duration(seconds: 20);

  /// Reads every saved collection for the current account in pages.
  ///
  /// Returns an empty list when there is nothing to read (local-only account)
  /// and null when the read failed, so callers keep their curated data and do
  /// not advance their pull timestamp past the failed read.
  Future<List<Map<String, dynamic>>?> pullCollections() async {
    final override = debugPullOverride;
    if (override != null) {
      try {
        return await override();
      } catch (e) {
        debugPrint('[CloudRadioCollections] pull failed: $e');
        return null;
      }
    }
    final session = await _session();
    if (session == null) return const [];
    final (firestore, user) = session;
    final collection = _collection(firestore, user.uid);
    try {
      final docs = <Map<String, dynamic>>[];
      QueryDocumentSnapshot<Map<String, dynamic>>? lastDoc;
      while (true) {
        Query<Map<String, dynamic>> query = collection.orderBy(
          FieldPath.documentId,
        );
        if (lastDoc != null) {
          query = query.startAfterDocument(lastDoc);
        }
        final snapshot = await query.limit(_pageSize).get().timeout(_requestTimeout);
        docs.addAll([
          for (final doc in snapshot.docs) {...doc.data(), 'id': doc.id},
        ]);
        if (snapshot.docs.length < _pageSize) break;
        lastDoc = snapshot.docs.last;
      }
      return docs;
    } catch (e) {
      debugPrint('[CloudRadioCollections] pull failed: $e');
      return null;
    }
  }

  /// Merges the given documents into Firestore without deleting remote fields.
  ///
  /// Returns false when the push failed or there is no Firebase session. A
  /// failed push is queued in the sync outbox for retry with backoff.
  Future<bool> pushCollections(
    Map<String, Map<String, dynamic>> documents,
  ) async {
    if (documents.isEmpty) return true;
    final override = debugPushOverride;
    if (override != null) {
      try {
        await override(documents);
        return true;
      } catch (e) {
        debugPrint('[CloudRadioCollections] push failed: $e');
        return false;
      }
    }
    final session = await _session();
    if (session == null) return false;
    final (firestore, user) = session;
    try {
      final ref = _collection(firestore, user.uid);
      // Merge track lists with the current remote document instead of letting
      // a push replace the remote `tracks` array.
      final merged = <String, List<Map<String, dynamic>>>{};
      final snaps = await Future.wait([
        for (final id in documents.keys)
          ref.doc(id).get().timeout(_requestTimeout),
      ]);
      for (final snap in snaps) {
        final local = documents[snap.id];
        if (local == null) continue;
        merged[snap.id] = _mergeTracks(
          snap.data()?['tracks'],
          local['tracks'],
        );
      }
      var batch = firestore.batch();
      var pending = 0;
      for (final entry in documents.entries) {
        final doc = Map<String, dynamic>.from(entry.value);
        final tracks = merged[entry.key];
        if (tracks != null) doc['tracks'] = tracks;
        batch.set(ref.doc(entry.key), doc, SetOptions(merge: true));
        pending++;
        if (pending >= 400) {
          await batch.commit().timeout(_requestTimeout);
          batch = firestore.batch();
          pending = 0;
        }
      }
      if (pending > 0) await batch.commit().timeout(_requestTimeout);
      for (final entry in documents.entries) {
        try {
          final updatedAt = entry.value['updated_at'];
          await LocalDatabase.instance.removeSyncOutboxEntry(
            uid: user.uid,
            kind: LocalDatabase.syncOutboxKindRadio,
            docId: entry.key,
            updatedAt: updatedAt is int ? updatedAt : null,
          );
        } catch (_) {}
      }
      return true;
    } catch (e) {
      debugPrint('[CloudRadioCollections] push failed: $e');
      await _enqueueFailedPush(user.uid, documents);
      return false;
    }
  }

  /// Remote-first merge: keeps remote-only tracks and appends local-only tracks.
  static List<Map<String, dynamic>> _mergeTracks(Object? remote, Object? local) {
    final result = <Map<String, dynamic>>[];
    final seen = <String>{};
    void add(Object? tracks) {
      if (tracks is! List) return;
      for (final raw in tracks) {
        if (raw is! Map) continue;
        final track = Map<String, dynamic>.from(raw);
        final id = track['id']?.toString() ?? '';
        final key = id.isNotEmpty
            ? id
            : '${track['title'] ?? ''}|${track['artist'] ?? ''}';
        if (!seen.add(key)) continue;
        result.add(track);
      }
    }
    add(remote);
    add(local);
    return result;
  }

  Future<void> _enqueueFailedPush(
    String uid,
    Map<String, Map<String, dynamic>> documents,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final entry in documents.entries) {
      try {
        final updatedAt = entry.value['updated_at'];
        await LocalDatabase.instance.enqueueSyncOutbox(
          uid: uid,
          kind: LocalDatabase.syncOutboxKindRadio,
          docId: entry.key,
          payload: jsonEncode(entry.value),
          updatedAt: updatedAt is int ? updatedAt : now,
        );
      } catch (e) {
        debugPrint('[CloudRadioCollections] outbox enqueue failed: $e');
      }
    }
  }
}
