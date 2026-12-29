/// True when a live Firebase session may act for the signed-in local account.
///
/// Emails that are empty (legacy/local-only accounts) cannot be compared and
/// are allowed; two non-empty emails must match case-insensitively so a stale
/// desktop session can never read or write another account's Firestore tree.
bool firebaseSessionMatchesLocalEmail(
  String? firebaseEmail,
  String? localEmail,
) {
  final firebase = (firebaseEmail ?? '').trim().toLowerCase();
  final local = (localEmail ?? '').trim().toLowerCase();
  if (firebase.isEmpty || local.isEmpty) return true;
  return firebase == local;
}

/// True when a Firebase session email differs from the local email only
/// because this exact account has a pending email update awaiting verification.
bool matchesPendingEmailUpdate({
  required String? rawMarker,
  required String? firebaseEmail,
  required String? localEmail,
  required String localUserId,
}) {
  if (rawMarker == null || rawMarker.isEmpty) return false;
  final parts = rawMarker.split('\n');
  if (parts.length != 3) return false;
  final fromEmail = parts[0].trim().toLowerCase();
  final toEmail = parts[1].trim().toLowerCase();
  final markerLocalId = parts[2].trim();
  final firebase = (firebaseEmail ?? '').trim().toLowerCase();
  final local = (localEmail ?? '').trim().toLowerCase();
  return fromEmail.isNotEmpty &&
      toEmail.isNotEmpty &&
      markerLocalId.isNotEmpty &&
      firebase == fromEmail &&
      local == toEmail &&
      localUserId.trim() == markerLocalId;
}

/// Encodes a pending email update marker for [matchesPendingEmailUpdate].
String encodePendingEmailUpdate({
  required String fromEmail,
  required String toEmail,
  required String localUserId,
}) =>
    '${fromEmail.trim().toLowerCase()}\n'
    '${toEmail.trim().toLowerCase()}\n'
    '${localUserId.trim()}';
