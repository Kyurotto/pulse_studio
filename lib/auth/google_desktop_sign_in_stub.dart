class GoogleDesktopProfile {
  const GoogleDesktopProfile({
    required this.subject,
    required this.email,
    required this.displayName,
    this.photoUrl,
    this.idToken,
    this.refreshToken,
  });

  final String subject;
  final String email;
  final String displayName;
  final String? photoUrl;
  final String? idToken;
  final String? refreshToken;
}

class GoogleDesktopSignInException implements Exception {
  const GoogleDesktopSignInException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => message;
}

Future<GoogleDesktopProfile> signInWithGoogleDesktop({
  required String clientId,
  required String clientSecret,
  Future<void>? cancellationSignal,
}) {
  throw const GoogleDesktopSignInException(
    'operation-not-supported',
    'Windows desktop sign-in is not available on this platform.',
  );
}

/// No stored desktop session exists off desktop platforms.
Future<String?> refreshGoogleIdToken({
  required String clientId,
  required String clientSecret,
  required String refreshToken,
}) async {
  return null;
}
