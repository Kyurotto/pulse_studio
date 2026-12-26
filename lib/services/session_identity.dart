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
