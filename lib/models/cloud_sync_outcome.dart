/// Result of a best-effort cross-device playlist sync to Firestore.
///
/// - [synced]: the write reached Firestore for the signed-in Firebase user.
/// - [localOnly]: no Firebase identity is available (local-only account,
///   guest, or Firebase unavailable), so the playlist stays on this device.
/// - [pending]: a Firebase write was attempted and failed (offline, rules,
///   etc.); the local copy is still valid and will be retried on next restore.
enum CloudSyncStatus { synced, localOnly, pending }

class CloudSyncOutcome {
  final CloudSyncStatus status;
  final Object? error;

  const CloudSyncOutcome.synced()
    : status = CloudSyncStatus.synced,
      error = null;

  const CloudSyncOutcome.localOnly()
    : status = CloudSyncStatus.localOnly,
      error = null;

  const CloudSyncOutcome.pending([this.error])
    : status = CloudSyncStatus.pending;

  bool get isSynced => status == CloudSyncStatus.synced;
  bool get isLocalOnly => status == CloudSyncStatus.localOnly;
  bool get needsRetry => status == CloudSyncStatus.pending;
}

/// User-facing snackbar for a playlist save outcome, or null when synced.
String? cloudSyncNoticeText(CloudSyncOutcome? outcome) {
  if (outcome?.isLocalOnly == true) {
    return 'Saved on this device only. Sign in with a cloud account to sync.';
  }
  if (outcome?.needsRetry == true) {
    return 'Imported on this device. Cloud sync pending - retrying when online.';
  }
  return null;
}
